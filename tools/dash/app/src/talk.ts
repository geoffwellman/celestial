import { useCallback, useEffect, useState } from "react"
import { sendControl } from "./api"
import { failedWords } from "./press"
import { useLive } from "./live"

export interface Draft {
  title: string
  why: string
  criteria: string[]
  at: string
  // when it was handed to the agent during the talk (hand_off), if it was
  sent?: string
  // when the talk's end-of-talk message carried it to the agent, if it did
  endSent?: string
  // the owner cancelled it, or replaced it with the request at `replaced`: never sent (talk.mjs cancelDraftNow)
  // maybe: its hand-off died on the way, so it may already have reached the agent
  cancelled?: { at: string; replaced?: number; maybe?: boolean }
  // when a hand-off of it was started, while that is not known to have arrived
  sending?: string
  // when a follow-up told the agent it was cancelled or replaced, after it had been sent
  told?: string
}

// What the agent has said into a talk (tools/dash/talk.mjs newsOf): its
// answer, its word that it has started, or the holding line for a request it
// has not answered yet. `say` is what a live talk puts to its voice, once.
export interface News {
  key: string
  kind: "reply" | "working" | "holding"
  by: string
  at: string
  text: string
  say: string
}

// who a talk is with (tools/dash/talk.mjs RECIPIENTS), the lead first, and
// what each is called on the page
export type Recipient = "lead" | "orchestrator" | "core"
export const ORDER: Recipient[] = ["lead", "orchestrator", "core"]
export const WITH: Record<Recipient, { pick: string; name: (product: string) => string; short: string; voice: string; drafts: string; draft: string; note: string; empty: string }> = {
  lead: {
    pick: "Lead",
    name: (product) => `${product}-lead`,
    short: "the lead",
    voice: "Lead's voice",
    drafts: "Drafts",
    draft: "draft",
    note: "For the lead to add; nothing here is in the backlog yet. One goes to the lead when you say yes to it, the rest when the talk ends.",
    empty: "No drafts yet. Ask the voice to draft an item when you settle on something worth building.",
  },
  orchestrator: {
    pick: "Orchestrator",
    name: (product) => `${product}-orch`,
    short: "the orchestrator",
    voice: "Orchestrator's voice",
    drafts: "Requests",
    draft: "request",
    note: "For the orchestrator to act on. One goes to it when you say yes to it, the rest when the talk ends.",
    empty: "No requests yet. Tell the voice what you want the orchestrator to do: it reads it back, and sends it when you say yes.",
  },
  core: {
    pick: "Core",
    name: () => "core",
    short: "core",
    voice: "Core's voice",
    drafts: "Requests",
    draft: "request",
    note: "For core to act on. One goes to it when you say yes to it, the rest when the talk ends.",
    empty: "No requests yet. Tell the voice what you want core to do: it reads it back, and sends it when you say yes.",
  },
}

export interface TalkRecord {
  id: string
  ws: string
  product: string
  to: Recipient
  at: string
  ended: string | null
  minutes: number
  test: boolean
  drafts: Draft[]
  sent: string | null
  file: string | null
  reply: { text: string; at: string | null; by?: string | null } | null
  news: News[]
}

export interface TalkProduct {
  ws: string
  name: string
  lead: boolean
  to: Recipient[]
  talks: TalkRecord[]
}

// One agent the owner can start a talk with, on Talk's start list: a product's lead or orchestrator, or core (listed once).
export interface AgentRow {
  key: string
  ws: string
  product: string
  to: Recipient
  name: string
  // the workspace shown muted beside the name
  where: string
  // when the owner last talked to it (a talk that was not a test), else null
  last: string | null
}

const lastTalkTo = (talks: TalkRecord[], to: Recipient) => {
  let last: TalkRecord | null = null
  for (const t of talks) if (t.to === to && !t.test && (!last || Date.parse(t.at) > Date.parse(last.at))) last = t
  return last
}

