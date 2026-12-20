// The risk calls' pictures (pulls.mjs visualsAt): a call whose PR adds an image gets a token /api/v2/pr-media serves, and a
// path the PR's diffmedia record does not name is refused. Run: node --test tools/dash/pulls.test.mjs
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, utimesSync, writeFileSync } from 'node:fs';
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
  return { ws: { name: 'alpha', path: root, products: [{ name: 'widget', repos: ['widget'] }] }, head };
};

test('a risk call whose PR adds an image gets a token pr-media serves, and an unlisted path is refused', async () => {
  const { ws, head } = fixture();
  const pulls = createPulls({ workspaces: async () => [ws], homeOf: async () => null, checkpointOf: async () => null, backlogOf: async () => null, withheldPr: async () => false });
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

test("a picture of a PR in a repo its workspace only reads is refused by pr-media, whatever token names it", async () => {
  const { ws, head } = fixture();
  const withheldPr = async (name, repo) => name === 'alpha' && repo === 'widget';
  const pulls = createPulls({ workspaces: async () => [ws], homeOf: async () => null, checkpointOf: async () => null, backlogOf: async () => null, withheldPr });
  const [visuals] = await pulls.visualsAt([{ ws: 'alpha', product: 'widget', repo: 'widget', number: 12, branch: '', head }]);
  const diff = visuals.find((v) => v.name === 'shot.png');
  assert.ok(diff, 'the diff image is listed before the repo is withheld');
  const refused = await pulls.media(new URL(`http://x${diff.src}`).searchParams.get('src'));
  assert.equal(refused.ok, false);
  assert.equal(refused.code, 404);
  const fileToken = await pulls.media(enc({ ws: 'alpha', k: 'file', rel: 'x/after.png', product: 'widget', branch: '', number: 12 }));
  assert.equal(fileToken.ok, false, 'a file token that names no repo cannot be checked, so it is refused');
});

test('a call with no head has unknown pictures, never none', async () => {
  const { ws } = fixture();
  const pulls = createPulls({ workspaces: async () => [ws], homeOf: async () => null, checkpointOf: async () => null, backlogOf: async () => null, withheldPr: async () => false });
  assert.deepEqual(await pulls.visualsAt([{ ws: 'alpha', product: 'widget', repo: 'widget', number: 12, branch: '', head: null }]), [null]);
});

test('a checkpoint folder that cannot be read makes every picture unknown, never none', async () => {
  const { head } = fixture();
  const broken = { name: 'broken', path: mkdtempSync(join(tmpdir(), 'risk-broken-')) };
  writeFileSync(join(broken.path, '.cel'), 'not a folder');
  const pulls = createPulls({ workspaces: async () => [broken], homeOf: async () => null, checkpointOf: async () => null, backlogOf: async () => null, withheldPr: async () => false });
  assert.deepEqual(await pulls.visualsAt([{ ws: 'broken', product: 'widget', repo: 'widget', number: 12, branch: '', head }]), [null]);
});

test("a legacy call's branch is looked up once, kept in the state, and its .shots folder listed from then on", async () => {
  const { ws, head } = fixture();
  const state = join(mkdtempSync(join(tmpdir(), 'risk-branches-')), 'dash-pr-branches.json');
  const item = { ws: 'alpha', product: 'widget', repo: 'widget', number: 12, branch: 'refs/pull/12/head', head };
  let lookups = 0;
  const branchOf = async () => { lookups += 1; return { state: 'merged', head_ref: 'refs/pull/12/head', head_label: 'CEL-x' }; };
  const first = createPulls({ workspaces: async () => [ws], homeOf: async () => null, checkpointOf: async () => null, backlogOf: async () => null, withheldPr: async () => false, branchOf, stateFile: state });
  await first.visualsAt([item]);
  await first.settle();
  const [listed] = await first.visualsAt([item]);
  assert.ok(listed.some((v) => v.name === 'after.png'), 'the merged PR\'s shots folder is listed after the lookup');
  const again = createPulls({ workspaces: async () => [ws], homeOf: async () => null, checkpointOf: async () => null, backlogOf: async () => null, withheldPr: async () => false, branchOf, stateFile: state });
  const [kept] = await again.visualsAt([item]);
  await again.settle();
  assert.equal(lookups, 1, 'a kept branch is never looked up again');
  assert.ok(kept.some((v) => v.name === 'after.png'));
});

test('a merged synthetic ref without a label is final even after the retry interval', async (t) => {
  const { ws, head } = fixture();
  const item = { ws: 'alpha', product: 'widget', repo: 'widget', number: 12, branch: 'refs/pull/12/head', head };
  let lookups = 0;
  const pulls = createPulls({ workspaces: async () => [ws], withheldPr: async () => false,
    branchOf: async () => { lookups += 1; return { state: 'merged', head_ref: item.branch }; } });
  await pulls.visualsAt([item]);
  await pulls.settle();
  assert.equal(lookups, 1);
  const later = Date.now() + 24 * 3600e3;
  t.mock.method(Date, 'now', () => later);
  await pulls.visualsAt([item]);
  await pulls.settle();
  assert.equal(lookups, 1, 'no branch can be recovered by polling this merged PR again');
});

// The Merged and Closed states (pulls.mjs feed): the PRs the forge's dated lists give, that ended within the window, with the
// visuals they had while open - their branch's shots folder and the diffmedia picture at their last head.
const DAY_MS = 86400e3;
const ago = (days) => new Date(Date.now() - days * DAY_MS).toISOString();
const home = { products: [{ ws: 'alpha', name: 'widget', repos: ['widget'] }], prs: [], unavailable: [], loading: [], reasons: {} };
const listedPr = (over) => ({ ws: 'alpha', repo: 'widget', number: 12, title: 'Widget page', url: 'https://example.invalid/widget/pull/12', headRefName: 'CEL-x', headRefOid: null, summary: 'The widget page lists every account.', mergedAt: null, closedAt: null, ...over });
const noneListed = { list: [], access: [], unavailable: [], reading: [] };

test('a merged PR in the window is a merged card with the visuals it had while open; an older one is left out', async () => {
  const { ws, head } = fixture();
  // the shot was kept four days ago, before the PR merged three days ago: a merged card lists only shots kept before it ended
  const kept = new Date(Date.now() - 4 * 86400e3);
  utimesSync(join(ws.path, '.cel', 'solo', 'widget', 'CEL-x.shots', 'after.png'), kept, kept);
  const list = [listedPr({ headRefOid: head, mergedAt: ago(3), closedAt: ago(3) }), listedPr({ number: 11, headRefOid: head, mergedAt: ago(60), closedAt: ago(60) })];
  const calls = [];
  const pulls = createPulls({ workspaces: async () => [ws], withheldPr: async () => false, homeOf: async () => home, checkpointOf: async () => null, backlogOf: async () => null,
    listedOf: async (kind, wss, days) => { calls.push([kind, wss.map((w) => w.name), days]); return { list, access: [], unavailable: [], reading: [] }; } });
  const feed = await pulls.feed([ws], { state: 'merged', days: 30 });
  assert.deepEqual(calls, [['merged', ['alpha'], 30]]);
  assert.equal(feed.state, 'merged');
  assert.deepEqual(feed.prs.map((p) => [p.number, p.state, p.product]), [[12, 'merged', 'widget']]);
  const card = feed.prs[0];
  assert.equal(card.merged_at, list[0].mergedAt);
  assert.equal(card.closed_at, list[0].closedAt);
  assert.equal(card.summary, 'The widget page lists every account.');
  assert.ok(card.visuals.some((v) => v.name === 'shot.png'), 'the diffmedia picture at its last head is listed');
  assert.ok(card.visuals.some((v) => v.name === 'after.png'), "its branch's shots folder is listed");
  const served = await pulls.media(new URL(`http://x${card.visuals.find((v) => v.name === 'after.png').src}`).searchParams.get('src'));
  assert.equal(served.ok, true, 'a visual of a merged PR is served like any other');
});

test('a closed PR (closed without merging) is a closed card, and a merged PR is not one', async () => {
  const { ws, head } = fixture();
  const closed = [listedPr({ number: 13, headRefOid: head, closedAt: ago(2) })];
  const merged = [listedPr({ mergedAt: ago(1), closedAt: ago(1) })];
  const pulls = createPulls({ workspaces: async () => [ws], withheldPr: async () => false, homeOf: async () => home, checkpointOf: async () => null, backlogOf: async () => null,
    listedOf: async (kind) => ({ list: kind === 'closed' ? closed : merged, access: [], unavailable: [], reading: [] }) });
  const feed = await pulls.feed([ws], { state: 'closed', days: 30 });
  assert.deepEqual(feed.prs.map((p) => [p.number, p.state, p.merged_at, p.closed_at]), [[13, 'closed', null, closed[0].closedAt]]);
});

test('a PR that ended outside the window is left out, and the window asked for decides it', async () => {
  const { ws, head } = fixture();
  const pulls = createPulls({ workspaces: async () => [ws], withheldPr: async () => false, homeOf: async () => home, checkpointOf: async () => null, backlogOf: async () => null,
    listedOf: async () => ({ list: [listedPr({ headRefOid: head, closedAt: ago(45) }), listedPr({ number: 14, headRefOid: head, closedAt: ago(200) })], access: [], unavailable: [], reading: [] }) });
  const thirty = await pulls.feed([ws], { state: 'closed', days: 30 });
  assert.deepEqual(thirty.prs, []);
  const year = await pulls.feed([ws], { state: 'closed', days: 365 });
  assert.deepEqual(year.prs.map((p) => p.number), [12, 14], 'newest first');
});

test('a repo that cannot be read says why, is named unavailable, and a repo still being read is loading', async () => {
  const { ws } = fixture();
  const pulls = createPulls({ workspaces: async () => [ws], withheldPr: async () => false, homeOf: async () => home, checkpointOf: async () => ({ calls: [] }), backlogOf: async () => ({ items: [] }),
    listedOf: async () => ({ list: [], access: [{ repo: 'gizmo', why: "no account with access: gh account 'bot' cannot read it" }], unavailable: ['flange'], reading: ['lever'] }) });
  const feed = await pulls.feed([ws], { state: 'merged', days: 30 });
  assert.deepEqual(feed.unavailable.sort(), ['prs:flange', 'prs:gizmo']);
  assert.deepEqual(feed.loading, ['prs:lever']);
  assert.equal(feed.reasons['prs:gizmo'], "no account with access: gh account 'bot' cannot read it");
});

test("the open state reads home's open PRs and never asks the dated lists", async () => {
  const { ws } = fixture();
  let asked = 0;
  const openRow = { ws: 'alpha', repo: 'widget', number: 12, title: 'Open', url: 'u', branch: 'CEL-x', head: null, review: 'REVIEW_REQUIRED', mergeable: 'MERGEABLE', draft: false, checks: 'pending', waiting: [], product: 'widget', summary: null };
  const pulls = createPulls({ workspaces: async () => [ws], withheldPr: async () => false, homeOf: async () => ({ ...home, prs: [openRow] }), checkpointOf: async () => null, backlogOf: async () => null,
    listedOf: async () => { asked += 1; return noneListed; } });
  const feed = await pulls.feed([ws], { state: 'open' });
  assert.equal(asked, 0);
  assert.deepEqual(feed.prs.map((p) => [p.number, p.state]), [[12, 'open']]);
});
