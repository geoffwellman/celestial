// THE OPEN PRS AS CARDS (tools/dash/app's Pull requests screen and PR page). Every open PR home already reads - its
// review, checks, merge state and product - with what cel already keeps for its head, and no new store:
//   - the risk call, the floor that set it off and the file it named, from the checkpoint's call records;
//   - the explanation cel wrote for the head (an "explanation" line) and the images and video the PR adds at its head
//     (a "diffmedia" line), both kept in .cel/checkpoint/<product>.jsonl;
//   - the screenshots and QA video kept beside the work: .cel/solo/<product>/<branch>.shots/<repo>/ (a solo lane's) and
//     .cel/reviews/pr-<n>/qa-review-<length>-<repo>-<focus>.shots/<full head> (its reviewer's QA pass);
//   - the backlog item that lists the PR, with its acceptance criteria and their evidence;
//   - the PR's summary: cel's explanation for its head, else the first sentence of its body.
// Each visual is a token the feed hands out and GET /api/v2/pr-media reads back. The token is NOT signed: it names a
// workspace, a PR and a file, and a shot is served only when that PR's shots folders list the file now, with no folder
// or file on the way a link (a path's real path must be its own path). A diffmedia file is read at the PR's head from
// the local checkout, and only when a diffmedia record names it.
import { execFile } from './childerr.mjs';
import { pipeline } from 'node:stream';
import { closeSync, constants, createReadStream, fstatSync, mkdirSync, openSync, readdirSync, readFileSync, realpathSync, renameSync, statSync, writeFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';
import { store } from './store.mjs';

// the largest visual served; a larger file is not a picture this screen shows
const MAX_BYTES = 25 * 1024 * 1024;
const MAX_VISUALS = 24;
// a shot kept a few minutes after its PR ended is still that PR's (the merge and the last save are not the same second)
const ENDED_SLACK_MS = 5 * 60e3;
const RECORDS_TTL = 30000;
const DAY = 86400e3;
const SEG = /^[A-Za-z0-9_][A-Za-z0-9._-]{0,120}$/;
const NAME = /^[A-Za-z0-9_][A-Za-z0-9._-]{0,200}$/;
const SAFE_PATH = /^[A-Za-z0-9._/-]{1,400}$/;
const SHA = /^[0-9a-f]{40}$/;
// the shots folder a visual may come from, and nothing else under .cel
const SHOTS_REL = /^\.cel\/(?:solo\/[A-Za-z0-9_][A-Za-z0-9._-]{0,120}\/[A-Za-z0-9_][A-Za-z0-9._-]{0,200}\.shots(?:\/[A-Za-z0-9_][A-Za-z0-9._-]{0,120})?|reviews\/pr-[0-9]{1,9}\/qa-[A-Za-z0-9_][A-Za-z0-9._-]{0,200}\.shots(?:\/[0-9a-f]{40})?)\/([A-Za-z0-9_][A-Za-z0-9._-]{0,200})$/;
// a PR's file at its head, as the forge's own page for it names it: GitHub's blob or Forgejo's src at a commit
const BLOB = /\/(?:blob|src\/commit)\/([0-9a-f]{40})\/(.+)$/;
const TYPE = { png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', gif: 'image/gif', webp: 'image/webp', webm: 'video/webm', mp4: 'video/mp4', mov: 'video/quicktime' };
const extOf = (name) => (/\.([A-Za-z0-9]+)$/.exec(name)?.[1] || '').toLowerCase();
// a visual's kind by its extension; null for anything that is not one
const kindOf = (name) => {
  const type = TYPE[extOf(name)];
  if (!type) return null;
  return type.startsWith('video/') ? 'video' : 'image';
};
// before and after named in the file's own name; any other file is a plain shot
const roleOf = (name) => {
  const n = name.toLowerCase();
  if (n.includes('before') && !n.includes('after')) return 'before';
  if (n.includes('after') && !n.includes('before')) return 'after';
  return 'shot';
};
const safePath = (p) => typeof p === 'string' && SAFE_PATH.test(p) && !p.split('/').some((s) => s === '' || s === '.' || s === '..') && kindOf(p) !== null;
const enc = (o) => Buffer.from(JSON.stringify(o)).toString('base64url');
const dec = (s) => {
  try {
    const o = JSON.parse(Buffer.from(String(s || ''), 'base64url').toString('utf8'));
    return o && typeof o === 'object' && !Array.isArray(o) ? o : null;
  } catch { return null; }
};
const srcOf = (token) => `/api/v2/pr-media?src=${token}`;
const keyOf = (ws, repo, number) => `${ws}/${repo}#${number}`;
const ckArr = (v) => (Array.isArray(v) ? v : []);
// whether a call's evidence says its PR changes a UI: a UI file changed, or the ui-no-qa floor fired
export const uiOf = (ev) => Number(ev?.signals?.ui_files) > 0 || ckArr(ev?.floors).some((f) => f?.case === 'ui-no-qa');

// a forge page's path for a diffmedia address, as { head, path }; null when it names no file at a head
const diffPath = (url) => {
  let m;
  try { m = BLOB.exec(new URL(url).pathname); } catch { return null; }
  if (!m) return null;
  let path;
  try { path = decodeURIComponent(m[2]); } catch { return null; }
  return safePath(path) ? { head: m[1], path } : null;
};

const git = (args) => new Promise((resolve) => {
  execFile('git', args, { encoding: 'buffer', timeout: 20000, maxBuffer: MAX_BYTES + 1 }, (err, out) => resolve(err ? null : out));
});
const gitSize = async (dir, spec) => {
  const out = await git(['-C', dir, 'cat-file', '-s', spec]);
  const n = out ? Number(out.toString('utf8').trim()) : NaN;
  return Number.isInteger(n) ? n : null;
};
// a file's size and mtime; 0 when it cannot be read (it is then listed, and the server refuses it)
const statOf = (path) => { try { const s = statSync(path); return { size: s.size, mtimeMs: s.mtimeMs }; } catch { return { size: 0, mtimeMs: 0 }; } };

// THE OWED RULE (lib/qa-record.sh _qa_owed, the same rule): the builder is owed an answer when no page changed or failed and at
// least one page is the same or unjudged. tests/qa-owed.test.mjs pins this against the shell rule on one table.
export const qaOwed = (v) => {
  const n = (x) => (Array.isArray(x) ? x.length : 0);
  return (n(v.same) > 0 || n(v.unjudged) > 0) && n(v.changed) === 0 && n(v.failed) === 0;
};

// The first sentence of a PR's body, for a card with no explanation: markdown taken out (a heading goes with its text,
// a list item keeps its words), the first paragraph that has words, capped at 160 characters.
export const summaryOf = (body) => {
  if (typeof body !== 'string') return null;
  const text = body
    .replace(/<!--[\s\S]*?-->/g, ' ')
    .replace(/```[\s\S]*?```/g, ' ')
    .replace(/^\s{0,3}#{1,6}\s.*$/gm, ' ')
    .replace(/!\[[^\]]*\]\([^)]*\)/g, ' ')
    .replace(/\[([^\]]*)\]\([^)]*\)/g, '$1')
    .replace(/`([^`]*)`/g, '$1')
    .replace(/\*\*([^*]+)\*\*/g, '$1')
    .replace(/__([^_]+)__/g, '$1')
    .replace(/(^|\s)\*([^*\n]+)\*/g, '$1$2')
    .replace(/^\s{0,3}(?:>\s?|[-*+]\s+|\d+[.)]\s+)/gm, '');
  const para = text.split(/\n\s*\n/).map((s) => s.replace(/\s+/g, ' ').trim()).find((s) => s && !/^[-|:=]+$/.test(s));
  if (!para) return null;
  const m = /^(.+?[.!?])(?:\s|$)/.exec(para);
  let s = m ? m[1] : para;
  if (s.length > 160) s = `${s.slice(0, 159).replace(/\s+\S*$/, '')}…`;
  return s;
};

// A visual's bytes, whole or one byte range (a video seeks by range). Nothing is cached: a shot is retaken in place.
// A file is streamed from the descriptor it was opened on, so a read never follows a path that changed since.
export const sendMedia = (req, res, got) => {
  const size = got.size;
  const base = { 'content-type': got.type, 'accept-ranges': 'bytes', 'cache-control': 'private, no-cache', 'x-content-type-options': 'nosniff' };
  const close = () => { if (got.fd !== undefined) closeSync(got.fd); };
  const body = (start, end) => {
    if (got.fd === undefined) { res.end(got.bytes.subarray(start, end + 1)); return; }
    // pipeline ends the file stream when the response ends, aborts, or was already gone, so the descriptor always closes
    pipeline(createReadStream(null, { fd: got.fd, start, end, autoClose: true }), res, () => {});
  };
  const m = /^bytes=(\d*)-(\d*)$/.exec(String(req.headers.range || ''));
  if (m && (m[1] !== '' || m[2] !== '')) {
    let start; let end;
    if (m[1] === '') { start = Math.max(0, size - Number(m[2])); end = size - 1; } else { start = Number(m[1]); end = m[2] === '' ? size - 1 : Math.min(Number(m[2]), size - 1); }
    if (size === 0 || start >= size || start > end) { close(); res.writeHead(416, { 'content-range': `bytes */${size}` }).end(); return; }
    res.writeHead(206, { ...base, 'content-range': `bytes ${start}-${end}/${size}`, 'content-length': end - start + 1 });
    body(start, end);
    return;
  }
  if (size === 0) { close(); res.writeHead(200, { ...base, 'content-length': 0 }).end(); return; }
  res.writeHead(200, { ...base, 'content-length': size });
  body(0, size - 1);
};

// Forgejo can replace a merged PR's branch with refs/pull/N/head. The label retains its name.
export const realBranch = (...names) => names.find((s) => typeof s === 'string' && s && !s.startsWith('refs/')) || '';

export const createPulls = ({ workspaces, homeOf, checkpointOf, backlogOf, withheldPr, listedOf = null, branchOf = null, stateFile = null, batchOf = null, previewFile = null }) => {
  // THE BRANCH OF A PR whose call predates the branch field: looked up once through branchOf (`cel pr view`'s head ref),
  // kept in stateFile (the dashboard's state, never the checkpoint record). A failed lookup is kept too, and asked again
  // only after BRANCH_RETRY_MS; at most LOOKUPS_PER_REFRESH start per visuals read, in the background, so a poll never waits.
  const BRANCH_RETRY_MS = 3600e3;
  const LOOKUPS_PER_REFRESH = 10;
  const BRANCH_KEEP = 500;
  let known = null;
  const pending = new Map();
  const loadKnown = () => {
    if (known) return known;
    known = new Map();
    try { for (const [k, v] of Object.entries(JSON.parse(readFileSync(stateFile, 'utf8')))) known.set(k, v); } catch { /* none kept yet */ }
    return known;
  };
  const persistKnown = () => {
    const newest = [...known].sort((a, b) => b[1].at - a[1].at).slice(0, BRANCH_KEEP);
    try {
      mkdirSync(dirname(stateFile), { recursive: true, mode: 0o700 });
      const tmp = `${stateFile}.${process.pid}.tmp`;
      writeFileSync(tmp, JSON.stringify(Object.fromEntries(newest)), { mode: 0o600 });
      renameSync(tmp, stateFile);
    } catch { /* the lookup is kept in memory for this run */ }
  };
  // the branch a visual's .shots folder is named by: from the call, else kept, else looked up in the background (budget per call)
  const branchOfPr = (ws, repo, number, budget) => {
    const k = keyOf(ws.name, repo, number);
    const hit = loadKnown().get(k);
    if (hit && (hit.branch || hit.final || Date.now() - hit.at < BRANCH_RETRY_MS)) return realBranch(hit.branch);
    if (!branchOf || pending.has(k) || budget.left <= 0) return '';
    budget.left -= 1;
    const p = Promise.resolve()
      .then(() => branchOf(ws, repo, number))
      .catch(() => '')
      .then((pr) => {
        const branch = realBranch(pr?.head_ref, pr?.head_label, pr);
        // A successful merged-PR read with only a synthetic ref is not a transient lookup failure.
        const final = pr?.state === 'merged' && /^refs\//.test(pr.head_ref);
        known.set(k, { branch, final, at: Date.now() });
        persistKnown();
      })
      .finally(() => pending.delete(k));
    pending.set(k, p);
    return '';
  };
  // THE PREVIEW OF THE OPEN PRS (cel checkpoint preview): the call and the UI files each open PR's head shows from its changed
  // files, with no record and no model. One batch per repo, one batch at a time, asked only for a head with no answer, and an
  // answer is held by PR and head (in previewFile when given, else in memory). A failed batch, or a PR the forge cannot give,
  // keeps the last answer and waits PREVIEW_RETRY_MS before it is asked again. A feed never waits for a batch.
  const PREVIEW_RETRY_MS = 600e3;
  const PREVIEW_KEEP = 2000;
  // an answer for an unchanged head is asked again after a day: the base branch's rules, or cel's own, may have changed
  const PREVIEW_FRESH_MS = 86400e3;
  // one batch's size: a repo with hundreds of open PRs is answered in parts, so each part ends inside the command's time limit
  // and its answers are kept even when a later part fails
  const PREVIEW_BATCH = 40;
  const previews = new Map();
  let previewsLoaded = false;
  let batchRunning = false;
  let openWanted = [];
  const loadPreviews = () => {
    if (previewsLoaded) return;
    previewsLoaded = true;
    if (!previewFile) return;
    try { for (const [k, v] of Object.entries(JSON.parse(readFileSync(previewFile, 'utf8')))) previews.set(k, v); } catch { /* none kept yet */ }
  };
  const savePreviews = () => {
    if (!previewFile) return;
    const newest = [...previews].sort((a, b) => (b[1].at ?? 0) - (a[1].at ?? 0)).slice(0, PREVIEW_KEEP);
    try {
      mkdirSync(dirname(previewFile), { recursive: true, mode: 0o700 });
      const tmp = `${previewFile}.${process.pid}.tmp`;
      writeFileSync(tmp, JSON.stringify(Object.fromEntries(newest)), { mode: 0o600 });
      renameSync(tmp, previewFile);
    } catch { /* the answers are kept in memory for this run */ }
  };
  // the open PRs whose head has no answer (or a failed one past its wait), one batch per repo, PREVIEW_BATCH of them at most
  const previewBatches = () => {
    const now = Date.now();
    const groups = new Map();
    for (const p of openWanted) {
      if (!p.head || !p.base) continue;
      const e = previews.get(keyOf(p.ws, p.repo, p.number));
      if (e && e.head === p.head && (e.error ? now - e.failedAt < PREVIEW_RETRY_MS : now - e.at < PREVIEW_FRESH_MS)) continue;
      const g = `${p.ws}\u0000${p.repo}`;
      if (!groups.has(g)) groups.set(g, { ws: p.ws, repo: p.repo, items: [] });
      if (groups.get(g).items.length < PREVIEW_BATCH) groups.get(g).items.push({ number: p.number, head: p.head, base: p.base });
    }
    return [...groups.values()];
  };
  const pumpPreviews = () => {
    if (batchRunning || !batchOf) return;
    loadPreviews();
    const [batch] = previewBatches();
    if (!batch) return;
    batchRunning = true;
    // a PR's answer is kept with its head; a failure keeps the last answer and says why for the head asked
    const keep = (it, answer, error) => {
      const k = keyOf(batch.ws, batch.repo, it.number);
      const prev = previews.get(k) ?? {};
      previews.set(k, { head: it.head, base: it.base, answer: answer ?? prev.answer ?? null, error: error ?? null, failedAt: error ? Date.now() : null, at: Date.now() });
    };
    Promise.resolve()
      .then(() => batchOf(batch.ws, batch.repo, batch.items))
      .then((got) => {
        for (const it of batch.items) {
          const r = got?.prs?.[String(it.number)];
          if (r && !r.error && r.head === it.head) keep(it, r, null);
          else keep(it, null, r?.error || 'no answer for this head');
        }
      }, () => { for (const it of batch.items) keep(it, null, 'the batch could not be read'); })
      .finally(() => { batchRunning = false; savePreviews(); pumpPreviews(); });
  };
  // the lookups started and not yet kept, and any preview batch under way: a test waits on them, the dashboard never does
  const settle = async () => {
    await Promise.allSettled([...pending.values()]);
    for (let i = 0; batchRunning && i < 20000; i++) await new Promise((r) => setTimeout(r, 1));
  };
  // THE CHECKPOINT RECORDS of one workspace, read once per RECORDS_TTL and shared by the feed and the visuals: the
  // explanation and diffmedia lines (the latest line per id winning), and the diffmedia named set a git picture must be
  // in. A file that cannot be read makes the workspace's records unknown (`failed`), and the rest still answer.
  const recordMemo = new Map();
  const readRecords = (ws) => {
    const dir = join(ws.path, '.cel', 'checkpoint');
    const explain = new Map(); const media = new Map(); const named = new Set();
    let failed = false;
    let files = [];
    try { files = readdirSync(dir).filter((f) => f.endsWith('.jsonl') && !f.startsWith('.')); } catch (err) {
      return { explain, media, named, failed: !!err && err.code !== 'ENOENT' };
    }
    for (const f of files) {
      try {
        for (const r of store.jsonl(join(dir, f))) {
          if (typeof r?.id !== 'string') continue;
          if (r.kind === 'explanation') explain.set(r.id, r);
          else if (r.kind === 'diffmedia') media.set(r.id, r);
        }
      } catch { failed = true; }
    }
    for (const r of media.values()) {
      for (const m of ckArr(r.media)) {
        const at = diffPath(m?.url);
        if (at) named.add(`${r.repo}@${r.head}:${at.path}`);
      }
    }
    return { explain, media, named, failed };
  };
  const recordsOf = (ws) => {
    const now = Date.now();
    const hit = recordMemo.get(ws.name);
    if (hit && hit.path === ws.path && now - hit.at < RECORDS_TTL) return hit.v;
    const v = readRecords(ws);
    recordMemo.set(ws.name, { at: now, path: ws.path, v });
    return v;
  };

  // A path under the workspace is a real path only when no folder or file on the way is a link: its real path is the
  // path itself, with the workspace's own real path in front.
  const plain = (ws, rel) => {
    try {
      const root = realpathSync(ws.path);
      return realpathSync(join(ws.path, rel)) === join(root, rel);
    } catch { return false; }
  };

  // File tokens are not signed. Use the head the dashboard actually listed,
  // never one supplied by a media URL. A refresh at a new head retires old URLs.
  const shownHeads = new Map();
  const shotsOf = (ws, product, branch, number, repo, head) => {
    const out = [];
    if (product && SEG.test(product) && repo && SEG.test(repo) && branch && SEG.test(`${branch}.shots`)) {
      const base = `.cel/solo/${product}/${branch}.shots`;
      out.push(...filesIn(ws, `${base}/${repo}`));
      // Old files have no repo key. Never infer ownership from a token or the
      // subset of repos with open PRs: only the workspace's declaration counts.
      const repos = ckArr(ws.products).find(p => p.name === product)?.repos;
      if (Array.isArray(repos) && repos.length === 1 && repos[0] === repo) out.push(...filesIn(ws, base));
    }
    if (Number.isInteger(number)) {
      const reviews = `.cel/reviews/pr-${number}`;
      if (plain(ws, reviews)) {
        let dirs = [];
        try { dirs = readdirSync(join(ws.path, reviews), { withFileTypes: true }); } catch { dirs = []; }
        // Length keeps widget and widget-ui distinct even when a focus contains a dash.
        // Legacy qa-<focus> folders have no repo identity; never guess.
        for (const d of dirs) {
          if (!d.isDirectory() || !/^qa-[A-Za-z0-9_][A-Za-z0-9._-]{0,200}\.shots$/.test(d.name)) continue;
          const files = () => filesIn(ws, `${reviews}/${d.name}`);
          if (d.name.startsWith(`qa-review-${repo.length}-${repo}-`)) {
            // A flat file predates per-head launches. Don't infer provenance
            // from its name, the latest verdict, or the PR's current head.
            const dir = `${reviews}/${d.name}`;
            if (!plain(ws, dir)) continue;
            for (const shot of files()) out.push({ ...shot, source: 'reviewer', head: null, headStatus: 'unknown' });
            let rounds;
            try { rounds = readdirSync(join(ws.path, dir), { withFileTypes: true }); } catch { continue; }
            for (const round of rounds) {
              if (!round.isDirectory() || !SHA.test(round.name)) continue;
              const headStatus = round.name === head ? 'current' : 'older';
              for (const shot of filesIn(ws, `${dir}/${round.name}`)) {
                out.push({ ...shot, source: 'reviewer', head: round.name, headStatus });
              }
            }
          }
          if (!SHA.test(head)) continue;
          // A recording names the head it was taken at (-<head12>.<ext>). This head's are current; any other head's are
          // pictures of an older version, listed after the current ones and marked as such (b159).
          if (d.name === `qa-auto-${repo}.shots`) {
            for (const shot of files()) {
              const m = /-([0-9a-f]{12})\.[A-Za-z0-9]+$/.exec(shot.name);
              if (m) out.push({ ...shot, source: 'recording', head: m[1], headStatus: head.startsWith(m[1]) ? 'current' : 'older' });
            }
          }
          if (d.name === `qa-builder-${repo}.shots`) {
            for (const shot of files()) {
              if (!/^\d{2}-[0-9a-f]{40}\.(png|jpg|webp)$/.test(shot.name)) continue;
              const at = shot.name.slice(3, 43);
              out.push({ ...shot, source: 'builder', name: shot.name.replace(`-${at}`, ''), head: at, headStatus: at === head ? 'current' : 'older' });
            }
          }
        }
      }
    }
    return out;
  };
  const filesIn = (ws, dirRel) => {
    if (!plain(ws, dirRel)) return [];
    let entries = [];
    try { entries = readdirSync(join(ws.path, dirRel), { withFileTypes: true }); } catch { return []; }
    return entries
      .filter((e) => e.isFile() && NAME.test(e.name) && kindOf(e.name))
      .map((e) => e.name).sort()
      .map((name) => ({ rel: `${dirRel}/${name}`, name, ...statOf(join(ws.path, dirRel, name)) }));
  };

  // a git picture's size at its head, cut once per head and path (bounded): null when git cannot say
  const gitSizes = new Map();
  const gitSizeOf = async (ws, repo, head, path) => {
    const key = `${ws.path}|${repo}|${head}|${path}`;
    if (gitSizes.has(key)) return gitSizes.get(key);
    const size = await gitSize(join(ws.path, 'repos', repo), `${head}:${path}`);
    gitSizes.set(key, size);
    if (gitSizes.size > 2000) gitSizes.delete(gitSizes.keys().next().value);
    return size;
  };

  // THE QA RECORDING'S STATUS of a PR (lib/checkpoint.sh _qa_status_file, the same path): host state, one file per workspace
  // folder, repo and PR. The recorder alone writes it; the dashboard only reads it.
  const qaStatusOf = (ws, repo, number) => {
    const state = process.env.XDG_STATE_HOME || join(homedir(), '.local', 'state');
    const file = join(state, 'cel', 'qa-record', createHash('sha256').update(ws.path).digest('hex').slice(0, 16), `${repo}-pr-${number}.json`);
    try {
      const s = JSON.parse(readFileSync(file, 'utf8'));
      return s && typeof s === 'object' && s.repo === repo && s.pr === number ? s : null;
    } catch { return null; }
  };
  // THE VERDICT AT A HEAD: the status's sentence and lists when the status is this head's, and the builder's line and picture
  // count for THIS head only (bound to it by name). When the builder is owed an answer (qaOwed) its text says what it gave,
  // or that neither a picture nor a line was given.
  const qaOf = (ws, repo, number, head) => {
    if (!SHA.test(head || '')) return null;
    const s = qaStatusOf(ws, repo, number);
    if (!s || s.status !== 'ok' || s.head !== head) return null;
    const v = s.verdict && typeof s.verdict === 'object' ? s.verdict : {};
    const names = (x) => (Array.isArray(x) ? x.filter((n) => typeof n === 'string') : []);
    const changed = names(v.changed), same = names(v.same), unjudged = names(v.unjudged), failed = Array.isArray(v.failed) ? v.failed : [];
    const reviews = `.cel/reviews/pr-${number}`;
    let line = '', pictures = 0;
    if (plain(ws, reviews)) {
      try { line = readFileSync(join(ws.path, reviews, `qa-builder-${repo}.why-${head}.txt`), 'utf8').split('\n')[0].slice(0, 300); } catch { line = ''; }
      if (plain(ws, `${reviews}/qa-builder-${repo}.shots`)) {
        try { pictures = readdirSync(join(ws.path, reviews, `qa-builder-${repo}.shots`)).filter((n) => new RegExp(`^[0-9]{2}-${head}\\.(png|jpg|webp)$`).test(n)).length; } catch { pictures = 0; }
      }
    }
    const owed = qaOwed({ changed, same, unjudged, failed });
    const given = line !== '' || pictures > 0;
    let text = '';
    if (owed && given) {
      const parts = [];
      if (pictures > 0) parts.push(`The builder sent ${pictures} picture(s) of the state.`);
      if (line) parts.push(`The builder's line: ${line}`);
      text = parts.join(' ');
    } else if (owed) text = 'Neither a picture nor a line was given.';
    return { text: typeof s.text === 'string' ? s.text : '', changed, same, failed, builder: { line, pictures, given, text } };
  };

  // Current recording, reviewer, builder and other visuals precede history.
  // Keep the same order for risk calls and PR cards, before applying the strip limit.
  const visualsOf = async (ws, pr, dm, endedAt = null) => {
    const key = keyOf(ws.name, pr.repo, pr.number);
    // A risk question can still refer to a superseded call. Don't revive
    // those shots, or put pictures of the new head on an older question.
    const current = pr.currentHead ?? pr.head;
    shownHeads.set(key, current);
    if (shownHeads.size > 2000) shownHeads.delete(shownHeads.keys().next().value);
    const out = [];
    for (const m of ckArr(dm?.media)) {
      const at = diffPath(m?.url);
      if (!at || at.head !== dm.head) continue;
      const name = at.path.split('/').pop();
      const size = await gitSizeOf(ws, pr.repo, dm.head, at.path);
      out.push({ name, kind: kindOf(name), role: roleOf(name), size, too_large: size !== null && size > MAX_BYTES,
        src: srcOf(enc({ ws: ws.name, k: 'git', repo: pr.repo, head: dm.head, path: at.path })) });
    }
    const cut = Number.isFinite(endedAt) ? endedAt + ENDED_SLACK_MS : null;
    // a page whose pictures the recording found the same is not shown as pictures: equal, or only its words differ. They are
    // kept, and the verdict names the page.
    const equalFiles = new Set();
    const qaNow = qaStatusOf(ws, pr.repo, pr.number);
    if (qaNow && qaNow.head === current && qaNow.verdict && Array.isArray(qaNow.verdict.same)) {
      for (const pg of ckArr(qaNow.pages)) {
        if (qaNow.verdict.same.includes(pg?.name) || pg?.compare?.cause === 'words') for (const f of [pg.before, pg.after, pg.video]) if (typeof f === 'string') equalFiles.add(f);
      }
    }
    for (const s of shotsOf(ws, pr.product, pr.branch, pr.number, pr.repo, current)) {
      if (cut !== null && s.mtimeMs > cut) continue;
      if (s.source === 'recording' && equalFiles.has(s.name)) continue;
      // A superseded risk call can show its own (marked older) pictures, not
      // a different head's from a later push. A recording's head is its first 12 characters.
      if (s.head && pr.head !== current && (s.headStatus === 'current' || !pr.head.startsWith(s.head))) continue;
      const review = s.head !== undefined ? { head: s.head, headStatus: s.headStatus } : {};
      out.push({ name: s.name, source: s.source, ...review, kind: kindOf(s.name), role: roleOf(s.name), size: s.size, too_large: s.size > MAX_BYTES,
        src: srcOf(enc({ ws: ws.name, k: 'file', rel: s.rel, repo: pr.repo, product: pr.product, branch: pr.branch, number: pr.number, headStatus: s.headStatus })) });
    }
    const rank = (v) => {
      if (v.headStatus === 'unknown') return 5;
      if (v.headStatus === 'older') return 4;
      return { recording: 0, reviewer: 1, builder: 2 }[v.source] ?? 3;
    };
    return out.sort((a, b) => rank(a) - rank(b)).slice(0, MAX_VISUALS);
  };
  const visualsKind = (all) => {
    // An old after-image must not complete a current before/after pair.
    const visuals = all.filter((v) => v.headStatus !== 'older' && (v.source !== 'reviewer' || v.headStatus === 'current'));
    if (!visuals.length) return null;
    if (visuals.some((v) => v.role === 'before') && visuals.some((v) => v.role === 'after')) return 'before/after';
    if (visuals.some((v) => v.kind === 'image')) return 'screenshot';
    return 'video';
  };

  // THE PR CARDS OF ONE STATE. open: home's open rows, each with its head's risk call, explanation and visuals. merged or
  // closed: the PRs the forge's dated lists give (listedOf) that ended within `days`, the same cards with the same visuals,
  // which are the shots of the PR's branch and its diffmedia at its last head, as they were while it was open. A closed PR
  // is one closed without merging. Each card names its state and when it ended; a merged or closed one has no review or CI.
  const feed = async (wss, { state = 'open', days = 30 } = {}) => {
    const listed = state === 'merged' || state === 'closed';
    const [home, ck, bl] = await Promise.all([
      homeOf(wss).catch(() => null),
      checkpointOf(wss).catch(() => null), backlogOf(wss).catch(() => null),
    ]);
    const callsOf = new Map();
    for (const c of ckArr(ck?.calls)) {
      if (c?.kind !== 'call') continue;
      const k = keyOf(c.ws, c.repo, c.pr);
      if (!callsOf.has(k)) callsOf.set(k, []);
      callsOf.get(k).push(c);
    }
    const items = new Map();
    for (const it of ckArr(bl?.items)) {
      for (const p of ckArr(it.prs)) {
        const k = keyOf(it.ws, p.repo, p.number);
        if (!items.has(k) || (items.get(k).archived && !it.archived)) items.set(k, it);
      }
    }
    const wsByName = new Map(wss.map((w) => [w.name, w]));
    const products = ckArr(home?.products);
    let rows; let access = []; let unavailable = []; let reading = [];
    if (listed) {
      const got = listedOf ? await listedOf(state, wss, days) : { list: [], access: [], unavailable: [], reading: [] };
      const floor = Date.now() - days * DAY;
      rows = got.list.filter((p) => Date.parse(state === 'merged' ? p.mergedAt : p.closedAt) >= floor).map((p) => {
        const k = keyOf(p.ws, p.repo, p.number);
        return { ws: p.ws, repo: p.repo, number: p.number, title: p.title || '', url: p.url || '', branch: p.headRefName || '', head: p.headRefOid || null,
          review: '', mergeable: '', draft: false, checks: 'unknown', waiting: [], summary: p.summary ?? null, state,
          merged_at: p.mergedAt || null, closed_at: p.closedAt || null,
          product: products.find((x) => x.ws === p.ws && ckArr(x.repos).includes(p.repo))?.name ?? callsOf.get(k)?.[0]?.product ?? items.get(k)?.product ?? null };
      });
      access = got.access; unavailable = got.unavailable; reading = got.reading;
    } else {
      rows = ckArr(home?.prs).map((p) => ({ ...p, state: 'open', merged_at: null, closed_at: null }));
      openWanted = rows;
      pumpPreviews();
    }
    const cards = await Promise.all(rows.map(async (p) => {
      const k = keyOf(p.ws, p.repo, p.number);
      const ws = wsByName.get(p.ws);
      const calls = callsOf.get(k) || [];
      const head = p.head ?? null;
      const call0 = calls.find((c) => head && c.head === head) || calls[0] || null;
      const current = !!call0 && !!head && call0.head === head;
      const recs = ws ? recordsOf(ws) : null;
      const rec = recs && !recs.failed ? recs : null;
      const ev = call0?.evidence || {};
      const floors = ckArr(ev.floors);
      const file = floors.flatMap((f) => ckArr(f.evidence)).find((e) => e && typeof e.file === 'string') || null;
      const explanation = call0 && rec ? rec.explain.get(`${p.repo}#${p.number}@${call0.head}`) : null;
      const risk = call0 ? {
        call: call0.call,
        score: Number.isFinite(call0.score) ? call0.score : null,
        rules: call0.rules ?? null,
        at: call0.at ?? null,
        current,
        floor: floors[0] ? { case: floors[0].case, title: floors[0].title ?? floors[0].case, floor: floors[0].floor } : null,
        reasons: ckArr(ev.reasons).filter((r) => typeof r === 'string'),
        file: file ? { file: file.file, what: typeof file.what === 'string' ? file.what : '' } : null,
      } : null;
      // the preview of this PR's head, held by PR and head: the last answer stands while a newer head's is asked for or failed
      const pv = listed ? null : previews.get(keyOf(p.ws, p.repo, p.number)) ?? null;
      const answer = pv?.answer ?? null;
      const preview = answer ? {
        call: answer.call ?? null, score: Number.isFinite(answer.score) ? answer.score : null, floors: ckArr(answer.floors),
        ui_paths: ckArr(answer.ui_paths), ui_files: Number(answer.ui_files) || 0, head: answer.head ?? null,
        current: !!head && answer.head === head, failed: !!pv?.error, unread: ckArr(answer.unread), note: typeof answer.note === 'string' ? answer.note : null,
      } : null;
      // Whether it changes what users see: the record's call decides it when it is for this head, else the preview when that
      // is. What an open PR's older head did still stands when it changed a screen, but "it does not" is never carried over
      // to a head nobody has read: that is unknown (null).
      const older = preview ? preview.ui_files > 0 : call0 ? uiOf(ev) : null;
      const ui = call0 && current ? uiOf(ev) : preview?.current ? older : listed || older === true ? older : null;
      const pr = { ...p, head, product: p.product ?? null, branch: p.branch ?? '' };
      const dm = head && rec ? rec.media.get(`${p.repo}#${p.number}@${head}`) || null : null;
      const endedAt = listed ? Date.parse(state === 'merged' ? p.merged_at : p.closed_at) : null;
      const visuals = ws ? await visualsOf(ws, pr, dm, endedAt) : [];
      const it = items.get(k) || null;
      return {
        ws: p.ws, product: pr.product, repo: p.repo, number: p.number, title: p.title, url: p.url, branch: pr.branch,
        head, review: p.review, mergeable: p.mergeable, draft: !!p.draft, checks: p.checks, waiting: ckArr(p.waiting),
        state: p.state, merged_at: p.merged_at, closed_at: p.closed_at,
        ui,
        summary: current && explanation && typeof explanation.explanation === 'string' ? explanation.explanation : (p.summary ?? null),
        risk,
        preview,
        visuals,
        visualsKind: visualsKind(visuals),
        qa: ws ? qaOf(ws, pr.repo, pr.number, head) : null,
        item: it ? { id: it.id, title: it.title, status: it.status, verdict: it.verdict?.result ?? null, verdict_heads: it.verdict && it.verdict.heads && typeof it.verdict.heads === 'object' ? it.verdict.heads : {}, product: it.product, ws: it.ws } : null,
        criteria: it ? ckArr(it.acceptance).map((a) => ({ id: a.id, text: a.text, evidence: a.evidence })) : [],
      };
    }));
    const at = new Date().toISOString();
    const checkpointGone = ck ? [] : ['checkpoint'];
    const backlogGone = bl ? [] : ['backlog'];
    if (listed) {
      cards.sort((a, b) => Date.parse(b.merged_at || b.closed_at) - Date.parse(a.merged_at || a.closed_at) || a.ws.localeCompare(b.ws) || a.repo.localeCompare(b.repo) || b.number - a.number);
      const reasons = {};
      for (const a of access) reasons[`prs:${a.repo}`] = a.why;
      const gone = [...access.map((a) => `prs:${a.repo}`), ...unavailable.map((r) => `prs:${r}`), ...checkpointGone, ...backlogGone];
      return { at, workspaces: wss.map((w) => w.name), state, days, prs: cards, loading: reading.map((r) => `prs:${r}`), unavailable: [...new Set(gone)], reasons };
    }
    cards.sort((a, b) => a.ws.localeCompare(b.ws) || String(a.product).localeCompare(String(b.product)) || a.repo.localeCompare(b.repo) || b.number - a.number);
    const unavailableOpen = [
      ...(home ? ckArr(home.unavailable).filter((x) => x === 'prs' || String(x).startsWith('prs:')) : ['prs']),
      ...checkpointGone, ...backlogGone,
    ];
    const loading = ckArr(home?.loading).filter((x) => x === 'prs' || String(x).startsWith('prs:'));
    return { at, workspaces: wss.map((w) => w.name), state, prs: cards, loading, unavailable: [...new Set(unavailableOpen)], reasons: home?.reasons ?? {} };
  };

  // one visual's bytes, or why not: { ok: true, type, size, fd | bytes } | { ok: false, code, text }
  const media = async (token) => {
    const o = dec(token);
    const no = (code, text) => ({ ok: false, code, text });
    if (!o || typeof o.ws !== 'string') return no(400, 'not a visual of a pull request');
    const ws = (await workspaces()).find((w) => w.name === o.ws);
    if (!ws) return no(404, 'no such workspace');
    // a PR of a repo the workspace only reads has no visual here, whatever token names it (repos[].read_only). A file token
    // minted before it named its repo cannot be checked, so it is refused: the feed mints it again
    if (o.k === 'file' && typeof o.repo !== 'string') return no(404, 'no such visual');
    if (typeof o.repo === 'string' && await withheldPr(o.ws, o.repo)) return no(404, 'no such visual');
    if (o.k === 'file') {
      if (typeof o.rel !== 'string' || !SHOTS_REL.test(o.rel)) return no(404, 'no such visual');
      if (!Number.isInteger(o.number)) return no(400, 'not a visual of a pull request');
      const product = o.product ?? null;
      const branch = typeof o.branch === 'string' ? o.branch : '';
      if (product !== null && typeof product !== 'string') return no(400, 'not a visual of a pull request');
      // the file must be one of this PR's shots as they stand now, not any shot in the workspace
      const head = shownHeads.get(keyOf(o.ws, o.repo, o.number));
      if (!shotsOf(ws, product, branch, o.number, o.repo, head).some((s) => s.rel === o.rel && (!s.head || s.headStatus === o.headStatus))) return no(404, 'no such visual');
      const got = openShot(ws, o.rel);
      if (!got) return no(404, 'no such visual');
      return { ok: true, type: got.type, size: got.size, fd: got.fd };
    }
    if (o.k === 'git') {
      if (typeof o.repo !== 'string' || !SEG.test(o.repo) || typeof o.head !== 'string' || !SHA.test(o.head) || !safePath(o.path)) return no(400, 'not a visual of a pull request');
      // only a file a diffmedia record of this workspace names at this head
      if (!recordsOf(ws).named.has(`${o.repo}@${o.head}:${o.path}`)) return no(404, 'no such visual');
      const dir = join(ws.path, 'repos', o.repo);
      const size = await gitSize(dir, `${o.head}:${o.path}`);
      if (size === null || size > MAX_BYTES) return no(404, 'no such visual');
      const bytes = await git(['-C', dir, 'show', `${o.head}:${o.path}`]);
      if (!bytes || bytes.length !== size) return no(404, 'no such visual');
      return { ok: true, type: TYPE[extOf(o.path)], size, bytes };
    }
    return no(400, 'not a visual of a pull request');
  };

  // a shot opened for reading, with its size and type: the descriptor is no-follow, and it must be the file at the real
  // path under the workspace's own .cel (a link anywhere on the way is refused, and so is a file swapped since it was checked)
  const openShot = (ws, rel) => {
    const m = SHOTS_REL.exec(rel);
    if (!m || !kindOf(m[1])) return null;
    if (!plain(ws, rel)) return null;
    let fd;
    try { fd = openSync(join(ws.path, rel), constants.O_RDONLY | constants.O_NOFOLLOW); } catch { return null; }
    let keep = false;
    try {
      const st = fstatSync(fd);
      if (!st.isFile() || st.size > MAX_BYTES) return null;
      if (!plain(ws, rel)) return null;
      const now = statSync(join(ws.path, rel));
      if (now.ino !== st.ino || now.dev !== st.dev) return null;
      keep = true;
      return { fd, size: st.size, type: TYPE[extOf(m[1])] };
    } catch { return null; } finally { if (!keep) closeSync(fd); }
  };

  // the visuals of PRs at the heads named by risk cards: each item { ws, product, repo, number, branch, head } gets the list
  // the Pull requests screen shows for that PR at that head; each workspace's checkpoint records are read once per call
  const visualsAt = async (items) => {
    const budget = { left: LOOKUPS_PER_REFRESH };
    const byName = new Map((await workspaces()).map((w) => [w.name, w]));
    return Promise.all(items.map(async (it) => {
      const ws = byName.get(it.ws);
      if (!ws || !it.head || recordsOf(ws).failed) return null;
      const dm = recordsOf(ws).media.get(`${it.repo}#${it.number}@${it.head}`) || null;
      return await visualsOf(ws, { repo: it.repo, number: it.number, head: it.head, currentHead: it.currentHead, product: it.product ?? null, branch: realBranch(it.branch) || branchOfPr(ws, it.repo, it.number, budget) }, dm);
    }));
  };
  // the QA verdict at the heads named by risk cards, in the order of visualsAt (null: no status for that head)
  const qaAt = async (items) => {
    const byName = new Map((await workspaces()).map((w) => [w.name, w]));
    return items.map((it) => {
      const ws = byName.get(it.ws);
      return ws ? qaOf(ws, it.repo, it.number, it.head) : null;
    });
  };
  return { feed, media, visualsAt, qaAt, settle };
};
