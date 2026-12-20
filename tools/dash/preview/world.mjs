// THE FIXTURE WORLD A DASHBOARD PREVIEW SERVES (tools/dash/preview.sh): a box
// of its own under the preview's data directory - registry, workspaces,
// inbox, review checkouts, checkpoint records, the dashboard's state - and
// every answer the stand-in CLIs give (standin.mjs), all made from the
// dashboard's test fixtures (tests/fixtures/dash-v2), never a second set.
//
//   node world.mjs <world> <host> <port> <build> <commit>
//
// Writes <world> from nothing (the caller removes the old one) and prints the
// server's CEL_DASH_CONFIG. Each fixture's times are moved so its own `at` is
// now: a run is minutes old, a decision as old as its card says, the
// checkpoint's calls inside their 90 days - whenever the preview starts.
//
// The world is the home screen's: its workspaces, each product with its
// repos, agents and open PRs (home.json). Every other fixture is placed by
// its product (a backlog item, a checkpoint call, a run) into the workspace
// that builds it. Repos are declared Forgejo-hosted at an .invalid host, so
// the dashboard lists their PRs through `cel pr list` - the stand-in - and
// never through gh: nothing here can reach a forge.
import { chmodSync, mkdirSync, readFileSync, symlinkSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = join(HERE, '..', '..', '..');
const FX = join(ROOT, 'tests', 'fixtures', 'dash-v2');
const [world, host, port, build, commit] = process.argv.slice(2);
if (!world || !host || !/^[1-9][0-9]*$/.test(port || '')) {
  console.error('usage: world.mjs <world> <host> <port> <build> <commit>');
  process.exit(2);
}

const NOW = Date.now();
const STAMP = /\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})/g;
const moved = (v, by) => {
  if (typeof v === 'string') return v.replace(STAMP, (s) => new Date(Date.parse(s) + by).toISOString());
  if (Array.isArray(v)) return v.map((x) => moved(x, by));
  if (v && typeof v === 'object') return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, moved(x, by)]));
  return v;
};
const raw = (name) => JSON.parse(readFileSync(join(FX, name), 'utf8'));
// a fixture with its times moved so `anchor` (default its own `at`) is now
const fixture = (name, anchor) => { const v = raw(name); return moved(v, NOW - Date.parse(anchor ?? v.at)); };
const iso = (ms) => new Date(ms).toISOString();
const put = (file, text) => { mkdirSync(dirname(file), { recursive: true }); writeFileSync(file, text); };
const putJson = (file, v) => put(file, `${JSON.stringify(v, null, 1)}\n`);
const jsonl = (rows) => rows.map((r) => JSON.stringify(r)).join('\n') + (rows.length ? '\n' : '');
const without = (o, ...keys) => Object.fromEntries(Object.entries(o).filter(([k]) => !keys.includes(k)));

// The preview's box has swap and a disk-monitor history even when the
// recorder's host has neither. The rail and Hosts read the same receipts.
const { box: previewBox, sandboxes } = fixture('hosts.json');
const sandboxDir = join(world, 'home', '.local/share/cel/sandbox');
const sandboxList = sandboxes.running.map(({ since_s, ...row }) => ({
  ...row, state: 'running', life: { history: [{ state: 'running', at: Math.floor(NOW / 1000) - 900 }] },
}));
while (sandboxList.length < sandboxes.kept) sandboxList.push({ id: `kept-${sandboxList.length}`, state: 'stopped' });
for (const row of sandboxList) putJson(join(sandboxDir, 'receipts', `${row.id}.json`), row);
put(join(sandboxDir, 'spend.jsonl'), jsonl([{ ts: Math.floor(NOW / 1000), month: iso(NOW).slice(0, 7), usd: sandboxes.month_usd,
  run: { where: 'sandbox', why: sandboxes.offloads_today.why } }]));

const home = fixture('home.json');
const wsDir = (ws) => join(world, ws);
const WORKSPACES = home.workspaces;
const PRODUCTS = home.products;
const wsOfProduct = (product, fallback) => (PRODUCTS.find((p) => p.name === product) || {}).ws || fallback;
const repoUrl = (ws, repo) => `https://forge.example.invalid/${ws}/${repo}.git`;

