import { cleanup, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { createAgent } from "@ui-sdk/react/agent"
import { beforeEach, expect, test, vi } from "vitest"
import { parseDocument } from "yaml"
import { App } from "../App"
import { NO_ANSWER } from "../press"
import { addRule, addStep, draw, removeStep, setRule, setUnmatched } from "../pipelineDraft"
import type { Checked, PipelineFile, PipelinesFeed } from "../pipelines"
import type { SharedFeed } from "../runs"
import { EXAMPLE_TEXT, PIPELINE_TEXT, checked, examplePipeline, home, pipeline, pipelineFile, pipelinesFeed, shellFeed, sharedAgent, sharedFeed } from "./fixture"

const agent = createAgent({ allow: (step) => !step.confirm })

const FILE = "/ws/alpha/.cel/pipelines/widget.yaml"
const UNKNOWN = { field: "steps.land.colour", reason: 'unknown key "colour" - did you mean run?; the keys here are id, kind, name, about, takes, next, run' }
const UNREAD = { field: "(file)", reason: `is not YAML that can be read: yaml: line 2: did not find expected node content in "${FILE}"` }
const MAYBE = { field: "steps.review.next[0].if", reason: "\"maybe\" is not one of verdict's choices (approved, changes)" }
const BUDGET = { field: "limits.budget_usd", reason: "missing: every run needs a budget in US dollars; reaching it parks the run as a decision card" }

let feed: PipelinesFeed = pipelinesFeed()
let files: Record<string, PipelineFile> = {}
let saveReply: { status: number; body: string; headers?: Record<string, string> } | null = null
// a pipeline file read held until the test lets it go: a slow load, forced (a loaded box makes one by itself)
let fileHeld: Promise<void> | null = null
// a held answer: while `gate` is set a POST waits for it; `failing` makes cel give no answer at all
let gate: Promise<void> | null = null
let failing = false
let shared: SharedFeed | Error = sharedFeed()
const asked: string[] = []
const posted: { url: string; body: { ws: string; product: string; text: string }; csrf: string | null }[] = []

// A checked step's unmatched target takes precedence over the draft on the
// canvas. Return the submitted targets, not the example's original ones.
const checkedExample = (text: string) => {
  const example = examplePipeline()
  const steps: { id: string; unmatched?: string }[] = parseDocument(text).toJS().steps
  for (const step of example.steps) {
    const draft = steps.find((s) => s.id === step.id)
    if (draft) step.unmatched = draft.unmatched === "ask" ? "ask" : "park"
  }
  return example
}

// cel's word on a draft, as the server would pass it on: an unknown key, YAML
// that does not read, a rule's condition its step cannot meet (with a missing
// budget), or valid
const judge = (text: string): Checked =>
  text.includes("colour")
    ? checked({ valid: false, problems: [UNKNOWN], pipeline: null })
    : text.includes("steps: [")
      ? checked({ valid: false, problems: [UNREAD], pipeline: null })
      : text.includes("verdict=maybe")
        ? checked({ valid: false, problems: [MAYBE, BUDGET], pipeline: null })
        : checked({ pipeline: text.includes("id: qa") ? checkedExample(text) : pipeline({ about: "draft" }) })

beforeEach(() => {
  feed = pipelinesFeed()
  files = {
    "alpha/widget": pipelineFile(),
    "beta/gadget": pipelineFile({
      ws: "beta", product: "gadget", file: "/ws/beta/.cel/pipelines/gadget.yaml", text: null, valid: false, pipeline: null,
      problems: [{ field: "(file)", reason: "does not exist: a product without a pipeline file has no pipeline" }],
      example: { text: "# <plane workspace>/.cel/pipelines/celestial.yaml\npipeline: celestial\nversion: 1\n", pipeline: pipeline({ product: "celestial" }) },
    }),
  }
  saveReply = null
  fileHeld = null
  shared = sharedFeed()
  asked.length = 0
  posted.length = 0
  gate = null
  failing = false
  const token = document.querySelector('meta[name="cel-csrf-token"]') ?? Object.assign(document.createElement("meta"), { name: "cel-csrf-token" })
  token.setAttribute("content", "test-token")
  document.head.append(token)
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      if (String(url).startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (init?.method === "POST") {
        const body = JSON.parse(String(init.body))
        posted.push({ url, body, csrf: new Headers(init.headers).get("x-cel-csrf") })
        if (gate) await gate
        if (failing) throw new TypeError("Failed to fetch")
        const c = judge(body.text)
        if (url === "/api/v2/pipeline/save") {
          if (saveReply) return new Response(saveReply.body, { status: saveReply.status, headers: saveReply.headers })
          return Response.json({ ...c, saved: c.valid }, { status: c.valid ? 200 : 409 })
        }
        return Response.json(c, { status: c.valid ? 200 : 409 })
      }
      asked.push(url)
      if (url.startsWith("/api/v2/pipelines?")) return Response.json(feed)
      if (url.startsWith("/api/v2/pipeline?")) {
        if (fileHeld) await fileHeld
        const p = new URLSearchParams(url.split("?")[1])
        const f = files[`${p.get("ws")}/${p.get("product")}`]
        return f ? Response.json(f) : new Response("unknown workspace", { status: 400 })
      }
      if (url === "/api/v2/shared") {
        if (shared instanceof Error) throw shared
        return Response.json(shared)
      }
      return Response.json(home())
    })
  )
})

const open = async (path = "/product?product=alpha%2Fwidget&tab=pipeline") => {
  history.replaceState(null, "", path)
  render(<App />)
  return screen.findByRole("listbox", { name: /^Steps of / })
}
const saves = () => posted.filter((p) => p.url === "/api/v2/pipeline/save")
const yaml = () => screen.getByRole("textbox", { name: /pipeline file \(YAML\)/ })

