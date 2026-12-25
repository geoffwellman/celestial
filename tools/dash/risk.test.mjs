// The Risk page's answers (risk.mjs), cut from a whole feed of plain objects.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { PAGE, callOfCard, riskCall, riskCalls, riskCards, riskFirst, riskRecord } from './risk.mjs';

const call = (n, over = {}) => ({
  ws: 'alpha', product: 'widget', kind: 'call', id: `widget#${n}@${String(n).padStart(40, '0')}`, repo: 'widget', pr: n, head: String(n).padStart(40, '0'),
  at: new Date(Date.UTC(2026, 11, 1) + n * 60000).toISOString(), call: ['land', 'ask', 'block'][n % 3], score: 10, floors: ['ship-infra'], label: n % 4 ? 'land' : null,
  result: n % 4 ? (n % 3 ? 'cautious' : 'match') : null, source: n % 4 ? (n % 5 ? 'owner' : 'outcome') : null, note: 'as it was', happened: 'landed unchanged', made: { via: 'land' },
  evidence: { floors: [{ case: 'ship-infra', evidence: [{ file: 'ci.yml', what: 'a CI workflow' }] }], points: [{ signal: 'coverage', points: 10 }], reasons: ['long '.repeat(40)], signals: { files: 3 } },
  ...over,
});
const product = (over = {}) => ({
  ws: 'alpha', product: 'widget', rules: 'r2', calls: 0, reset: null, resets: [], replays: [], replay_due: [], floors: { last_fired: {} }, last_call: '2026-12-02T00:00:00Z', ...over,
});
// newest first, as the server holds them; a replay remade every call, and the last one missed a tenth of them
const feedOf = (n) => {
  const calls = Array.from({ length: n }, (_, i) => call(n - i));
  const missed = calls.filter((c) => c.pr % 10 === 0).map((c) => c.id);
  const reset = { why: 'rules change', rules: 'r2', unsafe: missed, at: '2026-12-02T00:00:00Z' };
  const remade = calls.map((c) => ({ id: c.id, was: c.call, now: c.pr % 10 ? c.call : 'land', label: 'land', result: 'match' }));
  return {
    at: '2026-12-03T00:00:00Z', workspaces: ['alpha'], loading: [], unavailable: [], calls,
    products: [product({ calls: n, reset, resets: [reset], replay_due: calls.map((c) => c.id), replays: [{ rules: 'r2', replayed: n, calls: remade, unreplayable: [], new_unsafe: missed }] })],
  };
};
const size = (v) => JSON.stringify(v).length;

test('the first answer is the same size for 600 calls as for 2,000, and holds no evidence', () => {
  const [six, many] = [600, 2000].map((n) => riskFirst(feedOf(n)));
  assert.equal(six.calls.length, PAGE);
  assert.equal(many.calls.length, PAGE);
  // the counts have a digit more, and so has each pull request's number: nothing else may differ
  assert.ok(size(many) - size(six) <= 3 * PAGE, `${size(six)} bytes for 600 calls, ${size(many)} for 2,000`);
  assert.ok(size(many) < size(feedOf(2000)) / 40);
  for (const word of ['evidence', 'reasons', 'signals', 'note', 'happened', 'as it was']) assert.ok(!JSON.stringify(many).includes(`"${word}"`), word);
  assert.deepEqual(many.products[0].log, { resets: 1, replays: 1, replay_due: 2000 });
  assert.deepEqual([many.products[0].reset.unsafe.length, many.products[0].reset.unsafe_more], [5, 195]);
});

test("each filter's count is of every call, and is what that filter lists", () => {
  const feed = feedOf(2000);
  const { counts } = riskFirst(feed).products[0];
  assert.equal(counts.all, 2000);
  for (const filter of ['all', 'misses', 'careful', 'unlabelled', 'likely']) {
    const some = riskCalls(feed, { product: 'alpha/widget', filter, n: PAGE });
    assert.equal(some.total, counts[filter], filter);
    assert.equal(some.calls.length, PAGE, filter);
    assert.equal(riskCalls(feed, { product: 'alpha/widget', filter, n: 9999 }).calls.length, counts[filter], filter);
  }
  assert.ok(counts.misses > PAGE && counts.careful > PAGE && counts.unlabelled > PAGE && counts.likely > PAGE);
  // a miss by its outcome alone is marked as one, and no other row is
  const marked = riskCalls(feed, { product: 'alpha/widget', n: 9999 }).calls.filter((c) => c.likely).map((c) => c.id);
  assert.deepEqual(marked, riskCalls(feed, { product: 'alpha/widget', filter: 'likely', n: 9999 }).calls.map((c) => c.id));
});

