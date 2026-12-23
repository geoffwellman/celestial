import { cleanup, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { beforeEach, expect, test, vi } from "vitest"
import type { Home } from "../api"
import { card, pulls } from "./pulls-fixture"
import settings from "../../../../../tests/fixtures/dash-v2/settings.json"
import { App } from "../App"
import type { TalkStatus } from "../talk"
import type { RunsFeed } from "../runs"
import type { PullCard } from "../prs"
import type { DecisionsFeed } from "../decisions"
import { backlogFeed, decisionList, decisionsFeed, home, pane, pipeline, pipelineFile, pipelinesFeed, run, runRow, runsFeed, shellFeed } from "./fixture"
import { openFromPalette } from "./palette-open"

let feed: Home = home()
let backlogOver: ReturnType<typeof backlogFeed> | null = null
// the merged PRs the landed count reads (state=merged), and the runs the spend reads
let merged: PullCard[] = []
let runsOver: Partial<RunsFeed> = {}
let decisionsOver: Partial<DecisionsFeed> = {}
const asked: string[] = []
const lands: { prs: { ws: string; repo: string; number: number }[] }[] = []
const held = new Set<"backlog" | "talk">() // feeds held unanswered, so their first read is still pending

const gadgetFile = () =>
  pipelineFile({
    ws: "beta",
    product: "gadget",
    file: "/ws/beta/.cel/pipelines/gadget.yaml",
    text: null,
    valid: false,
    pipeline: null,
    problems: [{ field: "(file)", reason: "does not exist: a product without a pipeline file has no pipeline" }],
    example: { text: "pipeline: celestial\nversion: 1\n", pipeline: pipeline({ product: "celestial" }) },
  })

const talkFeed = (): TalkStatus => ({
  at: "2026-12-05T10:00:00.000Z",
  provider: "gemini",
  label: "Gemini Live",
  configured: true,
  line: null,
  budget: { used: 0, cap: 20, resets: "2027-01-01", rate: 0.023, rate_source: "test", session_minutes: 10, session_usd: 0.23 },
  check: null,
  products: [
    { ws: "alpha", name: "widget", lead: true, to: ["lead", "orchestrator", "core"], talks: [] },
    { ws: "beta", name: "gadget", lead: false, to: ["orchestrator", "core"], talks: [] },
  ],
})

beforeEach(() => {
  feed = home()
  backlogOver = null
  asked.length = 0
  lands.length = 0
  merged = []
  runsOver = {}
  decisionsOver = {}
  held.clear()
  history.replaceState(null, "", "/")
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      const u = String(url)
      if (u.startsWith("/api/v2/settings")) return Response.json(settings)
      if (u.startsWith("/api/v2/pulls") && u.includes("state=merged")) return Response.json(pulls(merged, { state: "merged" }))
      if (u.startsWith("/api/v2/pulls")) return Response.json(pulls([
        ...feed.prs.map((p) => card({ ...p, summary: `Summary for ${p.repo}#${p.number}` })),
        card({ repo: "other", number: 9, product: "other", title: "Another product" }),
        card({ repo: "widget", number: 10, ws: "beta", product: "widget", title: "Same name elsewhere" }),
      ], { loading: feed.loading, unavailable: feed.unavailable }))
      if (u.startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (u.startsWith("/api/v2/accounts") || u.startsWith("/api/v2/skills")) return new Response("not in this test", { status: 503 })
      if (u.startsWith("/api/actions/land-all")) {
        if (init?.method !== "POST") return Response.json({ run: null })
        lands.push(JSON.parse(String(init.body)))
        return Response.json({ run: { started: "2026-12-17T08:00:00.000Z", finished: null, done: false, prs: [] } })
      }
      asked.push(u)
      if (u.startsWith("/api/v2/backlog")) return held.has("backlog") ? new Promise<Response>(() => {}) : Response.json(backlogOver ?? backlogFeed())
      if (u.startsWith("/api/v2/decisions")) return Response.json(decisionsFeed(decisionsOver))
      if (u.startsWith("/api/v2/pipelines?")) return Response.json(pipelinesFeed())
      if (u.startsWith("/api/v2/pipeline?")) return Response.json(u.includes("product=gadget") ? gadgetFile() : pipelineFile())
      if (u.startsWith("/api/v2/runs?")) return Response.json(runsFeed(runsOver))
      if (u.startsWith("/api/v2/run?")) return Response.json(run())
      if (u.startsWith("/api/v2/run-pane?")) return Response.json(pane())
      if (u.startsWith("/api/talk/status")) return held.has("talk") ? new Promise<Response>(() => {}) : Response.json(talkFeed())
      return Response.json(feed)
    })
  )
})