test("a product's steps show kind, lifespan, owner and where they run; the selected step's typed handover; run-wide limits", async () => {
  const list = await open()
  expect(asked).toContain("/api/v2/pipelines?ws=all")
  expect(asked).toContain("/api/v2/pipeline?ws=alpha&product=widget")
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent(/^widget$/)
  expect(within(list).getAllByRole("option").map((o) => o.textContent)).toEqual([
    "1. Intakeagentlong-livedwidget product agent · where its agent lives",
    "2. Implementagentshort-livedone-time agent · sandbox · daytona · code imagemax 3 rounds",
    "3. Reviewagentlong-livedreviewer, a recurring job · where its agent lives",
    "4. Risk checkpointdecisionrulescheckpoint rules r1 · record-only · host",
    "5. Landscriptcommandcel pr land {pr} · host",
  ])
  expect(screen.getByText("Showing the saved file.")).toBeInTheDocument()
  const user = userEvent.setup()
  await user.click(within(list).getByRole("option", { name: /Implement/ }))
  const step = screen.getByRole("region", { name: "Implement" })
  expect(step).toHaveTextContent("A short-lived agent builds the change.")
  expect(step).toHaveTextContent("Lifespanone-time")
  expect(step).toHaveTextContent("Runs onsandbox · daytona · code image")
  expect(step).toHaveTextContent("Ownerone-time agent")
  expect(step).toHaveTextContent("Profileopus-pi")
  expect(step).toHaveTextContent("Budget for this step$2.50")
  expect(step).toHaveTextContent("Timeout2 h a round")
  expect([...within(step).getByRole("list", { name: "implement takes" }).querySelectorAll("li")].map((li) => li.textContent)).toEqual([
    "acceptance_criteria criterion[]",
    "task text",
  ])
  expect([...within(step).getByRole("list", { name: "implement returns" }).querySelectorAll("li")].map((li) => li.textContent)).toEqual([
    "head sha",
    "pr pr",
    "summary text",
  ])
  expect(step).toHaveTextContent("it parks and hands to the product agent")
  const limits = screen.getByRole("region", { name: "Run-wide limits" })
  expect(limits).toHaveTextContent("Budget per run$6.00Parks the run as a decision card when reached")
  expect(limits).toHaveTextContent("Active time3 h")
  expect(limits).toHaveTextContent("Back-edges3 roundsreview → implement")
  await user.click(within(list).getByRole("option", { name: /Review/ }))
  expect(screen.getByRole("region", { name: "Review" })).toHaveTextContent("next[0]: if verdict=changes, to implement - goes back")
})

test("recurring jobs: each job's trigger, where it runs, profile and budget", async () => {
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("tab", { name: "Recurring jobs" }))
  const rows = within(screen.getByRole("table", { name: "Recurring jobs" })).getAllByRole("row").slice(1)
  expect(rows.map((r) => [...r.querySelectorAll("th, td")].map((c) => c.textContent))).toEqual([
    ["reviewerReviews each widget PR at its exact head.", "each new head of each open PR", "host", "its role's, from workspace.yaml", "-"],
    ["nightly-qa", "on a schedule (cron 0 2 * * *)", "sandbox · daytona · platform image", "sonnet", "$1.00"],
  ])
})

test("a step a shared agent owns is named as the box declares it - a shared reviewer or QA agent - never a recurring job", async () => {
  shared = sharedFeed({ agents: [sharedAgent(), sharedAgent({ name: "qa", kind: "qa", focus: "browser" })] })
  const base = pipeline()
  const steps = base.steps.map((s) =>
    s.id === "review" ? { ...s, owner: "shared:reviewer" } : s.id === "implement" ? { ...s, lifespan: "long-lived" as const, owner: "shared:qa", profile: null } : s
  )
  files["alpha/widget"] = pipelineFile({ pipeline: { ...base, steps, recurring: [] } })
  const list = await open()
  await waitFor(() => expect(within(list).getByRole("option", { name: /Review/ })).toHaveTextContent("shared:reviewer, a shared reviewer · where its agent lives"))
  expect(within(list).getByRole("option", { name: /Implement/ })).toHaveTextContent("shared:qa, a shared QA agent · where its agent lives")
  expect(list).not.toHaveTextContent(/recurring job/)
  const user = userEvent.setup()
  await user.click(within(list).getByRole("option", { name: /Review/ }))
  expect(screen.getByRole("region", { name: "Review" })).toHaveTextContent("Ownershared:reviewer, a shared reviewer")
  // a name the box no longer declares (qa is still read), and a list that
  // could not be read
  cleanup()
  shared = sharedFeed({ agents: [sharedAgent({ name: "qa", kind: "qa", focus: "browser" })] })
  const undeclared = await open()
  await waitFor(() => expect(within(undeclared).getByRole("option", { name: /Implement/ })).toHaveTextContent("shared:qa, a shared QA agent"))
  expect(within(undeclared).getByRole("option", { name: /Review/ })).toHaveTextContent("shared:reviewer, a shared agent · where its agent lives")
  cleanup()
  asked.length = 0
  shared = new Error("connection refused")
  const unread = await open()
  await waitFor(() => expect(asked).toContain("/api/v2/shared"))
  expect(within(unread).getByRole("option", { name: /Review/ })).toHaveTextContent("shared:reviewer, a shared agent · where its agent lives")
  expect(unread).not.toHaveTextContent(/recurring job/)
})

test("the keyboard walks the steps with arrow keys, the details follow, and the views move with arrows", async () => {
  const user = userEvent.setup()
  await open()
  screen.getByRole("option", { name: /Intake/ }).focus()
  await user.keyboard("{ArrowDown}")
  expect(screen.getByRole("option", { name: /Implement/ })).toHaveFocus()
  expect(screen.getByRole("option", { name: /Implement/ })).toHaveAttribute("aria-selected", "true")
  expect(screen.getByRole("region", { name: "Implement" })).toBeInTheDocument()
  await user.keyboard("{End}")
  expect(screen.getByRole("region", { name: "Land" })).toHaveTextContent("Runs onhost")
  screen.getByRole("tab", { name: "Steps" }).focus()
  await user.keyboard("{ArrowRight}{ArrowRight}")
  expect(screen.getByRole("tab", { name: "YAML" })).toHaveFocus()
  expect(screen.getByRole("tab", { name: "YAML" })).toHaveAttribute("aria-selected", "true")
  expect(yaml()).toHaveValue(PIPELINE_TEXT)
  await user.tab()
  expect(yaml()).toHaveFocus()
})

