// The box-size checks (tests/dash-box-size.test.sh). One mode each:
//   node tests/lib/dash-box-size-check.mjs --box <root> --out <file>
//       the refresh (tests/lib/dash-box-size.mjs) run against the fixture box's own dashboard, by GET, into <file>
//   node tests/lib/dash-box-size-check.mjs --numbers <file>
//       the committed file and the refreshed one hold numbers only (textIn in dash-box-size.mjs), under the same key paths.
//       Prints "numbers only" when so, else where they differ (never a value: a feed's text is what this check keeps out).
//   node tests/lib/dash-box-size-check.mjs --holds <file>
//       the fixture's counts (<file>, refreshed from the fixture box) are not under the committed file's: each count in the
//       file's own counts is at least the fixture's, element for element in each sorted list, except the counts
//       NOT_MATCHED names with the reason. Prints "holds" when so, else each count that is under.
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { execFile } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { startServer } from './dash-speed.mjs';
import { DEFAULT_OUT, NOT_MATCHED, textIn } from './dash-box-size.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));
const CLI = join(HERE, 'dash-box-size.mjs');
const args = process.argv.slice(2);
const opt = (name) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : null; };
const committed = () => JSON.parse(readFileSync(DEFAULT_OUT, 'utf8'));

// every key path of a JSON tree (arrays as "[]")
const paths = (v, p = '', out = new Set()) => {
  if (Array.isArray(v)) { out.add(`${p}[]`); for (const x of v) paths(x, `${p}[]`, out); }
  else if (v !== null && typeof v === 'object') for (const [k, x] of Object.entries(v)) { out.add(`${p}.${k}`); paths(x, `${p}.${k}`, out); }
  return out;
};

const mode = args.find((a) => ['--box', '--numbers', '--holds'].includes(a));
if (mode === '--box') {
  const root = opt('--box');
  const out = opt('--out');
  if (!root || !out) { console.error('usage: dash-box-size-check.mjs --box <root> --out <file>'); process.exit(2); }
  const box = JSON.parse(readFileSync(join(root, 'env.json'), 'utf8'));
  // port 0 (the kernel's own) is the suite's; outside the suite a free port is named with --port, as dash-speed.mjs asks
  const s = await startServer(box, { port: Number(opt('--port') ?? 0) });
  const dir = mkdtempSync(join(tmpdir(), 'box-size-'));
  try {
    await new Promise((resolve, reject) => execFile(process.execPath, [CLI, '--from', s.base, '--out', out], { timeout: 900000 },
      (err, _stdout, stderr) => (err ? reject(new Error(`${stderr.trim() || err.message}\n--- the fixture dashboard's log, last lines ---\n${s.output().slice(-4000)}`)) : resolve())));
    console.log(`refreshed from the fixture dashboard into ${out}`);
  } finally {
    rmSync(dir, { recursive: true, force: true });
    await s.stop();
  }
} else if (mode === '--numbers') {
  const want = committed();
  const got = JSON.parse(readFileSync(opt('--numbers'), 'utf8'));
  const problems = [...textIn(want).map((x) => `the committed file: ${x}`), ...textIn(got).map((x) => `the refreshed file: ${x}`)];
  const gotPaths = paths(got), wantPaths = paths(want);
  for (const p of gotPaths) if (!wantPaths.has(p)) problems.push(`key path not in the committed file: ${p}`);
  for (const p of wantPaths) if (!gotPaths.has(p)) problems.push(`key path missing from the output: ${p}`);
  if (problems.length) { console.error([...new Set(problems)].join('\n')); process.exitCode = 1; }
  else console.log(`numbers only: ${gotPaths.size} key paths, in the committed file and the refreshed one`);
} else if (mode === '--holds') {
  const want = committed();
  const got = JSON.parse(readFileSync(opt('--holds'), 'utf8'));
  // a not_matched path names a count and every count beneath it
  const skipping = (p) => NOT_MATCHED.some((m) => p === m.path || p.startsWith(`${m.path}.`) || p.startsWith(`${m.path}[`));
  const under = [];
  let held = 0, skipped = 0;
  // a count's path, its fixture value and its committed value; a sorted list is held element for element, and must be as long
  const walk = (w, g, p) => {
    if (Array.isArray(w)) {
      if (!Array.isArray(g)) { under.push(`${p}: no list in the fixture`); return; }
      if (skipping(p)) { skipped++; return; }
      if (g.length < w.length) under.push(`${p}: ${g.length} entries, the file has ${w.length}`);
      w.forEach((x, i) => {
        if (typeof x !== 'number') return;
        if (i >= g.length) return;
        held++;
        if (g[i] < x) under.push(`${p}[${i}]: ${g[i]} < ${x}`);
      });
      return;
    }
    if (w !== null && typeof w === 'object') {
      for (const [k, x] of Object.entries(w)) walk(x, g?.[k], p ? `${p}.${k}` : k);
      return;
    }
    if (typeof w !== 'number') return;
    if (skipping(p)) { skipped++; return; }
    held++;
    if (typeof g !== 'number') under.push(`${p}: missing in the fixture`);
    else if (g < w) under.push(`${p}: ${g} < ${w}`);
  };
  walk(want.counts, got.counts, '');
  if (under.length) { console.error(`${under.length} count(s) under the file:\n${under.join('\n')}`); process.exitCode = 1; }
  else console.log(`holds: ${held} counts at least the file's, ${skipped} not matched (NOT_MATCHED in dash-box-size.mjs)`);
} else {
  console.error('usage: dash-box-size-check.mjs --box <root> --out <file> | --numbers <file> | --holds <file>');
  process.exit(2);
}
