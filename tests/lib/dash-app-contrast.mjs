// Every screen of the dashboard app in a real headless browser, in light and
// dark, measured by tests/lib/dash-contrast.mjs: text, control edges, focus
// indicators, state fills and graphics, each against what is painted behind.
//
//   node dash-app-contrast.mjs <base-url> <fixture-dir> [shot-dir]
// CONTRAST_ONLY=<view>[,<view>] measures just those views (the shell suite uses
// it to check one view's layout without the whole pass).
// CONTRAST_DROP_KEYS=<n> drops the first n Tab presses of each view, so the page never sees them (the lost-key case the shell suite drives).
//
// The page is served by the real dash server; every /api/ request it makes is
// answered from <fixture-dir>/<name>.json (as tests/lib/dash-app-browser.mjs
// does). Each view - a screen, or a screen with its board, detail, run, tab or palette
// open - is laid out at 1440 wide with its whole height in the window, so
// nothing measured is off screen. Prints one JSON object: {views: [{view,
// scheme, text, edges, focus, states, graphics, unseen}], errors}. With a
// shot dir, app-<view>-<scheme>.png of each, the whole page.
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { findChrome, launchChrome } from './dash-browser.mjs';
import { keyboardMode, measure } from './dash-contrast.mjs';
import { riskAnswer } from './dash-risk-answer.mjs';
import { backlogAnswer } from './dash-backlog-answer.mjs';

const [base, fixDir, shotDir] = process.argv.slice(2);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const WIDTH = 1440;

// The Skills screen opens on Installed, so a learned skill's row is drawn after All is chosen, and the open waits for it.
const allThenOpen = (act) => `(async () => { [...document.querySelectorAll('[role=radio]')].find((r) => r.textContent === 'All').click(); const row = () => [...document.querySelectorAll('.sk-list .sk-open')].find((b) => b.textContent === 'widget-review'); while (!row()) await new Promise((r) => setTimeout(r, 50)); ${act} })()`;
// the Skills rows and the open skill's pane, read in the browser. Each row: its name whole (not clipped or clamped), Kind and
// changed on the name's first line, the description under the name, clamped to two lines and over 60% of the row's width, and
// no Loaded by (the pane has it). The list never runs under the pane.
const loadedByName = () => Object.fromEntries(JSON.parse(readFileSync(join(fixDir, 'skills.json'), 'utf8')).skills.map((s) => [s.name, s.loaded_by.join(', ')]));
const skillsLayout = (loaded) => `(() => {
  const box = (e) => e.getBoundingClientRect();
  const pane = document.querySelector('.sk-detail'), list = document.querySelector('.sk-list');
  if (!pane || !list) return null;
  const p = box(pane), l = box(list), lineHeight = (e) => parseFloat(getComputedStyle(e).lineHeight) || parseFloat(getComputedStyle(e).fontSize) * 1.2;
  const lines = (e) => { const r = document.createRange(); r.selectNodeContents(e); return new Set([...r.getClientRects()].filter((x) => x.height > 0).map((x) => Math.round(x.top))).size; };
  const loaded = ${JSON.stringify(loaded)};
  const rows = [...list.querySelectorAll('.sk-open')].map((btn) => {
    const row = btn.closest('tr, li'), name = btn.querySelector('.sk-name-text'), desc = row.querySelector('.sk-clamp'), meta = row.querySelector('.sk-meta');
    const r = box(row), b = box(btn), text = btn.textContent.trim(), words = loaded[text];
    return { name: text, height: r.height, widthFits: r.width <= list.clientWidth + 1,
      shown: { left: Math.max(r.left, l.left), right: Math.min(r.right, l.right), top: Math.max(r.top, l.top), bottom: Math.min(r.bottom, l.bottom) },
      nameLines: lines(name), nameClipped: name.scrollWidth > name.clientWidth + 1,
      nameClamped: getComputedStyle(name).getPropertyValue('-webkit-line-clamp') !== 'none',
      descLines: desc ? Math.round(box(desc).height / lineHeight(desc)) : 0,
      descShare: desc ? box(desc).width / r.width : 0,
      descBelowName: !!desc && box(desc).top >= b.bottom - 1,
      metaOnFirstLine: !!meta && box(meta).top >= b.top - 2 && box(meta).top < b.top + lineHeight(name) && box(meta).right <= r.right + 1,
      loadedInRow: words !== undefined && row.textContent.includes(words) };
  });
  return { viewport: innerWidth, overlap: rows.some((x) => x.shown.left < p.right && x.shown.right > p.left && x.shown.top < p.bottom && x.shown.bottom > p.top),
    listFits: rows.every((x) => x.widthFits), paneBackground: getComputedStyle(pane).backgroundColor, listOverflowX: getComputedStyle(list).overflowX, rows };
})()`;
// the Skills layout views at each width; the open skill is scrolled into view first
const skillsOpen = (width, height) => ({ view: `skills-open-${width}`, path: '/skills', width, height,
  ready: `document.querySelector('.sk-list .sk-open')`,
  open: allThenOpen("window.scrollTo(0, document.body.scrollHeight); const b = row(); b.scrollIntoView({ block: 'center' }); b.click();"),
  opened: `document.querySelector('[aria-label="SKILL.md text"]')`, layout: true });