const openProduct = async (product: string, tab?: string) => {
  history.replaceState(null, "", `/product?product=${encodeURIComponent(product)}${tab ? `&tab=${tab}` : ""}`)
  render(<App />)
  return screen.findByRole("heading", { level: 1 })
}

test("a product's page opens on Overview: what waits on the owner, building now and ready to land, for that product only", async () => {
  await openProduct("alpha/widget")
  expect(screen.getByRole("tab", { name: "Overview" })).toHaveAttribute("aria-selected", "true")
  const needs = (await screen.findByRole("heading", { name: "Needs you" })).closest("section")!
  expect(within(needs).getByRole("link", { name: "Answer: widget#31: migration renames a column" }).getAttribute("href")).toContain("card=1001")
  expect(within(needs).queryByText("Pick a release name")).toBeNull()
  expect(await screen.findByText(/Sign-in remembers the last workspace/)).toBeInTheDocument()
  expect(screen.getByRole("heading", { name: "Ready to land" }).closest("section")).toHaveTextContent("widget#7 Add the widget")
})

test("the Overview of a product with nothing building says so, and shows the other product's asks only on its own page", async () => {
  await openProduct("beta/gadget")
  const needs = (await screen.findByRole("heading", { name: "Needs you" })).closest("section")!
  expect(await within(needs).findByRole("link", { name: "Answer: Pick a release name" })).toBeInTheDocument()
  expect(within(needs).queryByText("widget#31: migration renames a column")).toBeNull()
  expect(screen.getByRole("heading", { name: "Building now" }).closest("section")).toHaveTextContent("No item of gadget's backlog is building.")
  expect(screen.getByRole("heading", { name: "Ready to land" }).closest("section")).toHaveTextContent("No PR of gadget is approved at its head.")
})

test("the Backlog tab lists only this product's items, with no product picker", async () => {
  const user = userEvent.setup()
  await openProduct("alpha/widget")
  await user.click(screen.getByRole("tab", { name: "Backlog" }))
  expect(location.search).toBe("?product=alpha%2Fwidget&tab=backlog")
  expect(await screen.findByText("Sign-in remembers the last workspace")).toBeInTheDocument()
  expect(screen.queryByText("Offline queue for uploads")).toBeNull()
  expect(screen.queryByRole("combobox", { name: "Product" })).toBeNull()
})

test("the Runs tab shows this product's runs and asks for its own workspace's", async () => {
  await openProduct("alpha/widget", "runs")
  expect(await screen.findByRole("link", { name: /Add a dark mode/ })).toBeInTheDocument()
  expect(asked).toContain("/api/v2/runs?ws=alpha")
  expect(screen.queryByRole("region", { name: "Shared agents" })).toBeNull()
})

test("the Runs tab of a product with no run says so, and shows no run of another product", async () => {
  await openProduct("beta/gadget", "runs")
  expect(await screen.findByText(/No runs yet\./)).toBeInTheDocument()
  expect(screen.queryByRole("link", { name: /Add a dark mode/ })).toBeNull()
})

test("a run deep link cannot open another product's detail under this product", async () => {
  history.replaceState(null, "", "/product?product=alpha%2Fwidget&tab=runs&run=beta%2Fgadget%2F261208-091000-c3d4")
  render(<App />)
  await waitFor(() => expect(location.search).toBe("?product=alpha%2Fwidget&tab=runs"))
  expect(asked.some((url) => url.startsWith("/api/v2/run?"))).toBe(false)
})

test("picking a run on the Runs tab in All workspaces keeps the page in All workspaces", async () => {
  const user = userEvent.setup()
  await openProduct("alpha/widget", "runs")
  await user.click(await screen.findByRole("link", { name: /Add a dark mode/ }))
  await screen.findByRole("heading", { level: 1, name: /^Run 261208-091000-c3d4/ })
  const q = new URLSearchParams(location.search)
  expect([location.pathname, q.get("ws"), q.get("product"), q.get("tab"), q.get("run")]).toEqual(["/product", null, "alpha/widget", "runs", "alpha/widget/261208-091000-c3d4"])
  expect(screen.getByRole("combobox", { name: "Workspace" })).toHaveTextContent("All workspaces")
})

