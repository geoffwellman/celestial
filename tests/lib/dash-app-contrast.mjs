// Every screen of the dashboard app in a real headless browser, in light and
// dark, measured by tests/lib/dash-contrast.mjs: text, control edges, focus
// indicators, state fills and graphics, each against what is painted behind.
//
//   node dash-app-contrast.mjs <base-url> <fixture-dir> [shot-dir]
// CONTRAST_ONLY=<view>[,<view>] measures just those views (the shell suite uses
// it to check one view's layout without the whole pass).
//
// The page is served by the real dash server; every /api/ request it makes is
// answered from <fixture-dir>/<name>.json (as tests/lib/dash-app-browser.mjs
// does). Each view - a screen, or a screen with its board, drawer, run, tab
// open - is laid out at 1440 wide with its whole height in the window, so
// nothing measured is off screen. Prints one JSON object: {views: [{view,
// scheme, text, edges, focus, states, graphics, unseen}], errors}. With a
// shot dir, app-<view>-<scheme>.png of each, the whole page.
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { findChrome, launchChrome } from './dash-browser.mjs';
import { measure } from './dash-contrast.mjs';

const [base, fixDir, shotDir] = process.argv.slice(2);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const WIDTH = 1440;


const drawer = `document.querySelector('[data-slot=drawer-content][data-open]')`;
// the Skills list's visible box and its open skill's pane, read in the browser: the pane never covers the list, and it paints its own surface
const SKILLS_LAYOUT = `(() => { const box = (e) => e.getBoundingClientRect(); const pane = document.querySelector('.sk-detail'), list = document.querySelector('.sk-list'), table = document.querySelector('table[aria-label=Skills]'); if (!pane || !list || !table) return null; const p = box(pane), l = box(list), t = box(table); const clips = getComputedStyle(list).overflowX !== 'visible'; const s = clips ? { left: Math.max(t.left, l.left), right: Math.min(t.right, l.right), top: Math.max(t.top, l.top), bottom: Math.min(t.bottom, l.bottom) } : { left: t.left, right: t.right, top: t.top, bottom: t.bottom }; const rows = [...document.querySelectorAll('.sk-list tbody tr')].map((r) => { const c = r.children; const clamp = r.querySelector('.sk-clamp'); const btn = c[1].querySelector('button'); return { height: box(r).height, checkWidth: box(c[0]).width, nameWidth: box(c[1]).width, nameBtnWidth: box(btn).width, descWidth: box(c[2]).width, clampHeight: clamp ? box(clamp).height : 0 }; }); return { viewport: innerWidth, pane: { left: p.left, right: p.right, top: p.top, bottom: p.bottom }, list: { left: l.left, right: l.right, top: l.top, bottom: l.bottom }, listWidth: l.width, listClientWidth: list.clientWidth, tableWidth: t.width, tableFitsList: t.width <= list.clientWidth + 1, shownTable: s, overlap: s.left < p.right && s.right > p.left && s.top < p.bottom && s.bottom > p.top, paneBackground: getComputedStyle(pane).backgroundColor, listOverflowX: getComputedStyle(list).overflowX, rows }; })()`;
// the Skills layout views at each width; the open skill is scrolled into view first
const skillsOpen = (width, height) => ({ view: `skills-open-${width}`, path: '/skills', width, height,
  ready: `document.querySelector('table[aria-label=Skills] tbody th button')`,
  open: `(() => { window.scrollTo(0, document.body.scrollHeight); const b = [...document.querySelectorAll('table[aria-label=Skills] tbody th button')].find((x) => x.textContent === 'widget-review'); b.scrollIntoView({ block: 'center' }); b.click(); })()`,
  opened: `document.querySelector('[aria-label="SKILL.md text"]')`, layout: true });