test("Steps says when the saved file it shows is not valid, and where its problems are; a valid one has no such line", async () => {
  files["alpha/widget"] = pipelineFile({ valid: false, problems: [MAYBE, BUDGET] })
  history.replaceState(null, "", "/pipelines")
  const { unmount } = render(<App />)
  expect(await screen.findByText(/^Showing the saved file\. It is not valid \(2 problems\)/)).toHaveTextContent("The problems are listed in YAML and Canvas.")
  unmount()
  files["alpha/widget"] = pipelineFile()
  render(<App />)
  expect(await screen.findByText("Showing the saved file.")).toBeInTheDocument()
  expect(screen.queryByText(/It is not valid/)).toBeNull()
})

test("while an invalid draft is open over an invalid saved file, Steps names no count and no list: YAML and Canvas hold the draft's problems", async () => {
  files["alpha/widget"] = pipelineFile({ valid: false, problems: [MAYBE, BUDGET] })
  history.replaceState(null, "", "/pipelines")
  render(<App />)
  const user = userEvent.setup()
  await user.click(await screen.findByRole("tab", { name: "YAML" }))
  await user.type(yaml(), "colour: red")
  await screen.findByRole("region", { name: /is not valid - 1 problem/ }, { timeout: 3000 })
  await user.click(screen.getByRole("tab", { name: "Steps" }))
  expect(await screen.findByText(/^Showing the saved file/)).toHaveTextContent(/^Showing the saved file\. It is not valid\.$/)
})

test("an edit is checked by cel: its problems show in validate's words, at their line, and Save waits until it is valid", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("tab", { name: "YAML" }))
  await user.type(yaml(), "    colour: blue")
  const problems = await screen.findByRole("region", { name: /is not valid - 1 problem/ }, { timeout: 3000 })
  expect(within(problems).getByRole("listitem")).toHaveTextContent(`${UNKNOWN.field}: ${UNKNOWN.reason}`)
  expect(posted.at(-1)).toEqual({ url: "/api/v2/pipeline/check", body: { ws: "alpha", product: "widget", text: `${PIPELINE_TEXT}    colour: blue` }, csrf: "test-token" })
  const save = screen.getByRole("button", { name: "Save" })
  expect(save).toHaveAttribute("aria-disabled", "true")
  expect(screen.getByText("Save waits until the draft is valid.")).toBeInTheDocument()
  await user.click(save)
  expect(saves()).toEqual([])

  await user.clear(yaml())
  await user.type(yaml(), "pipeline: widget\nsteps: [[")
  await waitFor(() => expect(screen.getByRole("region", { name: /is not valid - 1 problem/ })).toHaveTextContent("line 2"), { timeout: 3000 })
  const unread = screen.getByRole("region", { name: /is not valid - 1 problem/ })
  expect(within(unread).getByRole("listitem")).toHaveTextContent(`line 2 ${UNREAD.field}: ${UNREAD.reason}`)
  expect(document.querySelector(".pipe-gutter [data-bad]")).toHaveTextContent("2")
  expect(saves()).toEqual([])
})

test("a valid edit is saved through cel and the screen shows what was saved; Validate says what cel says", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("tab", { name: "YAML" }))
  await user.type(yaml(), "# a note")
  const save = screen.getByRole("button", { name: "Save" })
  await waitFor(() => expect(save).not.toHaveAttribute("aria-disabled"), { timeout: 3000 })
  await user.click(screen.getByRole("button", { name: "Validate" }))
  expect(await screen.findByText("Valid: 5 steps, the same check save makes.")).toBeInTheDocument()
  await user.click(save)
  expect(await screen.findByText(`Saved ${FILE}.`)).toBeInTheDocument()
  expect(saves()).toEqual([{ url: "/api/v2/pipeline/save", body: { ws: "alpha", product: "widget", text: `${PIPELINE_TEXT}# a note` }, csrf: "test-token" }])
  expect(yaml()).toHaveValue(`${PIPELINE_TEXT}# a note`)
  expect(save).toHaveAttribute("aria-disabled", "true")
  expect(screen.getByText("Nothing to save: the editor holds the saved file.")).toBeInTheDocument()
})

test("Validate says it is asking cel at once, holds Validate and Save until cel answers, and a second press sends nothing", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  await open()
  await user.click(screen.getByRole("tab", { name: "YAML" }))
  await user.type(yaml(), "# a note")
  await waitFor(() => expect(screen.getByRole("button", { name: "Save" })).not.toHaveAttribute("aria-disabled"), { timeout: 3000 })
  gate = promise
  const checks = () => posted.filter((p) => p.url === "/api/v2/pipeline/check").length
  const before = checks()
  const validate = screen.getByRole("button", { name: "Validate" })
  await user.click(validate)
  expect(screen.getByText("Asking cel to check the draft.")).toBeInTheDocument()
  expect(validate).toHaveAttribute("aria-disabled", "true")
  expect(screen.getByRole("button", { name: "Save" })).toHaveAttribute("aria-disabled", "true")
  await user.click(validate)
  resolve()
  expect(await screen.findByText("Valid: 5 steps, the same check save makes.")).toBeInTheDocument()
  expect(screen.queryByText("Asking cel to check the draft.")).toBeNull()
  expect(checks()).toBe(before + 1)
})

test("a save cel refuses shows cel's reason, is not a not-sure, and Save works again", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("tab", { name: "YAML" }))
  await user.type(yaml(), "# a note")
  const save = screen.getByRole("button", { name: "Save" })
  await waitFor(() => expect(save).not.toHaveAttribute("aria-disabled"), { timeout: 3000 })
  saveReply = { status: 502, body: "cel pipeline save: the file is locked by its owner", headers: { "x-cel-outcome": "refused" } }
  await user.click(save)
  await waitFor(() => expect(document.body).toHaveTextContent("cel pipeline save: the file is locked by its owner"))
  expect(screen.queryByText(NO_ANSWER)).toBeNull()
  expect(screen.getByRole("button", { name: "Save" })).not.toHaveAttribute("aria-disabled")
})

