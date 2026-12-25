// The dashboard's fixture box: a scratch box the size of the owner's, written in the formats cel itself reads. The
// dashboard runs the real server and the real cel over it; only the verbs that would leave the box (gh, herdr, the
// gateway's accounts and quota, the forge's approvals, the fleet's live process table) answer from fixture files.
// Every name is invented (alpha, beta, widget, gadget and the like): public hygiene refuses real ones.
//
// THE SIZES are the owner's box's, as tests/lib/dash-box-size.json has them (written by tests/lib/dash-box-size.mjs from the
// live dashboard): every count there is built here, and a stat (median, largest, total) is shaped to the file's numbers.
// What cannot be built at the real count is listed in that file's `not_matched`, with the reason.
//
//   import { buildBox, SIZE } from './dash-fixture-box.mjs'
//   const box = buildBox('/tmp/scratch')   // -> { env, path, counts, workspaces }
//
// The generator is deterministic for a seed: the same file gives the same box, so a before and an after run measure the
// same data.
import { mkdirSync, writeFileSync, chmodSync, readFileSync, utimesSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = join(HERE, '..', '..');
// the stand-in for the four verbs the timed buttons send (see SCRIPT.cel)
const STANDIN = join(HERE, 'dash-speed-standin.mjs');
const DAY = 86400000;

// the owner's box in counts, from tests/lib/dash-box-size.json
export const SIZE = Object.freeze(JSON.parse(readFileSync(join(HERE, 'dash-box-size.json'), 'utf8')).counts);

// The workspaces, products and repos: names are invented. The products per workspace and the repos per product are the
// counts' shape (the file has the total of each, and the repos of each product, largest first).
const WORKSPACE_NAMES = ['alpha', 'beta', 'gamma', 'delta'];
const PRODUCTS_PER_WORKSPACE = [3, 3, 2, 2];
const PRODUCT_NAMES = ['widget', 'gadget', 'sprocket', 'lever', 'bracket', 'hinge', 'spring', 'cog', 'gear', 'pulley'];
const REPO_SUFFIX = ['', '-ui', '-api', '-docs'];
export function layoutOf(size = SIZE) {
  if (PRODUCTS_PER_WORKSPACE.reduce((a, b) => a + b, 0) !== size.products || size.repos_per_product.length !== size.products) {
    throw new Error('the counts file names a product count the fixture layout does not have');
  }
  let k = 0;
  return WORKSPACE_NAMES.map((name, w) => ({ name, products: Array.from({ length: PRODUCTS_PER_WORKSPACE[w] }, () => {
    const product = PRODUCT_NAMES[k];
    const repos = Array.from({ length: size.repos_per_product[k] }, (_, j) => `${product}${REPO_SUFFIX[j]}`);
    k++;
    return { name: product, repos };
  }) }));
}
export const WORKSPACES = layoutOf();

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

// n integers whose median is m (the middle one, or the two middle ones' mean), whose largest is M and whose sum is T: the
// shape of a stat the counts file names. The lower half stays under the median, the upper half between the median and M.
export function shapeStat(n, { median: m, max: M, total: T }, r) {
  if (n === 0) return [];
  if (n === 1) return [T];
  const lo = Math.floor((n - 1) / 2), hi = Math.floor(n / 2);
  const arr = new Array(n).fill(0);
  const mLo = Math.floor(m), mHi = Math.ceil(m);
  for (let i = 0; i <= lo; i++) arr[i] = mLo;
  for (let i = hi; i < n - 1; i++) arr[i] = mHi;
  arr[lo] = mLo; arr[hi] = mHi; arr[n - 1] = M;
  let diff = T - arr.reduce((a, b) => a + b, 0);
  // the upper half (below the largest) takes what the sum needs, weighted at random, never over M
  for (let pass = 0; diff > 0 && pass < 1000; pass++) {
    const caps = []; for (let i = hi + 1; i < n - 1; i++) caps.push([i, M - arr[i]]);
    const live = caps.filter(([, c]) => c > 0);
    if (!live.length) break;
    const W = live.reduce((a, [, c]) => a + r() * c, 0) || 1;
    let added = 0;
    for (const [i, c] of live) {
      const add = Math.min(c, Math.floor((diff * r() * c) / W));
      arr[i] += add; added += add;
    }
    if (!added) { const [i] = live[0]; arr[i] += 1; added = 1; }
    diff -= added;
  }
  // the lower half, then the upper half, give back what the sum does not need: never under 0 or under the median
  for (let pass = 0; diff < 0 && pass < 1000; pass++) {
    let took = 0;
    for (let i = n - 2; i > hi && diff < 0; i--) { if (arr[i] > mHi) { arr[i]--; diff++; took++; } }
    for (let i = 0; i < lo && diff < 0; i++) { if (arr[i] > 0) { arr[i]--; diff++; took++; } }
    if (!took) break;
  }
  if (arr.reduce((a, b) => a + b, 0) !== T) throw new Error(`shapeStat: a sum of ${T} is not reachable with median ${m} and largest ${M} over ${n}`);
  // in a random order, so no call or record is the largest by its place
  for (let i = n - 1; i > 0; i--) { const j = Math.floor(r() * (i + 1)); [arr[i], arr[j]] = [arr[j], arr[i]]; }
  return arr;
}

// integers split by weight: each part is the total's share, rounded so the parts sum to the total
const split = (total, ws) => {
  const W = ws.reduce((a, b) => a + b, 0);
  const raw = ws.map((w) => (total * w) / W);
  const out = raw.map(Math.floor);
  let left = total - out.reduce((a, b) => a + b, 0);
  const order = raw.map((x, i) => [x - Math.floor(x), i]).sort((a, b) => b[0] - a[0]);
  for (let k = 0; left > 0; k++, left--) out[order[k % order.length][1]]++;
  return out;
};

// text of exactly `len` characters: words of the fixture's own list (never the box's words)
const WORDS = ['the', 'a', 'page', 'check', 'owner', 'agent', 'lane', 'run', 'card', 'queue', 'reads', 'shows', 'waits', 'for',
  'when', 'after', 'each', 'change', 'lands', 'merge', 'safe', 'quiet', 'slow', 'clear', 'build', 'cache', 'guard', 'retry', 'limit',
  'layout', 'export', 'import', 'report', 'status', 'line', 'bulk', 'action', 'menu'];
const textOf = (r, len) => {
  let s = '';
  while (s.length < len) s += (s ? ' ' : '') + pick(r, WORDS);
  s = s.slice(0, len);
  return s.endsWith(' ') ? `${s.slice(0, -1)}x` : s;
};

const SUBJECTS = ['the layout', 'the sign-in page', 'the export', 'the settings form', 'the search box', 'the import step',
  'the report', 'the empty state', 'the retry path', 'the status line', 'the bulk action', 'the mobile menu'];
const VERBS = ['tighten', 'rework', 'split', 'fix', 'add', 'trim', 'document', 'cache', 'guard', 'speed up'];
const TOPICS = ['launch copy', 'colour for the banner', 'retry limit', 'pricing tier', 'data retention', 'the default region',
  'the onboarding order', 'the alert threshold', 'which map provider', 'the export format'];
const sentence = (r, n) => Array.from({ length: n }, () => pick(r, WORDS)).join(' ');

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
// fixture gh: \`gh pr list --repo <slug> --state <s> --limit <n> [--search <q>]\` answers from the repo's fixture file: the
// open, merged or closed rows, a dated query (merged:>=D or merged:A..B, closed:...) keeping only the rows of its dates
const { readFileSync, appendFileSync, existsSync } = require('node:fs');
const fx = process.env.FX;
const argv = process.argv.slice(2);
appendFileSync(fx + '/gh.log', argv.join(' ') + '\\n');
const day = (t) => (t || '').slice(0, 10);
// the date range of a search's token for one key ("merged" or "closed"), inclusive; any date when the query has none
const inRange = (d, q, key) => {
  const tok = (q || '').split(' ').find((t) => t.startsWith(key + ':'));
  if (!tok) return true;
  const v = tok.slice(key.length + 1);
  if (v.startsWith('>=')) return d >= v.slice(2);
  const [a, b] = v.split('..');
  return d >= a && d <= b;
};
if (argv[0] === 'pr' && argv[1] === 'list') {
  const arg = (name, dflt) => { const i = argv.indexOf(name); return i >= 0 ? argv[i + 1] : dflt; };
  const repo = arg('--repo', ''), state = arg('--state', 'open'), limit = Number(arg('--limit', '30')), q = arg('--search', '');
  const file = fx + '/gh/' + repo.replace('/', '__') + '.json';
  // one answer, written and left to flush: no process.exit (a large answer to a pipe would be cut short by it)
  if (!existsSync(file)) process.stdout.write('[]');
  else {
    const data = JSON.parse(readFileSync(file, 'utf8'));
    const rows = state === 'merged' ? data.merged.filter((p) => inRange(day(p.mergedAt), q, 'merged'))
      : state === 'closed' ? data.closed.filter((p) => inRange(day(p.closedAt), q, 'closed'))
      : state === 'all' ? [...data.open, ...data.merged, ...data.closed] : data.open;
    // newest first, as the forge answers: a window that runs past one page then reads the older pages after it
    rows.sort((a, b) => (b.mergedAt || b.closedAt || '').localeCompare(a.mergedAt || a.closedAt || ''));
    process.stdout.write(JSON.stringify(rows.slice(0, limit)));
  }
} else process.stdout.write('[]');
`,
  cel: `#!/usr/bin/env bash
# the fixture box's cel: the verbs that leave the box answer from fixtures/; every other verb is the real cel
case "$1 $2" in
  "gateway pools") cat "$FX/pools.json"; exit 0 ;;
  "pr approvals") cat "$FX/approvals.json"; exit 0 ;;
  "subagents list") cat "$FX/subagents.json"; exit 0 ;;
  "serve list") cat "$FX/serve.json"; exit 0 ;;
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

