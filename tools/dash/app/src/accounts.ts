import { useCallback, useEffect, useState } from "react"
import { sendControl, type Sent } from "./api"
import { clock, resetAt } from "./format"
import { failedWords } from "./press"
import { useLive } from "./live"

// The Accounts screen's feed: GET /api/v2/accounts (the box's gateway accounts
// and pools as `cel gateway pools --json` gives them, each pool's usage as
// `cel quota --json` gives it), and POST /api/v2/accounts/save (the pool settings
// through `cel gateway pools set`) and /api/v2/accounts/apply (`cel gateway
// pools --apply`). The server passes on only the fields named here; every word
// and value is cel's.

export interface Fault {
  field: string
  line: string
}

export interface GatewayAccount {
  provider: string
  id: string
  org: string | null
  email: string | null
  plan: string | null
  disabled: boolean
  usable: boolean
  pool: string | null
  // cel's sign-in reading of a claude account: unknown when it could not be read, not_read when no reading exists yet
  sign_in?: { state: "ok" | "needs_login" | "not_read" | "unknown"; read: string | null; why: string | null } | null
}

export interface GatewayPool {
  name: string
  accounts: { id: string; org: string | null; usable: boolean }[]
}

export interface Workspace {
  name: string
  kind: string | null
  mapped: string | null
  pool: string | null
  from: "map" | "box default" | "none" | null
}

export interface Window {
  account: string | null
  name: string | null
  scope: string | null
  used_pct: number | null
  resets_at: string | null
  last_known: boolean
}

export interface PoolUsage {
  name: string
  default: boolean
  overflow: string | null
  total: number | null
  usable: number | null
  state: "free" | "full" | "unknown"
  full: boolean
  resets_at: string | null
  tightest: Window | null
  cooling: { account: string | null; until: string | null }[]
  cooling_unknown: string[]
  unusable: { account: string | null; why: string }[]
  out: { account: string | null; why: string }[]
  accounts: {
    id: string | null
    usable: boolean
    disabled: boolean
    cooling: boolean | null
    cooling_until: string | null
    spent: string[]
    tightest: Window | null
  }[]
}

export interface OwnerFileBack {
  path: string
  wants: "lines" | "door" | "strange"
  // cel's own shaping of the lines that change, before and after (the apply's shape): JSON text, indented
  before_block: string
  after_block: string
  strange: string[]
  key: { name: string; after: string } | null
  sessions: string
}

// What the server does with the pools' writes (b334): the one running now (its kind and start), the last one that ended (cel's own answer),
// and the limits, in seconds, that the page waits by. No limit ends a write: past one the page is told so.
export type WriteKind = "apply" | "plan" | "save"
export interface WriteFeed {
  running: { kind: WriteKind; since: string } | null
  // the last CHANGE (an apply or a save) and the last QUESTION (cel's dry run), kept apart: a question never replaces a change
  last: { kind: "apply" | "save"; at: string; code: number; text: string } | null
  question: { kind: "plan"; at: string; code: number; text: string } | null
  limits: { apply_s: number; plan_s: number }
  // the pools' lock is held: an apply or an undo runs, whoever started it (the dashboard's own write or cel's)
  locked: boolean
}

export interface AccountsFeed {
  at: string
  saved?: boolean
  as_of?: string | null
  from_copy?: string[]
  last_good_as_of?: string | null
  error: string | null
  write: WriteFeed
  loading: string[]
  unavailable: string[]
  set: boolean | null
  ok: boolean | null
  applied: boolean | null
  // true when the pools are applied and a re-apply would still change an account's prefix: the saved pools are not in force yet
  apply_waits: boolean
  // the names the running gateway serves, read once by cel (b309): plain names served while applied, or the gateway not answering
  served?: GatewayServed | null
  // an apply that was cut off (pools-applying.json is there): cel gateway pools --undo finishes it
  applying_cut?: boolean
  // a hold on the apply (b318, cel gateway pools hold): cel's own words for who placed it and why
  hold?: { text: string } | null
  // after an undo (b322): the owner's Claude Code file names pool models that go back to plain names; cel's own blocks, never a token or key
  owner_file_back?: OwnerFileBack | null
  faults: Fault[]
  warnings: Fault[]
  default_pool: string | null
  default_overflow: string | null
  pools: GatewayPool[]
  accounts: GatewayAccount[]
  workspaces: Workspace[]
  // core's pool and where it comes from: the box config's core.pool, the agents.yaml default, the box default, or none
  core: { pool: string | null; from: "core.pool" | "agents.yaml default" | "box default" | "none" | null }
  usage: { pools: PoolUsage[] } | null
}

