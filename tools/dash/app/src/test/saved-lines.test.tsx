import { cleanup, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { afterEach, beforeEach, expect, test, vi } from "vitest"
import type { Home } from "../api"
import { App } from "../App"
import { clock } from "../format"
import type { PipelineFile, PipelinesFeed } from "../pipelines"
import { accountsFeed, checkpointAnswer, checkpointFeed, decisionsFeed, home, newsFeed, pipeline, pipelineFile, pipelinesFeed, runRow, runsFeed, shellFeed, sharedFeed } from "./fixture"
import type { TalkStatus } from "../talk"
import { card, pulls } from "./pulls-fixture"

// The page lines a copy saved before a restart adds (b108): the copy's age while the live read runs, the line gone once
// the live answer is in, a failed live read saying so with the copy's age, and Save held while a pipeline file is a copy.

const AS_OF = "2026-12-05T08:30:00.000Z"
const GOOD_AS_OF = "2026-12-05T07:15:00.000Z"
const COPY_LINES = /^(Reading the box again|Still reading)/

type Served = {
  home: Home | Error
  news: unknown
  decisions: unknown
  pipelines: PipelinesFeed
  file: PipelineFile
  pulls: unknown
  runs: unknown
  shared: unknown
  checkpoint: unknown
  accounts: unknown
  talk: unknown
}
let served: Served
const posts: string[] = []

const copy = <T extends object>(v: T) => ({ ...v, saved: true, as_of: AS_OF, loading: ["fleet", "decisions", "prs", "approvals", "usage", "agents"] })
const talkStatus = (over: Partial<TalkStatus> = {}): TalkStatus => ({
  at: "2026-12-05T10:00:00.000Z", provider: "openai", label: "OpenAI", configured: true, line: null,
  budget: { used: 0, cap: 5, resets: "2027-01-01", rate: 0.1, rate_source: "box", session_minutes: 5, session_usd: 0.5 },
  check: null, voices: [], products: [], ...over,
} as TalkStatus)
// the one line every page says of a copy (copied.ts), and the copy's age
const READING = `Reading the box again; this is the answer from ${clock(AS_OF)}.`

afterEach(() => {
  cleanup()
  vi.useRealTimers()
  vi.unstubAllGlobals()
})

beforeEach(() => {
  served = {
    home: home(),
    news: newsFeed(),
    decisions: decisionsFeed(),
    pipelines: pipelinesFeed(),
    file: pipelineFile(),
    pulls: { at: AS_OF, workspaces: [], state: "open", prs: [], loading: [], unavailable: [], reasons: {} },
    runs: runsFeed(),
    shared: sharedFeed(),
    checkpoint: checkpointFeed(),
    accounts: accountsFeed(),
    talk: talkStatus(),
  }
  posts.length = 0
  localStorage.clear()
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      const u = String(url)
      if (init?.method === "POST") { posts.push(u); return Response.json({ ok: true }) }
      const json = (v: unknown, status = 200) => new Response(JSON.stringify(v), { status, headers: { "content-type": "application/json" } })
      if (u.startsWith("/api/v2/shell")) return json(shellFeed())
      if (u.startsWith("/api/v2/home")) { if (served.home instanceof Error) throw served.home; return json(served.home) }
      if (u.startsWith("/api/v2/news")) return json(served.news)
      if (u.startsWith("/api/v2/decisions")) return json(served.decisions)
      if (u.startsWith("/api/v2/pipelines")) return json(served.pipelines)
      if (u.startsWith("/api/v2/pipeline?")) return json(served.file)
      if (u.startsWith("/api/v2/accounts")) return json(served.accounts)
      if (u.startsWith("/api/v2/runs")) return json(served.runs)
      if (u.startsWith("/api/v2/shared")) return json(served.shared)
      if (u.startsWith("/api/v2/pulls")) return json(served.pulls)
      if (u.startsWith("/api/v2/checkpoint/")) return checkpointAnswer(u)
      if (u.startsWith("/api/v2/checkpoint")) return json(served.checkpoint)
      if (u.startsWith("/api/talk/status")) return json(served.talk)
      if (u.startsWith("/api/v2/backlog")) return json({ at: "2026-12-05T10:00:00.000Z", workspaces: [], products: [], items: [], loading: [], unavailable: [], counted: {} })
      return json({ at: "2026-12-05T10:00:00.000Z", workspaces: [], items: [], prs: [], products: [], runs: [], loading: [], unavailable: [] })
    })
  )
})

