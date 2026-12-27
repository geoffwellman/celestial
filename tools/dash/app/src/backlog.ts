import { useCallback, useEffect, useState } from "react"
import { onTalkLive, refreshMs } from "./liveTalk"
import { useLive } from "./live"

// The Backlog feed (tools/dash/backlog.mjs). Its first answer, GET /api/v2/backlog?ws, holds the OPEN items as rows, each
// product's counts and the workspaces' read state. The finished items, the archive, one item whole (its why, criteria, linked
// PRs, verdict and history) and the search are asked for when they are wanted, as parts of the same read: see backlogPath.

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

// a row: what the list draws, and every filter, sort and count reads
export interface Row {
  ws: string
  product: string
  id: string
  title: string
  status: string
  rank: number | null
  verdict: { result: "accepted" | "rejected"; by: string | null } | null
  archived?: boolean
}

// one item whole: its row's fields and what the Details draw
export interface Item extends Omit<Row, "verdict"> {
  why: string | null
  acceptance: { id: string | null; text: string; evidence: string | null }[]
  ready: { by: string | null; at: string | null } | null
  assignee: string | null
  builder: string | null
  prs: LinkedPr[]
  verdict: Verdict | null
  created_at: string | null
  updated_at: string | null
  url: string | null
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
  // the highest rank in the product: the most a rank can move to (the first answer's; a missing one is no rank)
  top_rank?: number
}

// a product whose backlog (its working file) or its archive cannot be read: its items are not in the feed (cel backlog list --all names it)
export interface BacklogUnread {
  ws: string
  product: string
  part: "backlog" | "archive"
}

export interface BacklogFeed {
  at: string
  // a short hash of the whole feed's items, which every part is cut from: a part is read again when it moves (not for each `at`)
  stamp: string
  workspaces: string[]
  products: BacklogProduct[]
  items: Row[]
  loading: string[]
  unavailable: string[]
  // absent from a server older than this page (an update restarts it a moment after the page's files change)
  unreadable?: BacklogUnread[]
}

// a list part: the finished items (done), the archive (archived), or every item (all, the palette's)
export interface ListPart {
  at: string
  part: "done" | "archived" | "all"
  items: Row[]
}

// the verdicts of the seven days before the read: the Product page's This week
export interface WeekRow {
  ws: string
  product: string
  id: string
  status: string
  verdict: { result: "accepted" | "rejected"; at: string }
}
export interface WeekPart {
  at: string
  part: "week"
  items: WeekRow[]
}

