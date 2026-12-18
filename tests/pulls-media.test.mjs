// The Pull requests screen's visuals and checks (tools/dash/pulls.mjs, forge.mjs): real files, real symlinks, a real git
// repo and a real HTTP server; the only stand-in is a `cel` stub for the forge's checks read.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { execFileSync } from 'node:child_process';
import { chmod, mkdir, mkdtemp, rm, symlink, truncate, writeFile } from 'node:fs/promises';
import { readdirSync, realpathSync } from 'node:fs';
import { setTimeout as sleep } from 'node:timers/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import * as pulls_mod from '../tools/dash/pulls.mjs';
import * as forge_mod from '../tools/dash/forge.mjs';
const { createPulls, sendMedia } = pulls_mod;
const summaryOf = (body) => pulls_mod.summaryOf(body);
const { checksOf, createForge } = forge_mod;
const CAP = 25 * 1024 * 1024;
const b64 = (o) => Buffer.from(JSON.stringify(o)).toString('base64url');
const HEAD = 'a'.repeat(40);
const root = fileURLToPath(new URL('../', import.meta.url));

// one fixture workspace: a solo lane's shots, a reviewer's QA shots for PR 7, a symlinked file and folder that point
// outside it, a file over the cap, and a git repo whose one picture a diffmedia record names
const fixture = async () => {
  const dir = await mkdtemp(join(tmpdir(), 'cel-pulls-'));
  const ws = join(dir, 'plane');
  const cel = join(ws, '.cel');
  const shots = join(cel, 'solo', 'widget', 'feat-x.shots');
  const outside = join(dir, 'outside');
  await mkdir(shots, { recursive: true });
  await mkdir(join(cel, 'reviews', 'pr-7', 'qa-focus.shots'), { recursive: true });
  await mkdir(outside);
  await writeFile(join(shots, 'before.png'), Buffer.from(Array.from({ length: 100 }, (_, i) => i)));
  await writeFile(join(shots, 'after.png'), 'after');
  await writeFile(join(shots, 'clip.webm'), 'clip');
  await writeFile(join(shots, 'notes.txt'), 'not a picture');
  await writeFile(join(cel, 'reviews', 'pr-7', 'qa-focus.shots', 'qa.png'), 'qa of seven');
  await writeFile(join(outside, 'secret.png'), 'outside the workspace');
  await symlink(join(outside, 'secret.png'), join(shots, 'link.png'));
  await symlink(outside, join(cel, 'solo', 'widget', 'evil.shots'));
  await writeFile(join(shots, 'big.png'), 'x');
  await truncate(join(shots, 'big.png'), CAP + 1);
  // a repo with one picture, and a diffmedia record naming only docs/shot.png at its head
  const repo = join(ws, 'repos', 'widget');
  await mkdir(join(repo, 'docs'), { recursive: true });
  const git = (...a) => execFileSync('git', ['-C', repo, '-c', 'commit.gpgsign=false', ...a], { encoding: 'utf8' }).trim();
  git('init', '-q');
  await writeFile(join(repo, 'docs', 'shot.png'), 'git picture');
  await writeFile(join(repo, 'docs', 'other.png'), 'not named');
  git('add', '.');
  git('-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-q', '-m', 'pictures');
  const head = git('rev-parse', 'HEAD');
  await mkdir(join(cel, 'checkpoint'), { recursive: true });
  const record = { kind: 'diffmedia', id: `widget#7@${head}`, repo: 'widget', head,
    media: [{ url: `https://github.com/o/widget/blob/${head}/docs/shot.png` }] };
  await writeFile(join(cel, 'checkpoint', 'widget.jsonl'), `${JSON.stringify(record)}\n`);
  return { dir, ws, head, workspace: { name: 'plane', path: ws, repos: [], products: [] } };
};

