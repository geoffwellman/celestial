import { sendControl, type PullRequest, type Sent } from "./api"
import { dayOnly } from "./format"
import { usePoll } from "./runs"

// The Pull requests screen and PR page read GET /api/v2/pulls (tools/dash/pulls.mjs): the open PRs the Home feed reads, or the
// merged or closed ones that ended within the period asked for, each with its head's risk call, explanation, visuals and
// backlog item. Every field is cel's or the forge's; nothing here counts a PR's state from its own words, except to group it.

export type Group = "Ready to land" | "Needs review" | "Waiting on agent" | "Conflicting"
export const GROUPS: Group[] = ["Ready to land", "Needs review", "Waiting on agent", "Conflicting"]

export type Call = "land" | "ask" | "block"

// the state a list shows: open PRs as they stand, or the PRs merged or closed without merging in the period
export type PullState = "open" | "merged" | "closed"
export const PULL_STATES: { value: PullState; label: string }[] = [
  { value: "open", label: "Open" },
  { value: "merged", label: "Merged" },
  { value: "closed", label: "Closed" },
]
// how far back a merged or closed list reaches, in days: the periods the screen offers, and the default one
export const PULL_DAYS: { value: number; label: string }[] = [
  { value: 30, label: "30 days" },
  { value: 90, label: "90 days" },
  { value: 365, label: "1 year" },
]
export const DEFAULT_DAYS = 30
export const pullState = (v: string | null | undefined): PullState => (v === "merged" || v === "closed" ? v : "open")
export const pullDays = (v: string | null | undefined): number => {
  const n = Number(v)
  return PULL_DAYS.some((d) => d.value === n) ? n : DEFAULT_DAYS
}

export interface Visual {
  source?: "recording" | "reviewer" | "builder"
  head?: string | null
  headStatus?: "current" | "older" | "unknown"
  name: string
  kind: "image" | "video"
  role: "before" | "after" | "shot"
  src: string
  // its size in bytes, and whether it is over the cap the server serves: such a visual is never drawn as a player
  size?: number | null
  too_large?: boolean
}

export interface Risk {
  call: Call
  score: number | null
  rules: string | null
  at: string | null
  // whether the call was made on the PR's current head
  current: boolean
  floor: { case: string; title: string; floor: Call } | null
  reasons: string[]
  file: { file: string; what: string } | null
}

export interface ItemRef {
  id: string
  title: string
  status: string
  verdict: string | null
  // the heads the lead judged, by `repo#number` (a verdict is for those heads only)
  verdict_heads?: Record<string, string>
  product: string
  ws: string
}

export interface Criterion {
  id: string | null
  text: string
  evidence: string | null
}

// The call the rules make on a PR's changed files at its head (cel checkpoint preview): a preview, never a recorded call. Its
// `note` names what it did not read (checks, reviews, QA), and `current` says whether it is for the PR's current head.
export interface Preview {
  call: Call | null
  score: number | null
  floors: { case: string; title: string; floor: Call }[]
  ui_paths: string[]
  ui_files: number
  head: string | null
  current: boolean
  failed: boolean
  unread: string[]
  note: string | null
}

// THE RECORDING'S VERDICT at this head (pulls.mjs qaOf; lib/qa-record.sh writes the status): the sentence the PR says, the
// pages by verdict, and the builder's answer for this head - its line and picture count, bound to the head they answer.
export interface QaNote {
  text: string
  changed: string[]
  same: string[]
  failed: { name: string; why: string }[]
  builder: { line: string; pictures: number; given: boolean; text: string }
}

export interface PullCard extends PullRequest {
  // a copy's PR (b272): its pictures are left out of the copy, and the live list has them. Until it is read again, it says so.
  visuals_copied?: boolean
  head: string | null
  // whether the PR changes what users see; null when no risk call has read it yet
  ui: boolean | null
  summary: string | null
  risk: Risk | null
  preview: Preview | null
  visuals: Visual[]
  visualsKind: "before/after" | "screenshot" | "video" | null
  // the recording's verdict and the builder's answer at this head; null when the status is not this head's
  qa?: QaNote | null
  item: ItemRef | null
  criteria: Criterion[]
  // the state the card was listed under, and when a merged or closed PR ended (null for an open PR)
  state: PullState
  merged_at: string | null
  closed_at: string | null
}

export interface PullsFeed {
  at: string
  saved?: boolean
  as_of?: string | null
  from_copy?: string[]
  last_good_as_of?: string | null
  workspaces: string[]
  state: PullState
  prs: PullCard[]
  loading: string[]
  unavailable: string[]
  // why a repo's PRs could not be read, as Home says it (no account with access, or the read failed)
  reasons: Record<string, string>
}

// THE GROUP A PR IS IN, by what it needs next, the same rule Home's Ready to land card uses: a conflict first (ask its
// owner to rebase), then changes asked or a draft (an agent must act); an approved PR is ready to land, whatever its checks
// say (its card shows them); anything else is waiting for a review.
export function groupOf(p: Pick<PullRequest, "review" | "mergeable" | "draft" | "checks">): Group {
  if (p.mergeable === "CONFLICTING") return "Conflicting"
  if (p.review === "CHANGES_REQUESTED" || p.draft) return "Waiting on agent"
  if (p.review === "APPROVED") return "Ready to land"
  return "Needs review"
}

