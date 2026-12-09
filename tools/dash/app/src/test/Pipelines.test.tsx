import { render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { createAgent } from "@ui-sdk/react/agent"
import { beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import type { Checked, PipelineFile, PipelinesFeed } from "../pipelines"
import { PIPELINE_TEXT, checked, home, pipeline, pipelineFile, pipelinesFeed } from "./fixture"

const agent = createAgent({ allow: (step) => !step.confirm })

const FILE = "/ws/alpha/.cel/pipelines/widget.yaml"
const UNKNOWN = { field: "steps.land.colour", reason: 'unknown key "colour" - did you mean run?; the keys here are id, kind, name, about, takes, next, run' }
const UNREAD = { field: "(file)", reason: `is not YAML that can be read: yaml: line 2: did not find expected node content in "${FILE}"` }

let feed: PipelinesFeed = pipelinesFeed()
let files: Record<string, PipelineFile> = {}
let saveReply: { status: number; body: string } | null = null
const asked: string[] = []
const posted: { url: string; body: { ws: string; product: string; text: string }; csrf: string | null }[] = []

// cel's word on a draft, as the server would pass it on: an unknown key, YAML
// that does not read, or valid
const judge = (text: string): Checked =>
  text.includes("colour")
    ? checked({ valid: false, problems: [UNKNOWN], pipeline: null })
    : text.includes("steps: [")
      ? checked({ valid: false, problems: [UNREAD], pipeline: null })
      : checked({ pipeline: pipeline({ about: "draft" }) })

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
  asked.length = 0
  posted.length = 0
  const token = document.querySelector('meta[name="cel-csrf-token"]') ?? Object.assign(document.createElement("meta"), { name: "cel-csrf-token" })
  token.setAttribute("content", "test-token")
  document.head.append(token)
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      if (init?.method === "POST") {
        const body = JSON.parse(String(init.body))
        posted.push({ url, body, csrf: new Headers(init.headers).get("x-cel-csrf") })
        const c = judge(body.text)
        if (url === "/api/v2/pipeline/save") {
          if (saveReply) return new Response(saveReply.body, { status: saveReply.status })
          return Response.json({ ...c, saved: c.valid }, { status: c.valid ? 200 : 409 })
        }
        return Response.json(c, { status: c.valid ? 200 : 409 })
      }
      asked.push(url)
      if (url.startsWith("/api/v2/pipelines?")) return Response.json(feed)
      if (url.startsWith("/api/v2/pipeline?")) {
        const p = new URLSearchParams(url.split("?")[1])
        const f = files[`${p.get("ws")}/${p.get("product")}`]
        return f ? Response.json(f) : new Response("unknown workspace", { status: 400 })
      }
      return Response.json(home())
    })
  )
})

const open = async (path = "/pipelines") => {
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
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("widget pipeline")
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
  await open("/pipelines?pipeline=beta%2Fgadget")
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("gadget pipeline")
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

test("with no product the screen says so; another product is picked from the list", async () => {
  feed = pipelinesFeed({ products: [] })
  history.replaceState(null, "", "/pipelines")
  const a = render(<App />)
  expect(await screen.findByText("No product here: a pipeline is a product's.")).toBeInTheDocument()
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("Pipelines")
  a.unmount()
  feed = pipelinesFeed()
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("combobox", { name: "Product" }))
  await user.click(await screen.findByRole("option", { name: "gadget (beta)" }))
  expect(location.search).toBe("?pipeline=beta%2Fgadget")
  expect(await screen.findByRole("heading", { level: 1, name: "gadget pipeline" })).toBeInTheDocument()
})

test("an agent finds every control by name, reads the steps and edits the draft, and is refused the save", async () => {
  await open()
  const components = agent.snapshot().filter((entry) => !entry.offPage && entry.component !== "more" && entry.component !== "closed")
  for (const entry of components) expect(entry.label, `${entry.component} ${entry.ref} has no name`).toBeTruthy()
  const labels = components.map((entry) => entry.label)
  for (const label of ["Product", "Validate", "Save", "Pipeline views", "Steps of widget's pipeline"]) {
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
