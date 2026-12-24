#!/usr/bin/env node
// What a steward pass costs, step by step (b263), measured from outside the
// installed steward, so the same script measures it before and after a change.
//
//   node tools/baseline/steward-cost.mjs record <file.jsonl>     one line a pass, until stopped
//   node tools/baseline/steward-cost.mjs report <file.jsonl> [--quiet-only] [--build <sha>]
//
// While cel-steward.service runs, its cgroup's CPU counter and the kernel's
// count of processes started are read every 50 ms. The journal has each step's
// `steward step <name> <ms>ms` line at the moment the step ended, so a step's
// share is what the counters rose by over those ms. The CPU is the service's
// own. The kernel counts processes for the whole box, so the rate of the 20
// seconds before the pass is taken off; that count is an estimate.
import { execFileSync } from 'node:child_process';
import { appendFileSync, readFileSync, readdirSync, readlinkSync } from 'node:fs';
import { homedir } from 'node:os';

const UNIT = 'cel-steward.service';
const uid = process.getuid();
const CPU = `/sys/fs/cgroup/user.slice/user-${uid}.slice/user@${uid}.service/app.slice/${UNIT}/cpu.stat`;
const data = process.env.XDG_DATA_HOME || `${homedir()}/.local/share`;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const cpuMs = () => {
  try { return Number(/^usage_usec (\d+)/m.exec(readFileSync(CPU, 'utf8'))[1]) / 1000; } catch { return null; }
};
const started = () => Number(/^processes (\d+)/m.exec(readFileSync('/proc/stat', 'utf8'))[1]);
const build = () => { try { return readlinkSync(`${data}/cel/bin/current`).slice(0, 8); } catch { return '?'; } };
// a test suite, or a compiler, beside the pass: both slow it and start processes
const busy = () => readdirSync('/proc').some((p) => {
  if (!/^\d+$/.test(p)) return false;
  try { return /tests\/run\.sh|\brustc\b/.test(readFileSync(`/proc/${p}/cmdline`, 'utf8').replaceAll('\0', ' ')); } catch { return false; }
});

function stepsSince(fromMs) {
  const out = execFileSync('journalctl', ['--user', '-u', UNIT, '-o', 'json', '--no-pager', '--since', `@${Math.floor(fromMs / 1000) - 1}`],
    { encoding: 'utf8', maxBuffer: 1 << 28 });
  const steps = [];
  for (const l of out.split('\n')) {
    if (!l) continue;
    const m = JSON.parse(l), s = /^steward step (\S+) (\d+)ms/.exec(typeof m.MESSAGE === 'string' ? m.MESSAGE : '');
    if (s) steps.push({ name: s[1], end: Number(m.__REALTIME_TIMESTAMP) / 1000, ms: Number(s[2]) });
  }
  return steps;
}

// The counters at a moment: between the two readings around it.
function at(reads, t) {
  let lo = 0, hi = reads.length - 1;
  if (t <= reads[0][0]) return reads[0];
  if (t >= reads[hi][0]) return reads[hi];
  while (hi - lo > 1) { const mid = (lo + hi) >> 1; if (reads[mid][0] <= t) lo = mid; else hi = mid; }
  const [a, b] = [reads[lo], reads[hi]], f = (t - a[0]) / (b[0] - a[0]);
  return [t, a[1] + f * (b[1] - a[1]), a[2] + f * (b[2] - a[2])];
}

async function record(file) {
  const idle = [];
  for (;;) {
    let c = cpuMs();
    if (c === null) {
      idle.push([Date.now(), started()]);
      while (idle.length > 1 && Date.now() - idle[0][0] > 20000) idle.shift();
      await sleep(250);
      continue;
    }
    // the pass began a moment ago: the first reading stands for its start
    const rate = idle.length > 1 ? (idle.at(-1)[1] - idle[0][1]) / (idle.at(-1)[0] - idle[0][0]) : null;
    const reads = [[Date.now() - 125, 0, idle.length ? idle.at(-1)[1] : started()]];
    const from = Date.now();
    let loaded = busy();
    for (let n = 1; c !== null; n++) {
      reads.push([Date.now(), c, started()]);
      if (n % 100 === 0) loaded ||= busy();
      await sleep(50);
      c = cpuMs();
    }
    idle.length = 0;
    await sleep(1500); // the journal's last lines
    const last = reads.at(-1), steps = {};
    for (const s of stepsSince(from)) {
      const a = at(reads, s.end - s.ms), b = at(reads, s.end);
      steps[s.name] = { ms: s.ms, cpu: Math.round(b[1] - a[1]), started: rate === null ? null : Math.max(0, Math.round(b[2] - a[2] - rate * s.ms)) };
    }
    const wall = last[0] - reads[0][0];
    appendFileSync(file, JSON.stringify({
      at: new Date(from).toISOString(), build: build(), busy: loaded, wall, cpu: Math.round(last[1]),
      started: rate === null ? null : Math.max(0, Math.round(last[2] - reads[0][2] - rate * wall)), steps,
    }) + '\n');
  }
}

const median = (a) => { const s = [...a].sort((x, y) => x - y), m = s.length >> 1; return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2; };
function report(file, args) {
  const want = args.includes('--build') ? args[args.indexOf('--build') + 1] : null;
  const passes = readFileSync(file, 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l))
    .filter((p) => Object.keys(p.steps).length && !(args.includes('--quiet-only') && p.busy) && (!want || p.build.startsWith(want)));
  if (!passes.length) { console.log('no such pass recorded'); return; }
  const s = (ms) => (ms / 1000).toFixed(1);
  const row = (name, ps) => {
    const n = ps.map((p) => p.started).filter((x) => x !== null);
    return `| ${name} | ${ps.length} | ${s(median(ps.map((p) => p.cpu)))} | ${s(Math.max(...ps.map((p) => p.cpu)))} | ${n.length ? Math.round(median(n)) : '-'} | ${n.length ? Math.max(...n) : '-'} |`;
  };
  console.log(`${passes.length} passes, ${passes[0].at} to ${passes.at(-1).at}, build ${[...new Set(passes.map((p) => p.build))].join(', ')}, ${passes.filter((p) => p.busy).length} beside a test suite or a compiler\n`);
  console.log('| Step | Ran in passes | CPU s, median | CPU s, worst | Processes, median | Processes, worst |\n|---|--:|--:|--:|--:|--:|');
  console.log(row('**whole pass**', passes));
  const names = [...new Set(passes.flatMap((p) => Object.keys(p.steps)))];
  const rows = names.map((n) => [n, passes.map((p) => p.steps[n]).filter(Boolean)]);
  rows.sort((a, b) => median(b[1].map((p) => p.cpu)) - median(a[1].map((p) => p.cpu)));
  for (const [n, ps] of rows) console.log(row(n, ps));
}

const [verb, file, ...rest] = process.argv.slice(2);
if (verb === 'record' && file) await record(file);
else if (verb === 'report' && file) report(file, rest);
else { console.error('usage: steward-cost.mjs record <file.jsonl> | report <file.jsonl> [--quiet-only] [--build <sha>]'); process.exit(2); }
