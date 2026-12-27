import type { QaNote, Visual } from "./prs"
import { useCallback, useEffect, useState } from "react"
import { onTalkLive, refreshMs } from "./liveTalk"
import { sendControl, type Sent } from "./api"
import { NO_ANSWER } from "./press"
import { useLive } from "./live"
import { split } from "./boundary"

export interface DecisionOption {
  label: string
  tradeoff?: string
  effect?: string
}

// A record as `cel decide list --json` gives it. Everything after `options`
// is optional: older records have none of P3's fields, routine notices
// (`routine: true`, with `notice` naming what kind) come from P3's noise class,
// and owner to-dos (`todo: true`: something only he can do, no choice in
// it) carry the suggested `action` and a `link`.
// A screenshot, a video or an attachment a PR's own description links (a risk card's
// explanation reads them, lib/checkpoint.sh): an image or a video shows inline on the card,
// an attachment is a link to open. `inline` is set only for an address GitHub hosts for its attachments or
// images, or the forge the PR lives on (lib/checkpoint.sh, explain.py media); any other address is a link, never loaded.
export interface PrMedia {
  kind: "image" | "video" | "link"
  url: string
  inline?: boolean
}

export interface Decision {
  id: string
  workspace: string
  title: string
  asker?: string
  age_secs?: number
  // when it was first asked, in seconds ago: age_secs runs from its return when it was put off and came back
  asked_secs?: number
  returned?: string
  // put off by the owner (cel decide defer): in the Deferred tab, with when it returns and why
  deferred?: boolean
  deferred_back?: string
  deferred_why?: string
  options: DecisionOption[]
  recommended?: number | null
  context?: string
  blocks?: string
  urgent?: boolean
  confirmed?: string
  prs?: { ref: string; url?: string; media?: PrMedia[]; visuals?: Visual[] | null; qa?: QaNote | null; ui?: boolean | null; reading?: boolean }[]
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
  todo?: boolean
  action?: string
  link?: string
}

export interface DecisionsFeed {
  at: string
  items: Decision[] | null
  deferred?: Decision[]
  loading: string[]
  unavailable: string[]
}

// One line in the list: a decision, or several similar asks sharing a
// group_key, answered together. `lead` is the one the card shows. A group is
// one asker's, in one workspace, all questions, all routine notices or all
// to-dos (groupOf): an ask parked under another asker's key, or a question
// under a notice's or a to-do's, stays an entry of its own - never folded
// behind someone else's.
export interface Entry {
  key: string
  lead: Decision
  members: Decision[]
}

export type Urgency = "urgent" | "blocks" | "wait"
export const urgencyOf = (d: Decision): Urgency => (d.urgent ? "urgent" : d.blocks ? "blocks" : "wait")

// What a routine notice's kind reads as on the screen: most kinds already
// say what happened (landed, rebased); `talk` is a lead's answer to a voice
// talk from the Talk screen.
const NOTICE_LABEL: Record<string, string> = { talk: "talk answered" }
export const noticeLabel = (kind: string | undefined): string => (kind ? (NOTICE_LABEL[kind] ?? kind) : "other")
const RANK: Record<Urgency, number> = { urgent: 0, blocks: 1, wait: 2 }

// The order an owner should answer in, as the server's own ranks it:
// urgent, then what blocks something, then oldest.
const byRank = (a: Decision, b: Decision) => RANK[urgencyOf(a)] - RANK[urgencyOf(b)] || (b.age_secs ?? 0) - (a.age_secs ?? 0)

export const groupOf = (d: Decision): string =>
  d.group_key ? JSON.stringify([d.workspace, d.asker ?? "", d.routine === true, d.todo === true, d.group_key]) : ""