// The pool settings cel's `set` takes: an absent key is removed from the box config.
export interface Draft {
  pools: Record<string, string[]>
  default_pool: string | null
  default_overflow: string | null
  workspace_pools: Record<string, string>
  // core's pool: null is the box default (cel removes core.pool from the box config)
  core_pool: string | null
}

// The pool name cel checks (lib/gateway.sh _GATEWAY_POOL_NAME_RE), and why it
// refuses one beside the draft's other pools: taken, or omp, which is reserved.
const POOL_NAME = /^[a-z][a-z0-9-]*$/

// Why cel would refuse this pool name beside the others; null when it is fine.
export function poolNameFault(name: string, others: string[]): string | null {
  if (!POOL_NAME.test(name)) return "A pool name is lowercase letters, digits and -, starting with a letter."
  if (name === "omp") return "omp is reserved for omp's own pool (cel gateway omp-scope)."
  if (others.includes(name)) return `${name} is already a pool.`
  return null
}

// The draft as the feed saved it: each pool's claude accounts, the box default and each mapped workspace.
export function savedDraftOf(feed: AccountsFeed): Draft {
  return {
    pools: Object.fromEntries(feed.pools.map((p) => [p.name, feed.accounts.filter((a) => a.provider === "claude" && a.pool === p.name).map((a) => a.id)])),
    default_pool: feed.default_pool,
    default_overflow: feed.default_overflow,
    workspace_pools: Object.fromEntries(feed.workspaces.flatMap((w) => (w.mapped ? [[w.name, w.mapped]] : []))),
    core_pool: feed.core.from === "core.pool" ? feed.core.pool : null,
  }
}

// Drafts are the same when they hold the same pools, maps and default, whatever order their keys were added in.
export function sameDraft(a: Draft, b: Draft): boolean {
  const pairs = (r: Record<string, unknown>) => Object.keys(r).sort().map((k) => [k, r[k]])
  return (
    JSON.stringify([pairs(a.pools), a.default_pool, a.default_overflow, pairs(a.workspace_pools), a.core_pool]) ===
    JSON.stringify([pairs(b.pools), b.default_pool, b.default_overflow, pairs(b.workspace_pools), b.core_pool])
  )
}

// Puts an account in one pool, or in none; each pool keeps its members in the feed's order.
export function placeAccount(d: Draft, id: string, pool: string | null, order: string[]): Draft {
  const pools = Object.fromEntries(Object.entries(d.pools).map(([name, ids]) => [name, ids.filter((x) => x !== id)]))
  if (pool !== null) pools[pool] = [...pools[pool], id].sort((a, b) => order.indexOf(a) - order.indexOf(b))
  return { ...d, pools }
}

// Maps a workspace to a pool, or to the box default (null).
export function mapWorkspace(d: Draft, workspace: string, pool: string | null): Draft {
  const workspace_pools = { ...d.workspace_pools }
  if (pool === null) delete workspace_pools[workspace]
  else workspace_pools[workspace] = pool
  return { ...d, workspace_pools }
}

export const setDefaultPool = (d: Draft, pool: string | null): Draft => ({ ...d, default_pool: pool })

// Core's pool in the draft: a pool, or null for the box default.
export const setCorePool = (d: Draft, pool: string | null): Draft => ({ ...d, core_pool: pool })

