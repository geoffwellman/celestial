import { render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { createAgent } from "@ui-sdk/react/agent"
import { beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import type { BacklogFeed, SearchFeed } from "../backlog"
import { backlogFeed, home } from "./fixture"

const agent = createAgent({ allow: () => true })

let feed: BacklogFeed | Error | "hang" = backlogFeed()
const asked: string[] = []
const posted: string[] = []
let searched: SearchFeed = { at: "2026-12-05T10:00:00.000Z", words: [], items: [], unavailable: [] }

beforeEach(() => {
  feed = backlogFeed()
  asked.length = 0
  posted.length = 0
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      if (init?.method && init.method !== "GET") {
        posted.push(url)
        throw new Error(`the backlog screen sent ${init.method} to ${url}`)
      }
      asked.push(url)
      if (url.startsWith("/api/v2/backlog/search")) return Response.json(searched)
      if (url.startsWith("/api/v2/backlog")) {
        if (feed === "hang") return new Promise<Response>(() => {})
        if (feed instanceof Error) throw feed
        return Response.json(feed)
      }
      return Response.json(home())
    })
  )
})

const open = async (path = "/backlog") => {
  history.replaceState(null, "", path)
  render(<App />)
  return screen.findByRole("table", { name: "widget (alpha)" })
}
const titles = () => [...document.querySelectorAll(".bl-items tbody th button")].map((b) => b.textContent)
const cells = (title: string) => [...screen.getByRole("button", { name: title }).closest("tr")!.querySelectorAll("td")].map((c) => c.textContent)

test("each product's items in rank order with status, builder, linked PRs and their review, and the verdict", async () => {
  await open()
  expect(asked).toContain("/api/v2/backlog?ws=all")
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("Backlog")
  expect(screen.getByText(/Nothing on this page changes a backlog/)).toHaveTextContent("Read only.")
  expect(titles()).toEqual(["Sign-in remembers the last workspace", "Dark mode for the settings page", "Offline queue for uploads"])
  expect(cells("Sign-in remembers the last workspace")).toEqual(["1", "building", "widget-orch", "widget#41 approved @ aaaaaaawidget#42 no review recorded review-security: changes @ ccccccc", "none yet"])
  expect(screen.getByRole("link", { name: "widget#41" })).toHaveAttribute("href", "https://forge.example/widget/pull/41")
  expect(screen.getByRole("heading", { name: "widget (alpha)" }).closest("header")).toHaveTextContent("1 done")
  expect(cells("Dark mode for the settings page")).toEqual(["3", "proposed", "none", "none", "none yet"])
  expect(screen.getByRole("table", { name: "gadget (beta)" })).toHaveTextContent("Offline queue for uploads")
  expect(screen.getByRole("heading", { name: "widget (alpha)" }).closest("header")).toHaveTextContent("2 items")
})

test("filters by product and status; the top bar's workspace narrows the feed", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("combobox", { name: "Status" }))
  await user.click(await screen.findByRole("option", { name: "proposed" }))
  expect(titles()).toEqual(["Dark mode for the settings page"])
  expect(screen.getByText("No proposed item in gadget's backlog.")).toBeInTheDocument()

  await user.click(screen.getByRole("combobox", { name: "Status" }))
  await user.click(await screen.findByRole("option", { name: "Open items" }))
  await user.click(screen.getByRole("combobox", { name: "Product" }))
  await user.click(await screen.findByRole("option", { name: "gadget (beta)" }))
  expect(titles()).toEqual(["Offline queue for uploads"])
  expect(screen.queryByRole("table", { name: "widget (alpha)" })).toBeNull()

  feed = backlogFeed({ workspaces: ["beta"], products: [{ ws: "beta", name: "gadget", state: "read", as_of: null, done: 0 }], items: backlogFeed().items.filter((i) => i.ws === "beta") })
  await user.click(screen.getByRole("combobox", { name: "Workspace" }))
  await user.click(await screen.findByRole("option", { name: "beta" }))
  await waitFor(() => expect(asked).toContain("/api/v2/backlog?ws=beta"))
  expect(await screen.findByRole("table", { name: "gadget" })).toHaveTextContent("Offline queue for uploads")
})