test("picking a run on the Runs tab in one workspace keeps that workspace", async () => {
  const user = userEvent.setup()
  history.replaceState(null, "", "/product?ws=alpha&product=alpha%2Fwidget&tab=runs")
  render(<App />)
  await user.click(await screen.findByRole("link", { name: /Add a dark mode/ }))
  await screen.findByRole("heading", { level: 1, name: /^Run 261208-091000-c3d4/ })
  expect(new URLSearchParams(location.search).get("ws")).toBe("alpha")
})

test("the Pull requests tab lists this product's PRs with their review", async () => {
  const user = userEvent.setup()
  await openProduct("alpha/widget")
  await user.click(screen.getByRole("tab", { name: "Pull requests" }))
  expect(await screen.findByText("Summary for widget#7")).toBeInTheDocument()
  expect(screen.getByText("Summary for widget#8")).toBeInTheDocument()
  expect(screen.queryByText("Another product")).toBeNull()
  expect(screen.queryByText("Same name elsewhere")).toBeNull()
  expect(screen.queryByRole("combobox", { name: "Product" })).toBeNull()
  await user.click(screen.getByRole("button", { name: "Has visuals" }))
  expect(location.pathname).toBe("/product")
  expect(Object.fromEntries(new URLSearchParams(location.search))).toMatchObject({ product: "alpha/widget", tab: "pulls", visuals: "1" })
})

test("the Pull requests tab of a product with no open PR says so", async () => {
  const user = userEvent.setup()
  await openProduct("beta/gadget")
  await user.click(screen.getByRole("tab", { name: "Pull requests" }))
  expect(await screen.findByText("No open PRs for gadget.")).toBeInTheDocument()
})

test("a failed product PR feed is unknown, not empty", async () => {
  feed = { ...home(), prs: [], unavailable: ["prs"] }
  await openProduct("alpha/widget", "pulls")
  expect(await screen.findByText(/PR lists could not be read/)).toBeInTheDocument()
  expect(screen.queryByText("No open PRs for widget.")).toBeNull()
})

test("the Agents tab lists this product's agents only", async () => {
  const user = userEvent.setup()
  await openProduct("alpha/widget")
  await user.click(screen.getByRole("tab", { name: "Agents" }))
  const list = await screen.findByRole("listbox", { name: "Agents for widget" })
  expect(within(list).getByRole("option", { name: /^widget-orch/ })).toBeInTheDocument()
  expect(within(list).queryByRole("option", { name: /gadget/ })).toBeNull()
})

test("an agent roster still reading is never shown as no agents: the tab and the Overview say it is reading", async () => {
  feed = { ...home(), agents: [], loading: ["agents"] }
  feed.products = feed.products.map((p) => ({ ...p, agents: { total: 0, working: 0, blocked: 0 } }))
  const user = userEvent.setup()
  await openProduct("alpha/widget")
  // the Overview's Lead and builder card says the roster is being read, never that an agent is absent
  const card = (await screen.findByRole("heading", { name: "Lead and builder" })).closest("section")!
  expect(card).toHaveTextContent("Reading the agent roster.")
  expect(card).not.toHaveTextContent("not running")
  await user.click(screen.getByRole("tab", { name: "Agents" }))
  expect(await screen.findByText("Reading the agent roster.")).toBeInTheDocument()
  expect(screen.queryByText(/No agents for widget/)).toBeNull()
})

test("a PR list still reading is never shown as no open PRs", async () => {
  feed = { ...home(), prs: [], loading: ["prs"] }
  const user = userEvent.setup()
  await openProduct("beta/gadget")
  await user.click(screen.getByRole("tab", { name: "Pull requests" }))
  expect(await screen.findByText("Reading the open PRs.")).toBeInTheDocument()
  expect(screen.queryByText("No open PRs for gadget.")).toBeNull()
})