test("Save says it is saving the file at once, and when cel gives no answer it says so and keeps the draft", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  await open()
  await user.click(screen.getByRole("tab", { name: "YAML" }))
  await user.type(yaml(), "# a note")
  const save = screen.getByRole("button", { name: "Save" })
  await waitFor(() => expect(save).not.toHaveAttribute("aria-disabled"), { timeout: 3000 })
  gate = promise
  failing = true
  await user.click(save)
  expect(screen.getByText(`Saving ${FILE}.`)).toBeInTheDocument()
  expect(save).toHaveAttribute("aria-disabled", "true")
  resolve()
  expect(await screen.findByText(NO_ANSWER)).toBeInTheDocument()
  expect(yaml()).toHaveValue(`${PIPELINE_TEXT}# a note`)
  expect(screen.getByRole("button", { name: "Save" })).not.toHaveAttribute("aria-disabled")
})

test("Start from the example says at once that a draft has started", async () => {
  const user = userEvent.setup()
  await open("/product?product=beta%2Fgadget&tab=pipeline")
  await user.click(screen.getByRole("tab", { name: "YAML" }))
  await user.click(screen.getByRole("button", { name: "Start from the example" }))
  expect(screen.getByText("Started a draft from the example.")).toBeInTheDocument()
  expect(yaml()).toHaveValue("# <plane workspace>/.cel/pipelines/celestial.yaml\npipeline: gadget\nversion: 1\n")
})

test("a save the server refuses says why and keeps the draft", async () => {
  saveReply = { status: 403, body: "cel pipeline save: widget's pipeline is the owner's to save, and this is an agent (widget-orch) - nothing written" }
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("tab", { name: "YAML" }))
  await user.type(yaml(), "# a note")
  const save = screen.getByRole("button", { name: "Save" })
  await waitFor(() => expect(save).not.toHaveAttribute("aria-disabled"), { timeout: 3000 })
  await user.click(save)
  expect(await screen.findByText(`Not saved: ${saveReply.body}`)).toBeInTheDocument()
  expect(yaml()).toHaveValue(`${PIPELINE_TEXT}# a note`)
})

test("a product with no file shows Celestial's documented example and how to start one", async () => {
  const user = userEvent.setup()
  await open("/product?product=beta%2Fgadget&tab=pipeline")
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent(/^gadget$/)
  const empty = screen.getByRole("region", { name: "gadget has no pipeline file yet" })
  expect(empty).toHaveTextContent("Celestial's own pipeline, the example in docs/pipelines.md")
  expect(empty).toHaveTextContent("press Start from the example")
  expect(empty).toHaveTextContent("Or write /ws/beta/.cel/pipelines/gadget.yaml yourself and check it with cel pipeline validate gadget.")
  expect(screen.getByText("Showing Celestial's own pipeline, the documented example.")).toBeInTheDocument()
  expect(screen.getAllByRole("option")).toHaveLength(5)
  await user.click(screen.getByRole("tab", { name: "YAML" }))
  expect(yaml()).toHaveValue("")
  await user.click(screen.getByRole("button", { name: "Start from the example" }))
  expect(yaml()).toHaveValue("# <plane workspace>/.cel/pipelines/celestial.yaml\npipeline: gadget\nversion: 1\n")
  await waitFor(() => expect(posted.at(-1)?.body.product).toBe("gadget"), { timeout: 3000 })
})

test("an agent finds every control by name, reads the steps and edits the draft, and is refused the save", async () => {
  await open()
  const components = agent.snapshot().filter((entry) => !entry.offPage && entry.component !== "more" && entry.component !== "closed")
  for (const entry of components) expect(entry.label, `${entry.component} ${entry.ref} has no name`).toBeTruthy()
  const labels = components.map((entry) => entry.label)
  for (const label of ["Validate", "Save", "Pipeline views", "Steps of widget's pipeline"]) {
    expect(labels, `${label} is missing from the snapshot`).toContain(label)
  }
  let result = await agent.act({ steps: [{ ref: "Steps of widget's pipeline", action: "setValue", args: ["checkpoint"] }] })
  expect(result.ok, result.error?.message).toBe(true)
  expect(screen.getByRole("region", { name: "Risk checkpoint" })).toHaveTextContent("Ownercheckpoint rules r1 · record-only")
  result = await agent.act({ steps: [{ ref: "Pipeline views", action: "setValue", args: ["yaml"] }] })
  expect(result.ok, result.error?.message).toBe(true)
  result = await agent.act({ steps: [{ ref: "widget's pipeline file (YAML)", action: "setValue", args: [`${PIPELINE_TEXT}# from an agent`] }] })
  expect(result.ok, result.error?.message).toBe(true)
  await waitFor(() => expect(screen.getByRole("button", { name: "Save" })).not.toHaveAttribute("aria-disabled"), { timeout: 3000 })
  result = await agent.act({ steps: [{ ref: "Save", action: "press" }] })
  expect(result.ok).toBe(false)
  expect(saves()).toEqual([])
})

const WIDGET = EXAMPLE_TEXT.replace(/^pipeline: celestial$/m, "pipeline: widget")
const exampleFile = () => pipelineFile({ text: WIDGET, pipeline: examplePipeline() })
const openCanvas = async (path = "/product?product=alpha%2Fwidget&tab=pipeline") => {
  const user = userEvent.setup()
  await open(path)
  await user.click(screen.getByRole("tab", { name: "Canvas" }))
  const canvas = screen.getByRole("group", { name: /^Canvas of / })
  return { user, canvas, item: (name: string | RegExp) => within(screen.getByRole("group", { name: /^Canvas of / })).getByRole("button", { name }) }
}
const yamlNow = async (user: ReturnType<typeof userEvent.setup>) => {
  await user.click(screen.getByRole("tab", { name: "YAML" }))
  const t = (yaml() as HTMLTextAreaElement).value
  await user.click(screen.getByRole("tab", { name: "Canvas" }))
  return t
}
const status = () => document.querySelector(".notice[role=status]")!

