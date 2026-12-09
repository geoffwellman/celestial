import { render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { createAgent } from "@ui-sdk/react/agent"
import { beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import type { Pane, Run, RunsFeed } from "../runs"
import { decisionsFeed, home, pane, run, runsFeed } from "./fixture"

const agent = createAgent({ allow: (step) => !step.confirm })

let feed: RunsFeed | Error | "hang" = runsFeed()
let one: Run | Error = run()
let term: Pane = pane()
const asked: string[] = []
const posted: { url: string; body: unknown }[] = []

beforeEach(() => {
  feed = runsFeed()
  one = run()
  term = pane()
  asked.length = 0
  posted.length = 0
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      if (init?.method === "POST") {
        posted.push({ url, body: JSON.parse(String(init.body)) })
        return new Response(JSON.stringify({ to: "widget-orch", id: "1765100" }))
      }
      asked.push(url)
      if (url.startsWith("/api/v2/runs?")) {
        if (feed === "hang") return new Promise<Response>(() => {})
        if (feed instanceof Error) throw feed
        return Response.json(feed)
      }
      if (url.startsWith("/api/v2/run-pane?")) return Response.json({ ...term, step: new URLSearchParams(url.split("?")[1]).get("step") })
      if (url.startsWith("/api/v2/run?")) {
        if (one instanceof Error) return new Response(one.message, { status: 404 })
        return Response.json(one)
      }
      if (url.startsWith("/api/v2/decisions")) return Response.json(decisionsFeed())
      return Response.json(home())
    })
  )
})

const RUN = "/runs?run=alpha%2Fwidget%2F261208-090000-a1b2"
const openList = async () => {
  history.replaceState(null, "", "/runs")
  render(<App />)
  return screen.findByRole("table", { name: "Runs" })
}
const openRun = async (path = RUN) => {
  history.replaceState(null, "", path)
  render(<App />)
  return screen.findByRole("tablist", { name: "Steps of run 261208-090000-a1b2" })
}
const tabs = () => screen.getAllByRole("tab")

test("the list shows each product's runs as the feed orders them, live first, and says which product has no pipeline", async () => {
  const table = await openList()
  expect(asked).toContain("/api/v2/runs?ws=all")
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("Runs")
  const rows = within(table).getAllByRole("row").slice(1)
  expect(rows.map((r) => [...r.querySelectorAll("th, td")].slice(0, 4).map((c) => c.textContent))).toEqual([
    ["261208-090000-a1b2 · Export the report as CSV", "widget (alpha)", "running", "running, review is running (round 2)"],
    ["261208-091000-c3d4 · Add a dark mode", "widget (alpha)", "waiting on you", "waiting on the owner's decision card 1765001"],
    ["261208-080000-e5f6 · Rename the settings page", "widget (alpha)", "done", "done"],
  ])
  expect(screen.getByText(/gadget \(beta\) has no pipeline file/)).toHaveTextContent("A pipeline is written on the Pipelines screen.")
  expect(screen.getByRole("link", { name: "Pipelines screen" })).toHaveAttribute("href", "/pipelines")
  expect(screen.getByText(/Live runs first/)).toHaveTextContent("then each product's 20 latest finished ones.")
})

test("with no runs it says so and how runs start, never an empty page; reading and unreadable each say so", async () => {
  feed = runsFeed({ runs: [] })
  history.replaceState(null, "", "/runs")
  render(<App />)
  expect(await screen.findByText(/No runs yet\./)).toHaveTextContent("the steward's run engine (cel pipeline tick) moves it")
  expect(screen.queryByRole("table", { name: "Runs" })).toBeNull()
  expect(screen.getByText(/gadget \(beta\) has no pipeline file/)).toBeInTheDocument()
})

test("a workspace with no product reads as such, a feed still reading or failing says so", async () => {
  history.replaceState(null, "", "/runs")
  feed = runsFeed({ runs: [], products: [] })
  const a = render(<App />)
  expect(await screen.findByText("No product here has a pipeline yet.")).toBeInTheDocument()
  a.unmount()
  feed = "hang"
  const b = render(<App />)
  expect(await screen.findByText("Reading runs.")).toBeInTheDocument()
  b.unmount()
  feed = new Error("connection refused")
  const c = render(<App />)
  expect(await screen.findByText("The dashboard server did not answer (connection refused). Trying again.")).toBeInTheDocument()
  c.unmount()
  feed = runsFeed({ runs: [], products: [{ ws: "alpha", name: "widget", state: "unavailable", pipeline: null, problems: 0 }], unavailable: ["runs:alpha"] })
  render(<App />)
  expect(await screen.findByText("Couldn't read alpha's runs, so they are unknown.")).toBeInTheDocument()
  expect(screen.queryByText(/No runs yet/)).toBeNull()
})

