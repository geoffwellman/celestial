import type { Home } from "../api"
import type { Decision, DecisionsFeed } from "../decisions"

export const home = (over: Partial<Home> = {}): Home => ({
  at: "2026-12-05T10:00:00.000Z",
  workspaces: ["alpha", "beta"],
  registry: ["alpha", "beta"],
  products: [
    {
      ws: "alpha",
      name: "widget",
      mode: "solo",
      repos: ["widget"],
      agent: { name: "widget-orch", status: "working", model: "omp/claude-opus", since: "2026-12-01T10:00:00.000Z", unread: 2 },
      lanes: [{ name: "widget-docs", lane: "docs", status: "idle" }],
      worktrees: 4,
      agents: { total: 3, working: 1, blocked: 0 },
      prs: { open: 2, approved: 1, changes: 1, draft: 0, conflicting: 0 },
    },
    {
      ws: "beta",
      name: "gadget",
      mode: "solo",
      repos: ["gadget"],
      agent: null,
      lanes: [],
      worktrees: null,
      agents: { total: 0, working: 0, blocked: 0 },
      prs: { open: 0, approved: 0, changes: 0, draft: 0, conflicting: 0 },
    },
  ],
  agents: [
    { name: "widget-orch", ws: "alpha", product: "widget", role: "product agent", status: "working", runtime: "omp", backend: "rex", model: "omp/claude-opus", since: "2026-12-01T10:00:00.000Z", unread: 2, branch: "ABC-1-x", pr: 7, repo: "widget" },
    { name: "widget-docs", ws: "alpha", product: "widget", role: "lane", lane: "docs", status: "idle", runtime: "pi", backend: "rex", model: null, since: null, unread: 0 },
    { name: "widget-pr-8-review", ws: "alpha", product: "widget", role: "reviewer", status: "blocked", runtime: "pi", backend: "rex", repo: "widget", pr: 8, title: "Fix the gadget" },
  ],
  prs: [
    { ws: "alpha", repo: "widget", number: 7, title: "Add the widget", url: "https://example.invalid/pr/7", branch: "ABC-1-x", review: "APPROVED", mergeable: "MERGEABLE", draft: false, product: "widget" },
    { ws: "alpha", repo: "widget", number: 8, title: "Fix the gadget", url: "https://example.invalid/pr/8", branch: "ABC-2-y", review: "CHANGES_REQUESTED", mergeable: "CONFLICTING", draft: false, waiting: ["widget-pr-8-review"], product: "widget" },
  ],
  needsYou: { total: 3, urgent: 1, by: [{ ws: "alpha", n: 2, urgent: 1 }, { ws: "beta", n: 1, urgent: 0 }] },
  usage: {
    summary: { at_risk: [{ who: "one@example.invalid", provider: "claude", window: "Week" }], orch: { serving: 1, of: 2 }, below_floor: 0, funded: 12.5, funded_by: [] },
    groups: [
      {
        provider: "claude",
        title: "Claude",
        accounts: [
          {
            who: "one@example.invalid",
            state: "",
            reason: "",
            at_risk: true,
            tags: ["orch"],
            windows: [
              { label: "5 hours", name: "5h", scope: null, used_pct: 40, projected_pct: 60, level: "ok", at_risk: false, resets: null },
              { label: "Week", name: "7d", scope: null, used_pct: 80, projected_pct: 130, level: "warn", at_risk: true, resets: null },
            ],
          },
        ],
      },
    ],
    balances: [{ provider: "openrouter", workspaces: ["alpha"], remaining: 12.5, vetoed: false }],
  },
  box: { host: "box-1", total_mb: 16384, used_pct: 50, agents_rss_mb: 4096 },
  loading: [],
  unavailable: [],
  ...over,
})

// One decision with every field of the shared contract, one as older records
// are (context, tradeoffs, no choice), two similar asks sharing a group key,
// and one routine notice.
export const decisionList = (): Decision[] => [
  {
    id: "1001",
    workspace: "alpha",
    title: "widget#31: migration renames a column",
    asker: "widget-orch",
    age_secs: 1500,
    urgent: true,
    blocks: "widget#31",
    prs: [{ ref: "widget#31", url: "https://example.invalid/pr/31" }],
    happened: "The implement step renamed invoices.total in one migration. Review approved it.",
    choice: "Merge the rename as it is, or split it so nothing reads a missing column?",
    if_ignored: "Nothing merges; this comes back tomorrow at 09:00.",
    context: "older words the card no longer needs",
    options: [
      { label: "Split it", tradeoff: "slower", effect: "Implement runs again; two PRs." },
      { label: "Merge as it is", tradeoff: "faster", effect: "Lands now; the 06:00 report fails until fixed." },
    ],
    recommended: 1,
  },
  {
    id: "1002",
    workspace: "beta",
    title: "Pick a release name",
    asker: "gadget-orch",
    age_secs: 3 * 86400,
    context: "The beta release needs a name before the notes go out, see https://example.invalid/notes.",
    options: [
      { label: "Comet", tradeoff: "short, used before" },
      { label: "Quasar", tradeoff: "new, longer" },
    ],
    recommended: 2,
  },
  {
    id: "1003",
    workspace: "alpha",
    title: "widget: react 20 upgrade",
    asker: "widget-orch",
    age_secs: 7200,
    blocks: "deploy",
    group_key: "react-20",
    choice: "Take the react 20 upgrade now?",
    options: [{ label: "Upgrade", effect: "One PR per repo, about 30 min each." }, { label: "Hold" }],
    recommended: 1,
  },
  {
    id: "1004",
    workspace: "alpha",
    title: "gadget-ui: react 20 upgrade",
    asker: "widget-orch",
    age_secs: 3600,
    group_key: "react-20",
    options: [{ label: "Hold" }, { label: "Upgrade" }],
  },
  { id: "1005", workspace: "alpha", title: "widget#30 landed", asker: "steward", age_secs: 600, routine: true, notice: "landed", options: [] },
]

export const decisionsFeed = (over: Partial<DecisionsFeed> = {}): DecisionsFeed => ({
  at: "2026-12-05T10:00:00.000Z",
  items: decisionList(),
  loading: [],
  unavailable: [],
  ...over,
})
