// Measure every screen and button of the dashboard app (tools/dash/app) in a
// real headless browser, at desktop and phone widths.
//
//   node tests/lib/dash-speed.mjs <base-url> [--reps N] [--widths desktop,phone]
//        [--only screens,nav,buttons] [--json FILE] [--budget FILE]
//
// Point it at a SCRATCH dashboard: the buttons write (answer a decision, start
// a run, save a pool), so the server behind <base-url> must answer those
// writes from fixtures. The script refuses the live dashboard's port.
//
// What is timed, all on the page's own clock (performance.now() since the
// navigation or the click):
//   screen  cold: a new document (a bookmark); first = its data is on screen,
//           complete = data on screen, nothing still reading, no request
//           pending, and the page quiet for 300 ms.
//   nav     a click on the sidebar link from the Factory screen, same marks.
//   button  pressed on a settled cold load of its screen. visible = the first
//           DOM change after the press; shown = the screen in its final state;
//           request = the page's own request for it (method, url, start, end,
//           status); confirmed = the later of the request's end and shown.
// The page's fetch is wrapped (TRACKER) so the waterfall is what the page asked
// for and when each answer landed. Each measured run is a new document, so no
// run inherits another's state; the browser profile is new for each width.

import { readFileSync, writeFileSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { findChrome, launchChrome } from './dash-browser.mjs';

const LIVE_PORT = 7770;
const WIDTHS = {
  desktop: { width: 1280, height: 800, deviceScaleFactor: 1, mobile: false },
  phone: { width: 390, height: 844, deviceScaleFactor: 3, mobile: true },
};
const SCREEN_CAP_MS = 30000;
const ACTION_CAP_MS = 20000;

// The screens, by route. `first` is data on screen (not a heading, not the
// reading text); the landmarks are the app's own, as its tests name them.
export const SCREENS = {
  '/': { name: 'Factory', first: "!!document.querySelector('section[aria-labelledby=products-h] tbody tr')" },
  '/pipelines': { name: 'Pipelines', first: "!!document.querySelector('section[aria-labelledby=pipe-step-h]')" },
  '/runs': { name: 'Runs', first: "!!document.querySelector('table[aria-label=Runs]') || /No runs yet|No product here has a pipeline yet/.test(document.querySelector('#main')?.innerText || '')" },
  '/decisions': { name: 'Decisions', first: "!!document.querySelector('section[aria-label=\"Selected decision\"] h2') || /Nothing is waiting on you/.test(document.querySelector('#main')?.innerText || '')" },
  '/backlog': { name: 'Backlog', first: "!!document.querySelector('section[aria-labelledby^=bl-h-]') || /No product here has a backlog yet/.test(document.querySelector('#main')?.innerText || '')" },
  '/risk': { name: 'Risk checkpoint', first: "!!document.querySelector('table[aria-labelledby=ck-calls-h] tbody tr') || /Couldn't read|No calls|nothing to show/i.test(document.querySelector('#main')?.innerText || '')" },
  '/accounts': { name: 'Accounts', first: "!!document.querySelector('section[aria-label^=\"Pool \"]')" },
  '/skills': { name: 'Skills', first: "/installed skills/.test(document.querySelector('section[aria-label=\"Skills list\"]')?.innerText || '')" },
  '/talk': { name: 'Talk', first: "/USD/.test(document.querySelector('section[aria-labelledby=tk-budget-h]')?.innerText || '')" },
};
const NAV = ['Pipelines', 'Runs', 'Decisions', 'Backlog', 'Risk checkpoint', 'Accounts', 'Skills', 'Talk'];
// the rail's own words for a screen's link (rail.tsx): Decisions is "Inbox", Risk checkpoint is "Risk"
const NAV_LINK = { Decisions: 'Inbox', 'Risk checkpoint': 'Risk' };

// Runs in every page before its own script: wraps fetch (the page's requests,
// timed), keeps the last DOM change, and holds the helpers the actions use.
const TRACKER = `(() => {
  const net = { pending: 0, log: [] };
  const f = window.fetch.bind(window);
  window.__net = net;
  window.__doc = Math.random();
  window.fetch = (input, init = {}) => {
    const url = typeof input === 'string' ? input : input.url;
    const rec = { url: url.replace(location.origin, ''), method: (init.method || 'GET').toUpperCase(), start: performance.now(), end: null, status: null };
    net.log.push(rec); net.pending++;
    return f(input, init).then((r) => { rec.end = performance.now(); rec.status = r.status; net.pending--; return r; },
      (e) => { rec.end = performance.now(); rec.status = 'error'; net.pending--; throw e; });
  };
  window.__last = 0;
  new MutationObserver(() => { window.__last = performance.now(); })
    .observe(document, { subtree: true, childList: true, attributes: true, characterData: true });
  window.__find = (text, root = document) => !root ? null :
    [...root.querySelectorAll('button, [role=radio], [role=tab], [role=switch], a')].find((e) => e.textContent.trim() === text) || null;
  window.__findRe = (re, root = document) =>
    [...root.querySelectorAll('button')].find((e) => re.test(e.textContent.trim())) || null;
})();`;

// Waits for the screen's first content, then for it to settle. Runs in the page.
const SETTLE = (first) => `(() => {
  window.__t = { first: null, complete: null };
  const busy = /still reading|reading [^.\\n]*again|loading/i;
  const tick = () => {
    const main = document.querySelector('#main') || document.body;
    if (window.__t.first === null && (${first})) window.__t.first = performance.now();
    if (window.__t.first !== null && window.__net.pending === 0 && !busy.test(main.innerText)
        && performance.now() - window.__last >= 300) window.__t.complete = performance.now();
    if (window.__t.complete === null) setTimeout(tick, 20);
  };
  tick();
})()`;

// The app's own button presses. Each action names what to press (`act`: JS
// that presses and returns the press time, or null when there is nothing to
// press), the request it makes (`req`, a method and a url part, or null), and
// `done`: when the screen shows the press's result. `kind` says what counts as
// confirmed: client (the screen itself changed), or a request's answer.
export const ACTIONS = [
  { id: 'factory.agents-long-lived', screen: '/', kind: 'client', req: null,
    act: `const g = document.querySelector('[aria-label="Show agents"]'); const el = window.__find('Long-lived', g);
      if (!el) return null; const t0 = performance.now(); el.click(); return t0;`,
    done: `(() => { const el = window.__find('Long-lived', document.querySelector('[aria-label="Show agents"]'));
      return !!el && (el.getAttribute('aria-checked') === 'true' || el.getAttribute('data-state') === 'checked'); })()` },
  { id: 'factory.see-decisions-link', screen: '/', kind: 'client', req: null,
    act: `const el = window.__find('See what needs you'); if (!el) return null; const t0 = performance.now(); el.click(); return t0;`,
    done: "location.pathname === '/decisions'" },
  { id: 'decisions.choose', screen: '/decisions', kind: 'write', req: { method: 'POST', url: '/api/decide' },
    act: `const card = () => document.querySelector('section[aria-label="Selected decision"]');
      for (let i = 0; i < 6 && !window.__find('Choose this', card()); i++) { const n = window.__find('Next', card()); if (!n) break; n.click(); await new Promise((r) => setTimeout(r, 200)); }
      const el = window.__find('Choose this', card()); if (!el || el.disabled) return null;
      window.__title0 = card()?.querySelector('h2')?.textContent; const t0 = performance.now(); el.click(); return t0;`,
    done: "(document.querySelector('section[aria-label=\"Selected decision\"] h2')?.textContent ?? '') !== window.__title0" },
  { id: 'decisions.no-longer-needed', screen: '/decisions', kind: 'write', req: { method: 'POST', url: '/api/decide' },
    act: `const card = () => document.querySelector('section[aria-label="Selected decision"]');
      for (let i = 0; i < 6 && !window.__find('No longer needed', card()); i++) { const n = window.__find('Next', card()); if (!n) break; n.click(); await new Promise((r) => setTimeout(r, 200)); }
      const el = window.__find('No longer needed', card()); if (!el || el.disabled) return null;
      window.__title0 = card()?.querySelector('h2')?.textContent; const t0 = performance.now(); el.click(); return t0;`,
    done: "(document.querySelector('section[aria-label=\"Selected decision\"] h2')?.textContent ?? '') !== window.__title0" },
  { id: 'decisions.next', screen: '/decisions', kind: 'client', req: null,
    act: `const card = document.querySelector('section[aria-label="Selected decision"]'); window.__title0 = card?.querySelector('h2')?.textContent;
      const el = window.__find('Next', card); if (!el) return null; const t0 = performance.now(); el.click(); return t0;`,
    done: "(document.querySelector('section[aria-label=\"Selected decision\"] h2')?.textContent ?? '') !== window.__title0" },
  { id: 'backlog.search', screen: '/backlog', kind: 'read', req: { method: 'GET', url: '/api/v2/backlog/search' },
    act: `const input = document.querySelector('#bl-q'); if (!input) return null;
      const set = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set; set.call(input, 'magic' + Math.random().toString(36).slice(2, 8));
      input.dispatchEvent(new Event('input', { bubbles: true })); await new Promise((r) => setTimeout(r, 50));
      const t0 = performance.now(); input.form.requestSubmit(); return t0;`,
    done: 'true' },
  { id: 'pipelines.validate', screen: '/pipelines', kind: 'read', req: { method: 'POST', url: '/api/v2/pipeline/check' },
    act: `const el = window.__find('Validate', document.querySelector('#main')); if (!el) return null; const t0 = performance.now(); el.click(); return t0;`,
    done: 'true' },
  { id: 'pipelines.start-run', screen: '/pipelines', kind: 'write', req: { method: 'POST', url: '/api/v2/pipeline/start' },
    act: `const box = document.querySelector('textarea[placeholder^="What the run"]'); if (!box) return null;
      const set = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value').set; set.call(box, 'measurement ask, not run');
      box.dispatchEvent(new Event('input', { bubbles: true })); await new Promise((r) => setTimeout(r, 50));
      const el = window.__find('Start run', document.querySelector('#main')); if (!el || el.disabled) return null;
      const t0 = performance.now(); el.click(); return t0;`,
    done: 'true' },
  { id: 'pipelines.yaml-tab', screen: '/pipelines', kind: 'client', req: null,
    act: `const el = window.__find('YAML', document.querySelector('#main')); if (!el) return null; const t0 = performance.now(); el.click(); return t0;`,
    done: "window.__find('YAML', document.querySelector('#main'))?.getAttribute('aria-selected') === 'true'" },
  { id: 'runs.open-run', screen: '/runs', kind: 'read', req: { method: 'GET', url: '/api/v2/run?' },
    act: `const el = document.querySelector('table[aria-label=Runs] tbody th a'); if (!el) return null; const t0 = performance.now(); el.click(); return t0;`,
    done: "!!document.querySelector('[aria-label^=\"Steps of run\"]')" },
  { id: 'runs.step-tab', screen: '/runs', kind: 'client', req: null, pre: `document.querySelector('table[aria-label=Runs] tbody th a')?.click();`,
    act: `for (let i = 0; i < 60 && !document.querySelector('[aria-label^="Steps of run"] [role=tab]'); i++) await new Promise((r) => setTimeout(r, 100));
      await new Promise((r) => setTimeout(r, 600));
      const tabs = [...document.querySelectorAll('[aria-label^="Steps of run"] [role=tab]')];
      const el = tabs.find((t) => t.getAttribute('aria-selected') !== 'true'); if (!el) return null; window.__tab = el.textContent.trim(); const t0 = performance.now(); el.click(); return t0;`,
    done: "[...document.querySelectorAll('[aria-label^=\"Steps of run\"] [role=tab]')].find((t) => t.textContent.trim() === window.__tab)?.getAttribute('aria-selected') === 'true'" },
  { id: 'risk.show-more', screen: '/risk', kind: 'client', req: null,
    act: `const count = () => document.querySelectorAll('table[aria-labelledby=ck-calls-h] tbody tr').length; window.__n0 = count();
      const el = window.__findRe(/^Show \\d+ more$/); if (!el) return null; const t0 = performance.now(); el.click(); return t0;`,
    done: "document.querySelectorAll('table[aria-labelledby=ck-calls-h] tbody tr').length > window.__n0" },
  { id: 'risk.open-call', screen: '/risk', kind: 'client', req: null,
    act: `const el = document.querySelector('table[aria-labelledby=ck-calls-h] tbody th button'); if (!el) return null; const t0 = performance.now(); el.click(); return t0;`,
    done: "!!document.querySelector('[data-slot=drawer-content][data-open]')" },
  { id: 'accounts.apply', screen: '/accounts', kind: 'write', req: { method: 'POST', url: '/api/v2/accounts/apply' },
    act: `const el = window.__find('Apply', document.querySelector('.ac-actions')); if (!el || el.getAttribute('aria-disabled') === 'true') return null;
      const t0 = performance.now(); el.click();
      for (let i = 0; i < 50 && !document.querySelector('[role=alertdialog] [data-variant=solid]'); i++) await new Promise((r) => setTimeout(r, 20));
      const ok = document.querySelector('[role=alertdialog] [data-variant=solid]'); if (!ok) return null; ok.click(); return t0;`,
    done: 'true' },
  { id: 'skills.open-skill', screen: '/skills', kind: 'read', req: { method: 'GET', url: '/api/v2/skill?' },
    act: `const el = document.querySelector('.sk-open'); if (!el) return null; const t0 = performance.now(); el.click(); return t0;`,
    done: "!!document.querySelector('.sk-open[aria-current=true]')" },
  { id: 'skills.set-switch', screen: '/skills', kind: 'write', req: { method: 'POST', url: '/api/v2/skills/set-' },
    act: `const el = document.querySelector('.sk-sets [role=switch]'); if (!el) return null; const t0 = performance.now(); el.click(); return t0;`,
    done: 'true' },
];

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const median = (xs) => {
  const s = xs.filter((x) => typeof x === 'number').sort((a, b) => a - b);
  if (!s.length) return null;
  const m = s.length >> 1;
  return Math.round(s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2);
};
const loadavg = () => readFileSync('/proc/loadavg', 'utf8').split(' ').slice(0, 3).join(' ');

// One Chrome per width, one CDP connection, one page: every measured run is a
// navigation (a new document) or a click on the page as it stands.
const openBrowser = async (width) => {
  const bin = process.env.CEL_TEST_CHROME || findChrome();
  if (!bin) throw new Error('no headless Chrome on this box (set CEL_TEST_CHROME)');
  const { chrome, prof, port } = await launchChrome(bin, [`--window-size=${WIDTHS[width].width},${WIDTHS[width].height}`]);
  const page = (await (await fetch(`http://127.0.0.1:${port}/json/list`)).json()).find((t) => t.type === 'page');
  const ws = new WebSocket(page.webSocketDebuggerUrl);
  await new Promise((r, j) => { ws.onopen = r; ws.onerror = j; });
  let seq = 0;
  const waiting = new Map();
  ws.onmessage = (m) => { const d = JSON.parse(m.data); if (d.id && waiting.has(d.id)) { waiting.get(d.id)(d); waiting.delete(d.id); } };
  const send = (method, params = {}) => new Promise((r) => { const id = ++seq; waiting.set(id, r); ws.send(JSON.stringify({ id, method, params })); });
  const evaluate = async (expr) => {
    const r = await send('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true });
    if (r.result.exceptionDetails) throw new Error(JSON.stringify(r.result.exceptionDetails).slice(0, 300));
    return r.result.result.value;
  };
  await send('Page.enable');
  await send('Runtime.enable');
  await send('Page.addScriptToEvaluateOnNewDocument', { source: TRACKER });
  await send('Emulation.setDeviceMetricsOverride', { ...WIDTHS[width], screenWidth: WIDTHS[width].width, screenHeight: WIDTHS[width].height });
  const close = () => { try { ws.close(); } catch { /* closed */ } chrome.kill('SIGKILL'); };
  return { send, evaluate, close, prof, port, cleanup: () => { close(); } };
};

// A new document: the page's own script sets window.__doc, so its change says the
// page read here is the one just navigated to, not the one before.
const navigate = async (b, url) => {
  const before = await b.evaluate('window.__doc').catch(() => null);
  await b.send('Page.navigate', { url });
  for (let i = 0; i < 400; i++) {
    const now = await b.evaluate('window.__doc').catch(() => null);
    if (now !== null && now !== before) return;
    await sleep(25);
  }
  throw new Error(`no new document for ${url}`);
};

// A cold load: a new document for `route`, settled. Returns the marks and the
// waterfall of the page's requests.
const loadScreen = async (b, route, { settled = true } = {}) => {
  const screen = SCREENS[route];
  await navigate(b, `${b.base}${route}`);
  await b.evaluate(SETTLE(screen.first));
  const t0 = Date.now();
  let t = null;
  while (Date.now() - t0 < SCREEN_CAP_MS) {
    t = await b.evaluate('window.__t');
    if (t && (settled ? t.complete !== null : t.first !== null)) break;
    await sleep(50);
  }
  const waterfall = await b.evaluate('window.__net.log.map((r) => ({ ...r }))');
  return { first_ms: t ? round(t.first) : null, complete_ms: t && t.complete !== null ? round(t.complete) : null, waterfall };
};
const round = (x) => (x === null || x === undefined ? null : Math.round(x));

// A click from the sidebar: the Factory screen is open, the link is pressed.
const measureNav = async (b, label) => {
  await loadScreen(b, '/');
  const route = Object.keys(SCREENS).find((r) => SCREENS[r].name === label);
  const first = SCREENS[route].first;
  const t = await b.evaluate(`(() => { const el = [...document.querySelectorAll('nav a')].find((a) => a.textContent.trim().startsWith(${JSON.stringify(NAV_LINK[label] ?? label)})); if (!el) return null; window.__t0 = performance.now(); el.click(); return window.__t0; })()`);
  if (t === null) return { error: 'no link' };
  await b.evaluate(SETTLE(first));
  let r = null;
  const started = Date.now();
  while (Date.now() - started < SCREEN_CAP_MS) {
    r = await b.evaluate('window.__t');
    if (r && r.complete !== null) break;
    await sleep(50);
  }
  return { first_ms: r && r.first !== null ? round(r.first - t) : null, complete_ms: r && r.complete !== null ? round(r.complete - t) : null };
};

// A button press on a settled cold load of its screen. Returns the press
// timings and the page's request for it (or null when nothing was pressed).
const measureAction = async (b, action) => {
  await loadScreen(b, action.screen, { settled: false });
  await sleep(400);
  if (action.pre) { await b.evaluate(`(() => { ${action.pre} })()`); await sleep(400); }
  const from = await b.evaluate('window.__net.log.length');
  const pressed = await b.evaluate(`(async () => {
    window.__mutAt = null; window.__muts = []; window.__cf = null;
    window.__obs?.disconnect();
    window.__obs = new MutationObserver(() => { if (window.__muts.length < 4000) window.__muts.push(performance.now()); });
    window.__obs.observe(document.body, { subtree: true, childList: true, attributes: true, characterData: true });
    clearInterval(window.__cfTimer);
    window.__doneIf = () => { try { return !!(${action.done}); } catch (e) { return false; } };
    window.__cfTimer = setInterval(() => { if (window.__cf === null && window.__doneIf()) window.__cf = performance.now(); }, 10);
    const t0 = await (async () => { ${action.act} })();
    return t0;
  })()`);
  if (pressed === null || pressed === undefined) return { pressed: false };
  const started = Date.now();
  let res = null;
  while (Date.now() - started < ACTION_CAP_MS) {
    res = await b.evaluate(`({ muts: window.__muts, cf: window.__cf, log: window.__net.log.slice(${from}) })`);
    const hit = action.req ? res.log.find((r) => r.method === action.req.method && r.url.includes(action.req.url)) : null;
    const requestDone = action.req ? !!(hit && hit.end !== null) : true;
    const shownDone = action.kind === 'client' ? res.cf !== null : true;
    if (requestDone && shownDone && (res.cf !== null || action.kind !== 'client')) break;
    await sleep(20);
  }
  const hit = action.req ? res.log.find((r) => r.method === action.req.method && r.url.includes(action.req.url)) : null;
  const first = res.muts.find((m) => m >= pressed);
  const visible = first === undefined ? null : round(first - pressed);
  const shown = res.cf === null ? null : round(res.cf - pressed);
  const request = hit ? { method: hit.method, url: hit.url, status: hit.status, start_ms: round(hit.start - pressed), end_ms: hit.end === null ? null : round(hit.end - pressed) } : null;
  const ends = [shown, request && request.end_ms].filter((x) => x !== null && x !== undefined);
  return { pressed: true, visible_ms: visible, shown_ms: shown, request, confirmed_ms: ends.length ? Math.max(...ends) : null };
};

export const run = async (base, { reps = 3, widths = ['desktop', 'phone'], only = ['screens', 'nav', 'buttons'], ids = null, restart = null } = {}) => {
  const port = Number(new URL(base).port);
  if (port === LIVE_PORT) throw new Error(`refusing to measure port ${LIVE_PORT}: that is the owner's live dashboard`);
  const out = { base, started: new Date().toISOString(), reps, runs: [] };
  for (const width of widths) {
    const b = await openBrowser(width);
    b.base = base;
    try {
      // warm the assets once so the first measured run is not the download
      await b.send('Page.navigate', { url: `${base}/` });
      await sleep(2500);
      for (let rep = 1; rep <= reps; rep++) {
        if (only.includes('screens')) {
          for (const route of Object.keys(SCREENS)) {
            // a cold screen: the server is started again before it, so the first ask after a start is what is timed
            if (restart) restart();
            const r = await loadScreen(b, route);
            out.runs.push({ kind: 'screen', id: SCREENS[route].name, route, width, rep, cold: !!restart, load: loadavg(), ...r });
          }
        }
        if (only.includes('nav')) {
          for (const label of NAV) {
            const r = await measureNav(b, label);
            out.runs.push({ kind: 'nav', id: label, width, rep, load: loadavg(), ...r });
          }
        }
        if (only.includes('buttons')) {
          for (const action of ACTIONS.filter((a) => !ids || ids.includes(a.id))) {
            const r = await measureAction(b, action);
            out.runs.push({ kind: 'button', id: action.id, width, rep, load: loadavg(), ...r });
          }
        }
      }
    } finally {
      b.cleanup();
    }
  }
  out.finished = new Date().toISOString();
  return out;
};

// THE FIRST OPEN AFTER AN INSTALL: a server running `newRoot`'s build starts from the
// copies a server running `oldRoot`'s build saved (another build). The time from the
// navigation until Home's four counts all show, with the box at its usual load: nothing
// is quieted for this row. Each repetition restarts the old build, opens Home once (its
// answer is saved), restarts the new build and times the next open.
const COUNTS_SHOWN = `(() => { const v = [...document.querySelectorAll('section[aria-label=Summary] .big')].map((e) => e.textContent.trim()); return v.length === 4 && v.every((x) => x !== '' && x !== '…' && x !== '?'); })()`;
export const firstOpen = async (base, { reps = 3, serve, oldRoot, newRoot }) => {
  if (!serve || !oldRoot || !newRoot) throw new Error('first-open needs --serve SCRIPT, --from OLD_CHECKOUT and --root NEW_CHECKOUT');
  if (Number(new URL(base).port) === LIVE_PORT) throw new Error(`refusing to measure port ${LIVE_PORT}: that is the owner's live dashboard`);
  const restartTo = (root) => execFileSync(serve, ['restart', root], { stdio: ['ignore', 'ignore', 'inherit'], timeout: 180000 });
  const b = await openBrowser('desktop');
  b.base = base;
  const runs = [];
  try {
    for (let rep = 1; rep <= reps; rep++) {
      restartTo(oldRoot);
      await loadScreen(b, '/');
      restartTo(newRoot);
      const t0 = Date.now();
      await navigate(b, `${base}/`);
      let ms = null;
      while (Date.now() - t0 < SCREEN_CAP_MS) {
        if (await b.evaluate(COUNTS_SHOWN).catch(() => false)) { ms = Date.now() - t0; break; }
        await sleep(25);
      }
      runs.push({ kind: 'first-open', id: 'Home counts', width: 'desktop', rep, first_ms: ms, complete_ms: ms, from: oldRoot, root: newRoot, load: loadavg() });
    }
  } finally {
    b.cleanup();
  }
  return runs;
};

// The table: per measure and width, the median over the reps (and the largest).
export const table = (out) => {
  const rows = new Map();
  for (const r of out.runs) {
    const key = `${r.kind}|${r.id}`;
    if (!rows.has(key)) rows.set(key, { kind: r.kind, id: r.id, by: {} });
    const row = rows.get(key);
    const w = (row.by[r.width] ||= { first: [], complete: [], visible: [], confirmed: [], n: 0, errors: 0 });
    w.n++;
    if (r.kind === 'screen' || r.kind === 'nav' || r.kind === 'first-open') {
      w.first.push(r.first_ms); w.complete.push(r.complete_ms);
    } else if (r.pressed === false || r.error) {
      w.errors++;
    } else {
      w.visible.push(r.visible_ms); w.confirmed.push(r.confirmed_ms);
    }
  }
  const cell = (xs, cap, none = null) => {
    const m = median(xs);
    if (m === null) return none ?? (cap ? `>${cap / 1000}s` : 'n/a');
    return `${m} ms`;
  };
  const lines = ['| measure | width | n | first / visible | complete / confirmed |', '|---|---|---|---|---|'];
  for (const row of rows.values()) {
    for (const [width, w] of Object.entries(row.by)) {
      const a = row.kind === 'screen' || row.kind === 'nav' || row.kind === 'first-open' ? cell(w.first, SCREEN_CAP_MS) : cell(w.visible, ACTION_CAP_MS, 'no change');
      const b = row.kind === 'screen' || row.kind === 'nav' || row.kind === 'first-open' ? cell(w.complete, SCREEN_CAP_MS) : cell(w.confirmed, ACTION_CAP_MS, 'not confirmed');
      lines.push(`| ${row.kind} ${row.id} | ${width} | ${w.n}${w.errors ? ` (${w.errors} not pressed)` : ''} | ${a} | ${b} |`);
    }
  }
  return lines.join('\n');
};

// The budgets a run is held to, from its repetitions: the median of each measure in ms, against
// budget[kind][field] (or budget.overrides[id][field] where one is set). A screen, a navigation or a
// first open is held twice: first_ms, its main content on the screen (a2: within a second), and
// complete_ms, the rest filled in. A button is held twice: visible_ms, its effect on the screen (a3:
// within 200 ms), and confirmed_ms, its answer (within 3 seconds). A button pressed in no repetition is
// a gap in coverage, and fails.
const FIELDS = {
  screen: ['first_ms', 'complete_ms'],
  nav: ['first_ms', 'complete_ms'],
  'first-open': ['first_ms', 'complete_ms'],
  button: ['visible_ms', 'confirmed_ms'],
};
export const breaches = (out, budget) => {
  const groups = new Map();
  for (const r of out.runs) {
    const key = `${r.kind} ${r.id} ${r.width}`;
    const g = groups.get(key) || { r, pressed: 0, vals: Object.fromEntries(FIELDS[r.kind].map((f) => [f, []])) };
    if (r.kind === 'button' && r.pressed) g.pressed++;
    for (const f of FIELDS[r.kind]) if (r[f] != null) g.vals[f].push(r[f]);
    groups.set(key, g);
  }
  const bad = [];
  for (const [key, g] of groups) {
    if (g.r.kind === 'button' && g.pressed === 0) { if (!budget.known_gaps?.[g.r.id]) bad.push(`${key}: not pressed in any run`); continue; }
    for (const field of FIELDS[g.r.kind]) {
      const limit = budget.overrides?.[g.r.id]?.[field] ?? budget[g.r.kind]?.[field];
      if (limit == null) continue;
      const xs = g.vals[field];
      if (!xs.length) { bad.push(`${key} ${field}: no timing`); continue; }
      const s = [...xs].sort((a, b) => a - b);
      const m = s.length % 2 ? s[(s.length - 1) / 2] : (s[s.length / 2 - 1] + s[s.length / 2]) / 2;
      if (m > limit) bad.push(`${key} ${field}: median ${Math.round(m)} ms, budget ${limit} ms`);
    }
  }
  return bad;
};

const main = async () => {
  const args = process.argv.slice(2);
  const base = args.find((a) => /^https?:\/\//.test(a));
  if (!base) throw new Error('usage: node tests/lib/dash-speed.mjs <base-url> [--reps N] [--widths desktop,phone] [--only screens,nav,buttons,first-open] [--serve SCRIPT --root CHECKOUT] [--from OLD_CHECKOUT] [--json FILE] [--budget FILE]');
  const opt = (name, fallback) => { const i = args.indexOf(`--${name}`); return i >= 0 ? args[i + 1] : fallback; };
  const reps = Number(opt('reps', 3));
  const widths = opt('widths', 'desktop,phone').split(',');
  const only = opt('only', 'screens,nav,buttons').split(',');
  const ids = opt('ids', null)?.split(',') ?? null;
  const serve = opt('serve', null);
  // --serve: each cold screen starts the server again on --root first
  const restart = serve ? () => execFileSync(serve, ['restart', opt('root', '')], { stdio: ['ignore', 'ignore', 'inherit'], timeout: 180000 }) : null;
  const out = { base, started: new Date().toISOString(), reps, runs: [] };
  if (only.includes('first-open')) out.runs.push(...await firstOpen(base, { reps, serve, oldRoot: opt('from', null), newRoot: opt('root', null) }));
  const rest = only.filter((x) => x !== 'first-open');
  if (rest.length) out.runs.push(...(await run(base, { reps, widths, only: rest, ids, restart })).runs);
  out.finished = new Date().toISOString();
  const file = opt('json', null);
  if (file) writeFileSync(file, JSON.stringify(out, null, 1));
  console.log(table(out));
  const budgetFile = opt('budget', null);
  if (budgetFile) {
    const bad = breaches(out, JSON.parse(readFileSync(budgetFile, 'utf8')));
    if (bad.length) { console.error(`over budget:\n${bad.join('\n')}`); process.exitCode = 1; }
  }
};

if (process.argv[1] && import.meta.url === new URL(`file://${process.argv[1]}`).href) {
  main().catch((e) => { console.error(e.stack || String(e)); process.exit(1); });
}
