import { cleanup, render, screen, waitFor } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { afterEach, beforeEach, expect, test, vi } from "vitest"
import type { Home } from "../api"
import { App } from "../App"
import { clock } from "../format"
import type { PipelineFile, PipelinesFeed } from "../pipelines"
import { accountsFeed, decisionsFeed, home, newsFeed, pipelineFile, pipelinesFeed, shellFeed } from "./fixture"

// The page lines a copy saved before a restart adds (b108): the copy's age while the live read runs, the line gone once
// the live answer is in, a failed live read saying so with the copy's age, and Save held while a pipeline file is a copy.

const AS_OF = "2026-12-05T08:30:00.000Z"
const GOOD_AS_OF = "2026-12-05T07:15:00.000Z"

type Served = {
  home: Home | Error
  news: unknown
  decisions: unknown
  pipelines: PipelinesFeed
  file: PipelineFile
}
let served: Served
const posts: string[] = []

const copy = <T extends object>(v: T) => ({ ...v, saved: true, as_of: AS_OF, loading: ["fleet", "decisions", "prs", "approvals", "usage", "agents"] })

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
      if (u.startsWith("/api/v2/accounts")) return json(accountsFeed())
      if (u.startsWith("/api/v2/runs")) return json({ at: "2026-12-05T10:00:00.000Z", workspaces: [], latest: 0, products: [], runs: [], loading: [], unavailable: [], recurring: [] })
      if (u.startsWith("/api/v2/pulls")) return json({ at: "2026-12-05T10:00:00.000Z", workspaces: [], items: [], prs: [], loading: [], unavailable: [] })
      if (u.startsWith("/api/v2/checkpoint")) return json({ at: "2026-12-05T10:00:00.000Z", workspaces: [], loading: [], unavailable: [] })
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

test("Product from a copy says the box's age in its header", async () => {
  served.home = copy(home()) as Home
  open("/product?ws=alpha&product=widget")
  expect(await screen.findByText(`Reading the box again; this is the list from ${clock(AS_OF)}.`)).toBeTruthy()
  expect(screen.queryByText("Reading the agent roster.")).toBeNull()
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

test("Pipelines from a copy says the file's age and holds Save until the file is read", async () => {
  served.file = { ...pipelineFile(), saved: true, as_of: AS_OF, loading: ["pipeline"] } as PipelineFile
  open("/product?product=alpha%2Fwidget&tab=pipeline")
  expect(await screen.findByText(`Reading widget's pipeline file again; this is the file from ${clock(AS_OF)}.`)).toBeTruthy()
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
