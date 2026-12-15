import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { createAgent } from "@ui-sdk/react/agent"
import { beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import type { BacklogFeed, SearchFeed } from "../backlog"
import { backlogFeed, home, shellFeed } from "./fixture"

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
      if (String(url).startsWith("/api/v2/shell")) return Response.json(shellFeed())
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
  return screen.findByRole("listbox", { name: "Backlog items" })
}
const list = () => screen.getByRole("listbox", { name: "Backlog items" })
const titles = () => within(list()).getAllByRole("option").map((o) => o.querySelector("b")!.textContent)
const rowOf = (title: string) => within(list()).getByRole("option", { name: new RegExp(title) })
const detail = () => screen.getByRole("region", { name: "Selected item" })
// A row's lines as drawn: where it sits, its title, then id, status and verdict.
const parts = (title: string) => [...rowOf(title).querySelectorAll(".meta, b")].map((e) => e.textContent)

test("each product's items in rank order, the first selected, with its status, builder, linked PRs and review", async () => {
  await open()
  expect(asked).toContain("/api/v2/backlog?ws=all")
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("Backlog")
  expect(screen.getByText(/Nothing on this page changes a backlog/)).toHaveTextContent("Read only.")
  expect(titles()).toEqual(["Sign-in remembers the last workspace", "Dark mode for the settings page", "Offline queue for uploads"])
  expect(parts("Sign-in remembers the last workspace")).toEqual(["widget (alpha) · rank 1", "Sign-in remembers the last workspace", "b1 · building · no verdict yet"])
  expect(parts("Dark mode for the settings page")).toEqual(["widget (alpha) · rank 3", "Dark mode for the settings page", "b3 · proposed · no verdict yet"])
  expect(parts("Offline queue for uploads")).toEqual(["gadget (beta) · rank 1", "Offline queue for uploads", "b1 · ready · no verdict yet"])
  expect(rowOf("Sign-in remembers the last workspace")).toHaveAttribute("aria-selected", "true")
  expect(detail()).toHaveTextContent("b1 · Sign-in remembers the last workspace")
  expect(detail()).toHaveTextContent("widget (alpha) · building · rank 1 · builder widget-orch")
  expect(screen.getByRole("link", { name: "widget#41" })).toHaveAttribute("href", "https://forge.example/widget/pull/41")
  expect(detail()).toHaveTextContent("widget#41 approved @ aaaaaaa")
  expect(detail()).toHaveTextContent("widget#42 no review recorded")
  expect(detail()).toHaveTextContent("review-security: changes @ ccccccc")
  expect(detail()).toHaveTextContent("The lead has not judged it yet.")
})

test("filters by product and status; the top bar's workspace narrows the feed", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("combobox", { name: "Status" }))
  await user.click(await screen.findByRole("option", { name: "proposed" }))
  expect(titles()).toEqual(["Dark mode for the settings page"])

  await user.click(screen.getByRole("combobox", { name: "Product" }))
  await user.click(await screen.findByRole("option", { name: "gadget (beta)" }))
  expect(screen.getByText("gadget's backlog has no proposed items.")).toBeInTheDocument()

  await user.click(screen.getByRole("combobox", { name: "Status" }))
  await user.click(await screen.findByRole("option", { name: "Open items" }))
  expect(titles()).toEqual(["Offline queue for uploads"])
  expect(within(list()).queryByText(/Dark mode/)).toBeNull()

  feed = backlogFeed({ workspaces: ["beta"], products: [{ ws: "beta", name: "gadget", state: "read", as_of: null, done: 0 }], items: backlogFeed().items.filter((i) => i.ws === "beta") })
  await user.click(screen.getByRole("combobox", { name: "Workspace" }))
  await user.click(await screen.findByRole("option", { name: "beta" }))
  await waitFor(() => expect(asked).toContain("/api/v2/backlog?ws=beta"))
  expect(await screen.findByRole("listbox", { name: "Backlog items" })).toHaveTextContent("Offline queue for uploads")
})

