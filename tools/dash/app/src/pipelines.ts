import { sendControl, type Sent } from "./api"
import { noWords } from "./press"
import { usePoll, type Field, type RunsProduct } from "./runs"

// The Pipelines screen's feeds: GET /api/v2/pipelines (each workspace's
// products and whether `cel pipeline validate` finds their file valid), GET
// /api/v2/pipeline (one product's file: its text, validate's problems, the
// pipeline as read, and with no file Celestial's documented example), POST
// /api/v2/pipeline/check and /save (a draft through `cel pipeline save`),
// and POST /api/v2/pipeline/start (the owner's ask made a run, through `cel
// pipeline run start`). Every word and value is cel's; nothing here reads
// YAML.

export interface Problem {
  field: string
  reason: string
}

export interface PipelineRule {
  if: string
  to: string
  limit: number | null
  back_edge: boolean
}

export type RunsOn = "host" | { sandbox: string; image: string; size: string | null }

export const whereOf = (r: RunsOn) => (r === "host" ? "host" : `sandbox · ${r.sandbox} · ${r.image} image${r.size ? ` · ${r.size}` : ""}`)

// A recurring job's trigger in cel's own terms for the screen.
export const TRIGGER = (t: string) =>
  t === "pr_head" ? "each new head of each open PR" : t === "issue_opened" ? "each new issue" : t.startsWith("cron ") ? `on a schedule (${t})` : t

// Where it runs: a decision runs in the steward; a long-lived step where its agent lives.
export const placeOf = (s: Pick<PipelineStep, "kind" | "lifespan" | "runs_on">) =>
  s.kind === "decision" ? "host, in the steward" : s.lifespan === "long-lived" ? "where its agent lives" : whereOf(s.runs_on)

export interface PipelineStep {
  id: string
  name: string | null
  about: string | null
  kind: "agent" | "script" | "decision"
  lifespan: "one-time" | "long-lived" | null
  owner: string | null
  profile: string | null
  decision: { call: "checkpoint"; rules: string; mode: string } | { call: "owner" } | null
  run: string | null
  runs_on: RunsOn
  when_paths: string[]
  max_rounds: number | null
  budget_usd: number | null
  timeout_secs: number | null
  takes: Field[]
  returns: Field[]
  next: PipelineRule[]
  unmatched: "park" | "ask"
}

export interface PipelineJob {
  id: string
  about: string | null
  trigger: string
  runs_on: RunsOn
  profile: string | null
  budget_usd: number | null
}

export interface Pipeline {
  product: string
  version: number
  about: string | null
  start: string[]
  input: Field[]
  output: string[]
  limits: { budget_usd: number; active_time_secs: number; back_edges: number | null }
  steps: PipelineStep[]
  recurring: PipelineJob[]
}

export interface PipelineFile {
  ws: string
  product: string
  file: string
  text: string | null
  valid: boolean
  problems: Problem[]
  pipeline: Pipeline | null
  example: { text: string; pipeline: Pipeline } | null
  read_at: string
}

export interface PipelinesFeed {
  at: string
  workspaces: string[]
  products: RunsProduct[]
  loading: string[]
  unavailable: string[]
}

export interface Checked {
  ws: string
  product: string
  file: string
  valid: boolean
  saved: boolean
  problems: Problem[]
  pipeline: Pipeline | null
}

const q = (o: Record<string, string>) => new URLSearchParams(o).toString()

export const usePipelines = (ws: string) => usePoll<PipelinesFeed>(`/api/v2/pipelines?${q({ ws })}`)
export const usePipelineFile = (ws: string | null, product: string | null) =>
  usePoll<PipelineFile>(ws && product ? `/api/v2/pipeline?${q({ ws, product })}` : null)

// A feed of another shape (an old server, a wrong answer) reads as nothing.
export const productsOf = (feed: PipelinesFeed | null): RunsProduct[] =>
  Array.isArray(feed?.products) ? feed.products.filter((p) => typeof p?.name === "string" && typeof p?.ws === "string" && "pipeline" in p && "state" in p) : []
export const isFile = (f: PipelineFile | null): f is PipelineFile =>
  !!f && typeof f.product === "string" && Array.isArray(f.problems) && (f.text === null || typeof f.text === "string")

// `<ws>/<product>`, the pipeline's place in the page's address
export const pipelineKey = (p: { ws: string; name: string }) => `${p.ws}/${p.name}`
export function parsePipelineKey(key: string | null) {
  const m = /^([^/]+)\/([^/]+)$/.exec(key ?? "")
  return m ? { ws: m[1], name: m[2] } : null
}

// The line validate gives a problem at, when it gives one: yq's own words
// for YAML that cannot be read ("line 5").
export const lineOf = (p: Problem) => {
  const m = /\bline (\d+)\b/.exec(p.reason)
  return m ? Number(m[1]) : null
}

export type DraftAnswer = { ok: true; checked: Checked } | { ok: false; status: number; text: string; checked?: Checked }

// A draft through cel: checked (writes nothing) or saved (the owner's, which cel checks again and refuses for an agent). Sent as it is,
// so a press holds its controls until the answer.
export const sendDraftRequest = (what: "check" | "save", ws: string, product: string, text: string): Promise<Sent> =>
  sendControl(`/api/v2/pipeline/${what}`, JSON.stringify({ ws, product, text }))

// cel's answer to a draft: the checked file, or its refusal in its words.
export function draftOf(sent: Sent): DraftAnswer {
  const json = (() => {
    try {
      return JSON.parse(sent.text) as Checked
    } catch {
      return null
    }
  })()
  if (sent.ok && json) return { ok: true, checked: json }
  if (!sent.unknown && json) return { ok: false, status: sent.status, text: "", checked: json }
  return { ok: false, status: sent.status, text: sent.text || noWords(sent) }
}

// The background check of an edit: no press waits on it, so a request that fails is said as a refusal.
export async function sendDraft(what: "check" | "save", ws: string, product: string, text: string): Promise<DraftAnswer> {
  try {
    return draftOf(await sendDraftRequest(what, ws, product, text))
  } catch (error) {
    return { ok: false, status: 0, text: error instanceof Error ? error.message : String(error) }
  }
}

// What a start that gave no answer says. cel may have started the run, so the ask is not sent again until Runs shows it.
export const NOT_SURE_STARTED = "Not sure it started: cel did not answer. Look at the run list on Runs before you send the ask again."

// A run the owner's ask started: its id and the step it is at.
export interface Started {
  ws: string
  product: string
  id: string
  at: string | null
}

export type StartAnswer = { ok: true; run: Started } | { ok: false; text: string }

// The owner's ask made a run of the product's pipeline: the server runs `cel
// pipeline run start`, which refuses an agent and a pipeline whose start
// does not name owner. The run, or cel's refusal in its words.
export async function startRun(ws: string, product: string, request: string): Promise<StartAnswer> {
  try {
    const sent = await sendControl("/api/v2/pipeline/start", JSON.stringify({ ws, product, request }))
    if (!sent.ok) return { ok: false, text: sent.unknown ? NOT_SURE_STARTED : sent.text || noWords(sent) }
    try {
      const run = JSON.parse(sent.text) as Started
      if (typeof run?.id === "string") return { ok: true, run }
    } catch {
      // answered below
    }
    return { ok: false, text: "the dashboard server did not say which run it started" }
  } catch (error) {
    return { ok: false, text: error instanceof Error ? error.message : String(error) }
  }
}
