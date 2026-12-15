// The dashboard's writes that act on several PRs at once: Land all approved.
// It sits behind the same Host and CSRF guard as the decision writes (server.mjs
// runs security.allow before any route) and the same owner check: a dashboard an
// agent started lands nothing (agentMarkOf, below). It lands only what the page showed:
// the page sends each PR's workspace, repo and number from the approved list it
// read. Each PR is one `cel pr land`, run after the one before, and cel decides
// whether it lands - approval at its head and green checks - in its own words,
// which come back for every PR.
import { execFile } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { underSuite } from '../under-suite.mjs';

const NAME = /^[A-Za-z0-9._-]{1,80}$/;
const PRS_MAX = 50;
const LAND_MS = 60 * 60 * 1000;

// cel's words for one land. `cel pr land` says its result in one line - `✓ landed <repo>#<n> ...` when it
// merged, `✗ cel pr land: ...` when it refused - but more follows it: after a landing, the reviewer's
// retirement line; on a Forgejo repo over plain http, a `forge: token sent unencrypted ...` notice on every
// call. So the result line is picked out by its shape, never taken as the last line.
const clean = (text) => text.split('\n')
  .map((l) => l.replace(/\x1b\[[0-9;]*m/g, '').trim())
  .filter((l) => l && !/^forge: token sent unencrypted/.test(l));
export const wordsOf = (out, errOut, ok) => {
  const lines = [...clean(out), ...clean(errOut)];
  if (ok) {
    const landed = lines.find((l) => /^(✓\s*)?landed \S+#\d+/.test(l));
    return landed ? landed.replace(/^✓\s*/, '') : 'landed';
  }
  const refused = lines.find((l) => /^✗/.test(l)) ?? lines[lines.length - 1] ?? '';
  return refused.replace(/^✗\s*/, '').replace(/^cel pr [a-z-]+: /, '');
};

const runCel = (bin, args, timeout) => new Promise((resolve) => {
  execFile(bin, args, { timeout, maxBuffer: 4 * 1024 * 1024 }, (err, out, errOut) => {
    resolve({ ok: !err, said: wordsOf(out, errOut, !err) });
  });
});

// the PRs the page sent, checked: a known workspace, a repo and a number, none repeated
const parsePrs = (body, known) => {
  const list = body && Array.isArray(body.prs) ? body.prs : null;
  if (!list || !list.length) return 'land all approved needs the PRs the page showed';
  if (list.length > PRS_MAX) return `land all approved takes at most ${PRS_MAX} PRs`;
  const seen = new Set();
  const out = [];
  for (const pr of list) {
    const ws = String(pr?.ws ?? '');
    const repo = String(pr?.repo ?? '');
    const number = pr?.number;
    if (!known.includes(ws)) return `unknown workspace '${ws}'`;
    if (!NAME.test(repo)) return 'a PR names its repo';
    if (!Number.isSafeInteger(number) || number < 1) return 'a PR names its number';
    const ref = `${ws}/${repo}#${number}`;
    if (seen.has(ref)) continue;
    seen.add(ref);
    out.push({ ws, repo, number });
  }
  return out;
};

// `bin` is cel (bin/cel under the plane); `workspaces` lists the known workspace names.
// The owner's act only: a dashboard an agent started is refused here as `cel decide`
// refuses the same process, by cel_agent_marked's rule (lib/identity.sh), ported:
// CEL_ROLE or CEL_ROLE_FILE in this process's own environment, else any mark
// `cel agent start` puts in a launch's environment - CEL_ROLE, CEL_ROLE_FILE,
// CEL_INBOX_ME - on a process above it, whose environment was fixed at its exec, so
// an agent that sheds its own marks before starting the dashboard is still its
// launch's. CEL_INBOX_ME in the dashboard's own environment alone is no mark: it is
// how a person names the reader he is. Ported rather than called: a bash child's walk
// starts at its parent, this dashboard, whose own CEL_INBOX_ME it would count.
// Under this checkout's suite only a launch fixture (CEL_PROC_DIR) is walked, as there.
// THE LIMIT, the bash function's: a process that sheds every mark and detaches from
// its launch (a double fork, systemd-run --user) looks like a person.
const LAUNCH_MARK = /^(CEL_ROLE|CEL_ROLE_FILE|CEL_INBOX_ME)=./s;
export const agentMarkOf = (env) => {
  for (const k of ['CEL_ROLE', 'CEL_ROLE_FILE']) if (env[k]) return `${k}=${env[k]}`;
  let proc = '/proc';
  if (underSuite()) {
    if (!env.CEL_PROC_DIR) return null;
    proc = env.CEL_PROC_DIR;
  }
  let pid = process.ppid;
  for (let n = 0; Number.isSafeInteger(pid) && pid > 1 && n < 64; n++) {
    let environ = '';
    try { environ = readFileSync(`${proc}/${pid}/environ`, 'utf8'); } catch { /* unreadable: no marks to read, go on up */ }
    const mark = environ.split('\0').find((e) => LAUNCH_MARK.test(e));
    if (mark) return mark;
    let stat;
    try { stat = readFileSync(`${proc}/${pid}/stat`, 'utf8'); } catch { break; }
    pid = Number(stat.slice(stat.lastIndexOf(') ') + 2).split(' ')[1]);
  }
  return null;
};

export function createActions({ bin, workspaces, runCelFn = runCel, landMs = LAND_MS, env = process.env }) {
  const handle = async (req, res, readBody) => {
    const url = new URL(req.url, 'http://localhost');
    if (req.method !== 'POST' || url.pathname !== '/api/actions/land-all') return false;
    const mark = agentMarkOf(env);
    if (mark) { res.writeHead(403, { 'content-type': 'text/plain' }).end(`land all approved is the owner's, and this dashboard is an agent's (${mark}) - nothing landed`); return true; }
    let body;
    try { body = await readBody(req, 20000); } catch { res.writeHead(400).end('invalid request body'); return true; }
    const prs = parsePrs(body, workspaces());
    if (typeof prs === 'string') { res.writeHead(400, { 'content-type': 'text/plain' }).end(prs); return true; }
    // one at a time: each land merges onto the head the next one is judged against
    const results = [];
    for (const pr of prs) {
      const ref = `${pr.repo}#${pr.number}`;
      const r = await runCelFn(bin, ['pr', 'land', ref, '--workspace', pr.ws], landMs);
      results.push({ ws: pr.ws, ref, ok: r.ok, said: r.said });
    }
    res.writeHead(200, { 'content-type': 'application/json', 'cache-control': 'no-store' }).end(JSON.stringify({ results }));
    return true;
  };
  return { handle };
}
