// Measure the dashboard app (tools/dash/app) in a real headless browser against a
// fixture box (tests/lib/dash-fixture-box.mjs), on the box's own link and on a slow link.
//
//   node tests/lib/dash-speed.mjs --box <root> [--reps 5] [--views laptop,phone]
//        [--temps cold,first,warm] [--only screens,buttons] [--json FILE] [--md FILE]
//        [--budget tests/lib/dash-speed-budget.json] [--port N] [--buttons id,id (a run of some driven buttons)]
//   node tests/lib/dash-speed.mjs --report FILE.json [FILE.json ...]   (the table only)
//
// The box's root is written by tests/dash-speed.test.sh, which also installs the runtime into the box's XDG
// folder. The scratch server is started here on a port the kernel picks (the suite) or the one named (--port,
// anywhere else); it never touches the live dashboard (port 7770) or the box's real state (HOME is the box's).
//
// VIEWS: laptop = 1280x800 on the box's own link (loopback); phone = 375x780 on the emulated slow link
// (40 ms, 10 Mbit/s down and up).
//
// TEMPERATURES:
//   cold   a server restarted on the box's saved copies, and a new browser profile (no HTTP cache), per sample
//   first  a running server that has read every screen once, and a new browser profile per sample
//   warm   the same server and profile, the screen (or button's screen) loaded once before the timed load
//
// What is timed, on the page's own clock (performance.now()), from the navigation (or from the click that opens a
// screen, for a screen reached from its list):
//   screen  first   the screen's data is on screen (ROUTES[i].first)
//           complete first, and no request pending, no "still reading", and quiet for 300 ms
//           long tasks  the main-thread tasks over 50 ms that start before complete (counted from the same origin)
//           requests    the different requests started before first content (started, not answered: they go out
//                       together, and how many are back by then is the box's timing, not the page's doing)
//           bytes       the transfer size of every resource to complete (cache hits are 0)
//   button  visible the first DOM change after the press (a pending state counts)
//           shown   the screen in the state the press asks for (BUTTONS[i].expect; none for a press whose result is its
//                   request's answer)
//           confirmed the later of "shown" and the request's answer (when it makes one)
//           A press that changes nothing on the page, never shows its result, or whose request is never sent or never
//           answered has no time, and is a breach.
// Each miss is split by the browser's own resource timing, over the window it is measured in: server = a request
// waiting on the server (TTFB), link = a request connecting, sending or downloading, script = the rest: the page's own
// JavaScript and rendering, when no request was in flight.
//
// OWNER-ONLY WRITES (BUTTONS with owner: true) are refused 403 by the dashboard when the process running it is an
// agent's (an agent mark in its environment or on an ancestor: tools/dash/actions.mjs). Nothing here works around that:
// such a press is a row that says so, and it is a breach only in a run that is the suite's own (CEL_SUITE_GRANT set),
// where the dashboard must not be an agent's.

