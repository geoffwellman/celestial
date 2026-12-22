// The Pull requests screen's visuals and checks (tools/dash/pulls.mjs, forge.mjs): real files, real symlinks, a real git
// repo and a real HTTP server; the only stand-in is a `cel` stub for the forge's checks read.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { execFileSync } from 'node:child_process';
import { chmod, mkdir, mkdtemp, readFile, rm, symlink, truncate, utimes, writeFile } from 'node:fs/promises';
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
  await mkdir(join(cel, 'reviews', 'pr-7', 'qa-review-6-widget-focus.shots'), { recursive: true });
  await mkdir(join(cel, 'reviews', 'pr-7', 'qa-auto-other.shots'), { recursive: true });
  await writeFile(join(cel, 'reviews', 'pr-7', 'qa-auto-other.shots', 'other.png'), 'other');
  await mkdir(outside);
  await writeFile(join(shots, 'before.png'), Buffer.from(Array.from({ length: 100 }, (_, i) => i)));
  await writeFile(join(shots, 'after.png'), 'after');
  await writeFile(join(shots, 'clip.webm'), 'clip');
  await writeFile(join(shots, 'notes.txt'), 'not a picture');
  await writeFile(join(cel, 'reviews', 'pr-7', 'qa-review-6-widget-focus.shots', 'qa.png'), 'qa of seven');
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
  return { dir, ws, head, workspace: { name: 'plane', path: ws, repos: [], products: [{ name: 'widget', repos: ['widget'] }] } };
};

