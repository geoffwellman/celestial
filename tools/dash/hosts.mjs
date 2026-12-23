// The Hosts & spend screen's feed beyond the box's own figures (box-facts.mjs):
// the sandbox provider's sandboxes and spend, and where work ran this week -
// steps, agent hours and spend per host. Every source is handed in (the cel
// commands through v2.mjs), so this reads only what those commands and the
// spend ledger say. A source that cannot be read is null, never zero.
import { existsSync, readFileSync } from 'node:fs';
import { homedir, hostname } from 'node:os';
import { join } from 'node:path';

export const WEEK_S = 7 * 86400;
// the host key of this box, its hostname: a pipeline step runs here unless its runs_on names a sandbox
export const THIS_BOX = hostname();
// the ceiling when sandbox.monthly_ceiling_usd is unset (cel-sandbox spend.rs)
export const CEILING_DEFAULT_USD = 100;
// the most runs whose steps are read in one pass; the rest wait for the next
const RUNS_PER_PASS = 200;
const RUN_CACHE_MAX = 500;
// At most this many runs are shown (cel pipeline run show) per refresh, and this many at once.
const SHOWS_PER_REFRESH = 40;
const SHOW_CONCURRENCY = 4;

// fn over items, at most `limit` at a time; the results come back in item order.
async function mapLimit(items, limit, fn) {
  const out = new Array(items.length);
  let next = 0;
  const worker = async () => {
    while (next < items.length) {
      const i = next;
      next += 1;
      out[i] = await fn(items[i]);
    }
  };
  await Promise.all(Array.from({ length: Math.min(limit, items.length) }, worker));
  return out;
}

export const sandboxDir = (env = process.env) => join(env.XDG_DATA_HOME || join(homedir(), '.local/share'), 'cel/sandbox');

// The spend ledger's rows, one JSON object a line; a torn line is skipped, as the ledger's own reader skips it.
export function ledgerOf(text) {
  const rows = [];
  for (const line of String(text).split('\n')) {
    if (!line) continue;
    try {
      const r = JSON.parse(line);
      if (Number.isFinite(r?.ts)) rows.push(r);
    } catch { /* a torn line */ }
  }
  return rows;
}

export function readLedger(env = process.env) {
  const file = join(sandboxDir(env), 'spend.jsonl');
  if (!existsSync(file)) return [];
  try {
    return ledgerOf(readFileSync(file, 'utf8'));
  } catch {
    return null;
  }
}

// The host a pipeline step ran on: the sandbox its runs_on names, else this box.
export const hostOfStep = (step) => {
  const on = step?.runs_on;
  return on && typeof on === 'object' && typeof on.sandbox === 'string' && on.sandbox ? on.sandbox : THIS_BOX;
};

// A run's finished steps, as the week counts them: where each ran, when it ended, and its agent seconds.
// A step not yet ended has no ended_at and is not counted.
export function stepRowsOf(run) {
  const out = [];
  for (const s of Array.isArray(run?.steps) ? run.steps : []) {
    const ended = Date.parse(s?.ended_at);
    if (!Number.isFinite(ended)) continue;
    out.push({ host: hostOfStep(s), ended_s: ended / 1000, active_secs: Number.isFinite(s.active_secs) ? s.active_secs : 0, cost_usd: Number.isFinite(s.cost_usd) ? s.cost_usd : 0 });
  }
  return out;
}

