// THE RISK PAGE'S ANSWERS (b273). Each is cut from the checkpoint's whole feed (v2.mjs checkpointFeed: every product as
// tools/checkpoint/gate.py counts it, and every call of the last 90 days with its evidence). The whole feed grows with every
// call ever made in those days, so the page is never sent it: its first answer holds each product's figures, how many calls
// each filter has, and the newest calls of one product as the list draws them. The rest is asked for when it is wanted: more
// rows or another filter (riskCalls), one call with its evidence (riskCall), the calls the open cards ask about (riskCards)
// and a product's resets and replays (riskRecord). Pure functions of the feed: nothing here reads a file or counts a label.

// rows drawn at once, and sent first
export const PAGE = 100;
// ids a reset names in the first answer; the resets log names every one
const NAMED = 5;

export const FILTERS = {
  all: () => true,
  misses: (r) => r.kind === 'call' && !!r.result && r.result !== 'match',
  careful: (r) => r.kind === 'call' && r.call !== 'land',
  unlabelled: (r) => r.kind === 'call' && !r.label,
  // its outcome is not a match, and an outcome alone counts no miss: gate.py leaves it out of every count until the owner answers
  likely: (r) => r.kind === 'call' && r.source === 'outcome' && r.result !== 'match',
};

const keyOf = (x) => `${x.ws}/${x.product}`;

// a row as the list draws it: no evidence, no note, no reasons
const rowOf = (r) => ({
  ws: r.ws, product: r.product, kind: r.kind, id: r.id, repo: r.repo, pr: r.pr, head: r.head, at: r.at,
  ...(r.kind === 'call' ? { call: r.call, score: r.score ?? null, result: r.result ?? null, ...(FILTERS.likely(r) ? { likely: true } : {}) } : { via: r.via ?? null, budget_seconds: r.budget_seconds ?? null }),
});

const resetOf = (r) => (Array.isArray(r?.unsafe) && r.unsafe.length > NAMED ? { ...r, unsafe: r.unsafe.slice(0, NAMED), unsafe_more: r.unsafe.length - NAMED } : r);

export function riskFirst(feed) {
  const counts = new Map(feed.products.map((p) => [keyOf(p), Object.fromEntries(Object.keys(FILTERS).map((f) => [f, 0]))]));
  for (const r of feed.calls) {
    const mine = counts.get(keyOf(r));
    for (const f of Object.keys(FILTERS)) if (FILTERS[f](r)) mine[f] += 1;
  }
  // the product shown until one is picked: the one called most recently
  const latest = [...feed.products].sort((a, b) => (b.last_call ?? '').localeCompare(a.last_call ?? ''))[0];
  const first = latest ? keyOf(latest) : null;
  const calls = [];
  for (const r of feed.calls) {
    if (keyOf(r) !== first) continue;
    calls.push(rowOf(r));
    if (calls.length === PAGE) break;
  }
  const products = feed.products.map((p) => {
    if (p.unavailable) return p;
    const { resets, replays, replay_due: due, floors: _floors, ...figures } = p;
    return { ...figures, reset: resetOf(p.reset), counts: counts.get(keyOf(p)), log: { resets: resets.length, replays: replays.length, replay_due: due.length } };
  });
  return { ...feed, products, first, calls };
}

const productOf = (feed, key) => feed.products.find((p) => keyOf(p) === key);

// the newest `n` rows of one product under one filter; null for a product or a filter there is none of
export function riskCalls(feed, { product, filter = 'all', n = PAGE }) {
  if (!productOf(feed, product) || !Object.hasOwn(FILTERS, filter)) return null;
  const rows = feed.calls.filter((r) => keyOf(r) === product && FILTERS[filter](r));
  return { at: feed.at, product, filter, total: rows.length, calls: rows.slice(0, n).map(rowOf) };
}

// One call whole, by its id in a product or as the newest call of a PR in any product (a link names only the PR), and its
// place among its product's calls, newest first. `call` null: the record has none.
export function riskCall(feed, { product, id, pr }) {
  const call = feed.calls.find((r) => (pr ? `${r.repo}#${r.pr}` === pr : keyOf(r) === product && r.id === id)) ?? null;
  return { at: feed.at, call, place: call ? feed.calls.filter((r) => keyOf(r) === keyOf(call)).indexOf(call) : null };
}

const GROUP = 'checkpoint-labels:';
export const isRiskCard = (d) => !!d && d.asker === 'checkpoint' && typeof d.group_key === 'string' && d.group_key.startsWith(GROUP);
export const cardProduct = (d) => d.group_key.slice(GROUP.length);

// The call a risk card asks about for one of its PRs: the one at the head the card's title names ("Risk check: widget#12 at
// 0123456789ab"), else that PR's latest call.
export function callOfCard(calls, d, ref) {
  const product = cardProduct(d);
  const head = /\bat ([0-9a-f]{7,40})$/.exec(d.title || '')?.[1] ?? null;
  const mine = calls.filter((c) => c?.kind === 'call' && c.ws === d.workspace && c.product === product && `${c.repo}#${c.pr}` === ref);
  return (head ? mine.find((c) => typeof c.head === 'string' && c.head.startsWith(head)) : mine[0]) ?? null;
}

// what each open risk card draws of its call, by the card's id; null for a call that is not in the record
export function riskCards(feed, items) {
  const cards = {};
  for (const d of items.filter(isRiskCard)) {
    const c = callOfCard(feed.calls, d, d.prs?.[0]?.ref);
    cards[d.id] = c && { id: c.id, call: c.call, evidence: { floors: c.evidence.floors, points: c.evidence.points } };
  }
  return { at: feed.at, cards };
}

// One product's record as gate.py gave it, with its resets and replays; a replay lists only the calls it called differently
// (`replayed` counts them all). null for a product there is none of, or whose record could not be read.
export function riskRecord(feed, key) {
  const p = productOf(feed, key);
  if (!p || p.unavailable) return null;
  return { at: feed.at, product: key, record: { ...p, replays: p.replays.map((r) => ({ ...r, calls: r.calls && r.calls.filter((c) => c.was !== c.now) })) } };
}

// GET /api/v2/checkpoint/<part>: one part of the feed for a query, and for `cards` the open decision cards. null: no such part,
// or a product or filter there is none of.
export function riskPart(part, feed, query, cards = []) {
  const product = query.get('product');
  switch (part) {
    case 'calls': return riskCalls(feed, { product, filter: query.get('filter') || 'all', n: Math.max(1, Math.floor(Number(query.get('n'))) || PAGE) });
    case 'call': return riskCall(feed, { product, id: query.get('id'), pr: query.get('pr') });
    case 'cards': return riskCards(feed, cards);
    case 'record': return riskRecord(feed, product);
    default: return null;
  }
}
