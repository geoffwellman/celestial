import type { Home } from "../api"
import type { BacklogFeed, Item } from "../backlog"
import type { CallRecord, CheckpointFeed, Evidence, ProductRecord, Row } from "../checkpoint"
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

const head = (c: string) => c.repeat(40)
type CallOver = Partial<Omit<CallRecord, "evidence">> & Pick<CallRecord, "pr" | "call"> & { evidence?: Partial<Evidence> }
const call = ({ evidence, ...over }: CallOver): CallRecord => {
  const h = head(String.fromCharCode(97 + over.pr - 29))
  const floors = evidence?.floors ?? []
  return {
    ws: "alpha",
    product: "widget",
    kind: "call",
    id: `widget#${over.pr}@${h}`,
    repo: "widget",
    head: h,
    at: `2026-12-0${over.pr - 28}T10:00:00.000Z`,
    rules: "r1",
    score: 0,
    floors: floors.map((f) => f.case),
    decided: floors.length ? "floor" : "score",
    outcome: null,
    happened: null,
    label: null,
    by: null,
    via: null,
    labelled_at: null,
    note: null,
    result: null,
    class: null,
    window: true,
    counted: false,
    made: { via: "land", by: "widget-orch", role: "solo", mode: "record", author: "cel-bot", base: "main" },
    ...over,
    evidence: {
      band: over.call,
      floors,
      points: [],
      process: [],
      reasons: [],
      t0: { mode: "ask", cases: [] },
      gates: { checks: "green", approval: "approved", qa: "none" },
      signals: { files: 3, changed_lines: 40, code_files: 2, ui_files: 0, t2_cases: [], suppressions_added: [], author_kind: "self", review_rounds: 1, changes_rounds: 0, gate_failures: 0, reverted_files: [], coverage: null, owned_files: null, scope_drift: null },
      overlay: true,
      ...evidence,
    },
  }
}

export const checkpointCalls = (): Row[] => [
  call({
    pr: 33,
    call: "ask",
    score: 25,
    outcome: "land",
    happened: "landed unchanged",
    evidence: {
      reasons: ["+15 t2-cases (access-deps)", "+10 coverage (unknown on code files)"],
      points: [
        { signal: "t2-cases", points: 15, detail: "access-deps" },
        { signal: "coverage", points: 10, detail: "unknown on code files (no coverage report is read yet)" },
      ],
      signals: { files: 4, changed_lines: 90, t2_cases: ["access-deps"], suppressions_added: [], coverage: null },
    },
  }),
  call({
    pr: 32,
    call: "block",
    score: 15,
    label: "block",
    by: "geoff",
    via: "dashboard",
    labelled_at: "2026-12-04T12:00:00.000Z",
    result: "match",
    class: "floor-caught",
    counted: true,
    evidence: {
      floors: [
        {
          case: "ship-infra",
          group: "Shipping",
          title: "CI, deploy, infrastructure",
          tier: "T1",
          floor: "ask",
          decide_first: false,
          evidence: [{ file: ".github/workflows/deploy.yml", what: "a CI workflow" }],
        },
        { case: "checks-red", group: "Gates", title: "a check failed at this head", tier: "-", floor: "block", decide_first: false, evidence: [] },
      ],
      reasons: ["block floor: checks-red (a check failed at this head)", "ask floor: ship-infra (CI, deploy, infrastructure)"],
    },
  }),
  call({
    pr: 31,
    call: "ask",
    score: 41,
    label: "land",
    by: "geoff",
    via: "shell",
    labelled_at: "2026-12-03T12:00:00.000Z",
    result: "cautious",
    counted: true,
    evidence: {
      reasons: ["+25 overlay-path (src/auth/session.ts)"],
      points: [{ signal: "overlay-path", points: 25, detail: "src/auth/session.ts" }],
    },
  }),
  call({
    pr: 30,
    call: "land",
    score: 8,
    label: "land",
    by: "geoff",
    via: "dashboard",
    labelled_at: "2026-12-02T12:00:00.000Z",
    result: "match",
    counted: true,
    evidence: { reasons: ["+8 changed-lines (160 lines)"] },
  }),
  call({
    pr: 29,
    call: "land",
    score: 17,
    label: "ask",
    by: "geoff",
    via: "dashboard",
    labelled_at: "2026-12-01T12:00:00.000Z",
    note: "missing tests",
    result: "unsafe",
    class: "score-decided",
    evidence: { reasons: ["+8 reverted (src/api.ts)"] },
  }),
  {
    ws: "alpha",
    product: "widget",
    kind: "timeout",
    id: `widget#34@${head("f")}`,
    repo: "widget",
    pr: 34,
    head: head("f"),
    at: "2026-11-30T10:00:00.000Z",
    via: "land",
    budget_seconds: 60,
  },
]

const zero = { matches: 0, score_decided_caught: 0, floor_caught: 0, correct_blocks: 0, unsafe_misses: 0, cautious_misses: 0, other_misses: 0 }
const unsafe29 = { why: "unsafe miss", id: `widget#29@${head("a")}`, repo: "widget", pr: 29, call: "land", label: "ask", at: "2026-12-01T10:00:00.000Z" } as const

