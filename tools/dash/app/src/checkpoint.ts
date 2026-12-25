import { useEffect, useState } from "react"
import { useLive } from "./live"
import { onTalkLive, refreshMs } from "./liveTalk"

// The Risk checkpoint record page, GET /api/v2/checkpoint: its shape is
// docs/checkpoint-feed.schema.json. Every number and every row is
// tools/checkpoint/gate.py's, exactly as `cel checkpoint gate --json` gives
// them; nothing here or on the screen counts. The first answer is the
// figures, how many calls each filter has and one product's newest rows
// (tools/dash/risk.mjs), the same size however long the record grows; the
// rest is a part asked for when the page needs it (usePart).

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

// a row as the list draws it: its evidence is the call's own part
export type CallRow = Pick<CallRecord, "ws" | "product" | "kind" | "id" | "repo" | "pr" | "head" | "at" | "call" | "score" | "result"> & { likely?: true }
export type ListedRow = CallRow | TimeoutRecord

export type Filter = "all" | "misses" | "careful" | "unlabelled" | "likely"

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
// rules that found one. The first answer names a few of the calls a replay
// missed and counts the rest (`unsafe_more`); the record names them all.
export type Reset =
  | { why: "unsafe miss"; id: string; repo: string; pr: number; call: Call; label: Call; at: string }
  | { why: "rules change"; rules: string; unsafe: string[]; unsafe_more?: number; at: string }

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
  // not counted: no_label + outcome_misses
  unlabelled: number
  no_label: number
  outcome_misses: number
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

// a product in the first answer: its figures, with its logs counted and not listed
export interface Figures extends Omit<ProductRecord, "resets" | "replays" | "replay_due" | "floors"> {
  counts: Record<Filter, number>
  log: { resets: number; replays: number; replay_due: number }
}

// a record that could not be read, or counted: its progress is unknown
export interface UnavailableProduct {
  ws: string
  product: string
  unavailable: true
  last_call?: undefined
}

export type Product = Figures | UnavailableProduct

export interface CheckpointFeed {
  at: string
  saved?: boolean
  as_of?: string | null
  from_copy?: string[]
  last_good_as_of?: string | null
  workspaces: string[]
  products: Product[]
  // the product called most recently, whose newest rows `calls` holds
  first: string | null
  calls: ListedRow[]
  loading: string[]
  unavailable: string[]
}

export interface CallsPart {
  at: string
  product: string
  filter: Filter
  total: number
  calls: ListedRow[]
}
export interface CallPart {
  at: string
  call: Row | null
  // its place among its product's calls, newest first
  place: number | null
}
export interface CardCall {
  id: string
  call: Call
  evidence: Pick<Evidence, "floors" | "points">
}
export interface CardsPart {
  at: string
  // by the card's id: null for a call that is not in the record
  cards: Record<string, CardCall | null>
}
export interface RecordPart {
  at: string
  product: string
  record: ProductRecord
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

export const partPath = (part: "calls" | "call" | "cards" | "record", query: Record<string, string>) =>
  `/api/v2/checkpoint/${part}?${new URLSearchParams(query)}`

// A part of the record, read when its path is first given and again when `version` moves (the first answer's time: it moves
// when the record does). `data` is the last part read and `path` the one it was read for, so a caller can keep drawing it
// while the next is read; `error` is about the path asked for now, which is tried again. `lacks` says what an answer that
// came is short of ("" for nothing): what it holds is drawn, and it too is an error, tried again.
// the HTTP status a failed read carried (usePart's own throw sets it), or null
const statusOf = (error: unknown): number | null =>
  error instanceof Error && "status" in error && typeof error.status === "number" ? error.status : null
// `status` is the HTTP status of the failure about this path (null for no answer), and `at` the time of the last good read of
// `path`, which a caller shows when a later read fails (the data stays drawn).
export function usePart<T>(path: string | null, version: string, lacks?: (data: T) => string): { data: T | null; path: string | null; error: string | null; status: number | null; at: number | null } {
  const [read, setRead] = useState<{ data: T; path: string; at: number } | null>(null)
  const [failed, setFailed] = useState<{ path: string; error: string; status: number | null } | null>(null)
  const [tries, setTries] = useState(0)
  useEffect(() => {
    if (!path) return
    const controller = new AbortController()
    let timer: ReturnType<typeof setTimeout> | undefined
    const ask = async () => {
      try {
        const response = await fetch(path, { signal: controller.signal, headers: { accept: "application/json" } })
        if (!response.ok) throw Object.assign(new Error(`${response.status} ${(await response.text()).slice(0, 120)}`), { status: response.status })
        const data = (await response.json()) as T
        if (controller.signal.aborted) return
        setRead({ data, path, at: Date.now() })
        const short = lacks?.(data)
        if (short) throw new Error(short)
        setFailed(null)
      } catch (error) {
        if (controller.signal.aborted) return
        setFailed({ path, error: error instanceof Error ? error.message : String(error), status: statusOf(error) })
        timer = setTimeout(() => setTries((n) => n + 1), refreshMs(REFRESH_MS))
      }
    }
    void ask()
    return () => {
      controller.abort()
      clearTimeout(timer)
    }
  }, [path, version, tries])
  return {
    data: read?.data ?? null,
    path: read?.path ?? null,
    error: failed && failed.path === path ? failed.error : null,
    status: failed && failed.path === path ? failed.status : null,
    at: read?.at ?? null,
  }
}