// the first draw of the rows after the feed's JSON arrives: performance.now at each (headless Chrome)
const RENDER_HOOK = `(() => { window.__feedAt = null; window.__rowsAt = null; const f = window.fetch.bind(window); window.fetch = (input, init) => f(input, init).then((r) => { if (String(input).endsWith('/api/v2/skills') && window.__feedAt === null) r.clone().json().then(() => { window.__feedAt = performance.now(); }); return r; }); let n = 0; const look = () => { if (document.querySelector('.sk-list .sk-open')) requestAnimationFrame(() => { window.__rowsAt = performance.now(); }); else if (++n < 6000) requestAnimationFrame(look); }; document.addEventListener('DOMContentLoaded', look); })()`;
// CONTRAST_ONLY names the views to measure; unset, every view is measured
const ONLY = process.env.CONTRAST_ONLY ? process.env.CONTRAST_ONLY.split(',') : null;
// CONTRAST_DROP_KEYS=<n>: the first n Tab presses of each view are not sent, so the page never sees them (the shell suite's lost-key case)
const DROP_KEYS = Number(process.env.CONTRAST_DROP_KEYS || 0);
// the product page's Pipeline tab: a product's pipeline is opened there, since /pipelines is only a redirect to it
const PIPELINE_TAB = '/product?product=alpha%2Fwidget&tab=pipeline';
// the palette types "land all", takes Land all approved, and its confirm dialog is what is open (nothing is confirmed)
const LAND_ALL_OPEN = `(async () => { const wait = (f) => new Promise((r) => { const t = () => { const x = f(); x ? r(x) : setTimeout(t, 50); }; t(); });
  document.querySelector('button.search').click();
  const input = await wait(() => document.querySelector('.palette input'));
  Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(input, 'land all');
  input.dispatchEvent(new Event('input', { bubbles: true }));
  const option = await wait(() => [...document.querySelectorAll('.palette [role=option]')].find((o) => o.textContent === 'Land all approved'));
  option.click(); })()`;
