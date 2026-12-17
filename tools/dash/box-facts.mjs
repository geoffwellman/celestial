// The box's own figures for the dashboard: load, memory, swap, the free space
// under / (and under the cel data folder when that is another mount), and the
// disk monitor's recorded fall. One read per ask: statfs and /proc, plus the
// monitor's receipts and status, which are re-read only when they change. This
// samples nothing. `cel disk monitor` (rust/crates/cel-disk) owns the samples
// and writes them to ~/.local/state/cel-disk-headroom; this only reads them.
import { cpus, hostname, homedir, loadavg } from 'node:os';
import { closeSync, fstatSync, openSync, readFileSync, readSync, statSync, statfsSync } from 'node:fs';
import { join } from 'node:path';

export const GIB = 1073741824;
// the floor when FREE_FLOOR_GB is unset (lib/boxguard.sh boxguard_free_floor_gb)
export const FLOOR_DEFAULT_GIB = 20;
// red below this much free, whatever the floor is
export const RED_GIB = 10;
// the most of the receipts log read per ask: it only grows
export const RECEIPT_TAIL_BYTES = 256 * 1024;
// the fall is measured over the last hour, and not from a span shorter than this
const FALL_WINDOW_S = 3600;
const FALL_MIN_SPAN_S = 600;
// the monitor's pass runs every ten minutes; older than this, it has stopped
const MONITOR_STALE_S = 30 * 60;
const STATUS_MAX_BYTES = 256 * 1024;

// The floor, as lib/boxguard.sh reads it: CEL_BOX_FREE_FLOOR_GB, else CEL_HOST_FREE_FLOOR_GB,
// in whole GiB; unset or not a whole number is 20, and 0 turns the floor off.
export function floorGib(env = process.env) {
  const v = env.CEL_BOX_FREE_FLOOR_GB !== undefined ? env.CEL_BOX_FREE_FLOOR_GB : env.CEL_HOST_FREE_FLOOR_GB;
  return v !== undefined && /^[0-9]+$/.test(v) ? Number.parseInt(v, 10) : FLOOR_DEFAULT_GIB;
}

// Free space available to this user on a mount, measured as df does: f_bavail
// times the block size, with the use percentage rounded up as df rounds it.
export function mountOf(path) {
  let s;
  try {
    s = statfsSync(path);
  } catch {
    return null;
  }
  const bsize = Number(s.bsize);
  const blocks = Number(s.blocks);
  const bfree = Number(s.bfree);
  const bavail = Number(s.bavail);
  if (!(bsize > 0) || !(blocks >= 0) || !(bfree >= 0) || !(bavail >= 0)) return null;
  const free = bavail * bsize;
  const used = (blocks - bfree) * bsize;
  const pct = used + free > 0 ? Math.ceil((used * 100) / (used + free)) : null;
  return { path, free, total: blocks * bsize, used_pct: pct };
}

// Memory and swap from /proc/meminfo, in bytes. Used memory is the total less
// MemAvailable, the figure the rail's RAM percentage has always read.
export function memoryOf(text) {
  const kb = (key) => {
    const m = new RegExp(`^${key}:\\s+(\\d+)`, 'm').exec(text);
    return m ? Number(m[1]) * 1024 : null;
  };
  const total = kb('MemTotal');
  const available = kb('MemAvailable');
  if (!(total > 0) || available === null) return { memory: null, swap: null };
  const memory = { total, available, used: total - available, used_pct: Math.round(((total - available) / total) * 100) };
  const swapTotal = kb('SwapTotal');
  const swapFree = kb('SwapFree');
  const swap = swapTotal > 0 && swapFree !== null
    ? { total: swapTotal, used: swapTotal - swapFree, used_pct: Math.round(((swapTotal - swapFree) / swapTotal) * 100) }
    : null;
  return { memory, swap };
}

function readMeminfo(file) {
  try {
    return memoryOf(readFileSync(file, 'utf8'));
  } catch {
    return { memory: null, swap: null };
  }
}