// the page is drawn at its path; the poll that follows a loading answer runs every 2 s
const open = (path: string) => { history.replaceState(null, "", path); return render(<App />) }

test("Home from a copy says the copy's age and that the box is read again", async () => {
  served.home = copy(home()) as Home
  open("/")
  expect(await screen.findByText(`Reading the box again; this is the answer from ${clock(AS_OF)}.`)).toBeTruthy()
})

test("Home's copy line goes once the live answer is in", async () => {
  served.home = copy(home()) as Home
  open("/")
  await screen.findByText(new RegExp(`this is the answer from ${clock(AS_OF)}`))
  served.home = home()
  await waitFor(() => expect(screen.queryByText(new RegExp(`this is the answer from ${clock(AS_OF)}`))).toBeNull(), { timeout: 8000 })
})

test("Home says a failed live read with the copy's age of the last good answer", async () => {
  served.home = { ...copy(home()), unavailable: ["prs:widget"], last_good_as_of: GOOD_AS_OF, saved: false, loading: [] } as Home
  open("/")
  expect(await screen.findByText(`A read failed; the last good answer is from ${clock(GOOD_AS_OF)}.`)).toBeTruthy()
})

test("Inbox from a copy says the list's age, until the live answer is in", async () => {
  const line = new RegExp(`Reading decisions again; this is the list from ${clock(AS_OF)}`)
  served.decisions = { ...decisionsFeed(), at: AS_OF, saved: true, as_of: AS_OF, loading: ["decisions"] }
  open("/inbox")
  expect(await screen.findByText(line)).toBeTruthy()
  served.decisions = decisionsFeed()
  await waitFor(() => expect(screen.queryByText(line)).toBeNull(), { timeout: 8000 })
})

test("Activity from a copy says the list's age", async () => {
  served.news = copy(newsFeed())
  open("/activity")
  expect(await screen.findByText(`Reading what happened again; this is the list from ${clock(AS_OF)}.`)).toBeTruthy()
})

test("Agents from a copy says the list's age in its header", async () => {
  served.home = copy(home()) as Home
  open("/agents")
  expect(await screen.findByText(`Reading the agents again; this is the list from ${clock(AS_OF)}.`)).toBeTruthy()
  // and the list it speaks of is there, not a line that the agents are being read
  expect(screen.getAllByText(home().agents[0].name).length).toBeGreaterThan(0)
  expect(screen.queryByText("Reading the agent roster.")).toBeNull()
})

test("a roster read again keeps its agents on Agents and on the product's page", async () => {
  served.home = { ...home(), loading: ["agents"] } as Home
  open("/agents")
  expect((await screen.findAllByText(home().agents[0].name)).length).toBeGreaterThan(0)
  expect(screen.queryByText("Reading the agent roster.")).toBeNull()
  cleanup()
  open("/product?ws=alpha&product=widget")
  const card = (await screen.findByRole("heading", { name: "Lead and builder" })).closest("section")!
  expect(card).toHaveTextContent("widget-orch")
  expect(card).not.toHaveTextContent("Reading the agent roster.")
})

test("Agents with nothing in yet still says they are being read", async () => {
  served.home = { ...home(), agents: [], loading: ["agents"] } as Home
  open("/agents")
  expect(await screen.findByText("Reading the agent roster.")).toBeTruthy()
})

test("Product from a copy says the box's age, on its overview and its agents", async () => {
  served.home = copy(home()) as Home
  open("/product?ws=alpha&product=widget")
  expect(await screen.findByText(`Reading the box again; this is the list from ${clock(AS_OF)}.`)).toBeTruthy()
  expect(screen.queryByText("Reading the agent roster.")).toBeNull()
  cleanup()
  open("/product?ws=alpha&product=widget&tab=agents")
  expect(await screen.findByText(`Reading the box again; this is the list from ${clock(AS_OF)}.`)).toBeTruthy()
})