export interface ItemPart {
  at: string
  item: Item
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

// The address of a part of the Backlog feed for one workspace (or all): list (with its part), item (with its product and id),
// search (with its words). Each part is read again when the first answer moves (usePart's version).
export const backlogPath = (part: "list" | "item" | "search", query: Record<string, string>) => `/api/v2/backlog/${part}?${new URLSearchParams(query)}`

// What the owner can do to an item from the screen: rank it, sign its criteria off, drop it. Each is one
// `cel backlog` verb (POST /api/v2/backlog/act), and cel says who may: a refusal comes back in its words.
export type BacklogAct =
  | { action: "rank"; rank: number }
  | { action: "ready" }
  | { action: "drop"; why: string }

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
export const itemKey = (i: { ws: string; product: string; id: string }) => `${i.ws}/${i.product}/${i.id}`

// the row of an item whole (the Details' header while the page has no row for it)
export const rowOfItem = (i: Item): Row => ({
  ws: i.ws,
  product: i.product,
  id: i.id,
  title: i.title,
  status: i.status,
  rank: i.rank,
  verdict: i.verdict ? { result: i.verdict.result, by: i.verdict.by } : null,
  ...(i.archived ? { archived: true } : {}),
})

export interface SearchFeed {
  at: string
  words: string[]
  // the matches over every item the server holds: open, finished and archived, as rows
  items: Row[]
  // the parts that could not be searched: backlog:<ws> (no read) and archive:<ws> (its archive unread)
  unavailable: string[]
  // backlog:<ws> parts still being read: the search is asked again
  loading?: string[]
}

// THE SEARCH RULE. cel's `backlog search` (lib/backlog.sh _backlog_do_search) and the dashboard's own search (tools/dash/backlog.mjs
// searchHit) are this rule: the words are the query split on spaces, each one must hold, ignoring ASCII case, in the item's id,
// title, why, each criterion's text and evidence, and its verdict's note; one word that is a backlog id (b<n>) names that item
// instead. A row holds only its id and title, so a row the page holds is matched on those alone; the server matches the rest.
// The order is the one backlogSearch gives: the working items before the archive, each group by workspace, product, then rank
// (unranked last) or id.
export const SEARCH_WORD_MAX = 200
export const searchWords = (query: string): string[] => query.slice(0, SEARCH_WORD_MAX).split(/\s+/).filter(Boolean)

// lower case for ASCII letters only, as jq's ascii_downcase and the server's rule do
const asciiLower = (s: string) => s.replace(/[A-Z]+/g, (m) => m.toLowerCase())

type Searchable = Pick<Row, "id" | "title"> & {
  why?: string | null
  acceptance?: { text: string; evidence: string | null }[]
  verdict?: { result?: string; note?: string | null } | null
}

export function searchHit(item: Searchable, words: string[]): boolean {
  const w = words.map(asciiLower)
  if (w.length === 1 && /^b[1-9][0-9]*$/.test(w[0])) return item.id === w[0]
  const text = asciiLower(
    [item.id, item.title, item.why ?? "", ...(item.acceptance ?? []).flatMap((a) => [a.text, a.evidence ?? ""]), item.verdict?.note ?? ""].join("\n"),
  )
  return w.every((x) => text.includes(x))
}

export interface SearchOrder {
  workspaces: string[]
  products: { ws: string; name: string }[]
}

export function searchSort<T extends Row>(items: T[], order: SearchOrder): T[] {
  const num = (i: Row) => Number(i.id.slice(1))
  return [...items].sort(
    (a, b) =>
      Number(a.archived === true) - Number(b.archived === true) ||
      order.workspaces.indexOf(a.ws) - order.workspaces.indexOf(b.ws) ||
      order.products.findIndex((p) => p.ws === a.ws && p.name === a.product) - order.products.findIndex((p) => p.ws === b.ws && p.name === b.product) ||
      (a.archived === true ? 0 : Number(a.rank === null) - Number(b.rank === null) || (a.rank ?? 0) - (b.rank ?? 0)) ||
      num(a) - num(b),
  )
}

// The rows already on screen keep their order; a row new to the list follows them, in the search's order. So a late answer
// adds rows after the ones shown and never moves one.
export function keepOrder(shown: string[], rows: Row[]): string[] {
  const have = new Set(rows.map(itemKey))
  const kept = shown.filter((k) => have.has(k))
  const seen = new Set(kept)
  return [...kept, ...rows.map(itemKey).filter((k) => !seen.has(k))]
}

export type ArchiveSearch = "idle" | "pending" | "done" | "failed"

export interface SearchState {
  // the archive part: pending until the server has answered for every workspace in scope
  archive: ArchiveSearch
  // the server's matches (working items and archive), in its order; empty until it answers
  items: Row[]
  // the parts the server could not search, named as the feed names them
  unavailable: string[]
  // what the server refused or could not be reached for, in its words
  error: string | null
}

// the server is asked this long after the words last changed: the page's own open matches show before it, so the wait only
// delays what the server adds (the finished items and the archive)
const SEARCH_DEBOUNCE_MS = 100

// The server's half of a search: asked of the server once the words stop changing for a moment, never per keystroke. The
// answer for an older query is dropped the moment the words change (the request is aborted and its result ignored), and a
// server still reading a workspace's backlog is asked again. The page's own matches are computed by the screen from its rows.
export function useBacklogSearch(ws: string, query: string, pageStamp: string): SearchState {
  const words = searchWords(query)
  const key = `${ws} ${words.join(" ")}`
  // The state is the answer to one query (its key). A new query, or an empty one, starts pending: an answer from an earlier
  // query is never read as this one's. A change of the page's own rows (pageStamp) asks again quietly: the last answer for the
  // same query stays on screen until the new one comes.
  const [state, setState] = useState<{ key: string; data: SearchFeed | null; error: string | null }>({ key: "", data: null, error: null })
  useEffect(() => {
    if (!words.length) {
      setState((s) => (s.key === "" && s.data === null && s.error === null ? s : { key: "", data: null, error: null }))
      return
    }
    setState((s) => (s.key === key ? s : { key: "", data: null, error: null }))
    let alive = true
    let timer: ReturnType<typeof setTimeout> | undefined
    const controller = new AbortController()
    const ask = () => {
      fetch(backlogPath("search", { ws, q: words.join(" ") }), {
        signal: controller.signal,
        headers: { accept: "application/json" },
      })
        .then(async (response) => {
          if (!response.ok) throw new Error(`${response.status} ${(await response.text()).slice(0, 120)}`)
          return (await response.json()) as SearchFeed
        })
        .then((data) => {
          if (!alive) return
          if (data.loading?.length) {
            timer = setTimeout(ask, LOADING_REFRESH_MS)
            return
          }
          setState({ key, data, error: null })
        })
        .catch((error) => {
          if (!alive || controller.signal.aborted) return
          setState({ key, data: null, error: error instanceof Error ? error.message : String(error) })
        })
    }
    timer = setTimeout(ask, SEARCH_DEBOUNCE_MS)
    return () => {
      alive = false
      controller.abort()
      clearTimeout(timer)
    }
    // words is derived from query, which key already names
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [key, ws, pageStamp])
  if (!words.length) return { archive: "idle", items: [], unavailable: [], error: null }
  if (state.key !== key) return { archive: "pending", items: [], unavailable: [], error: null }
  if (state.error !== null) return { archive: "failed", items: [], unavailable: [], error: state.error }
  const data = state.data
  if (!data) return { archive: "pending", items: [], unavailable: [], error: null }
  return {
    archive: data.unavailable.length ? "failed" : "done",
    items: data.items,
    unavailable: data.unavailable,
    error: null,
  }
}

export const DONE_STATUSES = ["accepted", "landed", "dropped"]
