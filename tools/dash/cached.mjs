// Each upstream has its own staleness budget: pane state is cheap and local,
// gh burns rate limit. Served stale-while-revalidate, like v2's `slow`:
// - the first ask (no good answer yet) waits for the read;
// - once there is a good answer, every ask gets it at once, and an ask past
//   the budget starts a refresh behind it;
// - per key one read is in flight at a time, shared by every ask meanwhile.
// - an answer older than ten budgets (a dashboard nobody asked for an hour)
//   is too old to serve at once: the ask waits for the read, like a first.
// A fetcher answers undefined when its upstream failed: that is never kept as
// the answer - the last good value stands (`empty` when there is none). A
// fetcher that throws keeps the last good answer too; only an ask with no
// good answer at all sees the throw. While a last good value is served, a
// failure holds off the next try for the same budget, at most a minute; with
// none, nothing is held off - the next ask tries again at once.
// invalidate(key) marks an answer out of date: the next ask waits for a read that sees the change.
export const createCached = () => {
  const cache = {};
  const cached = (key, ttlMs, fn, empty) => {
    const e = cache[key] || (cache[key] = { v: undefined, t: 0, good: 0, hold: 0, p: null, pAsOf: -1, moved: 0, read: 0 });
    const answer = () => (e.v === undefined ? empty : e.v);
    // A read answers the invalidations made before it began. One that began before the latest invalidation is
    // not reused, and an earlier read never overwrites the answer of a later one.
    const refresh = () => {
      if (e.p && e.pAsOf === e.moved) return e.p;
      const asOf = e.moved;
      const applies = () => asOf >= e.read;
      const failed = () => { if (applies() && e.v !== undefined) { e.read = asOf; e.t = Date.now(); e.hold = Math.min(ttlMs, 60000); } };
      const p = Promise.resolve().then(fn).then((v) => {
        if (v === undefined) { failed(); return answer(); }
        if (applies()) { e.read = asOf; e.t = Date.now(); e.good = e.t; e.v = v; e.hold = ttlMs; }
        return v;
      }, (err) => { failed(); throw err; }).finally(() => { if (e.p === p) e.p = null; });
      e.p = p; e.pAsOf = asOf;
      return p;
    };
    if (e.v === undefined) return refresh();
    // moved since the last read began: this ask waits for a read that sees the change
    if (e.read !== e.moved) return refresh().catch(() => answer());
    const due = Date.now() - e.t >= e.hold;
    if (!due) return Promise.resolve(e.v);
    if (Date.now() - e.good >= 10 * ttlMs) return refresh().catch(() => answer());
    refresh().catch(() => {});
    return Promise.resolve(e.v);
  };
  const invalidate = (key) => { if (cache[key]) cache[key].moved += 1; };
  return { cache, cached, invalidate };
};