test("the drawer shows an item's why, criteria with evidence, linked PRs and verdict, and changes nothing", async () => {
  const user = userEvent.setup()
  await open()
  const trigger = screen.getByRole("button", { name: "Sign-in remembers the last workspace" })
  await user.click(trigger)
  const drawer = await screen.findByRole("dialog", { name: "b1 · Sign-in remembers the last workspace" })
  expect(drawer).toHaveAccessibleDescription("widget (alpha) · building · rank 1 · builder widget-orch")
  expect(within(drawer).getByRole("region", { name: "Why" })).toHaveTextContent("Problem: every sign-in lands on the default workspace.")
  const criteria = within(drawer).getByRole("region", { name: "Criteria" })
  expect([...criteria.querySelectorAll("li")].map((l) => l.textContent)).toEqual([
    "Signing in opens the last workspace Evidence: unit test",
    "A removed workspace falls back to the default Evidence: screenshot",
  ])
  expect(criteria).toHaveTextContent("Signed off by widget-lead")
  expect(within(drawer).getByRole("region", { name: "Linked PRs" })).toHaveTextContent("widget#41 approved @ aaaaaaa by widget-pr-41-review")
  expect(within(drawer).getByRole("region", { name: "Verdict" })).toHaveTextContent("The lead has not judged it yet.")
  expect(within(drawer).getAllByRole("button").map((b) => b.textContent)).toEqual(["Close"])
  await user.keyboard("{Escape}")
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
  expect(trigger).toHaveFocus()

  await user.click(screen.getByRole("combobox", { name: "Status" }))
  await user.click(await screen.findByRole("option", { name: "Done items (1)" }))
  await user.click(screen.getByRole("button", { name: "Export the report as CSV" }))
  const judged = await screen.findByRole("dialog", { name: "b2 · Export the report as CSV" })
  const verdict = within(judged).getByRole("region", { name: "Verdict" })
  expect(verdict).toHaveTextContent("accepted by widget-lead")
  expect(verdict).toHaveTextContent(": all criteria met")
  expect(verdict).toHaveTextContent("widget#39 at bbbbbbb")
  expect(verdict).toHaveTextContent("evidence .cel/pages/csv.png")
  expect(posted).toEqual([])
})

test("read only: the only buttons are item openers, the filters and Close, and nothing is ever sent", async () => {
  const user = userEvent.setup()
  await open()
  const main = screen.getByRole("main")
  const fields = [...main.querySelectorAll("form, input:not([aria-hidden]), textarea:not([aria-hidden])")]
  expect(fields.map((f) => f.tagName)).toEqual(["FORM", "INPUT"])
  expect(fields[0]).toHaveAttribute("role", "search")
  const allowed = new Set(titles())
  for (const b of within(main).getAllByRole("button")) expect(allowed.has(b.textContent), `${b.textContent} is not an item opener`).toBe(true)
  await user.click(screen.getByRole("button", { name: "Offline queue for uploads" }))
  await screen.findByRole("dialog")
  expect(posted).toEqual([])
})

test("reviews that couldn't be read say review unknown on every PR, never no review recorded", async () => {
  const user = userEvent.setup()
  feed = backlogFeed({ unavailable: ["reviews:alpha"] })
  await open()
  expect(cells("Sign-in remembers the last workspace")[3]).toBe("widget#41 review unknownwidget#42 review unknown")
  expect(screen.getByRole("status")).toHaveTextContent("Couldn't read alpha's PR reviews, so review verdicts are unknown.")
  expect(screen.queryByText("no review recorded")).toBeNull()
  await user.click(screen.getByRole("button", { name: "Sign-in remembers the last workspace" }))
  const drawer = await screen.findByRole("dialog", { name: "b1 · Sign-in remembers the last workspace" })
  expect(within(drawer).getByRole("region", { name: "Linked PRs" })).toHaveTextContent("widget#41 review unknownwidget#42 review unknown")
})

test("a backlog whose refresh failed keeps its items and says as of when", async () => {
  const asOf = "2026-12-05T09:42:00.000Z"
  const hhmm = new Date(asOf).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" })
  feed = backlogFeed({ products: [{ ws: "alpha", name: "widget", state: "stale", as_of: asOf, done: 1 }, { ws: "beta", name: "gadget", state: "read", as_of: null, done: 0 }] })
  await open()
  expect(titles()).toEqual(["Sign-in remembers the last workspace", "Dark mode for the settings page", "Offline queue for uploads"])
  expect(screen.getByRole("status")).toHaveTextContent(`Couldn't refresh alpha's backlog; showing it as of ${hhmm}.`)
  expect(screen.getByRole("heading", { name: "widget (alpha)" }).closest("header")).toHaveTextContent(`2 items1 doneas of ${hhmm}, couldn't refresh`)
  expect(screen.getByRole("heading", { name: "gadget (beta)" }).closest("header")).not.toHaveTextContent("couldn't refresh")
})