import { execFile, execFileSync, spawn } from 'node:child_process';
import { existsSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { findChrome, launchChrome } from './dash-browser.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));
const APP_ROOT = join(HERE, '..', '..'); // this checkout (its tools/dash/server.mjs)
const SERVER = join(APP_ROOT, 'tools', 'dash', 'server.mjs');
const LIVE_PORT = 7770;

// The viewports and the links, as the brief names them.
export const WIDTHS = {
  desktop: { width: 1280, height: 800, deviceScaleFactor: 1, mobile: false },
  phone: { width: 375, height: 780, deviceScaleFactor: 1, mobile: true },
};
export const LINKS = {
  box: null,
  slow: { latency: 40, downloadThroughput: (10 * 1000 * 1000) / 8, uploadThroughput: (10 * 1000 * 1000) / 8, offline: false },
};
// The two rows the table shows: a laptop on the box's link, a phone on the slow link.
export const VIEWS = {
  laptop: { width: 'desktop', link: 'box' },
  phone: { width: 'phone', link: 'slow' },
};

// The budgets the brief sets: main content within 1 s; a button's effect within 200 ms; its result confirmed within 3 s.
// A table row is "within" up to these, "at the line" up to 25% over (the margin), and MISS beyond.
export const BUDGET = { screen: { first_ms: 1000 }, button: { visible_ms: 200, confirmed_ms: 3000 }, margin: 0.25 };
// A long task is a main-thread task over this many ms (the browser's own definition).
export const LONG_TASK_MS = 50;

// EVERY ROUTE OF THE APP. The coverage test (tests/dash-speed-coverage.mjs) checks each path in
// tools/dash/app/src/router.tsx and tools/dash/server.mjs is named here. `first` is the screen's data on screen (its
// landmark). A route with `redirect` is sent to another screen: listed, not timed. A route with `measure: false` is a
// state a button starts from (not a screen of its own in the table).
export const ROUTES = [
  { id: 'home', path: '/', name: 'Home', first: "!!document.querySelector('section.home-card')" },
  { id: 'inbox', path: '/inbox', name: 'Inbox', first: "!!document.querySelector('section[aria-label=\"Selected decision\"]') || /No asks are waiting on you/.test(main())" },
  { id: 'activity', path: '/activity', name: 'Activity', first: "!!document.querySelector('#main li')" },
  { id: 'pulls', path: '/pulls', name: 'Pull requests', first: "!!document.querySelector('section.pulls-group')" },
  { id: 'pulls-stuck', path: '/pulls?show=stuck', name: 'Pull requests, stuck only', measure: false, first: "!!document.querySelector('section.pulls-group')" },
  { id: 'pr', path: `/pr?pr=${encodeURIComponent('alpha/widget#100')}`, name: 'A pull request', first: "!!document.querySelector('section[aria-labelledby^=\"pr-\"]')" },
  { id: 'runs', path: '/runs', name: 'Runs', first: "!!document.querySelector('#main table')" },
  // a run and an open skill are reached by a click on their list (the way a user reaches them), timed from the click
  { id: 'run', path: '/runs', openBy: 'table[aria-label=Runs] tbody .run-ask a', name: 'A run', first: "!!document.querySelector('section.run-timeline, section.run-limits, section.run-banner')" },
  { id: 'backlog', path: '/backlog', name: 'Backlog', first: "!!document.querySelector('section[aria-labelledby^=\"bl-\"], #main table')" },
  { id: 'risk', path: '/risk', name: 'Risk checkpoint', first: "!!document.querySelector('section[aria-label=\"Gate progress\"], table.ck-against')" },
  { id: 'agents', path: '/agents', name: 'Agents', first: "!!document.querySelector('#main h2, #main table')" },
  { id: 'talk', path: '/talk', name: 'Talk', first: "!!document.querySelector('section.tk-start, section.tk-budget')" },
  { id: 'accounts', path: '/accounts', name: 'Accounts', first: "!!document.querySelector('section.ac-pool, section[aria-label=\"No pools are set\"]')" },
  { id: 'hosts', path: '/hosts', name: 'Hosts & spend', first: "!!document.querySelector('section.hosts-box')" },
  { id: 'skills', path: '/skills', name: 'Skills', first: "!!document.querySelector('section.sk-list')" },
  { id: 'skill', path: '/skills', openBy: '.sk-open', name: 'An open skill', first: "!!document.querySelector('section.sk-pane')" },
  { id: 'subagents', path: '/subagents', name: 'Subagent models', first: "!!document.querySelector('table[aria-label=\"Subagent models\"]')" },
  // the default page is a form with no table: its first content is text beyond its own heading and nav
  { id: 'settings', path: '/settings', name: 'Settings', first: "(document.querySelector('#main')?.innerText || '').length > 400" },
  { id: 'product', path: '/product?product=alpha/widget&tab=overview', name: 'A product page', first: "!!document.querySelector('section[aria-labelledby^=\"product-\"]')" },
  { id: 'product-pipeline', path: '/product?product=alpha/widget&tab=pipeline', name: 'A product pipeline', first: "!!document.querySelector('section.pipe-step, section.pipe-empty, section.pipe-problems')" },
  { id: 'pipelines', path: '/pipelines', redirect: 'the product page, pipeline tab' },
  { id: 'decisions', path: '/decisions', redirect: 'Inbox' },
];
export const SCREEN_ROUTES = ROUTES.filter((r) => !r.redirect && r.measure !== false);

const firstOf = (id) => ROUTES.find((r) => r.id === id).first;
// EVERY BUTTON THAT CHANGES SOMETHING OR LOADS SOMETHING, by screen and kind (each one without a `reason` is pressed):
//   write  changes what cel holds (a POST to a control, or a confirmed action)
//   load   fetches what the screen shows (a page-level read on press)
//   view   changes only what the page shows (a tab, a toggle, a dialog, paging)
// `text` is the button's own text (or `textRe`, or `selector`); `request` is the page's request for it; `expect` is what
// only the press's result puts on screen (needed when there is no request, whose answer is otherwise the result; one that is
// there before the press is no result, and the press is not made);
// `prepClick` is clicked before the press (to pick what it acts on: a selector, or the first of a selector's elements
// whose text matches `textRe`); `until`
// steps the screen until the button is there; `owner` marks an owner-only write (see the header). A button that cannot
// be driven here says why in `reason`, and is still listed.
export const BUTTONS = [
  { id: 'inbox.choose', route: 'inbox', kind: 'write', text: 'Choose this', scope: 'section[aria-label="Selected decision"]', until: 'Next',
    untilSelector: 'section[aria-label="Selected decision"] [role=radio]', prepClick: 'section[aria-label="Selected decision"] [role=radio]', request: { method: 'POST', url: '/api/decide' },
    expect: "(document.querySelector('section[aria-label=\"Selected decision\"] h2')?.textContent ?? '') !== window.__title0" },
  { id: 'inbox.next', route: 'inbox', kind: 'view', text: 'Next', expect: "(document.querySelector('section[aria-label=\"Selected decision\"] h2')?.textContent ?? '') !== window.__title0" },
  // a signed-off item cannot be signed off again, so each press takes the next one still proposed
  { id: 'backlog.ready', route: 'backlog', kind: 'write', owner: true, prepClick: { selector: '#main [role=option]', textRe: '\\bproposed\\b' }, text: 'Sign off', request: { method: 'POST', url: '/api/v2/backlog/act' } },
  { id: 'pulls.ask', route: 'pulls', kind: 'write', textRe: '^Ask to rebase$', request: { method: 'POST', url: '/api/v2/act' } },
  { id: 'pulls.filter', route: 'pulls-stuck', kind: 'view', text: 'Show every PR',
    expect: "!!document.querySelector('section.pulls-group') && !/Showing only the stuck PRs/.test(document.querySelector('#main').innerText)" },
  { id: 'runs.open', route: 'runs', kind: 'load', selector: 'table[aria-label=Runs] tbody .run-ask a', request: { method: 'GET', url: '/api/v2/run?' }, expect: firstOf('run') },
  { id: 'runs.step', route: 'run', kind: 'load', selector: '[role=tab]:not([aria-selected=true])', request: { method: 'GET', url: '/api/v2/run-pane?' } },
  { id: 'run.stop', route: 'run', kind: 'write', owner: true, selector: 'button[aria-label^="Stop run"]', request: { method: 'POST', url: '/api/v2/run/stop' } },
  { id: 'risk.more', route: 'risk', kind: 'view', text: 'More', expect: "document.querySelector('.ck-more')?.getAttribute('aria-expanded') === 'true'" },
  // the gate card's number of likely misses: its press asks the server for those calls
  { id: 'risk.likely', route: 'risk', kind: 'load', textRe: 'that (looks? )?like a miss and (waits? )?for your answer$', request: { method: 'GET', url: '/api/v2/checkpoint/calls?' },
    expect: "document.querySelector('[aria-label=Calls] [role=option] .ck-result')?.dataset.result === 'likely'" },
  { id: 'accounts.apply', route: 'accounts', kind: 'write', text: 'Apply', confirm: true, request: { method: 'POST', url: '/api/v2/accounts/apply' },
    reason: 'Apply is disabled until the pools are saved; the driver that saves a pool is not written yet' },
  { id: 'skills.open', route: 'skills', kind: 'load', selector: '.sk-open', request: { method: 'GET', url: '/api/v2/skill?' }, expect: "!!document.querySelector('section.sk-pane')" },
  { id: 'skills.switch', route: 'skills', kind: 'write', selector: '.sk-sets [role=switch]', request: { method: 'POST', url: '/api/v2/skills/set-' } },
  { id: 'skills.add', route: 'skills', kind: 'view', text: 'Add a skill', expect: "!!document.querySelector('.sk-dialog:not([hidden])')" },
  // a product's orchestrator (core, first on the page, restarts otherwise): cel's restart, a stand-in on the fixture box, answers its note
  { id: 'agents.focus', route: 'agents', kind: 'write', owner: true, prepClick: { selector: '#main [role=option]', textRe: '^widget-orch' }, scope: '[aria-label="Actions for widget-orch"]', text: 'Restart', request: { method: 'POST', url: '/api/v2/act' },
    expect: "/Restarted in its saved session\\./.test(document.querySelector('#main')?.innerText ?? '')" },
  // a model typed into the planning class's box default shows the Save bar; its Save is cel's set, a stand-in on the fixture box
  { id: 'subagents.save', route: 'subagents', kind: 'write', owner: true, prepFill: { selector: 'input[aria-label="Planning, box default"]', value: 'claude-opus-5-5' },
    scope: '[aria-label="Save changes"]', text: 'Save', request: { method: 'POST', url: '/api/v2/subagents/save' },
    expect: "/Saved through cel: 1 model/.test(document.querySelector('[aria-label=\"Save changes\"]')?.innerText ?? '')" },
  { id: 'settings.set', route: 'settings', kind: 'write', owner: true, prepClick: '[role=switch]', text: 'Save', request: { method: 'POST', url: '/api/v2/settings/save' } },
  { id: 'settings.view', route: 'settings', kind: 'view', text: 'Shortcuts', expect: "!!document.querySelector('table[aria-label=\"Shortcuts\"]')" },
  { id: 'product.validate', route: 'product-pipeline', kind: 'write', text: 'Validate', request: { method: 'POST', url: '/api/v2/pipeline/' } },
  // a PR the product page shows as ready to land ("Land <repo>#<n>") opens the Land dialog; the dialog's own Land ("Land 1 PR",
  // inside the dialog) is the press: POST land-all runs cel pr land, a stand-in on the fixture box, and the dialog's results list
  // shows its words. One textRe names both labels, so the coverage scan finds the page's button too.
  { id: 'product.land', route: 'product', kind: 'write', owner: true, prepClick: { selector: 'button', textRe: '^Land \\S*#\\d*$' }, scope: '.action-dialog',
    textRe: '^Land (\\S*#\\d*|\\d+ PRs?)$', request: { method: 'POST', url: '/api/actions/land-all' },
    expect: "/landed \\S+#\\d+ on alpha\\/widget/.test(document.querySelector('[aria-label=\"Results\"]')?.innerText ?? '')" },
  { id: 'talk.start', route: 'talk', kind: 'write', selector: 'button[aria-label^="Talk to"]', expect: "!!document.querySelector('section[aria-label=\"Talk session\"]')",
    reason: 'a talk needs a voice provider and a microphone; the fixture box has neither, so the start ends in its own error line' },
  { id: 'home.land-all', route: 'home', kind: 'view', textRe: '^Land all \\d+$', expect: "!!document.querySelector('.action-dialog:not([hidden])')" },
  { id: 'home.afk', route: 'home', kind: 'write', text: 'AFK', request: { method: 'POST', url: '/api/v2/act' }, reason: "the AFK switch is the owner's and is not driven on the fixture box" },
  { id: 'activity.mark-seen', route: 'activity', kind: 'write', text: 'Mark as seen', request: { method: 'POST', url: '/api/v2/seen' } },
  // the fixture box's one registered server (widget-demo): cel's stop, a stand-in on the fixture box, leaves its button Stopped
  { id: 'hosts.services-stop', route: 'hosts', kind: 'write', owner: true, text: 'Stop', request: { method: 'POST', url: '/api/v2/act' },
    expect: "[...document.querySelectorAll('section[aria-labelledby=\"services-heading\"] button')].some((b) => b.textContent.trim() === 'Stopped')" },
  { id: 'hosts.accounts', route: 'hosts', kind: 'view', text: 'Open Accounts', expect: firstOf('accounts') },
];
export const DRIVEN = BUTTONS.filter((b) => !b.reason);
// The buttons that are not timed, by label, with the reason. The coverage test fails on a button whose label is in neither
// BUTTONS nor here, and on any button, whatever its label, that its file did not have when tests/lib/dash-speed-controls.json
// was last written.
export const UNTIMED = {
  Close: 'closes a dialog or panel: no content to load', Cancel: 'closes a dialog without a change', Dismiss: 'hides a notice: no content to load',
  Done: 'closes an editor: no content to load', 'Clear selection': 'clears a local selection',
  '': 'a copy button whose label the page passes in (Attach copies a command; a broken page copies its words): it copies text, nothing loads',
  'Try again': 'draws a page again after it could not be drawn: a break, not a screen',
  'Previous picture': 'pages a picture already on the screen', 'Next picture': 'pages a picture already on the screen',
  'Show more': 'shows rows already on the screen', 'Show more ( not shown)': 'shows rows already on the screen',
  'Select shown': 'selects rows already on the screen', Edit: 'opens an editor for a value already shown', 'Move to...': 'opens a menu of choices',
  Check: 'checks a value the page already holds', 'Check the connection': 'the connection check is a live probe, not timed here',
  'Connect from here': 'starts a connection the fixture box cannot make', 'This device': 'a choice of device', 'Away mode:': 'a switch the owner sets',
  'Show notices here': 'a toggle', Message: 'opens a message box', 'Answer:': 'a label of a choice, not a button', Attach: 'opens a file picker',
  'Add to the draft': 'adds a row to a draft, nothing is sent', 'Add the rule': 'adds a row to a draft, nothing is sent', 'Add pool': 'adds a row to a draft',
  'Add from template': 'opens a template picker', 'Remove this step': 'removes a row of a draft', 'Remove this rule': 'removes a row of a draft',
  'Remove pool': 'removes a row of a draft', 'Rename pool': 'renames a row of a draft', 'Set workspace': 'sets a choice in a draft',
  'Start from the example': 'copies an example into a draft', 'Start a run': 'starts a real run; the fixture box starts none',
  'Run now': 'starts a real pipeline run; the fixture box starts none', 'Make it a task': 'files a task: a write the fixture box does not answer',
  'Send': 'sends a message to an agent: a write the fixture box does not answer', 'Send answer': 'sends an answer: a write the fixture box does not answer',
  Save: 'saves a draft the page holds (see subagents.save and settings.set)', Discard: 'discards a draft', Delete: 'deletes a draft row or a file',
  Restore: 'restores an item from the trash', 'Restore from the trash': 'restores an item from the trash', 'Drop it': 'drops a backlog item (a write)',
  Drop: 'drops a backlog item (a write)', 'Move up': 'reorders a backlog item (a write)', 'Move down': 'reorders a backlog item (a write)',
  'Request changes': 'sends a request to an orchestrator (a write)', 'Ask a question': 'sends a question to an orchestrator (a write)',
  'Ask for visuals': 'asks an orchestrator for pictures (a write)', 'Ask to rebase': 'asks an orchestrator to rebase (see pulls.ask)',
  Open: 'opens a PR page: a link', 'Open its decision card': 'opens a link to a decision', 'Open Talk': 'opens a link', 'Open Accounts': 'opens a link',
  'All runs': 'opens a link', 'Classic dashboard': 'opens the classic page', 'Talk': 'opens the talk screen', 'End talk': 'ends a talk: no talk runs here',
  'Mark as seen': 'marks activity seen (see activity.mark-seen)', Apply: 'applies pools (see accounts.apply)',
  Validate: 'validates a pipeline (see product.validate)', Land: 'lands one PR through the Land all dialog (see home.land-all and product.land)',
  'Land all': 'opens the Land all dialog (see home.land-all)', 'Choose this': 'answers a decision (see inbox.choose)',
  'Next': 'steps to the next decision (see inbox.next)', 'Next week, Monday 09:00': 'defers a decision: a write the fixture box does not answer',
  'Tomorrow, 09:00': 'defers a decision: a write the fixture box does not answer', 'In 3 hours': 'defers a decision: a write the fixture box does not answer',
  'Put off until tomorrow': 'defers a decision: a write the fixture box does not answer', 'Put off until then': 'defers a decision: a write the fixture box does not answer',
  'Later D': 'defers a decision: a write the fixture box does not answer', 'Not for me X': 'declines a decision: a write', 'Not for me': 'declines a decision: a write',
  'No longer needed': 'declines a decision: a write', 'Already done': 'closes a decision: a write', 'In my own words': 'answers a decision in words: a write',
  'Go with the recommendation': 'answers a decision with the recommendation (a write)', 'Go with the recommendation R': 'answers a decision with the recommendation (a write)',
  'Answer them one by one': 'opens each decision of a group: a view', "I'd": 'a text fragment of a decision option', 'When lands': 'a choice of a deferral',
 'Has visuals': 'a filter chip on the Pull requests page (a view)', 'Show notices here': 'a toggle',
  'Add a skill': 'opens the skill form (see skills.add)',
  '': 'an icon button whose label comes from the data it stands beside (the picture, the row); no fixed text',
};
// Labels the coverage scan finds with no fixed text: the list above keys them by ''.

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
export const median = (xs) => {
  const s = xs.filter((x) => typeof x === 'number').sort((a, b) => a - b);
  if (!s.length) return null;
  const m = s.length >> 1;
  return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2;
};
export const best = (xs) => { const s = xs.filter((x) => typeof x === 'number'); return s.length ? Math.min(...s) : null; };
export const worst = (xs) => { const s = xs.filter((x) => typeof x === 'number'); return s.length ? Math.max(...s) : null; };
const loadavg = () => Number(readFileSync('/proc/loadavg', 'utf8').split(' ')[0]);
const round = (x) => (x === null || x === undefined ? null : Math.round(x));

// ---- the page's own code (serialised into the page; keep it self-contained) ----

// Installed before the page's own script: the fetch log, the DOM change clock, the long tasks, the resource timing
// buffer, and the split of an interval.
function trackerInPage() {
  performance.setResourceTimingBufferSize(4000);
  const net = { log: [] };
  window.__net = net;
  window.__doc = Math.random();
  window.__lt = [];
  try {
    new PerformanceObserver((l) => { for (const e of l.getEntries()) window.__lt.push([e.startTime, e.startTime + e.duration]); })
      .observe({ type: 'longtask', buffered: true });
  } catch (e) { /* no long task support */ }
  const f = window.fetch.bind(window);
  window.fetch = (input, init = {}) => {
    const url = typeof input === 'string' ? input : input.url;
    const rec = { url: url.replace(location.origin, ''), method: (init.method || 'GET').toUpperCase(), start: performance.now(), end: null, status: null };
    net.log.push(rec);
    return f(input, init).then((r) => {
      rec.end = performance.now(); rec.status = r.status;
      if (!r.ok) r.clone().text().then((t) => { rec.said = t.slice(0, 300); }, () => {});
      return r;
    },
      (e) => { rec.end = performance.now(); rec.status = 'error'; throw e; });
  };
  window.__muts = [];
  new MutationObserver(() => { window.__muts.push(performance.now()); })
    .observe(document, { subtree: true, childList: true, attributes: true, characterData: true });
  window.__split = (from, to) => {
    const S = [], SL = [];
    const add = (arr, a, b) => { a = Math.max(a, from); b = Math.min(b, to); if (b > a) arr.push([a, b]); };
    for (const e of [...performance.getEntriesByType('navigation'), ...performance.getEntriesByType('resource')]) {
      if (e.requestStart > 0 && e.responseStart > 0) add(S, e.requestStart, e.responseStart);
      if (e.responseEnd > 0 && e.responseStart > 0) { add(SL, e.startTime, e.requestStart || e.startTime); add(SL, e.responseStart, e.responseEnd); }
      else add(SL, e.startTime, e.startTime + e.duration);
    }
    const len = (xs) => {
      xs = xs.slice().sort((a, b) => a[0] - b[0]);
      let tot = 0, cur = null;
      for (const [a, b] of xs) { if (!cur || a > cur[1]) { if (cur) tot += cur[1] - cur[0]; cur = [a, b]; } else cur[1] = Math.max(cur[1], b); }
      return cur ? tot + cur[1] - cur[0] : tot;
    };
    const server = len(S), both = len([...S, ...SL]);
    return { server_ms: server, link_ms: both - server, script_ms: Math.max(0, (to - from) - both) };
  };
  window.__bytes = (until) => performance.getEntriesByType('resource').concat(performance.getEntriesByType('navigation'))
    .filter((e) => e.responseEnd > 0 && e.responseEnd <= until).reduce((s, e) => s + (e.transferSize || 0), 0);
}

// Waits for the screen to show its data (first) and to settle (complete).
function settleInPage(first) {
  const main = () => (document.querySelector('#main') || document.body).innerText;
  window.__t = { first: null, complete: null };
  // the app's own words while it waits: "Still reading ...", "Reading ... again", and a line that is only "Reading the
  // calls that need you." or "Loading." - whole lines, since a skill's text may speak of loading
  const busy = /still reading|reading [^.\n]*again|^reading [^\n]*[.…]$|^loading\.$/im;
  const tick = () => {
    const ready = (() => { try { return eval(first); } catch (e) { return false; } })();
    if (window.__t.first === null && ready) window.__t.first = performance.now();
    if (window.__t.first !== null && window.__net.log.some((r) => r.end === null) === false
        && !busy.test(main()) && performance.now() - (window.__muts.at(-1) ?? 0) >= 300) window.__t.complete = performance.now();
    if (window.__t.complete === null) setTimeout(tick, 15);
  };
  window.main = main;
  tick();
}

// Presses a button and reports when its result is on screen. Runs in the page.
function pressInPage(spec) {
  const main = (spec.scope && document.querySelector(spec.scope)) || document.querySelector('#main') || document.body;
  const find = () => {
    if (spec.selector) return document.querySelector(spec.selector) || main.querySelector(spec.selector);
    const hits = [...main.querySelectorAll('button, [role=switch], [role=tab], a')];
    const want = spec.text;
    if (typeof want === 'string') return hits.find((b) => b.textContent.trim() === want) || null;
    const re = new RegExp(spec.textRe);
    return hits.find((b) => re.test(b.textContent.trim())) || null;
  };
  return (async () => {
    const el = find();
    if (!el || el.disabled || el.getAttribute('aria-disabled') === 'true') return null;
    window.__title0 = document.querySelector('section[aria-label="Selected decision"] h2')?.textContent;
    const mut0 = window.__muts.length;
    const net0 = window.__net.log.length;
    window.__shown = null; window.__confirm = null;
    const there = () => { try { return !!eval(spec.expect); } catch (e) { return false; } };
    if (spec.expect && there()) return { early: true };
    const t0 = performance.now();
    el.click();
    const deadline = t0 + 25000;
    const poll = () => {
      if (window.__shown === null && (!spec.expect || there())) window.__shown = performance.now();
      if (spec.confirm && window.__confirm === null) {
        const btn = document.querySelector('[role=alertdialog] [data-variant=solid]');
        if (btn) { window.__confirm = performance.now(); btn.click(); }
      }
      if (window.__shown === null && performance.now() < deadline) setTimeout(poll, 10);
    };
    poll();
    return { t0, mut0, net0 };
  })();
}

// ---- the node side ----

// Servers started here, stopped if this process ends (a killed measurement must not leave one on the port).
const live = new Set();
const stopAll = () => { for (const c of live) { try { process.kill(-c.pid, 'SIGKILL'); } catch { /* gone */ } } };
process.on('exit', stopAll);
for (const sig of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.on(sig, () => { stopAll(); process.exit(128); });

// The environment the server runs in: this process's own, minus the identity of whatever agent started this run (its
// workspace, product, pane, session and inbox), so that a direct run inside an agent reads the same box as the suite's
// clean run. The suite's own seams (CEL_SUITE_*, CEL_TEST_*, CEL_PROC_DIR) and the agent marks (CEL_ROLE, CEL_ROLE_FILE)
// stay: the marks are what make an agent's dashboard refuse the owner-only writes, and a direct run must show that.
const AGENT_IDENTITY = /^(CEL_(AGENT_NAME|INBOX_ME|INBOX_WS|PRODUCT|WORKSPACE|SESSION_ID|SESSION_BACKEND|REX_|VERIFY_)|HERDR_)/;
export const serverEnv = (from = process.env) => Object.fromEntries(Object.entries(from).filter(([k]) => !AGENT_IDENTITY.test(k)));

// A kept box can lose its cel: an install clears the runtime it links to, and cel then lists nothing and says nothing, so
// every page is timed with its cards missing. The box's own cel is asked for them before any server starts (asking a server
// would warm the pages this measures).
export async function checkBox(box) {
  const dir = box.env.CEL_INBOX_DIR;
  const records = readdirSync(dir).filter((n) => /^[^.]+\.jsonl$/.test(n))
    .flatMap((n) => readFileSync(join(dir, n), 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l)));
  const gone = new Set(records.filter((r) => r.kind === 'resolution' || r.kind === 'defer').map((r) => String(r.ref)));
  const open = records.filter((r) => r.kind === 'decision' && !gone.has(String(r.id))).length;
  const cel = join(box.env.CEL_ROOT || APP_ROOT, 'bin', 'cel');
  const { err, out, said } = await new Promise((resolve) => execFile(cel, ['decide', 'list', '--json'],
    { env: { ...serverEnv(), ...box.env }, timeout: 30000, maxBuffer: 16 * 1024 * 1024 }, (e, o, s) => resolve({ err: e, out: o, said: s })));
  if (err || (open && !out.trim())) {
    throw new Error(`the box is broken, nothing was timed: its inbox holds ${open} open card(s) and its cel lists none. `
      + `Is its runtime still there (${join(box.env.XDG_DATA_HOME || '', 'cel', 'bin', 'current')})?${said ? `\n${said.trim().slice(-400)}` : ''}`);
  }
}

// The suite's stand-in for systemd (tests/lib/fake-units.sh, in the folder DASH_SPEED_UNITS names) is told that this server
// is the cel-dash unit's own process, as the owner's is: cel takes an answer, a setting or a skill change from no other
// process without a terminal, and a refusal is quick, so its time says nothing about the real thing.
const asTheDashboard = (box, pid) => {
  if (!process.env.DASH_SPEED_UNITS) return;
  execFileSync('/bin/bash', ['-c', '. "$1" && fake_unit "$2" cel-dash.service "$3"', '_', join(HERE, 'fake-units.sh'), process.env.DASH_SPEED_UNITS, String(pid)],
    { env: { ...process.env, ...box.env }, stdio: ['ignore', 'ignore', 'inherit'] });
};

// A scratch server for the box: its own process group, its own listening line.
export async function startServer(box, { port: fixedPort = 0 } = {}) {
  // the first workspace's name, wsdir and repos at the top level, as the box's launcher (lib/dash.sh) writes them
  const first = box.workspaces[0];
  const repos = (w) => w.products.flatMap((p) => p.repos.map((name) => ({ name, slug: `${w.name}/${name}` })));
  const cfg = {
    name: first.name, wsdir: join(box.root, first.name), repos: repos(first), host: '127.0.0.1', port: fixedPort, services: [],
    workspaces: box.workspaces.map((w) => ({ name: w.name, wsdir: join(box.root, w.name), services: [], repos: repos(w) })),
  };
  const child = spawn(process.execPath, [SERVER], {
    cwd: APP_ROOT, detached: true, stdio: ['ignore', 'pipe', 'pipe'],
    env: { ...serverEnv(), ...box.env, CEL_DASH_CONFIG: JSON.stringify(cfg) },
  });
  let log = '';
  const port = await new Promise((resolve, reject) => {
    const t = setTimeout(() => reject(new Error(`no listening line:\n${log.slice(-800)}`)), 30000);
    const onData = (d) => {
      log += d;
      const m = /on http:\/\/127\.0\.0\.1:(\d+)/.exec(log);
      if (m) { clearTimeout(t); resolve(Number(m[1])); }
    };
    child.stdout.on('data', onData);
    child.stderr.on('data', (d) => { log += d; });
    child.on('exit', (code) => { clearTimeout(t); reject(new Error(`server exited ${code}:\n${log.slice(-800)}`)); });
  });
  if (port === LIVE_PORT) { child.kill('SIGKILL'); throw new Error(`refusing port ${LIVE_PORT}: the owner's live dashboard`); }
  // a server runs in its own process group so its children go with it: and it is stopped if this process exits or is signalled
  live.add(child);
  asTheDashboard(box, child.pid);
  const base = `http://127.0.0.1:${port}`;
  for (let i = 0; i < 100; i++) {
    try { if ((await fetch(`${base}/api/session`)).ok) break; } catch { /* not yet */ }
    await sleep(50);
  }
  return { child, base, port, output: () => log, stop: async () => {
    try { process.kill(-child.pid, 'SIGTERM'); } catch { /* gone */ }
    await sleep(150);
    try { process.kill(-child.pid, 'SIGKILL'); } catch { /* gone */ }
    live.delete(child);
  } };
}

// One browser page with CDP: the viewport, the link and the cache for a run.
export async function openPage({ width, link, cache = false }) {
  const bin = process.env.CEL_TEST_CHROME || findChrome();
  if (!bin) throw new Error('no headless Chrome on this box (set CEL_TEST_CHROME)');
  const { chrome, port } = await launchChrome(bin, [`--window-size=${WIDTHS[width].width},${WIDTHS[width].height}`]);
  const list = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
  const target = list.find((t) => t.type === 'page');
  const ws = new WebSocket(target.webSocketDebuggerUrl);
  await new Promise((r, j) => { ws.onopen = r; ws.onerror = j; });
  let seq = 0;
  const waiting = new Map();
  ws.onmessage = (m) => { const d = JSON.parse(m.data); if (d.id && waiting.has(d.id)) { waiting.get(d.id)(d); waiting.delete(d.id); } };
  // every call has an answer or a timeout: a browser that died must fail its sample, not stop the run
  const send = (method, params = {}) => new Promise((resolve, reject) => {
    const id = ++seq;
    const timer = setTimeout(() => { waiting.delete(id); reject(new Error(`CDP ${method} timed out`)); }, 20000);
    waiting.set(id, (d) => { clearTimeout(timer); resolve(d); });
    ws.send(JSON.stringify({ id, method, params }));
  });
  const evaluate = async (expr) => {
    const r = await send('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true });
    if (r.result.exceptionDetails) throw new Error(JSON.stringify(r.result.exceptionDetails).slice(0, 300));
    return r.result.result.value;
  };
  await send('Page.enable');
  await send('Runtime.enable');
  await send('Network.enable');
  await send('Network.setCacheDisabled', { cacheDisabled: !cache });
  if (link) await send('Network.emulateNetworkConditions', link);
  await send('Page.addScriptToEvaluateOnNewDocument', { source: `(${trackerInPage.toString()})();` });
  await send('Emulation.setDeviceMetricsOverride', { ...WIDTHS[width], screenWidth: WIDTHS[width].width, screenHeight: WIDTHS[width].height });
  const close = () => { try { ws.close(); } catch { /* closed */ } chrome.kill('SIGKILL'); };
  return { send, evaluate, close };
}

// A new document: navigated to, and the tracker's id for it changes.
async function navigate(page, url) {
  const before = await page.evaluate('window.__doc').catch(() => null);
  await page.send('Page.navigate', { url });
  for (let i = 0; i < 400; i++) {
    const now = await page.evaluate('window.__doc').catch(() => null);
    if (now !== null && now !== before) return;
    await sleep(25);
  }
  throw new Error(`no new document for ${url}`);
}

// A screen, settled: its first content and its complete time, the split of each, its long tasks, requests and bytes.
// A route with `openBy` is reached by a click on its list screen, and its times run from that click (as a user's open does).
export async function loadScreen(page, base, route) {
  await navigate(page, `${base}${route.path}`);
  await page.evaluate(`(${settleInPage.toString()})(${JSON.stringify(route.first)})`);
  let origin = 0;
  if (route.openBy) {
    const sel = JSON.stringify(route.openBy);
    let shown = false;
    for (let i = 0; i < 800 && !shown; i++) { shown = await page.evaluate(`!!document.querySelector(${sel})`); if (!shown) await sleep(25); }
    if (!shown) return { first_ms: null, complete_ms: null, reason: `${route.openBy} never shown` };
    origin = await page.evaluate(`(() => { const el = document.querySelector(${sel}); const t = performance.now(); el.click(); return t; })()`);
  }
  const t0 = Date.now();
  let t = null;
  while (Date.now() - t0 < 30000) {
    t = await page.evaluate('window.__t');
    if (t && t.complete !== null) break;
    // no first content after 15 s: the screen is not coming up; a row says so rather than waiting out the limit
    if (t && t.first === null && Date.now() - t0 > 15000) break;
    await sleep(40);
  }
  if (!t || t.first === null) return { first_ms: null, complete_ms: null, reason: 'no first content' };
  const split = await page.evaluate(`window.__split(${origin}, ${t.first})`);
  const splitAll = t.complete !== null ? await page.evaluate(`window.__split(${origin}, ${t.complete})`) : null;
  const requests = await page.evaluate(`new Set(window.__net.log.filter((r) => r.start >= ${origin} && r.start <= ${t.first}).map((r) => r.method + ' ' + r.url)).size`);
  const bytes = await page.evaluate(`window.__bytes(${t.complete ?? t.first})`);
  const longtasks = await page.evaluate(`window.__lt.filter(([a, b]) => b > ${origin} && a < ${t.complete ?? t.first}).length`);
  const longtask_ms = await page.evaluate(`window.__lt.filter(([a, b]) => b > ${origin} && a < ${t.complete ?? t.first}).reduce((s, [a, b]) => s + Math.min(b, ${t.complete ?? t.first}) - Math.max(a, ${origin}), 0)`);
  return {
    first_ms: round(t.first - origin), complete_ms: t.complete === null ? null : round(t.complete - origin),
    first_split: split, complete_split: splitAll, requests_before_first: requests, bytes_to_complete: bytes,
    longtasks, longtask_ms: round(longtask_ms),
  };
}

// The press of a button on a settled screen: its timings, its split, and its request.
export async function pressButton(page, base, action, route) {
  const screen = await loadScreen(page, base, route);
  if (screen.first_ms === null) return { pressed: false, reason: screen.reason };
  await sleep(300);
  if (action.until) {
    // step through the decisions until one has what the press needs (a decision with options, for untilSelector)
    for (let i = 0; i < 8; i++) {
      const has = await page.evaluate(action.untilSelector
        ? `!!document.querySelector(${JSON.stringify(action.untilSelector)})`
        : `!![...document.querySelectorAll('button')].find((b) => b.textContent.trim() === ${JSON.stringify(action.text)})`);
      if (has) break;
      await page.evaluate(`(() => { const n = [...document.querySelectorAll('button')].find((b) => b.textContent.trim() === ${JSON.stringify(action.until)}); if (n) n.click(); })()`);
      await sleep(250);
    }
  }
  if (action.prepClick) {
    const { selector, textRe = '' } = typeof action.prepClick === 'string' ? { selector: action.prepClick } : action.prepClick;
    await page.evaluate(`(() => { const el = [...document.querySelectorAll(${JSON.stringify(selector)})].find((e) => new RegExp(${JSON.stringify(textRe)}).test(e.textContent)); if (el) el.click(); })()`);
    await sleep(400);
  }
  if (action.prepFill) {
    // typed into a field, as the page's own draft sees it (the value set natively, then its input event)
    const { selector, value } = action.prepFill;
    const typed = await page.evaluate(`(() => { const el = document.querySelector(${JSON.stringify(selector)}); if (!el) return false;
      Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(el, ${JSON.stringify(value)});
      el.dispatchEvent(new Event('input', { bubbles: true })); return true; })()`);
    if (!typed) return { pressed: false, reason: `no field ${selector} to type into` };
    await sleep(400);
  }
  const started = await page.evaluate(`(${pressInPage.toString()})(${JSON.stringify({ text: action.text ?? null, textRe: action.textRe ?? null, selector: action.selector ?? null, scope: action.scope ?? null, expect: action.expect ?? null, confirm: !!action.confirm })})`);
  if (!started) return { pressed: false, reason: 'no enabled control matches' };
  if (started.early) return { pressed: false, reason: 'what its press should show is on the page before it' };
  const fromAt = started.t0;
  const deadline = Date.now() + 28000;
  let res = null;
  while (Date.now() < deadline) {
    res = await page.evaluate(`({ shown: window.__shown, confirm: window.__confirm, muts: window.__muts.filter((x) => x >= ${fromAt}).slice(0, 1), log: window.__net.log.slice(${started.net0}) })`);
    const hit = action.request ? res.log.find((r) => r.method === action.request.method && r.url.includes(action.request.url)) : null;
    const requestDone = !action.request || (hit && hit.end !== null);
    if (res.shown !== null && requestDone) break;
    await sleep(25);
  }
  const hit = action.request ? res.log.find((r) => r.method === action.request.method && r.url.includes(action.request.url)) : null;
  const visible = res.muts && res.muts[0] !== undefined ? round(res.muts[0] - fromAt) : null;
  const shown = res.shown === null ? null : round(res.shown - fromAt);
  const reqEnd = hit && hit.end !== null ? round(hit.end - fromAt) : null;
  const ends = [shown, action.request ? reqEnd : shown].filter((x) => x !== null && x !== undefined);
  const confirmed = action.request && reqEnd === null ? null : ends.length ? Math.max(...ends) : null;
  const splitTo = confirmed ?? shown ?? visible;
  const split = splitTo !== null && splitTo !== undefined ? await page.evaluate(`window.__split(${fromAt}, ${fromAt + splitTo})`) : null;
  const refused = hit && hit.status === 403;
  // any other answer that is no success: what it said, and no time, since nothing was changed
  const failed = hit && !refused && !(hit.status >= 200 && hit.status < 300) ? `${hit.status}${hit.said ? ` ${hit.said.replace(/\s+/g, ' ')}` : ''}` : null;
  return {
    pressed: true, refused: !!refused, failed, visible_ms: visible, shown_ms: shown, confirmed_ms: refused || failed ? null : confirmed,
    request: hit ? { method: hit.method, url: hit.url, status: hit.status, start_ms: round(hit.start - fromAt), end_ms: reqEnd } : null,
    split,
  };
}

// The driven buttons a run is asked for: all of them, or the ones named (`--buttons a,b`, for a red proof of some); an id that is
// not a driven button is an error, so a run never quietly measures less than it was asked.
export const pickedButtons = (ids) => {
  if (!ids) return DRIVEN;
  const unknown = ids.filter((id) => !DRIVEN.some((b) => b.id === id));
  if (unknown.length) throw new Error(`--buttons names no driven button: ${unknown.join(', ')}`);
  return DRIVEN.filter((b) => ids.includes(b.id));
};
// The rows a run is asked for: every screen and every driven button (pickedButtons), in each view and temperature.
export const rowsAsked = ({ views, temps, only, buttons = null }) => views.flatMap((view) => temps.flatMap((temp) => [
  ...(only.includes('screens') ? SCREEN_ROUTES : []).map((r) => ({ kind: 'screen', id: r.id, temp, view })),
  ...(only.includes('buttons') ? pickedButtons(buttons) : []).map((b) => ({ kind: 'button', id: b.id, temp, view })),
]));

// The measurement: every row of the table, by temperature and view. `onSample` gets each sample as it is taken.
export async function measure({ box, views, temps, reps, onlyScreens, onlyButtons, buttonIds = null, port = 0, sharedProfile = false, onSample = () => {} }) {
  const out = [];
  const screens = onlyScreens ? SCREEN_ROUTES : [];
  const buttons = onlyButtons ? pickedButtons(buttonIds) : [];
  const buttonRoute = (a) => ROUTES.find((r) => r.id === a.route);
  for (const view of views) for (const temp of temps) {
    const { width, link } = VIEWS[view];
    const record = (r) => { out.push(r); onSample(out); };
    const context = { view, temp, width, link };
    if (temp === 'warm') {
      // one server and one profile for the run; each screen loaded once before its timed load
      const s = await startServer(box, { port });
      const page = await openPage({ width, link: LINKS[link], cache: true });
      try {
        for (let rep = 1; rep <= reps; rep++) {
          for (const route of screens) {
            await loadScreen(page, s.base, route);
            record({ kind: 'screen', id: route.id, ...context, rep, load: loadavg(), ...await loadScreen(page, s.base, route) });
          }
          for (const action of buttons) {
            record({ kind: 'button', id: action.id, route: action.route, buttonKind: action.kind, ...context, rep, load: loadavg(), ...await pressButton(page, s.base, action, buttonRoute(action)) });
          }
        }
      } finally { page.close(); await s.stop(); }
    } else if (temp === 'first') {
      // a server that has read every screen once; a new profile per sample (with sharedProfile, one profile for the
      // whole view: every load still has its cache off and its own document, and the CI check's time needs it)
      const s = await startServer(box, { port });
      const shared = sharedProfile ? await openPage({ width, link: LINKS[link], cache: false }) : null;
      const withPage = async (fn) => {
        if (shared) return fn(shared);
        const p = await openPage({ width, link: LINKS[link], cache: false });
        try { return await fn(p); } finally { p.close(); }
      };
      try {
        const warm = await openPage({ width, link: null, cache: true });
        try {
          for (const route of [...screens, ...buttons.map(buttonRoute)]) await loadScreen(warm, s.base, route);
        } finally { warm.close(); }
        for (let rep = 1; rep <= reps; rep++) {
          for (const route of screens) {
            record({ kind: 'screen', id: route.id, ...context, rep, load: loadavg(), ...await withPage((p) => loadScreen(p, s.base, route)) });
          }
          for (const action of buttons) {
            record({ kind: 'button', id: action.id, route: action.route, buttonKind: action.kind, ...context, rep, load: loadavg(), ...await withPage((p) => pressButton(p, s.base, action, buttonRoute(action))) });
          }
        }
      } finally { shared?.close(); await s.stop(); }
    } else {
      // cold: a restarted server (the box's saved copies) and a new profile, per sample
      for (let rep = 1; rep <= reps; rep++) {
        for (const route of screens) {
          const s = await startServer(box, { port });
          const page = await openPage({ width, link: LINKS[link], cache: false });
          try { record({ kind: 'screen', id: route.id, ...context, rep, load: loadavg(), ...await loadScreen(page, s.base, route) }); } finally { page.close(); await s.stop(); }
        }
        for (const action of buttons) {
          const s = await startServer(box, { port });
          const page = await openPage({ width, link: LINKS[link], cache: false });
          try { record({ kind: 'button', id: action.id, route: action.route, buttonKind: action.kind, ...context, rep, load: loadavg(), ...await pressButton(page, s.base, action, buttonRoute(action)) }); } finally { page.close(); await s.stop(); }
        }
      }
    }
  }
  return out;
}

// Groups the samples into rows: one per item, temperature and view.
export function rowsOf(samples) {
  const rows = new Map();
  for (const s of samples) {
    const key = `${s.kind}|${s.id}|${s.temp}|${s.view}`;
    if (!rows.has(key)) rows.set(key, { kind: s.kind, id: s.id, temp: s.temp, view: s.view, samples: [] });
    rows.get(key).samples.push(s);
  }
  return [...rows.values()];
}

// A row's own numbers: the completed samples, and the medians, bests, worsts of its times.
export function summarise(row) {
  const xs = row.samples;
  if (row.kind === 'screen') {
    const done = xs.filter((s) => s.first_ms !== null);
    const f = done.map((s) => s.first_ms), c = done.map((s) => s.complete_ms);
    return {
      n: done.length, total: xs.length, refused: 0,
      first: { med: median(f), best: best(f), worst: worst(f) },
      complete: { med: median(c), best: best(c), worst: worst(c) },
      server: median(done.map((s) => s.first_split?.server_ms)), link: median(done.map((s) => s.first_split?.link_ms)), script: median(done.map((s) => s.first_split?.script_ms)),
      bytes: median(done.map((s) => s.bytes_to_complete)), requests: median(done.map((s) => s.requests_before_first)),
      longtasks: median(done.map((s) => s.longtasks)), load: median(xs.map((s) => s.load)),
    };
  }
  const pressed = xs.filter((s) => s.pressed && !s.refused && !s.failed && s.visible_ms !== null && s.shown_ms !== null && s.confirmed_ms !== null);
  const v = pressed.map((s) => s.visible_ms), c = pressed.map((s) => s.confirmed_ms);
  return {
    n: pressed.length, total: xs.length, refused: xs.filter((s) => s.refused).length, failed: xs.find((s) => s.failed)?.failed ?? null,
    visible: { med: median(v), best: best(v), worst: worst(v) },
    confirmed: { med: median(c), best: best(c), worst: worst(c) },
    server: median(pressed.map((s) => s.split?.server_ms)), link: median(pressed.map((s) => s.split?.link_ms)), script: median(pressed.map((s) => s.split?.script_ms)),
    load: median(xs.map((s) => s.load)),
  };
}

// Breaches of the brief's budgets (the table's MISS): a median over its budget by more than the margin.
export function breaches(samples, budget = BUDGET) {
  const bad = [];
  for (const row of rowsOf(samples)) {
    const key = `${row.kind} ${row.id} ${row.temp} ${row.view}`;
    const s = summarise(row);
    if (row.kind === 'screen') {
      if (s.first.med === null) bad.push(`${key}: no first content`);
      else if (s.first.med > budget.screen.first_ms * (1 + budget.margin)) bad.push(`${key}: first content ${Math.round(s.first.med)} ms, budget ${budget.screen.first_ms} ms`);
    } else if (s.n === 0) bad.push(`${key}: no press with a result in any sample`);
    else {
      if (s.visible.med > budget.button.visible_ms * (1 + budget.margin)) bad.push(`${key}: visible ${Math.round(s.visible.med)} ms, budget ${budget.button.visible_ms} ms`);
      if (s.confirmed.med > budget.button.confirmed_ms * (1 + budget.margin)) bad.push(`${key}: confirmed ${Math.round(s.confirmed.med)} ms, budget ${budget.button.confirmed_ms} ms`);
    }
  }
  return bad;
}

// The CI check's own rules, from one budget file (tests/lib/dash-speed-budget.json): the hard budgets on each
// screen's bytes and requests before first content (first-load samples), and the time ceilings (any sample). Long tasks
// are reported and not held: the browser counts them by wall clock, so a slower machine has more of them.
// `rows` is what the run was asked for (rowsAsked) and `reps` the samples of each. One sample missing or without all its
// times is a breach, so nothing passes by not being measured: a screen that never shows or never settles, a button never
// pressed, a press with no effect, no result or no answer, a request answered with an error, and an owner-only write
// refused in the suite's own run. So is a screen with no budget.
export function checkBudgets(samples, file, { suite, rows, reps }) {
  const bad = [];
  const ceil = file.time;
  const keyOf = (row) => `${row.kind} ${row.id} ${row.temp} ${row.view}`;
  const taken = rowsOf(samples);
  const counts = new Map(taken.map((row) => [keyOf(row), row.samples.length]));
  for (const row of rows) {
    const n = counts.get(keyOf(row)) ?? 0;
    if (n < reps) bad.push(`FAIL ${keyOf(row)}: ${n} of ${reps} samples taken`);
  }
  for (const row of taken) {
    const key = keyOf(row);
    const s = summarise(row);
    const xs = row.samples;
    if (row.kind === 'screen') {
      if (xs.some((x) => x.first_ms === null)) { bad.push(`FAIL ${key}: no first content`); continue; }
      if (s.first.med > ceil.first_ms) bad.push(`FAIL ${key}: first content ${Math.round(s.first.med)} ms over the ceiling ${ceil.first_ms} ms`);
      if (xs.some((x) => x.complete_ms === null)) bad.push(`FAIL ${key}: never settled: a request still open, a "still reading" line, or a page that goes on changing`);
      // the hard budgets are the new-profile load's: a cold load (server restarted, new profile) and a first load (running
      // server, new profile) carry the same bytes and requests, and the CI check runs the cheaper one (see the test file)
      if (row.temp !== 'first') continue;
      const b = file.screens[row.id];
      if (!b) { bad.push(`FAIL ${key}: no budget for this screen in the budget file`); continue; }
      if (s.bytes > b.bytes) bad.push(`FAIL ${key}: bytes to complete ${Math.round(s.bytes)} over the budget ${b.bytes}`);
      if (s.requests > b.requests) bad.push(`FAIL ${key}: requests before first content ${s.requests} over the budget ${b.requests}`);
    } else {
      const unpressed = xs.find((x) => !x.pressed);
      const answered = xs.filter((x) => x.pressed && !x.refused && !x.failed);
      if (s.refused && suite) bad.push(`FAIL ${key}: owner-only write refused 403 in the suite's own run`);
      if (s.failed) bad.push(`FAIL ${key}: its request was answered with an error, so there is no time to hold: ${s.failed}`);
      if (unpressed) bad.push(`FAIL ${key}: not pressed: ${unpressed.reason ?? 'no reason given'}`);
      if (answered.some((x) => x.visible_ms === null)) bad.push(`FAIL ${key}: the press changed nothing on the page`);
      if (answered.some((x) => x.shown_ms === null)) bad.push(`FAIL ${key}: the page never showed the press's result`);
      else if (answered.some((x) => x.confirmed_ms === null)) bad.push(`FAIL ${key}: its request was never sent, or never answered`);
      if (s.visible.med !== null && s.visible.med > ceil.visible_ms) bad.push(`FAIL ${key}: visible ${Math.round(s.visible.med)} ms over the ceiling ${ceil.visible_ms} ms`);
      if (s.confirmed.med !== null && s.confirmed.med > ceil.confirmed_ms) bad.push(`FAIL ${key}: confirmed ${Math.round(s.confirmed.med)} ms over the ceiling ${ceil.confirmed_ms} ms`);
    }
  }
  return bad;
}

// ---- the table ----

const f = (x) => (x === null || x === undefined ? '-' : `${Math.round(x)}`);
const verdictOf = (v, budget) => (v === null ? 'no value' : v <= budget ? 'within' : v <= budget * (1 + BUDGET.margin) ? 'at the line' : 'MISS');

// The table: the header (method, true reps per row, load, environment), the screens, the buttons, the buttons not
// timed, and the misses worst first. Data: the JSON the measurement writes (`{ meta, samples }`), one or more.
export function report(samples, meta = {}) {
  const rows = rowsOf(samples);
  const sums = rows.map((row) => ({ row, s: summarise(row) }));
  const ns = sums.map((x) => x.s.n);
  const reps = meta.reps ?? Math.max(0, ...sums.map((x) => x.s.total));
  const out = [];
  out.push(`# b108 measure: the dashboard on the fixture box`);
  out.push('');
  out.push(`Reps: ${reps} requested; ${ns.length ? `${Math.min(...ns)} to ${Math.max(...ns)} completed samples per row` : 'no rows'} (n in each row is the completed samples; a refused or unpressed sample is not counted).`);
  out.push(`Run: ${meta.suite ? 'under the suite (clean environment, the box\'s stand-in cel)' : 'a direct run'}; CEL_ROLE ${meta.role ?? 'unknown'} in the environment that ran the dashboard (${meta.role === 'set' ? 'an agent\'s dashboard: owner-only writes are refused 403 and are rows that say so' : 'the owner\'s dashboard: owner-only writes are timed'}).`);
  out.push(`Views: laptop = 1280x800 on the box's own loopback link; phone = 375x780 on an emulated 40 ms, 10 Mbit/s link. Temps: cold = a restarted server and a new profile per sample; first = a running server that has read every screen, a new profile per sample; warm = the same server and profile, loaded once before.`);
  out.push(`Each cell: median, with best (fastest) and worst (slowest) of its n samples. load = the 1-minute load average when each sample started (median). Budgets: first content ${BUDGET.screen.first_ms} ms; a button's effect ${BUDGET.button.visible_ms} ms; its confirmed result ${BUDGET.button.confirmed_ms} ms. within / at the line (up to ${BUDGET.margin * 100}% over) / MISS.`);
  out.push(`Split (ms of the median): server = a request waiting on the server; link = connecting, sending or downloading (on the slow link: 40 ms, 10 Mbit/s); script = the page's own JavaScript and rendering.`);
  out.push('');
  const loads = new Map();
  for (const x of sums) { const k = `${x.row.view} ${x.row.temp}`; if (!loads.has(k)) loads.set(k, []); loads.get(k).push(...x.row.samples.map((s) => s.load)); }
  out.push('Load by view and temperature (1-minute load average at each sample: median, min, max):');
  for (const [k, xs] of [...loads.entries()].sort()) out.push(`- ${k}: median ${f(median(xs))}, min ${f(best(xs))}, max ${f(worst(xs))} (${xs.length} samples)`);
  out.push('');
  out.push('## Screens');
  out.push('');
  out.push('| screen | view | temp | n | first median | first best | first worst | complete median | complete best | complete worst | budget | verdict | server | link | script | bytes to complete | requests before first | long tasks | load |');
  out.push('|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|');
  for (const { row, s } of sums.filter((x) => x.row.kind === 'screen')) {
    const n = `${s.n}/${s.total}`;
    out.push(`| ${row.id} | ${row.view} | ${row.temp} | ${n} | ${f(s.first.med)} | ${f(s.first.best)} | ${f(s.first.worst)} | ${f(s.complete.med)} | ${f(s.complete.best)} | ${f(s.complete.worst)} | ${BUDGET.screen.first_ms} | ${verdictOf(s.first.med, BUDGET.screen.first_ms)} | ${f(s.server)} | ${f(s.link)} | ${f(s.script)} | ${f(s.bytes)} | ${f(s.requests)} | ${f(s.longtasks)} | ${f(s.load)} |`);
  }
  out.push('');
  out.push('## Buttons');
  out.push('');
  out.push('| button | view | temp | n | visible median | visible best | visible worst | confirmed median | confirmed best | confirmed worst | budget | verdict | server | link | script | load |');
  out.push('|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|');
  for (const { row, s } of sums.filter((x) => x.row.kind === 'button')) {
    if (s.refused && s.n === 0) {
      out.push(`| ${row.id} | ${row.view} | ${row.temp} | 0/${s.total} | - | - | - | - | - | - | ${BUDGET.button.visible_ms} / ${BUDGET.button.confirmed_ms} | refused 403: owner-only write from an agent's dashboard, not timed in this run | - | - | - | ${f(s.load)} |`);
      continue;
    }
    const verdict = s.failed ? `answered with an error: ${s.failed.slice(0, 80).replaceAll('|', '/')}` : `${verdictOf(s.visible.med, BUDGET.button.visible_ms)} / ${verdictOf(s.confirmed.med, BUDGET.button.confirmed_ms)}`;
    out.push(`| ${row.id} | ${row.view} | ${row.temp} | ${s.n}/${s.total} | ${f(s.visible.med)} | ${f(s.visible.best)} | ${f(s.visible.worst)} | ${f(s.confirmed.med)} | ${f(s.confirmed.best)} | ${f(s.confirmed.worst)} | ${BUDGET.button.visible_ms} / ${BUDGET.button.confirmed_ms} | ${verdict} | ${f(s.server)} | ${f(s.link)} | ${f(s.script)} | ${f(s.load)} |`);
  }
  out.push('');
  out.push('## Not timed');
  out.push('');
  out.push('| button | why |');
  out.push('|---|---|');
  for (const b of BUTTONS.filter((x) => x.reason)) out.push(`| ${b.id} | ${b.reason} |`);
  out.push('');
  out.push('## Misses, worst first');
  out.push('');
  const misses = [];
  for (const { row, s } of sums) {
    if (row.kind === 'screen' && s.first.med !== null && s.first.med > BUDGET.screen.first_ms) misses.push([s.first.med / BUDGET.screen.first_ms, `screen ${row.id} ${row.temp} ${row.view}: first content ${f(s.first.med)} ms (server ${f(s.server)}, link ${f(s.link)}, script ${f(s.script)}), ${f(s.requests)} requests, ${f(s.bytes)} bytes`]);
    if (row.kind === 'button' && s.visible.med !== null && s.visible.med > BUDGET.button.visible_ms) misses.push([s.visible.med / BUDGET.button.visible_ms, `button ${row.id} ${row.temp} ${row.view}: visible ${f(s.visible.med)} ms`]);
  }
  for (const [r, text] of misses.sort((a, b) => b[0] - a[0])) out.push(`- ${text} (${r.toFixed(2)}x budget)`);
  return out.join('\n') + '\n';
}

// The command line: measure a fixture box, or report saved measurements.
const main = async () => {
  const args = process.argv.slice(2);
  const opt = (name, dflt) => { const i = args.indexOf(`--${name}`); return i >= 0 ? args[i + 1] : dflt; };
  if (args.includes('--report')) {
    const files = args.slice(args.indexOf('--report') + 1);
    const all = []; let meta = {};
    for (const file of files) { const d = JSON.parse(readFileSync(file, 'utf8')); all.push(...d.samples); meta = d.meta ?? meta; }
    process.stdout.write(report(all, meta));
    return;
  }
  const root = opt('box', null);
  if (!root || !existsSync(join(root, 'env.json'))) throw new Error('usage: dash-speed.mjs --box <root with env.json> [--reps 5] [--views laptop,phone] [--temps cold,first,warm] [--only screens,buttons] [--json FILE] [--md FILE] [--budget FILE] [--port N]');
  const box = JSON.parse(readFileSync(join(root, 'env.json'), 'utf8'));
  await checkBox(box);
  const reps = Number(opt('reps', 5));
  const views = opt('views', 'laptop,phone').split(',');
  const temps = opt('temps', 'cold,first,warm').split(',');
  const only = opt('only', 'screens,buttons').split(',');
  // outside the suite a port must be named: port 0 (the kernel's own) is honoured only under the suite's grant
  const port = Number(opt('port', 0));
  const buttonsOpt = opt('buttons', null);
  const buttonIds = buttonsOpt ? buttonsOpt.split(',') : null;
  pickedButtons(buttonIds); // an unknown id fails before any server starts
  if (port === LIVE_PORT || (!port && !process.env.CEL_SUITE_GRANT)) throw new Error(`--port <a free port, not ${LIVE_PORT}> is required outside the suite`);
  const started = Date.now();
  const meta = { reps, views, temps, only, buttons: buttonIds, box: box.counts, suite: !!process.env.CEL_SUITE_GRANT, role: process.env.CEL_ROLE ? 'set' : 'unset', at: new Date().toISOString() };
  const file = opt('json', null);
  const save = (samples) => { if (file) writeFileSync(file, JSON.stringify({ meta: { ...meta, wall_s: Math.round((Date.now() - started) / 1000) }, samples }, null, 1)); };
  const samples = await measure({ box, views, temps, reps, onlyScreens: only.includes('screens'), onlyButtons: only.includes('buttons'), buttonIds, port,
    sharedProfile: args.includes('--shared-profile'),
    onSample: (so_far) => save(so_far) });
  save(samples);
  const md = report(samples, meta);
  const mdFile = opt('md', null);
  if (mdFile) writeFileSync(mdFile, md);
  process.stdout.write(md);
  const budgetFile = opt('budget', null);
  if (budgetFile) {
    const file = JSON.parse(readFileSync(budgetFile, 'utf8'));
    const bad = checkBudgets(samples, file, { suite: meta.suite, rows: rowsAsked(meta), reps });
    if (bad.length) { console.error(bad.join('\n')); process.exitCode = 1; }
    else console.error('every screen and button is within its budget');
  }
};

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  main().catch((e) => { console.error(e.stack || String(e)); process.exit(1); });
}
