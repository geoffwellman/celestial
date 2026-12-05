// READING A REPO'S PULL REQUESTS THE WAY CEL DOES, for every card that lists
// them. Which forge serves a repo is the plane's own answer (forge_repo in
// lib/workspace.sh, from workspace.yaml), never guessed from a URL here.
// GitHub is read as the workspace's account (ws_gh: its `github.user`'s
// token, never the box's active login, and refused when that account is not
// logged in); Forgejo through `cel pr list`, with its own token. A repo that
// no account the workspace declares can read answers `denied` with why, so a
// card says "no account with access" rather than a bare failure; any other
// failure is null - a blip, retried, never cached.
import { execFile } from 'node:child_process';
import { accessSync, constants } from 'node:fs';
import { join } from 'node:path';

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
    if (GH_DENIED.test(err)) return `no account with access: ${user ? `gh account '${user}'` : "this box's gh account"} cannot read it`;
    return null;
  };
  const fjDenied = (err) => (FJ_DENIED.test(err) ? `no account with access: ${err.split('\n').find((l) => FJ_DENIED.test(l)).replace(/^forge[^:]*: /, '').trim()}` : null);

  // How one workspace's repos are read, from one shell: { user: its
  // github.user or '', forge: repo -> 'github' | 'forgejo' }; a repo the
  // plane cannot place is absent, and the answer is null when the shell
  // did not answer.
  const access = async (ws) => {
    const names = ws.repos.map((r) => r && r.name).filter(Boolean);
    const r = await exec('bash', ['-c', '. "$0/lib/workspace.sh" && w=$1 && shift && printf "@\\t%s\\n" "$(ws_github_user "$w")"'
      + ' && for n; do p="$(forge_repo "$w" "$n" "$w/repos/$n" 2>/dev/null | jq -r .provider 2>/dev/null)"; printf "%s\\t%s\\n" "$n" "${p:--}"; done',
    CEL_ROOT, ws.path, ...names], 20000);
    if (!r.ok) return null;
    const forge = new Map(); let user = '';
    for (const line of r.out.split('\n')) {
      const [n, p] = line.split('\t');
      if (n === '@') user = p || '';
      else if (n && (p === 'github' || p === 'forgejo')) forge.set(n, p);
    }
    return { user, forge };
  };

  // Forgejo's normalised record (lib/forge.sh fj_pr) in the shape gh gives
  const MERGEABLE = { conflicting: 'CONFLICTING', clean: 'MERGEABLE', behind: 'MERGEABLE' };
  const fromForge = (p) => ({ number: p.number, title: p.title || '', url: p.url || '', headRefName: p.head_ref || '',
    mergeable: MERGEABLE[p.mergeable] || 'UNKNOWN', reviewDecision: '', updatedAt: p.updated_at || null,
    createdAt: p.created_at || null, mergedAt: p.merged_at || null, isDraft: !!p.draft, author: { login: p.author || '' } });
  const celList = async (ws, repo, state, limit) => {
    const r = await exec(cel(), ['pr', 'list', repo, state, '--workspace', ws.name, '--json', '--limit', String(limit)], 60000);
    if (!r.ok) { const why = fjDenied(r.err); return why ? { denied: why } : null; }
    const rows = parseList(r.out);
    return rows ? { rows: rows.map(fromForge) } : null;
  };

  // { rows } | { denied: <why> } | null - the open PRs, gh's field names
  const openPrs = async (ws, r, how, fields, limit = 200) => {
    const provider = how && how.forge.get(r.name);
    if (provider === 'forgejo') return celList(ws, r.name, 'open', limit);
    if (provider !== 'github' || !r.slug) return null;
    const g = await wsGh(ws, ['pr', 'list', '--repo', r.slug, '--state', 'open', '--json', fields, '--limit', String(limit)], 30000);
    if (!g.ok) { const why = ghDenied(how.user, g.err); return why ? { denied: why } : null; }
    const rows = parseList(g.out);
    return rows ? { rows } : null;
  };

  // Merged PRs are fetched BY DATE, not by count, so a busy repo's oldest
  // days never quietly empty. GitHub's search answers at most 1000 per query:
  // a full page is followed by another ending at the oldest day seen, and PRs
  // are de-duplicated by number. Forgejo has no date search: its merged list,
  // newest first, is cut at the window's start.
  const MERGE_PAGE = 1000;
  const ymdUtc = (t) => new Date(t).toISOString().slice(0, 10);
  const mergedPrs = async (ws, r, how, since) => {
    const provider = how && how.forge.get(r.name);
    if (provider === 'forgejo') {
      const v = await celList(ws, r.name, 'merged', MERGE_PAGE);
      if (!v || v.denied) return v;
      return { rows: v.rows.filter((p) => p.mergedAt && Date.parse(p.mergedAt) >= since) };
    }
    if (provider !== 'github' || !r.slug) return null;
    const start = ymdUtc(since);
    const seen = new Map();
    let end = null;
    for (let page = 0; page < 50; page++) {
      const q = end ? `merged:${start}..${end}` : `merged:>=${start}`;
      const g = await wsGh(ws, ['pr', 'list', '--repo', r.slug, '--state', 'merged', '--search', q,
        '--json', 'number,title,url,headRefName,createdAt,mergedAt', '--limit', String(MERGE_PAGE)], 60000);
      if (!g.ok) { const why = ghDenied(how.user, g.err); return why ? { denied: why } : null; }
      const rows = parseList(g.out);
      if (!rows) return null;
      const before = seen.size;
      for (const p of rows) seen.set(p.number, p);
      if (rows.length < MERGE_PAGE || seen.size === before) break;
      const oldest = rows.reduce((m, p) => (p.mergedAt && p.mergedAt < m ? p.mergedAt : m), rows[0].mergedAt || '');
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

  return { access, openPrs, mergedPrs };
};