// The answer to a switch: cel's words, passed on by name.
export interface SwitchAnswer {
  ok: boolean
  action: string | null
  id: string | null
  provider: string | null
  pool: string | null
  disabled: boolean | null
  changed: boolean
  applied: boolean
  uses: string[]
  lines: string[]
  warnings: string[]
  // whether a PATCH was sent, and what the gateway read back afterwards (null when nothing was read)
  sent: boolean | null
  read_back: "as_asked" | "not_as_asked" | "unknown" | null
  refused: string | null
}

const listOf = (names: string[]) => (names.length <= 1 ? names.join("") : `${names.slice(0, -1).join(", ")} and ${names[names.length - 1]}`)

// THE QUESTION A SWITCH ASKS. Every sentence is a row of tests/fixtures/account-questions.json (the gateway suite checks the
// same rows through the verb), keyed by provider, pooled, applied and on or off. Codex and an account in no pool are never
// restricted by an apply, so they never say "until the pools are applied".
export function switchQuestion(feed: AccountsFeed, a: GatewayAccount, on: boolean): { title: string; lines: string[]; warnings: string[] } {
  const title = `Turn ${a.email ?? a.id} ${on ? "on" : "off"}?`
  const lines: string[] = []
  const warnings: string[] = []
  const reason = a.provider === "codex" ? "Codex accounts are never pooled" : a.pool === null ? "it is in no pool" : null
  if (reason !== null) {
    if (on) warnings.push(`Any agent on this box can use this account, applied or not, because ${reason}.`)
    else lines.push(`Any agent on this box loses this account, applied or not, because ${reason}.`)
    return { title, lines, warnings }
  }
  const pool = a.pool as string
  const users = feed.workspaces.filter((w) => w.pool === pool).map((w) => w.name)
  if (feed.core.pool === pool) users.push("core")
  const names = users.length ? listOf(users) : ""
  // the known good accounts the pool keeps without this one
  const othersGood = feed.pools.find((p) => p.name === pool)?.accounts.filter((x) => x.id !== a.id && x.usable).length ?? 0
  if (feed.applied !== true) {
    if (on) warnings.push("Until the pools are applied, every agent on this box can use this account, whatever its pool.")
    else lines.push(`Before the pools are applied, every agent on this box loses this account, not only the workspaces that bill ${pool}.`)
  } else if (!on) {
    lines.push(names ? `Pool ${pool} stops serving this account. It is lost to what bills ${pool} (${names}) and to any workspace that overflows to ${pool}.` : `Pool ${pool} stops serving this account. No workspace or core is mapped to ${pool}, but any workspace that overflows to it loses this account.`)
    if (names && othersGood === 0) {
      if (a.usable) warnings.push(`It is the last usable account in ${pool}, so ${names} will be refused.`)
      else if (a.sign_in?.state === "unknown")
        warnings.push(`Its sign-in could not be read, so it may be the last account in ${pool} that works: if it does not, ${names} will be refused. Read the quota afresh with cel quota --refresh.`)
    }
  } else {
    lines.push(names ? `Pool ${pool} may serve this account again, to what bills ${pool} (${names}) and to any workspace that overflows to ${pool}.` : `Pool ${pool} may serve this account again. No workspace or core is mapped to ${pool}, but a workspace may overflow to it.`)
  }
  return { title, lines, warnings }
}

// The owner's switch of one account, through `cel gateway account on|off`, sent as it is so the screen holds its controls until
// cel answers. cel reads the state back and refuses in its own words.
export const sendSwitch = (id: string, on: boolean): Promise<Sent> => sendControl("/api/v2/accounts/switch", JSON.stringify({ id, on }))

export type SwitchResult = { ok: true; answer: SwitchAnswer } | { ok: false; text: string; answer?: SwitchAnswer }

// cel's answer to a switch: the state it reads back, or its words.
export function switchOf(sent: Sent): SwitchResult {
  const answer = parseAnswer(sent.text) as SwitchAnswer | null
  if (sent.ok && answer) return { ok: true, answer }
  if (answer) return { ok: false, text: "", answer }
  return { ok: false, text: failedWords(sent) }
}