// ---- the box: registry, workspaces, the dashboard's own folders ----------
put(join(world, 'registry.yaml'), `workspaces:\n${WORKSPACES.map((w) => `  ${w}: {path: ${JSON.stringify(wsDir(w))}}`).join('\n')}\n`);
for (const ws of WORKSPACES) {
  const mine = PRODUCTS.filter((p) => p.ws === ws);
  const repos = [...new Set(mine.flatMap((p) => p.repos))];
  put(join(wsDir(ws), 'workspace.yaml'), [
    `name: ${ws}`,
    'products:',
    ...mine.map((p) => `  - {name: ${p.name}, mode: ${p.mode}, repos: [${p.repos.join(', ')}]}`),
    'repos:',
    ...repos.map((r) => `  - {name: ${r}, url: ${JSON.stringify(repoUrl(ws, r))}, forge: forgejo}`),
    '',
  ].join('\n'));
}
for (const d of ['home', 'state', 'update', 'effects', 'reviews', 'inbox']) mkdirSync(join(world, d), { recursive: true });

// ---- who is running: home's agents, each where cel would stand it --------
// a product agent in its repo's checkout (so the branch it is on, and that
// branch's PR, read as they do on a box), a lane in its lane folder, a
// reviewer in its review checkout
const agentDir = (a) => {
  if (a.role === 'lane') return join(wsDir(a.ws), '.cel', 'solo', a.product, `lane-${a.lane}`);
  if (a.role === 'reviewer') return join(world, 'reviews', `${a.repo}-pr-${a.pr}`);
  if (a.role === 'QA') return join(world, 'reviews', `${a.repo}-pr-${a.pr}-qa-${a.focus || 'browser'}`);
  // a lead is stood where cel stands it: its product's folder (lib/workspace.sh ws_lead_dir)
  if (a.role === 'lead') return join(wsDir(a.ws), '.cel', 'products', a.product, 'lead');
  if (a.role === 'core') return join(world, 'root');
  return a.branch ? join(wsDir(a.ws), 'repos', a.repo) : wsDir(a.ws);
};
const roster = home.agents.map((a, i) => {
  const cwd = agentDir(a);
  mkdirSync(cwd, { recursive: true });
  if (a.branch && a.role !== 'reviewer' && a.role !== 'QA') put(join(cwd, '.git', 'HEAD'), `ref: refs/heads/${a.branch}\n`);
  const rex = a.backend !== 'herdr';
  // cel's roster names a standing agent by role (a lead with its product); the others it places by their folders
  const standing = a.role === 'lead' ? { role: 'lead', product: a.product } : a.role === 'core' ? { role: 'core' } : {};
  return { name: a.name, agent: a.runtime, agent_status: a.status, cwd, backend: rex ? 'rex' : 'herdr',
    pane_id: rex ? `rex/${a.name}/1` : `w${i + 1}:p1`, ...(rex ? { workspace: wsDir(a.ws) } : { workspace_id: `w${i + 1}` }), ...standing };
});

// ---- the plane's documents: cel fleet, cel pr list and approvals ----------
const fleet = {
  workspaces: WORKSPACES.map((ws) => ({
    name: ws,
    units: PRODUCTS.filter((p) => p.ws === ws).map((p) => ({ name: p.name, mode: p.mode, repos: p.repos, solo_worktrees: p.worktrees })),
    orchestrators: home.agents.filter((a) => a.ws === ws && ['product agent', 'lane', 'workspace agent'].includes(a.role))
      .map((a) => ({ name: a.name, ws, product: a.product, model: a.model || '-', since: a.since ? Math.floor(Date.parse(a.since) / 1000) : 0, unread: a.unread || 0 })),
  })),
  box: home.box,
};
// each repo's open PRs as `cel pr list` gives a Forgejo repo's
const authorOf = (p) => (home.agents.find((a) => a.branch === p.branch) || home.agents.find((a) => a.ws === p.ws && a.role === 'product agent') || { name: 'owner' }).name;
const prs = {};
for (const p of home.prs) {
  const key = `${p.ws}/${p.repo}`;
  (prs[key] ||= { open: [], merged: [] }).open.push({ number: p.number, title: p.title, url: p.url, head_ref: p.branch,
    mergeable: p.mergeable === 'CONFLICTING' ? 'conflicting' : 'clean', draft: !!p.draft, author: authorOf(p),
    created_at: iso(NOW - 2 * 86400e3), updated_at: iso(NOW - 3600e3) });
}
const VERDICT = { APPROVED: 'approved', CHANGES_REQUESTED: 'changes' };
const approvals = Object.fromEntries(WORKSPACES.map((ws) => [ws, home.prs.filter((p) => p.ws === ws).map((p) => {
  const state = VERDICT[p.review] || 'pending';
  return { ref: `${p.repo}#${p.number}`, state,
    reviewers: [{ alias: (p.waiting && p.waiting[0]) || `${p.repo}-pr-${p.number}-review`, required: true, state }] };
})]));

