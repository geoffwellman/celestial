import { useCallback, useEffect, useState } from "react"
import { sendControl, type Sent } from "./api"
import { NO_ANSWER, failedWords } from "./press"

// The Settings screen's feed and changes: GET /api/v2/settings (`cel settings
// list --json`) and POST /api/v2/settings/check and /save (`cel settings set
// <key> <value> --json`, with --check for the first). Every name, value, default
// and refusal is cel's. The feed carries a secret as set or not set, never its value.

export type Scope = "box" | "workspace" | "product" | "repo" | "pipeline"
// where a value comes from: the committed file, this box's overlay, the box config, the default, a pipeline file, the environment
export type From = "ws" | "local" | "box" | "def" | "pipe" | "env" | "plane"
export type How = "cel" | "hand" | "screen"
export type Kind = "int" | "num" | "bool" | "enum" | "text" | "list" | "map" | "struct" | "secret"

export interface Setting {
  key: string
  scope: Scope
  page: string
  label: string
  help: string
  type: Kind
  default: string | number | boolean | null
  options: string[] | null
  min: number | null
  max: number | null
  unit: string | null
  read_by: string
  effect: string
  restart: boolean
  env_override: string | null
  how: How
  edit_file: string | null
  screen: string | null
  secret: boolean
  where: string
  value?: string | number | boolean | null
  set?: boolean
  from: From
}

export interface Unused {
  key: string
  in: string
  why: string
}

export interface Place {
  name: string
  products: string[]
  repos: string[]
  product_repos: Record<string, string[]>
}

export interface SettingsFeed {
  keys: Setting[]
  workspaces: Place[]
  unused: Unused[]
  box_config: string | null
  error: string | null
}

export const SOURCE: Record<From, { word: string; title: string }> = {
  ws: { word: "workspace.yaml", title: "Committed: the team's contract" },
  local: { word: "this box only", title: "workspace.local.yaml: this box's overlay" },
  box: { word: "box config", title: "~/.local/share/cel/config.yaml" },
  def: { word: "default", title: "Nothing sets it: cel's default" },
  pipe: { word: "pipeline file", title: ".cel/pipelines" },
  env: { word: "environment or secret file", title: "Read from the environment, env.local or a key file: secret, only set or not set is shown" },
  plane: { word: "shipped with cel", title: "agents.yaml, the plane's own defaults" },
}

// The settings tree. A page is a name; a workspace or product page is `workspace:<ws>` or `product:<ws>/<name>`.
export interface Group {
  name: string
  pages: { id: string; label: string; note?: string }[]
}

export const ALL = "All settings"
export const UNUSED = "Unused settings"
export const SHORTCUTS = "Shortcuts"
export const SKILLS = "Skills"
export const APPEARANCE = "Appearance"
export const MODELS = "Models & roles"
export const SHARED = "Shared agents"
export const BOTS = "Bots"

export function treeOf(feed: SettingsFeed | null): Group[] {
  const places = feed?.workspaces ?? []
  const solo = places.length === 1
  return [
    { name: "You", pages: [{ id: SHORTCUTS, label: "Shortcuts" }, { id: APPEARANCE, label: "Appearance" }] },
    { name: "Accounts & spend", pages: [{ id: "Accounts & pools", label: "Accounts & pools" }, { id: "Budgets & caps", label: "Budgets & caps" }] },
    { name: "Agents & models", pages: [{ id: MODELS, label: "Models & roles" }, { id: SKILLS, label: "Skills" }, { id: SHARED, label: "Shared agents" }, { id: BOTS, label: "Bots" }] },
    { name: "Workspaces", pages: places.map((w) => ({ id: `workspace:${w.name}`, label: w.name })) },
    {
      name: "Products",
      pages: places.flatMap((w) => w.products.map((p) => ({ id: `product:${w.name}/${p}`, label: p, note: solo ? undefined : w.name }))),
    },
    {
      name: "This box",
      pages: ["Memory & safety", "Sandboxes & hosts", "Gateway", "Updates", "Voice (Talk)", "Dashboard & inbox", "Core agent"].map((n) => ({ id: n, label: n })),
    },
    { name: "Advanced", pages: [{ id: ALL, label: "All settings" }, { id: UNUSED, label: "Unused settings" }] },
  ]
}