// path, what shows it is drawn, what to do first, what to measure
const VIEWS = [
  { view: 'home', path: '/', ready: `document.querySelector('section[aria-labelledby=home-needs-h] li') && document.querySelector('section[aria-labelledby=home-since-h] li')` },
  // the rail's Settings line is closed until it is opened: the colour scheme and Classic are measured with it open
  { view: 'settings', path: '/', ready: `document.querySelector('.rail-settings-line')`,
    open: `document.querySelector('.rail-settings-line').click()`, opened: `document.querySelector('#rail-settings-panel:not([hidden])')`, scope: '.rail' },
  { view: 'activity', path: '/activity', ready: `document.querySelector('.act-list .act-row')` },
  { view: 'decisions', path: '/inbox', ready: `document.querySelector('[role=listbox] [role=option]')` },
  { view: 'decisions-notices', path: '/inbox', ready: `document.querySelector('[role=listbox] [role=option]')`,
    open: `[...document.querySelectorAll('[aria-label="Inbox views"] button')].find((t) => t.textContent.startsWith('Notices')).click()`, opened: `document.querySelector('.decisions a[href^="/activity"]')` },
  { view: 'inbox-notice-list', path: '/inbox?tab=notices&notices=show', ready: `document.querySelector('[role=listbox][aria-labelledby=notices-h] [role=option]')` },
  { view: 'decisions-defer', path: '/inbox', ready: `document.querySelector('[role=listbox] [role=option]')`,
    open: `[...document.querySelectorAll('.card button')].find((b) => b.textContent.startsWith('Later')).click()`, opened: `document.querySelector('.card .defer')` },
  { view: 'backlog', path: '/backlog', ready: `document.querySelector('[role=listbox][aria-label="Backlog items"] [role=option]')` },
  { view: 'pulls', path: '/pulls', ready: `document.querySelector('.pr-card')` },
  { view: 'pulls-merged', path: '/pulls?state=merged', ready: `document.querySelector('.pr-card')` },
  { view: 'pr', path: `/pr?pr=${encodeURIComponent('alpha/widget#7')}`, ready: `document.querySelector('.pr-page h1')` },
  { view: 'backlog-detail', path: '/backlog', ready: `document.querySelector('[role=listbox][aria-label="Backlog items"] [role=option]')`,
    open: `document.querySelectorAll('[role=listbox][aria-label="Backlog items"] [role=option]')[1].click()`,
    opened: `document.querySelector('section[aria-label="Selected item"] #bl-criteria-h')` },
  { view: 'risk', path: '/risk', ready: `document.querySelector('[role=listbox][aria-label=Calls] [role=option]')` },
  { view: 'risk-detail', path: '/risk', ready: `document.querySelector('[role=listbox][aria-label=Calls] [role=option]')`,
    open: `[...document.querySelectorAll('[role=listbox][aria-label=Calls] [role=option]')].find((o) => o.textContent.includes('widget#421')).click()`,
    opened: `document.querySelector('section[aria-label="Selected call"] #ck-floors-h')` },
  { view: 'runs', path: '/runs', ready: `document.querySelector('table[aria-label=Runs] tbody .run-ask a')` },
  { view: 'run', path: '/runs', ready: `document.querySelector('table[aria-label=Runs] tbody .run-ask a')`,
    open: `document.querySelector('table[aria-label=Runs] tbody .run-ask a').click()`, opened: `document.querySelector('table[aria-label="review takes"]')` },
  { view: 'palette', path: '/', ready: `document.querySelector('[aria-label=Screens] a[href="/"]')`,
    open: `document.querySelector('button.search').click()`,
    opened: `document.querySelector('.palette [role=combobox], .palette input')`, scope: '.palette' },
  // the product page's Pipeline tab (the old /pipelines screen): its steps, then its YAML and Canvas views
  { view: 'pipeline', path: PIPELINE_TAB, ready: `document.querySelector('[role=listbox][aria-label^="Steps of "] [role=option]')` },
  { view: 'pipeline-yaml', path: PIPELINE_TAB, ready: `[...document.querySelectorAll('[role=tab]')].some((t) => t.textContent === 'YAML')`,
    open: `[...document.querySelectorAll('[role=tab]')].find((t) => t.textContent === 'YAML').click()`, opened: `document.querySelector('[role=tabpanel] textarea')` },
  { view: 'pipeline-canvas', path: PIPELINE_TAB, ready: `[...document.querySelectorAll('[role=tab]')].some((t) => t.textContent === 'Canvas')`,
    open: `[...document.querySelectorAll('[role=tab]')].find((t) => t.textContent === 'Canvas').click()`, opened: `document.querySelector('[data-slot=pipeline-canvas-item]')` },
  // the product page: its tabs, on Overview
  { view: 'product', path: '/product?product=alpha%2Fwidget&tab=overview', ready: `document.querySelector('[role=tablist][aria-label="Product views"] [role=tab]')` },
  // the Agents screen: the box's agents, and one agent's detail (its recent feed, actions and facts) opened
  { view: 'agents', path: '/agents', ready: `document.querySelector('[role=listbox][aria-label="Agents on this box"] [role=option]')` },
  { view: 'agents-detail', path: '/agents', ready: `document.querySelector('[role=listbox][aria-label="Agents on this box"] [role=option]')`,
    open: `document.querySelectorAll('[role=listbox][aria-label="Agents on this box"] [role=option]')[3].click()`, opened: `document.querySelector('section[aria-label="widget-pr-8-review, detail"] .ag-actions')` },
  // the product's Agents tab: the same list and detail, for that product's agents
  { view: 'product-backlog', path: '/product?product=alpha%2Fwidget&tab=backlog', ready: `document.querySelector('[role=listbox][aria-label="Backlog items"] [role=option]')` },
  { view: 'product-runs', path: '/product?product=alpha%2Fwidget&tab=runs', ready: `document.querySelector('table[aria-label=Runs] tbody .run-ask a')` },
  { view: 'product-pulls', path: '/product?product=alpha%2Fwidget&tab=pulls', ready: `document.querySelector('.pr-card')` },
  { view: 'product-settings', path: '/product?product=alpha%2Fwidget&tab=settings', ready: `document.querySelector('.st-field')` },
  { view: 'product-agents', path: '/product?product=alpha%2Fwidget&tab=agents', ready: `document.querySelector('[role=listbox][aria-label="Agents for widget"] [role=option]')` },
  // Give work: the destinations open
  { view: 'give-open', path: '/', ready: `document.querySelector('section[aria-label="Give work"] [role=combobox]')`,
    open: `document.querySelector('section[aria-label="Give work"] [role=combobox]').click()`, opened: `document.querySelector('[role=listbox] [role=option]')` },
  // Land all approved: the palette finds it by its words, and its confirm dialog is open (never confirmed)
  { view: 'land-all', path: '/', ready: `document.querySelector('section[aria-labelledby=home-needs-h] li')`,
    open: LAND_ALL_OPEN, opened: `document.querySelector('.action-dialog')`, scope: '.action-dialog' },
  { view: 'accounts', path: '/accounts', ready: `document.querySelector('.ac-pool')` },
  { view: 'hosts', path: '/hosts', ready: `document.querySelector('section[aria-labelledby=hosts-box-h] dl')`, geometry: true },
  { view: 'hosts-1280', path: '/hosts', width: 1280, height: 900, ready: `document.querySelector('section[aria-labelledby=hosts-box-h] dl')`, geometry: true },
  { view: 'accounts-apply', path: '/accounts', ready: `document.querySelector('.ac-pool')`,
    open: `[...document.querySelectorAll('.ac-actions button')].find((b) => b.textContent === 'Apply').click()`,
    opened: `document.querySelector('[role=alertdialog]')`, scope: '[role=alertdialog]' },
  { view: 'skills', path: '/skills', width: 1512, height: 900, ready: `document.querySelector('.sk-list .sk-open')` },
  // the Settings screen: a page of settings, one edited (the save bar open), and the all-settings table
  { view: 'settings-screen', path: '/settings?page=Memory%20%26%20safety', width: 1512, height: 900, ready: `document.querySelector('.st-field')` },
  { view: 'settings-edited', path: '/settings?page=Memory%20%26%20safety', ready: `document.querySelector('.st-field input.st-input')`,
    open: `(() => { const i = document.querySelector('.st-field input.st-input'); Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(i, '4500'); i.dispatchEvent(new Event('input', { bubbles: true })); })()`,
    opened: `document.querySelector('.st-savebar')` },
  { view: 'settings-all', path: '/settings?page=All%20settings', ready: `document.querySelector('table[aria-label="All settings"] tbody tr')` },
  { view: 'bots', path: '/settings?page=Bots', width: 1512, height: 900, ready: `document.querySelector('table[aria-label="Bots"] tbody tr')`, botsFit: true },
  { view: 'bots-1280', path: '/settings?page=Bots', width: 1280, height: 900, ready: `document.querySelector('table[aria-label="Bots"] tbody tr')`, botsFit: true },
  { view: 'bots-1920', path: '/settings?page=Bots', width: 1920, height: 1000, ready: `document.querySelector('table[aria-label="Bots"] tbody tr')`, botsFit: true },
  { view: 'bots-360', path: '/settings?page=Bots', width: 360, height: 780, ready: `document.querySelector('table[aria-label="Bots"] tbody tr')`, botsFit: true },
  { view: 'bots-detail', path: '/settings?page=Bots&bot=housekeeper', width: 1512, height: 900, ready: `document.querySelector('section[aria-label="housekeeper: recent runs and reports"] table[aria-label="housekeeper runs"] tbody tr')` },
  { view: 'skills-open', path: '/skills', ready: `document.querySelector('.sk-list .sk-open')`,
    open: allThenOpen("row().click()"), opened: `document.querySelector('[aria-label="SKILL.md text"]')` },
  skillsOpen(1365, 768),
  skillsOpen(1512, 900),
  skillsOpen(1920, 1080),
  // the open dialog only: a page's ? popover is a role=dialog too, hidden until it opens, and comes first in the page
  { view: 'skills-add', path: '/skills', ready: `document.querySelector('.sk-list .sk-open')`,
    open: `[...document.querySelectorAll('button')].find((b) => b.textContent === 'Add a skill').click()`,
    opened: `document.querySelector('[role=dialog]:not([hidden])')`, scope: '[role=dialog]:not([hidden])' },
  { view: 'talk', path: '/talk', ready: `document.querySelector('[data-slot=segmented-control]')` },
  // an earlier talk opened: its transcript, its requests with where each went, and the answers
  { view: 'talk-open', path: '/talk', ready: `document.querySelector('[aria-label="Open talk 0c0de0c0"]')`,
    open: `document.querySelector('[aria-label="Open talk 0c0de0c0"]').click()`, opened: `document.querySelector('[aria-label="Transcript of talk 0c0de0c0"] li')` },
];