// The disk level the rail and Home show: red below 10 GiB, amber below the floor.
// Free space that cannot be read is unknown, never a level.
export function diskLevel(free, floor) {
  if (free === null || free === undefined) return 'unknown';
  if (free < RED_GIB * GIB) return 'bad';
  if (floor > 0 && free < floor * GIB) return 'warn';
  return 'ok';
}

// THE TAIL of a log: at most `max` bytes from its end, whole lines only, and
// the size and mtime it was read at, so a reader can tell when it changed.
export function readTail(file, max = RECEIPT_TAIL_BYTES) {
  const fd = openSync(file, 'r');
  try {
    const st = fstatSync(fd);
    const start = Math.max(0, st.size - max);
    const len = st.size - start;
    const buf = Buffer.alloc(len);
    let got = 0;
    while (got < len) {
      const n = readSync(fd, buf, got, len - got, start + got);
      if (n <= 0) break;
      got += n;
    }
    let text = buf.subarray(0, got).toString('utf8');
    if (start > 0) {
      const nl = text.indexOf('\n');
      text = nl === -1 ? '' : text.slice(nl + 1);
    }
    return { text, size: st.size, mtimeMs: st.mtimeMs };
  } finally {
    closeSync(fd);
  }
}

// The monitor's passes in the log's tail: each a (time, free space after it) sample.
// A torn last line is skipped, as the monitor's own reader skips it.
export function passSamples(text) {
  const out = [];
  for (const line of text.split('\n')) {
    if (!line) continue;
    let row;
    try {
      row = JSON.parse(line);
    } catch {
      continue;
    }
    if (row?.kind === 'pass' && Number.isFinite(row.time) && Number.isFinite(row.after_available_bytes)) {
      out.push({ t: row.time, free: row.after_available_bytes, status: typeof row.status === 'string' ? row.status : null });
    }
  }
  return out;
}

// How fast the free space has been falling: the change over the last hour of
// passes, in GiB an hour (positive is falling). Null when the passes cannot say.
export function fallOf(samples, nowS) {
  if (!samples.length) return null;
  const last = samples[samples.length - 1];
  const edge = last.t - FALL_WINDOW_S;
  const first = samples.find((s) => s.t >= edge);
  const age_s = Math.max(0, Math.round(nowS - last.t));
  if (!first || last.t - first.t < FALL_MIN_SPAN_S) return { at: last.t, age_s, span_s: null, gib_per_h: null };
  const span_s = last.t - first.t;
  const gib_per_h = Math.round((((first.free - last.free) / GIB) / (span_s / 3600)) * 100) / 100;
  return { at: last.t, age_s, span_s, gib_per_h };
}

// Docker's own sizes ("8.7GB", "16.38kB"): decimal units, as docker prints them.
const UNIT = { B: 1, KB: 1e3, MB: 1e6, GB: 1e9, TB: 1e12 };
export function sizeOf(text) {
  const m = /^\s*([0-9.]+)\s*([kKMGT]?B)/.exec(String(text ?? ''));
  return m ? Math.round(Number(m[1]) * UNIT[m[2].toUpperCase()]) : null;
}

// The biggest docker classes the monitor named in its last full pass, largest first.
export function writersOf(systemDf) {
  const rows = [];
  for (const line of String(systemDf ?? '').split('\n')) {
    if (!line.trim()) continue;
    let r;
    try {
      r = JSON.parse(line);
    } catch {
      continue;
    }
    const size = sizeOf(r.Size);
    if (size === null || typeof r.Type !== 'string') continue;
    const reclaimable = sizeOf(String(r.Reclaimable ?? '').split(' ')[0]);
    rows.push({ name: r.Type, size, reclaimable, count: Number.isFinite(Number(r.TotalCount)) ? Number(r.TotalCount) : null });
  }
  return rows.sort((a, b) => b.size - a.size);
}