// one slow source: the rest is live, and only what is still read comes from the copy
const partly = (...parts: string[]) => ({ ...home(), as_of: AS_OF, from_copy: parts, loading: parts }) as Home

test("Home names only the parts that still come from the copy, with their time", async () => {
  served.home = partly("prs:widget", "usage")
  open("/")
  expect(await screen.findByText(`Shown from ${clock(AS_OF)} until it is read: open PRs of widget, usage.`)).toBeTruthy()
  expect(screen.queryByText(/Reading the box again/)).toBeNull()
})

test("Agents and a product's page say so only for the parts they show", async () => {
  served.home = partly("agents")
  open("/agents")
  expect(await screen.findByText(`Still reading the agent roster; shown from ${clock(AS_OF)}.`)).toBeTruthy()
  cleanup()
  served.home = partly("prs:widget")
  open("/product?ws=alpha&product=widget")
  expect(await screen.findByText(`Still reading open PRs of widget; shown from ${clock(AS_OF)}.`)).toBeTruthy()
  cleanup()
  open("/agents")
  expect((await screen.findAllByText(home().agents[0].name)).length).toBeGreaterThan(0)
  expect(screen.queryByText(/shown from/)).toBeNull()
})

test("Hosts and Accounts give the time of a balance and of usage that come from a copy", async () => {
  served.home = copy(home()) as Home
  open("/hosts")
  expect(await screen.findByText(`$12.50 left, as of ${clock(AS_OF)}`)).toBeTruthy()
  cleanup()
  open("/accounts")
  expect(await screen.findByText(`Reading usage again; this is from ${clock(AS_OF)}.`)).toBeTruthy()
  cleanup()
  served.home = home()
  open("/hosts")
  expect(await screen.findByText("$12.50 left")).toBeTruthy()
})

test("the rail's counts carry an age while they come from a copy, and only those", async () => {
  const h = home()
  const age = /· \d+(s|m|h|d)$/
  served.home = copy(h) as Home
  open("/")
  await screen.findByText(/Reading the box again/)
  const link = (name: string) => screen.getByRole("link", { name: new RegExp(`^${name}`) })
  expect(link("Pull requests")).toHaveTextContent(age)
  expect(link("Agents")).toHaveTextContent(age)
  expect(screen.getByRole("heading", { name: /^Products/ })).toHaveTextContent(age)
  served.home = partly("prs")
  await waitFor(() => expect(link("Agents")).not.toHaveTextContent(age), { timeout: 8000 })
  expect(link("Pull requests")).toHaveTextContent(age)
  served.home = h
  await waitFor(() => expect(link("Pull requests")).not.toHaveTextContent(age), { timeout: 8000 })
  expect(screen.getByRole("heading", { name: /^Products/ })).not.toHaveTextContent(age)
})

// b272: the six pages' copies say the same thing with the copy's time, and what they would act on waits for the live answer
test("the Runs list from a copy says the box is read again, with the copy's time", async () => {
  served.runs = { ...runsFeed(), saved: true, as_of: AS_OF, loading: ["runs"] }
  open("/runs")
  expect(await screen.findByText(READING)).toBeTruthy()
})

test("a run's Stop and Start fresh wait while the list is a copy, and come back with the live answer", async () => {
  const run = runRow({ id: "261208-091500-aaaa", status: "running" })
  served.runs = { ...runsFeed({ runs: [run] }), saved: true, as_of: AS_OF, loading: ["runs"] }
  open("/runs")
  expect(await screen.findByText(READING)).toBeTruthy()
  expect(screen.getByRole("button", { name: `Stop run ${run.id}` })).toBeDisabled()
  expect(screen.getByRole("button", { name: `Start fresh: run ${run.id}'s ask again` })).toBeDisabled()
  served.runs = runsFeed({ runs: [run] })
  await waitFor(() => expect(screen.queryByText(READING)).toBeNull(), { timeout: 8000 })
  expect(screen.getByRole("button", { name: `Stop run ${run.id}` })).toBeEnabled()
  expect(screen.getByRole("button", { name: `Start fresh: run ${run.id}'s ask again` })).toBeEnabled()
})

