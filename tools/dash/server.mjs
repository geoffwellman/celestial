// cel dash server - ONE for the box, zero dependencies. Launched by
// lib/dash.sh with CEL_DASH_CONFIG (JSON: port, host, and
// workspaces [{name, wsdir, repos [{name, slug}], services, linearTeams,
// triggerState}]; name/wsdir/repos at the top level are the first workspace,
// the default for every page that still shows one at a time).
//
// Reads live state by shelling out to the same CLIs the roles use (cel,
// herdr, gh, yq) - no daemons. Of its own it keeps only small files in the
// dash state dir: the activity ring, seen marks, and the last good answer a
// restart paints first (saved.mjs). The CLI launcher defaults
// to the tailnet IP when available, otherwise loopback; --host overrides it.
// This private control surface requires trusted Host/Origin and CSRF checks.
import { createServer, request as httpRequest } from 'node:http';
import { connect } from 'node:net';
import { timingSafeEqual } from 'node:crypto';
import { errorLine, execFile } from './childerr.mjs';
import { readdirSync, existsSync, readFileSync, statSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { homedir } from 'node:os';
import { fileURLToPath } from 'node:url';

import { controlSecurity, internalError } from '../http-security.mjs';
import { listenPort } from '../under-suite.mjs';
import { createLive } from './live.mjs';
import { createV2 } from './v2.mjs';
import { listAnswerOf } from './backlog.mjs';
import { compressing, feedRoute } from './compress.mjs';
import { createShell } from './shell.mjs';
import { agentMarkOf, createActions } from './actions.mjs';
import { createMail } from './mail.mjs';
import { createCached, stampOf } from './cached.mjs';
import { liveTtl } from './livetalk.mjs';
import { createSaved } from './saved.mjs';
import { createTalk } from './talk.mjs';
import { createGemini } from './talk-gemini.mjs';
import { createOpenAI } from './talk-openai.mjs';
import { createQwen } from './talk-qwen.mjs';
import { checksOf } from './forge.mjs';
import { callOf, kindOf, outcomeHeaders, outcomeOfCall } from './outcome.mjs';
const cfg = JSON.parse(process.env.CEL_DASH_CONFIG || '{}');
// One server carries every workspace; a config without the list (an old
// launcher, a test fixture) is a list of one.
const WORKSPACES = Array.isArray(cfg.workspaces) && cfg.workspaces.length ? cfg.workspaces
  : [{ name: cfg.name, wsdir: cfg.wsdir, repos: cfg.repos, services: cfg.services, linearTeams: cfg.linearTeams, triggerState: cfg.triggerState }];
if (!cfg.name) Object.assign(cfg, { name: WORKSPACES[0].name, wsdir: WORKSPACES[0].wsdir, repos: WORKSPACES[0].repos || [] });
// ?ws=<name> picks the workspace an /api/state read covers; absent means the
// first. Unknown is null, so the caller can say so rather than show another.
const wsOf = (name) => (name ? WORKSPACES.find((w) => w.name === name) || null : WORKSPACES[0]);
const wsParam = (req) => new URL(req.url || '/', 'http://x').searchParams.get('ws') || '';
// The plane's own directory name is the reader's choice, so resolve it from
// this file (tools/dash/server.mjs -> two levels up) the way bin/cel does.
const CEL_ROOT = process.env.CEL_ROOT || join(dirname(fileURLToPath(import.meta.url)), '..', '..');
const FX_DIR = process.env.CEL_EFFECTS_DIR || join(process.env.XDG_DATA_HOME || join(homedir(), '.local/share'), 'cel/vendor/canvasui');
const WORKTREES = join(homedir(), '.herdr', 'worktrees');
// Port 0 binds whatever the kernel hands out - a test seam, honoured only under
// this checkout's own suite (under-suite.mjs); anywhere else a
// configured 0 is refused, and no port at all is 7770. The Host and Origin checks are then built for the real
// port once it is known, before any request.
const secure = (port) => controlSecurity({
  host: cfg.host || '127.0.0.1', port,
  trustedOrigins: process.env.CEL_DASH_TRUSTED_ORIGINS,
  csrfToken: process.env.CEL_DASH_CSRF_TOKEN,
});
const PORT = listenPort(cfg.port, 7770);
// 0 given by hand means "any free port", and 7770 is the one that is not: refused, never guessed
if (cfg.port === 0 && PORT !== 0) {
  console.error('dash: port 0 is a test seam, refused outside the test suite: name a free port');
  process.exit(2);
}
const ANY_PORT = PORT === 0;
let security = ANY_PORT ? null : secure(PORT);
// files the classic page loads by name; anything else under / is not served
const STATIC_FILES = new Set(['/decisions.js', '/decisions.css', '/v2.js', '/v2.css']);
// THE APP (tools/dash/app): the factory screens on UI SDK. Vite builds it into
// app/dist, and the build is committed - a box installs from git and serves
// the build it pulled, with no npm and no network at install time. Each
// screen's path loads the one index and the app routes in the browser; its
// assets carry their content hash in the name, so they are cached for good.
const APP_DIST = new URL('./app/dist/', import.meta.url);
const APP_ROUTES = new Set(['/', '/pipelines', '/runs', '/inbox', '/decisions', '/activity', '/backlog', '/pulls', '/pr', '/risk', '/accounts', '/hosts', '/skills', '/settings', '/subagents', '/agents', '/talk', '/product']);
// a product's page by its path too: /product/<ws>/<name> or /product/<name> (names as workspace.yaml allows them)
const PRODUCT_PATH_FORM = /^\/product\/[A-Za-z0-9._-]+(\/[A-Za-z0-9._-]+)?\/?$/;
const isAppRoute = (path) => APP_ROUTES.has(path) || PRODUCT_PATH_FORM.test(path);
const APP_ASSET = /^\/assets\/[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)*\.(js|css)$/;
const pathOf = (url) => String(url || '').split('?')[0];
const UPDATE_DIR = process.env.CEL_UPDATE_DIR || join(process.env.XDG_DATA_HOME || join(homedir(), '.local/share'), 'cel/update');
// the dashboard's own files (activity ring, seen marks, usage ring) and the
// last good answers a restart serves first (saved.mjs), private to its user
const STATE_DIR = process.env.CEL_DASH_STATE_DIR || join(process.env.XDG_DATA_HOME || join(homedir(), '.local/share'), 'cel');
const saved = createSaved(join(STATE_DIR, 'dash-saved'));

// The steward writes this file hours after the dashboard booted, so it is read
// PER REQUEST and spliced into the shell below - a chip captured at startup
// would never appear at all. It holds either a release version (`0.3.0`) or,
// on the main channel, a distance and the sha the build came from
// (`main+7 d43910c`): on main the tag never moves, so a version is not a thing
// the chip can show. The classic page shows it as a chip, the app as a line.
const updateAvailable = () => {
  try {
    const v = readFileSync(join(UPDATE_DIR, 'available'), 'utf8').trim();
    const main = /^main\+([0-9]+)\b/.exec(v);
    if (main) return { main: main[1] };
    return /^[0-9][0-9a-zA-Z.\-]*$/.test(v) ? { version: v } : null;
  } catch { return null; }
};
// THE UPDATE HOLD (lib/update-hold.sh, b293), read per request as the marker is. A hold past its end is none. A file that is
// there and cannot be read is a hold all the same: cel update refuses it, so the line says so rather than offering an update.
// Where a hold stands the line says it instead of the offer, as the rule is in cel update.
const updateHold = () => {
  let raw;
  try { raw = readFileSync(join(UPDATE_DIR, 'hold.json'), 'utf8'); } catch (e) { return e.code === 'ENOENT' ? null : { unreadable: true }; }
  let h;
  try { h = JSON.parse(raw); } catch { return { unreadable: true }; }
  if (!h || typeof h.id !== 'string' || typeof h.placed_by !== 'string' || typeof h.until !== 'string' || typeof h.until_epoch !== 'number') return { unreadable: true };
  if (h.until_epoch * 1000 <= Date.now()) return null;
  return { id: h.id, by: h.placed_by === 'owner' ? 'the owner' : h.placed_by, why: typeof h.why === 'string' ? h.why : '',
    until: holdEnd(h.until_epoch) };
};
// When a hold ends, in the box's own zone (the zone this process runs in): the time alone when that is today, the date as well
// when it is not - a hold runs up to seven days, so a bare time can name the wrong day.
const holdEnd = (epoch) => {
  const d = new Date(epoch * 1000), n = new Date(), p = (x) => String(x).padStart(2, '0');
  const hm = `${p(d.getHours())}:${p(d.getMinutes())}`;
  const today = d.getFullYear() === n.getFullYear() && d.getMonth() === n.getMonth() && d.getDate() === n.getDate();
  return today ? hm : `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ${hm}`;
};
const holdNote = (h) => h.unreadable
  ? `update held: the hold file ${join(UPDATE_DIR, 'hold.json')} cannot be read, and cel update is refused until it is fixed`
  : `update held until ${h.until} (placed by ${h.by}: ${h.why}); cel update lift lifts it`;
const updateChip = () => {
  const hold = updateHold();
  if (hold) return `<span id="upd" title="${htmlText(holdNote(hold))}">${htmlText(hold.unreadable ? 'update held: hold file unreadable' : `update held until ${hold.until}`)}</span>`;
  const u = updateAvailable();
  if (!u) return '';
  if (u.main) return '<span id="upd" title="the steward saw new commits on main">main +' + u.main + ' \u2192 cel update</span>';
  return '<span id="upd" title="the steward saw a newer release">update available v' + u.version + ' \u2192 cel update</span>';
};
const updateNote = () => {
  const hold = updateHold();
  if (hold) return holdNote(hold);
  const u = updateAvailable();
  return !u ? '' : u.main ? `main +${u.main}: run cel update` : `update available v${u.version}: run cel update`;
};

const run = (cmd, args, timeout = 15000) =>
  new Promise((resolve) =>
    execFile(cmd, args, { timeout, maxBuffer: 4 * 1024 * 1024 }, (err, out) =>
      resolve(err ? null : out)));

// Per-key upstream caches, served stale-while-revalidate: tools/dash/cached.mjs.
const { cache, cached } = createCached({ owed: (key, at) => v2.owed(key, at) });

// WHO IS RUNNING, whichever terminal holds it: `cel agent list --json`, which
// is lib/rex.sh's cel_agent_list - Herdr's agents plus every managed Rex
// session, the one inventory launches, the budget and gc read. `herdr agent
// list` alone left every Rex agent (most orchestrators, lanes, core and their
// reviewers) off the dashboard. Each row keeps what the dashboard reads:
//   name, runtime (omp, pi, claude, opencode), status, cwd;
//   backend - 'herdr' or 'rex';
//   pane - its address: a Herdr pane id (w1:p2), the only kind /api/focus
//     focuses, or a Rex rex/<session>/<block>, never sent to a Herdr control;
//   workspace - the Celestial workspace directory its record names (a Rex
//     receipt does; Herdr records none), else null;
//   herdrWs - the Herdr sidebar workspace its pane sits in, whose label is
//     the name a person knows it by (null for Rex).
//   error - a turn that ended on an error (cel agent list's agent_error): its
//     message and when it ended (unix seconds); null for any other turn.
// One read every 8 s at most, about a third of a second on this box (Herdr
// answers in milliseconds; Rex receipts are each proven live). Past that,
// an ask gets the last good list at once and the read runs behind it
// (cached.mjs); only the dashboard's first ask after a start waits for it.
const agentRow = (a) => {
  const backend = String(a.backend || 'herdr');
  return {
    name: String(a.name || ''), runtime: a.agent || null, status: a.agent_status || 'unknown',
    cwd: String(a.cwd || ''), backend, pane: a.pane_id || null,
    workspace: backend === 'rex' && typeof a.workspace === 'string' && a.workspace ? a.workspace : null,
    herdrWs: backend === 'herdr' ? a.workspace_id || null : null,
    error: a.agent_error ? { message: String(a.agent_error.message || ''), since: Number(a.agent_error.since) || 0,
      next: Number(a.agent_error.next) || 0, kind: String(a.agent_error.kind || '') } : null,
    // what cel says the agent is (its role and class, its product and the PR it reviews) and what it
    // runs in (a sandbox id, or the box; a Rex window), with its memory, start and gateway pool
    role: typeof a.role === 'string' && a.role ? a.role : null,
    klass: typeof a.class === 'string' && a.class ? a.class : null,
    product: typeof a.product === 'string' && a.product ? a.product : null,
    repo: typeof a.repo === 'string' && a.repo ? a.repo : null,
    pr: Number(a.pr) > 0 ? Number(a.pr) : null,
    sandbox: typeof a.sandbox === 'string' && a.sandbox ? a.sandbox : null,
    rexWindow: typeof a.rex_window === 'string' && a.rex_window ? a.rex_window : null,
    // the Rex window's name, the session label it was opened under: the page names the window by it, not by its id
    rexHost: typeof a.rex_host === 'string' && a.rex_host ? a.rex_host : null,
    // the memory, start and gateway pool are not on the plain roster (--resources reads them): the dashboard reads them there
  };
};
// One read serves every feed of a page, and an ask made while it runs is answered with the roster from before. So a read
// that brings another roster than the last is said to the open pages here, whichever feed started it (b131); the same
// roster again says nothing.
let rosterSaid;
const agents = () => cached('agents', Number(process.env.CEL_DASH_AGENTS_TTL_MS) || KEYED_TTL(), async () => {
  const out = await run(join(CEL_ROOT, 'bin/cel'), ['agent', 'list', '--json']);
  try {
    const list = JSON.parse(out).result.agents;
    if (!Array.isArray(list)) return undefined;
    const rows = list.filter((a) => a && typeof a === 'object').map(agentRow);
    const now = JSON.stringify(rows);
    if (rosterSaid !== undefined && now !== rosterSaid) v2.arrived();
    rosterSaid = now;
    return rows;
  } catch { return undefined; }
}, [], () => v2.rosterStamp());

const wsLabels = () => cached('wslabels', 30000, async () => {
  const out = await run('herdr', ['workspace', 'list']);
  const m = {};
  try {
    for (const w of JSON.parse(out).result.workspaces || []) m[w.workspace_id] = w.label;
  } catch { return undefined; }
  return m;
}, {});

// The classic page's in-flight list: one workspace's open PRs from the v2
// reads (v2.mjs openFor) - the same per-repo reader and caches as every
// other card - with the repos it could not list and why.
const prs = (w) => cached(`prs:${w.name}`, 60000, async () => {
  const got = await v2.openFor(w.name);
  if (!got) return undefined;
  const all = got.rows.map((p) => ({
    repo: p.repo, number: p.number, title: p.title, branch: p.headRefName,
    url: p.url, draft: p.isDraft, review: p.review || 'NONE',
    author: p.author?.login || '',
    checks: checksOf(p.statusCheckRollup),
  }));
  // every repo unreadable is a failed read; one of several is a partial list
  if (got.repos && got.unreadable.length === got.repos) return undefined;
  return Object.assign(all, { unreadable: got.unreadable });
}, []);

const worktreeRows = async (w) => {
  const ag = await agents();
  const labels = await wsLabels();
  const rows = [];
  for (const r of w.repos || []) {
    const dir = join(WORKTREES, r.name);
    if (!existsSync(dir)) continue;
    for (const branch of readdirSync(dir)) {
      const path = join(dir, branch);
      const a = ag.find((x) => x.cwd === path);
      rows.push({
        repo: r.name, branch, path,
        agent: a ? a.runtime : null,
        pane: a ? a.pane : null,
        status: a ? a.status : null,
        label: (a && a.herdrWs && labels[a.herdrWs]) || branch,
      });
    }
  }
  return rows;
};

// Orchestrator-ish agents of this workspace (product agents and lanes,
// reviewers) - anything promptable that is not a worktree: standing in its
// directory, or - a Rex agent - recorded as its own (a reviewer stands in its
// review checkout). A Herdr pane is labelled as Herdr's sidebar names it, a
// Rex block by its agent's name.
const wsAgents = async (w) => {
  const ag = await agents();
  const labels = await wsLabels();
  return ag
    .filter((a) => (w.wsdir && a.workspace === w.wsdir) || (a.cwd && (a.cwd === w.wsdir || a.cwd.startsWith(w.wsdir + '/'))))
    .map((a) => ({
      agent: a.runtime, name: a.name, status: a.status, cwd: a.cwd, pane: a.pane, backend: a.backend,
      label: a.backend === 'herdr' ? (a.herdrWs && labels[a.herdrWs]) || a.pane : a.name || a.pane,
    }));
};

// Whose PRs count as "mine": the login behind the gh token the whole plane
// publishes and reviews with.
const viewer = () => cached('viewer', 3600000, async () => {
  const out = await run('gh', ['api', 'user', '-q', '.login'], 20000);
  return out === null ? undefined : out.trim();
}, '');

// The workspace inbox: agent-to-agent mail that deliberately never types
// into a pane, so the dashboard is where a human watches it move. Read
// through cel's export and cursor list (mail.mjs) - no cursor is touched here, looking is not reading.
const INBOX_DIR = process.env.CEL_INBOX_DIR || join(process.env.XDG_DATA_HOME || join(homedir(), '.local/share'), 'cel/inbox');
const TRIAGE_CACHE = () => process.env.CEL_TRIAGE_CACHE || join(INBOX_DIR, 'triage.cache');
// the mailbox as cel reads it (mail.mjs): the dashboard opens no mailbox or cursor file itself
const inboxMail = createMail({ inboxDir: INBOX_DIR, cel: () => process.env.CEL_DASH_CEL || join(CEL_ROOT, 'bin/cel') });
const triageRanks = () => {
  const out = new Map();
  let text;
  try { text = readFileSync(TRIAGE_CACHE(), 'utf8'); } catch { return out; }
  for (const line of text.split('\n')) {
    const [id, rank] = line.split('\t');
    const n = Number(rank);
    if (id && Number.isFinite(n)) out.set(id, n);
  }
  return out;
};
const inbox = (w) => cached(`inbox:${w.name}`, liveTtl(inboxMail.folderFiles().length ? KEYED_TTL() : REFRESH_MS), async () => {
  // the records and every read position, as cel gives them: the stamp below moves when either does
  const items = await inboxMail.rows(w.name);
  const cursors = await inboxMail.cursors(w.name);
  // Decisions are a LEDGER, not a queue: a `decision`/`blocked` item stays
  // open until a `resolution` record names its id, however many reads moved
  // the cursor past it. Resolution records themselves are bookkeeping and
  // never render as mail.
  const resolved = new Set(items.filter((it) => it.kind === 'resolution').map((it) => it.ref));
  const mail = items.filter((it) => it.kind !== 'resolution');
  const open = mail
    .filter((it) => (it.kind === 'decision' || it.kind === 'blocked') && !resolved.has(it.id))
    .map((it) => ({ id: it.id, ts: it.ts, to: it.to, from: it.from, kind: it.kind, message: it.message }));
  // unread is the contract's rule (docs/mailbox-contract.md): no cursor, an id above the mark, or a hole
  const marked = mail.map((it) => {
    const c = cursors.get(it.to);
    return { ...it, unread: !c || it.id > c.mark || c.holes.has(it.id) };
  });
  // The same order `cel inbox open --ranked` uses: a level per message from the
  // lib/triage.sh cache, else the kind's own default.
  const ranks = triageRanks();
  const KIND_RANK = { blocked: 3, decision: 2, escalation: 2, update: 1, status: 0 };
  for (const it of marked) it.rank = ranks.has(it.id) ? ranks.get(it.id) : (KIND_RANK[it.kind] ?? 0);
  // "Are the inboxes backed up?" should be answerable without counting rows:
  // per recipient, how many unread and how long the OLDEST has waited.
  const byWho = {};
  for (const it of marked) {
    const w = byWho[it.to] || (byWho[it.to] = { who: it.to, total: 0, unread: 0, oldest: null });
    w.total += 1;
    if (it.unread) { w.unread += 1; if (!w.oldest) w.oldest = it.ts; }
  }
  // Unread first, most urgent first inside that, newest first inside a level:
  // the top of this card is what a person should answer next, and read mail
  // keeps its old newest-first shape underneath.
  const shown = marked.slice(-40).reverse().sort((a, b) =>
    (Number(b.unread) - Number(a.unread)) || (b.rank - a.rank));
  return { items: shown, byWho: Object.values(byWho).sort((a, b) => b.unread - a.unread), open };
}, undefined, () => stampOf([...inboxMail.mailFiles(w.name), ...inboxMail.cursorFiles(w.name), TRIAGE_CACHE()]));

// My Linear queue, SCOPED TO THIS WORKSPACE's teams (repos' linear_team
// keys). A workspace dashboard that showed every ticket in the account would
// mix a client's board into your side project - the whole point of a
// workspace is that it bounds what you are looking at. No teams declared =
// no scoping possible = no card, rather than a misleading everything-list.
// Only when the key is in the environment; no key, no card, never an error.
const linear = (w) => cached(`linear:${w.name}`, 120000, async () => {
  if (!process.env.LINEAR_API_KEY) return null;
  const teams = w.linearTeams || [];
  if (!teams.length) return null;
  // TWO issue sets, deliberately. Active work is fetched unfiltered by state
  // so a busy board can never starve it, and finished work is fetched
  // SEPARATELY and capped - otherwise the most-recent-N would eventually be
  // all Done tickets and the columns that matter would empty out.
  //
  // `states` comes from the team itself: the kanban must show the statuses
  // this Linear team actually has, not a set we invented. Ordering needs the
  // TYPE as well as the position, because Linear positions are per-type and
  // "In Review" sits at 1002 here - sorting on position alone would file it
  // after Canceled.
  const ISSUE_FIELDS = `identifier title url priority priorityLabel updatedAt
              state { name type } team { key }`;
  const query = `query { organization { urlKey }
    teams(filter: { key: { in: ${JSON.stringify(teams)} } }) {
      nodes { key states(first: 40) { nodes { name type position color } } } }
    viewer { name
      active: assignedIssues(first: 60,
        filter: { state: { type: { nin: ["completed", "canceled", "duplicate"] } } },
        orderBy: updatedAt) { nodes { ${ISSUE_FIELDS} } }
      finished: assignedIssues(first: 15,
        filter: { state: { type: { in: ["completed", "canceled", "duplicate"] } } },
        orderBy: updatedAt) { nodes { ${ISSUE_FIELDS} } } } }`;
  try {
    const r = await fetch('https://api.linear.app/graphql', {
      method: 'POST',
      headers: { authorization: process.env.LINEAR_API_KEY, 'content-type': 'application/json' },
      body: JSON.stringify({ query }),
      signal: AbortSignal.timeout(15000),
    });
    if (!r.ok) return undefined;
    const j = await r.json();
    const v = j?.data?.viewer;
    const nodes = v && [...(v.active?.nodes || []), ...(v.finished?.nodes || [])];
    if (!nodes) return undefined;

    // One ordered column list across every team the workspace declares.
    // De-duplicated by name: two teams sharing "In Progress" is one column.
    const TYPE_RANK = { backlog: 0, unstarted: 1, started: 2, completed: 3, canceled: 4, duplicate: 5 };
    const seen = new Map();
    for (const t of j?.data?.teams?.nodes || []) {
      for (const s of t.states?.nodes || []) {
        if (!seen.has(s.name)) seen.set(s.name, s);
      }
    }
    const states = [...seen.values()].sort((a, b) =>
      (TYPE_RANK[a.type] ?? 9) - (TYPE_RANK[b.type] ?? 9) || a.position - b.position);

    return {
      me: v.name,
      urlKey: j.data.organization?.urlKey || '',
      teams,
      trigger: w.triggerState || '',
      states: states.map((s) => ({ name: s.name, type: s.type, color: s.color })),
      issues: nodes.filter((i) => teams.includes(i.team?.key)).map((i) => ({
        id: i.identifier, title: i.title, url: i.url, team: i.team?.key || '',
        state: i.state?.name || '', type: i.state?.type || '',
        // Linear's numeric priority is 0=none, 1=Urgent .. 4=Low, so "no
        // priority" sorts as if it were the MOST urgent thing you own. Remap
        // it to 5 so the column reads strictly most-urgent-first and unset
        // work falls to the bottom where it belongs.
        pri: i.priority === 0 || i.priority == null ? 5 : i.priority,
        priority: i.priorityLabel || '', updated: i.updatedAt,
      })).sort((a, b) => a.pri - b.pri || (a.updated < b.updated ? 1 : -1)),
    };
  } catch { return undefined; }
}, null);

// WHAT IS RUNNING ON A PORT, asked of the plane rather than re-derived here.
// `cel services --json` already joins the declared services to the previews
// `try` started and answers state, health, memory and reach; a second
// implementation in JavaScript would be a second answer to one question.
const services = (w) => cached(`services:${w.name}`, 5000, async () => {
  const out = await run(join(CEL_ROOT, 'bin/cel'), ['services', '--workspace', w.name, '--json'], 10000);
  // Always a list: a `cel` that fails or answers something else (an old
  // build, a wrapper, an error document) is a failed read, never `.filter`ed.
  try { const doc = JSON.parse(out); return Array.isArray(doc) ? doc : undefined; } catch { return undefined; }
}, []);

// THE PROXY ONLY CARRIES PORTS THIS WORKSPACE KNOWS. A tailnet neighbour who
// can reach the dashboard must not be able to browse this box's loopback by
// walking port numbers - so the allowed set is exactly the ports of the
// services and previews above, and everything else is 404.
const proxyPorts = async () => new Set((await Promise.all(WORKSPACES.map(services))).flat()
  .map((s) => Number(s.port)).filter((p) => Number.isInteger(p) && p > 0 && p < 65536));

// ...and only with the dash's own control token, the one its control
// endpoints require. A browser cannot set a header on a plain navigation, so
// the token may also arrive as `?cel_token=` (which is then parked in a
// cookie scoped to /svc/, because a dev server's own assets are fetched
// without the query string that got you there).
const COOKIE = 'cel_svc_token';
const tokenOk = (value) => {
  const supplied = String(value || '');
  if (supplied.length !== security.token.length) return false;
  try { return timingSafeEqual(Buffer.from(supplied), Buffer.from(security.token)); } catch { return false; }
};
const proxyToken = (req, url) => {
  if (tokenOk(req.headers['x-cel-csrf'])) return { ok: true, fromQuery: false };
  const q = url.searchParams.get('cel_token');
  if (tokenOk(q)) return { ok: true, fromQuery: true };
  const jar = String(req.headers.cookie || '').split(';')
    .map((c) => c.trim().split('='));
  const c = jar.find((p) => p[0] === COOKIE);
  if (c && tokenOk(decodeURIComponent(c[1] || ''))) return { ok: true, fromQuery: false };
  return { ok: false, fromQuery: false };
};

const SVC_RE = /^\/svc\/(\d{1,5})(\/[^?]*)?(\?.*)?$/;

// EVERY PRODUCT'S BACKLOG, asked of the plane (`cel backlog list --all
// --json`, lib/backlog.sh) whichever backend keeps it - never a file read
// here. A flat list of items, each tagged with its product; null when no
// product has an item, as before any backlog existed.
const backlog = (w) => cached(`backlog:${w.name}`, 15000, async () => {
  // a partial answer (status 1, b237) keeps the other products: its status is read here, not taken as no answer
  const r = await new Promise((resolve) => execFile(join(CEL_ROOT, 'bin/cel'), ['backlog', 'list', '--all', '--json', '--workspace', w.name],
    { timeout: 10000, maxBuffer: 4 * 1024 * 1024 }, (err, out) => resolve({ code: err ? (err.killed || err.signal ? null : err.code) : 0, out: out || '' })));
  const doc = listAnswerOf(r);
  return doc === null ? undefined : doc.length ? doc : null;
}, null);

// The joined view the page actually renders. A worktree and a PR on the same
// branch are one piece of work; a worktree with no agent AND no open PR is
// stale noise (cel gc food), collapsed to a count.
// A branch named for its ticket (ABC-3-slug) is the join between the fleet
// and the board, so the in-flight row can link straight to Linear.
const TICKET_RE = /^([A-Z][A-Z0-9]*-\d+)/;
const ticketOf = (branch, teams, urlKey) => {
  const m = TICKET_RE.exec(String(branch || '').toUpperCase());
  if (!m) return null;
  const id = m[1];
  if (teams.length && !teams.some((t) => id.startsWith(t + '-'))) return null;
  return { id, url: urlKey ? `https://linear.app/${urlKey}/issue/${id}` : null };
};

// Pane ids are herdr's coordinates, not names a human knows. Everything the
// dashboard SHOWS resolves to the label from the sidebar, with the id kept
// only as a tooltip and as the address the prompt/focus endpoints need.
const paneNames = async () => {
  const ag = await agents();
  const labels = await wsLabels();
  const m = {};
  for (const a of ag) if (a.pane) m[a.pane] = a.name || (a.herdrWs && labels[a.herdrWs]) || a.pane;
  return m;
};

// The box's workspace registry. Box material (box services, subscriptions,
// the gateway panel) is drawn once, by the one dashboard for the box.
const REGISTRY = () => process.env.CEL_REGISTRY || join(process.env.XDG_DATA_HOME || join(homedir(), '.local/share'), 'cel/registry.yaml');

// The Subscriptions card is `cel quota --json`, the rows `cel quota` prints.
// The fleet document is a cached copy of the same list and is only the
// fallback when the live read fails.
const subscriptions = () => cached('subs', 60000, async () => {
  try {
    const q = JSON.parse(await run(join(CEL_ROOT, 'bin/cel'), ['quota', '--json'], 45000) || '{}');
    if (Array.isArray(q.subscriptions)) return q.subscriptions;
  } catch { /* fall through to the cached copy */ }
  try {
    const doc = JSON.parse(await run(join(CEL_ROOT, 'bin/cel'), ['fleet', '--json'], 20000));
    return Array.isArray(doc.subscriptions) ? doc.subscriptions : [];
  } catch { return undefined; }
}, []);

// The gateway's own web panel. It listens on loopback only, so the
// card links it only when this page is itself being viewed on loopback - over
// the ssh tunnel, or on the box - and shows the tunnel line otherwise. A link
// that works only on the box, shown on the tailnet, is an invitation to
// expose the panel to make it work.
const gatewayPanel = () => cached('gwpanel', 600000, async () => {
  const out = await run(join(CEL_ROOT, 'bin/cel'), ['gateway', 'panel', '--json'], 8000);
  if (out === null) return undefined;
  try {
    const d = JSON.parse(out || 'null');
    return d && d.url ? { url: String(d.url), ssh: String(d.ssh || '') } : null;
  } catch { return undefined; }
}, null);
const isLoopback = (addr) => /^(127\.|::1$|::ffff:127\.)/.test(String(addr || ''));

// NEEDS YOU: the owner's decisions across every workspace, read from
// `cel decide list --json` so the board and the CLI cannot disagree about
// what is open. Answering goes back through `cel decide answer|drop` - one
// writer path, so the asker is told through its inbox exactly as from a shell.
// How often the page polls; a test sets it short so "two refreshes" is seconds.
const REFRESH_MS = Math.min(8000, Math.max(500, Number(cfg.refreshMs) || 8000));
// The decision each id is in, as the last list read had it: its workspace, the
// list's own `me` for a workspace this dashboard does not know, and whether it is an owner's to-do.
const decisionAt = new Map();
// A busy box has taken over ten seconds for this read: the limit is generous,
// since a read cut short leaves the screen saying it is still reading.
// The cards the owner put off (cel decide defer) are not in the queue, so not in this list or its counts:
// the Inbox's Deferred tab reads them from `deferredServed`, read beside it. A read that fails keeps the last.
let deferredServed = [];
const parseLines = (out) => out.split('\n').filter(Boolean).flatMap((l) => { try { return [JSON.parse(l)]; } catch { return []; } });
// When each card was answered, dropped or put off here: a read that began before that still lists it, so it is left out of
// that read, and the card he has just answered does not come back until the next one. A read that begins later is believed.
const goneAt = new Map();
// `cel decide list` exits 1 when a mailbox could not be read, with the other workspaces' cards on its output: those are
// shown. A run that failed with no card on it is a failed read, and the last list stands.
const listCards = (...more) => new Promise((resolve) =>
  execFile(join(CEL_ROOT, 'bin/cel'), ['decide', 'list', '--json', ...more], { timeout: 30000, maxBuffer: 4 * 1024 * 1024 }, (err, out) => {
    const cards = parseLines(out || '');
    resolve(!err || (err.code === 1 && cards.length) ? cards : null);
  }));
const readDecisions = async () => {
  const began = Date.now();
  for (const [id, at] of goneAt) if (began - at > 120000) goneAt.delete(id); // longer than any read runs
  const still = (d) => !(goneAt.get(String(d?.id)) >= began);
  const [open, later] = await Promise.all([listCards(), listCards('--deferred')]);
  if (open === null) return undefined;
  const list = open.filter(still);
  if (later !== null) deferredServed = later.filter(still);
  decisionAt.clear();
  for (const d of [...list, ...deferredServed]) if (d && d.id !== undefined) decisionAt.set(String(d.id), { ws: d.workspace || null, me: d.me || null, todo: d.todo === true });
  return list;
};
// `cel decide list` reads each workspace's mail (lib/decide.sh) and nothing else, and writes nothing: those
// files' stamp (path, mtime, size) says when the answer may have changed, so it is read again then, and otherwise
// every five minutes (a net for a change no file shows), not every REFRESH_MS. While a talk is live it is read
// within seconds, as every feed is.
const KEYED_TTL = () => Number(process.env.CEL_DASH_KEYED_TTL_MS) || 300000;
const inboxFilesNow = () => inboxMail.folderFiles();
const inboxStamp = () => inboxFilesNow().map((f) => { try { const st = statSync(f); return `${f}:${st.mtimeMs}:${st.size}`; } catch { return `${f}:-`; } }).join('|');
const decisions = () => cached('decisions', liveTtl(inboxFilesNow().length ? KEYED_TTL() : REFRESH_MS), readDecisions, [], inboxStamp, { join: true });
// The decisions answer is current for the inbox files when its last good read began at their stamp now: a failed read
// never moves that stamp, so a failed read of files that have moved is not current. v2's sharedOf keeps a composed
// answer only while this holds (one source of truth for the stamp: inboxStamp).
const decisionsFresh = () => { const e = cache.decisions; return !!e && e.v !== undefined && e.probe === inboxStamp(); };
// An answer cel has recorded leaves the served list at once, so the page redraws
// without waiting for another whole read.
const dropServed = (key) => {
  goneAt.set(key, Date.now());
  const e = cache.decisions;
  if (e && Array.isArray(e.v)) { e.v = e.v.filter((x) => String(x.id) !== key); e.t = 0; }
  deferredServed = deferredServed.filter((x) => String(x.id) !== key);
};
// cel's refusal as the dashboard says it: cel's last words on stderr, its verb's
// prefix off.
const runSaid = (cmd, args, timeout) => new Promise((resolve) =>
  execFile(cmd, args, { timeout, maxBuffer: 4 * 1024 * 1024 }, (err, out, errOut) => {
    if (!err) return resolve({ ok: true });
    // cel's `die` and its refusals print to stdout, in colour and with a mark; a
    // label refusal prints to stderr: the last line of either is its words
    resolve({ ok: false, ...callOf(err), said: errorLine(`${out}\n${errOut}`).replace(/^cel decide [a-z-]+: /, '') });
  }));

// Grouped by workspace, and inside a group: urgent first, then what blocks
// something, then oldest - the order an owner should answer in.
const decisionRank = (d) => (d.urgent ? 0 : 2) + ((d.blocks || '') ? 0 : 1);
const orderDecisions = (list) => [...list].sort((a, b) =>
  decisionRank(a) - decisionRank(b) || (b.age_secs || 0) - (a.age_secs || 0));
const groupDecisions = (list) => {
  const by = new Map();
  for (const d of orderDecisions(list)) {
    const ws = d.workspace || '?';
    if (!by.has(ws)) by.set(ws, []);
    by.get(ws).push(d);
  }
  return [...by.entries()].map(([workspace, items]) => ({
    workspace, count: items.length,
    urgent: items.filter((d) => d.urgent).length,
    recommended: items.filter((d) => d.recommended).length,
    items,
  })).sort((a, b) => b.urgent - a.urgent || a.workspace.localeCompare(b.workspace));
};

// This login's person in a workspace (`me:` in its own workspace.local.yaml,
// as lib/workspace.sh ws_me reads it), or null. Shown as `me`; the per-card
// `me`, `mine` and `answerable` come from `cel decide list --json` itself.
// The login's person in a workspace: `me:` in its workspace.local.yaml, read now.
// undefined when the file cannot be read; null when it names no person.
const meRead = async (w) => {
  const f = join(w.wsdir || '', 'workspace.local.yaml');
  if (!w.wsdir || !existsSync(f)) return null;
  const out = await run('yq', ['-r', '.me | if type == "string" then . else "" end', f]);
  return out === null ? undefined : (out.trim() || null);
};
const meOf = (w) => cached(`me:${w.name}`, 15000, () => meRead(w), null);

// One answer, one `cel decide` call: the single and the bulk endpoint share
// it so "accept all" cannot take a path the guarded single answer does not.
// It answers AS this login's person (`--by <me>`) where the decision's
// workspace names one; with no me it answers as `dashboard`, as always, and
// only an unrouted decision - a routed one waits for its people. An owner
// TO-DO (`todo: true`) has its own three answers, `action: "todo"` with
// `outcome` task (`value` its name, optional), not_for_me (`value` his
// reason, required) or done - as `cel decide answer <id> <outcome>`.
const TODO_OUTCOMES = ['task', 'not_for_me', 'done'];
// `cel decide` judges each answer under the mailbox lock - who may answer it
// (routing and `me:`), the option, the label the page showed (a re-ask moves
// options), an owner's to-do - and refuses with its own words, which come back
// as the 409. So nothing here reads the whole list before an answer. The one
// thing it needs is who the answer is by: the decision's workspace, from the
// last list read, and that workspace's `me:`, read now. A list read is taken
// only for an id the last one did not name.
// `defer` puts a card off until `value` (later, tomorrow, next-week, an ISO time or landed:<repo>#<n>);
// `answer` with `ifRecommended` also says the recommendation the page showed: cel refuses it when the question recommends another option.
const DEFER_UNTIL = /^(later|tomorrow|next-week|landed:[^\s#]{1,100}#\d{1,9}|\d{4}-\d\d-\d\d([T ]\d\d:\d\d(:\d\d)?(Z|[+-]\d\d:?\d\d)?)?)$/;
// one command a write runs: how it ended as a call (outcome.mjs), with its output
const runCall = (cmd, args, timeout) => new Promise((resolve) =>
  execFile(cmd, args, { timeout, maxBuffer: 4 * 1024 * 1024 }, (err, out) => resolve({ ...callOf(err), out: String(out || '') })));
const decideOne = async ({ id, action, value, option, label, outcome, ifRecommended }) => {
  const v = String(value || '').trim();
  if (!/^\d{10,25}$/.test(String(id || ''))) return { code: 400, error: 'bad decision id' };
  if (!['answer', 'drop', 'todo', 'defer'].includes(action)) return { code: 400, error: 'action must be answer, drop, todo or defer' };
  if (action === 'defer' && !DEFER_UNTIL.test(v)) return { code: 400, error: 'defer until later, tomorrow, next-week, a time or landed:<repo>#<number>' };
  const todo = action === 'todo';
  if (todo && !TODO_OUTCOMES.includes(outcome)) return { code: 400, error: 'outcome must be task, not_for_me or done' };
  if (todo && outcome === 'not_for_me' && !v) return { code: 400, error: 'a reason is required' };
  if (todo && v.length > 2000) return { code: 400, error: 'a reason or task name is at most 2000 characters' };
  const byIndex = action === 'answer' && option !== undefined && option !== null;
  if (byIndex && !(Number.isInteger(option) && option >= 1 && option <= 99)) return { code: 400, error: 'bad option' };
  // the label the page showed for that number, when it sends one: cel checks it again under the mailbox lock
  const shown = byIndex && label !== undefined && label !== null ? String(label) : null;
  // the recommendation the page showed, when it goes with the recommendation: only with the option and label it goes with
  const ifRec = ifRecommended === undefined || ifRecommended === null ? null : ifRecommended;
  if (ifRec !== null && !(byIndex && shown !== null && Number.isInteger(ifRec) && ifRec >= 1 && ifRec <= 99)) return { code: 400, error: 'a recommendation is checked with the option and label the page showed' };
  if (!todo && !byIndex && (!v || v.length > 2000)) return { code: 400, error: action === 'drop' ? 'a reason is required' : 'an answer is required' };
  const key = String(id);
  if (!decisionAt.has(key)) {
    if ((await readDecisions()) === undefined) return { code: 503, error: 'could not read the open decisions just now - nothing recorded; try again', kind: 'refused' };
    if (!decisionAt.has(key)) return { code: 409, error: 'not recorded: already answered, or no such decision' };
  }
  const at = decisionAt.get(key);
  if (todo !== (at.todo === true) && action !== 'drop' && action !== 'defer') {
    return { code: 409, error: at.todo === true ? 'an owner to-do: answer it task, not for me or done' : 'not an owner to-do: answer it with an option or in words' };
  }
  // a to-do's not for me needs its reason, so a batch's drop of one is refused in the page's own words
  if (action === 'drop' && at.todo === true) return { code: 409, error: 'Not for me needs a reason for each to-do, so answer to-dos one at a time.' };
  const by = (at.ws && wsOf(at.ws) ? await meRead(wsOf(at.ws)) : at.me) || 'dashboard';
  const args = action === 'drop'
    ? ['decide', 'drop', key, '--why', v, '--by', by]
    : action === 'defer' ? ['decide', 'defer', key, '--until', v, '--by', by]
    : todo ? ['decide', 'answer', key, outcome,
      ...(outcome === 'task' && v ? ['--name', v] : []), ...(outcome === 'not_for_me' ? ['--reason', v] : []), '--by', by]
      : byIndex ? ['decide', 'answer', key, '--option', String(option), ...(shown !== null ? ['--label', shown] : []), ...(ifRec !== null ? ['--if-recommended', String(ifRec)] : []), '--by', by]
        : ['decide', 'answer', key, '--text', v, '--by', by];
  const r = await runSaid(join(CEL_ROOT, 'bin/cel'), args, 30000);
  if (!r.ok) {
    // a refusal can mean the question moved on: the next read is a fresh one, never the list read before it
    delete cache.decisions;
    // cel ran and refused in its own words, or never ran; a cel that was stopped or gave no answer may have recorded it
    return { code: 409, error: r.said || 'cel decide did not answer - the answer may or may not have been recorded; look again', kind: outcomeOfCall(r) };
  }
  decisionAt.delete(key);
  dropServed(key);
  v2.dropFeeds();
  return { code: 200 };
};

// The reads behind /api/state that take seconds on a busy box - gh, Linear,
// `cel quota`, `cel services`, `cel gateway panel` - against the ones that
// answer at once: the roster, decisions, inbox, backlog. A cold start's first
// answer (`fast`) does not wait for a slow read that has no value yet: it
// answers that part empty and names it in `loading`.
const hasValue = (key) => !!cache[key] && cache[key].v !== undefined;
const state = async (req, w, fast = false) => {
  const loading = [];
  const slowRead = (name, key, read, empty) => {
    const p = read();
    if (!fast || hasValue(key)) return p;
    p.catch(() => {});
    loading.push(name);
    return empty;
  };
  // A ROUTINE NOTICE (cel decide notice: routine: true) asks the owner
  // nothing: never in needs-you nor its counts, kept apart as `notices`.
  const open = await decisions();
  const needsYou = orderDecisions(open.filter((d) => !d.routine));
  const notices = orderDecisions(open.filter((d) => d.routine));
  const needsYouGroups = groupDecisions(needsYou);
  const [wts, prList, ags, bl, me, mail, lin, pnames, subs, svcs, gwp, person] = await Promise.all([worktreeRows(w),
    slowRead('prs', `prs:${w.name}`, () => prs(w), []), wsAgents(w), backlog(w), slowRead('viewer', 'viewer', viewer, ''),
    inbox(w), slowRead('linear', `linear:${w.name}`, () => linear(w), null), paneNames(),
    slowRead('subscriptions', 'subs', subscriptions, []), slowRead('services', `services:${w.name}`, () => services(w), []),
    slowRead('gatewayPanel', 'gwpanel', gatewayPanel, null), meOf(w)]);
  // A partition, not a new query: `cel services --json` tags every row with
  // the workspace that owns it, and `box` (`host` for one day, still read)
  // is the tag for what belongs to nobody. A workspace's panel lists its own
  // rows only.
  const onBox = (x) => x.workspace === 'box' || x.workspace === 'host';
  const wsServices = svcs.filter((x) => !onBox(x));
  const boxServices = svcs.filter(onBox);
  // an inbox line addressed to or from a pane shows that pane's name
  for (const m2 of mail.items) {
    m2.fromName = /^[A-Za-z0-9]+:[A-Za-z0-9]+$/.test(m2.from) ? (pnames[m2.from] || m2.from) : m2.from;
    m2.toName = /^[A-Za-z0-9]+:[A-Za-z0-9]+$/.test(m2.to) ? (pnames[m2.to] || m2.to) : m2.to;
  }
  const byBranch = Object.fromEntries(prList.map((p) => [`${p.repo}/${p.branch}`, p]));
  const claimed = new Set();
  const inflight = [];
  const stale = [];
  for (const w of wts) {
    const pr = byBranch[`${w.repo}/${w.branch}`] || null;
    if (pr) claimed.add(pr);
    if (!pr && !w.agent) { stale.push(w); continue; }
    inflight.push({ ...w, pr });
  }
  for (const p of prList) if (!claimed.has(p)) inflight.push({ repo: p.repo, branch: p.branch, agent: null, pane: null, status: null, pr: p });
  // attach the ticket each branch names, if any
  for (const it of inflight) it.ticket = ticketOf(it.branch, lin?.teams || [], lin?.urlKey || '');

  const attention = [];
  for (const it of inflight) {
    const p = it.pr;
    if (p && !p.draft && p.review === 'APPROVED' && p.checks !== 'failing')
      attention.push({ kind: 'merge', text: `${p.repo}#${p.number} approved${p.checks === 'green' ? ', checks green' : ''} - ready for YOUR merge`, title: p.title, url: p.url });
    else if (p && p.checks === 'failing')
      attention.push({ kind: 'red', text: `${p.repo}#${p.number} checks FAILING${it.agent ? ` (${it.status} ${it.agent} on it)` : ' - nobody on it'}`, title: p.title, url: p.url });
    else if (p && p.review === 'CHANGES_REQUESTED' && (!it.agent || it.status !== 'working'))
      attention.push({ kind: 'stall', text: `${p.repo}#${p.number} changes requested, ${it.agent ? `worker ${it.status}` : 'no worker on the branch'}`, title: p.title, url: p.url });
    if (it.status === 'blocked')
      attention.push({ kind: 'blocked', text: `${it.repo}/${it.branch}: agent BLOCKED, waiting on input`, title: it.label, url: null });
  }
  for (const a of ags) if (a.status === 'blocked')
    attention.push({ kind: 'blocked', text: `${a.label}: agent BLOCKED, waiting on input`, title: a.cwd, url: null });
  // Aged unread mail needs attention, but is not proof that delivery failed:
  // Claude hooks run only at turn boundaries; idle wake is runtime-specific.
  const stuck = mail.items.filter((m) => m.unread && Date.now() - new Date(m.ts).getTime() > 1800e3);
  if (stuck.length)
    attention.push({ kind: 'stall',
      text: `${stuck.length} inbox item(s) unread 30m+ (to ${[...new Set(stuck.map((m) => m.to))].join(', ')}) - check the recipient's inbox/runtime`,
      title: stuck[0].message.slice(0, 90), url: null });

  return {
    workspace: w.name, workspaces: WORKSPACES.map((x) => x.name), updated: new Date().toISOString(), viewer: me, me: person,
    attention, inflight, stale: stale.map((w) => `${w.repo}/${w.branch}`),
    // the repos whose PRs could not be listed, and why
    prsUnreadable: prList.unreadable || [],
    agents: ags, services: wsServices, boxServices, backlog: bl, inbox: mail.items, inboxBy: mail.byWho, inboxOpen: mail.open || [], needsYou, needsYouGroups, notices, linear: lin,
    // One list, two doors: a signed-in subscription and a gateway account are
    // the same thing to whoever is reading the card - `source` says which, and
    // `cel fleet` decided both before this line ran.
    subscriptions: subs,
    // the socket, never X-Forwarded-For: a header is whatever the client says
    gatewayPanel: gwp ? { ...gwp, loopback: isLoopback(req && req.socket && req.socket.remoteAddress) } : null,
    ...(loading.length ? { loading } : {}),
  };
};

const htmlText = (value) => String(value ?? '').replace(/[&<>"]/g,
  (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));


const readBody = async (req, max = 20000) => {
  let body = '';
  for await (const c of req) { body += c; if (body.length > max) throw new Error('body too large'); }
  return JSON.parse(body || '{}');
};

// THE CLIENT LOG LINE: the only fields a page may send that reach the log, each cut to its length with control characters
// removed (a page cannot split or forge a line). Any other field is dropped unread.
const CLIENT_FIELDS = { event: 40, detail: 300, page: 40, id: 80, type: 40, place: 60 };
function clientLine(body) {
  const fields = body && typeof body === 'object' && !Array.isArray(body) ? body : {};
  const line = Object.entries(CLIENT_FIELDS)
    .filter(([name]) => fields[name] != null)
    .map(([name, max]) => `${name}=${String(fields[name]).replace(/[\x00-\x1f\x7f-\x9f]/g, '').slice(0, max)}`)
    .join(' ');
  return line || 'empty';
}

// One line per request on stderr (so it lands in the dash log). Without it,
// "I refreshed and nothing changed" is unanswerable: you cannot tell a stale
// browser from a request that never arrived.
// A log line is a place a secret can end up: the proxy accepts its control
// token as a query parameter, so every request line is redacted here, in the
// one function that writes it, rather than at each call site.
const SECRET_PARAMS = /\b(cel_token|token|access_token|authorization|api_key|key)=[^&\s]*/gi;
const safeUrl = (url) => String(url || '').replace(SECRET_PARAMS, (m) => `${m.split('=')[0]}=REDACTED`);

const logReq = (req, code) => {
  const ua = String(req.headers['user-agent'] || '-').slice(0, 40);
  console.error(`${new Date().toISOString()} ${req.method} ${safeUrl(req.url)} ${code} ${req.headers.host || '-'} "${ua}"`);
};

// the v2 page's feeds and its one named-action door
const v2 = createV2({ cfg, run, cached, cache, CEL_ROOT, inboxMail, REGISTRY, agents, STATE_DIR, saved, decisions, decisionsFresh, deferredDecisions: () => deferredServed,
  talkStatus: (url) => talk.status(url) });
// the dashboard shell's reads (the rail's counts, the host card), in process through the v2 handler
const shell = createShell({ v2: v2.handle, box: cfg.previewBox ? () => cfg.previewBox : undefined });
const actions = createActions({ bin: process.env.CEL_DASH_CEL || join(CEL_ROOT, 'bin/cel'), workspaces: () => WORKSPACES.map((w) => w.name), withheldPr: (ws, repo) => v2.withheldPr(ws, repo) });

// Talk (talk.mjs): a voice talk with a product's lead, or with core. The
// provider key stays in this process's environment; the browser only ever
// gets a session token.
const talk = createTalk({
  run, CEL_ROOT, STATE_DIR,
  CEL: () => process.env.CEL_DASH_CEL || join(CEL_ROOT, 'bin/cel'),
  workspaces: () => WORKSPACES,
  openPrs: async (name) => { const got = await v2.openFor(name); return got ? got.rows : null; },
  // one PR's state as the forge answers now (`cel pr view`: GitHub or Forgejo): its JSON, with state open, merged or
  // closed and when it merged or closed; null when the forge did not answer
  prView: async (ws, repo, number) => {
    const out = await run(process.env.CEL_DASH_CEL || join(CEL_ROOT, 'bin/cel'), ['pr', 'view', `${repo}#${number}`, '--workspace', ws, '--json'], 30000);
    try { const v = JSON.parse(out); return v && typeof v === 'object' ? v : null; } catch { return null; }
  },
  visibleCards: (list) => v2.visibleCards(list),
  withheldPr: (ws, repo) => v2.withheldPr(ws, repo),
  agents,
  // a run of a product's pipeline from the owner's ask, through the
  // Pipelines screen's own door (v2.mjs, `cel pipeline run start`)
  pipelines: {
    owners: (ws, product) => v2.ownerStarts(ws, product),
    start: (ws, product, request) => v2.pipelineStart({ ws, product, request }),
  },
  providers: { gemini: createGemini(), openai: createOpenAI(), qwen: createQwen() },
  configFile: () => process.env.CEL_CONFIG_FILE || join(process.env.XDG_DATA_HOME || join(homedir(), '.local/share'), 'cel/config.yaml'),
});
// a talk the page never ended is settled and handed over even when no page
// asks (talk.mjs, the sweep)
setInterval(() => { talk.sweep().catch(() => {}); }, 60000).unref();

// /api/state is served warm, like the v2 feeds: the last answer at once, a
// refresh behind it past CEL_DASH_STATE_TTL_MS (default the page refresh, at
// most 5 s), kept warm for a minute after a page last asked. A failed read is
// never kept: cold, it answers 500; warm, the last good answer stands. Any
// POST may have changed it, so a POST forgets every answer.
// A warm answer is only served while the inbox files it was read from are
// unchanged: a new inbox line drops the warm answer and the upstream caches
// that would hide it, and the ask computes fresh.
// A COLD START does not wait for the slow reads: the first ask for a
// workspace since the server started gets the last good answer saved before
// the restart (saved.mjs) - `saved: true` and `as_of` its time; not `stale`,
// as the v2 snapshot marks its saved answer, because `stale` is already this
// answer's list of stale worktrees - or, none saved, the fast
// reads with the slow parts named in `loading`; the full read starts behind
// it, and the next ask waits for that. Only that first ask: after a POST the
// answer is read again, never served from the file. Only for a workspace
// this server carries (WORKSPACES, the registry as it was at launch): a
// removed one is a 404, its old file never read.
const coldServed = new Set();
// the reads an answer is made of that have no value (failed, never read):
// what saved.mjs weighs a build by
const stateFailed = (w) => ['decisions', 'agents', `inbox:${w.name}`, `prs:${w.name}`, 'subs', `services:${w.name}`].filter((k) => !hasValue(k));
const stateSaved = new Set();
const states = new Map();
const fileSig = (f) => { try { const st = statSync(f); return `${st.size}:${st.mtimeMs}`; } catch { return '-'; } };
const stateSig = () => WORKSPACES.map((x) => inboxMail.mailFiles(x.name).map(fileSig).join(',')).join('|');
const warmState = (w, warmer = false) => {
  let f = states.get(w.name);
  if (!f) { f = { v: undefined, at: 0, p: null, gen: 0, have: 0 }; states.set(w.name, f); }
  if (!warmer) f.asked = Date.now();
  const sig = stateSig();
  // Every computation resolves to ITS OWN answer, and is kept only if no
  // later-started one has landed first, so a request waiting on a superseded
  // computation still gets an answer rather than an emptied entry.
  const refresh = () => {
    if (f.p && f.psig === sig) return f.p;
    const gen = ++f.gen;
    const p = state(null, w).then((v) => {
      const r = { v, at: Date.now() };
      if (gen > f.have) { f.have = gen; f.v = v; f.at = r.at; f.sig = sig; }
      // the first one after a start is written at once, then at most once a
      // minute - and never one with a read failing that the saved one had not
      if (saved.write('state', w.name, v, r.at, { force: !stateSaved.has(w.name), failed: stateFailed(w) })) stateSaved.add(w.name);
      return r;
    }).finally(() => { if (f.p === p) f.p = null; });
    f.p = p; f.psig = sig;
    return p;
  };
  // the files moved since the last read began (warm, or still cold behind a
  // cold start's first answer): the caches that would hide the change go
  // first, and a warm ask waits for an answer read after the change. The
  // inbox keeps its last good answer, for a read cel fails, in an entry that
  // is due at once and has no read running: one begun before the change
  // must not answer for it.
  if (f.psig !== undefined && f.psig !== sig) {
    delete cache.decisions;
    for (const x of WORKSPACES) {
      const k = `inbox:${x.name}`;
      if (cache[k]) cache[k] = { ...cache[k], t: 0, p: null };
    }
  }
  if (f.v !== undefined && f.sig !== sig) return refresh();
  if (f.v === undefined && !warmer && !coldServed.has(w.name)) {
    coldServed.add(w.name);
    refresh().catch(() => {});
    const s = saved.read('state', w.name);
    if (s) return Promise.resolve({ v: { ...s.v, saved: true, as_of: s.at }, at: Date.parse(s.at) });
    return state(null, w, true).then((v) => ({ v, at: Date.now() }));
  }
  if (f.v === undefined || warmer) return refresh();
  if (Date.now() - f.at >= STATE_TTL()) refresh().catch(() => {});
  return Promise.resolve({ v: f.v, at: f.at });
};
// The warm read runs AHEAD of the page's poll, once per state TTL, so each
// poll gets a read at most one TTL old and every open tab shares it.
const STATE_TTL = () => Number(process.env.CEL_DASH_STATE_TTL_MS) || Math.min(5000, REFRESH_MS);
setInterval(() => {
  for (const [k, f] of states) {
    if (Date.now() - f.asked > 60000) { states.delete(k); continue; }
    if (!f.p && Date.now() - f.at >= STATE_TTL() / 2) {
      const w = wsOf(k);
      if (w) warmState(w, true).catch(() => {});
    }
  }
}, STATE_TTL()).unref();

const live = createLive({ snapshot: v2.liveSnapshot });
v2.onLiveNews(live.tick);
const server = createServer(async (req, res) => {
  if (req.method === 'POST') states.clear();
  res.on('finish', () => logReq(req, res.statusCode));
  try {
    if (!security.allow(req, res)) return;
    // THE REVERSE PROXY. Every dev server and every preview on this box binds
    // 127.0.0.1, which from the owner's laptop is the laptop. The dashboard
    // already listens on the tailnet IP, so it carries them: /svc/<port>/… is
    // forwarded to loopback, for known ports only, with the control token.
    const svc = SVC_RE.exec(req.url || '');
    if (svc) {
      const url = new URL(req.url, 'http://localhost');
      const port = Number(svc[1]);
      const auth = proxyToken(req, url);
      if (!auth.ok) { res.writeHead(403, { 'content-type': 'text/plain' }).end('proxy requires the dash control token'); return; }
      if (!(await proxyPorts()).has(port)) { res.writeHead(404).end('no service or preview on that port'); return; }
      // ...AND IT NEVER TRAVELS FURTHER THAN THE FIRST REQUEST. A token in a
      // query string survives in browser history, in a Referer handed to the
      // dev server, and in anything downstream that logs a URL. So the
      // query-param form is exchanged for the scoped cookie and bounced once
      // to the SAME path without it: every request after the bounce - and
      // every asset the page then fetches - carries no credential at all.
      // GET and HEAD only; bouncing a bodied method would drop its body.
      if (auth.fromQuery && (req.method === 'GET' || req.method === 'HEAD')) {
        url.searchParams.delete('cel_token');
        const clean = (svc[2] || '/') + (url.search && url.search !== '?' ? url.search : '');
        res.writeHead(302, {
          location: `/svc/${port}${clean}`,
          'set-cookie': `${COOKIE}=${encodeURIComponent(security.token)}; Path=/svc/; SameSite=Strict`,
        }).end();
        return;
      }
      url.searchParams.delete('cel_token');
      const path = (svc[2] || '/') + (url.search && url.search !== '?' ? url.search : '');
      const headers = { ...req.headers, host: `127.0.0.1:${port}` };
      delete headers['x-cel-csrf'];
      delete headers.cookie;
      const upstream = httpRequest({ hostname: '127.0.0.1', port, path, method: req.method, headers },
        (up) => {
          // the bounce above already handed back the cookie; a proxied
          // response never adds a Set-Cookie of the plane's own
          res.writeHead(up.statusCode || 502, { ...up.headers });
          up.pipe(res);
        });
      upstream.on('error', () => { if (!res.headersSent) res.writeHead(502).end('service did not answer'); else res.destroy(); });
      req.pipe(upstream);
      return;
    }
    if (req.method === 'GET' && req.url.startsWith('/api/v2/live?')) {
      live.attach(req, res, new URL(req.url, 'http://localhost'));
      return;
    }
    if (await shell.handle(req, res)) return;
    // the feeds are text and compressed when the client asks; the live stream and a picture (pr-media) are not, by the path the router reads
    if (await v2.handle(req, req.method === 'GET' && feedRoute(req.url) ? compressing(req, res) : res, readBody)) return;
    // the Talk screen's status is SAVED FIRST (v2.mjs): its copy at once while it is read again, else the live read
    if (req.method === 'GET' && new URL(req.url, 'http://localhost').pathname === '/api/talk/status') { await v2.talkRoute(req, res, new URL(req.url, 'http://localhost')); return; }
    if (await talk.handle(req, res, readBody)) return;
    if (await actions.handle(req, res, readBody)) return;
    if (req.method === 'GET' && req.url === '/api/session') {
      security.session(req, res);
      return;
    }
    // WHICH CODE THIS SERVER RUNS: the commit it was started from. cel update
    // and cel doctor compare it with the installed plane (lib/dash.sh).
    if (req.method === 'GET' && req.url === '/api/version') {
      res.writeHead(200, { 'content-type': 'application/json', 'cache-control': 'no-store' })
        .end(JSON.stringify({ build: cfg.build || null, commit: cfg.commit || null }));
      return;
    }
    if ((req.method === 'GET' || req.method === 'HEAD') && STATIC_FILES.has(req.url)) {
      const body = readFileSync(new URL('.' + req.url, import.meta.url));
      const type = req.url.endsWith('.js') ? 'text/javascript' : 'text/css';
      compressing(req, res).writeHead(200, { 'content-type': type + '; charset=utf-8', 'cache-control': 'no-cache' })
        .end(req.method === 'HEAD' ? undefined : body);
      return;
    }
    if ((req.method === 'GET' || req.method === 'HEAD') && APP_ASSET.test(pathOf(req.url))) {
      const f = new URL('.' + pathOf(req.url), APP_DIST);
      if (!existsSync(f)) { res.writeHead(404).end('not found'); return; }
      const type = f.pathname.endsWith('.js') ? 'text/javascript' : 'text/css';
      compressing(req, res).writeHead(200, { 'content-type': type + '; charset=utf-8', 'cache-control': 'public, max-age=31536000, immutable' })
        .end(req.method === 'HEAD' ? undefined : readFileSync(f));
      return;
    }
    if (req.method === 'HEAD' && (req.url === '/api/state' || req.url.startsWith('/api/state?'))) {
      res.writeHead(200, { 'content-type': 'application/json' }).end();
      return;
    }
    if (req.method === 'GET' && req.url === '/fx/manifest.json') {
      // what this box has installed; empty is the normal case and the page
      // simply keeps its built-in sky
      let names = [];
      try {
        names = readdirSync(FX_DIR).filter((f) => f.endsWith('.js')).map((f) => f.slice(0, -3));
      } catch { /* nothing installed */ }
      res.writeHead(200, { 'content-type': 'application/json' }).end(JSON.stringify({ effects: names }));
      return;
    }
    if (req.method === 'GET' && req.url.startsWith('/fx/')) {
      const name = req.url.slice(4).replace(/\?.*$/, '');
      if (!/^[a-z0-9-]+\.js$/.test(name)) { res.writeHead(400).end('bad effect'); return; }
      const f = join(FX_DIR, name);
      if (!existsSync(f)) { res.writeHead(404).end('not installed'); return; }
      const body = readFileSync(f);
      res.writeHead(200, { 'content-type': 'text/javascript', 'cache-control': 'no-store' }).end(body);
      return;
    }
    if ((req.method === 'GET' || req.method === 'HEAD') && isAppRoute(pathOf(req.url))) {
      // The app is the front door. Its index is read per request, and
      // no-store, so a deploy shows up on the next reload; it carries the
      // browser's control token exactly as the classic page does.
      const body = readFileSync(new URL('./index.html', APP_DIST), 'utf8')
        .replace('__CEL_CSRF__', security.token).replace('__CEL_BUILD__', htmlText(cfg.build)).replace('__CEL_UPDATE__', htmlText(updateNote()));
      compressing(req, res).writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store, must-revalidate' })
        .end(req.method === 'HEAD' ? undefined : body);
    } else if ((req.method === 'GET' || req.method === 'HEAD') && pathOf(req.url) === '/classic') {
      // The classic page, kept for one release beside the app: everything
      // the app does not do yet (answering decisions, rooms, the composer).
      const body = readFileSync(new URL('./v2.html', import.meta.url), 'utf8')
        .replace('__CEL_CSRF__', security.token).replace('__CEL_BUILD__', htmlText(cfg.build)).replace('<!--UPDATE-CHIP-->', updateChip());
      compressing(req, res).writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store, must-revalidate' })
        .end(req.method === 'HEAD' ? undefined : body);
    } else if (req.method === 'GET' && (req.url === '/api/state' || req.url.startsWith('/api/state?'))) {
      const w = wsOf(wsParam(req));
      if (!w) { res.writeHead(404).end('no such workspace'); return; }
      const r = await warmState(w);
      // the one per-request field: whether THIS caller is on loopback
      const v = r.v.gatewayPanel ? { ...r.v, gatewayPanel: { ...r.v.gatewayPanel, loopback: isLoopback(req.socket && req.socket.remoteAddress) } } : r.v;
      compressing(req, res).writeHead(200, { 'content-type': 'application/json', 'cache-control': 'no-store', 'x-cel-computed-at': new Date(r.at).toISOString() })
        .end(JSON.stringify(v));
    } else if (req.method === 'POST' && req.url === '/api/client-log') {
      // What a page could not draw (boundary.tsx), and the effect boot's branch, which I cannot see from here: both land in
      // the dash log next to the request that fetched them. Only the allowed fields are written, see clientLine.
      const body = await readBody(req, 4000);
      console.error(`${new Date().toISOString()} CLIENT ${clientLine(body)}`);
      res.writeHead(204).end();
    } else if (req.method === 'POST' && req.url === '/api/focus') {
      // right-click -> "focus pane": the dashboard says where to look, herdr
      // does the looking - for a Herdr pane only. A Rex agent's
      // rex/<session>/<block> is never sent to a Herdr control (lib/rex.sh);
      // the page offers no focus for one, and this says why if asked anyway.
      // Moving the owner's view is his: a dashboard an agent started focuses nothing.
      const mark = agentMarkOf(process.env);
      if (mark) { res.writeHead(403, { 'content-type': 'text/plain', ...outcomeHeaders(403) }).end(`opening a pane is the owner's, and this dashboard is an agent's (${mark}) - nothing focused`); return; }
      const { pane } = await readBody(req, 500);
      if (String(pane || '').startsWith('rex/')) { res.writeHead(400, outcomeHeaders(400)).end('a Rex session has no Herdr pane to focus - open it from Rex'); return; }
      if (!/^[A-Za-z0-9]+:[A-Za-z0-9]+$/.test(String(pane || ''))) { res.writeHead(400, outcomeHeaders(400)).end('bad pane id'); return; }
      const got = await runCall('herdr', ['pane', 'focus', String(pane)], 10000);
      if (got.code === 0) res.writeHead(200).end('ok');
      else res.writeHead(502, outcomeHeaders(502, outcomeOfCall(got))).end('cel did not focus the pane');
    } else if (req.method === 'POST' && req.url === '/api/decide') {
      // POST only, behind the same Host and CSRF guard as every other control
      // (security.allow above). The page confirms the exact text first.
      // An option is sent by its 1-based INDEX, never its label: a label of
      // "2" would otherwise read as option 2. Typed text goes as --text, so
      // digits in the box are the answer itself. A second submission (double
      // click, another tab) is refused by `cel decide`, which re-checks the
      // record is still open under the mailbox lock.
      let parsed;
      try { parsed = await readBody(req, 6000); } catch { res.writeHead(400, outcomeHeaders(400)).end('invalid request body'); return; }
      const r = await decideOne(parsed || {});
      res.writeHead(r.code, outcomeHeaders(r.code, r.kind)).end(r.error || 'ok');
    } else if (req.method === 'POST' && req.url === '/api/decide-bulk') {
      // one batch, each card with its own action: answer (an option, sent with the label the page showed and, when it goes
      // with the recommendation, the recommendation it showed - cel refuses either once the question has moved on), defer
      // (value: until) or drop (value: why). Each goes through decideOne in turn; a refused one stays open, with its reason.
      let parsed;
      try { parsed = await readBody(req, 20000); } catch { res.writeHead(400, outcomeHeaders(400)).end('invalid request body'); return; }
      const items = parsed && Array.isArray(parsed.items) ? parsed.items : null;
      if (!items || !items.length || items.length > 100) { res.writeHead(400, outcomeHeaders(400)).end('items: 1..100 required'); return; }
      const results = [];
      for (const it of items) {
        const one = String((it && it.id) || '');
        const r = await decideOne({ id: it && it.id, action: (it && it.action) || 'answer', value: it && it.value, option: it && it.option, label: it && it.label, ifRecommended: it && it.ifRecommended });
        results.push({ id: one, ok: r.code === 200, ...(r.error ? { error: r.error, outcome: kindOf(r.code, r.kind) } : {}) });
      }
      res.writeHead(200, { 'content-type': 'application/json' }).end(JSON.stringify({ results }));
    } else {
      res.writeHead(404).end('not found');
    }
  } catch (e) {
    internalError(res, req.method === 'POST' ? outcomeHeaders(500) : {});
  }
});

// WEBSOCKET UPGRADES GO THROUGH TOO. A dev server that cannot upgrade is a
// page that never hot-reloads, which is most of what a preview is for. Raw
// sockets, no library: the request line and headers are rewritten once and
// everything after the 101 is bytes in both directions.
server.on('upgrade', async (req, socket, head) => {
  const svc = SVC_RE.exec(req.url || '');
  const refuse = (line) => { socket.write(`HTTP/1.1 ${line}\r\n\r\n`); socket.destroy(); };
  // Talk's relay (talk-qwen.mjs): the browser's own page, on a trusted host,
  // with the grant's ticket; the provider checks the ticket
  if ((req.url || '').startsWith('/api/talk/relay')) {
    let trusted = true;
    const res = { setHeader() {}, writeHead() { trusted = false; return this; }, end() {} };
    let same = true;
    try { if (req.headers.origin !== undefined && new URL(req.headers.origin).host !== req.headers.host) same = false; } catch { same = false; }
    if (!security.allow(req, res) || !trusted || !same || req.headers['sec-fetch-site'] === 'cross-site') return refuse('403 Forbidden');
    return void talk.upgrade(req, socket, head);
  }
  if (!svc) return refuse('404 Not Found');
  const url = new URL(req.url, 'http://localhost');
  const port = Number(svc[1]);
  if (!proxyToken(req, url).ok) return refuse('403 Forbidden');
  if (!(await proxyPorts()).has(port)) return refuse('404 Not Found');
  url.searchParams.delete('cel_token');
  const path = (svc[2] || '/') + (url.search && url.search !== '?' ? url.search : '');
  const up = connect(port, '127.0.0.1', () => {
    const lines = [`${req.method} ${path} HTTP/1.1`, `host: 127.0.0.1:${port}`];
    for (const [k, v] of Object.entries(req.headers)) {
      if (['host', 'cookie', 'x-cel-csrf'].includes(k)) continue;
      for (const one of [].concat(v)) lines.push(`${k}: ${one}`);
    }
    up.write(`${lines.join('\r\n')}\r\n\r\n`);
    if (head && head.length) up.write(head);
    up.pipe(socket);
    socket.pipe(up);
  });
  up.on('error', () => refuse('502 Bad Gateway'));
  socket.on('error', () => up.destroy());
});

server.listen(PORT, cfg.host || '127.0.0.1', () => {
  const a = server.address();
  if (ANY_PORT) { cfg.port = a.port; security = secure(a.port); }
  console.log(`cel dash: ${WORKSPACES.map((w) => w.name).join(', ')} on http://${a.address}:${a.port}`);
});