// The monitor's state for the Hosts screen: the last pass, the fall, and the writers.
// Each log is re-read only when its size or mtime changes; `cache` holds that.
export function monitorState(stateDir, nowS, cache = {}) {
  const receipts = join(stateDir, 'receipts.jsonl');
  const status = join(stateDir, 'status.json');
  let samples = [];
  let receiptsState = 'absent';
  try {
    const st = statSync(receipts);
    const key = `${st.size}:${st.mtimeMs}`;
    if (cache.receiptsKey !== key) {
      const tail = readTail(receipts);
      cache.receiptsKey = key;
      cache.samples = passSamples(tail.text);
    }
    samples = cache.samples;
    receiptsState = 'ok';
  } catch (err) {
    receiptsState = err?.code === 'ENOENT' ? 'absent' : 'unreadable';
  }
  let doc = null;
  try {
    const st = statSync(status);
    if (st.size <= STATUS_MAX_BYTES) {
      const key = `${st.size}:${st.mtimeMs}`;
      if (cache.statusKey !== key) {
        // the key is set only once the file parses: a torn read must not be remembered as unreadable
        cache.status = JSON.parse(readFileSync(status, 'utf8'));
        cache.statusKey = key;
      }
      doc = cache.status;
    }
  } catch {
    doc = null;
  }
  const last = samples.length ? samples[samples.length - 1] : null;
  const passAt = last ? last.t : Number.isFinite(doc?.completed_at) ? doc.completed_at : null;
  const dockerAt = Number.isFinite(doc?.docker_facts?.observed_at) ? doc.docker_facts.observed_at : null;
  return {
    receipts: receiptsState,
    last_pass: passAt === null ? null : { at: passAt, age_s: Math.max(0, Math.round(nowS - passAt)), status: last?.status ?? doc?.pass_status ?? null },
    stale: passAt === null ? null : nowS - passAt > MONITOR_STALE_S,
    fall: fallOf(samples, nowS),
    target_gib: Number.isFinite(doc?.target_bytes) ? Math.round((doc.target_bytes / GIB) * 100) / 100 : null,
    writers: doc?.docker_facts?.system_df?.output !== undefined ? writersOf(doc.docker_facts.system_df.output) : null,
    writers_at: dockerAt,
    writers_age_s: dockerAt === null ? null : Math.max(0, Math.round(nowS - dockerAt)),
  };
}

// The box's figures. `monitor: false` skips the monitor's logs: the rail's card
// asks on every page and needs only the disk and the memory.
export function boxFacts({
  env = process.env,
  now = Date.now(),
  monitor = true,
  stateDir = join(env.XDG_STATE_HOME || join(homedir(), '.local/state'), 'cel-disk-headroom'),
  dataDir = join(env.XDG_DATA_HOME || join(homedir(), '.local/share'), 'cel'),
  meminfo = '/proc/meminfo',
  statMount = mountOf,
  cache = monitorCache,
} = {}) {
  const nowS = now / 1000;
  const floor = floorGib(env);
  const root = statMount('/');
  const disks = root ? [{ label: '/', ...root }] : [];
  // the cel data folder is its own line only when it is another mount
  try {
    if (statSync(dataDir).dev !== statSync('/').dev) {
      const data = statMount(dataDir);
      if (data) disks.push({ label: 'cel data folder', ...data });
    }
  } catch { /* no data folder yet: nothing separate to show */ }
  const { memory, swap } = readMeminfo(meminfo);
  const l = loadavg();
  return {
    host: hostname(),
    at: new Date(now).toISOString(),
    load: { one: round2(l[0]), five: round2(l[1]), fifteen: round2(l[2]) },
    cores: cores(),
    memory,
    swap,
    disks,
    disk: root
      ? { free: root.free, total: root.total, used_pct: root.used_pct, floor_gib: floor, level: diskLevel(root.free, floor) }
      : { free: null, total: null, used_pct: null, floor_gib: floor, level: 'unknown' },
    monitor: monitor ? monitorState(stateDir, nowS, cache) : null,
  };
}

const monitorCache = {};
let coreCount = null;
function cores() {
  if (coreCount === null) coreCount = cpus().length;
  return coreCount;
}
const round2 = (n) => Math.round(n * 100) / 100;
