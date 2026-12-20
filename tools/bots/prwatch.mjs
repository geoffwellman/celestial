// THE PR EVENTS A TRIGGERED BOT WAITS FOR (docs/bots-contract.md, host slice 2): pr_opened, pr_updated and pr_merged,
// noted ONCE PER TRANSITION in <bots state>/events.jsonl (events.mjs emit), from what cel's own forge verb says.
// The bots timer (lib/steward_timer.sh, cel-steward-bots) runs this before each `cel bot tick`.
//
// HOW A TRANSITION IS SEEN ONCE. <state>/prs.json keeps, per watched repo, each PR's last state and head as the forge
// gave them. Each look lists the repo's PRs touched since two days ago (`cel pr list <repo> all --since`), compares, and
// notes only what changed: a PR not seen before that is open (pr_opened) or already merged (pr_opened, then
// pr_merged), an open PR whose head moved (pr_updated), a PR now merged that was not (pr_merged), a closed one opened
// again (pr_opened). The same state on the next look is no transition. A repo's first look only records what is there:
// a newly watched repo floods nobody. An open PR the listing no longer shows (nothing touched it) is kept; a closed or
// merged one is let go. A repo the forge cannot list is said and left as it was.
// The ledger also keeps how long events.jsonl was when it was saved. A record of the same transition already past
// that point - a look cut off after it noted but before it saved, or a trusted hook's `cel bots event` - is not
// noted again.
//
// It asks the forge only for repos some bot waits on: an enabled, triggered bot whose run.on names a PR event, over
// the repos it watches (readers.mjs watchedRepos). With none, nothing is asked. Two looks never overlap: the second
// exits busy. A record is {at, event, workspace, repo, pr, product?} - which PR changed, nothing of it.
import { mkdirSync, rmSync, readFileSync, writeFileSync, renameSync, existsSync, readdirSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { join, basename } from 'node:path';
import { pathToFileURL } from 'node:url';
import { validateBot } from './config.mjs';
import { emit, since } from './events.mjs';
import { watchedRepos, liveDeps } from './readers.mjs';

export const PR_EVENTS = ['pr_opened', 'pr_updated', 'pr_merged'];
const LOOKBACK_DAYS = 2;

// the bots declared in <dir>, as `cel bot` reads them: valid, and named for their file
export const loadBots = (dir) => {
  if (!existsSync(dir)) return [];
  const out = [];
  for (const f of readdirSync(dir).filter((x) => /\.ya?ml$/.test(x)).sort()) {
    let bot;
    try { bot = JSON.parse(execFileSync('yq', ['-c', '.', join(dir, f)], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] })); } catch { continue; }
    if (validateBot(bot).length || basename(f).replace(/\.ya?ml$/, '') !== bot.id) continue;
    out.push(bot);
  }
  return out;
};

export const watchingBots = (bots) => bots.filter((b) => b && b.enabled === true && b.run && b.run.mode === 'triggered'
  && Array.isArray(b.run.on) && b.run.on.some((e) => PR_EVENTS.includes(e)));

// one repo's look: what changed since the last, and what to keep
export const transitions = ({ seeded, before = {}, listed }) => {
  const events = []; const after = {};
  for (const p of listed) {
    const n = String(p.number); const o = before[n]; const s = p.state; const head = p.head_sha || null;
    after[n] = { state: s, head };
    if (!seeded) continue;
    if (!o) {
      if (s === 'open' || s === 'merged') events.push({ event: 'pr_opened', pr: n });
      if (s === 'merged') events.push({ event: 'pr_merged', pr: n });
    } else if (s === 'merged' && o.state !== 'merged') events.push({ event: 'pr_merged', pr: n });
    else if (s === 'open' && o.state !== 'open') events.push({ event: 'pr_opened', pr: n });
    else if (s === 'open' && head && o.head && head !== o.head) events.push({ event: 'pr_updated', pr: n });
  }
  for (const [n, o] of Object.entries(before)) if (!(n in after) && o.state === 'open') after[n] = o;
  return { events, after };
};