// The Hosts cards' geometry as laid out: no two cards overlap, no content of a card sticks out of it, and the page does not scroll sideways.
const GEOM = `(() => {
  const cards = [...document.querySelectorAll('.hosts-cards > .card')];
  const rects = cards.map((c) => c.getBoundingClientRect());
  const name = (c) => c.getAttribute('aria-labelledby') || c.tagName;
  const overlaps = [];
  for (let i = 0; i < cards.length; i++) for (let j = i + 1; j < cards.length; j++) {
    const a = rects[i], b = rects[j];
    if (a.left < b.right - 0.5 && b.left < a.right - 0.5 && a.top < b.bottom - 0.5 && b.top < a.bottom - 0.5) overlaps.push([name(cards[i]), name(cards[j])]);
  }
  const spills = [];
  cards.forEach((c, i) => {
    const r = rects[i];
    for (const el of c.querySelectorAll('*')) {
      const e = el.getBoundingClientRect();
      if (e.width === 0 && e.height === 0) continue;
      if (e.right > r.right + 0.5 || e.left < r.left - 0.5) { spills.push(name(c) + ' ' + el.tagName + '.' + (el.getAttribute('class') || '') + ' slot=' + (el.getAttribute('data-slot') || '') + ' left=' + e.left.toFixed(0) + ' right=' + e.right.toFixed(0) + ' card=' + r.left.toFixed(0) + '-' + r.right.toFixed(0)); break; }
    }
  });
  // a row is a label and its value: one line each (a row at most 1.6 line-heights tall), and the three cards even
  const tall = [];
  for (const c of cards) for (const dt of c.querySelectorAll('dt')) {
    const dd = dt.nextElementSibling;
    if (!dd || dd.tagName !== 'DD') continue;
    const cs = getComputedStyle(dd);
    const lh = parseFloat(cs.lineHeight) || parseFloat(cs.fontSize) * 1.2;
    const h = Math.max(dt.getBoundingClientRect().height, dd.getBoundingClientRect().height);
    if (h > 1.6 * lh) tall.push(name(c) + ' ' + dt.textContent + ' ' + h.toFixed(1) + 'px of ' + lh.toFixed(1));
  }
  const heights = rects.map((r) => r.height);
  const root = document.documentElement;
  // the week table stays inside its section: no cell or table sticks out of it
  const week = document.querySelector('.hosts-week');
  let weekSpills = 0;
  if (week) {
    const wr = week.getBoundingClientRect();
    for (const el of week.querySelectorAll('*')) {
      const e = el.getBoundingClientRect();
      if (e.width === 0 && e.height === 0) continue;
      if (e.right > wr.right + 0.5 || e.left < wr.left - 0.5) weekSpills += 1;
    }
  }
  return { cards: cards.length, overlaps, spills, rows_tall: tall, card_height_spread: Math.max(...heights) - Math.min(...heights), week_spills: weekSpills, page_overflow_x: root.scrollWidth - root.clientWidth };
})()`;

