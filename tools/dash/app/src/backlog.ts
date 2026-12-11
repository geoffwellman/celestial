import { useEffect, useState } from "react"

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
}

// One poll per workspace filter. While a workspace's backlog is still being
// read the server says so in `loading`, and the next ask comes sooner.
export function useBacklog(ws: string): BacklogState {
  const [state, setState] = useState<BacklogState & { ws: string }>({ data: null, error: null, ws })
  useEffect(() => {
    let alive = true
    let timer: ReturnType<typeof setTimeout> | undefined
    const controller = new AbortController()
    const tick = async () => {
      let next = REFRESH_MS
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
    return () => {
      alive = false
      controller.abort()
      clearTimeout(timer)
    }
  }, [ws])
  return state.ws === ws ? { data: state.data, error: state.error } : { data: null, error: null }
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
