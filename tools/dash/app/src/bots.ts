import { useCallback, useEffect, useState } from "react"
import { sendControl } from "./api"

// The Bots page's feed and actions: GET /api/v2/bots (`cel bot list --json`, with each bot's own folder read and never
// written), GET /api/v2/bots/detail?id= (its recent runs and report texts), and the owner's POST /api/v2/bots/enable,
// disable and run, each one cel's own verb. Every name, state word and refusal is the server's, shown as it comes.

export type BotState = "on" | "off" | "stopped" | "daily cap" | "invalid" | "unreadable"

export interface BotScope {
  kind: "box" | "workspace" | "product"
  workspace: string
  product?: string
}

export interface BotRunSpec {
  mode: "scheduled" | "heartbeat" | "triggered"
  cron?: string
  every_minutes?: number
  on?: string[]
}

export interface BotRun {
  at: string | null
  ended: string | null
  trigger: string | null
  outcome: string | null
  spent: number
  said: string | null
  findings?: number | null
}

export interface BotReportHead {
  name: string
  at: string | null
  head: string
}

export interface Bot {
  id: string | null
  file: string | null
  valid: boolean
  state: BotState
  error: string | null
  about: string | null
  enabled: boolean
  stopped: boolean
  scope: BotScope | null
  run: BotRunSpec | null
  may: "read" | "propose" | "pr" | null
  outside: string[]
  cap: { per_run_usd: number; per_day_usd: number } | null
  spent_today: number | null
  day: string
  next: { at: string | null; waits_for: string[] | null }
  last_run: BotRun | null
  latest_report: BotReportHead | null
  reports_count: number
}

export interface BotsFeed {
  at: string
  bots: Bot[]
  error: string | null
}

export interface BotReport {
  name: string
  at: string | null
  text: string | null
}

export interface BotDetail {
  id: string
  error: string | null
  runs: BotRun[]
  reports: BotReport[]
}

export function useBots() {
  const [state, setState] = useState<{ feed: BotsFeed | null; error: string | null }>({ feed: null, error: null })
  const [again, setAgain] = useState(0)
  useEffect(() => {
    let alive = true
    let timer: number | undefined
    const controller = new AbortController()
    const tick = async () => {
      try {
        const response = await fetch("/api/v2/bots", { signal: controller.signal, headers: { accept: "application/json" } })
        if (!response.ok) throw new Error(`${response.status} ${(await response.text()).slice(0, 160)}`)
        const feed = (await response.json()) as BotsFeed
        if (alive) setState({ feed, error: null })
      } catch (error) {
        if (!alive || controller.signal.aborted) return
        setState((s) => ({ ...s, error: error instanceof Error ? error.message : String(error) }))
      }
      if (alive) timer = window.setTimeout(tick, 15000)
    }
    void tick()
    return () => {
      alive = false
      controller.abort()
      window.clearTimeout(timer)
    }
  }, [again])
  const refresh = useCallback(() => setAgain((n) => n + 1), [])
  return { feed: state.feed, error: state.error, refresh }
}

// One bot's detail, read again when `key` changes (the page passes the feed's time, so an open detail follows the feed).
export function useBotDetail(id: string | null, key: string): BotDetail | null {
  const [state, setState] = useState<{ id: string; v: BotDetail } | null>(null)
  useEffect(() => {
    if (!id) return
    let alive = true
    fetch(`/api/v2/bots/detail?id=${encodeURIComponent(id)}`, { headers: { accept: "application/json" } })
      .then(async (response) => {
        if (!response.ok) throw new Error((await response.text()).trim() || `${response.status}`)
        return (await response.json()) as BotDetail
      })
      .then((v) => {
        if (alive) setState({ id, v })
      })
      .catch((error: unknown) => {
        if (alive) setState({ id, v: { id, error: error instanceof Error ? error.message : String(error), runs: [], reports: [] } })
      })
    return () => {
      alive = false
    }
  }, [id, key])
  return state && id && state.id === id ? state.v : null
}

export interface BotSaid {
  ok: boolean
  text: string
}

// The owner's enable, disable or run of one bot: cel's words back, or the refusal in the server's words.
export async function botAction(verb: "enable" | "disable" | "run", id: string): Promise<BotSaid> {
  try {
    const sent = await sendControl(`/api/v2/bots/${verb}`, JSON.stringify({ id }))
    return { ok: sent.ok, text: sent.text || (sent.ok ? "" : `Refused (${sent.status})`) }
  } catch (error) {
    return { ok: false, text: error instanceof Error ? error.message : String(error) }
  }
}
