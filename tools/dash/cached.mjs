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
import { statSync } from 'node:fs';

// The stamp of the files a read comes from (stat only): equal stamps, unchanged files.
// Include file identity: an atomic replacement can preserve both size
// and mtime. Missing halt markers are normal, not exceptional, on every tick.
export const stampOf = (paths) => paths.map((p) => {
  try {
    const st = statSync(p, { throwIfNoEntry: false });
    if (st) return `${p}:${st.ino}:${st.mtimeMs}:${st.ctimeMs}:${st.size}`;
  } catch { /* unavailable */ }
  return `${p}:-`;
}).join('|');

// `owed(key, at)` is told when an ask is answered with the last good value though its source has moved: a read is
// running, or the re-read floor is not over. `at` is when asking again can give the change. After a read that failed
// nothing is owed: said, the page would ask, the ask would run it again, and so on for as long as a page is open.
export const createCached = ({ owed = () => {} } = {}) => {
  const cache = {};
  // `changedAt` (b167): a stamp of the files the read comes from, stat only, taken BEFORE each read and kept
  // with it. An ask whose stamp differs finds the answer stale whatever its age (not more than once in the
  // re-read floor): the read is made again and awaited, so the ask gets the change. A stamp, not a file's mtime
  // against the clock, so a coarse file clock or an mv of an older file hides nothing. Unchanged files leave
  // the answer for its whole TTL, and nothing is spawned. A read that failed is not tried again for min(ttl, 60 s).
  // `join` (b108), for a read whose caller names it in `loading` when it is slow: an ask that finds the source moved and a
  // read running waits for that read, as v2's `slow` does - the value from before it, given at once, would read as the whole
  // answer. A read that began before the newest change does not have it: the ask then waits for one more, and only one.
  // Without `join` such an ask gets the last good value and `owed` tells the page (the roster: Home keeps the one it has).
  const cached = (key, ttlMs, fn, empty, changedAt = null, { join = false } = {}) => {
    const e = cache[key] || (cache[key] = { v: undefined, t: 0, began: 0, good: 0, hold: 0, p: null, probe: null, at: null, bad: false });
    const answer = () => (e.v === undefined ? empty : e.v);
    const refresh = () => {
      if (!e.p) {
        const failed = () => { e.bad = true; if (e.v !== undefined) { e.t = Date.now(); e.hold = Math.min(ttlMs, 60000); } };
        const probe = changedAt ? changedAt() : null;
        e.began = Date.now(); e.at = probe;
        e.p = Promise.resolve().then(fn).then((v) => {
          if (v === undefined) { failed(); return answer(); }
          e.t = Date.now(); e.good = e.t; e.probe = probe; e.bad = false; e.v = v; e.hold = ttlMs; return v;
        }, (err) => { failed(); throw err; }).finally(() => { e.p = null; });
      }
      return e.p;
    };
    // the floor is from the read's start, as v2's `slow` has it: from its end, a read slow on a busy box adds itself twice
    const freeAt = () => (e.bad ? e.t + e.hold : e.began + (Number(process.env.CEL_DASH_REREAD_FLOOR_MS) || 3000));
    if (join && e.p && changedAt && changedAt() !== e.probe) {
      if (e.at === changedAt()) return e.v === undefined ? e.p : e.p.catch(() => answer());
      const next = () => {
        if (cache[key] !== e) return cached(key, ttlMs, fn, empty, changedAt, { join });  // dropped meanwhile: read afresh
        if (e.p) return e.v === undefined ? e.p : e.p.catch(() => answer());  // began after the read this ask joined
        if (e.v === undefined || changedAt() === e.probe) return answer();
        if (Date.now() >= freeAt()) return refresh().catch(() => answer());
        if (!e.bad) owed(key, freeAt());
        return answer();
      };
      return e.p.then(next, (err) => { if (e.v === undefined) throw err; return next(); });
    }
    const due = Date.now() - e.t >= e.hold;
    if (e.v === undefined) return refresh();
    if (changedAt && changedAt() !== e.probe) {
      const free = freeAt();
      if (e.p) e.p.catch(() => {}).then(() => { if (!e.bad) owed(key, Date.now()); });
      else if (Date.now() >= free || !e.t) return refresh().catch(() => answer());
      else if (!e.bad) owed(key, free);
    }
    if (!due) return Promise.resolve(e.v);
    if (Date.now() - e.good >= 10 * ttlMs) return refresh().catch(() => answer());
    refresh().catch(() => {});
    return Promise.resolve(e.v);
  };
  return { cache, cached };
};