// The skill folders: a SKILL.md with a name and a description of the given length, in a folder of cel's own
const writeSkills = (dir, names, descriptions, r) => {
  names.forEach((name, i) => {
    const folder = join(dir, name);
    mkdirs(folder);
    const description = textOf(r, descriptions[i]);
    writeFileSync(join(folder, 'SKILL.md'), `---\nname: ${name}\ndescription: ${description}\n---\n\n# ${name}\n\n${sentence(r, 30)}\n`);
  });
};

// One PR's row, as the forge's list carries it (an open one here; a merged or closed one is changed by its caller)
const openRow = (r, n, repoSlug, now) => ({
  number: n, title: `${pick(r, VERBS)} ${pick(r, SUBJECTS)}`, url: `https://example.invalid/${repoSlug}/pull/${n}`,
  headRefName: `feature-${n}`, headRefOid: n.toString(16).padStart(40, '0'), baseRefName: 'main',
  createdAt: isoAgo(now, DAY * (1 + (n % 40))), updatedAt: isoAgo(now, 3600000 * (n % 30)), mergedAt: null, closedAt: null,
  mergeable: pick(r, ['MERGEABLE', 'MERGEABLE', 'CONFLICTING']), reviewDecision: pick(r, ['', '', 'APPROVED', 'CHANGES_REQUESTED', 'REVIEW_REQUIRED']),
  isDraft: r() < 0.1, author: { login: 'bot-account' }, labels: r() < 0.3 ? [{ name: 'ui' }] : [],
  additions: 10 + Math.floor(r() * 400), deletions: Math.floor(r() * 120), changedFiles: 1 + Math.floor(r() * 12),
  statusCheckRollup: [{ name: 'suite', status: 'COMPLETED', conclusion: pick(r, ['SUCCESS', 'SUCCESS', 'FAILURE']) }, { name: 'lint', status: 'COMPLETED', conclusion: 'SUCCESS' }],
});

