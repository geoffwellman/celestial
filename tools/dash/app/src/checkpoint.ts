import { useEffect, useState } from "react"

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

export interface CallRecord {
  kind: "call"
  id: string
  ws: string
  product: string
  repo: string
  pr: number
  head: string
  at: string | null
  via: string | null
  by: string | null
  author: string | null
  base: string | null
  mode: string
  rules: string | null
  call: Call
  score: number | null
  band: Call | null
  floors: Floor[]
  points: { signal: string; points: number; detail: string }[]
  process: { signal: string; detail: string }[]
  reasons: string[]
  t0: { mode: string; cases: string[] } | null
  gates: { checks: string | null; approval: string | null; qa: string | null } | null
  signals: Record<string, unknown> | null
  overlay: boolean
  label: { label: Call; by: string | null; via: string | null; at: string | null; note: string | null } | null
  outcome: { outcome: Call; happened: string | null; at: string | null } | null
  result: Result | null
  decided: "floor" | "score"
}

export interface TimeoutRecord {
  kind: "timeout"
  id: string
  ws: string
  product: string
  repo: string
  pr: number
  head: string
  at: string | null
  via: string | null
  budget_seconds: number | null
}

export type Row = CallRecord | TimeoutRecord

export interface Counts {
  matches: number
  score_caught: number
  floor_caught: number
  correct_blocks: number
  unsafe_misses: number
  cautious_last50: number
  labelled: number
  unlabelled: number
}

// What reset the counts last (tools/checkpoint/gate.py): an unsafe miss, or a
// replay under new rules that found one.
export type Reset =
  | { why: "unsafe miss"; id: string; repo: string; pr: number; call: Call; label: Call; at: string | null }
  | { why: "rules change"; rules: string; unsafe: string[]; at: string | null }

export interface ProductRecord {
  ws: string
  name: string
  calls: number
  rules: string | null
  mode: string | null
  overlay: boolean
  last_call: string | null
  last_reset: Reset | null
  counts: Counts
  table: Record<Call, Record<Call, number>>
  gate: { matches: number; score_caught: number; correct_blocks: number; cautious_limit: number; met: boolean }
  unavailable?: boolean
}

export interface CheckpointFeed {
  at: string
  workspaces: string[]
  products: ProductRecord[]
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
      if (alive) timer = setTimeout(tick, REFRESH_MS)
    }
    void tick()
    return () => {
      alive = false
      controller.abort()
      clearTimeout(timer)
    }
  }, [ws])
  return state.ws === ws ? { data: state.data, error: state.error } : { data: null, error: null }
}

export const productKey = (p: { ws: string; name?: string; product?: string }) => `${p.ws}/${p.name ?? p.product}`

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
