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
export const createCached = () => {
  const cache = {};
  // `changedAt` (b167): the newest mtime of the files the read comes from, stat only. A change since the
  // last good read BEGAN makes that answer stale whatever its age: the read is made again and awaited, so
  // the ask gets the change. Unchanged files leave the answer for its whole TTL, and nothing is spawned.
  const cached = (key, ttlMs, fn, empty, changedAt = null) => {
    const e = cache[key] || (cache[key] = { v: undefined, t: 0, good: 0, hold: 0, p: null, from: 0 });
    const answer = () => (e.v === undefined ? empty : e.v);
    const refresh = () => {
      if (!e.p) {
        const failed = () => { if (e.v !== undefined) { e.t = Date.now(); e.hold = Math.min(ttlMs, 60000); } };
        const from = Date.now();
        e.p = Promise.resolve().then(fn).then((v) => {
          if (v === undefined) { failed(); return answer(); }
          e.t = Date.now(); e.good = e.t; e.from = from; e.v = v; e.hold = ttlMs; return v;
        }, (err) => { failed(); throw err; }).finally(() => { e.p = null; });
      }
      return e.p;
    };
    const due = Date.now() - e.t >= e.hold;
    if (e.v === undefined) return refresh();
    if (changedAt && !e.p) {
      const at = changedAt();
      if (at > 0 && at >= e.from && Date.now() - e.t >= (Number(process.env.CEL_DASH_REREAD_FLOOR_MS) || 3000)) return refresh().catch(() => answer());
    }
    if (!due) return Promise.resolve(e.v);
    if (Date.now() - e.good >= 10 * ttlMs) return refresh().catch(() => answer());
    refresh().catch(() => {});
    return Promise.resolve(e.v);
  };
  return { cache, cached };
};