test("the selected item's why, criteria with evidence, linked PRs and verdict show beside the list, and changes nothing", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(rowOf("Dark mode for the settings page"))
  expect(detail()).toHaveTextContent("b3 · Dark mode for the settings page")
  await user.click(rowOf("Sign-in remembers the last workspace"))
  expect(within(detail()).getByRole("region", { name: "Why" })).toHaveTextContent("Problem: every sign-in lands on the default workspace.")
  const criteria = within(detail()).getByRole("region", { name: "Criteria" })
  expect([...criteria.querySelectorAll("li")].map((l) => l.textContent)).toEqual([
    "Signing in opens the last workspace Evidence: unit test",
    "A removed workspace falls back to the default Evidence: screenshot",
  ])
  expect(criteria).toHaveTextContent("Signed off by widget-lead")
  expect(within(detail()).getByRole("region", { name: "Linked PRs" })).toHaveTextContent("widget#41 approved @ aaaaaaa by widget-pr-41-review")
  expect(within(detail()).getByRole("region", { name: "Verdict" })).toHaveTextContent("The lead has not judged it yet.")
  expect(within(detail()).queryAllByRole("button")).toEqual([])

  await user.click(screen.getByRole("combobox", { name: "Status" }))
  await user.click(await screen.findByRole("option", { name: "Done items (1)" }))
  await user.click(rowOf("Export the report as CSV"))
  const verdict = within(detail()).getByRole("region", { name: "Verdict" })
  expect(verdict).toHaveTextContent("accepted by widget-lead")
  expect(verdict).toHaveTextContent(": all criteria met")
  expect(verdict).toHaveTextContent("widget#39 at bbbbbbb")
  expect(verdict).toHaveTextContent("evidence .cel/pages/csv.png")
  expect(posted).toEqual([])
})

test("read only: the list has no buttons, and nothing is ever sent", async () => {
  const user = userEvent.setup()
  await open()
  const main = screen.getByRole("main")
  const fields = [...main.querySelectorAll("form, input:not([aria-hidden]), textarea:not([aria-hidden])")]
  expect(fields.map((f) => f.tagName)).toEqual(["FORM", "INPUT"])
  expect(fields[0]).toHaveAttribute("role", "search")
  expect(within(main).queryAllByRole("button")).toEqual([])
  await user.click(rowOf("Offline queue for uploads"))
  expect(detail()).toHaveTextContent("b1 · Offline queue for uploads")
  expect(posted).toEqual([])
})

test("reviews that couldn't be read say review unknown on every PR, never no review recorded", async () => {
  const user = userEvent.setup()
  feed = backlogFeed({ unavailable: ["reviews:alpha"] })
  await open()
  await user.click(rowOf("Sign-in remembers the last workspace"))
  expect(detail()).toHaveTextContent("widget#41 review unknown")
  expect(detail()).toHaveTextContent("widget#42 review unknown")
  expect(screen.getByRole("status")).toHaveTextContent("Couldn't read alpha's PR reviews, so review verdicts are unknown.")
  expect(screen.queryByText("no review recorded")).toBeNull()
})

test("a backlog whose refresh failed keeps its items and says as of when", async () => {
  const asOf = "2026-12-05T09:42:00.000Z"
  const hhmm = new Date(asOf).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" })
  feed = backlogFeed({ products: [{ ws: "alpha", name: "widget", state: "stale", as_of: asOf, done: 1 }, { ws: "beta", name: "gadget", state: "read", as_of: null, done: 0 }] })
  await open()
  expect(titles()).toEqual(["Sign-in remembers the last workspace", "Dark mode for the settings page", "Offline queue for uploads"])
  expect(screen.getByRole("status")).toHaveTextContent(`Couldn't refresh alpha's backlog; showing it as of ${hhmm}.`)
  expect(screen.getByRole("status")).not.toHaveTextContent("Couldn't refresh beta")
})

