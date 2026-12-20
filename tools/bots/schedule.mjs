// WHEN A BOT IS DUE (docs/bots.md "Running"). Pure: it reads a bot, its saved state and
// the events waiting, and says whether a round is due now and why. Nothing here starts
// anything.
//   scheduled  at the minute its cron names (the box's local time); a minute missed while
//              the box was down is run once, up to a day late
//   heartbeat  every_minutes after the last round ENDED, never while one runs
//   triggered  once for the events it waits for that have come since it last looked
const MIN = 60000;
const LOOKBACK = 24 * 60 * MIN;

const field = (f, lo, hi) => {
  const set = new Set();
  for (const part of f.split(',')) {
    const [range, step] = part.split('/');
    const n = step === undefined ? 1 : Number(step);
    let [a, b] = range === '*' ? [lo, hi] : range.split('-').map(Number);
    if (b === undefined) b = step === undefined ? a : hi;
    for (let v = a; v <= b; v += n) set.add(v);
  }
  return set;
};

// does the cron match this minute? A day of month and a weekday both given match on either, as cron does.
export const cronMatches = (cron, at) => {
  const f = cron.trim().split(/\s+/);
  const d = new Date(at);
  const dow = field(f[4], 0, 7); if (dow.has(7)) dow.add(0);
  const domStar = f[2] === '*'; const dowStar = f[4] === '*';
  const dom = field(f[2], 1, 31).has(d.getDate()); const wd = dow.has(d.getDay());
  const day = domStar && dowStar ? true : domStar ? wd : dowStar ? dom : dom || wd;
  return field(f[0], 0, 59).has(d.getMinutes()) && field(f[1], 0, 23).has(d.getHours())
    && field(f[3], 1, 12).has(d.getMonth() + 1) && day;
};

// the latest minute in (after, now] the cron names, as epoch ms, or null
export const cronLatest = (cron, after, now) => {
  const end = Math.floor(now / MIN) * MIN;
  const start = Math.max(Math.floor(after / MIN) * MIN + MIN, end - LOOKBACK);
  for (let t = end; t >= start; t -= MIN) if (cronMatches(cron, t)) return t;
  return null;
};

// the next minute after `from` the cron names (for the Bots page: "next run"), or null within a year
export const cronNext = (cron, from) => {
  const start = Math.floor(from / MIN) * MIN + MIN;
  for (let t = start, n = 0; n < 366 * 24 * 60; t += MIN, n++) if (cronMatches(cron, t)) return t;
  return null;
};

const lastEnd = (state) => {
  const r = (state.runs || []).filter((x) => x.outcome !== 'busy').slice(-1)[0];
  return r ? Date.parse(r.ended || r.at) : null;
};

// -> null (not due) or { trigger, firedAt?, events? }
export const dueNow = ({ bot, state, events = [], now }) => {
  const r = bot.run;
  if (r.mode === 'scheduled') {
    const m = cronLatest(r.cron, state.lastScheduled == null ? now - MIN : state.lastScheduled, now);
    return m == null ? null : { trigger: 'schedule', firedAt: m };
  }
  if (r.mode === 'heartbeat') {
    const end = lastEnd(state);
    return end == null || now >= end + r.every_minutes * MIN ? { trigger: 'heartbeat' } : null;
  }
  const { scope, watches } = bot;
  const watchesName = (names, name) => names?.includes('all') || names?.includes(name);
  const mine = events.filter(e => {
    if (!r.on.includes(e.event)) return false;
    if (scope.kind !== 'box' && scope.workspace !== e.workspace) return false;
    if (scope.kind === 'product' && scope.product !== e.product) return false;
    if (!e.repo && !e.product) return !e.event.startsWith('pr_');
    return (e.repo && watchesName(watches.repos, e.repo)) || (e.product && watchesName(watches.products, e.product));
  });
  return mine.length ? { trigger: `event:${[...new Set(mine.map((e) => e.event))].join(',')}`, events: mine } : null;
};

// when the next round will be, or what it waits for: the Bots page's words
export const nextOf = ({ bot, state, now }) => {
  const r = bot.run;
  if (r.mode === 'scheduled') return { at: cronNext(r.cron, now) };
  if (r.mode === 'heartbeat') { const e = lastEnd(state); return { at: e == null ? now : Math.max(now, e + r.every_minutes * MIN) }; }
  return { waitsFor: r.on };
};
