// Every route of the dashboard app at a phone's width, in a real headless browser: does the page scroll sideways?
//
//   node dash-app-phone.mjs <base-url> <fixture-dir> <base-fixture-dir>
//
// The rail's screens, Bots under Agents and Settings, each Settings page, each product tab, and the PR page. Each
// route is laid out at 360 and at 375 wide and read once drawn: the document's scroll width against the window's
// width. A route that scrolls sideways is named with its widest element outside any scroll box, so the failure says
// which thing to fix. The page is served by the real dash server; every /api/ request is answered from
// <fixture-dir>, or from <base-fixture-dir> where it has no file of that name.
// Prints one JSON object: {results: [{route, width, vw, doc, over, right, widest}], errors}.
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { findChrome, launchChrome } from './dash-browser.mjs';
import { riskAnswer } from './dash-risk-answer.mjs';
import { backlogAnswer } from './dash-backlog-answer.mjs';

const [base, ...fixDirs] = process.argv.slice(2);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const WIDTHS = [360, 375];
const SHOT_ROUTES = ['/runs', '/accounts', '/skills', '/hosts', '/talk', '/settings?page=Bots'];
// what a route is judged on must be there: an empty page is never too wide
const DRAWN = {
  '/runs': '.run-table tbody tr', '/accounts': 'table[aria-label="Accounts"] tbody tr', '/hosts': '#hosts-week-h ~ table tbody tr',
  '/skills': '.sk-kinds [role="radio"]', '/talk': '.tk-voice [data-slot="segmented-control-item"]',
};
const SETTINGS_PAGES = ['All settings', 'Unused settings', 'Shortcuts', 'Skills', 'Appearance', 'Models & roles', 'Shared agents', 'Bots'];
const PRODUCT = encodeURIComponent('alpha/widget');
const ROUTES = [
  '/', '/runs', '/inbox', '/activity', '/backlog', '/pulls', '/risk', '/accounts', '/hosts', '/skills', '/agents', '/settings', '/subagents', '/talk',
  ...SETTINGS_PAGES.map((p) => `/settings?page=${encodeURIComponent(p)}`),
  ...['overview', 'backlog', 'runs', 'pulls', 'agents', 'pipeline', 'settings'].map((t) => `/product?product=${PRODUCT}&tab=${t}`),
  '/pr?pr=alpha%2Fwidget%238',
];

// the widest element a user can see that no scroll box holds: its position, and what it is
const WIDEST = `(() => {
  let widest = null, best = -1;
  for (const e of document.querySelectorAll('body *')) {
    if (e.closest('.table-scroll,[data-scroll-box]')) continue;
    const r = e.getBoundingClientRect();
    if (r.width === 0 || r.height === 0) continue;
    // the deepest element at the furthest edge: an ancestor shares its child's edge, so the last one to reach it is named
    if (r.right >= best) { best = r.right; widest = e; }
  }
  const text = widest ? (widest.textContent || '').trim().replace(/\\s+/g, ' ').slice(0, 40) : '';
  const named = widest ? widest.tagName.toLowerCase() + (typeof widest.className === 'string' && widest.className ? '.' + widest.className.split(' ').join('.') : '') + (widest.getAttribute('aria-label') ? '[' + widest.getAttribute('aria-label') + ']' : '') + (text ? ' "' + text + '"' : '') : null;
  // the runs list stacks: a cell of it cut off, inside its scroll box or its own edge, hides what the page is read for
  const runs = document.querySelector('.run-table');
  const cut = runs ? [runs.closest('.table-scroll'), ...runs.querySelectorAll('td, .said, .status')].filter((e) => e && e.scrollWidth > e.clientWidth + 1 && getComputedStyle(e).display !== 'inline').map((e) => e.className || e.tagName) : [];
  return { cut: cut.slice(0, 3), vw: innerWidth, doc: document.documentElement.scrollWidth, right: Math.round(best), widest: named };
})()`;