test("the canvas draws the documented example: each step with its kind and where it runs, each rule labelled, the back-edges with their limit, ask park and done once, and the file's own moves", async () => {
  files["beta/gadget"] = { ...files["beta/gadget"], example: { text: EXAMPLE_TEXT, pipeline: examplePipeline() } }
  const { canvas, item } = await openCanvas("/product?product=beta%2Fgadget&tab=pipeline")
  expect(canvas).toHaveAccessibleName("Canvas of gadget's pipeline")
  const names = within(canvas).getAllByRole("button").map((b) => b.getAttribute("aria-label"))
  expect(names.filter((n) => n?.startsWith("Step "))).toEqual([
    "Step 1, Intake (intake): agent, runs where its agent lives",
    "Step 2, Implement (implement): agent, runs sandbox · daytona · code image",
    "Step 3, Review (review): agent, runs where its agent lives",
    "Step 4, QA (qa): agent, runs sandbox · daytona · platform image",
    "Step 5, Risk checkpoint (checkpoint): decision, runs host, in the steward",
    "Step 6, Land (land): script, runs on the host",
  ])
  expect(names.filter((n) => n?.startsWith("End: "))).toEqual(["End: ask, a decision card for you", "End: park, parked with the product agent", "End: done, the run ends"])
  expect(names.filter((n) => n?.startsWith("From ") && !/otherwise|fails/.test(n))).toEqual([
    "From Review, if verdict=changes, to Implement; goes back at most 3 times (implement's max_rounds)",
    "From Review, if scope_drift!=none, to ask",
    "From QA, if outcome=fail, to Implement; goes back at most 3 times (implement's max_rounds)",
    "From QA, if outcome=untraceable, to ask",
    "From Risk checkpoint, if call=ask, to ask",
    "From Risk checkpoint, if call=block, to park",
  ])
  const back = item("From Review, if verdict=changes, to Implement; goes back at most 3 times (implement's max_rounds)")
  expect(back).toHaveTextContent("verdict=changes → implementat most 3 · implement's max_rounds")
  expect(back).toHaveAttribute("data-back")
  expect(back).not.toHaveAttribute("data-implicit")
  // the moves the file makes without a rule: on when none matches, the last to done; and each step's unmatched
  expect(item("From Intake, otherwise, to Implement")).toHaveAttribute("data-implicit")
  expect(item("From Land, otherwise, to done")).toHaveTextContent("otherwise → done")
  expect(item("From Intake, when it fails or returns nothing, to ask")).toHaveTextContent("fails or returns nothing → ask")
  expect(item("From QA, when it fails or returns nothing, to park")).toHaveAttribute("data-implicit")
  expect(names).toHaveLength(6 + 3 + 6 + 6 + 6)
  expect(within(canvas).queryAllByRole("button").filter((b) => b.hasAttribute("data-invalid"))).toEqual([])
  // the example is drawn as it is, not as gadget's missing file
  expect(screen.queryByRole("region", { name: /is not valid/ })).toBeNull()
})

test("canvas edits rewrite the same YAML the YAML tab shows, comments and flow style kept; cel's problems land on the rule and the step they name, the rest under the canvas", async () => {
  files["alpha/widget"] = exampleFile()
  const { user, item } = await openCanvas()
  await user.click(item(/^From Review, if verdict=changes/))
  const dialog = screen.getByRole("dialog", { name: "A rule of Review, to implement" })
  const cond = within(dialog).getByRole("textbox", { name: "Condition" })
  await user.clear(cond)
  await user.type(cond, "verdict=maybe")
  await user.click(within(dialog).getByRole("button", { name: "Apply" }))
  const want = WIDGET.replace("- { if: verdict=changes, to: implement }", "- { if: verdict=maybe, to: implement }")
  expect(want).not.toBe(WIDGET)
  expect(screen.getByText("Changed review's rule: if verdict=maybe, to implement.")).toBeInTheDocument()
  // cel's answer: the rule it names is marked, with its words; the budget names neither
  const rule = await waitFor(() => {
    const b = item(/^From Review, if verdict=maybe/)
    expect(b).toHaveAttribute("data-invalid")
    return b
  }, { timeout: 3000 })
  expect(rule).toHaveAccessibleDescription(`Problem: ${MAYBE.field}: ${MAYBE.reason}`)
  expect(item(/^Step 3, Review/)).not.toHaveAttribute("data-invalid")
  const listed = screen.getByRole("region", { name: /is not valid - 2 problems, 1 of them on the canvas/ })
  expect(within(listed).getAllByRole("listitem").map((l) => l.textContent)).toEqual([` ${BUDGET.field}: ${BUDGET.reason}`])
  expect(await yamlNow(user)).toBe(want)
  expect(posted.at(-1)?.body.text).toBe(want)
  // a problem that names a step marks the step
  await user.click(screen.getByRole("tab", { name: "YAML" }))
  await user.clear(yaml())
  await user.click(yaml())
  await user.paste(WIDGET.replace("    run: cel pr land {pr}\n", "    run: cel pr land {pr}\n    colour: blue\n"))
  await user.click(screen.getByRole("tab", { name: "Canvas" }))
  await waitFor(() => expect(within(screen.getByRole("group", { name: /^Canvas of / })).getByRole("button", { name: /^Step 6, Land/ })).toHaveAttribute("data-invalid"), { timeout: 3000 })
  expect(screen.getByRole("button", { name: /^Step 6, Land/ })).toHaveAccessibleDescription(`Problem: ${UNKNOWN.field}: ${UNKNOWN.reason}`)
  expect(screen.getByRole("region", { name: /is not valid - 1 problem, each on the canvas/ })).toBeInTheDocument()
})

