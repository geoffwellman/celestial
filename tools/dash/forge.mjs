// READING A REPO'S PULL REQUESTS THE WAY CEL DOES, for every card that lists
// them. Which forge serves a repo is the plane's own answer (forge_repo in
// lib/workspace.sh, from workspace.yaml), never guessed from a URL here.
// GitHub is read as the workspace's account (ws_gh: its `github.user`'s
// token, never the box's active login, and refused when that account is not
// logged in; with none declared, the box's gh login, as every cel gh call
// does); Forgejo through `cel pr list`, with its own token. A repo that
// no account the workspace declares can read answers `denied` with why, so a
// card says "no account with access" rather than a bare failure; any other
// failure is null - a blip, retried, never cached.
import { execFile } from './childerr.mjs';
import { accessSync, constants, readdirSync, statSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';

// THE PR CHANGE MARKER (lib/forge.sh forge_pr_mark_changed touches it once cel has
// opened, landed or closed a PR): the mtime in ms, 0 when there is none. A PR list read
// before it is stale. Its mtime is the only thing it carries.
const stateCel = () => join(process.env.XDG_STATE_HOME || join(homedir(), '.local', 'state'), 'cel');
export const prChangedAt = () => {
  try { return statSync(join(stateCel(), 'pr-changed')).mtimeMs; }
  catch { return 0; }
};
// WHICH REPOS CHANGED (b167): beside it, forge_pr_mark_changed touches pr-changed.d/<workspace>__<repo>.
// The `<workspace>/<repo>` of each marker changed after `since` (ms); [] when there is none, so a marker
// from a cel that names no repo still drops every list, and so does a moved marker whose name cannot be
// split one way (cel writes none). A marker touched up to 2 s before `since` still counts: a slow change's
// repo marker can land just before another change's bare one.
export const prChangedRepos = (since) => {
  const dir = join(stateCel(), 'pr-changed.d');
  let names; try { names = readdirSync(dir); } catch { return []; }
  const out = [];
  for (const n of names) {
    let moved; try { moved = statSync(join(dir, n)).mtimeMs > since - 2000; } catch { continue; }
    if (!moved) continue;
    const at = n.indexOf('__');
    if (at <= 0 || at + 2 >= n.length || n.indexOf('__', at + 2) >= 0) return [];
    out.push(`${n.slice(0, at)}/${n.slice(at + 2)}`);
  }
  return out;
};

const exec = (cmd, args, timeout, env) => new Promise((resolve) => {
  execFile(cmd, args, { timeout, maxBuffer: 64 * 1024 * 1024, ...(env ? { env } : {}) }, (err, out, errOut) =>
    resolve(err ? { ok: false, err: String(errOut || err.message || '') } : { ok: true, out }));
});
const parseList = (out) => { try { const j = JSON.parse(out); return Array.isArray(j) ? j : null; } catch { return null; } };

// GitHub saying the repo does not exist or is not this account's to read
const GH_DENIED = /Could not resolve to a Repository|cannot be searched|Resource not accessible|HTTP 404|Not Found/i;
const GH_LOGGED_OUT = /refused: gh account '([^']+)' is not logged in/;
// Forgejo: no token for the host, or the host refusing it
const FJ_DENIED = /no Forgejo API token|Forgejo answered HTTP (401|403|404)/;

// An open PR's checks in one word, from its statusCheckRollup: failing,
// pending, green, none (no checks) or unknown - Forgejo's list carries no
// rollup, so its checks are unknown, never none. Green only when every check
// passed (as cel verify judges them): a cancelled or timed-out one is failing,
// and a conclusion not known here is still pending, never green.
const FAILED = ['FAILURE', 'ERROR', 'CANCELLED', 'TIMED_OUT', 'ACTION_REQUIRED', 'STARTUP_FAILURE', 'STALE'];
const PASSED = ['SUCCESS', 'NEUTRAL', 'SKIPPED'];
export const checksOf = (rollup) => {
  if (!rollup) return 'unknown';
  if (rollup.length === 0) return 'none';
  const word = (c) => c.conclusion || c.state || '';
  if (rollup.some((c) => FAILED.includes(word(c)))) return 'failing';
  if (rollup.every((c) => PASSED.includes(word(c)))) return 'green';
  return 'pending';
};

