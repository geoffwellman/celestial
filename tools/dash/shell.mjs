// The dashboard shell's reads: the rail's counts and the host card, one answer
// for every screen. Runs and Backlog count what their screens show: runs not
// done, and backlog items not accepted, landed or dropped. Risk counts the risk
// checks waiting for the owner's answer: the open decision cards the checkpoint
// files for its labels (tools/checkpoint/labels.py, group key
// checkpoint-labels:<product>). The counts come from the v2 handler the pages
// already call, so they share its caches. A source that cannot be read is null,
// never zero.
import { cpus, hostname, homedir, loadavg } from 'node:os';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

const DATA_DIR = process.env.XDG_DATA_HOME || join(homedir(), '.local/share');
const SANDBOX_DIR = join(DATA_DIR, 'cel/sandbox');

// One v2 feed's answer, or null when the handler did not answer 200.
async function feedOf(v2, name, ws) {
  let status = 0;
  let body = '';
  const res = {
    writeHead(code) { status = code; return this; },
    end(text) { body = text ?? ''; return this; },
  };
  // every filter goes through as given: a missing ws is the dashboard's own workspace, never all of them
  const query = ws ? `?ws=${encodeURIComponent(ws)}` : '';
  await v2({ method: 'GET', url: `/api/v2/${name}${query}`, headers: {} }, res);
  if (status !== 200) return null;
  try { return JSON.parse(body); } catch { return null; }
}

// the box's memory in use, as the kernel's MemAvailable reads it
function ramPct() {
  try {
    const meminfo = readFileSync('/proc/meminfo', 'utf8');
    const total = Number(/^MemTotal:\s+(\d+)/m.exec(meminfo)?.[1]);
    const avail = Number(/^MemAvailable:\s+(\d+)/m.exec(meminfo)?.[1]);
    return total > 0 && avail >= 0 ? Math.round((1 - avail / total) * 100) : null;
  } catch {
    return null;
  }
}

// sandboxes not destroyed or failed: the doctor's count, from the same receipts
function sandboxCount() {
  const dir = join(SANDBOX_DIR, 'receipts');
  if (!existsSync(dir)) return 0;
  let live = 0;
  for (const f of readdirSync(dir)) {
    if (!f.endsWith('.json')) continue;
    let text;
    try { text = readFileSync(join(dir, f), 'utf8'); } catch { continue; }
    if (!/"state":"(destroyed|failed)"/.test(text)) live += 1;
  }
  return live;
}

// this month's sandbox spend in USD (UTC month), from the spend ledger
function spendThisMonth(now) {
  const month = now.toISOString().slice(0, 7);
  let usd = 0;
  try {
    for (const line of readFileSync(join(SANDBOX_DIR, 'spend.jsonl'), 'utf8').split('\n')) {
      if (!line.includes(`"month":"${month}"`)) continue;
      const m = /"usd":([0-9.eE+-]+)/.exec(line);
      if (m) usd += Number(m[1]);
    }
  } catch { /* no ledger yet: nothing spent */ }
  return Math.round(usd * 100) / 100;
}

// `v2` is the v2 handler (v2.mjs `handle`); the shell asks it for the same
// feeds the pages ask for, in process.
export function createShell({ v2, now = () => new Date() }) {
  // A count is a fresh read only from a feed that read everything it covers. A feed still reading, or one that could
  // not be read, gives a count only when it carries its last good answer with the time that answer was read: the
  // count then comes with that age (a `stale` product's `as_of`). Anything else is null, shown as unknown.
  const lastKnownAt = (feed) => {
    if (!Array.isArray(feed.products)) return feed.as_of ?? null;
    // a product with no answer at all leaves its items unknown
    if (feed.products.some((p) => p.state !== 'read' && p.state !== 'stale')) return undefined;
    const stamps = feed.products.filter((p) => p.state === 'stale' && p.as_of).map((p) => Date.parse(p.as_of));
    return stamps.length ? new Date(Math.min(...stamps)).toISOString() : null;
  };
  const reading = (feed, count, nowMs) => {
    if (!feed) return { n: null, age: null };
    const partial = [...(feed.loading ?? []), ...(feed.unavailable ?? [])].some((u) => !u.startsWith('reviews:'));
    if (!partial) return { n: count(feed), age: null };
    const at = lastKnownAt(feed);
    if (!at) return { n: null, age: null };
    return { n: count(feed), age: Math.max(0, Math.round((nowMs - Date.parse(at)) / 1000)) };
  };
  // The Backlog's count is the last good read's unfinished items, kept however old that read is: the Backlog screen goes
  // unavailable past its own stale rule (v2 backlogFeed), but the rail keeps the last count with its age, never ? once read.
  // Null only when a workspace's backlog was never read. Fresh (every product read) carries no age.
  const backlogCount = (feed, nowMs) => {
    const known = feed?.counted;
    if (!known || known.open == null) return { n: null, age: null };
    const fresh = Array.isArray(feed.products) && feed.products.every((p) => p.state === 'read');
    if (fresh || !known.at) return { n: known.open, age: null };
    return { n: known.open, age: Math.max(0, Math.round((nowMs - Date.parse(known.at)) / 1000)) };
  };
  const counts = async (ws, nowMs) => {
    const [runs, backlog, decisions] = await Promise.all([
      feedOf(v2, 'runs', ws),
      feedOf(v2, 'backlog', ws),
      feedOf(v2, 'decisions', ws),
    ]);
    // what a feed is still reading: the rail asks again soon instead of showing it unknown for a whole poll
    const loading = [runs, backlog, decisions].flatMap((f) => f?.loading ?? []);
    const r = reading(runs, (f) => f.runs.filter((x) => x.status !== 'done').length, nowMs);
    const b = backlogCount(backlog, nowMs);
    const k = reading(decisions, (f) => (Array.isArray(f.items)
      ? f.items.filter((d) => String(d.group_key ?? '').startsWith('checkpoint-labels:')).length
      : null), nowMs);
    return {
      counts: { runs: r.n, backlog: b.n, risk: k.n },
      ages: { runs: r.age, backlog: b.age, risk: k.age },
      loading,
    };
  };

  const handle = async (req, res) => {
    const url = new URL(req.url, 'http://localhost');
    if (req.method !== 'GET' || url.pathname !== '/api/v2/shell') return false;
    const ws = url.searchParams.get('ws') || 'all';
    const body = {
      at: now().toISOString(),
      ws,
      ...(await counts(ws, now().getTime())),
      box: {
        host: hostname(),
        load: Math.round(loadavg()[0] * 100) / 100,
        cores: cpus().length,
        ram_pct: ramPct(),
        sandboxes: sandboxCount(),
        spend_usd: spendThisMonth(now()),
      },
    };
    res.writeHead(200, { 'content-type': 'application/json', 'cache-control': 'no-store' }).end(JSON.stringify(body));
    return true;
  };

  return { handle };
}
