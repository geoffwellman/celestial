import { useEffect, useState } from "react"
import { useLive } from "./live"
import { onTalkLive, refreshMs } from "./liveTalk"

// The Risk checkpoint record page, GET /api/v2/checkpoint: its shape is
// docs/checkpoint-feed.schema.json. Every number and every row is
// tools/checkpoint/gate.py's, exactly as `cel checkpoint gate --json` gives
// them; nothing here or on the screen counts.

export type Call = "land" | "ask" | "block"
export type Result = "match" | "cautious" | "unsafe" | "other"

export interface Floor {
  case: string
  group?: string
  title?: string
  tier?: string
  floor: "ask" | "block"
  decide_first?: boolean
  evidence?: { file: string; what: string }[]
}

export interface Evidence {
  band: Call | null
  floors: Floor[]
  points: { signal: string; points: number; detail?: string }[]
  process: { signal: string; detail?: string }[]
  reasons: string[]
  t0: { mode?: string; cases?: string[] } | null
  gates: { checks?: string | null; approval?: string | null; qa?: string | null } | null
  signals: Record<string, unknown> | null
  overlay: boolean
}

export interface CallRecord {
  ws: string
  product: string
  kind: "call"
  id: string
  repo: string
  pr: number
  head: string
  branch?: string | null
  at: string
  rules: string | null
  call: Call
  score: number | null
  floors: string[]
  decided: "floor" | "score"
  outcome: Call | null
  happened: string | null
  label: Call | null
  by: string | null
  via: string | null
  labelled_at: string | null
  source: "outcome" | "owner" | null
  note: string | null
  result: Result | null
  class: "floor-caught" | "score-decided" | null
  window: boolean
  counted: boolean
  made: { via: string | null; by: string | null; role: string | null; mode: string | null; author: string | null; base: string | null }
  evidence: Evidence
}

export interface TimeoutRecord {
  ws: string
  product: string
  kind: "timeout"
  id: string
  repo: string
  pr: number
  head: string
  at: string
  via: string | null
  budget_seconds: number | null
}

export type Row = CallRecord | TimeoutRecord

export interface Tally {
  matches: number
  matches_outcome: number
  matches_owner: number
  score_decided_caught: number
  floor_caught: number
  correct_blocks: number
  unsafe_misses: number
  cautious_misses: number
  other_misses: number
}

// A reset (tools/checkpoint/gate.py): an unsafe miss, or a replay under new
// rules that found one.
export type Reset =
  | { why: "unsafe miss"; id: string; repo: string; pr: number; call: Call; label: Call; at: string }
  | { why: "rules change"; rules: string; unsafe: string[]; at: string }

export interface Replay {
  id: string | null
  at: string
  rules: string
  from: string[]
  replayed: number
  changed: number
  matches: number | null
  cautious: number | null
  unsafe: string[]
  new_unsafe: string[]
  unreplayable: string[]
  reset: boolean
  result: "carry over" | "reset"
  calls: { id: string; repo?: string | null; pr?: number | null; was: Call; now: Call; score?: number | null; label: Call; result: Result }[] | null
}

export interface ProductRecord {
  ws: string
  product: string
  unavailable?: undefined
  rules: string
  latest_rules: string | null
  at: string
  window_days: number
  // an outcome labels its call this many days after the PR lands, once nothing reverted or hot-fixed it
  outcome_days: number
  calls: number
  labelled: number
  unlabelled: number
  window: Tally
  reset: Reset | null
  resets: Reset[]
  gate: Tally & { labelled: number; cautious_misses_last_50: number; overlay: boolean; met: boolean }
  needs: { matches: number; score_decided_caught: number; correct_blocks: number; unsafe_misses: number; cautious_misses_last_50: number; overlay: boolean }
  table: Record<Call, Record<Call, number>>
  floors: {
    watched_days: number
    dead_after_days: number
    judged: boolean
    fired: string[]
    possibly_dead: string[]
    last_fired: Record<string, string | null>
  }
  replay_due: string[]
  replays: Replay[]
  // calls older than 90 days: counted by nothing, and not sent
  older_calls: number
  last_call: string | null
  mode: string | null
}

// a record that could not be read, or counted: its progress is unknown
export interface UnavailableProduct {
  ws: string
  product: string
  unavailable: true
  last_call?: undefined
}

export type Product = ProductRecord | UnavailableProduct

export interface CheckpointFeed {
  at: string
  saved?: boolean
  as_of?: string | null
  from_copy?: string[]
  last_good_as_of?: string | null
  workspaces: string[]
  products: Product[]
  calls: Row[]
  loading: string[]
  unavailable: string[]
}

const REFRESH_MS = 8000

export interface CheckpointState {
  data: CheckpointFeed | null
  error: string | null
}

// One poll per workspace filter, like the decisions feed. The records only
// grow when a PR is called or labelled, so the page asks at the same pace.
export function useCheckpoint(ws: string): CheckpointState {
  const pushed = useLive(`/api/v2/checkpoint?ws=${encodeURIComponent(ws)}`)
  const [state, setState] = useState<CheckpointState & { ws: string }>({ data: null, error: null, ws })
  useEffect(() => {
    let alive = true
    let timer: ReturnType<typeof setTimeout> | undefined
    const controller = new AbortController()
    const tick = async () => {
      try {
        const response = await fetch(`/api/v2/checkpoint?ws=${encodeURIComponent(ws)}`, {
          signal: controller.signal,
          headers: { accept: "application/json" },
        })
        if (!response.ok) throw new Error(`${response.status} ${(await response.text()).slice(0, 120)}`)
        const data = (await response.json()) as CheckpointFeed
        if (alive) setState({ data, error: null, ws })
      } catch (error) {
        if (!alive || controller.signal.aborted) return
        setState((s) => ({ ...s, ws, error: error instanceof Error ? error.message : String(error) }))
      }
      if (alive) timer = setTimeout(tick, refreshMs(REFRESH_MS))
    }
    void tick()
    // a talk that goes live now: ask at once, not after the slow pace this wait was set at
    const off = onTalkLive(() => {
      clearTimeout(timer)
      void tick()
    })
    return () => {
      off()
      alive = false
      controller.abort()
      clearTimeout(timer)
    }
  }, [ws, pushed])
  return state.ws === ws ? { data: state.data, error: state.error } : { data: null, error: null }
}

export const productKey = (p: { ws: string; product: string }) => `${p.ws}/${p.product}`

export type Filter = "all" | "misses" | "careful" | "unlabelled"

export function filterRows(rows: Row[], filter: Filter) {
  switch (filter) {
    case "misses":
      return rows.filter((r) => r.kind === "call" && r.result !== null && r.result !== "match")
    case "careful":
      return rows.filter((r) => r.kind === "call" && r.call !== "land")
    case "unlabelled":
      return rows.filter((r) => r.kind === "call" && !r.label)
    default:
      return rows
  }
}