// The week per host: steps, agent hours and spend from the steps that ended in the last seven days. A host's
// spend is its steps' own cost; a sandbox's month total is the ledger's, and sits on the Sandboxes card. This
// box's spend is null (shown as a dash): its model spend is on Accounts.
export function weekOf({ steps, nowS }) {
  const start = nowS - WEEK_S;
  const hosts = new Map();
  const at = (host) => {
    if (!hosts.has(host)) {
      hosts.set(host, { host, kind: host === THIS_BOX ? 'this box' : 'sandbox provider', steps: 0, agent_hours: 0, spend_usd: host === THIS_BOX ? null : 0 });
    }
    return hosts.get(host);
  };
  at(THIS_BOX);
  for (const s of steps) {
    if (s.ended_s < start) continue;
    const row = at(s.host);
    row.steps += 1;
    row.agent_hours += s.active_secs / 3600;
    if (row.spend_usd !== null) row.spend_usd = Math.round((row.spend_usd + s.cost_usd) * 10000) / 10000;
  }
  return [...hosts.values()]
    .map((r) => ({ ...r, agent_hours: Math.round(r.agent_hours * 10) / 10 }))
    .sort((a, b) => (a.host === THIS_BOX ? -1 : b.host === THIS_BOX ? 1 : a.host.localeCompare(b.host)));
}

// The sandboxes a provider runs: `cel sandbox list` records. Running ones with who
// they are for, and when each started running (the last running entry in its life).
export function sandboxesOf(list) {
  const running = list
    .filter((s) => s?.state === 'running')
    .map((s) => {
      const hist = Array.isArray(s.life?.history) ? s.life.history.filter((h) => h?.state === 'running') : [];
      return {
        id: String(s.id ?? ''),
        provider: String(s.provider ?? ''),
        owner: typeof s.owner === 'string' ? s.owner : null,
        workspace: typeof s.workspace === 'string' ? s.workspace : null,
        purpose: typeof s.purpose === 'string' ? s.purpose : null,
        since_s: hist.length && Number.isFinite(hist[hist.length - 1].at) ? hist[hist.length - 1].at : null,
      };
    });
  return running;
}

// This month's (UTC) sandbox spend and today's offloads, from the ledger's rows.
export function ledgerTotals(ledger, nowS, now = new Date(nowS * 1000)) {
  const month = now.toISOString().slice(0, 7);
  const dayStart = Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate()) / 1000;
  let usd = 0;
  let offloads = 0;
  const whys = new Map();
  for (const e of ledger) {
    if (e.month === month) usd += Number(e.usd) || 0;
    if (e.ts >= dayStart && e.run?.where === 'sandbox') {
      offloads += 1;
      const why = typeof e.run.why === 'string' && e.run.why ? e.run.why : 'no reason recorded';
      whys.set(why, (whys.get(why) ?? 0) + 1);
    }
  }
  const top = [...whys.entries()].sort((a, b) => b[1] - a[1])[0];
  return {
    month_usd: Math.round(usd * 100) / 100,
    offloads_today: { count: offloads, why: top ? top[0] : null },
  };
}