export const addPool = (d: Draft, name: string): Draft => ({ ...d, pools: { ...d.pools, [name]: [] } })

// A pool renamed keeps its accounts, and the workspaces, the default and the overflow that name it follow it.
export function renamePool(d: Draft, from: string, to: string): Draft {
  const rename = (name: string) => (name === from ? to : name)
  return {
    pools: Object.fromEntries(Object.entries(d.pools).map(([name, ids]) => [rename(name), ids])),
    default_pool: d.default_pool === null ? null : rename(d.default_pool),
    default_overflow: d.default_overflow === null ? null : rename(d.default_overflow),
    workspace_pools: Object.fromEntries(Object.entries(d.workspace_pools).map(([w, pool]) => [w, rename(pool)])),
    core_pool: d.core_pool === null ? null : rename(d.core_pool),
  }
}

export interface Removal {
  draft: Draft
  unmapped: string[]
  defaultCleared: boolean
}

// A removed pool's accounts are in no pool, its workspaces go to the box default, and it stops being the default.
export function removePool(d: Draft, name: string): Removal {
  const unmapped = Object.keys(d.workspace_pools).filter((w) => d.workspace_pools[w] === name)
  const defaultCleared = d.default_pool === name
  return {
    draft: {
      pools: Object.fromEntries(Object.entries(d.pools).filter(([n]) => n !== name)),
      default_pool: defaultCleared ? null : d.default_pool,
      default_overflow: d.default_overflow === name ? null : d.default_overflow,
      workspace_pools: Object.fromEntries(Object.entries(d.workspace_pools).filter(([, pool]) => pool !== name)),
      core_pool: d.core_pool === name ? null : d.core_pool,
    },
    unmapped,
    defaultCleared,
  }
}

// What Save posts: the whole draft, with an empty pool list or map absent, which cel removes from the box config.
export interface SaveBody {
  pools: Record<string, string[]> | null
  default_pool: string | null
  default_overflow: string | null
  workspace_pools: Record<string, string> | null
  core_pool?: string | null
}

// The save body. core_pool is sent only when the owner changed it, so a save never clears a core.pool it did not touch.
export function bodyOf(d: Draft, saved: Draft): SaveBody {
  const body: SaveBody = {
    pools: Object.keys(d.pools).length ? d.pools : null,
    default_pool: d.default_pool,
    default_overflow: d.default_overflow,
    workspace_pools: Object.keys(d.workspace_pools).length ? d.workspace_pools : null,
  }
  if (d.core_pool !== saved.core_pool) body.core_pool = d.core_pool
  return body
}

export interface AccountsState {
  data: AccountsFeed | null
  error: string | null
  refresh: () => void
}

const REFRESH_MS = 8000
const LOADING_REFRESH_MS = 2000

// One poll of the feed; `refresh` asks again at once, after a save or an apply.
export function useAccounts(): AccountsState {
  // the live answer behind a copy is told to the open page as soon as it is in (useLive)
  const pushed = useLive("/api/v2/accounts")
  const [state, setState] = useState<{ data: AccountsFeed | null; error: string | null }>({ data: null, error: null })
  const [ask, setAsk] = useState(0)
  useEffect(() => {
    let alive = true
    let timer: ReturnType<typeof setTimeout> | undefined
    const controller = new AbortController()
    const tick = async () => {
      let next = REFRESH_MS
      try {
        const response = await fetch("/api/v2/accounts", { signal: controller.signal, headers: { accept: "application/json" } })
        if (!response.ok) throw new Error(`${response.status} ${(await response.text()).slice(0, 120)}`)
        const data = (await response.json()) as AccountsFeed
        if (data.loading.length || data.write.running) next = LOADING_REFRESH_MS
        if (alive) setState({ data, error: null })
      } catch (error) {
        if (!alive || controller.signal.aborted) return
        setState((s) => ({ ...s, error: error instanceof Error ? error.message : String(error) }))
      }
      if (alive) timer = setTimeout(tick, next)
    }
    void tick()
    return () => {
      alive = false
      controller.abort()
      clearTimeout(timer)
    }
  }, [ask, pushed])
  const refresh = useCallback(() => setAsk((n) => n + 1), [])
  return { data: state.data, error: state.error, refresh }
}