test("the keyboard moves the selection with J and K, Enter goes into the detail and Escape brings focus back to the row", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(rowOf("Sign-in remembers the last workspace"))
  await user.keyboard("j")
  expect(detail()).toHaveTextContent("b3 · Dark mode for the settings page")
  expect(rowOf("Dark mode for the settings page")).toHaveAttribute("aria-selected", "true")
  await waitFor(() => expect(rowOf("Dark mode for the settings page")).toHaveFocus())
  await user.keyboard("k")
  expect(detail()).toHaveTextContent("b1 · Sign-in remembers the last workspace")
  await waitFor(() => expect(rowOf("Sign-in remembers the last workspace")).toHaveFocus())
  await user.keyboard("{Enter}")
  expect(detail()).toHaveFocus()
  await user.keyboard("{Escape}")
  await waitFor(() => expect(rowOf("Sign-in remembers the last workspace")).toHaveFocus())
})

test("j and k leave the list alone while the search is open, wherever the key lands", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(rowOf("Sign-in remembers the last workspace"))
  await user.click(screen.getByRole("button", { name: /Search or do/ }))
  await screen.findByRole("combobox", { name: /Search pages/ })
  // a key from the page behind the open dialog, as a click outside its field leaves it
  fireEvent.keyDown(document.body, { key: "j" })
  expect(rowOf("Sign-in remembers the last workspace")).toHaveAttribute("aria-selected", "true")
  await user.keyboard("{Escape}")
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
  fireEvent.keyDown(document.body, { key: "j" })
  expect(rowOf("Dark mode for the settings page")).toHaveAttribute("aria-selected", "true")
})

test("the search for a product's name lists its groups in order, the product first and done items after open ones", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("button", { name: /Search or do/ }))
  await user.type(await screen.findByRole("combobox", { name: /Search pages/ }), "widget")
  const dialog = screen.getByRole("dialog")
  await waitFor(() => expect(within(dialog).getAllByRole("option").some((o) => o.textContent?.startsWith("b2 "))).toBe(true))
  const groups = [...dialog.querySelectorAll("[data-slot=command-group-label]")].map((g) => g.textContent)
  expect(groups.slice(0, 2)).toEqual(["Products", "Items"])
  const items = within(within(dialog).getByRole("group", { name: "Items" })).getAllByRole("option").map((o) => o.textContent)
  expect(items).toEqual(["b1 Sign-in remembers the last workspace", "b3 Dark mode for the settings page", "b2 Export the report as CSV"])
  await user.keyboard("{Escape}{Escape}")
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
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
  for (const label of ["Product", "Status", "Backlog items"]) expect(labels, `${label} is missing from the snapshot`).toContain(label)
  const items = components.find((e) => e.label === "Backlog items")!
  expect(items.items).toHaveLength(3)
  for (const title of ["Sign-in remembers the last workspace", "Dark mode for the settings page", "Offline queue for uploads"])
    expect(items.items!.some((i) => i.label.includes(title)), `${title} is not offered to the agent`).toBe(true)
  let result = await agent.act({ steps: [{ ref: "Status", action: "setValue", args: ["ready"] }] })
  expect(result.ok, result.error?.message).toBe(true)
  expect(titles()).toEqual(["Offline queue for uploads"])
  const pick = items.items!.find((i) => i.label.includes("Offline queue"))!
  result = await agent.act({ steps: [{ ref: "Backlog items", action: "setValue", args: [pick.value] }] })
  expect(result.ok, result.error?.message).toBe(true)
  expect(detail()).toHaveTextContent("b1 · Offline queue for uploads")
  expect(posted).toEqual([])
})

test("search finds an archived item by its words and says where it is", async () => {
  const user = userEvent.setup()
  const [, done] = backlogFeed().items
  searched = { at: "2026-12-05T10:00:00.000Z", words: ["magic"], items: [{ ...done, id: "b9", title: "Magic link sign-in", status: "dropped", verdict: null, prs: [], archived: true }], unavailable: [] }
  await open()
  await user.type(screen.getByRole("searchbox", { name: "Search the backlog and its archive, by id or words" }), "magic{Enter}")
  expect(await screen.findByRole("listbox", { name: "Search: magic" })).toBeInTheDocument()
  expect(asked).toContain("/api/v2/backlog/search?ws=all&q=magic")
  const result = screen.getByRole("option", { name: /Magic link sign-in/ })
  expect([...result.querySelectorAll(".meta, b")].map((e) => e.textContent)).toEqual(["widget (alpha) · rank 2", "Magic link sign-in", "b9 · dropped · no verdict yet · archived"])
})
