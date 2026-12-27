// The risk calls' pictures (pulls.mjs visualsAt): a call whose PR adds an image gets a token /api/v2/pr-media serves, and a
// path the PR's diffmedia record does not name is refused. Run: node --test tools/dash/pulls.test.mjs
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, utimesSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';
import { after, test } from 'node:test';
import assert from 'node:assert/strict';
import { createPulls } from './pulls.mjs';
// THE SCRATCH FOLDERS THIS FILE MAKES ARE REMOVED WHEN IT ENDS (see tests/bots.test.mjs).
const made = [];
after(() => { for (const d of made) rmSync(d, { recursive: true, force: true }); });
const scratch = (prefix) => { const d = mkdtempSync(join(tmpdir(), prefix)); made.push(d); return d; };

const enc = (o) => Buffer.from(JSON.stringify(o)).toString('base64url');
const PNG = Buffer.from('89504e470d0a1a0a', 'hex');

const fixture = () => {
  const root = scratch('cel-test-risk-media-');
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
  const broken = { name: 'broken', path: scratch('cel-test-risk-broken-') };
  writeFileSync(join(broken.path, '.cel'), 'not a folder');
  const pulls = createPulls({ workspaces: async () => [broken], homeOf: async () => null, checkpointOf: async () => null, backlogOf: async () => null, withheldPr: async () => false });
  assert.deepEqual(await pulls.visualsAt([{ ws: 'broken', product: 'widget', repo: 'widget', number: 12, branch: '', head }]), [null]);
});