// the pulls module as the dashboard builds it, with its feed reads answered by nothing: media needs only the workspaces
const pulls = (workspace, extra = {}) => createPulls({
  workspaces: async () => [workspace],
  homeOf: async () => null, checkpointOf: async () => null, backlogOf: async () => null, ...extra,
});

// the route as v2.mjs runs it, on a real server
const serve = async (media) => {
  const srv = createServer(async (req, res) => {
    const u = new URL(req.url, 'http://x');
    const got = await media(u.searchParams.get('src') || '');
    if (!got.ok) { res.writeHead(got.code, { 'content-type': 'text/plain' }).end(got.text); return; }
    sendMedia(req, res, got);
  });
  await new Promise((r) => srv.listen(0, '127.0.0.1', r));
  return { base: `http://127.0.0.1:${srv.address().port}`, close: () => new Promise((r) => srv.close(r)) };
};
const get = (base, token, headers = {}) => fetch(`${base}/pr-media?src=${encodeURIComponent(token)}`, { headers });
const file = (rel, o = {}) => b64({ ws: 'plane', k: 'file', rel, product: 'widget', branch: 'feat-x', number: 7, ...o });
const git = (path, head = HEAD) => b64({ ws: 'plane', k: 'git', repo: 'widget', head, path });

test('a shot of the PR is served as its own type, whole and by range', async (t) => {
  const f = await fixture(); t.after(() => rm(f.dir, { recursive: true, force: true }));
  const m = pulls(f.workspace);
  const s = await serve(m.media); t.after(s.close);
  const whole = await get(s.base, file('.cel/solo/widget/feat-x.shots/before.png'));
  assert.equal(whole.status, 200);
  assert.equal(whole.headers.get('content-type'), 'image/png');
  assert.equal((await whole.arrayBuffer()).byteLength, 100);
  const head = await get(s.base, file('.cel/solo/widget/feat-x.shots/before.png'), { range: 'bytes=0-9' });
  assert.equal(head.status, 206);
  assert.equal(head.headers.get('content-range'), 'bytes 0-9/100');
  assert.deepEqual([...new Uint8Array(await head.arrayBuffer())], [...Array(10).keys()]);
  const suffix = await get(s.base, file('.cel/solo/widget/feat-x.shots/before.png'), { range: 'bytes=-5' });
  assert.equal(suffix.status, 206);
  assert.deepEqual([...new Uint8Array(await suffix.arrayBuffer())], [95, 96, 97, 98, 99]);
  const beyond = await get(s.base, file('.cel/solo/widget/feat-x.shots/before.png'), { range: 'bytes=200-' });
  assert.equal(beyond.status, 416);
  assert.equal(beyond.headers.get('content-range'), 'bytes */100');
});

test('a path that leaves the shots folder is not served: dot-dot, absolute and percent-encoded names', async (t) => {
  const f = await fixture(); t.after(() => rm(f.dir, { recursive: true, force: true }));
  const m = pulls(f.workspace);
  const s = await serve(m.media); t.after(s.close);
  for (const rel of ['.cel/solo/widget/feat-x.shots/../../../../outside/secret.png', '/etc/hostname', '.cel/solo/widget/feat-x.shots/%2e%2e%2fsecret.png']) {
    assert.equal((await get(s.base, file(rel))).status, 404, rel);
  }
});

test('a symlink to a file outside the workspace is not served, even inside the shots folder', async (t) => {
  const f = await fixture(); t.after(() => rm(f.dir, { recursive: true, force: true }));
  const m = pulls(f.workspace);
  const s = await serve(m.media); t.after(s.close);
  assert.equal((await get(s.base, file('.cel/solo/widget/feat-x.shots/link.png'))).status, 404);
});

test('a shots folder that is a symlink to a folder outside the workspace is not served', async (t) => {
  const f = await fixture(); t.after(() => rm(f.dir, { recursive: true, force: true }));
  const m = pulls(f.workspace);
  const s = await serve(m.media); t.after(s.close);
  const token = file('.cel/solo/widget/evil.shots/secret.png', { branch: 'evil' });
  assert.equal((await get(s.base, token)).status, 404);
});

