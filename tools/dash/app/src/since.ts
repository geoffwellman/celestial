import { usePoll } from "./runs"

// GET /api/v2/since?ws=: what happened since this browser last marked the page seen
// (tools/dash/v2.mjs `since`): the counts and the newest items. `kind` is merge, decision,
// incident or orchestrator; `sub` says a decision or incident was new or closed.
export interface SinceItem {
  ts: string
  ws: string
  kind: string
  sub?: string
  text: string
  url?: string
}

export interface SinceFeed {
  at: string
  counts: { merged: number; decisions_closed: number; decisions_new: number; incidents: number; stuck: number }
  items: SinceItem[]
}

export const useSince = (ws: string) => usePoll<SinceFeed>(`/api/v2/since?${new URLSearchParams({ ws })}`)

// How a feed item's kind reads on the screen.
export const KIND_WORD: Record<string, string> = { merge: "landed", decision: "decision", incident: "incident", orchestrator: "agent" }