test("the Pipeline tab is the product's own pipeline, and a product with no file says so with the example", async () => {
  await openProduct("alpha/widget", "pipeline")
  expect(await screen.findByRole("listbox", { name: /^Steps of widget's pipeline/ })).toBeInTheDocument()
  expect(screen.queryByRole("combobox", { name: "Product" })).toBeNull()
  history.replaceState(null, "", "/product?product=beta%2Fgadget&tab=pipeline")
  window.dispatchEvent(new PopStateEvent("popstate"))
  expect(await screen.findByRole("region", { name: "gadget has no pipeline file yet" })).toBeInTheDocument()
})

test("the Settings tab is the product's registry page, including its pipeline but no box controls", async () => {
  const user = userEvent.setup()
  await openProduct("alpha/widget")
  await user.click(screen.getByRole("tab", { name: "Settings" }))
  expect(await screen.findByRole("group", { name: "Lead agent" })).toBeInTheDocument()
  expect(screen.getByRole("group", { name: "Budget per run" })).toBeInTheDocument()
  expect(screen.queryByRole("group", { name: "Refuse new work below" })).toBeNull()
  expect(screen.queryByRole("navigation", { name: "Settings pages" })).toBeNull()
})

test("a lane whose turn ended on an error shows the error and when, on the Agents tab and in Settings, never as working", async () => {
  const user = userEvent.setup()
  const error = { message: "Connection error.", since: "2026-12-16T01:02:03.000Z" }
  feed = {
    ...home(),
    agents: home().agents.map((a) => (a.name === "widget-docs" ? { ...a, status: "error", error } : a)),
    products: home().products.map((p) =>
      p.name === "widget" ? { ...p, lanes: [{ name: "widget-docs", lane: "docs", status: "error", error }] } : p,
    ),
  }
  await openProduct("alpha/widget")
  await user.click(screen.getByRole("tab", { name: "Agents" }))
  const list = await screen.findByRole("listbox", { name: "Agents for widget" })
  const row = within(list).getByRole("option", { name: /^widget-docs/ })
  expect(row).toHaveTextContent("error")
  expect(row).not.toHaveTextContent("working")
  await user.click(row)
  const detail = screen.getByRole("region", { name: "widget-docs, detail" })
  expect(detail).toHaveTextContent("error since")
  expect(detail).toHaveTextContent("Connection error.")
  expect(detail).not.toHaveTextContent("working")
  await user.click(screen.getByRole("tab", { name: "Settings" }))
  expect(await screen.findByText(/widget-docs \(error since .*: Connection error\.\)/)).toBeInTheDocument()
})

test("a product not on this box says so plainly", async () => {
  await openProduct("alpha/nothing")
  expect(await screen.findByText("No product alpha/nothing on this box.")).toBeInTheDocument()
})

test("the rail's product opens its page, and the search reaches a product's page too", async () => {
  const user = userEvent.setup()
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  await user.click(within(screen.getByRole("region", { name: "Products in the rail" })).getByRole("link", { name: /widget/ }))
  expect(location.pathname).toBe("/product")
  expect(location.search).toBe("?product=alpha%2Fwidget")
  expect(await screen.findByRole("heading", { level: 1 })).toHaveTextContent(/^widget$/)
  await openFromPalette(user, "gadget (beta)")
  await waitFor(() => expect(location.search).toBe("?product=beta%2Fgadget"))
  await waitFor(() => expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent(/^gadget$/))
})

test("the workspace filter keeps a product's page and its tab, and the title and focus follow the product shown", async () => {
  const user = userEvent.setup()
  await openProduct("alpha/widget", "pulls")
  await waitFor(() => expect(document.title).toBe("widget - Celestial"))
  await user.click(screen.getByRole("combobox", { name: "Workspace" }))
  await user.click(await screen.findByRole("option", { name: "alpha" }))
  await waitFor(() => expect(location.search).toBe("?ws=alpha&product=alpha%2Fwidget&tab=pulls"))
  expect(location.pathname).toBe("/product")
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent(/^widget$/)
  await openFromPalette(user, "gadget (beta)")
  await waitFor(() => expect(document.title).toBe("gadget - Celestial"))
  await waitFor(() => expect(screen.getByRole("heading", { level: 1 })).toHaveFocus())
})

test("a product's page opens by its path, /product/<ws>/<name> or /product/<name>, as by its ?product= address", async () => {
  history.replaceState(null, "", "/product/alpha/widget")
  const { unmount } = render(<App />)
  expect(await screen.findByRole("heading", { level: 1 })).toHaveTextContent(/^widget$/)
  unmount()
  // a bare name: the one product of that name, its address made whole
  history.replaceState(null, "", "/product/gadget?tab=pulls")
  render(<App />)
  await waitFor(() => expect(location.search).toBe("?product=beta%2Fgadget&tab=pulls"))
  expect(location.pathname).toBe("/product")
  expect(await screen.findByRole("heading", { level: 1 })).toHaveTextContent(/^gadget$/)
  expect(screen.getByRole("tab", { name: "Pull requests" })).toHaveAttribute("aria-selected", "true")
})

test("a bare name that two workspaces share lists both to pick from, and an unknown one says so", async () => {
  feed = home({ products: [...home().products, { ...home().products[0], ws: "beta" }] })
  history.replaceState(null, "", "/product/widget")
  const { unmount } = render(<App />)
  expect(await screen.findByText("More than one workspace has a product called widget:")).toBeInTheDocument()
  expect(screen.getByRole("link", { name: "widget (alpha)" })).toHaveAttribute("href", "/product?product=alpha%2Fwidget")
  expect(screen.getByRole("link", { name: "widget (beta)" })).toHaveAttribute("href", "/product?product=beta%2Fwidget")
  expect(location.pathname).toBe("/product/widget")
  unmount()
  history.replaceState(null, "", "/product/nothing")
  const second = render(<App />)
  expect(await screen.findByText("No product nothing on this box.")).toBeInTheDocument()
  second.unmount()
  // a malformed escape in the path names no product, and the app still draws
  history.replaceState(null, "", "/product/%E0%A4%A")
  render(<App />)
  expect(await screen.findByText("No product given on this box.")).toBeInTheDocument()
})

test("a bare name the workspace filter does not hold says so, with the way to look in every workspace", async () => {
  feed = home({ products: home().products.filter((p) => p.ws === "alpha") })
  history.replaceState(null, "", "/product/gadget?ws=alpha")
  render(<App />)
  expect(await screen.findByText(/^No product gadget in alpha\./)).toBeInTheDocument()
  expect(screen.getByRole("link", { name: "Look in every workspace" })).toHaveAttribute("href", "/product?product=gadget")
})

test("the chooser's links keep every option the address carries, the product named first", async () => {
  feed = home({ products: [...home().products, { ...home().products[0], ws: "beta" }] })
  history.replaceState(null, "", "/product/widget?tab=pulls&show=approved&visuals=1")
  render(<App />)
  expect(await screen.findByText("More than one workspace has a product called widget:")).toBeInTheDocument()
  expect(screen.getByRole("link", { name: "widget (alpha)" })).toHaveAttribute("href", "/product?product=alpha%2Fwidget&tab=pulls&show=approved&visuals=1")
  expect(screen.getByRole("link", { name: "widget (beta)" })).toHaveAttribute("href", "/product?product=beta%2Fwidget&tab=pulls&show=approved&visuals=1")
})

test("the look-in-every-workspace link keeps the address's options and drops only the workspace filter", async () => {
  feed = home({ products: home().products.filter((p) => p.ws === "alpha") })
  history.replaceState(null, "", "/product/gadget?ws=alpha&tab=pulls&state=merged&days=90&visuals=1")
  render(<App />)
  expect(await screen.findByText(/^No product gadget in alpha\./)).toBeInTheDocument()
  expect(screen.getByRole("link", { name: "Look in every workspace" })).toHaveAttribute("href", "/product?product=gadget&tab=pulls&state=merged&days=90&visuals=1")
})

test("a Home card's link opens Pull requests showing only the approved or only the stuck PRs, with the way back to every PR", async () => {
  history.replaceState(null, "", "/product?product=alpha%2Fwidget&tab=pulls&show=approved")
  render(<App />)
  expect(await screen.findByText("Summary for widget#7")).toBeInTheDocument()
  expect(screen.queryByText("Summary for widget#8")).toBeNull()
  expect(screen.getByRole("link", { name: "Show every PR" })).toHaveAttribute("href", "/product?product=alpha%2Fwidget&tab=pulls")
})

// The stuck list is the same PRs Home counts: a draft conflicting PR is not stuck on either. Red first: before this rule the
// list showed the draft too, so its count and Home's disagreed.
test("the stuck list leaves out a draft PR, as Home's count does", async () => {
  const draft = { ...home().prs[1], number: 9, title: "WIP docs", draft: true }
  feed = home({ prs: [...home().prs, draft] })
  history.replaceState(null, "", "/product?product=alpha%2Fwidget&tab=pulls&show=stuck")
  render(<App />)
  expect(await screen.findByText("Summary for widget#8")).toBeInTheDocument()
  expect(screen.queryByText("Summary for widget#9")).toBeNull()
})

// THE OVERVIEW'S FIVE CARDS, as the mock's product page has them: no Agents card, its count sits in Lead and builder.
test("the Overview has the mock's five cards, each for this product", async () => {
  await openProduct("alpha/widget")
  for (const name of ["Needs you", "Building now", "Ready to land", "This week", "Lead and builder"]) {
    expect(await screen.findByRole("heading", { level: 2, name })).toBeInTheDocument()
  }
  expect(within(screen.getByRole("tabpanel")).getAllByRole("heading", { level: 2 })).toHaveLength(5)
})

test("This week counts items by their current verdict, set in the seven days before the backlog was read, for this product only", async () => {
  const base = backlogFeed()
  const verdict = (result: "accepted" | "rejected", at: string) => ({ result, by: "widget-lead", at, heads: {}, note: null, evidence: [] })
  backlogOver = {
    ...base,
    at: "2026-12-10T10:00:00.000Z",
    items: [
      { ...base.items[0], id: "w1", status: "accepted", verdict: verdict("accepted", "2026-12-09T10:00:00.000Z") },
      { ...base.items[0], id: "w2", status: "accepted", verdict: verdict("accepted", "2026-12-05T10:00:00.000Z") },
      { ...base.items[0], id: "w3", status: "rejected", verdict: verdict("rejected", "2026-12-08T10:00:00.000Z") },
      { ...base.items[0], id: "w4", status: "accepted", verdict: verdict("accepted", "2026-11-20T10:00:00.000Z") },
      { ...base.items[0], id: "g1", ws: "beta", product: "gadget", status: "accepted", verdict: verdict("accepted", "2026-12-09T10:00:00.000Z") },
    ],
  }
  await openProduct("alpha/widget")
  const week = (await screen.findByRole("heading", { name: "This week" })).closest("section")!
  await waitFor(() => expect(week).toHaveTextContent("2 accepted · 1 rejected"))
  expect(within(week).getByTitle(/a rejection a later accept replaced is not counted/)).toBeInTheDocument()
  expect(week).not.toHaveTextContent("Spend for one product")
})

test("Lead and builder names the product's two standing agents with their state, and links to Talk", async () => {
  await openProduct("alpha/widget")
  const card = (await screen.findByRole("heading", { name: "Lead and builder" })).closest("section")!
  await waitFor(() => expect(card).toHaveTextContent("widget-lead: not running"))
  expect(card).toHaveTextContent(/widget-orch: working/)
  expect(within(card).getByRole("link", { name: "Talk to widget" })).toHaveAttribute("href", "/talk?ws=alpha&product=alpha%2Fwidget")
})

test("Lead and builder never says an agent is not running when the agent roster could not be read", async () => {
  feed = { ...home(), agents: [], unavailable: ["agents"] }
  await openProduct("alpha/widget")
  const card = (await screen.findByRole("heading", { name: "Lead and builder" })).closest("section")!
  expect(card).toHaveTextContent("The agent roster could not be read, so this product's agents are unknown.")
  expect(card).not.toHaveTextContent("not running")
})

test("a product with no lead says no lead on Lead and builder, not that its lead is not running", async () => {
  await openProduct("beta/gadget")
  const card = (await screen.findByRole("heading", { name: "Lead and builder" })).closest("section")!
  await waitFor(() => expect(card).toHaveTextContent("gadget-lead: no lead"))
  expect(card).not.toHaveTextContent("gadget-lead: not running")
})

test("a product whose backlog could not be read says This week and Building are unknown, not zero", async () => {
  const base = backlogFeed()
  backlogOver = { ...base, products: [{ ws: "alpha", name: "widget", state: "unavailable", as_of: null, done: 0 }, base.products[1]], items: [] }
  await openProduct("alpha/widget")
  const week = (await screen.findByRole("heading", { name: "This week" })).closest("section")!
  const building = screen.getByRole("heading", { name: "Building now" }).closest("section")!
  await waitFor(() => expect(week).toHaveTextContent("The backlog could not be read, so this week is unknown."))
  expect(week).not.toHaveTextContent("0 accepted")
  await waitFor(() => expect(building).toHaveTextContent("The backlog could not be read, so what is building is unknown."))
  expect(building).not.toHaveTextContent("No item of widget's backlog is building.")
})

test("a product the backlog does not list says This week and Building are unknown, not zero", async () => {
  const base = backlogFeed()
  backlogOver = { ...base, products: [base.products[1]] }
  await openProduct("alpha/widget")
  const week = (await screen.findByRole("heading", { name: "This week" })).closest("section")!
  const building = screen.getByRole("heading", { name: "Building now" }).closest("section")!
  await waitFor(() => expect(week).toHaveTextContent("The backlog could not be read, so this week is unknown."))
  expect(week).not.toHaveTextContent("accepted")
  await waitFor(() => expect(building).toHaveTextContent("The backlog could not be read, so what is building is unknown."))
  expect(building).not.toHaveTextContent("No item of widget's backlog is building.")
})

test("while the backlog and the talk feed are first read, the cards say they are being read and the lead is unknown, never could-not-be-read or not running", async () => {
  held.add("backlog")
  held.add("talk")
  await openProduct("alpha/widget")
  const week = (await screen.findByRole("heading", { name: "This week" })).closest("section")!
  const building = screen.getByRole("heading", { name: "Building now" }).closest("section")!
  const lead = (await screen.findByRole("heading", { name: "Lead and builder" })).closest("section")!
  expect(week).toHaveTextContent("Reading the backlog.")
  expect(building).toHaveTextContent("Reading the backlog.")
  expect(lead).toHaveTextContent("widget-lead: unknown")
  expect(lead).not.toHaveTextContent("not running")
  expect(week).not.toHaveTextContent("could not be read")
  expect(building).not.toHaveTextContent("could not be read")
})

test("a cold backlog answer that still has this product loading says it is being read, never zero accepted or no item building", async () => {
  const base = backlogFeed()
  backlogOver = { ...base, loading: ["backlog:alpha"], products: [{ ws: "alpha", name: "widget", state: "loading", as_of: null, done: 0 }, base.products[1]], items: base.items.filter((i) => i.ws !== "alpha") }
  await openProduct("alpha/widget")
  const week = (await screen.findByRole("heading", { name: "This week" })).closest("section")!
  const building = screen.getByRole("heading", { name: "Building now" }).closest("section")!
  await waitFor(() => expect(week).toHaveTextContent("Reading the backlog."))
  expect(week).not.toHaveTextContent("0 accepted")
  expect(building).toHaveTextContent("Reading the backlog.")
  expect(building).not.toHaveTextContent("No item of widget's backlog is building.")
})

test("keyboard selection changes the product address and survives remount", async () => {
  const user = userEvent.setup()
  await openProduct("alpha/widget")
  screen.getByRole("tab", { name: "Overview" }).focus()
  await user.keyboard("{ArrowRight}{Enter}")
  expect(new URLSearchParams(location.search).get("tab")).toBe("backlog")
  expect(screen.getByRole("tab", { name: "Backlog" })).toHaveFocus()
  cleanup()
  render(<App />)
  expect(await screen.findByRole("tab", { name: "Backlog", selected: true })).toBeInTheDocument()
})

test("every tab is in the address: opening it by link, or reloading, shows the same tab", async () => {
  for (const [tab, label] of [["overview", "Overview"], ["backlog", "Backlog"], ["runs", "Runs"], ["pulls", "Pull requests"], ["agents", "Agents"], ["pipeline", "Pipeline"], ["settings", "Settings"]]) {
    history.replaceState(null, "", `/product?product=alpha%2Fwidget&tab=${tab}`)
    const view = render(<App />)
    await screen.findByRole("heading", { level: 1, name: "widget" })
    expect(screen.getByRole("tab", { name: label })).toHaveAttribute("aria-selected", "true")
    view.unmount()
  }
})

test("a bare product link keeps the tab and the pull request filters it carries, as it opens the product's page", async () => {
  history.replaceState(null, "", "/product/widget?tab=pulls&state=merged&days=90&visuals=1")
  render(<App />)
  await waitFor(() => expect(Object.fromEntries(new URLSearchParams(location.search))).toEqual({ product: "alpha/widget", tab: "pulls", state: "merged", days: "90", visuals: "1" }))
  expect(location.pathname).toBe("/product")
})
// Needs you shows three of this product's asks, then a link to all of them with their count, so a long list is never one column of cut titles
test("Needs you shows three of this product's asks, then a link to all of them with the count", async () => {
  const base = decisionList()[0]
  decisionsOver = { items: [1, 2, 3, 4, 5].map((n) => ({ ...base, id: `30${n}`, title: `Ask ${n} for the widget`, routine: false, route: { role: "lead", people: [], product: "widget" } })) }
  await openProduct("alpha/widget")
  const needs = (await screen.findByRole("heading", { name: "Needs you" })).closest("section")!
  await waitFor(() => expect(within(needs).getAllByRole("listitem")).toHaveLength(3))
  expect(within(needs).getByRole("link", { name: "All 5 waiting on you" })).toHaveAttribute("href", "/inbox?ws=alpha")
})

test("Needs you rows keep a long question's whole text, wrapped, and Answer opens its card in the Inbox", async () => {
  const long = `Decide whether the export keeps every column of the monthly report, including the ${"ones nobody reads, ".repeat(6).trim()}`
  decisionsOver = { items: decisionList().map((d) => (d.id === "1001" ? { ...d, title: long } : d)) }
  await openProduct("alpha/widget")
  const needs = (await screen.findByRole("heading", { name: "Needs you" })).closest("section")!
  const row = (await within(needs).findByText(long)).closest("li") as HTMLElement
  expect(row).toHaveTextContent(long)
  expect(within(needs).getByRole("link", { name: `Answer: ${long}` }).getAttribute("href")).toContain("card=1001")
})

test("Ready to land: Land opens cel's Land all for that one PR, and its confirm lands only that PR", async () => {
  const user = userEvent.setup()
  await openProduct("alpha/widget")
  const ready = (await screen.findByRole("heading", { name: "Ready to land" })).closest("section")!
  await user.click(await within(ready).findByRole("button", { name: "Land widget#7" }))
  const dialog = await screen.findByRole("dialog", { name: "Land widget#7" })
  const confirm = await within(dialog).findByRole("button", { name: "Land 1 PR" })
  await waitFor(() => expect(confirm).toBeEnabled())
  expect(confirm).toHaveAttribute("data-agent-confirm", "Lands 1 PR with cel pr land")
  await user.click(confirm)
  await waitFor(() => expect(lands).toEqual([{ prs: [{ ws: "alpha", repo: "widget", number: 7 }] }]))
})

test("a Ready to land PR whose checks are failing has a Land that is disabled and says why", async () => {
  feed = home({ prs: home().prs.map((p) => (p.number === 7 ? { ...p, checks: "failing" as const } : p)) })
  await openProduct("alpha/widget")
  const ready = (await screen.findByRole("heading", { name: "Ready to land" })).closest("section")!
  expect(await within(ready).findByRole("button", { name: "Land widget#7" })).toBeDisabled()
  expect(ready).toHaveTextContent("CI failing")
})

test("a long Ready to land row keeps its whole text in its title, with its Land beside it", async () => {
  const long = `Add the widget and every adapter the migration tool needs, including the ${"legacy import paths, ".repeat(5).trim()}`
  feed = home({ prs: home().prs.map((p) => (p.number === 7 ? { ...p, title: long } : p)) })
  await openProduct("alpha/widget")
  const ready = (await screen.findByRole("heading", { name: "Ready to land" })).closest("section")!
  const row = (await within(ready).findByText(`widget#7 ${long}`)).closest("li") as HTMLElement
  expect(row.firstElementChild).toHaveAttribute("title", `widget#7 ${long}`)
  expect(within(row).getByRole("button", { name: "Land widget#7" })).toBeInTheDocument()
})

test("This week counts the product's PRs landed in the seven days to the PR read, and the spend of its runs in the same week", async () => {
  const landed = (number: number, merged_at: string, product = "widget", ws = "alpha") =>
    card({ repo: "widget", number, ws, product, state: "merged", merged_at, title: `Landed ${number}` })
  merged = [landed(20, "2026-12-16T10:00:00.000Z"), landed(21, "2026-12-12T10:00:00.000Z"), landed(22, "2026-12-15T10:00:00.000Z", "gadget", "beta"), landed(23, "2026-12-09T10:00:00.000Z")]
  runsOver = {
    at: "2026-12-17T08:00:00.000Z",
    runs: [
      runRow({ id: "r1", cost_usd: 1.12, updated_at: "2026-12-16T09:00:00+00:00" }),
      runRow({ id: "r2", cost_usd: 0.88, updated_at: "2026-12-12T09:00:00+00:00" }),
      runRow({ id: "r3", cost_usd: 4, updated_at: "2026-12-01T09:00:00+00:00" }),
      runRow({ id: "r4", ws: "beta", product: "gadget", cost_usd: 9, updated_at: "2026-12-16T09:00:00+00:00" }),
      runRow({ id: "r5", cost_usd: null, updated_at: "2026-12-14T09:00:00+00:00" }),
    ],
  }
  await openProduct("alpha/widget")
  const week = (await screen.findByRole("heading", { name: "This week" })).closest("section")!
  await waitFor(() => expect(week).toHaveTextContent("2 landed"))
  await waitFor(() => expect(week).toHaveTextContent("Spend $2.00 on its runs"))
  expect(week).toHaveTextContent("1 run with no cost read")
  expect(week).toHaveTextContent("run cost; pool spend is per account")
})