test('a token whose PR does not list the file is not served: only the shots that PR lists now are', async (t) => {
  const f = await fixture(); t.after(() => rm(f.dir, { recursive: true, force: true }));
  const m = pulls(f.workspace);
  const s = await serve(m.media); t.after(s.close);
  assert.equal((await get(s.base, file('.cel/reviews/pr-7/qa-focus.shots/qa.png', { number: 7, branch: 'feat-x' }))).status, 200);
  assert.equal((await get(s.base, file('.cel/reviews/pr-7/qa-focus.shots/qa.png', { number: 8 }))).status, 404);
});

test('a file over the cap is not served, and a non-picture is not served', async (t) => {
  const f = await fixture(); t.after(() => rm(f.dir, { recursive: true, force: true }));
  const m = pulls(f.workspace);
  const s = await serve(m.media); t.after(s.close);
  assert.equal((await get(s.base, file('.cel/solo/widget/feat-x.shots/big.png'))).status, 404);
  assert.equal((await get(s.base, file('.cel/solo/widget/feat-x.shots/notes.txt'))).status, 404);
});

test('a git picture is served only when a diffmedia record names it at that head; a head that is not 40 hex is refused', async (t) => {
  const f = await fixture(); t.after(() => rm(f.dir, { recursive: true, force: true }));
  const m = pulls(f.workspace);
  const s = await serve(m.media); t.after(s.close);
  const named = await get(s.base, git('docs/shot.png', f.head));
  assert.equal(named.status, 200);
  assert.equal(await named.text(), 'git picture');
  assert.equal((await get(s.base, git('docs/other.png', f.head))).status, 404);
  assert.equal((await get(s.base, git('docs/shot.png', 'abc'))).status, 400);
});

test('a visual the feed hands out is served, and one the feed did not hand out is not', async (t) => {
  const f = await fixture(); t.after(() => rm(f.dir, { recursive: true, force: true }));
  const home = { prs: [{ ws: 'plane', repo: 'widget', number: 7, title: 'Seven', url: 'x', branch: 'feat-x', head: f.head,
    review: 'APPROVED', mergeable: 'MERGEABLE', isDraft: false, checks: 'green', product: 'widget' }], unavailable: [], loading: [] };
  const m = pulls(f.workspace, { homeOf: async () => home });
  const s = await serve(m.media); t.after(s.close);
  const feed = await m.feed([f.workspace]);
  const visual = feed.prs[0].visuals.find((v) => v.name === 'before.png');
  assert.ok(visual, 'the feed names before.png');
  assert.equal((await get(s.base, visual.src.replace('/api/v2/pr-media?src=', ''))).status, 200);
  assert.equal((await get(s.base, file('.cel/solo/widget/feat-x.shots/not-listed.png'))).status, 404);
});

test('a PR with no body summary and no explanation shows the first sentence of its body, with markdown stripped', async (t) => {
  const f = await fixture(); t.after(() => rm(f.dir, { recursive: true, force: true }));
  const home = { prs: [{ ws: 'plane', repo: 'widget', number: 7, title: 'Seven', url: 'x', branch: 'feat-x', head: f.head,
    review: 'APPROVED', mergeable: 'MERGEABLE', isDraft: false, checks: 'green', product: 'widget',
    summary: summaryOf('**Sign-in reopens the last workspace.** More detail follows.') }], unavailable: [], loading: [] };
  const feed = await pulls(f.workspace, { homeOf: async () => home }).feed([f.workspace]);
  assert.equal(feed.prs[0].summary, 'Sign-in reopens the last workspace.');
});

