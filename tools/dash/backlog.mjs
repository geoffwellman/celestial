import { createHash } from 'node:crypto';

// THE BACKLOG SCREEN'S ANSWERS (b275). Each is cut from the backlog's whole feed (v2.mjs backlogFeed: every product's items as
// `cel backlog list` gives them, each linked PR's reviews). The whole feed carries every item's why, criteria, notes and history,
// and it grows with every finished item, so the page is never sent it. Its first answer holds the open items as the list draws
// them, and each product's counts; the finished items, the archive, one item whole and the search are asked for when they are
// wanted (v2.mjs routes). Pure functions of the feed: nothing here reads a file, runs cel or counts a label.

// THE ANSWER OF `cel backlog list --all --json` (b237): status 0 is the whole answer; status 1 is a partial one - the other products
// are on stdout, and the named unreadable products are on stderr. Anything else (killed, not run, not JSON) is no answer: null.
export const listAnswerOf = ({ code, out }) => {
  if (code !== 0 && code !== 1) return null;
  try { const doc = JSON.parse(out); return Array.isArray(doc) ? doc : null; } catch { return null; }
};

// statuses that are finished: not in the open list (lib/backlog.sh BACKLOG_STATUSES; the page's DONE_STATUSES)
export const DONE_STATUS = new Set(['accepted', 'landed', 'dropped']);
const WEEK_MS = 7 * 86400000;

// the fields a list row draws, and every filter, sort and count reads: nothing of an item's why, criteria or notes
export const rowOf = (it) => ({
  ws: it.ws, product: it.product, id: it.id, title: it.title, status: it.status, rank: it.rank,
  verdict: it.verdict ? { result: it.verdict.result, by: it.verdict.by } : null,
  ...(it.archived === true ? { archived: true } : {}),
});

const isOpen = (it) => it.archived !== true && !DONE_STATUS.has(it.status);

// THE GUARD, for a lookup: the first item that matches and whose fields can be read
const findEach = (items, match) => {
  for (const it of items) {
    try {
      if (match(it)) return it;
    } catch { /* this item cannot be matched */ }
  }
  return null;
};

// THE GUARD: each item is cut on its own, and one whose fields cannot be read is left out of the answer, not the whole answer
// (the rest are cut as usual). The feed builder keeps the fields well formed; this keeps one surprise from losing every item.
const cutEach = (items, cut) => {
  const out = [];
  for (const it of items) {
    try {
      const r = cut(it);
      if (r) out.push(r);
    } catch { /* this item is left out */ }
  }
  return out;
};

// THE STAMP: a short hash of the whole feed's items, everything the parts are cut from. The page asks a part again only when it
// moves (or after a failure), so an unchanged backlog is not read again for every new first answer. Computed once per composed
// feed object (a WeakMap keyed by the feed), not per request.
const stamps = new WeakMap();
export function stampOf(feed) {
  let s = stamps.get(feed);
  if (s === undefined) {
    // an item whose fields cannot be read adds a fixed word, so the stamp still moves with every readable item
    const parts = feed.items.map((it) => { try { return JSON.stringify(it); } catch { return 'unreadable'; } });
    // the products a read names as unreadable (b237) move the stamp too: a product with no items still changes what the page shows
    parts.push(JSON.stringify(feed.unreadable));
    s = createHash('sha256').update(parts.join('\n')).digest('hex').slice(0, 16);
    stamps.set(feed, s);
  }
  return s;
}
// The first answer: the open items' rows in the feed's order, and each product with its counts (done, archived) and its top
// rank, which is the most a rank can move to (cel ranks the finished items too). Nothing else.
export function backlogFirst(feed) {
  const top = new Map();
  for (const it of cutEach(feed.items, (it) => (it.archived !== true && it.rank !== null ? it : null))) top.set(`${it.ws}/${it.product}`, Math.max(top.get(`${it.ws}/${it.product}`) ?? 0, it.rank));
  return {
    at: feed.at,
    stamp: stampOf(feed),
    workspaces: feed.workspaces,
    products: feed.products.map((p) => ({ ...p, top_rank: top.get(`${p.ws}/${p.name}`) ?? 0 })),
    items: cutEach(feed.items, (it) => (isOpen(it) ? rowOf(it) : null)),
    loading: feed.loading,
    unavailable: feed.unavailable,
    // the products whose backlog or archive could not be read (b237): {ws, product, part}; their items are not in the answer
    unreadable: feed.unreadable,
    // the rail's count (tools/dash/shell.mjs reads this same answer): the last good read's unfinished items, with its time
    counted: feed.counted,
  };
}

