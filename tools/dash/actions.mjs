// The dashboard's writes that act on several PRs at once: Land all approved.
// It sits behind the same Host and CSRF guard as the decision writes (server.mjs
// runs security.allow before any route) and the same owner check: a dashboard an
// agent started lands nothing (agentMarkOf, below). It lands only what the page showed:
// the page sends each PR's workspace, repo and number from the approved list it
// read. Each PR is one `cel pr land`, run after the one before, and cel decides
// whether it lands - approval at its head and green checks - in its own words,
// which come back for every PR as it lands. The landing runs here, not in the
// page's request: its state is kept on the server, so a dropped connection or a
// closed dialog loses nothing, and there is one at a time.
import { errorLine, execFile } from './childerr.mjs';
import { readFileSync } from 'node:fs';
import { underSuite } from '../under-suite.mjs';
import { callOf, codeOf, outcomeHeaders, outcomeOfCall } from './outcome.mjs';

const NAME = /^[A-Za-z0-9._-]{1,80}$/;
const PRS_MAX = 50;
const LAND_MS = 60 * 60 * 1000;
// how long a Land all waits to learn what became of a landing that is not known, before it ends without knowing: time spent
// waiting for it, not on landing other PRs meanwhile
const SETTLE_MS = 10 * 60 * 1000;
// after that the PR is read again when the page asks, at most this often
const REREAD_MS = 15 * 1000;