// A group the owner chose to answer one by one (`apart`, by groupOf) is its
// members, each its own entry.
// `ranked` false keeps the order given: the Deferred tab lists what comes back soonest first, as cel gives it.
export function entriesOf(items: Decision[], apart: ReadonlySet<string> = new Set(), ranked = true): Entry[] {
  const out: Entry[] = []
  const groups = new Map<string, Entry>()
  for (const d of ranked ? [...items].sort(byRank) : items) {
    const g = groupOf(d)
    const key = g && !apart.has(g) ? g : ""
    const group = key ? groups.get(key) : undefined
    if (group) {
      group.members.push(d)
      continue
    }
    const e = { key: key ? `group:${key}` : d.id, lead: d, members: [d] }
    if (key) groups.set(key, e)
    out.push(e)
  }
  return out
}

// How a group answers with one label: each member at the number of its one
// option with exactly that label. A member with no such option, or several,
// is named in `unsure` and the group is not answered together: a guess, or
// the label sent as text, would be an answer the owner never chose.
export function groupAnswer(entry: Entry, label: string) {
  const bodies: Answer[] = []
  const unsure: Decision[] = []
  for (const m of entry.members) {
    const at = m.options.flatMap((o, i) => (o.label === label ? [i + 1] : []))
    if (at.length === 1) bodies.push({ id: m.id, action: "answer", option: at[0], label })
    else unsure.push(m)
  }
  return { bodies, unsure }
}

// "Go with the recommendation" for one card, or for each card of a group: the option its lead recommends, named by the label
// the page shows and sent with the recommendation the page shows (ifRecommended), so cel refuses it once the question has
// moved on. A group member that recommends that same option is checked the same way; one with no recommendation is answered
// plainly (not recorded as going with a recommendation); one that recommends another option is unsure - answering it with the
// lead's option would record a recommendation it never made - and the group is not answered together.
export function recommendedAnswers(entry: Entry, rec: { n: number; label: string }): { bodies: Answer[]; unsure: Decision[] } {
  if (entry.members.length === 1) return { bodies: [{ id: entry.lead.id, action: "answer", option: rec.n, label: rec.label, ifRecommended: rec.n }], unsure: [] }
  const group = groupAnswer(entry, rec.label)
  const own = new Map(entry.members.map((m) => [m.id, m.recommended]))
  const bodies: Answer[] = []
  const unsure = [...group.unsure]
  for (const b of group.bodies) {
    const n = own.get(b.id)
    if (!n || b.action !== "answer" || !("option" in b)) bodies.push(b)
    else if (n === b.option) bodies.push({ ...b, ifRecommended: n })
    else unsure.push(entry.members.find((m) => m.id === b.id)!)
  }
  return { bodies, unsure }
}

// Why R leaves a group unanswered, each cause counted: a member with no option of that label, one with it more than once,
// one whose own recommendation is another option. "" when nothing is unsure.
export function recommendRefusal(entry: Entry, rec: { label: string }, unsure: Decision[]): string {
  const of = entry.members.length
  const count = (m: Decision) => m.options.filter((o) => o.label === rec.label).length
  const none = unsure.filter((m) => count(m) === 0).length
  const several = unsure.filter((m) => count(m) > 1).length
  const another = unsure.length - none - several
  const has = (n: number) => (n === 1 ? "has" : "have")
  const parts = [
    none ? `${none} of ${of} ${has(none)} no option "${rec.label}"` : "",
    several ? `${several} of ${of} ${has(several)} "${rec.label}" more than once` : "",
    another ? `${another} of ${of} ${another === 1 ? "recommends" : "recommend"} another option` : "",
  ].filter(Boolean)
  return parts.length ? `Not answered together: ${parts.join("; ")} - answer them one by one.` : ""
}

// What the Inbox counts as waiting on him, in the rail and on its tabs alike: its Asks and its To-dos, each group
// one entry. Routine notices are not waiting on him, and a card put off is not in the list.
export function entriesWaiting(items: Decision[]): number {
  const open = items.filter((d) => !d.routine)
  return entriesOf(open.filter((d) => !d.todo)).length + entriesOf(open.filter((d) => d.todo)).length
}

// The reads the Inbox's lists and its count make of a card. A card whose reads throw is set aside by the list (see split).
export const cardProbe = (names: readonly string[]) => (d: Decision) => [d.id, d.title, d.routine, d.todo, d.group_key, d.age_secs, d.notice && noticeLabel(d.notice), productOf(d, names)]