test("a workspace whose runs still come from the copy is named, and holds only its own runs", async () => {
  const live = runRow({ ws: "alpha", id: "261208-091500-aaaa", status: "running" })
  const slow = runRow({ ws: "beta", product: "gadget", id: "261208-091500-bbbb", status: "running" })
  served.runs = { ...runsFeed({ runs: [live, slow] }), from_copy: ["runs:beta"], as_of: AS_OF, loading: ["runs:beta"] }
  open("/runs")
  expect(await screen.findByText(`Still reading runs of beta; shown from ${clock(AS_OF)}.`)).toBeTruthy()
  expect(screen.getByRole("button", { name: `Stop run ${slow.id}` })).toBeDisabled()
  expect(screen.getByRole("button", { name: `Stop run ${live.id}` })).toBeEnabled()
})

test("the Risk checkpoint from a copy says the box is read again, with the copy's time", async () => {
  served.checkpoint = { ...checkpointFeed(), saved: true, as_of: AS_OF, loading: ["checkpoint"] }
  open("/risk")
  expect(await screen.findByText(READING)).toBeTruthy()
})

test("Accounts from a copy says the box is read again, holds Save and Apply until the live answer, then frees them", async () => {
  const applied = { ...accountsFeed(), applied: true, apply_waits: false }
  served.accounts = { ...applied, saved: true, as_of: AS_OF, loading: ["gateway", "usage"] }
  open("/accounts")
  expect(await screen.findByText(READING)).toBeTruthy()
  for (const b of await screen.findAllByRole("button", { name: /^(Save|Apply)$/ })) {
    // held, and drawn held: the library dims what carries data-disabled
    expect(b.getAttribute("aria-disabled")).toBe("true")
    expect(b.hasAttribute("data-disabled")).toBe(true)
  }
  // what the saved pools are is not claimed of a copy: the buttons say what they wait for
  expect(screen.getByText("Waits until the box is read again.")).toBeTruthy()
  expect(screen.queryByText(/^(Nothing to save|Already applied)/)).toBeNull()
  expect(posts).toEqual([])
  served.accounts = applied
  await waitFor(() => expect(screen.queryByText(READING)).toBeNull(), { timeout: 8000 })
  expect(screen.getByText(/^Nothing to save/)).toBeTruthy()
  expect(screen.getByText("Already applied.")).toBeTruthy()
})

test("Talk from a copy says the box is read again, with the copy's time", async () => {
  served.talk = talkStatus({ saved: true, as_of: AS_OF, loading: ["talk"] } as Partial<TalkStatus>)
  open("/talk")
  expect(await screen.findByText(READING)).toBeTruthy()
})

test("the PR page from a copy says the box is read again, and Land waits for the live answer", async () => {
  // a PR that could land: only the copy holds it
  const ready = card({ repo: "widget", number: 100, title: "A change", review: "APPROVED", checks: "green", mergeable: "MERGEABLE" })
  served.pulls = { ...pulls([ready]), saved: true, as_of: AS_OF, loading: ["pulls"] }
  open(`/pr?pr=${encodeURIComponent("alpha/widget#100")}`)
  expect(await screen.findByText(READING)).toBeTruthy()
  expect(await screen.findByRole("button", { name: "Land" })).toBeDisabled()
  served.pulls = pulls([ready])
  await waitFor(() => expect(screen.queryByText(READING)).toBeNull(), { timeout: 8000 })
  expect(screen.getByRole("button", { name: "Land" })).toBeEnabled()
})

// b272 (finish): every reader of a copy says the time once and holds what it would act on until the live answer is in.
const cardOf = async (name: string) => (await screen.findByRole("link", { name: new RegExp(`^${name}$`) })).closest("li") as HTMLElement

