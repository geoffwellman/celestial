import { useCallback, useEffect, useState } from "react"
import { meta } from "./api"

// The Accounts screen's feed: GET /api/v2/accounts (the box's gateway accounts
// and pools as `cel gateway pools --json` gives them, each pool's usage as
// `cel quota --json` gives it), and POST /api/v2/accounts/save (the pool settings
// through `cel gateway pools set`) and /api/v2/accounts/apply (`cel gateway
// pools --apply`). The server passes on only the fields named here; every word
// and value is cel's.

export interface Fault {
  field: string
  line: string
}

export interface GatewayAccount {
  provider: string
  id: string
  org: string | null
  email: string | null
  plan: string | null
  disabled: boolean
  usable: boolean
  pool: string | null
}

export interface GatewayPool {
  name: string
  accounts: { id: string; org: string | null; usable: boolean }[]
}

export interface Workspace {
  name: string
  kind: string | null
  mapped: string | null
  pool: string | null
  from: "map" | "box default" | "none" | null
}

export interface Window {
  account: string | null
  name: string | null
  scope: string | null
  used_pct: number | null
  resets_at: string | null
  last_known: boolean
}

export interface PoolUsage {
  name: string
  default: boolean
  overflow: string | null
  total: number | null
  usable: number | null
  state: "free" | "full" | "unknown"
  full: boolean
  resets_at: string | null
  tightest: Window | null
  cooling: { account: string | null; until: string | null }[]
  cooling_unknown: string[]
  unusable: { account: string | null; why: string }[]
  out: { account: string | null; why: string }[]
  accounts: {
    id: string | null
    usable: boolean
    disabled: boolean
    cooling: boolean | null
    cooling_until: string | null
    spent: string[]
    tightest: Window | null
  }[]
}

export interface AccountsFeed {
  at: string
  error: string | null
  loading: string[]
  unavailable: string[]
  set: boolean | null
  ok: boolean | null
  applied: boolean | null
  faults: Fault[]
  warnings: Fault[]
  default_pool: string | null
  default_overflow: string | null
  pools: GatewayPool[]
  accounts: GatewayAccount[]
  workspaces: Workspace[]
  usage: { pools: PoolUsage[] } | null
}

// The pool settings cel's `set` takes: an absent key is removed from the box config.
export interface Draft {
  pools: Record<string, string[]>
  default_pool: string | null
  default_overflow: string | null
  workspace_pools: Record<string, string>
}

// The owner's moves on the screen, over the saved feed: an account's pool (null
// for none), a workspace's pool (null for the box default). Nothing is moved until
// the owner moves it, so the saved state is the feed's own.
export interface Moves {
  accounts: Record<string, string | null>
  workspaces: Record<string, string | null>
}

export const NO_MOVES: Moves = { accounts: {}, workspaces: {} }

export function draftOf(feed: AccountsFeed, moves: Moves): Draft {
  const poolOf = (a: GatewayAccount) => (a.id in moves.accounts ? moves.accounts[a.id] : a.pool)
  const pools = Object.fromEntries(
    feed.pools.map((p) => [p.name, feed.accounts.filter((a) => a.provider === "claude" && poolOf(a) === p.name).map((a) => a.id)])
  )
  const workspace_pools = Object.fromEntries(
    feed.workspaces.flatMap((w) => {
      const pool = w.name in moves.workspaces ? moves.workspaces[w.name] : w.mapped
      return pool ? [[w.name, pool]] : []
    })
  )
  return { pools, default_pool: feed.default_pool, default_overflow: feed.default_overflow, workspace_pools }
}

export const isDirty = (feed: AccountsFeed, moves: Moves) =>
  JSON.stringify(draftOf(feed, moves)) !== JSON.stringify(draftOf(feed, NO_MOVES))

export interface AccountsState {
  data: AccountsFeed | null
  error: string | null
  refresh: () => void
}

const REFRESH_MS = 8000
const LOADING_REFRESH_MS = 2000

// One poll of the feed; `refresh` asks again at once, after a save or an apply.
export function useAccounts(): AccountsState {
  const [state, setState] = useState<{ data: AccountsFeed | null; error: string | null }>({ data: null, error: null })
  const [ask, setAsk] = useState(0)
  useEffect(() => {
    let alive = true
    let timer: ReturnType<typeof setTimeout> | undefined
    const controller = new AbortController()
    const tick = async () => {
      let next = REFRESH_MS
      try {
        const response = await fetch("/api/v2/accounts", { signal: controller.signal, headers: { accept: "application/json" } })
        if (!response.ok) throw new Error(`${response.status} ${(await response.text()).slice(0, 120)}`)
        const data = (await response.json()) as AccountsFeed
        if (data.loading.length) next = LOADING_REFRESH_MS
        if (alive) setState({ data, error: null })
      } catch (error) {
        if (!alive || controller.signal.aborted) return
        setState((s) => ({ ...s, error: error instanceof Error ? error.message : String(error) }))
      }
      if (alive) timer = setTimeout(tick, next)
    }
    void tick()
    return () => {
      alive = false
      controller.abort()
      clearTimeout(timer)
    }
  }, [ask])
  const refresh = useCallback(() => setAsk((n) => n + 1), [])
  return { data: state.data, error: state.error, refresh }
}

// What cel said about a write: its own words, passed on by name.
export interface WriteAnswer {
  ok: boolean
  saved: boolean
  applied: boolean
  faults: Fault[]
  warnings: Fault[]
  changed: string[]
  refused: string | null
}

// `answer` is set when cel answered (a draft it found invalid is an answer, not a
// failure of the request); `text` says why there is no answer.
export type WriteResult = { ok: true; answer: WriteAnswer } | { ok: false; text: string; answer?: WriteAnswer }

function parseAnswer(text: string): WriteAnswer | null {
  try {
    const v = JSON.parse(text) as Partial<WriteAnswer> | null
    return v && typeof v === "object" ? (v as WriteAnswer) : null
  } catch {
    return null
  }
}

async function post(url: string, body?: Draft): Promise<WriteResult> {
  try {
    const response = await fetch(url, {
      method: "POST",
      headers: { "content-type": "application/json", "x-cel-csrf": meta("cel-csrf-token") },
      body: body === undefined ? undefined : JSON.stringify(body),
    })
    const text = await response.text()
    const answer = parseAnswer(text)
    if (response.ok && answer) return { ok: true, answer }
    if (response.status === 409 && answer) return { ok: false, text: "", answer }
    return { ok: false, text: text.trim() || String(response.status) }
  } catch (error) {
    return { ok: false, text: error instanceof Error ? error.message : String(error) }
  }
}

// The owner's Save: the whole draft, through `cel gateway pools set`, which checks
// it, refuses an agent and writes nothing when it is invalid.
export const saveDraft = (draft: Draft) => post("/api/v2/accounts/save", draft)

// The owner's Apply, through `cel gateway pools --apply`: the saved pools, never
// the draft on the screen.
export const applyPools = () => post("/api/v2/accounts/apply")
