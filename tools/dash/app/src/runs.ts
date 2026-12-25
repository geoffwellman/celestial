import { useEffect, useState } from "react"
import { sendControl, type Sent } from "./api"
import { failedWords } from "./press"
import { useLive } from "./live"
import type { RunsOn } from "./pipelines"
import type { Open } from "./attach"

// The Runs screen's feeds: GET /api/v2/runs (each workspace's `cel pipeline
// run list --latest --json` and which products have a pipeline file), GET
// /api/v2/run (one run, `cel pipeline run show --json`, its log capped), GET
// /api/v2/run-pane (a step's agent terminal, read only) and GET
// /api/v2/shared (the box's shared agents, `cel shared list --json`). Every
// field is the CLI's; nothing here counts or derives a state.

export interface RunRow {
  ws: string
  product: string
  id: string
  status: string
  at: string | null
  cost_usd: number | null
  created_at: string | null
  updated_at: string | null
  input: Record<string, unknown>
  said: string
  card: string | null
  // each step's state word in pipeline order (cel's: pending, queued, running, returned, failed, skipped)
  steps: string[]
  // "owner", or the agent that started the run
  start: string
  active_secs: number | null
  // the budget the run has now, with any the owner has granted
  budget_usd: number | null
}

export interface RunsProduct {
  ws: string
  name: string
  state: "read" | "loading" | "unavailable"
  pipeline: "valid" | "invalid" | "none" | null
  problems: number
  // false when the product's file exists but no pipeline could be read from it: its recurring jobs are not known
  jobs_read?: boolean
}

export interface RunsFeed {
  at: string
  // a copy from before a restart (b272): `saved` with its `as_of` time while the box is read again; `from_copy` the parts still from it
  saved?: boolean
  as_of?: string | null
  from_copy?: string[]
  last_good_as_of?: string | null
  workspaces: string[]
  latest: number
  products: RunsProduct[]
  runs: RunRow[]
  loading: string[]
  unavailable: string[]
  // set when every unavailable workspace's read was refused by cel with the same reason (its own words, one sentence), else null
  refusal: string | null
  // the recurring jobs of each readable product's pipeline, from the same read as its products
  recurring: RecurringJob[]
}

export interface RecurringJob {
  ws: string
  product: string
  id: string
  about: string | null
  trigger: string
  runs_on: RunsOn
  profile: string | null
  budget_usd: number | null
}

export interface Field {
  name: string
  type: string
}

export interface Rule {
  if: string
  to: string
  limit: number | null
  back_edge: boolean
  limit_key: string | null
  used: number | null
  may: number | null
}

export interface Verdict {
  verdict: string
  head: string | null
  note: string | null
  by: string
  at: string
}

export interface Step {
  id: string
  name: string | null
  about: string | null
  state: "pending" | "queued" | "running" | "returned" | "failed" | "skipped"
  kind: "agent" | "script" | "decision"
  lifespan: "one-time" | "long-lived" | null
  owner: string | null
  agent: string | null
  decision: { call: "checkpoint"; rules: string; mode: string } | { call: "owner" } | null
  run: string | null
  runs_on: "host" | { sandbox: string; image: string; size: string | null }
  when_paths: string[]
  rounds: number
  max_rounds: number | null
  budget_usd: number | null
  timeout_secs: number | null
  cost_usd: number
  active_secs: number
  started_at: string | null
  ended_at: string | null
  queued: { agent: string; inbox: string; since: string } | null
  reason: string | null
  takes: (Field & { value: unknown; from: string | null })[]
  returns: Field[]
  handover: Record<string, unknown> | null
  verdicts: Verdict[]
  next: Rule[]
  unmatched: "park" | "ask"
}

export interface Move {
  from: string
  to: string
  rule: number | null
  if: string | null
  reason: string | null
  limit: string | null
  then: string | null
  by: string
  at: string
}

export interface LogEvent {
  seq: number
  at: string
  by: string
  event: string
  [field: string]: unknown
}