test("a legacy call's branch is looked up once, kept in the state, and its .shots folder listed from then on", async () => {
  const { ws, head } = fixture();
  const state = join(scratch('cel-test-risk-branches-'), 'dash-pr-branches.json');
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

// The open PRs' preview (cel checkpoint preview, one batch per repo): asked only for heads with no answer, one batch at a
// time, held by PR and head, kept when a batch fails, and never a record.
const hex = (n) => n.toString(16).padStart(40, '0');
const openRows = (n, repo, firstHead) => Array.from({ length: n }, (_, i) => ({ ws: 'alpha', repo, number: (repo === 'widget' ? 100 : 300) + i, title: `PR ${i}`, url: 'u',
  branch: 'CEL-x', head: hex(firstHead + i), review: 'REVIEW_REQUIRED', mergeable: 'MERGEABLE', draft: false, checks: 'pending', waiting: [], product: 'widget', summary: null, base: 'main' }));
const answerFor = (head) => ({ head, call: 'ask', score: 30, floors: [], ui_paths: ['app/src/screens/Page.tsx'], ui_files: 1, truncated: false, unread: ['checks'], note: 'Preview from the changed files only.' });
const batchFake = () => {
  const calls = []; let running = 0; let peak = 0;
  const batchOf = async (ws, repo, items) => {
    calls.push([ws, repo, items.length]); running += 1; peak = Math.max(peak, running);
    await sleep(5); running -= 1;
    return { prs: Object.fromEntries(items.map((it) => [String(it.number), answerFor(it.head)])) };
  };
  return { batchOf, calls, peak: () => peak };
};

test('open PRs are previewed in one batch per repo, one batch at a time, and a refresh with the same heads starts none', async () => {
  const { ws } = fixture();
  const rows = [...openRows(25, 'widget', 1), ...openRows(15, 'gadget', 500)];
  const b = batchFake();
  const pulls = createPulls({ workspaces: async () => [ws], withheldPr: async () => false, homeOf: async () => ({ ...home, prs: rows }), checkpointOf: async () => null, backlogOf: async () => null, batchOf: b.batchOf });
  await pulls.feed([ws], { state: 'open' });
  await pulls.settle();
  assert.deepEqual(b.calls.map((c) => c[1]).sort(), ['gadget', 'widget'], 'one batch for each repo');
  assert.equal(b.peak(), 1, 'one batch runs at a time');
  await pulls.feed([ws], { state: 'open' });
  await pulls.settle();
  assert.equal(b.calls.length, 2, 'a refresh with the same heads starts nothing');
  const card = (await pulls.feed([ws], { state: 'open' })).prs.find((p) => p.repo === 'widget' && p.number === 100);
  assert.equal(card.ui, true, 'the changed screen file is in the preview, with nothing set by hand');
  assert.equal(card.preview.call, 'ask');
  assert.equal(card.risk, null, 'a preview is not a recorded call');
});

test('a repo with many open PRs is previewed in parts of at most 40, each PR once', async () => {
  const { ws } = fixture();
  const b = batchFake();
  const pulls = createPulls({ workspaces: async () => [ws], withheldPr: async () => false, homeOf: async () => ({ ...home, prs: openRows(95, 'widget', 1) }), checkpointOf: async () => null, backlogOf: async () => null, batchOf: b.batchOf });
  await pulls.feed([ws], { state: 'open' });
  await pulls.settle();
  assert.deepEqual(b.calls.map((c) => c[2]), [40, 40, 15]);
  assert.equal(b.peak(), 1);
});

test('a failed batch keeps the last answers and waits before asking again; a PR the forge cannot give fails alone', async (t) => {
  const { ws } = fixture();
  const rows = openRows(3, 'widget', 1);
  let down = false; let asked = 0;
  const batchOf = async (w, repo, items) => {
    asked += 1;
    if (down) throw new Error('forge down');
    return { prs: { [items[0].number]: answerFor(items[0].head), [items[1].number]: { error: 'its head could not be fetched from the forge' }, [items[2].number]: answerFor(items[2].head) } };
  };
  const pulls = createPulls({ workspaces: async () => [ws], withheldPr: async () => false, homeOf: async () => ({ ...home, prs: rows }), checkpointOf: async () => null, backlogOf: async () => null, batchOf });
  await pulls.feed([ws], { state: 'open' }); await pulls.settle();
  let cards = (await pulls.feed([ws], { state: 'open' })).prs;
  assert.equal(cards.find((p) => p.number === 101).ui, null, 'a PR the forge cannot give is unknown, never none');
  assert.equal(cards.find((p) => p.number === 100).ui, true);
  rows[0].head = hex(999); down = true;
  await pulls.feed([ws], { state: 'open' }); await pulls.settle();
  cards = (await pulls.feed([ws], { state: 'open' })).prs;
  const kept = cards.find((p) => p.number === 100);
  assert.equal(kept.ui, true, 'the last answer is kept when the batch fails');
  assert.equal(kept.preview.current, false, 'and it says it is for an older head');
  const asks = asked;
  await pulls.feed([ws], { state: 'open' }); await pulls.settle();
  assert.equal(asked, asks, 'a failed batch waits before it is asked again');
  const later = Date.now() + 3600e3;
  t.mock.method(Date, 'now', () => later);
  down = false;
  await pulls.feed([ws], { state: 'open' }); await pulls.settle();
  assert.equal(asked, asks + 1, 'after the wait it is asked again');
});

test('a new head nobody has read is unknown: an older no-screen answer is not carried over, an older screen one is', async () => {
  const { ws } = fixture();
  const rows = openRows(2, 'widget', 1);
  let down = false;
  const batchOf = async (w, repo, items) => {
    if (down) throw new Error('forge down');
    return { prs: Object.fromEntries(items.map((it) => [String(it.number), { ...answerFor(it.head), ui_files: it.number === 100 ? 1 : 0 }])) };
  };
  const pulls = createPulls({ workspaces: async () => [ws], withheldPr: async () => false, homeOf: async () => ({ ...home, prs: rows }), checkpointOf: async () => null, backlogOf: async () => null, batchOf });
  const uis = async () => { await pulls.feed([ws], { state: 'open' }); await pulls.settle(); const { prs } = await pulls.feed([ws], { state: 'open' }); return [100, 101].map((n) => prs.find((p) => p.number === n).ui); };
  assert.deepEqual(await uis(), [true, false]);
  rows[0].head = hex(901); rows[1].head = hex(902); down = true;
  assert.deepEqual(await uis(), [true, null]);
});

test('an answer for an unchanged head is asked again after a day, never sooner', async (t) => {
  const { ws } = fixture();
  const b = batchFake();
  const pulls = createPulls({ workspaces: async () => [ws], withheldPr: async () => false, homeOf: async () => ({ ...home, prs: openRows(2, 'widget', 1) }), checkpointOf: async () => null, backlogOf: async () => null, batchOf: b.batchOf });
  const pass = async () => { await pulls.feed([ws], { state: 'open' }); await pulls.settle(); return b.calls.length; };
  const start = Date.now();
  assert.equal(await pass(), 1);
  const clock = t.mock.method(Date, 'now', () => start + 23 * 3600e3);
  assert.equal(await pass(), 1);
  clock.mock.mockImplementation(() => start + 25 * 3600e3);
  assert.equal(await pass(), 2);
});

test('a preview shows with no checkpoint record, and writes none', async () => {
  const { ws } = fixture();
  const ckdir = join(ws.path, '.cel', 'checkpoint');
  const before = readdirSync(ckdir).sort();
  const recordBefore = readFileSync(join(ckdir, 'widget.jsonl'), 'utf8');
  const b = batchFake();
  const pulls = createPulls({ workspaces: async () => [ws], withheldPr: async () => false, homeOf: async () => ({ ...home, prs: openRows(2, 'widget', 40) }), checkpointOf: async () => ({ calls: [] }), backlogOf: async () => null, batchOf: b.batchOf });
  await pulls.feed([ws], { state: 'open' }); await pulls.settle();
  const card = (await pulls.feed([ws], { state: 'open' })).prs[0];
  assert.equal(card.preview.call, 'ask');
  assert.match(card.preview.note, /Preview from the changed files only/);
  assert.deepEqual(readdirSync(ckdir).sort(), before);
  assert.equal(readFileSync(join(ckdir, 'widget.jsonl'), 'utf8'), recordBefore);
});

test('answers are kept in the dashboard state, so a restart asks only for heads it has no answer for', async () => {
  const { ws } = fixture();
  const state = join(scratch('cel-test-pv-state-'), 'dash-pr-previews.json');
  const b = batchFake();
  const make = () => createPulls({ workspaces: async () => [ws], withheldPr: async () => false, homeOf: async () => ({ ...home, prs: openRows(4, 'widget', 1) }), checkpointOf: async () => null, backlogOf: async () => null, batchOf: b.batchOf, previewFile: state });
  const first = make();
  await first.feed([ws], { state: 'open' }); await first.settle();
  const again = make();
  await again.feed([ws], { state: 'open' }); await again.settle();
  assert.equal(b.calls.length, 1, 'a restart starts nothing for heads already answered');
  assert.equal((await again.feed([ws], { state: 'open' })).prs[0].ui, true);
});

test("an older head's recording is listed as older after the current head's, and a picture-less PR gets none", async () => {
  const { ws, head } = fixture();
  const old = 'b'.repeat(40);
  const folder = join(ws.path, '.cel', 'reviews', 'pr-12', 'qa-auto-widget.shots');
  mkdirSync(folder, { recursive: true });
  writeFileSync(join(folder, `after-${head.slice(0, 12)}.png`), PNG);
  writeFileSync(join(folder, `after-${old.slice(0, 12)}.png`), PNG);
  const pulls = createPulls({ workspaces: async () => [ws], homeOf: async () => null, checkpointOf: async () => null, backlogOf: async () => null, withheldPr: async () => false });
  const [visuals, bare] = await pulls.visualsAt([
    { ws: 'alpha', product: 'widget', repo: 'widget', number: 12, branch: '', head, currentHead: head },
    { ws: 'alpha', product: 'widget', repo: 'widget', number: 99, branch: '', head: old, currentHead: old },
  ]);
  assert.deepEqual(visuals.filter((v) => v.source === 'recording').map((v) => [v.name, v.headStatus]),
    [[`after-${head.slice(0, 12)}.png`, 'current'], [`after-${old.slice(0, 12)}.png`, 'older']]);
  assert.equal(visuals[0].name, `after-${head.slice(0, 12)}.png`, 'the current head\'s picture comes first');
  assert.deepEqual(bare, [], 'a PR with no pictures has an empty list, not unknown');
});

// THE RECORDING'S VERDICT ON THE DASHBOARD (lib/qa-record.sh writes the status): a page the comparison found the same is not
// shown as pictures, the changed ones are; and the card carries the verdict and the builder's line for its own head only.
const qaStatus = (root, head, extra = {}) => {
  const state = join(root, 'state');
  const folder = createHash('sha256').update(root).digest('hex').slice(0, 16);
  mkdirSync(join(state, 'cel', 'qa-record', folder), { recursive: true });
  writeFileSync(join(state, 'cel', 'qa-record', folder, 'widget-pr-12.json'), JSON.stringify({
    repo: 'widget', pr: 12, head, status: 'ok', base: 'c'.repeat(40),
    pages: ['home', 'risk'].map((name) => ({ name, before: `${name}-before-${head.slice(0, 12)}.png`, after: `${name}-after-${head.slice(0, 12)}.png`, video: `${name}-${head.slice(0, 12)}.webm` })),
    verdict: { changed: ['risk'], same: ['home'], failed: [] }, text: 'Changed: risk. Equal: home.', ...extra,
  }));
  return state;
};

test('a page the recording found the same is not shown, the changed page is, and the card carries the verdict', async () => {
  const { ws, head } = fixture();
  const h12 = head.slice(0, 12);
  const folder = join(ws.path, '.cel', 'reviews', 'pr-12', 'qa-auto-widget.shots');
  mkdirSync(folder, { recursive: true });
  for (const n of ['home', 'risk']) {
    writeFileSync(join(folder, `${n}-before-${h12}.png`), PNG);
    writeFileSync(join(folder, `${n}-after-${h12}.png`), PNG);
    writeFileSync(join(folder, `${n}-${h12}.webm`), PNG);
  }
  const saved = process.env.XDG_STATE_HOME;
  process.env.XDG_STATE_HOME = qaStatus(ws.path, head);
  try {
    const pulls = createPulls({ workspaces: async () => [ws], homeOf: async () => null, checkpointOf: async () => null, backlogOf: async () => null, withheldPr: async () => false });
    const [visuals] = await pulls.visualsAt([{ ws: 'alpha', product: 'widget', repo: 'widget', number: 12, branch: '', head, currentHead: head }]);
    const names = visuals.map((v) => v.name);
    assert.ok(names.every((n) => !n.startsWith('home-')), `an equal page is not shown: ${names}`);
    assert.ok(names.includes(`risk-after-${h12}.png`) && names.includes(`risk-${h12}.webm`), 'the changed page is shown');
    const [qa] = await pulls.qaAt([{ ws: 'alpha', repo: 'widget', number: 12, head }]);
    assert.equal(qa.text, 'Changed: risk. Equal: home.');
    assert.deepEqual(qa.changed, ['risk']);
    assert.deepEqual(qa.same, ['home']);
    assert.equal(qa.builder.given, false);
  } finally {
    if (saved === undefined) delete process.env.XDG_STATE_HOME; else process.env.XDG_STATE_HOME = saved;
  }
});

test('a page whose words alone differ is not shown as two equal pictures; one that changes by itself is', async () => {
  const { ws, head } = fixture();
  const h12 = head.slice(0, 12);
  const folder = join(ws.path, '.cel', 'reviews', 'pr-12', 'qa-auto-widget.shots');
  mkdirSync(folder, { recursive: true });
  const page = (name, compare) => {
    for (const side of ['before', 'after']) writeFileSync(join(folder, `${name}-${side}-${h12}.png`), PNG);
    return { name, before: `${name}-before-${h12}.png`, after: `${name}-after-${h12}.png`, compare };
  };
  const saved = process.env.XDG_STATE_HOME;
  process.env.XDG_STATE_HOME = qaStatus(ws.path, head, {
    pages: [page('home', { state: 'unjudged', cause: 'words' }), page('risk', { state: 'unjudged', cause: 'moving' })],
    verdict: { changed: [], same: [], unjudged: ['home', 'risk'], failed: [] }, text: 'Only words differ: home (new: Reading them.). Changes by itself: risk.',
  });
  try {
    const pulls = createPulls({ workspaces: async () => [ws], homeOf: async () => null, checkpointOf: async () => null, backlogOf: async () => null, withheldPr: async () => false });
    const [visuals] = await pulls.visualsAt([{ ws: 'alpha', product: 'widget', repo: 'widget', number: 12, branch: '', head, currentHead: head }]);
    assert.deepEqual(visuals.filter((v) => v.source === 'recording').map((v) => v.name).sort(), [`risk-after-${h12}.png`, `risk-before-${h12}.png`]);
  } finally {
    if (saved === undefined) delete process.env.XDG_STATE_HOME; else process.env.XDG_STATE_HOME = saved;
  }
});

test("the card's builder line is for its own head only, and neither a picture nor a line is said when the builder gave none", async () => {
  const { ws, head } = fixture();
  const older = 'd'.repeat(40);
  const folder = join(ws.path, '.cel', 'reviews', 'pr-12');
  mkdirSync(folder, { recursive: true });
  writeFileSync(join(folder, `qa-builder-widget.why-${older}.txt`), 'The change is in the poller.\n');
  const saved = process.env.XDG_STATE_HOME;
  process.env.XDG_STATE_HOME = qaStatus(ws.path, head, { verdict: { changed: [], same: ['home', 'risk'], failed: [] }, text: 'No visible difference on these pages: home, risk.' });
  try {
    const pulls = createPulls({ workspaces: async () => [ws], homeOf: async () => null, checkpointOf: async () => null, backlogOf: async () => null, withheldPr: async () => false });
    const [qa] = await pulls.qaAt([{ ws: 'alpha', repo: 'widget', number: 12, head }]);
    assert.equal(qa.builder.line, '', 'a later head does not read the line of an older one');
    assert.equal(qa.builder.given, false);
    assert.equal(qa.builder.text, 'Neither a picture nor a line was given.');
    writeFileSync(join(folder, `qa-builder-widget.why-${head}.txt`), 'Nothing on screen: the change is in a cron job.\n');
    const [own] = await pulls.qaAt([{ ws: 'alpha', repo: 'widget', number: 12, head }]);
    assert.equal(own.builder.line, 'Nothing on screen: the change is in a cron job.');
    assert.equal(own.builder.given, true);
    assert.equal(own.builder.text, "The builder's line: Nothing on screen: the change is in a cron job.");
    const [elsewhere] = await pulls.qaAt([{ ws: 'alpha', repo: 'widget', number: 12, head: older }]);
    assert.equal(elsewhere, null, 'a head the status does not name has no verdict');
  } finally {
    if (saved === undefined) delete process.env.XDG_STATE_HOME; else process.env.XDG_STATE_HOME = saved;
  }
});