// What the menu counts as waiting on the owner: the cards that can be read, grouped as the Inbox groups them, and each card that
// cannot be read, since it may be one that needs him.
export function waitingOn(items: readonly Decision[], names: readonly string[]): number {
  const { sound, broken } = split([...items], cardProbe(names), (d) => d.id)
  return entriesWaiting(sound) + broken.length
}

// The product a card is about: the one its route names, else the longest product name its asker is called after
// (`widget-orch`, `widget-lead`, `widget-docs` are widget's). "" when it names none.
export function productOf(d: Decision, names: readonly string[]): string {
  if (d.route?.product) return d.route.product
  const asker = d.asker ?? ""
  return [...names].sort((a, b) => b.length - a.length).find((n) => asker === n || asker.startsWith(`${n}-`)) ?? ""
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
  // a choice to make, or something only the owner can do
  kind: {
    label: "Kind",
    cols: [
      ["question", "Questions"],
      ["todo", "To-dos"],
    ],
    of: (d) => (d.routine ? "notice" : d.todo ? "todo" : "question"),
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
  const pushed = useLive(`/api/v2/decisions?ws=${encodeURIComponent(ws)}`)
  useEffect(() => {
    let alive = true
    let timer: ReturnType<typeof setTimeout> | undefined
    const controller = new AbortController()
    const tick = async () => {
      let next = refreshMs(REFRESH_MS)
      try {
        const response = await fetch(`/api/v2/decisions?ws=${encodeURIComponent(ws)}`, {
          signal: controller.signal,
          headers: { accept: "application/json" },
        })
        if (!response.ok) throw new Error(`${response.status} ${(await response.text()).slice(0, 120)}`)
        const data = (await response.json()) as DecisionsFeed
        if (data.loading.length) next = LOADING_REFRESH_MS
        // a read still going or failed keeps the last list it had, with that
        // list's time: never an empty screen while decisions wait
        if (alive)
          setState((s) =>
            data.items === null && s.ws === ws && s.data?.items ? { data: { ...data, items: s.data.items, at: s.data.at }, error: null, ws } : { data, error: null, ws },
          )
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

// An option goes by its number with the label the page showed for it, which the server checks still sits there. Going
// with the recommendation sends the recommendation the page showed too (ifRecommended): cel refuses it once the question
// has moved on. An owner to-do is answered task (made a task of it), not_for_me (`value` the reason) or done.
export type TodoOutcome = "task" | "not_for_me" | "done"
export type Answer =
  | { id: string; action: "answer"; option: number; label: string; ifRecommended?: number }
  | { id: string; action: "answer" | "drop"; value: string }
  // put off until later, tomorrow, next-week, a time or landed:<repo>#<n>
  | { id: string; action: "defer"; value: string }
  | { id: string; action: "todo"; outcome: TodoOutcome; value?: string }

// The classic panel's one guarded route: POST /api/decide with the page's
// control token, as cel decide answer|drop.
// What one card's answer came to: recorded, refused (cel's words), or unknown (no answer: it may or may not have been recorded).
export interface CardOutcome {
  ok: boolean
  text: string
  unknown: boolean
}

const UNKNOWN_CARD: CardOutcome = { ok: false, text: NO_ANSWER, unknown: true }
const RECORDED: CardOutcome = { ok: true, text: "", unknown: false }

// A request's own outcome, as api.ts reads it, for a card: a refusal keeps cel's words.
const cardOf = (sent: Sent): CardOutcome => (sent.ok ? RECORDED : sent.unknown ? UNKNOWN_CARD : { ok: false, text: sent.text || "Refused.", unknown: false })

export async function send(body: Answer): Promise<CardOutcome> {
  try {
    return cardOf(await sendControl("/api/decide", JSON.stringify(body)))
  } catch {
    // no answer at all: it is not known whether the answer was recorded
    return UNKNOWN_CARD
  }
}

// One result of POST /api/decide-bulk: each card's own, with `outcome` (refused or unknown) when it did not record.
interface BatchResult {
  id: string
  ok: boolean
  error?: string
  outcome?: "refused" | "unknown"
}

// Several cards in one request to POST /api/decide-bulk. Every card of the request gets its own outcome: its result as the
// server gave it; a card the reply has no result for is unknown; a request that was refused is refused for every card, with
// its words; a request that gave no answer makes every card unknown.
export async function sendBatch(items: Answer[]): Promise<Map<string, CardOutcome>> {
  let sent: Sent
  try {
    sent = await sendControl("/api/decide-bulk", JSON.stringify({ items }))
  } catch {
    return new Map(items.map((item) => [item.id, UNKNOWN_CARD]))
  }
  if (!sent.ok) return new Map(items.map((item) => [item.id, cardOf(sent)]))
  // the reply is read as what it is: an unreadable one, or one without results, has none, so every card is unknown below
  const results = new Map<string, BatchResult>()
  let reply: unknown = null
  try {
    reply = JSON.parse(sent.text)
  } catch {
    reply = null
  }
  if (reply && typeof reply === "object" && "results" in reply && Array.isArray(reply.results)) {
    for (const r of reply.results) {
      if (!r || typeof r !== "object" || !("id" in r) || typeof r.id !== "string") continue
      const outcome = "outcome" in r && (r.outcome === "refused" || r.outcome === "unknown") ? r.outcome : undefined
      const error = "error" in r && typeof r.error === "string" ? r.error : undefined
      results.set(r.id, { id: r.id, ok: "ok" in r && r.ok === true, error, outcome })
    }
  }
  return new Map(items.map((item) => [item.id, cardOfResult(results.get(item.id))]))
}

const cardOfResult = (r: BatchResult | undefined): CardOutcome => {
  if (!r) return UNKNOWN_CARD
  if (r.ok) return RECORDED
  return r.outcome === "unknown" ? UNKNOWN_CARD : { ok: false, text: r.error || "Refused.", unknown: false }
}

// The most answers one request to POST /api/decide-bulk takes (the server refuses more); a group's members each count.
export const BATCH_MAX = 100

// The asks and to-dos of one product the owner is waiting on, each card of it (a routine notice is not waiting on him, and a
// card already put off is not in the list). The product is the one productOf names, in the workspace it belongs to.
export function waitingOfProduct(items: Decision[], ws: string, product: string, names: readonly string[]): Decision[] {
  return items.filter((d) => d.workspace === ws && !d.routine && !d.deferred && productOf(d, names) === product)
}

// Defer all for a product: the Inbox's own bulk defer, "Put off until tomorrow" on picked cards, sent to every waiting card of
// the product in batches of BATCH_MAX. Returns the words to show: how many went, and the first refusal cel gave.
export async function deferProduct(items: Decision[], ws: string, product: string, names: readonly string[]): Promise<string> {
  const waiting = waitingOfProduct(items, ws, product, names)
  if (!waiting.length) return `Nothing of ${product} is waiting on you, so nothing was put off.`
  let done = 0
  const notDone: string[] = []
  const notKnown: string[] = []
  for (let at = 0; at < waiting.length; at += BATCH_MAX) {
    const part = waiting.slice(at, at + BATCH_MAX)
    const reply = await sendBatch(part.map((d): Answer => ({ id: d.id, action: "defer", value: "tomorrow" })))
    for (const d of part) {
      const got = reply.get(d.id) ?? UNKNOWN_CARD
      if (got.ok) done++
      else if (got.unknown) notKnown.push(d.title)
      else notDone.push(`${d.title}: ${got.text}`)
    }
  }
  if (!notDone.length && !notKnown.length) return `Put off ${done} of ${product} until tomorrow.`
  // a card cel gave no answer for is named as not known, never counted as not done or left out
  const lines = [`Put off ${done} of ${waiting.length} of ${product} until tomorrow`]
  if (notDone.length) lines.push(`not done: ${notDone.join("; ")}`)
  if (notKnown.length) lines.push(`not known, so it may or may not have been put off: ${notKnown.join("; ")}. Reading them again.`)
  return `${lines.join("; ")}.`
}