test("add, connect, unmatched and remove from the canvas each change the YAML as written; a removed step takes the rules that went to it", async () => {
  files["alpha/widget"] = exampleFile()
  const { user, item } = await openCanvas()
  // add a step after review
  await user.click(item(/^Step 3, Review/))
  await user.click(within(screen.getByRole("dialog", { name: "Step Review" })).getByRole("button", { name: "Close" }))
  await user.click(screen.getByRole("button", { name: "Add step" }))
  let dialog = screen.getByRole("dialog", { name: "Add a step" })
  await user.type(within(dialog).getByRole("textbox", { name: "New step's id" }), "lint")
  await user.click(within(dialog).getByRole("combobox", { name: "New step's kind" }))
  await user.click(await screen.findByRole("option", { name: /^script/ }))
  await user.type(within(dialog).getByRole("textbox", { name: "Command it runs" }), "make lint")
  await user.click(within(dialog).getByRole("button", { name: "Add to the draft" }))
  let want = WIDGET.replace("\n  - id: qa\n", "\n  - id: lint\n    kind: script\n    run: make lint\n\n  - id: qa\n")
  expect(screen.getByText("Added step lint after review.")).toBeInTheDocument()
  expect(await yamlNow(user)).toBe(want)
  // connect land to done when it is told to stop
  await user.click(screen.getByRole("button", { name: "Connect" }))
  dialog = screen.getByRole("dialog", { name: "Connect: a new rule" })
  await user.click(within(dialog).getByRole("combobox", { name: "Rule from" }))
  await user.click(await screen.findByRole("option", { name: "checkpoint" }))
  await user.click(within(dialog).getByRole("combobox", { name: "Rule goes to" }))
  await user.click(await screen.findByRole("option", { name: /^done/ }))
  await user.type(within(dialog).getByRole("textbox", { name: "Condition" }), "call=land")
  await user.click(within(dialog).getByRole("button", { name: "Add the rule" }))
  want = want.replace("      - { if: call=block, to: park }\n", "      - { if: call=block, to: park }\n      - { if: call=land, to: done }\n")
  expect(await yamlNow(user)).toBe(want)
  // intake's unmatched from ask to park
  await user.click(item(/^From Intake, when it fails/))
  dialog = screen.getByRole("dialog", { name: "Step Intake" })
  await user.click(within(dialog).getByRole("combobox", { name: "When it fails or returns nothing" }))
  await user.click(await screen.findByRole("option", { name: /^park/ }))
  await user.click(within(screen.getByRole("dialog", { name: "Step Intake" })).getByRole("button", { name: "Close" }))
  want = want.replace("    unmatched: ask\n", "    unmatched: park\n")
  expect(await yamlNow(user)).toBe(want)
  // Force the check to win the race, as it can on a loaded box. The canvas
  // must still show park once it uses cel's read instead of the raw YAML.
  await user.click(screen.getByRole("button", { name: "Validate" }))
  await screen.findByText(/^Valid: .*the same check save makes\./)
  expect(item("From Intake, when it fails or returns nothing, to park")).toBeInTheDocument()
  // remove a rule, then a step two rules went to
  await user.click(item(/^From Review, if scope_drift/))
  await user.click(within(screen.getByRole("dialog", { name: "A rule of Review, to ask" })).getByRole("button", { name: "Remove this rule" }))
  want = want.replace("      - { if: scope_drift!=none, to: ask }\n", "")
  expect(await yamlNow(user)).toBe(want)
  await user.click(item(/^Step 2, Implement/))
  await user.click(within(screen.getByRole("dialog", { name: "Step Implement" })).getByRole("button", { name: "Remove this step" }))
  expect(screen.getByText("Removed step implement and 2 rules that went to it.")).toBeInTheDocument()
  // implement's lines go, with review's last rule (and so its next:) and qa's rule back to it; every comment stays
  want = want.slice(0, want.indexOf("  - id: implement\n")) + want.slice(want.indexOf("  - id: review\n"))
  want = want.replace("    next:\n      - { if: verdict=changes, to: implement }\n", "").replace("      - { if: outcome=fail, to: implement }\n", "")
  expect(await yamlNow(user)).toBe(want)
  expect(want).toContain("    next:            # these apply once the checkpoint is live; a record-only call changes nothing\n")
  expect(want).toContain("    # cel pr land writes no fields: land hands over none\n")
})

test("Save from a canvas edit is the same save through cel; nothing saves while the edit is unchecked", async () => {
  files["alpha/widget"] = exampleFile()
  const { user, item } = await openCanvas()
  await user.click(item(/^From Land, when it fails/))
  await user.click(within(screen.getByRole("dialog", { name: "Step Land" })).getByRole("combobox", { name: "When it fails or returns nothing" }))
  await user.click(await screen.findByRole("option", { name: /^ask/ }))
  await user.click(within(screen.getByRole("dialog", { name: "Step Land" })).getByRole("button", { name: "Close" }))
  const want = WIDGET.replace("    # cel pr land writes no fields: land hands over none\n", "    # cel pr land writes no fields: land hands over none\n    unmatched: ask\n")
  expect(saves()).toEqual([])
  const save = screen.getByRole("button", { name: "Save" })
  await waitFor(() => expect(save).not.toHaveAttribute("aria-disabled"), { timeout: 3000 })
  await user.click(save)
  expect(await screen.findByText(`Saved ${FILE}.`)).toBeInTheDocument()
  expect(saves()).toEqual([{ url: "/api/v2/pipeline/save", body: { ws: "alpha", product: "widget", text: want }, csrf: "test-token" }])
})