export const createForge = ({ CEL_ROOT, cel }) => {
  // ws_gh honours a stub gh only under the plane's own test suite
  // (lib/common.sh cel_gh_bin); anywhere else it runs the system gh, so the
  // one found on PATH is handed over for the suite's sake alone.
  const ghOnPath = (() => {
    for (const d of String(process.env.PATH || '').split(':')) {
      if (!d) continue;
      try { accessSync(join(d, 'gh'), constants.X_OK); return join(d, 'gh'); } catch { /* next */ }
    }
    return '';
  })();
  const wsGh = (ws, args, timeout) => exec('bash', ['-c', '. "$0/lib/workspace.sh" && ws_gh "$@"', CEL_ROOT, ws.path, ...args],
    timeout, { ...process.env, CEL_WS_GH_BIN: ghOnPath });
  const ghDenied = (user, err) => {
    const out = GH_LOGGED_OUT.exec(err);
    if (out) return `no account with access: gh account '${out[1]}' is not logged in on this box`;
    if (GH_DENIED.test(err)) return `no account with access: ${user ? `gh account '${user}'` : "the box's gh login (no github.user declared)"} cannot read it`;
    return null;
  };
  const fjDenied = (err) => (FJ_DENIED.test(err) ? `no account with access: ${err.split('\n').find((l) => FJ_DENIED.test(l)).replace(/^forge[^:]*: /, '').trim()}` : null);

  // How one repo is read, from one shell of its own (so a slow workspace
  // never holds another repo up): { user: the workspace's github.user or
  // '', forge: 'github' | 'forgejo' | null when the plane cannot place it,
  // web: the repo's web address (https://host/owner/repo) or null },
  // or null when the shell did not answer.
  const access = async (ws, r) => {
    const a = await exec('bash', ['-c', '. "$0/lib/workspace.sh" && printf "%s\\t" "$(ws_github_user "$1")"'
      + ' && forge_repo "$1" "$2" "$1/repos/$2" 2>/dev/null | jq -r "[.provider, .web_url] | @tsv" 2>/dev/null; true',
    CEL_ROOT, ws.path, r.name], 20000);
    if (!a.ok) return null;
    const [user, p, web] = a.out.replace(/\s+$/, '').split('\t');
    return { user: user || '', forge: p === 'github' || p === 'forgejo' ? p : null, web: web || null };
  };

  // A linked PR's own address, for a PR cel gave no url: GitHub's pull page or
  // Forgejo's pulls page under the repo's web address. `how` is access()'s
  // answer for the repo; null when that is unknown.
  const prWebUrl = (how, number) => (how && how.forge && how.web
    ? `${how.web}/${how.forge === 'forgejo' ? 'pulls' : 'pull'}/${number}` : null);

  // Forgejo's normalised record (lib/forge.sh fj_pr) in the shape gh gives
  const MERGEABLE = { conflicting: 'CONFLICTING', clean: 'MERGEABLE', behind: 'MERGEABLE' };
  const fromForge = (p) => ({ number: p.number, title: p.title || '', url: p.url || '', headRefName: p.head_ref || '', headRefOid: p.head_sha || null, baseRefName: p.base_ref || '', body: typeof p.body === 'string' ? p.body : '',
    mergeable: MERGEABLE[p.mergeable] || 'UNKNOWN', reviewDecision: '', updatedAt: p.updated_at || null,
    createdAt: p.created_at || null, mergedAt: p.merged_at || null, closedAt: p.closed_at || null, isDraft: !!p.draft, author: { login: p.author || '' } });
  const celList = async (ws, repo, state, limit, since) => {
    const r = await exec(cel(), ['pr', 'list', repo, state, '--workspace', ws.name, '--json', '--limit', String(limit),
      ...(since ? ['--since', since] : [])], 60000);
    if (!r.ok) { const why = fjDenied(r.err); return why ? { denied: why } : null; }
    const rows = parseList(r.out);
    return rows ? { rows: rows.map(fromForge) } : null;
  };

  // A Forgejo PR's list carries no checks, so each open one's are read from
  // its head's combined status (`cel pr checks`, the latest status of each
  // context) and given in GitHub's rollup shape for checksOf. A read that
  // fails, or that answers for another head than the list's, leaves the PR's
  // checks unknown - never none, never green.
  const rollupOf = async (ws, repo, p) => {
    const r = await exec(cel(), ['pr', 'checks', `${repo}#${p.number}`, '--workspace', ws.name, '--json'], 60000);
    if (!r.ok) return null;
    let j; try { j = JSON.parse(r.out); } catch { return null; }
    if (!j || !Array.isArray(j.checks)) return null;
    if (p.headRefOid && j.head_sha && j.head_sha !== p.headRefOid) return null;
    return j.checks.map((c) => ({ name: c.name || '', status: String(c.status || '').toUpperCase(), conclusion: c.conclusion ? String(c.conclusion).toUpperCase() : null }));
  };
  const withChecks = async (ws, repo, rows) => {
    const out = new Array(rows.length);
    let next = 0;
    const worker = async () => {
      for (let i = next++; i < rows.length; i = next++) {
        const roll = await rollupOf(ws, repo, rows[i]);
        out[i] = roll ? { ...rows[i], statusCheckRollup: roll } : rows[i];
      }
    };
    await Promise.all(Array.from({ length: Math.min(6, rows.length) }, worker));
    return out;
  };

  // { rows } | { denied: <why> } | null - the open PRs, gh's field names
  const openPrs = async (ws, r, how, fields, limit = 200) => {
    const provider = how && how.forge;
    if (provider === 'forgejo') {
      const got = await celList(ws, r.name, 'open', limit);
      return got && got.rows ? { rows: await withChecks(ws, r.name, got.rows) } : got;
    }
    if (provider !== 'github' || !r.slug) return null;
    const g = await wsGh(ws, ['pr', 'list', '--repo', r.slug, '--state', 'open', '--json', fields, '--limit', String(limit)], 30000);
    if (!g.ok) { const why = ghDenied(how.user, g.err); return why ? { denied: why } : null; }
    const rows = parseList(g.out);
    return rows ? { rows } : null;
  };

  // Merged and closed PRs are fetched BY DATE, not by count, so a busy repo's oldest days never quietly empty. GitHub's
  // search answers at most 1000 per query: a full page is followed by another ending at the oldest day seen, and PRs are
  // de-duplicated by number. Forgejo has no date search: `cel pr list --since` stops paging once a page is older than the
  // window. A closed PR is one closed WITHOUT merging: GitHub's and Forgejo's `closed` lists include the merged ones too.
  const MERGE_PAGE = 1000;
  const DATED_FIELDS = 'number,title,url,headRefName,headRefOid,body,createdAt,mergedAt,closedAt';
  const ymdUtc = (t) => new Date(t).toISOString().slice(0, 10);
  const datedPrs = async (ws, r, how, since, kind) => {
    const provider = how && how.forge;
    const start = ymdUtc(since);
    if (provider === 'forgejo') {
      const got = await celList(ws, r.name, kind === 'closed' ? 'unmerged' : kind, MERGE_PAGE, start);
      if (!got || !got.rows) return got;
      return { rows: got.rows.filter((p) => (kind === 'merged' ? !!p.mergedAt : !p.mergedAt && (p.closedAt || '') >= start)) };
    }
    if (provider !== 'github' || !r.slug) return null;
    const dateOf = (p) => (kind === 'merged' ? p.mergedAt : p.closedAt);
    const seen = new Map();
    let end = null;
    for (let page = 0; page < 50; page++) {
      const range = end ? `${start}..${end}` : `>=${start}`;
      const q = kind === 'merged' ? `merged:${range}` : `is:unmerged closed:${range}`;
      const g = await wsGh(ws, ['pr', 'list', '--repo', r.slug, '--state', kind, '--search', q, '--json', DATED_FIELDS, '--limit', String(MERGE_PAGE)], 60000);
      if (!g.ok) { const why = ghDenied(how.user, g.err); return why ? { denied: why } : null; }
      const rows = parseList(g.out);
      if (!rows) return null;
      const before = seen.size;
      for (const p of rows) seen.set(p.number, p);
      if (rows.length < MERGE_PAGE || seen.size === before) break;
      const oldest = rows.map(dateOf).filter(Boolean).sort()[0];
      if (!oldest) break;
      end = ymdUtc(oldest);
    }
    // GitHub's search answers a repo it will not show with an empty list and
    // exit 0, so an empty answer is checked against the repo itself.
    if (!seen.size) {
      const g = await wsGh(ws, ['repo', 'view', r.slug, '--json', 'name'], 30000);
      if (!g.ok) { const why = ghDenied(how.user, g.err); return why ? { denied: why } : null; }
    }
    return { rows: [...seen.values()] };
  };
  const mergedPrs = (ws, r, how, since) => datedPrs(ws, r, how, since, 'merged');
  const closedPrs = (ws, r, how, since) => datedPrs(ws, r, how, since, 'closed');

  // A Forgejo PR's checks at its head, as the rollup checksOf reads: one entry per check, { conclusion } or { state }
  // while it runs, [] for none, and null when cel could not answer for that head. Forgejo's list carries no checks, so
  // this is the one read; it is kept per head for CHECKS_TTL so a poll does not ask the forge again. A head whose every
  // check has finished is kept for CHECKS_DONE_TTL: its answer moves only if someone reruns a check on that same head, and
  // each open-list read would otherwise ask again for every open PR (b167: ten `cel pr checks` in one minute).
  const CHECKS_TTL = 30000;
  const CHECKS_DONE_TTL = () => Number(process.env.CEL_DASH_CHECKS_DONE_TTL_MS) || 1800000;
  const FJ_CONCLUSION = { success: 'SUCCESS', failure: 'FAILURE', error: 'ERROR', warning: 'NEUTRAL' };
  const checkMemo = new Map();
  const prChecks = async (ws, repo, number, head) => {
    const key = `${ws.name}/${repo}#${number}@${head}`;
    const hit = checkMemo.get(key);
    if (hit && Date.now() - hit.at < (hit.done ? CHECKS_DONE_TTL() : CHECKS_TTL)) return hit.rollup;
    const r = await exec(cel(), ['pr', 'checks', `${repo}#${number}`, '--workspace', ws.name, '--json'], 60000);
    let got = null;
    try { got = r.ok ? JSON.parse(r.out) : null; } catch { got = null; }
    let rollup = null;
    if (got && Array.isArray(got.checks) && got.head_sha === head) {
      rollup = got.checks.map((c) => (c.status !== 'completed' ? { state: 'PENDING' } : { conclusion: FJ_CONCLUSION[c.conclusion] || 'PENDING' }));
    }
    // no checks at all is not finished: a head just pushed has none until CI registers its runs
    const done = Array.isArray(rollup) && rollup.length > 0 && rollup.every((c) => c.conclusion && c.conclusion !== 'PENDING');
    checkMemo.set(key, { at: Date.now(), rollup, done });
    if (checkMemo.size > 500) checkMemo.delete(checkMemo.keys().next().value);
    return rollup;
  };
  return { access, prWebUrl, openPrs, mergedPrs, closedPrs, prChecks };
};
