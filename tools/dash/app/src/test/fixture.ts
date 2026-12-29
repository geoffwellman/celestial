import type { AccountsFeed } from "../accounts"
import type { Home } from "../api"
import type { BacklogFeed, Item } from "../backlog"
import type { CallRecord, CheckpointFeed, Evidence, ProductRecord, Row, UnavailableProduct } from "../checkpoint"
import type { Decision, DecisionsFeed } from "../decisions"
import type { Checked, Pipeline, PipelineFile, PipelineStep, PipelinesFeed } from "../pipelines"
import type { Pane, Run, RunRow, RunsFeed, SharedAgent, SharedFeed, Step } from "../runs"
import type { ShellData } from "../shell"
import type { NewsFeed } from "../activity"
import docs from "../../../../../docs/pipelines.md?raw"
// @ts-expect-error the server's own module, plain JavaScript
import { riskFirst, riskPart } from "../../../risk.mjs"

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
    { name: "widget-orch", ws: "alpha", product: "widget", role: "product agent", status: "working", runtime: "omp", backend: "rex", model: "omp/claude-opus", since: "2026-12-01T10:00:00.000Z", unread: 2, branch: "ABC-1-x", pr: 7, repo: "widget", class: "product", host: "box", rex_window: "window:01a2-orch", rex_host: "widget", memory_mb: 1458, pool: "personal", pool_applied: false },
    { name: "widget-docs", ws: "alpha", product: "widget", role: "lane", lane: "docs", status: "idle", runtime: "pi", backend: "rex", model: null, since: null, unread: 0, class: "product", host: "box", memory_mb: 120, pool: null, pool_applied: false },
    { name: "widget-pr-8-review", ws: "alpha", product: "widget", role: "reviewer", status: "blocked", runtime: "pi", backend: "rex", repo: "widget", pr: 8, title: "Fix the gadget", class: "one-time", host: "box", memory_mb: 111, pool: null, pool_applied: false },
  ],
  prs: [
    { ws: "alpha", repo: "widget", number: 7, title: "Add the widget", url: "https://example.invalid/pr/7", branch: "ABC-1-x", review: "APPROVED", mergeable: "MERGEABLE", draft: false, checks: "green", product: "widget" },
    { ws: "alpha", repo: "widget", number: 8, title: "Fix the gadget", url: "https://example.invalid/pr/8", branch: "ABC-2-y", review: "CHANGES_REQUESTED", mergeable: "CONFLICTING", draft: false, checks: "failing", waiting: ["widget-pr-8-review"], product: "widget" },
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
    source: null,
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
    source: "owner",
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
    source: "owner",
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
    source: "owner",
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
    source: "owner",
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

const zero = { matches: 0, matches_outcome: 0, matches_owner: 0, score_decided_caught: 0, floor_caught: 0, correct_blocks: 0, unsafe_misses: 0, cautious_misses: 0, other_misses: 0 }
const unsafe29 = { why: "unsafe miss", id: `widget#29@${head("a")}`, repo: "widget", pr: 29, call: "land", label: "ask", at: "2026-12-01T10:00:00.000Z" } as const

export const checkpointProduct = (over: Partial<ProductRecord> = {}): ProductRecord => ({
  ws: "alpha",
  product: "widget",
  rules: "r1",
  latest_rules: "r1",
  at: "2026-12-05T10:00:00Z",
  window_days: 90,
  outcome_days: 14,
  calls: 5,
  labelled: 4,
  unlabelled: 1,
  no_label: 1,
  outcome_misses: 0,
  window: { ...zero, matches: 2, matches_owner: 2, floor_caught: 1, correct_blocks: 1, unsafe_misses: 1, cautious_misses: 1 },
  reset: unsafe29,
  resets: [unsafe29],
  gate: { ...zero, matches: 2, matches_owner: 2, floor_caught: 1, correct_blocks: 1, cautious_misses: 1, labelled: 3, cautious_misses_last_50: 1, overlay: true, met: false },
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

// The checkpoint's whole feed as the server holds it (tools/dash/v2.mjs checkpointFeed). A page is never sent it: it is sent
// what tools/dash/risk.mjs cuts from it, and the tests' server answers with those same functions.
export interface CheckpointWhole extends Omit<CheckpointFeed, "products" | "calls" | "first"> {
  products: (ProductRecord | UnavailableProduct)[]
  calls: Row[]
}
export const checkpointWhole = (over: Partial<CheckpointWhole> = {}): CheckpointWhole => ({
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
      no_label: 0,
      outcome_misses: 0,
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

export const checkpointFeed = (whole: CheckpointWhole = checkpointWhole()): CheckpointFeed => riskFirst(whole)

// GET /api/v2/checkpoint and its parts; `cards` are the open decision cards
export const checkpointAnswer = (url: string, whole: CheckpointWhole = checkpointWhole(), cards: Decision[] = []): Response => {
  const { pathname, searchParams } = new URL(url, "http://localhost")
  const part = pathname.split("/")[4]
  const answer = part ? riskPart(part, whole, searchParams, cards) : riskFirst(whole)
  return answer ? Response.json(answer) : new Response("not in the checkpoint record", { status: 404 })
}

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

// the whole feed the server holds (its items with their why, criteria and history): the tests serve its parts from it
export type WholeBacklogFeed = Omit<BacklogFeed, "items" | "stamp"> & { items: Item[] }

export const backlogFeed = (over: Partial<WholeBacklogFeed> = {}): WholeBacklogFeed => ({
  at: "2026-12-05T10:00:00.000Z",
  workspaces: ["alpha", "beta"],
  products: [
    { ws: "alpha", name: "widget", state: "read", as_of: null, done: 1 },
    { ws: "beta", name: "gadget", state: "read", as_of: null, done: 0 },
  ],
  items: backlogItems(),
  loading: [],
  unavailable: [],
  unreadable: [],
  ...over,
})

const H1 = "4f2a9c1e0b7d3a5f6c8e9d0a1b2c3d4e5f607182"
const H2 = "9b7d3e0f1a2c4b6d8e0f1a3c5b7d9e1f2a4c6b8d"
const CRITERIA = [{ id: "a1", text: "The report downloads as CSV" }]

const step = (over: Partial<Step> & Pick<Step, "id" | "kind">): Step => ({
  name: null, about: null, state: "pending", lifespan: null, owner: null, agent: null, decision: null, run: null, runs_on: "host",
  when_paths: [], rounds: 0, max_rounds: null, budget_usd: null, timeout_secs: 3600, cost_usd: 0, active_secs: 0, started_at: null,
  ended_at: null, queued: null, reason: null, takes: [], returns: [], handover: null, verdicts: [], next: [], unmatched: "park", ...over,
})

export const runSteps = (): Step[] => [
  step({
    id: "intake", name: "Intake", kind: "agent", state: "returned", lifespan: "long-lived", owner: "product-agent", agent: "widget-orch",
    rounds: 1, active_secs: 120, started_at: "2026-12-08T09:00:05+00:00", ended_at: "2026-12-08T09:02:05+00:00",
    takes: [{ name: "request", type: "text", value: "Export the report as CSV", from: "input" }],
    returns: [{ name: "acceptance_criteria", type: "criterion[]" }, { name: "task", type: "text" }],
    handover: { acceptance_criteria: CRITERIA, task: "Export the report as CSV" },
  }),
  step({
    id: "implement", name: "Implement", kind: "agent", state: "returned", lifespan: "long-lived", owner: "product-agent", agent: "widget-orch",
    rounds: 2, max_rounds: 3, cost_usd: 1.12, active_secs: 2460, timeout_secs: 7200, started_at: "2026-12-08T09:30:00+00:00", ended_at: "2026-12-08T09:41:00+00:00",
    takes: [{ name: "acceptance_criteria", type: "criterion[]", value: CRITERIA, from: "intake" }, { name: "task", type: "text", value: "Export the report as CSV", from: "intake" }],
    returns: [{ name: "head", type: "sha" }, { name: "pr", type: "pr" }, { name: "summary", type: "text" }],
    handover: { head: H2, pr: "widget#7", summary: "Streams the rows instead of buffering them" },
  }),
  step({
    id: "review", name: "Review", kind: "agent", state: "running", lifespan: "long-lived", owner: "product-agent", agent: "widget-orch",
    rounds: 2, active_secs: 600, started_at: "2026-12-08T09:42:00+00:00",
    takes: [{ name: "acceptance_criteria", type: "criterion[]", value: CRITERIA, from: "intake" }, { name: "head", type: "sha", value: H2, from: "implement" }, { name: "pr", type: "pr", value: "widget#7", from: "implement" }],
    returns: [{ name: "findings", type: "finding[]" }, { name: "scope_drift", type: "none|scope|size" }, { name: "verdict", type: "approved|changes" }],
    handover: { findings: [{ severity: "major", text: "The export buffers every row", place: "lib/export.ts" }], scope_drift: "none", verdict: "changes" },
    verdicts: [{ verdict: "changes", head: H1, note: "buffers every row", by: "widget-pr-7-review", at: "2026-12-08T09:29:00+00:00" }],
    next: [
      { if: "verdict=changes", to: "implement", limit: null, back_edge: true, limit_key: "steps.implement.max_rounds", used: 2, may: 3 },
      { if: "scope_drift!=none", to: "ask", limit: null, back_edge: false, limit_key: null, used: null, may: null },
    ],
  }),
  step({
    id: "qa", name: "QA", kind: "agent", lifespan: "one-time", runs_on: { sandbox: "daytona", image: "platform", size: null }, budget_usd: 1.5, max_rounds: 2,
    takes: [{ name: "pr", type: "pr", value: "widget#7", from: "implement" }], returns: [{ name: "outcome", type: "pass|fail|untraceable" }],
    next: [{ if: "outcome=fail", to: "implement", limit: null, back_edge: true, limit_key: "steps.implement.max_rounds", used: 2, may: 3 }],
  }),
  step({ id: "checkpoint", name: "Risk checkpoint", kind: "decision", decision: { call: "checkpoint", rules: "r1", mode: "record-only" } }),
  step({ id: "land", name: "Land", kind: "script", run: "cel pr land {pr}", timeout_secs: 600, takes: [{ name: "pr", type: "pr", value: "widget#7", from: "implement" }] }),
]

export const run = (over: Partial<Run> = {}): Run => ({
  ws: "alpha", product: "widget", id: "261208-090000-a1b2", status: "running", at: "review", start: "owner",
  input: { request: "Export the report as CSV" }, created_at: "2026-12-08T09:00:00+00:00", created_by: "owner",
  updated_at: "2026-12-08T09:42:00+00:00", events: 18, cost_usd: 1.12, active_secs: 3180,
  limits: { budget_usd: 6, active_time_secs: 10800, back_edges: { used: 0, may: 3 } },
  steps: runSteps(),
  moves: [
    { from: "intake", to: "implement", rule: null, if: null, reason: null, limit: null, then: null, by: "steward", at: "2026-12-08T09:02:10+00:00" },
    { from: "review", to: "implement", rule: 0, if: "verdict=changes", reason: null, limit: null, then: null, by: "steward", at: "2026-12-08T09:29:05+00:00" },
  ],
  decisions: [], problems: [], halted: null, halt_card: null, card: null, parked_at: null,
  said: "running, review is running (round 2)", record: "/ws/alpha/.cel/runs/widget/261208-090000-a1b2/events.jsonl",
  log: [
    { seq: 15, at: "2026-12-08T09:02:10+00:00", by: "steward", event: "moved", from: "intake", to: "implement" },
    { seq: 16, at: "2026-12-08T09:29:05+00:00", by: "steward", event: "moved", from: "review", to: "implement", rule: 0, if: "verdict=changes" },
    { seq: 17, at: "2026-12-08T09:41:00+00:00", by: "steward", event: "cost", step: "implement", usd: 1.12 },
    { seq: 18, at: "2026-12-08T09:42:00+00:00", by: "steward", event: "step_started", step: "review" },
  ],
  earlier: 14, read_at: "2026-12-08T09:52:00+00:00", queued_said: null,
  ...over,
})

export const runRow = (over: Partial<RunRow> = {}): RunRow => ({
  ws: "alpha", product: "widget", id: "261208-090000-a1b2", status: "running", at: "review", cost_usd: 1.12,
  created_at: "2026-12-08T09:00:00+00:00", updated_at: "2026-12-08T09:42:00+00:00", input: { request: "Export the report as CSV" },
  said: "running, review is running (round 2)", card: null,
  steps: ["returned", "returned", "running", "pending", "pending", "pending"], start: "owner", active_secs: 3180, budget_usd: 6, ...over,
})

export const runsFeed = (over: Partial<RunsFeed> = {}): RunsFeed => ({
  at: "2026-12-08T09:52:00.000Z",
  workspaces: ["alpha", "beta"],
  latest: 20,
  products: [
    { ws: "alpha", name: "widget", state: "read", pipeline: "valid", problems: 0 },
    { ws: "beta", name: "gadget", state: "read", pipeline: "none", problems: 0 },
  ],
  runs: [
    runRow(),
    runRow({ id: "261208-091000-c3d4", status: "waiting", at: null, updated_at: "2026-12-08T09:20:00+00:00", input: { request: "Add a dark mode" },
      said: "waiting on the owner's decision card 1765001", card: "1765001" }),
    runRow({ id: "261208-080000-e5f6", status: "done", at: null, updated_at: "2026-12-08T09:50:00+00:00", input: { request: "Rename the settings page" }, said: "done" }),
  ],
  loading: [],
  unavailable: [],
  refusal: null,
  recurring: [],
  ...over,
})

export const pane = (over: Partial<Pane> = {}): Pane => ({
  at: "2026-12-08T09:52:00.000Z", step: "review", agent: "widget-orch", live: true, backend: "rex",
  text: "reading widget#7 at 9b7d3e0\n<b>not markup</b>", earlier: 0,
  open: { app: "Rex", command: "rex focus -s session:fake0001 block:fake0003", target: "rex/session:fake0001/block:fake0003" }, ...over,
})

// What `cel shared list --json` gives (docs/shared-agents.md "Listing"):
// the reviewer taking jobs, one running, two products waiting, four ended
export const sharedAgent = (over: Partial<SharedAgent> = {}): SharedAgent => ({
  name: "reviewer", kind: "reviewer", focus: null, about: "Reviews a run's PR at its exact head, for any product.", concurrency: 1,
  state: "taking jobs", stopped: null,
  jobs: [
    { ws: "alpha", product: "widget", run: "261208-094000-b7c8", step: "review", round: 1, pr: "widget#9", head: H2, job: "reviewer-j4",
      state: "started", since: "2026-12-08T09:44:00+00:00" },
  ],
  queue: [
    { ws: "alpha", product: "widget", waiting: 2, oldest: "2026-12-08T09:41:00+00:00" },
    { ws: "beta", product: "gadget", waiting: 1, oldest: "2026-12-08T09:43:00+00:00" },
  ],
  recent: [
    { ws: "alpha", product: "widget", run: "261208-080000-e5f6", step: "review", round: 1, pr: "widget#6", head: H1, job: "reviewer-j3",
      outcome: "done", why: null, verdict: "approved", ended: "2026-12-08T09:38:00+00:00", took_secs: 720 },
    { ws: "beta", product: "gadget", run: "261208-070000-d4e5", step: "review", round: 2, pr: "gadget#3", head: H2, job: "reviewer-j2",
      outcome: "failed", why: "its job's session reviewer-j2 is gone", verdict: null, ended: "2026-12-08T09:20:00+00:00", took_secs: 300 },
    { ws: "alpha", product: "widget", run: "261208-060000-c3a1", step: "review", round: 1, pr: "widget#5", head: H1, job: null,
      outcome: "cancelled", why: "its run no longer waits for it", verdict: null, ended: "2026-12-08T09:10:00+00:00", took_secs: null },
    { ws: "alpha", product: "widget", run: "261208-050000-b2f0", step: "review", round: 1, pr: "widget#4", head: H2, job: "reviewer-j1",
      outcome: "done", why: null, verdict: "changes", ended: "2026-12-08T08:50:00+00:00", took_secs: 2460 },
  ],
  unread: [],
  ...over,
})

export const sharedFeed = (over: Partial<SharedFeed> = {}): SharedFeed => ({
  at: "2026-12-08T09:52:00.000Z", file: "/box/.local/share/cel/shared/agents.yaml", agents: [sharedAgent()], error: null, loading: [], ...over,
})

const pstep = (over: Partial<PipelineStep> & Pick<PipelineStep, "id" | "kind">): PipelineStep => ({
  name: null, about: null, lifespan: null, owner: null, profile: null, decision: null, run: null, runs_on: "host", when_paths: [],
  max_rounds: null, budget_usd: null, timeout_secs: 3600, takes: [], returns: [], next: [], unmatched: "park", ...over,
})

export const pipeline = (over: Partial<Pipeline> = {}): Pipeline => ({
  product: "widget", version: 1, about: "How a change to widget goes from an ask to main.", start: ["owner"],
  input: [{ name: "request", type: "text" }], output: ["pr"],
  limits: { budget_usd: 6, active_time_secs: 10800, back_edges: 3 },
  steps: [
    pstep({ id: "intake", name: "Intake", kind: "agent", lifespan: "long-lived", owner: "product-agent", about: "The product agent turns the ask into a typed handover.",
      takes: [{ name: "request", type: "text" }], returns: [{ name: "acceptance_criteria", type: "criterion[]" }, { name: "task", type: "text" }] }),
    pstep({ id: "implement", name: "Implement", kind: "agent", lifespan: "one-time", profile: "opus-pi", about: "A short-lived agent builds the change.",
      runs_on: { sandbox: "daytona", image: "code", size: null }, budget_usd: 2.5, max_rounds: 3, timeout_secs: 7200,
      takes: [{ name: "acceptance_criteria", type: "criterion[]" }, { name: "task", type: "text" }],
      returns: [{ name: "head", type: "sha" }, { name: "pr", type: "pr" }, { name: "summary", type: "text" }] }),
    pstep({ id: "review", name: "Review", kind: "agent", lifespan: "long-lived", owner: "reviewer",
      takes: [{ name: "head", type: "sha" }, { name: "pr", type: "pr" }], returns: [{ name: "verdict", type: "approved|changes" }],
      next: [{ if: "verdict=changes", to: "implement", limit: null, back_edge: true }] }),
    pstep({ id: "checkpoint", name: "Risk checkpoint", kind: "decision", decision: { call: "checkpoint", rules: "r1", mode: "record-only" },
      takes: [{ name: "pr", type: "pr" }], returns: [{ name: "call", type: "land|ask|block" }, { name: "score", type: "number" }, { name: "reasons", type: "text[]" }] }),
    pstep({ id: "land", name: "Land", kind: "script", run: "cel pr land {pr}", timeout_secs: 600, takes: [{ name: "pr", type: "pr" }] }),
  ],
  recurring: [
    { id: "reviewer", about: "Reviews each widget PR at its exact head.", trigger: "pr_head", runs_on: "host", profile: null, budget_usd: null },
    { id: "nightly-qa", about: null, trigger: "cron 0 2 * * *", runs_on: { sandbox: "daytona", image: "platform", size: null }, profile: "sonnet", budget_usd: 1 },
  ],
  ...over,
})

export const PIPELINE_TEXT = "pipeline: widget\nversion: 1\nlimits: { budget_usd: 6, active_time_secs: 3h, back_edges: 3 }\nsteps:\n  - id: intake\n"

// docs/pipelines.md's example, Celestial's own pipeline, as the docs give it,
// and as cel reads it
export const EXAMPLE_TEXT = /```yaml\n([\s\S]*?)```/.exec(docs)![1]

export const examplePipeline = (): Pipeline =>
  pipeline({
    product: "celestial",
    steps: [
      pstep({ id: "intake", name: "Intake", kind: "agent", lifespan: "long-lived", owner: "product-agent", unmatched: "ask",
        returns: [{ name: "task", type: "text" }, { name: "acceptance_criteria", type: "criterion[]" }] }),
      pstep({ id: "implement", name: "Implement", kind: "agent", lifespan: "one-time", profile: "opus-pi", runs_on: { sandbox: "daytona", image: "code", size: null },
        max_rounds: 3, returns: [{ name: "pr", type: "pr" }, { name: "head", type: "sha" }, { name: "summary", type: "text" }] }),
      pstep({ id: "review", name: "Review", kind: "agent", lifespan: "long-lived", owner: "reviewer",
        returns: [{ name: "verdict", type: "approved|changes" }, { name: "findings", type: "finding[]" }, { name: "scope_drift", type: "none|scope|size|non_convergence" }],
        next: [{ if: "verdict=changes", to: "implement", limit: null, back_edge: true }, { if: "scope_drift!=none", to: "ask", limit: null, back_edge: false }] }),
      pstep({ id: "qa", name: "QA", kind: "agent", lifespan: "one-time", runs_on: { sandbox: "daytona", image: "platform", size: null }, max_rounds: 2,
        returns: [{ name: "outcome", type: "pass|fail|untraceable" }],
        next: [{ if: "outcome=fail", to: "implement", limit: null, back_edge: true }, { if: "outcome=untraceable", to: "ask", limit: null, back_edge: false }] }),
      pstep({ id: "checkpoint", name: "Risk checkpoint", kind: "decision", decision: { call: "checkpoint", rules: "r1", mode: "record-only" },
        next: [{ if: "call=ask", to: "ask", limit: null, back_edge: false }, { if: "call=block", to: "park", limit: null, back_edge: false }] }),
      pstep({ id: "land", name: "Land", kind: "script", run: "cel pr land {pr}", timeout_secs: 600 }),
    ],
    recurring: [{ id: "reviewer", about: null, trigger: "pr_head", runs_on: "host", profile: null, budget_usd: null }],
  })

export const pipelineFile = (over: Partial<PipelineFile> = {}): PipelineFile => ({
  ws: "alpha", product: "widget", file: "/ws/alpha/.cel/pipelines/widget.yaml", text: PIPELINE_TEXT, valid: true, problems: [],
  pipeline: pipeline(), example: null, read_at: "2026-12-08T09:52:00.000Z", ...over,
})

export const pipelinesFeed = (over: Partial<PipelinesFeed> = {}): PipelinesFeed => ({
  at: "2026-12-08T09:52:00.000Z",
  workspaces: ["alpha", "beta"],
  products: [
    { ws: "alpha", name: "widget", state: "read", pipeline: "valid", problems: 0 },
    { ws: "beta", name: "gadget", state: "read", pipeline: "none", problems: 0 },
  ],
  loading: [],
  unavailable: [],
  ...over,
})

export const checked = (over: Partial<Checked> = {}): Checked => ({
  ws: "alpha", product: "widget", file: "/ws/alpha/.cel/pipelines/widget.yaml", valid: true, saved: false, problems: [], pipeline: pipeline(), ...over,
})

// The gateway accounts feed (GET /api/v2/accounts) as the server answers it: a
// Claude pool with room and one account cooling unknown, a pool full until
// 15:40 with a disabled and a cooling member, an account in no pool, a Codex
// account, and workspaces mapped and on the box default. Saved, not applied.
export const accountsFeed = (over: Partial<AccountsFeed> = {}): AccountsFeed => ({
  at: "2026-12-11T09:00:00.000Z",
  error: null,
  write: { running: null, last: null, locked: false, question: null, limits: { apply_s: 1200, plan_s: 300 } },
  loading: [],
  unavailable: [],
  set: true,
  ok: true,
  applied: false,
  apply_waits: false,
  faults: [],
  warnings: [
    { field: "gateway.pools.personal", line: "claude account fa863d (org 26f29f) is in no pool - it would serve any request; place it" },
    { field: "gateway.workspace_pools.beta", line: "gateway.workspace_pools.beta: beta is not on gateway.workspace_pools - it bills the box default pool personal; map it to a pool to say which pool its agents bill" },
  ],
  default_pool: "personal",
  default_overflow: null,
  core: { pool: null, from: "box default" },
  pools: [
    { name: "work", accounts: [{ id: "a21332", org: "bfdc73", usable: true }, { id: "51ac05", org: "0c9f1e", usable: true }] },
    { name: "personal", accounts: [{ id: "61e9a2", org: "4d2b77", usable: false }, { id: "0a1b2c", org: "7e1d90", usable: true }] },
  ],
  accounts: [
    { provider: "claude", id: "a21332", org: "bfdc73", email: "one@example.invalid", plan: null, disabled: false, usable: true, pool: "work" },
    { provider: "claude", id: "51ac05", org: "0c9f1e", email: "two@example.invalid", plan: null, disabled: false, usable: true, pool: "work" },
    { provider: "claude", id: "61e9a2", org: "4d2b77", email: "three@example.invalid", plan: null, disabled: true, usable: false, pool: "personal" },
    { provider: "claude", id: "0a1b2c", org: "7e1d90", email: "five@example.invalid", plan: null, disabled: false, usable: true, pool: "personal" },
    { provider: "claude", id: "fa863d", org: "26f29f", email: "four@example.invalid", plan: null, disabled: false, usable: true, pool: null },
    { provider: "codex", id: "9e7a10", org: "1a2b3c", email: "codex@example.invalid", plan: "plus", disabled: false, usable: true, pool: null },
  ],
  workspaces: [
    { name: "alpha", kind: "work", mapped: "work", pool: "work", from: "map" },
    { name: "bundle", kind: "personal", mapped: "personal", pool: "personal", from: "map" },
    { name: "beta", kind: "personal", mapped: null, pool: "personal", from: "box default" },
  ],
  usage: {
    pools: [
      {
        name: "work", default: false, overflow: null, total: 2, usable: 2, state: "free", full: false, resets_at: null,
        tightest: { account: "a21332", name: "7d", scope: null, used_pct: 87, resets_at: "2026-12-14T09:00:00.000Z", last_known: false },
        cooling: [], cooling_unknown: ["51ac05"], unusable: [], out: [],
        accounts: [
          { id: "a21332", usable: true, disabled: false, cooling: false, cooling_until: null, spent: [],
            tightest: { account: "a21332", name: "7d", scope: null, used_pct: 87, resets_at: "2026-12-14T09:00:00.000Z", last_known: false } },
          { id: "51ac05", usable: true, disabled: false, cooling: null, cooling_until: null, spent: [],
            tightest: { account: "51ac05", name: "5h", scope: null, used_pct: 40, resets_at: "2026-12-11T13:00:00.000Z", last_known: false } },
        ],
      },
      {
        name: "personal", default: true, overflow: null, total: 2, usable: 1, state: "full", full: true, resets_at: "2026-12-11T15:40:00.000Z",
        tightest: { account: "0a1b2c", name: "7d", scope: null, used_pct: 100, resets_at: "2026-12-11T15:40:00.000Z", last_known: false },
        cooling: [{ account: "0a1b2c", until: "2026-12-11T14:40:00.000Z" }], cooling_unknown: [],
        unusable: [{ account: "61e9a2", why: "disabled" }],
        out: [{ account: "0a1b2c", why: "7d 100%, cooling" }],
        accounts: [
          { id: "61e9a2", usable: false, disabled: true, cooling: null, cooling_until: null, spent: [], tightest: null },
          { id: "0a1b2c", usable: true, disabled: false, cooling: true, cooling_until: "2026-12-11T14:40:00.000Z", spent: ["7d"],
            tightest: { account: "0a1b2c", name: "7d", scope: null, used_pct: 100, resets_at: "2026-12-11T15:40:00.000Z", last_known: false } },
        ],
      },
    ],
  },
  ...over,
})

export const shellFeed = (over: Partial<ShellData> = {}): ShellData => ({
  at: "2026-12-08T10:00:00.000Z",
  ws: "all",
  counts: { runs: 2, backlog: 4, risk: 3 },
  ages: { runs: null, backlog: null, risk: null },
  loading: [],
  box: { host: "box-1", load: 1.2, cores: 8, ram_pct: 43, sandboxes: 1, spend_usd: 4.1, disk: { free: 80 * 1073741824, used_pct: 75, floor_gib: 20, level: "ok" } },
  ...over,
})

// What /api/v2/news gives: the rows newest first, two of them after this browser's last look
export const newsFeed = (over: Partial<NewsFeed> = {}): NewsFeed => ({
  at: "2026-12-05T10:00:00.000Z",
  seen: "2026-12-05T08:00:00.000Z",
  new: 2,
  items: [
    { ts: "2026-12-05T09:30:00.000Z", ws: "alpha", kind: "landed", text: "widget#6 merged: Add the export", url: "https://example.invalid/pr/6", repo: "widget", number: 6 },
    { ts: "2026-12-05T09:00:00.000Z", ws: "alpha", kind: "ask", text: "decision asked: Pick a release name", card: "1002" },
    { ts: "2026-12-05T07:00:00.000Z", ws: "alpha", kind: "added", text: "Item added: b2 Export the report as CSV", product: "widget", item: "b2" },
    { ts: "2026-12-05T06:00:00.000Z", ws: "alpha", kind: "built", text: "widget run finished", product: "widget", run: "261208-080000-e5f6" },
    { ts: "2026-12-05T05:00:00.000Z", ws: "beta", kind: "incident", text: "gadget-orch is blocked" },
    { ts: "2026-12-05T04:00:00.000Z", ws: "alpha", kind: "notice", text: "widget#30 landed", card: "1005" },
  ],
  loading: [],
  unavailable: [],
  ...over,
})
