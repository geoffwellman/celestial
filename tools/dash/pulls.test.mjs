// The risk calls' pictures (pulls.mjs visualsAt): a call whose PR adds an image gets a token /api/v2/pr-media serves, and a
// path the PR's diffmedia record does not name is refused. Run: node --test tools/dash/pulls.test.mjs
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createPulls } from './pulls.mjs';

const enc = (o) => Buffer.from(JSON.stringify(o)).toString('base64url');
const PNG = Buffer.from('89504e470d0a1a0a', 'hex');

const fixture = () => {
  const root = mkdtempSync(join(tmpdir(), 'risk-media-'));
  const repo = join(root, 'repos', 'widget');
  mkdirSync(join(repo, 'docs'), { recursive: true });
  writeFileSync(join(repo, 'docs', 'shot.png'), PNG);
  writeFileSync(join(repo, 'docs', 'other.png'), PNG);
  const git = (...a) => execFileSync('git', ['-C', repo, ...a], { stdio: 'pipe' }).toString().trim();
  git('init', '-q');
  git('-c', 'user.name=t', '-c', 'user.email=t@t', 'add', '.');
  git('-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-q', '-m', 'add');
  const head = git('rev-parse', 'HEAD');
  const ckdir = join(root, '.cel', 'checkpoint');
  mkdirSync(ckdir, { recursive: true });
  const record = { kind: 'diffmedia', id: `widget#12@${head}`, repo: 'widget', head, media: [{ url: `https://github.com/o/widget/blob/${head}/docs/shot.png` }] };
  writeFileSync(join(ckdir, 'widget.jsonl'), `${JSON.stringify(record)}\n`);
  const shots = join(root, '.cel', 'solo', 'widget', 'CEL-x.shots');
  mkdirSync(shots, { recursive: true });
  writeFileSync(join(shots, 'after.png'), PNG);
  return { ws: { name: 'alpha', path: root }, head };
};

test('a risk call whose PR adds an image gets a token pr-media serves, and an unlisted path is refused', async () => {
  const { ws, head } = fixture();
  const pulls = createPulls({ workspaces: async () => [ws], homeOf: async () => null, checkpointOf: async () => null, backlogOf: async () => null });
  const [visuals, shotVisuals] = await pulls.visualsAt([
    { ws: 'alpha', product: 'widget', repo: 'widget', number: 12, branch: '', head },
    { ws: 'alpha', product: 'widget', repo: 'widget', number: 12, branch: 'CEL-x', head },
  ]);
  const diff = visuals.find((v) => v.name === 'shot.png');
  assert.ok(diff, 'the diff image is listed');
  const served = await pulls.media(new URL(`http://x${diff.src}`).searchParams.get('src'));
  assert.equal(served.ok, true);
  assert.equal(served.type, 'image/png');
  assert.deepEqual(served.bytes, PNG);
  assert.ok(shotVisuals.some((v) => v.name === 'after.png'), 'the solo lane shots folder is listed');

  const unlisted = await pulls.media(enc({ ws: 'alpha', k: 'git', repo: 'widget', head, path: 'docs/other.png' }));
  assert.equal(unlisted.ok, false);
  assert.equal(unlisted.code, 404);
});

test('a call with no head has unknown pictures, never none', async () => {
  const { ws } = fixture();
  const pulls = createPulls({ workspaces: async () => [ws], homeOf: async () => null, checkpointOf: async () => null, backlogOf: async () => null });
  assert.deepEqual(await pulls.visualsAt([{ ws: 'alpha', product: 'widget', repo: 'widget', number: 12, branch: '', head: null }]), [null]);
});

test('a checkpoint folder that cannot be read makes every picture unknown, never none', async () => {
  const { head } = fixture();
  const broken = { name: 'broken', path: mkdtempSync(join(tmpdir(), 'risk-broken-')) };
  writeFileSync(join(broken.path, '.cel'), 'not a folder');
  const pulls = createPulls({ workspaces: async () => [broken], homeOf: async () => null, checkpointOf: async () => null, backlogOf: async () => null });
  assert.deepEqual(await pulls.visualsAt([{ ws: 'broken', product: 'widget', repo: 'widget', number: 12, branch: '', head }]), [null]);
});

test("a legacy call's branch is looked up once, kept in the state, and its .shots folder listed from then on", async () => {
  const { ws, head } = fixture();
  const state = join(mkdtempSync(join(tmpdir(), 'risk-branches-')), 'dash-pr-branches.json');
  const item = { ws: 'alpha', product: 'widget', repo: 'widget', number: 12, branch: '', head };
  let lookups = 0;
  const branchOf = async () => { lookups += 1; return 'CEL-x'; };
  const first = createPulls({ workspaces: async () => [ws], homeOf: async () => null, checkpointOf: async () => null, backlogOf: async () => null, branchOf, stateFile: state });
  await first.visualsAt([item]);
  await first.settle();
  const [listed] = await first.visualsAt([item]);
  assert.ok(listed.some((v) => v.name === 'after.png'), 'the merged PR\'s shots folder is listed after the lookup');
  const again = createPulls({ workspaces: async () => [ws], homeOf: async () => null, checkpointOf: async () => null, backlogOf: async () => null, branchOf, stateFile: state });
  const [kept] = await again.visualsAt([item]);
  await again.settle();
  assert.equal(lookups, 1, 'a kept branch is never looked up again');
  assert.ok(kept.some((v) => v.name === 'after.png'));
});
