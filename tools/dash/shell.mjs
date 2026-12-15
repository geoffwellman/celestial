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

const DONE = new Set(['accepted', 'landed', 'dropped']);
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
  const query = ws && ws !== 'all' ? `?ws=${encodeURIComponent(ws)}` : '';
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
export function createShell({ v2, saved = null, now = () => new Date() }) {
  // A count only from a feed that read everything it covers: a workspace it is still reading or could not read would
  // make the count too low, so the count is null. Reviews that could not be read leave the backlog's items whole.
  // a feed serving a saved copy of a product's list (state stale) is whole but not fresh: its count keeps
  // the time it was read
  const whole = (feed) => feed && ![...(feed.loading ?? []), ...(feed.unavailable ?? [])].some((u) => !u.startsWith('reviews:'))
    && !(feed.products ?? []).some((p) => p.state === 'stale');
  // The last good count per workspace and kind, with the time it was read: a count still being read
  // (or failed) shows that, never a gap. Kept across a restart (saved.mjs, kind 'shell').
  const kept = new Map();
  const keptOf = (ws) => {
    if (!kept.has(ws)) kept.set(ws, saved?.read('shell', ws)?.v ?? {});
    return kept.get(ws);
  };
  const counts = async (ws) => {
    const [runs, backlog, decisions] = await Promise.all([
      feedOf(v2, 'runs', ws),
      feedOf(v2, 'backlog', ws),
      feedOf(v2, 'decisions', ws),
    ]);
    // what a feed is still reading: the rail asks again soon instead of showing it unknown for a whole poll
    const loading = [runs, backlog, decisions].flatMap((f) => f?.loading ?? []);
    const got = {
      runs: whole(runs) ? runs.runs.filter((r) => r.status !== 'done').length : undefined,
      backlog: whole(backlog) ? backlog.items.filter((i) => !DONE.has(i.status)).length : undefined,
      risk: whole(decisions) && Array.isArray(decisions.items)
        ? decisions.items.filter((d) => String(d.group_key ?? '').startsWith('checkpoint-labels:')).length
        : undefined,
    };
    const mem = keptOf(ws);
    const at = now();
    const readNow = Object.keys(got).filter((k) => got[k] !== undefined);
    for (const k of readNow) mem[k] = { v: got[k], at: at.toISOString() };
    if (readNow.length) saved?.write('shell', ws, mem, at.getTime(), { failed: Object.keys(got).filter((k) => got[k] === undefined) });
    const pick = (k) => mem[k]?.v ?? null;
    return {
      counts: { runs: pick('runs'), backlog: pick('backlog'), risk: pick('risk') },
      // when each count was read, and whether this answer read it (false: the last good one, kept)
      counts_as_of: { runs: mem.runs?.at ?? null, backlog: mem.backlog?.at ?? null, risk: mem.risk?.at ?? null },
      counts_fresh: { runs: got.runs !== undefined, backlog: got.backlog !== undefined, risk: got.risk !== undefined },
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
      ...(await counts(ws)),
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