// The box: every file cel and the dashboard read, under `root`
export function buildBox(root, { repo = REPO_ROOT, seed = 20251223, now = Date.now(), size = SIZE } = {}) {
  const r = rng(seed);
  const workspaces = layoutOf(size);
  const home = join(root, 'home'), xdg = join(home, '.local', 'share'), cel = join(xdg, 'cel');
  const fx = join(root, 'fixtures'), bin = join(root, 'bin'), inbox = join(root, 'inbox');
  const state = join(root, 'state'), reviews = join(root, 'reviews');
  mkdirs(home, cel, fx, join(fx, 'gh'), bin, inbox, state, reviews, join(root, 'wt'));
  writeFileSync(join(bin, 'herdr'), SCRIPT.herdr);
  writeFileSync(join(bin, 'gh'), SCRIPT.gh);
  writeFileSync(join(bin, 'cel'), SCRIPT.cel);
  for (const f of ['herdr', 'gh', 'cel']) chmodSync(join(bin, f), 0o755);

  // every repo, in order, with its product and workspace
  const repos = [];
  for (const w of workspaces) for (const p of w.products) for (const name of p.repos) repos.push({ ws: w.name, product: p.name, name, slug: `${w.name}/${name}` });
  if (repos.length !== size.repos) throw new Error(`the layout has ${repos.length} repos, the counts file ${size.repos}`);

  // PRS. Per repo: its open PRs (the file's count for the repo, largest first), then the merged and the closed PRs of each
  // window, split by the repo's weight (its open PRs plus one). A window's PRs end on days inside it, away from its edge.
  const weight = repos.map((_, i) => 1 + (size.open_prs.per_repo[i] ?? 0));
  const mergedIn = [split(size.merged_prs['30_days'], weight), split(size.merged_prs['90_days'] - size.merged_prs['30_days'], weight),
    split(size.merged_prs['365_days'] - size.merged_prs['90_days'], weight)];
  const closedIn = [split(size.closed_prs['30_days'], weight), split(size.closed_prs['90_days'] - size.closed_prs['30_days'], weight),
    split(size.closed_prs['365_days'] - size.closed_prs['90_days'], weight)];
  const WINDOW_DAYS = [[0, 28], [31, 88], [92, 358]];
  const spread = (lo, hi, i) => lo + (i % (hi - lo + 1));
  const endedAt = (k, i) => new Date(now - k * DAY - (5 + (i % 20)) * 3600000).toISOString();
  let next = 100;
  const byRepo = repos.map(() => ({ open: [], merged: [], closed: [] }));
  const merged30 = [];
  repos.forEach((rp, ri) => {
    const open = [];
    for (let k = 0; k < (size.open_prs.per_repo[ri] ?? 0); k++) open.push(openRow(r, next++, rp.slug, now));
    byRepo[ri].open = open;
    for (const [kind, counts] of [['merged', mergedIn], ['closed', closedIn]]) {
      const rows = [];
      counts.forEach((perWindow, wi) => {
        for (let j = 0; j < perWindow[ri]; j++) {
          const n = next++;
          const k = spread(WINDOW_DAYS[wi][0], WINDOW_DAYS[wi][1], j);
          const end = endedAt(k, j);
          const row = openRow(r, n, rp.slug, now);
          Object.assign(row, { state: kind === 'merged' ? 'MERGED' : 'CLOSED', isDraft: false, mergeable: 'UNKNOWN', reviewDecision: '',
            createdAt: new Date(new Date(end).getTime() - 2 * DAY).toISOString(), updatedAt: end,
            mergedAt: kind === 'merged' ? end : null, closedAt: end });
          rows.push(row);
          if (kind === 'merged' && wi === 0) merged30.push({ ws: rp.ws, product: rp.product, repo: rp.name, row, endAt: end });
        }
      });
      byRepo[ri][kind] = rows;
    }
  });
  // the first product's first PR that can land (not #100, which the pull request page opens; not a draft; no conflict) is
  // approved at its head with its checks green: the product page offers its Land button, and cel's approval answers it
  const firstRepo = byRepo[0].open;
  const ready = firstRepo.find((x) => x.number !== 100 && !x.isDraft && x.mergeable === 'MERGEABLE');
  if (ready) {
    ready.mergeable = 'MERGEABLE'; ready.reviewDecision = 'APPROVED'; ready.isDraft = false;
    ready.statusCheckRollup = [{ name: 'suite', status: 'COMPLETED', conclusion: 'SUCCESS' }, { name: 'lint', status: 'COMPLETED', conclusion: 'SUCCESS' }];
  }
  repos.forEach((rp, ri) => {
    const rows = byRepo[ri];
    writeJson(join(fx, 'gh', `${rp.ws}__${rp.name}.json`), { open: rows.open, merged: rows.merged, closed: rows.closed });
  });
  const openAll = repos.flatMap((rp, ri) => byRepo[ri].open.map((row) => ({ ...row, rp })));
  writeFileSync(join(root, 'registry.yaml'), 'workspaces:\n' + workspaces.map((w) => `  ${w.name}: {path: "${root}/${w.name}"}\n`).join(''));

  // the pictures of 92 merged PRs in the 30-day window (the counts file's), the first of them 24 (the most any PR shows), the
  // rest sharing what is left; the first 96 pictures are recordings (video), the rest screenshots. Each is a small file in
  // the PR's shots folder, dated just before the PR ended, as the dashboard reads them.
  const pics = merged30.filter((x) => x.row).slice(0, size.merged_prs_30_days_pictures.with_pictures);
  const picCounts = pics.map((_, i) => (i === 0 ? size.merged_prs_30_days_pictures.max_per_pr : 0));
  const rest = size.merged_prs_30_days_pictures.total - size.merged_prs_30_days_pictures.max_per_pr;
  const each = Math.floor(rest / Math.max(1, pics.length - 1));
  const leftover = rest - each * Math.max(0, pics.length - 1);
  pics.forEach((_, i) => { if (i > 0) picCounts[i] = each + (i <= leftover ? 1 : 0); });
  // one open PR shows pictures too (the counts file's: 24 of them, 22 screenshots and 2 recordings), the PR's second in its repo
  const openPic = openAll[1];
  const openShots = join(root, openPic.rp.ws, '.cel', 'solo', openPic.rp.product, `feature-${openPic.number}.shots`, openPic.rp.name);
  mkdirs(openShots);
  for (let j = 0; j < size.open_prs.pictures.total; j++) {
    const ext = j < size.open_prs.pictures.videos ? 'webm' : 'png';
    writeFileSync(join(openShots, `shot-${j}.${ext}`), 'x');
  }
  let videos = size.merged_prs_30_days_pictures.videos;
  pics.forEach((p, i) => {
    const shots = join(root, p.ws, '.cel', 'solo', p.product, `feature-${p.row.number}.shots`, p.repo);
    mkdirs(shots);
    for (let j = 0; j < picCounts[i]; j++) {
      const ext = videos > 0 ? 'webm' : 'png';
      if (videos > 0) videos--;
      const file = join(shots, `shot-${j}.${ext}`);
      writeFileSync(file, 'x');
      const at = new Date(p.endAt).getTime() / 1000 - 60;
      utimesSync(file, at, at);
    }
  });

  const counts = { workspaces: workspaces.length, products: 0, repos: repos.length, agents: 0, open_prs: openAll.length,
    merged_prs: merged30.length, risk_calls: 0, runs: 0, backlog_items: 0, decision_cards: 0, skills: 0, talks: 0 };
  const ids = { next: 1 };
  const agents = [];
  const pools = [];
  const quota = { subscriptions: [] };

  // workspace folders: the workspace file (its repos, and its products with their repos), and each product's folder
  for (const w of workspaces) {
    const wsDir = join(root, w.name);
    mkdirs(wsDir, join(wsDir, '.cel', 'checkpoint'));
    writeFileSync(join(wsDir, 'workspace.local.yaml'), 'me: owner\n');
    writeFileSync(join(wsDir, 'workspace.yaml'), `name: ${w.name}\nrepos:\n${repos.filter((x) => x.ws === w.name)
      .map((x) => `  - {name: ${x.name}, url: "git@github.com:${x.slug}.git"}`).join('\n')}\nproducts:\n${w.products
      .map((p) => `  - {name: ${p.name}, mode: solo, repos: [${p.repos.join(', ')}]}`).join('\n')}\n`);
    for (const p of w.products) {
      counts.products++;
      const pdir = join(wsDir, '.cel', 'products', p.name);
      mkdirs(pdir, join(pdir, 'lead', 'talks'), join(pdir, 'orchestrator'), join(wsDir, '.cel', 'runs', p.name), join(wsDir, '.cel', 'pipelines'), join(wsDir, '.cel', 'solo', p.name, 'lane-ui'));
    }
  }

  // PRODUCTS: their backlog, runs, talks, risk calls, and their orchestrators, lanes and quota subscriptions
  const productList = workspaces.flatMap((w) => w.products.map((p) => ({ ws: w.name, ...p, wsDir: join(root, w.name) })));
  const backlogTotal = size.backlog.items;
  const backlogPer = split(backlogTotal, productList.map(() => 1));
  const statusList = [];
  for (const [s, n] of Object.entries(size.backlog.by_status)) for (let k = 0; k < n; k++) statusList.push(s);
  for (let i = statusList.length - 1; i > 0; i--) { const j = Math.floor(r() * (i + 1)); [statusList[i], statusList[j]] = [statusList[j], statusList[i]]; }
  const titleLens = shapeStat(backlogTotal, size.backlog.title_chars, r);
  const whyLens = shapeStat(backlogTotal, size.backlog.why_chars, r);
  const critCounts = shapeStat(backlogTotal, size.backlog.criteria_per_item, r);
  const critLens = shapeStat(critCounts.reduce((a, b) => a + b, 0), size.backlog.criterion_chars, r);
  let itemAt = 0, critAt = 0;
  const talkCounts = size.talks.per_product;
  const runsLeft = size.runs.total;
  // the risk calls: per product, the file's counts largest first, each call on one of the product's PRs (its open ones first)
  const riskTotal = size.risk_calls.total;
  const floorsN = shapeStat(riskTotal, size.risk_calls.floors_per_call, r);
  const reasonsN = shapeStat(riskTotal, size.risk_calls.reasons_per_call, r);
  const pointsN = shapeStat(riskTotal, size.risk_calls.points_per_call, r);
  const processN = shapeStat(riskTotal, size.risk_calls.process_per_call, r);
  const bytesN = shapeStat(riskTotal, size.risk_calls.evidence_bytes_per_call, r).sort((a, b) => a - b);
  // the largest row is its evidence and the row's own fields: the file's largest row is a little more than its largest evidence
  bytesN[riskTotal - 1] += 60;
  // the calls ordered by how much evidence they hold, so the largest evidence goes with the most entries
  const weigh = (i) => floorsN[i] + reasonsN[i] + pointsN[i] + processN[i];
  const callOrder = Array.from({ length: riskTotal }, (_, i) => i).sort((a, b) => weigh(a) - weigh(b));
  // the verdict of each call (land, ask, block), its evidence's band and its label: the file's counts of each, shuffled
  const shuffled = (pairs) => { const xs = []; for (const [v, n] of pairs) for (let k = 0; k < n; k++) xs.push(v); for (let i = xs.length - 1; i > 0; i--) { const j = Math.floor(r() * (i + 1)); [xs[i], xs[j]] = [xs[j], xs[i]]; } return xs; };
  const callList = shuffled(Object.entries(size.risk_calls.by_call));
  const bandList = shuffled(Object.entries(size.risk_calls.by_band));
  const labelList = shuffled(Object.entries(size.risk_calls.labels));
  let callAt = 0;
  const callIdsOf = {};
  const calls = [];
  for (let k = 0; k < productList.length; k++) {
    const p = productList[k];
    const want = size.risk_calls.per_product[k] ?? 0;
    const pdir = join(p.wsDir, '.cel', 'products', p.name);
    // the product's PRs to call: its repos' open PRs, then their merged and closed PRs, taken round robin across the repos
    const repoIdx = repos.map((x, i) => [x, i]).filter(([x]) => x.ws === p.ws && x.product === p.name).map(([, i]) => i);
    const lists = repoIdx.map((i) => [...byRepo[i].open, ...byRepo[i].merged, ...byRepo[i].closed].map((row) => ({ row, repo: repos[i] })));
    const cands = [];
    for (let j = 0; lists.some((l) => j < l.length); j++) for (const l of lists) if (j < l.length) cands.push(l[j]);
    for (let j = 0; j < want; j++) {
      const { row, repo: rp } = cands[j % Math.max(1, cands.length)] ?? {};
      if (!row) break;
      const at = isoAgo(now, Math.floor(((j + 1) / (want + 1)) * 85 * DAY));
      const idx = callOrder[callAt];
      const band = bandList[callAt];
      const callKind = callList[callAt];
      const head = row.headRefOid;
      const callId = `${rp.slug}#${row.number}@${head}:${callAt}`;
      const nf = floorsN[idx], nr = reasonsN[idx], np = pointsN[idx], nq = processN[idx];
      const ev = {
        band, floors: Array.from({ length: nf }, (_, q) => ({ case: `case-${q}`, group: 'fixture', title: textOf(r, 24), tier: 'ask', floor: 'ask', decide_first: false,
          evidence: [{ file: 'fixture/file.txt', what: textOf(r, 30) }] })),
        points: Array.from({ length: np }, (_, q) => ({ signal: `signal-${q}`, points: 1, detail: textOf(r, 70) })),
        process: Array.from({ length: nq }, (_, q) => ({ signal: `process-${q}`, detail: textOf(r, 50) })),
        reasons: Array.from({ length: nr }, () => textOf(r, 60)),
        t0: { mode: 'fixture', cases: [] }, gates: { checks: 'ok', approval: 'none', qa: 'none', recording: 'none' },
        signals: { files: 2, changed_lines: 40, code_files: 1, ui_files: 0, t2_cases: [], case_evidence: {} }, overlay: false,
      };
      const base = Buffer.byteLength(JSON.stringify(ev), 'utf8');
      const pad = bytesN[callAt] - base - 10;
      if (pad > 0) ev.gates.note = textOf(r, pad);
      const rec = { kind: 'call', id: callId, repo: rp.name, pr: row.number, head, at, rules: 'r6', call: callKind, branch: `feature-${row.number}-${head}`,
        score: Math.floor(r() * 100), decided: nf ? 'floor' : 'score', floors: ev.floors, points: ev.points, process: ev.process, reasons: ev.reasons,
        t0: ev.t0, gates: ev.gates, signals: ev.signals, overlay: false, band, made: { via: 'fixture', by: 'fixture', role: 'checkpoint', mode: 'record', author: 'fixture', base: 'main' },
        mode: 'record' };
      (callIdsOf[p.name] ??= []).push(callId);
      calls.push({ wsDir: p.wsDir, product: p.name, rec });
      // the owner's answer agrees with the call; an outcome that does not agree waits for his answer
      const label = labelList[callAt];
      if (label === 'counted') calls.push({ wsDir: p.wsDir, product: p.name, rec: { kind: 'label', id: callId, at, label: callKind, by: 'owner', via: 'dashboard', source: 'owner' } });
      if (label === 'outcome_misses') calls.push({ wsDir: p.wsDir, product: p.name, rec: { kind: 'label', id: callId, at, label: callKind === 'land' ? 'ask' : 'land', by: null, via: 'outcome', source: 'outcome' } });
      callAt++;
      counts.risk_calls++;
    }
  }
  if (callAt !== riskTotal) throw new Error(`the risk calls built (${callAt}) are not the file's total (${riskTotal})`);

  // the checkpoint records, per product (every product file, even one with no calls: its product is listed either way)
  for (const p of productList) {
    const mine = calls.filter((c) => c.product === p.name && c.wsDir === p.wsDir).map((c) => c.rec);
    if (p.name === productList[0].name) {
      // the replays, on the first product's calls: each remakes the calls of its list, under the rules that made them
      const ids = callIdsOf[p.name] ?? [];
      const lengths = size.replays.calls_per_replay;
      const replays = lengths.map((len, k) => ({ kind: 'replay', id: `replay:r6@${isoAgo(now, (k + 1) * 3600000)}`, at: isoAgo(now, (k + 1) * 3600000), rules: 'r6',
        from: ['r5'], replayed: len, changed: 0, matches: 0, cautious: 0, unsafe: [], new_unsafe: [], unreplayable: [], reset: false,
        result: 'carry over', calls: Array.from({ length: len }, (_, q) => ({ id: ids[q % Math.max(1, ids.length)], repo: '', pr: 0, at: '', rules: 'r6',
          was: 'ask', now: 'ask', score: 0, label: 'ask', result: 'match', new: false })) }));
      writeLines(join(p.wsDir, '.cel', 'checkpoint', `${p.name}.jsonl`), [...mine, ...replays]);
    } else writeLines(join(p.wsDir, '.cel', 'checkpoint', `${p.name}.jsonl`), mine);
  }

  // decisions: the inbox's cards. 24 risk cards (asked by the checkpoint, each on an open PR), the rest decisions; 29 with options.
  const inboxRows = Object.fromEntries(WORKSPACE_NAMES.map((w) => [w, []]));
  const riskCards = size.decision_cards.risk;
  const cardTotal = size.decision_cards.total;
  const openRefs = openAll.slice(0, riskCards);
  for (let k = 0; k < cardTotal; k++) {
    const risk = k < riskCards;
    const target = risk ? openRefs[k] : null;
    const prod = risk ? target.rp : productList[k % productList.length];
    const wsName = prod.ws;
    // BigInt: past 2^53 a number rounds, and every card had one id, so answering one answered them all
    const id = String(1765100000000000001n + BigInt(k));
    const ref = risk ? `${target.rp.name}#${target.number}` : `${prod.name}#${100 + k}`;
    const row = { id, ts: isoAgo(now, 3600000 * (k + 1)), kind: 'decision', to: 'owner', asker: risk ? 'checkpoint' : `${prod.name}-orch`,
      title: risk ? `Risk check: ${ref}` : `Pick ${pick(r, TOPICS)} for ${prod.name}`, context: sentence(r, 26), happened: sentence(r, 12),
      choice: `${pick(r, TOPICS)}?`, if_ignored: sentence(r, 8), prs: [{ ref }], options: [] };
    if (risk) { row.group_key = `checkpoint-labels:${prod.name}`; row.options = [{ label: 'Land', tradeoff: 'ship it' }, { label: 'Block', tradeoff: 'hold it' }]; }
    else if (k < size.decision_cards.with_options) {
      row.options = [{ label: 'Keep it', tradeoff: 'quick', effect: sentence(r, 6) }, { label: 'Change it', tradeoff: 'slower', effect: sentence(r, 6) }];
      if (k % 2 === 0) row.recommended = 2;
      // the Inbox lists what is urgent first: the timed press of a choice starts on a card that has one
      if (k === riskCards) row.urgent = true;
    }
    inboxRows[wsName].push(row);
  }
  for (const w of WORKSPACE_NAMES) writeLines(join(inbox, `${w}.jsonl`), inboxRows[w]);
  counts.decision_cards = cardTotal;

  // THE PRODUCT FILES: backlog, runs, talks, the product's skills folder and its orchestrator, lane and subscription
  for (let k = 0; k < productList.length; k++) {
    const p = productList[k];
    const pdir = join(p.wsDir, '.cel', 'products', p.name);
    const n = backlogPer[k];
    const items = [];
    for (let q = 0; q < n; q++, itemAt++) {
      const status = statusList[itemAt];
      const id = `b${ids.next++}`;
      const crit = Array.from({ length: critCounts[itemAt] }, (__, c) => ({ id: `a${c + 1}`, text: textOf(r, critLens[critAt++]) }));
      const open = ['proposed', 'ready', 'building', 'built'].includes(status);
      const prs = [openAll[(itemAt * 3) % openAll.length]].filter(Boolean).map((x) => ({ repo: x.rp.name, number: x.number, url: x.url }));
      items.push({ id, rank: open ? q + 1 : null, title: textOf(r, titleLens[itemAt]), status, rev: open ? 1 : 2, why: textOf(r, whyLens[itemAt]),
        acceptance: crit, prs: status === 'built' || status === 'accepted' ? prs : [], created_at: isoAgo(now, DAY * (3 + q)),
        updated_at: isoAgo(now, 3600000 * (1 + q)) });
    }
    const working = items.filter((it) => ['proposed', 'ready', 'building', 'built'].includes(it.status));
    const finished = items.filter((it) => !working.includes(it));
    writeJson(join(pdir, 'backlog.yaml'), { product: p.name, next: ids.next, items: [...working, ...finished.slice(0, 8)] });
    writeJson(join(pdir, 'backlog.archive.yaml'), { product: p.name, next: ids.next, items: finished.slice(8).map((it) => ({ ...it, archived: true })) });
    counts.backlog_items += items.length;

    // the product's runs: the documented example pipeline, named for the product (the file has the runs' total)
    const pipelineDoc = readFileSync(join(repo, 'docs', 'pipelines.md'), 'utf8');
    const yamlBlock = pipelineDoc.split('\n').reduce((acc, line) => {
      if (acc.done) return acc;
      if (!acc.on && line === '```yaml') return { ...acc, on: true };
      if (acc.on && line === '```') return { ...acc, done: true };
      return acc.on ? { ...acc, lines: [...acc.lines, line.replace(/^pipeline: celestial$/, `pipeline: ${p.name}`)] } : acc;
    }, { on: false, done: false, lines: [] }).lines.join('\n');
    writeFileSync(join(p.wsDir, '.cel', 'pipelines', `${p.name}.yaml`), yamlBlock + '\n');
    if (k === 0) {
      for (let q = 0; q < runsLeft; q++) {
        const runId = `26121${q}-09000${q}-a${q}b${q}`;
        const rdir = join(p.wsDir, '.cel', 'runs', p.name, runId);
        mkdirs(rdir);
        const pipelineJson = JSON.parse(execFileSync('yq', ['-c', '.', join(p.wsDir, '.cel', 'pipelines', `${p.name}.yaml`)], { encoding: 'utf8' }));
        const created = JSON.stringify({ seq: 1, at: isoAgo(now, 3600000 * (q + 2)), by: 'owner', event: 'run_created',
          pipeline: pipelineJson, start: 'owner', input: { request: 'a fixture ask' } });
        writeFileSync(join(rdir, 'events.jsonl'), created + '\n');
        counts.runs++;
      }
    }

    // talks: the owner's talk sessions, one record each in the dashboard's state folder (the feed shows five a product at most)
    for (let q = 0; q < (talkCounts[k] ?? 0); q++) {
      const id = (0x10000000 + counts.talks * 97 + k).toString(16).slice(-8);
      mkdirs(join(state, 'talk', 'sessions'));
      writeJson(join(state, 'talk', 'sessions', `${id}.json`), { id, ws: p.ws, product: p.name, who: 'owner', seat: 'lead', provider: 'fixture',
        at: isoAgo(now, DAY * (2 + q)), expires: isoAgo(now, -DAY), state: 'ended', lines: [], drafts: [], news: [], title: `Talk ${q + 1}` });
      counts.talks++;
    }

    // the product's orchestrator, its lane and its quota subscription (the roster's agents, one per product)
    agents.push({ name: `${p.name}-orch`, agent: 'omp', agent_status: pick(r, ['working', 'idle']), cwd: join(pdir, 'orchestrator'), pane_id: `w1:${agents.length + 1}` });
    if (k < 4) agents.push({ name: `${p.name}-ui`, agent: 'claude', agent_status: 'working', cwd: join(p.wsDir, '.cel', 'solo', p.name, 'lane-ui'), pane_id: `w1:${agents.length + 1}` });
    quota.subscriptions.push({ provider: 'claude', label: `${p.name}@example.invalid`, windows: [{ name: '5h', scope: null, used_pct: 20 + (k * 7) % 60, resets_at: isoAgo(now, -3600000 * 3) }] });
  }
  // the roster: the agents the file names, the orchestrators and lanes above, then core and the leads
  const extra = size.agents - agents.length;
  for (let k = 0; k < extra; k++) {
    const kind = k === 0 ? 'core' : 'lead';
    const pn = productList[k % productList.length];
    // the pages place core and a lead by the role cel's roster gives them, in the lead's own product folder
    const cwd = kind === 'core' ? join(root, 'core') : join(root, pn.ws, '.cel', 'products', pn.name, 'lead');
    mkdirs(cwd);
    agents.push({ name: kind === 'core' ? 'core' : `${pn.name}-lead-${k}`,
      agent: 'pi', agent_status: pick(r, ['idle', 'working']), cwd, pane_id: `w2:${k + 1}`, role: kind, workspace: kind === 'core' ? root : pn.wsDir });
  }
  writeJson(join(fx, 'agents.json'), { result: { agents: agents.slice(0, size.agents), workspaces: [], panes: [] } });
  counts.agents = Math.min(agents.length, size.agents);

  // the risk calls' records were written above per product; the skills: the box's folder holds the learned ones and one
  // workspace folder the rest (the counts file's kinds: learned in the box folder, the others elsewhere)
  const learned = size.skills.learned, others = size.skills.total - size.skills.learned;
  const descLens = shapeStat(size.skills.total, size.skills.description_chars, r);
  const names = (n, tag) => Array.from({ length: n }, (_, i) => `${pick(r, ['deploy', 'review', 'draft', 'trace', 'audit', 'sketch', 'budget', 'merge', 'report', 'probe', 'index', 'migrate', 'render', 'verify', 'sweep', 'route', 'cache', 'bundle'])}-${tag}-${String(i).padStart(4, '0')}`);
  writeSkills(join(home, '.omp', 'agent', 'managed-skills'), names(learned, 'box'), descLens.slice(0, learned), r);
  writeSkills(join(root, workspaces[0].name, 'skills'), names(others, 'ws'), descLens.slice(learned), r);
  counts.skills = size.skills.total;

  // the shared agents the documented pipeline names (docs/shared-agents.md), so that the pipeline checks as valid
  mkdirs(join(cel, 'shared'));
  writeFileSync(join(cel, 'shared', 'agents.yaml'), 'version: 1\nagents:\n  - {name: reviewer, kind: reviewer, about: "Reviews a PR at its head.", concurrency: 1}\n'
    + '  - {name: qa, kind: qa, focus: browser, about: "Uses the change in a browser."}\n');
  // settings: the box config cel's settings screen reads
  writeFileSync(join(cel, 'config.yaml'), 'box:\n  min_available_mb: 4000\nsandbox:\n  monthly_ceiling_usd: 40\n');
  writeFileSync(join(home, '.gitconfig'), '[user]\n\tname = Fixture\n\temail = fixture@example.invalid\n');

  // accounts and quota: the gateway's two pools and six accounts (one disabled), and the subscriptions' windows
  const accounts = Array.from({ length: size.accounts.total }, (_, k) => ({ id: `acct-${k}`, label: `account ${k}`, disabled: k === 4,
    provider: 'claude', org: 'fixture', email: `account${k}@example.invalid`, plan: { name: 'fixture' }, usable: k !== 4, sign_in: {} }));
  const perPool = Math.ceil(size.accounts.total / size.accounts.pools);
  const poolNames = Array.from({ length: size.accounts.pools }, (_, k) => `pool-${k + 1}`);
  pools.push(...poolNames.map((name, k) => ({ name, accounts: accounts.slice(k * perPool, (k + 1) * perPool).map((a) => a.id) })));
  writeJson(join(fx, 'pools.json'), { set: true, ok: true, applied: true, accounts,
    workspaces: workspaces.map((w, k) => ({ name: w.name, pool: poolNames[k % poolNames.length] })),
    pools, faults: [], warnings: [] });
  quota.pools_applied = true;
  quota.pools = pools.map((pl, k) => ({ name: pl.name, default: k === 0, overflow: null, total: pl.accounts.length, usable: k === 1 ? 2 : pl.accounts.length,
    state: 'free', full: false, resets_at: null, tightest: null, cooling: [], cooling_unknown: [],
    unusable: k === 1 ? [{ account: pl.accounts[1], why: 'disabled' }] : [], out: [],
    accounts: pl.accounts.map((id) => ({ id, usable: id !== 'acct-4', disabled: id === 'acct-4', cooling: false, cooling_until: null, spent: [], tightest: null })) }));
  writeJson(join(fx, 'quota.json'), quota);
  writeJson(join(fx, 'fleet.json'), { workspaces: workspaces.map((w) => ({ name: w.name,
    units: w.products.map((p) => ({ name: p.name, mode: 'solo', repos: p.repos, solo_worktrees: 2 })),
    orchestrators: w.products.map((p) => ({ name: `${p.name}-orch`, ws: w.name, product: p.name, model: 'gw/claude-opus', since: Math.floor(now / 1000) - 7200, unread: 1 })) })),
    box: { total_mb: 8192, used_pct: 40, agents_rss_mb: 1024 } });
  writeJson(join(fx, 'approvals.json'), openAll.map((x) => ({ ref: `${x.rp.name}#${x.number}`, state: x.reviewDecision === 'APPROVED' ? 'approved' : 'pending', head: x.headRefOid })));
  // cel's own answers to `cel subagents list --json` (lib/subagents.sh _sub_list): the task classes, the box's default models,
  // and each workspace's pool and models; and to `cel serve list --json` (lib/serve.sh serve_list_json): one ledgered server
  const subDefault = { scout: 'claude-haiku-5-5', routine: 'claude-sonnet-5-5', plan: 'claude-sonnet-5-5', review: 'claude-opus-5-5', quick: 'claude-haiku-5-5', vision: 'claude-sonnet-5-5' };
  const subClasses = [['scout', 'Scouting and search', 'Searching and reading code', 'smol'], ['routine', 'Routine tasks', 'Routine edits and everyday subagent work', 'task'],
    ['plan', 'Planning', 'Planning a change before it is made', 'plan'], ['review', 'Review or second opinion', 'A second opinion on work', 'advisor'],
    ['quick', 'Tiny jobs', 'Commit messages and other tiny jobs', 'tiny'], ['vision', 'Vision', 'Reading screenshots and images', 'vision']]
    .map(([id, label, help, omp_role]) => ({ id, label, help, omp_role }));
  writeJson(join(fx, 'subagents.json'), { classes: subClasses, default: subDefault,
    workspaces: workspaces.map((w) => ({ name: w.name, pool: poolNames[0], pool_set: poolNames[0], models: subDefault, overrides: {} })) });
  const first = workspaces[0].products[0];
  writeJson(join(fx, 'serve.json'), [{ name: `${first.name}-demo`, unit: `cel-serve-${first.name}-demo`, owner: `${first.name}-orch`, workspace: workspaces[0].name,
    worktree: join(root, workspaces[0].name, first.name), command: 'python3 -m http.server 4100', port: 4100, started_at: Math.floor(now / 1000) - 600,
    ttl_seconds: 28800, permanent: false, last_request_at: Math.floor(now / 1000) - 60, memory_mb: 48, age_seconds: 600, managed: true }]);

  const path = `${bin}:${process.env.PATH}`;
  const env = {
    HOME: home, XDG_DATA_HOME: xdg, CEL_REGISTRY: join(root, 'registry.yaml'), CEL_INBOX_DIR: inbox,
    CEL_CONFIG_FILE: join(cel, 'config.yaml'), CEL_REX_STATE: join(root, 'rex'), CEL_REVIEW_DIR: reviews,
    CEL_AFK_STATE: join(root, 'afk'), CEL_SAMPLES_FILE: join(root, 'state', 'samples.jsonl'),
    CEL_DASH_STATE_DIR: state, CEL_DASH_CEL: join(bin, 'cel'), CEL_REAL: join(repo, 'bin', 'cel'), FX: fx,
    CEL_ROOT: repo, PATH: path, CEL_NODE: process.execPath, CEL_STANDIN: STANDIN,
  };
  return { root, env, path, bin, counts, workspaces };
}

// The CLI: writes the box under <root> and prints its env and counts as JSON
if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  const root = process.argv[2];
  if (!root) { process.stderr.write('usage: dash-fixture-box.mjs <root>\n'); process.exit(2); }
  const box = buildBox(root);
  writeFileSync(join(root, 'env.json'), JSON.stringify(box, null, 1) + '\n');
  process.stdout.write(JSON.stringify(box.counts) + '\n');
}