test("the Pull requests list from a copy says the box is read again, and Land and Ask to rebase wait for the live answer", async () => {
  const ready = card({ repo: "widget", number: 101, title: "Ready change", review: "APPROVED", checks: "green", mergeable: "MERGEABLE" })
  const conflicting = card({ repo: "widget", number: 102, title: "Conflicting change", review: "REVIEW_REQUIRED", mergeable: "CONFLICTING" })
  served.pulls = { ...pulls([ready, conflicting]), saved: true, as_of: AS_OF, loading: ["pulls"] }
  open("/pulls")
  expect(await screen.findByText(READING)).toBeTruthy()
  expect(screen.queryByText("Reading the open PRs.")).toBeNull()
  expect(within(await cardOf("widget#101")).getByRole("button", { name: "Land" })).toBeDisabled()
  expect(within(await cardOf("widget#102")).getByRole("button", { name: "Ask to rebase" })).toBeDisabled()
  expect(posts).toEqual([])
  served.pulls = pulls([ready, conflicting])
  await waitFor(() => expect(screen.queryByText(READING)).toBeNull(), { timeout: 8000 })
  expect(within(await cardOf("widget#101")).getByRole("button", { name: "Land" })).toBeEnabled()
})

test("a copied PR with its pictures still to read says so on the list, not that it has none", async () => {
  const pictured = card({ repo: "widget", number: 103, ui: true, visuals: [], visuals_copied: true })
  served.pulls = { ...pulls([pictured]), saved: true, as_of: AS_OF, loading: ["pulls"] }
  open("/pulls")
  const row = await cardOf("widget#103")
  expect(within(row).getByText("The pictures are still being read.")).toBeTruthy()
  expect(within(row).queryByText(/No visuals|No screenshots/)).toBeNull()
})

test("a copied PR's page says its pictures are still being read, and offers no ask for them", async () => {
  const pictured = card({ repo: "widget", number: 104, ui: true, visuals: [], visuals_copied: true })
  served.pulls = { ...pulls([pictured]), saved: true, as_of: AS_OF, loading: ["pulls"] }
  open(`/pr?pr=${encodeURIComponent("alpha/widget#104")}`)
  expect(await screen.findByText("The pictures are still being read.")).toBeTruthy()
  expect(screen.queryByRole("button", { name: "Ask for visuals" })).toBeNull()
  expect(screen.queryByText("No screenshots or video attached.")).toBeNull()
})

test("Home says once the time of the runs and accounts it shows from a copy", async () => {
  served.runs = { ...runsFeed(), saved: true, as_of: AS_OF, loading: ["runs"] }
  served.accounts = { ...accountsFeed(), saved: true, as_of: AS_OF, loading: ["gateway", "usage"] }
  open("/")
  expect(await screen.findByText(`Shown from ${clock(AS_OF)} until it is read: runs, accounts.`)).toBeTruthy()
  expect(screen.getAllByText(new RegExp(clock(AS_OF))).length).toBe(1)
})

test("Land on a product's overview waits while the list is Home's copy, and comes back with the live answer", async () => {
  served.home = copy(home()) as Home
  open("/product?ws=alpha&product=widget")
  expect(await screen.findByRole("button", { name: "Land widget#7" })).toBeDisabled()
  expect(screen.getByText("Waits until the box is read again.")).toBeTruthy()
  served.home = home()
  await waitFor(() => expect(screen.getByRole("button", { name: "Land widget#7" })).toBeEnabled(), { timeout: 8000 })
  expect(posts).toEqual([])
})

test("Home on its copy with older runs says one line, with the oldest time", async () => {
  served.home = copy(home()) as Home
  served.runs = { ...runsFeed(), saved: true, as_of: GOOD_AS_OF, loading: ["runs"] }
  open("/")
  expect(await screen.findByText(`Reading the box again; this is the answer from ${clock(GOOD_AS_OF)}.`)).toBeTruthy()
  expect(screen.queryByText(new RegExp(clock(AS_OF)))).toBeNull()
  expect(screen.queryByText(/^Shown from/)).toBeNull()
})