// The hosts feed's cached parts: the sandboxes, and the week per host. The
// box's own figures are not here: they are read fresh each ask.
// `sources` are the cel reads v2.mjs hands in: sandboxList() (the records or null),
// ceiling() (the monthly ceiling in USD or null), runs() (each run's ws, product,
// id and updated_at, or null), show(run) (the run's document or null).
export function createHosts({ sources, env = process.env, now = () => Date.now() }) {
  const runSteps = new Map();
  const runKey = (run) => `${run.ws}/${run.product}/${run.id}`;
  // the steps read for this run at this updated_at; undefined when never read or changed since
  const cachedSteps = (run) => {
    const hit = runSteps.get(runKey(run));
    return hit && hit.updated_at === run.updated_at ? hit.steps : undefined;
  };
  const readSteps = async (run) => {
    const doc = await sources.show(run);
    if (!doc || !Array.isArray(doc.steps)) return null;
    const steps = stepRowsOf(doc);
    if (runSteps.size >= RUN_CACHE_MAX) runSteps.delete(runSteps.keys().next().value);
    runSteps.set(runKey(run), { updated_at: run.updated_at, steps });
    return steps;
  };

  // the sandboxes and their spend: read on their own, so the week's runs never hold them back
  const sandboxesPart = async () => {
    const nowMs = now();
    const nowS = nowMs / 1000;
    const [listed, ceiling] = await Promise.all([sources.sandboxList(), sources.ceiling()]);
    const ledger = readLedger(env);
    const totals = ledger ? ledgerTotals(ledger, nowS, new Date(nowMs)) : null;
    return listed
      ? {
          running: sandboxesOf(listed),
          kept: listed.length,
          month_usd: totals ? totals.month_usd : null,
          ceiling_usd: ceiling ?? CEILING_DEFAULT_USD,
          offloads_today: totals ? totals.offloads_today : null,
        }
      : null;
  };

  // the week per host: the runs and each one's steps (the slow part: one `show` per run that changed)
  const weekPart = async () => {
    const nowMs = now();
    const nowS = nowMs / 1000;
    const start = nowS - WEEK_S;
    const runs = await sources.runs();

    // the week's runs, newest first: open ones too, so a run still going counts the steps that have ended in
    // it; each run's steps are read again only when its updated_at moves. At most SHOWS_PER_REFRESH a refresh.
    const recent = (Array.isArray(runs) ? runs : [])
      .filter((r) => Date.parse(r.updated_at) >= start * 1000)
      .sort((a, b) => Date.parse(b.updated_at) - Date.parse(a.updated_at));
    const pass = recent.slice(0, RUNS_PER_PASS);
    const shown = pass.filter((r) => cachedSteps(r) === undefined).slice(0, SHOWS_PER_REFRESH);
    const readAll = await mapLimit(shown, SHOW_CONCURRENCY, readSteps);
    const got = new Map(shown.map((r, i) => [r, readAll[i]]));
    let read = 0;
    let unread = recent.length - pass.length;
    const steps = [];
    for (const r of pass) {
      const s = got.has(r) ? got.get(r) : (cachedSteps(r) ?? null);
      if (s) {
        steps.push(...s);
        read += 1;
      } else {
        unread += 1;
      }
    }
    const week = Array.isArray(runs)
      ? { since: new Date(start * 1000).toISOString(), rows: weekOf({ steps, nowS }), runs_read: read, runs_unread: unread }
      : null;
    return week;
  };

  const combined = async () => {
    const nowMs = now();
    const [sandboxes, week] = await Promise.all([sandboxesPart(), weekPart()]);
    return { at: new Date(nowMs).toISOString(), sandboxes, week };
  };
  // each part on its own too: the Hosts feed serves the sandboxes while the week is still being read
  return Object.assign(combined, { sandboxes: sandboxesPart, week: weekPart });
}

// The box card's agent count, as the last one read. `read()` gives { count, at } - the count and when the roster
// it came from was read (ms) - or throws or gives null when there is no good read; a bare number is taken as read
// now. A read runs behind the ask, at most once per AGENTS_TTL_MS whether the last one succeeded or not, so the
// feed never waits on it (the roster is slow on a busy box); a failed read keeps the last count and its time. A
// read that has not settled after AGENTS_READ_MS is given up, so a hung roster cannot stop the count being read again.
export const AGENTS_TTL_MS = 15000;
export const AGENTS_READ_MS = 60000;
export function createAgentCount({ read, now = () => Date.now(), readMs = AGENTS_READ_MS }) {
  const kept = { count: null, at: null };
  let flight = null;
  let tried = null;
  return function agentCount() {
    if (!flight && (tried === null || now() - tried >= AGENTS_TTL_MS)) {
      tried = now();
      let timer;
      const giveUp = new Promise((_, reject) => { timer = setTimeout(() => reject(new Error('the roster did not answer')), readMs); });
      flight = Promise.race([Promise.resolve().then(read), giveUp])
        .then((r) => {
          const count = typeof r === 'number' ? r : r?.count;
          const at = typeof r === 'number' ? now() : r?.at;
          if (Number.isFinite(count) && Number.isFinite(at)) {
            kept.count = count;
            kept.at = at;
          }
        }, () => {})
        .finally(() => { clearTimeout(timer); flight = null; });
    }
    return kept.count === null ? null : { count: kept.count, at: new Date(kept.at).toISOString() };
  };
}