// What cel said about a write: its own words, passed on by name.
export interface WriteAnswer {
  ok: boolean
  saved: boolean
  applied: boolean
  faults: Fault[]
  warnings: Fault[]
  changed: string[]
  refused: string | null
}

export interface GatewayServed {
  state: "not_applied" | "ok" | "plain" | "unknown"
  plain: string[]
}

export interface SaveAnswer extends WriteAnswer {
  apply_waits: boolean
  affected: ApplyList | null
  confirm: string | null
}

// `answer` is set when cel answered (a draft it found invalid is an answer, not a
// failure of the request); `text` says why there is no answer.
export type SaveResult = { ok: true; answer: SaveAnswer } | { ok: false; text: string; answer?: SaveAnswer }

function parseAnswer(text: string): WriteAnswer | null {
  try {
    const v = JSON.parse(text) as Partial<WriteAnswer> | null
    return v && typeof v === "object" ? (v as WriteAnswer) : null
  } catch {
    return null
  }
}

function parseSaveAnswer(text: string): SaveAnswer | null {
  try {
    const v = JSON.parse(text) as Partial<SaveAnswer> | null
    return v && typeof v === "object" ? (v as SaveAnswer) : null
  } catch {
    return null
  }
}

// cel's answer to a save: the write's words, whether the saved pools wait for an apply (apply_waits), and cel's list and the sum
// to confirm when it has them. A draft it found invalid is an answer, not a failure of the request; its words otherwise.
export function saveOf(sent: Sent): SaveResult {
  const answer = parseSaveAnswer(sent.text)
  if (sent.ok && answer) return { ok: true, answer }
  if (answer) return { ok: false, text: "", answer }
  return { ok: false, text: failedWords(sent) }
}

// The owner's Save, sent as it is: the whole draft, through `cel gateway pools set`, which checks it, refuses an agent and
// writes nothing when it is invalid.
export const sendSave = (body: SaveBody): Promise<Sent> => sendControl("/api/v2/accounts/save", JSON.stringify(body))

// What an apply would stop serving, as cel gives it: each run, sandbox agent, box agent and source it cannot read, with cel's
// own words in `text`. The page shows those words as they are and works nothing out itself.
export interface ApplyList {
  // the window the owner is told before he presses Apply (b309 a1): one sentence, the same as the dry run's
  window?: string | null
  runs: { product: string | null; id: string | null; step: string | null; agent: string | null; sandbox: string | null; model: string | null; stops_by: string | null; text: string }[]
  sandboxes: { id: string | null; agent: string | null; workspace: string | null; state: string | null; models: string[]; refused: string | null; text: string }[]
  agents: { name: string | null; runtime: string | null; workspace: string | null; model: string | null; restart: string | null; text: string }[]
  unread: { line: string | null; why: string | null; text: string }[]
  // the programs running now that cel did not start: named by cel, confirmed by name and folder (the pid is not in the owner's sum)
  programs: { name: string | null; pid: number | null; folder: string | null; text: string }[]
  // what the gateway's log shows those programs sending, cel's words in text; null when the log cannot be read
  requests: { count: number; models: { model: string | null; count: number }[]; unknown_model: number; unsure: number;
    first: string | null; last: string | null; log_from: string | null; text: string } | null
  // what cannot be told, said once under the list; null when there is nothing to tell about
  cannot_tell: string | null
  by_line?: string | null
  // how many running agents cel looked at, so an empty list says it did look; no text when it could not (a refusal says that)
  looked?: { agents: number; text: string | null } | null
  // the owner's own Claude Code, in cel's words: his settings file with its lines now and after (block), his running sessions, the
  // project files that set a route. `asks` marks what needs his word; the rest only says that the apply leaves it alone.
  claude: { text: string; block: string | null; asks: boolean }[]
  // the agents another account would pay for: cel refuses the apply while there is one
  refusals: { text: string }[]
}