test("the keyboard reaches every canvas action: arrows between steps and along their moves, Enter opens, Escape returns, Delete removes with focus kept close", async () => {
  files["alpha/widget"] = exampleFile()
  const { user, item, canvas } = await openCanvas()
  const stops = within(canvas).getAllByRole("button").filter((b) => b.tabIndex === 0)
  expect(stops).toEqual([item(/^Step 1, Intake/)])
  item(/^Step 1, Intake/).focus()
  await user.keyboard("{ArrowDown}{ArrowDown}")
  expect(item(/^Step 3, Review/)).toHaveFocus()
  await user.keyboard("{ArrowRight}")
  expect(item(/^From Review, if verdict=changes/)).toHaveFocus()
  await user.keyboard("{ArrowRight}{ArrowRight}{ArrowRight}{ArrowRight}")
  expect(item("From Review, when it fails or returns nothing, to park")).toHaveFocus()
  await user.keyboard("{ArrowLeft}{ArrowLeft}{ArrowLeft}{ArrowLeft}")
  expect(item(/^Step 3, Review/)).toHaveFocus()
  await user.keyboard("{End}")
  expect(item("End: done, the run ends")).toHaveFocus()
  await user.keyboard("{Home}{ArrowDown}{ArrowDown}{ArrowRight}")
  // Enter opens the rule; Escape closes it and focus is back on the rule
  await user.keyboard("{Enter}")
  const dialog = await screen.findByRole("dialog", { name: "A rule of Review, to implement" })
  expect(within(dialog).getByRole("textbox", { name: "Condition" })).toHaveFocus()
  await user.keyboard("{Escape}")
  await waitFor(() => expect(item(/^From Review, if verdict=changes/)).toHaveFocus())
  // Delete takes the rule out; its place holds the next rule, and focus stays there
  await user.keyboard("{Delete}")
  expect(screen.getByText("Removed review's rule: if verdict=changes, to implement.")).toBeInTheDocument()
  expect(item(/^From Review, if scope_drift!=none/)).toHaveFocus()
  // the file's own moves are not rules: Delete says so and changes nothing
  await user.keyboard("{ArrowRight}{Delete}")
  expect(status()).toHaveTextContent('"Otherwise" is where review goes when no rule matches: it is not a rule, so it cannot be removed.')
  // Delete on a step: it goes, and focus moves to the step after it
  await user.keyboard("{ArrowUp}{ArrowDown}")
  expect(item(/^Step 4, QA/)).toHaveFocus()
  await user.keyboard("{Delete}")
  expect(screen.getByText("Removed step qa; no rule went to it.")).toBeInTheDocument()
  await waitFor(() => expect(item(/^Step 4, Risk checkpoint/)).toHaveFocus())
  // the toolbar: Add step from the keyboard, the new step gets focus once it is in
  await user.keyboard("{Shift>}{Tab}{/Shift}")
  expect(screen.getByRole("button", { name: "Add step" })).toHaveFocus()
  await user.keyboard("{Enter}")
  const add = await screen.findByRole("dialog", { name: "Add a step" })
  expect(within(add).getByRole("textbox", { name: "New step's id" })).toHaveFocus()
  await user.keyboard("notes{Enter}")
  await waitFor(() => expect(item(/^Step 5, notes: agent/)).toHaveFocus())
  // opening a dialog and cancelling it returns to the toolbar button that opened it
  screen.getByRole("button", { name: "Connect" }).focus()
  await user.keyboard("{Enter}")
  const connect = await screen.findByRole("dialog", { name: "Connect: a new rule" })
  await user.click(within(connect).getByRole("button", { name: "Cancel" }))
  await waitFor(() => expect(screen.getByRole("button", { name: "Connect" })).toHaveFocus())
})

test("an agent finds every canvas control by name, opens a rule and edits it, removes a step, and is still refused the save", async () => {
  files["alpha/widget"] = exampleFile()
  await openCanvas()
  const components = agent.snapshot().filter((entry) => !entry.offPage && entry.component !== "more" && entry.component !== "closed")
  for (const entry of components) expect(entry.label, `${entry.component} ${entry.ref} has no name`).toBeTruthy()
  const labels = components.map((entry) => entry.label)
  for (const label of ["Canvas of widget's pipeline", "Canvas actions", "Pipeline views", "Save"]) {
    expect(labels, `${label} is missing from the snapshot`).toContain(label)
  }
  const found = await agent.query({ within: "Canvas of widget's pipeline" })
  if ("error" in found) throw new Error(found.error)
  expect(found[0].items?.map((i) => i.value)).toContain("steps.review.next[0]")
  let result = await agent.act({ steps: [{ ref: "Canvas of widget's pipeline", action: "open", args: ["steps.review.next[0]"] }] })
  expect(result.ok, result.error?.message).toBe(true)
  result = await agent.act({
    steps: [
      { ref: "Condition", action: "setValue", args: ["verdict=changes"] },
      { ref: "Limit", action: "setValue", args: [2] },
      { ref: "Apply", action: "press" },
    ],
  })
  expect(result.ok, result.error?.message).toBe(true)
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
  result = await agent.act({ steps: [{ ref: "Canvas of widget's pipeline", action: "remove", args: ["steps.qa"] }] })
  expect(result.ok, result.error?.message).toBe(true)
  result = await agent.act({ steps: [{ ref: "Canvas of widget's pipeline", action: "open", args: ["steps.nope"] }] })
  expect(result.ok).toBe(false)
  result = await agent.act({
    steps: [
      { ref: "Canvas actions", action: "press", args: ["Add step"] },
      { ref: "New step's id", action: "setValue", args: ["notes"] },
      { ref: "Add to the draft", action: "press" },
    ],
  })
  expect(result.ok, result.error?.message).toBe(true)
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
  result = await agent.act({ steps: [{ ref: "Pipeline views", action: "setValue", args: ["yaml"] }] })
  expect(result.ok, result.error?.message).toBe(true)
  const t = ((await screen.findByRole("textbox", { name: /pipeline file \(YAML\)/ })) as HTMLTextAreaElement).value
  expect(t).toContain("      - { if: verdict=changes, to: implement, limit: 2 }\n")
  expect(t).not.toContain("id: qa")
  expect(t).toContain("  - id: notes\n    kind: agent\n    lifespan: one-time\n")
  await waitFor(() => expect(screen.getByRole("button", { name: "Save" })).not.toHaveAttribute("aria-disabled"), { timeout: 3000 })
  result = await agent.act({ steps: [{ ref: "Save", action: "press" }] })
  expect(result.ok).toBe(false)
  expect(saves()).toEqual([])
})

// THE CANVAS'S EDITS AT THE EDGES OF YAML: each gives a draft that reads, and
// takes or keeps exactly the lines it should
test("a key written with no value gets one: unmatched and a rule's limit become key: value", () => {
  const draft = "steps:\n  - id: a\n    kind: script\n    unmatched:\n    run: x\n    next:\n      - if: ok=1\n        to: done\n        limit:\n"
  expect(setUnmatched(draft, 0, "ask")).toBe(draft.replace("    unmatched:\n", "    unmatched: ask\n"))
  expect(setRule(draft, 0, 0, { if: "ok=1", limit: 2 })).toBe(draft.replace("        limit:\n", "        limit: 2\n"))
})