// THE LIST PARTS. done: the finished items still in the working files; archived: the archive; all: every item (the palette);
// week: the verdicts set in the seven days before the read, which the Product page counts as This week (the same window it
// always used: the verdict is no later than the read and no earlier than seven days before it).
export const PARTS = ['done', 'archived', 'all', 'week'];
export function backlogList(feed, part) {
  if (part === 'week') {
    const end = Date.parse(feed.at);
    const items = cutEach(feed.items, (it) => (it.verdict?.at && Number.isFinite(end) && end - Date.parse(it.verdict.at) <= WEEK_MS && Date.parse(it.verdict.at) <= end
      ? { ws: it.ws, product: it.product, id: it.id, status: it.status, verdict: { result: it.verdict.result, at: it.verdict.at } } : null));
    return { at: feed.at, part, items };
  }
  const keep = part === 'done' ? (it) => it.archived !== true && DONE_STATUS.has(it.status)
    : part === 'archived' ? (it) => it.archived === true
    : () => true;
  return { at: feed.at, part, items: cutEach(feed.items, (it) => (keep(it) ? rowOf(it) : null)) };
}

// One item whole, as the feed holds it (its why, criteria, linked PRs with their reviews, verdict and history fields), wherever it
// is: working, done or archived. null: the backlog has no such item.
export function backlogItem(feed, { ws, product, id }) {
  const it = findEach(feed.items, (x) => x.ws === ws && x.product === product && x.id === id);
  return it ? { at: feed.at, item: it } : null;
}

// THE ITEM'S ANSWER, which says whether the item is missing or not yet known: 200 with the item; 404 only when the item's workspace
// is named by the first answer and its backlog and its archive have both been read and hold no such item (or the workspace is not
// named at all); 503 with words while that workspace's backlog or archive is still being read or could not be read.
export function backlogItemAnswer(feed, key) {
  if (!feed.workspaces.includes(key.ws)) return { code: 404, words: 'no such workspace in this backlog' };
  const got = backlogItem(feed, key);
  if (got) return { code: 200, body: got };
  const named = feed.unreadable.some((u) => u.ws === key.ws && u.product === key.product);
  const unread = named || feed.loading.includes(`backlog:${key.ws}`) || feed.unavailable.includes(`backlog:${key.ws}`) || feed.unavailable.includes(`archive:${key.ws}`);
  if (!unread) return { code: 404, words: 'no such item in this backlog' };
  const busy = named || feed.unavailable.includes(`backlog:${key.ws}`) || feed.unavailable.includes(`archive:${key.ws}`) ? 'could not be read' : 'is still being read';
  return { code: 503, words: `the backlog of ${key.ws} ${busy}, so ${key.id} is not known yet` };
}

// THE SEARCH RULE (cel's `backlog search`, lib/backlog.sh _backlog_do_search; mirrored in tools/dash/app/src/backlog.ts, searchHit
// and searchSort): each word must hold, ignoring ASCII case, in an item's id, title, why, criteria text and evidence, and its
// verdict's note; one word that is a backlog id (b<n>) names that item. The order: working items before the archive, each group by
// workspace, product, then rank (unranked last) or id.
const asciiLower = (s) => s.replace(/[A-Z]+/g, (m) => m.toLowerCase());
export function searchHit(it, words) {
  const w = words.map(asciiLower);
  if (w.length === 1 && /^b[1-9][0-9]*$/.test(w[0])) return it.id === w[0];
  const text = asciiLower([it.id, it.title, it.why ?? '', ...(it.acceptance || []).flatMap((a) => [a.text, a.evidence ?? '']), it.verdict?.note ?? ''].join('\n'));
  return w.every((x) => text.includes(x));
}
export function searchSort(items, order) {
  const num = (i) => Number(i.id.slice(1));
  return [...items].sort((a, b) =>
    Number(a.archived === true) - Number(b.archived === true) ||
    order.workspaces.indexOf(a.ws) - order.workspaces.indexOf(b.ws) ||
    order.products.findIndex((p) => p.ws === a.ws && p.name === a.product) - order.products.findIndex((p) => p.ws === b.ws && p.name === b.product) ||
    (a.archived === true ? 0 : Number(a.rank === null) - Number(b.rank === null) || (a.rank ?? 0) - (b.rank ?? 0)) ||
    num(a) - num(b));
}

// The search's matches over every item the feed holds (open, finished and archived), as rows, in the search's order.
export function backlogSearch(feed, words) {
  return searchSort(cutEach(feed.items, (it) => (searchHit(it, words) ? rowOf(it) : null)), { workspaces: feed.workspaces, products: feed.products });
}