// the pulls module as the dashboard builds it, with its feed reads answered by nothing: media needs only the workspaces
const pulls = (workspace, extra = {}) => createPulls({
  workspaces: async () => [workspace],
  homeOf: async () => null, checkpointOf: async () => null, backlogOf: async () => null, withheldPr: async () => false, ...extra,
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
const file = (rel, o = {}) => b64({ ws: 'plane', k: 'file', rel, repo: 'widget', product: 'widget', branch: 'feat-x', number: 7, ...o });
const git = (path, head = HEAD) => b64({ ws: 'plane', k: 'git', repo: 'widget', head, path });

test('solo pictures belong to one repo even when both repos use the same branch', async (t) => {
  const f = await fixture(); t.after(() => rm(f.dir, { recursive: true, force: true }));
  const repos = ['widget', 'other'];
  f.workspace.products = [{ name: 'widget', repos }];
  f.workspace.repos = repos.map(name => ({ name }));
  const prs = repos.map((repo, i) => ({ ws: 'plane', product: 'widget', repo, number: 30 + i, branch: 'feat-x', head: f.head, title: repo, url: 'x' }));
  for (const repo of repos) {
    const folder = join(f.ws, '.cel', 'solo', 'widget', 'feat-x.shots', repo);
    await mkdir(folder);
    await writeFile(join(folder, 'same.png'), repo);
  }
  const p = pulls(f.workspace, { homeOf: async () => ({ prs, unavailable: [], loading: [] }) });
  const s = await serve(p.media); t.after(s.close);
  const cards = (await p.feed([f.workspace])).prs;
  assert.equal(cards.length, 2);
  const risk = await p.visualsAt(prs);
  for (const [i, repo] of repos.entries()) {
    for (const pictures of [cards.find(c => c.repo === repo).visuals, risk[i]]) {
      assert.deepEqual(pictures.map(v => v.name), ['same.png']);
      const src = new URL(pictures[0].src, s.base).searchParams.get('src');
      assert.equal(await (await get(s.base, src)).text(), repo);
      const forged = { ...JSON.parse(Buffer.from(src, 'base64url')), repo: repos[1 - i] };
      assert.equal((await get(s.base, b64(forged))).status, 404);
    }
  }
  const legacy = file('.cel/solo/widget/feat-x.shots/before.png');
  assert.equal((await get(s.base, legacy)).status, 404);
  f.workspace.products = [];
  assert.equal((await get(s.base, legacy)).status, 404, 'no guessing when configuration is unavailable');
  f.workspace.products = [{ name: 'widget', repos: ['widget'] }];
  assert.equal((await get(s.base, file('.cel/solo/widget/feat-x.shots/before.png', { repo: 'other' }))).status, 404);
  assert.equal((await get(s.base, legacy)).status, 200);
  assert.ok((await p.visualsAt([prs[0]]))[0].some(v => v.name === 'before.png'));
});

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
  const qa = '.cel/reviews/pr-7/qa-review-6-widget-focus.shots/qa.png';
  assert.equal((await get(s.base, file(qa))).status, 200);
  assert.equal((await get(s.base, file(qa, { number: 8 }))).status, 404);
  assert.equal((await get(s.base, file(qa, { repo: 'other' }))).status, 404);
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

test('reviewer QA is bound to its full head on PRs and risk calls, with unstamped legacy pictures last', async (t) => {
  const f = await fixture(); t.after(() => rm(f.dir, { recursive: true, force: true }));
  const pr = { ws: 'plane', repo: 'widget', product: 'widget', number: 7, branch: 'feat-x', head: f.head };
  const m = pulls(f.workspace, { homeOf: async () => ({ prs: [pr], unavailable: [], loading: [] }) });
  const s = await serve(m.media); t.after(s.close);
  const root = join(f.ws, '.cel/reviews/pr-7');
  const folder = join(root, 'qa-review-6-widget-focus.shots');
  const old = f.head.slice(0, 12) + '0'.repeat(28);
  const put = async (dir, name) => { await mkdir(dir, { recursive: true }); await writeFile(join(dir, name), name); };
  await put(join(folder, old), 'old-after.png');
  await put(join(root, 'qa-builder-widget.shots'), `01-${pr.head}.png`);
  const cards = async () => (await m.feed([f.workspace])).prs[0].visuals;
  for (const list of [await cards(), ...(await m.visualsAt([pr]))]) {
    assert.equal(list[0].source, 'builder');
    assert.deepEqual(list.slice(-2).map((v) => [v.name, v.headStatus, v.head]), [
      ['old-after.png', 'older', old], ['qa.png', 'unknown', null],
    ]);
  }
  await put(join(folder, pr.head), 'new.png');
  await symlink(join(folder, pr.head), join(folder, 'e'.repeat(40)));
  const current = await cards();
  assert.equal(current[0].source, 'reviewer');
  assert.equal(current.filter((v) => v.name === 'new.png').length, 1, 'no symlinked head folders');
  const token = current[0].src.split('src=')[1];
  await put(join(root, 'qa-auto-widget.shots'), `home-after-${pr.head.slice(0, 12)}.png`);
  for (const list of [await cards(), ...(await m.visualsAt([pr]))]) {
    assert.deepEqual(list.slice(0, 3).map((v) => v.source), ['recording', 'reviewer', 'builder']);
    assert.equal(list[1].head, pr.head);
    assert.equal(list[1].headStatus, 'current');
    for (const v of list.filter((x) => x.source === 'reviewer')) {
      assert.equal((await get(s.base, v.src.split('src=')[1])).status, 200);
    }
  }
  const [superseded] = await m.visualsAt([{ ...pr, head: old, currentHead: pr.head }]);
  assert.ok(!superseded.some((v) => v.name === 'new.png' || v.headStatus === 'current'));
  assert.equal(superseded.find((v) => v.name === 'old-after.png')?.headStatus, 'older');
  pr.head = 'f'.repeat(40);
  const history = (await cards()).find((v) => v.name === 'new.png');
  assert.equal(history?.headStatus, 'older');
  assert.equal((await get(s.base, token)).status, 404, 'a previously current media URL is retired');
  assert.equal((await get(s.base, history.src.split('src=')[1])).status, 200);
});

test('builder shots belong to one repo, PR and full head on both cards; a current recording leads', async (t) => {
  const f = await fixture(); t.after(() => rm(f.dir, { recursive: true, force: true }));
  const pr = { ws: 'plane', repo: 'widget', product: 'widget', number: 7, branch: 'feat-x', head: f.head };
  const home = { prs: [pr], unavailable: [], loading: [] };
  const m = pulls(f.workspace, { homeOf: async () => home });
  const s = await serve(m.media); t.after(s.close);
  const dir = join(f.ws, '.cel/reviews/pr-7');
  const builder = join(dir, 'qa-builder-widget.shots');
  await mkdir(builder);
  const name = `01-${f.head}.png`;
  await writeFile(join(builder, name), 'builder');
  const cards = async () => (await m.feed([f.workspace])).prs[0].visuals;
  const [v] = await cards();
  assert.equal(v.source, 'builder');
  const token = v.src.split('src=')[1];
  assert.equal(await (await get(s.base, token)).text(), 'builder');
  const other = `${f.head.slice(0, 12)}${'0'.repeat(28)}`;
  const [risk, moved, repo, num] = await m.visualsAt([pr, { ...pr, head: other }, { ...pr, repo: 'widget-ui' }, { ...pr, number: 8 }]);
  assert.deepEqual(risk[0], v);
  // a moved head's builder shot is a picture of another head: older, never current; another repo or PR never shows it (b159)
  assert.deepEqual(moved.filter((x) => x.source === 'builder').map((x) => [x.head, x.headStatus]), [[f.head, 'older']]);
  for (const list of [repo, num]) assert.ok(!list.some((x) => x.source === 'builder'));
  const qa = join(dir, 'qa-auto-widget.shots');
  await mkdir(qa);
  const after = `home-after-${f.head.slice(0, 12)}.png`;
  await writeFile(join(qa, after), 'recorded');
  assert.equal((await cards())[0].name, after);
  const [oldCall] = await m.visualsAt([{ ...pr, currentHead: 'f'.repeat(40) }]);
  assert.ok(!oldCall.some((x) => x.headStatus === 'current'), 'a superseded call never shows the current head as current');
  assert.ok(oldCall.some((x) => x.source === 'builder' && x.headStatus === 'older'), 'its own head\'s builder shot is shown as older');
  assert.equal((await get(s.base, token)).status, 404);
  pr.head = 'f'.repeat(40);
  assert.ok(!(await cards()).some((x) => x.source === 'builder' && x.headStatus === 'current'));
  assert.equal((await cards()).find((x) => x.name === after)?.headStatus, 'older', 'the old head\'s recording is kept, marked older');
  assert.equal((await get(s.base, token)).status, 404);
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

test('a Forgejo head whose checks have all finished is not asked again for half an hour; one still running is asked after 30 s', async (t) => {
  const dir = await mkdtemp(join(tmpdir(), 'cel-checks-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const stub = join(dir, 'cel');
  await writeFile(stub, `#!/bin/sh
echo "$3" >> "${dir}/asked"
case "$3" in
  widget#1) printf '%s' '{"head_sha":"${'b'.repeat(40)}","checks":[{"name":"ci","status":"in_progress","conclusion":null}]}' ;;
  widget#2) printf '%s' '{"head_sha":"${'c'.repeat(40)}","checks":[{"name":"ci","status":"completed","conclusion":"success"}]}' ;;
  widget#3) printf '%s' '{"head_sha":"${'d'.repeat(40)}","checks":[]}' ;;
esac
`);
  await chmod(stub, 0o755);
  t.mock.timers.enable({ apis: ['Date'], now: Date.now() });
  const forge = createForge({ CEL_ROOT: root, cel: () => stub });
  const ws = { name: 'plane', path: dir };
  const asked = async () => (await readFile(join(dir, 'asked'), 'utf8')).trim().split('\n');
  assert.equal(checksOf(await forge.prChecks(ws, 'widget', 1, 'b'.repeat(40))), 'pending');
  assert.equal(checksOf(await forge.prChecks(ws, 'widget', 2, 'c'.repeat(40))), 'green');
  assert.equal(checksOf(await forge.prChecks(ws, 'widget', 3, 'd'.repeat(40))), 'none');
  t.mock.timers.tick(60000);
  assert.equal(checksOf(await forge.prChecks(ws, 'widget', 1, 'b'.repeat(40))), 'pending');
  assert.equal(checksOf(await forge.prChecks(ws, 'widget', 2, 'c'.repeat(40))), 'green');
  await forge.prChecks(ws, 'widget', 3, 'd'.repeat(40));
  assert.deepEqual(await asked(), ['widget#1', 'widget#2', 'widget#3', 'widget#1', 'widget#3'],
    'the finished head is kept; the running one, and one with no checks yet, are asked again');
  t.mock.timers.tick(1800000);
  await forge.prChecks(ws, 'widget', 2, 'c'.repeat(40));
  assert.deepEqual((await asked()).slice(-1), ['widget#2'], 'after half an hour the finished head is asked again');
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
  assert.ok(!linkedNames.includes('other.png'));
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

// The forge's dated reads (forge.mjs mergedPrs, closedPrs) against stubs that answer as the forges do. The gh stub models
// GitHub's PR search (state, merged: and closed: day ranges, is:unmerged, --limit); the cel stub answers Forgejo's pr list
// with every PR in the state, merged ones included, as cel does. ws_gh runs the gh stub only under this checkout's suite.
const DAY_MS = 86400e3;
const agoIso = (days) => new Date(Date.now() - days * DAY_MS).toISOString();
const calendarDay = (iso) => iso.slice(0, 10);
const prRecord = (number, over) => ({ number, createdAt: agoIso(90), mergedAt: null, closedAt: null, ...over });
const closedUnmerged = (number, days) => prRecord(number, { closedAt: agoIso(days) });
const mergedPr = (number, days) => prRecord(number, { mergedAt: agoIso(days), closedAt: agoIso(days) });
const GH_STUB = [
  `#!${process.execPath}`,
  "const fs = require('node:fs');",
  "const args = process.argv.slice(2);",
  "fs.appendFileSync(process.env.STUB_LOG, JSON.stringify(args) + '\\n');",
  "const prs = JSON.parse(fs.readFileSync(process.env.STUB_PRS, 'utf8'));",
  "const opt = (k) => { const i = args.indexOf(k); return i < 0 ? '' : args[i + 1]; };",
  "const day = (iso) => (iso || '').slice(0, 10);",
  "const inRange = (d, q) => (q.startsWith('>=') ? d >= q.slice(2) : d >= q.split('..')[0] && d <= q.split('..')[1]);",
  "const state = opt('--state');",
  "let rows = prs.filter((p) => (state === 'merged' ? !!p.mergedAt : !!p.closedAt));",
  "for (const tok of opt('--search').split(' ')) {",
  "  if (tok === 'is:unmerged') rows = rows.filter((p) => !p.mergedAt);",
  "  else if (tok.startsWith('closed:')) rows = rows.filter((p) => inRange(day(p.closedAt), tok.slice(7)));",
  "  else if (tok.startsWith('merged:')) rows = rows.filter((p) => inRange(day(p.mergedAt), tok.slice(7)));",
  "}",
  "const key = (p) => (state === 'merged' ? p.mergedAt : p.closedAt);",
  "rows.sort((a, b) => key(b).localeCompare(key(a)));",
  "rows = rows.slice(0, Number(opt('--limit'))).map((p) => ({ number: p.number, title: 'pr ' + p.number, url: 'https://example.invalid/o/widget/pull/' + p.number, headRefName: 'b' + p.number, headRefOid: 'f'.repeat(40), body: '', createdAt: p.createdAt, mergedAt: p.mergedAt, closedAt: p.closedAt }));",
  "process.stdout.write(JSON.stringify(rows));",
].join('\n') + '\n';
const CEL_STUB = [
  `#!${process.execPath}`,
  "const fs = require('node:fs');",
  "const args = process.argv.slice(2);",
  "const prs = JSON.parse(fs.readFileSync(process.env.STUB_PRS, 'utf8'));",
  "if (args[0] !== 'pr' || args[1] !== 'list') process.exit(1);",
  "const state = args[3];",
  "const rows = prs.filter((p) => (state === 'merged' ? !!p.mergedAt : !!p.closedAt && (state !== 'unmerged' || !p.mergedAt))).slice(0, Number(args[args.indexOf('--limit') + 1])).map((p) => ({ number: p.number, title: 'pr ' + p.number, state: p.mergedAt ? 'merged' : 'closed', url: 'https://forge.example.invalid/o/widget/pulls/' + p.number, head_ref: 'b' + p.number, head_sha: 'e'.repeat(40), body: '', mergeable: 'clean', draft: false, created_at: p.createdAt, updated_at: p.closedAt, merged_at: p.mergedAt, closed_at: p.closedAt }));",
  "process.stdout.write(JSON.stringify(rows));",
].join('\n') + '\n';
// a workspace whose PATH carries the stub gh and cel, and the forge built after that PATH is set (it picks up the gh)
const datedForge = async (t, prs) => {
  const dir = await mkdtemp(join(tmpdir(), 'cel-dated-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  for (const [name, body] of [['gh', GH_STUB], ['cel', CEL_STUB]]) {
    await writeFile(join(dir, name), body);
    await chmod(join(dir, name), 0o755);
  }
  await writeFile(join(dir, 'prs.json'), JSON.stringify(prs));
  const saved = { PATH: process.env.PATH, STUB_PRS: process.env.STUB_PRS, STUB_LOG: process.env.STUB_LOG };
  Object.assign(process.env, { PATH: `${dir}:${saved.PATH}`, STUB_PRS: join(dir, 'prs.json'), STUB_LOG: join(dir, 'gh.log') });
  t.after(() => { for (const [k, v] of Object.entries(saved)) { if (v === undefined) delete process.env[k]; else process.env[k] = v; } });
  return {
    ws: { name: 'plane', path: dir },
    forge: createForge({ CEL_ROOT: root, cel: () => join(dir, 'cel') }),
    ghCalls: async () => (await readFile(join(dir, 'gh.log'), 'utf8').catch(() => '')).split('\n').filter(Boolean).map((l) => JSON.parse(l)),
  };
};

test('a closed list asks GitHub for the PRs closed without merging, pages past 1000 by closed day, and returns every one in the window', async (t) => {
  const prs = [
    ...Array.from({ length: 1003 }, (_, i) => closedUnmerged(i + 1, 1 + i / 24)),
    mergedPr(6001, 3), mergedPr(6002, 5),
    closedUnmerged(7001, 90),
  ];
  const d = await datedForge(t, prs);
  const start = agoIso(60);
  const got = await d.forge.closedPrs(d.ws, { name: 'widget', slug: 'o/widget' }, { forge: 'github', user: '' }, Date.parse(start));
  assert.deepEqual(got.rows.map((p) => p.number).sort((a, b) => a - b), Array.from({ length: 1003 }, (_, i) => i + 1));
  assert.equal(got.rows.find((p) => p.number === 1).closedAt, prs[0].closedAt, 'each row keeps its own closed time');
  const calls = await d.ghCalls();
  assert.equal(calls.length, 2, 'a full first page is followed by the page ending at its oldest closed day');
  assert.ok(calls.every((c) => c[c.indexOf('--state') + 1] === 'closed'));
  assert.equal(calls[0][calls[0].indexOf('--search') + 1], `is:unmerged closed:>=${calendarDay(start)}`);
  assert.match(calls[1][calls[1].indexOf('--search') + 1], new RegExp(`^is:unmerged closed:${calendarDay(start)}\\.\\.\\d{4}-\\d{2}-\\d{2}$`));
});

test('a merged list asks GitHub for PRs merged in the window; a PR closed without merging is not among them', async (t) => {
  const prs = [mergedPr(6001, 3), mergedPr(6002, 20), mergedPr(6003, 90), closedUnmerged(1, 2)];
  const d = await datedForge(t, prs);
  const start = agoIso(60);
  const got = await d.forge.mergedPrs(d.ws, { name: 'widget', slug: 'o/widget' }, { forge: 'github', user: '' }, Date.parse(start));
  assert.deepEqual(got.rows.map((p) => p.number).sort((a, b) => a - b), [6001, 6002]);
  assert.equal(got.rows.find((p) => p.number === 6001).mergedAt, prs[0].mergedAt);
  const calls = await d.ghCalls();
  assert.equal(calls.length, 1);
  assert.equal(calls[0][calls[0].indexOf('--state') + 1], 'merged');
  assert.equal(calls[0][calls[0].indexOf('--search') + 1], `merged:>=${calendarDay(start)}`);
});

test('Forgejo: 1200 merges do not hide five older closed PRs', async (t) => {
  const d = await datedForge(t, [...Array.from({ length: 1200 }, (_, i) => mergedPr(i + 6, 1)), ...[1,2,3,4,5].map(n => closedUnmerged(n, 2))]);
  const got = await d.forge.closedPrs(d.ws, { name: 'widget' }, { forge: 'forgejo' }, Date.parse(agoIso(30)));
  assert.deepEqual(got.rows.map(p => p.number), [1,2,3,4,5]);
});

test('a Forgejo closed list drops the merged PRs and those closed before the window, and keeps each closed time; the merged list keeps merged times', async (t) => {
  const prs = [closedUnmerged(1, 2), mergedPr(6001, 3), closedUnmerged(7001, 90)];
  const d = await datedForge(t, prs);
  const since = Date.parse(agoIso(30));
  const closed = await d.forge.closedPrs(d.ws, { name: 'widget' }, { forge: 'forgejo' }, since);
  assert.deepEqual(closed.rows.map((p) => p.number), [1]);
  assert.equal(closed.rows[0].closedAt, prs[0].closedAt);
  assert.equal(closed.rows[0].mergedAt, null);
  const merged = await d.forge.mergedPrs(d.ws, { name: 'widget' }, { forge: 'forgejo' }, since);
  assert.deepEqual(merged.rows.map((p) => p.number), [6001]);
  assert.equal(merged.rows[0].mergedAt, prs[1].mergedAt);
});

test('a merged or closed card lists only the shots kept before its PR ended, and an open card still lists every shot', async (t) => {
  const f = await fixture(); t.after(() => rm(f.dir, { recursive: true, force: true }));
  const before = new Date(Date.now() - 3 * DAY_MS);
  await utimes(join(f.ws, '.cel', 'solo', 'widget', 'feat-x.shots', 'before.png'), before, before);
  const ended = agoIso(2);
  const pr = { ws: 'plane', repo: 'widget', number: 7, title: 'Seven', url: 'x', headRefName: 'feat-x', headRefOid: f.head, summary: null, createdAt: agoIso(9), mergedAt: ended, closedAt: ended };
  const products = [{ ws: 'plane', name: 'widget', repos: ['widget'] }];
  const merged = await pulls(f.workspace, { homeOf: async () => ({ prs: [], products, unavailable: [], loading: [] }), listedOf: async () => ({ list: [pr], access: [], unavailable: [], reading: [] }) }).feed([f.workspace], { state: 'merged', days: 30 });
  assert.deepEqual(merged.prs[0].visuals.map((v) => v.name).sort(), ['before.png', 'shot.png'], 'the shot kept before it ended, and the picture its diffmedia record names at its head');
  const home = { prs: [{ ws: 'plane', repo: 'widget', number: 7, title: 'Seven', url: 'x', branch: 'feat-x', head: f.head, review: 'APPROVED', mergeable: 'MERGEABLE', draft: false, checks: 'green', product: 'widget' }], unavailable: [], loading: [] };
  const open = await pulls(f.workspace, { homeOf: async () => home }).feed([f.workspace]);
  assert.ok(open.prs[0].visuals.some((v) => v.name === 'after.png'), 'an open PR still lists every shot in its folder');
});

test('a merged card takes its summary from the list it is given, which the cached list carries as a summary, not a body', async (t) => {
  const f = await fixture(); t.after(() => rm(f.dir, { recursive: true, force: true }));
  const ended = agoIso(2);
  const pr = { ws: 'plane', repo: 'widget', number: 7, title: 'Seven', url: 'x', headRefName: 'feat-x', headRefOid: f.head, summary: 'Cuts the list cache to summaries.', createdAt: agoIso(9), mergedAt: ended, closedAt: ended };
  const merged = await pulls(f.workspace, { listedOf: async () => ({ list: [pr], access: [], unavailable: [], reading: [] }) }).feed([f.workspace], { state: 'merged', days: 30 });
  assert.equal(merged.prs[0].summary, 'Cuts the list cache to summaries.');
});
