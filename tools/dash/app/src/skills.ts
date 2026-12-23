import { useCallback, useEffect, useState } from "react"
import { sendControl } from "./api"
import { useLive } from "./live"

// The Skills screen's feeds and changes: GET /api/v2/skills (`cel skills list`
// and `cel skills sets`, --json, and each workspace with its products from the
// registry), GET /api/v2/skill?name=&path= (one skill's text and files, `cel
// skills show --json`) and POST /api/v2/skills/<verb> (one cel verb per change,
// --json, its answer as cel gives it). Every name, word and value is cel's. A
// skill is named by its folder path: two places can hold one name.

export type Kind = "learned" | "workspace" | "set" | "plane" | "vendored" | "other"
export const KINDS: Kind[] = ["learned", "workspace", "set", "plane", "vendored", "other"]
export const KIND_WORD: Record<Kind, string> = {
  learned: "Learned",
  workspace: "Workspace",
  set: "Set",
  plane: "Plane",
  vendored: "Vendored",
  other: "Other",
}

export interface SkillFile {
  path: string
  bytes: number
}

export interface Skill {
  name: string
  description: string
  kind: Kind
  scope: string
  path: string
  editable: boolean
  deletable: boolean
  scopable: boolean
  loaded_by: string[]
  workspaces: string[]
  changed_at: string | null
  learned: { created: string | null; projects: string[] } | null
  set: string | null
  // when an agent (omp, Claude or Pi) last read it, from their session logs; null when none was seen
  last_read?: string | null
  // the places it is switched off in ("workspace:<ws>", "product:<ws>/<product>"), whether cel can switch it
  // off at all, and the runtimes that leave it out when it is off or keep loading it anyway
  off_in?: string[]
  offable?: boolean
  off_honoured_by?: string[]
  off_not_honoured_by?: string[]
}

export interface SkillDetail extends Skill {
  text: string
  files: SkillFile[]
}

export interface SkillSet {
  set: string
  skills: string[]
  workspaces_on: string[]
}

export interface Place {
  name: string
  products: string[]
}

export interface TokenCount {
  count: number
  tokens: number
}

export interface TrashRow {
  name: string
  scope: string | null
  deleted_at: string | null
  last_read: string | null
  // read by an agent after it was moved to trash: the sign to put it back
  read_since: boolean
}

// `cel skills audit --json`: what was read when, the learned skills not read for `days`, what the
// learned list costs each agent in prompt tokens, the card that asks the owner, and the trash.
export interface Audit {
  days: number
  at: string
  reads: { since: string | null; scanned_at: string | null; covered_days: number | null; logs: number } | null
  count: number
  learned: number
  cost: {
    per_token_chars: number
    box: { now: TokenCount; after: TokenCount }
    agent: { now: number; after: number }
  } | null
  unread: { name: string; scope: string; last_read: string | null; created: string | null; tokens: number }[]
  trash: TrashRow[]
  card: { id: string; state: string; count: number; filed_at: string; moved: number | null; answer?: string | null; answered_at?: string | null; reason?: string | null } | null
}

export interface SkillsFeed {
  at: string
  skills: Skill[]
  sets: SkillSet[]
  audit?: Audit | null
  workspaces: Place[]
  error: string | null
  loading: string[]
}

// The learned skills nobody read for the audit's days, by where each lives (a name can be in two places).
export const unreadKey = (name: string, scope: string) => `${scope}\n${name}`
export const unreadSet = (audit: Audit | null | undefined) => new Set((audit?.unread ?? []).map((u) => unreadKey(u.name, u.scope)))

// "about 1,400 tokens": the learned list's cost is an estimate, and says so
export const tokensWord = (n: number) => `about ${(n >= 1000 ? Math.round(n / 100) * 100 : Math.round(n / 10) * 10).toLocaleString()} tokens`

export const kindOf = (s: Skill): Kind => ((KINDS as string[]).includes(s.kind) ? s.kind : "other")

// The kind filter's choices: Installed is every kind but learned, the view the screen opens on; All is every skill.
export type KindChoice = "installed" | "all" | Kind
export const inKind = (s: Skill, choice: KindChoice): boolean => choice === "all" || (choice === "installed" ? kindOf(s) !== "learned" : kindOf(s) === choice)

// Where a skill is loaded, as the filter names it: "box", "off", "workspace:<ws>"
// or "product:<ws>/<product>". A workspace also takes the set skills it has on.
export type Where = "all" | "box" | "off" | `workspace:${string}` | `product:${string}`

export function loadedIn(s: Skill, where: Where): boolean {
  if (where === "all") return true
  if (where.startsWith("workspace:")) return s.scope === where || s.workspaces.includes(where.slice("workspace:".length))
  return s.scope === where
}

export function scopeWord(scope: string): string {
  if (scope === "box") return "Box-wide"
  if (scope === "off") return "Off"
  if (scope.startsWith("workspace:")) return `Workspace ${scope.slice("workspace:".length)}`
  if (scope.startsWith("product:")) return `Product ${scope.slice("product:".length)}`
  return scope
}

