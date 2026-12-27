import { useEffect, useState } from "react"
import { useLive } from "./live"
import type { Open } from "./attach"

// What the server spliced into the page: the control token, the build line,
// the update note. A placeholder left in a dev build reads as nothing.
export const meta = (name: string) => {
  const value = document.querySelector(`meta[name="${name}"]`)?.getAttribute("content") ?? ""
  return value.startsWith("__CEL_") ? "" : value
}

// THE CONTROL TOKEN ACROSS A RESTART. The server makes its control token once per
// start, so a page opened before a restart holds a token the server no longer
// knows. It refuses that POST before doing any work, and marks the refusal with
// `x-cel-refusal: token`. The page then takes the current token from GET
// /api/session into its meta tag and sends the same request once more. A second
// refusal is said here in plain words, never in the server's own.
const TOKEN_REFUSED = "The dashboard restarted and refused this; reload the page and try again."

async function renewToken(): Promise<boolean> {
  try {
    const response = await fetch("/api/session", { headers: { accept: "application/json" } })
    if (!response.ok) return false
    const { csrfToken } = (await response.json()) as { csrfToken?: unknown }
    const slot = document.querySelector<HTMLMetaElement>('meta[name="cel-csrf-token"]')
    if (typeof csrfToken !== "string" || !csrfToken || !slot) return false
    slot.content = csrfToken
    return true
  } catch {
    return false
  }
}

// What a write answered. `unknown` is the one thing a screen reads about a failure: true when cel was started and
// gave no answer, so the change may or may not have been made. Otherwise the failure is a refusal, and `text` is cel's
// reason. The status is never read for this.
export interface Sent {
  ok: boolean
  status: number
  text: string
  unknown: boolean
}

// THE OUTCOME HEADER. The server marks every write that did not succeed with x-cel-outcome: `refused` (nothing was
// done; the words are the reason) or `unknown` (cel was started and gave no answer; it may have been done). With no mark,
// a 5xx is unknown and anything else a refusal.
const outcomeOf = (response: Response): boolean => {
  const mark = response.headers.get("x-cel-outcome")
  if (mark === "unknown") return true
  if (mark === "refused") return false
  return response.status >= 500
}

// One POST to a control with the page's token. A refusal for the token is sent
// once more with the current one; a refusal that survives is the plain line.
export async function sendControl(url: string, body?: string, keepalive = false): Promise<Sent> {
  for (let sent = 0; ; sent++) {
    const response = await fetch(url, {
      method: "POST",
      headers: { "content-type": "application/json", "x-cel-csrf": meta("cel-csrf-token") },
      body,
      keepalive,
    })
    const refused = response.headers.get("x-cel-refusal") === "token"
    if (!refused || sent === 1 || !(await renewToken())) {
      if (refused) return { ok: false, status: response.status, text: TOKEN_REFUSED, unknown: false }
      const unknown = !response.ok && outcomeOf(response)
      return { ok: response.ok, status: response.status, text: (await response.text()).trim(), unknown }
    }
  }
}

export interface AgentError {
  message: string
  since: string | null
}

export interface AgentLoop {
  kind: "accident" | "wish" | "gated"
  until: string | null
  runs: number
  cost: number
  partial: boolean
}

export interface Agent {
  name: string
  ws: string
  product: string | null
  role: "product agent" | "workspace agent" | "lane" | "reviewer" | "QA" | "lead" | "core" | "team member"
  lane?: string
  status: string
  runtime: string | null
  backend: string | null
  model?: string | null
  since?: string | null
  unread?: number
  branch?: string
  pr?: number
  repo?: string
  focus?: string
  title?: string
  error?: AgentError | null
  // the loop the agent has on (the steward's loops step): its kind, when a bounded one ends, its runs and its cost
  loop?: AgentLoop | null
  // what cel says the agent is and where it runs: its class, its host (the box or its sandbox), its
  // Rex window or Herdr pane, its memory, its gateway pool and whether that pool is applied yet
  class?: string | null
  host?: "box" | "sandbox"
  sandbox?: string
  pane?: string | null
  rex_window?: string
  rex_host?: string | null
  memory_mb?: number | null
  pool?: string | null
  pool_applied?: boolean
  // a Rex agent: its Rex session, and the command the owner runs to open its terminal (the run page's Attach)
  rex_session?: string
  open?: Open | null
}