export interface Run {
  ws: string
  product: string
  id: string
  status: "new" | "running" | "waiting" | "parked" | "done" | "halted"
  at: string | null
  start: string
  input: Record<string, unknown>
  created_at: string
  created_by: string
  updated_at: string
  events: number
  cost_usd: number
  active_secs: number
  limits: { budget_usd: number; active_time_secs: number; back_edges: { used: number; may: number } | null }
  steps: Step[]
  moves: Move[]
  decisions: { taken_at: string; to: string; note: string | null; by: string; at: string }[]
  problems: string[]
  halted: string | null
  halt_card: string | null
  card: string | null
  parked_at: string | null
  said: string
  record: string
  log: LogEvent[]
  earlier: number
  read_at: string
  queued_said: string | null
}

export interface Pane {
  at: string
  step: string
  agent: string | null
  live: boolean
  backend?: string
  text?: string
  earlier?: number
  note?: string
  open?: Open | null
}

export interface SharedJob {
  ws: string
  product: string
  run: string
  step: string
  round: number
  pr: string
  head: string
  job: string | null
  state: "launching" | "started"
  since: string
}

export interface SharedWaiting {
  ws: string
  product: string
  waiting: number
  oldest: string
}

export interface SharedEnded {
  ws: string
  product: string
  run: string
  step: string
  round: number
  pr: string
  head: string
  job: string | null
  outcome: "done" | "ended" | "failed" | "cancelled"
  why: string | null
  verdict: string | null
  ended: string
  took_secs: number | null
}

export interface SharedAgent {
  name: string
  kind: "reviewer" | "qa"
  focus: string | null
  about: string | null
  concurrency: number
  state: string
  stopped: { at: string; note: string | null } | null
  jobs: SharedJob[]
  queue: SharedWaiting[]
  recent: SharedEnded[]
  unread: string[]
}

// `error`: why `cel shared list` gave no agents (its own words), else null
export interface SharedFeed {
  at: string
  saved?: boolean
  as_of?: string | null
  from_copy?: string[]
  last_good_as_of?: string | null
  file: string | null
  agents: SharedAgent[]
  error: string | null
  loading: string[]
}

const REFRESH_MS = 8000
const LOADING_REFRESH_MS = 2000

export interface Polled<T> {
  data: T | null
  error: string | null
  // asks the feed again now, after an answer that left the state unknown
  refresh: () => void
}

// One poll per URL, as the other screens poll; a feed still reading says
// so in `loading`, and the next ask comes sooner. A URL of null asks nothing.
export function usePoll<T>(url: string | null, every = REFRESH_MS): Polled<T> {
  const pushed = useLive(url)
  const [again, setAgain] = useState(0)
  const [state, setState] = useState<{ data: T | null; error: string | null; url: string | null }>({ data: null, error: null, url })
  useEffect(() => {
    if (!url) return
    let alive = true
    let timer: ReturnType<typeof setTimeout> | undefined
    const controller = new AbortController()
    const tick = async () => {
      let next = every
      try {
        const response = await fetch(url, { signal: controller.signal, headers: { accept: "application/json" } })
        if (!response.ok) throw new Error(`${response.status} ${(await response.text()).slice(0, 160)}`)
        const data = (await response.json()) as T & { loading?: string[] }
        if (data.loading?.length) next = LOADING_REFRESH_MS
        if (alive) setState({ data, error: null, url })
      } catch (error) {
        if (!alive || controller.signal.aborted) return
        setState((s) => ({ ...s, url, error: error instanceof Error ? error.message : String(error) }))
      }
      if (alive) timer = setTimeout(tick, next)
    }
    void tick()
    return () => {
      alive = false
      controller.abort()
      clearTimeout(timer)
    }
  }, [url, every, pushed, again])
  const refresh = () => setAgain((n) => n + 1)
  return state.url === url ? { data: state.data, error: state.error, refresh } : { data: null, error: null, refresh }
}

export interface RunRef {
  ws: string
  product: string
  id: string
}

const q = (o: Record<string, string>) => new URLSearchParams(o).toString()