// two looks never overlap: a lock folder holding the pid, taken over when that pid is gone
const lock = (root) => {
  const dir = join(root, '.prwatch.lock');
  const take = () => { mkdirSync(dir); writeFileSync(join(dir, 'pid'), String(process.pid)); return () => rmSync(dir, { recursive: true, force: true }); };
  try { return take(); } catch {
    let pid = 0; try { pid = Number(readFileSync(join(dir, 'pid'), 'utf8')); } catch { /* none */ }
    let alive = false; try { if (pid) { process.kill(pid, 0); alive = true; } } catch { /* gone */ }
    if (alive) return null;
    rmSync(dir, { recursive: true, force: true });
    try { return take(); } catch { return null; }
  }
};

const readLedger = (file) => {
  try { const l = JSON.parse(readFileSync(file, 'utf8')); if (l && typeof l === 'object' && l.repos && typeof l.repos === 'object') return { log: Number(l.log) || 0, repos: l.repos }; } catch { /* a new one */ }
  return { log: 0, repos: {} };
};
const same = (a, b) => a.event === b.event && a.workspace === b.workspace && a.repo === b.repo && String(a.pr) === String(b.pr);

export const watchPrs = async ({ root, bots, deps }) => {
  const watching = watchingBots(bots);
  if (!watching.length) return { watched: 0, events: [], errors: [] };
  mkdirSync(root, { recursive: true });
  const release = lock(root);
  if (!release) return { busy: true, watched: 0, events: [], errors: [] };
  try {
    const now = deps.now ? deps.now() : Date.now();
    const sinceDay = new Date(now - LOOKBACK_DAYS * 86400000).toISOString().slice(0, 10);
    const file = join(root, 'prs.json');
    const ledger = readLedger(file);
    const targets = new Map();
    for (const bot of watching) for (const r of await watchedRepos(bot, deps.host)) if (r.origin) targets.set(`${r.ws}/${r.repo}`, r);
    const found = []; const errors = [];
    for (const [key, r] of targets) {
      let listed;
      try { listed = JSON.parse(await deps.cel(['pr', 'list', r.repo, 'all', '--since', sinceDay, '--limit', '100', '--workspace', r.ws, '--json'])); } catch (e) {
        errors.push(`${key}: ${String(e.message || e).split('\n')[0]}`); continue;
      }
      const prev = ledger.repos[key];
      const t = transitions({ seeded: !!prev, before: (prev && prev.prs) || {}, listed });
      ledger.repos[key] = { prs: t.after };
      for (const e of t.events) found.push({ event: e.event, workspace: r.ws, repo: r.repo, pr: e.pr, ...(r.product ? { product: r.product } : {}) });
    }
    // noted already past the ledger's point: not again
    const tail = since(root, ledger.log).events;
    const fresh = found.filter((e) => { const i = tail.findIndex((x) => same(x, e)); if (i < 0) return true; tail.splice(i, 1); return false; });
    for (const e of fresh) emit(root, e, now);
    ledger.log = since(root, 0).total;
    const tmp = `${file}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify(ledger)); renameSync(tmp, file);
    return { watched: targets.size, events: fresh, errors };
  } finally { release(); }
};

// `node tools/bots/prwatch.mjs`: one look, for the bots declared on this box
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const env = process.env;
  const state = env.CEL_BOTS_STATE_DIR || join(env.XDG_STATE_HOME || join(env.HOME || '', '.local/state'), 'cel', 'bots');
  const dir = env.CEL_BOTS_DIR || join(env.XDG_DATA_HOME || join(env.HOME || '', '.local/share'), 'cel', 'bots');
  const out = await watchPrs({ root: state, bots: loadBots(dir), deps: liveDeps() });
  if (out.busy) process.stdout.write('prwatch: busy - another look is running\n');
  for (const e of out.events) process.stdout.write(`prwatch: ${e.event} ${e.workspace}/${e.repo}#${e.pr}\n`);
  for (const e of out.errors) process.stderr.write(`prwatch: ${e}\n`);
  process.exit(out.errors.length ? 1 : 0);
}
