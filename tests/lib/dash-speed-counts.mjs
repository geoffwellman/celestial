// The fixture box is the size the brief names, as the dashboard reads it: it starts
// the real server on the box and counts what each feed answers.
//
//   node tests/lib/dash-speed-counts.mjs --box <root>
//
// Prints the counts as JSON and exits 1 when one is not the box's size (SIZE in
// tests/lib/dash-fixture-box.mjs). The counts are the feeds' own answers, so a
// generator that writes data the dashboard cannot read fails here.
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { execFileSync } from 'node:child_process';
import { SIZE } from './dash-fixture-box.mjs';
import { startServer } from './dash-speed.mjs';

const args = process.argv.slice(2);
const root = args[args.indexOf('--box') + 1];
if (!root) { console.error('usage: dash-speed-counts.mjs --box <root>'); process.exit(2); }
const box = JSON.parse(readFileSync(join(root, 'env.json'), 'utf8'));

const OPEN = new Set(['proposed', 'ready', 'building', 'built']);
const server = await startServer(box);
const feed = async (path) => {
  for (let i = 0; i < 80; i++) {
    const r = await fetch(`${server.base}/api/v2/${path}`);
    const j = await r.json();
    if (!(j.loading && j.loading.length)) return j;
    await new Promise((res) => setTimeout(res, 400));
  }
  throw new Error(`${path} still loading`);
};

try {
  const backlog = await feed('backlog?ws=all');
  const prs = await feed('pulls?ws=all&state=open');
  const decisions = await feed('decisions?ws=all');
  const runs = await feed('runs?ws=all');
  const skills = await feed('skills');
  const home = await feed('home?ws=all');
  const counted = {
    backlog_open: backlog.items.filter((i) => OPEN.has(i.status) && !i.archived).length,
    backlog_finished: backlog.items.filter((i) => !OPEN.has(i.status) || i.archived).length,
    products: backlog.products.length,
    open_prs: prs.prs.length,
    decisions: new Set(decisions.items.map((d) => d.id)).size,
    runs: runs.runs.length,
    skills_learned: skills.skills.filter((s) => s.kind === 'learned').length,
    agents: JSON.parse(execFileSync(join(box.bin, 'cel'), ['agent', 'list', '--all', '--json'], { env: { ...process.env, ...box.env } }).toString()).length,
    prs_unavailable: prs.unavailable ?? [],
    prs_reasons: prs.reasons ?? null,
    prs_by: Object.fromEntries(Object.entries(prs.prs.reduce((m, p) => { const k = `${p.ws}/${p.repo}`; m[k] = (m[k] || 0) + 1; return m; }, {}))),
    prs_keys: prs.prs[0] ? Object.keys(prs.prs[0]).slice(0, 12) : [],
    prs_meta: Object.keys(prs).filter((k) => k !== 'prs'),
  };
  const want = {
    backlog_open: SIZE.openBacklog, backlog_finished: SIZE.finishedBacklog, products: 10, open_prs: 190,
    decisions: SIZE.decisions, runs: 20, skills_learned: SIZE.skills, agents: SIZE.agents,
  };
  const bad = Object.keys(want).filter((k) => counted[k] !== want[k]).map((k) => `${k}: ${counted[k]}, want ${want[k]}`);
  console.log(JSON.stringify(counted));
  if (counted.prs_unavailable.length) console.error(`pulls unavailable: ${JSON.stringify(counted.prs_reasons)}`);
  if (bad.length) { console.error(`not the box's size:\n${bad.join('\n')}\nserver:\n${server.output().slice(-1500)}`); process.exitCode = 1; }
} finally {
  await server.stop();
}
