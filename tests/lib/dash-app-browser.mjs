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
import { join } from 'node:path';
import { findChrome, launchChrome } from './dash-browser.mjs';

const [base, fixDir, shotDir] = process.argv.slice(2);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const KEYS = { Tab: 9, Enter: 13, Escape: 27, Home: 36, ArrowUp: 38, ArrowRight: 39, ArrowDown: 40, j: 74, k: 75 };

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
      if (d.method === 'Runtime.exceptionThrown') out.errors.push(d.params.exceptionDetails.text);
      if (d.method === 'Runtime.consoleAPICalled' && d.params.type === 'error') out.errors.push(JSON.stringify(d.params.args.map((a) => a.value)).slice(0, 300));
      if (d.method === 'Fetch.requestPaused') {
        const { requestId, request } = d.params;
        const name = new URL(request.url).pathname.replace(/^\/api\/(v2\/)?/, '');
        let body = null;
        try { body = readFileSync(join(fixDir, name + '.json'), 'utf8'); } catch { /* 404 */ }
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
      const by = a.getAttribute('aria-labelledby'); const lab = by && document.getElementById(by);
      const name = a.getAttribute('aria-label') || (lab && lab.textContent) || [...a.childNodes].filter((n) => n.nodeType === 3).map((n) => n.textContent).join('').trim();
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
    out.loaded = await until(`document.querySelector('section[aria-labelledby=products-h] tbody tr')`);
    out.title = await ev('document.title');
    out.products = await ev(`[...document.querySelectorAll('section[aria-labelledby=products-h] tbody th .name')].map((e) => e.textContent)`);
    out.summary = await ev(`document.querySelector('section[aria-label=Summary]').innerText.replace(/\\s+/g, ' ')`);
    out.current = await ev(`document.querySelector('[aria-current=page]').textContent`);
    out.decisionsDescribed = await ev(`(() => { const a = [...document.querySelectorAll('nav a')].find((e) => e.textContent.startsWith('Decisions')); const d = document.getElementById(a.getAttribute('aria-describedby')); return d && d.textContent; })()`);
    for (const scheme of ['light', 'dark']) {
      await send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: scheme }] });
      await sleep(300);
      out[scheme] = await ev('getComputedStyle(document.body).backgroundColor');
      await shot(`app-home-${scheme}.png`);
    }
    await send('Emulation.setEmulatedMedia', { features: [] });

    await step('Tab');
    await step('Tab');
    await step('Enter');
    out.listbox = await ev(`[...document.querySelectorAll('[role=listbox] [role=option]')].map((o) => o.textContent)`);
    await key('ArrowDown');
    await step('Enter');
    await step('Tab');
    await step('Tab');
    await step('ArrowDown');
    await step('ArrowDown');
    await step('ArrowDown');
    await step('Enter');
    out.decisionsH1 = await ev(`document.querySelector('h1').textContent`);
    await step('Tab', 8);
    await step('Home');
    await step('Enter');
    await until(`document.querySelector('section[aria-labelledby=running-h] tbody tr')`);
    await step('Tab');
    await step('Tab');
    await step('ArrowRight');
    out.longLived = await ev(`[...document.querySelectorAll('section[aria-labelledby=running-h] tbody th')].map((e) => e.title)`);
    // the decisions screen on the fixture feed: the list, the selected card,
    // j and Enter from the keyboard, the board, both schemes
    await send('Page.navigate', { url: base + '/decisions' });
    const cardTitle = () => ev(`document.querySelector('section[aria-label="Selected decision"] h2').textContent`);
    const schemes = async (name, full = false) => {
      for (const scheme of ['light', 'dark']) {
        await send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: scheme }] });
        await sleep(300);
        await shot(`app-${name}-${scheme}.png`, full);
      }
      await send('Emulation.setEmulatedMedia', { features: [] });
    };
    const dec = { loaded: await until(`document.querySelector('[role=listbox] [role=option]')`) };
    dec.entries = await ev(`[...document.querySelectorAll('[role=listbox] [role=option] .title')].map((e) => e.textContent)`);
    dec.card = await cardTitle();
    dec.position = await ev(`document.querySelector('.card-head .pos').textContent`);
    dec.checked = await ev(`document.querySelector('.card [role=radio][aria-checked=true]').closest('[data-slot=field]').querySelector('[data-slot=field-label]').textContent`);
    dec.routine = await ev(`document.querySelector('.routine p').textContent`);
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
    await ev(`[...document.querySelectorAll('[role=radio]')].find((r) => r.textContent === 'Board').click()`);
    await until(`document.querySelector('.board .column')`);
    dec.columns = await ev(`[...document.querySelectorAll('.board .column')].map((c) => c.querySelector('h3').textContent + ': ' + [...c.querySelectorAll('.bcard .title')].map((t) => t.textContent).join(' | '))`);
    await schemes('decisions-board');
    await ev(`localStorage.clear()`);
    out.decisions = dec;
    // the risk checkpoint on the fixture feed: the gate, the calls, one
    // call's drawer opened and closed from the keyboard, both schemes
    await send('Page.navigate', { url: base + '/risk' });
    const calls = `document.querySelectorAll('table[aria-labelledby=ck-calls-h] tbody th button')`;
    const sheet = `document.querySelector('[data-slot=drawer-content][data-open]')`;
    const risk = { loaded: await until(`${calls}.length`) };
    risk.calls = await ev(`[...${calls}].map((b) => b.textContent)`);
    risk.meters = await ev(`[...document.querySelectorAll('[data-slot=meter]')].map((m) => m.querySelector('[data-slot=meter-label]').textContent + ' ' + m.getAttribute('aria-valuenow'))`);
    risk.banner = await ev(`document.querySelector('.risk .banner').textContent`);
    await schemes('risk', true);
    await ev(`[...${calls}].find((b) => b.textContent === 'widget#421').focus()`);
    await key('Enter');
    await until(sheet);
    await sleep(600);
    risk.drawer = await ev(`${sheet}.querySelector('[data-slot=drawer-title]').textContent`);
    risk.drawerFocus = await ev(`${sheet}.contains(document.activeElement)`);
    risk.labels = await ev(`[...${sheet}.querySelectorAll('.ck-label button')].map((b) => b.textContent + (b.disabled ? ' disabled' : ''))`);
    await schemes('risk-drawer');
    await key('Escape');
    await until(`!${sheet}`);
    await sleep(300);
    risk.afterEscape = await focused();
    out.risk = risk;
    // the backlog on the fixture feed: each product's items in rank order,
    // one item's drawer from Enter and Escape back to its row
    await send('Page.navigate', { url: base + '/backlog' });
    const items = `document.querySelectorAll('.bl-items tbody th button')`;
    const bl = { loaded: await until(`${items}.length`) };
    bl.items = await ev(`[...${items}].map((b) => b.closest('table').getAttribute('aria-labelledby').slice(5) + ' ' + b.closest('tr').querySelector('td').textContent + ' ' + b.textContent)`);
    bl.banner = await ev(`document.querySelector('.backlog .banner').textContent`);
    await schemes('backlog', true);
    await ev(`[...${items}].find((b) => b.textContent === 'Sign-in remembers the last workspace').focus()`);
    await key('Enter');
    await until(sheet);
    await sleep(600);
    bl.drawer = await ev(`${sheet}.querySelector('[data-slot=drawer-title]').textContent`);
    bl.drawerFocus = await ev(`${sheet}.contains(document.activeElement)`);
    bl.drawerButtons = await ev(`[...${sheet}.querySelectorAll('button')].map((b) => b.textContent)`);
    bl.criteria = await ev(`[...${sheet}.querySelectorAll('.bl-criteria li')].map((l) => l.textContent)`);
    await schemes('backlog-drawer');
    await key('Escape');
    await until(`!${sheet}`);
    await sleep(300);
    bl.afterEscape = await focused();
    out.backlog = bl;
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
    // the runs screen at 1280x800: each run one row of aligned cells and no
    // sideways scroll; in the run view, the selected step's handover tables
    // end left of the terminal pane at its default size
    await send('Emulation.setDeviceMetricsOverride', { width: 1280, height: 800, deviceScaleFactor: 1, mobile: false });
    await send('Page.navigate', { url: base + '/runs' });
    const runRows = `document.querySelectorAll('table[aria-label=Runs] tbody tr')`;
    const runs = { loaded: await until(`${runRows}.length`) };
    await sleep(300);
    // the Shared agents panel above the list: each agent, and its state
    await until(`document.querySelector('section[aria-labelledby=shared-h] article')`);
    runs.list = await ev(`(() => { const se = document.scrollingElement; const t = document.querySelector('table[aria-label=Runs]');
      return { sideways: se.scrollWidth > se.clientWidth || t.scrollWidth > t.parentElement.clientWidth,
        rows: [...${runRows}].map((r) => new Set([...r.children].map((c) => Math.round(c.getBoundingClientRect().top))).size) }; })()`);
    runs.shared = await ev(`[...document.querySelectorAll('section[aria-labelledby=shared-h] article')].map((a) => a.querySelector('h3').textContent + ' ' + a.querySelector('.status').textContent)`);
    runs.sharedFirst = await ev(`!!(document.querySelector('section[aria-labelledby=shared-h]').compareDocumentPosition(document.querySelector('table[aria-label=Runs]')) & Node.DOCUMENT_POSITION_FOLLOWING)`);
    await shot('app-runs-1280.png');
    await shot('app-runs-1280-full.png', true);
    await ev(`document.querySelector('table[aria-label=Runs] tbody th a').click()`);
    runs.view = await until(`document.querySelector('table[aria-label="review takes"]')`);
    await sleep(300);
    runs.fields = await ev(`(() => { const p = document.querySelector('[role=tabpanel]:not([hidden])'); const term = p.querySelector('.run-right').getBoundingClientRect().left;
      return [...p.querySelectorAll('.run-left table.fields tr')].filter((r) => [...r.children].some((c) => c.getBoundingClientRect().right > term)).map((r) => r.querySelector('th').textContent); })()`);
    await shot('app-run-1280.png');
    await send('Emulation.clearDeviceMetricsOverride');
    out.runs = runs;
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