// cel's answer to an apply, or to its dry run: the write's own words, the list, the sum the owner confirms, and whether the
// list needs his word (needs_confirm) or moved since he was shown it (list_changed).
export interface ApplyAnswer extends WriteAnswer {
  affected: ApplyList | null
  confirm: string | null
  needs_confirm: boolean
  list_changed: boolean
}

export type ApplyResult = { ok: true; answer: ApplyAnswer } | { ok: false; text: string; answer?: ApplyAnswer }

// The lines of a list, in the order cel gives them: runs, sandbox agents, programs cel did not start, sources it cannot read, then box
// agents with the restart each needs. They are cel's own words but for one thing: the time a run's step stops by is in UTC there, and in
// this box's zone here, as every time on the page is.
export function applyLines(list: ApplyList | null): string[] {
  if (!list) return []
  const runs = list.runs.map((run) => (run.stops_by ? run.text.replace(run.stops_by, resetAt(run.stops_by)) : run.text))
  return [...runs, ...[...list.sandboxes, ...list.programs, ...list.unread, ...list.agents].map((entry) => entry.text)]
}

// What cel says under the list, each said once: how many agents it looked at, the requests the log shows, what cannot be told, and which agents were judged by their launch line. Shown as paragraphs, not as lines of the list.
export function applyNotes(list: ApplyList | null): string[] {
  if (!list) return []
  return [...(list.looked?.text ? [list.looked.text] : []), ...(list.requests ? [list.requests.text] : []), ...(list.cannot_tell ? [list.cannot_tell] : []), ...(list.by_line ? [list.by_line] : [])]
}

// Whether the owner has something to confirm: a run, a sandbox agent, a program cel did not start, a source that cannot be read, or
// something of his own Claude Code that he has to change. Box agents never need it.
export function needsConfirm(list: ApplyList | null): boolean {
  return !!list && (list.runs.length + list.sandboxes.length + list.programs.length + list.unread.length > 0 || list.claude.some((entry) => entry.asks))
}

// cel's answer to an apply or its dry run: its answer, a list it refused included; its words otherwise.
export function applyOf(sent: Sent): ApplyResult {
  const answer = parseApplyAnswer(sent.text)
  if (sent.ok && answer) return { ok: true, answer }
  if (answer) return { ok: false, text: "", answer }
  return { ok: false, text: failedWords(sent) }
}

function parseApplyAnswer(text: string): ApplyAnswer | null {
  try {
    const v = JSON.parse(text) as Partial<ApplyAnswer> | null
    return v && typeof v === "object" ? (v as ApplyAnswer) : null
  } catch {
    return null
  }
}

// The list an apply would stop serving, from cel's dry run (which changes nothing).
export const sendApplyPlan = (): Promise<Sent> => sendControl("/api/v2/accounts/apply-plan")

// The owner's Apply, sent as it is: `cel gateway pools --apply` applies the saved pools, never the draft on the screen. With
// `confirm`, the sum of the list he was shown, so cel applies that list and no other.
export const sendApply = (confirm: string | null): Promise<Sent> =>
  sendControl("/api/v2/accounts/apply", confirm === null ? undefined : JSON.stringify({ confirm }))

// cel was not ended and is still running: the server's answer (202, or 409 when another write of the pools runs), with cel's
// state as `cel gateway pools --json` gives it at that moment. Null for any other answer.
export interface Running {
  running: true
  kind: WriteKind
  since: string
  past_limit_s?: number
  not_ended?: boolean
  state: { applied: boolean; applying_cut: boolean; undo_in_progress: boolean } | null
}
export function runningOf(sent: Sent): Running | null {
  try {
    const v = JSON.parse(sent.text) as Partial<Running> | null
    return v && typeof v === "object" && v.running === true ? (v as Running) : null
  } catch {
    return null
  }
}