test('summaryOf takes the first sentence of the first paragraph, drops markdown, and caps at 160 characters', () => {
  assert.equal(summaryOf('## Why\n\nFix the `login` race in [auth](https://x/y). Then more.'), 'Fix the login race in auth.');
  assert.equal(summaryOf('![shot](x.png)\n\n- a list item sentence without a stop'), 'a list item sentence without a stop');
  assert.equal(summaryOf('   \n\n'), null);
  assert.equal(summaryOf(null), null);
  const long = summaryOf(`${'word '.repeat(80)}.`);
  assert.ok(long.length <= 161 && long.endsWith('…'), long);
});

test('the forge reads a Forgejo PR\'s checks at its head from cel, and an answer for another head is no answer', async (t) => {
  const dir = await mkdtemp(join(tmpdir(), 'cel-checks-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const stub = join(dir, 'cel');
  await writeFile(stub, `#!/bin/sh
if [ "$1 $2" = "pr checks" ]; then
  case "$3" in
    widget#1) printf '%s' '{"head_sha":"${'b'.repeat(40)}","checks":[{"name":"ci","status":"completed","conclusion":"success"},{"name":"lint","status":"in_progress","conclusion":null}]}' ;;
    widget#2) printf '%s' '{"head_sha":"${'c'.repeat(40)}","checks":[{"name":"ci","status":"completed","conclusion":"failure"}]}' ;;
    widget#3) printf '%s' '{"head_sha":"${'d'.repeat(40)}","checks":[]}' ;;
  esac
  exit 0
fi
exit 1
`);
  await chmod(stub, 0o755);
  const forge = createForge({ CEL_ROOT: root, cel: () => stub });
  const ws = { name: 'plane', path: dir };
  const pending = await forge.prChecks(ws, 'widget', 1, 'b'.repeat(40));
  assert.equal(checksOf(pending), 'pending');
  assert.equal(checksOf(await forge.prChecks(ws, 'widget', 2, 'c'.repeat(40))), 'failing');
  assert.equal(checksOf(await forge.prChecks(ws, 'widget', 3, 'd'.repeat(40))), 'none');
  assert.equal(await forge.prChecks(ws, 'widget', 1, 'e'.repeat(40)), null, 'the answer is for another head');
});

test('a shots folder that is linked is neither listed on a card nor served; a link inside a real folder is not listed either', async (t) => {
  const f = await fixture(); t.after(() => rm(f.dir, { recursive: true, force: true }));
  const home = { prs: [
    { ws: 'plane', repo: 'widget', number: 7, title: 'Linked', url: 'x', branch: 'evil', head: f.head, review: 'APPROVED', mergeable: 'MERGEABLE', draft: false, checks: 'green', product: 'widget' },
    { ws: 'plane', repo: 'widget', number: 8, title: 'Real', url: 'x', branch: 'feat-x', head: f.head, review: 'APPROVED', mergeable: 'MERGEABLE', draft: false, checks: 'green', product: 'widget' },
  ], unavailable: [], loading: [] };
  const m = pulls(f.workspace, { homeOf: async () => home });
  const s = await serve(m.media); t.after(s.close);
  const feed = await m.feed([f.workspace]);
  const linked = feed.prs.find((p) => p.title === 'Linked');
  const linkedNames = linked.visuals.map((v) => v.name);
  assert.ok(linkedNames.includes('qa.png'), 'the PR\'s own QA shot lists');
  assert.ok(!linkedNames.includes('secret.png') && !linkedNames.includes('link.png'), 'the linked folder lists nothing');
  assert.ok(linkedNames.includes('shot.png'), 'the picture its diffmedia record names at the head lists, with no call at that head');
  const real = feed.prs.find((p) => p.title === 'Real');
  assert.equal(real.visuals.some((v) => v.name === 'link.png'), false, 'a linked file in a real folder is not listed');
  assert.ok(real.visuals.some((v) => v.name === 'before.png'));
});

test('a checkpoint file that cannot be read makes that workspace\'s records unknown, and the feed still answers', async (t) => {
  const f = await fixture(); t.after(() => rm(f.dir, { recursive: true, force: true }));
  // a folder named like a record: reading it fails, which is not a missing file
  await mkdir(join(f.ws, '.cel', 'checkpoint', 'broken.jsonl'), { recursive: true });
  const home = { prs: [{ ws: 'plane', repo: 'widget', number: 7, title: 'Seven', url: 'x', branch: 'feat-x', head: f.head,
    review: 'APPROVED', mergeable: 'MERGEABLE', draft: false, checks: 'green', product: 'widget' }], unavailable: [], loading: [] };
  const m = pulls(f.workspace, { homeOf: async () => home });
  const feed = await m.feed([f.workspace]);
  assert.equal(feed.prs.length, 1);
  assert.ok(feed.prs[0].visuals.some((v) => v.name === 'before.png'), 'the shots still list');
});

test('a Forgejo open PR keeps its body, so its summary can be cut from it', async (t) => {
  const dir = await mkdtemp(join(tmpdir(), 'cel-fj-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const stub = join(dir, 'cel');
  await writeFile(stub, `#!/bin/sh
if [ "$1 $2" = "pr list" ]; then
  printf '%s' '[{"number":5,"title":"Five","body":"**Five does it.** Detail.","url":"u","head_ref":"b","head_sha":"${'f'.repeat(40)}","mergeable":"clean","draft":false,"state":"open"}]'
  exit 0
fi
exit 1
`);
  await chmod(stub, 0o755);
  const forge = createForge({ CEL_ROOT: root, cel: () => stub });
  const got = await forge.openPrs({ name: 'plane', path: dir }, { name: 'widget' }, { forge: 'forgejo' }, 'number');
  assert.equal(got.rows[0].body, '**Five does it.** Detail.');
  assert.equal(summaryOf(got.rows[0].body), 'Five does it.');
});

test('a client that aborts a streamed visual leaves no descriptor open on the file', async (t) => {
  const f = await fixture(); t.after(() => rm(f.dir, { recursive: true, force: true }));
  const big = join(f.ws, '.cel', 'solo', 'widget', 'feat-x.shots', 'stream.webm');
  await writeFile(big, Buffer.alloc(8 * 1024 * 1024, 7));
  const m = pulls(f.workspace);
  const s = await serve(m.media); t.after(s.close);
  const token = file('.cel/solo/widget/feat-x.shots/stream.webm');
  const real = realpathSync(big);
  const open = () => readdirSync('/proc/self/fd').filter((fd) => {
    try { return realpathSync(join('/proc/self/fd', fd)) === real; } catch { return false; }
  }).length;
  for (let i = 0; i < 20; i++) {
    const ac = new AbortController();
    const res = await fetch(`${s.base}/pr-media?src=${encodeURIComponent(token)}`, { signal: ac.signal });
    assert.equal(res.status, 200);
    const reader = res.body.getReader();
    await reader.read();
    ac.abort();
    await reader.cancel().catch(() => {});
  }
  await sleep(300);
  assert.equal(open(), 0, 'every aborted read closed its descriptor');
});

test('a visual over the cap is flagged too large in the feed, with its size, so the card can say so instead of drawing a broken player', async (t) => {
  const f = await fixture(); t.after(() => rm(f.dir, { recursive: true, force: true }));
  const home = { prs: [{ ws: 'plane', repo: 'widget', number: 7, title: 'Seven', url: 'x', branch: 'feat-x', head: f.head,
    review: 'APPROVED', mergeable: 'MERGEABLE', draft: false, checks: 'green', product: 'widget' }], unavailable: [], loading: [] };
  const feed = await pulls(f.workspace, { homeOf: async () => home }).feed([f.workspace]);
  const big = feed.prs[0].visuals.find((v) => v.name === 'big.png');
  assert.ok(big, 'the big shot is listed');
  assert.equal(big.too_large, true);
  assert.ok(big.size > CAP, `size ${big.size} is over the cap`);
  const small = feed.prs[0].visuals.find((v) => v.name === 'before.png');
  assert.equal(small.too_large, false);
  assert.equal(small.size, 100);
});
