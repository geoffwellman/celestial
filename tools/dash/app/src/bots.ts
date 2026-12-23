import { useCallback, useEffect, useState } from "react"
import { sendControl } from "./api"

// The Bots page's feed and actions: GET /api/v2/bots (`cel bot list --json`, with each bot's own folder read and never
// written, and the shipped templates not yet declared from `cel bot templates --json`), GET /api/v2/bots/detail?id= (its
// recent runs and report texts), and the owner's POST /api/v2/bots/enable, disable, run, add and set-workspace, each one cel's own verb.
// Every name, state word and refusal is the server's, shown as it comes.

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
  // whether cel's registry names the bot's workspace: false is a workspace it cannot run or bill from until the owner chooses one;
  // null, or absent from a feed that predates the field, when cel did not say
  workspace_known?: boolean | null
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

// A shipped template not yet declared: what it would do and its caps. Nothing is spent on it and nothing runs.
export interface BotTemplate {
  id: string | null
  file: string | null
  valid: boolean
  error: string | null
  about: string | null
  scope: BotScope | null
  run: BotRunSpec | null
  may: "read" | "propose" | "pr" | null
  outside: string[]
  cap: { per_run_usd: number; per_day_usd: number } | null
}

export interface BotsFeed {
  at: string
  bots: Bot[]
  templates: BotTemplate[]
  // the gateway pools as the Accounts page reads them: set, and applied. A bot starts only once they are applied. A dashboard
  // from before this field was added does not send it: then the page says nothing about pools rather than failing.
  gateway_pools?: { set: boolean | null; applied: boolean | null }
  // why the templates could not be read: the page shows this in place of the templates, never an empty list
  unavailable: string | null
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

// The owner's enable, disable, run, add or set-workspace of one bot or template: cel's words back, or the refusal in the server's words.
// An add, and a set-workspace, names the workspace the bot belongs to: a template bills a placeholder until the owner names one.
export async function botAction(verb: "enable" | "disable" | "run" | "add" | "set-workspace", id: string, workspace?: string): Promise<BotSaid> {
  try {
    const body = workspace === undefined ? { id } : { id, workspace }
    const sent = await sendControl(`/api/v2/bots/${verb}`, JSON.stringify(body))
    return { ok: sent.ok, text: sent.text || (sent.ok ? "" : `Refused (${sent.status})`) }
  } catch (error) {
    return { ok: false, text: error instanceof Error ? error.message : String(error) }
  }
}

// How a bot runs, in plain words for the Runs column. A cron reads in the box's local time (the bots runtime runs it on
// the box's clock), so the times are the box's, not the viewer's. A shape outside the plain ones reads "on a schedule";
// the raw cron and event names are shown in the bot's Details, never here.
const DAY_NAMES = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
const SCHEDULE = "on a schedule"
const EVENT_WORDS: Record<string, [subject: string, verb: string]> = {
  pr_opened: ["a PR", "opens"],
  pr_updated: ["a PR", "is updated"],
  pr_merged: ["a PR", "merges"],
  main_ci_failed: ["main's CI", "fails"],
  release: ["a release", "ships"],
  issue_opened: ["an issue", "opens"],
  card_answered: ["a card", "is answered"],
}

// "A", "A and B", "A, B and C" (or "or" as `last`)
const joinWith = (items: string[], last: string) => (items.length === 1 ? items[0] : `${items.slice(0, -1).join(", ")} ${last} ${items.at(-1)}`)
const isNum = (s: string) => /^\d+$/.test(s)
const ordinal = (n: number) => `${n}${n % 100 >= 11 && n % 100 <= 13 ? "th" : ({ 1: "st", 2: "nd", 3: "rd" } as Record<number, string>)[n % 10] ?? "th"}`

// the weekdays a plain list or range names (0 and 7 are Sunday), Monday first; null for anything else
function weekdaysOf(dow: string): number[] | null {
  const days = new Set<number>()
  for (const part of dow.split(",")) {
    const m = /^(\d)(?:-(\d))?$/.exec(part)
    if (!m) return null
    const from = Number(m[1])
    const to = m[2] === undefined ? from : Number(m[2])
    if (to < from) return null
    for (let d = from; d <= to; d++) days.add(d % 7)
  }
  return [...days].sort((a, b) => ((a + 6) % 7) - ((b + 6) % 7))
}

function cronWords(cron: string): string {
  const f = cron.trim().split(/\s+/)
  if (f.length !== 5 || f[3] !== "*") return SCHEDULE
  const [min, hour, dom, , dow] = f
  if (hour === "*" && dom === "*" && dow === "*") {
    if (min === "0") return "hourly"
    if (isNum(min)) return `hourly at :${min.padStart(2, "0")}`
    if (min === "*") return "every minute"
    const step = /^\*\/(\d+)$/.exec(min)
    if (!step) return SCHEDULE
    const n = Number(step[1])
    if (n === 1) return "every minute"
    // a step that does not divide the hour would not repeat evenly ("every 7 min" is wrong at the hour), so it is not named
    return 60 % n === 0 ? `every ${n} min` : SCHEDULE
  }
  if (!isNum(min) || !isNum(hour)) return SCHEDULE
  const at = `${hour.padStart(2, "0")}:${min.padStart(2, "0")}`
  if (dom === "*" && dow === "*") return `daily ${at}`
  if (dom === "*") {
    if (isNum(dow)) return `${DAY_NAMES[Number(dow) % 7]} ${at}`
    const days = weekdaysOf(dow)
    if (!days) return SCHEDULE
    if (days.length === 5 && days.every((d) => d >= 1 && d <= 5)) return `weekdays ${at}`
    return `${joinWith(days.map((d) => DAY_NAMES[d]), "and")} ${at}`
  }
  if (dow === "*" && isNum(dom)) return `monthly on the ${ordinal(Number(dom))} ${at}`
  return SCHEDULE
}

// "when a PR opens or is updated": events for one subject share it, in the order the bot names them
function eventWords(on: string[]): string {
  const groups = new Map<string, Set<string>>()
  for (const e of on) {
    const [subject, verb] = Object.hasOwn(EVENT_WORDS, e) ? EVENT_WORDS[e] : [e.replace(/_/g, " "), ""]
    const verbs = groups.get(subject) ?? new Set<string>()
    if (verb) verbs.add(verb)
    groups.set(subject, verbs)
  }
  const phrases = [...groups].map(([subject, verbs]) => (verbs.size ? `${subject} ${joinWith([...verbs], "or")}` : subject))
  return `when ${joinWith(phrases, "or")}`
}

export function runWords(run: BotRunSpec): string {
  if (run.mode === "heartbeat") return `every ${run.every_minutes} min`
  if (run.mode === "scheduled") return cronWords(run.cron ?? "")
  return eventWords(run.on ?? [])
}