test("an agent's Restart and a reviewer's Stop wait while the roster is a copy, on Agents and on the product's page", async () => {
  const user = userEvent.setup()
  for (const path of ["/agents?ws=alpha", "/product?ws=alpha&product=widget&tab=agents"]) {
    served.home = copy(home()) as Home
    open(path)
    const actions = await screen.findByRole("group", { name: "Actions for widget-orch" })
    expect(within(actions).getByRole("button", { name: "Restart" })).toBeDisabled()
    expect(within(actions).getByText("Waits until the box is read again.")).toBeTruthy()
    expect(within(actions).getByRole("button", { name: "Message" })).toBeEnabled()
    await user.click(screen.getByRole("option", { name: /^widget-pr-8-review/ }))
    expect(within(screen.getByRole("group", { name: "Actions for widget-pr-8-review" })).getByRole("button", { name: "Stop" })).toBeDisabled()
    served.home = home()
    await waitFor(() => expect(screen.getByRole("button", { name: "Stop" })).toBeEnabled(), { timeout: 8000 })
    expect(screen.queryByText("Waits until the box is read again.")).toBeNull()
    cleanup()
  }
  expect(posts).toEqual([])
}, 20000)

// a page's Land dialog left open while the dashboard restarts: what it would land is then from a copy
test("a Land dialog open across a restart waits on every page that has one", async () => {
  const user = userEvent.setup()
  const ready = card({ repo: "widget", number: 7, title: "Add the widget", review: "APPROVED", checks: "green", mergeable: "MERGEABLE" })
  for (const path of ["/", "/product?ws=alpha&product=widget", "/pulls", `/pr?pr=${encodeURIComponent("alpha/widget#7")}`]) {
    // live, with one slow part, so the page asks again in 2 s
    served.home = { ...home(), loading: ["usage"] }
    served.pulls = { ...pulls([ready]), loading: ["checkpoint"] }
    open(path)
    await user.click((await screen.findAllByRole("button", { name: /^Land( widget#7)?$/ }))[0])
    const dialog = await screen.findByRole("dialog", { name: "Land widget#7" })
    expect(within(dialog).queryByText("Waits until the box is read again.")).toBeNull()
    served.home = copy(home()) as Home
    served.pulls = { ...pulls([ready]), saved: true, as_of: AS_OF, loading: ["pulls"] }
    expect(await within(dialog).findByText("Waits until the box is read again.", {}, { timeout: 8000 })).toBeTruthy()
    cleanup()
  }
}, 40000)

test("a product's overview drawn from several copies says it once, with the oldest time", async () => {
  served.home = copy(home()) as Home
  served.runs = { ...runsFeed(), saved: true, as_of: GOOD_AS_OF, loading: ["runs"] }
  open("/product?ws=alpha&product=widget")
  expect(await screen.findByText(`Reading the box again; this is the list from ${clock(GOOD_AS_OF)}.`)).toBeTruthy()
  expect(screen.getAllByText(COPY_LINES).length).toBe(1)
})

test("a product's Pipeline, Runs and Pull requests tabs each say their own copy's time, once", async () => {
  served.home = copy(home()) as Home
  served.file = { ...pipelineFile(), saved: true, as_of: AS_OF, loading: ["pipeline"] } as PipelineFile
  served.runs = { ...runsFeed(), saved: true, as_of: AS_OF, loading: ["runs"] }
  served.pulls = { ...pulls([card({ repo: "widget", number: 101 })]), saved: true, as_of: AS_OF, loading: ["pulls"] }
  for (const tab of ["pipeline", "runs", "pulls"]) {
    open(`/product?product=alpha%2Fwidget&tab=${tab}`)
    expect(await screen.findByText(READING)).toBeTruthy()
    expect(screen.getAllByText(COPY_LINES).length).toBe(1)
    cleanup()
  }
})

test("Product says the time of the runs it shows from a copy", async () => {
  served.runs = { ...runsFeed(), saved: true, as_of: AS_OF, loading: ["runs"] }
  open("/product?ws=alpha&product=widget")
  expect(await screen.findByText(`Reading the box again; this is the list from ${clock(AS_OF)}.`)).toBeTruthy()
})

test("Hosts says the time of the model accounts' usage that comes from a copy", async () => {
  served.accounts = { ...accountsFeed(), saved: true, as_of: AS_OF, loading: ["gateway", "usage"] }
  open("/hosts")
  expect(await screen.findByText(`Usage shown from ${clock(AS_OF)} until it is read.`)).toBeTruthy()
})

test("Pipelines says the time of the shared agents it names from a copy", async () => {
  const base = pipeline()
  const named = { ...base.steps[0], id: "shared-review", name: "Shared review", owner: "shared:scout-1" }
  served.file = { ...pipelineFile(), pipeline: { ...base, steps: [...base.steps, named] } } as PipelineFile
  served.shared = { ...sharedFeed(), saved: true, as_of: AS_OF, loading: ["shared"] }
  open("/product?product=alpha%2Fwidget&tab=pipeline")
  expect(await screen.findByText(`Shared agents shown from ${clock(AS_OF)} until they are read.`)).toBeTruthy()
})

test("Accounts holds its switches only for the gateway: usage from a copy alone does not hold them", async () => {
  served.accounts = { ...accountsFeed(), from_copy: ["usage"], as_of: AS_OF, loading: ["usage"] }
  open("/accounts")
  const switches = await screen.findAllByRole("switch")
  expect(switches.length).toBeGreaterThan(0)
  for (const s of switches) expect(s.getAttribute("aria-disabled")).not.toBe("true")
})

// a feed that has not answered: every other one does
const unanswered = (path: string) => {
  const base = globalThis.fetch
  vi.stubGlobal("fetch", vi.fn((url: string, init?: RequestInit) => (String(url).startsWith(path) ? new Promise<Response>(() => {}) : base(url, init))))
}

test("the Pipeline panel asks for the file at once, not after the list of products", async () => {
  unanswered("/api/v2/pipelines")
  open("/product?product=alpha%2Fwidget&tab=pipeline")
  expect(await screen.findByRole("tab", { name: "YAML" }, { timeout: 4000 })).toBeTruthy()
})

test("a product's Pipeline and Runs tabs are drawn from the address, before Home's answer; what needs Home says it is read", async () => {
  unanswered("/api/v2/home")
  open("/product?product=alpha%2Fwidget&tab=pipeline")
  expect(await screen.findByRole("tab", { name: "YAML" }, { timeout: 4000 })).toBeTruthy()
  expect(screen.getByRole("heading", { level: 1, name: "widget" })).toBeTruthy()
  cleanup()
  open("/product?product=alpha%2Fwidget&tab=runs")
  expect(await screen.findByRole("table", { name: "Runs" })).toBeTruthy()
  cleanup()
  for (const tab of ["overview", "pulls", "agents"]) {
    open(`/product?product=alpha%2Fwidget&tab=${tab}`)
    expect(await screen.findByText("Reading the product.")).toBeTruthy()
    cleanup()
  }
})

test("a product the address names and this box has not got is said once Home has answered", async () => {
  open("/product?product=alpha%2Fgone&tab=pipeline")
  expect(await screen.findByText("No product alpha/gone on this box.")).toBeTruthy()
  expect(screen.queryByRole("tab", { name: "Pipeline" })).toBeNull()
})

test("Pipelines from a copy says the file's age and holds Save until the file is read", async () => {
  served.file = { ...pipelineFile(), saved: true, as_of: AS_OF, loading: ["pipeline"] } as PipelineFile
  open("/product?product=alpha%2Fwidget&tab=pipeline")
  expect(await screen.findByText(`Reading the box again; this is the answer from ${clock(AS_OF)}.`)).toBeTruthy()
  expect(await screen.findByText("Save waits until the box is read again.")).toBeTruthy()
  // a draft typed over the copy: the editor is dirty, so Save would be offered were the file not a copy
  const user = userEvent.setup()
  await user.click(await screen.findByRole("tab", { name: "YAML" }))
  const box = await screen.findByLabelText(/pipeline file \(YAML\)/)
  await user.type(box, "\n# a note")
  const save = await screen.findByRole("button", { name: /^Save/ })
  // the button is focusable while disabled, so the disabled state is aria-disabled
  expect(save.hasAttribute("disabled") || save.getAttribute("aria-disabled") === "true").toBe(true)
  expect(posts).toEqual([])
})
