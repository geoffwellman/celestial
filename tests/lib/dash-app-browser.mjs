// Drive the dashboard app (tools/dash/app) in a real headless browser
// against fixture feeds, with real key events.
//
//   node dash-app-browser.mjs <base-url> <fixture-dir> [shot-dir]
//
// The page is served by the real dash server; every /api/ request it makes is
// answered from <fixture-dir>/<name>.json over Chrome's DevTools Fetch
// domain. Prints one JSON object: where focus went after each key, what each
// screen showed, and any page error.
import { readFileSync, writeFileSync } from 'node:fs';
import { basename, join } from 'node:path';
import { findChrome, launchChrome } from './dash-browser.mjs';
import { riskAnswer } from './dash-risk-answer.mjs';
import { backlogAnswer } from './dash-backlog-answer.mjs';

const [base, fixDir, shotDir] = process.argv.slice(2);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const KEYS = { Tab: 9, Enter: 13, Escape: 27, Home: 36, ArrowUp: 38, ArrowRight: 39, ArrowDown: 40, g: 71, h: 72, j: 74, k: 75 };

const main = async () => {
  const bin = process.env.CEL_TEST_CHROME || findChrome();
  if (!bin) { console.log(JSON.stringify({ skip: 'no headless chrome on this box' })); return; }
  const { chrome, port } = await launchChrome(bin, ['--window-size=1400,1000']);
  const out = { errors: [], walk: [] };
  try {
    const page = (await (await fetch(`http://127.0.0.1:${port}/json/list`)).json()).find((t) => t.type === 'page');
    const ws = new WebSocket(page.webSocketDebuggerUrl);
    await new Promise((r, j) => { ws.onopen = r; ws.onerror = j; });
    let seq = 0; const waiting = new Map();
    const send = (method, params = {}) => new Promise((r) => { const id = ++seq; waiting.set(id, r); ws.send(JSON.stringify({ id, method, params })); });
    ws.onmessage = async (m) => {
      const d = JSON.parse(m.data);
      if (d.id && waiting.has(d.id)) { waiting.get(d.id)(d); waiting.delete(d.id); return; }
      if (d.method === 'Runtime.exceptionThrown') out.errors.push(d.params.exceptionDetails.exception?.description || d.params.exceptionDetails.text);
      if (d.method === 'Runtime.consoleAPICalled' && d.params.type === 'error') out.errors.push(JSON.stringify(d.params.args.map((a) => a.value)).slice(0, 300));
      if (d.method === 'Fetch.requestPaused') {
        const { requestId, request } = d.params;
        const name = new URL(request.url).pathname.replace(/^\/api\/(v2\/)?/, '');
        // a PR's picture or clip: the fixture's own file under tests/fixtures/dash-v2/pr-media, served as its type
        if (name === 'pr-media') {
          const file = basename(new URL(request.url).searchParams.get('src') || '');
          let bin = null;
          try { bin = readFileSync(join(fixDir, 'pr-media', file)); } catch { /* 404 */ }
          await send('Fetch.fulfillRequest', { requestId, responseCode: bin === null ? 404 : 200,
            responseHeaders: [{ name: 'content-type', value: file.endsWith('.webm') ? 'video/webm' : 'image/png' }], body: (bin ?? Buffer.alloc(0)).toString('base64') });
          return;
        }
        let body = null;
        const fixture = (n) => readFileSync(join(fixDir, n + '.json'), 'utf8');
        try { body = backlogAnswer(name, request.url, fixture) ?? riskAnswer(name, request.url, fixture); } catch { /* 404 */ }
        await send('Fetch.fulfillRequest', { requestId, responseCode: body === null ? 404 : 200,
          responseHeaders: [{ name: 'content-type', value: 'application/json' }], body: Buffer.from(body ?? '{}').toString('base64') });
      }
    };
    await send('Fetch.enable', { patterns: [{ urlPattern: '*/api/*', requestStage: 'Request' }] });
    await send('Page.enable'); await send('Runtime.enable');
    const ev = async (expr) => (await send('Runtime.evaluate', { expression: expr, returnByValue: true, awaitPromise: true })).result.result.value;
    const until = async (expr, ms = 15000) => { const t = Date.now(); while (Date.now() - t < ms) { if (await ev(`!!(${expr})`)) return true; await sleep(100); } return false; };
    const key = async (k, mods = 0) => {
      const text = k === 'Enter' ? '\r' : k.length === 1 ? k : undefined;
      const code = k.length === 1 ? `Key${k.toUpperCase()}` : k;
      await send('Input.dispatchKeyEvent', { type: text ? 'keyDown' : 'rawKeyDown', key: k, code, windowsVirtualKeyCode: KEYS[k], modifiers: mods, ...(text ? { text } : {}) });
      await send('Input.dispatchKeyEvent', { type: 'keyUp', key: k, code, windowsVirtualKeyCode: KEYS[k], modifiers: mods });
      await sleep(200);
    };
    const focused = () => ev(`(() => { const a = document.activeElement; if (!a || a === document.body) return 'body';
      const shown = (el) => { if (!el) return ''; const c = el.cloneNode(true); for (const h of c.querySelectorAll('[aria-hidden=true]')) h.remove(); return c.textContent.trim(); };
      const by = a.getAttribute('aria-labelledby'); const lab = by && document.getElementById(by);
      const name = a.getAttribute('aria-label') || shown(lab) || [...a.childNodes].filter((n) => n.nodeType === 3).map((n) => n.textContent).join('').trim() || shown(a.firstElementChild);
      return (a.getAttribute('role') || a.tagName.toLowerCase()) + ' ' + name; })()`);
    const step = async (k, mods = 0) => { await key(k, mods); out.walk.push(`${mods ? 'Shift+' : ''}${k} -> ${await focused()} @ ${await ev('location.pathname + location.search')}`); };
    // `full` takes the whole page, not just the window
    const shot = async (name, full = false) => {
      if (!shotDir) return;
      let clip;
      if (full) {
        const { width, height } = (await send('Page.getLayoutMetrics')).result.cssContentSize;
        clip = { x: 0, y: 0, width, height, scale: 1 };
      }
      const r = await send('Page.captureScreenshot', { format: 'png', ...(clip ? { clip, captureBeyondViewport: true } : {}) });
      writeFileSync(join(shotDir, name), Buffer.from(r.result.data, 'base64'));
    };

    await send('Page.navigate', { url: base + '/' });
    out.loaded = await until(`document.querySelector('section[aria-labelledby=home-needs-h] li')`);
    out.title = await ev('document.title');
    out.cards = await ev(`[...document.querySelectorAll('.home-card h2')].map((e) => e.textContent)`);
    out.table = await ev(`document.querySelectorAll('main table').length`);
    out.current = await ev(`document.querySelector('[aria-label=Screens] [aria-current=page]').textContent.trim()`);
    out.inboxCount = await ev(`[...document.querySelectorAll('[aria-label=Screens] a')].find((a) => a.textContent.startsWith('Inbox')).querySelector('.count').textContent`);
    // Home's card rows are one line each - Needs you's titles up to two, clamped - each title cut with an ellipsis, and its
    // whole text is its title; the status beside it is on screen (never squeezed to nothing) and has its own whole text as its title
    out.homeRows = await ev(`(() => { const all = [...document.querySelectorAll('.home-card .rows > li > :first-child:not([data-slot=button])')];
      const els = all.filter((el) => !el.parentElement.classList.contains('two-line'));
      const twos = all.filter((el) => el.parentElement.classList.contains('two-line'));
      const metas = [...document.querySelectorAll('.home-card .rows > li > .meta')];
      const lines = (el) => el.getBoundingClientRect().height / parseFloat(getComputedStyle(el).lineHeight === 'normal' ? 1.2 * parseFloat(getComputedStyle(el).fontSize) : getComputedStyle(el).lineHeight);
      const oneLine = (el) => el.getBoundingClientRect().height <= 1.8 * parseFloat(getComputedStyle(el).fontSize);
      const cut = (el) => getComputedStyle(el).whiteSpace === 'nowrap' && getComputedStyle(el).textOverflow === 'ellipsis';
      return { rows: els.length, multiline: els.filter((el) => !oneLine(el)).length, uncut: els.filter((el) => !cut(el)).length,
        untitled: [...all, ...metas].filter((el) => el.title.trim() !== el.textContent.trim()).length,
        metas: metas.length, hiddenMeta: metas.filter((m) => m.getBoundingClientRect().width < Math.min(m.scrollWidth, 40)).length,
        needs: twos.length, needsOverTwo: twos.filter((el) => lines(el) > 2.2).length, needsTwo: twos.filter((el) => lines(el) > 1.5).length }; })()`);
    for (const scheme of ['light', 'dark']) {
      await ev(`document.documentElement.dataset.scheme = '${scheme}'`);
      await sleep(300);
      out[scheme] = await ev('getComputedStyle(document.body).backgroundColor');
      await shot(`app-home-${scheme}.png`);
    }
    await ev(`document.documentElement.dataset.scheme = 'dark'`);

    // the rail from the keyboard: Skip, the search, then the pages; the arrows move along them; Enter opens one
    await step('Tab');
    await step('Tab');
    await step('Tab');
    await step('ArrowDown');
    await step('ArrowDown');
    await step('ArrowDown');
    await step('ArrowDown');
    await step('ArrowDown');
    await step('Enter');
    out.backlogH1 = await ev(`document.querySelector('h1').textContent`);
    out.backlogCurrent = await ev(`document.querySelector('[aria-label=Screens] [aria-current=page]').textContent.trim()`);
    // g then h jumps home, focus on its heading
    await key('g'); await step('h');
    await until(`document.querySelector('section[aria-labelledby=home-needs-h] li')`);
    // the workspace picker (in the rail, above Products) from the keyboard keeps focus where it was
    await ev(`[...document.querySelectorAll('aside.rail [role=combobox]')].find((c) => c.textContent.includes('All workspaces')).focus()`);
    await step('Enter');
    out.listbox = await ev(`[...document.querySelectorAll('[role=listbox] [role=option]')].map((o) => o.textContent)`);
    await key('ArrowDown');
    await step('Enter');
    // the search: it opens from its button, finds an action by its word, and Escape closes it
    await ev(`document.querySelector('button.search').click()`);
    out.paletteOpen = await until(`document.querySelector('.palette input')`);
    await ev(`(() => { const i = document.querySelector('.palette input'); const set = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set; set.call(i, 'start'); i.dispatchEvent(new Event('input', { bubbles: true })); })()`);
    await sleep(300);
    out.paletteStart = await ev(`[...document.querySelectorAll('.palette [role=option]')].map((o) => o.textContent)`);
    // Escape clears the search first, then closes the palette
    await key('Escape');
    out.paletteCleared = await ev(`document.querySelector('.palette input')?.value`);
    await key('Escape');
    out.paletteClosed = await until(`!document.querySelector('.palette input')`);
    // the rail's Settings line is closed until it is opened: Enter opens the colour scheme, Classic and the build under it, Enter again shuts it, and focus stays on the line
    out.settingsClosed = await ev(`document.querySelector('#rail-settings-panel').hidden === true`);
    await ev(`document.querySelector('.rail-settings-line').focus()`);
    await key('Enter');
    out.settingsOpen = await ev(`document.querySelector('#rail-settings-panel').hidden === false && document.querySelector('.rail-settings-line').getAttribute('aria-expanded') === 'true'`);
    out.settingsHasClassic = await ev(`[...document.querySelectorAll('#rail-settings-panel a')].some((a) => a.textContent.trim() === 'Classic dashboard')`);
    out.settingsFocusKept = await ev(`document.activeElement === document.querySelector('.rail-settings-line')`);
    await key('Enter');
    out.settingsShut = await ev(`document.querySelector('#rail-settings-panel').hidden === true`);
    await ev(`document.querySelector('h1').focus()`);
    await step('Tab');
    // the decisions screen on the fixture feed: the list, the selected card,
    // j and Enter from the keyboard, the board, both schemes
    await send('Page.navigate', { url: base + '/inbox' });
    const cardTitle = () => ev(`document.querySelector('section[aria-label="Selected decision"] h2').textContent`);
    const schemes = async (name, full = false) => {
      for (const scheme of ['light', 'dark']) {
        await ev(`document.documentElement.dataset.scheme = '${scheme}'`);
        await sleep(300);
        await shot(`app-${name}-${scheme}.png`, full);
      }
      await ev(`document.documentElement.dataset.scheme = 'dark'`);
    };
    const dec = { loaded: await until(`document.querySelector('[role=listbox] [role=option]')`) };
    dec.entries = await ev(`[...document.querySelectorAll('[role=listbox] [role=option] .title')].map((e) => e.textContent)`);
    dec.card = await cardTitle();
    dec.position = await ev(`document.querySelector('.card-head .pos').textContent`);
    dec.checked = await ev(`(() => { const l = document.querySelector('.card [role=radio][aria-checked=true]').closest('[data-slot=field]').querySelector('[data-slot=field-label]').cloneNode(true); for (const h of l.querySelectorAll('[aria-hidden=true]')) h.remove(); return l.textContent.trim(); })()`);
    dec.tabs = await ev(`[...document.querySelectorAll('[aria-label="Inbox views"] button')].map((t) => t.textContent)`);
    await schemes('decisions');
    await ev(`document.querySelector('h1').focus()`);
    await key('j');
    dec.afterJ = await cardTitle();
    await key('k');
    await ev(`document.querySelector('[role=option][aria-selected=true]').focus()`);
    await key('Enter');
    dec.enter = await focused();
    await ev(`[...document.querySelectorAll('.card button')].find((b) => b.textContent === 'In my own words').click()`);
    await until(`document.querySelector('.card textarea')`);
    await shot('app-decisions-own-words.png');
    await ev(`[...document.querySelectorAll('[aria-label="Inbox views"] button')].find((t) => t.textContent.startsWith('Notices')).click()`);
    await until(`document.querySelector('.decisions a[href^="/activity"]')`);
    await schemes('inbox-notices');
    await ev(`[...document.querySelectorAll('.decisions button')].find((t) => t.textContent === 'Show notices here').click()`);
    await until(`document.querySelector('[role=listbox][aria-labelledby=notices-h] [role=option]')`);
    dec.notices = await ev(`document.querySelectorAll('[role=listbox][aria-labelledby=notices-h] [role=option]').length`);
    await schemes('decisions-notices');
    await ev(`localStorage.clear()`);
    out.decisions = dec;
    // the risk checkpoint on the fixture feed: the gate, the calls in the list, one call selected, Enter into its detail
    // and Escape back to its row, both schemes
    await send('Page.navigate', { url: base + '/risk' });
    const calls = `document.querySelectorAll('[role=listbox][aria-label=Calls] [role=option]')`;
    const callDetail = `document.querySelector('section[aria-label="Selected call"]')`;
    const risk = { loaded: await until(`${calls}.length`) };
    risk.calls = await ev(`[...${calls}].map((o) => o.querySelector('b').textContent)`);
    risk.meters = await ev(`[...document.querySelectorAll('[data-slot=meter]')].map((m) => m.querySelector('[data-slot=meter-label]').textContent + ' ' + m.getAttribute('aria-valuenow'))`);
    risk.banner = await ev(`document.querySelector('.risk .banner').textContent`);
    await schemes('risk', true);
    await ev(`[...${calls}].find((o) => o.querySelector('b').textContent === 'widget#421').click()`);
    await until(`${callDetail}.querySelector('h2').textContent.startsWith('widget#421')`);
    await key('Enter');
    risk.detail = await ev(`${callDetail}.querySelector('h2').textContent`);
    risk.detailFocus = await ev(`${callDetail}.contains(document.activeElement)`);
    risk.labels = await ev(`[...${callDetail}.querySelectorAll('.ck-label button')].map((b) => b.textContent + (b.disabled ? ' disabled' : ''))`);
    await schemes('risk-detail');
    await key('Escape');
    await sleep(300);
    risk.afterEscape = await ev(`document.activeElement.getAttribute('role') + ' ' + document.activeElement.querySelector('b')?.textContent + ' ' + document.activeElement.getAttribute('aria-selected')`);
    out.risk = risk;
    // the backlog on the fixture feed: the items in rank order, one selected, Enter into its detail with nothing to
    // press, and Escape back to its row
    await send('Page.navigate', { url: base + '/backlog' });
    const items = `document.querySelectorAll('[role=listbox][aria-label="Backlog items"] [role=option]')`;
    const itemDetail = `document.querySelector('section[aria-label="Selected item"]')`;
    const bl = { loaded: await until(`${items}.length`) };
    bl.items = await ev(`[...${items}].map((o) => o.querySelector('.meta').textContent + ' ' + o.querySelector('b').textContent)`);
    // the ranking keys are in the page's ? now, kept in the page while it is closed
    bl.banner = await ev(`document.querySelector('.backlog .page-help-body').textContent`);
    // a list longer than its box scrolls; its rows keep their height (the live backlog's 74 rows once
    // squeezed to one line each and drew over each other): cap the box below the fixture's rows
    bl.rowsFit = await ev(`(() => { const l = document.querySelector('.backlog .ld-list'); l.style.maxHeight = '120px';
      const fit = [...${items}].every((o) => o.scrollHeight <= o.clientHeight + 1); const scrolls = l.scrollHeight > l.clientHeight;
      l.style.maxHeight = ''; return fit && scrolls; })()`);
    await schemes('backlog', true);
    await ev(`[...${items}].find((o) => o.querySelector('b').textContent === 'Sign-in remembers the last workspace').click()`);
    await until(`${itemDetail}.querySelector('h2').textContent.includes('Sign-in remembers the last workspace')`);
    await key('Enter');
    bl.detail = await ev(`${itemDetail}.querySelector('h2').textContent`);
    bl.detailFocus = await ev(`${itemDetail}.contains(document.activeElement)`);
    bl.detailButtons = await ev(`[...${itemDetail}.querySelectorAll('button:not([role=checkbox])')].map((b) => b.textContent)`);
    bl.criteria = await ev(`[...${itemDetail}.querySelectorAll('.bl-criteria li')].map((l) => l.textContent.replace('✓', ''))`);
    await schemes('backlog-detail');
    await key('Escape');
    await sleep(300);
    bl.afterEscape = await ev(`document.activeElement.getAttribute('role') + ' ' + document.activeElement.querySelector('b')?.textContent + ' ' + document.activeElement.getAttribute('aria-selected')`);
    out.backlog = bl;
    // the Pull requests screen on the fixture feed: the four groups and their cards, the Land and Ask to rebase buttons,
    // both schemes; then Enter on the first card's link opens the PR page, its video, before and after, criteria and risk call
    await send('Emulation.setDeviceMetricsOverride', { width: 1440, height: 900, deviceScaleFactor: 1, mobile: false });
    await send('Page.navigate', { url: base + '/pulls' });
    const pr = { loaded: await until(`document.querySelectorAll('.pr-card').length > 0`) };
    pr.groups = await ev(`[...document.querySelectorAll('section.pulls-group')].map((s) => s.querySelector('h2').textContent.trim() + ': ' + s.querySelectorAll('.pr-card').length)`);
    pr.cards = await ev(`[...document.querySelectorAll('.pr-card h3 a')].map((a) => a.textContent)`);
    pr.videoBadges = await ev(`document.querySelectorAll('.pr-card .pr-play').length`);
    pr.pictures = await ev(`[...document.querySelectorAll('.pr-card .pr-thumb img, .pr-card .pr-thumb video')].length`);
    pr.noShots = await ev(`[...document.querySelectorAll('.pr-card .pr-reason')].map((n) => n.textContent)`);
    pr.actions = await ev(`[...document.querySelectorAll('.pr-card .actions > *')].map((b) => b.textContent)`);
    await schemes('pulls');
    await ev(`[...document.querySelectorAll('.pr-card h3 a')].find((a) => a.textContent === 'widget#7').focus()`);
    await key('Enter');
    pr.opened = await until(`document.querySelector('.pr-page h1')`);
    pr.heading = await ev(`document.querySelector('.pr-page h1')?.textContent ?? ''`);
    pr.video = await ev(`!!document.querySelector('.pr-video video[controls]')`);
    pr.pair = await ev(`[...document.querySelectorAll('.pr-ba img')].map((i) => i.alt)`);
    pr.criteria = await ev(`[...document.querySelectorAll('.pr-crit li')].map((l) => l.textContent.replace(/\\s+/g, ' ').trim())`);
    pr.risk = await ev(`document.querySelector('section[aria-labelledby=pr-risk-h]')?.textContent.replace(/\\s+/g, ' ').trim() ?? ''`);
    pr.approve = await ev(`(() => { const b = [...document.querySelectorAll('section[aria-labelledby=pr-approve-h] button')].find((x) => x.textContent === 'Land'); return b ? !b.disabled : null; })()`);
    await schemes('pr');
    await send('Emulation.clearDeviceMetricsOverride');
    out.pulls = pr;
    // the accounts screen on the fixture feed: each pool's state, the save and
    // apply row, the Apply question from the keyboard and Escape back to Apply,
    // both color schemes
    await send('Page.navigate', { url: base + '/accounts' });
    const acc = { loaded: await until(`document.querySelector('.ac-pool')`) };
    acc.pools = await ev(`[...document.querySelectorAll('section[aria-label^="Pool "]')].map((s) => s.getAttribute('aria-label') + ': ' + s.querySelector('.ac-state').textContent)`);
    acc.state = await ev(`document.querySelector('section[aria-labelledby=ac-state-h] p').textContent`);
    acc.applyDisabled = await ev(`[...document.querySelectorAll('.ac-actions button')].find((b) => b.textContent === 'Apply').disabled`);
    await schemes('accounts', true);
    await ev(`[...document.querySelectorAll('.ac-actions button')].find((b) => b.textContent === 'Apply').focus()`);
    await key('Enter');
    await until(`document.querySelector('[role=alertdialog]')`);
    await sleep(600);
    acc.dialog = await ev(`document.querySelector('[role=alertdialog]').textContent.includes('Apply the pools?')`);
    await schemes('accounts-apply');
    await key('Escape');
    await until(`!document.querySelector('[role=alertdialog]')`);
    await sleep(300);
    acc.afterEscape = await focused();
    out.accounts = acc;
    // /pipelines has no screen of its own: it opens a product's Pipeline tab, and the address moves there
    await send('Page.navigate', { url: base + '/pipelines' });
    const pipes = { loaded: await until(`document.querySelectorAll('[role=listbox][aria-label^="Steps of "] [role=option]').length > 0`) };
    pipes.at = await ev('location.pathname + location.search');
    pipes.tab = await ev(`document.querySelector('[role=tablist][aria-label="Product views"] [role=tab][aria-selected=true]').textContent`);
    out.pipelines = pipes;
    // the runs screen at 1280x800: each run a row of the list, nothing scrolled sideways; in the run view, the
    // selected step's handover tables end left of the terminal pane at its default size
    await send('Emulation.setDeviceMetricsOverride', { width: 1280, height: 800, deviceScaleFactor: 1, mobile: false });
    await send('Page.navigate', { url: base + '/runs' });
    const runList = `document.querySelector('table[aria-label=Runs]')`;
    const runRows = `${runList}.querySelectorAll('tbody tr')`;
    const runs = { loaded: await until(`${runList} && ${runRows}.length`) };
    await sleep(300);
    // the box's shared agents below the list, each agent one line with its state (its details open on a click)
    await until(`document.querySelector('section[aria-labelledby=shared-h] article')`);
    // nothing wider than the screen, and every run one line of ask with its id under it: a row no taller than two lines at 1280
    runs.list = await ev(`(() => { const se = document.scrollingElement; const l = ${runList};
      return { sideways: se.scrollWidth > se.clientWidth || l.scrollWidth > l.parentElement.clientWidth,
        rows: [...${runRows}].map((r) => r.getBoundingClientRect().height <= 72) }; })()`);
    runs.shared = await ev(`[...document.querySelectorAll('section[aria-labelledby=shared-h] article')].map((a) => [a.querySelector('h3').textContent, a.querySelector('.status').textContent].filter(Boolean).join(' '))`);
    runs.sharedBelow = await ev(`!!(${runList}.compareDocumentPosition(document.querySelector('section[aria-labelledby=shared-h]')) & Node.DOCUMENT_POSITION_FOLLOWING)`);
    await shot('app-runs-1280.png');
    await shot('app-runs-1280-full.png', true);
    await ev(`document.querySelector('table[aria-label=Runs] tbody .run-ask a').click()`);
    runs.view = await until(`document.querySelector('table[aria-label="review takes"]')`);
    await sleep(300);
    // each handover row ends inside its own panel: left of the terminal beside it, or within the panel above it
    runs.fields = await ev(`(() => { const p = document.querySelector('[role=tabpanel]:not([hidden])'); const edge = p.querySelector('.run-left').getBoundingClientRect().right;
      return [...p.querySelectorAll('.run-left table.fields tr')].filter((r) => [...r.children].some((c) => c.getBoundingClientRect().right > edge + 0.5)).map((r) => r.querySelector('th').textContent); })()`);
    runs.strip = await ev(`(() => { const s = document.querySelector('.run-strip'); return [...s.querySelectorAll('.run-step-tab .k')].every((k) => k.scrollWidth <= k.clientWidth + 1); })()`);
    await shot('app-run-1280.png');
    await send('Emulation.clearDeviceMetricsOverride');
    out.runs = runs;
    // the Agents screen at 1280x800: every agent on the box is a row, the first one's detail beside it; J moves to the next
    // row with its detail; a product chip narrows the list; the rows are drawn within one second of the page's request
    const agentList = `document.querySelector('[role=listbox][aria-label="Agents on this box"]')`;
    const asked = Date.now();
    await send('Page.navigate', { url: base + '/agents' });
    const agents = { loaded: await until(`${agentList} && ${agentList}.querySelectorAll('[role=option]').length`) };
    agents.opensMs = Date.now() - asked;
    agents.names = await ev(`[...${agentList}.querySelectorAll('[role=option] b')].map((b) => b.textContent)`);
    agents.detail = await ev(`document.querySelector('.ag-title')?.textContent ?? null`);
    agents.facts = await ev(`[...document.querySelectorAll('.ag-facts dt')].map((t) => t.textContent)`);
    await key('j');
    agents.afterJ = await ev(`document.querySelector('.ag-title')?.textContent ?? null`);
    // Enter on the selected row moves into its detail; Tab reaches its actions; Enter on Message opens the message box;
    // Escape brings focus back to the selected row
    await ev(`document.querySelector('[role=listbox][aria-label="Agents on this box"] [role=option][aria-selected=true]').focus()`);
    await key('Enter');
    agents.enterDetail = await ev(`document.querySelector('section[aria-label$=", detail"]').contains(document.activeElement)`);
    agents.tabs = [];
    for (let i = 0; i < 8 && !agents.tabs.includes('button Message'); i++) { await key('Tab'); agents.tabs.push(await focused()); }
    await key('Enter');
    agents.messageBox = await until(`document.querySelector('.ag-message textarea')`, 2000);
    await key('Escape');
    await sleep(300);
    agents.afterEscape = await ev(`document.activeElement.getAttribute('role') + ' ' + document.activeElement.querySelector('b')?.textContent + ' ' + document.activeElement.getAttribute('aria-selected')`);
    await ev(`[...document.querySelectorAll('.ag-chips button')].find((b) => b.textContent === 'widget').click()`);
    await sleep(300);
    agents.narrowed = await ev(`[...document.querySelector('[role=listbox][aria-label^="Agents"]').querySelectorAll('[role=option] b')].map((b) => b.textContent)`);
    await shot('app-agents-1280.png');
    out.agents = agents;
    // Home on a phone (360 wide): a row's status beside a long title is cut, never squeezed to nothing - the age and
    // workspace a Needs you row carries stay on screen, where no hover title can be reached
    await send('Emulation.setDeviceMetricsOverride', { width: 360, height: 780, deviceScaleFactor: 1, mobile: true });
    await send('Page.navigate', { url: base + '/' });
    const phoneRows = `document.querySelectorAll('.home-card .rows > li')`;
    const phone = { loaded: await until(`[...${phoneRows}].some((li) => li.querySelector(':scope > .meta'))`) };
    await sleep(300);
    Object.assign(phone, await ev(`(() => { const rows = [...${phoneRows}].filter((li) => li.querySelector(':scope > .meta'));
      const shown = (m) => m.getBoundingClientRect().width >= Math.min(m.scrollWidth, 40);
      return { rows: rows.length, hidden: rows.filter((li) => !shown(li.querySelector(':scope > .meta'))).map((li) => li.textContent.slice(0, 60)),
        sideways: document.scrollingElement.scrollWidth > document.scrollingElement.clientWidth }; })()`));
    await shot('app-home-360.png');
    await send('Emulation.clearDeviceMetricsOverride');
    out.homePhone = phone;
    // an old room bookmark on / opens that room on the classic page
    const appErrors = [...out.errors];
    // typed over the open app (a hash change, no reload)
    await send('Page.navigate', { url: base + '/?ws=alpha#room=alpha-orch' });
    await until(`location.pathname === '/classic'`);
    out.room = await ev('location.pathname + location.search + location.hash');
    // and loaded fresh, as a bookmark is
    await send('Page.navigate', { url: 'about:blank' });
    await until(`location.href === 'about:blank'`);
    await send('Page.navigate', { url: base + '/#room=bundle-orch' });
    await until(`location.pathname === '/classic'`);
    out.roomFresh = await ev('location.pathname + location.search + location.hash');
    out.errors = appErrors;
  } finally { chrome.kill('SIGKILL'); }
  console.log(JSON.stringify(out));
};
main().catch((e) => { console.log(JSON.stringify({ error: String(e && e.stack || e) })); process.exitCode = 1; });
