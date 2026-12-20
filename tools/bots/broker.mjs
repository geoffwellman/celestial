// A BOT SESSION'S TRUSTED BROKER (docs/bots-contract.md, host slice 1). The model never runs a command, holds a secret
// or sees a writable path: each thing it asks for reaches here as {kind, ...fields}, and here is the only place it can
// become an act. Every request is answered {ok: true, result} or {ok: false, why}, and a refusal leaves nothing behind.
//
// Nothing the session says about WHO it is or WHAT it may touch is believed. Its workspace, its product's repos, each
// repo's checkout, default branch, origin, read_only and pr settings come from the host (tools/bots/host.sh, cel's own
// code); a field the session adds to claim any of them is refused by name. For each request, in this order:
//   1. the request's shape: a kind the broker serves, only that kind's fields;
//   2. the host's facts: the repo is one of the workspace's;
//   3. the bot's guard, spec.guard(action, productRepos), with the action rebuilt from those facts;
//   4. what the broker holds on top: a bot's branches are bot/<id>[/<name>], its paths stay inside the repo and out of
//      its CI and git machinery, it writes only where work goes through a PR (pr: required, not read_only), a PR goes to
//      the repo's default branch and opens as any PR does (cel pr open: ready or draft by the workspace's policy) - it
//      never merges - and each kind has its own limits;
//   5. only then the act.
//
//   repo.read    {repo, path?}                            a file or a folder of the default branch, as committed
//   repo.write   {repo, branch, files?: [{path, content}], delete?: [path], message}
//                                                         one commit on the bot's branch, pushed (never forced)
//   pr.open      {repo, branch, title, body?, base?}      a PR from the bot's branch to the default branch
//   memory.write {text}                                   the bot's own MEMORY.md, replaced
// A proposal, a report or a card is no request: the round delivers what `finish` returns (run.mjs). Landing, merging,
// approving, the backlog, cards and mail have no request at all; anything else is unknown, and refused.
import { mkdtempSync, rmSync, writeFileSync, renameSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

export const LIMITS = Object.freeze({
  reads: 200, readBytes: 64 * 1024, readBlobMax: 1024 * 1024, listEntries: 500,
  writes: 10, files: 20, fileBytes: 256 * 1024, writeBytes: 1024 * 1024, message: 200,
  prs: 1, title: 120, body: 10000,
  memories: 20, memoryBytes: 16 * 1024,
  path: 400,
});

// what each kind may carry; `kind` itself is the broker's
const FIELDS = {
  'repo.read': ['repo', 'path'],
  'repo.write': ['repo', 'branch', 'files', 'delete', 'message'],
  'pr.open': ['repo', 'branch', 'title', 'body', 'base'],
  'memory.write': ['text'],
};
// kinds a session may name that no session is given, each with why
const NOT_HERE = {
  'backlog.propose': 'a bot proposes by its findings: end with finish, and the round takes them to the lead',
  'report.write': 'the round writes the report from what finish returns',
  'card.ask': 'the round files the card from what finish returns',
  outside: 'this session is given no action outside the box',
};
// a bot's own paths never reach git's machinery or the repo's CI. These names are matched as ASCII; a Unicode, HFS+ or
// NTFS lookalike of .git (".g\u200dit", ".git.", "git~1") is refused by git itself, with core.protectHFS and
// core.protectNTFS on in the scratch repo every write is made in
const FORBIDDEN = [/(^|\/)\.git(\/|$)/i, /^\.github(\/|$)/i, /^\.gitmodules$/i, /^\.gitattributes$/i, /^\.forgejo(\/|$)/i, /^\.gitea(\/|$)/i];

const no = (why) => ({ ok: false, why });
const yes = (result) => ({ ok: true, result });
const isStr = (v) => typeof v === 'string';
const line = (s) => isStr(s) && s.trim() !== '' && !/[\r\n\0]/.test(s);

// a repo-relative path, as written in a git tree: no leading /, no . or .. segment, no empty segment
export const pathProblem = (p, { root = false } = {}) => {
  if (!isStr(p)) return 'a path is text';
  if (p === '') return root ? null : 'a path names a file';
  if (p.length > LIMITS.path) return `a path is at most ${LIMITS.path} characters`;
  if (/[\0\r\n\\]/.test(p)) return 'a path has no control characters or backslashes';
  if (p.startsWith('/')) return 'a path is relative to the repo';
  const segs = p.split('/');
  if (segs.some((s) => s === '' || s === '.' || s === '..')) return `'${p}' is not a plain path inside the repo`;
  return null;
};
const writable = (p) => (FORBIDDEN.some((re) => re.test(p)) ? `'${p}' is git's or CI's, not a bot's to write` : null);

// a bot's branch: bot/<id>, or bot/<id>/<name>
export const ownsBranch = (botId, b) => isStr(b) && (b === `bot/${botId}`
  || (b.startsWith(`bot/${botId}/`) && /^[a-z0-9][a-z0-9._-]{0,60}$/.test(b.slice(botId.length + 5)) && !b.endsWith('.lock') && !b.includes('..')));

export const makeBroker = ({ bot, ws, guard, store, host, signal, sessionId }) => {
  const used = { reads: 0, writes: 0, prs: 0, memories: 0 };
  const productRepos = Array.isArray(ws.product_repos) ? [...ws.product_repos] : [];
  const repoOf = (name) => (isStr(name) ? (ws.repos || []).find((r) => r.name === name) : undefined);
  const git = (args, opts = {}) => host.git(args, { signal, ...opts });
  const allowed = (action) => {
    let g;
    try { g = guard(action, [...productRepos]); } catch (e) { return no(`the guard could not judge it: ${e.message}`); }
    return g && g.allow === true ? null : no((g && g.why) || 'the guard refused it');
  };
  // the repo a write or PR may touch: one whose work goes through review, with an origin and a default branch
  const reviewed = (r) => {
    if (r.read_only) return no(`${r.name} is read_only in workspace.yaml: this workspace only reads it`);
    if (r.pr !== 'required') return no(`work in ${r.name} does not go through a PR (pr: ${r.pr}): a bot writes only where its work is reviewed`);
    if (!r.origin) return no(`${r.name} has no origin to push to`);
    if (!r.default_branch) return no(`${r.name}'s default branch cannot be told (no origin/HEAD in its checkout)`);
    return null;
  };
  const remoteTip = async (r, branch) => {
    const out = await git(['ls-remote', '--heads', r.origin, `refs/heads/${branch}`]);
    const hit = out.split('\n').find((l) => l.endsWith(`\trefs/heads/${branch}`));
    return hit ? hit.split('\t')[0] : null;
  };

  const read = async (req) => {
    const r = repoOf(req.repo); if (!r) return no(`${req.repo} is not a repo of workspace ${ws.name}`);
    const g = allowed({ kind: 'repo.read', repo: r.name }); if (g) return g;
    const path = req.path === undefined ? '' : req.path;
    const bad = pathProblem(path, { root: true }); if (bad) return no(bad);
    if (!r.default_branch) return no(`${r.name}'s default branch cannot be told (no origin/HEAD in its checkout)`);
    if (used.reads >= LIMITS.reads) return no(`at most ${LIMITS.reads} reads a round`);
    used.reads++;
    const rev = `refs/remotes/origin/${r.default_branch}`;
    const obj = path ? `${rev}:${path}` : `${rev}^{tree}`;
    let type;
    try { type = (await git(['cat-file', '-t', obj], { cwd: r.dir })).trim(); } catch { return no(`${r.name} has no '${path}' on ${r.default_branch}`); }
    if (type === 'tree') {
      const out = await git(['ls-tree', '-z', obj], { cwd: r.dir });
      const all = out.split('\0').filter(Boolean).map((l) => { const [meta, name] = l.split('\t'); return { name, type: meta.split(' ')[1] }; });
      return yes({ repo: r.name, ref: r.default_branch, path, entries: all.slice(0, LIMITS.listEntries), ...(all.length > LIMITS.listEntries ? { more: all.length - LIMITS.listEntries } : {}) });
    }
    if (type !== 'blob') return no(`'${path}' is a ${type}, not a file or a folder`);
    const size = Number((await git(['cat-file', '-s', obj], { cwd: r.dir })).trim());
    if (size > LIMITS.readBlobMax) return no(`'${path}' is ${size} bytes: a bot reads files of at most ${LIMITS.readBlobMax}`);
    const text = await git(['cat-file', 'blob', obj], { cwd: r.dir });
    if (text.includes('\0')) return no(`'${path}' is not text`);
    const cut = Buffer.byteLength(text) > LIMITS.readBytes;
    return yes({ repo: r.name, ref: r.default_branch, path, bytes: size, text: cut ? Buffer.from(text).subarray(0, LIMITS.readBytes).toString() : text, ...(cut ? { truncated: true } : {}) });
  };

  const write = async (req) => {
    const r = repoOf(req.repo); if (!r) return no(`${req.repo} is not a repo of workspace ${ws.name}`);
    if (!ownsBranch(bot.id, req.branch)) return no(`a bot writes only to its own branches, bot/${bot.id} or bot/${bot.id}/<name> - not '${req.branch}'`);
    const rv = reviewed(r); if (rv) return rv;
    const g = allowed({ kind: 'repo.write', repo: r.name, branch: req.branch, default_branch: r.default_branch }); if (g) return g;
    const files = req.files === undefined ? [] : req.files;
    const del = req.delete === undefined ? [] : req.delete;
    if (!Array.isArray(files) || !files.every((f) => f && typeof f === 'object' && !Array.isArray(f) && Object.keys(f).every((k) => k === 'path' || k === 'content') && isStr(f.content))) return no('files is a list of {path, content}, content as text');
    if (!Array.isArray(del) || !del.every(isStr)) return no('delete is a list of paths');
    if (!files.length && !del.length) return no('a write changes at least one file');
    if (files.length + del.length > LIMITS.files) return no(`at most ${LIMITS.files} files a write`);
    const seen = new Set();
    for (const p of [...files.map((f) => f.path), ...del]) {
      const bad = pathProblem(p) || writable(p); if (bad) return no(bad);
      if (seen.has(p)) return no(`'${p}' is named twice`);
      seen.add(p);
    }
    let total = 0;
    for (const f of files) {
      const n = Buffer.byteLength(f.content); total += n;
      if (n > LIMITS.fileBytes) return no(`'${f.path}' is ${n} bytes: at most ${LIMITS.fileBytes} a file`);
    }
    if (total > LIMITS.writeBytes) return no(`a write is at most ${LIMITS.writeBytes} bytes`);
    if (!line(req.message) || req.message.length > LIMITS.message) return no(`message is one line of at most ${LIMITS.message} characters`);
    if (used.writes >= LIMITS.writes) return no(`at most ${LIMITS.writes} writes a round`);
    used.writes++;

    // the commit is made in a scratch repo of the broker's, from git objects alone: nothing is checked out, no hook
    // runs, the workspace's checkout is only read, and git refuses a path any filesystem would read as .git
    const tmp = mkdtempSync(join(tmpdir(), `bot-${bot.id}-write-`));
    const index = join(tmp, 'index');
    const env = { GIT_INDEX_FILE: index };
    const g2 = (args, opts = {}) => git(['-c', 'core.hooksPath=/dev/null', '-c', 'core.protectHFS=true', '-c', 'core.protectNTFS=true', ...args], { cwd: tmp, ...opts });
    try {
      await git(['-c', 'init.templateDir=', 'init', '-q', '--bare', tmp]);
      await g2(['fetch', '-q', '--no-tags', r.dir, `+refs/remotes/origin/${r.default_branch}:refs/base`]);
      const tip = await remoteTip(r, req.branch);
      if (tip) await g2(['fetch', '-q', '--no-tags', r.origin, `+refs/heads/${req.branch}:refs/tip`]);
      const parent = (await g2(['rev-parse', '--verify', tip ? 'refs/tip^{commit}' : 'refs/base^{commit}'])).trim();
      await g2(['read-tree', parent], { env });
      const modeOf = async (p) => {
        const out = await g2(['ls-tree', '-z', parent, '--', p]);
        const hit = out.split('\0').find((l) => l.endsWith(`\t${p}`));
        return hit ? hit.split(' ')[0] : null;
      };
      for (const f of files) {
        const mode = await modeOf(f.path);
        if (mode === '120000' || mode === '160000') return no(`'${f.path}' is a ${mode === '120000' ? 'link' : 'submodule'}: a bot writes plain files only`);
        if (mode === '040000') return no(`'${f.path}' is a folder`);
        const sha = (await g2(['hash-object', '-w', '--stdin'], { input: f.content })).trim();
        await g2(['update-index', '--add', '--cacheinfo', `${mode === '100755' ? '100755' : '100644'},${sha},${f.path}`], { env });
      }
      for (const p of del) {
        const mode = await modeOf(p);
        if (!mode || mode === '040000') return no(`'${p}' is no file on ${tip ? req.branch : r.default_branch}`);
        await g2(['update-index', '--index-info'], { env, input: `0 ${'0'.repeat(40)}\t${p}\n` });
      }
      const tree = (await g2(['write-tree'], { env })).trim();
      if (tree === (await g2(['rev-parse', `${parent}^{tree}`])).trim()) return no('that changes nothing');
      const who = { GIT_AUTHOR_NAME: `bot ${bot.id}`, GIT_AUTHOR_EMAIL: `bot-${bot.id}@cel.invalid`, GIT_COMMITTER_NAME: `bot ${bot.id}`, GIT_COMMITTER_EMAIL: `bot-${bot.id}@cel.invalid` };
      const commit = (await g2(['commit-tree', tree, '-p', parent, '-F', '-'], { env: who, input: `${req.message.trim()}\n\nBot: ${bot.id}\nSession: ${sessionId}\n` })).trim();
      if (signal && signal.aborted) return no('the session was stopped');
      // a fast-forward or nothing: the bot's own branch moves only forward
      await g2(['push', '-q', r.origin, `${commit}:refs/heads/${req.branch}`]);
      return yes({ repo: r.name, branch: req.branch, commit, from: tip ? req.branch : r.default_branch, changed: files.length, deleted: del.length });
    } finally { rmSync(tmp, { recursive: true, force: true }); }
  };

  const openPr = async (req) => {
    const r = repoOf(req.repo); if (!r) return no(`${req.repo} is not a repo of workspace ${ws.name}`);
    if (!ownsBranch(bot.id, req.branch)) return no(`a bot opens PRs only from its own branches, bot/${bot.id} or bot/${bot.id}/<name> - not '${req.branch}'`);
    const rv = reviewed(r); if (rv) return rv;
    if (req.base !== undefined && req.base !== r.default_branch) return no(`a bot's PR goes to ${r.name}'s default branch (${r.default_branch}), not '${req.base}'`);
    const g = allowed({ kind: 'pr.open', repo: r.name, branch: req.branch, base: r.default_branch }); if (g) return g;
    if (!line(req.title) || req.title.length > LIMITS.title) return no(`title is one line of at most ${LIMITS.title} characters`);
    if (req.body !== undefined && (!isStr(req.body) || req.body.length > LIMITS.body)) return no(`body is text of at most ${LIMITS.body} characters`);
    if (used.prs >= LIMITS.prs) return no(`at most ${LIMITS.prs} PR a round`);
    if (!(await remoteTip(r, req.branch))) return no(`${req.branch} is not on ${r.name}'s origin: write to it first`);
    const open = await host.prList({ workspace: ws.name, repo: r.name, head: req.branch, signal });
    if (open.length) return no(`${req.branch} already has an open PR (#${open[0].number})`);
    if (signal && signal.aborted) return no('the session was stopped');
    used.prs++;
    const tmp = mkdtempSync(join(tmpdir(), `bot-${bot.id}-pr-`));
    try {
      const bodyFile = join(tmp, 'body.md');
      writeFileSync(bodyFile, `${(req.body || '').trim()}\n\n---\nOpened by the bot ${bot.id} (cel bot). It goes through ${r.name}'s review like any PR; a bot never merges it.\n`);
      const pr = await host.prOpen({ workspace: ws.name, repo: r.name, head: req.branch, base: r.default_branch, title: `[bot ${bot.id}] ${req.title.trim()}`, bodyFile, signal });
      return yes({ repo: r.name, number: pr.number, url: pr.url || null, draft: pr.draft === true, base: r.default_branch, head: req.branch });
    } finally { rmSync(tmp, { recursive: true, force: true }); }
  };

  const remember = async (req) => {
    if (!isStr(req.text)) return no('text is the whole of the new memory');
    if (Buffer.byteLength(req.text) > LIMITS.memoryBytes) return no(`a memory is at most ${LIMITS.memoryBytes} bytes: keep it short`);
    if (used.memories >= LIMITS.memories) return no(`at most ${LIMITS.memories} memory writes a round`);
    used.memories++;
    // the bot's own file, as the store names it - never a path the session gives
    const tmp = `${store.memoryPath}.${process.pid}.tmp`;
    writeFileSync(tmp, req.text.endsWith('\n') ? req.text : `${req.text}\n`);
    renameSync(tmp, store.memoryPath);
    return yes({ bytes: Buffer.byteLength(req.text) });
  };

  const ACT = { 'repo.read': read, 'repo.write': write, 'pr.open': openPr, 'memory.write': remember };
  const submit = async (req) => {
    if (!req || typeof req !== 'object' || Array.isArray(req) || !isStr(req.kind)) return no('a request is {kind, ...fields}');
    if (signal && signal.aborted) return no('the session was stopped');
    const k = req.kind;
    if (Object.hasOwn(NOT_HERE, k)) return no(NOT_HERE[k]);
    if (!Object.hasOwn(ACT, k)) {
      // landing, merging, approving and the backlog are refused by the guard in its own words; anything else is unknown
      let g = null;
      try { g = guard({ kind: k }, [...productRepos]); } catch { /* refused below */ }
      return no(g && g.allow === false && g.why ? g.why : `unknown request '${k}': refused`);
    }
    const extra = Object.keys(req).filter((f) => f !== 'kind' && !FIELDS[k].includes(f));
    if (extra.length) return no(`${extra.map((f) => `'${f}'`).join(', ')} ${extra.length > 1 ? 'are' : 'is'} not the session's to give: the host says which workspace, repos, branches and permissions a bot has`);
    try { return await ACT[k](req); } catch (e) {
      if (signal && signal.aborted) return no('the session was stopped');
      return no(`${k} failed: ${String(e.message || e).split('\n')[0]}`);
    }
  };
  return { submit, used };
};