// the rail's tables and boxes, and what each route's own table is: the Recurring jobs' table, a product's runs, an account row
async function main() {
  const bin = process.env.CEL_TEST_CHROME || findChrome();
  if (!bin) { console.log(JSON.stringify({ skip: 'no headless chrome on this box' })); return; }
  const { chrome, port } = await launchChrome(bin, ['--window-size=360,900']);
  const out = { results: [], errors: [] };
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
      if (d.method === 'Fetch.requestPaused') {
        const { requestId, request } = d.params;
        const url = new URL(request.url);
        const name = url.pathname.replace(/^\/api\/(v2\/)?/, '');
        const st = url.searchParams.get('state');
        const read = (n) => readFileSync(fixDirs.map((d) => join(d, n + '.json')).find(existsSync), 'utf8');
        let body = null;
        try { body = backlogAnswer(name, request.url, read) ?? riskAnswer(name === 'pulls' && st && st !== 'open' ? `pulls-${st}` : name, request.url, read); } catch { /* 404 */ }
        await send('Fetch.fulfillRequest', { requestId, responseCode: body === null ? 404 : 200,
          responseHeaders: [{ name: 'content-type', value: 'application/json' }], body: Buffer.from(body ?? '{}').toString('base64') });
      }
    };
    await send('Fetch.enable', { patterns: [{ urlPattern: '*/api/*', requestStage: 'Request' }] });
    await send('Page.enable'); await send('Runtime.enable');
    const ev = async (expr) => {
      const r = (await send('Runtime.evaluate', { expression: expr, returnByValue: true, awaitPromise: true })).result;
      if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text);
      return r.result.value;
    };
    const until = async (expr, ms = 15000) => { const t = Date.now(); while (Date.now() - t < ms) { if (await ev(`!!(${expr})`)) return true; await sleep(100); } return false; };
    await send('Page.navigate', { url: base + '/' });
    await until(`document.querySelector('.top')`);
    await ev(`localStorage.setItem('cel-dash-scheme', 'light')`);
    for (const route of ROUTES) {
      for (const width of WIDTHS) {
        // a plain viewport of the width asked for: a mobile emulation would widen its layout viewport to fit an overflow and hide it
        await send('Emulation.setDeviceMetricsOverride', { width, height: 900, deviceScaleFactor: 1, mobile: false });
        await send('Page.navigate', { url: base + route });
        if (!(await until(`document.querySelector('main')`))) { out.results.push({ route, width, error: 'never drawn' }); continue; }
        await until(`document.querySelector('main h1, main h2')`);
        if (DRAWN[route] && !(await until(`document.querySelector(${JSON.stringify(DRAWN[route])})`))) { out.results.push({ route, width, error: `nothing at ${DRAWN[route]}` }); continue; }
        await sleep(900);
        const m = await ev(WIDEST);
        out.results.push({ route, width, doc: m.doc, over: m.doc > width || m.cut.length > 0, cut: m.cut, right: m.right, widest: m.widest });
        // SHOT_DIR (set by hand, for the before and after pictures): the whole page at this width, for the routes SHOT_ROUTES names
        if (process.env.SHOT_DIR && width === 360 && SHOT_ROUTES.includes(route)) {
          const { height } = (await send('Page.getLayoutMetrics')).result.cssContentSize;
          const r = await send('Page.captureScreenshot', { format: 'png', captureBeyondViewport: true, clip: { x: 0, y: 0, width: 360, height: Math.min(Math.ceil(height), 4000), scale: 1 } });
          writeFileSync(join(process.env.SHOT_DIR, `${process.env.SHOT_TAG || 'shot'}-${route.split('?')[0].slice(1) || 'home'}-360.png`), Buffer.from(r.result.data, 'base64'));
        }
      }
    }
  } finally { chrome.kill('SIGKILL'); }
  console.log(JSON.stringify(out));
}
main().catch((e) => { console.log(JSON.stringify({ errors: [String(e && e.stack || e)] })); process.exitCode = 1; });
