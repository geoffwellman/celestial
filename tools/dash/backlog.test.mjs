// The backlog's cuts (tools/dash/backlog.mjs): one item whose fields cannot be read is left out of an answer, and the others are
// cut as usual. Run by tests/dash-backlog-cut.test.sh.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { backlogFirst, backlogList, backlogSearch, listAnswerOf } from './backlog.mjs';

// b237: `cel backlog list --all --json` answers 1 for a partial answer, with the other products on stdout; only a killed, a
// not-run or a non-JSON answer is no answer at all.
test('a partial answer (status 1) keeps the other products; a killed, unrun or unreadable one is no answer', () => {
  const rows = [{ product: 'tools', id: 'b1' }];
  assert.deepEqual(listAnswerOf({ code: 0, out: JSON.stringify(rows) }), rows);
  assert.deepEqual(listAnswerOf({ code: 1, out: JSON.stringify(rows) }), rows);
  assert.equal(listAnswerOf({ code: 1, out: '' }), null);
  assert.equal(listAnswerOf({ code: 2, out: JSON.stringify(rows) }), null);
  assert.equal(listAnswerOf({ code: null, out: JSON.stringify(rows) }), null);
  assert.equal(listAnswerOf({ code: 0, out: '{"not":"a list"}' }), null);
});

const item = (over) => ({ ws: 'alpha', product: 'widget', id: 'b1', title: 'Open', status: 'building', rank: 1, why: 'a why',
  acceptance: [], prs: [], verdict: null, archived: false, ...over });
// an item whose `verdict` throws when read: the cut's own read of it fails, as a surprise in the feed would
const unreadable = (id) => Object.defineProperty(item({ id, title: 'Unreadable', rank: 2 }), 'verdict', { get() { throw new TypeError('no verdict'); } });

const feed = (items) => ({ at: '2026-12-22T00:00:00.000Z', workspaces: ['alpha'], products: [{ ws: 'alpha', name: 'widget', state: 'read', as_of: null, done: 0, archived: 0 }],
  items, loading: [], unavailable: [] });

test('the first answer leaves out one item whose fields cannot be read and cuts the others', () => {
  const f = feed([item({ id: 'b1' }), unreadable('b2'), item({ id: 'b3', title: 'Third', rank: 3 })]);
  const first = backlogFirst(f);
  assert.deepEqual(first.items.map((i) => i.id), ['b1', 'b3']);
  assert.equal(first.products[0].top_rank, 3);
});

test('a list part and a search leave out the unreadable item and keep the rest in order', () => {
  const f = feed([item({ id: 'b1', title: 'Find me' }), unreadable('b2'), item({ id: 'b3', title: 'Find me too', rank: 3 })]);
  assert.deepEqual(backlogList(f, 'all').items.map((i) => i.id), ['b1', 'b3']);
  assert.deepEqual(backlogSearch(f, ['find']).map((i) => i.id), ['b1', 'b3']);
});
