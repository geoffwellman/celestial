import { useCallback, useEffect, useState } from "react"
import { meta } from "./api"

export interface DecisionOption {
  label: string
  tradeoff?: string
  effect?: string
}

// A record as `cel decide list --json` gives it. Everything after `options`
// is optional: older records have none of P3's fields, and routine notices
// (`routine: true`, with `notice` naming what kind) come from P3's noise class.
export interface Decision {
  id: string
  workspace: string
  title: string
  asker?: string
  age_secs?: number
  options: DecisionOption[]
  recommended?: number | null
  context?: string
  blocks?: string
  urgent?: boolean
  confirmed?: string
  prs?: { ref: string; url?: string }[]
  topic?: string
  route?: { role: string; product?: string; people: string[] }
  me?: string | null
  answerable?: boolean
  happened?: string
  choice?: string
  if_ignored?: string
  group_key?: string
  routine?: boolean
  notice?: string
}

export interface DecisionsFeed {
  at: string
  items: Decision[] | null
  loading: string[]
  unavailable: string[]
}

// One line in the list: a decision, or several similar asks sharing a
// group_key, answered together. `lead` is the one the card shows.
export interface Entry {
  key: string
  lead: Decision
  members: Decision[]
}

export type Urgency = "urgent" | "blocks" | "wait"
export const urgencyOf = (d: Decision): Urgency => (d.urgent ? "urgent" : d.blocks ? "blocks" : "wait")
const RANK: Record<Urgency, number> = { urgent: 0, blocks: 1, wait: 2 }

// The order an owner should answer in, as the server's own ranks it:
// urgent, then what blocks something, then oldest.
const byRank = (a: Decision, b: Decision) => RANK[urgencyOf(a)] - RANK[urgencyOf(b)] || (b.age_secs ?? 0) - (a.age_secs ?? 0)

export function entriesOf(items: Decision[]): Entry[] {
  const out: Entry[] = []
  const groups = new Map<string, Entry>()
  for (const d of [...items].sort(byRank)) {
    const group = d.group_key ? groups.get(d.group_key) : undefined
    if (group) {
      group.members.push(d)
      continue
    }
    const e = { key: d.group_key ? `group:${d.group_key}` : d.id, lead: d, members: [d] }
    if (d.group_key) groups.set(d.group_key, e)
    out.push(e)
  }
  return out
}

export const happenedOf = (d: Decision) => d.happened || d.context || ""
export const choiceOf = (d: Decision) => d.choice || d.title
export const effectOf = (o: DecisionOption) => o.effect || o.tradeoff || ""

const DAY = 86400
// The board's groupings, as the owner approved them for the classic board:
// urgency by default. A fixed grouping keeps its empty columns.
export const GROUPINGS: Record<string, { label: string; cols?: [string, string][]; of: (d: Decision) => string }> = {
  urgency: {
    label: "Urgency",
    cols: [
      ["urgent", "Urgent"],
      ["blocks", "Blocks work"],
      ["wait", "Can wait"],
    ],
    of: urgencyOf,
  },
  status: {
    label: "Status",
    cols: [
      ["new", "Not yet confirmed"],
      ["confirmed", "Confirmed still needed"],
    ],
    of: (d) => (d.confirmed ? "confirmed" : "new"),
  },
  workspace: { label: "Workspace", of: (d) => d.workspace || "-" },
  asker: { label: "Asked by", of: (d) => d.asker || "-" },
  age: {
    label: "Age",
    cols: [
      ["today", "Today"],
      ["week", "This week"],
      ["older", "Older"],
    ],
    of: (d) => {
      const s = d.age_secs ?? 0
      return s < DAY ? "today" : s < 7 * DAY ? "week" : "older"
    },
  },
}

export function columnsOf(entries: Entry[], by: string) {
  const g = GROUPINGS[by] ?? GROUPINGS.urgency
  const cols = (g.cols ?? []).map(([key, title]) => ({ key, title, entries: [] as Entry[] }))
  for (const e of entries) {
    const key = g.of(e.lead)
    let col = cols.find((c) => c.key === key)
    if (!col) cols.push((col = { key, title: key, entries: [] }))
    col.entries.push(e)
  }
  return cols
}

const REFRESH_MS = 8000
const LOADING_REFRESH_MS = 2000

export interface DecisionsState {
  data: DecisionsFeed | null
  error: string | null
  refresh: () => void
}

// One poll per workspace filter, like the home feed; `refresh` asks again at
// once, after an answer.
export function useDecisions(ws: string): DecisionsState {
  const [state, setState] = useState<{ data: DecisionsFeed | null; error: string | null; ws: string }>({ data: null, error: null, ws })
  const [ask, setAsk] = useState(0)
  useEffect(() => {
    let alive = true
    let timer: ReturnType<typeof setTimeout> | undefined
    const controller = new AbortController()
    const tick = async () => {
      let next = REFRESH_MS
      try {
        const response = await fetch(`/api/v2/decisions?ws=${encodeURIComponent(ws)}`, {
          signal: controller.signal,
          headers: { accept: "application/json" },
        })
        if (!response.ok) throw new Error(`${response.status} ${(await response.text()).slice(0, 120)}`)
        const data = (await response.json()) as DecisionsFeed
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
  }, [ws, ask])
  const refresh = useCallback(() => setAsk((n) => n + 1), [])
  return state.ws === ws ? { data: state.data, error: state.error, refresh } : { data: null, error: null, refresh }
}

export type Answer = { id: string; action: "answer"; option: number } | { id: string; action: "answer" | "drop"; value: string }

// The classic panel's one guarded route: POST /api/decide with the page's
// control token, as cel decide answer|drop.
export async function send(body: Answer): Promise<{ ok: boolean; text: string }> {
  try {
    const response = await fetch("/api/decide", {
      method: "POST",
      headers: { "content-type": "application/json", "x-cel-csrf": meta("cel-csrf-token") },
      body: JSON.stringify(body),
    })
    const text = (await response.text()).trim()
    return { ok: response.ok, text: text || `${response.status}` }
  } catch (error) {
    return { ok: false, text: error instanceof Error ? error.message : String(error) }
  }
}
