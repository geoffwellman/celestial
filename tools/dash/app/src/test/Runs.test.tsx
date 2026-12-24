import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { createAgent } from "@ui-sdk/react/agent"
import { beforeEach, expect, test, vi } from "vitest"
import { NO_ANSWER } from "../press"
import { App } from "../App"
import { ago, clock } from "../format"
import type { Pane, Run, RunsFeed, SharedFeed, Step } from "../runs"
import { decisionsFeed, home, pane, run, runRow, runSteps, runsFeed, shellFeed, sharedAgent, sharedFeed } from "./fixture"

const agent = createAgent({ allow: (step) => !step.confirm })

let feed: RunsFeed | Error | "hang" = runsFeed()
let one: Run | Error = run()
let term: Pane = pane()
let shared: SharedFeed | Error = sharedFeed()
const asked: string[] = []
const posted: { url: string; body: unknown }[] = []
// a held answer: while `gate` is set a POST waits for it; `failing` makes cel give no answer at all
let gate: Promise<void> | null = null
let failing = false
// a reply to a write as the server gave it (a refusal or an unknown outcome), when a test sets one
let postReply: Response | null = null

beforeEach(() => {
  feed = runsFeed()
  one = run()
  term = pane()
  shared = sharedFeed()
  gate = null
  failing = false
  postReply = null
  asked.length = 0
  posted.length = 0
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      if (String(url).startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (init?.method === "POST") {
        posted.push({ url, body: JSON.parse(String(init.body)) })
        if (gate) await gate
        if (failing) throw new TypeError("Failed to fetch")
        if (postReply) return postReply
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
      if (url === "/api/v2/shared") {
        if (shared instanceof Error) throw shared
        return Response.json(shared)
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
  // each row as drawn: the product, the run's ask and id, its steps, its state, who started it, its cost against its budget, its active time
  const rows = within(table).getAllByRole("row").slice(1)
  const cells = rows.map((row) => [...row.querySelectorAll("th, td")].map((c) => c.textContent))
  expect(cells.map((c) => c[0])).toEqual(["widget (alpha)", "widget (alpha)", "widget (alpha)"])
  expect(rows.map((row) => row.querySelector("a")?.textContent)).toEqual(["Export the report as CSV", "Add a dark mode", "Rename the settings page"])
  expect(rows.map((row) => row.querySelector(".status")?.textContent)).toEqual(["running", "waiting on you", "done"])
  expect(rows[0].querySelector(".said")?.textContent).toBe("running, review is running (round 2)")
  expect(rows[0].querySelector("[role=img]")).toHaveAttribute("aria-label", "Steps: done, done, running, not started, not started, not started")
  expect(cells[0][1]).toContain("261208-090000-a1b2")
  expect(cells.map((c) => c[4])).toEqual(["you", "you", "you"])
  expect(cells.map((c) => c[5])).toEqual(["$1.12 / $6.00", "$1.12 / $6.00", "$1.12 / $6.00"])
  expect(cells.map((c) => c[6])).toEqual(["53 min", "53 min", "53 min"])
  const none = screen.getByText((_, el) => el?.tagName === "P" && /gadget \(beta\) has no pipeline file/.test(el.textContent ?? ""))
  expect(none).toHaveTextContent("A pipeline is written on its product's Pipeline tab.")
  expect(screen.getByRole("link", { name: "gadget (beta)" })).toHaveAttribute("href", "/product?product=beta%2Fgadget&tab=pipeline")
  expect(screen.getByText(/Live runs first/)).toHaveTextContent("then each product's 20 latest finished ones.")
})

test("with no runs it says so and how runs start, never an empty page; reading and unreadable each say so", async () => {
  feed = runsFeed({ runs: [] })
  history.replaceState(null, "", "/runs")
  render(<App />)
  expect(await screen.findByText(/No runs yet\./)).toHaveTextContent("the steward's run engine (cel pipeline tick) moves it")
  expect(screen.queryByRole("table", { name: "Runs" })).toBeNull()
  expect(screen.getByText((_, el) => el?.tagName === "P" && /gadget \(beta\) has no pipeline file/.test(el.textContent ?? ""))).toBeInTheDocument()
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

test("cel refusing the runs reads as one line that says cel needs updating, not a line per workspace", async () => {
  const cel = "cel needs updating: runtime is 1a2b3c4d, checkout is 9f8e7d6c. Run cel update."
  feed = runsFeed({
    runs: [],
    products: [
      { ws: "alpha", name: "widget", state: "unavailable", pipeline: null, problems: 0 },
      { ws: "beta", name: "gadget", state: "unavailable", pipeline: null, problems: 0 },
    ],
    unavailable: ["runs:alpha", "runs:beta"],
    refusal: cel,
  })
  render(<App />)
  expect(await screen.findByText(`${cel} The runs are unknown until it is.`)).toBeInTheDocument()
  expect(screen.queryByText(/Couldn't read/)).toBeNull()
})

test("a workspace whose runs cannot be read is never named as undefined", async () => {
  feed = runsFeed({ runs: [], products: [], unavailable: ["runs:"] })
  render(<App />)
  expect(await screen.findByText("Couldn't read a workspace's runs, so they are unknown.")).toBeInTheDocument()
  expect(screen.queryByText(/undefined/)).toBeNull()
})

test("a run's step strip: each step's state, lifespan, owner, round and cost, in pipeline order, its back-edges marked", async () => {
  const user = userEvent.setup()
  await openList()
  await user.click(screen.getByRole("link", { name: "Export the report as CSV" }))
  await screen.findByRole("tablist", { name: "Steps of run 261208-090000-a1b2" })
  expect(location.pathname + location.search).toBe(RUN)
  const heading = screen.getByRole("heading", { level: 1, name: /^Run 261208-090000-a1b2/ })
  await waitFor(() => expect(heading).toHaveFocus())
  expect(heading).toHaveTextContent("Run 261208-090000-a1b2 · Export the report as CSV")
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

test("the arrow keys move along the strip and the panel follows, on the run's own page", async () => {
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
  expect(handle).toHaveAttribute("aria-valuenow", "60")
  handle.focus()
  await user.keyboard("{ArrowDown}")
  expect(Number(handle.getAttribute("aria-valuenow"))).toBeGreaterThan(60)
  expect(screen.queryByRole("table", { name: "Runs" })).toBeNull()
})

test("a live step's box mails the step's agent through the run record, never an address; a finished step's agent has no box", async () => {
  const user = userEvent.setup()
  await openRun()
  const panel = screen.getByRole("tabpanel")
  const log = within(panel).getByRole("log", { name: "Agent terminal" })
  await waitFor(() => expect(log).toHaveTextContent("<b>not markup</b>"))
  expect(log.querySelector("b")).toBeNull()
  await user.click(within(panel).getByRole("button", { name: "Attach" }))
  expect(await screen.findByRole("dialog", { name: "Attach to widget-orch" })).toHaveTextContent("rex focus -s session:fake0001 block:fake0003")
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
  expect(within(screen.getByRole("tabpanel")).queryByRole("button", { name: "Attach" })).toBeNull()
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
  expect(link).toHaveAttribute("href", "/inbox?card=1002")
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
  expect(within(banner).getByRole("link", { name: "Open its decision card" })).toHaveAttribute("href", "/inbox?ws=alpha&card=1765001")
  expect(screen.queryAllByRole("textbox")).toEqual([screen.getByRole("textbox", { name: "What you want built or fixed" })])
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
    const said = () => screen.queryAllByRole("status").map((s) => s.textContent ?? "").filter((t) => t.includes("is now"))
    expect(said()).toEqual([])
    one = run({ status: "waiting", at: null, card: "1765001" })
    await vi.advanceTimersByTimeAsync(8100)
    await waitFor(() => expect(said()).toEqual(["Run 261208-090000-a1b2 is now waiting."]))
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
  const link = components.find((e) => (e.label ?? "").includes("Export the report as CSV"))!
  let result = await agent.act({ steps: [{ ref: link.ref, action: "press" }] })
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

const panel = () => screen.findByRole("region", { name: "Shared agents" })
const cells = (table: HTMLElement) =>
  within(table)
    .getAllByRole("row")
    .slice(1)
    .map((r) => [...r.querySelectorAll("th, td")].map((c) => c.textContent))

test("the Shared agents panel, below the runs list: an agent taking jobs, its job now linked to its run, its queue by product, its latest ended jobs", async () => {
  const user = userEvent.setup()
  const runs = await openList()
  const box = await panel()
  expect(asked).toContain("/api/v2/shared")
  expect(runs.compareDocumentPosition(box) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
  const agentBox = within(box).getByRole("article", { name: "shared:reviewer" })
  fireEvent.click(within(agentBox).getByRole("button", { name: "Details" }))
  expect(agentBox).toHaveTextContent("reviewer, 1 at a time")
  expect(agentBox).toHaveTextContent("Reviews a run's PR at its exact head, for any product.")
  expect(within(agentBox).getByText("taking jobs")).toBeInTheDocument()
  expect(cells(within(agentBox).getByRole("table", { name: "shared:reviewer working on" }))).toEqual([
    ["widget (alpha)", "261208-094000-b7c8", "review, round 1", "widget#9", "9b7d3e0", `started ${clock("2026-12-08T09:44:00+00:00")} (reviewer-j4)`],
  ])
  expect(cells(within(agentBox).getByRole("table", { name: "shared:reviewer waiting" }))).toEqual([
    ["widget (alpha)", "2", clock("2026-12-08T09:41:00+00:00")],
    ["gadget (beta)", "1", clock("2026-12-08T09:43:00+00:00")],
  ])
  const recent = within(agentBox).getByRole("table", { name: "shared:reviewer recent jobs" })
  expect(cells(recent)).toEqual([
    ["widget (alpha)", "261208-080000-e5f6", "widget#6", "done · approved", ago("2026-12-08T09:38:00+00:00"), "12 min"],
    ["gadget (beta)", "261208-070000-d4e5", "gadget#3", "failedits job's session reviewer-j2 is gone", ago("2026-12-08T09:20:00+00:00"), "5 min"],
    ["widget (alpha)", "261208-060000-c3a1", "widget#5", "cancelledits run no longer waits for it", ago("2026-12-08T09:10:00+00:00"), "-"],
  ])
  await user.click(within(agentBox).getByRole("button", { name: "Show all 4 ended jobs" }))
  expect(cells(recent).map((r) => r[1])).toEqual(["261208-080000-e5f6", "261208-070000-d4e5", "261208-060000-c3a1", "261208-050000-b2f0"])
  expect(within(agentBox).getByRole("button", { name: "Show the latest 3" })).toHaveAttribute("aria-expanded", "true")
  // read only: nothing on the panel stops or starts an agent
  expect(within(box).queryAllByRole("button", { name: /stop|start/i })).toEqual([])
  await user.click(within(agentBox).getByRole("link", { name: "261208-094000-b7c8" }))
  await screen.findByRole("tablist", { name: "Steps of run 261208-090000-a1b2" })
  expect(location.pathname + location.search).toBe("/runs?run=alpha%2Fwidget%2F261208-094000-b7c8")
  expect(asked).toContain("/api/v2/run?ws=alpha&product=widget&id=261208-094000-b7c8")
})

test("a stopped agent says when the owner stopped it, his note, and that it waits for his start; its queue stays", async () => {
  shared = sharedFeed({
    agents: [
      sharedAgent({
        state: 'stopped by the owner at 2026-12-08T09:45:00+00:00 ("box work")',
        stopped: { at: "2026-12-08T09:45:00+00:00", note: "box work" },
        jobs: [],
      }),
    ],
  })
  await openList()
  const agentBox = within(await panel()).getByRole("article", { name: "shared:reviewer" })
  fireEvent.click(within(agentBox).getByRole("button", { name: "Details" }))
  expect(agentBox).toHaveTextContent(`stopped by the owner at ${clock("2026-12-08T09:45:00+00:00")}`)
  expect(agentBox).toHaveTextContent('("box work")')
  expect(agentBox).toHaveTextContent("It takes no job from any product until you start it again: cel shared start reviewer")
  expect(agentBox).toHaveTextContent("No job running.")
  expect(cells(within(agentBox).getByRole("table", { name: "shared:reviewer waiting" }))).toHaveLength(2)
  expect(within(agentBox).queryByRole("button", { name: /stop|start/i })).toBeNull()
})

test("a stopped agent's long unbroken note is shown in full in its own element that wraps inside the box", async () => {
  const note = `waiting-on-/home/geoff/ws/plane/.cel/solo/celestial/${"x".repeat(240)}/box-maintenance`
  shared = sharedFeed({
    agents: [
      sharedAgent({
        state: `stopped by the owner at 2026-12-08T09:45:00+00:00 ("${note}")`,
        stopped: { at: "2026-12-08T09:45:00+00:00", note },
        jobs: [],
      }),
    ],
  })
  await openList()
  const agentBox = within(await panel()).getByRole("article", { name: "shared:reviewer" })
  fireEvent.click(within(agentBox).getByRole("button", { name: "Details" }))
  const shown = within(agentBox).getByText(`("${note}")`)
  expect(shown.closest(".status")).toBeNull()
  expect(shown).toHaveStyle({ overflowWrap: "anywhere" })
})

test("a read that failed is said in cel's words beside the runs; a workspace it could not read is named; none declared is one quiet line", async () => {
  const bad = "the box's shared agents file (/box/.local/share/cel/shared/agents.yaml) agents.qa.focus: \"tablet\" is not a QA focus pack - see cel shared validate"
  shared = sharedFeed({ agents: [], error: bad })
  history.replaceState(null, "", "/runs")
  const a = render(<App />)
  expect(await within(await panel()).findByText(`Could not read the shared agents: ${bad}`)).toBeInTheDocument()
  expect(screen.getByRole("table", { name: "Runs" })).toBeInTheDocument()
  a.unmount()
  shared = new Error("connection refused")
  const b = render(<App />)
  expect(await within(await panel()).findByText("Could not read the shared agents: the dashboard server did not answer (connection refused).")).toBeInTheDocument()
  b.unmount()
  shared = sharedFeed({ agents: [sharedAgent({ jobs: [], queue: [], recent: [], unread: ["beta: its records could not be read: permission denied"] })] })
  const c = render(<App />)
  const agentBox = within(await panel()).getByRole("article", { name: "shared:reviewer" })
  fireEvent.click(within(agentBox).getByRole("button", { name: "Details" }))
  expect(agentBox).toHaveTextContent("Not read: beta: its records could not be read: permission denied")
  expect(agentBox).toHaveTextContent("No job running.")
  expect(agentBox).toHaveTextContent("No job waiting.")
  expect(agentBox).toHaveTextContent("No job has ended yet.")
  c.unmount()
  shared = sharedFeed({ agents: [] })
  render(<App />)
  const box = await panel()
  expect(await within(box).findByText("No shared agents are declared on this box.")).toBeInTheDocument()
  expect(within(box).queryByRole("article")).toBeNull()
  expect(within(box).queryByRole("table")).toBeNull()
})

const sharedReview = (over: Partial<Step>): Step => ({
  ...runSteps()[2],
  owner: "shared:reviewer", agent: "widget-pr-7-review", state: "queued", rounds: 1, active_secs: 0, started_at: null,
  queued: { agent: "shared:reviewer", inbox: "widget-pr-7-review", since: "2026-12-08T09:44:00+00:00" }, ...over,
})

test("a step a shared agent owns: the strip names it a shared reviewer or QA agent, and a queued one says where its job stands, or what it waits for", async () => {
  shared = sharedFeed({ agents: [sharedAgent(), sharedAgent({ name: "qa", kind: "qa", focus: "browser" })] })
  const steps = runSteps()
  steps[2] = sharedReview({})
  steps[3] = { ...steps[3], lifespan: "long-lived", owner: "shared:qa", runs_on: "host", budget_usd: null }
  const queued = "review: queued for shared:reviewer since 09:44, 2nd of 3 waiting"
  one = run({ steps, said: "running, review is queued for shared:reviewer", queued_said: queued })
  history.replaceState(null, "", RUN)
  const first = render(<App />)
  await screen.findByRole("tablist", { name: "Steps of run 261208-090000-a1b2" })
  await waitFor(() => expect(tabs()[2]).toHaveTextContent("shared:reviewer, a shared reviewer"))
  expect(tabs()[2]).toHaveTextContent(/^queued/)
  expect(tabs()[2]).toHaveTextContent(`queued since ${clock("2026-12-08T09:44:00+00:00")}`)
  expect(tabs()[3]).toHaveTextContent("shared:qa, a shared QA agent")
  expect(tabs().map((t) => t.textContent).join(" ")).not.toMatch(/recurring job/)
  const panelNow = screen.getByRole("tabpanel")
  expect(panelNow).toHaveTextContent(`Its job${queued}`)
  expect(panelNow).toHaveTextContent("widget-pr-7-review has no box: review is not running.")

  const stopped =
    'review: queued for shared:reviewer since 09:44, 1st of 1 waiting\nreview: waiting for shared:reviewer, which the owner stopped at 2026-12-08T09:45:00+00:00 ("box work"): it takes no job from any product until he starts it again (cel shared start reviewer)'
  one = run({ steps, said: "running, review is queued for shared:reviewer", queued_said: stopped })
  first.unmount()
  await openRun()
  const lines = [...screen.getByRole("tabpanel").querySelectorAll(".run-queue div")].map((d) => d.textContent)
  expect(lines).toEqual(stopped.split("\n"))
})

test("a shared step whose agent the box no longer declares, or whose list could not be read, is still named a shared agent", async () => {
  shared = sharedFeed({ agents: [] })
  const steps = runSteps()
  steps[2] = sharedReview({ owner: "shared:gone", queued: null, state: "pending", agent: null, rounds: 0 })
  one = run({ steps })
  history.replaceState(null, "", RUN)
  const a = render(<App />)
  await waitFor(() => expect(tabs()[2]).toHaveTextContent("shared:gone, a shared agent"))
  expect(tabs()[2]).not.toHaveTextContent(/recurring job/)
  a.unmount()
  shared = new Error("connection refused")
  await openRun()
  expect(tabs()[2]).toHaveTextContent("shared:gone, a shared agent")
})

test("a message the restarted dashboard refuses twice stays in the box, with the plain line and no server words", async () => {
  const user = userEvent.setup()
  document.head.append(Object.assign(document.createElement("meta"), { name: "cel-csrf-token", content: "token-before-restart" }))
  await openRun()
  const panel = screen.getByRole("tabpanel")
  const before = globalThis.fetch
  const refused: string[] = []
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      if (String(url).startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (url === "/api/session") return Response.json({ csrfToken: "token-after-restart" })
      if (init?.method === "POST") {
        refused.push(url)
        return new Response("invalid CSRF token; reload the page or fetch /api/session", { status: 403, headers: { "x-cel-refusal": "token" } })
      }
      return before(url, init)
    })
  )
  await user.type(within(panel).getByRole("textbox", { name: "Message to widget-orch" }), "Check the streaming path too")
  await user.click(within(panel).getByRole("button", { name: "Send" }))
  expect(await within(panel).findByText("Not sent: The dashboard restarted and refused this; reload the page and try again.")).toBeInTheDocument()
  expect(refused).toEqual(["/api/v2/act", "/api/v2/act"])
  expect(within(panel).getByRole("textbox", { name: "Message to widget-orch" })).toHaveValue("Check the streaming path too")
  expect(document.body.textContent).not.toMatch(/CSRF|api\/session/)
  document.head.querySelector('meta[name="cel-csrf-token"]')?.remove()
})

test("j, k and the g keys work while a run whose agent has an Attach button is open", async () => {
  await openRun()
  await screen.findByRole("button", { name: "Attach" })
  fireEvent.keyDown(document.body, { key: "j" })
  await waitFor(() => expect(location.search).toContain("261208-091000-c3d4"))
  fireEvent.keyDown(document.body, { key: "g" })
  fireEvent.keyDown(document.body, { key: "b" })
  await waitFor(() => expect(location.pathname).toBe("/backlog"))
})

test("each run's row carries its own Stop and Start fresh: Stop is off for a done run, and each sends the owner's request through cel", async () => {
  const user = userEvent.setup()
  await openList()
  expect(screen.getByRole("button", { name: "Stop run 261208-090000-a1b2" })).toBeEnabled()
  expect(screen.getByRole("button", { name: "Stop run 261208-080000-e5f6" })).toBeDisabled()
  expect(screen.getByRole("button", { name: "Start fresh: run 261208-080000-e5f6's ask again" })).toBeEnabled()
  await user.click(screen.getByRole("button", { name: "Stop run 261208-090000-a1b2" }))
  expect(await screen.findByText("Stopped run 261208-090000-a1b2.")).toBeInTheDocument()
  expect(posted).toContainEqual({ url: "/api/v2/run/stop", body: { ws: "alpha", product: "widget", id: "261208-090000-a1b2" } })
  await user.click(screen.getByRole("button", { name: "Start fresh: run 261208-090000-a1b2's ask again" }))
  expect(await screen.findByText("Started a fresh run, 1765100, with the same ask.")).toBeInTheDocument()
  expect(posted).toContainEqual({ url: "/api/v2/pipeline/start", body: { ws: "alpha", product: "widget", request: "Export the report as CSV" } })
})

test("Stop says it is stopping at once, holds its buttons until cel answers, and a second press sends nothing", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  await openList()
  const stop = screen.getByRole("button", { name: "Stop run 261208-090000-a1b2" })
  await user.click(stop)
  expect(screen.getByText("Stopping run 261208-090000-a1b2.")).toBeInTheDocument()
  expect(stop).toHaveTextContent("Stopping…")
  expect(stop).toHaveAttribute("aria-disabled", "true")
  expect(screen.getByRole("button", { name: "Start fresh: run 261208-090000-a1b2's ask again" })).toHaveAttribute("aria-disabled", "true")
  await user.click(stop)
  resolve()
  expect(await screen.findByText("Stopped run 261208-090000-a1b2.")).toBeInTheDocument()
  expect(screen.queryByText("Stopping run 261208-090000-a1b2.")).toBeNull()
  expect(posted.filter((p) => p.url === "/api/v2/run/stop")).toHaveLength(1)
})

test("a start fresh cel refuses shows cel's reason, and the button works again", async () => {
  const user = userEvent.setup()
  postReply = new Response("the pipeline is paused by its owner", { status: 503, headers: { "x-cel-outcome": "refused" } })
  await openList()
  const fresh = screen.getByRole("button", { name: "Start fresh: run 261208-090000-a1b2's ask again" })
  await user.click(fresh)
  expect(await screen.findByText("the pipeline is paused by its owner")).toBeInTheDocument()
  expect(screen.queryByText(NO_ANSWER)).toBeNull()
  expect(fresh).not.toHaveAttribute("aria-disabled", "true")
})

test("Start fresh says it is starting the ask again at once, and when cel gives no answer it says so", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  failing = true
  await openList()
  const fresh = screen.getByRole("button", { name: "Start fresh: run 261208-090000-a1b2's ask again" })
  await user.click(fresh)
  expect(screen.getByText("Starting run 261208-090000-a1b2's ask again.")).toBeInTheDocument()
  expect(fresh).toHaveTextContent("Starting…")
  resolve()
  expect(await screen.findByText(NO_ANSWER)).toBeInTheDocument()
  expect(fresh).toHaveTextContent("Start fresh")
})

test("Send says it is sending to the agent at once, holds Send until cel answers, and when cel gives no answer it says so and keeps the message", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  failing = true
  await openRun()
  const panel = screen.getByRole("tabpanel")
  await user.type(within(panel).getByRole("textbox", { name: "Message to widget-orch" }), "Check the streaming path too")
  await user.click(within(panel).getByRole("button", { name: "Send" }))
  expect(within(panel).getByText("Sending your message to widget-orch.")).toBeInTheDocument()
  expect(within(panel).getByRole("button", { name: "Send" })).toHaveAttribute("aria-disabled", "true")
  resolve()
  expect(await within(panel).findByText("Not sure it was sent: cel did not answer. Look at the agent's messages on Agents or Runs before you send it again.")).toBeInTheDocument()
  expect(within(panel).getByRole("textbox", { name: "Message to widget-orch" })).toHaveValue("Check the streaming path too")
})

test("the run page offers Stop and Start fresh for the run it shows, and says what cel answered", async () => {
  const user = userEvent.setup()
  await openRun()
  await user.click(screen.getByRole("button", { name: "Stop run 261208-090000-a1b2" }))
  expect(await screen.findByText("Stopped run 261208-090000-a1b2.")).toBeInTheDocument()
  expect(posted).toContainEqual({ url: "/api/v2/run/stop", body: { ws: "alpha", product: "widget", id: "261208-090000-a1b2" } })
})

test("Stop and Start fresh in the row are marked for the agent's confirmation, as the owner's other writes are", async () => {
  await openList()
  const stop = screen.getByRole("button", { name: "Stop run 261208-090000-a1b2" })
  const fresh = screen.getByRole("button", { name: "Start fresh: run 261208-090000-a1b2's ask again" })
  expect(stop).toHaveAttribute("data-agent-confirm", "Stops run 261208-090000-a1b2: nothing more of it runs, and its open card is closed")
  expect(fresh).toHaveAttribute("data-agent-confirm", "Starts run 261208-090000-a1b2's ask again as a new run")
})

test("the run page's Stop and Start fresh are marked for the agent's confirmation too", async () => {
  await openRun()
  expect(screen.getByRole("button", { name: "Stop run 261208-090000-a1b2" })).toHaveAttribute("data-agent-confirm")
  expect(screen.getByRole("button", { name: "Start fresh: run 261208-090000-a1b2's ask again" })).toHaveAttribute("data-agent-confirm")
})

test("a failed agent step says why it failed, that it keeps no output file, shows its terminal, and the run opens on that step", async () => {
  const steps = runSteps().map((s) =>
    s.id === "review" ? { ...s, state: "failed" as const, reason: "its command exited 2: fatal: not a git repository" } : s,
  )
  one = run({ status: "parked", at: null, steps, said: "parked with the product agent" })
  term = pane({ live: false, open: null, text: "fatal: not a git repository", earlier: 0 })
  await openRun()
  expect(screen.getByRole("tab", { selected: true })).toHaveTextContent("Review")
  const panel = screen.getByRole("tabpanel")
  expect(within(panel).getByText("Why it failed")).toBeInTheDocument()
  expect(panel).toHaveTextContent("its command exited 2: fatal: not a git repository")
  await waitFor(() => expect(within(panel).getByRole("log", { name: "Agent terminal" })).toHaveTextContent("fatal: not a git repository"))
  expect(within(panel).getByText(/An agent step keeps no output file/)).toBeInTheDocument()
  expect(within(panel).queryByRole("button", { name: "Attach" })).toBeNull()
})

test("Attach opens the step's window command, names the agent and its window, and copies the exact command", async () => {
  const user = userEvent.setup()
  const writeText = vi.fn(async () => {})
  Object.defineProperty(navigator, "clipboard", { value: { writeText }, configurable: true })
  await openRun()
  await user.click(await screen.findByRole("button", { name: "Attach" }))
  const dialog = await screen.findByRole("dialog", { name: "Attach to widget-orch" })
  expect(dialog).toHaveTextContent("widget-orch is at step review, in Rex at rex/session:fake0001/block:fake0003.")
  await user.click(within(dialog).getByRole("button", { name: "Copy command" }))
  expect(writeText).toHaveBeenCalledWith("rex focus -s session:fake0001 block:fake0003")
  expect(await within(dialog).findByText("Copied.")).toBeInTheDocument()
})

test("the chips count the runs, and a pressed chip keeps only the runs it holds", async () => {
  const user = userEvent.setup()
  await openList()
  const rowsNamed = () => within(screen.getByRole("table", { name: "Runs" })).getAllByRole("row").slice(1).map((r) => r.querySelector("a")?.textContent)
  expect(screen.getByRole("button", { name: "Active 2" })).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Needs you 1" })).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Landed 1" })).toBeInTheDocument()
  await user.click(screen.getByRole("button", { name: "Landed 1" }))
  expect(screen.getByRole("button", { name: "Landed 1" })).toHaveAttribute("aria-pressed", "true")
  expect(rowsNamed()).toEqual(["Rename the settings page"])
  await user.click(screen.getByRole("button", { name: "Needs you 1" }))
  expect(rowsNamed()).toEqual(["Add a dark mode", "Rename the settings page"])
  await user.click(screen.getByRole("button", { name: "Landed 1" }))
  await user.click(screen.getByRole("button", { name: "Needs you 1" }))
  expect(rowsNamed()).toEqual(["Export the report as CSV", "Add a dark mode", "Rename the settings page"])
})

test("the pipelines' recurring jobs show read-only, with their trigger in cel's words", async () => {
  feed = runsFeed({ recurring: [{ ws: "alpha", product: "widget", id: "reviewer", about: "Reviews each PR head", trigger: "pr_head", runs_on: "host", profile: null, budget_usd: null }] })
  await openList()
  const jobs = await screen.findByRole("table", { name: "Recurring jobs" })
  expect(jobs).toHaveTextContent("reviewer")
  expect(jobs).toHaveTextContent("Reviews each PR head")
  expect(jobs).toHaveTextContent("each new head of each open PR")
  expect(screen.getByText(/Read-only: cel has no verb to switch a recurring job on or off/)).toBeInTheDocument()
  expect(within(jobs).queryByRole("switch")).toBeNull()
})

test("a product whose pipeline file does not read is named, not shown as having no recurring jobs", async () => {
  feed = runsFeed({
    recurring: [],
    products: [{ ws: "alpha", name: "widget", state: "read", pipeline: "invalid", problems: 1, jobs_read: false }],
  })
  await openList()
  expect(await screen.findByText("The recurring jobs of widget are not known: their pipeline file does not read (see Pipelines).")).toBeInTheDocument()
  expect(screen.queryByText(/No recurring jobs/)).toBeNull()
})

test("Start a run takes the owner to the Give work box", async () => {
  const user = userEvent.setup()
  await openList()
  await user.click(screen.getByRole("button", { name: "Start a run" }))
  expect(screen.getByRole("textbox", { name: "What you want built or fixed" })).toHaveFocus()
})

test("the Product menu keeps the runs of one product", async () => {
  const user = userEvent.setup()
  feed = runsFeed({
    runs: [
      runRow(),
      runRow({ ws: "beta", product: "gadget", id: "261208-100000-aaaa", status: "waiting", at: null, input: { request: "Gadget ask" }, said: "waiting on you" }),
    ],
  })
  const table = await openList()
  await user.click(screen.getByRole("combobox", { name: "Product" }))
  await user.click(await screen.findByRole("option", { name: "gadget (beta)" }))
  expect(within(table).getAllByRole("row").slice(1).map((r) => r.querySelector("a")?.textContent)).toEqual(["Gadget ask"])
})