test('the first product is the one called most recently, and its rows are its own', () => {
  const feed = feedOf(3);
  feed.products.unshift(product({ product: 'gadget', last_call: '2026-11-01T00:00:00Z' }), { ws: 'beta', product: 'widget', unavailable: true });
  feed.calls.unshift(call(9, { product: 'gadget' }));
  const first = riskFirst(feed);
  assert.equal(first.first, 'alpha/widget');
  assert.deepEqual(first.calls.map((c) => c.pr), [3, 2, 1]);
  assert.deepEqual(first.products.map((p) => p.counts?.all ?? null), [1, null, 3]);
  assert.equal(riskFirst({ ...feed, products: [], calls: [] }).first, null);
});

test('a timeout row keeps its budget, and counts under All alone', () => {
  const feed = feedOf(0);
  feed.calls = [{ ws: 'alpha', product: 'widget', kind: 'timeout', id: 'widget#1@a', repo: 'widget', pr: 1, head: 'a', at: '2026-12-01T00:00:00Z', via: 'land', budget_seconds: 60 }];
  const first = riskFirst(feed);
  assert.deepEqual(first.products[0].counts, { all: 1, misses: 0, careful: 0, unlabelled: 0, likely: 0 });
  assert.deepEqual(first.calls, feed.calls);
});

test('one call comes whole, by its id or as the newest call of its pull request, with its place in its product', () => {
  const feed = feedOf(600);
  const old = feed.calls[542];
  assert.deepEqual(riskCall(feed, { product: 'alpha/widget', id: old.id }), { at: feed.at, call: old, place: 542 });
  const again = call(old.pr, { id: 'newer', head: 'f'.repeat(40), at: '2026-12-31T00:00:00Z' });
  feed.calls.unshift(call(700, { product: 'gadget' }), again);
  assert.deepEqual([riskCall(feed, { pr: `widget#${old.pr}` }).call.id, riskCall(feed, { pr: `widget#${old.pr}` }).place], ['newer', 0]);
  assert.deepEqual(riskCall(feed, { pr: 'widget#99999' }), { at: feed.at, call: null, place: null });
  // the id of another product's call is not this one's
  assert.equal(riskCall(feed, { product: 'beta/widget', id: old.id }).call, null);
});

test('a product or a filter there is none of is not an empty list', () => {
  const feed = feedOf(3);
  assert.equal(riskCalls(feed, { product: 'alpha/none' }), null);
  assert.equal(riskCalls(feed, { product: 'alpha/widget', filter: 'constructor' }), null);
  assert.equal(riskRecord(feed, 'alpha/none'), null);
  assert.equal(riskRecord({ ...feed, products: [{ ws: 'alpha', product: 'widget', unavailable: true }] }, 'alpha/widget'), null);
});

test('a card is about the call at the head its title names, else the latest, and never another product\'s or workspace\'s', () => {
  const card = (id, over = {}) => ({ id, workspace: 'alpha', asker: 'checkpoint', group_key: 'checkpoint-labels:widget', title: 'Risk check: widget#2', prs: [{ ref: 'widget#2' }], ...over });
  const newer = call(2, { id: 'newer', head: 'b'.repeat(40), call: 'land' });
  const older = call(2, { id: 'older', head: 'a'.repeat(40), call: 'block' });
  const feed = { at: 'now', calls: [newer, older] };
  const cards = riskCards(feed, [
    card('latest'), card('named', { title: `Risk check: widget#2 at ${'a'.repeat(12)}` }), card('gone', { title: `Risk check: widget#2 at ${'c'.repeat(12)}` }),
    card('elsewhere', { workspace: 'beta' }), card('gadget', { group_key: 'checkpoint-labels:gadget' }), card('person', { asker: 'widget-orch' }), card('bare', { prs: [] }),
  ]).cards;
  assert.deepEqual(Object.fromEntries(Object.entries(cards).map(([id, c]) => [id, c?.id ?? null])), { latest: 'newer', named: 'older', gone: null, elsewhere: null, gadget: null, bare: null });
  assert.deepEqual(cards.named, { id: 'older', call: 'block', evidence: { floors: older.evidence.floors, points: older.evidence.points } });
  assert.equal(callOfCard(feed.calls, card('x'), 'widget#3'), null);
});

test("a product's record is gate.py's own, a replay listing only the calls it called differently", () => {
  const feed = feedOf(20);
  const { record } = riskRecord(feed, 'alpha/widget');
  const [whole] = feed.products;
  assert.deepEqual(record.replays[0].calls.map((c) => c.id), whole.replays[0].calls.filter((c) => c.was !== c.now).map((c) => c.id));
  assert.equal(record.replays[0].replayed, 20);
  assert.deepEqual({ ...record, replays: null }, { ...whole, replays: null });
  assert.equal(riskRecord({ ...feed, products: [{ ...whole, replays: [{ rules: 'r1', calls: null }] }] }, 'alpha/widget').record.replays[0].calls, null);
});
