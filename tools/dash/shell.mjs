// The dashboard shell's reads: the rail's counts and the host card, one answer
// for every screen. Runs and Backlog count what their screens show: runs not
// done, and backlog items not accepted, landed or dropped. Risk counts the risk
// checks waiting for the owner's answer: the open decision cards the checkpoint
// files for its labels (tools/checkpoint/labels.py, group key
// checkpoint-labels:<product>). The counts come from the v2 handler the pages
// already call, so they share its caches. A source that cannot be read is null,
// never zero.
import { homedir } from 'node:os';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { boxFacts } from './box-facts.mjs';
import { stampOf } from './cached.mjs';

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

// A read of files, kept until one of them moves: an ask with nothing changed costs a stat of each and opens
// none. `also` is what else the answer depends on. The stamp is taken before the read.
const stamped = (filesOf, read) => {
  let kept = null;
  return (also = '') => {
    const files = filesOf();
    const stamp = `${also}|${stampOf(files)}`;
    if (kept?.stamp !== stamp) kept = { stamp, v: read(files, also) };
    return kept.v;
  };
};

// sandboxes not destroyed or failed: the doctor's count, from the same receipts
const RECEIPTS = join(SANDBOX_DIR, 'receipts');
// no folder yet is no sandbox; one that cannot be read fails the ask, as it always has: never zero
const receiptFiles = () => {
  try { return readdirSync(RECEIPTS).filter((f) => f.endsWith('.json')).map((f) => join(RECEIPTS, f)); }
  catch (err) { if (err.code === 'ENOENT') return []; throw err; }
};
const sandboxCount = stamped(receiptFiles, (files) => {
  let live = 0;
  for (const f of files) {
    let text;
    try { text = readFileSync(f, 'utf8'); } catch { continue; }
    if (!/"state":"(destroyed|failed)"/.test(text)) live += 1;
  }
  return live;
});

// a month's sandbox spend in USD (UTC month, YYYY-MM), from the spend ledger
const spendIn = stamped(() => [join(SANDBOX_DIR, 'spend.jsonl')], ([ledger], month) => {
  let usd = 0;
  try {
    for (const line of readFileSync(ledger, 'utf8').split('\n')) {
      if (!line.includes(`"month":"${month}"`)) continue;
      const m = /"usd":([0-9.eE+-]+)/.exec(line);
      if (m) usd += Number(m[1]);
    }
  } catch { /* no ledger yet: nothing spent */ }
  return Math.round(usd * 100) / 100;
});

// `v2` is the v2 handler (v2.mjs `handle`); the shell asks it for the same
// feeds the pages ask for, in process.
export function createShell({ v2, now = () => new Date(), box = boxFacts }) {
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
    // a copy saved before a restart is the last good answer of its feed, whatever its products say: its own time is the age (b272)
    const at = feed.saved || feed.from_copy?.length ? (feed.as_of ?? null) : lastKnownAt(feed);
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
    const facts = box({ now: now().getTime(), monitor: false });
    const body = {
      at: now().toISOString(),
      ws,
      ...(await counts(ws, now().getTime())),
      box: {
        host: facts.host,
        load: facts.load.one,
        cores: facts.cores,
        ram_pct: facts.memory?.used_pct ?? null,
        sandboxes: sandboxCount(),
        spend_usd: spendIn(now().toISOString().slice(0, 7)),
        disk: facts.disk,
      },
    };
    res.writeHead(200, { 'content-type': 'application/json', 'cache-control': 'no-store' }).end(JSON.stringify(body));
    return true;
  };

  return { handle };
}