test("a run's step strip: each step's state, lifespan, owner, round and cost, in pipeline order, its back-edges marked", async () => {
  const user = userEvent.setup()
  await openList()
  await user.click(screen.getByRole("link", { name: "261208-090000-a1b2 · Export the report as CSV" }))
  await screen.findByRole("tablist", { name: "Steps of run 261208-090000-a1b2" })
  expect(location.pathname + location.search).toBe(RUN)
  await waitFor(() => expect(screen.getByRole("heading", { level: 1 })).toHaveFocus())
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("Run 261208-090000-a1b2 · Export the report as CSV")
  expect(asked).toContain("/api/v2/run?ws=alpha&product=widget&id=261208-090000-a1b2")
  expect(tabs().map((t) => t.textContent)).toEqual([
    "donelong-livedIntakewidget product agentround 1 · 2 min · $0.00",
    "donelong-livedImplementwidget product agentround 2 of 3 · 41 min · $1.12",
    "runninglong-livedReviewwidget product agentround 2 · 10 min · changes · $0.00↩ verdict=changes → implement",
    "nextshort-livedQAone-time agent · sandbox daytonanot started↩ outcome=fail → implement",
    "nextrulesRisk checkpointrules r1 · record-onlynot started",
    "nextcommandLandcel pr land {pr}not started",
  ])
  expect(screen.getByRole("tab", { selected: true })).toHaveTextContent("Review")
  expect(screen.getByText("running, review is running (round 2)")).toBeInTheDocument()
})

test("the selected step's details: handover in and out as typed fields, verdicts, timing, limits, its rules; the run's timeline names each rule", async () => {
  await openRun()
  const panel = screen.getByRole("tabpanel")
  const takes = within(panel).getByRole("table", { name: "review takes" })
  expect([...takes.querySelectorAll("tr")].map((r) => r.textContent)).toEqual([
    "acceptance_criteriacriterion[]a1 The report downloads as CSVfrom intake",
    "headsha9b7d3e0f1a2c4b6d8e0f1a3c5b7d9e1f2a4c6b8dfrom implement",
    "prprwidget#7from implement",
  ])
  const returns = within(panel).getByRole("table", { name: "review returns" })
  expect(returns).toHaveTextContent("verdictapproved|changeschanges")
  expect(returns).toHaveTextContent("findingsfinding[]major The export buffers every row lib/export.ts")
  expect(panel).toHaveTextContent("changes at 4f2a9c1 by widget-pr-7-review: buffers every row")
  expect(panel).toHaveTextContent("2 rounds, no limit of its own · $0.00 spent")
  expect(panel).toHaveTextContent("next[0]: if verdict=changes, to implement - goes back, 2 of 3 (steps.implement.max_rounds)")
  expect(panel).toHaveTextContent("otherwise on to the next step; if it fails, to park")
  const timeline = within(panel).getByRole("region", { name: "Run timeline" })
  expect(timeline).toHaveTextContent("14 earlier events not shown")
  const lines = [...timeline.querySelectorAll("tr")].map((r) => [...r.querySelectorAll("td")].slice(1).map((c) => c.textContent))
  expect(lines).toEqual([
    ["intake → implement", "next step in the file"],
    ["review → implement", "rule: next[0] verdict=changes"],
    ["cost · implement $1.12", ""],
    ["step started · review", ""],
  ])
  expect(within(panel).getByRole("meter", { name: "Budget" })).toHaveAttribute("aria-valuetext", "$1.12 of $6.00")
  expect(within(panel).getByRole("meter", { name: "Active time" })).toHaveAttribute("aria-valuetext", "53 min of 3 h")
  expect(panel).toHaveTextContent("Back-edges with no limit of their own: 0 of 3.")
})

