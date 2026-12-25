// The owner's box in numbers: how many of each thing the dashboard draws, and how heavy each one is. The fixture box
// (tests/lib/dash-fixture-box.mjs) is built to these sizes, and tests/dash-speed.test.sh holds it to them.
//
//   node tests/lib/dash-box-size.mjs --from <dashboard url> [--out FILE]
//
// Reads the dashboard's GET feeds only (never a POST, never a file of the box), and writes tests/lib/dash-box-size.json
// unless --out names another file. Only numbers, the fixed key names below, and the date it was taken reach the file:
// every text a feed carries is counted or measured and then dropped, so no name, title, path or address can get in.
import { writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
export const DEFAULT_OUT = join(HERE, 'dash-box-size.json');
// the windows the pages ask for: merged and closed PRs (pulls: days 30 is its default, 90 and 365 are the others)
export const PULL_DAYS = [30, 90, 365];
// the backlog's statuses (lib/backlog.sh BACKLOG_STATUSES): every item is counted under one of them
export const STATUSES = ['proposed', 'ready', 'building', 'built', 'accepted', 'rejected', 'landed', 'dropped'];
// the news feed keeps this many lines (tools/dash/v2.mjs NEWS_KEEP): at this count the page shows a cap, not the box
export const NEWS_KEEP = 200;

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// One feed, read by GET until it is whole: its loading list and its unavailable list are both empty. A part still read, or
// one the dashboard failed to read once (a slow call under load, say), is read again; one still failing after a minute is an
// error, and nothing is counted from a partial answer. The error names the feed's path, which carries no box text.
export async function feed(base, path) {
  let why = '';
  for (let i = 0; i < 120; i++) {
    const r = await fetch(`${base}/api/v2/${path}`);
    if (!r.ok) throw new Error(`${path}: HTTP ${r.status}`);
    const j = await r.json();
    const unavailable = Array.isArray(j.unavailable) ? j.unavailable.length : 0;
    const loading = Array.isArray(j.loading) ? j.loading.length : 0;
    if (!unavailable && !loading) return j;
    why = unavailable ? `${unavailable} part(s) unavailable` : `${loading} part(s) still loading`;
    await sleep(500);
  }
  throw new Error(`${path}: ${why}`);
}

const median = (xs) => {
  if (!xs.length) return 0;
  const s = xs.slice().sort((a, b) => a - b);
  const m = s.length >> 1;
  return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2;
};
// median, largest and total of a list of numbers
const stat = (xs) => ({ median: median(xs), max: xs.length ? Math.max(...xs) : 0, total: xs.reduce((a, b) => a + b, 0) });
const bytes = (v) => Buffer.byteLength(JSON.stringify(v), 'utf8');
const desc = (xs) => xs.slice().sort((a, b) => b - a);
const countBy = (xs, key) => xs.reduce((m, x) => { const k = key(x); m[k] = (m[k] ?? 0) + 1; return m; }, {});
const picturesOf = (prs) => {
  const visuals = prs.flatMap((p) => (Array.isArray(p.visuals) ? p.visuals : []));
  const per = prs.map((p) => (Array.isArray(p.visuals) ? p.visuals.length : 0));
  return {
    with_pictures: per.filter((n) => n > 0).length, total: visuals.length,
    median_per_pr: median(per), max_per_pr: per.length ? Math.max(...per) : 0,
    images: visuals.filter((v) => v.kind === 'image').length, videos: visuals.filter((v) => v.kind === 'video').length,
    bytes: stat(visuals.map((v) => (typeof v.size === 'number' ? v.size : 0))),
  };
};

// The numbers of one box, from its dashboard. Every value is a number, a list of numbers, or a fixed-key object of them.
export async function measure(base, now = new Date()) {
  const home = await feed(base, 'home?ws=all');
  const workspaces = home.workspaces;
  // every repo of every product, by workspace and repo name: a repo with no open PR is still a repo
  const repoSlugs = home.products.flatMap((p) => (p.repos ?? []).map((r) => `${p.ws}/${r}`));

  const open = await feed(base, 'pulls?ws=all&state=open');
  const openCounts = countBy(open.prs, (p) => `${p.ws}/${p.repo}`);
  const merged = {}; const closed = {}; let merged30 = [];
  for (const days of PULL_DAYS) {
    const m = await feed(base, `pulls?ws=all&state=merged&days=${days}`);
    if (days === 30) merged30 = m.prs;
    merged[`${days}_days`] = m.prs.length;
    closed[`${days}_days`] = (await feed(base, `pulls?ws=all&state=closed&days=${days}`)).prs.length;
  }

  // the backlog as the page reads it (b275): the first answer's open items, then the finished and archived parts; each item
  // is then read whole, for its why and criteria, which no row holds
  const firstAnswer = await feed(base, 'backlog?ws=all');
  const finished = await feed(base, 'backlog/list?ws=all&part=done');
  const archived = await feed(base, 'backlog/list?ws=all&part=archived');
  const items = [];
  for (const row of [...firstAnswer.items, ...finished.items, ...archived.items]) {
    const whole = await feed(base, `backlog/item?ws=${row.ws}&product=${row.product}&id=${row.id}`);
    items.push({ ...whole.item, ...(row.archived ? { archived: true } : {}) });
  }
  const decisions = await feed(base, 'decisions?ws=all');
  const cards = decisions.items;
  const runs = await feed(base, 'runs?ws=all');
  const skills = await feed(base, 'skills');
  const accounts = await feed(base, 'accounts');
  const shared = await feed(base, 'shared');
  const news = await feed(base, 'news');
  const talk = await feed(base, 'talk');

  // the Risk page's first answer (GET /api/v2/checkpoint?ws=...) has every product's counts and one product's newest rows. The
  // weight of a call is that of the whole one, its evidence with it, which the page asks for a call at a time: so is it here.
  const riskRows = []; const products = []; const replays = []; let older = 0; let all = 0;
  const labels = { none: 0, outcome_misses: 0, counted: 0 };
  for (const ws of workspaces) {
    const part = (name, q) => feed(base, `checkpoint/${name}?${new URLSearchParams({ ws, ...q })}`);
    for (const p of (await feed(base, `checkpoint?ws=${encodeURIComponent(ws)}`)).products) {
      if (p.unavailable) continue;
      const product = `${p.ws}/${p.product}`; const n = p.counts.all;
      products.push({ all: n, older: p.older_calls });
      older += p.older_calls; all += n;
      labels.none += p.no_label; labels.outcome_misses += p.outcome_misses; labels.counted += p.labelled;
      if (p.log.replays) replays.push(...(await part('record', { product })).record.replays.map((r) => r.replayed));
      const ids = n ? (await part('calls', { product, n })).calls.map((c) => c.id) : [];
      if (ids.length !== n) throw new Error(`checkpoint/calls: ${ids.length} rows of a product that counts ${n}`);
      for (let k = 0; k < n; k += 8) riskRows.push(...(await Promise.all(ids.slice(k, k + 8).map((id) => part('call', { product, id })))).map((c) => c.call));
    }
  }
  const perProductTotal = products.map((p) => p.all + p.older);
  const kinds = (of) => Object.fromEntries(['land', 'ask', 'block'].map((k) => [k, riskRows.filter((r) => of(r) === k).length]));
  const evidence = riskRows.map((r) => bytes(r.evidence ?? {}));
  const rowBytes = riskRows.map((r) => bytes(r));
  const listLen = (x) => (Array.isArray(x) ? x.length : 0);
  const cardIds = new Set(cards.map((d) => d.id));

  const titles = items.map((i) => String(i.title ?? '').length);
  const whys = items.map((i) => String(i.why ?? '').length);
  const criteria = items.map((i) => (Array.isArray(i.acceptance) ? i.acceptance : []));
  const criterionChars = criteria.flat().map((c) => String(c.text ?? '').length);

  const descriptions = skills.skills.map((s) => String(s.description ?? '').length);
  const talks = talk.products.map((p) => listLen(p.talks));

  return {
    workspaces: workspaces.length,
    products: home.products.length,
    repos: repoSlugs.length,
    repos_per_product: desc(home.products.map((p) => listLen(p.repos))),
    agents: home.agents.length,
    open_prs: { total: open.prs.length, per_repo: desc(repoSlugs.map((s) => openCounts[s] ?? 0)), pictures: picturesOf(open.prs) },
    merged_prs: merged,
    merged_prs_30_days_pictures: picturesOf(merged30),
    closed_prs: closed,
    decision_cards: { total: cards.length, distinct_ids: cardIds.size,
      by_kind: { decision: cards.filter((d) => d.kind === 'decision').length, other: cards.filter((d) => d.kind !== 'decision').length },
      risk: cards.filter((d) => d.asker === 'checkpoint' && typeof d.group_key === 'string' && d.group_key.startsWith('checkpoint-labels:')).length,
      with_options: cards.filter((d) => listLen(d.options) > 0).length },
    risk_calls: { total: all + older, in_window: all, older,
      per_product: desc(perProductTotal), older_per_product: desc(products.map((p) => p.older)),
      by_call: kinds((r) => r.call), by_band: kinds((r) => r.evidence?.band), labels,
      floors_per_call: stat(riskRows.map((r) => listLen(r.floors))),
      reasons_per_call: stat(riskRows.map((r) => listLen(r.evidence?.reasons))),
      points_per_call: stat(riskRows.map((r) => listLen(r.evidence?.points))),
      process_per_call: stat(riskRows.map((r) => listLen(r.evidence?.process))),
      evidence_bytes_per_call: stat(evidence), row_bytes_per_call: stat(rowBytes), row_bytes_total: rowBytes.reduce((a, b) => a + b, 0) },
    replays: { total: replays.length, calls_per_replay: desc(replays) },
    runs: { total: runs.runs.length, steps_per_run: runs.runs.map((r) => listLen(r.steps)) },
    backlog: { items: items.length, by_status: Object.fromEntries(STATUSES.map((s) => [s, items.filter((i) => i.status === s).length])),
      title_chars: stat(titles), why_chars: stat(whys), criteria_per_item: stat(criteria.map((c) => c.length)),
      criterion_chars: stat(criterionChars) },
    skills: { total: skills.skills.length, learned: skills.skills.filter((s) => s.kind === 'learned').length,
      description_chars: stat(descriptions) },
    accounts: { total: accounts.accounts.length, pools: accounts.pools.length },
    shared_agents: shared.agents.length,
    news_lines: { drawn: news.items.length, at_cap: news.items.length >= NEWS_KEEP },
    talks: { total: talks.reduce((a, b) => a + b, 0), per_product: desc(talks) },
    _taken: now.toISOString().slice(0, 10),
  };
}

// What the fixture box does not make at its real size, with the reason: a path names a count and every count beneath it.
// Kept here and not in the file, which holds numbers alone.
export const NOT_MATCHED = [
  { path: 'merged_prs_30_days_pictures.bytes', reason: 'the fixture\'s pictures are one byte each: at their real sizes (126 MB) they are too much disk for every run' },
  { path: 'open_prs.pictures.bytes', reason: 'the same: the fixture\'s pictures are one byte each' },
];

const HOW = 'The owner\'s box in numbers, as its dashboard draws it: counts and how heavy each thing is. Written by '
  + 'tests/lib/dash-box-size.mjs from the dashboard\'s GET feeds (--from). Numbers only: no name, title, path, address or text '
  + 'from the box. The fixture box (tests/lib/dash-fixture-box.mjs) is built to these sizes; tests/dash-box-size.test.sh holds '
  + 'it to them (but for NOT_MATCHED in the script), and holds this file to its shape. Risk calls: the Risk page draws the '
  + 'window rows (the 90 days), so in_window is what it draws and older is counted only; evidence and row bytes are JSON, '
  + 'uncompressed, of the window rows.';

// The file: the counts, the date they were taken and how. No address, no name.
export function fileOf(counts) {
  const { _taken, ...rest } = counts;
  return { _how: HOW, taken: _taken, counts: rest };
}

// What in a file is not a number, the script's own words or the date. It names where, never the value: a feed's text is what
// this keeps out. A key is a word of this script (paths compare one file's keys with another's).
export function textIn(file) {
  const bad = [];
  if (Object.keys(file).join() !== '_how,taken,counts') bad.push('its parts are not _how, taken and counts');
  if (file._how !== HOW) bad.push('_how is not the script\'s own');
  if (!/^\d{4}-\d{2}-\d{2}$/.test(file.taken)) bad.push('taken is not a date');
  const walk = (v, p) => {
    if (v !== null && typeof v === 'object') for (const [k, x] of Object.entries(v)) walk(x, Array.isArray(v) ? `${p}[]` : `${p}.${k}`);
    else if (typeof v !== 'boolean' && !Number.isFinite(v)) bad.push(`counts${p} is not a number`);
  };
  walk(file.counts, '');
  return bad;
}

// The command line: read a dashboard by GET and write the file.
const main = async () => {
  const args = process.argv.slice(2);
  const opt = (name, dflt) => { const i = args.indexOf(`--${name}`); return i >= 0 ? args[i + 1] : dflt; };
  const from = opt('from', null);
  if (!from) throw new Error('usage: dash-box-size.mjs --from <dashboard url> [--out FILE]');
  const counts = await measure(from.replace(/\/$/, ''));
  const out = opt('out', DEFAULT_OUT);
  const file = fileOf(counts);
  const bad = textIn(file);
  if (bad.length) throw new Error(`nothing written: ${[...new Set(bad)].join('; ')}`);
  writeFileSync(out, JSON.stringify(file, null, 1) + '\n');
  process.stdout.write(`wrote ${out}\n`);
};

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  main().catch((e) => { console.error(e.message || String(e)); process.exit(1); });
}
