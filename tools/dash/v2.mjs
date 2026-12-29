// THE DATA BEHIND DASHBOARD V2. Every card on the v2 page reads one
// feed here; none of them is a new store. Activity is what the inbox and gh
// already say; lanes are each live solo agent's own pane-status samples from
// the steward's ring; load is the same ring.
// The write paths are /api/v2/act, which maps a NAME to one existing
// command, /api/v2/pipeline/save, which is `cel pipeline save` with the
// draft piped in, and /api/v2/pipeline/start, which is `cel pipeline run
// start` with the owner's words - the page never sends a command line, and
// nothing here types into a pane: a dashboard that could would be a remote
// shell behind a cookie.
import { existsSync, readFileSync, readdirSync, statSync, writeFileSync, appendFileSync, mkdirSync, mkdtempSync, rmSync, renameSync } from 'node:fs';
import { join, dirname, resolve, basename } from 'node:path';
import { homedir, hostname, cpus, loadavg, totalmem, freemem, networkInterfaces, tmpdir } from 'node:os';
import { connect } from 'node:net';
import { execFileSync } from 'node:child_process';
import { crashed, errorLine, execFile, logSaid } from './childerr.mjs';
import { codeOf, notRun, outcomeHeaders, outcomeOfCall } from './outcome.mjs';
import { randomBytes } from 'node:crypto';
import { store } from './store.mjs';
import { checksOf, createForge, prChangedAt, prChangedRepos } from './forge.mjs';
import { agentMarkOf } from './actions.mjs';
import { boxFacts } from './box-facts.mjs';
import { stampOf } from './cached.mjs';
import { keepBody } from './compress.mjs';
import { createAgentCount, createHosts } from './hosts.mjs';
import { createPulls, realBranch, sendMedia, summaryOf, uiOf } from './pulls.mjs';
import { reviewOf } from './review.mjs';
import { callOfCard, cardProduct, isRiskCard, riskFirst, riskPart } from './risk.mjs';
import { DONE_STATUS, PARTS, backlogFirst, backlogItemAnswer, backlogList, backlogSearch as searchRows } from './backlog.mjs';
import { liveTtl } from './livetalk.mjs';
import { botsDir, stateDir } from '../bots/dirs.mjs';
import { dayOf, readStore } from '../bots/store.mjs';
import { nextOf } from '../bots/schedule.mjs';
import { loopOn, readLoops } from './loops.mjs';

const DAY = 86400e3;
const iso = (v) => { if (v === null || v === undefined || v === "") return null; const d = new Date(v); return Number.isNaN(d.getTime()) ? null : d.toISOString(); };
// parsed once and kept (store.mjs); the rows are shared, never mutate them
const readJsonl = (f) => { try { return store.jsonl(f); } catch { return []; } };
const median = (xs) => {
  if (!xs.length) return null;
  const s = [...xs].sort((a, b) => a - b);
  const m = s.length >> 1;
  return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2;
};
// The fixes a stuck row can offer. Each one only MAILS the owning
// orchestrator: the dashboard notices, the orchestrator decides.
const STUCK = {
  merge_conflict: 'has merge conflicts - rebase it',
};

export const createV2 = ({ cfg, run, cached, cache, CEL_ROOT, inboxMail, REGISTRY, agents: agentsCold, STATE_DIR, saved, decisions = async () => null, decisionsFresh = () => false, deferredDecisions = () => [], talkStatus = async () => null }) => {
  const SAMPLES = () => process.env.CEL_SAMPLES_FILE || join(process.env.XDG_DATA_HOME || join(homedir(), '.local/share'), 'cel/samples.jsonl');
  const ACTIVITY = () => join(STATE_DIR, 'dash-activity.jsonl');
  const SEEN = () => join(STATE_DIR, 'dash-seen.json');
  const CEL = () => process.env.CEL_DASH_CEL || join(CEL_ROOT, 'bin/cel');
  const forge = createForge({ CEL_ROOT, cel: CEL });

  // ---- where to look ------------------------------------------------------
  const BOOT = new Date().toISOString();
  const slugExpr = '[(.repos // [])[] | select((has("read_only") and .read_only != false) | not) | {name: .name, slug: ((.url // "") | sub("^git@[^:]+:"; "") | sub("^https?://[^/]+/"; "") | sub("\\\\.git$"; ""))}]';
  // every product the workspace builds (lib/workspace.sh ws_product_names):
  // the declared ones in file order, then each repo no product claims - each
  // with its build mode (ws_build_mode: absent is solo) and its backlog backend
  // (lib/backlog.sh backlog_backend: the product's `backlog.backend`, else the
  // workspace's, else file; a value that cannot be read is `unreadable`, never file).
  // A repo a workspace only reads (repos[].read_only) is no product's agent, so it is left out.
  const productExpr = '(.backlog // null) as $wbl | (.products // []) as $ps | ([$ps[].repos // []] | flatten) as $used'
    + ' | [($ps[] | {name: .name, repos: (.repos // []), mode: (.mode // "solo"),'
    + ' backend: (if .backlog != null then (try (.backlog.backend // "file") catch "unreadable") elif $wbl != null then (try ($wbl.backend // "file") catch "unreadable") else "file" end)}),'
    + ' ((.repos // [])[] | select((has("read_only") and .read_only != false) | not) | select(.name as $n | $used | any(. == $n) | not)'
    + ' | {name: .name, repos: [.name], mode: (.mode // "solo"), backend: (if $wbl != null then (try ($wbl.backend // "file") catch "unreadable") else "file" end)})]';
  // the repos a workspace only reads (repos[].read_only; anything but false counts, a typo fails closed): none of their PRs or calls is shown
  const readOnlyExpr = '[(.repos // [])[] | select(has("read_only") and .read_only != false) | .name]';
  // Agent and mailbox names are lib/common.sh's cel_alias_norm, asked of that
  // one rule and never re-derived here: raw name -> canonical alias, and no
  // entry when the shell cannot answer, so nothing is matched or mailed by
  // a guess.
  const aliasRule = join(CEL_ROOT, 'lib', 'common.sh');
  const aliases = new Map();
  let ruleStamp;
  const canonical = async (names) => {
    const uniq = [...new Set(names)];
    if (!uniq.length) return new Map();
    const stamp = stampOf([aliasRule]);
    if (stamp !== ruleStamp) { aliases.clear(); ruleStamp = stamp; }
    // Cache the promise per raw name: overlapping fleet, home and shell
    // reads can join a batch even when they ask about different subsets.
    const missing = uniq.filter((n) => !aliases.has(n));
    if (missing.length) {
      const batch = run('bash', ['-c', '. "$0" && for n; do cel_alias_norm "$n"; echo; done', aliasRule, ...missing], 8000)
        .then((out) => out?.split('\n'), () => null);
      missing.forEach((n, i) => {
        const one = batch.then((lines) => {
          if (!lines?.[i] && aliases.get(n) === one) aliases.delete(n);
          return lines?.[i];
        });
        aliases.set(n, one);
      });
    }
    const values = uniq.map((n) => aliases.get(n));
    while (aliases.size > 4096) aliases.delete(aliases.keys().next().value);
    return new Map((await Promise.all(values)).map((a, i) => [uniq[i], a]).filter(([, a]) => a));
  };
  // served through `slow`, so once warm a request never waits on the yq
  // spawns behind it
  const wsFiles = () => [REGISTRY(), aliasRule, ...(flights.v2ws?.v || []).map((w) => join(w.path, 'workspace.yaml'))];
  // One yq process per changed file, not one per field or workspace in
  // the registry. A failed parse must withhold repos, not replay old access.
  const parsedYaml = new Map();
  const yaml = (file, expr) => {
    const stamp = stampOf([file]);
    const hit = parsedYaml.get(file);
    if (hit?.stamp === stamp) return hit.value;
    const value = run('yq', ['-c', expr, file], 8000).then((out) => JSON.parse(out || 'null')).catch(() => null);
    parsedYaml.set(file, { stamp, value });
    if (parsedYaml.size > 512) parsedYaml.delete(parsedYaml.keys().next().value);
    value.then((v) => { if (v === null && parsedYaml.get(file)?.value === value) parsedYaml.delete(file); });
    return value;
  };
  const registryRows = async () => {
    const rows = await yaml(REGISTRY(), '[.workspaces // {} | to_entries[] | {name: .key, path: (.value.path // .value)}]');
    // A non-list is no registry. Still include the configured workspace.
    return Array.isArray(rows) ? rows : [];
  };
  const workspaceRow = async (name, path) => {
    const row = await yaml(join(path, 'workspace.yaml'), `{repos: (${slugExpr}), products: (${productExpr}), readOnly: (${readOnlyExpr})}`);
    return { name, path, repos: name === cfg.name ? cfg.repos || [] : row?.repos || [],
      products: (row?.products || []).filter((p) => p?.name), readOnly: row?.readOnly?.filter((n) => typeof n === 'string') ?? null };
  };
  // a repo the dashboard withholds from a workspace: one it only reads, or any repo of a workspace whose read-only list is unknown
  const withheld = (ws, repo) => !Array.isArray(ws.readOnly) || ws.readOnly.includes(repo);
  // whether a line of text names a PR of a repo its workspace only reads, spelt repo#n as the messages and card titles spell it.
  // Only that spelling is matched; the patterns are compiled once per workspace, not once per line of text
  const namesRe = new WeakMap();
  const namesWithheld = (text, ws) => {
    if (typeof text !== 'string' || !Array.isArray(ws.readOnly)) return false;
    if (!namesRe.has(ws)) namesRe.set(ws, ws.readOnly.map((r) => new RegExp(`(^|[^A-Za-z0-9_.-])${r.replace(/[.*+?^${}()|[\]\\-]/g, '\\$&')}#[0-9]+`)));
    return namesRe.get(ws).some((re) => re.test(text));
  };
  // a verdict's heads are keyed "<repo>#<n>", and its evidence names a repo by a folder of its path: both go with a withheld repo
  const verdictHeads = (heads, ws) => Object.fromEntries(Object.entries(heads).filter(([k]) => !withheld(ws, String(k).split('#')[0])));
  const evidenceWithheld = (path, ws) => !Array.isArray(ws.readOnly) || path.split('/').some((s) => ws.readOnly.includes(s)) || namesWithheld(path, ws);
  // the workspaces as their files say it NOW: each file is parsed once per change of it (yaml above), so with none this is a
  // stat per file. `workspaces()` below may give the rows from before a change for a moment; this never does.
  const workspaceRows = async () => {
    const list = await registryRows();
    // the rows are independent: read together, so a cold start waits for the slowest, not the sum; the registry's order is kept
    const out = await Promise.all(list.map((w) => workspaceRow(w.name, w.name === cfg.name ? cfg.wsdir : String(w.path || '').replace(/^~(?=\/|$)/, homedir()))));
    // the dashboard's own workspace, when the registry does not list it; a config with no name is named by its folder, never "undefined"
    const selfName = cfg.name || String(cfg.wsdir || '').split('/').filter(Boolean).pop() || '';
    if (cfg.wsdir && !out.some((w) => w.name === selfName)) out.unshift({ ...await workspaceRow(selfName, cfg.wsdir), repos: cfg.repos || [] });
    // each workspace's main agents by the names their panes and mailboxes
    // carry, each with how `cel agent start orchestrator` names it for a restart: one
    // per product (--product), one per declared repo (--repo) and the
    // workspace's own (no selector); a product's name wins a clash
    const orch = (n) => `${n}-orch`;
    const canon = await canonical(out.flatMap((w) => [w.name, ...w.repos.map((r) => r && r.name), ...w.products.map((p) => p.name)]
      .filter(Boolean).map(orch)));
    for (const w of out) {
      const mains = new Map();
      const put = (n, v) => { const a = canon.get(orch(n)); if (a) mains.set(a, v); };
      put(w.name, { product: null, mode: 'fleet' });
      for (const r of w.repos) if (r && r.name) put(r.name, { product: null, repo: r.name, mode: 'fleet' });
      for (const p of w.products) put(p.name, { product: p.name, mode: p.mode === 'solo' ? 'solo' : 'fleet' });
      w.mains = mains;
    }
    return out;
  };
  // re-read at once when the registry or a workspace's own file moved (stat only); 30 s otherwise
  const workspaces = () => slow('v2ws', keyedTtl(wsFiles(), 30000), workspaceRows, () => stampOf(wsFiles())).then((rows) => rows ?? []); // slow returns null on a failed cold read
  // ?ws=<name>|all; unknown is an error, not an empty card that reads as calm
  const filterOf = (url) => url.searchParams.get('ws') || cfg.name;
  const pick = (all, want) => {
    if (want === 'all') return all;
    const one = all.filter((w) => w.name === want);
    return one.length ? one : null;
  };
  const scope = async (url) => pick(await workspaces(), filterOf(url));
  // the same, from the workspaces already read, without waiting: undefined
  // when they have not been read yet
  const scopeNow = (url) => (flights.v2ws && flights.v2ws.v !== undefined ? pick(flights.v2ws.v, filterOf(url)) : undefined);

  // ---- WHAT EACH READ IS KEYED ON (b167, b221; docs/architecture.md) ------
  // A read whose source is files is made again when a stamp of them moves, and
  // otherwise only every KEYED_TTL (five minutes, a net). A source with no file
  // to key on - a provider's usage, the forge - gets one read in flight and a
  // bounded timer: 30 s for `cel quota`, 120 s for the approvals, ten minutes
  // for the forge's PR lists, which cel's own PR-changed marker clears early.
  // ---- slow upstreams: gh and `cel quota` -------------------------------
  // Per key: one computation in flight at a time; a failed computation
  // (throws, null or undefined) is never cached; and a warm value is served
  // at once while a refresh past its TTL runs behind it. `changedAt` (b167): a stamp of the
  // files the read comes from (path, mtime and size of each: stat only, see stampOf). The
  // stamp is taken BEFORE the read starts and kept with its answer; a later ask whose stamp
  // differs finds the answer stale, and that read is made again and awaited, so the caller
  // gets the change (a read that fails still serves the kept value). Comparing stamps, not
  // a file's mtime with a clock, misses nothing a coarse file clock or an mv of an older
  // file would hide. Unchanged files and a value inside its TTL are served as kept, and
  // nothing is spawned. A read that fails is not tried again for min(ttl, 60 s).
  // A change is read again at once, but not more than once in REREAD_FLOOR: a busy run writes its record every second
  const REREAD_FLOOR = () => Number(process.env.CEL_DASH_REREAD_FLOOR_MS) || 3000;
  // AN ANSWER FROM BEFORE A CHANGE IS OWED A NEWER ONE (b131). The page asks when it is told of a change; an ask inside the
  // floor is answered with the kept value, and nothing else would tell the page once that change can be read. So it is
  // told then: one push for each key at a time, and no read is started here. After a read that failed nothing is owed.
  const owing = new Set();
  const owed = (key, at, drop = () => {}) => {
    if (owing.has(key)) return;
    owing.add(key);
    setTimeout(() => { owing.delete(key); drop(); arrived(); }, Math.max(0, at - Date.now()) + 5).unref();
  };
  const flights = {};
  const slow = (key, ttlMs, fn, changedAt = null, floor = REREAD_FLOOR()) => {
    const f = flights[key] || (flights[key] = { v: undefined, t: 0, p: null, probe: null, began: null, tried: 0, hold: 0 });
    const refresh = () => {
      if (!f.p) {
        const probe = changedAt === null ? null : changedAt();
        const failed = () => { f.hold = Date.now() + Math.min(ttlMs, 60000); };
        f.tried = Date.now(); f.began = probe;
        f.p = Promise.resolve().then(fn).then((v) => {
          if (v !== null && v !== undefined) { f.v = v; f.t = Date.now(); f.probe = probe; f.hold = 0; } else failed();
          return v;
        }, () => { failed(); return null; }).finally(() => { f.p = null; });
      }
      return f.p;
    };
    const orHeld = (v) => (v === null || v === undefined ? f.v : v);
    // when the next read may start; an ask before then is given the value held, and the page is told once it may
    const free = () => Math.max(f.hold || 0, (f.tried || 0) + floor);
    const stamp = changedAt === null ? null : changedAt();
    // A read already running that began before the newest change does not have it, and its answer would read as the whole one
    // (b108): the ask waits for one more read after it, and only one.
    if (f.p && f.began !== stamp) {
      return f.p.then((v) => {
        if (flights[key] !== f) return slow(key, ttlMs, fn, changedAt, floor);  // not kept, or dropped: read afresh
        if (f.p) return f.p.then(orHeld);  // began after the read this ask joined, so after its change
        if (f.v === undefined) return v;   // no read has worked yet: as that one answered
        if (changedAt() === f.probe) return f.v;
        if (Date.now() >= free()) return refresh().then(orHeld);
        if (!f.hold) owed(key, free());
        return f.v;
      });
    }
    if (f.v !== undefined) {
      const moved = changedAt !== null && stamp !== f.probe;
      // a read of the newest change is already running: joined, never the value from before it given meanwhile (b108)
      if (moved && (f.p || Date.now() >= free())) return refresh().then(orHeld);
      if (moved && !f.hold) owed(key, free());
      if (Date.now() >= (f.hold || 0) && Date.now() - f.t >= ttlMs) refresh();
      return Promise.resolve(f.v);
    }
    return refresh();
  };
  // ---- kept reads: one run at a time, the last good answer kept and served ----
  // For a read that takes minutes on a busy box (`cel pr approvals` over a
  // workspace's open PRs, `cel gateway pools`): one run in flight per key, and an
  // ask never starts a second while one runs. The last good answer is served with
  // its time (`at`) and the next run starts once it is older than ttlMs. A run
  // that fails or times out holds off the next try for backoffMs and never
  // replaces the last good answer. A saved answer (saved.mjs) serves a cold start
  // the same way, with its own time; `savedAs.reread`: it is read again at once, however young, for what a page acts on, and
  // the open pages are told when that is in. A run answers its value, or null on failure.
  const APPROVALS_TTL = () => Number(process.env.CEL_DASH_APPROVALS_TTL_MS) || 120000;
  const APPROVALS_RUN_MS = () => Number(process.env.CEL_DASH_APPROVALS_RUN_MS) || 600000;
  const keptOf = {};
  // an approvals answer older than this is no answer: a failing source does not keep its rows for ever
  const APPROVALS_MAX_MS = () => Number(process.env.CEL_DASH_APPROVALS_MAX_AGE_MS) || 900000;
  // `changedAt` (b233): a stamp of the files that can change the answer before its ttl. Once it moves the read is made again
  // behind the kept answer, at most once in the re-read floor. When the new one is in, or can be asked for, `drop` lets go
  // of what was composed from the old one and the open pages are told.
  const kept = (key, { ttlMs, backoffMs = 60000, fn, savedAs = null, fresh = false, changedAt = null, drop = () => {} }) => {
    const e = keptOf[key] || (keptOf[key] = { v: undefined, at: 0, p: null, retryAt: 0, loaded: false, fn, failing: false, began: 0, probe: null, saved: false });
    e.fn = fn;
    if (!e.loaded && savedAs) {
      e.loaded = true;
      const s = saved.read(savedAs.kind, savedAs.key);
      // a value from the saved copy is a copy until a fresh read of it lands (`saved`, read by accountsFeed)
      if (s && e.v === undefined) { e.v = s.v; e.at = Date.parse(s.at); e.saved = true; }
    }
    const stamp = changedAt ? changedAt() : null;
    const moved = changedAt !== null && e.v !== undefined && stamp !== e.probe;
    const free = e.began + REREAD_FLOOR();
    if (moved && !e.failing) {
      if (e.p) e.p.then((v) => { if (v !== null && changedAt() !== e.probe) owed(key, free, drop); });
      else if (Date.now() < free) owed(key, free, drop);
    }
    // a fresh read (a write's own) starts now, even within a back-off, and is saved at once
    const copy = e.saved && savedAs?.reread === true;
    if (!e.p && (fresh || ((e.v === undefined || copy || Date.now() - e.at >= ttlMs || (moved && Date.now() >= free)) && Date.now() >= e.retryAt))) {
      e.began = Date.now();
      e.p = Promise.resolve().then(() => e.fn()).then((v) => {
        if (v === undefined || v === null) { e.failing = true; e.retryAt = Date.now() + backoffMs; return null; }
        e.v = v; e.at = Date.now(); e.retryAt = 0; e.failing = false; e.probe = stamp; e.saved = false;
        if (savedAs) saved.write(savedAs.kind, savedAs.key, v, e.at, { force: fresh });
        if (moved) drop();
        if (moved || copy) arrived();
        return v;
      }, () => { e.failing = true; e.retryAt = Date.now() + backoffMs; return null; }).finally(() => { e.p = null; });
    }
    return e;
  };
  // ---- computed feeds, kept warm -------------------------------------------
  // The same three invariants as `slow`, per (feed, query); each answer
  // carries when it was computed, so a card can say how old it is.
  const feeds = new Map();
  // A feed computed while an upstream failed is served but never fresh (t=0),
  // and is retried at most once per CEL_DASH_DEGRADED_RETRY_MS (default 60 s)
  // so a repo gh can never resolve does not spawn gh on every ask.
  let upstreamFailures = 0;
  // and by name, each upstream read (gh list, merged list, `cel quota`, `cel
  // solo approvals`) that has no value - failed, and never answered since the
  // start: what a saved snapshot is weighed by (saved.mjs)
  const failing = new Set();
  const note = (key, v) => { if (v === null || v === undefined) failing.add(key); else failing.delete(key); return v; };
  // WHAT ARRIVES AFTER THE PAGE WAS ANSWERED IS SAID (b131). A page is answered within its wait, with a slower part as it
  // was; when that part is read the live feed says so once (liveSnapshot's keys hold `arrivals`), and the page asks again
  // for what is now kept. Without it a change the page was told of showed only on some later poll, 9 to 15 s on.
  // ONLY A READ THAT BROUGHT SOMETHING IS SAID: a failed one is not kept, so the ask it caused would start it again, and
  // one slow failing command would run for as long as a page is open.
  let arrivals = 0, pullsLate = 0;
  // the live feed looks once a second; it is asked to look now, or in `ms`, when there is something to say. One look for
  // several, and never a later one in place of an earlier.
  let look = () => {}; let lookAt = 0; let lookTimer = null;
  const lookIn = (ms) => {
    const at = Date.now() + ms;
    if (lookTimer && lookAt <= at) return;
    clearTimeout(lookTimer);
    lookAt = at;
    lookTimer = setTimeout(() => { lookTimer = null; look(); }, ms).unref();
  };
  const onLiveNews = (fn) => { look = fn; };
  // what the Pull requests page was given is made again at its next ask, and the page is told to ask
  const dropPulls = () => {
    for (const k of [...feeds.keys()]) if (k.startsWith('pulls:')) feeds.delete(k);
    for (const k of Object.keys(flights)) if (k.startsWith('pulls:home:')) delete flights[k];
    pullsLate++;
  };
  const reviewsFile = (ws) => join(ws.path, '.cel', 'solo-reviews.json');
  const arrived = (wait = 200) => {
    arrivals++;
    lookIn(wait); // parts that arrive together are said together; a whole answer has nothing to wait for (0)
    for (const k of Object.keys(flights)) if (/^(homefeed:|pulls:home:)/.test(k)) delete flights[k];
    // the Pull requests page is told too when its answer lacked a part, or is being made without it
    for (const [k, f] of [...feeds]) if (k.startsWith('pulls:') && (f.p || f.v?.loading?.length)) { feeds.delete(k); pullsLate++; }
  };
  // the server's own kept reads (cached.mjs): there is a value, and the last read did not fail
  const goodRead = (key) => { const e = cache[key]; return !!e && e.v !== undefined && !e.bad; };
  // `moved`: a feed whose source was seen to change (feedMoved). The next ask reads it again behind the old answer, and its
  // new answer is said as an arrival. A read that began before the change does not count as that answer: its end is said
  // too, so the page's next ask starts the one that does. After a failure the mark stays for the degraded retry.
  const compute = (f) => {
    const before = upstreamFailures; const moved = f.moved;
    f.tried = Date.now();
    return Promise.resolve().then(f.fn).then((v) => {
      const whole = upstreamFailures === before;
      f.v = v; f.t = whole ? Date.now() : 0; f.at = Date.now();
      if (f.moved !== moved) { f.t = 1; arrived(); } else if (moved) { if (whole) f.moved = 0; arrived(); }
      return f;
    }, (err) => { if (moved) f.t = 0; throw err; });
  };
  const feedMoved = (f) => { f.moved = (f.moved || 0) + 1; if (f.v !== undefined) f.t = 1; };
  const DEGRADED_RETRY = () => Number(process.env.CEL_DASH_DEGRADED_RETRY_MS) || 60000;
  // the cheap feeds follow the page; the ones that spawn (services: `cel
  // services` per workspace, usage: `cel quota`) or chew the sample ring
  // (lanes) are kept longer
  const SLOW_FEEDS = /^(services|usage|lanes|hosts):/;
  const FEED_TTL = (key) => (key && SLOW_FEEDS.test(key) ? Number(process.env.CEL_DASH_SLOW_FEED_TTL_MS) || 30000 : Number(process.env.CEL_DASH_FEED_TTL_MS) || 5000);
  const due = (k, f) => (f.t ? Date.now() - f.t >= FEED_TTL(k) : Date.now() - (f.tried || 0) >= DEGRADED_RETRY());
  // peek: any last value at once, however degraded (the snapshot's contract);
  // 'now': that, or null for a feed with no value yet - it neither waits nor
  // starts one (what is there, as it is)
  const feed = (key, fn, peek = false) => {
    let f = feeds.get(key);
    if (peek === 'now' && (!f || f.v === undefined)) return Promise.resolve(null);
    if (!f) { f = { v: undefined, t: 0, p: null, fn }; feeds.set(key, f); }
    f.fn = fn; f.asked = Date.now();
    const refresh = () => {
      if (!f.p) f.p = compute(f).finally(() => { f.p = null; });
      return f.p;
    };
    if (f.v === undefined) return refresh();
    if (due(key, f)) {
      const p = refresh();
      // a degraded feed past its back-off waits at most
      // CEL_DASH_DEGRADED_WAIT_MS (default 0) for the retry
      if (!f.t && !peek) {
        const wait = Number(process.env.CEL_DASH_DEGRADED_WAIT_MS) || 0;
        return Promise.race([p, new Promise((r) => setTimeout(() => r(f), wait))]);
      }
      p.catch(() => {});
    }
    return Promise.resolve(f);
  };
  // one feed at a time, so a warm pass never holds the event loop for all of
  // them at once; only feeds a page asked for in the last minute are kept
  // warm, and one nobody asked for in ten minutes is forgotten
  let feedWarming = false;
  const feedWarm = async () => {
    if (feedWarming) return;
    feedWarming = true;
    try {
      for (const [k, f] of [...feeds]) {
        const idle = Date.now() - f.asked;
        if (idle > 600000) { feeds.delete(k); continue; }
        if (idle > (Number(process.env.CEL_DASH_FEED_KEEP_WARM_MS) || 60000) || f.p || !due(k, f)) continue;
        f.p = compute(f).catch(() => {}).finally(() => { f.p = null; });
        await f.p;
        await new Promise((r) => setImmediate(r));
      }
      await saveWarm();
    } catch { /* a lost save costs a restart its first paint, never a feed */ } finally { feedWarming = false; }
  };
  // something changed by our own hand (an act): the next ask recomputes
  // (the composed feeds kept by sharedOf go too: an act's change is shown by the next ask, not after the re-read floor)
  const feedDrop = () => { feeds.clear(); for (const k of Object.keys(flights)) if (k.startsWith('feed:')) delete flights[k]; };
  const wsKey = (wss) => wss.map((w) => w.name).join(',');

  // One cache for all roster consumers. A second stale-while-revalidate layer
  // here could keep the pre-change list after the server's read had finished.
  const agents = () => agentsCold().catch(() => cache.agents?.v || []);
  // A stamp sampled at most once in HELD_MS: a busy box moves its receipts and mail every few seconds, and the reads
  // keyed on it cost seconds, so they follow a change within 30 s and never run more often. `since` is when the stamp
  // now held was first seen.
  const HELD_MS = () => Number(process.env.CEL_DASH_HELD_STAMP_MS) || 30000;
  const heldStamp = (stampNow) => {
    let h = null;
    return () => {
      const now = Date.now();
      if (!h || now - h.t >= HELD_MS()) {
        const v = stampNow();
        h = { v, t: now, since: h && h.v === v ? h.since : now };
      }
      return h;
    };
  };
  const heldRoster = heldStamp(() => rosterStamp());
  // what `cel fleet` reads: the roster, each workspace's mail and its workspace.yaml
  const heldFleet = heldStamp(() => `${rosterStamp()}|${stampOf([...inboxFiles(flights.v2ws?.v || []), ...wsFiles()])}`);
  // What each agent costs and bills (memory, start, gateway pool): `cel agent list --json --resources`, seconds slower than
  // the roster, so it is read behind a cache keyed on the roster and the page takes what is warm now, never waiting on it. A
  // read that failed is not made again until its hold has passed, even before one has answered: every home ask would start one.
  const resourcesCold = async () => {
    try { const j = JSON.parse((await run(CEL(), ['agent', 'list', '--json', '--resources'], 30000)) || ''); return Array.isArray(j?.result?.agents) ? j.result.agents : null; } catch { return null; }
  };
  const resources = () => {
    const f = flights['agent:resources'];
    if (!f || f.v !== undefined || Date.now() >= f.hold) slow('agent:resources', KEYED_TTL(), resourcesCold, () => heldRoster().v);
    return flights['agent:resources']?.v || [];
  };
  // A write acts on what is true NOW, never on a warm answer: an act forgets
  // the reads it checks against (the roster, the workspaces and the drive list), so they are
  // read fresh; a restart forgets the roster again once it has run.
  const forgetAgents = () => { delete cache.agents; };
  const forgetForWrite = () => { forgetAgents(); delete flights.v2ws; delete flights['drive:list']; };
  // Each repo is read the way cel reads it (forge.mjs): GitHub as the
  // workspace's own account, Forgejo through `cel pr list`. How a repo is
  // read (its account, its forge, its web address) comes from the workspace's
  // files alone, so it is asked again only when one of them moves (b167: it
  // was a shell per repo, every repo at once, every ten minutes). Each repo's
  // PR lists are read again on average every CEL_DASH_REPO_TTL_MS (default ten
  // minutes): each list keeps a fixed lifetime of its own between half and one
  // and a half of that, so lists first read together come due at points spread
  // over the whole period, not in one minute (live, a three-minute spread still
  // left a minute over the page's budget). A repo nothing can read
  // says why, kept apart for the open and the merged reads (`denied`, keyed
  // kind:ws/repo). A read that failed is not asked again for
  // CEL_DASH_REPO_RETRY_MS (default 3 min). An ask reads its repos four at a
  // time and waits CEL_DASH_REPO_BUDGET_MS (default 20 s) in all: a repo not
  // answered by then is `reading` while its read carries on, so one hung
  // repo never holds the others up.
  const REPO_RETRY = () => Number(process.env.CEL_DASH_REPO_RETRY_MS) || 180000;
  const REPO_BUDGET = () => Number(process.env.CEL_DASH_REPO_BUDGET_MS) || 20000;
  const REPO_TTL = () => Number(process.env.CEL_DASH_REPO_TTL_MS) || 600000;
  // a key's own share of the spread: the same key always gets the same share
  const spreadOf = (key, span) => {
    let h = 2166136261;
    for (let i = 0; i < key.length; i++) h = Math.imul(h ^ key.charCodeAt(i), 16777619);
    return (h >>> 0) % span;
  };
  const repoTtl = (key) => { const t = REPO_TTL(); return Math.floor(t / 2) + spreadOf(key, Math.max(1, t)); };
  const backoff = new Map();
  const repoRead = (key, ttl, fn, changedAt = null) => {
    const f = flights[key];
    if (!(f && f.v !== undefined) && (backoff.get(key) || 0) > Date.now()) return Promise.resolve(null);
    return slow(key, ttl, async () => {
      const v = await fn();
      if (v === null || v === undefined) backoff.set(key, Date.now() + REPO_RETRY()); else backoff.delete(key);
      return v;
    }, changedAt);
  };
  // what forge_repo and ws_github_user read: the workspace's files, and the checkout's origin for a repo with no url
  const accessFilesOf = (ws, r) => (ws.path ? [join(ws.path, 'workspace.yaml'), join(ws.path, 'workspace.local.yaml'), join(ws.path, 'repos', r.name, '.git', 'config')] : []);
  const accessOf = (ws, r) => repoRead(`access:${ws.name}/${r.name}`, DAY, () => forge.access(ws, r), () => stampOf(accessFilesOf(ws, r)));
  // each item's answer, or null for one not answered within the ask's budget; one that has a list from before (`held`)
  // is waited for only shortly (b108)
  const readAll = (items, fn, held = () => false) => {
    let running = 0; const waiting = [];
    const next = () => { running--; const go = waiting.shift(); if (go) go(); };
    const slot = () => (running < 4 ? (running++, Promise.resolve()) : new Promise((go) => waiting.push(() => { running++; go(); })));
    const deadline = sleep(REPO_BUDGET()).then(() => null);
    const soon = sleep(HELD_WAIT()).then(() => null);
    return Promise.all(items.map((it) => {
      const p = slot().then(() => fn(it)).finally(next);
      return Promise.race([p.then((v) => ({ v }), () => ({ v: null })), held(it) ? soon : deadline]);
    }));
  };
  const pairs = (wss) => wss.flatMap((ws) => ws.repos.filter((r) => r && r.name).map((r) => [ws, r]));
  const denied = new Map();
  const reading = new Set();
  // { rows } | { denied } | null (failed) | { pending: true } (past the budget)
  const settle = (kind, ws, r, key, got) => {
    const k = `${kind}:${ws.name}/${r.name}`;
    if (!got) { reading.add(k); return { pending: true }; }
    reading.delete(k);
    const v = got.v;
    if (v && v.denied) denied.set(k, v.denied); else if (v) denied.delete(k);
    if (!v) upstreamFailures++;
    return note(key, v);
  };
  // A landing drops a repo's lists so that they are read again; the last one read is held here meanwhile (b238), for at
  // most HELD_MAX since it was last served, while the repo is still named as being read, or as unavailable. A repo that is
  // denied holds nothing.
  const HELD_MAX = 300000;
  const repoHeld = new Map();
  const heldList = (key) => { const h = repoHeld.get(key); return h && Date.now() - h.at <= HELD_MAX ? h.v : null; };
  // `quick`: the caller names the repos still being read, so a repo with a list from before is waited for only shortly and
  // that list stands in. Any other caller would take it as the answer (the news, the approvals), so it waits for the read.
  const readRepos = async (kind, ps, keyOf, fn, quick = false) => {
    let over = false;
    const done = new Map(); // what came in, also after its own short wait but before the others were done
    const got = await readAll(ps, ([ws, r]) => {
      const key = keyOf(ws, r);
      // a denial lets go of the held list whoever asked for the read, a refresh behind a kept answer too
      const read = async () => { const v = await fn(ws, r); if (v && v.denied) repoHeld.delete(key); return v; };
      return repoRead(key, repoTtl(key), read).then((v) => {
        done.set(key, v);
        if (v && v.rows && flights[key]?.v === v) repoHeld.set(key, { v, at: Date.now() });
        // past the budget the lists were made without this read: what was composed from them goes, and the pages ask again
        if (over && v && (v.rows || v.denied)) {
          for (const k of Object.keys(flights)) if (k.startsWith('home:open:')) delete flights[k];
          arrived();
        }
        return v;
      });
    }, ([ws, r]) => quick && !!heldList(keyOf(ws, r)));
    over = true;
    return ps.map(([ws, r], j) => { const key = keyOf(ws, r); return settle(kind, ws, r, key, got[j] || (done.has(key) ? { v: done.get(key) } : null)); });
  };
  // the fields the fleet, the home and the classic page's list all read
  const OPEN_FIELDS = 'number,title,url,headRefName,headRefOid,baseRefName,mergeable,reviewDecision,updatedAt,isDraft,statusCheckRollup,author,body';
  const openKey = (ws, r) => `prs:open:${ws.name}/${r.name}`;
  // Each open PR as home reads it: the body is cut to its summary here, and a Forgejo PR (whose list carries no checks)
  // gets its checks at its head from cel, per head and for a short time, so Home and the Pull requests screen agree.
  const openRead = async (ws, r) => {
    const how = await accessOf(ws, r);
    const got = await forge.openPrs(ws, r, how, OPEN_FIELDS);
    if (!got || !got.rows) return got;
    const rows = [];
    for (let i = 0; i < got.rows.length; i += 4) {
      rows.push(...await Promise.all(got.rows.slice(i, i + 4).map(async ({ body, ...p }) => ({
        ...p, summary: summaryOf(body),
        ...(how && how.forge === 'forgejo' ? { statusCheckRollup: await forge.prChecks(ws, r.name, p.number, p.headRefOid) } : {}),
      }))));
    }
    return { ...got, rows };
  };
  // Merged and closed PRs are fetched BY DATE, not by count (forge.mjs). Every card the page shows asks 90 days or less, so
  // they share ONE 90-day fetch per repo; a longer ask (the Pull requests screen's year, heat?days=365) fetches its own
  // window on demand and never widens the shared one.
  const SHARED_WINDOW = 90;
  const listedKey = (kind, days) => (ws, r) => `prs:${kind}:${ws.name}/${r.name}:${days}`;
  // A listed PR keeps its summary, not its body: the one 90-day list per repo is cached, and a body is most of its bytes.
  const listedRead = (kind, days) => async (ws, r) => {
    const got = await (kind === 'merged' ? forge.mergedPrs : forge.closedPrs)(ws, r, await accessOf(ws, r), Date.now() - days * DAY);
    if (!got || !got.rows) return got;
    return { ...got, rows: got.rows.map(({ body, ...p }) => ({ ...p, summary: summaryOf(body) })) };
  };
  // per repo: the PRs listed, the repos "no access" (no account the workspace declares can read it, with why), "unavailable"
  // (the read failed and there is no earlier answer to stand on) or "reading" (past the budget, still being read)
  const listedInfo = async (kind, wss, days = 0, quick = false) => {
    const window = days > SHARED_WINDOW ? Math.min(365, days) : SHARED_WINDOW;
    const list = []; const access = []; const unavailable = []; const reading = [];
    const ps = pairs(wss);
    const got = await readRepos(kind, ps, listedKey(kind, window), listedRead(kind, window), quick);
    ps.forEach(([ws, r], i) => {
      const v = got[i];
      if (!v) unavailable.push(r.name);
      else if (v.pending) reading.push(r.name);
      else if (v.denied) access.push({ repo: r.name, why: v.denied });
      const rows = v && v.rows ? v.rows : v && v.denied ? [] : heldList(listedKey(kind, window)(ws, r))?.rows || [];
      for (const p of rows) list.push({ ...p, ws: ws.name, repo: r.name });
    });
    return { list, access, unavailable, reading };
  };
  const mergedInfo = async (wss, days = 0) => {
    const { list, access, unavailable, reading } = await listedInfo('merged', wss, days);
    return { list: list.filter((p) => p.mergedAt), noAccess: access.map((a) => a.repo), unavailable, reading };
  };
  const merged = async (wss, days) => (await mergedInfo(wss, days)).list;
  // One repo's failure never fails the list: its PRs are absent, and
  // `openAccess` / `openReading` say which repos and why.
  const open = async (wss) => {
    const ps = pairs(wss);
    const got = await readRepos('open', ps, openKey, openRead);
    return ps.flatMap(([ws, r], i) => {
      const v = got[i];
      const rows = v && v.rows ? v.rows : v && v.denied ? [] : heldList(openKey(ws, r))?.rows || [];
      return rows.map((p) => ({ ...p, ws: ws.name, repo: r.name }));
    });
  };
  // the open PRs as last read, or null when no repo has a list held: for a page whose wait is over before `open` answers
  const openHeld = (wss) => {
    const had = pairs(wss).map(([ws, r]) => [ws, r, heldList(openKey(ws, r))]).filter(([, , h]) => h);
    return had.length ? had.flatMap(([ws, r, h]) => h.rows.map((p) => ({ ...p, ws: ws.name, repo: r.name }))) : null;
  };
  // the repos `open` could not list: [{ws, repo, reason}], reason the
  // denial's why, or 'unavailable' for a failed read
  const openAccess = (wss) => pairs(wss).flatMap(([ws, r]) => {
    const k = `${ws.name}/${r.name}`;
    if (denied.has(`open:${k}`)) return [{ ws: ws.name, repo: r.name, reason: denied.get(`open:${k}`) }];
    return failing.has(`prs:open:${k}`) && !reading.has(`open:${k}`) ? [{ ws: ws.name, repo: r.name, reason: 'unavailable' }] : [];
  });
  // the repos whose open PRs are still being read, past the budget
  const openReading = (wss) => pairs(wss).filter(([ws, r]) => reading.has(`open:${ws.name}/${r.name}`))
    .map(([ws, r]) => ({ ws: ws.name, repo: r.name }));
  // one workspace's open PRs and the repos it could not list, for the
  // classic page's list (server.mjs), from the same reads and caches
  const openFor = async (name) => {
    const ws = (await workspaces()).find((w) => w.name === name);
    if (!ws) return null;
    // each row's review is the one every reader shows (review.mjs), read from the same approvals answer as the cards
    const rows = await open([ws]);
    // the classic page and Talk have no "still loading": they wait the fast wait for the run, then show what is kept
    const got = await within(approvals([ws], rows), FAST_WAIT());
    const appr = got ? got.v : await approvals([ws], rows, true);
    // a run still going has not answered these rows: when it ends, either way, the classic page's kept list is read again
    keptOf[`approvals:${ws.name}`]?.p?.then(() => { delete cache[`prs:${ws.name}`]; });
    const cel = celOfFor([ws]);
    const reviewed = rows.map((p) => ({ ...p, review: reviewFor(p, appr, cel, answerOf(p, appr)) }));
    return { rows: reviewed, unreadable: openAccess([ws]), reading: openReading([ws]), repos: ws.repos.filter((r) => r && r.name).length };
  };

  // ---- activity -----------------------------------------------------------
  const activity = async (wss) => {
    const names = new Set(wss.map((w) => w.name));
    const items = [];
    for (const p of await merged(wss)) {
      items.push({ ts: iso(p.mergedAt), ws: p.ws, kind: 'merge', text: `${p.repo}#${p.number} merged: ${p.title}`, url: p.url });
    }
    for (const list of await Promise.all(wss.map(wsActivity))) items.push(...list);
    for (const a of readJsonl(ACTIVITY())) if (names.has(a.ws) && iso(a.ts)) items.push({ ...a, ts: iso(a.ts) });
    // a line that names a PR of a repo withheld from its workspace is not shown: an inbox message or card title names it as text
    const shown = items.filter((i) => { const ws = wss.find((w) => w.name === i.ws); return !ws || !namesWithheld(i.text, ws); });
    shown.sort((a, b) => (a.ts < b.ts ? 1 : a.ts > b.ts ? -1 : 0));
    return shown;
  };
  // one workspace's inbox items, rebuilt only when cel hands back new mail (mail.mjs keeps the same rows while none is new)
  // rather than re-dated on every request. The items are shared: never mutate them.
  const actMemo = new Map();
  const wsActivity = async (ws) => {
    const m0 = actMemo.get(ws.name);
    if (m0 && Date.now() < m0.until) return m0.items;
    // a read cel could not give keeps what this workspace had, or none: its failure is cel's to report, not the feed's. The
    // feed is put together every few seconds while a page is open, so the read is tried again only every half minute
    const mail = await inboxMail.rows(ws.name).catch(() => null);
    if (mail === null) {
      const items = m0 ? m0.items : [];
      actMemo.set(ws.name, { mail: m0?.mail, items, until: Date.now() + Math.min(KEYED_TTL(), 30000) });
      return items;
    }
    if (m0 && m0.mail === mail) return m0.items;
    const items = [];
    const decisions = new Map(mail.filter((m) => m.kind === 'decision' || m.kind === 'blocked').map((m) => [m.id, m]));
    for (const m of mail) {
      const ts = iso(m.ts);
      if (!ts) continue;
      const msg = String(m.message || '').slice(0, 200);
      if (m.kind === 'decision') items.push({ ts, ws: ws.name, kind: 'decision', sub: 'new', text: `decision asked: ${msg}`, ...(m.routine === true ? { routine: true, title: msg } : {}) });
      else if (m.kind === 'resolution' && decisions.has(m.ref)) {
        const d = decisions.get(m.ref);
        items.push({ ts, ws: ws.name, kind: d.kind === 'decision' ? 'decision' : 'incident', sub: 'closed',
          text: `closed: ${String(d.message || '').slice(0, 160)}` });
      } else if (m.kind === 'blocked' || m.kind === 'escalation') items.push({ ts, ws: ws.name, kind: 'incident', sub: 'new', text: msg });
    }
    actMemo.set(ws.name, { mail, items, until: 0 });
    return items;
  };
  // a ring, newest CEL_DASH_ACTIVITY_KEEP lines: the feed
  // only ever shows the recent past, and a log nobody trims is a disk leak
  const logAct = (ws, text) => {
    try {
      const keep = Math.max(1, Number(process.env.CEL_DASH_ACTIVITY_KEEP) || 1000);
      mkdirSync(dirname(ACTIVITY()), { recursive: true });
      appendFileSync(ACTIVITY(), JSON.stringify({ ts: new Date().toISOString(), ws, kind: 'orchestrator', text }) + '\n');
      const lines = readFileSync(ACTIVITY(), 'utf8').split('\n').filter(Boolean);
      if (lines.length > keep) writeFileSync(ACTIVITY(), lines.slice(-keep).join('\n') + '\n');
    } catch { /* the act happened; a lost log line must not undo it */ }
  };

  // ---- stuck --------------------------------------------------------------
  // an open PR GitHub cannot merge: its agent should rebase it
  const stuck = async (wss) => (await open(wss)).filter((p) => p.mergeable === 'CONFLICTING').map((p) => {
    const ref = `${p.repo}/${p.headRefName}`;
    return { ws: p.ws, ref, reason: 'merge_conflict', since: iso(p.updatedAt) || null,
      fix: { label: `tell ${p.repo}-orch`, action: 'stuck.merge_conflict' }, text: STUCK.merge_conflict };
  });

  // ---- "since you last looked", per browser -------------------------------
  const COOKIE = 'cel_v2_seen';
  const cookieToken = (req) => {
    const m = new RegExp(`(?:^|;\\s*)${COOKIE}=([A-Za-z0-9_-]{16,64})`).exec(req.headers.cookie || '');
    return m ? m[1] : null;
  };
  const seenStore = () => { try { return JSON.parse(readFileSync(SEEN(), 'utf8')) || {}; } catch { return {}; } };
  // when THIS browser last looked: what it asks with, else what is kept for its cookie, else a day ago
  const seenAt = (req, url) => {
    const tok = cookieToken(req);
    return iso(url.searchParams.get('at')) || (tok && iso(seenStore()[tok])) || new Date(Date.now() - DAY).toISOString();
  };
  const markSeen = (req, res) => {
    let tok = cookieToken(req);
    if (!tok) {
      tok = randomBytes(18).toString('base64url');
      res.setHeader('set-cookie', `${COOKIE}=${tok}; Path=/; SameSite=Strict; HttpOnly; Max-Age=31536000`);
    }
    const s = seenStore();
    s[tok] = new Date().toISOString();
    // a token per browser ever used; keep the newest few hundred
    const keep = Object.entries(s).sort((a, b) => (a[1] < b[1] ? 1 : -1)).slice(0, 200);
    mkdirSync(dirname(SEEN()), { recursive: true });
    writeFileSync(SEEN(), JSON.stringify(Object.fromEntries(keep)));
    return s[tok];
  };
  // null when `peek` is 'now' and either list has no value yet
  const since = async (req, url, wss, peek = false) => {
    const tok = cookieToken(req);
    const at = iso(url.searchParams.get('at')) || (tok && iso(seenStore()[tok])) || new Date(Date.now() - DAY).toISOString();
    const a = await feed(`activity:${wsKey(wss)}`, () => activity(wss), peek);
    const s = await feed(`stuck:${wsKey(wss)}`, () => stuck(wss), peek);
    if (!a || !s) return null;
    const items = a.v.filter((i) => i.ts > at);
    const st = s.v;
    return {
      at,
      counts: {
        merged: items.filter((i) => i.kind === 'merge').length,
        decisions_closed: items.filter((i) => i.kind === 'decision' && i.sub === 'closed').length,
        decisions_new: items.filter((i) => i.kind === 'decision' && i.sub === 'new').length,
        incidents: items.filter((i) => i.kind === 'incident' && i.sub === 'new').length,
        stuck: st.length,
      },
      items: items.slice(0, 100),
    };
  };

  // ---- the Activity page: everything that happened, newest first ----------
  // The classic activity feed (merges, decisions, incidents, agent notes) with what
  // the app's other screens know: a backlog item added or built, a run finished, a
  // routine notice. Each row says what it is about so the page can open it: a PR
  // (`repo`, `number`, `url`), a backlog item (`product`, `item`), a run (`product`,
  // `run`) or a decision card (`card`). `at` is when this browser last looked and
  // `new` counts the rows after it, which is what the rail shows.
  const NEWS_KEEP = 200;
  const NEWS_KIND = { merge: 'landed', decision: 'ask', incident: 'incident', orchestrator: 'notice' };
  const news = async (req, url, wss) => {
    const at = seenAt(req, url);
    const now = Date.now();
    // the activity read waits the wait like the rest (b108): one still reading is named, and it lands behind the answer
    const ap = feed(`activity:${wsKey(wss)}`, () => activity(wss));
    const [aw, bl, rn, dc] = await Promise.all([within(ap, FAST_WAIT()), backlogFeed(wss), runsFeed(wss), decisionsFeed(wss, false)]);
    const a = aw ? aw.v : null;
    if (!aw) ap.then(() => arrived(), () => {});
    const items = [];
    // a routine notice is news, not an ask, and is said once: by its card while that is open, else by its mail
    const open = new Set((dc.items || []).filter((d) => d.routine).map((d) => `${d.workspace}\n${String(d.title || '').slice(0, 200)}`));
    for (const i of a ? a.v : []) {
      const m = i.kind === 'merge' ? /^([A-Za-z0-9._-]+)#(\d+) / .exec(i.text || '') : null;
      if (i.routine) { if (!open.has(`${i.ws}\n${i.title}`)) items.push({ ts: i.ts, ws: i.ws, kind: 'notice', text: i.title }); continue; }
      items.push({ ts: i.ts, ws: i.ws, kind: NEWS_KIND[i.kind] || 'notice', text: i.text, ...(i.url ? { url: i.url } : {}), ...(m ? { repo: m[1], number: Number(m[2]) } : {}) });
    }
    for (const it of bl.items) {
      if (it.created_at) items.push({ ts: it.created_at, ws: it.ws, kind: 'added', text: `Item added: ${it.id} ${it.title}`, product: it.product, item: it.id });
      if (it.status === 'built' && it.updated_at) items.push({ ts: it.updated_at, ws: it.ws, kind: 'built', text: `Built: ${it.id} ${it.title}`, product: it.product, item: it.id });
    }
    for (const r of rn.runs) {
      if (r.status === 'done' && r.updated_at) items.push({ ts: r.updated_at, ws: r.ws, kind: 'built', text: `${r.product} run finished${r.said && r.said !== 'done' ? `: ${r.said}` : ''}`, product: r.product, run: r.id });
    }
    for (const d of dc.items || []) {
      if (d.routine && Number.isFinite(d.age_secs)) items.push({ ts: new Date(now - d.age_secs * 1000).toISOString(), ws: d.workspace, kind: 'notice', text: String(d.title || '').slice(0, 200), card: d.id });
    }
    items.sort((x, y) => (x.ts < y.ts ? 1 : x.ts > y.ts ? -1 : 0));
    return {
      at: new Date(now).toISOString(), seen: at, new: items.filter((i) => i.ts > at).length, items: items.slice(0, NEWS_KEEP),
      loading: [...(aw ? [] : ['activity']), ...bl.loading, ...rn.loading, ...dc.loading], unavailable: [...bl.unavailable, ...rn.unavailable, ...dc.unavailable],
    };
  };

  // ---- who each live agent is ---------------------------------------------
  // By the identity cel gave it - a directory and a cel_alias_norm name -
  // never by a name's shape alone, and never by which terminal holds it (a
  // row says its backend, Herdr or Rex, and keeps its own address):
  //  - a solo LANE (cel agent start solo --lane) stands in
  //    <ws>/.cel/solo/<product>/lane-<lane> and is named <product>-<lane>;
  //  - a reviewer (cel agent start reviewer) stands in its review checkout of
  //    <repo>#<n> and is named <repo>-pr-<n>-review (an extra one,
  //    --focus, <repo>-pr-<n>-review-<focus>; a QA agent, --qa,
  //    <repo>-pr-<n>-qa-<focus>), for a repo the workspace declares;
  //  - a main agent carries one of the workspace's `-orch` names (w.mains)
  //    and stands in that workspace.
  const under = (cwd, dir) => !!cwd && !!dir && (cwd === dir || cwd.startsWith(dir + '/'));
  const LANE = /^[a-z0-9]+(-[a-z0-9]+)*$/;
  const REVIEWER = /-pr-(\d+)-(?:review(?:-[a-z0-9_-]*)?|qa(?:-[a-z0-9_-]*)?)$/;
  // where `cel agent start reviewer` checks a PR out and stands its reviewer
  // (lib/run.sh _run_review_dir, reviewer_checkout_path): <dir>/<repo>-pr-<n>,
  // or a later round's <dir>/<repo>-pr-<n>.round.<k>; an extra agent's
  // <dir>/<repo>-pr-<n>-<kind>-<focus>[.round.<k>] (kind review for --focus,
  // qa for --qa). Answers null for the plain reviewer, {kind, focus} for an
  // extra one, or undefined when cwd is neither.
  const REVIEWS = () => process.env.CEL_REVIEW_DIR
    || join(process.env.XDG_STATE_HOME || join(homedir(), '.local', 'state'), 'cel', 'reviews');
  const inReview = (cwd, repo, pr) => {
    const c = cwd.replace(/ \(deleted\)$/, '');
    const at = join(REVIEWS(), `${repo}-pr-${pr}`);
    if (under(c, at) || c.startsWith(`${at}.round.`)) return null;
    for (const kind of ['review', 'qa']) {
      if (!c.startsWith(`${at}-${kind}-`)) continue;
      const focus = c.slice(`${at}-${kind}-`.length).split('/')[0].split('.round.')[0];
      return LANE.test(focus) ? { kind, focus } : undefined;
    }
    return undefined;
  };
  const laneBase = (w, product) => join(w.path, '.cel', 'solo', product, 'lane-');
  // A turn's error time, as the feed's other times: ISO, from unix seconds.
  const isoSecs = (s) => (Number(s) > 0 ? new Date(Number(s) * 1000).toISOString() : null);
  // The standing agents identity does not place (the Agents screen lists them too): the box's core, each
  // workspace's lead, and a team member - the three cel names by role or folder (lib/budget.sh's members).
  const isStanding = (a) => a.role === 'core' || a.role === 'lead' || (a.cwd || '').includes('/.cel/teams/');
  // A lead's product: its receipt may name none, but cel stands it in <ws>/.cel/products/<product>/lead
  // (lib/workspace.sh ws_lead_dir), which does. Only a product of the workspace it stands in counts.
  const leadProductOf = (a, w) => {
    if (!w || a.role !== 'lead' || !under(a.workspace || a.cwd, w.path)) return null;
    const m = /\/\.cel\/products\/([^/]+)\/lead\/?$/.exec(a.cwd || '');
    const p = a.product || (m && m[1]);
    return p && (w.products || []).some((x) => x.name === p) ? p : null;
  };
  const soloProducts = (w) => w.products.filter((p) => p.mode === 'solo').map((p) => p.name);
  const identities = async (wss, list = null) => { // `list`: the roster the caller has read, for an answer that shows both
    const ag = list || await agents();
    const mains = []; const lanes = []; const reviewers = []; const rest = []; const keys = [];
    for (const a of ag) {
      const cwd = a.cwd;
      const me = { name: a.name, status: a.status, pane: a.pane, backend: a.backend, runtime: a.runtime || null, cwd, error: a.error ? { message: a.error.message, since: isoSecs(a.error.since) } : null };
      if (!me.name) continue;
      // a pane whose directory was deleted is no live lane (lib/mode.sh)
      const lane = [];
      if (!cwd.endsWith(' (deleted)')) {
        for (const w of wss) for (const product of soloProducts(w)) {
          const b = laneBase(w, product);
          const l = cwd.startsWith(b) ? cwd.slice(b.length).split('/')[0] : '';
          if (LANE.test(l) && l !== 'orch') lane.push({ w, product, lane: l, key: `${product}/${l}` });
        }
      }
      const review = [];
      const m = REVIEWER.exec(me.name);
      // a reviewer is its canonical name AND its own review checkout
      if (m) for (const w of wss) for (const r of w.repos) {
        const x = r && r.name ? inReview(cwd, r.name, m[1]) : undefined;
        if (x !== undefined) review.push({ w, repo: r.name, pr: Number(m[1]), ...(x || {}), key: `${r.name}/pr-${m[1]}-${x ? `${x.kind}-${x.focus}` : 'review'}` });
      }
      for (const c of [...lane, ...review]) keys.push(c.key);
      rest.push({ me, lane, review });
    }
    const canon = keys.length ? await canonical(keys) : new Map();
    for (const { me, lane, review } of rest) {
      const l = lane.find((c) => canon.get(c.key) === me.name);
      if (l) { lanes.push({ ...me, ws: l.w.name, mode: 'solo', product: l.product, lane: l.lane }); continue; }
      const rv = review.find((c) => canon.get(c.key) === me.name);
      if (rv) { reviewers.push({ ...me, ws: rv.w.name, repo: rv.repo, pr: rv.pr, ...(rv.focus ? { focus: rv.focus } : {}), ...(rv.kind === 'qa' ? { kind: 'qa' } : {}) }); continue; }
      const home = wss.find((w) => under(me.cwd, w.path) && w.mains.has(me.name));
      if (home) mains.push({ ...me, ws: home.name, ...home.mains.get(me.name) });
    }
    return { mains, lanes, reviewers };
  };
  // A workspace's solo lanes as cel made them - every lane-<name> directory
  // of a solo product, live or not - each by its canonical name. This, not a
  // live pane, is what a lane's mailbox and restart bind to.
  const laneDirs = async (w) => {
    const found = [];
    for (const product of soloProducts(w)) {
      let names = [];
      try { names = readdirSync(join(w.path, '.cel', 'solo', product)); } catch { names = []; }
      for (const d of names) {
        const l = d.startsWith('lane-') ? d.slice(5) : '';
        if (LANE.test(l) && l !== 'orch') found.push({ product, lane: l, key: `${product}/${l}` });
      }
    }
    const canon = found.length ? await canonical(found.map((x) => x.key)) : new Map();
    return found.filter((x) => canon.get(x.key)).map((x) => ({ ...x, name: canon.get(x.key) }));
  };
  // The branch a checkout stands on, read from its own .git (a worktree's is
  // a file naming its gitdir); '' for a directory that is no checkout, or a
  // detached head. This is the one place a solo agent's current branch is
  // written down.
  const branchAt = (dir) => {
    let head;
    try {
      const g = /^gitdir:\s*(.+)$/m.exec(readFileSync(join(dir, '.git'), 'utf8'));
      if (!g) return '';
      head = join(resolve(dir, g[1].trim()), 'HEAD');
    } catch (e) {
      if (!e || e.code !== 'EISDIR') return '';
      head = join(dir, '.git', 'HEAD');
    }
    try { const m = /^ref: refs\/heads\/(.+)$/m.exec(readFileSync(head, 'utf8')); return m ? m[1].trim() : ''; } catch { return ''; }
  };
  // a solo agent's branch, where its pane stands in a checkout, and the PR
  // from that branch in its workspace
  const soloWork = (x, prs) => {
    const branch = branchAt(x.cwd);
    if (!branch) return {};
    const pr = prs.find((p) => p.ws === x.ws && String(p.headRefName).toLowerCase() === branch.toLowerCase());
    return { branch, ...(pr ? { repo: pr.repo, pr: pr.number } : {}) };
  };

  // ---- lanes --------------------------------------------------------------
  // waiting means a pane that said "blocked" - a person is needed - and
  // nothing else.
  const PANE_STATE = { working: 'running', blocked: 'waiting', idle: 'idle', done: 'idle' };
  // the sample ring indexed once per change, cwd -> what its pane said,
  // oldest first, so a request never rescans the ring per agent
  let paneMemo = { rows: null, idx: new Map() };
  const paneIndex = () => {
    const rows = readJsonl(SAMPLES());
    if (paneMemo.rows === rows) return paneMemo.idx;
    const samples = rows.map((s) => ({ panes: s.panes, t: new Date(s.ts).getTime() })).filter((s) => s.t).sort((a, b) => a.t - b.t);
    const idx = new Map();
    for (const s of samples) {
      const seen = new Set();
      for (const p of s.panes || []) {
        // the first pane in a sample for a cwd is the one that counts
        if (!p || !p.cwd || seen.has(p.cwd)) continue;
        seen.add(p.cwd);
        let l = idx.get(p.cwd); if (!l) { l = []; idx.set(p.cwd, l); }
        l.push({ t: s.t, state: PANE_STATE[p.status] || 'idle' });
      }
    }
    paneMemo = { rows, idx };
    return idx;
  };
  // spans clipped to the window, touching same-state spans merged
  const clipSpans = (spans, start, clipTo) => {
    const clipped = [];
    for (const s2 of spans) {
      const from = Math.max(s2.from, start); const to = Math.min(s2.to, clipTo);
      if (to <= from) continue;
      const prev = clipped[clipped.length - 1];
      if (prev && prev.state === s2.state && prev.to >= from) prev.to = Math.max(prev.to, to);
      else clipped.push({ from, to, state: s2.state });
    }
    return clipped.map((x) => ({ from: iso(x.from), to: iso(x.to), state: x.state }));
  };
  // A solo agent's own pane's samples are its spans. A
  // sample stands for at most SAMPLE_SPAN - the strip's half-hour slot - so a
  // steward that stopped sampling is not drawn as work, and the live pane has
  // the last word from its last sample on (or, with none that recent, for the
  // minute it was just seen live).
  const SAMPLE_SPAN = 1800e3;
  const soloSpans = (x, byCwd, now) => {
    const mine = (byCwd.get(x.cwd) || []).filter((m) => m.t <= now);
    const spans = mine.map((m, i) => ({ from: m.t, to: Math.min(i + 1 < mine.length ? mine[i + 1].t : now, m.t + SAMPLE_SPAN), state: m.state }));
    const live = PANE_STATE[x.status] || 'idle';
    const last = spans[spans.length - 1];
    if (last && now - last.from <= SAMPLE_SPAN) { last.to = now; last.state = live; }
    else spans.push({ from: now - 60e3, to: now, state: live });
    return spans;
  };
  const lanes = async (url, wss) => {
    const range = url.searchParams.get('range') || 'today';
    const now = Date.now();
    let start; let end;
    if (range === 'today') { const d = new Date(); d.setHours(0, 0, 0, 0); start = d.getTime(); end = start + DAY; }
    else { start = now - (range === '3d' ? 3 : 7) * DAY; end = now; }
    const byCwd = paneIndex();
    const id = await identities(wss);
    let prs = [];
    try { prs = [...await open(wss), ...await merged(wss)]; } catch { prs = []; }
    const clipTo = Math.min(end, now);
    const out = [];
    for (const ws of wss) {
      const lanesOut = [];
      // a solo product's agents - its main one and each live lane - each a
      // row of its own
      for (const x of [...id.mains.filter((m) => m.mode === 'solo'), ...id.lanes]) {
        if (x.ws !== ws.name) continue;
        const segments = clipSpans(soloSpans(x, byCwd, now), start, clipTo);
        if (!segments.length) continue;
        lanesOut.push({ ref: x.name, kind: x.lane ? 'lane' : 'solo', agent: x.name, product: x.product,
          ...(x.lane ? { lane: x.lane } : {}), ...soloWork(x, prs), label: x.name, segments });
      }
      out.push({ ws: ws.name, lanes: lanesOut });
    }
    return { start: iso(start), end: iso(end), now: iso(now), workspaces: out };
  };

  // ---- fleet: who is running and what is open, across workspaces ----------
  // A solo product's PR is approved by `cel pr land`'s rule, asked of
  // `cel pr approvals` (lib/solo.sh) and never re-derived here: the plain
  // reviewer and every extra one the review policy requires, each at the
  // current head. A PR that is not a solo product's (`n/a`) keeps the forge's
  // review decision. A solo PR `cel pr approvals` has not answered for, or
  // could not, reads as still being read or as not readable, never as the
  // forge has it; one whose reviews cannot be read (`unknown`) is not
  // approved. `waiting` names the required reviewers that have not approved
  // the current head.
  // Only the PRs of a solo product are asked for: cel answers every other repo
  // `n/a` (lib/solo.sh _solo_resolve refuses a product not in solo mode), so a
  // read for one would only confirm what is already known, and a workspace with
  // no PR of a solo product is not asked at all. The modes are the workspace's
  // own (workspaces(): a product's mode, solo by default, and an implicit
  // product's repo mode), the answer ws_build_mode gives.
  const soloRepos = (ws) => new Set((ws.products || []).filter((p) => p.mode === 'solo').flatMap((p) => p.repos || []));
  // `peek`: the kept answers as they are, and no run started: for a list held while the new one is read (b238), whose PRs are
  // not the ones to ask for.
  const approvals = async (wss, pulls, peek = false) => {
    const out = new Map();
    const unanswered = new Map();
    out.unanswered = unanswered;
    const ats = [];
    await Promise.all(wss.map(async (ws) => {
      const solo = soloRepos(ws);
      const refs = pulls.filter((p) => p.ws === ws.name && solo.has(p.repo)).map((p) => `${p.repo}#${p.number}`);
      if (!refs.length) return;
      // peek with nothing kept yet: no answer and no failure, so the rows read as still being read (v undefined), never failed
      const k = peek ? keptOf[`approvals:${ws.name}`] || { v: undefined, at: 0 } : kept(`approvals:${ws.name}`, {
        ttlMs: APPROVALS_TTL(), savedAs: { kind: 'approvals', key: ws.name },
        // a verdict recorded on this box; one given on the forge has no file here and waits for the ttl
        changedAt: () => stampOf([reviewsFile(ws)]), drop: dropPulls,
        fn: async () => {
          const raw = await run(CEL(), ['pr', 'approvals', '--workspace', ws.name, '--json', ...refs], APPROVALS_RUN_MS());
          let rows;
          try { rows = JSON.parse(raw || ''); } catch { return null; }
          if (!Array.isArray(rows)) return null;
          // cel exits 0 with a repo it could not read: why goes to the log, once for the repo
          const unread = rows.filter((a) => isObj(a) && a.unread === true && isStr(a.ref));
          for (const repo of new Set(unread.map((a) => a.ref.split('#')[0]))) {
            const its = unread.filter((a) => a.ref.startsWith(`${repo}#`));
            logSaid('cel pr approvals', `${ws.name}/${repo} unread, ${its.length} asked`, isStr(its[0].reason) ? its[0].reason : '');
          }
          await within(listAgain(ws, rows), FAST_WAIT()); // a slower one ends behind the answer, and says so itself
          return heldRows(keptOf[`approvals:${ws.name}`], rows);
        },
      });
      const got = k.v !== undefined ? k.v : peek ? null : await (k.p || Promise.resolve(null));
      // A failing run keeps serving the last good rows with their time, and the source is named
      // unavailable; rows older than APPROVALS_MAX_MS are dropped, and stay unavailable unless a run
      // is in flight to replace them: then they are still being read.
      const young = !!got && Date.now() - k.at <= APPROVALS_MAX_MS();
      // a PR with no row here is still being read while the workspace has an answer (a PR newer than it) or none yet; it
      // has failed when the last run failed, or the answer is too old to stand on with no run to replace it (review.mjs: "reading" or "failed")
      unanswered.set(ws.name, k.failing || k.v === null || (got && !young && !k.p) ? 'failed' : 'reading');
      // a run still going has neither answered nor failed: noted as failed, it would keep the snapshot of this start unsaved
      if (!peek && (young || k.failing || !k.p)) note(`approvals:${ws.name}`, young && !k.failing ? got : null);
      if ((!young && !k.p) || k.failing) out.unavailable = true;
      if (!young) return;
      const rows = (got.rows || []).filter((a) => a && a.ref);
      if (!rows.length || rows.some((a) => a.unread !== true)) ats.push(k.at); // a run that read nothing has no time to give
      for (const a of rows) {
        if (a.unread !== true) { out.set(`${ws.name}:${a.ref}`, a); continue; }
        // a repo cel could not read this time: its last good row, for as long as any kept answer is one; else its own
        // `unknown`, never no row, which would let the forge's review decision stand for a solo PR (fleetOf)
        out.unavailable = true;
        const held = isObj(a.last) && Date.now() - a.at <= APPROVALS_MAX_MS();
        if (held) ats.push(a.at);
        out.set(`${ws.name}:${a.ref}`, held ? a.last : a);
      }
    }));
    out.asOf = ats.length ? Math.min(...ats) : null;
    return out;
  };
  // A repo whose one read failed has its PRs answered `unread` (lib/solo.sh, b236). Each keeps the last good row, with the
  // time it was read, also when no repo could be read. The next run is on the usual timer.
  const heldRows = (e, rows) => {
    const had = new Map((e?.v?.rows || []).filter((a) => isObj(a) && isStr(a.ref)).map((a) => [a.ref, a]));
    return { rows: rows.map((a) => {
      if (!isObj(a) || a.unread !== true) return a;
      const b = had.get(a.ref);
      if (!b) return a;
      return b.unread === true ? { ...a, last: b.last, at: b.at } : { ...a, last: b, at: e.at };
    }) };
  };
  // cel asks the forge for each PR's head; the list here is kept for minutes. After a push the two differ, and an approval
  // of the new head is not shown on the old one (fleetOf). So the list of that repo is read again, once for each approvals
  // read, before the answer is given (b233).
  const listAgain = async (ws, rows) => {
    const headOf = new Map(rows.filter((a) => isObj(a) && isStr(a.ref) && isStr(a.head)).map((a) => [a.ref, a.head]));
    const behind = (r) => (flights[openKey(ws, r)]?.v?.rows || []).some((p) => {
      const head = headOf.get(`${r.name}#${p.number}`);
      return !!head && isStr(p.headRefOid) && head !== p.headRefOid;
    });
    const again = await Promise.all(ws.repos.filter((r) => r && r.name && behind(r)).map(async (r) => {
      const key = openKey(ws, r); const f = flights[key];
      if (f.p) await f.p; // one already being read may have begun before the push
      if (!behind(r)) return true;
      f.t = 0;
      await repoRead(key, repoTtl(key), () => openRead(ws, r));
      if (f.p) await f.p;
      return !behind(r);
    }));
    if (!again.some(Boolean)) return;
    for (const k of Object.keys(flights)) if (k.startsWith('home:open:')) delete flights[k]; // composed from the old list
    dropPulls(); arrived();
  };
  // THE REVIEW OF ONE PR, as every reader shows it (review.mjs reviewOf). cel's answer counts only for the PR's current head: an
  // answer for another head is no answer, and a PR with no answer is never approved, whatever the forge says.
  const answerOf = (p, appr) => {
    const a0 = appr.get(`${p.ws}:${p.repo}#${p.number}`);
    const moved = !!a0 && typeof a0.head === 'string' && typeof p.headRefOid === 'string' && a0.head !== p.headRefOid;
    return moved ? null : a0 ?? null;
  };
  const reviewFor = (p, appr, celOf, a) => reviewOf({ cel: celOf(p.ws, p.repo), forge: p.reviewDecision, answer: a,
    unanswered: appr.unanswered?.get(p.ws) ?? 'reading' });
  // whether a repo's approvals are cel's own (a solo product's repo) across the workspaces asked
  const celOfFor = (wss) => {
    const cel = new Set(wss.flatMap((ws) => [...soloRepos(ws)].map((r) => `${ws.name}/${r}`)));
    return (ws, repo) => cel.has(`${ws}/${repo}`);
  };
  // who is running and what is open, from the reads already made: a roster
  // with no PR list yet (a cold start's first paint) is `fleetOf(id, [], new Map())`
  const fleetOf = (id, pulls, appr, celOf = () => false) => {
    // main agents and solo lanes: each restartable and mailable by its name;
    // a solo one says which branch and PR it is on where its pane shows it
    const orchestrators = [...id.mains, ...id.lanes].map(({ cwd, ...x }) => ({ ...x, ...(x.mode === 'solo' ? soloWork({ ...x, cwd }, pulls) : {}) }));
    const reviewers = id.reviewers.map(({ cwd, ...x }) => {
      const pr = pulls.find((p) => p.ws === x.ws && p.repo === x.repo && p.number === x.pr);
      return { ...x, ...(pr ? { branch: pr.headRefName, title: pr.title } : {}) };
    });
    const prs = pulls.map((p) => {
      const a = answerOf(p, appr);
      const solo = !!a && a.state !== 'n/a';
      const waiting = solo ? (a.reviewers || []).filter((r) => r.required && r.state !== 'approved').map((r) => r.alias) : [];
      return { ws: p.ws, repo: p.repo, number: p.number, title: p.title, url: p.url, branch: p.headRefName,
        // review.mjs: cel's answer for this head decides a cel product's PR (approved only by land's rule); with no answer the PR
        // says its approval is still being read or could not be read, and only a person's change request on the forge shows through
        review: reviewFor(p, appr, celOf, a),
        ...(solo ? { waiting } : {}), mergeable: p.mergeable || '', draft: !!p.isDraft,
        // the checks at the PR's head in one word (forge.mjs checksOf): Land all offers only a green one
        checks: checksOf(p.statusCheckRollup), summary: p.summary ?? null,
        // the head the PR is at: the checkpoint call for it is matched to this head
        head: p.headRefOid ?? null,
        // the branch the head is judged against (the risk preview's merge base)
        base: p.baseRefName || null };
    });
    return { orchestrators, reviewers, prs };
  };
  const fleet = async (wss) => {
    const id = await identities(wss);
    const pulls = await open(wss);
    // the repos whose PRs could not be listed, and why
    return { ...fleetOf(id, pulls, await approvals(wss, pulls), celOfFor(wss)), unreadable: openAccess(wss), reading: openReading(wss) };
  };

  // ---- home: the factory screen (tools/dash/app) ----------------------------
  // One answer for the app's home, joined from reads the cards above already
  // make - the roster, the gh pass, `cel solo approvals`, `cel quota` - plus
  // `cel fleet --json` for what only it knows: each product agent's model,
  // start and unread mail, each product's worktree count, the box's memory.
  // A read with no answer within the fast wait is named in `loading` (its
  // run carries on behind), one that failed in `unavailable`: the page says
  // which, rather than drawing a calm zero. The PR pass and the approvals
  // are kept whole per scope: a repo gh cannot read is retried per pass, and
  // a pass that waits on it must still reach the next ask.
  // `cel fleet` answers at once from its own cache and refills it behind, so the read a change starts can still give the
  // document from before it: one built before the change was seen is read again every 30 s until a newer one is there.
  const boxFleet = () => {
    const { v: stamp, since } = heldFleet();
    const kept = flights['home:fleet']?.v;
    const behind = !!kept && Date.parse(kept.generated_at) < since;
    const p = slow('home:fleet', behind ? HELD_MS() : KEYED_TTL(), async () => {
      const out = await run(CEL(), ['fleet', '--json'], 30000);
      try { const j = JSON.parse(out || ''); return j && Array.isArray(j.workspaces) ? j : null; } catch { return null; }
    }, () => stamp);
    return kept || p; // the page never waits on a re-read
  };
  const within = (p, ms) => Promise.race([Promise.resolve(p).then((v) => ({ v }), () => ({ v: null })), sleep(ms).then(() => null)]);
  // the same for a page of its own: one answered "loading" is told when that read is done, if it brought something (`good`).
  // A PAGE KEEPS ITS LIST WHILE THE NEW ONE LOADS (b238): `held` gives what the read before this one brought, or null. It is
  // the answer meanwhile, marked `behind`, and the feed still names the read in `loading`, so the page asks again.
  // With something held the wait is short (b108): he sees the list from before at once, and the new one when it is in.
  const has = (v) => v !== null && v !== undefined;
  const withinSaid = async (p, good, held = () => null, wait = has(held()) ? HELD_WAIT() : FAST_WAIT()) => {
    const r = await within(p, wait);
    if (r) return r;
    Promise.resolve(p).then((v) => { if (good(v)) arrived(); }, () => {});
    const had = held();
    return had === null || had === undefined ? null : { v: had, behind: true };
  };
  // Who is running, as Home last had it, per scope: an agent's change makes the roster be read again, and one slower
  // than the page's wait must not blank the agents the page shows (b131). A minute at most, then it says it is reading.
  const homeIds = new Map();
  const HOME_IDS_MAX = 60000;
  // Home's own counts, made here for the live answer and again for a copy with something left out of it (shownNow)
  const prCounts = (prs) => ({ open: prs.length, approved: prs.filter((x) => x.review === 'APPROVED').length,
    changes: prs.filter((x) => x.review === 'CHANGES_REQUESTED').length, draft: prs.filter((x) => x.draft).length,
    conflicting: prs.filter((x) => x.mergeable === 'CONFLICTING').length });
  const agentCounts = (mine) => ({ total: mine.length, working: mine.filter((a) => a.status === 'working').length, blocked: mine.filter((a) => a.status === 'blocked').length });
  // a routine notice (P3's noise class, `routine: true`) never counts as needing you
  const needsOf = (cards, wss, all) => {
    const open = cards.filter((d) => d && !d.routine && (all || wss.some((w) => w.name === d.workspace)));
    const byWs = new Map();
    for (const d of open) { const k = d.workspace || '?'; const e = byWs.get(k) || { ws: k, n: 0, urgent: 0 }; e.n++; if (d.urgent) e.urgent++; byWs.set(k, e); }
    return { total: open.length, urgent: open.filter((d) => d.urgent).length, by: [...byWs.values()] };
  };
  const home = async (wss, all) => {
    const wait = FAST_WAIT();
    const loading = []; const unavailable = [];
    // `held`: the part has an answer from before, which stands in for a slower read (still named in `loading`)
    const read = async (name, p, held = false) => {
      const r = await within(p, held ? HELD_WAIT() : wait);
      if (!r) {
        loading.push(name);
        // some answer when their command failed too: usage and approvals with an object, decisions with an empty list
        // (a failed PR list is held back by its own back-off)
        Promise.resolve(p).then((v) => {
          if (v === null || v === undefined || v.unavailable || (name === 'usage' && failing.has('quota'))) return;
          if (name === 'decisions' && !goodRead('decisions')) return;
          arrived();
        }, () => {});
        return null;
      }
      if (r.v === null || r.v === undefined) { unavailable.push(name); return null; }
      return r.v;
    };
    const k = wsKey(wss);
    const prsP = slow(`home:open:${k}`, 60000, () => open(wss));
    const apprP = prsP.then((p) => (p ? approvals(wss, p) : new Map()));
    // a roster that failed is said so (`failed`): not an answer of no agents, and not kept as a whole copy
    const rosterP = agentsCold().then((l) => ({ l, failed: false }), () => ({ l: cache.agents?.v || [], failed: true }));
    // read once and used for both: a second ask, made while the first one's read runs, is given the roster from before it
    const idP = rosterP.then(async ({ l: list, failed }) => {
      const got = { id: await identities(wss, list || []), roster: list || [], failed };
      homeIds.set(k, { v: got, at: Date.now() });
      return got;
    });
    const readIds = async () => {
      const had = homeIds.get(k);
      // the full wait, also with a roster held: the one from before is given meanwhile, and named in `loading` like any other
      const r = await within(idP, wait);
      if (!r) {
        // a roster that failed answers with the last one, or none
        idP.then(() => { if (goodRead('agents')) arrived(); }, () => {});
        loading.push('agents');
        return had && Date.now() - had.at <= HOME_IDS_MAX ? had.v : null;
      }
      if (!r.v || r.v.failed) unavailable.push('agents');
      return r.v;
    };
    const [who, doc, needsRead, pullsRead, use, apprRead] = await Promise.all([
      readIds(), read('fleet', boxFleet()), read('decisions', Promise.resolve(decisions()).then(visibleCards), has(cache?.decisions?.v)),
      read('prs', prsP, has(openHeld(wss))), read('usage', usage(wss)), read('approvals', apprP),
    ]);
    // open PRs read slower than the wait: the ones from before, with the approvals held for them, both still in `loading`
    const pulls = pullsRead ?? openHeld(wss);
    const appr = apprRead ?? (pulls && !pullsRead ? await approvals(wss, pulls, true) : null);
    // asks read slower than the wait: the ones from before, still named in `loading`
    const needs = needsRead ?? (loading.includes('decisions') ? await visibleCards(cache?.decisions?.v ?? null) : null);
    // a repo whose PRs could not be listed is named, not drawn as no PRs,
    // with why when no declared account can read it
    const reasons = {};
    for (const u of openAccess(wss)) {
      unavailable.push(`prs:${u.repo}`);
      if (u.reason !== 'unavailable') reasons[`prs:${u.repo}`] = u.reason;
    }
    for (const u of openReading(wss)) loading.push(`prs:${u.repo}`);
    if (use && failing.has('quota')) unavailable.push('usage');
    if (appr && appr.unavailable) unavailable.push('approvals');
    const f = fleetOf(who ? who.id : { mains: [], lanes: [], reviewers: [] }, pulls || [], appr || new Map(), celOfFor(wss));
    const docWs = (n) => ((doc && doc.workspaces) || []).find((x) => x.name === n) || {};
    const agentsOut = [];
    // every agent on the box, not only those identity places in a workspace: the core, the leads and team
    // members as cel names them, each in its workspace (or the box, for core); the box-wide view takes them all
    const roster = who ? who.roster : [];
    const allWs = await workspaces();
    const placed = new Set([...f.orchestrators, ...f.reviewers].map((a) => a.name));
    for (const a of roster) {
      if (placed.has(a.name) || !isStanding(a)) continue;
      const w0 = a.role === 'core' ? null : allWs.find((w) => under(a.workspace || a.cwd, w.path)) || null;
      const home0 = w0 ? w0.name : 'box';
      if (!(wss.length === allWs.length || wss.some((w) => w.name === home0))) continue;
      placed.add(a.name);
      agentsOut.push({ name: a.name, ws: home0, product: leadProductOf(a, w0) || a.product || null,
        role: a.role === 'core' ? 'core' : a.role === 'lead' ? 'lead' : 'team member',
        status: a.status || 'unknown', runtime: a.runtime || null, backend: a.backend || null,
        model: null, since: null, unread: 0, ...(a.error ? { error: { message: a.error.message, since: isoSecs(a.error.since) } } : {}) });
    }
    const products = [];
    for (const ws of wss) {
      const dw = docWs(ws.name);
      const units = dw.units || [];
      const orchs = dw.orchestrators || [];
      const reposOf = (p) => {
        const u = units.find((x) => x.name === p);
        if (u && Array.isArray(u.repos) && u.repos.length) return u.repos;
        return ws.repos.some((r) => r && r.name === p) ? [p] : [];
      };
      const productOfRepo = (repo) => (ws.products.find((p) => reposOf(p.name).includes(repo)) || {}).name || null;
      for (const o of f.orchestrators.filter((x) => x.ws === ws.name)) {
        const d = orchs.find((x) => x.name === o.name) || {};
        agentsOut.push({ name: o.name, ws: ws.name, product: o.product || (o.repo ? productOfRepo(o.repo) : null),
          role: o.lane ? 'lane' : o.product ? 'product agent' : 'workspace agent', ...(o.lane ? { lane: o.lane } : {}),
          status: o.status || 'unknown', runtime: o.runtime || null, backend: o.backend || null,
          model: d.model && d.model !== '-' ? d.model : null, since: isoSecs(d.since), unread: Number(d.unread) || 0,
          ...(o.branch ? { branch: o.branch } : {}), ...(o.pr ? { pr: o.pr, repo: o.repo } : {}), ...(o.error ? { error: o.error } : {}) });
      }
      for (const r of f.reviewers.filter((x) => x.ws === ws.name)) {
        agentsOut.push({ name: r.name, ws: ws.name, product: productOfRepo(r.repo), role: r.kind === 'qa' ? 'QA' : 'reviewer',
          status: r.status || 'unknown', runtime: r.runtime || null, backend: r.backend || null, repo: r.repo, pr: r.pr,
          ...(r.focus ? { focus: r.focus } : {}), ...(r.title ? { title: r.title } : {}), ...(r.error ? { error: r.error } : {}) });
      }
      for (const p of ws.products) {
        const u = units.find((x) => x.name === p.name) || null;
        const d = orchs.find((x) => x.product === p.name || x.name === `${p.name}-orch`) || null;
        const mine = agentsOut.filter((a) => a.ws === ws.name && a.product === p.name);
        const main = mine.find((a) => a.role === 'product agent') || null;
        const repos = reposOf(p.name);
        const prs = f.prs.filter((x) => x.ws === ws.name && repos.includes(x.repo));
        products.push({ ws: ws.name, name: p.name, mode: p.mode, repos,
          // `down` only when the roster was read and it is not on it
          agent: main ? { name: main.name, status: main.status, model: main.model, since: main.since, unread: main.unread, ...(main.error ? { error: main.error } : {}) }
            : d ? { name: d.name, status: who ? 'down' : 'unknown', model: d.model && d.model !== '-' ? d.model : null, since: null, unread: Number(d.unread) || 0 } : null,
          lanes: mine.filter((a) => a.role === 'lane').map((a) => ({ name: a.name, lane: a.lane, status: a.status, ...(a.error ? { error: a.error } : {}) })),
          worktrees: u && Number.isFinite(Number(u.solo_worktrees)) ? Number(u.solo_worktrees) : null,
          agents: agentCounts(mine), prs: prCounts(prs) });
      }
    }
    // what cel says each agent runs in and bills: its host (its sandbox, or the box), its Rex window, its memory, its
    // gateway pool, and when its process began (where no earlier read said when it was started). The memory, pool and
    // start come from the resources read, which is cached: a first answer may not have them yet, and says "not reported"
    const celOf = new Map(roster.map((a) => [a.name, a]));
    const res = new Map(resources().map((r) => [r.name, r]));
    for (const a of agentsOut) {
      const c = celOf.get(a.name);
      if (!c) continue;
      a.class = c.klass;
      a.host = c.sandbox ? 'sandbox' : 'box';
      if (c.sandbox) a.sandbox = c.sandbox;
      if (c.rexWindow) a.rex_window = c.rexWindow;
      if (c.rexHost) a.rex_host = c.rexHost;
      // a Herdr pane is what the page can focus (/api/focus); a Rex agent's terminal is opened by the owner himself,
      // with the command the run page gives (openOf), in the Rex session its receipt names
      a.pane = c.backend === 'herdr' ? c.pane : null;
      if (c.backend === 'rex') {
        a.open = openOf(c);
        if (a.open) a.rex_session = REX_PANE.exec(c.pane)[1];
      }
      const r = res.get(a.name);
      a.memory_mb = r && typeof r.memory_mb === 'number' ? r.memory_mb : null;
      if (!a.model && r && typeof r.model === 'string') a.model = r.model;
      a.pool = r && typeof r.pool === 'string' ? r.pool : null;
      a.pool_applied = !!(r && r.pool_applied === true);
      if (!a.since && r && typeof r.started === 'number') a.since = isoSecs(r.started);
    }
    // the loop each agent has on, as the steward's loops step keeps it in its state file (loops.mjs)
    const loops = readLoops(join(STATE_DIR, 'loops.json'));
    for (const a of agentsOut) {
      const l = loopOn(loops, a.name, a.ws);
      if (l) a.loop = l;
    }
    const box = doc && doc.box ? { host: hostname(), total_mb: doc.box.total_mb ?? null, used_pct: doc.box.used_pct ?? null,
      agents_rss_mb: doc.box.agents_rss_mb ?? null } : { host: hostname() };
    return {
      at: new Date().toISOString(), workspaces: wss.map((w) => w.name), registry: (await workspaces()).map((w) => w.name),
      products, agents: agentsOut,
      prs: f.prs.map((p) => ({ ...p, product: (products.find((x) => x.ws === p.ws && x.repos.includes(p.repo)) || {}).name || null })),
      needsYou: needs ? needsOf(needs, wss, all) : null,
      usage: use && !failing.has('quota') ? { summary: use.summary, groups: use.groups.map((g) => ({ provider: g.provider, title: g.title,
        accounts: g.accounts.map((a) => ({ who: a.who, state: a.state, reason: a.reason, ...(a.read_failed ? { read_failed: a.read_failed } : {}), at_risk: a.at_risk, tags: a.tags,
          windows: a.windows.map(({ history, ...w }) => w) })) })), balances: use.balances, reading: use.reading } : null,
      box, loading, unavailable, reasons, approvals_as_of: appr && appr.asOf ? new Date(appr.asOf).toISOString() : null,
    };
  };
  // THE DECISIONS SCREEN: every open record whole, as `cel decide list --json`
  // gives it through the server's one reader, for the workspaces asked - the
  // routine notices too, which the screen keeps apart. A read still going or
  // failed is said, never an empty list.
  // A risk card's PR, with its head's visuals and whether the PR changes a UI (pulls.mjs). The call is the one at the head
  // the card's title names, else that PR's latest call; a card whose call is not in the record, or whose pictures cannot be read, has
  // visuals null: unknown, never none.
  const attachRisk = async (items) => {
    const risk = items.filter(isRiskCard);
    if (!risk.length) return items;
    const names = new Set(risk.map((d) => d.workspace));
    const wss = (await workspaces()).filter((w) => names.has(w.name));
    // A PR's branch and head are on the open list, so no Home is composed for them: a kept one is dropped at every change, and
    // the Inbox then waited out Home's slowest part, which it does not show (b108). The list from before stands in for a slow one.
    const [ck, listed] = await Promise.all([
      checkpointFeed(wss),
      withinSaid(slow(`home:open:${wsKey(wss)}`, 60000, () => open(wss)), has, () => openHeld(wss)),
    ]);
    const prs = listed?.v ?? openHeld(wss) ?? [];
    // what the card shows of a PR is not its last word while the list, or its own repo's part of it, is still being read
    const late = openReading(wss);
    const unread = (d, repo) => !listed || !!listed.behind || late.some((r) => r.ws === d.workspace && r.repo === repo);
    const targets = [];
    for (const d of risk) {
      const product = cardProduct(d);
      for (const p of d.prs ?? []) {
        const m = /^(.+)#([0-9]+)$/.exec(p.ref || '');
        if (!m) continue;
        const repo = m[1]; const number = Number(m[2]);
        const call = callOfCard(ckArr(ck?.calls), d, p.ref);
        const pr = prs.find((x) => x.ws === d.workspace && x.repo === repo && x.number === number);
        targets.push({ p, ui: call ? uiOf(call.evidence) : null, reading: unread(d, repo), item: { ws: d.workspace, product, repo, number, branch: realBranch(call?.branch, pr?.headRefName), head: call?.head ?? null, currentHead: pr?.headRefOid } });
      }
    }
    const visuals = await pullCards.visualsAt(targets.map((t) => t.item));
    const qas = await pullCards.qaAt(targets.map((t) => t.item));
    const found = new Map(targets.map((t, i) => [t.p, { visuals: visuals[i], qa: qas[i], ui: t.ui, reading: t.reading }]));
    return items.map((d) => (isRiskCard(d) ? { ...d, prs: (d.prs ?? []).map((p) => ({ ...p, ...(found.get(p) ?? { visuals: null, qa: null, ui: null }) })) } : d));
  };
  // an answer with a risk card whose PR is still being read is not kept (sharedOf): the pages are told when the list is in, and
  // the kept answer would then hide it from them for as long as it stands (b264)
  const riskRead = (v) => !(v?.items ?? []).some((d) => (d.prs ?? []).some((p) => p?.reading === true));
  // a failed visuals read says so on each risk card (visuals null: the strip says the pictures are unavailable, never none)
  const withRiskVisuals = (items) => attachRisk(items).catch(() => items.map((d) => (isRiskCard(d) ? { ...d, prs: (d.prs ?? []).map((p) => ({ ...p, visuals: null, qa: null, ui: null })) } : d)));

  // The reader answers its `empty` [] when no read has ever succeeded: that is
  // no answer, never "nothing waiting", so it is unavailable here.
  const decisionsFeed = async (wss, all) => {
    const r = await withinSaid(decisions(), () => goodRead('decisions'), () => null, has(cache?.decisions?.v) ? HELD_WAIT() : FAST_WAIT());
    const read = !!cache && !!cache.decisions && cache.decisions.v !== undefined;
    // a read that finished and failed answers cached.mjs's empty default: that is no answer, so it is never the empty inbox
    // it would read as. The list held from before it, if any, is shown with its time and named unavailable (afterLive).
    // With no list ever read, each ask starts the read again: once one has failed the next is a retry, and the page is told
    // it failed, not that it is still being read (as the accounts' usage is, b269)
    const failed = r ? !goodRead('decisions') : !read && !!cache?.decisions?.bad;
    // a read slower than the wait: the list from before it, with its time, still named in `loading`
    const got = r && !failed ? r.v : read ? cache.decisions.v : null;
    const list = read && Array.isArray(got) ? await visibleCards(got) : null;
    return {
      at: new Date(list && (failed || !r) ? cache.decisions.good : Date.now()).toISOString(),
      items: list && (await withRiskVisuals(list.filter((d) => d && typeof d.id === 'string' && (all || wss.some((w) => w.name === d.workspace))))),
      // the cards put off (cel decide defer), each with when it returns; read with the list
      deferred: list ? (await visibleCards(deferredDecisions())).filter((d) => d && typeof d.id === 'string' && (all || wss.some((w) => w.name === d.workspace))) : [],
      loading: r || failed ? [] : ['decisions'],
      unavailable: failed || (r && !list) ? ['decisions'] : [],
    };
  };
  // A card naming a PR of a repo withheld from its workspace is no card here: not on the Decisions screen, in Home's count,
  // the rail's risk count or the Risk checkpoint. Its structured PR refs are what is read; its words are not.
  const withheldCard = (d, all) => {
    const ws = all.find((w) => w.name === d.workspace);
    return (Array.isArray(d.prs) ? d.prs : []).some((p) => { const m = /^(.+)#[0-9]+$/.exec(p?.ref || ''); return !!m && (!ws || withheld(ws, m[1])); });
  };
  const visibleCards = async (list) => {
    if (!Array.isArray(list)) return list;
    const all = await workspaces();
    return list.filter((d) => d && !withheldCard(d, all));
  };
  // one PR of a workspace, for the talk and Land all: withheld when it is a repo the workspace only reads, or the workspace is unknown
  const withheldPr = async (name, repo) => { const ws = (await workspaces()).find((w) => w.name === name); return !ws || withheld(ws, repo); };

  // ---- the risk checkpoint (tools/dash/app's Risk checkpoint screen) --------
  // THE RECORD PAGE, its shape docs/checkpoint-feed.schema.json: each
  // workspace's .cel/checkpoint/<product>.jsonl as tools/checkpoint/gate.py
  // `page` gives it - the gate's own object, every number and every row
  // exactly as `cel checkpoint gate` prints them, each row with its call's
  // evidence. NOTHING IS PARSED OR COUNTED HERE: this names each product's
  // workspace and puts every product's rows in one list, newest first. Asked
  // once per answer for every record, and kept for a minute while no record
  // changes. Read only; nothing here writes a record. The Risk page is sent
  // none of it whole: risk.mjs cuts its answers from it.
  const GATE_PY = join(CEL_ROOT, 'tools', 'checkpoint', 'gate.py');
  const ckArr = (v) => (Array.isArray(v) ? v : []);
  const pageMemo = new Map();
  // a record grows by a few KB a call: room for many thousands of calls
  const ckRun = (args) => new Promise((resolve) => {
    execFile('python3', args, { timeout: 15000, maxBuffer: 256 * 1024 * 1024 }, (err, out) => resolve(err ? null : out));
  });
  // a page memo's key: the path, mtime and size of each file ('-' for one not there), the repos left out of the counts, and the stamp its pages are judged by
  const ckKeyOf = (files, hidden = []) => JSON.stringify([hidden, files.map((f) => { try { const s = statSync(f); return [f, s.mtimeMs, s.size]; } catch { return [f, null]; } })]);
  // file -> its page, or null when gate.py could not answer. `hidden`: the repos its workspace only reads, which gate.py leaves
  // out before it counts (--exclude-repo), so a withheld repo's calls are in no number of the page
  // One run at a time for a set of files, and once in the re-read floor: a busy record is written every second, and every
  // page with a risk card on it asks. Meanwhile the last pages are given and the newer ones are owed (`ckBehind`: whose).
  // A run that failed holds nothing: the next ask runs it again.
  const ckLast = new Map();
  const ckBehind = new Set();
  // a set nobody asks for again (its card was answered, a record file was added) is not behind for ever: it is let go a
  // little after its newer pages could be read, by when any answer composed from the older ones is out
  const ckLetGo = (id, free) => setTimeout(() => {
    const l = ckLast.get(id);
    if (l && !l.p && Date.now() >= l.began + REREAD_FLOOR()) ckBehind.delete(id);
  }, Math.max(0, free - Date.now()) + 5000).unref();
  const ckPages = async (files, now, hidden = []) => {
    const key = ckKeyOf(files, hidden);
    const id = JSON.stringify([hidden, files]);
    for (const [k, m] of pageMemo) if (now - m.at >= 60e3) pageMemo.delete(k);
    if (pageMemo.has(key)) { ckBehind.delete(id); return pageMemo.get(key).out; }
    const l = ckLast.get(id);
    if (l) {
      const free = l.began + REREAD_FLOOR();
      if (l.p && l.key === key) return l.p;
      if (l.p || (l.out && Date.now() < free)) {
        ckBehind.add(id);
        const owe = () => { if (l.out) owed(`gate:${id}`, free); ckLetGo(id, free); };
        if (!l.p) { owe(); return l.out; }
        l.p.then(owe);
        return l.had ?? l.p;
      }
    }
    const run1 = { began: Date.now(), key, had: l?.out ?? null, out: null, p: null };
    ckLast.set(id, run1);
    ckBehind.delete(id);
    run1.p = ckRead(files, now, hidden, key).then((out) => { run1.out = out; run1.p = null; return out; });
    return run1.p;
  };
  const ckRead = async (files, now, hidden, key) => {
    const raw = await ckRun([GATE_PY, 'page', '--now', new Date(now).toISOString(), ...hidden.flatMap((r) => ['--exclude-repo', r]), ...files]);
    let list = null;
    try { list = raw === null ? null : JSON.parse(raw); } catch { list = null; }
    if (!Array.isArray(list)) return null;
    const out = new Map(list.filter(isObj).map((p) => [p.file, p]));
    pageMemo.set(key, { at: now, out });
    return out;
  };
  // one workspace's record files: each product's <product>.jsonl and each record in its folder, or null when the folder
  // cannot be read (its products are then unknown). The list checkpointFeed reads and checkpointFresh judges.
  const ckFoundOf = (ws) => {
    const dir = join(ws.path, '.cel', 'checkpoint');
    let files = [];
    try { files = readdirSync(dir).filter((f) => f.endsWith('.jsonl') && !f.startsWith('.')); } catch (err) {
      if (err && err.code !== 'ENOENT') return null;
    }
    const names = [...new Set([...ws.products.map((p) => p.name), ...files.map((f) => f.slice(0, -'.jsonl'.length))])];
    return names.map((name) => ({ ws, name, path: join(dir, `${name}.jsonl`) }));
  };
  // The pages are current when the page memo holds them under these files' stamp and the workspace's withheld repos as they are
  // now (ckPages stores each under the stamp it began at). A folder that cannot be read, or an unknown read-only list, is not current.
  const checkpointFresh = (wss) => wss.every((ws) => {
    const found = ckFoundOf(ws);
    if (!found || !Array.isArray(ws.readOnly)) return false;
    const files = found.map((f) => f.path);
    return !files.length || pageMemo.has(ckKeyOf(files, ws.readOnly));
  });
  // A record that cannot be read keeps its product in the list, marked
  // unavailable, so the screen can say which product it couldn't read - and
  // so does one gate.py could not count. Never drawn as no calls.
  const checkpointFeed = async (wss) => {
    const now = Date.now();
    const found = []; const products = []; const calls = []; const unavailable = [];
    const unreadable = (ws, product, what) => {
      unavailable.push(what);
      products.push({ ws: ws.name, product, unavailable: true });
    };
    for (const ws of wss) {
      const mine = ckFoundOf(ws);
      if (!mine || !Array.isArray(ws.readOnly)) {
        for (const p of ws.products) unreadable(ws, p.name, `checkpoint:${ws.name}`);
        if (!ws.products.length) unavailable.push(`checkpoint:${ws.name}`);
        continue;
      }
      found.push(...mine);
    }
    // one gate run per workspace, so each one's withheld repos are left out of its own counts
    const pages = new Map();
    for (const ws of wss) {
      const mine = found.filter((f) => f.ws === ws);
      const got = mine.length ? await ckPages(mine.map((f) => f.path), now, ws.readOnly) : null;
      if (got) for (const [file, p] of got) pages.set(file, p);
    }
    for (const f of found) {
      const p = pages.get(f.path);
      if (!isObj(p) || p.unreadable) { unreadable(f.ws, f.name, `checkpoint:${f.ws.name}/${f.name}`); continue; }
      const { file: _file, rows, ...page } = p;
      products.push({ ws: f.ws.name, ...page, product: f.name });
      for (const r of ckArr(rows)) calls.push({ ws: f.ws.name, product: f.name, ...r });
    }
    // each product's rows are newest first already; one list across them
    calls.sort((a, b) => (Date.parse(b.at) || 0) - (Date.parse(a.at) || 0));
    return { at: new Date(now).toISOString(), workspaces: wss.map((w) => w.name), products, calls, loading: [], unavailable: [...new Set(unavailable)] };
  };

  // ---- every product's backlog (tools/dash/app's Backlog screen) -----------
  // `cel backlog list --all --json` per workspace (lib/backlog.sh), whichever
  // backend keeps it, and each linked PR's verdicts as `cel pr review` records
  // them in the workspace's .cel/solo-reviews.json: the plain review under
  // `<repo>#<n>`, each extra slot under `<repo>#<n>/<slot>`. Read only: a
  // backlog changes through its product's lead. A workspace whose backlog has
  // not answered yet is `loading`, one that failed `unavailable` - never drawn
  // as a product with no items. A refresh that fails after a good read keeps
  // the old items, `stale` with the time of that read, for at most
  // CEL_DASH_BACKLOG_STALE_MS (default 5 min); past it the backlog is
  // unavailable once a live read has failed (a saved copy past it is loading until then). A copy saved before a restart
  // and within it is shown as read; it is `stale` only once the refresh behind it has failed.
  const BL_TTL = () => liveTtl(Number(process.env.CEL_DASH_BACKLOG_TTL_MS) || 15000);
  const BL_STALE = () => Number(process.env.CEL_DASH_BACKLOG_STALE_MS) || 300000;
  // a backlog file is changed by a person, not every second as a run's record is: a change is read this soon after the last read
  // (b237: the page shows a mended file within 5 s), and never later than the shared re-read floor allows
  const BL_FLOOR = () => Math.min(REREAD_FLOOR(), 1000);
  // For local files even an empty list has a reliable stamp: the first
  // file appearing changes it. Trackers still need their periodic read.
  const fileTtl = (override) => Number(process.env[override]) || Number(process.env.CEL_DASH_KEYED_TTL_MS) || Infinity;
  const fileBacked = (ws) => ws.products.every((p) => p.backend === 'file');
  const blTtl = (ws) => fileBacked(ws) ? fileTtl('CEL_DASH_BACKLOG_TTL_MS') : BL_TTL();
  // every status an item of the working list can have (lib/backlog.sh BACKLOG_STATUSES; tests/dash-v2.test.sh holds them equal)
  const BL_STATUSES = ['proposed', 'ready', 'building', 'built', 'accepted', 'rejected', 'landed', 'dropped'];
  const blReads = {};
  // One `cel backlog list --all` read: its items (null when cel gave no answer) and the products it names on stderr as unreadable
  // (`cel backlog list: <p>'s <backlog|archive> (<file>) cannot be read`, b237). A partial answer is status 1 with the items of the
  // others on stdout, so the status is not the test: jsonOf keeps the answer, and the named products are what is not known.
  const UNREAD_LINE = /^cel backlog list: (.+?)'s (backlog|archive) \(.+\) cannot be read$/gm;
  const blList = async (ws, args) => {
    const r = await celIn(ws, args, 20000);
    return { items: jsonOf(r), unreadable: [...String(r.err || '').matchAll(UNREAD_LINE)].map((m) => ({ product: m[1], part: m[2] })) };
  };
  // the workspace's read: { v: last good list or null, good: its time, failed: whether the last refresh failed, probe: the product files' stamp the last read began at, goodProbe: the same for the last GOOD read (the answer's own stamp) }
  const backlogRead = (ws, changed = false) => {
    const c = blReads[ws.name] || (blReads[ws.name] = { v: null, good: 0, failed: false, hold: 0, tried: 0, probe: null, goodProbe: null, p: null, saved: false, loaded: false });
    if (!c.v && !c.loaded) {
      c.loaded = true;
      const s = saved.read('backlog', ws.name);
      if (s && Array.isArray(s.v.open) && Array.isArray(s.v.done)) {
        c.v = { ...s.v, archived: Array.isArray(s.v.archived) ? s.v.archived : [], archiveFailed: s.v.archiveFailed === true, unreadable: Array.isArray(s.v.unreadable) ? s.v.unreadable : [] };
        c.good = Date.parse(s.at); c.saved = true;
      }
    }
    // the read in flight is c.p until it ends, unless a later read has taken its place
    const track = (p) => {
      c.p = p;
      const done = () => { if (c.p === p) c.p = null; };
      p.then(done, done);
      return p;
    };
    // ONE LIST FOR A CHANGE (b131): the open and the done items come from one read of the working files, and an edit that
    // left the archive's files alone does not read the archive. Three lists for each edit kept the edit off the page for
    // seconds on a busy box. A read no moved file asked for (the ttl's, a retry) reads the archive too.
    const read = () => {
      c.queued = false;
      c.tried = Date.now();
      const files = productFilesOf(ws);
      const probe = stampOf(files);  // before the read: what it saw, or a change made as it ran, shows as a difference
      c.probe = probe;
      const archProbe = stampOf(files.filter((f) => !f.endsWith('/backlog.yaml')));
      const edited = c.goodProbe !== null && c.goodProbe !== probe;
      // (nor is it kept while a product was named unreadable: its archived items were left out of the last answer)
      const archKept = edited && fileBacked(ws) && !!c.v && c.v.archiveFailed !== true && !c.v.unreadable?.length && c.archProbe === archProbe;
      // the archive: the done items that moved out of the working list, read for the Archived filter
      const archiveList = () => blList(ws, ['backlog', 'list', '--all', '--archived', '--json', '--workspace', ws.name]);
      // cel's archive list leaves out an item still in the working file, and an archive move writes the archive first: one
      // read between the two writes lacks the item with the archive's stamp already the new one. So an item gone from the
      // working list has the archive read, whatever its stamp says.
      const gone = (all) => {
        if (!Array.isArray(all)) return false;
        const id = (it) => `${it?.product}/${it?.id}`;
        const now = new Set(all.map(id));
        return [...c.v.open, ...c.v.done].some((it) => !now.has(id(it)));
      };
      const list = blList(ws, ['backlog', 'list', '--all', '--status', BL_STATUSES.join(','), '--json', '--workspace', ws.name]);
      // after the working list, never beside it: an archive move writes the archive, then the working file, so an item that
      // list no longer has is in the archive by then. Side by side, each could miss it (the stamp would say all was read).
      const archive = list.then((w) => (!archKept || gone(w.items) ? archiveList() : undefined));
      return Promise.all([list, archive]).then(([working, archived]) => {
        let v = null;
        // what each read names as unreadable (an archive is kept unread only when nothing was)
        const named = [...working.unreadable, ...(archived?.unreadable || [])];
        const unreadable = named.filter((u, i) => named.findIndex((x) => x.product === u.product && x.part === u.part) === i);
        const shutOpen = new Set(unreadable.filter((u) => u.part === 'backlog').map((u) => u.product));
        const shutAll = new Set(unreadable.map((u) => u.product));
        // a product whose working file cannot be read has its open and done items unknown; its archive is unknown too
        const isDone = (it) => isObj(it) && DONE_STATUS.has(it.status);
        if (Array.isArray(working.items)) {
          // an archive that cannot be read keeps the last one read, and the feed names it
          const arch = archived === undefined ? (c.v ? c.v.archived || [] : []) : Array.isArray(archived.items) ? archived.items : (c.v ? c.v.archived || [] : []);
          const all = working.items;
          v = { open: all.filter((it) => !isDone(it) && !shutOpen.has(it?.product)), done: all.filter((it) => isDone(it) && !shutOpen.has(it?.product)),
            archived: arch.filter((it) => !shutAll.has(it?.product)), archiveFailed: archived !== undefined && !Array.isArray(archived.items), unreadable };
        }
        if (v) { c.v = v; c.good = Date.now(); c.goodProbe = probe; c.archProbe = v.archiveFailed ? null : archProbe; c.failed = false; c.hold = 0; c.saved = false; saved.write('backlog', ws.name, v, c.good); }
        else { c.failed = true; c.hold = Date.now() + Math.min(blTtl(ws), 60000); }
        return c;
      });
    };
    const refresh = () => c.p || track(read());
    // After a write or a moved stamp, never join a read begun before the
    // change. Polls arriving before the queued read starts can all share it:
    // read() takes the stamp only when it actually starts.
    const afterChange = () => {
      if (!c.p) return track(read());
      if (c.queued) return c.p;
      c.queued = true;
      return track(c.p.then(read, read));
    };
    if (changed) return afterChange();
    // The stamp covers the inputs of list, not review badges added by backlogFeed.
    const files = productFilesOf(ws);
    if (c.tried > 0 && stampOf(files) !== c.probe) {
      if (c.p || Date.now() - c.tried >= BL_FLOOR()) return afterChange().then(() => c, () => c);
      if (!c.failed) owed(`backlog:${ws.name}`, c.tried + BL_FLOOR());
    }
    // the read of a change is already running: it is joined, as slow() joins its own, so the list from before the change is
    // never given as the whole answer (b108). A copy saved before a restart (no goodProbe) still shows while it is read.
    if (c.p && c.v && c.goodProbe !== null && c.goodProbe !== c.probe) return c.p.then(() => c, () => c);
    // a failed read is held off for min(ttl, 60 s), as slow() holds a failed read off, then read again: a change
    // whose read failed shows at the first ask past the hold, not after the keyed TTL
    if (c.failed && Date.now() < c.hold) return Promise.resolve(c);
    // a part cel could not read is asked for again without a file having moved: the fault may have been a passing one
    const retry = c.v?.archiveFailed || c.v?.unreadable?.length ? Math.min(blTtl(ws), DEGRADED_RETRY()) : blTtl(ws);
    const due = !c.tried || c.failed || Date.now() - c.tried >= retry;
    // nothing good to show yet: wait for the read; else show it and refresh behind
    if (!c.v && (due || c.p)) return refresh();
    if (due) refresh().catch(() => {});
    return Promise.resolve(c);
  };
  // A workspace's backlog is current when its last good read began at its product files' stamp now. A failed attempt moves
  // c.probe but never c.goodProbe: a failed read of files that have moved is not current, while one of files that have not
  // still says what those files say (its last good read), so it is kept as the other feeds' failed reads are.
  const backlogFresh = (wss) => wss.every((ws) => { const c = blReads[ws.name]; return !!c && c.goodProbe !== null && c.goodProbe === stampOf(productFilesOf(ws)); });
  const soloReviews = (ws) => {
    try { const v = JSON.parse(readFileSync(join(ws.path, '.cel', 'solo-reviews.json'), 'utf8')); return isObj(v) ? v : null; } catch (err) {
      return err && err.code === 'ENOENT' ? {} : null;
    }
  };
  const blReview = (v) => {
    if (!isObj(v) || !isStr(v.verdict)) return null;
    return { verdict: v.verdict, by: isStr(v.by) ? v.by : null, head: isStr(v.head) ? v.head : null, at: iso(v.at), note: isStr(v.note) ? v.note : null };
  };
  // the forge of each PR cel gave no url (`cel backlog link` keeps url null): the repo's access, asked within the
  // feed's wait - a repo not answered by then has no link on this read
  const prLinks = async (ws, items) => {
    const names = new Set();
    for (const it of items) if (isObj(it)) for (const p of ckArr(it.prs)) if (isObj(p) && isStr(p.repo) && !isStr(p.url)) names.add(p.repo);
    const out = new Map();
    await Promise.all([...names].map(async (name) => {
      const r = ws.repos.find((x) => x && x.name === name);
      const got = r ? await within(accessOf(ws, r), FAST_WAIT()) : null;
      if (got && got.v) out.set(name, got.v);
    }));
    return out;
  };
  const blPr = (p, reviews, links) => {
    const key = `${p.repo}#${p.number}`;
    const slots = Object.keys(reviews || {}).filter((k) => k.startsWith(`${key}/`)).sort()
      .map((k) => ({ slot: k.slice(key.length + 1), ...blReview(reviews[k]) })).filter((s) => s.verdict);
    const url = isStr(p.url) ? p.url : forge.prWebUrl(links.get(p.repo), p.number);
    return { repo: p.repo, number: p.number, url, review: blReview(reviews && reviews[key]), slots };
  };
  const blItem = (ws, it, reviews, links) => ({
    ws: ws.name, product: it.product, id: it.id, title: isStr(it.title) ? it.title : it.id, why: isStr(it.why) ? it.why : null,
    acceptance: ckArr(it.acceptance).filter(isObj).map((a) => ({ id: isStr(a.id) ? a.id : null, text: isStr(a.text) ? a.text : '', evidence: isStr(a.evidence) ? a.evidence : null })),
    rank: Number.isFinite(it.rank) ? it.rank : null, status: isStr(it.status) ? it.status : 'proposed',
    ready: isObj(it.ready) ? { by: it.ready.by || null, at: iso(it.ready.at) } : null,
    assignee: isStr(it.assignee) ? it.assignee : null, builder: isStr(it.builder) ? it.builder : null,
    prs: ckArr(it.prs).filter((p) => isObj(p) && isStr(p.repo) && Number.isInteger(p.number) && !withheld(ws, p.repo)).map((p) => blPr(p, reviews, links)),
    verdict: isObj(it.verdict) ? { result: it.verdict.result, by: it.verdict.by || null, at: iso(it.verdict.at),
      heads: isObj(it.verdict.heads) ? verdictHeads(it.verdict.heads, ws) : {}, note: isStr(it.verdict.note) ? it.verdict.note : null,
      evidence: ckArr(it.verdict.evidence).filter((e) => isObj(e) && isStr(e.path) && !evidenceWithheld(e.path, ws)).map((e) => ({ path: e.path, sha256: isStr(e.sha256) ? e.sha256 : null })) } : null,
    created_at: iso(it.created_at), updated_at: iso(it.updated_at), url: isStr(it.url) ? it.url : null,
  });
  // the unfinished items of one read, each once: the working list and its archive as the Backlog lists them (the rail's count)
  const openCount = (read) => {
    const seen = new Set();
    let n = 0;
    for (const it of [...read.open, ...read.done, ...(read.archived || [])]) {
      if (!isObj(it) || !isStr(it.id) || !isStr(it.product)) continue;
      const k = `${it.product}/${it.id}`;
      if (seen.has(k)) continue;
      seen.add(k);
      if (!DONE_STATUS.has(it.status)) n += 1;
    }
    return n;
  };
  // `wait`: how long to wait for a new read, for a caller that does not say what is still being read (the PR cards)
  const backlogFeed = async (wss, wait = undefined) => {
    const now = Date.now();
    const per = await Promise.all(wss.map(async (ws) => {
      const r = await withinSaid(backlogRead(ws), (c) => !!c?.v && !c.failed, () => (blReads[ws.name]?.v ? blReads[ws.name] : null), wait);
      const c = r && r.v;
      const state = !c ? 'loading' : !c.v ? (c.failed ? 'unavailable' : 'loading')
        : c.saved ? (now - c.good > BL_STALE() ? (c.failed ? 'unavailable' : 'loading') : c.failed ? 'stale' : 'read') : !c.failed ? 'read' : now - c.good > BL_STALE() ? 'unavailable' : 'stale';
      const valid = (it) => isObj(it) && isStr(it.id) && isStr(it.product);
      const read = state === 'read' || state === 'stale' ? c.v : { open: [], done: [], archived: [] };
      // each item once: one in the working list is never shown again from the archive
      const seen = new Set();
      const once = (it) => { const k = `${it.product}/${it.id}`; if (seen.has(k)) return false; seen.add(k); return true; };
      const working = [...read.open, ...read.done].filter(valid).filter(once);
      const archive = (read.archived || []).filter(valid).filter(once).map((it) => ({ ...it, archived: true }));
      const list = [...working, ...archive];
      const done = {};
      const archived = {};
      for (const it of read.done.filter(valid)) done[it.product] = (done[it.product] || 0) + 1;
      for (const it of archive) archived[it.product] = (archived[it.product] || 0) + 1;
      const reviews = list.length ? soloReviews(ws) : {};
      // a product named unreadable has no items here, but it is still a product of the workspace (b237: its state is unavailable)
      const named = (state === 'read' || state === 'stale') && c?.v ? (c.v.unreadable || []).map((u) => u.product) : [];
      const names = [...new Set([...ws.products.map((p) => p.name), ...list.map((it) => it.product), ...named])];
      const order = (it) => names.indexOf(it.product);
      list.sort((a, b) => order(a) - order(b) || (Number.isFinite(a.rank) ? a.rank : Infinity) - (Number.isFinite(b.rank) ? b.rank : Infinity));
      const links = await prLinks(ws, list);
      return { ws, state, behind: r?.behind === true, as_of: state === 'stale' ? new Date(c.good).toISOString() : null, reviews: reviews !== null, names, done, archived,
        known: c && c.v ? { open: openCount(c.v), at: new Date(c.good).toISOString() } : null,
        archiveFailed: read.archiveFailed === true,
        // the products whose working file or archive cannot be read (b237): their items are not in this answer
        unreadable: (state === 'read' || state === 'stale') && c?.v ? (c.v.unreadable || []).map((u) => ({ ws: ws.name, product: u.product, part: u.part })) : [],
        items: list.map((it) => ({ ...blItem(ws, it, reviews, links), ...(it.archived === true ? { archived: true } : {}) })) };
    }));
    // the rail's count: the last good read's unfinished items, kept however old that read is - the Backlog screen above
    // still answers unavailable past CEL_DASH_BACKLOG_STALE_MS, which is its own rule. Null only when a workspace was never read.
    const known = per.map((p) => p.known);
    const counted = known.every(Boolean)
      ? { open: known.reduce((n, k) => n + k.open, 0), at: known.map((k) => k.at).sort()[0] ?? null }
      : { open: null, at: null };
    return {
      at: new Date(now).toISOString(),
      workspaces: wss.map((w) => w.name),
      products: per.flatMap((p) => p.names.map((name) => ({ ws: p.ws.name, name,
        state: p.unreadable.some((u) => u.part === 'backlog' && u.product === name) ? 'unavailable' : p.state,
        as_of: p.as_of, done: p.done[name] || 0, archived: p.archived[name] || 0 }))),
      items: per.flatMap((p) => p.items),
      unreadable: per.flatMap((p) => p.unreadable),
      loading: per.filter((p) => p.state === 'loading' || p.behind).map((p) => `backlog:${p.ws.name}`),
      // an archive that could not be read is named; the last one read stays shown (backlogRead)
      unavailable: [...per.filter((p) => p.state === 'unavailable').map((p) => `backlog:${p.ws.name}`),
        ...per.filter((p) => !p.reviews).map((p) => `reviews:${p.ws.name}`),
        ...per.filter((p) => p.archiveFailed).map((p) => `archive:${p.ws.name}`)],
      counted,
    };
  };
  // THE OWNER'S WRITES TO A BACKLOG (the Backlog screen): rank, sign off and drop, each ONE `cel backlog` verb as the
  // dashboard's own process - a process with no agent role, which cel backlog takes for a person: with no people: the
  // owner, else the person this login's me: names, who must hold product-lead for the product or owner. cel judges that
  // and refuses in its own words (403), as it judges the item's state and a changed rev (409); nothing here decides who may.
  // [status, text]. The page never sends a command line: only the verb's name, the item and its one value.
  const BL_ID = /^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$/;
  const BL_REFUSED = /only .* does this|no agent role|carries [A-Z_]+=|holds neither|not the owner|is refused every write/;
  const backlogAct = async (body) => {
    const b = isObj(body) ? body : {};
    const ws = (await workspaces()).find((w) => w.name === b.ws);
    if (!ws) return [400, 'unknown workspace'];
    if (!WORD.test(String(b.product || ''))) return [400, 'a backlog item belongs to a product'];
    if (!BL_ID.test(String(b.id || ''))) return [400, 'bad item id'];
    let args;
    if (b.action === 'rank') {
      if (!Number.isInteger(b.rank) || b.rank < 1 || b.rank > 9999) return [400, 'a rank is a whole number from 1'];
      args = ['rank', b.id, String(b.rank)];
    } else if (b.action === 'ready') args = ['ready', b.id];
    else if (b.action === 'drop') {
      const why = typeof b.why === 'string' ? b.why.trim() : '';
      if (!why || why.length > 2000 || why.includes('\n')) return [400, 'a drop needs one line saying why, at most 2000 characters'];
      args = ['drop', b.id, '--why', why];
    } else return [400, 'action must be rank, ready or drop'];
    const r = await celIn(ws, ['backlog', ...args, '--product', b.product, '--workspace', ws.name]);
    if (r.code === null) { const [words, kind] = noAnswer(r, 'cel backlog did not answer - the change may or may not have been recorded; look again'); return [502, words, kind]; }
    if (r.code !== 0) {
      const said = (errorLine(`${r.out}\n${r.err}`) || 'cel backlog refused it').replace(/^cel backlog [a-z-]+: /, '');
      return [BL_REFUSED.test(said) ? 403 : 409, said];
    }
    // read again now, after the change: the read starts once any read already in flight has ended (backlogRead)
    try { await backlogRead(ws, true); } catch { /* the next poll reads it */ }
    feedDrop();
    logAct(ws.name, `dashboard: ${b.product} ${b.id} ${b.action}`);
    return [200, 'ok'];
  };
  // THE BACKLOG SEARCH, over the backlog the page holds, every item of it (open, finished and archived), as rows (backlog.mjs):
  // the same read the Backlog screen draws, so no cel process runs per search. The page's own matches are its own; this is the
  // part of the rule it cannot see (why, criteria, notes), and the archive it has not read.
  const backlogSearch = async (wss, words) => {
    const got = await answer('backlog', null, new URL('http://localhost/'), wss);
    const b = got && got.v;
    const at = new Date().toISOString();
    if (!b) return { at, words, items: [], unavailable: wss.map((w) => `backlog:${w.name}`), loading: [] };
    return {
      at,
      words,
      items: searchRows(b, words),
      // a product whose backlog or archive cannot be read is not searched: its workspace's part is named, as a workspace's own is
      unavailable: [...new Set([...(b.unavailable || []).filter((u) => /^(backlog|archive):/.test(u)),
        ...(b.unreadable || []).map((u) => `${u.part}:${u.ws}`)])],
      loading: (b.loading || []).filter((u) => u.startsWith('backlog:')),
    };
  };

  // ---- pipeline runs (tools/dash/app's Runs screen) --------------------------
  // Each workspace's runs as `cel pipeline run list --latest --json` gives
  // them, and which products have a pipeline file (`cel pipeline validate
  // --json`); one run as `cel pipeline run show --json` gives it. NOTHING
  // HERE READS A RUN'S FOLDER: the record is the CLI's to read. A read that
  // fails is named, never drawn as no runs. Read only, but for the one
  // write, run.mail in `act`.
  const RUNS_LATEST = 20;
  const RUN_LOG_KEEP = 40;
  const RUNS_TTL = () => liveTtl(Number(process.env.CEL_DASH_RUNS_TTL_MS) || 5000);
  const RUN_ID = /^\d{6}-\d{6}-[0-9a-f]{4}$/;
  const WORD = /^[a-z0-9][a-z0-9_-]{0,63}$/;
  // `cel` in a workspace's folder (the pipeline commands read the workspace
  // they stand in): { code, out, err }; code null when it never ended
  const celIn = (ws, args, timeout = 20000) => new Promise((done) => {
    execFile(CEL(), args, { cwd: ws.path, timeout, maxBuffer: 16 * 1024 * 1024 }, (err, out, stderr) =>
      done({ code: codeOf(err), out: String(out || ''), err: String(stderr || ''), notRun: notRun(err) }));
  });
  const jsonOf = (r) => { if (r.code !== 0 && r.code !== 1) return null; try { return JSON.parse(r.out); } catch { return null; } };
  // A cel call that gave no usable answer: its words (cel's own, when it ran and refused in words) or the sentence given,
  // and its outcome (outcome.mjs). A refusal the page can show; an unknown one says what may have happened.
  const noAnswer = (r, sentence) => {
    const kind = outcomeOfCall(r);
    if (kind === 'unknown') return [sentence, kind];
    return [errorLine(`${r.out}\n${r.err}`) || (r.notRun ? 'cel could not be run - nothing changed' : sentence), kind];
  };
  // a readable pipeline's recurring jobs as `cel pipeline validate --json` gives them (also for a file the box refuses, which
  // cel still runs by its own rules); null when no pipeline is read, so the screen says the jobs are not known, never none
  const jobsOf = (p) => !isObj(p) ? null : (Array.isArray(p.recurring) ? p.recurring : []).filter((j) => isObj(j) && isStr(j.id))
    .map((j) => ({ id: j.id, about: isStr(j.about) ? j.about : null, trigger: isStr(j.trigger) ? j.trigger : '', runs_on: j.runs_on,
      profile: isStr(j.profile) ? j.profile : null, budget_usd: Number.isFinite(j.budget_usd) ? j.budget_usd : null }));
  // the workspace's pipeline files as `cel pipeline validate --json` judges
  // them: each product's file, valid or not and how many problems
  const filesOf = async (ws) => {
    const files = jsonOf(await celIn(ws, ['pipeline', 'validate', '--json']));
    if (!Array.isArray(files)) return null;
    const dir = join(ws.path, '.cel', 'pipelines') + '/';
    return files.filter((f) => isObj(f) && isStr(f.file) && f.file.startsWith(dir) && f.file.endsWith('.yaml'))
      .map((f) => ({ product: f.file.slice(dir.length, -'.yaml'.length), valid: f.valid === true, problems: ckArr(f.problems).length, jobs: jobsOf(f.pipeline) }));
  };
  // why cel refused a workspace's last runs read, as one sentence (kept per workspace until its read works); '' when cel gave none
  const runWhy = new Map();
  const refusalOf = (r) => {
    if (Array.isArray(jsonOf(r))) return '';
    const lines = String(r.err || '').split('\n').map((l) => l.trim()).filter(Boolean);
    const skew = lines.map((l) => /runtime is (\S+), checkout is (\S+)/.exec(l)).find(Boolean);
    if (skew) return `cel needs updating: runtime is ${skew[1]}, checkout is ${skew[2]}. Run cel update.`;
    return errorLine(crashed(r.err) ? r.err : lines[0]).replace(/^cel: /, '').slice(0, 200);
  };
  // Each CLI read follows its own files. A run event is not a pipeline
  // edit, and changing a pipeline must not require another run event.
  const filesRead = (ws) => slow(`pfiles:${ws.name}`, fileTtl('CEL_DASH_RUNS_TTL_MS'), () => filesOf(ws), () => stampOf(pipelineFilesOf([ws])));
  const runList = async (ws) => {
    const list = await celIn(ws, ['pipeline', 'run', 'list', '--latest', String(RUNS_LATEST), '--json']);
    const parsed = jsonOf(list);
    if (!Array.isArray(parsed)) { runWhy.set(ws.name, refusalOf(list)); return null; }
    runWhy.delete(ws.name);
    return parsed.filter((r) => isObj(r) && isStr(r.product) && isStr(r.id));
  };
  // settle() counts wall time for running steps even between events. Keep
  // the five-minute net there, without a second TTL on the composed feed.
  const runningRound = (ws) => flights[`runs:${ws.name}`]?.v?.some((r) => Array.isArray(r.steps) && r.steps.includes('running'));
  const runsOf = async (ws) => {
    const ttl = fileTtl('CEL_DASH_RUNS_TTL_MS');
    const [runs, files] = await Promise.all([
      slow(`runs:${ws.name}`, runningRound(ws) ? Math.min(ttl, 300000) : ttl, () => runList(ws), () => stampOf(runEventFiles([ws]))),
      filesRead(ws),
    ]);
    return runs && files ? { runs, files } : null;
  };
  // what the reads before these brought, while a change has them made again; `readDrop` keeps it over the owner's own write,
  // after which the read starts anew and never joins one begun before the write
  const dropped = {};
  const readDrop = (key) => { const v = flights[key]?.v; if (v !== undefined) dropped[key] = v; delete flights[key]; };
  const readHeld = (key) => flights[key]?.v ?? dropped[key];
  const filesHeld = (ws) => readHeld(`pfiles:${ws.name}`);
  const runsHeld = (ws) => { const runs = readHeld(`runs:${ws.name}`); const files = filesHeld(ws); return runs && files ? { runs, files } : null; };
  // each product of the workspace (and each with a file or a run), with its
  // pipeline: valid, invalid, none - or null while the files are not read
  const productsOf = (ws, state, files, more = []) =>
    [...new Set([...ws.products.map((x) => x.name), ...files.map((f) => f.product), ...more])].map((name) => {
      const f = files.find((x) => x.product === name);
      // jobs_read: false when the product's file exists but no pipeline could be read from it, so its jobs are not known
      return { ws: ws.name, name, state, pipeline: state !== 'read' ? null : !f ? 'none' : f.valid ? 'valid' : 'invalid', problems: f ? f.problems : 0, jobs_read: !f || f.jobs !== null };
    });
  const LIVE = (r) => r.status !== 'done';
  const runsFeed = async (wss) => {
    const per = await Promise.all(wss.map(async (ws) => {
      const r = await withinSaid(runsOf(ws), (v) => !!v && !flights[`runs:${ws.name}`]?.hold && !flights[`pfiles:${ws.name}`]?.hold, () => runsHeld(ws));
      return { ws, state: !r ? 'loading' : r.v ? 'read' : 'unavailable', v: r && r.v, behind: r?.behind === true };
    }));
    const products = []; const runs = []; const recurring = [];
    for (const p of per) {
      products.push(...productsOf(p.ws, p.state, p.v ? p.v.files : [], p.v ? p.v.runs.map((r) => r.product) : []));
      for (const f of p.v ? p.v.files : []) recurring.push(...(f.jobs ?? []).map((j) => ({ ws: p.ws.name, product: f.product, ...j })));
      for (const r of p.v ? p.v.runs : []) {
        runs.push({ ws: p.ws.name, product: r.product, id: r.id, status: isStr(r.status) ? r.status : 'unreadable', at: isStr(r.at) ? r.at : null,
          cost_usd: Number.isFinite(r.cost_usd) ? r.cost_usd : null, created_at: iso(r.created_at), updated_at: iso(r.updated_at),
          input: isObj(r.input) ? r.input : {}, said: isStr(r.said) ? r.said : isStr(r.error) ? r.error : '', card: isStr(r.card) ? r.card : null,
          steps: Array.isArray(r.steps) ? r.steps.filter(isStr) : [], start: isStr(r.start) ? r.start : '',
          active_secs: Number.isFinite(r.active_secs) ? r.active_secs : null, budget_usd: Number.isFinite(r.budget_usd) ? r.budget_usd : null });
      }
    }
    // live runs first, then finished ones, each newest first
    runs.sort((a, b) => Number(LIVE(b)) - Number(LIVE(a)) || (Date.parse(b.updated_at) || 0) - (Date.parse(a.updated_at) || 0));
    // one refusal named once, when every unavailable workspace was refused for the same reason; else each is named
    const why = per.filter((p) => p.state === 'unavailable').map((p) => runWhy.get(p.ws.name) || '');
    return {
      at: new Date().toISOString(), workspaces: wss.map((w) => w.name), latest: RUNS_LATEST, products, runs,
      loading: per.filter((p) => p.state === 'loading' || p.behind).map((p) => `runs:${p.ws.name}`),
      unavailable: per.filter((p) => p.state === 'unavailable').map((p) => `runs:${p.ws.name}`),
      refusal: why.length && why[0] && why.every((w) => w === why[0]) ? why[0] : null,
      recurring,
    };
  };
  // One run: `cel pipeline run show --json`, kept RUNS_TTL/2; a run nobody
  // asked for in ten minutes is forgotten, and at most 200 are kept.
  const runReads = new Map();
  const runIn = async (url) => {
    const wsName = url.searchParams.get('ws') || '';
    const product = url.searchParams.get('product') || '';
    const id = url.searchParams.get('id') || '';
    if (!WORD.test(product) || !RUN_ID.test(id)) return { code: 400, error: 'a run is named by its product and id' };
    const ws = (await workspaces()).find((w) => w.name === wsName);
    if (!ws) return { code: 400, error: 'unknown workspace' };
    return { ws, product, id };
  };
  const showRun = async (ws, product, id, fresh = false) => {
    const key = `${ws.name}/${product}/${id}`;
    const now = Date.now();
    for (const [k, e] of runReads) if (now - e.asked > 600000) runReads.delete(k);
    let e = runReads.get(key);
    if (fresh || !e || now - e.at >= RUNS_TTL() / 2) {
      const r = await celIn(ws, ['pipeline', 'run', 'show', product, id, '--json']);
      const v = jsonOf(r);
      const got = isObj(v) && r.code === 0 ? { run: v } : r.code === 1 ? { gone: (errorLine(r.err) || 'no such run').replace(/^cel pipeline run show: /, '') } : { failed: true };
      if (got.failed) return got;
      e = { ...got, at: now, asked: now };
      runReads.delete(key);
      runReads.set(key, e);
      while (runReads.size > 200) runReads.delete(runReads.keys().next().value);
    }
    e.asked = now;
    return e;
  };
  const runFeed = async (url) => {
    const q = await runIn(url);
    if (q.error) return q;
    const e = await showRun(q.ws, q.product, q.id);
    if (e.failed) return { code: 502, error: 'cel pipeline run show did not answer' };
    if (e.gone) return { code: 404, error: e.gone };
    const log = ckArr(e.run.log);
    return { code: 200, v: { ...e.run, ws: q.ws.name, log: log.slice(-RUN_LOG_KEEP), earlier: Math.max(0, log.length - RUN_LOG_KEEP), read_at: new Date(e.at).toISOString() } };
  };

  // ---- shared agents (the Runs screen's Shared agents panel) ----------------
  // What each shared agent of the box is doing, as `cel shared list --json`
  // gives it (docs/shared-agents.md "Listing"): box-wide, so one read per
  // RUNS_TTL whatever the page's workspace. NOTHING HERE READS AN AGENT'S
  // RECORDS: they are the CLI's to read. A read that failed is said in cel's
  // own words, never drawn as no shared agents.
  const sharedRead = () => new Promise((done) => {
    execFile(CEL(), ['shared', 'list', '--json'], { timeout: 20000, maxBuffer: 4 * 1024 * 1024 }, (err, out, stderr) => {
      const code = codeOf(err);
      let v = null;
      try { v = JSON.parse(String(out || '')); } catch { /* said below */ }
      if (isObj(v) && Array.isArray(v.agents) && (code === 0 || (code === 1 && isStr(v.error)))) {
        done({ file: isStr(v.file) ? v.file : null, agents: code === 0 ? v.agents.filter(isObj) : [], error: code === 0 ? null : v.error });
        return;
      }
      const said = errorLine(stderr).replace(/^cel shared list: /, '');
      done({ file: null, agents: [], error: said || (code === null ? 'cel shared list did not answer' : `cel shared list exited ${code} with no answer`) });
    });
  });
  const sharedFeed = async () => {
    const r = await within(slow('shared', process.env.CEL_DASH_RUNS_TTL_MS ? RUNS_TTL() : Math.max(RUNS_TTL(), 30000), sharedRead), FAST_WAIT());
    const at = new Date().toISOString();
    return r ? { at, ...r.v, loading: [] } : { at, file: null, agents: [], error: null, loading: ['shared'] };
  };
  // A STEP'S AGENT TERMINAL, read only, through what its session backend
  // offers: `rex capture` for a Rex terminal, `herdr pane read` for a Herdr
  // pane, the agent found by the name the run record gives it in `cel agent
  // list` (server.mjs `agents`) AND in the run's workspace - a Rex agent its
  // receipt records there, a Herdr one standing in its folder, as server.mjs
  // wsAgents reads a workspace's agents: a same-named agent of another
  // workspace is not this run's. Redacted as `cel agent tail` redacts
  // (tools/drive/transcript.mjs), and sent as text, never markup.
  const PANE_LINES = 200;
  let redactor = null;
  // How the owner opens an agent's terminal himself, where his client is attached: the command, its app and the
  // terminal it names (the run page's and the Agents screen's Attach). The dashboard never runs it.
  const REX_PANE = /^rex\/([^/\s]+)\/([^/\s]+)$/;
  const openOf = (row) => {
    const m = REX_PANE.exec(String(row.pane || ''));
    if (row.backend === 'rex' && m) return { app: 'Rex', command: `rex focus -s ${m[1]} ${m[2]}`, target: row.pane };
    if (row.backend === 'herdr' && /^[A-Za-z0-9]+:[A-Za-z0-9]+$/.test(String(row.pane || ''))) return { app: 'Herdr', command: `herdr pane focus ${row.pane}`, target: row.pane };
    return null;
  };
  const paneText = async (row) => {
    const m = REX_PANE.exec(String(row.pane || ''));
    const open = openOf(row);
    let out = null;
    if (open && open.app === 'Rex') out = await run('rex', ['capture', '-s', m[1], '-b', m[2], '--trim'], 5000);
    else if (open) out = await run('herdr', ['pane', 'read', row.pane, '--source', 'recent', '--lines', String(PANE_LINES)], 5000);
    else return { note: `${row.name}'s terminal is on a backend the dashboard has no read for (${row.backend || 'unknown'}).` };
    if (out === null) return { open, note: `${row.name}'s terminal did not answer just now.` };
    try { redactor ||= (await import('../drive/transcript.mjs')).redact; } catch { return { open, note: `${row.name}'s terminal is not shown: its redaction could not be loaded.` }; }
    const lines = out.replace(/\n+$/, '').split('\n');
    return { open, earlier: Math.max(0, lines.length - PANE_LINES), text: redactor(lines.slice(-PANE_LINES).join('\n')) };
  };
  const paneFeed = async (url) => {
    const q = await runIn(url);
    if (q.error) return q;
    const e = await showRun(q.ws, q.product, q.id);
    if (e.failed) return { code: 502, error: 'cel pipeline run show did not answer' };
    if (e.gone) return { code: 404, error: e.gone };
    const step = ckArr(e.run.steps).find((s) => isObj(s) && s.id === url.searchParams.get('step'));
    if (!step) return { code: 404, error: 'the run has no such step' };
    const base = { at: new Date().toISOString(), step: step.id, agent: isStr(step.agent) ? step.agent : null,
      live: e.run.status === 'running' && e.run.at === step.id && step.state === 'running' };
    // a failed script step has no terminal: its last round's output file, redacted (lib/pipeline.sh writes it)
    if (step.state === 'failed' && step.kind === 'script') return { code: 200, v: { ...base, earlier: 0, ...(await failedOutput(q, step.id)) } };
    // a failed agent step writes no output file: its terminal, if its agent still runs, is all there is
    if (step.state === 'failed' && step.kind === 'agent') base.output_note = 'An agent step keeps no output file: its terminal below is all there is of what it wrote, and only while its agent is still on the box.';
    if (step.kind !== 'agent') {
      return { code: 200, v: { ...base, note: step.kind === 'script' ? `A command runs this step on the host (${step.run}): it has no agent terminal.`
        : 'A decision runs this step in the steward: it has no agent terminal.' } };
    }
    const shared = isStr(step.owner) && step.owner.startsWith('shared:');
    if (shared && step.state === 'queued') {
      return { code: 200, v: { ...base, note: `${step.id} is queued for ${step.owner}: its job's session is made when the box's dispatcher launches the job.` } };
    }
    if (!base.agent) {
      return { code: 200, v: { ...base, note: shared ? `Its owner is the shared agent ${step.owner}: a session is made for each of its jobs, once the step's job is queued and launched.`
        : step.owner && step.owner !== 'product-agent' ? `Its owner is the recurring job ${step.owner}, whose agent runs on its own triggers only: a step it owns does not run yet.` : 'Its agent is started with the step, and the step has not started.' } };
    }
    const row = (await agents()).find((a) => a.name === base.agent && (a.workspace === q.ws.path || under(a.cwd, q.ws.path)));
    if (!row) {
      return { code: 200, v: { ...base, note: step.lifespan === 'one-time' && step.state !== 'running'
        ? `${base.agent} was shut down when its round ended.` : `${base.agent} is not running on this box now.` } };
    }
    return { code: 200, v: { ...base, backend: row.backend, ...(await paneText(row)) } };
  };

  // ---- pipelines (tools/dash/app's Pipelines screen) -----------------------
  // A product's pipeline file as `cel pipeline validate <product> --json`
  // gives it - the file as written, its problems in validate's words, the
  // pipeline as read - and a draft checked or saved through `cel pipeline
  // save`, its text piped in; and the owner's ask made a run through `cel
  // pipeline run start`. NOTHING HERE READS OR JUDGES YAML: cel reads it
  // (lib/yaml.sh) and judges it (the one validator). Saving and starting a
  // run are the owner's: cel refuses an agent - so a dashboard an agent
  // started does neither - the page's Save and Start run carry the
  // dashboard's control token, and the guard refuses an agent's request to
  // either door, as it does /api/decide.
  const DRAFT_MAX = 256 * 1024;
  // `cel` in a workspace's folder with `input` piped in: { code, out, err }
  const celPipe = (ws, args, input, timeout = 20000) => new Promise((done) => {
    const child = execFile(CEL(), args, { cwd: ws.path, timeout, maxBuffer: 16 * 1024 * 1024 }, (err, out, stderr) =>
      done({ code: codeOf(err), out: String(out || ''), err: String(stderr || ''), notRun: notRun(err) }));
    // a refusal can end cel before it reads what is piped in
    child.stdin.on('error', () => {});
    child.stdin.end(input);
  });
  const pipelinesFeed = async (wss) => {
    const per = await Promise.all(wss.map(async (ws) => {
      const r = await withinSaid(filesRead(ws), (v) => !!v && !flights[`pfiles:${ws.name}`]?.hold, () => filesHeld(ws));
      return { ws, state: !r ? 'loading' : r.v ? 'read' : 'unavailable', v: r && r.v, behind: r?.behind === true };
    }));
    return {
      at: new Date().toISOString(), workspaces: wss.map((w) => w.name),
      products: per.flatMap((p) => productsOf(p.ws, p.state, p.v || [])),
      loading: per.filter((p) => p.state === 'loading' || p.behind).map((p) => `pipelines:${p.ws.name}`),
      unavailable: per.filter((p) => p.state === 'unavailable').map((p) => `pipelines:${p.ws.name}`),
    };
  };
  const pipelineOf = async (wsName, product) => {
    if (!WORD.test(String(product || ''))) return { code: 400, error: 'a pipeline is named by its product' };
    const ws = (await workspaces()).find((w) => w.name === wsName);
    if (!ws) return { code: 400, error: 'unknown workspace' };
    return { ws, product: String(product) };
  };
  // Celestial's own pipeline, the example docs/pipelines.md shows, read by
  // the file's own rules, as a run reads it: a box without the shared agents
  // the example names still shows it (the editor's validate says what to
  // declare). What the screen shows a product with no file yet. Read once;
  // a failed read is tried again on the next ask.
  let exampleRead = null;
  const example = () => (exampleRead ||= (async () => {
    const page = readFileSync(join(CEL_ROOT, 'docs', 'pipelines.md'), 'utf8');
    const m = /^## An example: Celestial's own pipeline\n[\s\S]*?^```yaml\n([\s\S]*?)^```$/m.exec(page);
    if (!m) return null;
    const dir = mkdtempSync(join(tmpdir(), 'cel-dash-example-'));
    try {
      writeFileSync(join(dir, 'celestial.yaml'), m[1]);
      const v = jsonOf(await celIn({ path: dir }, ['pipeline', 'validate', join(dir, 'celestial.yaml'), '--json']));
      const f = Array.isArray(v) && isObj(v[0]) && isObj(v[0].pipeline) ? v[0] : null;
      return f && { text: m[1], pipeline: f.pipeline };
    } finally { rmSync(dir, { recursive: true, force: true }); }
  })().then((e) => { if (!e) exampleRead = null; return e; }, () => { exampleRead = null; return null; }));
  const pipelineFeed = async (url) => {
    const q = await pipelineOf(url.searchParams.get('ws') || '', url.searchParams.get('product'));
    if (q.error) return q;
    const v = jsonOf(await celIn(q.ws, ['pipeline', 'validate', q.product, '--json']));
    const f = Array.isArray(v) && isObj(v[0]) ? v[0] : null;
    if (!f) return { code: 502, error: 'cel pipeline validate did not answer' };
    const text = typeof f.text === 'string' ? f.text : null;
    return { code: 200, v: {
      ws: q.ws.name, product: q.product, file: String(f.file || ''), text, valid: f.valid === true,
      problems: ckArr(f.problems).filter(isObj), pipeline: isObj(f.pipeline) ? f.pipeline : null,
      example: text === null ? await example() : null, read_at: new Date().toISOString(),
    } };
  };
  // A draft, checked (`save --check`, any caller) or saved (`save`, the
  // owner's): [status, JSON or text]. cel says which - a valid one, the
  // problems, an agent refused, or what kept it from being written.
  const pipelineDraft = async (body, write) => {
    const q = await pipelineOf(String((body && body.ws) || ''), body && body.product);
    if (q.error) return [q.code, q.error];
    const text = body && typeof body.text === 'string' ? body.text : null;
    if (text === null || Buffer.byteLength(text) > DRAFT_MAX) return [400, `a draft is the file's text, at most ${DRAFT_MAX / 1024} KiB`];
    const r = await celPipe(q.ws, ['pipeline', 'save', q.product, '--json', ...(write ? [] : ['--check'])], text);
    let v = null;
    try { v = JSON.parse(r.out); } catch { /* answered below */ }
    // a save that gave no answer may have been written; a check writes nothing, and it is no answer either way
    if (!isObj(v)) { const [words, kind] = noAnswer(r, 'cel pipeline save did not answer'); return [502, words, kind]; }
    if (isStr(v.refused)) return [403, v.refused];
    if (isStr(v.error)) return [502, v.error, 'refused'];
    const out = { ws: q.ws.name, product: q.product, file: String(v.file || ''), valid: v.valid === true, saved: v.saved === true,
      problems: ckArr(v.problems).filter(isObj), pipeline: isObj(v.pipeline) ? v.pipeline : null };
    if (write && out.saved) {
      readDrop(`pfiles:${q.ws.name}`);
      logAct(q.ws.name, `dashboard: saved ${q.product}'s pipeline`);
    }
    return [out.valid ? 200 : 409, JSON.stringify(out)];
  };
  // The owner's own ask made a run of the product's pipeline (`cel pipeline
  // run start`, its words as --request): [status, JSON or text], cel's own
  // words either way - the run made (its id and the step it is at), or why
  // not. It runs no step: the steward's next pass starts the run's first.
  // The Pipelines screen's Start run comes through here, and so does Talk's
  // start_run (talk.mjs), once the owner has said yes to its read-back.
  const ASK_MAX = 16 * 1024;
  const pipelineStart = async (body) => {
    const q = await pipelineOf(String((body && body.ws) || ''), body && body.product);
    if (q.error) return [q.code, q.error];
    const request = body && typeof body.request === 'string' ? body.request : null;
    if (request === null || Buffer.byteLength(request) > ASK_MAX) return [400, `an ask is its words, at most ${ASK_MAX / 1024} KiB`];
    const r = await celIn(q.ws, ['pipeline', 'run', 'start', q.product, '--request', request, '--json']);
    let v = null;
    try { v = JSON.parse(r.out); } catch { /* answered below */ }
    // no answer: cel may have started the run, so it is unknown unless cel never ran or refused in words
    if (!isObj(v)) { const [words, kind] = noAnswer(r, 'cel pipeline run start did not answer'); return [502, words, kind]; }
    if (isStr(v.refused)) return [403, v.refused];
    if (isStr(v.error)) return [503, v.error, 'refused'];
    if (v.started !== true || !isStr(v.id)) return [502, 'cel pipeline run start did not answer', 'unknown'];
    readDrop(`runs:${q.ws.name}`);
    feedDrop();
    logAct(q.ws.name, `dashboard: started ${q.product} run ${v.id}, asked by the owner`);
    return [200, JSON.stringify({ ws: q.ws.name, product: q.product, id: v.id, at: isStr(v.at) ? v.at : null })];
  };
  // The owner stops a run (`cel pipeline run stop`, the owner's alone: cel refuses an
  // agent): [status, JSON or text], cel's own words either way. The record says so; a
  // step running is stopped on the steward's next pass.
  const runStop = async (body) => {
    const q = await pipelineOf(String((body && body.ws) || ''), body && body.product);
    if (q.error) return [q.code, q.error];
    const id = body && typeof body.id === 'string' ? body.id : '';
    if (!RUN_ID.test(id)) return [400, 'a run is named by its id'];
    const r = await celIn(q.ws, ['pipeline', 'run', 'stop', q.product, id, '--json']);
    let v = null;
    try { v = JSON.parse(r.out); } catch { /* answered below */ }
    if (!isObj(v)) { const [words, kind] = noAnswer(r, 'cel pipeline run stop did not answer'); return [502, words, kind]; }
    if (isStr(v.refused)) return [403, v.refused];
    if (isStr(v.error)) return [409, v.error];
    if (v.stopped !== true) return [502, 'cel pipeline run stop did not answer', 'unknown'];
    readDrop(`runs:${q.ws.name}`);
    feedDrop();
    logAct(q.ws.name, `dashboard: stopped ${q.product} run ${id}`);
    return [200, JSON.stringify({ ws: q.ws.name, product: q.product, id, said: isStr(v.said) ? v.said : '' })];
  };
  // A FAILED STEP'S OUTPUT: `cel pipeline run output` gives the last lines its last round
  // wrote, on stdout and on stderr; they are redacted as a pane's are, and say so when
  // there is none.
  const failedOutput = async (q, step) => {
    const v = jsonOf(await celIn(q.ws, ['pipeline', 'run', 'output', q.product, q.id, step, '--json']));
    if (!isObj(v)) return { note: `${step}'s output could not be read just now.` };
    if (isStr(v.refused) || isStr(v.error)) return { note: isStr(v.refused) ? v.refused : v.error };
    const raw = [v.stdout, v.stderr].filter((x) => isStr(x) && x !== '').join('\n');
    if (!raw) return { note: `${step} wrote no output in its last round.` };
    try { redactor ||= (await import('../drive/transcript.mjs')).redact; } catch { return { note: `${step}'s output is not shown: its redaction could not be loaded.` }; }
    return { text: redactor(raw) };
  };
  // Whether the owner may start a run of a product's pipeline from his ask:
  // its saved file is valid and its `start` names owner, as `cel pipeline
  // validate --json` reads it (what Start run is shown beside). False when
  // cel does not say so, whatever the reason: cel still judges each start.
  const ownerStarts = async (wsName, product) => {
    const q = await pipelineOf(String(wsName || ''), product);
    if (q.error) return false;
    const v = jsonOf(await celIn(q.ws, ['pipeline', 'validate', q.product, '--json']));
    const f = Array.isArray(v) && isObj(v[0]) ? v[0] : null;
    return !!f && f.valid === true && isObj(f.pipeline) && Array.isArray(f.pipeline.start) && f.pipeline.start.includes('owner');
  };

  // ---- gateway accounts and pools (tools/dash/app's Accounts screen) --------
  // The box's gateway accounts, their pools and the workspace map, as `cel
  // gateway pools --json` gives them (docs/gateway.md), and each pool's usage as
  // `cel quota --json` gives it (the usage read above). NOTHING HERE READS THE
  // VAULT OR THE BOX CONFIG: cel reads them. A FIELD IS PASSED ON ONLY WHEN IT
  // IS NAMED BELOW, so a token, a key, a vault path or a field cel adds later
  // never reaches the browser. An email is passed: it is the owner's own surface.
  const ACCOUNTS_MAX = 64 * 1024;
  const POOL_KEYS = ['pools', 'default_pool', 'default_overflow', 'workspace_pools', 'core_pool'];
  const strOf = (v) => (typeof v === 'string' && v !== '' ? v : null);
  const numOf = (v) => (Number.isFinite(v) ? v : null);
  const whenOf = (v) => { const ms = epochMs(v); return ms === null ? null : isoOf(ms); };
  // `cel` on the box, not in a workspace's folder, with `input` piped in
  const celBox = (args, input = '', timeout = 20000) => new Promise((done) => {
    const child = execFile(CEL(), args, { timeout, maxBuffer: 4 * 1024 * 1024 }, (err, out, stderr) =>
      done({ code: codeOf(err), out: String(out || ''), err: String(stderr || ''), notRun: notRun(err) }));
    child.stdin.on('error', () => {});
    child.stdin.end(input);
  });
  const FAULT = (f) => ({ field: strOf(f.field) || '', line: strOf(f.line) || '' });
  // cel's status, each field passed on by name; or cel's words for why there is none
  // the sign-in reading of one claude account as cel says it (lib/quota.sh quota_sign_in); null when cel did not check it
  const SIGN_IN = (s) => (isObj(s) && ['ok', 'needs_login', 'not_read', 'unknown'].includes(s.state)
    ? { state: s.state, read: strOf(s.read), why: strOf(s.why) } : null);
  // the names the running gateway serves (b309), as cel reads them once: a state, and the plain claude names it serves
  const SERVED = (s) => (isObj(s) && ['not_applied', 'ok', 'plain', 'unknown'].includes(s.state)
    ? { state: s.state, plain: ckArr(s.plain).map(strOf).filter((x) => x) } : null);
  // the owner's Claude Code file after an undo (b322, cel's claude_route_owner_back): cel names it only while the pools are not applied and
  // the file wants a line back. Of it only these pass: the path, the wanted state, cel's own two blocks (the model and address lines that
  // change, never a token, key or helper), the names of the strange keys, the key's name, and cel's words for the sessions.
  const OWNER_BACK = (o) => (isObj(o) && strOf(o.path) && ['lines', 'door', 'strange'].includes(o.wants)
    && typeof o.before_block === 'string' && typeof o.after_block === 'string'
    ? { path: strOf(o.path), wants: o.wants, before_block: o.before_block, after_block: o.after_block,
        strange: ckArr(o.strange).filter(isStr), key: isObj(o.key) && strOf(o.key.name) ? { name: strOf(o.key.name), after: strOf(o.key.after) || '' } : null,
        sessions: strOf(o.sessions) || '' } : null);
  const gatewayStatus = async () => {
    const r = await celBox(['gateway', 'pools', '--json'], '', 60000);
    const v = jsonOf(r);
    const shaped = isObj(v) && typeof v.set === 'boolean' && typeof v.ok === 'boolean' && typeof v.applied === 'boolean'
      && Array.isArray(v.accounts) && Array.isArray(v.workspaces) && Array.isArray(v.pools) && Array.isArray(v.faults) && Array.isArray(v.warnings);
    if (!shaped) return { error: errorLine(r.err) || 'cel gateway pools did not answer in the shape the dashboard reads' };
    return { status: {
      set: v.set, ok: v.ok, applied: v.applied, apply_waits: v.apply_waits === true,
      served: SERVED(v.served), applying_cut: v.applying_cut === true,
      owner_file_back: OWNER_BACK(v.owner_file_back),
      hold: isObj(v.hold) ? { text: strOf(v.hold.text) || 'applying the gateway pools is on hold' } : null,
      faults: v.faults.filter(isObj).map(FAULT), warnings: v.warnings.filter(isObj).map(FAULT),
      default_pool: strOf(v.default_pool), default_overflow: strOf(v.default_overflow),
      pools: v.pools.filter(isObj).map((p) => ({ name: strOf(p.name), accounts: ckArr(p.accounts).filter(isObj)
        .map((m) => ({ id: strOf(m.id), org: strOf(m.org), usable: m.usable === true })).filter((m) => m.id) }))
        .filter((p) => p.name),
      core: isObj(v.core) ? { pool: strOf(v.core.pool), from: ['core.pool', 'agents.yaml default', 'box default', 'none'].includes(v.core.from) ? v.core.from : null } : { pool: null, from: null },
      accounts: v.accounts.filter(isObj).map((a) => ({ provider: strOf(a.provider), id: strOf(a.id), org: strOf(a.org), email: strOf(a.email),
        plan: strOf(a.plan), disabled: a.disabled === true, usable: a.usable === true, pool: strOf(a.pool), sign_in: SIGN_IN(a.sign_in) }))
        .filter((a) => a.provider && a.id),
      workspaces: v.workspaces.filter(isObj).map((w) => ({ name: strOf(w.name), kind: strOf(w.kind), mapped: strOf(w.mapped), pool: strOf(w.pool),
        from: ['map', 'box default', 'none'].includes(w.from) ? w.from : null })).filter((w) => w.name),
    } };
  };
  // one pool's usage as `cel quota --json` gives it in .pools (lib/quota.sh _quota_pool_view)
  const WINDOW = (t) => (isObj(t) ? { account: strOf(t.account), name: strOf(t.name), scope: strOf(t.scope), used_pct: numOf(t.used_pct),
    resets_at: whenOf(t.resets_at), last_known: t.last_known === true } : null);
  const WHY = (x) => (isObj(x) ? { account: strOf(x.account), why: strOf(x.why) || '' } : null);
  const usagePool = (p) => ({ name: strOf(p.name), default: p.default === true, overflow: strOf(p.overflow),
    total: numOf(p.total), usable: numOf(p.usable), state: ['free', 'full', 'unknown'].includes(p.state) ? p.state : 'unknown',
    full: p.full === true, resets_at: whenOf(p.resets_at), tightest: WINDOW(p.tightest),
    cooling: ckArr(p.cooling).filter(isObj).map((c) => ({ account: strOf(c.account), until: whenOf(c.until) })),
    cooling_unknown: ckArr(p.cooling_unknown).filter(isStr),
    unusable: ckArr(p.unusable).map(WHY).filter(Boolean),
    out: ckArr(p.out).map(WHY).filter(Boolean),
    accounts: ckArr(p.accounts).filter(isObj).map((a) => ({ id: strOf(a.id), usable: a.usable === true, disabled: a.disabled === true,
      cooling: typeof a.cooling === 'boolean' ? a.cooling : null, cooling_until: whenOf(a.cooling_until), spent: ckArr(a.spent).filter(isStr), tightest: WINDOW(a.tightest) })) });
  const POOLS_TTL = () => Math.max(RUNS_TTL(), Number(process.env.CEL_DASH_POOLS_TTL_MS) || 30000);
  // The accounts feed: the status (kept POOLS_TTL) and the pools' usage (the usage
  // read, kept 30 s). A source still reading is named in `loading`, one that
  // failed in `unavailable`, and cel's own words say why the gateway gave none.
  const accountsFeed = async () => {
    const gk = kept('gateway-pools', { ttlMs: POOLS_TTL(), fn: gatewayFetch, savedAs: { kind: 'accounts', key: 'gateway', reread: true } });
    const [g, q] = await Promise.all([
      gk.v !== undefined ? { v: gk.v } : within(gk.p, FAST_WAIT()),
      within(quota(), FAST_WAIT()),
    ]);
    const loading = [];
    const unavailable = [];
    if (g === null) loading.push('gateway');
    // no usage has been read yet; once a run has failed, the next one is a retry, and the page is told it failed (b269)
    if (q === null) (flights.quota?.hold ? unavailable : loading).push('usage');
    const got = g && g.v ? g.v : null;
    if (g && !g.v) unavailable.push('gateway');
    // the last run's words while it failed: the pools served are then the last good ones
    if (gatewayWords) unavailable.push('gateway');
    const st = got && got.status ? got.status : null;
    const qv = q && q.v ? q.v : null;
    if (q && !q.v) unavailable.push('usage');
    const usage = qv && Array.isArray(qv.pools) ? { pools: qv.pools.filter(isObj).map(usagePool).filter((p) => p.name) } : null;
    if (st && st.set && qv && !usage) unavailable.push('usage');
    // the gateway's pools from the saved copy until the box is read again: named, with the copy's time (as_of)
    const gatewayCopy = gk.v !== undefined && gk.saved === true;
    if (gatewayCopy && !gk.failing) loading.push('gateway');
    const base = { at: new Date().toISOString(), loading, unavailable, error: gatewayWords, usage, write: await writeFeed(), as_of: gk.v !== undefined ? new Date(gk.at).toISOString() : null,
      from_copy: gatewayCopy ? ['gateway'] : [] };
    if (!st) return { ...base, set: null, ok: null, applied: null, apply_waits: false, faults: [], warnings: [], default_pool: null, default_overflow: null,
      pools: [], accounts: [], workspaces: [], core: { pool: null, from: null } };
    return { ...base, ...st };
  };
  // Save and Apply: the write's own words, passed on by name. cel refuses an
  // agent itself (by its launch) and writes nothing when the draft is invalid.
  const WRITE_ANSWER = (v) => ({ ok: v.ok === true, saved: v.saved === true, applied: v.applied === true,
    faults: ckArr(v.faults).filter(isObj).map(FAULT), warnings: ckArr(v.warnings).filter(isObj).map(FAULT),
    changed: ckArr(v.changed).filter(isStr), refused: strOf(v.refused) });
  // the gateway read as the feed keeps it: a failed read is no answer (kept never saves
  // or serves it); its cel words are kept aside, as skillFail is
  let gatewayWords = null;
  const gatewayFetch = async () => {
    const r = await gatewayStatus();
    if (r.error) { gatewayWords = r.error; return null; }
    gatewayWords = null;
    return r;
  };
  // a write that changed the pools reads them again before it answers, so the next ask
  // and a restart's saved copy show what it did (a failed reread keeps the last good)
  const gatewayReread = async () => {
    while (keptOf['gateway-pools'] && keptOf['gateway-pools'].p) await keptOf['gateway-pools'].p;
    const gk = kept('gateway-pools', { ttlMs: POOLS_TTL(), fn: gatewayFetch, savedAs: { kind: 'accounts', key: 'gateway' }, fresh: true });
    if (gk.p) await gk.p;
  };
  // ---- the pools' writes cel may run for minutes (b334) ----------------------
  // THE SERVER NEVER ENDS A REAL APPLY. A save, an apply and the question before an apply (cel's dry run) are jobs of this server:
  // started at once, with no timer on cel, and they go on when the browser leaves. The page waits up to a limit; past it the page is
  // told that cel was not ended, and what `cel gateway pools --json` says now. One at a time: a second press or a second tab finds the
  // running job and starts nothing. The limits are only how long the page waits. They sit well above what cel takes: the list alone
  // is 16-17 s on the owner's box (measured 2026-12-29), and an apply makes the list twice, then the door (<=55 s), the switch
  // (<=65 s), the PATCHes (<=10 s in all), the model files and the look (<=25.5 s) and the read after (<=60 s): about five minutes
  // with a list of 17 s, and a failed one adds 10 s for each account put back. The question's limit grows by 2 s per running agent
  // cel looked at last time.
  // the last CHANGE (an apply or a save) and the last QUESTION are kept apart: a question never replaces what the owner must restart for
  const POOLS = { run: null, looked: 0, lastChange: null, lastQuestion: null };
  const APPLY_LIMIT = () => Number(process.env.CEL_DASH_APPLY_LIMIT_MS) || 1200000;
  const PLAN_LIMIT = () => Number(process.env.CEL_DASH_APPLY_PLAN_LIMIT_MS) || 300000 + 2000 * POOLS.looked;
  const WRITE_LIMITS = () => ({ apply_s: Math.round(APPLY_LIMIT() / 1000), plan_s: Math.round(PLAN_LIMIT() / 1000) });
  // cel's state as `cel gateway pools --json` gives it now (the words the page says about a write it did not wait for)
  const gatewayState = async () => {
    const v = jsonOf(await celBox(['gateway', 'pools', '--json'], '', 60000));
    return isObj(v) ? { applied: v.applied === true, applying_cut: v.applying_cut === true, undo_in_progress: v.undo_in_progress === true } : null;
  };
  // one pools write at a time: its answer (cel's own, as [code, text, kind]) when cel gives it within the limit; past the limit the answer
  // is 202, cel is not ended, and the state is read now. A write that finishes while the state is read gives its own answer.
  const poolsWrite = async (kind, limitMs, work) => {
    if (POOLS.run && !POOLS.run.done) {
      return [409, JSON.stringify({ running: true, kind: POOLS.run.kind, since: POOLS.run.since, not_ended: true, state: null }), 'running'];
    }
    const run = { kind, since: new Date().toISOString(), done: false, last: null };
    POOLS.run = run;
    run.p = work().catch(() => [502, 'cel did not answer', 'unknown']).then((a) => {
      run.done = true;
      const done = { kind, at: new Date().toISOString(), code: a[0], text: a[1] };
      if (kind === 'plan') POOLS.lastQuestion = done; else POOLS.lastChange = done;
      return a;
    });
    let timer;
    const first = await Promise.race([run.p, new Promise((r) => { timer = setTimeout(() => r(null), limitMs); })]);
    clearTimeout(timer);
    if (first) return first;
    const state = await gatewayState();
    if (run.done) return run.p;
    return [202, JSON.stringify({ running: true, kind, since: run.since, past_limit_s: Math.round(limitMs / 1000), not_ended: true, state }), 'running'];
  };
  // THE POOLS' LOCK, as cel holds it (lib/gateway.sh gateway_pools_locked): an apply or an undo of the pools that this dashboard did not
  // start (cel's own terminal, cel's undo) holds it too. A shared probe is refused only by the exclusive holder, and a lock file that is not
  // there is free. A probe that cannot run says nothing (false), never locked.
  const poolsLocked = () => new Promise((done) => {
    const dir = process.env.CEL_GATEWAY_STATE || join(process.env.XDG_DATA_HOME || join(homedir(), '.local/share'), 'cel/gateway');
    const lock = join(dir, 'pools.lock');
    if (!existsSync(lock)) return done(false);
    execFile('flock', ['-s', '-n', lock, '-c', 'true'], { timeout: 5000 }, (err) => done(codeOf(err) === 1));
  });
  const writeFeed = async () => ({ running: POOLS.run && !POOLS.run.done ? { kind: POOLS.run.kind, since: POOLS.run.since } : null,
    last: POOLS.lastChange, question: POOLS.lastQuestion, limits: WRITE_LIMITS(), locked: await poolsLocked() });
  const accountsSave = async (draft) => {
    const text = JSON.stringify(draft);
    if (Buffer.byteLength(text) > ACCOUNTS_MAX) return [400, `a save is the pool settings, at most ${ACCOUNTS_MAX / 1024} KiB`];
    return poolsWrite('save', APPLY_LIMIT(), async () => {
      const r = await celBox(['gateway', 'pools', 'set', '--json'], text, 0);
      const v = jsonOf(r);
      if (!isObj(v)) { const [words, kind] = noAnswer(r, 'cel gateway pools set did not answer'); return [502, words, kind]; }
      const a = SAVE_ANSWER(v);
      if (a.refused) return [403, a.refused];
      await gatewayReread();
      if (!a.saved) return [409, JSON.stringify(a)];
      return [200, JSON.stringify(a)];
    });
  };
  // One account's switch: cel's own verb, which refuses an agent itself and reads the state back. The id is checked
  // here first (a plain account id, never a path or a flag); cel's answer is passed on, its words included.
  const ACCOUNT_ID = /^[A-Za-z0-9]{1,32}$/;
  const accountSwitch = async (body) => {
    if (!isObj(body) || typeof body.id !== 'string' || !ACCOUNT_ID.test(body.id) || typeof body.on !== 'boolean') return [400, 'a switch is an account id and on or off'];
    const r = await celBox(['gateway', 'account', body.on ? 'on' : 'off', body.id, '--json'], '', 60000);
    // the PATCH may have reached the gateway whatever cel answered (a timed-out or failed answer included), so the
    // gateway's state is read again before anything is said
    await gatewayReread();
    const v = jsonOf(r);
    if (!isObj(v)) { const [words, kind] = noAnswer(r, 'cel gateway account did not answer - the state is read again'); return [502, words, kind]; }
    const a = { ok: v.ok === true, action: strOf(v.action), id: strOf(v.id), provider: strOf(v.provider), pool: strOf(v.pool),
      disabled: typeof v.disabled === 'boolean' ? v.disabled : null, changed: v.changed === true, applied: v.applied === true,
      sent: typeof v.sent === 'boolean' ? v.sent : null, read_back: ['as_asked', 'not_as_asked', 'unknown'].includes(v.read_back) ? v.read_back : null,
      uses: ckArr(v.uses).filter(isStr), lines: ckArr(v.lines).filter(isStr), warnings: ckArr(v.warnings).filter(isStr), refused: strOf(v.refused) };
    // cel sent the change and could not read it back: it may have changed, so that is unknown, and its words say so
    if (!a.ok) return [409, JSON.stringify(a), a.sent === true && a.read_back === 'unknown' ? 'unknown' : 'refused'];
    return [200, JSON.stringify(a)];
  };
  // WHAT AN APPLY WOULD STOP SERVING, as cel gives it (lib/gateway.sh _gateway_affected_compute): the runs, sandbox agents,
  // box agents and sources cel cannot read, each with cel's own words in text. Passed on by name; nothing here words them.
  const TEXT_OF = (x) => strOf(x.text) || '';
  const COUNT_OF = (v) => (typeof v === 'number' && Number.isFinite(v) && v >= 0 ? v : 0);
  const AFFECTED = (a) => (isObj(a) ? {
    runs: ckArr(a.runs).filter(isObj).map((r) => ({ product: strOf(r.product), id: strOf(r.id), step: strOf(r.step), agent: strOf(r.agent),
      sandbox: strOf(r.sandbox), model: strOf(r.model), stops_by: strOf(r.stops_by), text: TEXT_OF(r) })),
    sandboxes: ckArr(a.sandboxes).filter(isObj).map((s) => ({ id: strOf(s.id), agent: strOf(s.agent), workspace: strOf(s.workspace),
      state: strOf(s.state), models: ckArr(s.models).filter(isStr), refused: strOf(s.refused), text: TEXT_OF(s) })),
    agents: ckArr(a.agents).filter(isObj).map((g) => ({ name: strOf(g.name), runtime: strOf(g.runtime), workspace: strOf(g.workspace),
      model: strOf(g.model), restart: strOf(g.restart), text: TEXT_OF(g) })),
    unread: ckArr(a.unread).filter(isObj).map((u) => ({ line: strOf(u.line), why: strOf(u.why), text: TEXT_OF(u) })),
    // the programs running now that cel did not start: name, pid and folder (the pid is not in the owner's sum)
    programs: ckArr(a.programs).filter(isObj).map((p) => ({ name: strOf(p.name), pid: typeof p.pid === 'number' ? p.pid : null,
      folder: strOf(p.folder), text: TEXT_OF(p) })),
    // what the gateway's log shows those programs sending, or null when the log cannot be read
    requests: isObj(a.requests) ? { count: COUNT_OF(a.requests.count),
      models: ckArr(a.requests.models).filter(isObj).map((m) => ({ model: strOf(m.model), count: COUNT_OF(m.count) })),
      unknown_model: COUNT_OF(a.requests.unknown_model), unsure: COUNT_OF(a.requests.unsure), first: strOf(a.requests.first),
      last: strOf(a.requests.last), log_from: strOf(a.requests.log_from), text: TEXT_OF(a.requests) } : null,
    cannot_tell: strOf(a.cannot_tell),
    // the omp and pi agents whose launch line had to answer, since their session has not since they started (b309)
    by_line: strOf(a.by_line),
    // how many running agents cel looked at, so an empty list says it did look
    looked: isObj(a.looked) ? { agents: COUNT_OF(a.looked.agents), text: strOf(a.looked.text) } : null,
    // the window the owner is told before he presses Apply (b309 a1), the same sentence the dry run prints
    window: strOf(a.window),
    // the owner's own Claude Code, and the agents an apply is refused for
    claude: ckArr(a.claude).filter(isObj).map((c) => ({ text: TEXT_OF(c), block: strOf(c.block), asks: c.asks === true })),
    refusals: ckArr(a.refusals).filter(isObj).map((x) => ({ text: TEXT_OF(x) })),
  } : null);
  // cel's answer to an apply or to its dry run: the write's own words, the list, the sum to confirm, and whether the list
  // needs the owner's word (needs_confirm) or moved since it was shown (list_changed)
  const APPLY_ANSWER = (v) => ({ ...WRITE_ANSWER(v), affected: AFFECTED(v.affected), confirm: strOf(v.confirm),
    needs_confirm: v.needs_confirm === true, list_changed: v.list_changed === true });
  // cel's answer to a save: the write's words, whether the saved pools wait for an apply, and cel's list and sum when it has them
  // (cleaned as APPLY_ANSWER cleans the same fields)
  const SAVE_ANSWER = (v) => ({ ...WRITE_ANSWER(v), apply_waits: v.apply_waits === true, affected: AFFECTED(v.affected), confirm: strOf(v.confirm) });
  // the list an apply would stop serving: cel's dry run, which changes nothing (cel refuses an agent itself)
  const accountsApplyPlan = () => poolsWrite('plan', PLAN_LIMIT(), planWork);
  const planWork = async () => {
    const r = await celBox(['gateway', 'pools', '--apply', '--dry-run', '--json'], '', 0);
    const v = jsonOf(r);
    if (!isObj(v)) { const [words, kind] = noAnswer(r, 'cel gateway pools --apply --dry-run did not answer'); return [502, words, kind]; }
    const a = APPLY_ANSWER(v);
    POOLS.looked = a.affected?.looked?.agents ?? POOLS.looked;
    // a list cel refuses the apply for (it could not look at every agent) is shown with its refusals, which take the Apply button away
    if (a.refused && !a.affected?.refusals.length) return [403, a.refused];
    return [200, JSON.stringify(a)];
  };
  // the owner's apply, on the list he was shown when `confirm` is its sum (cel refuses a list that moved). A list cel needs the
  // owner's word on, or one that moved, is cel's answer: a 409 carrying the list, not a refusal in words.
  const CONFIRM_SUM = /^[0-9a-f]{16}$/;
  const accountsApply = (confirm = '') => poolsWrite('apply', APPLY_LIMIT(), () => applyWork(confirm));
  const applyWork = async (confirm = '') => {
    const args = ['gateway', 'pools', '--apply', '--json'];
    if (confirm) args.push('--confirm', confirm);
    const r = await celBox(args, '', 0);
    const v = jsonOf(r);
    if (!isObj(v)) { const [words, kind] = noAnswer(r, 'cel gateway pools --apply did not answer'); return [502, words, kind]; }
    const a = APPLY_ANSWER(v);
    if (!a.applied && (a.needs_confirm || a.list_changed)) return [409, JSON.stringify(a)];
    if (a.refused) return [403, a.refused];
    await gatewayReread();
    if (!a.applied) return [409, JSON.stringify(a)];
    return [200, JSON.stringify(a)];
  };

  // ---- feature teams --------------------------------------------------------
  // Each workspace's .cel/teams/<feature>/ exactly as `cel team` writes it:
  // team.json (the roster), events.jsonl (what happened) and verdicts.json
  // (the specialists' word on a head). Nothing else - no ledger, and no branch
  // read off a checkout: a repo's candidate head is its latest
  // candidate.updated event, and a member is live only when an agent of
  // exactly its alias is on the roster. A team whose files do not read is a
  // row that says so, never a team that silently is not there.
  const TEAM_RESERVED_MS = () => (Number(process.env.CEL_TEAM_RESERVED_SECS) || 600) * 1000;
  const isObj = (v) => !!v && typeof v === 'object' && !Array.isArray(v);
  const isStr = (v) => typeof v === 'string' && v !== '';
  const readTeamJson = (f) => JSON.parse(readFileSync(f, 'utf8'));
  // the steward's rules (lib/steward-legacy.sh _steward_team_read), word for word
  const teamProblem = (t, feature, vs) => {
    if (!isObj(t)) return 'team.json is not an object';
    if (t.feature !== feature) return `team.json names feature ${JSON.stringify(t.feature ?? null)}, not its directory`;
    if (!isStr(t.product)) return 'team.json has no product';
    if (!Array.isArray(t.members)) return 'team.json has no members list';
    if (t.members.some((m) => !isObj(m) || !isStr(m.alias) || typeof m.state !== 'string')) return 'a team.json member has no alias or state';
    if (vs.some((v) => !isObj(v) || typeof v.repo !== 'string' || typeof v.head !== 'string')) return 'a verdicts.json entry has no repo or head';
    return '';
  };
  const roleOf = (v) => `${v.role || '?'}${isStr(v.focus) ? `/${v.focus}` : ''}`;
  const short = (h) => String(h || '').slice(0, 12);
  const teamRow = (w, feature, dir, live, now) => {
    const row = { ws: w.name, feature };
    let t;
    try { t = readTeamJson(join(dir, 'team.json')); } catch { return { ...row, error: 'team.json does not parse' }; }
    let vs = [];
    if (existsSync(join(dir, 'verdicts.json'))) {
      let v;
      try { v = readTeamJson(join(dir, 'verdicts.json')); } catch { v = null; }
      vs = Array.isArray(v) ? v : isObj(v) ? Object.values(v) : null;
      if (!vs) return { ...row, error: 'verdicts.json does not parse' };
    }
    const problem = teamProblem(t, feature, vs);
    if (problem) return { ...row, error: problem };
    const lead = isStr(t.lead) ? t.lead : `${t.product}-orch`;
    const state = t.state || 'open';
    let ev = [];
    try { ev = readJsonl(join(dir, 'events.jsonl')).filter(isObj); } catch { ev = []; }
    const cand = new Map(); const reservedAt = new Map();
    for (const e of ev) {
      const d = isObj(e.data) ? e.data : {};
      if (e.type === 'candidate.updated' && typeof d.repo === 'string' && typeof d.head === 'string') cand.set(d.repo, { repo: d.repo, head: d.head, at: iso(e.ts) });
      if (e.type === 'member.reserved' && isStr(d.alias)) reservedAt.set(d.alias, iso(e.ts));
    }
    const members = t.members.map((m) => ({ alias: m.alias, role: m.role || '?', focus: isStr(m.focus) ? m.focus : null,
      repo: isStr(m.repo) ? m.repo : null, state: m.state, live: live.get(m.alias) || 'not running',
      since: m.state === 'reserved' ? (reservedAt.get(m.alias) || iso(m.created)) : null }));
    // each role/focus's latest word per repo; an older one it replaced is history
    const latest = new Map();
    for (const v of vs) {
      const k = JSON.stringify([v.repo, v.role || '', v.focus || '']);
      const p = latest.get(k);
      if (!p || (Date.parse(v.at) || 0) >= (Date.parse(p.at) || 0)) latest.set(k, v);
    }
    const verdicts = [...latest.values()].map((v) => {
      const c = cand.get(v.repo);
      return { role: v.role || '?', focus: isStr(v.focus) ? v.focus : null, repo: v.repo, head: v.head, verdict: v.verdict || '?',
        by: v.by || null, at: iso(v.at), fresh: !c ? 'no candidate' : c.head === v.head ? 'fresh' : 'stale' };
    });
    const candidates = [...cand.values()];
    // WHO OWES NEXT, from these files alone: an unconfirmed launch is the
    // lead's, a candidate nobody has judged is qa's (the lead's when the team
    // has none), a finding at the candidate is the lead's to route, and a
    // candidate every verdict passes is the lead's to land.
    const owes = [];
    if (state !== 'closed') {
      for (const m of members.filter((x) => x.state === 'reserved')) {
        const at = Date.parse(m.since || '');
        if (Number.isNaN(at) || now - at >= TEAM_RESERVED_MS()) owes.push({ who: lead, what: `${m.alias} reserved ${Number.isNaN(at) ? 'at no recorded time' : `${Math.round((now - at) / 60000)}m ago`} - launch unconfirmed: look, then retire it or add it again` });
        else owes.push({ who: m.alias, what: 'its acknowledgement (cel team ack)' });
      }
      const qa = members.filter((m) => m.role === 'qa' && m.state !== 'retired' && m.state !== 'done').map((m) => m.alias);
      for (const c of candidates) {
        const at = verdicts.filter((v) => v.repo === c.repo && v.fresh === 'fresh');
        const bad = at.filter((v) => v.verdict === 'changes' || v.verdict === 'blocked');
        if (bad.length) owes.push({ who: lead, what: `${c.repo}@${short(c.head)}: ${bad.map((v) => `${roleOf(v)} says ${v.verdict}`).join(', ')}` });
        else if (!at.length) owes.push({ who: qa.length ? qa.join(', ') : lead, what: `a verdict on ${c.repo}@${short(c.head)}${qa.length ? '' : ' (no qa member)'}` });
        else owes.push({ who: lead, what: `${c.repo}@${short(c.head)} passed - integrate and land it` });
      }
      if (!candidates.length) {
        const b = members.filter((m) => m.role === 'builder' && (m.state === 'ready' || m.state === 'working')).map((m) => m.alias);
        owes.push(b.length ? { who: b.join(', '), what: 'a contribution (task.ready) for the lead to make a candidate' } : { who: lead, what: 'members, or a candidate' });
      }
    }
    return { ...row, product: t.product, lead, state, repos: Array.isArray(t.repos) ? t.repos : [], created: iso(t.created), members, candidates, verdicts, owes };
  };
  const teams = async (wss) => {
    const live = new Map((await agents()).map((a) => [a.name, a.status]));
    const now = Date.now();
    const items = [];
    for (const w of wss) {
      const root = join(w.path, '.cel', 'teams');
      let dirs = [];
      try { dirs = readdirSync(root, { withFileTypes: true }).filter((d) => d.isDirectory()).map((d) => d.name).sort(); } catch { continue; }
      // a directory without a team.json is not a team (yet)
      for (const feature of dirs) if (existsSync(join(root, feature, 'team.json'))) items.push(teamRow(w, feature, join(root, feature), live, now));
    }
    return { items };
  };

  // ---- services: the box's own and each workspace's ---------------------
  // Each server is probed on the host IT binds - a dashboard's dash.host,
  // the pages server's CEL_PAGES_HOST - then on this box's own addresses:
  // the default bind is the tailnet IP, so probing loopback alone reads as down.
  const localAddrs = () => Object.values(networkInterfaces()).flat().filter((a) => a && a.family === 'IPv4').map((a) => a.address);
  const answersOn = (port, host) => new Promise((resolve) => {
    const sock = connect(Number(port), host);
    const done = (v) => { sock.destroy(); resolve(v); };
    sock.setTimeout(1000, () => done(false));
    sock.on('connect', () => done(true)); sock.on('error', () => done(false));
  });
  // all candidate hosts at once, first connect wins, never past ~1 s
  const answers = (port, host) => {
    const hosts = [...new Set([host, cfg.host, '127.0.0.1', ...localAddrs()].filter(Boolean))];
    return new Promise((resolve) => {
      let left = hosts.length;
      if (!port || !left) { resolve(false); return; }
      const timer = setTimeout(() => resolve(false), 1000);
      for (const h of hosts) answersOn(port, h).then((ok) => {
        if (ok) { clearTimeout(timer); resolve(true); }
        else if (--left === 0) { clearTimeout(timer); resolve(false); }
      });
    });
  };
  // Every tab polls this, and it spawns `cel services` per workspace and
  // probes ports. One run in flight per workspace (and for pages), shared by
  // every request - the promise is cached, not just the value - and ~8 s
  // fresh, so a scope of "all" and a scope of one share the same runs.
  const svcFlights = {};
  const once = (key, fn) => {
    const f = svcFlights[key];
    if (f && Date.now() - f.t < 8000) return f.p;
    const p = Promise.resolve().then(fn).catch(() => []);
    svcFlights[key] = { t: Date.now(), p };
    return p;
  };
  const pagesRow = () => once('pages', async () => {
    const pagesPort = Number(process.env.CEL_PAGES_PORT) || 7780;
    return [{ name: 'pages', ws: 'box', port: pagesPort, state: (await answers(pagesPort, process.env.CEL_PAGES_HOST)) ? 'up' : 'down', url: '' }];
  });
  const dash = [{ name: 'dashboard', ws: 'box', port: cfg.port || 7770, state: 'up', url: '' }];

  const wsRows = (ws) => once(`ws:${ws.name}`, async () => {
    const out = await run(CEL(), ['services', '--workspace', ws.name, '--json'], 15000);
    const rows = [];
    let list = [];
    try { list = JSON.parse(out || '[]'); } catch { list = []; }
    for (const r of Array.isArray(list) ? list : []) {
      const st = String(r.state || '');
      // `box` is what belongs to nobody (`host` for one day, still read)
      rows.push({ name: r.name, ws: r.workspace === 'box' || r.workspace === 'host' ? 'box' : ws.name, port: r.port || null,
        memory_mb: r.rss_mb || null, age_seconds: r.uptime_secs || null,
        state: /^(healthy|up|running)$/.test(st) ? 'up' : st || 'unknown', url: r.reach || '' });
    }
    return rows;
  });
  const serveList = async (...args) => {
    const rows = JSON.parse(await run(CEL(), ['serve', ...args, '--json'], 15000));
    if (!Array.isArray(rows)) throw new Error('Server list unavailable');
    return rows;
  };
  const services = async (wss) => {
    // one dashboard for the box, and it is the server answering this
    // request - up by construction, so it is a row and not a probe
    const [served, previews, unknown] = await Promise.all([
      serveList('list'), serveList('preview', '--list'), serveList('adopt'),
    ].map((read) => read.catch(() => null)));
    const serverItems = [
      ...(served || []).filter((x) => typeof x?.name === 'string' && x.name.trim()).map((x) => {
        const pr = previews?.find((p) => p.name === x.name);
        const workspace = wss.find((w) => w.name === x.workspace);
        const product = x.product || workspace?.products.find((p) => x.owner === `${p.name}-orch` || x.owner === `${p.name}-lead`)?.name || pr?.repo;
        const branch = x.branch || (x.worktree && branchAt(x.worktree));
        return { name: x.name, ws: 'box', port: x.port || null, state: 'up', url: pr?.urls?.[0] || x.url || '', kind: 'preview', memory_mb: x.memory_mb, age_seconds: x.age_seconds, owner: x.owner,
          product, ref: pr ? `${pr.repo}#${pr.pr}` : branch, last_request_at: x.last_request_at, started_at: x.started_at,
          permanent: x.permanent === true, ...(x.permanent === true ? { dir: x.working_directory || x.worktree || '', command: x.command || '' } : {}) };
      }),
      ...(unknown || []).map((x) => ({ name: x.unit || `pid:${x.pid}`, ws: 'box', port: x.port || null, state: 'unledgered', url: '', kind: 'unledgered', memory_mb: x.memory_mb, age_seconds: x.age_seconds }))
    ];
    const parts = await Promise.all([dash.map((d) => ({ ...d, memory_mb: Math.round(process.memoryUsage().rss / 1048576), age_seconds: Math.floor(process.uptime()) })), pagesRow(), serverItems, ...wss.map(wsRows)]);
    const rows = new Map();
    for (const it of parts.flat()) {
      const k = `${it.kind || 'service'}/${it.ws}/${it.name}`;
      const existing = rows.get(k);
      if (!existing) rows.set(k, { ...it });
      else if (it.memory_mb || it.age_seconds) Object.assign(existing, { memory_mb: it.memory_mb, age_seconds: it.age_seconds });
    }
    return { items: [...rows.values()], incomplete: !served || !previews || !unknown };
  };


  // ---- load ---------------------------------------------------------------
  const load = (url) => {
    const hours = Math.min(24 * 14, Math.max(1, Number(url.searchParams.get('hours')) || 24));
    const from = Date.now() - hours * 3600e3;
    const points = readJsonl(SAMPLES()).filter((s) => new Date(s.ts).getTime() >= from)
      .map((s) => ({ ts: iso(s.ts), load: s.load, mem_pct: s.mem_pct, swap_pct: s.swap_pct }));
    // what the box is doing right now, without the ring: the steward may not
    // have sampled yet, and the Box card should not wait for it
    let swap = 0; let avail = freemem();
    try {
      const mi = Object.fromEntries(readFileSync('/proc/meminfo', 'utf8').split('\n').map((l) => /^(\w+):\s+(\d+)/.exec(l)).filter(Boolean).map((m) => [m[1], Number(m[2]) * 1024]));
      if (mi.MemAvailable) avail = mi.MemAvailable;
      if (mi.SwapTotal) swap = Math.round((1 - (mi.SwapFree || 0) / mi.SwapTotal) * 1000) / 10;
    } catch { /* not linux: no swap figure */ }
    const current = { load: Math.round(loadavg()[0] * 100) / 100, mem_pct: Math.round((1 - avail / totalmem()) * 1000) / 10, swap_pct: swap };
    const first = readJsonl(SAMPLES())[0];
    return { threads: cpus().length, points, current, collecting_since: iso(first && first.ts) || BOOT };
  };

  // ---- merges / cycle / heat ---------------------------------------------
  const TZ_NAME = Intl.DateTimeFormat().resolvedOptions().timeZone || 'local';
  const localDay = (t) => { const d = new Date(t); return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`; };
  const merges = async (url, wss) => {
    const days = Math.min(90, Math.max(1, Number(url.searchParams.get('days')) || 14));
    const { list, noAccess, unavailable, reading: stillReading } = await mergedInfo(wss, days);
    const out = [];
    const today = new Date(); today.setHours(12, 0, 0, 0);
    for (let i = days - 1; i >= 0; i--) out.push({ day: localDay(today.getTime() - i * DAY), counts: {} });
    const byDay = Object.fromEntries(out.map((d) => [d.day, d]));
    for (const p of list) {
      const d = byDay[localDay(p.mergedAt)];
      if (d) d.counts[p.repo] = (d.counts[p.repo] || 0) + 1;
    }
    // days are the box's local calendar days (the owner reads the
    // chart in local time); GitHub's own search buckets by UTC, so a merge
    // near midnight can sit one day apart from github.com - by design
    return { days: out, timezone: TZ_NAME, no_access: noAccess, unavailable, reading: stillReading };
  };
  const cycle = async (url, wss) => {
    const days = Math.min(365, Math.max(1, Number(url.searchParams.get('days')) || 30));
    const from = Date.now() - days * DAY;
    const by = {};
    for (const p of await merged(wss, days)) {
      const m = new Date(p.mergedAt).getTime(); const c = new Date(p.createdAt).getTime();
      if (!m || !c || m < from) continue;
      const k = `${p.ws}\t${p.repo}`;
      (by[k] || (by[k] = [])).push((m - c) / 3600e3);
    }
    const repos = Object.entries(by).map(([k, v]) => {
      const [ws, repo] = k.split('\t');
      return { repo, ws, prs: v.length, median_hours: Math.round(median(v) * 10) / 10 };
    });
    return { days, repos };
  };
  const heat = async (url, wss) => {
    const days = Math.min(365, Math.max(1, Number(url.searchParams.get('days')) || 28));
    const from = Date.now() - days * DAY;
    const grid = Array.from({ length: 7 }, () => Array(24).fill(0));
    for (const p of await merged(wss, days)) {
      const t = new Date(p.mergedAt);
      if (t.getTime() < from) continue;
      grid[(t.getDay() + 6) % 7][t.getHours()] += 1;
    }
    // Monday first, local time
    return { days, cells: grid };
  };

  // ---- quota ----------------------------------------------------------------
  const WINDOW_MS = { '5h': 5 * 3600e3, '7d': 7 * DAY, monthly: 30 * DAY, daily: DAY, weekly: 7 * DAY };
  const winLen = (name) => {
    if (WINDOW_MS[name]) return WINDOW_MS[name];
    const m = /^(\d+)([hd])$/.exec(String(name || ''));
    return m ? Number(m[1]) * (m[2] === 'h' ? 3600e3 : DAY) : null;
  };
  // `cel quota --json` answers from the reading it published (lib/quota.sh), so
  // asking is cheap, and a read that finished shows within 15 s of its end
  const quota = () => slow('quota', Number(process.env.CEL_DASH_QUOTA_TTL_MS) || 30000, async () => {
    const out = await run(CEL(), ['quota', '--json'], 45000);
    if (out === null) return null;
    let q; try { q = JSON.parse(out); } catch { return null; }
    if (!Array.isArray(q.subscriptions)) return null;
    recordUsage(q);
    return q;
  });
  // ---- usage ----------------------------------------------------------------
  // One card per provider answering: which account runs out before it resets,
  // which ones the orchestrators are on, and which paid balances are below
  // their floor. Everything is read, not decided: windows, the orchestrators'
  // pool and the floor veto from `cel quota --json`.
  //
  // History: nothing else records quota, so the dashboard keeps its own short
  // ring of each `cel quota` read it makes (at most one a minute, a week kept)
  // for the expanded card's per-window lines.
  const USAGE_RING = () => join(STATE_DIR, 'dash-usage.jsonl');
  const winKey = (s, w) => `${s.provider}|${String(s.label || s.account || '').toLowerCase()}|${w.name}|${w.scope || ''}`;
  let lastRecord = 0;
  const recordUsage = (q) => {
    const now = Date.now();
    if (now - lastRecord < 55000) return;
    lastRecord = now;
    const u = {};
    // a window that has reset, or that the last read could not refresh, has no
    // new reading to keep (lib/quota.sh _SUB_RESET_JQ, _sub_carry_last)
    for (const s of q.subscriptions) for (const w of s.windows || []) if (!w.reset && !w.stale && w.used_pct != null) u[winKey(s, w)] = Math.round((Number(w.used_pct) || 0) * 10) / 10;
    try {
      mkdirSync(STATE_DIR, { recursive: true });
      appendFileSync(USAGE_RING(), JSON.stringify({ ts: new Date(now).toISOString(), u }) + '\n');
      const rows = readJsonl(USAGE_RING());
      if (rows.length > 2400) writeFileSync(USAGE_RING(), rows.slice(-2000).map((r) => JSON.stringify(r)).join('\n') + '\n');
    } catch { /* history is a nicety; the card still draws without it */ }
  };
  const PROVIDER_TITLE = { claude: 'Claude', codex: 'ChatGPT (codex)', opencode: 'OpenCode' };
  const PROVIDER_ORDER = ['claude', 'codex', 'opencode'];
  const winLabel = (w) => {
    const len = winLen(w.name);
    const base = len === 5 * 3600e3 ? '5 hours' : len === DAY ? 'Day' : len === 7 * DAY ? 'Week' : len === 30 * DAY ? 'Month' : String(w.name || 'window');
    return w.scope ? `${w.scope} ${base === 'Week' ? 'week' : base.toLowerCase()}` : base;
  };
  // used / fraction of the window gone; quota_at_risk in lib/quota.sh is the
  // steward's copy of this rule and the two must agree
  const project = (used, len, resets, now) => {
    if (!len || !resets) return used;
    const frac = (len - (resets - now)) / len;
    return frac > 0.05 && frac <= 1 ? Math.min(999, Math.round(used / frac)) : Math.round(used);
  };
  // A WINDOW WHOSE RESET HAS PASSED HAS NO NUMBER (AH-261116). `cel quota`
  // reads every row through lib/quota.sh's one rule (_SUB_RESET_JQ) and marks
  // such a window `reset: true`; this card holds that answer for a minute -
  // longer while the read fails - so a reset can also pass under it, and the
  // same test is applied to what it holds. Either way: reset, no fresh
  // reading - never the old number, never at risk.
  const isReset = (w, resets, now) => w.reset === true || (resets !== null && resets <= now);
  // A reset time read the way the shared rule reads it (sub_epoch): an ISO
  // time with no zone is UTC - never this server's local time - and a number
  // is epoch seconds, or milliseconds when it is that large. Epoch ms, or null.
  const epochMs = (v) => {
    if (typeof v === 'number') return Number.isFinite(v) ? (v > 1e11 ? v : v * 1000) : null;
    if (typeof v !== 'string' || !v) return null;
    const t = new Date(/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?$/.test(v) ? `${v}Z` : v).getTime();
    return Number.isNaN(t) ? null : t;
  };
  const isoOf = (ms) => (ms === null ? null : new Date(ms).toISOString());
  const level = (pct) => (pct >= 95 ? 'bad' : pct >= 75 ? 'warn' : 'ok');
  const usage = async (wss) => {
    const q = note('quota', await quota()) || {};
    const now = Date.now();
    const pool = q.orch_pool || {};
    const live = new Set((pool.live || []).map((x) => String(x).toLowerCase()));
    const dead = new Set((pool.disabled || []).map((x) => String(x).toLowerCase()));
    const gw = new Set((q.gateway || []).map((x) => String(x).toLowerCase()));
    const weekAgo = now - 7 * DAY;
    const ring = readJsonl(USAGE_RING()).filter((r) => new Date(r.ts).getTime() >= weekAgo);
    const atRisk = [];
    const groups = {};
    for (const s of Array.isArray(q.subscriptions) ? q.subscriptions : []) {
      const who = String(s.label || s.account || s.provider);
      const lw = who.toLowerCase();
      // omp names an account by its email alone, so its word is about every sign-in of that email (b256: a shared one is
      // followed by what tells the sign-ins apart, lib/quota.sh _cpa_labels)
      const email = lw.replace(/ \((?:org |no org).*\)$/, '');
      const tags = [];
      if (s.provider === 'claude') {
        if (live.has(email) && !dead.has(email)) tags.push('orch');
        if (gw.has(`claude|${lw}`)) tags.push('workers');
        if (dead.has(email)) tags.push('not orch');
      } else if (gw.has(`${s.provider}|${lw}`)) tags.push('workers');
      const windows = (s.windows || []).map((w) => {
        const len = winLen(w.name);
        const resets = epochMs(w.resets_at);
        const key = winKey(s, w);
        const history = ring.filter((r) => r.u && r.u[key] !== undefined).map((r) => [r.ts, r.u[key]]);
        const base = { label: winLabel(w), name: w.name, scope: w.scope || null, len: len || 0, history: history.length > 1 ? history.slice(-200) : [] };
        if (isReset(w, resets, now)) return { ...base, reset: true, used_pct: null, resets: null, projected_pct: null, level: 'ok', at_risk: false };
        const used = Math.round(Number(w.used_pct) || 0);
        // a last-known window (the read failed, the window still running)
        // keeps its number and counts: it is said to be last known, not fresh.
        // Once it is `unread` (lib/quota.sh: last read longer ago than
        // CEL_SUB_UNREAD_AFTER_H) the number is a floor, not a pace: drawn,
        // never projected - and at risk only when spent (100%), since a week
        // only climbs until it resets. The same rule as quota_at_risk.
        const unread = w.stale === true && w.unread === true;
        const projected = unread ? used : project(used, len, resets, now);
        const known = w.stale === true ? { last_known: true, read_at: isoOf(epochMs(w.read_at)), ...(unread ? { unread: true } : {}) } : {};
        return { ...base, ...known, used_pct: used, resets: isoOf(resets),
          projected_pct: projected, level: level(Math.max(used, projected >= 100 ? 75 : 0)),
          // unread: spent on the RAW reading (99.6% is not spent), as quota_at_risk
          at_risk: unread ? (Number(w.used_pct) || 0) >= 100 : (projected >= 100 || used >= 95) };
      }).sort((a, b) => (a.len - b.len) || String(a.scope || '').localeCompare(String(b.scope || '')));
      for (const w of windows) {
        if (w.at_risk) atRisk.push({ who, provider: s.provider, window: w.label, used_pct: w.used_pct, projected_pct: w.projected_pct, resets: w.resets });
      }
      const g = groups[s.provider] || (groups[s.provider] = { provider: s.provider, title: PROVIDER_TITLE[s.provider] || s.provider, accounts: [] });
      const missed = (s.extra || {}).failed; // its newest read failed, whatever its state (lib/quota.sh _sub_carry_last)
      g.accounts.push({ who, account: s.account || who, tags, state: (s.extra || {}).state || '', reason: (s.extra || {}).reason || '',
        ...(missed && typeof missed === 'object' ? { read_failed: { why: String(missed.why || ''), read_at: isoOf(epochMs(missed.read_at)) } } : {}),
        at_risk: windows.some((w) => w.at_risk), windows: windows.map(({ len, ...w }) => w) });
    }
    const glist = Object.values(groups).sort((a, b) => {
      const ia = PROVIDER_ORDER.indexOf(a.provider); const ib = PROVIDER_ORDER.indexOf(b.provider);
      return (ia < 0 ? 99 : ia) - (ib < 0 ? 99 : ib) || a.provider.localeCompare(b.provider);
    });
    for (const g of glist) {
      g.who = { orch: g.accounts.some((a) => a.tags.includes('orch')), workers: g.accounts.some((a) => a.tags.includes('workers')) };
    }
    // pay-as-you-go: one row per account (key fingerprint), workspaces merged
    const names = new Set(wss.map((w) => w.name));
    const bal = {};
    for (const b of Array.isArray(q.balances) ? q.balances : []) {
      const k = `${b.provider}|${b.account || `ws:${b.workspace}`}`;
      const r = bal[k] || (bal[k] = { provider: b.provider, workspaces: [], remaining: b.remaining, floor: b.floor, unit: b.unit,
        state: b.state, vetoed: !!b.vetoed });
      if (b.workspace && !r.workspaces.includes(b.workspace)) r.workspaces.push(b.workspace);
    }
    const balances = Object.values(bal)
      .filter((b) => !b.workspaces.length || b.workspaces.some((w) => names.has(w)))
      .map((b) => ({ ...b, workspaces: b.workspaces.sort(), remaining: Number.isFinite(Number(b.remaining)) && b.remaining !== '' ? Number(b.remaining) : null }))
      .sort((a, b) => a.provider.localeCompare(b.provider) || a.workspaces.join().localeCompare(b.workspaces.join()));
    const claude = (groups.claude || { accounts: [] }).accounts;
    const funded = balances.filter((b) => b.remaining !== null && b.remaining > 0 && !b.vetoed);
    return {
      at: new Date(now).toISOString(),
      summary: {
        at_risk: atRisk,
        orch: { serving: claude.filter((a) => a.tags.includes('orch')).length, of: claude.length },
        below_floor: balances.filter((b) => b.vetoed).length,
        funded: Math.round(funded.reduce((n, b) => n + b.remaining, 0) * 100) / 100,
        funded_by: funded.map((b) => `${b.provider} · ${b.workspaces.join(', ')}`),
      },
      groups: glist,
      balances,
      reading: q.reading || null,
      history: ring.length > 1,
    };
  };

  // ---- drive: an orchestrator's room ---------------------------------------
  // The room reads the conversation itself, through the drive core: who is
  // running from `cel agent list --orchestrators` (the one inventory, Herdr and Rex alike;
  // never `cel fleet`, whose cold read is slow under load), the transcript
  // from a per-file offset tailer kept in this process. A poll reads only the
  // bytes written since the last one; a large session is never reparsed. A
  // room nobody has looked at for ten minutes is forgotten, so this costs
  // nothing while nobody watches.
  // every agent with a conversation (lead, lane, core, reviewer): the room reads any of them, not only an orchestrator
  const driveAgents = () => slow('drive:agents', 4000, async () => {
    const out = await run(CEL(), ['agent', 'list', '--all', '--json'], 30000);
    if (out === null) return null;
    try { const j = JSON.parse(out); return Array.isArray(j) ? j : null; } catch { return null; }
  });
  const driveList = () => slow('drive:list', 4000, async () => {
    const out = await run(CEL(), ['agent', 'list', '--orchestrators', '--json'], 20000);
    if (out === null) return null;
    try { const j = JSON.parse(out); return Array.isArray(j) ? j : null; } catch { return null; }
  });
  // loaded on the first room asked for: the dashboard runs without the drive
  // core beside it (tests copy tools/dash alone), and a page nobody opens a
  // room on never needs it
  let core = null;
  const rooms = new Map();
  // a room nobody asked for in ten minutes is dropped by a timer too, so an
  // abandoned tab's tailer and events do not wait for the next ask
  let sweeping = false;
  const roomSweep = (now) => { for (const [k, r] of rooms) if (now - r.asked > ROOM_IDLE_MS) rooms.delete(k); };
  const ROOM_KEEP = 2000;
  const ROOM_IDLE_MS = 600000;
  const MODEL = /"model"\s*:\s*"([^"]{1,120})"/g;
  const roomPush = (r, lines, events) => {
    for (const l of lines) for (const m of l.matchAll(MODEL)) r.model = m[1];
    r.events.push(...events);
    if (r.events.length > ROOM_KEEP) r.events.splice(0, r.events.length - ROOM_KEEP);
  };
  const roomOpen = (o) => {
    const { Tailer, Normaliser, parseLines } = core;
    const r = { session: o.session, runtime: o.runtime || 'omp', tailer: new Tailer(o.session), events: [], model: null, asked: Date.now() };
    const lines = r.tailer.poll();
    const first = parseLines(lines, r.runtime);
    r.norm = new Normaliser(r.runtime);
    for (const e of first) if (e.kind === 'tool') r.norm.calls.set(e.id, e);
    roomPush(r, lines, first);
    return r;
  };
  const driveTail = async (name, since) => {
    const now = Date.now();
    roomSweep(now);
    if (!sweeping) { sweeping = true; setInterval(() => roomSweep(Date.now()), 60000).unref(); }
    const o = ((await driveAgents()) || []).find((x) => x.name === name);
    if (!o) return null;
    if (!core) core = await import('../drive/transcript.mjs');
    let r = rooms.get(name);
    let reset = false;
    // no session file: an orchestrator keeps the room's reset shape, which the classic page reads its status from; any
    // other agent has no conversation for cel to read, so it answers no room (the page says so, not that it is quiet)
    if (!o.session) {
      const orchs = (await driveList()) || [];
      if (!orchs.some((x) => x.name === name)) return null;
      return { orch: name, status: o.status, runtime: o.runtime, workspace: o.workspace, model: null, events: [], last: null, reset: true };
    }
    if (!r || r.session !== o.session) { r = roomOpen(o); rooms.set(name, r); reset = true; }
    else {
      const lines = r.tailer.poll();
      if (r.tailer.reset) { r = roomOpen(o); rooms.set(name, r); reset = true; }
      else roomPush(r, lines, r.norm.push(lines));
    }
    r.asked = now;
    let start = Math.max(0, r.events.length - 400);
    if (since && !reset) {
      let i = -1;
      for (let k = r.events.length - 1; k >= 0; k--) if (r.events[k].id === since) { i = k; break; }
      if (i >= 0) start = i + 1; else reset = true;
    } else if (since) reset = true;
    if (!since) reset = true;
    const last = r.events.length ? r.events[r.events.length - 1].id : null;
    return { orch: name, status: o.status, runtime: o.runtime, workspace: o.workspace, model: r.model,
      events: r.events.slice(start), last, reset };
  };
  const driveReceipt = async (id) => {
    const out = await run(CEL(), ['inbox', 'receipt', id, '--json'], 15000);
    if (out === null) return null;
    try { return JSON.parse(out); } catch { return null; }
  };

  // ---- act ----------------------------------------------------------------
  const NAME = /^[A-Za-z0-9._:-]{1,80}$/;
  const REF = /^[A-Za-z0-9._-]{1,80}\/[A-Za-z0-9._\/-]{1,160}$/;
  // Read the atomic snapshot afresh after either a terminal or dashboard write.
  const afkDir = () => process.env.CEL_AFK_STATE || join(process.env.XDG_DATA_HOME || join(homedir(), '.local/share'), 'cel/afk');
  const awayStatus = () => {
    const dir = afkDir();
    try {
      const state = JSON.parse(readFileSync(join(dir, 'state.json'), 'utf8'));
      // Match afk_state_json even when the deadline passes without a write.
      const expired = state.until_epoch > 0 && state.until_epoch <= Math.floor(Date.now() / 1000);
      if (typeof state.on === 'boolean') return { on: state.on && !expired, since: state.since || null };
    } catch (err) {
      if (err.code === 'ENOENT') return { on: false, since: null };
    }
    return null;
  };
  const act = async (req, res, body) => {
    const { action, target } = body || {};
    // the owner's writes only: a dashboard an agent started refuses every act, as the backlog's and Land all's do
    const mark = agentMarkOf(process.env);
    if (mark) return [403, `this dashboard is an agent's (${mark}): its writes are the owner's, nothing changed`];
    forgetForWrite();
    const args = (body && typeof body.args === 'object' && body.args) || {};
    // mail to a live orchestrator through `cel agent send` - kind
    // owner, from owner, delivered by its inbox hook when the turn ends.
    // Never typed into its pane.
    if (action === 'drive.send') {
      const text = String(args.text || '').trim();
      if (!NAME.test(String(target || '')) || !text || text.length > 4000) return [400, 'drive.send needs an orchestrator and text'];
      const live = ((await driveList()) || []).some((o) => o.name === target);
      if (!live) return [400, 'not a running orchestrator'];
      const got = await celBox(['agent', 'send', String(target), text, '--json'], '', 30000);
      if (got.code !== 0) { const [words, kind] = noAnswer(got, 'cel did not send it'); return [502, words, kind]; }
      const out = got.out;
      // log under a workspace we know, never a name the request made up
      let sent = {}; try { sent = JSON.parse(out); } catch { /* plain id */ }
      const known = (await workspaces()).map((w) => w.name);
      const logWs = [args.ws, sent.workspace].map(String).find((w) => known.includes(w)) || cfg.name;
      logAct(logWs, `dashboard: message to ${target} (drive)`);
      return [200, out.trim()];
    }
    const all = await workspaces();
    const wsName = String(args.ws || cfg.name);
    if (!all.some((w) => w.name === wsName)) return [400, 'unknown workspace'];
    const cel = (argv) => celBox(argv, '', 30000);
    // A mailbox is only one somebody reads. `cel inbox send`
    // will write to any name, so the dashboard checks first: one of the
    // workspace's main agents, a solo lane it has made, a live
    // reviewer of one of its repos - each by its canonical alias, the name the
    // page shows - or root. A typo here would otherwise be a message nobody sees.
    const ws = all.find((w) => w.name === wsName);
    const repos = new Set(ws.repos.map((r) => r.name));
    // THE RUN VIEW'S BOX: one message from the owner to a step's agent, the
    // agent as the RUN RECORD names it (read now, not from a warm answer) and
    // never an address the page sends, and only while that step runs.
    // `cel inbox send`, the text one argument, no shell; never a pane.
    if (action === 'run.mail') {
      if (target !== undefined || args.to !== undefined || args.agent !== undefined) return [400, 'run.mail takes no address: the run record names the step\'s agent'];
      const text = String(args.text || '').trim();
      if (!text || text.length > 4000) return [400, 'run.mail needs text, at most 4000 characters'];
      const product = String(args.product || ''), id = String(args.run || ''), stepId = String(args.step || '');
      if (!WORD.test(product) || !RUN_ID.test(id) || !WORD.test(stepId)) return [400, 'run.mail names a run by its product, id and step'];
      const e = await showRun(ws, product, id, true);
      if (e.failed) return [502, 'cel pipeline run show did not answer', 'refused'];
      if (e.gone) return [404, e.gone];
      const step = ckArr(e.run.steps).find((s) => isObj(s) && s.id === stepId);
      if (!step) return [404, 'the run has no such step'];
      if (!(e.run.status === 'running' && e.run.at === step.id && step.state === 'running')) return [409, `${step.id} is not running, so its agent has no box`];
      if (step.kind !== 'agent' || !isStr(step.agent)) return [409, `${step.id} has no agent to write to`];
      const sent = await celIn(ws, ['inbox', 'send', step.agent, text, '--from', 'owner', '--workspace', wsName, '--kind', 'owner'], 30000);
      if (sent.code !== 0) { const [words, kind] = noAnswer(sent, 'cel did not send the message'); return [502, words, kind]; }
      logAct(wsName, `dashboard: message to ${step.agent} (run ${id}, ${step.id})`);
      return [200, JSON.stringify({ to: step.agent, id: sent.out.trim() })];
    }
    if (action === 'message') {
      const text = String(args.text || '').trim();
      if (!NAME.test(String(target || '')) || !text || text.length > 4000) return [400, 'message needs a target and text'];
      const known = new Set(['root', ...ws.mains.keys(), ...(await laneDirs(ws)).map((l) => l.name),
        ...(await identities([ws])).reviewers.map((r) => r.name), ...((await agents()) || []).filter(isStanding).map((a) => a.name)]);
      if (!known.has(String(target))) return [400, 'unknown recipient'];
      // urgent goes as an escalation so it notifies; an ask is labelled so
      // the recipient knows a reply is wanted
      const kind = args.urgent ? 'escalation' : 'status';
      const body = args.kind === 'ask' ? `[ask] ${text}` : text;
      const sent = await cel(['inbox', 'send', String(target), body, '--from', 'dashboard', '--workspace', wsName, '--kind', kind]);
      if (sent.code !== 0) { const [words, k] = noAnswer(sent, 'cel did not send the message'); return [502, words, k]; }
      logAct(wsName, `dashboard: message to ${target}`);
      return [200, 'ok'];
    }
    // Restart exactly the agent the page named, with the selector
    // `cel agent start` knows it by: a product's main agent by --product, a declared
    // repo's by --repo, the workspace's own by the workspace alone, and a solo
    // lane by its product and --lane. Any other name is refused.
    if (action === 'orch.restart') {
      const name = String(target || '');
      if (!NAME.test(name)) return [400, 'restart needs a target'];
      const main = ws.mains.get(name);
      const lane = main ? null : (await laneDirs(ws)).find((l) => l.name === name);
      const standing = main || lane ? null : ((await agents()) || []).filter(isStanding).find((a) => a.name === name) || null;
      let argv;
      if (main) {
        argv = ['agent', 'start', 'orchestrator', '--workspace', wsName];
        if (main.product) argv.push('--product', main.product);
        else if (main.repo) argv.push('--repo', main.repo);
        argv.push('--restart');
      } else if (lane) argv = ['agent', 'start', 'solo', '--workspace', wsName, '--product', lane.product, '--lane', lane.lane, '--restart'];
      else if (standing && standing.role === 'core') argv = ['agent', 'restart', 'core'];
      else if (standing && standing.role === 'lead' && leadProductOf(standing, ws)) argv = ['agent', 'restart', 'lead', '--product', leadProductOf(standing, ws), '--workspace', wsName];
      else return [400, 'not a main agent, solo lane, lead or core of this workspace'];
      const got = await celBox(argv, '', 120000);
      const ok = got.code === 0;
      forgetAgents();
      if (!ok) { const [words, kind] = noAnswer(got, 'cel did not restart it'); return [502, words, kind]; }
      logAct(wsName, `dashboard: restarted ${name}`);
      return [200, 'ok'];
    }
    if (action === 'serve.stop') {
      if (agentMarkOf(process.env)) return [403, 'Only the owner can stop a server.'];
      if (typeof target !== 'string' || !/^[A-Za-z0-9][A-Za-z0-9_.-]{0,47}$/.test(target)) return [400, 'Invalid server name.'];
      const lists = await Promise.all([serveList('list'), serveList('preview', '--list')]).catch(() => null);
      if (!lists) return [502, 'Could not check the running servers.', 'refused'];
      const row = lists[0].find((s) => s.name === target);
      if (!row) return [400, 'Not a registered server.'];
      if (row.started_at !== args.started_at || (row.permanent === true && args.permanent !== true)) return [400, 'This server changed. Check the list again.'];
      const pr = lists[1].find((p) => p.name === target);
      const argv = pr ? ['serve', 'preview', `${pr.repo}#${pr.pr}`, '--stop', ...(pr.qa ? ['--qa', pr.qa] : [])] : ['serve', 'stop', target];
      const got = await cel(argv);
      if (got.code !== 0) { const [words, kind] = noAnswer(got, 'Could not stop this server.'); return [502, words, kind]; }
      logAct(wsName, `dashboard: stopped ${target}`);
      return [200, 'Stopped'];
    }
    // a reviewer's stop is cel's own retirement of that PR's reviewer: cel stops no other agent by name
    // (an orchestrator, lane, lead or core stops with its workspace, cel ws down), so the page offers no Stop for them
    if (action === 'agent.stop') {
      const name = String(target || '');
      if (!NAME.test(name)) return [400, 'stop needs a target'];
      const r = (await identities([ws])).reviewers.find((x) => x.name === name);
      if (!r) return [400, 'cel stops only a PR reviewer of this workspace'];
      const argv = ['agent', 'stop', 'reviewer', `${r.repo}#${r.pr}`];
      if (r.kind === 'qa') argv.push('--qa', r.focus);
      else if (r.focus) argv.push('--focus', r.focus);
      argv.push('--workspace', wsName);
      const sent = await celIn(ws, argv, 120000);
      forgetAgents();
      if (sent.code !== 0) { const [words, kind] = noAnswer(sent, 'cel did not stop the reviewer'); return [502, words, kind]; }
      logAct(wsName, `dashboard: stopped reviewer ${name}`);
      return [200, sent.out.trim() || 'ok'];
    }
    if (action === 'afk.on' || action === 'afk.off') {
      if (agentMarkOf(process.env)) return [403, 'Only the owner can change away mode.'];
      const argv = ['afk', action === 'afk.on' ? 'on' : 'off'];
      if (action === 'afk.on' && args.until) {
        if (!/^[A-Za-z0-9:+.\- TZ]{1,40}$/.test(String(args.until))) return [400, 'bad until'];
        argv.push('--until', String(args.until));
      }
      const got = await cel(argv);
      if (got.code !== 0) { const [words, kind] = noAnswer(got, 'cel did not change away mode'); return [502, words, kind]; }
      logAct(wsName, `dashboard: AFK ${action === 'afk.on' ? 'on' : 'off'}`);
      return [200, 'ok'];
    }
    if (action === 'seen') { markSeen(req, res); return [200, 'ok']; }
    const sm = /^stuck\.([a-z_]+)$/.exec(String(action || ''));
    if (sm && STUCK[sm[1]]) {
      if (!REF.test(String(target || ''))) return [400, 'stuck fix needs a repo/branch target'];
      const repo = String(target).split('/')[0];
      if (!repos.has(repo)) return [400, 'unknown repo'];
      const msg = `stuck: ${target} ${STUCK[sm[1]]} (from the dashboard)`;
      const sent = await cel(['inbox', 'send', `${repo}-orch`, msg, '--from', 'dashboard', '--workspace', wsName, '--kind', 'status']);
      if (sent.code !== 0) { const [words, kind] = noAnswer(sent, 'cel did not send the message'); return [502, words, kind]; }
      logAct(wsName, `dashboard: ${sm[1]} on ${target} sent to ${repo}-orch`);
      return [200, 'ok'];
    }
    return [400, 'unknown action'];
  };

  // The Hosts & spend screen's feed (hosts.mjs): the sandboxes and the week per host, cached as one
  // feed (a slow one: each refresh runs `cel pipeline run show` for the week's runs). The box's own
  // figures are read again on each ask (box-facts.mjs).
  const hostsOf = createHosts({ sources: {
    sandboxList: async () => { const v = jsonOf(await celBox(['sandbox', 'list'], '', 60000)); return Array.isArray(v) ? v : null; },
    ceiling: async () => { const out = await run('yq', ['-r', '.sandbox.monthly_ceiling_usd // ""', process.env.CEL_CONFIG_FILE || join(process.env.XDG_DATA_HOME || join(homedir(), '.local/share'), 'cel/config.yaml')], 8000); return out !== null && out.trim() !== '' && Number.isFinite(Number(out)) ? Number(out) : null; },
    runs: async () => (await runsFeed(await workspaces())).runs,
    show: async (r) => { const ws = (await workspaces()).find((w) => w.name === r.ws); return ws ? jsonOf(await celIn(ws, ['pipeline', 'run', 'show', r.product, r.id, '--json'])) : null; },
  } });
  // The box card's agent count (hosts.mjs createAgentCount): every workspace's mains, lanes and reviewers, as
  // home counts them, with the time the roster itself was last read well. The roster is slow on this box, so it is
  // read behind the feed. Its cache answers an empty list until a read has succeeded and the last good list after
  // a failure, so the count and its age come from that cache's own record: none yet is no count (never zero), and
  // a failing roster keeps the old time rather than looking fresh.
  const agentCount = createAgentCount({ read: async () => {
    await agents();
    const e = cache && cache.agents;
    if (!e || e.v === undefined || !e.good) return null;
    const id = await identities(await workspaces());
    return { count: id.mains.length + id.lanes.length + id.reviewers.length, at: e.good };
  } });
  // THE OPEN PRS AS CARDS (pulls.mjs): home's own rows, with each head's risk call, explanation and visuals from the
  // checkpoint records, and the backlog item that lists the PR. Every read is one the Home and Backlog screens already
  // make (the same slow keys), so the cards add no forge read.
  // one command's answer with its standard input, as the command reads it (the batch preview's item list)
  const runWithInput = (cmd, args, input, timeout) => new Promise((resolve, reject) => {
    const child = execFile(cmd, args, { timeout, maxBuffer: 64 * 1024 * 1024 }, (err, out) => (err ? reject(err) : resolve(out)));
    child.stdin.end(input);
  });
  const pullCards = createPulls({
    workspaces,
    homeOf: (wss) => slow(`pulls:home:${wsKey(wss)}`, 3000, () => home(wss, false)),
    checkpointOf: (wss) => checkpointFeed(wss),
    backlogOf: (wss) => backlogFeed(wss, FAST_WAIT()),
    listedOf: (kind, wss, days) => listedInfo(kind, wss, days, true),
    withheldPr,
    // A legacy call can need the original head label as well as the forge's ref.
    branchOf: (ws, repo, number) => run(CEL(), ['pr', 'view', `${repo}#${number}`, '--json', '--workspace', ws.name], 20000).then((out) => JSON.parse(out || '{}')),
    stateFile: join(STATE_DIR, 'dash-pr-branches.json'),
    // THE RISK PREVIEW OF THE OPEN PRS: one repo's items as cel checkpoint preview reads them (the local checkout, one fetch),
    // answered as JSON keyed by PR number; a failed batch is a rejection, and a PR the forge cannot give is an error for it alone
    batchOf: (wsName, repo, items) => runWithInput(CEL(), ['checkpoint', 'preview', repo, '--workspace', wsName, '--json'], JSON.stringify(items), 180000)
      .then((out) => JSON.parse(String(out || 'null'))),
    previewFile: join(STATE_DIR, 'dash-pr-previews.json'),
  });

  // one feed's answer as { v, t }: `since` is per browser (its cookie and
  // ?at), so it is built fresh from the cached activity and stuck lists; every
  // other feed is cached whole per (feed, query)
  const FEED_NAMES = new Set(['since', 'news', 'activity', 'stuck', 'lanes', 'load', 'merges', 'cycle', 'heat', 'usage', 'fleet', 'services', 'teams', 'home', 'decisions', 'checkpoint', 'backlog', 'pulls', 'runs', 'pipelines', 'hosts']);
  const answer = async (name, req, url, wss, peek = false) => {
    if (name === 'since') {
      const v = await since(req, url, wss, peek === 'now' ? 'now' : false);
      if (!v) return null;
      return { v, at: Date.now() };
    }
    if (name === 'news') return { v: await news(req, url, wss), at: Date.now() };
    // The cache key is built only from the parameters the feed reads, each
    // clamped as the feed clamps it, and the feed computes from that same
    // normalised query - so the map stays bounded whatever a client sends.
    const n = (k, d, lo, hi) => Math.min(hi, Math.max(lo, Math.floor(Number(url.searchParams.get(k)) || d)));
    const q = new URLSearchParams();
    if (name === 'lanes') { const r = url.searchParams.get('range'); q.set('range', !r || r === 'today' ? 'today' : r === '3d' ? '3d' : '7d'); }
    if (name === 'load') q.set('hours', n('hours', 24, 1, 24 * 14));
    if (name === 'merges') q.set('days', n('days', 14, 1, 90));
    if (name === 'cycle') q.set('days', n('days', 30, 1, 365));
    if (name === 'heat') q.set('days', n('days', 28, 1, 365));
    if (name === 'home' && filterOf(url) === 'all') q.set('all', '1');
    if (name === 'pulls') {
      const st = url.searchParams.get('state');
      q.set('state', st === 'merged' || st === 'closed' ? st : 'open');
      if (q.get('state') !== 'open') q.set('days', String(n('days', 30, 1, 365)));
    }
    checkPrs();
    const key = `${name}:${wsKey(wss)}?${q}`;
    const raw = url;
    url = new URL(`http://localhost/?${q}`);
    switch (name) {
      case 'activity': {
        const limit = Math.min(500, Math.max(1, Number(raw.searchParams.get('limit')) || 50));
        const before = iso(raw.searchParams.get('before'));
        const a = await feed(`activity:${wsKey(wss)}`, () => activity(wss), peek);
        if (!a) return null;
        let items = a.v;
        if (before) items = items.filter((i) => i.ts < before);
        return { v: { items: items.slice(0, limit).map(({ sub, ...i }) => i) }, at: a.at };
      }
      case 'stuck': { const st = await feed(`stuck:${wsKey(wss)}`, () => stuck(wss), peek); return st && { v: { items: st.v }, at: st.at }; }
      case 'lanes': return feed(key, () => lanes(url, wss), peek);
      case 'load': return feed(key, () => load(url), peek);
      case 'merges': return feed(key, () => merges(url, wss), peek);
      case 'cycle': return feed(key, () => cycle(url, wss), peek);
      case 'heat': return feed(key, () => heat(url, wss), peek);
      case 'usage': return feed(key, () => usage(wss), peek);
      case 'fleet': return feed(key, () => fleet(wss), peek);
      // Not a `feed`: home names its own failed and pending reads, so one gh
      // failure elsewhere must not hold its next answer back as degraded.
      case 'home': {
        const v = await slow(`homefeed:${key}`, 3000, () => home(wss, q.has('all')));
        const away = awayStatus();
        return v && { v: { ...v, away }, at: Date.parse(v.at) };
      }
      // cel decide list reads each workspace's inbox mailbox (lib/decide.sh): kept while the inbox and the checkpoint records are
      // unchanged and its read is current for them (decisionsFresh), and 30 seconds otherwise: the net for what no file shows
      case 'decisions': return { v: await sharedOf(`decisions-${filterOf(raw) === 'all'}`, wss, 10000, decisionFiles, () => decisionsFeed(wss, filterOf(raw) === 'all'), { fresh: () => decisionsFresh() && !ckBehind.size, kept: DECISIONS_KEPT(), whole: riskRead }), at: Date.now() };
      // the files themselves, read each ask (store.mjs keeps them parsed); the
      // gate is gate.py's, kept while no record changes
      case 'checkpoint': return { v: riskFirst(await checkpointWhole(wss)), at: Date.now() };
      // each workspace's `cel backlog list`: kept while its files are unchanged on the file backend (15 s on any other)
      case 'backlog': return { v: await sharedOf('backlog', wss, 15000, productBacklogFiles, () => backlogFeed(wss), { env: 'CEL_DASH_BACKLOG_TTL_MS', fresh: backlogFresh, keyed: (wss) => wss.every(fileBacked), whole: (v) => !v.unreadable.length }), at: Date.now() };
      // the Hosts & spend screen: the sandboxes and the week per host (one cached feed); the box's figures as they are now
      case 'hosts': {
        // each part is kept on its own: its last good answer, or at a cold start the saved copy with its time (kept's
        // savedAs), and a part still being read is named in `loading`. So the sandboxes never wait for the week's runs,
        // and neither waits for the other. Nothing here waits: kept starts a read behind the answer it has.
        const sb = kept('hosts:sandboxes', { ttlMs: 30000, fn: () => hostsOf.sandboxes(), savedAs: { kind: 'hosts', key: 'sandboxes' } });
        const wk = kept('hosts:week', { ttlMs: 30000, fn: () => hostsOf.week(), savedAs: { kind: 'hosts', key: 'week' } });
        const box = { ...(cfg.previewBox ?? boxFacts()), agents: agentCount() };
        const has = (e) => e.v !== undefined;
        const when = (e) => (has(e) && e.at ? new Date(e.at).toISOString() : null);
        return {
          v: {
            at: new Date().toISOString(), box,
            sandboxes: has(sb) ? sb.v : null, sandboxes_at: when(sb),
            week: has(wk) ? wk.v : null, week_at: when(wk),
            // a part with no value and a failed read is not still being read: it is said as not read
            loading: [...(has(sb) || sb.failing ? [] : ['sandboxes']), ...(has(wk) || wk.failing ? [] : ['week'])],
          },
          at: Date.now(),
        };
      }
      // the open PRs as cards (pulls.mjs): each head's review, checks and merge state, its risk call, explanation and visuals, and its backlog item
      case 'pulls': return feed(key, () => pullCards.feed(wss, { state: q.get('state'), days: Number(q.get('days')) || 30 }), peek);
      // Runs include pipeline metadata; each inner read has its own probe.
      case 'runs': return { v: await sharedOf('runs', wss, 10000, runsFiles, () => runsFeed(wss), { env: 'CEL_DASH_RUNS_TTL_MS', fresh: runsFresh, keyed: (ws) => !ws.some(runningRound) }), at: Date.now() };
      // The same pipeline validation is shared by both screens.
      case 'pipelines': return { v: await sharedOf('pipelines', wss, 15000, pipelineFilesOf, () => pipelinesFeed(wss), { fresh: pipelinesFresh }), at: Date.now() };
      case 'teams': return feed(key, () => teams(wss), peek);
      default: return feed(key, () => services(wss), peek);
    }
  };
  // FIRST PAINT WITHOUT WAITING: every card's feed, with the query the page
  // asks it with, in one answer - warm values as they are, so a reload draws
  // at once and the live refresh updates it
  const PAGE_QUERY = { activity: 'limit=30', merges: 'days=14', load: 'hours=24', lanes: 'range=today' };
  const SNAP_FEEDS = ['fleet', 'services', 'since', 'activity', 'stuck', 'lanes', 'load', 'merges', 'cycle', 'heat', 'usage', 'teams'];
  const pageUrl = (n, url) => {
    const u = new URL(`http://localhost/api/v2/${n}?${PAGE_QUERY[n] || ''}`);
    if (url.searchParams.get('ws')) u.searchParams.set('ws', url.searchParams.get('ws'));
    return u;
  };
  // The snapshot of one ws filter: `now` takes each feed as it is - one with
  // no value yet is `missing` - and otherwise each is awaited.
  const assemble = async (req, url, wss, now) => {
    const feedsOut = {};
    await Promise.all(SNAP_FEEDS.map(async (n) => {
      let r = null;
      try { r = await answer(n, req, pageUrl(n, url), wss, now ? 'now' : true); } catch { /* the live refresh reports it */ }
      if (r) feedsOut[n] = { v: r.v, at: new Date(r.at).toISOString() };
    }));
    return { snap: { at: new Date().toISOString(), feeds: feedsOut }, missing: SNAP_FEEDS.filter((n) => !feedsOut[n]) };
  };
  // A whole snapshot is saved for the next restart (saved.mjs: at most once
  // a minute unless `force`, and never over one built with fewer upstream
  // reads failing) - all but `since`: that card is "since THIS browser last
  // looked", read from the asker's own cookie, so one browser's answer is
  // never kept to be shown to another; a stale answer says it is loading.
  const keep = (filter, r, force = false) => {
    if (r.missing.length) return;
    const { since, ...feeds } = r.snap.feeds;
    saved.write('snapshot', filter, { ...r.snap, feeds }, Date.parse(r.snap.at), { force, failed: [...failing].sort() });
  };
  // A COLD START - this filter not yet answered whole since the server
  // started - never waits on the slow feeds (gh PR lists, merged counts, `cel
  // quota`, `cel pr approvals`): the snapshot is the last good one saved
  // before the restart, `stale: true` and `as_of` its time, while a build
  // runs behind it; with none saved, the feeds that answer within
  // CEL_DASH_SNAPSHOT_FAST_MS (default 1 s) - the roster, load, teams,
  // services - and the rest named in `loading`. The page's own feed polls
  // pick up the build as each feed lands. Once a filter has been answered
  // whole, the file is never served again: what an act changed is read live.
  // (`stale` here; /api/state, whose `stale` already lists stale worktrees,
  // marks its saved answer `saved: true` - both carry `as_of`.)
  const FAST_FEEDS = ['load', 'teams', 'services'];
  // how long an answer waits for a new read when it holds the one from before
  const HELD_WAIT = () => Math.min(FAST_WAIT(), Number(process.env.CEL_DASH_HELD_WAIT_MS) || 150);
  const FAST_WAIT = () => Number(process.env.CEL_DASH_SNAPSHOT_FAST_MS) || 1000;
  const whole = new Set();
  const builds = new Map();
  // filter -> when a page last asked for it: what a warm save rebuilds, while
  // a page is open
  const snapAsk = new Map();
  // Check a saved snapshot against the same registry read as workspaces.
  const stillRegistered = async (filter) => filter === 'all' || !!(await registryRows())?.some((w) => w.name === filter);
  const build = (req, url, filter) => {
    if (builds.has(filter)) return builds.get(filter);
    const p = (async () => {
      const wss = await scope(url);
      if (!wss) return;
      const r = await assemble(req, url, wss, false);
      if (!r.missing.length) whole.add(filter);
      // the first build after a start is written at once
      keep(filter, r, true);
    })().catch(() => {}).finally(() => builds.delete(filter));
    builds.set(filter, p);
    return p;
  };
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms).unref());
  // the snapshot, or null for a filter that names no workspace
  const snapshot = async (req, url) => {
    const filter = filterOf(url);
    snapAsk.set(filter, Date.now());
    let wss = scopeNow(url);
    if (wss === null) return null;
    if (whole.has(filter)) {
      if (!wss) wss = await scope(url);
      if (!wss) return null;
      const r = await assemble(req, url, wss, false);
      keep(filter, r);
      return r.snap;
    }
    if (wss) {
      // every feed already warm (a page polled them): that is whole
      const r = await assemble(req, url, wss, true);
      if (!r.missing.length) {
        whole.add(filter);
        keep(filter, r);
        return r.snap;
      }
    }
    const s = (await stillRegistered(filter)) ? saved.read('snapshot', filter) : null;
    if (s) {
      build(req, url, filter);
      const { since, ...feeds } = s.v.feeds || {};
      return { ...s.v, feeds, stale: true, as_of: s.at, loading: ['since'] };
    }
    if (!wss) wss = await scope(url);
    if (!wss) return null;
    // nothing saved: the roster (who is running, without the PR list) and
    // the quick feeds, as far as they get within the wait - read before the
    // build starts, so its gh and `cel` runs do not crowd them out
    let roster = null;
    const fast = Promise.all([
      identities(wss).then((id) => { roster = { ...fleetOf(id, [], new Map()), loading: ['prs'] }; }, () => {}),
      ...FAST_FEEDS.map((n) => answer(n, req, pageUrl(n, url), wss, true).catch(() => null)),
    ]);
    await Promise.race([fast, sleep(FAST_WAIT())]);
    build(req, url, filter);
    const r = await assemble(req, url, wss, true);
    // still loading: every feed not read yet - the fleet too while only its
    // roster stands in for it
    if (!r.missing.length) return r.snap;
    if (!r.snap.feeds.fleet && roster) r.snap.feeds.fleet = { v: roster, at: new Date().toISOString() };
    return { ...r.snap, loading: r.missing };
  };
  // A warm save, after each keep-warm pass: the snapshot a page would load
  // now, written at most once a minute per filter, and only while a page is
  // polling it - so a restart's stale paint is at most that old.
  const saveWarm = async () => {
    for (const [filter, at] of snapAsk) {
      if (Date.now() - at > (Number(process.env.CEL_DASH_FEED_KEEP_WARM_MS) || 60000)) { snapAsk.delete(filter); continue; }
      if (!whole.has(filter) || !saved.due('snapshot', filter)) continue;
      const url = new URL(`http://localhost/?ws=${encodeURIComponent(filter)}`);
      const wss = scopeNow(url);
      if (!wss) continue;
      keep(filter, await assemble({ headers: {} }, url, wss, true));
    }
  };

  // ---- settings (tools/dash/app's Settings screen) ---------------------------
  // Every setting cel reads, as `cel settings list --json` gives it, and a change as
  // `cel settings set <key> <value> --json` (with --check for Check). NOTHING HERE READS
  // OR WRITES A CONFIG FILE: cel reads them, validates a value and writes it, and says
  // why it refuses in its own words. Secrets reach this server as set or not set only.
  // A save is the owner's: the POST carries the dashboard's control token, and a
  // dashboard an agent started refuses it (the same mark Land all approved checks).
  const SETTING_KEY = /^[A-Za-z0-9_.\[\]/-]{1,120}$/;
  const SETTINGS_TTL = () => Number(process.env.CEL_DASH_SETTINGS_TTL_MS) || 5000;
  let settingsKept = null;
  let settingsGen = 0;
  const settingsCel = (args) => new Promise((done) => {
    execFile(CEL(), ['settings', ...args], { timeout: 45000, maxBuffer: 16 * 1024 * 1024 }, (err, out, stderr) =>
      done({ code: codeOf(err), out: String(out || ''), err: String(stderr || ''), notRun: notRun(err) }));
  });
  // ONE READ AT A TIME: concurrent asks share the read in flight, and a read that failed is kept for a few
  // seconds, so a page polling a broken cel (or many tabs) never starts a full `cel settings list` each.
  let settingsFlight = null;
  const SETTINGS_FAIL_TTL = () => Number(process.env.CEL_DASH_SETTINGS_FAIL_TTL_MS) || 5000;
  const settingsRead = async () => {
    const r = await settingsCel(['list', '--json']);
    let v = null;
    try { v = JSON.parse(r.out); } catch { /* answered below */ }
    if (r.code !== 0 || !isObj(v) || !Array.isArray(v.keys)) {
      return { ok: false, v: { keys: [], workspaces: [], unused: [], box_config: null,
        error: errorLine(r.err) || 'cel settings list did not answer' } };
    }
    return { ok: true, v: { keys: v.keys.filter(isObj), workspaces: Array.isArray(v.workspaces) ? v.workspaces.filter(isObj) : [],
      unused: Array.isArray(v.unused) ? v.unused.filter(isObj) : [], box_config: typeof v.box_config === 'string' ? v.box_config : null, error: null } };
  };
  const settingsFeed = async () => {
    if (settingsKept && Date.now() - settingsKept.at < (settingsKept.failed ? SETTINGS_FAIL_TTL() : SETTINGS_TTL())) return settingsKept.v;
    if (!settingsFlight) {
      const gen = settingsGen;
      const mine = settingsRead().then((r) => {
        // a save that ran while this read was in flight made it stale: it is served to those waiting, not kept
        if (gen === settingsGen) settingsKept = { at: Date.now(), v: r.v, failed: !r.ok };
        return r.v;
      }).finally(() => { if (settingsFlight === mine) settingsFlight = null; });
      settingsFlight = mine;
    }
    return settingsFlight;
  };
  // [status, answer]: cel's JSON answer passed through; a refusal is cel's own words
  const settingsWrite = async (body, check) => {
    if (!isObj(body) || typeof body.key !== 'string' || !SETTING_KEY.test(body.key)
      || !(typeof body.value === 'string' || typeof body.value === 'number' || typeof body.value === 'boolean')) {
      return [400, { ok: false, message: 'a change is one setting name and one value' }];
    }
    const value = String(body.value);
    if (value.length > 200 || /[\n\r\0]/.test(value) || value.startsWith('-')) return [400, { ok: false, key: body.key, message: 'that value is not one cel takes; nothing written' }];
    // the other changes saved together, as assumptions for cel's rules that span keys
    const assume = [];
    if (body.assume !== undefined && body.assume !== null) {
      const ok = isObj(body.assume) && Object.keys(body.assume).length <= 16 && Object.entries(body.assume)
        .every(([k, v]) => SETTING_KEY.test(k) && /^[0-9]{1,9}$/.test(String(v)));
      if (!ok) return [400, { ok: false, key: body.key, message: 'the other changes are setting names with whole numbers' }];
      for (const [k, v] of Object.entries(body.assume)) assume.push('--assume', `${k}=${v}`);
    }
    const r = await settingsCel(['set', body.key, value, ...assume, '--json', ...(check ? ['--check'] : [])]);
    let v = null;
    try { v = JSON.parse(r.out); } catch { /* said below */ }
    if (!check) { settingsKept = null; settingsFlight = null; settingsGen++; }
    if (isObj(v) && typeof v.ok === 'boolean') return [v.ok ? 200 : 409, v];
    const [words, kind] = noAnswer(r, check ? 'cel settings did not answer; nothing written' : 'cel settings did not answer - the change may or may not have been written; look before saving again');
    return [502, { ok: false, key: body.key, message: words }, kind];
  };

  // ---- subagent models (tools/dash/app's Subagent models screen) --------------
  // The task classes and their models as `cel subagents list --json` gives them, and a change as
  // `cel subagents set <class> <model> [--ws <ws>] --json` (--check for Check). NOTHING HERE READS
  // OR WRITES THE BOX CONFIG: cel validates a model against the workspace's pool and writes it, and
  // refuses in its own words. A save is the owner's: the POST carries the dashboard's control token,
  // and a dashboard an agent started refuses it.
  const SUB_CLASS = /^[a-z][a-z0-9-]{0,30}$/;
  const SUB_MODEL = /^claude-[a-z0-9.-]{1,60}(:[a-z]{1,12})?$/;
  const subCel = (args) => new Promise((done) => {
    execFile(CEL(), ['subagents', ...args], { timeout: 45000, maxBuffer: 4 * 1024 * 1024 }, (err, out, stderr) =>
      done({ code: codeOf(err), out: String(out || ''), err: String(stderr || ''), notRun: notRun(err) }));
  });
  const subFeed = async () => {
    const [l, sp] = await Promise.all([subCel(['list', '--json']), subCel(['spend', '--json'])]);
    let v = null; let spend = null;
    try { v = JSON.parse(l.out); } catch { /* said below */ }
    try { spend = JSON.parse(sp.out); } catch { /* none */ }
    if (l.code !== 0 || !isObj(v) || !Array.isArray(v.classes)) {
      return { classes: [], default: {}, workspaces: [], spend: null, error: errorLine(l.err) || 'cel subagents list did not answer' };
    }
    return { classes: v.classes.filter(isObj), default: isObj(v.default) ? v.default : {}, workspaces: Array.isArray(v.workspaces) ? v.workspaces.filter(isObj) : [],
      spend: isObj(spend) && typeof spend.message === 'string' ? { attributable: spend.attributable === true, message: spend.message } : null, error: null };
  };
  const subWrite = async (body, check) => {
    // an empty model takes the class's model back out (cel subagents unset); anything else is set
    const unset = isObj(body) && (body.model === '' || body.model === null);
    if (!isObj(body) || typeof body.class !== 'string' || !SUB_CLASS.test(body.class) || !(unset || (typeof body.model === 'string' && SUB_MODEL.test(body.model)))
      || (body.ws !== undefined && body.ws !== null && (typeof body.ws !== 'string' || !SKILL_WS.test(body.ws)))) {
      return [400, { ok: false, message: 'a change is a task class, a Claude model (or none, to remove it), and optionally a workspace' }];
    }
    const where = body.ws ? ['--ws', body.ws] : [];
    const r = await subCel(unset
      ? ['unset', body.class, ...where, '--json', ...(check ? ['--check'] : [])]
      : ['set', body.class, body.model, ...where, '--json', ...(check ? ['--check'] : [])]);
    let v = null;
    try { v = JSON.parse(r.out); } catch { /* said below */ }
    if (isObj(v) && typeof v.ok === 'boolean') return [v.ok ? 200 : 409, v];
    const [words, kind] = noAnswer(r, check ? 'cel subagents did not answer; nothing written' : 'cel subagents did not answer - the change may or may not have been written; look before saving again');
    return [502, { ok: false, message: words }, kind];
  };

  // ---- bots (tools/dash/app's Bots page, under Settings > Agents & models) ----
  // The declared bots as `cel bot list --json` gives them, and each bot's own folder read by tools/bots/store.mjs's
  // readStore, which writes nothing. One read answers both and is kept while nothing it reads moves (the declarations
  // folder, the state folder, and each bot's state and reports: stat only, see slow). The next run and today's spend are
  // worked out per ask from what that read holds, so the page is right at the hour without re-reading. A change is cel's
  // own verb - enable, disable, run - the owner's, after the same mark check as every write here, and the read is made
  // again at once after one.
  const BOT_ID = /^[a-z][a-z0-9-]{0,39}$/;
  const BOT_REPORT = /^(\d{4}-\d{2}-\d{2})T(\d{2})-(\d{2})-(\d{2})-(\d{3})Z\.md$/;
  const BOT_RUN_MS = 900000;
  const BOT_TEXT_MAX = 20000;
  const botCel = (args, timeout = 60000) => new Promise((done) => {
    execFile(CEL(), ['bot', ...args], { timeout, maxBuffer: 4 * 1024 * 1024 }, (err, out, stderr) =>
      done({ code: codeOf(err), out: String(out || ''), err: String(stderr || ''), notRun: notRun(err) }));
  });
  const botLastLine = (text) => String(text || '').trim().split('\n').filter(Boolean).pop() || '';
  // a report's file name is its time, as the store writes it (2026-12-21T09-00-00-000Z.md)
  const reportAt = (name) => {
    const m = BOT_REPORT.exec(name);
    return m ? `${m[1]}T${m[2]}:${m[3]}:${m[4]}.${m[5]}Z` : null;
  };
  const botsTtl = () => keyedTtl([botsDir(), stateDir()], 15000, 'CEL_DASH_BOTS_TTL_MS');
  // what the read depends on, as of its last answer: the declarations folder and its files, the state folder, and each
  // bot's state file and reports folder (an added, changed or run bot moves one of them)
  const botsStamp = () => {
    const dir = botsDir();
    const root = stateDir();
    const raw = flights['bots:read']?.v;
    const ids = raw ? raw.rows.map((r) => r.id).filter((id) => typeof id === 'string') : [];
    return stampOf([dir, root, ...listOf(dir, /\.ya?ml$/), ...ids.flatMap((id) => [join(root, id, 'state.json'), join(root, id, 'reports')])]);
  };
  // one read: the declared rows, and each bot's folder (its state, its report names, and the newest report's text). null when
  // cel did not answer, which is never kept in place of the last good answer
  const botsRaw = async () => {
    const r = await botCel(['list', '--json']);
    let rows = null;
    try { const v = JSON.parse(r.out); if (Array.isArray(v)) rows = v.filter(isObj); } catch { /* not answered */ }
    if (rows === null) return null;
    const root = stateDir();
    const stores = {};
    for (const row of rows) {
      if (typeof row.id !== 'string' || !BOT_ID.test(row.id)) continue;
      try {
        const got = readStore(root, row.id);
        const reports = got ? got.reports : [];
        const latest = reports.length ? readFileSync(join(root, row.id, 'reports', reports[0]), 'utf8') : null;
        stores[row.id] = { state: got ? got.state : { stopped: false, days: {}, runs: [] }, reports, latest, error: null };
      } catch (e) {
        stores[row.id] = { state: null, reports: [], latest: null, error: String(e.message || e) };
      }
    }
    return { rows, stores };
  };
  const botsRead = () => slow('bots:read', botsTtl(), botsRaw, botsStamp);
  // the shipped templates (`cel bot templates --json`), read like the declarations: kept while the templates folder stands
  // still, and a failed read is null, never kept in place of the last good answer. A template a bot already declares is
  // dropped by the feed, not here, so an Add of one is cel's refusal to give.
  const BOT_TEMPLATES = join(CEL_ROOT, 'templates/bots');
  const botTemplatesRaw = async () => {
    const r = await botCel(['templates', '--json']);
    let rows = null;
    try { const v = JSON.parse(r.out); if (Array.isArray(v)) rows = v.filter(isObj); } catch { /* not answered */ }
    return rows === null ? null : { rows };
  };
  const botTemplatesRead = () => slow('bots:templates', keyedTtl([BOT_TEMPLATES], 15000, 'CEL_DASH_BOTS_TTL_MS'), botTemplatesRaw,
    () => stampOf([BOT_TEMPLATES, ...listOf(BOT_TEMPLATES, /\.ya?ml$/)]));
  const templateRow = (row) => {
    const id = typeof row.id === 'string' ? row.id : null;
    const file = typeof row.file === 'string' ? basename(row.file) : null;
    if (row.valid !== true || id === null) {
      return { id, file, valid: false, error: `not valid: cel bot validate ${file ?? ''} names the field`.trim(), about: null,
        scope: null, run: null, may: null, outside: [], cap: null };
    }
    return { id, file, valid: true, error: null, about: typeof row.about === 'string' ? row.about : null, scope: row.scope,
      run: row.run, may: row.may, outside: Array.isArray(row.outside) ? row.outside : [], cap: row.cap };
  };
  const runRow = (r) => ({ at: r.at ?? null, ended: r.ended ?? null, trigger: r.trigger ?? null, outcome: r.outcome ?? null,
    spent: Number(r.spent) || 0, said: r.said ?? null, findings: Number.isFinite(r.findings) ? r.findings : null });
  const reportHead = (name, text) => ({ name, at: reportAt(name),
    head: String(text ?? '').split('\n').map((l) => l.trim()).find(Boolean)?.slice(0, 200) ?? '' });
  const NO_NEXT = { at: null, waits_for: null };
  const botRow = (row, stores, now) => {
    const id = typeof row.id === 'string' ? row.id : null;
    const file = typeof row.file === 'string' ? row.file : null;
    const day = dayOf(now);
    if (row.valid !== true || id === null) {
      return { id, file, valid: false, state: 'invalid', error: `not valid: cel bot validate ${file ?? ''} names the field`.trim(), about: null,
        enabled: false, stopped: false, scope: null, run: null, next: NO_NEXT, may: null, outside: [], cap: null, spent_today: null, day, workspace_known: null,
        last_run: null, latest_report: null, reports_count: 0 };
    }
    // cel's registry names the bot's workspace or it does not (null: cel did not say); a bot whose workspace it does not know cannot run
    const workspace_known = row.workspace_known === true ? true : row.workspace_known === false ? false : null;
    const base = { id, file, valid: true, about: typeof row.about === 'string' ? row.about : null, enabled: row.enabled === true,
      scope: row.scope, run: row.run, may: row.may, outside: Array.isArray(row.outside) ? row.outside : [], cap: row.cap, day, workspace_known };
    const st = stores[id];
    if (!st || !st.state) {
      return { ...base, stopped: false, state: 'unreadable', error: st?.error ?? 'its folder was not read', spent_today: null, last_run: null,
        latest_report: null, next: NO_NEXT, reports_count: 0 };
    }
    const runs = Array.isArray(st.state.runs) ? st.state.runs : [];
    const stopped = st.state.stopped === true;
    const spent = Number(st.state.days?.[day]?.spent) || 0;
    const word = !base.enabled ? 'off' : stopped ? 'stopped' : spent >= Number(row.cap?.per_day_usd) ? 'daily cap' : 'on';
    let next = NO_NEXT;
    if (word === 'on' && base.workspace_known !== false) {
      const n = nextOf({ bot: { run: row.run }, state: { runs }, now });
      next = { at: n.at ? new Date(n.at).toISOString() : null, waits_for: n.waitsFor ?? null };
    }
    const last = runs.length ? runs[runs.length - 1] : null;
    return { ...base, stopped, state: word, error: null, spent_today: spent, last_run: last ? runRow(last) : null,
      latest_report: st.reports.length ? reportHead(st.reports[0], st.latest) : null, next, reports_count: st.reports.length };
  };
  // the feed: the declared bots, and the shipped templates not yet declared (a template a bot declares shows once, as the bot).
  // A failed templates read is `unavailable` with no templates, never an empty list passed off as none.
  const botsFeed = async () => {
    const now = Date.now();
    // the gateway pools as the Accounts page reads them: a bot starts only once they are applied, so the page says so before one is switched on
    const [raw, tpl, accounts] = await Promise.all([botsRead(), botTemplatesRead(), accountsFeed().catch(() => null)]);
    const declared = new Set(raw ? raw.rows.map((r) => r.id).filter((id) => typeof id === 'string') : []);
    const templates = tpl ? tpl.rows.map(templateRow).filter((t) => !declared.has(t.id)) : [];
    const unavailable = tpl ? null : 'cel bot templates did not answer';
    const at = new Date(now).toISOString();
    const gateway_pools = { set: accounts ? accounts.set : null, applied: accounts ? accounts.applied : null };
    if (!raw) return { at, bots: [], templates, unavailable, error: 'cel bot list did not answer', gateway_pools };
    return { at, bots: raw.rows.map((row) => botRow(row, raw.stores, now)), templates, unavailable, error: null, gateway_pools };
  };
  // one bot's recent runs (newest first) and its newest reports with their text; a bot cel does not declare is not read
  const botDetail = async (id) => {
    const raw = await botsRead();
    if (!raw) return [502, 'cel bot list did not answer'];
    if (!raw.rows.some((r) => r.id === id)) return [404, `no bot '${id}' is declared here`];
    const root = stateDir();
    let got = null;
    try { got = readStore(root, id); } catch (e) { return [200, { id, error: String(e.message || e), runs: [], reports: [] }]; }
    const runs = got && Array.isArray(got.state.runs) ? got.state.runs.slice(-20).reverse().map(runRow) : [];
    const reports = (got ? got.reports : []).slice(0, 5).map((name) => {
      let text = null;
      try { text = readFileSync(join(root, id, 'reports', name), 'utf8').slice(0, BOT_TEXT_MAX); } catch { /* unreadable: no text */ }
      return { name, at: reportAt(name), text };
    });
    return [200, { id, error: null, runs, reports }];
  };
  // the owner's enable, disable or run of one declared bot: cel's own verb, its words passed on
  const botAct = async (verb, body) => {
    const id = isObj(body) ? body.id : undefined;
    if (typeof id !== 'string' || !BOT_ID.test(id)) return [400, 'a bot is named by its id (lower case, letters, digits and dashes); nothing changed'];
    const raw = await botsRead();
    if (!raw) return [502, 'cel bot list did not answer; nothing changed', 'refused'];
    if (!raw.rows.some((r) => r.id === id && r.valid === true)) return [400, `no valid bot '${id}' is declared here; nothing changed`];
    const r = await botCel([verb, id], verb === 'run' ? BOT_RUN_MS : 60000);
    delete flights['bots:read'];
    if (r.code === 0) return [200, botLastLine(r.out) || `${id}: ${verb} done`];
    if (r.code === null) return [502, `cel bot ${verb} did not answer: ${errorLine(r.err) || 'no answer in time'}`, outcomeOfCall(r)];
    return [409, errorLine(r.out) || errorLine(r.err) || `cel bot ${verb} refused it`];
  };
  const BOT_WS = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;
  // the owner's Add of one shipped template: the id is checked against the shipped list here (never a path from the page),
  // then cel's own `bot add <id>` declares it, off. Turning it on is the enable above, as for any declared bot.
  const botAdd = async (body) => {
    const id = isObj(body) ? body.id : undefined;
    if (typeof id !== 'string' || !BOT_ID.test(id)) return [400, 'a template is named by its id (lower case, letters, digits and dashes); nothing changed'];
    // the workspace the bot belongs to, named by the owner: a shipped template bills a placeholder, so there is no default
    const workspace = isObj(body) ? body.workspace : undefined;
    if (typeof workspace !== 'string' || !BOT_WS.test(workspace)) return [400, 'name the workspace this bot belongs to; nothing changed'];
    const tpl = await botTemplatesRead();
    if (!tpl) return [502, 'cel bot templates did not answer; nothing changed', 'refused'];
    if (!tpl.rows.some((r) => r.id === id && r.valid === true)) return [400, `no valid template '${id}' ships here; nothing changed`];
    const r = await botCel(['add', id, '--workspace', workspace]);
    delete flights['bots:read'];
    if (r.code === 0) return [200, botLastLine(r.out) || `${id}: added`];
    if (r.code === null) return [502, `cel bot add did not answer: ${errorLine(r.err) || 'no answer in time'}`, outcomeOfCall(r)];
    return [409, errorLine(r.out) || errorLine(r.err) || 'cel bot add refused it'];
  };
  // the owner's change of the workspace one declared bot belongs to (the Bots page's row): cel's own verb, which checks the
  // name and the registry and changes that one value. The id is checked against the declared bots first, as an enable's is.
  const botSetWorkspace = async (body) => {
    const id = isObj(body) ? body.id : undefined;
    if (typeof id !== 'string' || !BOT_ID.test(id)) return [400, 'a bot is named by its id (lower case, letters, digits and dashes); nothing changed'];
    const workspace = isObj(body) ? body.workspace : undefined;
    if (typeof workspace !== 'string' || !BOT_WS.test(workspace)) return [400, 'name the workspace this bot belongs to; nothing changed'];
    const raw = await botsRead();
    if (!raw) return [502, 'cel bot list did not answer; nothing changed', 'refused'];
    if (!raw.rows.some((r) => r.id === id && r.valid === true)) return [400, `no valid bot '${id}' is declared here; nothing changed`];
    const r = await botCel(['set-workspace', id, workspace]);
    delete flights['bots:read'];
    if (r.code === 0) return [200, botLastLine(r.out) || `${id} belongs to ${workspace}`];
    if (r.code === null) return [502, `cel bot set-workspace did not answer: ${errorLine(r.err) || 'no answer in time'}`, outcomeOfCall(r)];
    return [409, errorLine(r.out) || errorLine(r.err) || 'cel bot set-workspace refused it'];
  };

  // ---- skills (tools/dash/app's Skills screen) ----------------------------
  // The box's skills and sets as `cel skills list --json` and `cel skills sets
  // --json` give them, one skill's text and files as `cel skills show <name>
  // --json`, and each change as the cel verb that makes it, with --json: edit,
  // rm, restore, scope, add (--file for a paste, --url, or --url --check for a
  // preview), set-on and set-off. NOTHING HERE READS A SKILL FILE: cel reads,
  // validates and writes them, and says why a change is refused in its own
  // words. A change is the owner's: the page's POST carries the dashboard's
  // control token, which security.allow checks before this runs.
  const SKILL_NAME = /^[a-z0-9]+(-[a-z0-9]+)*$/;
  const SKILL_TEXT_MAX = 256 * 1024;
  const SKILL_SCOPE = /^(box|off|workspace:[A-Za-z0-9._-]+|product:[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+)$/;
  const SKILL_SET = /^[a-z0-9][a-z0-9._-]{0,63}$/;
  const SKILL_WS = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;
  const SKILLS_TTL = () => Number(process.env.CEL_DASH_SKILLS_TTL_MS) || 5000;
  // the row the feed keeps: the fields the page reads from it (the list, and the detail
  // it opens from a row); the row's bytes and learned.updated are not shown, so they are left out
  // the list's row: nothing the page never reads (off_honoured_by is read by no part of it, so it is not sent)
  const skillRow = ({ bytes: _bytes, learned, off_honoured_by: _honoured, ...s }) => ({ ...s, learned: isObj(learned) ? { created: learned.created ?? null, projects: Array.isArray(learned.projects) ? learned.projects : [] } : null });
  // `cel skills <args>` with argv, no shell: { code, out, err }. The timeout outlasts
  // the write lock's own wait (lib/skills.sh flock -w 20), so a busy lock is an answer.
  const skillCel = (args, timeout = 45000) => new Promise((done) => {
    execFile(CEL(), ['skills', ...args], { timeout, maxBuffer: 16 * 1024 * 1024 }, (err, out, stderr) =>
      done({ code: codeOf(err), out: String(out || ''), err: String(stderr || ''), notRun: notRun(err) }));
  });
  const parsedOf = (text) => { try { return JSON.parse(text); } catch { return null; } };
  // cel's last words on stderr, without the verb's prefix
  const skillSaid = (r) => errorLine(r.err).replace(/^cel skills [a-z-]+: /, '')
    || (r.code === null ? 'cel skills did not answer' : `cel skills exited ${r.code} with no answer`);
  // the list and the sets, read at most once per SKILLS_TTL and shared by every ask. A write the
  // server makes moves skillsGen on: a read that began before it is read again, so a list from
  // before the write is never kept, saved or served as its result.
  // the audit as the page reads it: the unread by name, the cost, the card, the trash. A skill's path and text stay in cel,
  // and so does its `at`: cel stamps it with the time of each read, so an unchanged list would never read the same twice.
  const auditRow = (a) => !isObj(a) || !Array.isArray(a.unread) ? null : {
    days: a.days, reads: isObj(a.reads) ? a.reads : null, count: a.count, learned: a.learned, cost: isObj(a.cost) ? a.cost : null,
    unread: a.unread.filter(isObj).map((u) => ({ name: u.name, scope: u.scope, last_read: u.last_read ?? null, created: u.created ?? null, tokens: u.tokens })),
    trash: Array.isArray(a.trash) ? a.trash.filter(isObj) : [],
    card: isObj(a.card) ? { id: a.card.id, state: a.card.state, count: a.card.count, filed_at: a.card.filed_at, moved: a.card.moved ?? null, answer: a.card.answer ?? null, answered_at: a.card.answered_at ?? null, reason: a.card.reason ?? null } : null,
  };
  let skillsGen = 0;
  let skillsDone = 0;
  // the last read, and its text: a read that finds the same list gives back the same object, so its answer stands (skillsFeed)
  let skillsLast = null;
  const skillsRead = async () => {
    for (;;) {
      const gen = skillsGen;
      const [list, sets, audit] = await Promise.all([skillCel(['list', '--json']), skillCel(['sets', '--json']), skillCel(['audit', '--json'])]);
      if (gen !== skillsGen) continue;
      const rows = parsedOf(list.out);
      const setRows = parsedOf(sets.out);
      const listed = list.code === 0 && Array.isArray(rows);
      const setted = sets.code === 0 && Array.isArray(setRows);
      const out = {
        skills: listed ? rows.filter(isObj).map(skillRow) : [],
        sets: setted ? setRows.filter(isObj) : [],
        error: listed && setted ? null : !listed ? skillSaid(list) : skillSaid(sets),
        // when each skill was read, the unread and what the list costs (cel skills audit); null when cel cannot say
        audit: auditRow(audit.code === 0 ? parsedOf(audit.out) : null),
      };
      if (listed && setted) {
        const places = await workspaces();
        if (gen !== skillsGen) continue;
        saveSkillsFeed(out, Array.isArray(places) ? places.map(placeOf) : null);
      }
      skillsDone = gen;
      const text = JSON.stringify(out);
      if (skillsLast?.text !== text) skillsLast = { text, out };
      return skillsLast.out;
    }
  };
  // The warm copy: the list is read in the background after each write the server makes,
  // when the skills index moves (cel's list rewrites it when a skill changed), and every
  // CEL_DASH_SKILLS_WARM_MS. An ask answers from the copy it has and never waits on cel for
  // one it has. The last good read is saved, so a start serves it at once.
  const skillsWarm = () => { slow('skills', 0, skillsRead); };
  // after a write: the read in flight (which starts again if it began before the write) or a new one
  const skillsFresh = () => { slow('skills', 0, skillsRead); return flights.skills.p || Promise.resolve(flights.skills.v); };
  const SKILLS_WRITE_WAIT = () => Number(process.env.CEL_DASH_SKILLS_WRITE_WAIT_MS) || 10000;
  // THE SAVED COPY: the last good read, written atomically and private (0600) under the
  // dashboard's state dir with the cel version it came from and when it was read. A copy
  // from another cel version, or whose body does not read, is ignored and never served.
  const SKILLS_COPY = join(STATE_DIR, 'dash-skills-feed.json');
  // the workspaces and their products as the last read saw them: served at start, so the first ask does not wait on the registry
  let copyPlaces = null;
  const placeOf = (w) => ({ name: w.name, products: w.products.map((p) => p.name) });
  // a copy names the build it came from (the tag alone is the same across main's builds) and
  // the feed's shape, so a copy another build wrote is never served
  const SKILLS_COPY_SHAPE = 2;
  const celBuild = (() => {
    let tag = '';
    try { tag = readFileSync(join(CEL_ROOT, 'VERSION'), 'utf8').trim(); } catch { return ''; }
    let sha = '';
    try { sha = execFileSync('git', ['-C', CEL_ROOT, 'rev-parse', 'HEAD'], { encoding: 'utf8', timeout: 5000, stdio: ['ignore', 'pipe', 'ignore'] }).trim(); } catch { return ''; }
    return tag && /^[0-9a-f]{40}$/.test(sha) ? `${tag}+${sha}#${SKILLS_COPY_SHAPE}` : '';
  })();
  const celVersion = () => celBuild;
  const saveSkillsFeed = (feed, places) => {
    const at = new Date().toISOString();
    if (places) copyPlaces = places;
    const tmp = `${SKILLS_COPY}.${process.pid}.tmp`;
    try {
      mkdirSync(STATE_DIR, { recursive: true, mode: 0o700 });
      writeFileSync(tmp, JSON.stringify({ cel_version: celVersion(), audit_stamp: skillVersion, read_at: at, feed: { ...feed, workspaces: copyPlaces } }), { mode: 0o600 });
      renameSync(tmp, SKILLS_COPY);
    } catch {
      try { rmSync(tmp, { force: true }); } catch { /* nothing to remove */ }
    }
  };
  const loadSkillsCopy = () => {
    const version = celVersion();
    let v;
    try { v = JSON.parse(readFileSync(SKILLS_COPY, 'utf8')); } catch { return null; }
    if (v?.audit_stamp !== undefined && v.audit_stamp !== skillVersion) return null;
    const feed = isObj(v) ? v.feed : null;
    if (!version || !isObj(v) || v.cel_version !== version || typeof v.read_at !== 'string'
      || !Number.isFinite(Date.parse(v.read_at)) || !isObj(feed) || !Array.isArray(feed.skills) || !Array.isArray(feed.sets)) return null;
    const places = Array.isArray(feed.workspaces) && feed.workspaces.every((w) => isObj(w) && typeof w.name === 'string'
      && Array.isArray(w.products) && w.products.every((p) => typeof p === 'string')) ? feed.workspaces : null;
    return { at: v.read_at, places, feed: { skills: feed.skills.filter(isObj), sets: feed.sets.filter(isObj), error: null, audit: auditRow(feed.audit) } };
  };
  const SKILLS_INDEX = join(process.env.HOME || homedir(), '.local/share/cel/skills/index.json');
  let skillsIndexSeen = null;
  const watchSkillsIndex = () => {
    let m = 0;
    try { m = statSync(SKILLS_INDEX).mtimeMs; } catch { m = 0; }
    if (skillsIndexSeen !== null && m !== skillsIndexSeen) skillsWarm();
    skillsIndexSeen = m;
  };
  setInterval(watchSkillsIndex, Number(process.env.CEL_DASH_SKILLS_INDEX_MS) || 2000).unref();
  // the minute's read runs only while the screen is in use (an ask in the last ten minutes)
  let skillsAskedAt = 0;
  setInterval(() => { if (Date.now() - skillsAskedAt < 600000) skillsWarm(); }, Number(process.env.CEL_DASH_SKILLS_WARM_MS) || 60000).unref();
  // A saved copy is served at once and the read refreshes it; with none, the read starts now
  // and the first ask waits for it (up to FAST_WAIT). The listen never waits on it.
  // THE SPAWNING FEEDS, SHARED. One read in flight per key (slow), kept for its TTL and read again at once
  // when a file it reads moved (a stamp of its files, stat only): every poll takes the same kept
  // answer, so a page's polls cost one `cel` run per key and change, not one per ask.
  //
  // A PROBE NEVER LOOKS AT A PLACE THE READ IT GUARDS WRITES. `cel backlog list` writes its cache (mktemp, then mv)
  // into the product's folder, which moves that folder's mtime: so the probe names the product's own files, never
  // the folder. The same holds for every probe below (a test runs the real reads and checks where they write).
  const listOf = (dir, re) => { try { return readdirSync(dir).filter((n) => re.test(n)).sort().map((n) => join(dir, n)); } catch { return []; } };
  // a feed whose source files exist is kept for KEYED_TTL (five minutes, a net for a change no file shows)
  // and read again the moment a file moves; one with none is kept for its own TTL
  const KEYED_TTL = () => Number(process.env.CEL_DASH_KEYED_TTL_MS) || 300000;
  // (a TTL set by its own variable, as a test does, is kept as set)
  const keyedTtl = (files, base, env = '', kept = KEYED_TTL()) => (!process.env[env] && files.some(existsSync) ? kept : base);
  // Enumerate the actual inputs on each probe. Their paths are part of
  // the stamp, so additions and removals (including the first ever file)
  // need no parent mtime. A busy .cel directory is NOT a change to every
  // missing subdirectory in a sparse workspace.
  const productFilesOf = (ws) => (ws.path ? [join(ws.path, 'workspace.yaml'),
    ...listOf(join(ws.path, '.cel', 'products'), /^/).flatMap((d) => ['backlog.yaml', 'backlog.archive.yaml'].map((n) => join(d, n)))] : []);
  const inboxFiles = (wss) => wss.flatMap((ws) => inboxMail.mailFiles(ws.name));
  const filesUnder = (wss, sub, re) => wss.flatMap((ws) => ws.path ? listOf(join(ws.path, '.cel', sub), re) : []);
  // the decisions feed's key: the inbox and each workspace's checkpoint records, which attachRisk composes
  // every risk card's PR and call evidence from (a record that adds a call's UI evidence shows on the next ask)
  const decisionFiles = (wss) => [...inboxFiles(wss), ...filesUnder(wss, 'checkpoint', /\.jsonl$/)];
  // the decisions answer's net for what no file shows (a risk card's PR rows and pictures): 30 s, CEL_DASH_DECISIONS_KEPT_MS for tests
  const DECISIONS_KEPT = () => Number(process.env.CEL_DASH_DECISIONS_KEPT_MS) || 30000;
  // validate also checks workspace product names and shared::declared(),
  // which validates the box's agents against the available QA focus packs.
  const sharedAgents = join(process.env.XDG_DATA_HOME || join(homedir(), '.local/share'), 'cel/shared/agents.yaml');
  const pipelineFilesOf = (wss) => [
    ...filesUnder(wss, 'pipelines', /\.ya?ml$/),
    ...wss.filter((ws) => ws.path).map((ws) => join(ws.path, 'workspace.yaml')),
    sharedAgents, ...listOf(join(CEL_ROOT, 'core/roles/focus/qa'), /\.md$/),
  ];
  // A feed still reading, or with a source it could not read, is served but not kept: the next ask reads again.
  // A composed answer is also kept only while every inner read it composes from is current for its files (`fresh`, asked
  // before the compose and after it). It is kept under the files' stamp taken before the compose, so an inner read that is
  // behind its files, or moves during the compose, must not be kept under that stamp: it is served and not kept, and the
  // next ask composes again, the inner caches re-reading once their own floors allow.
  const partial = {};
  const failedRead = {};
  // `whole`: false for an answer that says itself, somewhere in it, that a part is still being read, or could not be.
  const sharedOf = (name, wss, ttlMs, srcOf, fn, { env = '', kept = KEYED_TTL(), fresh = () => true, keyed = () => true, whole = () => true } = {}) => {
    // No re-read floor here: the reads a feed is composed from hold it (the gate's too: ckPages), and a second one, begun
    // at each compose, would keep a change back for up to two of them.
    // `feed:` apart from the keys the feed's own reads use (runs:<ws>, pfiles:<ws>): one key is one flight
    const key = `feed:${name}:${wsKey(wss)}`;
    // a feed whose answer moves with nothing on disk (keyed false: a backlog on a tracker) keeps no answer of its own: its inner
    // read is kept for its TTL, and a second kept layer would double the age of what is shown
    const base = env && process.env[env] ? Number(process.env[env]) : ttlMs;
    return slow(key, keyed(wss) ? keyedTtl(srcOf(wss), base, env, kept) : 0, async () => {
      const current = fresh(wss);
      let v;
      try { v = await fn(); } catch (err) { failedRead[key] = err; delete partial[key]; throw err; }
      delete failedRead[key];
      const keep = current && fresh(wss) && whole(v) && !(v && ((v.loading && v.loading.length) || (v.unavailable && v.unavailable.length)));
      // the next ask reads again (from the reads' own caches, so it costs no more than a compose)
      if (!keep) { partial[key] = v; delete flights[key]; return null; }
      delete partial[key];
      return v;
    }, () => stampOf(srcOf(wss)), 0).then((v) => {
      if (partial[key]) return partial[key];
      // a read that threw is not made a second time here: with a kept answer slow served it, with none the ask fails as the read did
      if (v === null || v === undefined) { if (failedRead[key]) throw failedRead[key]; return fn(); }
      return v;
    });
  };
  const checkpointWhole = (wss) => sharedOf('checkpoint', wss, 15000, (w) => filesUnder(w, 'checkpoint', /\.jsonl$/), () => checkpointFeed(wss), { kept: 60000, fresh: checkpointFresh });
  // Recompose the review badges on a review write without starting a
  // backlog list. News and the live stream use the same sources.
  const productBacklogFiles = (wss) => wss.flatMap((ws) => ws.path ? [...productFilesOf(ws), join(ws.path, '.cel', 'solo-reviews.json')] : []);
  const runEventFiles = (wss) => wss.flatMap((ws) => ws.path ? listOf(join(ws.path, '.cel', 'runs'), /^/)
    .flatMap((p) => listOf(p, /^/).flatMap((r) => [join(r, 'events.jsonl'), join(r, 'halt.json')])) : []);
  const runsFiles = (wss) => [...runEventFiles(wss), ...pipelineFilesOf(wss)];
  // An inner slow read (runs:<ws>, pfiles:<ws>) is current for its files when it has a value and its last good read began at
  // their stamp now. `probe` is set by a good read alone, before that read starts, so a failed refresh never moves it.
  const innerFresh = (key, paths) => { const f = flights[key]; return !!f && f.v !== undefined && f.probe === stampOf(paths); };
  // the runs feed composes its own read (runs:<ws>) and the workspace's one pipeline read (pfiles:<ws>, see runsOf): both are judged
  const runsFresh = (wss) => wss.every((ws) => innerFresh(`runs:${ws.name}`, runEventFiles([ws])) && innerFresh(`pfiles:${ws.name}`, pipelineFilesOf([ws])));
  const pipelinesFresh = (wss) => wss.every((ws) => innerFresh(`pfiles:${ws.name}`, pipelineFilesOf([ws])));
  // list itself may rebuild index.json. Only the CLI's write audit is a mutation.
  const skillStamp = () => stampOf([join(homedir(), '.local/share/cel/skills/audit.jsonl')]);
  let skillVersion = skillStamp();
  const checkSkills = () => {
    const next = skillStamp();
    if (next !== skillVersion) {
      skillVersion = next;
      skillsGen++;
      dropSkillKept();
    }
    return next;
  };
  const seeded = loadSkillsCopy();
  if (seeded) {
    flights.skills = { v: seeded.feed, t: Date.parse(seeded.at), p: null };
    copyPlaces = seeded.places;
  }
  skillsWarm();
  workspaces();
  // THE MONTHLY CARD. This server is a person's process (its writes are the owner's), so it is the one
  // that scans the agents' session logs for reads, files the month's card and, once the owner has
  // answered it, does what he said: `cel skills audit --tick`. An agent's dashboard files and moves nothing.
  const skillsTick = async () => {
    if (agentMarkOf(process.env)) return;
    const r = await skillCel(['audit', '--tick', '--json'], 600000);
    if (r.code === 0) { skillsGen += 1; skillsWarm(); feedDrop(); }
  };
  setTimeout(() => { skillsTick(); setInterval(skillsTick, Number(process.env.CEL_DASH_SKILLS_AUDIT_MS) || 3600000).unref(); }, Number(process.env.CEL_DASH_SKILLS_AUDIT_FIRST_MS) || 60000).unref();
  // the feed: skills and sets from cel, and each workspace with its products from the registry;
  // a read still running is named in `loading`, never drawn as none. The registry's last answer
  // serves at once; with none yet, the saved list does, and the ask waits for the registry only
  // when there is neither.
  // THE SKILLS ANSWER IS ONE OBJECT FOR AS LONG AS ITS LIST, ITS WORKSPACES AND ITS LOADING SAY THE SAME, however often cel is read. The page polls it, so
  // an answer built per ask would be a new body each time (its `at` moved) and a new compressed copy each time. `at` is when
  // this answer was made, which is when the list, the workspaces or the loading last changed. The compressed copy is kept by
  // this object (keepBody), so an unchanged list is neither compressed nor hashed again.
  let skillsEnv = null;
  const skillsFeed = async () => {
    skillsAskedAt = Date.now();
    checkSkills();
    const wsCall = workspaces();
    const warmWs = flights.v2ws.v !== undefined;
    const fresh = skillsDone !== skillsGen;
    const [got, places] = await Promise.all([
      fresh ? within(skillsFresh(), SKILLS_WRITE_WAIT()) : within(slow('skills', SKILLS_TTL(), skillsRead), FAST_WAIT()),
      warmWs || !copyPlaces ? within(wsCall, FAST_WAIT()) : null,
    ]);
    // slower than the wait: the skills from before it, still named in `loading`
    const read = got ? got.v : flights.skills?.v;
    const ws = places && places.v;
    const listed = ws ? ws.map(placeOf) : copyPlaces || [];
    const src = JSON.stringify(listed);
    const loading = [...(got ? [] : ['skills']), ...(ws || copyPlaces ? [] : ['workspaces'])].join(',');
    const error = read ? read.error : got ? 'the skills could not be read' : null;
    if (skillsEnv && skillsEnv.read === read && skillsEnv.src === src && skillsEnv.loading === loading && skillsEnv.error === error) return skillsEnv.out;
    const out = {
      at: new Date().toISOString(),
      skills: read ? read.skills : [],
      sets: read ? read.sets : [],
      audit: read ? read.audit ?? null : null,
      error,
      workspaces: listed,
      loading: loading ? loading.split(',') : [],
    };
    skillsEnv = { read, src, loading, error, out };
    return out;
  };
  // a skill's folder path, which a page names it by when several places hold its name
  const SKILL_PATH = (v) => (typeof v === 'string' && v.length <= 4096 && /^\/[^\u0000\n]*$/.test(v) ? v : null);
  // one skill's text: cel's show of the name, at the folder the row names when given.
  // Kept per name and folder for SKILL_SHOW_TTL (a repeat open is at once; a
  // skill write drops them all), one run at a time per key, the last good text
  // served while it reruns.
  const SKILL_SHOW_TTL = () => Number(process.env.CEL_DASH_SKILL_SHOW_TTL_MS) || 60000;
  const skillFail = new Map();
  const skillOf = async (name, path) => {
    checkSkills();
    if (typeof name !== 'string' || name.length > 64 || !SKILL_NAME.test(name)) return { code: 400, error: 'a skill is named by its folder name' };
    const key = `skill:${name}\n${path === null ? '' : path}`;
    const k = kept(key, {
      ttlMs: SKILL_SHOW_TTL(), backoffMs: 10000,
      fn: async () => {
        const r = await skillCel(['show', name, ...(path === null ? [] : ['--path', path]), '--json']);
        const v = r.code === 0 ? parsedOf(r.out) : null;
        if (isObj(v) && typeof v.text === 'string') {
          skillFail.delete(key);
          return { ...v, files: Array.isArray(v.files) ? v.files.filter(isObj) : [] };
        }
        // cel ran and refused (a numeric code): no such skill - removed from a shell, say - so its old
        // text is not served again. A timeout or kill (no code) is no answer: the last text stays.
        const refused = typeof r.code === 'number' && r.code !== 0;
        skillFail.set(key, refused ? { code: 404, error: skillSaid(r) } : { code: 502, error: 'cel skills show did not answer' });
        if (refused && keptOf[key]) keptOf[key].v = undefined;
        return null;
      },
    });
    const got = k.v !== undefined ? k.v : await (k.p || Promise.resolve(null));
    if (got) return { code: 200, v: got };
    return skillFail.get(key) || { code: 502, error: 'cel skills show did not answer' };
  };
  const dropSkillKept = () => { for (const key of Object.keys(keptOf)) if (key.startsWith('skill:')) delete keptOf[key]; };
  // cel's answer to one change as it is: a refusal cel gives as 403, a change it
  // did not make as 409 with its words, no JSON at all as 502
  const changeAnswer = (r) => {
    const v = parsedOf(r.out);
    if (!isObj(v)) return [502, { ok: false, message: skillSaid(r) }, outcomeOfCall(r)];
    if (isStr(v.refused)) return [403, { ok: false, message: v.refused }];
    if (v.ok !== true) return [409, { ok: false, message: isStr(v.message) ? v.message : skillSaid(r) }];
    return [200, v];
  };
  // SKILL.md text in a private folder for cel's --file, removed once the verb answers
  const withSkillFile = async (text, run) => {
    const dir = mkdtempSync(join(tmpdir(), 'cel-skill-'));
    try {
      const file = join(dir, 'SKILL.md');
      writeFileSync(file, text);
      return await run(file);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  };
  // one change, validated here only for shape (names, scopes, text size): cel
  // judges the content and writes nothing when it is invalid
  const skillChange = async (verb, body) => {
    if (!isObj(body)) return [400, { ok: false, message: 'a skills change is an object' }];
    const bad = (message) => [400, { ok: false, message }];
    const skill = (v) => (typeof v === 'string' && v.length <= 64 && SKILL_NAME.test(v) ? v : null);
    const scopeOf = (v) => (typeof v === 'string' && SKILL_SCOPE.test(v) ? v : null);
    const httpsOf = (v) => (typeof v === 'string' && v.length <= 2048 && /^https:\/\/\S+$/.test(v) ? v : null);
    const textOf = (v) => (typeof v === 'string' && Buffer.byteLength(v) <= SKILL_TEXT_MAX ? v : null);
    switch (verb) {
      case 'edit': {
        const name = skill(body.name);
        const path = SKILL_PATH(body.path);
        const text = textOf(body.text);
        if (!name || !path || text === null) return bad('an edit is one skill, its folder path and its whole SKILL.md text');
        return changeAnswer(await withSkillFile(text, (file) => skillCel(['edit', name, '--path', path, '--file', file, '--json'])));
      }
      case 'rm': {
        // one cel call per row: cel takes one --path per call, and answers each on its own
        const rows = Array.isArray(body.rows) && body.rows.length && body.rows.length <= 200
          ? body.rows.map((v) => (isObj(v) && skill(v.name) && SKILL_PATH(v.path) ? { name: v.name, path: v.path } : null))
          : null;
        if (!rows || rows.includes(null)) return bad('a removal names one to 200 skills, each with its folder path');
        const results = [];
        for (const { name, path } of rows) {
          const [code, answer, kind] = changeAnswer(await skillCel(['rm', name, '--path', path, '--json']));
          results.push({ name, path, ok: code === 200, message: code === 200 ? '' : answer.message, ...(code === 200 ? {} : { outcome: kind }) });
        }
        const ok = results.every((x) => x.ok);
        // a row cel gave no answer for may have been removed: the whole answer is then unknown; each row says its own
        return [ok ? 200 : 409, { ok, results, message: ok ? '' : results.filter((x) => !x.ok).map((x) => `${x.name}: ${x.message || 'refused'}`).join('; ') }, results.some((x) => x.outcome === 'unknown') ? 'unknown' : 'refused'];
      }
      case 'restore': {
        const name = skill(body.name);
        if (!name) return bad('a restore names one skill in the trash');
        return changeAnswer(await skillCel(['restore', name, '--json']));
      }
      case 'scope': {
        const name = skill(body.name);
        const path = SKILL_PATH(body.path);
        const to = scopeOf(body.scope);
        if (!name || !path || !to) return bad('a move is one skill, its folder path, and box, off, workspace:<ws> or product:<ws>/<product>');
        return changeAnswer(await skillCel(['scope', name, to, '--path', path, '--json']));
      }
      case 'add': {
        if (body.scope !== undefined && !scopeOf(body.scope)) return bad('a skill lives in box, off, workspace:<ws> or product:<ws>/<product>');
        const at = body.scope === undefined ? [] : ['--scope', body.scope];
        if (body.url !== undefined) {
          const url = httpsOf(body.url);
          if (!url) return bad('an add by URL is an https link to a SKILL.md or its folder');
          return changeAnswer(await skillCel(['add', '--url', url, ...at, '--json']));
        }
        const text = textOf(body.text);
        if (text === null) return bad('an add is a SKILL.md text, or a URL');
        return changeAnswer(await withSkillFile(text, (file) => skillCel(['add', '--file', file, ...at, '--json'])));
      }
      case 'add-check': {
        const url = httpsOf(body.url);
        if (!url) return bad('a check is an https link to a SKILL.md or its folder');
        return changeAnswer(await skillCel(['add', '--url', url, '--check', '--json']));
      }
      // a skill off (or on) in one workspace, or in one of its products: cel's own switch (lib/skills.sh _skills_switch)
      case 'off':
      case 'on': {
        const name = skill(body.name);
        const ws = typeof body.ws === 'string' && SKILL_WS.test(body.ws) ? body.ws : null;
        const product = body.product === undefined ? null : (typeof body.product === 'string' && SKILL_WS.test(body.product) ? body.product : undefined);
        if (!name || !ws || product === undefined) return bad('a switch is one skill in one workspace, and one of its products when it names one');
        return changeAnswer(await skillCel([verb, name, '--ws', ws, ...(product ? ['--product', product] : []), '--json']));
      }
      case 'set-on':
      case 'set-off': {
        const set = typeof body.set === 'string' && SKILL_SET.test(body.set) ? body.set : null;
        const ws = typeof body.ws === 'string' && SKILL_WS.test(body.ws) ? body.ws : null;
        if (!set || !ws) return bad('a set switch is one set in one workspace');
        return changeAnswer(await skillCel([verb, set, '--ws', ws, '--json']));
      }
      default:
        return [404, { ok: false, message: 'not a skills change' }];
    }
  };
  // a change the page asked for moves the generation on: the next ask waits for a read made
  // after it (SKILLS_WRITE_WAIT), and a read already running when it landed is read again
  const skillsWrite = async (verb, body) => {
    const answer = await skillChange(verb, body);
    if (verb !== 'add-check') { skillsGen += 1; skillsWarm(); }
    return answer;
  };

  // x-cel-outcome says what a write that did not succeed did (api.ts reads it; no screen reads the status for it). refused:
  // nothing was done, and the words are the reason. unknown: cel was started and gave no answer, so it may have been done.
  // A route says which when it knows; without one, a 5xx is unknown and any other refused.
  const json = (res, code, v, kind) => res.writeHead(code, { 'content-type': 'application/json', 'cache-control': 'no-store', ...outcomeHeaders(code, kind) }).end(JSON.stringify(v));

  // ---- SAVED FIRST (b108) ----------------------------------------------------
  // After a restart the first content of the screen feeds is the last good answer saved for each (saved.mjs), at once: marked
  // `saved` with `as_of` its time, and naming in `loading` what is still being read. The live answer is read behind it, and
  // the page asks again until that one is whole (settled: from then on no ask in this process is answered from a copy).
  // A copy is filtered as it is written, by what the registry and workspace files say is registered and withheld at the
  // stamp it carries, and served as written only while that stamp stands (a stat, no read); when one of the files has moved, it
  // is filtered again by what they say now, or not served. A copy of
  // another build or shape, or one that does not read, is ignored. A failed live read after a copy says so with the copy's
  // age (`as_of` for a whole feed, `last_good_as_of` for a part). NOTHING SAVED IS PUT IN A CACHE an action reads: copies are
  // answered per request, and the live reads (cache, flights, feeds) are never written from them.
  const SAVED_BUILD = 'b272.1';
  // the Risk page's names its schema's digest, and tests/dash-app.test.sh holds it to that: an answer with other fields is another shape
  const SAVED_SHAPE = { home: 'home/1', decisions: 'decisions/1', news: 'news/1', pipelines: 'pipelines/1', pipeline: 'pipeline/1',
    pulls: 'pulls/1', runs: 'runs/1', shared: 'shared/1', checkpoint: 'checkpoint/92ec4854', accounts: 'accounts/1', talk: 'talk/1' };
  const SAVED_ROUTES = new Set(['home', 'decisions', 'news', 'pipelines', 'pulls', 'runs', 'shared', 'checkpoint', 'accounts', 'talk']);
  const BOUNDED = new Set(['home', 'decisions', 'pipelines', 'pulls', 'runs', 'shared', 'accounts']);
  // the copies of the whole box (shared agents, the gateway's accounts) are one per box; a talk's status is of the filter it asks for
  const BOX_WIDE = new Set(['shared', 'accounts']);
  const scopeKey = (name, url) => (name === 'talk' ? url.searchParams.get('ws') || 'all' : filterOf(url));
  // the open PRs' list is copied; a merged or closed list is read live
  const savedFor = (name, url) => SAVED_ROUTES.has(name) && !(name === 'pulls' && ['merged', 'closed'].includes(url.searchParams.get('state')));
  // A COPY NEVER HOLDS A SECRET (b272): a field named for one (any name ending in token, secret, password or api key; a CSRF
  // value, a sign-in link, a session id) is dropped as the copy is written, at any depth
  // (a sign-in's state, read and why are not secrets: an account whose sign-in is unknown keeps it; only a sign-in link is dropped)
  const SECRET_FIELD = /^(.*(token|secret|password|api_?key)|csrf|session_?id|sign_?in_?(url|link)|ephemeral(_?key)?|authorization|cookie)$/i;
  const withoutSecrets = (x) => (Array.isArray(x) ? x.map(withoutSecrets) : x && typeof x === 'object'
    ? Object.fromEntries(Object.entries(x).filter(([k]) => !SECRET_FIELD.test(k)).map(([k, y]) => [k, withoutSecrets(y)])) : x);
  // a voice check as a copy keeps it: when it was made and its outcome. The provider's own words (its reply, its error line) are not kept
  const CHECK_KEEP = ['at', 'provider', 'model', 'ok', 'setupComplete', 'setupMs', 'firstReplyMs', 'closeCode'];
  const checkOf = (c) => (c && typeof c === 'object' ? Object.fromEntries(CHECK_KEEP.filter((k) => k in c).map((k) => [k, c[k]])) : (c ?? null));
  // what a screen's copy is still being read for, named in `loading` while the copy stands
  const HOME_READS = ['fleet', 'decisions', 'prs', 'approvals', 'usage', 'agents'];
  const LOADING_OF = (name, v) => (name === 'home' ? HOME_READS : name === 'decisions' ? ['decisions'] : name === 'news' ? ['news']
    : name === 'pipeline' ? ['pipeline'] : name === 'accounts' ? ['gateway', 'usage'] : name !== 'pipelines' ? [name]
    : (v.workspaces || []).length ? (v.workspaces || []).map((w) => `pipelines:${w}`) : ['pipelines']);
  // the registry and each workspace's own file: the stamp a copy was read under (taken before the read)
  const copyPaths = (wss) => [REGISTRY(), aliasRule, ...wss.map((w) => join(w.path, 'workspace.yaml'))];
  const copyMeta = (name, wss) => { const paths = copyPaths(wss); return { shape: SAVED_SHAPE[name], build: SAVED_BUILD, paths, files: stampOf(paths) }; };
  // the copy for a screen and key, when it is ours: this build and shape, and a copy that reads as one
  const copyOf = (name, key) => {
    const s = saved.read(name, key);
    return s && s.build === SAVED_BUILD && s.shape === SAVED_SHAPE[name] && Array.isArray(s.paths) && typeof s.files === 'string' ? s : null;
  };
  // WHAT A COPY MAY SHOW: of an answer, only what is registered and not withheld in `all`, the workspaces as their files say it.
  // A live answer can be made of reads from before a change to those files (each is served while its next read runs), so it is
  // never kept as it came. null: what the answer is of is gone. `needs`: Home's asks, counted again from the cards by the
  // caller, or null for not known. `moved`: a file changed since the copy was made, so nothing unregistered is given the
  // benefit of the doubt.
  // STRICTER THAN THE LIVE PAGES, which judge a card by the PRs it refers to: a row whose words or links name a PR of a withheld
  // repo is left out of a copy, and so is one naming any PR where the withheld ones are not known. The live answer brings back
  // what may be shown.
  const stringsOf = (x) => (typeof x === 'string' ? [x] : x && typeof x === 'object' ? Object.values(x).flatMap(stringsOf) : []);
  const namesHidden = (row, w) => stringsOf(row).some((s) => (Array.isArray(w?.readOnly)
    ? namesWithheld(s, w) || w.readOnly.some((r) => s.includes(`/${r}/pull/`) || s.includes(`/${r}/pulls/`))
    : /[A-Za-z0-9_.-]#[0-9]|\/pulls?\/[0-9]/.test(s)));
  const shownNow = (name, v, all, url, { needs = null, moved = false } = {}) => {
    if (name === 'pipeline') {
      const ws = all.find((w) => w.name === (url.searchParams.get('ws') || ''));
      return ws && (!moved || (ws.products || []).some((p) => p.name === v.product)) ? v : null;
    }
    const wss = BOX_WIDE.has(name) ? all : pick(all, scopeKey(name, url));
    if (!wss) return null;
    const names = new Set(wss.map((w) => w.name));
    const byName = new Map(all.map((w) => [w.name, w]));
    const hidden = (ws, repo) => { const w = byName.get(ws); return !w || withheld(w, repo); };
    // the parts of a list (a repo's PR list, a workspace's runs) that a copy may name: none of a withheld repo
    const readable = new Set(wss.flatMap((w) => w.repos.filter((r) => r && r.name && !withheld(w, r.name)).map((r) => r.name)));
    const partOK = (s) => (s.startsWith('prs:') ? readable.has(s.slice(4)) : s.startsWith('runs:') ? names.has(s.slice(5)) : true);
    // the rules a list's counts were made under: a copy made before a withholding moved is not served, as its counts would be wrong
    if (name === 'pulls') {
      // a picture's link carries its token, which a copy does not keep: the live answer brings the pictures back
      const prs = v.prs.filter((p) => names.has(p.ws) && !hidden(p.ws, p.repo) && !namesHidden(p, byName.get(p.ws)))
        .map((p) => ({ ...p, visuals: [], visualsKind: null, visuals_copied: true }));
      return { ...v, workspaces: [...names], prs, loading: v.loading.filter(partOK), unavailable: v.unavailable.filter(partOK),
        reasons: Object.fromEntries(Object.entries(v.reasons || {}).filter(([s]) => partOK(s))) };
    }
    if (name === 'runs') {
      if (moved) return null;
      const runs = v.runs.filter((r) => names.has(r.ws) && !namesHidden(r, byName.get(r.ws)));
      const recurring = (v.recurring || []).filter((j) => names.has(j.ws) && !namesHidden(j, byName.get(j.ws)));
      return { ...v, workspaces: [...names], products: v.products.filter((p) => names.has(p.ws)), runs, recurring,
        loading: v.loading.filter(partOK), unavailable: v.unavailable.filter(partOK) };
    }
    if (name === 'checkpoint') {
      if (moved) return null;
      const calls = v.calls.filter((c) => names.has(c.ws) && (!c.repo || !hidden(c.ws, c.repo)) && !namesHidden(c, byName.get(c.ws)));
      return { ...v, workspaces: [...names], products: v.products.filter((p) => names.has(p.ws)), calls, unavailable: v.unavailable.filter(partOK) };
    }
    // a shared agent names its PR in its own words: it is left out when any workspace withholds that PR (or cannot be read)
    if (name === 'shared') return { ...v, agents: v.agents.filter((a) => !all.some((w) => namesHidden(a, w))) };
    if (name === 'accounts') return { ...v, workspaces: v.workspaces.filter((w) => byName.has(w.name)) };
    if (name === 'talk') {
      const products = v.products.filter((p) => names.has(p.ws)).map((p) => ({ ...p, talks: p.talks.filter((t) => !namesHidden(t, byName.get(p.ws))) }));
      return { ...v, check: checkOf(v.check), voices: v.voices.map((x) => ({ ...x, check: checkOf(x.check) })), products };
    }
    if (name === 'decisions') {
      // under "all" a card of a mailbox whose workspace is not registered is listed too
      const keep = (d) => d && (names.has(d.workspace) || (!moved && filterOf(url) === 'all')) && !withheldCard(d, all) && !namesHidden(d, byName.get(d.workspace));
      return { ...v, items: Array.isArray(v.items) ? v.items.filter(keep) : v.items, deferred: Array.isArray(v.deferred) ? v.deferred.filter(keep) : v.deferred };
    }
    if (name === 'news') return { ...v, items: v.items.filter((i) => names.has(i.ws) && !(i.repo && hidden(i.ws, i.repo)) && !namesHidden(i, byName.get(i.ws))) };
    if (name === 'pipelines') return { ...v, workspaces: [...names], products: v.products.filter((p) => names.has(p.ws)) };
    const prs = v.prs.filter((p) => names.has(p.ws) && !hidden(p.ws, p.repo) && !namesHidden(p, byName.get(p.ws)));
    // an agent's error is in its own words
    const quiet = (ws, a) => { if (!a?.error || !namesHidden(a.error, byName.get(ws))) return a; const { error, ...rest } = a; return rest; };
    // a reviewer of a withheld repo goes with it; any other agent stays, without the PR it had open there. The box's own
    // agent (core) is in no workspace: it is on the box-wide view
    const of = (a) => !!a.repo && hidden(a.ws, a.repo);
    const agents = v.agents.filter((a) => (names.has(a.ws) || (a.ws === 'box' && wss.length === all.length)) && !(of(a) && (a.role === 'reviewer' || a.role === 'QA')))
      .map((a) => { if (!of(a)) return a; const { repo, pr, branch, ...rest } = a; return rest; }).map((a) => quiet(a.ws, a));
    // a PR list that could not be read is named by its repo alone
    const repos = new Set(wss.flatMap((w) => w.repos.filter((r) => r && r.name && !withheld(w, r.name)).map((r) => r.name)));
    const part = (s) => !s.startsWith('prs:') || repos.has(s.slice(4));
    return { ...v, registry: all.map((w) => w.name), workspaces: [...names], needsYou: needs, prs, agents,
      products: v.products.filter((p) => names.has(p.ws)).map((p) => {
        const has = p.repos.filter((r) => !hidden(p.ws, r));
        return { ...p, repos: has, agent: quiet(p.ws, p.agent), lanes: p.lanes.map((l) => quiet(p.ws, l)), prs: prCounts(prs.filter((x) => x.ws === p.ws && has.includes(x.repo))), agents: agentCounts(agents.filter((a) => a.ws === p.ws && a.product === p.name)) };
      }),
      unavailable: v.unavailable.filter(part), reasons: Object.fromEntries(Object.entries(v.reasons || {}).filter(([s]) => part(s))) };
  };
  // what a copy shows now: as it was written while its files are the same (no read); else filtered by what they say now
  const copyNow = async (name, s, url) => (stampOf(s.paths) === s.files ? s.v : shownNow(name, s.v, await workspaceRows(), url, { moved: true }));
  // the answer for a screen with no copy and no live answer within the wait: its parts empty, each named in `loading`
  const placeholderOf = (name, url, req) => {
    const at = new Date().toISOString();
    if (name === 'news') return { at, seen: seenAt(req, url), new: 0, items: [], loading: ['news'], unavailable: [] };
    if (name === 'decisions') return { at, items: [], deferred: [], loading: ['decisions'], unavailable: [] };
    if (name === 'pipelines') return { at, workspaces: [], products: [], loading: ['pipelines'], unavailable: [] };
    if (name === 'pulls') return { at, workspaces: [], state: 'open', prs: [], loading: ['pulls'], unavailable: [], reasons: {} };
    if (name === 'runs') return { at, workspaces: [], latest: null, products: [], runs: [], recurring: [], refusal: null, loading: ['runs'], unavailable: [] };
    if (name === 'checkpoint') return { at, workspaces: [], products: [], first: null, calls: [], loading: ['checkpoint'], unavailable: [] };
    if (name === 'shared') return { at, file: null, agents: [], error: null, loading: ['shared'] };
    if (name === 'talk') return { at, provider: null, label: null, configured: null, line: null, budget: null, check: null, voices: [], products: [], loading: ['talk'] };
    if (name === 'accounts') return { at, set: null, ok: null, applied: null, apply_waits: false, faults: [], warnings: [], default_pool: null, default_overflow: null,
      pools: [], accounts: [], workspaces: [], core: { pool: null, from: null }, usage: null, error: null, unavailable: [], loading: ['gateway', 'usage'] };
    return { at, workspaces: [], registry: [], products: [], agents: [], prs: [], needsYou: null, usage: null, box: { host: '' }, saved: false,
      loading: HOME_READS, unavailable: [] };
  };
  // the answer a copy gives at once: marked, and naming what is still read; news counts what is new for THIS browser
  const copyAnswer = (name, v, s, url, req) => {
    const out = { ...v, saved: true, as_of: s.at, loading: LOADING_OF(name, v) };
    if (name === 'home') out.away = awayStatus();
    if (name === 'news') { out.seen = seenAt(req, url); out.new = v.items.filter((i) => i.ts > out.seen).length; }
    return out;
  };
  // what a copy keeps: the answer as it was read - nothing that belongs to this ask or this browser
  const copyable = (v) => { const out = { ...v }; for (const k of ['away', 'seen', 'new', 'saved', 'as_of', 'last_good_as_of', 'from_copy']) delete out[k]; return withoutSecrets(out); };
  const written = new Set();
  const settled = new Set();
  // the screens a live read has answered in this process, whole or with parts still being read
  const answered = new Set();
  // the screens this process has read well once
  const readHere = new Set();
  const behindNow = new Set();
  // One copy, filtered by the rules of the stamp it carries: the stamp is taken, then the files are read (kept parsed while they
  // are unchanged), so a file that moves in between leaves a stamp that no longer stands and the copy is filtered again when it
  // is served. An answer made under other workspaces than the files name now, or whose rules cannot be read now and could then,
  // is not kept: the next one is.
  const keepCopy = async (name, key, v, wss, url, at, failed) => {
    const sk = `${name}:${key}`;
    const first = !written.has(sk);
    if (!first && !saved.due(name, key)) return;
    const mine = (all) => (name === 'pipeline' ? pick(all, url.searchParams.get('ws') || '') : BOX_WIDE.has(name) ? all : pick(all, scopeKey(name, url)));
    const before = mine(await workspaceRows());
    if (!before) return;
    const meta = copyMeta(name, before);
    const all = await workspaceRows();
    const now = mine(all);
    const was = new Map(wss.map((w) => [w.name, w]));
    if (!now || now.length !== wss.length || !now.every((w) => was.has(w.name) && (Array.isArray(w.readOnly) || !Array.isArray(was.get(w.name).readOnly)))) return;
    const cards = cache?.decisions?.v;
    const needs = name === 'home' && v.needsYou && Array.isArray(cards) ? needsOf(cards.filter((d) => d && !withheldCard(d, all)), now, filterOf(url) === 'all') : null;
    const out = shownNow(name, v, all, url, { needs });
    if (out && saved.write(name, key, copyable(out), at, { force: first, failed, extra: meta })) written.add(sk);
  };
  let keeping = Promise.resolve();
  // a whole answer (nothing still read) settles its screen for this process and is saved; a part still read is neither. The
  // answer never waits for its copy
  const settleAndSave = (name, key, v, wss, url) => {
    // a part still read, or one taken from a copy, is not a whole answer of the box: neither settles the screen nor is kept
    if (!v || (v.loading && v.loading.length) || (v.from_copy && v.from_copy.length)) return;
    const sk = `${name}:${key}`;
    // A FAILED WHOLE ANSWER SETTLES THE SCREEN (b272), as b108 had it: the box has answered for this process, so a copy is no
    // longer offered as being read again, and the page names the failure with the copy's time (afterLive). It is not KEPT: a
    // failure never replaces the copy a good answer saved (Inbox's list too).
    settled.add(sk);
    if (v.error || (Array.isArray(v.unavailable) && v.unavailable.includes(name))) return;
    readHere.add(sk);
    // a home whose roster failed is answered live but not kept: a copy of no agents would read as the box's truth
    if (name === 'home' && Array.isArray(v.unavailable) && v.unavailable.includes('agents')) return;
    // cards whose PRs are still being read are live, but no copy: the next answer has them whole
    if (name === 'decisions' && !riskRead(v)) return;
    const at = Date.parse(name === 'pipeline' ? v.read_at : v.at) || Date.now();
    const failed = Array.isArray(v.unavailable) ? [...v.unavailable].sort() : [];
    saved.note(name, key, failed);
    keeping = keeping.then(() => keepCopy(name, key, v, wss, url, at, failed)).catch(() => {});
  };
  // A LIST'S COPY FILLS ONLY THE PARTS A LIVE READ STILL HOLDS: the copy's rows of those repos (pulls) or workspaces (runs), each
  // once, in the order the live list keeps. Everything the live read has is the live read's own, and the parts named are named.
  const listCopy = (name, v, c, s, loading) => {
    // a workspace whose runs are in and only read again is live: its own rows stand alone
    const inNow = new Set(name === 'runs' ? v.products.filter((p) => p.state === 'read').map((p) => `runs:${p.ws}`) : []);
    const parts = loading.filter((l) => (name === 'pulls' ? l.startsWith('prs:') : l.startsWith('runs:') && !inNow.has(l)));
    if (!parts.length) return v;
    const idOf = (x) => (name === 'pulls' ? `${x.ws}|${x.repo}|${x.number}` : `${x.ws}|${x.product}|${x.id}`);
    const wanted = (x) => parts.includes(name === 'pulls' ? `prs:${x.repo}` : `runs:${x.ws}`);
    const rows = name === 'pulls' ? v.prs : v.runs;
    const have = new Set(rows.map(idOf));
    const merged = [...rows, ...(name === 'pulls' ? c.prs : c.runs).filter((x) => wanted(x) && !have.has(idOf(x)))];
    if (name === 'pulls') merged.sort((a, b) => a.ws.localeCompare(b.ws) || String(a.product).localeCompare(String(b.product)) || a.repo.localeCompare(b.repo) || b.number - a.number);
    else merged.sort((a, b) => Number(b.status !== 'done') - Number(a.status !== 'done') || (Date.parse(b.updated_at) || 0) - (Date.parse(a.updated_at) || 0));
    return { ...v, ...(name === 'pulls' ? { prs: merged } : { runs: merged }), from_copy: parts, as_of: s.at };
  };
  // A LIVE ANSWER WITH PARTS STILL BEING READ, before its screen has had a whole one: only those parts are the copy's, named in
  // `from_copy` with the copy's time (`as_of`), so one slow source holds back nothing but itself. Everything read is live.
  const overCopy = async (name, key, v, url, req) => {
    const loading = v.loading || [];
    if (!loading.length || name === 'pipelines') return v;
    const s = copyOf(name, key);
    const c = s && (await copyNow(name, s, url));
    if (!c) return v;
    if (name === 'pulls' || name === 'runs') return listCopy(name, v, c, s, loading);
    // the accounts' gateway is live: only the usage a read still holds is the copy's, named in from_copy with its time. A
    // gateway already from a copy keeps its time too (the earlier of the two)
    if (name === 'accounts') {
      if (!(loading.includes('usage') && !v.usage && c.usage)) return v;
      const gateway = (v.from_copy ?? []).includes('gateway');
      return { ...v, usage: c.usage, from_copy: [...(v.from_copy ?? []), 'usage'], as_of: gateway ? [v.as_of, s.at].sort()[0] : s.at };
    }
    // the shared agents: the whole list is the copy's until its read lands
    if (name === 'shared') return loading.includes('shared') ? { ...v, agents: c.agents, from_copy: ['shared'], as_of: s.at } : v;
    // a talk status and the Risk checkpoint are whole answers (their reads report no part still read): nothing is left to the copy
    if (name === 'talk' || name === 'checkpoint') return v;
    // one part only, and nothing of it yet
    if (name === 'decisions') return v.items === null ? copyAnswer(name, c, s, url, req) : v;
    if (name === 'news') {
      // what happened stays so: the rows of before are kept with the new ones, each once
      const id = (i) => JSON.stringify([i.ws, i.kind, i.text]);
      const have = new Set(v.items.map(id));
      const more = c.items.filter((i) => !have.has(id(i)));
      if (!more.length) return v;
      const items = [...v.items, ...more].sort((x, y) => (x.ts < y.ts ? 1 : x.ts > y.ts ? -1 : 0)).slice(0, NEWS_KEEP);
      return { ...v, items, new: items.filter((i) => i.ts > v.seen).length, from_copy: loading, as_of: s.at };
    }
    const from = [];
    const out = { ...v };
    const had = new Map(c.products.map((p) => [`${p.ws}/${p.name}`, p]));
    const each = (fn) => { out.products = out.products.map((p) => { const h = had.get(`${p.ws}/${p.name}`); return h ? fn(p, h) : p; }); };
    if (loading.includes('decisions') && !v.needsYou && c.needsYou) { out.needsYou = c.needsYou; from.push('decisions'); }
    if (loading.includes('usage') && !v.usage && c.usage) { out.usage = c.usage; from.push('usage'); }
    if (loading.includes('fleet')) {
      out.box = c.box; from.push('fleet');
      each((p, h) => ({ ...p, repos: h.repos.length ? h.repos : p.repos, worktrees: p.worktrees ?? h.worktrees, agent: p.agent && h.agent ? { ...p.agent, model: p.agent.model ?? h.agent.model } : p.agent }));
    }
    // a roster held in this process is given meanwhile by home itself
    if (loading.includes('agents') && !v.agents.length && c.agents.length) {
      out.agents = c.agents; from.push('agents');
      each((p, h) => ({ ...p, agent: h.agent, lanes: h.lanes, agents: h.agents }));
    }
    // the PRs of each repo whose list is not in: one read in this process stands, also when it is empty
    const byName = new Map((await workspaces()).map((w) => [w.name, w]));
    const read = (ws, repo) => { const w = byName.get(ws); const r = w && w.repos.find((x) => x && x.name === repo); return !!r && !!heldList(openKey(w, r)); };
    const unread = c.prs.filter((p) => (loading.includes('prs') || loading.includes(`prs:${p.repo}`)) && !read(p.ws, p.repo));
    if (unread.length) { out.prs = [...v.prs, ...unread]; from.push(...loading.filter((l) => l === 'prs' || l.startsWith('prs:'))); }
    if (unread.length || loading.includes('fleet')) {
      out.products = out.products.map((p) => ({ ...p, prs: prCounts(out.prs.filter((x) => x.ws === p.ws && p.repos.includes(x.repo))) }));
      out.prs = out.prs.map((p) => ({ ...p, product: p.product ?? out.products.find((x) => x.ws === p.ws && x.repos.includes(p.repo))?.name ?? null }));
    }
    return from.length ? { ...out, from_copy: from, as_of: s.at } : v;
  };
  // a live answer that failed after a copy: a whole feed's failure (Inbox's list) is the copy's list with the failure named;
  // a part's failure on Home is the live answer with the copy's time as the last good one. A LIST NAMES THE PART IT COULD NOT
  // READ AND HAS NONE OF ITS ROWS (b272), so it gives no last good time: that would vouch for rows that are not there. The
  // accounts give one while the pools they show are from before the gateway's failure: those pools' own time.
  const afterLive = async (name, key, v, url, req) => {
    // a whole feed that failed (its own name in `unavailable`, or shared agents' `error`) is the copy's with the failure named;
    // a list this process has read is newer than the copy and stands. The shared agents' copy stands in only until this
    // process has read them once: a file that breaks later is cel's own words and no agents, as cel then takes none from it
    const whole = !!v && !(name === 'decisions' && v.items !== null)
      && ((Array.isArray(v.unavailable) && v.unavailable.includes(name)) || (name === 'shared' && !!v.error && !readHere.has(`${name}:${key}`)));
    if (!v || !(whole || (Array.isArray(v.unavailable) && v.unavailable.length))) return v;
    const s = copyOf(name, key);
    if (!s) return v;
    if (whole) {
      const c = await copyNow(name, s, url);
      if (c) return { ...copyAnswer(name, c, s, url, req), loading: [], unavailable: v.unavailable ?? [], error: v.error ?? null, last_good_as_of: s.at };
    }
    if (name === 'accounts') return v.unavailable.includes('gateway') && v.set !== null && v.as_of ? { ...v, last_good_as_of: v.as_of } : v;
    if (name === 'pulls' || name === 'runs' || name === 'checkpoint') return v;
    return { ...v, last_good_as_of: s.at };
  };
  // the voices and talks of a workspace read live: a failed read is said as one, so the copy can name it with its time
  const talkRead = async (url) => {
    try { return await talkStatus(url); } catch { return { at: new Date().toISOString(), unavailable: ['talk'] }; }
  };
  // the live answer of one screen: a whole answer settles it and is saved. EVERY ASK RUNS ITS OWN: the feeds under it join
  // and order their reads, and an ask given another's answer would miss what changed since that one began.
  const liveRun = async (name, key, req, url) => {
    const all = await workspaces();
    const wss = name === 'pipeline' ? pick(all, url.searchParams.get('ws') || '') : BOX_WIDE.has(name) ? all : pick(all, scopeKey(name, url));
    if (!wss || (name === 'pipeline' && wss.length !== 1)) return { code: 400, error: 'unknown workspace' };
    let v;
    if (name === 'pipeline') {
      const r = await pipelineFeed(url);
      if (r.error) return { code: r.code, error: r.error };
      v = r.v;
    } else if (name === 'accounts') {
      v = await accountsFeed();
    } else if (name === 'shared') {
      v = await sharedFeed();
    } else if (name === 'talk') {
      v = await talkRead(url);
    } else {
      const r = await answer(name, req, url, wss);
      if (!r) return { code: 502, error: `${name} did not answer` };
      v = r.v;
    }
    settleAndSave(name, key, v, wss, url);
    const out = settled.has(`${name}:${key}`) ? v : await overCopy(name, key, v, url, req);
    return { code: 200, v: await afterLive(name, key, out, url, req) };
  };
  // the live read behind a copy, one at a time per screen: its answer is given to nobody, so the open pages are told there is
  // one (they ask again at once, not at their next look), and from then on every ask is answered live, with only the parts
  // still being read from the copy. A read that failed is asked for again at the pages' own pace, never in a loop of its own.
  const readBehind = (name, key, req, url) => {
    const sk = `${name}:${key}`;
    if (behindNow.has(sk)) return;
    behindNow.add(sk);
    liveRun(name, key, req, url).then((r) => { if (r.code === 200) answered.add(sk); }).catch(() => {})
      .finally(() => { behindNow.delete(sk); if (answered.has(sk)) arrived(0); });
  };
  // one screen's answer: the copy at once until a live read has answered it (one starts behind the copy); then the live
  // answer, which waits as its feeds do and keeps the rows they hold.
  const savedRoute = async (name, req, url) => {
    const key = name === 'pipeline' ? `${url.searchParams.get('ws') || ''}.${url.searchParams.get('product') || ''}` : BOX_WIDE.has(name) ? 'box' : scopeKey(name, url);
    const isSettled = settled.has(`${name}:${key}`);
    const fromCopy = async () => {
      const s = isSettled ? null : copyOf(name, key);
      const v = s && (await copyNow(name, s, url));
      return v ? { code: 200, v: copyAnswer(name, v, s, url, req) } : null;
    };
    if (!answered.has(`${name}:${key}`)) {
      const c = await fromCopy();
      if (c) { readBehind(name, key, req, url); return c; }
    }
    // These feeds bound each of their own reads by the wait and name in `loading` what is not in, so they are awaited: a second
    // limit here, as long as theirs, ran out as the answer came, and the whole copy stood for as long as the slowest part took.
    const live = liveRun(name, key, req, url);
    if (isSettled || BOUNDED.has(name)) return live;
    // no copy and no answer yet: within the page's wait, nothing in, named in `loading` (the read goes on behind)
    const got = await within(live, FAST_WAIT());
    if (got && got.v) return got.v;
    const c = await fromCopy();
    if (c) return c;
    if (name !== 'pipeline') return { code: 200, v: placeholderOf(name, url, req) };
    return { code: 200, v: { ws: url.searchParams.get('ws') || '', product: url.searchParams.get('product') || '', file: '', text: null, valid: false,
      problems: [], pipeline: null, example: null, loading: ['pipeline'], read_at: new Date().toISOString() } };
  };
  // the talk status (GET /api/talk/status) answered from its copy at once while it is read again, as the screens are (talk.mjs builds it)
  const talkRoute = async (req, res, url) => sendSaved(res, await savedRoute('talk', req, url));
  const sendSaved = (res, out) => {
    if (out.code !== 200) { res.writeHead(out.code, { 'content-type': 'text/plain', 'cache-control': 'no-store' }).end(out.error || 'unknown workspace'); return; }
    res.writeHead(200, { 'content-type': 'application/json', 'cache-control': 'no-store' }).end(JSON.stringify(out.v));
  };

  // true when the request was ours
  const handle = async (req, res, readBody) => {
    if (!String(req.url || '').startsWith('/api/v2/')) return false;
    startWarm();
    const url = new URL(req.url, 'http://localhost');
    const name = url.pathname.slice('/api/v2/'.length);
    if (req.method === 'POST') {
      if (name === 'seen') { const at = markSeen(req, res); json(res, 200, { at }); return true; }
      if (name === 'act') {
        let body;
        try { body = await readBody(req, 8000); } catch { res.writeHead(400, outcomeHeaders(400)).end('invalid request body'); return true; }
        const [code, text, kind] = await act(req, res, body);
        if (code === 200) feedDrop();
        res.writeHead(code, { 'content-type': 'text/plain', ...outcomeHeaders(code, kind) }).end(text);
        return true;
      }
      // a draft of a product's pipeline file: checked, or saved (the owner's)
      if (name === 'pipeline/check' || name === 'pipeline/save') {
        let body;
        try { body = await readBody(req, DRAFT_MAX * 2); } catch { res.writeHead(400, outcomeHeaders(400)).end('invalid request body'); return true; }
        const [code, text, kind] = await pipelineDraft(body, name === 'pipeline/save');
        if (code === 200 && name === 'pipeline/save') feedDrop();
        res.writeHead(code, { 'content-type': code === 200 || code === 409 ? 'application/json' : 'text/plain', 'cache-control': 'no-store', ...outcomeHeaders(code, kind) }).end(text);
        return true;
      }
      // the owner's ask made a run of a product's pipeline (the owner's)
      if (name === 'pipeline/start') {
        let body;
        try { body = await readBody(req, ASK_MAX * 2); } catch { res.writeHead(400, outcomeHeaders(400)).end('invalid request body'); return true; }
        const [code, text, kind] = await pipelineStart(body);
        res.writeHead(code, { 'content-type': code === 200 ? 'application/json' : 'text/plain', 'cache-control': 'no-store', ...outcomeHeaders(code, kind) }).end(text);
        return true;
      }
      // the owner stops a run from the Runs screen (the owner's alone: cel refuses an agent)
      if (name === 'run/stop') {
        let body;
        try { body = await readBody(req, 8000); } catch { res.writeHead(400, outcomeHeaders(400)).end('invalid request body'); return true; }
        const [code, text, kind] = await runStop(body);
        res.writeHead(code, { 'content-type': code === 200 ? 'application/json' : 'text/plain', 'cache-control': 'no-store', ...outcomeHeaders(code, kind) }).end(text);
        return true;
      }
      // the owner's rank, sign-off and drop of a backlog item (the Backlog screen), through cel backlog
      if (name === 'backlog/act') {
        // the owner's writes only: a dashboard an agent started is refused, as Land all approved is (actions.mjs agentMarkOf)
        const mark = agentMarkOf(process.env);
        if (mark) { res.writeHead(403, { 'content-type': 'text/plain', 'cache-control': 'no-store', ...outcomeHeaders(403) }).end(`a backlog change is the owner's, and this dashboard is an agent's (${mark}) - nothing changed`); return true; }
        let body;
        try { body = await readBody(req, 8000); } catch { res.writeHead(400, outcomeHeaders(400)).end('invalid request body'); return true; }
        const [code, text, kind] = await backlogAct(body);
        res.writeHead(code, { 'content-type': 'text/plain', 'cache-control': 'no-store', ...outcomeHeaders(code, kind) }).end(text);
        return true;
      }
      // the owner's Save and Apply of the gateway pools (the Accounts screen)
      if (name === 'accounts/save') {
        let body;
        try { body = await readBody(req, ACCOUNTS_MAX * 2); } catch { res.writeHead(400, outcomeHeaders(400)).end('invalid request body'); return true; }
        if (!isObj(body)) { res.writeHead(400, { 'content-type': 'text/plain', ...outcomeHeaders(400) }).end('a save is the pool settings as an object'); return true; }
        const [code, text, kind] = await accountsSave(Object.fromEntries(POOL_KEYS.filter((k) => body[k] !== undefined).map((k) => [k, body[k]])));
        res.writeHead(code, { 'content-type': [200, 202, 409].includes(code) ? 'application/json' : 'text/plain', 'cache-control': 'no-store', ...outcomeHeaders(code, kind) }).end(text);
        return true;
      }
      // the owner's switch of one gateway account on or off (the Accounts screen): cel's verb; a dashboard an agent started refuses it
      if (name === 'accounts/switch') {
        const mark = agentMarkOf(process.env);
        if (mark) { res.writeHead(403, { 'content-type': 'text/plain', 'cache-control': 'no-store', ...outcomeHeaders(403) }).end(`an account switch is the owner's, and this dashboard is an agent's (${mark}) - nothing changed`); return true; }
        let body;
        try { body = await readBody(req, 2000); } catch { res.writeHead(400, outcomeHeaders(400)).end('invalid request body'); return true; }
        const [code, text, kind] = await accountSwitch(body);
        res.writeHead(code, { 'content-type': code === 200 || code === 409 ? 'application/json' : 'text/plain', 'cache-control': 'no-store', ...outcomeHeaders(code, kind) }).end(text);
        return true;
      }
      // the list an apply would stop serving, before the owner is asked (the Accounts screen's question)
      if (name === 'accounts/apply-plan') {
        const [code, text, kind] = await accountsApplyPlan();
        res.writeHead(code, { 'content-type': [200, 202, 409].includes(code) ? 'application/json' : 'text/plain', 'cache-control': 'no-store', ...outcomeHeaders(code, kind) }).end(text);
        return true;
      }
      // the owner's apply; `confirm` is the sum of the list he was shown (absent when nothing needs his word)
      if (name === 'accounts/apply') {
        let body;
        try { body = await readBody(req, 200); } catch { res.writeHead(400, outcomeHeaders(400)).end('invalid request body'); return true; }
        const confirm = isObj(body) && body.confirm !== undefined ? body.confirm : '';
        if (confirm !== '' && (typeof confirm !== 'string' || !CONFIRM_SUM.test(confirm))) {
          res.writeHead(400, { 'content-type': 'text/plain', ...outcomeHeaders(400) }).end('a confirm is the 16-character sum the apply showed');
          return true;
        }
        const [code, text, kind] = await accountsApply(confirm);
        res.writeHead(code, { 'content-type': [200, 202, 409].includes(code) ? 'application/json' : 'text/plain', 'cache-control': 'no-store', ...outcomeHeaders(code, kind) }).end(text);
        return true;
      }
      // the owner's enable, disable, run, add and set-workspace of a bot (the Bots page): cel's own verb; a dashboard an agent started refuses each
      if (name === 'bots/enable' || name === 'bots/disable' || name === 'bots/run' || name === 'bots/add' || name === 'bots/set-workspace') {
        const mark = agentMarkOf(process.env);
        if (mark) { res.writeHead(403, { 'content-type': 'text/plain', 'cache-control': 'no-store', ...outcomeHeaders(403) }).end(`a bot is the owner's, and this dashboard is an agent's (${mark}) - nothing changed`); return true; }
        let body;
        try { body = await readBody(req, 4000); } catch { res.writeHead(400, outcomeHeaders(400)).end('invalid request body'); return true; }
        const [code, text, kind] = name === 'bots/add' ? await botAdd(body) : name === 'bots/set-workspace' ? await botSetWorkspace(body) : await botAct(name.slice('bots/'.length), body);
        res.writeHead(code, { 'content-type': 'text/plain', 'cache-control': 'no-store', ...outcomeHeaders(code, kind) }).end(text);
        return true;
      }
      // a change to one setting, or the check of it (the Settings screen): one cel verb, the owner's
      if (name === 'settings/check' || name === 'settings/save') {
        if (name === 'settings/save') {
          const mark = agentMarkOf(process.env);
          if (mark) { json(res, 403, { ok: false, message: `a settings change is the owner's, and this dashboard is an agent's (${mark}) - nothing changed` }); return true; }
        }
        let body;
        try { body = await readBody(req, 4000); } catch { res.writeHead(400, outcomeHeaders(400)).end('invalid request body'); return true; }
        const [code, answer, kind] = await settingsWrite(body, name === 'settings/check');
        json(res, code, answer, kind);
        return true;
      }
      // a change to a subagent model, or the check of it (the Subagent models screen): one cel verb, the owner's
      if (name === 'subagents/check' || name === 'subagents/save') {
        if (name === 'subagents/save') {
          const mark = agentMarkOf(process.env);
          if (mark) { json(res, 403, { ok: false, message: `a subagent model change is the owner's, and this dashboard is an agent's (${mark}) - nothing changed` }); return true; }
        }
        let body;
        try { body = await readBody(req, 4000); } catch { res.writeHead(400, outcomeHeaders(400)).end('invalid request body'); return true; }
        const [code, answer, kind] = await subWrite(body, name === 'subagents/check');
        json(res, code, answer, kind);
        return true;
      }
      // a change to the skills (the Skills screen): one cel verb, the owner's
      if (name.startsWith('skills/')) {
        let body;
        try { body = await readBody(req, SKILL_TEXT_MAX * 2); } catch { res.writeHead(400, outcomeHeaders(400)).end('invalid request body'); return true; }
        const [code, answer, kind] = await skillsWrite(name.slice('skills/'.length), body);
        dropSkillKept();
        json(res, code, answer, kind);
        return true;
      }
      res.writeHead(404).end('not found');
      return true;
    }
    if (req.method !== 'GET') { res.writeHead(404).end('not found'); return true; }
    if (name === 'drive/list') { const l = await driveList(); if (!l) { res.writeHead(502).end('the agent inventory did not answer'); return true; } json(res, 200, l); return true; }
    if (name === 'drive/tail') {
      const orch = url.searchParams.get('orch') || '';
      if (!NAME.test(orch)) { res.writeHead(400).end('bad orch'); return true; }
      const since = url.searchParams.get('since');
      const t = await driveTail(orch, since && since.length <= 200 ? since : null);
      if (!t) { res.writeHead(404, { 'cache-control': 'no-store' }).end('no such orchestrator'); return true; }
      json(res, 200, t); return true;
    }
    if (name === 'drive/receipt') {
      const id = url.searchParams.get('id') || '';
      if (!/^\d{1,30}$/.test(id)) { res.writeHead(400).end('bad id'); return true; }
      const r = await driveReceipt(id);
      if (!r) { res.writeHead(404, { 'cache-control': 'no-store' }).end('no such message'); return true; }
      json(res, 200, r); return true;
    }
    // the box's shared agents, for the Runs screen: box-wide, whatever ?ws=
    if (name === 'shared') { sendSaved(res, await savedRoute(name, req, url)); return true; }
    // every setting cel reads, for the Settings screen: box-wide, whatever ?ws=
    if (name === 'settings') { json(res, 200, await settingsFeed()); return true; }
    // the task classes and their models, for the Subagent models screen: box-wide, whatever ?ws=
    if (name === 'subagents') { json(res, 200, await subFeed()); return true; }
    // the box's skills and their sets, for the Skills screen: box-wide, whatever ?ws=
    if (name === 'skills') { const env = await skillsFeed(); keepBody(res, env); json(res, 200, env); return true; }
    // one skill's text and files (cel skills show --json), for the Skills screen
    if (name === 'skill') {
      const pathQ = url.searchParams.get('path');
      const path = pathQ === null ? null : SKILL_PATH(pathQ);
      if (pathQ !== null && path === null) { res.writeHead(400).end('a path is an absolute folder path'); return true; }
      const r = await skillOf(url.searchParams.get('name') || '', path);
      if (r.error) { res.writeHead(r.code, { 'content-type': 'text/plain', 'cache-control': 'no-store' }).end(r.error); return true; }
      json(res, 200, r.v); return true;
    }
    // the declared bots and each one's state, last run, spend and latest report (the Bots page): box-wide, whatever ?ws=
    if (name === 'bots') { json(res, 200, await botsFeed()); return true; }
    // one bot's recent runs and report texts (the Bots page's detail)
    if (name === 'bots/detail') {
      const id = url.searchParams.get('id') || '';
      if (!BOT_ID.test(id)) { res.writeHead(400).end('a bot is named by its id'); return true; }
      const [code, v] = await botDetail(id);
      if (code !== 200) { res.writeHead(code, { 'content-type': 'text/plain', 'cache-control': 'no-store' }).end(v); return true; }
      json(res, 200, v); return true;
    }
    // the box's gateway accounts and pools (the Accounts screen): box-wide
    if (name === 'accounts') { sendSaved(res, await savedRoute(name, req, url)); return true; }
    // one run, and a step's agent terminal, for the Runs screen
    // the Pipeline file (the Pipelines screen) is SAVED FIRST: the copy at once while it is read again, else the live read in its wait
    if (name === 'pipeline') { sendSaved(res, await savedRoute(name, req, url)); return true; }
    if (name === 'run' || name === 'run-pane') {
      const r = await (name === 'run' ? runFeed(url) : paneFeed(url));
      if (r.error) { res.writeHead(r.code, { 'content-type': 'text/plain', 'cache-control': 'no-store' }).end(r.error); return true; }
      json(res, 200, r.v); return true;
    }
    // the snapshot answers a cold start without waiting for the workspace list
    if (name === 'snapshot') {
      const s = await snapshot(req, url);
      if (!s) { res.writeHead(400).end('unknown workspace'); return true; }
      json(res, 200, s); return true;
    }
    // one visual of a PR on the Pull requests screen, read by the token the pulls feed named (pulls.mjs): a file of its
    // shots folders, or a file its own diffmedia record names, read at its head
    if (name === 'pr-media') {
      const got = await pullCards.media(url.searchParams.get('src') || '');
      if (!got.ok) { res.writeHead(got.code, { 'content-type': 'text/plain', 'cache-control': 'no-store' }).end(got.text); return true; }
      sendMedia(req, res, got);
      return true;
    }
    // the screen feeds that have a copy from before a restart answer at once from it (SAVED FIRST), before any read of the
    // workspaces: a cold start does not wait on the registry, the workspace files or the reads behind them
    if (savedFor(name, url)) { sendSaved(res, await savedRoute(name, req, url)); return true; }
    // one item whole (the Backlog screen's link, b275): 200 with it; 404 only once its workspace's backlog and archive are read
    // and hold no such item, or the first answer does not name the workspace; 503 with words while either is still read
    if (name === 'backlog/item') {
      const product = url.searchParams.get('product') || '';
      const id = url.searchParams.get('id') || '';
      const ws = url.searchParams.get('ws') || '';
      if (!WORD.test(product) || !BL_ID.test(id)) { res.writeHead(400).end('an item is named by its workspace, product and id'); return true; }
      if (!(await workspaces()).some((w) => w.name === ws)) { res.writeHead(404, { 'cache-control': 'no-store' }).end('no such workspace in this backlog'); return true; }
      const wss = await scope(url);
      const got = backlogItemAnswer((await answer('backlog', null, url, wss)).v, { ws, product, id });
      if (got.code === 200) { json(res, 200, got.body); return true; }
      res.writeHead(got.code, { 'cache-control': 'no-store' }).end(got.words);
      return true;
    }
    const wss = await scope(url);
    if (!wss) { res.writeHead(400).end('unknown workspace'); return true; }
    // what the Risk page asks for after its first answer
    if (name.startsWith('checkpoint/')) {
      const part = name.slice('checkpoint/'.length);
      const cards = part === 'cards' ? ckArr(await visibleCards(await decisions())) : [];
      const v = riskPart(part, await checkpointWhole(wss), url.searchParams, cards);
      if (!v) { res.writeHead(404).end('not in the checkpoint record'); return true; }
      json(res, 200, v); return true;
    }
    // The Backlog screen's parts, asked after its first answer (backlog.mjs): the finished items, the archive or every item as
    // rows, the week's verdicts, and one item whole. Each is cut from the read the first answer is cut from.
    if (name === 'backlog/list') {
      const part = url.searchParams.get('part') || '';
      if (!PARTS.includes(part)) { res.writeHead(400).end('a backlog list is done, archived, all or week'); return true; }
      json(res, 200, backlogList((await answer('backlog', null, url, wss)).v, part)); return true;
    }
    if (name === 'backlog/search') {
      const words = (url.searchParams.get('q') || '').slice(0, 200).split(/\s+/).filter(Boolean);
      if (!words.length || words.some((w) => w.startsWith('-'))) { res.writeHead(400).end('a search is words, none starting with -'); return true; }
      json(res, 200, await backlogSearch(wss, words)); return true;
    }
    if (!FEED_NAMES.has(name)) { res.writeHead(404).end('not found'); return true; }
    if (snapAsk.has(filterOf(url))) snapAsk.set(filterOf(url), Date.now());
    const r = await answer(name, req, url, wss);
    res.writeHead(200, { 'content-type': 'application/json', 'cache-control': 'no-store', 'x-cel-computed-at': new Date(r.at).toISOString() })
      .end(JSON.stringify(name === 'backlog' ? backlogFirst(r.v) : r.v));
    return true;
  };
  // keep the slow passes warm so a request never waits on gh or quota. Not services: its runs are kept for 8 s (once), so
  // a warm-up every five minutes left nothing for the Services screen to use, and cost a `cel services` per workspace in
  // one minute (b167). The Services feed is kept warm by feedWarm while a page asks for it.
  const warm = async () => {
    try {
      await quota();
    } catch { /* a failed warm-up is retried next interval */ }
  };
  // The repo lists are asked every minute (b167): a list not yet due is served from its cache and starts nothing, so each
  // list is read in the minute it comes due (its own lifetime, repoTtl), not on one tick with every other list due by then.
  const warmLists = async () => {
    try {
      const wss = await workspaces();
      await Promise.all([merged(wss), open(wss)]);
    } catch { /* a failed warm-up is retried next interval */ }
  };
  // Started by the first v2 request, not at boot: a dashboard nobody opens
  // the v2 page on has no reason to spend gh rate limit or run `cel quota`.
  let warming = false;
  const startWarm = () => {
    if (warming) return;
    warming = true;
    setTimeout(warm, 0).unref();
    setTimeout(warmLists, 0).unref();
    setInterval(warm, Number(process.env.CEL_DASH_WARM_MS) || 300000).unref();
    setInterval(warmLists, Number(process.env.CEL_DASH_LIST_WARM_MS) || 60000).unref();
    setInterval(feedWarm, Number(process.env.CEL_DASH_FEED_WARM_MS) || 5000).unref();
  };
  // test seam: drop the slow caches so a test can watch a cold start
  if (process.env.CEL_TESTING) process.on('SIGUSR2', () => { for (const k of Object.keys(flights)) delete flights[k]; backoff.clear(); feedDrop(); });
  // Drop only the layers that compose PRs, including Classic's per-workspace copy. A PR change re-reads
  // only its own repo's lists (b167: one PR landed anywhere re-read every repo's, 60 children in a minute);
  // the composed layers are rebuilt from the kept lists at no cost. A marker naming no repo drops them all.
  let prVersion = prChangedAt();
  function checkPrs() {
    const next = prChangedAt();
    if (next !== prVersion) {
      const repos = new Set(prChangedRepos(prVersion));
      prVersion = next;
      const listOfKey = (k) => k.split(':')[2];
      for (const k of Object.keys(flights)) {
        if (/^(home:open:|homefeed:|pulls:home:)/.test(k)) delete flights[k];
        else if (k.startsWith('prs:') && (!repos.size || repos.has(listOfKey(k)))) delete flights[k];
      }
      for (const k of Object.keys(cache)) if (k.startsWith('prs:')) delete cache[k];
      for (const [k, f] of [...feeds]) {
        if (/^(pulls|merges|cycle|heat):/.test(k)) feeds.delete(k);
        // Activity stays on the page while the landed PR is read
        else if (k.startsWith('activity:')) feedMoved(f);
      }
    }
    return next;
  }
  // Match lib/rex.sh: a managed turn changes its launch receipt, or its
  // sandbox receipt. Only watch sandboxes named by launches. A process can
  // exit without rewriting its receipt. Herdr changes come via the steward's
  // latest pane sample, not its timestamp or the box's fluctuating load.
  const rexDir = process.env.CEL_REX_STATE || (process.env.CEL_TESTING ? join(tmpdir(), 'cel-rex') : join(process.env.XDG_STATE_HOME || join(homedir(), '.local/state'), 'cel/rex'));
  const receipts = join(process.env.XDG_DATA_HOME || join(homedir(), '.local/share'), 'cel/sandbox/receipts');
  let launches, pids = [], sandboxes = [];
  function rosterStamp() {
    const files = listOf(rexDir, /\.json$/).sort();
    const current = stampOf(files);
    if (current !== launches) {
      launches = current;
      pids = [];
      sandboxes = [];
      for (const f of files) {
        try {
          const { pid, sandbox } = JSON.parse(readFileSync(f, 'utf8'));
          if (Number.isInteger(pid) && pid > 0) pids.push(`/proc/${pid}`);
          if (typeof sandbox === 'string' && /^[A-Za-z0-9_-]+$/.test(sandbox)) sandboxes.push(join(receipts, `${sandbox}.json`));
        } catch { /* the roster reader decides whether a receipt is usable */ }
      }
    }
    const panes = readJsonl(SAMPLES()).at(-1)?.panes || [];
    return `${current}|${pids.map((p) => existsSync(p) ? 1 : 0).join('')}|${stampOf(sandboxes)}|${JSON.stringify(panes)}`;
  }
  let roster, homeSaid, reviewsSeen;
  function liveSnapshot() {
    const wss = flights.v2ws?.v || [];
    const pr = checkPrs();
    const inbox = stampOf(decisionFiles(wss));
    const backlog = stampOf(productBacklogFiles(wss));
    const pipelines = stampOf(pipelineFilesOf(wss));
    const runs = stampOf(runEventFiles(wss)) + pipelines;
    // Stat only on a quiet tick. The notified page's GET does the actual
    // keyed read. Don't notify inside the cache's re-read floor.
    const next = rosterStamp();
    const e = cache.agents;
    roster ??= e?.probe ?? next;
    const early = next !== roster && e && e.probe !== next ? REREAD_FLOOR() - (Date.now() - (e.bad ? e.t : e.began)) : 0;
    // seen inside the re-read floor: looked at again as it ends, not up to a second after
    if (early > 0) lookIn(early + 5);
    if (next !== roster && early <= 0) roster = next;
    // the ask it brings starts the approvals read; what that finds is said by `approvals`
    const reviews = stampOf(wss.filter((ws) => ws.path).map(reviewsFile));
    if (reviews !== reviewsSeen) { if (reviewsSeen !== undefined) dropPulls(); reviewsSeen = reviews; }
    const home = `${pr}|${inbox}|${roster}|${arrivals}|${reviews}|${stampOf([join(afkDir(), 'state.json')])}`;
    // the ask this push brings is not answered with the Home composed before it
    if (home !== homeSaid) { homeSaid = home; for (const k of Object.keys(flights)) if (k.startsWith('homefeed:')) delete flights[k]; }
    const late = `|${arrivals}`;
    return { skills: checkSkills(), home, decisions: inbox + late, checkpoint: inbox + late, backlog: backlog + late, accounts: late, shared: late, talk: late,
      runs: runs + late, run: runs + late, pipelines: pipelines + late, pulls: `${pr}|${pullsLate}`, news: home + backlog + runs, shell: home, teams: roster };
  }
  return { handle, talkRoute, openFor, pipelineStart, ownerStarts, dropFeeds: feedDrop, visibleCards, withheldPr, liveSnapshot, onLiveNews, arrived, owed, rosterStamp };
};