export const useRuns = (ws: string) => usePoll<RunsFeed>(`/api/v2/runs?${q({ ws })}`)
export const useRun = (r: RunRef | null) => usePoll<Run>(r && `/api/v2/run?${q({ ws: r.ws, product: r.product, id: r.id })}`)
export const usePane = (r: RunRef | null, step: string | null) =>
  usePoll<Pane>(r && step ? `/api/v2/run-pane?${q({ ws: r.ws, product: r.product, id: r.id, step })}` : null, 4000)
export const useShared = (ask: boolean) => usePoll<SharedFeed>(ask ? "/api/v2/shared" : null)
export const SHARED = "shared:"

const KIND_WORD: Record<SharedAgent["kind"], string> = { reviewer: "a shared reviewer", qa: "a shared QA agent" }

// A step's shared owner as the box declares it ("shared:reviewer, a shared
// reviewer"); "a shared agent" when the box no longer declares it, or its
// list could not be read. The Runs and Pipelines screens both say it so.
export function sharedOwner(owner: string, agents: SharedAgent[]) {
  const a = agents.find((x) => SHARED + x.name === owner)
  return `${owner}, ${a ? KIND_WORD[a.kind] : "a shared agent"}`
}

// `<ws>/<product>/<id>`, the run's place in the page's address
export const runKey = (r: RunRef) => `${r.ws}/${r.product}/${r.id}`
export function parseRunKey(key: string | null): RunRef | null {
  const m = /^([^/]+)\/([^/]+)\/(\d{6}-\d{6}-[0-9a-f]{4})$/.exec(key ?? "")
  return m ? { ws: m[1], product: m[2], id: m[3] } : null
}

export const LIVE = (status: string) => status !== "done"

// What a run was asked to do: its request, else its first text field.
export function askOf(input: Record<string, unknown>) {
  const text = typeof input.request === "string" ? input.request : Object.values(input).find((v) => typeof v === "string")
  return typeof text === "string" ? text : ""
}

// The box: one message, the owner's, to the agent the run record names for the step - the page sends which step, never an address.
export const sendMail = (r: RunRef, step: string, text: string): Promise<Sent> =>
  sendControl("/api/v2/act", JSON.stringify({ action: "run.mail", args: { ws: r.ws, product: r.product, run: r.id, step, text } }))

export function mailOf(sent: Sent): { ok: boolean; text: string } {
  return { ok: sent.ok, text: sent.ok ? sent.text : failedWords(sent, "message") }
}

// The owner stops a run through cel (`cel pipeline run stop`, which refuses an agent).
export const sendStop = (r: RunRef): Promise<Sent> => sendControl("/api/v2/run/stop", JSON.stringify({ ws: r.ws, product: r.product, id: r.id }))

// cel's own words for the stop: what it said, or its refusal in its words.
export function stopOf(r: RunRef, sent: Sent): { ok: boolean; text: string } {
  if (!sent.ok) return { ok: false, text: failedWords(sent) }
  try {
    const parsed: unknown = JSON.parse(sent.text)
    const said = typeof parsed === "object" && parsed !== null && "said" in parsed ? parsed.said : undefined
    return { ok: true, text: typeof said === "string" && said ? said : `Stopped run ${r.id}.` }
  } catch (error) {
    return { ok: false, text: error instanceof Error ? error.message : String(error) }
  }
}

// The owner's ask again, as a new run of the same product (`cel pipeline run start`, which refuses an agent).
export const sendFresh = (r: RunRef, ask: string): Promise<Sent> => sendControl("/api/v2/pipeline/start", JSON.stringify({ ws: r.ws, product: r.product, request: ask }))

export function freshOf(sent: Sent): { ok: boolean; text: string } {
  if (!sent.ok) return { ok: false, text: failedWords(sent) }
  try {
    const parsed: unknown = JSON.parse(sent.text)
    const id = typeof parsed === "object" && parsed !== null && "id" in parsed ? parsed.id : undefined
    return { ok: true, text: typeof id === "string" ? `Started a fresh run, ${id}, with the same ask.` : "Started a fresh run with the same ask." }
  } catch (error) {
    return { ok: false, text: error instanceof Error ? error.message : String(error) }
  }
}