export interface Product {
  ws: string
  name: string
  mode: string
  repos: string[]
  agent: { name: string; status: string; model: string | null; since: string | null; unread: number; error?: AgentError | null } | null
  lanes: { name: string; lane: string; status: string; error?: AgentError | null }[]
  worktrees: number | null
  agents: { total: number; working: number; blocked: number }
  prs: { open: number; approved: number; changes: number; draft: number; conflicting: number }
}

export interface PullRequest {
  ws: string
  repo: string
  number: number
  title: string
  url: string
  branch: string
  review: string
  mergeable: string
  draft: boolean
  // the checks at its head in one word (the server's forge.mjs checksOf); unknown when they could not be read
  checks: "green" | "failing" | "pending" | "none" | "unknown"
  waiting?: string[]
  product: string | null
}

export interface UsageWindow {
  label: string
  name: string
  scope: string | null
  used_pct: number
  projected_pct: number
  level: "ok" | "warn" | "bad"
  at_risk: boolean
  resets: string | null
  last_known?: boolean
  read_at?: string | null
}

export interface UsageAccount {
  who: string
  state: string
  reason: string
  // its newest read failed: why, and when one last worked. The account itself may be fine (state).
  read_failed?: { why: string; read_at: string | null }
  at_risk: boolean
  tags: string[]
  windows: UsageWindow[]
  renews?: string | null
}

export interface UsageReading {
  at: string | null
  age_s: number | null
  refreshing: boolean
  failed: { at: string; why: string } | null
}

export interface Usage {
  summary: {
    at_risk: { who: string; provider: string; window: string }[]
    orch: { serving: number; of: number }
    below_floor: number
    funded: number
    funded_by: string[]
  }
  groups: { provider: string; title: string; accounts: UsageAccount[] }[]
  balances: { provider: string; workspaces: string[]; remaining: number | null; vetoed: boolean }[]
  reading?: UsageReading | null
}

export interface Home {
  away?: { on: boolean; since: string | null } | null
  at: string
  workspaces: string[]
  registry: string[]
  products: Product[]
  agents: Agent[]
  prs: PullRequest[]
  needsYou: { total: number; urgent: number; by: { ws: string; n: number; urgent: number }[] } | null
  usage: Usage | null
  box: { host: string; total_mb?: number | null; used_pct?: number | null; agents_rss_mb?: number | null }
  loading: string[]
  unavailable: string[]
  // why, for an unavailable source no declared account can read
  reasons?: Record<string, string>
  // a copy saved before a restart (b108): `saved` with `as_of` its time while the box is read again; `last_good_as_of` the
  // time of the last good answer a failed live read falls back on; `from_copy` the parts that still come from the copy once
  // the rest is live
  saved?: boolean
  as_of?: string
  from_copy?: string[]
  last_good_as_of?: string
}

const REFRESH_MS = 8000
const LOADING_REFRESH_MS = 2000

export interface Feed {
  data: Home | null
  error: string | null
}

// One poll per workspace filter. While the server is still reading a source
// it says so in `loading`, and the next ask comes sooner.
export function useHome(ws: string): Feed {
  const pushed = useLive(`/api/v2/home?ws=${encodeURIComponent(ws)}`)
  const [state, setState] = useState<Feed & { ws: string }>({ data: null, error: null, ws })
  useEffect(() => {
    let alive = true
    let timer: ReturnType<typeof setTimeout> | undefined
    const controller = new AbortController()
    const tick = async () => {
      let next = REFRESH_MS
      try {
        const response = await fetch(`/api/v2/home?ws=${encodeURIComponent(ws)}`, {
          signal: controller.signal,
          headers: { accept: "application/json" },
        })
        if (!response.ok) throw new Error(`${response.status} ${(await response.text()).slice(0, 120)}`)
        const data = (await response.json()) as Home
        if (data.loading.length || data.usage?.reading?.refreshing) next = LOADING_REFRESH_MS
        if (alive) setState({ data, error: null, ws })
      } catch (error) {
        if (!alive || controller.signal.aborted) return
        setState((s) => ({ ...s, ws, error: error instanceof Error ? error.message : String(error) }))
      }
      if (alive) timer = setTimeout(tick, next)
    }
    void tick()
    return () => {
      alive = false
      controller.abort()
      clearTimeout(timer)
    }
  }, [ws, pushed])
  return state.ws === ws ? state : { data: null, error: null }
}
