import { useCallback, useEffect, useState } from "react"
import { meta } from "./api"

export interface Draft {
  title: string
  why: string
  criteria: string[]
  at: string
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
    note: "For the lead to add; nothing here is in the backlog yet.",
    empty: "No drafts yet. Ask the voice to draft an item when you settle on something worth building.",
  },
  orchestrator: {
    pick: "Orchestrator",
    name: (product) => `${product}-orch`,
    short: "the orchestrator",
    voice: "Orchestrator's voice",
    drafts: "Requests",
    draft: "request",
    note: "For the orchestrator to act on; nothing here has been done yet.",
    empty: "No requests yet. Tell the voice what you want the orchestrator to do, and it notes it for the orchestrator.",
  },
  core: {
    pick: "Core",
    name: () => "core",
    short: "core",
    voice: "Core's voice",
    drafts: "Requests",
    draft: "request",
    note: "For core to act on; nothing here has been done yet.",
    empty: "No requests yet. Tell the voice what you want core to do, and it notes it for core.",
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
}

export interface TalkProduct {
  ws: string
  name: string
  lead: boolean
  to: Recipient[]
  talks: TalkRecord[]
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
  provider: string
  label: string
  configured: boolean
  line: string | null
  budget: Budget
  check: Check | null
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
  connect: { url: string; token: string; model?: string }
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

export interface TalkState {
  data: TalkStatus | null
  error: string | null
  refresh: () => void
}

// The products, the month's spend and each product's recent talks with the
// lead's reply, polled like every other feed.
export function useTalkStatus(ws: string): TalkState {
  const [state, setState] = useState<{ data: TalkStatus | null; error: string | null; ws: string }>({ data: null, error: null, ws })
  const [ask, setAsk] = useState(0)
  useEffect(() => {
    let alive = true
    let timer: ReturnType<typeof setTimeout> | undefined
    const controller = new AbortController()
    const tick = async () => {
      try {
        const response = await fetch(`/api/talk/status?ws=${encodeURIComponent(ws)}`, {
          signal: controller.signal,
          headers: { accept: "application/json" },
        })
        if (!response.ok) throw new Error(`${response.status} ${(await response.text()).slice(0, 120)}`)
        const data = (await response.json()) as TalkStatus
        if (alive) setState({ data, error: null, ws })
      } catch (error) {
        if (!alive || controller.signal.aborted) return
        setState((s) => ({ ...s, ws, error: error instanceof Error ? error.message : String(error) }))
      }
      if (alive) timer = setTimeout(tick, REFRESH_MS)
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

// Every Talk write goes through the dashboard's guarded POST, with the page's
// control token. A refusal carries one plain line for the owner and the
// server's status, 0 when it did not answer at all. `keepalive` is for the
// one write sent as the page goes: the browser finishes it after the tab has
// closed, and holds such a request to 64 KiB.
export async function post<T>(name: string, body: unknown, keepalive = false): Promise<{ ok: true; value: T } | { ok: false; line: string; status: number }> {
  try {
    const response = await fetch(`/api/talk/${name}`, {
      method: "POST",
      headers: { "content-type": "application/json", "x-cel-csrf": meta("cel-csrf-token") },
      body: JSON.stringify(body),
      keepalive,
    })
    const text = await response.text()
    let value: unknown = null
    try {
      value = JSON.parse(text)
    } catch {
      value = null
    }
    if (response.ok) return { ok: true, value: value as T }
    const line = value && typeof value === "object" && "line" in value ? String(value.line) : text.trim()
    return { ok: false, line: line || `The dashboard refused it (${response.status}).`, status: response.status }
  } catch (error) {
    return { ok: false, line: `The dashboard server did not answer (${error instanceof Error ? error.message : String(error)}).`, status: 0 }
  }
}

export const usd = (n: number) => `USD ${n.toFixed(2)}`