test("the arrow keys move along the strip, the panel follows, and All runs goes back with focus on the heading", async () => {
  const user = userEvent.setup()
  await openRun()
  screen.getByRole("tab", { selected: true }).focus()
  await user.keyboard("{ArrowRight}")
  expect(screen.getByRole("tab", { selected: true })).toHaveTextContent("QA")
  expect(screen.getByRole("tab", { selected: true })).toHaveFocus()
  expect(screen.getByRole("tabpanel")).toHaveTextContent("QA · not started")
  expect(screen.getByRole("tabpanel")).toHaveTextContent("sandbox · daytona · platform image")
  await user.keyboard("{ArrowLeft}{ArrowLeft}")
  expect(screen.getByRole("tab", { selected: true })).toHaveTextContent("Implement")
  expect(screen.getByRole("tabpanel")).toHaveTextContent("Implement · done")
  const handle = screen.getByRole("separator", { name: "Resize terminal" })
  expect(handle).toHaveAttribute("aria-valuenow", "46")
  handle.focus()
  await user.keyboard("{ArrowRight}")
  expect(Number(handle.getAttribute("aria-valuenow"))).toBeGreaterThan(46)
  await user.click(screen.getByRole("link", { name: "All runs" }))
  await screen.findByRole("table", { name: "Runs" })
  await waitFor(() => expect(screen.getByRole("heading", { level: 1, name: "Runs" })).toHaveFocus())
  history.back()
  await screen.findByRole("tablist", { name: "Steps of run 261208-090000-a1b2" })
})

test("a live step's box mails the step's agent through the run record, never an address; a finished step's agent has no box", async () => {
  const user = userEvent.setup()
  await openRun()
  const panel = screen.getByRole("tabpanel")
  const log = within(panel).getByRole("log", { name: "Agent terminal" })
  await waitFor(() => expect(log).toHaveTextContent("<b>not markup</b>"))
  expect(log.querySelector("b")).toBeNull()
  await user.click(within(panel).getByRole("button", { name: "Open in Rex" }))
  expect(await screen.findByRole("dialog", { name: "Open widget-orch in Rex" })).toHaveTextContent("rex focus -s session:fake0001 block:fake0003")
  await user.keyboard("{Escape}")

  await user.type(within(panel).getByRole("textbox", { name: "Message to widget-orch" }), "Check the streaming path too")
  await user.click(within(panel).getByRole("button", { name: "Send" }))
  expect(await within(panel).findByText("Sent to widget-orch's inbox as one message from you.")).toBeInTheDocument()
  expect(posted).toEqual([
    {
      url: "/api/v2/act",
      body: { action: "run.mail", args: { ws: "alpha", product: "widget", run: "261208-090000-a1b2", step: "review", text: "Check the streaming path too" } },
    },
  ])
  expect(within(panel).getByRole("textbox", { name: "Message to widget-orch" })).toHaveValue("")

  await user.click(screen.getByRole("tab", { name: /Implement/ }))
  const done = screen.getByRole("tabpanel")
  expect(within(done).queryByRole("textbox")).toBeNull()
  expect(within(done).queryByRole("button", { name: "Send" })).toBeNull()
  expect(done).toHaveTextContent("widget-orch has no box: implement is not running.")
  term = pane({ live: false, text: undefined, open: null, note: "A command runs this step on the host (cel pr land {pr}): it has no agent terminal." })
  await user.click(screen.getByRole("tab", { name: /Land/ }))
  expect(await within(screen.getByRole("tabpanel")).findByText(/it has no agent terminal/)).toBeInTheDocument()
  expect(within(screen.getByRole("tabpanel")).queryByRole("button", { name: /Open in/ })).toBeNull()
  expect(posted).toHaveLength(1)
})

test("a halted run says what halted it once, in the banner, that only you acknowledge it, and links its card", async () => {
  const problem = "line 3 (seq 3): its seq should be 2, one more than the event before it"
  const halted = `its record has 1 problem (${problem}): nothing is written to it until the record is repaired and the owner has answered the card about it`
  one = run({ status: "halted", halted, said: `halted: ${halted}`, problems: [problem], halt_card: "1002" })
  await openRun()
  const banner = screen.getByRole("region", { name: "Halted: its record has a problem" })
  expect(banner).toHaveTextContent(problem)
  expect(banner).toHaveTextContent("Only you can: fix or remove the bad lines in /ws/alpha/.cel/runs/widget/261208-090000-a1b2/events.jsonl by hand, then answer its card, repaired or end. No command repairs a record.")
  // the line under the strip says the run is halted, and no more
  expect(document.querySelector(".run-legend")?.lastElementChild).toHaveTextContent(/^halted$/)
  expect(document.body.textContent?.split(problem).length).toBe(2)
  const link = within(banner).getByRole("link", { name: "Open its decision card" })
  expect(link).toHaveAttribute("href", "/decisions?card=1002")
  const user = userEvent.setup()
  await user.click(link)
  expect(await screen.findByRole("heading", { level: 2, name: "Pick a release name" })).toBeInTheDocument()
})

