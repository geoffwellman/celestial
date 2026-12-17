// THE HOUSEKEEPER'S CHECK (templates/bots/housekeeper.yaml): over every repo
// on the box - PRs idle for more than 2 days, stale branches, main CI red,
// owner cards older than 2 days. It reads through `readers` (live ones call
// cel; the tests hand in fixtures) and answers a sorted list of findings,
// each with a steady id, so the same trouble is the same finding every hour
// and a report is made only when the list changes.
//
//   readers.repos()          -> [{ ws, repo, default_branch }]
//   readers.openPrs(r)       -> [{ number, title, updatedAt, draft, branch }]
//   readers.branches(r)      -> [{ name, lastCommitAt }]   (other than the default branch; a branch with an open PR is that PR's, not stale)
//   readers.mainCi(r)        -> 'green' | 'failing' | 'pending' | 'none' | 'unknown'
//   readers.cards()          -> [{ id, title, createdAt }]  the owner's open cards
export const DEFAULTS = { idle_pr_days: 2, stale_branch_days: 14, card_days: 2 };
const DAY = 86400000;
// over N days is compared in milliseconds; only the words floor
const age = (from, now) => now - Date.parse(from);
const whole = (ms) => Math.floor(ms / DAY);

export const housekeeperCheck = ({ readers, params = {}, now = () => Date.now() }) => async () => {
  const p = { ...DEFAULTS, ...params };
  const t = now();
  const out = [];
  for (const r of await readers.repos()) {
    const name = `${r.ws}/${r.repo}`;
    const prs = await readers.openPrs(r);
    for (const pr of prs) {
      if (pr.draft || !pr.updatedAt) continue;
      const ms = age(pr.updatedAt, t);
      if (ms > p.idle_pr_days * DAY) out.push({ id: `pr-idle:${name}#${pr.number}`, text: `${name}#${pr.number} "${pr.title}" has had no change for over ${whole(ms)} days` });
    }
    const withPr = new Set(prs.map((x) => x.branch).filter(Boolean));
    for (const b of await readers.branches(r)) {
      if (b.name === r.default_branch || withPr.has(b.name) || !b.lastCommitAt) continue;
      const ms = age(b.lastCommitAt, t);
      if (ms > p.stale_branch_days * DAY) out.push({ id: `branch-stale:${name}:${b.name}`, text: `${name} branch ${b.name} has had no commit for over ${whole(ms)} days` });
    }
    if ((await readers.mainCi(r)) === 'failing') out.push({ id: `main-red:${name}`, text: `${name} main has failing CI` });
  }
  for (const c of await readers.cards()) {
    if (!c.createdAt) continue;
    const ms = age(c.createdAt, t);
    if (ms > p.card_days * DAY) out.push({ id: `card-old:${c.id}`, text: `card "${c.title}" has waited over ${whole(ms)} days for you` });
  }
  return out.sort((a, b) => (a.id < b.id ? -1 : 1));
};