// Every agent a talk can start with, as the server offers them (each product's `to`): its lead and orchestrator, and core once,
// listed from the product it was last talked to from that still offers it, else the first product that offers it. The agent he talked to most recently
// comes first; the rest follow in the rail's product order, lead, orchestrator, core. A test talk moves no one.
export function agentRows(products: TalkProduct[]): AgentRow[] {
  let coreFrom: { p: TalkProduct; at: string } | null = null
  for (const p of products) {
    const t = lastTalkTo(p.talks, "core")
    if (t && p.to.includes("core") && (!coreFrom || Date.parse(t.at) > Date.parse(coreFrom.at))) coreFrom = { p, at: t.at }
  }
  const coreHome = coreFrom?.p ?? products.find((p) => p.to.includes("core")) ?? null
  const rows: AgentRow[] = []
  let coreListed = false
  for (const p of products) {
    for (const to of ORDER) {
      if (!p.to.includes(to)) continue
      if (to === "core") {
        if (coreListed || !coreHome) continue
        coreListed = true
        rows.push({ key: "core", ws: coreHome.ws, product: coreHome.name, to, name: WITH.core.name(coreHome.name), where: "every workspace", last: coreFrom?.at ?? null })
        continue
      }
      rows.push({ key: `${p.ws}/${p.name}/${to}`, ws: p.ws, product: p.name, to, name: WITH[to].name(p.name), where: p.ws, last: lastTalkTo(p.talks, to)?.at ?? null })
    }
  }
  const talked = rows.filter((r) => r.last).sort((a, b) => Date.parse(b.last!) - Date.parse(a.last!))
  return [...talked, ...rows.filter((r) => !r.last)]
}

// The rows a link names, first: `to` with `product` (ws/name) is that product's agent, core is core, and a product alone is its
// lead and orchestrator, lead first. Nothing is named by a link that names nothing the list offers.
export function namedRows(rows: AgentRow[], to: Recipient | null, product: string | null): AgentRow[] {
  const at = (r: AgentRow) => `${r.ws}/${r.product}`
  let named: AgentRow[]
  if (to === "core") named = rows.filter((r) => r.to === "core")
  else if (to && product) named = rows.filter((r) => r.to === to && at(r) === product)
  else if (to) named = rows.filter((r) => r.to === to).slice(0, 1)
  else if (product) named = rows.filter((r) => r.to !== "core" && at(r) === product)
  else named = []
  return named.sort((a, b) => ORDER.indexOf(a.to) - ORDER.indexOf(b.to))
}

export interface Budget {
  used: number
  cap: number
  resets: string
  rate: number
  rate_source: string
  session_minutes: number
  session_usd: number
}

export interface Check {
  at: string
  provider?: string
  ok: boolean
  line: string | null
  setupComplete: boolean
  setupMs: number | null
  firstReplyMs: number | null
  reply: string
  closeCode: number | null
  closeReason: string
}

export interface TalkStatus {
  at: string
  // what a copy is still read for, named while the copy stands (the live answer has none)
  loading?: string[]
  saved?: boolean
  as_of?: string | null
  from_copy?: string[]
  last_good_as_of?: string | null
  provider: string
  label: string
  configured: boolean
  line: string | null
  budget: Budget
  check: Check | null
  // every voice a talk can be started with, and whether its key is on the box
  voices?: { name: string; label: string; configured: boolean; line?: string | null; budget?: Budget; check?: Check | null }[]
  products: TalkProduct[]
}

export interface Grant {
  session: string
  to: Recipient
  test: boolean
  provider: string
  label: string
  minutes: number
  expires_at: string
  connect: { url: string; token: string; model?: string; calls?: "async" | "blocking" }
  budget: Budget
}

// a dropped talk's way back in: the same talk, a fresh connection
export interface Resumed {
  session: string
  connect: Grant["connect"]
  expires_at: string
}

export interface ToolCall {
  id?: string
  name: string
  args: unknown
}

export interface ToolResponse {
  id?: string
  name: string
  response: unknown
}

export interface Line {
  who: "owner" | "model"
  text: string
}

const REFRESH_MS = 8000
// a copy still being read is asked for at this pace until the live answer is in (the copy names what is still read)
const LOADING_REFRESH_MS = 2000

export interface TalkState {
  data: TalkStatus | null
  error: string | null
  refresh: () => void
}