// The Bots table as laid out: every control of its rows (a bot's switch, Run now and Details, a template's Add from template)
// sits whole inside the screen and inside the table's own scroller; the scroller and the page do not scroll sideways; no leaf of
// three words or more sits one word to a line; and no leaf sticks out of its own cell.
const BOTS_FIT = `(() => {
  const table = document.querySelector('table[aria-label="Bots"]');
  const box = table.closest('.table-scroll');
  const vw = document.documentElement.clientWidth;
  const br = box.getBoundingClientRect();
  const controls = [...table.querySelectorAll('tbody button, tbody a, tbody [role=switch]')];
  const cut = controls.filter((c) => { const r = c.getBoundingClientRect(); return r.left < -0.5 || r.right > vw + 0.5 || r.left < br.left - 0.5 || r.right > br.right + 0.5; })
    .map((c) => c.getAttribute('aria-label') || c.textContent.trim());
  const leaves = [...table.querySelectorAll('tbody span, tbody code, tbody button, tbody a')].filter((el) => !el.querySelector('span, code, button, a') && el.textContent.trim());
  const wordPerLine = [];
  const spills = [];
  for (const el of leaves) {
    const r = el.getBoundingClientRect();
    const c = el.closest('td, th').getBoundingClientRect();
    const text = el.textContent.trim();
    if (r.left < c.left - 0.5 || r.right > c.right + 0.5) spills.push(text.slice(0, 40));
    const words = text.split(/\\s+/).length;
    const cs = getComputedStyle(el);
    const lines = Math.round(r.height / (parseFloat(cs.lineHeight) || parseFloat(cs.fontSize) * 1.2));
    if (words >= 3 && lines >= words) wordPerLine.push(text.slice(0, 40) + ' ' + lines + '/' + words);
  }
  return { controls: controls.length, cut, tableSideways: box.scrollWidth > box.clientWidth + 0.5, pageSideways: document.documentElement.scrollWidth > vw + 0.5, wordPerLine, spills };
})()`;