// ---- usage: `cel quota --json` read back out of the usage card ------------
// A window that resets is placed half way through it, so its pace projects
// as a running window's would.
const usage = fixture('usage.json');
const WINDOW_MS = { '5h': 5 * 3600e3, '7d': 7 * 86400e3 };
const quota = { subscriptions: [], orch_pool: { live: [], disabled: [] }, gateway: [], balances: [] };
for (const g of usage.groups) {
  for (const a of g.accounts) {
    quota.subscriptions.push({ provider: g.provider, label: a.who, account: a.account, extra: { state: a.state || '', reason: a.reason || '' },
      windows: a.windows.map((w) => ({ name: w.name, scope: w.scope, used_pct: w.used_pct, reset: w.reset === true || undefined,
        resets_at: w.reset ? null : w.resets ? iso(NOW + (WINDOW_MS[w.name] || 86400e3) / 2) : null })) });
    if (a.tags.includes('orch')) quota.orch_pool.live.push(a.who);
    if (a.tags.includes('not orch')) quota.orch_pool.disabled.push(a.who);
    if (a.tags.includes('workers')) quota.gateway.push(`${g.provider}|${a.who}`);
  }
}
for (const b of usage.balances) {
  for (const ws of b.workspaces) quota.balances.push({ provider: b.provider, workspace: ws, remaining: b.remaining, floor: b.floor, unit: b.unit, state: b.state, vetoed: b.vetoed });
}

// the gateway's accounts and pools as `cel gateway pools --json` gives them, and
// each pool's usage as `cel quota --json` gives its `pools` (the Accounts screen)
const accounts = fixture('accounts.json');
Object.assign(quota, { pools: accounts.usage.pools, pools_applied: false, agents_not_in_a_pool: [] });

// ---- decisions, backlog and its reviews ------------------------------------
const decisions = fixture('decisions.json').items;
const backlog = Object.fromEntries(WORKSPACES.map((ws) => [ws, []]));
const reviews = Object.fromEntries(WORKSPACES.map((ws) => [ws, {}]));
for (const it of fixture('backlog.json').items) {
  const ws = wsOfProduct(it.product, it.ws);
  if (!backlog[ws]) continue;
  backlog[ws].push({ ...without(it, 'ws'), prs: it.prs.map((p) => ({ repo: p.repo, number: p.number, url: p.url })) });
  for (const p of it.prs) {
    const key = `${p.repo}#${p.number}`;
    if (p.review) reviews[ws][key] = p.review;
    for (const s of p.slots || []) reviews[ws][`${key}/${s.slot}`] = without(s, 'slot');
  }
}
for (const ws of WORKSPACES) putJson(join(wsDir(ws), '.cel', 'solo-reviews.json'), reviews[ws]);

// ---- the risk checkpoint: each product's record, as the gate wrote it -----
// gate.py's page read back into the lines it was made from: each call, its
// outcome and its label, the timeouts and the replays, oldest first.
const ck = fixture('checkpoint.json');
const records = {};
const rec = (ws, product) => (records[`${ws}/${product}`] ||= []);
for (const r of [...ck.calls].reverse()) {
  const out = rec(wsOfProduct(r.product, r.ws), r.product);
  if (r.kind === 'timeout') {
    out.push({ kind: 'timeout', id: r.id, at: r.at, repo: r.repo, pr: r.pr, head: r.head, via: r.via, budget_seconds: r.budget_seconds });
    continue;
  }
  const e = r.evidence || {};
  out.push({ kind: 'call', id: r.id, at: r.at, repo: r.repo, pr: r.pr, head: r.head, call: r.call, score: r.score, rules: r.rules,
    band: e.band, floors: e.floors, points: e.points, process: e.process, reasons: e.reasons, t0: e.t0, gates: e.gates,
    signals: e.signals, overlay: e.overlay, ...r.made });
  if (r.outcome) out.push({ kind: 'outcome', id: r.id, outcome: r.outcome, happened: r.happened });
  if (r.label) out.push({ kind: 'label', id: r.id, label: r.label, by: r.by, via: r.via, at: r.labelled_at, note: r.note });
}
for (const p of ck.products) for (const rp of p.replays || []) rec(wsOfProduct(p.product, p.ws), p.product).push({ kind: 'replay', ...rp });
for (const [key, lines] of Object.entries(records)) {
  const [ws, product] = key.split('/');
  put(join(wsDir(ws), '.cel', 'checkpoint', `${product}.jsonl`), jsonl(lines));
}