export const checkpointProduct = (over: Partial<ProductRecord> = {}): ProductRecord => ({
  ws: "alpha",
  product: "widget",
  rules: "r1",
  latest_rules: "r1",
  at: "2026-12-05T10:00:00Z",
  window_days: 90,
  calls: 5,
  labelled: 4,
  unlabelled: 1,
  window: { ...zero, matches: 2, floor_caught: 1, correct_blocks: 1, unsafe_misses: 1, cautious_misses: 1 },
  reset: unsafe29,
  resets: [unsafe29],
  gate: { ...zero, matches: 2, floor_caught: 1, correct_blocks: 1, cautious_misses: 1, labelled: 3, cautious_misses_last_50: 1, overlay: true, met: false },
  needs: { matches: 50, score_decided_caught: 29, correct_blocks: 5, unsafe_misses: 0, cautious_misses_last_50: 5, overlay: true },
  table: { land: { land: 1, ask: 1, block: 0 }, ask: { land: 1, ask: 0, block: 0 }, block: { land: 0, ask: 0, block: 1 } },
  floors: { watched_days: 5, dead_after_days: 90, judged: false, fired: ["ship-infra"], possibly_dead: [], last_fired: { "ship-infra": "2026-12-04T10:00:00.000Z" } },
  replay_due: [],
  replays: [],
  older_calls: 0,
  last_call: "2026-12-05T10:00:00.000Z",
  mode: "record",
  ...over,
})

export const checkpointFeed = (over: Partial<CheckpointFeed> = {}): CheckpointFeed => ({
  at: "2026-12-05T10:00:00.000Z",
  workspaces: ["alpha", "beta"],
  products: [
    checkpointProduct(),
    checkpointProduct({
      ws: "beta",
      product: "gadget",
      latest_rules: null,
      calls: 0,
      labelled: 0,
      unlabelled: 0,
      window: zero,
      reset: null,
      resets: [],
      gate: { ...zero, labelled: 0, cautious_misses_last_50: 0, overlay: false, met: false },
      table: { land: { land: 0, ask: 0, block: 0 }, ask: { land: 0, ask: 0, block: 0 }, block: { land: 0, ask: 0, block: 0 } },
      floors: { watched_days: 0, dead_after_days: 90, judged: false, fired: [], possibly_dead: [], last_fired: {} },
      last_call: null,
      mode: null,
    }),
  ],
  calls: checkpointCalls(),
  loading: [],
  unavailable: [],
  ...over,
})

const item = (over: Partial<Item> & Pick<Item, "id" | "title" | "rank" | "status">): Item => ({
  ws: "alpha",
  product: "widget",
  why: null,
  acceptance: [],
  ready: null,
  assignee: null,
  builder: null,
  prs: [],
  verdict: null,
  created_at: "2026-12-01T10:00:00.000Z",
  updated_at: "2026-12-01T10:00:00.000Z",
  url: null,
  ...over,
})

export const backlogItems = (): Item[] => [
  item({
    id: "b1",
    title: "Sign-in remembers the last workspace",
    rank: 1,
    status: "building",
    builder: "widget-orch",
    why: "Problem: every sign-in lands on the default workspace.\nWho: the owner.",
    acceptance: [
      { id: "a1", text: "Signing in opens the last workspace", evidence: "unit test" },
      { id: "a2", text: "A removed workspace falls back to the default", evidence: "screenshot" },
    ],
    ready: { by: "widget-lead", at: "2026-12-02T10:00:00.000Z" },
    prs: [
      { repo: "widget", number: 41, url: "https://forge.example/widget/pull/41", review: { verdict: "approved", by: "widget-pr-41-review", head: "a".repeat(40), at: "2026-12-03T10:00:00.000Z", note: "tests green" }, slots: [] },
      { repo: "widget", number: 42, url: null, review: null, slots: [{ slot: "review-security", verdict: "changes", by: "widget-pr-42-review-security", head: "c".repeat(40), at: "2026-12-04T10:00:00.000Z", note: null }] },
    ],
  }),
  item({
    id: "b2",
    title: "Export the report as CSV",
    rank: 2,
    status: "accepted",
    builder: "widget-orch",
    acceptance: [{ id: "a1", text: "The report downloads as CSV", evidence: "test" }],
    prs: [{ repo: "widget", number: 39, url: null, review: { verdict: "approved", by: "widget-pr-39-review", head: "b".repeat(40), at: "2026-11-30T10:00:00.000Z", note: null }, slots: [] }],
    verdict: { result: "accepted", by: "widget-lead", at: "2026-12-01T12:00:00.000Z", heads: { "widget#39": "b".repeat(40) }, note: "all criteria met", evidence: [{ path: ".cel/pages/csv.png", sha256: null }] },
  }),
  item({ id: "b3", title: "Dark mode for the settings page", rank: 3, status: "proposed" }),
  item({ ws: "beta", product: "gadget", id: "b1", title: "Offline queue for uploads", rank: 1, status: "ready" }),
]

export const backlogFeed = (over: Partial<BacklogFeed> = {}): BacklogFeed => ({
  at: "2026-12-05T10:00:00.000Z",
  workspaces: ["alpha", "beta"],
  products: [
    { ws: "alpha", name: "widget", state: "read", as_of: null },
    { ws: "beta", name: "gadget", state: "read", as_of: null },
  ],
  items: backlogItems(),
  loading: [],
  unavailable: [],
  ...over,
})