test("a waiting or parked run gives the engine's reason and links its card; one with no card yet says so", async () => {
  one = run({
    status: "waiting", at: null, card: "1765001", said: "waiting on the owner's decision card 1765001",
    moves: [...run().moves, { from: "review", to: "ask", rule: 1, if: "scope_drift!=none", reason: null, limit: null, then: null, by: "steward", at: "2026-12-08T09:50:00+00:00" }],
  })
  history.replaceState(null, "", `${RUN}&ws=alpha`)
  render(<App />)
  const banner = await screen.findByRole("region", { name: "Waiting on your decision" })
  expect(banner).toHaveTextContent("review's rule next[1] (scope_drift!=none) sent it to ask")
  expect(within(banner).getByRole("link", { name: "Open its decision card" })).toHaveAttribute("href", "/decisions?ws=alpha&card=1765001")
  expect(screen.queryByRole("textbox")).toBeNull()
})

test("a parked run at a limit names the limit; with no card filed yet the banner says so", async () => {
  one = run({
    status: "parked", at: null, card: null, parked_at: null, said: "parked with the product agent",
    moves: [...run().moves, { from: "review", to: "park", rule: null, if: null, reason: null, limit: null, then: null, by: "steward", at: "2026-12-08T09:50:00+00:00" }],
    steps: run().steps.map((s) => (s.id === "review" ? { ...s, state: "failed", reason: "its handover does not fit: review returns verdict" } : s)),
  })
  await openRun()
  const banner = screen.getByRole("region", { name: "Parked with the product agent" })
  expect(banner).toHaveTextContent("review failed: its handover does not fit: review returns verdict")
  expect(banner).toHaveTextContent("Its decision card has not been filed yet")
  expect(within(banner).queryByRole("link")).toBeNull()
})

test("a status change is announced once", async () => {
  vi.useFakeTimers({ shouldAdvanceTime: true })
  try {
    await openRun()
    expect(screen.getAllByRole("status")[0]).not.toHaveTextContent(/is now/)
    one = run({ status: "waiting", at: null, card: "1765001" })
    await vi.advanceTimersByTimeAsync(8100)
    await waitFor(() => expect(screen.getAllByRole("status")[0]).toHaveTextContent("Run 261208-090000-a1b2 is now waiting."))
  } finally {
    vi.useRealTimers()
  }
})

test("a run that is not there says so", async () => {
  one = new Error("widget has no run 261208-090000-a1b2")
  history.replaceState(null, "", RUN)
  render(<App />)
  expect(await screen.findByText("No such run: widget has no run 261208-090000-a1b2")).toBeInTheDocument()
  expect(screen.getByRole("link", { name: "All runs" })).toHaveAttribute("href", "/runs")
})

test("an agent finds every control by name, opens a run, moves along its strip, and is refused the send", async () => {
  await openList()
  let components = agent.snapshot().filter((entry) => !entry.offPage && entry.component !== "more" && entry.component !== "closed")
  for (const entry of components) expect(entry.label, `${entry.component} ${entry.ref} has no name`).toBeTruthy()
  let result = await agent.act({ steps: [{ ref: "261208-090000-a1b2", action: "press" }] })
  expect(result.ok, result.error?.message).toBe(true)
  await screen.findByRole("tablist", { name: "Steps of run 261208-090000-a1b2" })
  components = agent.snapshot().filter((entry) => !entry.offPage && entry.component !== "more" && entry.component !== "closed")
  for (const entry of components) expect(entry.label, `${entry.component} ${entry.ref} has no name`).toBeTruthy()
  const labels = components.map((entry) => entry.label)
  for (const label of ["Steps of run 261208-090000-a1b2", "Resize terminal", "Message to widget-orch", "Send", "All runs"]) {
    expect(labels, `${label} is missing from the snapshot`).toContain(label)
  }
  result = await agent.act({ steps: [{ ref: "Steps of run 261208-090000-a1b2", action: "setValue", args: ["qa"] }] })
  expect(result.ok, result.error?.message).toBe(true)
  expect(screen.getByRole("tab", { selected: true })).toHaveTextContent("QA")
  result = await agent.act({ steps: [{ ref: "Steps of run 261208-090000-a1b2", action: "setValue", args: ["review"] }] })
  expect(result.ok, result.error?.message).toBe(true)
  result = await agent.act({
    steps: [
      { ref: "Message to widget-orch", action: "setValue", args: ["from an agent"] },
      { ref: "Send", action: "press" },
    ],
  })
  expect(result.ok).toBe(false)
  expect(posted).toEqual([])
})
