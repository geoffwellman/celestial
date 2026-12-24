import { useCallback, useEffect, useState } from "react"
import { sendControl, type Sent } from "./api"
import { NO_ANSWER, failedWords } from "./press"

// The Subagent models screen's feed and changes: GET /api/v2/subagents (`cel
// subagents list --json` and its spend note) and POST /api/v2/subagents/check and
// /save (`cel subagents set <class> <model> [--ws <ws>] --json`, with --check for
// the first). Every class, model and refusal is cel's.

export interface TaskClass {
  id: string
  label: string
  help: string
  omp_role: string
}

export interface WorkspaceModels {
  name: string
  pool: string | null
  pool_set: string | null
  models: Record<string, string>
  overrides: Record<string, string>
}

export interface SubagentsFeed {
  classes: TaskClass[]
  default: Record<string, string>
  workspaces: WorkspaceModels[]
  spend: { attributable: boolean; message: string } | null
  error: string | null
}

// A cell is one class in one place: the box default (ws null) or a workspace's own model.
export const cellKey = (cls: string, ws: string | null) => `${ws ?? ""}\u0000${cls}`

export function useSubagents() {
  const [state, setState] = useState<{ feed: SubagentsFeed | null; error: string | null }>({ feed: null, error: null })
  const [again, setAgain] = useState(0)
  useEffect(() => {
    let alive = true
    let timer: number | undefined
    const controller = new AbortController()
    const tick = async () => {
      try {
        const response = await fetch("/api/v2/subagents", { signal: controller.signal, headers: { accept: "application/json" } })
        if (!response.ok) throw new Error(`${response.status} ${(await response.text()).slice(0, 160)}`)
        const feed = (await response.json()) as SubagentsFeed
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

// One class's model sent to cel to be checked or saved.
export const sendSubagent = (verb: "check" | "save", cls: string, model: string, ws: string | null): Promise<Sent> =>
  sendControl(`/api/v2/subagents/${verb}`, JSON.stringify({ class: cls, model, ...(ws ? { ws } : {}) }))

// cel's answer for one class; a refusal reads as cel's own words.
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

// No answer at all: the page says so and reads the subagent models again.
export const unknownOutcome = (): Outcome => ({ ok: false, message: NO_ANSWER, unknown: true })