// ---- pipelines and their runs ----------------------------------------------
const pipelineFile = (ws, product) => join(wsDir(ws), '.cel', 'pipelines', `${product}.yaml`);
const pipelines = Object.fromEntries(WORKSPACES.map((ws) => [ws, {}]));
const pf = fixture('pipeline.json', raw('pipeline.json').read_at);
{
  const ws = wsOfProduct(pf.product, pf.ws);
  put(pipelineFile(ws, pf.product), pf.text);
  pipelines[ws][pf.product] = { file: pipelineFile(ws, pf.product), text: pf.text, valid: pf.valid, problems: pf.problems, pipeline: pf.pipeline };
}
const runsAt = raw('runs.json').at;
const listed = fixture('runs.json').runs;
const full = without(fixture('run.json', runsAt), 'ws', 'earlier', 'read_at');
// A run the fixtures show in the list only is drawn from the one they show
// whole: the same pipeline's steps, each at the state the run's own status
// and step put it.
const runOf = (e, ws) => {
  if (e.id === full.id) return { ...full, record: join(wsDir(ws), '.cel', 'runs', e.product, e.id, 'events.jsonl') };
  const at = full.steps.findIndex((s) => s.id === e.at);
  const steps = full.steps.map((s, i) => {
    const state = e.status === 'done' ? 'returned' : at < 0 || i > at ? 'pending' : i < at ? 'returned' : e.status === 'running' ? 'running' : 'pending';
    const ran = state !== 'pending';
    return { ...s, state, rounds: ran ? Math.max(1, s.rounds || 0) : 0, agent: ran ? s.agent : null, cost_usd: 0, active_secs: ran ? s.active_secs : 0,
      started_at: ran ? e.created_at : null, ended_at: state === 'returned' ? e.updated_at : null,
      handover: state === 'returned' ? s.handover : null, verdicts: state === 'returned' ? s.verdicts : [] };
  });
  const log = [{ seq: 1, at: e.created_at, by: 'owner', event: 'run_created', start: full.start }];
  return { ...full, id: e.id, status: e.status, at: e.at, said: e.said, card: e.card, input: e.input, created_at: e.created_at,
    updated_at: e.updated_at, cost_usd: e.cost_usd ?? 0, steps, moves: [], decisions: [], log, events: log.length,
    halted: e.status === 'halted' ? e.said : null, problems: e.status === 'halted' ? [e.said] : [],
    record: join(wsDir(ws), '.cel', 'runs', e.product, e.id, 'events.jsonl') };
};
const runs = Object.fromEntries(WORKSPACES.map((ws) => [ws, []]));
const shows = {};
for (const r of listed) {
  const ws = wsOfProduct(r.product, r.ws);
  if (!runs[ws]) continue;
  const e = without(r, 'ws');
  runs[ws].push(e);
  shows[`${ws}/${r.product}/${r.id}`] = runOf(e, ws);
}

// ---- the box's shared agents: `cel shared list --json`, its file where the
// world's HOME would keep it ------------------------------------------------
const sharedFx = fixture('shared.json');
const shared = { file: join(world, 'home', '.local', 'share', 'cel', 'shared', 'agents.yaml'), agents: sharedFx.agents };

// ---- a step's agent terminal: an agent's conversation, as rex shows it ----
const tail = raw(join('drive', 'tail.json'));
const terminal = tail.events.map((e) => (e.kind === 'user' ? `> ${e.text}` : e.kind === 'tool' ? `● ${e.tool.summary}`
  : e.kind === 'assistant' ? e.text : null)).filter(Boolean).join('\n');

