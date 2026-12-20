// WHAT A BOT'S BUILT-IN CHECK READS, LIVE (docs/bots-contract.md, host slice 2). The round calls
// liveChecks(bot) for a manual run and for each tick; the housekeeper's readers answer from the box's own trusted
// readers only - cel's forge verbs (cel pr list, cel ci list), the owner's queue (cel decide list), the registry and
// workspace.yaml as cel's own code reads them (host.sh), and the git objects of the box's checkouts. Nothing a bot or
// an agent wrote is taken as fact, and nothing here writes.
//
//   liveChecks(bot) -> { housekeeper: async () => [{ id, text }, ...] }   (housekeeper.mjs, with bot.params)
//   watchedRepos(bot, host) -> [{ ws, repo, product, default_branch, dir, origin }]   the repos a bot reads:
//     a box bot over every workspace, any other over its own; a repo it names, every repo with `all`, a repo of a
//     product it names (or `all`), and a product bot's own product's repos.
//
// A reader that cannot read fails the check, naming the repo: a forge that does not answer is never an empty list.
// A checkout this box has not cloned has no branches to read here.
import { existsSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { housekeeperCheck } from './housekeeper.mjs';
import { exec, liveHost } from './session.mjs';

const here = dirname(fileURLToPath(import.meta.url));

export const liveDeps = ({ celRoot = join(here, '..', '..') } = {}) => {
  const git = liveHost({ celRoot }).git;
  return {
    host: async (verb, ...args) => JSON.parse(await exec('/bin/bash', [join(here, 'host.sh'), verb, ...args])),
    cel: (args) => exec(join(celRoot, 'bin', 'cel'), args),
    git: (dir, args) => git(['-C', dir, ...args]),
    now: () => Date.now(),
  };
};

const realGit = liveDeps().git;

export const watchedRepos = async (bot, host) => {
  const w = bot.watches || {};
  const repos = w.repos || []; const prods = w.products || [];
  const own = bot.scope && bot.scope.kind === 'product' ? bot.scope.product : null;
  const workspaces = bot.scope && bot.scope.kind === 'box' ? await host('workspaces') : [bot.scope.workspace];
  const out = [];
  for (const ws of workspaces) {
    const facts = await host('workspace', ws);
    const productOf = await host('products', ws);
    for (const r of facts.repos || []) {
      const product = productOf[r.name] || null;
      const watched = repos.includes('all') || repos.includes(r.name) || prods.includes('all')
        || (product !== null && (prods.includes(product) || product === own));
      if (watched) out.push({ ws, repo: r.name, product, default_branch: r.default_branch || null, dir: r.dir, origin: r.origin || null });
    }
  }
  return out;
};

// the latest run of each workflow, newest first as cel ci list gives them
export const ciOf = (runs) => {
  const latest = new Map();
  for (const run of runs) { const k = run.workflow || '(none)'; if (!latest.has(k)) latest.set(k, run.state); }
  const states = [...latest.values()];
  if (!states.length) return 'none';
  if (states.includes('failure')) return 'failing';
  if (states.some((s) => s === 'queued' || s === 'running')) return 'pending';
  if (states.every((s) => s === 'success' || s === 'skipped' || s === 'cancelled')) return 'green';
  return 'unknown';
};

const json = async (p) => JSON.parse(await p);
const said = (r, f) => async (...a) => {
  try { return await f(...a); } catch (e) { throw new Error(`${r.ws}/${r.repo}: ${String(e.message || e).split('\n')[0]}`); }
};

export const readersFor = (bot, { host, cel, git = realGit, now = () => Date.now() }) => ({
  repos: () => watchedRepos(bot, host),
  openPrs: (r) => said(r, async () => (await json(cel(['pr', 'list', r.repo, 'open', '--limit', '100', '--workspace', r.ws, '--json'])))
    .map((p) => ({ number: p.number, title: p.title, updatedAt: p.updated_at, draft: p.draft === true, branch: p.head_ref })))(),
  branches: (r) => said(r, async () => {
    if (!r.dir || !existsSync(r.dir)) return [];
    const out = await git(r.dir, ['for-each-ref', '--format=%(refname:lstrip=3)%09%(committerdate:iso-strict)', 'refs/remotes/origin']);
    return out.split('\n').filter(Boolean).map((l) => l.split('\t')).filter(([name]) => name && name !== 'HEAD')
      .map(([name, at]) => ({ name, lastCommitAt: at }));
  })(),
  mainCi: (r) => said(r, async () => {
    if (!r.default_branch) return 'unknown';
    return ciOf(await json(cel(['ci', 'list', r.repo, '--branch', r.default_branch, '--limit', '20', '--workspace', r.ws, '--json'])));
  })(),
  // the owner's open cards, aged as the queue ages them (a card that came back counts from its return)
  cards: async () => {
    const box = bot.scope && bot.scope.kind === 'box';
    const out = await cel(['decide', 'list', '--json', ...(box ? [] : ['--workspace', bot.scope.workspace])]);
    const t = now();
    return out.split('\n').filter((l) => l.trim()).map((l) => JSON.parse(l))
      .map((c) => ({ id: c.id, title: c.title || c.message || '', createdAt: Number.isFinite(c.age_secs) ? new Date(t - c.age_secs * 1000).toISOString() : c.ts }));
  },
});

export const liveChecks = (bot, deps = liveDeps()) => ({
  housekeeper: housekeeperCheck({ readers: readersFor(bot, deps), params: bot.params || {}, now: deps.now || (() => Date.now()) }),
});
