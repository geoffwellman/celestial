// The dashboard's fixture box: a scratch box the size of the owner's, written
// in the formats cel itself reads. The dashboard runs the real server and the
// real cel over it; only the verbs that would leave the box (gh, herdr, the
// gateway's accounts and quota, the forge's approvals, the fleet's live
// process table) answer from fixture files. Every name is invented (alpha,
// beta, widget, gadget and the like): public hygiene refuses real ones.
//
//   import { buildBox, SIZE } from './dash-fixture-box.mjs'
//   const box = buildBox('/tmp/scratch')   // -> { env, path, counts }
//
// The generator is deterministic for a seed: the same SIZE gives the same box,
// so a before and an after run measure the same data.
import { mkdirSync, writeFileSync, chmodSync, readFileSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

// The box's size: what the owner's box holds (b108's brief, 23 December).
export const SIZE = Object.freeze({
  skills: 1700,
  openBacklog: 55,
  finishedBacklog: 230,
  openPrsPerRepo: 19,
  mergedPrsPerRepo: 40,
  decisions: 30,
  decisionsWithOptions: 12,
  agents: 17,
  talks: 6,
  runsPerProduct: 2,
  riskCalls: 12,
});

// Two workspaces, ten products, one repo per product.
export const WORKSPACES = [
  { name: 'alpha', products: ['widget', 'gadget', 'sprocket', 'lever', 'bracket'] },
  { name: 'beta', products: ['hinge', 'spring', 'cog', 'gear', 'pulley'] },
];

const REPO_ROOT = join(dirname(fileURLToPath(import.meta.url)), '..', '..');
// the stand-in for the four verbs the timed buttons send (see SCRIPT.cel)
const STANDIN = join(dirname(fileURLToPath(import.meta.url)), 'dash-speed-standin.mjs');

// mulberry32: a small seeded generator, so every box is the same box
const rng = (seed) => () => {
  seed |= 0; seed = (seed + 0x6d2b79f5) | 0;
  let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
  t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
  return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
};

const pick = (r, xs) => xs[Math.floor(r() * xs.length)];
const writeJson = (file, value) => writeFileSync(file, JSON.stringify(value, null, 1) + '\n');
const writeLines = (file, rows) => writeFileSync(file, rows.map((row) => JSON.stringify(row)).join('\n') + '\n');
const mkdirs = (...dirs) => dirs.forEach((d) => mkdirSync(d, { recursive: true }));

const SUBJECTS = ['the layout', 'the sign-in page', 'the export', 'the settings form', 'the search box', 'the import step',
  'the report', 'the empty state', 'the retry path', 'the status line', 'the bulk action', 'the mobile menu'];
const VERBS = ['tighten', 'rework', 'split', 'fix', 'add', 'trim', 'document', 'cache', 'guard', 'speed up'];
const TOPICS = ['launch copy', 'colour for the banner', 'retry limit', 'pricing tier', 'data retention', 'the default region',
  'the onboarding order', 'the alert threshold', 'which map provider', 'the export format'];

// Deterministic words and sentences, for names and text the screens show
const sentence = (r, n) => Array.from({ length: n }, () => pick(r, ['the', 'a', 'page', 'check', 'owner', 'agent', 'lane', 'run', 'card',
  'queue', 'reads', 'shows', 'waits', 'for', 'when', 'after', 'each', 'change', 'lands', 'merge', 'safe', 'quiet', 'slow', 'clear'])).join(' ');

// A pseudo-random ISO time, `ago` ms before `now`
const isoAgo = (now, ago) => new Date(now - ago).toISOString();

// The herdr stub, the gh stub and the cel wrapper are small scripts in bin/.
// cel's own verbs (backlog, decide, runs, agents, skills) are the real ones.
const SCRIPT = {
  herdr: `#!/usr/bin/env bash
# fixture herdr: the box's panes, from fixtures/agents.json; a focus or a send is only recorded
printf '%s\\n' "$*" >> "$FX/herdr.log"
case "$1 $2" in
  "agent list"|"pane list"|"workspace list") cat "$FX/agents.json" ;;
  *) printf '{"result":{"agents":[],"workspaces":[],"panes":[]}}' ;;
esac
`,
  gh: `#!/usr/bin/env node
// fixture gh: \`gh pr list --repo <slug> --state <s> --limit <n>\` answers from the repo's fixture file; anything else is []
const { readFileSync, appendFileSync, existsSync } = require('node:fs');
const fx = process.env.FX;
const argv = process.argv.slice(2);
appendFileSync(fx + '/gh.log', argv.join(' ') + '\\n');
if (argv[0] === 'pr' && argv[1] === 'list') {
  const arg = (name, dflt) => { const i = argv.indexOf(name); return i >= 0 ? argv[i + 1] : dflt; };
  const repo = arg('--repo', ''), state = arg('--state', 'open'), limit = Number(arg('--limit', '30'));
  const file = fx + '/gh/' + repo.replace('/', '__') + '.json';
  if (!existsSync(file)) { process.stdout.write('[]'); process.exit(0); }
  const data = JSON.parse(readFileSync(file, 'utf8'));
  const rows = state === 'merged' ? data.merged : state === 'all' ? [...data.open, ...data.merged] : data.open;
  process.stdout.write(JSON.stringify(rows.slice(0, limit)));
  process.exit(0);
}
process.stdout.write('[]');
`,
  cel: `#!/usr/bin/env bash
# the fixture box's cel: the verbs that leave the box answer from fixtures/; every other verb is the real cel
case "$1 $2" in
  "gateway pools") cat "$FX/pools.json"; exit 0 ;;
  "pr approvals") cat "$FX/approvals.json"; exit 0 ;;
  "subagents list") cat "$FX/subagents.json"; exit 0 ;;
  "serve list") cat "$FX/serve.json"; exit 0 ;;
  "shared list") printf '[]'; exit 0 ;;
  "services "*) printf '[]'; exit 0 ;;
  # the verbs the four timed dashboard buttons send (restart, land, stop a server, save a subagent model) go to the stand-in,
  # which answers their one shape of call as cel does and refuses any other, so nothing real runs. The agent restart of core
  # is routed too, and refused: no timed button restarts core.
  "pr land"|"agent start"|"agent restart"|"serve stop"|"subagents set") exec "$CEL_NODE" "$CEL_STANDIN" "$@" ;;
  "serve preview") case " $* " in *" --stop "*) exec "$CEL_NODE" "$CEL_STANDIN" "$@" ;; esac ;;
esac
case "$1" in
  quota) cat "$FX/quota.json"; exit 0 ;;
  fleet) cat "$FX/fleet.json"; exit 0 ;;
esac
exec /bin/bash "$CEL_REAL" "$@"
`,
};

// The skill folders: a SKILL.md with a name and a description, in cel's box folder
const writeSkills = (dir, count, r) => {
  const words = ['deploy', 'review', 'draft', 'trace', 'audit', 'sketch', 'budget', 'merge', 'report', 'probe', 'index', 'migrate', 'render', 'verify', 'sweep', 'route', 'cache', 'bundle'];
  const areas = ['pages', 'pulls', 'backlog', 'runs', 'accounts', 'talk', 'skills', 'risk', 'hosts', 'agents', 'settings', 'inbox'];
  for (let i = 0; i < count; i++) {
    const name = `${pick(r, words)}-${pick(r, areas)}-${String(i).padStart(4, '0')}`;
    const folder = join(dir, name);
    mkdirs(folder);
    const description = `Use when ${sentence(r, 24)}. ${sentence(r, 14)}.`;
    writeFileSync(join(folder, 'SKILL.md'), `---\nname: ${name}\ndescription: ${description}\n---\n\n# ${name}\n\n${sentence(r, 40)}\n`);
  }
};

// Backlog: open items (proposed to built) and finished ones (accepted, landed, rejected, dropped)
const backlogItems = (r, now, product, ids, open, finished, prs) => {
  const items = [];
  for (let k = 0; k < open; k++) {
    const id = `b${ids.next++}`;
    // the first open item of each product is proposed with criteria: the owner can sign it off
    const status = k === 0 ? 'proposed' : pick(r, ['proposed', 'ready', 'ready', 'building', 'built']);
    items.push({ id, rank: k + 1, title: `${pick(r, VERBS)} ${pick(r, SUBJECTS)}`, status, rev: 1,
      why: sentence(r, 18), acceptance: [{ id: 'a1', text: sentence(r, 12) }, { id: 'a2', text: sentence(r, 10) }],
      prs: status === 'built' ? [prs[k % prs.length]] : [], created_at: isoAgo(now, 86400000 * (3 + k)), updated_at: isoAgo(now, 3600000 * (1 + k)) });
  }
  const done = [];
  for (let k = 0; k < finished; k++) {
    const id = `b${ids.next++}`;
    const status = k % 9 === 0 ? 'rejected' : k % 11 === 0 ? 'dropped' : k % 3 === 0 ? 'accepted' : 'landed';
    done.push({ id, rank: null, title: `${pick(r, VERBS)} ${pick(r, SUBJECTS)}`, status, rev: 2,
      why: sentence(r, 18), acceptance: [{ id: 'a1', text: sentence(r, 12) }], prs: [prs[k % prs.length]],
      created_at: isoAgo(now, 86400000 * (20 + k)), updated_at: isoAgo(now, 86400000 * (1 + k % 19)) });
  }
  return { items, done };
};

// PR fixtures for one repo: open PRs with checks and reviews, merged ones for the ended list
const prRows = (r, now, repo, openCount, mergedCount, firstNumber) => {
  const row = (n, state) => {
    const created = isoAgo(now, 86400000 * (1 + (n % 40)));
    const merged = state === 'MERGED';
    return {
      number: n, title: `${pick(r, VERBS)} ${pick(r, SUBJECTS)}`, url: `https://example.invalid/${repo}/pull/${n}`,
      headRefName: `feature-${n}`, headRefOid: n.toString(16).padStart(40, '0'), baseRefName: 'main',
      createdAt: created, updatedAt: isoAgo(now, 3600000 * (n % 30)), mergedAt: merged ? isoAgo(now, 3600000 * (n % 50)) : null,
      mergeable: merged ? 'UNKNOWN' : pick(r, ['MERGEABLE', 'MERGEABLE', 'CONFLICTING']),
      reviewDecision: merged ? '' : pick(r, ['', '', 'APPROVED', 'CHANGES_REQUESTED', 'REVIEW_REQUIRED']),
      isDraft: !merged && r() < 0.1, author: { login: 'bot-account' }, labels: r() < 0.3 ? [{ name: 'ui' }] : [],
      additions: 10 + Math.floor(r() * 400), deletions: Math.floor(r() * 120), changedFiles: 1 + Math.floor(r() * 12),
      statusCheckRollup: [{ name: 'suite', status: 'COMPLETED', conclusion: pick(r, ['SUCCESS', 'SUCCESS', 'FAILURE']) }, { name: 'lint', status: 'COMPLETED', conclusion: 'SUCCESS' }],
    };
  };
  const open = Array.from({ length: openCount }, (_, k) => row(firstNumber + k, 'OPEN'));
  const merged = Array.from({ length: mergedCount }, (_, k) => row(firstNumber + openCount + k, 'MERGED'));
  return { open, merged };
};

// The box: every file cel and the dashboard read, under `root`
export function buildBox(root, { repo = REPO_ROOT, seed = 20251223, now = Date.now(), size = SIZE } = {}) {
  const r = rng(seed);
  const home = join(root, 'home'), xdg = join(home, '.local', 'share'), cel = join(xdg, 'cel');
  const fx = join(root, 'fixtures'), bin = join(root, 'bin'), inbox = join(root, 'inbox');
  const state = join(root, 'state'), reviews = join(root, 'reviews');
  mkdirs(home, cel, fx, join(fx, 'gh'), bin, inbox, state, reviews, join(root, 'wt'));
  writeFileSync(join(bin, 'herdr'), SCRIPT.herdr);
  writeFileSync(join(bin, 'gh'), SCRIPT.gh);
  writeFileSync(join(bin, 'cel'), SCRIPT.cel);
  for (const f of ['herdr', 'gh', 'cel']) chmodSync(join(bin, f), 0o755);

  const counts = { workspaces: WORKSPACES.length, products: 0, skills: 0, openPrs: 0, mergedPrs: 0, openBacklog: 0,
    finishedBacklog: 0, decisions: 0, decisionsWithOptions: 0, agents: 0, runs: 0, talks: 0, riskCalls: 0 };
  const ids = { next: 1 };
  const repoOf = (ws, p) => ({ name: p, slug: `${ws}/${p}` });

  // the registry and the workspaces
  writeFileSync(join(root, 'registry.yaml'), 'workspaces:\n' + WORKSPACES.map((w) => `  ${w.name}: {path: "${root}/${w.name}"}\n`).join(''));
  const pools = [];
  const quota = { subscriptions: [] };
  const agents = [];
  const allOpenPrs = [];
  let prNumber = 100;
  for (const w of WORKSPACES) {
    const wsDir = join(root, w.name);
    mkdirs(wsDir, join(wsDir, '.cel', 'checkpoint'));
    writeFileSync(join(wsDir, 'workspace.local.yaml'), 'me: owner\n');
    const productRows = w.products.map((p) => `  - {name: ${p}, mode: solo, repos: [${p}]}`).join('\n');
    writeFileSync(join(wsDir, 'workspace.yaml'), `name: ${w.name}\nrepos:\n${w.products.map((p) => `  - {name: ${p}, url: "git@github.com:${w.name}/${p}.git"}`).join('\n')}\nproducts:\n${productRows}\n`);
    for (const p of w.products) {
      counts.products++;
      const repoName = p;
      const pdir = join(wsDir, '.cel', 'products', p);
      mkdirs(pdir, join(pdir, 'lead', 'talks'), join(pdir, 'orchestrator'), join(wsDir, '.cel', 'runs', p), join(wsDir, '.cel', 'pipelines'), join(wsDir, '.cel', 'solo', p, 'lane-ui'));
      // backlog: open and finished items, the finished ones beyond the working list in the archive
      const openHere = Math.floor(size.openBacklog / 10) + (counts.products <= size.openBacklog % 10 ? 1 : 0);
      const finishedHere = Math.floor(size.finishedBacklog / 10) + (counts.products <= size.finishedBacklog % 10 ? 1 : 0);
      // this repo's PRs first, so a backlog item links to a PR that is in the fixture
      const prs = prRows(r, now, `${w.name}/${repoName}`, size.openPrsPerRepo, size.mergedPrsPerRepo, prNumber);
      // the first product's first PR that can land (not #100, which the pull request page opens; not a draft; no conflict) is
      // approved at its head with its checks green: the product page offers its Land button, and cel's approval answers it
      if (counts.products === 1) {
        const ready = prs.open.find((x) => x.number !== 100 && !x.isDraft && x.mergeable === 'MERGEABLE');
        if (ready) {
          ready.reviewDecision = 'APPROVED';
          ready.statusCheckRollup = [{ name: 'suite', status: 'COMPLETED', conclusion: 'SUCCESS' }, { name: 'lint', status: 'COMPLETED', conclusion: 'SUCCESS' }];
        }
      }
      prNumber += size.openPrsPerRepo + size.mergedPrsPerRepo + 1;
      const prsHere = [...prs.open, ...prs.merged].slice(0, 12).map((x) => ({ repo: repoName, number: x.number, url: x.url }));
      const b = backlogItems(r, now, p, ids, openHere, finishedHere, prsHere);
      counts.openBacklog += b.items.length; counts.finishedBacklog += b.done.length;
      const workingDone = b.done.slice(0, 8), archivedDone = b.done.slice(8);
      writeJson(join(pdir, 'backlog.yaml'), { product: p, next: ids.next, items: [...b.items, ...workingDone] });
      writeJson(join(pdir, 'backlog.archive.yaml'), { product: p, next: ids.next, items: archivedDone.map((it) => ({ ...it, archived: true })) });

      counts.openPrs += prs.open.length; counts.mergedPrs += prs.merged.length;
      writeJson(join(fx, 'gh', `${w.name}__${repoName}.json`), prs);
      allOpenPrs.push(...prs.open.map((x) => ({ ws: w.name, product: p, repo: repoName, ...x })));

      // a run and its pipeline: the documented example, named for the product
      const pipelineDoc = readFileSync(join(repo, 'docs', 'pipelines.md'), 'utf8');
      const yamlBlock = pipelineDoc.split('\n').reduce((acc, line) => {
        if (acc.done) return acc;
        if (!acc.on && line === '```yaml') return { ...acc, on: true };
        if (acc.on && line === '```') return { ...acc, done: true };
        return acc.on ? { ...acc, lines: [...acc.lines, line.replace(/^pipeline: celestial$/, `pipeline: ${p}`)] } : acc;
      }, { on: false, done: false, lines: [] }).lines.join('\n');
      writeFileSync(join(wsDir, '.cel', 'pipelines', `${p}.yaml`), yamlBlock + '\n');
      for (let k = 0; k < size.runsPerProduct; k++) {
        const runId = `26121${k}-09000${k}-a${k}b${k}`;
        const rdir = join(wsDir, '.cel', 'runs', p, runId);
        mkdirs(rdir);
        // the snapshot a run was created with: the whole pipeline, as cel validates it when it shows the run
        const pipelineJson = JSON.parse(execFileSync('yq', ['-c', '.', join(wsDir, '.cel', 'pipelines', `${p}.yaml`)], { encoding: 'utf8' }));
        const created = JSON.stringify({ seq: 1, at: isoAgo(now, 3600000 * (k + 2)), by: 'owner', event: 'run_created',
          pipeline: pipelineJson, start: 'owner', input: { request: 'a fixture ask' } });
        writeFileSync(join(rdir, 'events.jsonl'), created + '\n');
        if (k === 1) writeFileSync(join(rdir, 'halt.json'), JSON.stringify({ at: isoAgo(now, 1800000), reason: 'a step needs the owner' }) + '\n');
        counts.runs++;
      }

      // talks: a lead's transcript for the first products
      if (counts.talks < size.talks) {
        const tdir = join(pdir, 'lead', 'talks');
        writeFileSync(join(tdir, `2026-12-22-t${counts.talks + 1}.md`), `# Talk ${counts.talks + 1}\n\n${sentence(r, 60)}.\n`);
        counts.talks++;
      }

      // the product's orchestrator, its lane and its reviewer (the roster's agents)
      agents.push({ name: `${p}-orch`, agent: 'omp', agent_status: pick(r, ['working', 'idle']), cwd: join(pdir, 'orchestrator'), pane_id: `w1:${agents.length + 1}` });
      if (counts.products <= 4) agents.push({ name: `${p}-ui`, agent: 'claude', agent_status: 'working', cwd: join(wsDir, '.cel', 'solo', p, 'lane-ui'), pane_id: `w1:${agents.length + 1}` });
      quota.subscriptions.push({ provider: 'claude', label: `${p}@example.invalid`, windows: [{ name: '5h', scope: null, used_pct: 20 + (counts.products * 7) % 60, resets_at: isoAgo(now, -3600000 * 3) }] });
      pools.push({ name: `pool-${p}`, accounts: [] });
    }
  }
  // the roster: 17 agents in all, the orchestrators and lanes above, then core, the leads and reviewers
  const extra = size.agents - agents.length;
  for (let k = 0; k < extra; k++) {
    const kind = k === 0 ? 'core' : k % 2 ? 'review' : 'lead';
    const wsName = WORKSPACES[k % WORKSPACES.length].name;
    agents.push({ name: kind === 'core' ? 'core' : kind === 'lead' ? `${WORKSPACES[0].products[k % 5]}-lead` : `${WORKSPACES[1].products[k % 5]}-pr-${200 + k}-review`,
      agent: kind === 'core' ? 'pi' : 'pi', agent_status: pick(r, ['idle', 'working']), cwd: join(root, 'wt', `${kind}-${k}`), pane_id: `w2:${k + 1}`, workspace: wsName });
  }
  writeJson(join(fx, 'agents.json'), { result: { agents: agents.slice(0, size.agents), workspaces: [], panes: [] } });
  counts.agents = Math.min(agents.length, size.agents);

  // decisions: the inbox's asks, most of them open, with options on some; the checkpoint's risk calls among them
  const inboxRows = { alpha: [], beta: [] };
  for (let k = 0; k < size.decisions; k++) {
    const wsName = k % 3 === 0 ? 'beta' : 'alpha';
    const p = WORKSPACES.find((w) => w.name === wsName).products[k % 5];
    // BigInt: past 2^53 a number rounds, and every card had one id, so answering one answered them all
    const id = String(1765100000000000001n + BigInt(k));
    const withOptions = k < size.decisionsWithOptions;
    const prs = [{ ref: `${p}#${100 + k}` }];
    const row = { id, ts: isoAgo(now, 3600000 * (k + 1)), kind: 'decision', to: 'owner', asker: `${p}-orch`,
      title: `Pick ${pick(r, TOPICS)} for ${p}`, context: sentence(r, 26), happened: sentence(r, 12), choice: `${pick(r, TOPICS)}?`,
      if_ignored: sentence(r, 8), prs };
    if (withOptions) {
      row.options = [{ label: 'Keep it', tradeoff: 'quick', effect: sentence(r, 6) }, { label: 'Change it', tradeoff: 'slower', effect: sentence(r, 6) }];
      if (k % 2 === 0) row.recommended = 2;
      counts.decisionsWithOptions++;
    }
    if (k >= size.decisions - size.riskCalls) {
      row.asker = 'checkpoint'; row.group_key = `checkpoint-labels:${p}`; row.title = `Risk check: ${p}#${100 + k}`;
      row.options = [{ label: 'Land', tradeoff: 'ship it' }, { label: 'Block', tradeoff: 'hold it' }];
      counts.riskCalls++;
    }
    inboxRows[wsName].push(row);
    counts.decisions++;
  }
  writeLines(join(inbox, 'alpha.jsonl'), inboxRows.alpha);
  writeLines(join(inbox, 'beta.jsonl'), inboxRows.beta);
  // the checkpoint records behind the risk calls (cel's own call records)
  for (const w of WORKSPACES) {
    const calls = inboxRows[w.name].filter((row) => row.asker === 'checkpoint').map((row, k) => {
      const pr = Number(row.prs[0].ref.split('#')[1]);
      const sha = pr.toString(16).padStart(40, '0');
      return { kind: 'call', id: `${row.prs[0].ref.split('#')[0]}#${pr}@${sha}`, at: row.ts, repo: row.prs[0].ref.split('#')[0], pr,
        head: sha, base: 'main', call: 'block', title: `Settings page ${k}`, summary: '', score: 65, floors: [], points: [], process: [],
        signals: { files: 2, changed_lines: 40, code_files: 1, ui_files: k % 3, t2_cases: [], case_evidence: {} }, mode: 'record', rules: 'r5', overlay: true };
    });
    // half of them landed all the same, 14 days on: a miss by its outcome, which waits for the owner's answer
    const outcomes = calls.filter((_, k) => k % 2 === 1).map((c) => ({ kind: 'label', id: c.id, label: 'land', by: null, via: 'outcome', source: 'outcome', at: c.at }));
    writeLines(join(root, w.name, '.cel', 'checkpoint', 'calls.jsonl'), [...calls, ...outcomes]);
  }

  // accounts and quota: the gateway's pools and the subscriptions' windows
  writeJson(join(fx, 'pools.json'), { set: true, ok: true, applied: true,
    accounts: pools.map((pl, k) => ({ id: `acct-${k}`, label: `account ${k}`, disabled: k === 3 })),
    workspaces: WORKSPACES.map((w) => ({ name: w.name, pool: `pool-${w.products[0]}` })),
    pools: pools.slice(0, 6), faults: [], warnings: [] });
  // each pool's usage, which cel quota gives once pools are set (lib/quota.sh _quota_pool_view)
  quota.pools_applied = true;
  quota.pools = pools.slice(0, 6).map((pl, k) => ({ name: pl.name, default: k === 0, overflow: null, total: 1, usable: k === 3 ? 0 : 1,
    state: k === 3 ? 'full' : 'free', full: k === 3, resets_at: null, tightest: null, cooling: [], cooling_unknown: [],
    unusable: k === 3 ? [{ account: `acct-${k}`, why: 'disabled' }] : [], out: [],
    accounts: [{ id: `acct-${k}`, usable: k !== 3, disabled: k === 3, cooling: false, cooling_until: null, spent: [], tightest: null }] }));
  writeJson(join(fx, 'quota.json'), quota);
  writeJson(join(fx, 'fleet.json'), { workspaces: WORKSPACES.map((w) => ({ name: w.name,
    units: w.products.map((p) => ({ name: p, mode: 'solo', repos: [p], solo_worktrees: 2 })),
    orchestrators: w.products.map((p) => ({ name: `${p}-orch`, ws: w.name, product: p, model: 'gw/claude-opus', since: Math.floor(now / 1000) - 7200, unread: 1 })) })),
    box: { total_mb: 8192, used_pct: 40, agents_rss_mb: 1024 } });
  writeJson(join(fx, 'approvals.json'), allOpenPrs.map((x) => ({ ref: `${x.repo}#${x.number}`, state: x.reviewDecision === 'APPROVED' ? 'approved' : 'pending', head: x.headRefOid })));
  // cel's own answers to `cel subagents list --json` (lib/subagents.sh _sub_list): the task classes, the box's default models,
  // and each workspace's pool and models; and to `cel serve list --json` (lib/serve.sh serve_list_json): one ledgered server
  const subDefault = { scout: 'claude-haiku-5-5', routine: 'claude-sonnet-5-5', plan: 'claude-sonnet-5-5', review: 'claude-opus-5-5', quick: 'claude-haiku-5-5', vision: 'claude-sonnet-5-5' };
  const subClasses = [['scout', 'Scouting and search', 'Searching and reading code', 'smol'], ['routine', 'Routine tasks', 'Routine edits and everyday subagent work', 'task'],
    ['plan', 'Planning', 'Planning a change before it is made', 'plan'], ['review', 'Review or second opinion', 'A second opinion on work', 'advisor'],
    ['quick', 'Tiny jobs', 'Commit messages and other tiny jobs', 'tiny'], ['vision', 'Vision', 'Reading screenshots and images', 'vision']]
    .map(([id, label, help, omp_role]) => ({ id, label, help, omp_role }));
  writeJson(join(fx, 'subagents.json'), { classes: subClasses, default: subDefault,
    workspaces: WORKSPACES.map((w) => ({ name: w.name, pool: `pool-${w.products[0]}`, pool_set: `pool-${w.products[0]}`, models: subDefault, overrides: {} })) });
  writeJson(join(fx, 'serve.json'), [{ name: 'widget-demo', unit: 'cel-serve-widget-demo', owner: 'widget-orch', workspace: 'alpha', worktree: join(root, 'alpha', 'widget'),
    command: 'python3 -m http.server 4100', port: 4100, started_at: Math.floor(now / 1000) - 600, ttl_seconds: 28800, permanent: false,
    last_request_at: Math.floor(now / 1000) - 60, memory_mb: 48, age_seconds: 600, managed: true }]);

  // skills: the box's folder (cel reads its index and each SKILL.md)
  writeSkills(join(home, '.omp', 'agent', 'managed-skills'), size.skills, r);
  counts.skills = size.skills;

  // the shared agents the documented pipeline names (docs/shared-agents.md), so that the pipeline checks as valid
  mkdirs(join(cel, 'shared'));
  writeFileSync(join(cel, 'shared', 'agents.yaml'), 'version: 1\nagents:\n  - {name: reviewer, kind: reviewer, about: "Reviews a PR at its head.", concurrency: 1}\n'
    + '  - {name: qa, kind: qa, focus: browser, about: "Uses the change in a browser."}\n');
  // settings: the box config cel's settings screen reads
  writeFileSync(join(cel, 'config.yaml'), 'box:\n  min_available_mb: 4000\nsandbox:\n  monthly_ceiling_usd: 40\n');
  writeFileSync(join(home, '.gitconfig'), '[user]\n\tname = Fixture\n\temail = fixture@example.invalid\n');

  const path = `${bin}:${process.env.PATH}`;
  const env = {
    HOME: home, XDG_DATA_HOME: xdg, CEL_REGISTRY: join(root, 'registry.yaml'), CEL_INBOX_DIR: inbox,
    CEL_CONFIG_FILE: join(cel, 'config.yaml'), CEL_REX_STATE: join(root, 'rex'), CEL_REVIEW_DIR: reviews,
    CEL_AFK_STATE: join(root, 'afk'), CEL_SAMPLES_FILE: join(root, 'state', 'samples.jsonl'),
    CEL_DASH_STATE_DIR: state, CEL_DASH_CEL: join(bin, 'cel'), CEL_REAL: join(repo, 'bin', 'cel'), FX: fx,
    CEL_ROOT: repo, PATH: path, CEL_NODE: process.execPath, CEL_STANDIN: STANDIN,
  };
  return { root, env, path, bin, counts, workspaces: WORKSPACES };
}

// The CLI: writes the box under <root> and prints its env and counts as JSON
if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  const root = process.argv[2];
  if (!root) { process.stderr.write('usage: dash-fixture-box.mjs <root>\n'); process.exit(2); }
  const box = buildBox(root);
  writeFileSync(join(root, 'env.json'), JSON.stringify(box, null, 1) + '\n');
  process.stdout.write(JSON.stringify(box.counts) + '\n');
}