// ---- the inbox: a little mail moving, as the classic page shows it ---------
const mail = (n, ago, to, from, kind, message) => ({ id: String(1800000000000000000n + BigInt(n)), ts: iso(NOW - ago * 1000), to, from, kind, message });
for (const ws of WORKSPACES) {
  const mine = home.agents.filter((a) => a.ws === ws);
  const lead = mine.find((a) => a.role === 'product agent');
  put(join(world, 'inbox', `${ws}.jsonl`), jsonl(lead ? [
    mail(1, 5400, lead.name, 'owner', 'owner', 'Please pick up the CSV export next.'),
    ...mine.filter((a) => a !== lead).map((a, i) => mail(2 + i, 1800 - i * 300, lead.name, a.name, 'status', `${a.name}: ${a.status}`)),
  ] : []));
}

// ---- the stand-ins and the plane root the server runs them from ------------
// The server runs `<CEL_ROOT>/bin/cel` for the roster, quota and decisions,
// and CEL_DASH_CEL for the rest: both are the stand-in. CEL_ROOT is a root of
// the world's own whose lib, tools and docs are this checkout's.
const node = process.execPath;
const wrapper = (tool) => `#!/bin/sh\nexec ${JSON.stringify(node)} ${JSON.stringify(join(HERE, 'standin.mjs'))} ${tool} ${JSON.stringify(world)} "$@"\n`;
for (const tool of ['cel', 'gh', 'herdr', 'rex']) {
  put(join(world, 'bin', tool), wrapper(tool));
  chmodSync(join(world, 'bin', tool), 0o755);
}
put(join(world, 'root', 'bin', 'cel'), wrapper('cel'));
chmodSync(join(world, 'root', 'bin', 'cel'), 0o755);
for (const d of ['lib', 'tools', 'docs', 'VERSION']) symlinkSync(join(ROOT, d), join(world, 'root', d));

// ---- the bots: `cel bot list --json` answers the declared rows; each bot's folder sits where the dashboard reads it (under
// HOME, the default). A bot's state, runs and reports come from the fixture, its times moved to now. Nothing runs: the
// stand-in refuses every bot verb.
const botFeed = fixture('bots.json');
const botDetail = fixture(join('bots', 'detail.json'), botFeed.at);
const botState = join(world, 'home', '.local/state/cel/bots');
const today = iso(NOW).slice(0, 10);
const botRows = botFeed.bots.map((b) => (b.valid
  ? { file: b.file, id: b.id, about: b.about, enabled: b.enabled, scope: b.scope, run: b.run, may: b.may, outside: b.outside, cap: b.cap, valid: true }
  : { file: b.file, id: null, valid: false }));
for (const b of botFeed.bots.filter((x) => x.valid)) {
  const dir = join(botState, b.id);
  const runs = b.id === 'housekeeper' ? [...botDetail.runs].reverse() : b.last_run ? [b.last_run] : [];
  putJson(join(dir, 'state.json'), { stopped: b.stopped, days: { [today]: { spent: b.spent_today ?? 0 } }, fingerprint: null, runs });
  const reports = b.id === 'housekeeper' ? botDetail.reports : b.latest_report ? [{ name: b.latest_report.name, text: `${b.latest_report.head}\n` }] : [];
  for (const r of reports) put(join(dir, 'reports', r.name), r.text);
}

putJson(join(world, 'answers.json'), {
  workspaces: Object.fromEntries(WORKSPACES.map((ws) => [ws, wsDir(ws)])),
  roster, fleet, prs, approvals, quota, gateway: accounts, decisions, backlog, pipelines, runs, shows, shared, terminal, sandboxList,
  receipt: raw(join('drive', 'receipt.json')),
  bots: botRows,
  settings: raw('settings.json'),
});

const repos = (ws) => [...new Set(PRODUCTS.filter((p) => p.ws === ws).flatMap((p) => p.repos))].map((r) => ({ name: r, slug: `${ws}/${r}` }));
const list = WORKSPACES.map((ws) => ({ name: ws, wsdir: wsDir(ws), repos: repos(ws), services: [] }));
process.stdout.write(JSON.stringify({ ...list[0], host, port: Number(port), build, commit, workspaces: list, previewBox }));