export interface Option {
  value: string
  label: string
}

// Where a skill can be moved: box-wide, each workspace, each of its products, off.
export function scopeOptions(places: Place[]): Option[] {
  return [
    { value: "box", label: "Box-wide: every agent" },
    ...places.map((p) => ({ value: `workspace:${p.name}`, label: `Workspace ${p.name}: its agents` })),
    ...places.flatMap((p) => p.products.map((n) => ({ value: `product:${p.name}/${n}`, label: `Product ${p.name}/${n}: its agents` }))),
    { value: "off", label: "Off: kept, loaded by no agent" },
  ]
}

// A plane, vendored or set skill is refreshed from its pinned source, so it has
// no Edit here.
export function whyNotEdited(s: Skill): string | null {
  if (s.editable) return null
  if (s.kind === "plane" || s.kind === "vendored" || s.kind === "set") {
    return "Refreshed from its pinned source by cel update: change it by PR."
  }
  if (s.kind === "other") return "Not cel's: it lives in another tool's folder, so cel does not edit it."
  return "cel does not let this skill be edited here."
}

// The skill's SKILL.md as a paste makes it: its name and description as the
// frontmatter cel validates (the description as a JSON string, which YAML reads
// as it is), then the body.
export function skillMdOf(name: string, description: string, body: string): string {
  return `---\nname: ${name}\ndescription: ${JSON.stringify(description)}\n---\n\n${body.replace(/\s+$/, "")}\n`
}

const REFRESH_MS = 8000
const LOADING_REFRESH_MS = 2000

// The skills feed, polled as the other screens poll; `refresh` asks again now,
// after a change. A feed still reading says so in `loading`, and the next ask
// comes sooner.
export function useSkills() {
  const [state, setState] = useState<{ feed: SkillsFeed | null; error: string | null }>({ feed: null, error: null })
  const [again, setAgain] = useState(0)
  const pushed = useLive("/api/v2/skills")
  useEffect(() => {
    let alive = true
    let timer: number | undefined
    const controller = new AbortController()
    const tick = async () => {
      let next = REFRESH_MS
      try {
        const response = await fetch("/api/v2/skills", { signal: controller.signal, headers: { accept: "application/json" } })
        if (!response.ok) throw new Error(`${response.status} ${(await response.text()).slice(0, 160)}`)
        const feed = (await response.json()) as SkillsFeed
        if (feed.loading?.length) next = LOADING_REFRESH_MS
        if (alive) setState({ feed, error: null })
      } catch (error) {
        if (!alive || controller.signal.aborted) return
        setState((s) => ({ ...s, error: error instanceof Error ? error.message : String(error) }))
      }
      if (alive) timer = window.setTimeout(tick, next)
    }
    void tick()
    return () => {
      alive = false
      controller.abort()
      window.clearTimeout(timer)
    }
  }, [again, pushed])
  const refresh = useCallback(() => setAgain((n) => n + 1), [])
  return { feed: state.feed, error: state.error, refresh, pushed }
}

// One skill's text, read on opening it, at the folder the row names; rejects
// with cel's words.
export async function loadSkill(name: string, path: string, signal?: AbortSignal): Promise<SkillDetail> {
  const query = new URLSearchParams({ name, path }).toString()
  const response = await fetch(`/api/v2/skill?${query}`, { signal, headers: { accept: "application/json" } })
  if (!response.ok) throw new Error((await response.text()).trim() || String(response.status))
  return (await response.json()) as SkillDetail
}

export interface Result {
  name: string | null
  path: string | null
  ok: boolean
  message: string
}

export interface Answer {
  ok: boolean
  message?: string
  name?: string
  path?: string
  description?: string
  text?: string
  results?: Result[]
}

export interface Outcome {
  ok: boolean
  answer: Answer | null
  message: string
}

const answerOf = (text: string): Answer | null => {
  try {
    const v: unknown = JSON.parse(text)
    return v && typeof v === "object" ? (v as Answer) : null
  } catch {
    return null
  }
}

// One change through its verb. Its answer is cel's own, a refusal included: a
// refusal reads as its message, never as a generic failure.
export async function change(verb: string, body: object): Promise<Outcome> {
  try {
    const sent = await sendControl(`/api/v2/skills/${verb}`, JSON.stringify(body))
    const answer = answerOf(sent.text)
    const ok = sent.ok && answer?.ok === true
    return { ok, answer, message: ok ? "" : answer?.message || sent.text || `Refused (${sent.status})` }
  } catch (error) {
    return { ok: false, answer: null, message: error instanceof Error ? error.message : String(error) }
  }
}

// The same change to each skill's own folder in turn, one cel call each; cel
// answers each on its own, so the results say which went through.
export async function changeEach(verb: string, rows: Skill[], body: (row: Skill) => object): Promise<Result[]> {
  const results: Result[] = []
  for (const row of rows) {
    const out = await change(verb, body(row))
    results.push({ name: row.name, path: row.path, ok: out.ok, message: out.message })
  }
  return results
}
