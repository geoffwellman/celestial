import { render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { createAgent } from "@ui-sdk/react/agent"
import { beforeAll, beforeEach, expect, test, vi } from "vitest"
import { resetMarked, type NewsFeed } from "../activity"
import { App } from "../App"
import { decisionsFeed, home, newsFeed, runsFeed, shellFeed } from "./fixture"

const agent = createAgent({ allow: () => true })
let news: NewsFeed | Error = newsFeed()
const asked: string[] = []
const posts: string[] = []

beforeAll(() => {
  document.head.append(Object.assign(document.createElement("meta"), { name: "cel-csrf-token", content: "page-token-123" }))
})

beforeEach(() => {
  news = newsFeed()
  asked.length = 0
  posts.length = 0
  resetMarked()
  history.replaceState(null, "", "/activity")
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      const u = String(url)
      if (init?.method === "POST") {
        posts.push(u)
        return new Response("", { status: 200 })
      }
      asked.push(u)
      if (u.startsWith("/api/v2/news")) {
        if (news instanceof Error) throw news
        return Response.json(news)
      }
      if (u.startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (u.startsWith("/api/v2/decisions")) return Response.json(decisionsFeed())
      if (u.startsWith("/api/v2/runs")) return Response.json(runsFeed())
      if (u.startsWith("/api/v2/accounts") || u.startsWith("/api/v2/skills")) return new Response("not in this test", { status: 503 })
      return Response.json(home())
    }),
  )
})

const rows = () => within(screen.getByRole("list", { name: "Activity" })).getAllByRole("listitem")
const opened = async () => {
  render(<App />)
  return screen.findByRole("list", { name: "Activity" })
}

test("Activity lists what happened newest first, with the Since you last looked marker above what is new", async () => {
  await opened()
  expect(asked).toContain("/api/v2/news?ws=all")
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("Activity")
  expect(rows().map((r) => r.textContent)).toEqual([
    expect.stringContaining("Since you last looked"),
    expect.stringContaining("widget#6 merged: Add the export"),
    expect.stringContaining("decision asked: Pick a release name"),
    "Earlier",
    expect.stringContaining("Item added: b2 Export the report as CSV"),
    expect.stringContaining("widget run finished"),
    expect.stringContaining("gadget-orch is blocked"),
    expect.stringContaining("widget#30 landed"),
  ])
  expect(rows()[0]).toHaveTextContent("2 new rows")
  expect(rows()[1]).toHaveTextContent("landed")
  expect(rows()[2]).toHaveTextContent("ask")
  expect(rows()[4]).toHaveTextContent("item added")
  expect(rows()[6]).toHaveTextContent("incident")
  expect(rows()[7]).toHaveTextContent("notice")
})

// A row's text is plain, not a blue underlined link: its link is still a link for the keyboard and a screen reader. The
// product it is about sits beneath the text, and the tag says the kind in words, so colour is never the only sign.
test("an Activity row shows its text plain, its product beneath, and a tag that names its kind", async () => {
  await opened()
  const landed = rows()[1]
  expect(within(landed).getByRole("link", { name: "widget#6 merged: Add the export" })).toBeInTheDocument()
  expect(within(landed).getByText("widget", { selector: ".act-product" })).toBeInTheDocument()
  expect(within(landed).getByText("landed", { selector: ".tag" })).toHaveAttribute("data-kind", "landed")
  expect(within(rows()[6]).getByText("incident", { selector: ".tag" })).toHaveAttribute("data-kind", "incident")
})

test("the rail's Activity shows how many rows are new, and none when nothing is", async () => {
  render(<App />)
  expect(await screen.findByRole("link", { name: /^Activity 2/ })).toHaveAttribute("href", "/activity")
  expect(screen.getByRole("link", { name: /^Activity/ })).toHaveAttribute("aria-current", "page")
})

test("with nothing new the rail has no count and the marker says so", async () => {
  news = newsFeed({ new: 0, seen: "2026-12-05T10:00:00.000Z" })
  await opened()
  expect(rows()[0]).toHaveTextContent("Nothing new since you last looked")
  expect(screen.getByRole("link", { name: /^Activity/ })).toHaveTextContent(/^Activity\s*$/)
  expect(screen.getByRole("button", { name: "Mark as seen" })).toBeDisabled()
})