const main = async () => {
  const bin = process.env.CEL_TEST_CHROME || findChrome();
  if (!bin) { console.log(JSON.stringify({ skip: 'no headless chrome on this box' })); return; }
  const { chrome, port } = await launchChrome(bin, [`--window-size=${WIDTH},1000`]);
  const out = { views: [], errors: [] };
  try {
    const page = (await (await fetch(`http://127.0.0.1:${port}/json/list`)).json()).find((t) => t.type === 'page');
    const ws = new WebSocket(page.webSocketDebuggerUrl);
    await new Promise((r, j) => { ws.onopen = r; ws.onerror = j; });
    let seq = 0; const waiting = new Map();
    const send = (method, params = {}) => new Promise((r) => { const id = ++seq; waiting.set(id, r); ws.send(JSON.stringify({ id, method, params })); });
    ws.onmessage = async (m) => {
      const d = JSON.parse(m.data);
      if (d.id && waiting.has(d.id)) { waiting.get(d.id)(d); waiting.delete(d.id); return; }
      if (d.method === 'Runtime.exceptionThrown') out.errors.push((d.params.exceptionDetails.exception?.description || d.params.exceptionDetails.text).slice(0, 300));
      if (d.method === 'Runtime.consoleAPICalled' && d.params.type === 'error') out.errors.push(JSON.stringify(d.params.args.map((a) => a.value)).slice(0, 300));
      if (d.method === 'Fetch.requestPaused') {
        const { requestId, request } = d.params;
        const name = new URL(request.url).pathname.replace(/^\/api\/(v2\/)?/, '');
        let body = null;
        const st = new URL(request.url).searchParams.get('state');
        const fixture = (n) => readFileSync(join(fixDir, n + '.json'), 'utf8');
        try { body = backlogAnswer(name, request.url, fixture) ?? riskAnswer(name === 'pulls' && st && st !== 'open' ? `pulls-${st}` : name, request.url, fixture); } catch { /* 404 */ }
        await send('Fetch.fulfillRequest', { requestId, responseCode: body === null ? 404 : 200,
          responseHeaders: [{ name: 'content-type', value: 'application/json' }], body: Buffer.from(body ?? '{}').toString('base64') });
      }
    };
    await send('Fetch.enable', { patterns: [{ urlPattern: '*/api/*', requestStage: 'Request' }] });
    await send('Page.enable'); await send('Runtime.enable');
    await send('Page.addScriptToEvaluateOnNewDocument', { source: RENDER_HOOK });
    const ev = async (expr) => {
      const r = (await send('Runtime.evaluate', { expression: expr, returnByValue: true, awaitPromise: true })).result;
      if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text);
      return r.result.value;
    };
    const until = async (expr, ms = 15000) => { const t = Date.now(); while (Date.now() - t < ms) { if (await ev(`!!(${expr})`)) return true; await sleep(100); } return false; };
    const fit = async (height, width = WIDTH) => send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 1, mobile: false });
    // a real key sets the keyboard modality, so each focus the measure makes
    // matches :focus-visible as it would from Tab; a dropped press never reaches the page
    let dropped = 0;
    const tab = async () => {
      if (dropped < DROP_KEYS) { dropped += 1; return; }
      await send('Input.dispatchKeyEvent', { type: 'rawKeyDown', key: 'Tab', code: 'Tab', windowsVirtualKeyCode: 9 });
      await send('Input.dispatchKeyEvent', { type: 'keyUp', key: 'Tab', code: 'Tab', windowsVirtualKeyCode: 9 });
    };
    // the scheme is the app's own stored choice (dark unless light was picked), read at boot: load the app once so the origin holds it
    await send('Page.navigate', { url: base + '/' });
    await until(`document.querySelector('.top')`);
    for (const v of VIEWS) {
      if (ONLY && !ONLY.includes(v.view)) continue;
      for (const scheme of ['light', 'dark']) {
        await fit(v.height ?? 1000, v.width ?? WIDTH);
        await ev(`localStorage.setItem('cel-dash-scheme', '${scheme}')`);
        await send('Page.navigate', { url: base + v.path });
        if (!(await until(v.ready))) { out.views.push({ view: v.view, scheme, error: 'never drawn' }); continue; }
        if (v.open) {
          await ev(v.open);
          if (!(await until(v.opened))) { out.views.push({ view: v.view, scheme, error: 'never opened' }); continue; }
        }
        await sleep(700);
        // read before the page is stretched to its full height, so the pane and the list are as a user sees them
        const render = await ev(`({ feedAt: window.__feedAt ?? null, rowsAt: window.__rowsAt ?? null })`);
        const layout = v.layout ? await ev(skillsLayout(loadedByName())) : undefined;
        const geometry = v.geometry ? await ev(GEOM) : undefined;
        const botsFit = v.botsFit ? await ev(BOTS_FIT) : undefined;
        const { height } = (await send('Page.getLayoutMetrics')).result.cssContentSize;
        await fit(Math.min(Math.ceil(height), 8000), v.width ?? WIDTH);
        await sleep(300);
        if (shotDir) {
          const r = await send('Page.captureScreenshot', { format: 'png' });
          writeFileSync(join(shotDir, `app-${v.view}-${scheme}.png`), Buffer.from(r.result.data, 'base64'));
        }
        // the focus reads need keyboard-focus modality: presses Tab until a script focus in the view matches :focus-visible, or the view is refused
        dropped = 0;
        const { presses, probe } = await keyboardMode(ev, tab, { scope: v.scope });
        if (presses) out.views.push({ view: v.view, scheme, render, keyboard: presses, probe, ...(await measure(ev, { scope: v.scope })), ...(layout === undefined ? {} : { layout }), ...(geometry === undefined ? {} : { geometry }), ...(botsFit === undefined ? {} : { botsFit }) });
        else out.views.push({ view: v.view, scheme, error: 'keyboard mode not set' });
        // the board choice is remembered; each view starts from the default
        await ev('localStorage.clear()');
      }
    }
  } finally { chrome.kill('SIGKILL'); }
  console.log(JSON.stringify(out));
};
main().catch((e) => { console.log(JSON.stringify({ errors: [String(e && e.stack || e)] })); process.exitCode = 1; });