// The products, the month's spend and each product's recent talks with the
// lead's reply, polled like every other feed.
export function useTalkStatus(ws: string): TalkState {
  const url = `/api/talk/status?ws=${encodeURIComponent(ws)}`
  // the live answer behind a copy is told to the open page as soon as it is in (useLive), and a copy still being read is asked for often
  // the live feed names this status /api/v2/talk (the same answer as /api/talk/status): only /api/v2 names are pushed
  const pushed = useLive(`/api/v2/talk?ws=${encodeURIComponent(ws)}`)
  const [state, setState] = useState<{ data: TalkStatus | null; error: string | null; ws: string }>({ data: null, error: null, ws })
  const [ask, setAsk] = useState(0)
  useEffect(() => {
    let alive = true
    let timer: ReturnType<typeof setTimeout> | undefined
    const controller = new AbortController()
    const tick = async () => {
      let next = REFRESH_MS
      try {
        const response = await fetch(url, {
          signal: controller.signal,
          headers: { accept: "application/json" },
        })
        if (!response.ok) throw new Error(`${response.status} ${(await response.text()).slice(0, 120)}`)
        const data = (await response.json()) as TalkStatus
        if (data.loading?.length) next = LOADING_REFRESH_MS
        if (alive) setState({ data, error: null, ws })
      } catch (error) {
        if (!alive || controller.signal.aborted) return
        setState((s) => ({ data: s.ws === ws ? s.data : null, ws, error: error instanceof Error ? error.message : String(error) }))
      }
      if (alive) timer = setTimeout(tick, next)
    }
    void tick()
    return () => {
      alive = false
      controller.abort()
      clearTimeout(timer)
    }
  }, [url, ask, pushed])
  const refresh = useCallback(() => setAsk((n) => n + 1), [])
  return state.ws === ws ? { data: state.data, error: state.error, refresh } : { data: null, error: null, refresh }
}

// A Talk write the dashboard gave no answer to. The talk's voice reads it too, as a tool's answer.
export const TALK_NOT_SURE = "The dashboard did not answer, so it is not known whether that was done. Look before trying it again."

// Every Talk write goes through the dashboard's guarded POST, with the page's
// control token. A refusal carries one plain line for the owner and the
// server's status, 0 when it did not answer at all. `keepalive` is for the
// one write sent as the page goes: the browser finishes it after the tab has
// closed, and holds such a request to 64 KiB.
export async function post<T>(name: string, body: unknown, keepalive = false): Promise<{ ok: true; value: T } | { ok: false; line: string; status: number }> {
  try {
    const sent = await sendControl(`/api/talk/${name}`, JSON.stringify(body), keepalive)
    let value: unknown = null
    try {
      value = JSON.parse(sent.text)
    } catch {
      value = null
    }
    if (sent.ok) return { ok: true, value: value as T }
    if (sent.unknown) return { ok: false, line: TALK_NOT_SURE, status: sent.status }
    const line = value && typeof value === "object" && "line" in value ? String(value.line) : sent.text
    return { ok: false, line: line || failedWords(sent), status: sent.status }
  } catch (error) {
    return { ok: false, line: `The dashboard server did not answer (${error instanceof Error ? error.message : String(error)}).`, status: 0 }
  }
}

export const usd = (n: number) => `USD ${n.toFixed(2)}`

const sessionUrl = (ws: string, id: string) => `/api/talk/session?${new URLSearchParams({ ws, id })}`

// One talk as the server has it now; null when it could not be read.
export async function readTalk(ws: string, id: string): Promise<TalkRecord | null> {
  try {
    const response = await fetch(sessionUrl(ws, id), { headers: { accept: "application/json" } })
    if (!response.ok) return null
    const value = (await response.json()) as TalkRecord
    return value && value.ws === ws && value.id === id && Array.isArray(value.news) ? value : null
  } catch {
    return null
  }
}

// A past talk's transcript, kept by the server beside the talk; null when it
// could not be read.
export async function readTranscript(ws: string, id: string): Promise<Line[] | null> {
  try {
    const response = await fetch(`${sessionUrl(ws, id)}&lines=1`, { headers: { accept: "application/json" } })
    if (!response.ok) return null
    const value = (await response.json()) as { ws?: string; id?: string; lines?: Line[] }
    return value && value.ws === ws && value.id === id && Array.isArray(value.lines) ? value.lines : null
  } catch {
    return null
  }
}