test("each row opens what it is about: a PR, an item, a run or a decision card", async () => {
  await opened()
  const link = (text: string) => within(screen.getByRole("list", { name: "Activity" })).getByRole("link", { name: new RegExp(text) })
  expect(link("widget#6 merged")).toHaveAttribute("href", "https://example.invalid/pr/6")
  expect(link("Pick a release name")).toHaveAttribute("href", "/inbox?card=1002")
  expect(link("Item added: b2")).toHaveAttribute("href", "/backlog?item=alpha%2Fwidget%2Fb2")
  expect(link("widget run finished")).toHaveAttribute("href", "/runs?run=alpha%2Fwidget%2F261208-080000-e5f6")
  expect(link("gadget-orch is blocked")).toHaveAttribute("href", "/inbox")
  expect(link("widget#30 landed")).toHaveAttribute("href", "/inbox?card=1005")
})

test("filters by kind and by product, in the address, and says when nothing matches", async () => {
  const user = userEvent.setup()
  await opened()
  await user.click(screen.getByRole("radio", { name: "Landed" }))
  expect(location.search).toBe("?kind=landed")
  expect(rows().filter((r) => r.className.includes("act-row"))).toHaveLength(1)
  expect(rows().at(-1)).toHaveTextContent("widget#6 merged")

  await user.click(screen.getByRole("radio", { name: "Everything" }))
  expect(location.search).toBe("")
  await user.click(screen.getByRole("combobox", { name: "Product" }))
  await user.click(await screen.findByRole("option", { name: "gadget (beta)" }))
  expect(location.search).toBe("?product=beta%2Fgadget")
  expect(screen.getByText("Nothing matches these filters.")).toBeInTheDocument()
})

test("a product filter keeps a PR row by the product that declares its repo", async () => {
  history.replaceState(null, "", "/activity?product=alpha%2Fwidget")
  await opened()
  const text = rows().map((r) => r.textContent).join("|")
  expect(text).toContain("widget#6 merged")
  expect(text).toContain("Item added: b2")
  expect(text).not.toContain("gadget-orch is blocked")
})

test("Mark as seen tells the server and clears what is new, in the page and in the rail", async () => {
  const user = userEvent.setup()
  await opened()
  await user.click(screen.getByRole("button", { name: "Mark as seen" }))
  expect(posts).toEqual(["/api/v2/seen"])
  await waitFor(() => expect(rows()[0]).toHaveTextContent("Nothing new since you last looked"))
  expect(screen.getByRole("link", { name: /^Activity/ })).toHaveTextContent(/^Activity\s*$/)
})

test("a feed still loading or failing is said, and an empty list is never final then", async () => {
  news = newsFeed({ items: [], loading: ["runs:alpha"], new: 0 })
  render(<App />)
  expect(await screen.findByText("Still reading 1 source.")).toBeInTheDocument()
  expect(screen.queryByText("Nothing has happened yet.")).toBeNull()
})

test("a server that does not answer is said", async () => {
  news = new Error("connection refused")
  render(<App />)
  expect(await screen.findByText(/The dashboard server did not answer \(connection refused\)/)).toBeInTheDocument()
  expect(screen.queryByText("Nothing has happened yet.")).toBeNull()
})

test("a quiet box says nothing has happened once every source has answered", async () => {
  news = newsFeed({ items: [], new: 0 })
  await render(<App />)
  expect(await screen.findByText("Nothing has happened yet.")).toBeInTheDocument()
})

test("an agent can find every control and use the filters; g then a opens Activity from Home", async () => {
  history.replaceState(null, "", "/")
  const user = userEvent.setup()
  render(<App />)
  await screen.findByRole("region", { name: "Needs you" })
  await user.keyboard("ga")
  expect(location.pathname).toBe("/activity")
  await screen.findByRole("list", { name: "Activity" })
  expect(screen.getByRole("heading", { level: 1 })).toHaveFocus()
  const components = agent.snapshot().filter((e) => !e.offPage && e.component !== "more")
  for (const e of components) expect(e.label, `${e.component} ${e.ref} has no name`).toBeTruthy()
  const labels = components.map((e) => e.label)
  for (const l of ["Product", "Kind", "Mark as seen"]) expect(labels).toContain(l)
  const r = await agent.act({ steps: [{ ref: "Kind", action: "setValue", args: ["built"] }] })
  expect(r.ok, r.error?.message).toBe(true)
  expect(location.search).toBe("?kind=built")
})
