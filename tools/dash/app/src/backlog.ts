import { useCallback, useEffect, useState } from "react"
import { onTalkLive, refreshMs } from "./liveTalk"
import { sendControl } from "./api"
import { useLive } from "./live"

export const STATUSES = ["proposed", "ready", "building", "built", "accepted", "rejected", "landed", "dropped"] as const
export type Status = (typeof STATUSES)[number]

export interface Review {
  verdict: string
  by: string | null
  head: string | null
  at: string | null
  note: string | null
}

export interface LinkedPr {
  repo: string
  number: number
  url: string | null
  review: Review | null
  slots: (Review & { slot: string })[]
}

export interface Verdict {
  result: "accepted" | "rejected"
  by: string | null
  at: string | null
  heads: Record<string, string>
  note: string | null
  evidence: { path: string; sha256: string | null }[]
}

export interface Item {
  ws: string
  product: string
  id: string
  title: string
  why: string | null
  acceptance: { id: string | null; text: string; evidence: string | null }[]
  rank: number | null
  status: string
  ready: { by: string | null; at: string | null } | null
  assignee: string | null
  builder: string | null
  prs: LinkedPr[]
  verdict: Verdict | null
  created_at: string | null
  updated_at: string | null
  url: string | null
  archived?: boolean
}

export interface BacklogProduct {
  ws: string
  name: string
  state: "read" | "stale" | "loading" | "unavailable"
  // the time of the last good read, while a refresh after it fails
  as_of: string | null
  done: number
  // the done items that moved to the archive
  archived?: number
}

export interface BacklogFeed {
  at: string
  workspaces: string[]
  products: BacklogProduct[]
  items: Item[]
  loading: string[]
  unavailable: string[]
}

const REFRESH_MS = 8000
const LOADING_REFRESH_MS = 2000

export interface BacklogState {
  data: BacklogFeed | null
  error: string | null
  // ask again at once, after a change
  refresh: () => void
}

// One poll per workspace filter. While a workspace's backlog is still being
// read the server says so in `loading`, and the next ask comes sooner.
export function useBacklog(ws: string): BacklogState {
  const [state, setState] = useState<Pick<BacklogState, "data" | "error"> & { ws: string }>({ data: null, error: null, ws })
  const [ask, setAsk] = useState(0)
  const pushed = useLive(`/api/v2/backlog?ws=${encodeURIComponent(ws)}`)
  useEffect(() => {
    let alive = true
    let timer: ReturnType<typeof setTimeout> | undefined
    const controller = new AbortController()
    const tick = async () => {
      let next = refreshMs(REFRESH_MS)
      try {
        const response = await fetch(`/api/v2/backlog?ws=${encodeURIComponent(ws)}`, {
          signal: controller.signal,
          headers: { accept: "application/json" },
        })
        if (!response.ok) throw new Error(`${response.status} ${(await response.text()).slice(0, 120)}`)
        const data = (await response.json()) as BacklogFeed
        if (data.loading.length) next = LOADING_REFRESH_MS
        if (alive) setState({ data, error: null, ws })
      } catch (error) {
        if (!alive || controller.signal.aborted) return
        setState((s) => ({ ...s, ws, error: error instanceof Error ? error.message : String(error) }))
      }
      if (alive) timer = setTimeout(tick, next)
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
  }, [ws, ask, pushed])
  const refresh = useCallback(() => setAsk((n) => n + 1), [])
  return state.ws === ws ? { data: state.data, error: state.error, refresh } : { data: null, error: null, refresh }
}

// What the owner can do to an item from the screen: rank it, sign its criteria off, drop it. Each is one
// `cel backlog` verb (POST /api/v2/backlog/act), and cel says who may: a refusal comes back in its words.
export type BacklogAct =
  | { action: "rank"; rank: number }
  | { action: "ready" }
  | { action: "drop"; why: string }

export async function actOn(item: Pick<Item, "ws" | "product" | "id">, act: BacklogAct): Promise<{ ok: boolean; text: string }> {
  try {
    const sent = await sendControl("/api/v2/backlog/act", JSON.stringify({ ws: item.ws, product: item.product, id: item.id, ...act }))
    return { ok: sent.ok, text: sent.text || `${sent.status}` }
  } catch (error) {
    return { ok: false, text: error instanceof Error ? error.message : String(error) }
  }
}

// What happened to an item, in the order work goes, from the record the item keeps: when it was written, signed off, taken,
// reviewed, judged and last changed. (A backlog item holds no event log of its own, so this is what its fields say.)
export interface Happening {
  at: string | null
  text: string
}
export function historyOf(item: Item): Happening[] {
  const out: Happening[] = []
  if (item.created_at) out.push({ at: item.created_at, text: "Written" })
  if (item.ready) out.push({ at: item.ready.at, text: `Criteria signed off by ${item.ready.by ?? "?"}` })
  if (item.builder) out.push({ at: null, text: `Taken by ${item.builder}` })
  for (const pr of item.prs) {
    out.push({ at: null, text: `Built by ${pr.repo}#${pr.number}` })
    if (pr.review) out.push({ at: pr.review.at, text: `${pr.repo}#${pr.number}: review ${pr.review.verdict} by ${pr.review.by ?? "?"}` })
  }
  if (item.verdict) out.push({ at: item.verdict.at, text: `Judged ${item.verdict.result} by ${item.verdict.by ?? "?"}${item.verdict.note ? `: ${item.verdict.note}` : ""}` })
  if (item.status === "dropped") out.push({ at: item.updated_at, text: "Dropped" })
  else if (item.updated_at && item.updated_at !== item.created_at) out.push({ at: item.updated_at, text: `Last changed (${item.status})` })
  if (item.archived) out.push({ at: null, text: "Moved to the archive" })
  return out
}

export const productKey = (p: { ws: string; name?: string; product?: string }) => `${p.ws}/${p.name ?? p.product}`
export const itemKey = (i: Item) => `${i.ws}/${i.product}/${i.id}`

export interface SearchFeed {
  at: string
  words: string[]
  items: Item[]
  unavailable: string[]
}

export interface SearchState {
  data: SearchFeed | null
  error: string | null
  pending: boolean
}

// The words of a search over every product's backlog, the archive included.
// Asked when the words change, once: a search is not a poll.
export function useBacklogSearch(ws: string, query: string): SearchState {
  const words = query.trim()
  const key = `${ws} ${words}`
  const [state, setState] = useState<SearchState & { key: string }>({ data: null, error: null, pending: false, key: "" })
  useEffect(() => {
    if (!words) return
    let alive = true
    const controller = new AbortController()
    setState({ data: null, error: null, pending: true, key })
    fetch(`/api/v2/backlog/search?ws=${encodeURIComponent(ws)}&q=${encodeURIComponent(words)}`, {
      signal: controller.signal,
      headers: { accept: "application/json" },
    })
      .then(async (response) => {
        if (!response.ok) throw new Error(`${response.status} ${(await response.text()).slice(0, 120)}`)
        return (await response.json()) as SearchFeed
      })
      .then((data) => {
        if (alive) setState({ data, error: null, pending: false, key })
      })
      .catch((error) => {
        if (!alive || controller.signal.aborted) return
        setState({ data: null, error: error instanceof Error ? error.message : String(error), pending: false, key })
      })
    return () => {
      alive = false
      controller.abort()
    }
  }, [key, ws, words])
  return state.key === key ? { data: state.data, error: state.error, pending: state.pending } : { data: null, error: null, pending: !!words }
}

export const DONE_STATUSES = ["accepted", "landed", "dropped"]