test("the keyboard opens an item from its row and Escape brings focus back", async () => {
  const user = userEvent.setup()
  await open()
  const trigger = screen.getByRole("button", { name: "Dark mode for the settings page" })
  trigger.focus()
  await user.keyboard("{Enter}")
  const drawer = await screen.findByRole("dialog", { name: "b3 · Dark mode for the settings page" })
  await waitFor(() => expect(drawer.contains(document.activeElement)).toBe(true))
  await user.keyboard("{Escape}")
  await waitFor(() => expect(trigger).toHaveFocus())
})

test("reading, not answering, unreadable and empty each say so; never an empty backlog", async () => {
  feed = "hang"
  history.replaceState(null, "", "/backlog")
  const first = render(<App />)
  expect(await screen.findByText("Reading the backlog.")).toBeInTheDocument()
  first.unmount()

  feed = new Error("connection refused")
  const second = render(<App />)
  expect(await screen.findByText("Couldn't read the backlog, so what's in it is unknown.")).toBeInTheDocument()
  expect(screen.getByRole("status")).toHaveTextContent("The dashboard server did not answer (connection refused). Trying again.")
  second.unmount()

  feed = backlogFeed({
    products: [
      { ws: "alpha", name: "widget", state: "unavailable", as_of: null, done: 0 },
      { ws: "beta", name: "gadget", state: "loading", as_of: null, done: 0 },
    ],
    items: [],
    unavailable: ["backlog:alpha"],
    loading: ["backlog:beta"],
  })
  const third = render(<App />)
  expect(await screen.findByText("Couldn't read widget's backlog, so what's in it is unknown.")).toBeInTheDocument()
  expect(screen.getByText("Reading gadget's backlog.")).toBeInTheDocument()
  expect(screen.getByRole("status")).toHaveTextContent("Couldn't read alpha's backlog.")
  expect(screen.getByRole("status")).toHaveTextContent("Still reading beta's backlog.")
  expect(screen.queryByText(/no items yet/)).toBeNull()
  third.unmount()

  feed = backlogFeed({ items: backlogFeed().items.filter((i) => i.ws === "alpha"), unavailable: ["reviews:beta"] })
  const fourth = render(<App />)
  expect(await screen.findByText("gadget's backlog has no open items.")).toBeInTheDocument()
  expect(screen.getByRole("status")).toHaveTextContent("Couldn't read beta's PR reviews, so review verdicts are unknown.")
  fourth.unmount()

  feed = backlogFeed({ products: [], items: [] })
  render(<App />)
  expect(await screen.findByText("No product here has a backlog yet.")).toBeInTheDocument()
})

test("an agent finds every control by name, filters and opens an item; nothing it can press writes", async () => {
  await open()
  const components = agent.snapshot().filter((entry) => !entry.offPage && entry.component !== "more")
  for (const entry of components) expect(entry.label, `${entry.component} ${entry.ref} has no name`).toBeTruthy()
  const labels = components.map((entry) => entry.label)
  for (const label of ["Product", "Status", "Item details"]) expect(labels, `${label} is missing from the snapshot`).toContain(label)
  expect(components.find((e) => e.label === "Item details")!.buttons).toEqual(titles())
  let result = await agent.act({ steps: [{ ref: "Status", action: "setValue", args: ["ready"] }] })
  expect(result.ok, result.error?.message).toBe(true)
  expect(titles()).toEqual(["Offline queue for uploads"])
  // with one opener left the agent names it by itself, not by the group
  result = await agent.act({ steps: [{ ref: "Offline queue for uploads", action: "press" }] })
  expect(result.ok, result.error?.message).toBe(true)
  const drawer = await screen.findByRole("dialog", { name: "b1 · Offline queue for uploads" })
  expect(drawer).toHaveTextContent("gadget's lead")
  result = await agent.act({ steps: [{ ref: "b1 · Offline queue for uploads", action: "press", args: ["Close"] }] })
  expect(result.ok, result.error?.message).toBe(true)
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
  expect(posted).toEqual([])
})

test("search finds an archived item by its words and says where it is", async () => {
  const user = userEvent.setup()
  const [, done] = backlogFeed().items
  searched = { at: "2026-12-05T10:00:00.000Z", words: ["magic"], items: [{ ...done, id: "b9", title: "Magic link sign-in", status: "dropped", verdict: null, prs: [], archived: true }], unavailable: [] }
  await open()
  await user.type(screen.getByRole("searchbox", { name: "Search the backlog and its archive, by id or words" }), "magic{Enter}")
  expect(await screen.findByRole("heading", { name: "Search: magic" })).toBeInTheDocument()
  expect(asked).toContain("/api/v2/backlog/search?ws=all&q=magic")
  const row = screen.getByRole("button", { name: "Magic link sign-in" }).closest("tr")!
  expect([...row.querySelectorAll("td")].map((c) => c.textContent)).toEqual(["dropped", "archived", "none yet"])
})
