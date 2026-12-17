import { sendControl, type PullRequest, type Sent } from "./api"
import { usePoll } from "./runs"

// The Pull requests screen and PR page read GET /api/v2/pulls (tools/dash/pulls.mjs): every open PR the Home feed
// reads, with its head's risk call, explanation, visuals and backlog item. Every field is cel's or the forge's;
// nothing here counts a PR's state from its own words, except to group it.

export type Group = "Ready to land" | "Needs review" | "Waiting on agent" | "Conflicting"
export const GROUPS: Group[] = ["Ready to land", "Needs review", "Waiting on agent", "Conflicting"]

export type Call = "land" | "ask" | "block"

export interface Visual {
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

export interface PullCard extends PullRequest {
  head: string | null
  // whether the PR changes what users see; null when no risk call has read it yet
  ui: boolean | null
  summary: string | null
  risk: Risk | null
  visuals: Visual[]
  visualsKind: "before/after" | "screenshot" | "video" | null
  item: ItemRef | null
  criteria: Criterion[]
}

export interface PullsFeed {
  at: string
  workspaces: string[]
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
  if (p.review !== "APPROVED") return "Waiting on review"
  if (p.checks === "green") return null
  return ({ failing: "CI failing", pending: "CI running", none: "No CI", unknown: "CI not read" } as const)[p.checks]
}

export const landable = (p: Pick<PullRequest, "review" | "mergeable" | "draft" | "checks">) => landHeld(p) === null

export const REVIEW: Record<string, string> = { APPROVED: "approved", CHANGES_REQUESTED: "changes requested" }
export const CI: Record<PullRequest["checks"], string> = {
  green: "CI green",
  failing: "CI failing",
  pending: "CI running",
  none: "no CI",
  unknown: "CI unknown",
}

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

export const usePulls = (ws: string) => usePoll<PullsFeed>(`/api/v2/pulls?${new URLSearchParams({ ws })}`)

// the first picture a card shows: the PR's after screenshot, else its first picture, else its first video
export function coverOf(visuals: Visual[]): Visual | null {
  return visuals.find((v) => v.role === "after") ?? visuals.find((v) => v.kind === "image") ?? visuals[0] ?? null
}

// what a visual that is over the cap says in its place, with its size
export const tooLargeNote = (v: Visual) => `${v.kind} too large to show${v.size ? ` (${(v.size / 1048576).toFixed(1)} MB)` : ""}`