// THE LAND BUTTON. It is always shown; it is enabled only for a PR nothing holds, and when it is disabled the reason is
// shown on it: Conflicts, Draft, Changes asked, Waiting on review, CI failing, CI running, No CI, CI not read. Land is
// the same rule as cel pr land's: approved at the head, not a draft or in conflict, with its checks green.
export function landHeld(p: Pick<PullRequest, "review" | "mergeable" | "draft" | "checks">): string | null {
  if (p.mergeable === "CONFLICTING") return "Conflicts"
  if (p.draft) return "Draft"
  if (p.review === "CHANGES_REQUESTED") return "Changes asked"
  // cel's own approval is not in yet (still being read) or could not be read: the PR is held, never approved
  if (p.review === "APPROVAL_UNREAD") return "Approval still being read"
  if (p.review === "APPROVAL_UNAVAILABLE") return "Approval could not be read"
  if (p.review !== "APPROVED") return "Waiting on review"
  if (p.checks === "green") return null
  return ({ failing: "CI failing", pending: "CI running", none: "No CI", unknown: "CI not read" } as const)[p.checks]
}

export const landable = (p: Pick<PullRequest, "review" | "mergeable" | "draft" | "checks">) => landHeld(p) === null

// the review as a card words it; the two unread states say so and never read as approved (review.mjs on the server)
export const REVIEW: Record<string, string> = {
  APPROVED: "approved",
  CHANGES_REQUESTED: "changes requested",
  APPROVAL_UNREAD: "approval still being read",
  APPROVAL_UNAVAILABLE: "approval could not be read",
}
export const CI: Record<PullRequest["checks"], string> = {
  green: "CI green",
  failing: "CI failing",
  pending: "CI running",
  none: "no CI",
  unknown: "CI unknown",
}

// when a merged or closed PR ended, as its day, and what the card says about it
export const endedLabel = (p: Pick<PullCard, "state" | "merged_at" | "closed_at">) =>
  p.state === "merged" ? `Merged ${dayOnly(p.merged_at)}` : `Closed without merging ${dayOnly(p.closed_at)}`

export const prKey = (p: { ws: string; repo: string; number: number }) => `${p.ws}/${p.repo}#${p.number}`

// a PR's key as the PR page's address names it: `<ws>/<repo>#<number>`
export function parsePrKey(key: string | null): { ws: string; repo: string; number: number } | null {
  const m = /^([^/]+)\/([^#/]+)#(\d+)$/.exec(key ?? "")
  return m ? { ws: m[1], repo: m[2], number: Number(m[3]) } : null
}

// the product's orchestrator, the one an owner's words about one of its PRs go to
export const orchestratorOf = (product: string | null) => (product ? `${product}-orch` : null)

// Owner words to a product's orchestrator through the dashboard's one message route: an ask is labelled as one.
export function sendToOrchestrator(ws: string, product: string, text: string, ask = false): Promise<Sent> {
  return sendControl("/api/v2/act", JSON.stringify({ action: "message", target: `${product}-orch`, args: { ws, text, ...(ask ? { kind: "ask" } : {}) } }))
}

export const usePulls = (ws: string, state: PullState = "open", days = DEFAULT_DAYS) =>
  usePoll<PullsFeed>(`/api/v2/pulls?${new URLSearchParams({ ws, state, ...(state === "open" ? {} : { days: String(days) }) })}`)

// Use the same provenance on PR covers, detail captions and risk calls.
export function visualLabel(v: Visual): string {
  const older = v.headStatus === "older" && v.head ? ` · older head ${v.head.slice(0, 12)}` : ""
  if (v.source === "builder") return `Builder screenshot${older}`
  if (v.source === "recording") return older ? `Recording${older}` : ""
  if (v.source !== "reviewer") return ""
  if (v.headStatus === "current" && v.head) return "Reviewer QA"
  if (v.headStatus === "older" && v.head) return `Reviewer QA · older head ${v.head.slice(0, 12)}`
  return "Reviewer QA · unknown head"
}

// A visual of an older head (a recording, a builder or reviewer picture taken before a push) ranks after every picture of the
// current head, so it never covers a PR while one exists (b159).
export function visualRank(v: Visual): number {
  if (v.headStatus === "older") return 4
  if (v.source === "recording") return 0
  if (v.source === "reviewer") return v.headStatus === "current" && v.head ? 1 : 5
  return v.source === "builder" ? 2 : 3
}

// THE CALL A PR SHOWS: the recorded one when it is for the head the PR is at, else the preview of that head. With neither, the
// last recorded call or preview stands, marked as an older version's: it never passes for the head being decided on.
export function callShown(card: Pick<PullCard, "risk" | "preview">): { from: "risk" | "preview"; call: Call | null; older: boolean } | null {
  const { risk, preview } = card
  if (risk?.current) return { from: "risk", call: risk.call, older: false }
  if (preview?.current) return { from: "preview", call: preview.call, older: false }
  if (risk) return { from: "risk", call: risk.call, older: true }
  return preview ? { from: "preview", call: preview.call, older: true } : null
}

// whether a visual shows the PR's current head: one with no head is the PR's own (a solo lane's shots); an older or unknown
// head's is not, so it never completes a before and after pair nor counts as a picture of the current head
export const isCurrentVisual = (v: Visual): boolean => !v.headStatus || v.headStatus === "current"

// Follow pulls.mjs's evidence order before preferring an after image within a tier.
export function coverOf(visuals: Visual[]): Visual | null {
  const rank = Math.min(...visuals.map(visualRank))
  const first = visuals.filter((v) => visualRank(v) === rank)
  return first.find((v) => v.role === "after") ?? first.find((v) => v.kind === "image") ?? first[0] ?? null
}

// what a visual that is over the cap says in its place, with its size
export const tooLargeNote = (v: Visual) => `${v.kind} too large to show${v.size ? ` (${(v.size / 1048576).toFixed(1)} MB)` : ""}`