test("an anchored or tagged step goes whole, its dash line too", () => {
  const draft = "steps:\n  - id: a\n    kind: agent\n    lifespan: one-time\n  - &bb\n    id: b\n    kind: agent\n    lifespan: one-time\n  - !!map\n    id: c\n    kind: agent\n    lifespan: one-time\n"
  expect(removeStep(draft, draw(draft, null), 1).draft).toBe("steps:\n  - id: a\n    kind: agent\n    lifespan: one-time\n  - !!map\n    id: c\n    kind: agent\n    lifespan: one-time\n")
  expect(removeStep(draft, draw(draft, null), 2).draft).toBe("steps:\n  - id: a\n    kind: agent\n    lifespan: one-time\n  - &bb\n    id: b\n    kind: agent\n    lifespan: one-time\n")
})

test("a comment right above a step is that step's: it goes with it, and the next step keeps its own", () => {
  const draft = "steps:\n  # first\n  - id: a\n    kind: agent\n    lifespan: one-time\n\n  # second\n  - id: b\n    kind: agent\n    lifespan: one-time\n"
  expect(removeStep(draft, draw(draft, null), 0).draft).toBe("steps:\n  # second\n  - id: b\n    kind: agent\n    lifespan: one-time\n")
  expect(removeStep(draft, draw(draft, null), 1).draft).toBe("steps:\n  # first\n  - id: a\n    kind: agent\n    lifespan: one-time\n")
  expect(addStep(draft, 1, { id: "n", kind: "agent", run: "" })).toBe(
    "steps:\n  # first\n  - id: a\n    kind: agent\n    lifespan: one-time\n\n  - id: n\n    kind: agent\n    lifespan: one-time\n\n  # second\n  - id: b\n    kind: agent\n    lifespan: one-time\n",
  )
})

test("a draft with CRLF line ends keeps them in every line an edit writes", () => {
  const draft = "steps:\r\n  - id: a\r\n    kind: agent\r\n    lifespan: one-time\r\n"
  const lf = (t: string) => t.replace(/\r\n/g, "\n")
  for (const t of [
    addStep(draft, 1, { id: "b", kind: "script", run: "make" }),
    addRule(draft, 0, { if: "ok=1", to: "done", limit: 3 }),
    setUnmatched(draft, 0, "ask"),
  ]) {
    expect(t.split("\n").slice(0, -1).every((l) => l.endsWith("\r")), JSON.stringify(t)).toBe(true)
    expect(lf(t)).not.toBe(lf(draft))
  }
})

// /pipelines is the product page's Pipeline tab now: its old address goes there, on the first product with a pipeline
// file, or on the product its ?pipeline= names, and the address is replaced so Back does not come back to /pipelines.
test("/pipelines opens the first product's Pipeline tab, and the address moves there", async () => {
  history.replaceState(null, "", "/pipelines")
  render(<App />)
  const list = await screen.findByRole("listbox", { name: /^Steps of / })
  expect(within(list).getAllByRole("option").length).toBeGreaterThan(0)
  expect(location.pathname).toBe("/product")
  expect(location.search).toBe("?product=alpha%2Fwidget&tab=pipeline")
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent(/^widget$/)
})

// THE WAIT IS FOR THE SCREEN'S OWN STATE, not for a clock. While a product's file is being read the tab says so
// ("Reading gadget's pipeline file."); the heading is what it shows once the file has come. The read is held here,
// so the loading state is seen for certain, however fast or slow the box is, and the heading is waited for after
// it ends - findBy's default 1 s was a guess at how long a loaded box takes (it failed once under load).
const TAB_LOADING = "Reading gadget's pipeline file."
const NO_FILE = { name: "gadget has no pipeline file yet" }
const loaded = () => waitFor(() => expect(screen.queryByText(TAB_LOADING)).toBeNull(), { timeout: 15_000 }) // only a hang ends this by its limit

test("/pipelines?pipeline=<ws>/<product> opens that product's Pipeline tab", async () => {
  let release = () => {}
  fileHeld = new Promise<void>((resolve) => (release = resolve))
  history.replaceState(null, "", "/pipelines?pipeline=beta%2Fgadget")
  render(<App />)
  expect(await screen.findByText(TAB_LOADING, {}, { timeout: 15_000 })).toBeInTheDocument()
  expect(screen.queryByRole("heading", NO_FILE)).toBeNull()
  release()
  await loaded()
  expect(await screen.findByRole("heading", NO_FILE, { timeout: 15_000 })).toBeInTheDocument()
  expect(location.search).toBe("?product=beta%2Fgadget&tab=pipeline")
})

test("a slow read of the product's file (here 2.5 s, past findBy's default 1 s) still ends in the same tab", async () => {
  fileHeld = new Promise<void>((resolve) => setTimeout(resolve, 2500))
  history.replaceState(null, "", "/pipelines?pipeline=beta%2Fgadget")
  render(<App />)
  expect(await screen.findByText(TAB_LOADING, {}, { timeout: 15_000 })).toBeInTheDocument()
  await loaded()
  expect(await screen.findByRole("heading", NO_FILE, { timeout: 15_000 })).toBeInTheDocument()
  expect(location.search).toBe("?product=beta%2Fgadget&tab=pipeline")
})

test("/pipelines with no product says so instead of showing another screen", async () => {
  feed = pipelinesFeed({ products: [] })
  history.replaceState(null, "", "/pipelines")
  render(<App />)
  expect(await screen.findByText("No product here: a pipeline is a product's.")).toBeInTheDocument()
  expect(location.pathname).toBe("/pipelines")
})

test("the rail's Settings group has no Pipelines link: a product's pipeline is on its page", async () => {
  history.replaceState(null, "", "/")
  render(<App />)
  const settings = await screen.findByRole("navigation", { name: "Settings" })
  expect(within(settings).queryByRole("link", { name: /Pipelines/ })).toBeNull()
  expect(within(screen.getByRole("navigation", { name: "More settings" })).getByRole("link", { name: /Skills/ })).toBeInTheDocument()
})
