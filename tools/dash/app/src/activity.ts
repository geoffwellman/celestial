import { useSyncExternalStore } from "react"
import { sendControl, type Product, type Sent } from "./api"
import { failedWords } from "./press"
import { productKey } from "./backlog"
import { hrefFor, PRODUCT_PATH } from "./router"
import { usePoll } from "./runs"
import { hold } from "./boundary"

// GET /api/v2/news?ws= (tools/dash/v2.mjs `news`): what happened, newest first. A row says what it is
// about: a PR (`repo`, `number`, `url`), a backlog item (`product`, `item`), a run (`product`, `run`) or a
// decision card (`card`). `seen` is when this browser last looked.
export interface NewsRow {
  ts: string
  ws: string
  kind: "landed" | "built" | "added" | "incident" | "notice" | "ask"
  text: string
  url?: string
  repo?: string
  number?: number
  product?: string
  item?: string
  run?: string
  card?: string
}

export interface NewsFeed {
  at: string
  seen: string
  new: number
  items: NewsRow[]
  loading: string[]
  unavailable: string[]
  // a copy saved before a restart (b108): `saved` with `as_of` its time while the box is read again; `from_copy` once only
  // the rows of the sources still being read come from it
  saved?: boolean
  as_of?: string
  from_copy?: string[]
  last_good_as_of?: string
}

export const useNews = (ws: string) => usePoll<NewsFeed>(`/api/v2/news?${new URLSearchParams({ ws })}`, 4000)

export const KINDS = [
  { value: "all", label: "Everything" },
  { value: "landed", label: "Landed" },
  { value: "built", label: "Built" },
  { value: "added", label: "Items added" },
  { value: "incident", label: "Incidents" },
  { value: "notice", label: "Notices" },
  { value: "ask", label: "Asks" },
] as const
export const KIND_LABEL: Record<string, string> = { landed: "landed", built: "built", added: "item added", incident: "incident", notice: "notice", ask: "ask" }

// The time the owner pressed Mark as seen on this page, until the feed says it itself: the page and the
// rail's count answer the press at once. One value for the whole app.
let marked: string | null = null
const listeners = new Set<() => void>()
const subscribe = (l: () => void) => {
  listeners.add(l)
  return () => {
    listeners.delete(l)
  }
}
export const useMarked = () => useSyncExternalStore(subscribe, () => marked)
export const resetMarked = () => {
  marked = null
}

// The mark sent as it is, so the press holds its control until cel answers.
export const sendSeen = (): Promise<Sent> => sendControl("/api/v2/seen")

// cel's answer to the mark: an accepted mark moves the time looked; a refusal is said in cel's words.
export function seenOf(sent: Sent): { ok: boolean; text: string } {
  if (!sent.ok) return { ok: false, text: failedWords(sent) }
  marked = new Date().toISOString()
  for (const l of listeners) l()
  return { ok: true, text: "" }
}

// The rows, the time looked last (the later of the feed's and the press) and the ones after it.
export function newsOf(data: NewsFeed | null, mark: string | null) {
  const items = Array.isArray(data?.items) ? data.items : []
  const seen = data ? (mark && mark > data.seen ? mark : data.seen) : null
  // a row whose time cannot be read is not fresh: the rail's count and the Activity page both hold for it
  const fresh = seen ? items.filter((i) => hold(() => i.ts > seen, false)) : []
  return { items, seen, fresh }
}

// The rail's Activity count is the last one this browser read for the workspace filter, with the time it was read,
// until the news feed answers again: a restart's first paint shows it with its age, never unknown.
const UNSEEN_KEY = (ws: string) => `cel-dash.activity-unseen:${ws}`
export function rememberUnseen(ws: string, count: number, at: string) {
  try {
    localStorage.setItem(UNSEEN_KEY(ws), JSON.stringify({ count, at }))
  } catch {
    // no storage (private window): the count is simply not kept
  }
}
export function lastUnseen(ws: string): { count: number; at: string } | null {
  try {
    const v = JSON.parse(localStorage.getItem(UNSEEN_KEY(ws)) ?? "null")
    return v && Number.isInteger(v.count) && typeof v.at === "string" && !Number.isNaN(Date.parse(v.at)) ? v : null
  } catch {
    return null
  }
}

// The product a row is about: its own, or the one that declares its repo.
export function productOf(row: NewsRow, products: Product[]): string | null {
  if (row.product) return `${row.ws}/${row.product}`
  if (row.repo) {
    const p = products.find((x) => x.ws === row.ws && x.repos.includes(row.repo!))
    if (p) return productKey(p)
  }
  return null
}

// Where a row opens: its PR, its item, its run or its card.
export function hrefOfRow(row: NewsRow, ws: string, products: Product[]): { href: string; external: boolean } | null {
  if (row.url) return { href: row.url, external: true }
  if (row.item && row.product) return { href: hrefFor("/backlog", ws, { item: `${row.ws}/${row.product}/${row.item}` }), external: false }
  if (row.run && row.product) return { href: hrefFor("/runs", ws, { run: `${row.ws}/${row.product}/${row.run}` }), external: false }
  if (row.card) return { href: hrefFor("/inbox", ws, { card: row.card }), external: false }
  const product = productOf(row, products)
  if (row.repo && product) return { href: hrefFor(PRODUCT_PATH, ws, { product, tab: "pulls" }), external: false }
  if (row.kind === "incident" || row.kind === "ask") return { href: hrefFor("/inbox", ws), external: false }
  return null
}