// The rows one page shows: a box page's keys; a workspace's own; a product's, its repos' and its pipeline's.
export function rowsOf(feed: SettingsFeed, id: string): Setting[] {
  if (id.startsWith("workspace:")) return feed.keys.filter((k) => k.scope === "workspace" && k.where === id.slice("workspace:".length))
  if (id.startsWith("product:")) {
    const [ws, name] = id.slice("product:".length).split("/")
    const place = feed.workspaces.find((w) => w.name === ws)
    return feed.keys.filter(
      (k) =>
        (k.scope === "product" && k.where === `${ws}/${name}`) ||
        (k.scope === "repo" && (place?.product_repos?.[name] ?? []).some((r) => k.where === `${ws}/${r}`)) ||
        (k.scope === "pipeline" && k.where === `${ws}/${name}`),
    )
  }
  // the profiles and role choices, wherever they are set: the plane's defaults, each workspace, product and repo
  if (id === MODELS) return feed.keys.filter((k) => (k.scope === "box" && k.page === id) || /(^|\.)(profiles|role_profiles)$/.test(k.key))
  return feed.keys.filter((k) => k.scope === "box" && k.page === id)
}

// Search over every setting: each word must appear in its name, help, value, where, key or file
export function textOf(s: Setting): string {
  const value = s.secret ? (s.set ? "set" : "not set") : s.value === null || s.value === undefined ? "default" : String(s.value)
  return [s.label, s.help, s.key, s.where, s.page, value, SOURCE[s.from].word, s.read_by, s.effect].join(" ").toLowerCase()
}
export function searchRows(rows: Setting[], query: string): Setting[] {
  const words = query.toLowerCase().split(/\s+/).filter(Boolean)
  if (!words.length) return rows
  return rows.filter((s) => {
    const text = textOf(s)
    return words.every((w) => text.includes(w))
  })
}

// The page a row lives on, for a click in All settings
export function pageOf(s: Setting, feed: SettingsFeed): string {
  if (s.scope === "workspace") return `workspace:${s.where}`
  if (s.scope === "product") return `product:${s.where}`
  if (s.scope === "repo") {
    const [ws, repo] = s.where.split("/")
    const owner = feed.workspaces.find((w) => w.name === ws)?.products.find((p) => (feed.workspaces.find((w) => w.name === ws)?.product_repos?.[p] ?? []).includes(repo))
    return owner ? `product:${ws}/${owner}` : `workspace:${ws}`
  }
  if (s.scope === "pipeline") return `product:${s.where}`
  return s.page
}

// What a value is called on the screen: secrets as set or not set, an unset key as its default
export function valueWord(s: Setting): string {
  if (s.secret) return s.set ? "Set" : "Not set"
  const v = s.value
  if (v === null || v === undefined) return s.default === null || s.default === undefined ? "Not set" : `${s.default}${s.unit ? ` ${s.unit}` : ""} (default)`
  return `${v}${s.unit ? ` ${s.unit}` : ""}`
}

export const effectWord = (s: Setting): string => (s.restart ? `Needs a restart: ${s.effect}` : `Takes effect: ${s.effect}`)

export function useSettings() {
  const [state, setState] = useState<{ feed: SettingsFeed | null; error: string | null }>({ feed: null, error: null })
  const [again, setAgain] = useState(0)
  useEffect(() => {
    let alive = true
    let timer: number | undefined
    const controller = new AbortController()
    const tick = async () => {
      try {
        const response = await fetch("/api/v2/settings", { signal: controller.signal, headers: { accept: "application/json" } })
        if (!response.ok) throw new Error(`${response.status} ${(await response.text()).slice(0, 160)}`)
        const feed = (await response.json()) as SettingsFeed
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

export interface Outcome {
  ok: boolean
  message: string
  // no answer at all from cel: the change may or may not have been made
  unknown: boolean
}

// One key's value sent to cel to be checked or saved. `assume` is the other changes in the same save: cel judges a pair (a floor and its warning) together.
export const sendSetting = (verb: "check" | "save", key: string, value: string, assume: Record<string, string> = {}): Promise<Sent> =>
  sendControl(`/api/v2/settings/${verb}`, JSON.stringify({ key, value, ...(Object.keys(assume).length ? { assume } : {}) }))

// cel's answer to one key; a refusal reads as cel's own words.
export function outcomeOf(sent: Sent): Outcome {
  let answer: { ok?: boolean; message?: string } | null = null
  try {
    answer = JSON.parse(sent.text) as { ok?: boolean; message?: string }
  } catch {
    answer = null
  }
  const ok = sent.ok && answer?.ok === true
  return { ok, message: sent.unknown ? failedWords(sent) : answer?.message || (ok ? "" : failedWords(sent)), unknown: sent.unknown }
}

// No answer at all: the page says so and reads the settings again.
export const unknownOutcome = (): Outcome => ({ ok: false, message: NO_ANSWER, unknown: true })