// the first draw of the rows after the feed's JSON arrives: performance.now at each (headless Chrome)
const RENDER_HOOK = `(() => { window.__feedAt = null; window.__rowsAt = null; const f = window.fetch.bind(window); window.fetch = (input, init) => f(input, init).then((r) => { if (String(input).endsWith('/api/v2/skills') && window.__feedAt === null) r.clone().json().then(() => { window.__feedAt = performance.now(); }); return r; }); let n = 0; const look = () => { if (document.querySelector('table[aria-label=Skills] tbody tr')) requestAnimationFrame(() => { window.__rowsAt = performance.now(); }); else if (++n < 6000) requestAnimationFrame(look); }; document.addEventListener('DOMContentLoaded', look); })()`;
// CONTRAST_ONLY names the views to measure; unset, every view is measured
const ONLY = process.env.CONTRAST_ONLY ? process.env.CONTRAST_ONLY.split(',') : null;
// path, what shows it is drawn, what to do first, what to measure
const VIEWS = [
  { view: 'home', path: '/', ready: `document.querySelector('section[aria-labelledby=products-h] tbody tr')` },
  { view: 'decisions', path: '/decisions', ready: `document.querySelector('[role=listbox] [role=option]')` },
  { view: 'decisions-board', path: '/decisions', ready: `document.querySelector('[role=listbox] [role=option]')`,
    open: `[...document.querySelectorAll('[role=radio]')].find((r) => r.textContent === 'Board').click()`, opened: `document.querySelector('.board .column')` },
  { view: 'backlog', path: '/backlog', ready: `document.querySelector('.bl-items tbody th button')` },
  { view: 'backlog-drawer', path: '/backlog', ready: `document.querySelector('.bl-items tbody th button')`,
    open: `document.querySelector('.bl-items tbody th button').click()`, opened: drawer, scope: '[data-slot=drawer-content][data-open]' },
  { view: 'risk', path: '/risk', ready: `document.querySelector('table[aria-labelledby=ck-calls-h] tbody th button')` },
  { view: 'risk-drawer', path: '/risk', ready: `document.querySelector('table[aria-labelledby=ck-calls-h] tbody th button')`,
    open: `[...document.querySelectorAll('table[aria-labelledby=ck-calls-h] tbody th button')].find((b) => b.textContent === 'widget#421').click()`,
    opened: drawer, scope: '[data-slot=drawer-content][data-open]' },
  { view: 'runs', path: '/runs', ready: `document.querySelector('table[aria-label=Runs] tbody th a')` },
  { view: 'run', path: '/runs', ready: `document.querySelector('table[aria-label=Runs] tbody th a')`,
    open: `document.querySelector('table[aria-label=Runs] tbody th a').click()`, opened: `document.querySelector('table[aria-label="review takes"]')` },
  { view: 'pipeline', path: '/pipelines', ready: `document.querySelector('[role=tabpanel] [role=option]')` },
  { view: 'pipeline-yaml', path: '/pipelines', ready: `document.querySelector('[role=tab]')`,
    open: `[...document.querySelectorAll('[role=tab]')].find((t) => t.textContent === 'YAML').click()`, opened: `document.querySelector('[role=tabpanel] textarea')` },
  { view: 'pipeline-canvas', path: '/pipelines', ready: `document.querySelector('[role=tab]')`,
    open: `[...document.querySelectorAll('[role=tab]')].find((t) => t.textContent === 'Canvas').click()`, opened: `document.querySelector('[data-slot=pipeline-canvas-item]')` },
  { view: 'accounts', path: '/accounts', ready: `document.querySelector('.ac-pool')` },
  { view: 'accounts-apply', path: '/accounts', ready: `document.querySelector('.ac-pool')`,
    open: `[...document.querySelectorAll('.ac-actions button')].find((b) => b.textContent === 'Apply').click()`,
    opened: `document.querySelector('[role=alertdialog]')`, scope: '[role=alertdialog]' },
  { view: 'skills', path: '/skills', width: 1512, height: 900, ready: `document.querySelector('table[aria-label=Skills] tbody th button')` },
  { view: 'skills-open', path: '/skills', ready: `document.querySelector('table[aria-label=Skills] tbody th button')`,
    open: `[...document.querySelectorAll('table[aria-label=Skills] tbody th button')].find((b) => b.textContent === 'widget-review').click()`, opened: `document.querySelector('[aria-label="SKILL.md text"]')` },
  skillsOpen(1365, 768),
  skillsOpen(1512, 900),
  skillsOpen(1920, 1080),
  { view: 'skills-add', path: '/skills', ready: `document.querySelector('table[aria-label=Skills] tbody th button')`,
    open: `[...document.querySelectorAll('button')].find((b) => b.textContent === 'Add a skill').click()`,
    opened: `document.querySelector('[role=dialog]')`, scope: '[role=dialog]' },
  { view: 'talk', path: '/talk', ready: `document.querySelector('[data-slot=segmented-control]')` },
];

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
    await send('Page.addScriptToEvaluateOnNewDocument', { source: RENDER_HOOK });
    const ev = async (expr) => {
      const r = (await send('Runtime.evaluate', { expression: expr, returnByValue: true, awaitPromise: true })).result;
      if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text);
      return r.result.value;
    };
    const until = async (expr, ms = 15000) => { const t = Date.now(); while (Date.now() - t < ms) { if (await ev(`!!(${expr})`)) return true; await sleep(100); } return false; };
    const fit = async (height, width = WIDTH) => send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 1, mobile: false });
    // a real key sets the keyboard modality, so each focus the measure makes
    // matches :focus-visible as it would from Tab
    const tab = async () => {
      await send('Input.dispatchKeyEvent', { type: 'rawKeyDown', key: 'Tab', code: 'Tab', windowsVirtualKeyCode: 9 });
      await send('Input.dispatchKeyEvent', { type: 'keyUp', key: 'Tab', code: 'Tab', windowsVirtualKeyCode: 9 });
    };
    for (const v of VIEWS) {
      if (ONLY && !ONLY.includes(v.view)) continue;
      for (const scheme of ['light', 'dark']) {
        await fit(v.height ?? 1000, v.width ?? WIDTH);
        await send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: scheme }] });
        await send('Page.navigate', { url: base + v.path });
        if (!(await until(v.ready))) { out.views.push({ view: v.view, scheme, error: 'never drawn' }); continue; }
        if (v.open) {
          await ev(v.open);
          if (!(await until(v.opened))) { out.views.push({ view: v.view, scheme, error: 'never opened' }); continue; }
        }
        await sleep(700);
        // read before the page is stretched to its full height, so the pane and the list are as a user sees them
        const render = await ev(`({ feedAt: window.__feedAt ?? null, rowsAt: window.__rowsAt ?? null })`);
        const layout = v.layout ? await ev(SKILLS_LAYOUT) : undefined;
        const { height } = (await send('Page.getLayoutMetrics')).result.cssContentSize;
        await fit(Math.min(Math.ceil(height), 8000), v.width ?? WIDTH);
        await sleep(300);
        if (shotDir) {
          const r = await send('Page.captureScreenshot', { format: 'png' });
          writeFileSync(join(shotDir, `app-${v.view}-${scheme}.png`), Buffer.from(r.result.data, 'base64'));
        }
        await tab();
        out.views.push({ view: v.view, scheme, render, ...(await measure(ev, { scope: v.scope })), ...(layout === undefined ? {} : { layout }) });
        // the board choice is remembered; each view starts from the default
        await ev('localStorage.clear()');
      }
    }
  } finally { chrome.kill('SIGKILL'); }
  console.log(JSON.stringify(out));
};
main().catch((e) => { console.log(JSON.stringify({ errors: [String(e && e.stack || e)] })); process.exitCode = 1; });