// cel's words for one land. `cel pr land` says its result in one line - `✓ landed <repo>#<n> ...` when it
// merged, `✗ cel pr land: ...` when it refused - but more follows it: after a landing, the reviewer's
// retirement line; on a Forgejo repo over plain http, a `forge: token sent unencrypted ...` notice on every
// call. So the result line is picked out by its shape, never taken as the last line; a landing with no such
// line says nothing (the page says the PR landed itself).
const clean = (text) => text.split('\n')
  .map((l) => l.replace(/\x1b\[[0-9;]*m/g, '').trim())
  .filter((l) => l && !/^forge: token sent unencrypted/.test(l));
export const wordsOf = (out, errOut, ok) => {
  const lines = [...clean(out), ...clean(errOut)];
  if (ok) return lines.find((l) => /^(✓\s*)?landed \S+#\d+/.test(l))?.replace(/^✓\s*/, '') ?? '';
  const refused = lines.find((l) => /^✗/.test(l)) ?? errorLine(lines.join('\n'));
  return refused.replace(/^✗\s*/, '').replace(/^cel pr [a-z-]+: /, '');
};

// One `cel pr land`, as it ended, by its exit code (lib/solo.sh):
//   landed   it merged the head it checked.
//   refused  it was not landed, in cel's words (or cel never ran).
//   unknown  it was stopped (timed out, killed), or cel says so itself (SOLO_LAND_UNSURE): its merge request got no clear
//            answer and reading the PR back did not settle it. cel's line then names the head it had checked.
//   merged   the PR is merged, but not at the head this land checked (SOLO_LAND_ELSEWHERE).
const LAND_UNSURE = 3, LAND_ELSEWHERE = 4;
export const landState = (err) => {
  if (!err) return 'landed';
  const code = codeOf(err);
  if (code === LAND_ELSEWHERE) return 'merged';
  return code === LAND_UNSURE || outcomeOfCall(callOf(err)) === 'unknown' ? 'unknown' : 'refused';
};
export const headChecked = (said) => /\blanded at ([0-9a-f]{40})\b/.exec(said)?.[1] ?? null;
const runCel = (bin, args, timeout) => new Promise((resolve) => {
  execFile(bin, args, { timeout, maxBuffer: 4 * 1024 * 1024 }, (err, out, errOut) => {
    resolve({ state: landState(err), said: wordsOf(out, errOut, !err) });
  });
});
// what the forge says a PR is now, { state: open|closed|merged, head }, or null when it could not be read
const readPr = (bin, pr) => new Promise((resolve) => {
  execFile(bin, ['pr', 'view', pr.ref, '--json', '--workspace', pr.ws], { timeout: 60000, maxBuffer: 4 * 1024 * 1024 }, (err, out) => {
    if (err) { resolve(null); return; }
    try { const v = JSON.parse(out); resolve({ state: v.state ?? null, head: v.head_sha ?? null }); } catch { resolve(null); }
  });
});
const pauseFor = (ms) => new Promise((done) => { setTimeout(done, ms); });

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

export function createActions({ bin, workspaces, withheldPr, runCelFn = runCel, readPrFn = readPr, pause = pauseFor, landMs = LAND_MS, settleMs = SETTLE_MS, now = Date.now, env = process.env }) {
  // THE ONE LANDING: the Land all running now, or the last one done, since this dashboard started -
  // { started, finished, done, prs: [{ ws, ref, state: waiting|landing|landed|refused|unknown|merged|held, said }] }.
  // The POST that starts it answers at once; the page reads it with a GET while it runs and when reopened. A second
  // Land all while one runs is refused, and the page joins the running one: never two landings at once.
  let run = null;
  // A LANDING NOT KNOWN (b260), by repo: { prs, head, open, waited }. No other PR of that repo is landed until the forge
  // says what became of it - the next one would be judged against a base that may have moved. It is only ever read, never
  // landed again here. `prs` are the entries that show it: the one that was landing, and any a later Land all has for the
  // same PR. `head` is the head cel had checked, null when it was stopped before it said.
  const doubts = new Map();
  // by repo, for the Land all that runs: a PR that is merged, but not shown to be what was checked. What is on that base is
  // for a person to look at, so the rest of the repo is not started; his next Land all is his answer.
  const stops = new Map();
  const stopWords = (ref) => `${ref} is merged, but not shown to be what was checked`;
  const repoOf = (pr) => `${pr.ws}/${pr.ref.slice(0, pr.ref.lastIndexOf('#'))}`;
  let readAt = 0;
  const settle = async (key, doubt) => {
    const { ref } = doubt.prs[0];
    const read = await Promise.resolve().then(() => readPrFn(bin, doubt.prs[0])).catch(() => null);
    let state, said;
    if (read?.state === 'merged') {
      // merged with no head named says nothing about this landing: as good as not read
      if (!read.head) { doubt.open = 0; return; }
      if (read.head === doubt.head) {
        state = 'landed';
        said = `landed ${ref}: its answer was lost, and the PR is merged at the head that was checked`;
      } else {
        state = 'merged';
        said = doubt.head ? `it is merged at ${read.head}, not at the head that was checked (${doubt.head})`
          : `it is merged at ${read.head}, and cel was stopped before it said which head it had checked`;
        stops.set(key, ref);
      }
    } else {
      // open is believed the second time in a row: a merge whose answer was lost may still be going through
      doubt.open = read?.state === 'open' || read?.state === 'closed' ? doubt.open + 1 : 0;
      if (doubt.open < 2) return;
      state = 'refused';
      said = read.state === 'open' ? 'the merge got no answer, and the PR is still open' : 'the merge got no answer, and the PR is closed without a merge';
    }
    for (const pr of doubt.prs) { pr.state = state; pr.said = said; }
    doubts.delete(key);
    // a run that ended without knowing: the PRs it did not start say so in words that are still true
    if (run?.done) for (const pr of run.prs) if (pr.state === 'held' && repoOf(pr) === key) pr.said = state === 'merged' ? stopWords(ref) : `it waited for ${ref}, which is known now`;
  };
  let settling = null;
  const settleAll = () => {
    settling ??= Promise.all([...doubts].map(([key, doubt]) => settle(key, doubt))).finally(() => { settling = null; readAt = now(); });
    return settling;
  };
  const landOne = async (pr) => {
    pr.state = 'landing';
    pr.said = '';
    try {
      const got = await runCelFn(bin, ['pr', 'land', pr.ref, '--workspace', pr.ws], landMs);
      pr.state = got.state;
      pr.said = got.said;
    } catch (e) {
      pr.state = 'refused';
      pr.said = `cel pr land could not be run: ${e?.message || e}`;
    }
    if (pr.state === 'unknown') doubts.set(repoOf(pr), { prs: [pr], head: headChecked(pr.said), open: 0, waited: 0 });
    if (pr.state === 'merged') stops.set(repoOf(pr), pr.ref);
  };
  const land = async (r) => {
    // one at a time: each land merges onto the head the next one is judged against; a land that
    // throws is refused in its own words, and the run always ends, so the next Land all can start
    try {
      const repos = new Set(r.prs.map(repoOf));
      stops.clear();
      // one left over from an earlier Land all is waited for again, as long as a new one
      for (const [key, doubt] of doubts) if (repos.has(key)) doubt.waited = 0;
      let left = r.prs;
      for (let wait = 5000; ; wait = Math.min(wait * 2, 30000)) {
        const held = [];
        for (const pr of left) {
          const key = repoOf(pr), doubt = doubts.get(key);
          if (doubt?.prs[0].ref === pr.ref) {
            // the PR that is not known, sent again: it shares that answer, and is not landed a second time
            pr.state = 'unknown'; pr.said = doubt.prs[0].said; doubt.prs.push(pr);
          } else if (doubt || stops.has(key)) {
            pr.state = 'held';
            pr.said = doubt ? `not sure ${doubt.prs[0].ref} landed` : stopWords(stops.get(key));
            held.push(pr);
          } else await landOne(pr);
        }
        left = held;
        // over once nothing of these repos is still worth waiting for
        const waiting = [...doubts].filter(([key, doubt]) => repos.has(key) && doubt.waited < settleMs);
        if (!waiting.length) break;
        await pause(wait);
        for (const [, doubt] of waiting) doubt.waited += wait;
        await settleAll();
      }
    } finally {
      r.finished = new Date().toISOString();
      r.done = true;
    }
  };
  const json = (res, code, body) => res.writeHead(code, { 'content-type': 'application/json', 'cache-control': 'no-store' }).end(JSON.stringify(body));
  const handle = async (req, res, readBody) => {
    const url = new URL(req.url, 'http://localhost');
    if (url.pathname !== '/api/actions/land-all') return false;
    if (req.method === 'GET') {
      // a landing still not known when its run ended is read again behind the page's ask, so the next one has the answer
      if (run?.done && doubts.size && now() - readAt >= REREAD_MS) void settleAll();
      json(res, 200, { run });
      return true;
    }
    if (req.method !== 'POST') return false;
    const mark = agentMarkOf(env);
    if (mark) { res.writeHead(403, { 'content-type': 'text/plain', ...outcomeHeaders(403) }).end(`land all approved is the owner's, and this dashboard is an agent's (${mark}) - nothing landed`); return true; }
    let body;
    try { body = await readBody(req, 20000); } catch { res.writeHead(400, outcomeHeaders(400)).end('invalid request body'); return true; }
    const prs = parsePrs(body, workspaces());
    if (typeof prs === 'string') { res.writeHead(400, { 'content-type': 'text/plain', ...outcomeHeaders(400) }).end(prs); return true; }
    // a PR of a repo its workspace only reads is never landed from here (repos[].read_only), nor is one the dashboard withholds
    const held = await Promise.all(prs.map((pr) => withheldPr(pr.ws, pr.repo)));
    const i = held.indexOf(true);
    if (i !== -1) { res.writeHead(400, { 'content-type': 'text/plain', ...outcomeHeaders(400) }).end(`${prs[i].repo} is read_only in workspace.yaml (or its workspace cannot be read) - nothing landed`); return true; }
    // checked and claimed with no wait between, so two requests at once never both start one
    if (run && !run.done) {
      const settled = run.prs.filter((p) => !['waiting', 'landing', 'held', 'unknown'].includes(p.state)).length;
      res.writeHead(409, { 'content-type': 'text/plain', ...outcomeHeaders(409) }).end(`a Land all approved is already landing (${settled} of ${run.prs.length} done, started ${run.started}) - it goes on, and nothing new started`);
      return true;
    }
    run = { started: new Date().toISOString(), finished: null, done: false,
      prs: prs.map((pr) => ({ ws: pr.ws, ref: `${pr.repo}#${pr.number}`, state: 'waiting', said: '' })) };
    json(res, 202, { run });
    void land(run);
    return true;
  };
  return { handle };
}