// THE PAGE'S WORDS ABOUT A WRITE THAT RUNS ON (b334, b334). Each says what runs, since when, and what the owner may do; no limit appears
// while it runs.
export const minutesWords = (seconds: number): string => {
  const m = Math.max(1, Math.round(seconds / 60))
  return `${m} minute${m === 1 ? "" : "s"}`
}
// the clock of a moment cel gave, in this box's zone (hh:mm:ss)
// how long a write has run, in words: seconds under two minutes, then minutes
const elapsedWords = (since: string, now: number = Date.now()): string => {
  const s = Math.max(0, Math.round((now - Date.parse(since)) / 1000))
  if (s < 120) return s === 1 ? "1 second" : `${s} seconds`
  return `${Math.round(s / 60)} minutes`
}
// what the page says while the write runs: the kind, since when, and that the owner may close the page and must not restart cel
export function writeWindowWords(kind: WriteKind, since: string): string {
  if (kind === "plan") return `Looking at your running agents, since ${clock(since)}. This can take up to five minutes, more with many agents. Nothing is changed.`
  const what = kind === "save" ? "Saving the gateway pools" : "Applying the pools"
  const goes = kind === "save" ? "the save goes on" : "the apply goes on"
  return `${what} now, since ${clock(since)} (${elapsedWords(since)}). This can take up to six minutes, longer on a busy box. You can close this page: ${goes}. Do not restart or update cel until it has ended.`
}
// THE BOX ABOUT THE POOLS WHILE A WRITE RUNS (b334, the lead's rule): while an apply, a save, the question or an undo of the pools runs, the box
// says that it runs and asks for nothing. Null when nothing runs: the box then says cel's state. `pressKind` is a write the page is itself waiting for.
export function busyWords(write: WriteFeed, pressKind: WriteKind | null, waiting: boolean): string | null {
  const kind = write.running?.kind ?? pressKind
  if (kind === "apply") return "The apply is running."
  if (kind === "save") return "The save is running."
  if (kind === "plan") return "Looking at your running agents. Nothing is changed."
  // the lock is held by a write whose kind the page does not know: an apply, an undo, or cel's look at what an apply would do
  if (write.locked || waiting) return "Cel is working on the gateway pools (an apply, an undo or a look at what an apply would do). Nothing is asked of you until it has ended."
  return null
}
// cel's state as `cel gateway pools --json` gave it, in the page's words. While an apply runs, pools not in force yet is not a failure.
export function writeStateWords(state: { applied: boolean; applying_cut: boolean }, kind: WriteKind | null): string {
  const pools = state.applied ? "in force" : kind === "apply" ? "not in force yet, because the apply is still running" : "not in force yet"
  const cut = state.applying_cut ? "an apply was cut off: apply again to finish it" : "no apply was cut off"
  const running = kind === "plan" ? "nothing has been changed" : kind === "save" ? "the save is still running" : kind === "apply" ? "an apply is running" : "no apply is running"
  return `As cel reads the pools now: ${pools}; ${cut}; ${running}.`
}
// the page's words for a write cel was not ended for (the answer past its limit)
export function pastLimitWords(running: Running, limits: WriteFeed["limits"] | null): string {
  if (running.kind === "plan") {
    const window = limits ? minutesWords(running.past_limit_s ?? limits.plan_s) : "the limit"
    return `Cel was not ended. It is still looking at your running agents after more than ${window}. Nothing has been changed.`
  }
  const window = limits ? minutesWords(running.past_limit_s ?? limits.apply_s) : "the limit"
  const goes = running.kind === "save" ? "the save goes on" : "the apply goes on"
  const head = `Cel was not ended. It has been at it for more than ${window} and is still running.`
  const tail = `You can close this page: ${goes}. Do not restart or update cel until it has ended.`
  if (!running.state) return `${head} Cel did not say what state the pools are in. ${tail}`
  return `${head} ${writeStateWords(running.state, running.kind)} ${tail}`
}
