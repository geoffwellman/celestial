import { act, cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { createAgent } from "@ui-sdk/react/agent"
import { afterEach, beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import { DONE_STATUSES, type BacklogFeed, type Item, type Row } from "../backlog"
import { backlogFeed, backlogItems, home, shellFeed, type WholeBacklogFeed } from "./fixture"

// The server's answers in the tests: the first answer (open rows, each product's counts) and the parts, all cut from one whole
// feed (the items with their why, criteria and history), as tools/dash/backlog.mjs cuts them.
type SearchAnswer = { at: string; words: string[]; items: Item[]; unavailable: string[]; loading?: string[] }

const agent = createAgent({ allow: () => true })

let feed: WholeBacklogFeed | Error | "hang" = backlogFeed()
const asked: string[] = []
const posted: string[] = []
const acts: Record<string, unknown>[] = []
// a held answer: while set, the act POST waits for it; `fail` makes cel give no answer at all
let gate: Promise<void> | null = null
let fail = false
let reply: { status: number; text: string; headers?: Record<string, string> } = { status: 200, text: "ok" }
let searched: SearchAnswer = { at: "2026-12-05T10:00:00.000Z", words: [], items: [], unavailable: [] }
// per query: a held answer (released by the test), or a failing status; the page's own feed is not held
let searchedBy: Record<string, SearchAnswer> = {}
let searchGates: Record<string, Promise<void>> = {}
let searchStatus = 200
// a part that answers with this status instead of its rows: "list:done", "list:archived", "item"
let partStatus: Record<string, number> = {}
// the item part's answers in order (200 for the item), then the usual ones; a part held until its promise resolves; a part whose
// rows are given instead of the feed's (a list from before an item finished)
let itemSeq: number[] = []
let partGate: Record<string, Promise<void>> = {}
let partOverride: Record<string, Item[]> = {}
// every first answer is a new composition, as the server makes one per read; its stamp is a hash of the whole feed's items
let composed = 0
// the first answer's time moves when the feed changes, as the server's does: a part is read again then
let lastFeed: WholeBacklogFeed | null = null
let revision = 0

// the zone and the day are pinned: New York is five hours behind UTC in December, and the year is judged against 22 Dec 2026
beforeEach(() => {
  vi.stubEnv("TZ", "America/New_York")
  vi.useFakeTimers({ toFake: ["Date"] })
  vi.setSystemTime(new Date("2026-12-22T12:00:00Z"))
})
afterEach(() => {
  vi.useRealTimers()
  vi.unstubAllEnvs()
})

beforeEach(() => {
  feed = backlogFeed()
  asked.length = 0
  posted.length = 0
  searchedBy = {}
  searchGates = {}
  searchStatus = 200
  partStatus = {}
  itemSeq = []
  partGate = {}
  partOverride = {}
  composed = 0
  searched = { at: "2026-12-05T10:00:00.000Z", words: [], items: [], unavailable: [] }
  acts.length = 0
  reply = { status: 200, text: "ok" }
  gate = null
  fail = false
  lastFeed = null
  revision = 0
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      if (String(url).startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (init?.method === "POST" && url === "/api/v2/backlog/act") {
        acts.push(JSON.parse(String(init.body)))
        if (gate) await gate
        if (fail) throw new TypeError("Failed to fetch")
        return new Response(reply.text, { status: reply.status, headers: reply.headers })
      }
      if (init?.method && init.method !== "GET") {
        posted.push(url)
        throw new Error(`the backlog screen sent ${init.method} to ${url}`)
      }
      asked.push(url)
      const u = new URL(url, "http://localhost")
      if (u.pathname === "/api/v2/backlog/search") {
        const q = u.searchParams.get("q") ?? ""
        // the answer is the one set when the request starts: a later change to searchedBy does not reach a request already out
        const payload = searchedBy[q] ?? searched
        await searchGates[q]
        if (searchStatus !== 200) return new Response("the server failed", { status: searchStatus })
        return Response.json({ ...payload, items: payload.items.map(rowOf) })
      }
      if (u.pathname.startsWith("/api/v2/backlog")) {
        if (feed === "hang") return new Promise<Response>(() => {})
        if (feed instanceof Error) throw feed
        const at = stampOf(feed)
        if (u.pathname === "/api/v2/backlog/list") {
          const part = u.searchParams.get("part") ?? ""
          await partGate[`list:${part}`]
          if (partStatus[`list:${part}`]) return new Response("the list could not be read", { status: partStatus[`list:${part}`] })
          if (partOverride[part]) return Response.json({ at, part, items: partOverride[part].map(rowOf) })
          return Response.json(partOf(feed, part, at))
        }
        if (u.pathname === "/api/v2/backlog/item") {
          const seq = itemSeq.shift()
          if (seq !== undefined && seq !== 200) return new Response("the item could not be read", { status: seq })
          if (partStatus.item) return new Response("the item could not be read", { status: partStatus.item })
          const it = feed.items.find((i) => i.ws === u.searchParams.get("ws") && i.product === u.searchParams.get("product") && i.id === u.searchParams.get("id"))
          if (!it) return new Response("no such item in this backlog", { status: 404 })
          return Response.json({ at, item: it })
        }
        return Response.json(firstAnswer(feed, `${at}#${++composed}`))
      }
      return Response.json(home())
    }),
  )
})

// the server's rules, as the fixture feed is served: a row holds the list's fields only; the first answer holds the open items
const OPEN = (i: Item) => !i.archived && !DONE_STATUSES.includes(i.status)
const rowOf = (i: Item): Row => ({
  ws: i.ws,
  product: i.product,
  id: i.id,
  title: i.title,
  status: i.status,
  rank: i.rank,
  verdict: i.verdict ? { result: i.verdict.result, by: i.verdict.by } : null,
  ...(i.archived ? { archived: true } : {}),
})
const stampOf = (f: WholeBacklogFeed) => {
  if (f !== lastFeed) {
    lastFeed = f
    revision += 1
  }
  return `${f.at}#${revision}`
}
// the server's stamp: a short hash of the whole feed's items (the page only compares it)
const stampOfItems = (f: WholeBacklogFeed) => {
  let h = 0x811c9dc5
  for (const c of JSON.stringify(f.items)) h = Math.imul(h ^ c.charCodeAt(0), 0x01000193)
  return (h >>> 0).toString(16).padStart(8, "0")
}
const firstAnswer = (f: WholeBacklogFeed, at: string): BacklogFeed => ({
  ...f,
  at,
  stamp: stampOfItems(f),
  products: f.products.map((p) => ({
    ...p,
    top_rank: Math.max(0, ...f.items.filter((i) => i.ws === p.ws && i.product === p.name && !i.archived && i.rank !== null).map((i) => i.rank ?? 0)),
  })),
  items: f.items.filter(OPEN).map(rowOf),
})
const partOf = (f: WholeBacklogFeed, part: string, at: string) => {
  const keep =
    part === "done"
      ? (i: Item) => !i.archived && DONE_STATUSES.includes(i.status)
      : part === "archived"
        ? (i: Item) => i.archived === true
        : () => true
  return { at, part, items: f.items.filter(keep).map(rowOf) }
}

const open = async (path = "/backlog") => {
  history.replaceState(null, "", path)
  render(<App />)
  return screen.findByRole("listbox", { name: "Backlog items" })
}
const list = () => screen.getByRole("listbox", { name: "Backlog items" })
const titles = () => within(list()).getAllByRole("option").map((o) => o.querySelector("b")!.textContent)
const rowOf_ = (title: string) => within(list()).getByRole("option", { name: new RegExp(title) })
const detail = () => screen.getByRole("region", { name: "Selected item" })
// A row's lines as drawn: where it sits, its title, then id, status and verdict.
const parts = (title: string) => [...rowOf_(title).querySelectorAll(".meta, b")].map((e) => e.textContent)

test("each product's items in rank order, the first selected, with its status, builder, linked PRs and review", async () => {
  await open()
  expect(asked).toContain("/api/v2/backlog?ws=all")
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("Backlog")
  expect(screen.getByText(/refuses anyone who is not the product's lead or an owner/)).toHaveTextContent("Alt and the up and down arrows rank the selected item.")
  expect(titles()).toEqual(["Sign-in remembers the last workspace", "Dark mode for the settings page", "Offline queue for uploads"])
  expect(parts("Sign-in remembers the last workspace")).toEqual(["widget (alpha) · rank 1", "Sign-in remembers the last workspace", "b1 · building · no verdict yet"])
  expect(parts("Dark mode for the settings page")).toEqual(["widget (alpha) · rank 3", "Dark mode for the settings page", "b3 · proposed · no verdict yet"])
  expect(parts("Offline queue for uploads")).toEqual(["gadget (beta) · rank 1", "Offline queue for uploads", "b1 · ready · no verdict yet"])
  expect(rowOf_("Sign-in remembers the last workspace")).toHaveAttribute("aria-selected", "true")
  expect(detail()).toHaveTextContent("b1 · Sign-in remembers the last workspace")
  // the item's whole is read when it is opened: its builder and its PRs come with it
  await waitFor(() => expect(detail()).toHaveTextContent("widget (alpha) · building · rank 1 · builder widget-orch"))
  expect(within(detail()).getByRole("link", { name: "widget#41" })).toHaveAttribute("href", "https://forge.example/widget/pull/41")
  expect(detail()).toHaveTextContent("widget#41 approved @ aaaaaaa")
  expect(detail()).toHaveTextContent("widget#42 no review recorded")
  expect(detail()).toHaveTextContent("review-security: changes @ ccccccc")
  expect(detail()).toHaveTextContent("The lead has not judged it yet.")
})

test("filters by product and status; the top bar's workspace narrows the feed", async () => {
  const user = userEvent.setup()
  await open()
  // the filters are chips above the list: Product and Status, with one status in a menu of its own
  await user.click(screen.getByRole("combobox", { name: "Stage" }))
  await user.click(await screen.findByRole("option", { name: "proposed" }))
  expect(titles()).toEqual(["Dark mode for the settings page"])
  expect(within(screen.getByRole("radiogroup", { name: "Status" })).queryByRole("radio", { checked: true })).toBeNull()

  await user.click(within(screen.getByRole("radiogroup", { name: "Product" })).getByRole("radio", { name: "gadget (beta)" }))
  expect(screen.getByText("gadget's backlog has no proposed items.")).toBeInTheDocument()

  await user.click(within(screen.getByRole("radiogroup", { name: "Status" })).getByRole("radio", { name: /^Open/ }))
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
  await user.click(rowOf_("Dark mode for the settings page"))
  expect(detail()).toHaveTextContent("b3 · Dark mode for the settings page")
  await user.click(rowOf_("Sign-in remembers the last workspace"))
  await waitFor(() => expect(within(detail()).getByRole("region", { name: "Why" })).toHaveTextContent("Problem: every sign-in lands on the default workspace."))
  const criteria = within(detail()).getByRole("region", { name: "Criteria" })
  expect([...criteria.querySelectorAll("li")].map((l) => l.textContent?.replace("✓", ""))).toEqual([
    "Signing in opens the last workspace Evidence: unit test",
    "A removed workspace falls back to the default Evidence: screenshot",
  ])
  expect(criteria).toHaveTextContent("Signed off by widget-lead on 2 Dec.")
  expect(within(detail()).getByRole("region", { name: "Linked PRs" })).toHaveTextContent("widget#41 approved @ aaaaaaa by widget-pr-41-review")
  expect(within(detail()).getByRole("region", { name: "Verdict" })).toHaveTextContent("The lead has not judged it yet.")
  // nothing was sent by looking
  expect(acts).toEqual([])

  await user.click(screen.getByRole("radio", { name: "Done 1" }))
  await user.click(rowOf_("Export the report as CSV"))
  const verdict = within(detail()).getByRole("region", { name: "Verdict" })
  await waitFor(() => expect(verdict).toHaveTextContent("accepted by widget-lead"))
  expect(verdict).toHaveTextContent(": all criteria met")
  expect(verdict).toHaveTextContent("widget#39 at bbbbbbb")
  expect(verdict).toHaveTextContent("evidence .cel/pages/csv.png")
  expect(posted).toEqual([])
})

test("the list itself has no buttons, and looking at items sends nothing", async () => {
  const user = userEvent.setup()
  await open()
  expect(within(list()).queryAllByRole("button")).toEqual([])
  await user.click(rowOf_("Offline queue for uploads"))
  expect(detail()).toHaveTextContent("b1 · Offline queue for uploads")
  expect(posted).toEqual([])
  expect(acts).toEqual([])
})

test("reviews that couldn't be read say review unknown on every PR, never no review recorded", async () => {
  const user = userEvent.setup()
  feed = backlogFeed({ unavailable: ["reviews:alpha"] })
  await open()
  await user.click(rowOf_("Sign-in remembers the last workspace"))
  await waitFor(() => expect(detail()).toHaveTextContent("widget#41 review unknown"))
  expect(detail()).toHaveTextContent("widget#42 review unknown")
  expect(screen.getByRole("status")).toHaveTextContent("Couldn't read alpha's PR reviews, so review verdicts are unknown.")
  expect(screen.queryByText("no review recorded")).toBeNull()
})

test("a backlog whose refresh failed keeps its items and says as of when", async () => {
  const asOf = "2026-12-05T09:42:00.000Z"
  feed = backlogFeed({ products: [{ ws: "alpha", name: "widget", state: "stale", as_of: asOf, done: 1 }, { ws: "beta", name: "gadget", state: "read", as_of: null, done: 0 }] })
  await open()
  expect(titles()).toEqual(["Sign-in remembers the last workspace", "Dark mode for the settings page", "Offline queue for uploads"])
  expect(screen.getByRole("status")).toHaveTextContent("Couldn't refresh alpha's backlog; showing it as of 04:42.")
  expect(screen.getByRole("status")).not.toHaveTextContent("Couldn't refresh beta")
})

test("the keyboard moves the selection with J and K, Enter goes into the detail and Escape brings focus back to the row", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(rowOf_("Sign-in remembers the last workspace"))
  await user.keyboard("j")
  expect(detail()).toHaveTextContent("b3 · Dark mode for the settings page")
  expect(rowOf_("Dark mode for the settings page")).toHaveAttribute("aria-selected", "true")
  await waitFor(() => expect(rowOf_("Dark mode for the settings page")).toHaveFocus())
  await user.keyboard("k")
  expect(detail()).toHaveTextContent("b1 · Sign-in remembers the last workspace")
  await waitFor(() => expect(rowOf_("Sign-in remembers the last workspace")).toHaveFocus())
  await user.keyboard("{Enter}")
  expect(detail()).toHaveFocus()
  await user.keyboard("{Escape}")
  await waitFor(() => expect(rowOf_("Sign-in remembers the last workspace")).toHaveFocus())
})

test("j and k leave the list alone while the search is open, wherever the key lands", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(rowOf_("Sign-in remembers the last workspace"))
  await user.click(screen.getByRole("button", { name: /Search or do/ }))
  await screen.findByRole("combobox", { name: /Search pages/ })
  // a key from the page behind the open dialog, as a click outside its field leaves it
  fireEvent.keyDown(document.body, { key: "j" })
  expect(rowOf_("Sign-in remembers the last workspace")).toHaveAttribute("aria-selected", "true")
  await user.keyboard("{Escape}")
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
  fireEvent.keyDown(document.body, { key: "j" })
  expect(rowOf_("Dark mode for the settings page")).toHaveAttribute("aria-selected", "true")
})

test("the search for a product's name lists its groups in order, the product first and done items after open ones", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("button", { name: /Search or do/ }))
  await user.type(await screen.findByRole("combobox", { name: /Search pages/ }), "widget")
  const dialog = screen.getByRole("dialog")
  await waitFor(() => expect(within(dialog).getAllByRole("option").some((o) => o.textContent?.startsWith("b2 "))).toBe(true))
  const groups = [...dialog.querySelectorAll("[data-slot=command-group-label]")].map((g) => g.textContent)
  // "Defer all for widget" is an action the product's name finds, so Actions leads; the products and items keep their order
  expect(groups.slice(0, 3)).toEqual(["Actions", "Products", "Items"])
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
  expect(await screen.findByText("1 product with no open items: gadget (beta).")).toBeInTheDocument()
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
  for (const label of ["Product", "Status", "Stage", "Backlog items"]) expect(labels, `${label} is missing from the snapshot`).toContain(label)
  const items = components.find((e) => e.label === "Backlog items")!
  expect(items.items).toHaveLength(3)
  for (const title of ["Sign-in remembers the last workspace", "Dark mode for the settings page", "Offline queue for uploads"])
    expect(items.items!.some((i) => i.label.includes(title)), `${title} is not offered to the agent`).toBe(true)
  let result = await agent.act({ steps: [{ ref: "Stage", action: "setValue", args: ["ready"] }] })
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

// --- search as the owner types ----------------------------------------------------------------------------------

const searchBox = () => screen.getByRole("searchbox", { name: "Search the backlog and its archive, by id or words" })
const status = () => screen.getByRole("status")
// the rows of whichever list is showing: the page's, or the search's
const shownTitles = () => within(screen.getByRole("listbox", { name: /^(Backlog items|Search:)/ })).getAllByRole("option").map((o) => o.querySelector("b")!.textContent)
const archiveAnswer = (q: string, items: Item[], unavailable: string[] = []): SearchAnswer => ({
  at: "2026-12-05T10:00:00.000Z",
  words: [q],
  items,
  unavailable,
})

test("the page's own matches show as he types, before the archive has answered, and the one status line says it is still being searched", async () => {
  const user = userEvent.setup()
  searchGates = { remembers: Promise.withResolvers<void>().promise }
  await open()
  await user.type(searchBox(), "remembers")
  expect(await screen.findByRole("listbox", { name: "Search: remembers" })).toBeInTheDocument()
  expect(shownTitles()).toEqual(["Sign-in remembers the last workspace"])
  expect(within(status()).getByText("The archive is still being searched.")).toBeInTheDocument()
  // nothing is said about no matches while the archive is unanswered
  expect(screen.queryByText(/Nothing in a backlog/)).not.toBeInTheDocument()
})

test("the server is asked about 100 ms after the words stop changing, not later, so its matches come soon after the page's own", async () => {
  const user = userEvent.setup()
  await open()
  await user.type(searchBox(), "remembers")
  await waitFor(() => expect(asked).toContain("/api/v2/backlog/search?ws=all&q=remembers"), { timeout: 200 })
})

test("an answer for older words never replaces the answer for the words typed since, even when it comes last", async () => {
  const user = userEvent.setup()
  const older = Promise.withResolvers<void>()
  const old = { ...backlogFeed().items[2], id: "b8", title: "Answer for the old words", archived: true }
  const newer = { ...backlogFeed().items[2], id: "b7", title: "Answer for the newer words", archived: true }
  searchGates = { old: older.promise }
  searchedBy = { old: archiveAnswer("old", [old]), newer: archiveAnswer("newer", [newer]) }
  await open()
  await user.type(searchBox(), "old")
  await waitFor(() => expect(asked).toContain("/api/v2/backlog/search?ws=all&q=old"))
  await user.clear(searchBox())
  await user.type(searchBox(), "newer")
  await waitFor(() => expect(shownTitles()).toEqual(["Answer for the newer words"]))
  older.resolve()
  const settle = Promise.withResolvers<void>()
  setTimeout(settle.resolve, 50)
  await settle.promise
  expect(shownTitles()).toEqual(["Answer for the newer words"])
  expect(screen.queryByText("Answer for the old words")).not.toBeInTheDocument()
})

test("a search with no match says so only after the archive has answered too", async () => {
  const user = userEvent.setup()
  const gate = Promise.withResolvers<void>()
  searchGates = { zzqx: gate.promise }
  await open()
  await user.type(searchBox(), "zzqx")
  await screen.findByText("Searching the backlog and its archive for zzqx.")
  expect(screen.queryByText(/Nothing in a backlog or its archive matches/)).not.toBeInTheDocument()
  gate.resolve()
  expect(await screen.findByText("Nothing in a backlog or its archive matches zzqx.")).toBeInTheDocument()
  expect(within(status()).getByText("0 matches in the backlog and its archive.")).toBeInTheDocument()
})

test("the server's matches are added after the page's own, and no row already shown moves or vanishes", async () => {
  const user = userEvent.setup()
  const gate = Promise.withResolvers<void>()
  searchGates = { re: gate.promise }
  const magic = { ...backlogFeed().items[1], id: "b9", title: "Release notes for the report", status: "dropped", verdict: null, prs: [], archived: true }
  // the server answers with every match it has: "re" holds in the working item, in the finished one it does not hold, and in the archive
  searchedBy = { re: archiveAnswer("re", [backlogFeed().items[0], backlogFeed().items[1], magic], []) }
  await open()
  await user.type(searchBox(), "re")
  await screen.findByRole("listbox", { name: "Search: re" })
  const before = shownTitles()
  expect(before).toEqual(["Sign-in remembers the last workspace"])
  gate.resolve()
  await waitFor(() => expect(shownTitles()).toHaveLength(3))
  expect(shownTitles().slice(0, 1)).toEqual(before)
  expect(shownTitles()[1]).toBe("Export the report as CSV")
  expect(shownTitles()[2]).toBe("Release notes for the report")
  expect(within(status()).getByText("3 matches in the backlog and its archive.")).toBeInTheDocument()
})

test("a slower answer to an older request for the same query never replaces the newer one", async () => {
  const user = userEvent.setup()
  // the first "aaa" request is held; the second one, after the words were cleared and typed again, is held too and answers first
  const first = Promise.withResolvers<void>()
  const second = Promise.withResolvers<void>()
  const stale = { ...backlogFeed().items[2], id: "b8", title: "Stale answer for aaa", archived: true }
  const fresh = { ...backlogFeed().items[2], id: "b7", title: "Fresh answer for aaa", archived: true }
  searchGates = { aaa: first.promise }
  searchedBy = { aaa: archiveAnswer("aaa", [stale]) }
  await open()
  await user.type(searchBox(), "aaa")
  await waitFor(() => expect(asked.some((u) => u.includes("q=aaa"))).toBe(true))
  searchGates = { aaa: second.promise }
  searchedBy = { aaa: archiveAnswer("aaa", [fresh]) }
  await user.clear(searchBox())
  await user.type(searchBox(), "aaa")
  await waitFor(() => expect(asked.filter((u) => u.includes("q=aaa"))).toHaveLength(2))
  second.resolve()
  expect(await screen.findByText("Fresh answer for aaa")).toBeInTheDocument()
  first.resolve()
  const pause = Promise.withResolvers<void>()
  setTimeout(pause.resolve, 50)
  await pause.promise
  expect(screen.queryByText("Stale answer for aaa")).not.toBeInTheDocument()
  expect(screen.getByText("Fresh answer for aaa")).toBeInTheDocument()
})

test("a failed archive search says so and keeps the page's own matches", async () => {
  const user = userEvent.setup()
  searchGates = { remembers: Promise.resolve() }
  searchStatus = 500
  await open()
  await user.type(searchBox(), "remembers")
  expect(await screen.findByText(/The archive search did not answer/)).toBeInTheDocument()
  expect(shownTitles()).toEqual(["Sign-in remembers the last workspace"])
  expect(screen.queryByText(/Nothing in a backlog/)).not.toBeInTheDocument()
})

test("an archive that could not be searched for a workspace is named, and an empty answer then says the archive is unknown", async () => {
  const user = userEvent.setup()
  searchGates = { zzqx: Promise.resolve() }
  searchedBy = { zzqx: archiveAnswer("zzqx", [], ["archive:alpha"]) }
  await open()
  await user.type(searchBox(), "zzqx")
  expect(await screen.findByText("The archive search could not be searched for alpha. The backlog's own matches are shown.")).toBeInTheDocument()
  expect(screen.getByText(/so a match there is unknown/)).toBeInTheDocument()
  expect(screen.queryByText(/Nothing in a backlog or its archive matches/)).not.toBeInTheDocument()
})

// the page's feed refreshes on its own clock: these tests advance it by hand, with the rest of the time still moving
const settle = async () => {
  await act(async () => {
    vi.advanceTimersByTime(20000)
  })
}
const keepClock = () => vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"], shouldAdvanceTime: true })
// a row of the search's list, while a search is showing
const searchRow = (title: string) => within(screen.getByRole("listbox", { name: /^Search:/ })).getByRole("option", { name: new RegExp(title) })

test("an earlier query's answer is not read as the answer to the same words asked again", async () => {
  const user = userEvent.setup()
  const held = Promise.withResolvers<void>()
  searchGates = { zzqx: Promise.resolve() }
  await open()
  await user.type(searchBox(), "zzqx")
  expect(await screen.findByText("Nothing in a backlog or its archive matches zzqx.")).toBeInTheDocument()
  // zzqx again, its answer held: the earlier "nothing" must not be read as this query's answer
  searchGates = { zzqx: held.promise }
  await user.clear(searchBox())
  await user.type(searchBox(), "zzqx")
  expect(await screen.findByText("Searching the backlog and its archive for zzqx.")).toBeInTheDocument()
  expect(screen.queryByText("Nothing in a backlog or its archive matches zzqx.")).not.toBeInTheDocument()
  expect(within(status()).queryByText("0 matches in the backlog and its archive.")).not.toBeInTheDocument()
  held.resolve()
  expect(await screen.findByText("Nothing in a backlog or its archive matches zzqx.")).toBeInTheDocument()
})

test("a status the owner's feed changes to after the answer shows in the row and in Details, once the server answers again", async () => {
  const user = userEvent.setup()
  keepClock()
  await open()
  // the server answers with the item as it was when it read it: building
  const answered = backlogFeed().items[0]
  searchedBy = { remembers: archiveAnswer("remembers", [answered]) }
  await user.type(searchBox(), "remembers")
  await screen.findByRole("listbox", { name: "Search: remembers" })
  await waitFor(() => expect(within(status()).getByText("1 match in the backlog and its archive.")).toBeInTheDocument())
  // the owner's feed moves on: the item is accepted now, and the server's next answer says so
  const items = backlogFeed().items
  feed = backlogFeed({ items: [{ ...items[0], status: "accepted" }, ...items.slice(1)] })
  searchedBy = { remembers: archiveAnswer("remembers", [{ ...items[0], status: "accepted" }]) }
  await settle()
  await waitFor(() => expect(searchRow("Sign-in remembers the last workspace").textContent).toContain("accepted"))
  expect([...searchRow("Sign-in remembers the last workspace").querySelectorAll(".meta, b")].map((e) => e.textContent)).toContain("b1 · accepted · no verdict yet")
  expect(detail()).toHaveTextContent("widget (alpha) · accepted · rank 1")
  expect(detail()).not.toHaveTextContent("widget (alpha) · building")
})

test("an item the page's feed starts to match after the answer appears in the search", async () => {
  const user = userEvent.setup()
  keepClock()
  await open()
  searchedBy = { sprocket: archiveAnswer("sprocket", []) }
  await user.type(searchBox(), "sprocket")
  expect(await screen.findByText("Nothing in a backlog or its archive matches sprocket.")).toBeInTheDocument()
  // the page's feed now has an open item named after sprocket: the page's own rows decide it matches
  const items = backlogFeed().items
  feed = backlogFeed({ items: [items[0], items[1], { ...items[2], title: "Sprocket theme for the settings page" }] })
  await settle()
  expect(await screen.findByRole("option", { name: /Sprocket theme for the settings page/ })).toBeInTheDocument()
  expect(screen.queryByText("Nothing in a backlog or its archive matches sprocket.")).not.toBeInTheDocument()
})

test("an item the page's feed stops matching after the answer goes off the search, even though the server's answer still has it", async () => {
  const user = userEvent.setup()
  keepClock()
  await open()
  searchedBy = { remembers: archiveAnswer("remembers", [backlogFeed().items[0]]) }
  await user.type(searchBox(), "remembers")
  await screen.findByRole("option", { name: /Sign-in remembers the last workspace/ })
  await waitFor(() => expect(within(status()).getByText("1 match in the backlog and its archive.")).toBeInTheDocument())
  // the page's own title changes so the words no longer match: the server's older answer must not keep it
  const items = backlogFeed().items
  feed = backlogFeed({ items: [{ ...items[0], title: "Sign-in keeps the workspace" }, ...items.slice(1)] })
  await settle()
  expect(screen.queryByRole("option", { name: /Sign-in/ })).not.toBeInTheDocument()
  expect(within(status()).getByText("0 matches in the backlog and its archive.")).toBeInTheDocument()
})

test("an item archived between the page's read and the server's answer is shown once and not lost", async () => {
  const user = userEvent.setup()
  keepClock()
  await open()
  const items = backlogFeed().items
  const archived = { ...items[1], status: "accepted", archived: true }
  searchedBy = { re: archiveAnswer("re", [archived]) }
  await user.type(searchBox(), "re")
  await waitFor(() => expect(within(status()).getByText("2 matches in the backlog and its archive.")).toBeInTheDocument())
  expect(shownTitles().filter((t) => t === "Export the report as CSV")).toHaveLength(1)
  feed = backlogFeed({ items: [items[0], archived, items[2]] })
  await settle()
  expect(shownTitles().filter((t) => t === "Export the report as CSV")).toHaveLength(1)
  expect(searchRow("Export the report as CSV").textContent).toContain("archived")
})

test("typing asks the server once when the words settle, not once per keystroke", async () => {
  await open()
  // the words settle on fake timers: the debounce is advanced, not waited for
  // fake timers that still tick with real time: user-event's own waits resolve, and the debounce is advanced by hand
  vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"], shouldAdvanceTime: true })
  try {
    const user = userEvent.setup({ delay: null })
    await user.type(searchBox(), "remembers")
    expect(asked.filter((u) => u.startsWith("/api/v2/backlog/search"))).toHaveLength(0)
    await act(async () => {
      vi.advanceTimersByTime(400)
    })
    expect(asked.filter((u) => u.startsWith("/api/v2/backlog/search"))).toHaveLength(1)
  } finally {
    vi.useRealTimers()
  }
})

test("search finds a finished and an archived item by a word in its why, and says where each one is", async () => {
  const user = userEvent.setup()
  const items = backlogFeed().items
  const finished = { ...items[1], why: "The export keeps the exporter's columns" }
  const archived = { ...items[2], id: "b9", title: "Old idea", rank: null, status: "dropped", archived: true, why: "a retired exporter", verdict: null, prs: [] }
  searched = { at: "2026-12-05T10:00:00.000Z", words: ["exporter"], items: [finished, archived], unavailable: [] }
  await open()
  await user.type(searchBox(), "exporter")
  await screen.findByRole("listbox", { name: "Search: exporter" })
  await waitFor(() => expect(within(status()).getByText("2 matches in the backlog and its archive.")).toBeInTheDocument())
  expect(shownTitles()).toEqual(["Export the report as CSV", "Old idea"])
  expect(searchRow("Old idea").textContent).toContain("archived")
})

// --- the filters and counts cover every item ---------------------------------------------------------------------------

test("each filter and count covers every item: Open, Done and Archived, and a stage's own list", async () => {
  const user = userEvent.setup()
  const items = backlogFeed().items
  const dropped = { ...items[2], id: "b9", title: "Old idea that was dropped", rank: null, status: "dropped", archived: true, verdict: null }
  const landed = { ...items[2], id: "b7", title: "Shipped theme", rank: null, status: "landed", verdict: null }
  feed = backlogFeed({
    items: [...items, dropped, landed],
    products: [
      { ws: "alpha", name: "widget", state: "read", as_of: null, done: 2, archived: 1 },
      { ws: "beta", name: "gadget", state: "read", as_of: null, done: 0, archived: 0 },
    ],
  })
  await open()
  // the counts come from the first answer, which counts every item, the finished and the archived ones too
  expect(screen.getByRole("radio", { name: "Open 3" })).toBeInTheDocument()
  expect(screen.getByRole("radio", { name: "Done 2" })).toBeInTheDocument()
  expect(screen.getByRole("radio", { name: "Archived 1" })).toBeInTheDocument()
  await user.click(screen.getByRole("radio", { name: "Done 2" }))
  await waitFor(() => expect(titles()).toEqual(["Export the report as CSV", "Shipped theme"]))
  await user.click(screen.getByRole("radio", { name: "Archived 1" }))
  await waitFor(() => expect(titles()).toEqual(["Old idea that was dropped"]))
  await user.click(screen.getByRole("combobox", { name: "Stage" }))
  await user.click(await screen.findByRole("option", { name: "landed" }))
  await waitFor(() => expect(titles()).toEqual(["Shipped theme"]))
})

test("a link to an archived item opens it on the Archived filter, with its criteria", async () => {
  const items = backlogFeed().items
  const archived = {
    ...items[2],
    id: "b9",
    title: "Old idea that was dropped",
    rank: null,
    status: "dropped",
    archived: true,
    why: "Why it was archived",
    acceptance: [{ id: "a1", text: "Archived criterion text", evidence: null }],
    verdict: null,
    prs: [],
  }
  feed = backlogFeed({
    items: [...items, archived],
    products: [
      { ws: "alpha", name: "widget", state: "read", as_of: null, done: 1, archived: 1 },
      { ws: "beta", name: "gadget", state: "read", as_of: null, done: 0, archived: 0 },
    ],
  })
  await open("/backlog?item=alpha%2Fwidget%2Fb9")
  await waitFor(() => expect(within(detail()).getByRole("region", { name: "Criteria" })).toHaveTextContent("Archived criterion text"))
  expect(within(detail()).getByRole("region", { name: "Why" })).toHaveTextContent("Why it was archived")
  expect(screen.getByRole("radio", { name: "Archived 1" })).toBeChecked()
  expect(titles()).toEqual(["Old idea that was dropped"])
  expect(detail()).toHaveTextContent("b9 · Old idea that was dropped")
})

test("a finished list or an item that cannot be read says so, and is never drawn as empty", async () => {
  const user = userEvent.setup()
  partStatus = { "list:done": 500 }
  await open()
  // one product, so its own count is the only one a done line could name: the list's failure says so, not a count
  await user.click(within(screen.getByRole("radiogroup", { name: "Product" })).getByRole("radio", { name: "widget (alpha)" }))
  await user.click(screen.getByRole("radio", { name: "Done 1" }))
  expect(await screen.findByText("Couldn't read the done items, so what is in them is unknown.")).toBeInTheDocument()
  expect(screen.queryByText(/no done items/)).toBeNull()
  partStatus = { item: 500 }
  await user.click(screen.getByRole("radio", { name: "Open 2" }))
  await user.click(rowOf_("Dark mode for the settings page"))
  expect((await within(detail()).findAllByText("Couldn't read its why, criteria and history, so they are unknown.")).length).toBeGreaterThan(0)
  expect(within(detail()).queryByText("No why written.")).toBeNull()
  expect(within(detail()).queryByText("The lead has not judged it yet.")).toBeNull()
})

test("an archive that cannot be read says so on the Archived filter, and is never drawn as an empty archive", async () => {
  const user = userEvent.setup()
  partStatus = { "list:archived": 500 }
  await open()
  await user.click(within(screen.getByRole("radiogroup", { name: "Product" })).getByRole("radio", { name: "widget (alpha)" }))
  await user.click(screen.getByRole("radio", { name: /^Archived/ }))
  expect(await screen.findByText("Couldn't read the archive, so what is in it is unknown.")).toBeInTheDocument()
  expect(screen.queryByText(/has no archived items/)).toBeNull()
})

// --- links, the stamp and the parts (b275, decided on #900) ----------------------------------------------------------
// the feed with one archived item, b9, which the first answer does not hold: a link to it is read through the item part
const archivedFeed = (over: Partial<Item> = {}) => {
  const items = backlogFeed().items
  const archived: Item = { ...items[2], id: "b9", title: "Old idea that was dropped", rank: null, status: "dropped", archived: true, why: "Why it was archived", acceptance: [{ id: "a1", text: "Archived criterion text", evidence: null }], verdict: null, prs: [], ...over }
  return backlogFeed({
    items: [...items, archived],
    products: [
      { ws: "alpha", name: "widget", state: "read", as_of: null, done: 1, archived: 1 },
      { ws: "beta", name: "gadget", state: "read", as_of: null, done: 0, archived: 0 },
    ],
  })
}
const archivedAsks = () => asked.filter((u) => u.startsWith("/api/v2/backlog/list") && u.includes("part=archived")).length

test("a link whose item answers an error is asked again, and opens once the item answers", async () => {
  keepClock()
  feed = archivedFeed()
  itemSeq = [500, 200]
  await open("/backlog?item=alpha%2Fwidget%2Fb9")
  await settle()
  await waitFor(() => expect(detail()).toHaveTextContent("b9 · Old idea that was dropped"))
})

test("a link to an item whose workspace is still being read (503) waits: no other item is selected in its place", async () => {
  keepClock()
  feed = archivedFeed()
  itemSeq = [503, 200]
  await open("/backlog?item=alpha%2Fwidget%2Fb9")
  // nothing is selected in its place: the Selected item panel does not show the first item
  expect(document.querySelector('section[aria-label="Selected item"]')?.textContent ?? "").not.toContain("Sign-in remembers the last workspace")
  await settle()
  await waitFor(() => expect(detail()).toHaveTextContent("b9 · Old idea that was dropped"))
})

test("a link the server says is not in this backlog (404) is given up, and the first item is selected", async () => {
  keepClock()
  feed = backlogFeed()
  itemSeq = [404]
  await open("/backlog?item=alpha%2Fwidget%2Fb99")
  await waitFor(() => expect(detail()).toHaveTextContent("b1 · Sign-in remembers the last workspace"))
})

test("a linked item stays selected while its archived list is still being read, and no other item takes its place", async () => {
  feed = archivedFeed()
  const gate = Promise.withResolvers<void>()
  partGate = { "list:archived": gate.promise }
  await open("/backlog?item=alpha%2Fwidget%2Fb9")
  await waitFor(() => expect(detail()).toHaveTextContent("b9 · Old idea that was dropped"))
  expect(screen.queryByText("Sign-in remembers the last workspace")).toBeNull()
  gate.resolve()
})

test("a linked item stays selected when its archived list cannot be read, and the words say so beside it", async () => {
  feed = archivedFeed()
  partStatus = { "list:archived": 500 }
  await open("/backlog?item=alpha%2Fwidget%2Fb9")
  await waitFor(() => expect(detail()).toHaveTextContent("b9 · Old idea that was dropped"))
  expect(await screen.findByText("Couldn't read the archive, so what is in it is unknown.")).toBeInTheDocument()
})

test("a linked item is not swapped for the first row of a list read before the item was archived", async () => {
  feed = archivedFeed()
  const decoy: Item = { ...backlogFeed().items[2], id: "b8", title: "Decoy archived item", status: "dropped", archived: true, rank: null, verdict: null, prs: [], acceptance: [] }
  partOverride = { archived: [decoy] }
  await open("/backlog?item=alpha%2Fwidget%2Fb9")
  await waitFor(() => expect(detail()).toHaveTextContent("b9 · Old idea that was dropped"))
  expect(screen.getByRole("option", { name: /Decoy archived item/ })).toBeInTheDocument()
})

test("ten first answers with the same items ask an open archive once; a changed why asks it again", async () => {
  keepClock()
  feed = archivedFeed()
  await open()
  await userEvent.setup().click(screen.getByRole("radio", { name: /^Archived/ }))
  await waitFor(() => expect(archivedAsks()).toBe(1))
  for (let i = 0; i < 10; i++) await settle()
  expect(archivedAsks()).toBe(1)
  feed = archivedFeed({ why: "A changed why" })
  await settle()
  await waitFor(() => expect(archivedAsks()).toBe(2))
  await waitFor(() => expect(within(detail()).getByRole("region", { name: "Why" })).toHaveTextContent("A changed why"))
})

test("an open search is asked again when an archived item the page does not hold is retitled", async () => {
  keepClock()
  const user = userEvent.setup()
  feed = archivedFeed()
  await open()
  await user.type(searchBox(), "dropped")
  await waitFor(() => expect(asked.filter((u) => u.includes("/api/v2/backlog/search") && u.includes("q=dropped")).length).toBe(1))
  feed = archivedFeed({ title: "Retitled idea" })
  await settle()
  await waitFor(() => expect(asked.filter((u) => u.includes("/api/v2/backlog/search") && u.includes("q=dropped")).length).toBeGreaterThan(1))
})

test("a change while an item is open refreshes it, without a click", async () => {
  keepClock()
  await open()
  await waitFor(() => expect(detail()).toHaveTextContent("builder widget-orch"))
  const items = backlogFeed().items
  feed = backlogFeed({ items: items.map((i) => (i.ws === "alpha" && i.id === "b1" ? { ...i, why: "Changed while it was open" } : i)) })
  await settle()
  await waitFor(() => expect(within(detail()).getByRole("region", { name: "Why" })).toHaveTextContent("Changed while it was open"))
})

// --- acting on an item (b127) ---------------------------------------------------------------------------------------

const change = () => within(detail()).getByRole("region", { name: "Change this item" })
const on = (name: string) => within(change()).getByRole("button", { name })

test("criteria are ticked once the lead accepted the item, with their evidence; until then they are not", async () => {
  const user = userEvent.setup()
  await open()
  const criteria = () => within(detail()).getByRole("region", { name: "Criteria" })
  await user.click(screen.getByRole("radio", { name: "Done 1" }))
  await user.click(rowOf_("Export the report as CSV"))
  await waitFor(() => expect(within(criteria()).getByRole("checkbox", { name: "a1: met" })).toBeChecked())
  expect(criteria()).toHaveTextContent("The report downloads as CSV Evidence: test")
  expect(criteria()).toHaveTextContent("Ticked: the lead accepted it.")
  await user.click(screen.getByRole("radio", { name: /^Open/ }))
  await user.click(rowOf_("Sign-in remembers the last workspace"))
  await waitFor(() => expect(within(criteria()).getByRole("checkbox", { name: "a1: not judged yet" })).not.toBeChecked())
})

test("the item's history says when it was written, signed off, reviewed and judged", async () => {
  await open()
  const history = within(detail()).getByRole("region", { name: "History" })
  await waitFor(() => expect(within(history).getAllByRole("listitem").length).toBeGreaterThan(1))
  const lines = within(history).getAllByRole("listitem").map((l) => l.textContent)
  expect(lines[0]).toMatch(/^Written/)
  expect(lines).toEqual(expect.arrayContaining(["Criteria signed off by widget-lead · 2 Dec", "Taken by widget-orch", "Built by widget#41", "widget#41: review approved by widget-pr-41-review · 3 Dec"]))
})

test("Open, Done and Archived are three lists; the archive is apart from the working list", async () => {
  const user = userEvent.setup()
  const items = backlogFeed().items
  feed = backlogFeed({
    items: [...items, { ...items[2], id: "b9", title: "Old idea that was dropped", rank: null, status: "dropped", archived: true }],
    products: [
      { ws: "alpha", name: "widget", state: "read", as_of: null, done: 1, archived: 1 },
      { ws: "beta", name: "gadget", state: "read", as_of: null, done: 0, archived: 0 },
    ],
  })
  await open()
  expect(titles()).not.toContain("Old idea that was dropped")
  expect(screen.getByRole("radio", { name: "Archived 1" })).toBeInTheDocument()
  await user.click(screen.getByRole("radio", { name: "Archived 1" }))
  expect(titles()).toEqual(["Old idea that was dropped"])
  await waitFor(() => expect(within(detail()).getByRole("region", { name: "History" })).toHaveTextContent("Moved to the archive"))
  // an archived item is not changed from here
  for (const name of ["Sign off", "Move up", "Move down", "Drop"]) expect(on(name)).toBeDisabled()
  await user.click(screen.getByRole("radio", { name: "Done 1" }))
  await waitFor(() => expect(titles()).toEqual(["Export the report as CSV"]))
})

// the proposed item with one criterion, so Sign off and Drop are on (b3 is the item every press below changes)
const withCriteria = () => {
  const items = backlogFeed().items
  feed = backlogFeed({ items: [...items.slice(0, 2), { ...items[2], acceptance: [{ id: "a1", text: "It is dark", evidence: null }] }, items[3]] })
}
// the item's whole is read: Sign off is on once its criteria are in
const signOffOn = async () => waitFor(() => expect(on("Sign off")).toBeEnabled())

test("a press says what it is doing at once, holds its controls until cel answers, and a second press sends nothing", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  withCriteria()
  await open()
  await user.click(rowOf_("Dark mode for the settings page"))
  await signOffOn()
  await user.click(on("Sign off"))
  expect(screen.getByText("Signing off b3.")).toBeInTheDocument()
  expect(on("Sign off")).toHaveAttribute("aria-disabled", "true")
  expect(on("Sign off")).toHaveFocus()
  expect(on("Move up")).toHaveAttribute("aria-disabled", "true")
  await user.click(on("Sign off"))
  resolve()
  expect(await screen.findByText("Signed off b3")).toBeInTheDocument()
  expect(screen.queryByText("Signing off b3.")).toBeNull()
  expect(acts).toHaveLength(1)
})

test("a refused press says cel's reason, leaves the row as it was, and the control works again", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  reply = { status: 403, text: "only widget's lead seat (widget-lead, or a person holding product-lead for widget, or an owner) does this - jo holds neither product-lead for widget nor owner" }
  withCriteria()
  await open()
  await user.click(rowOf_("Dark mode for the settings page"))
  await signOffOn()
  await user.click(on("Sign off"))
  expect(screen.getByText("Signing off b3.")).toBeInTheDocument()
  resolve()
  expect(await screen.findByRole("alert")).toHaveTextContent("Not done: only widget's lead seat")
  expect(screen.queryByText("Signing off b3.")).toBeNull()
  expect(on("Sign off")).toBeEnabled()
  expect(on("Sign off")).not.toHaveAttribute("aria-disabled", "true")
  expect(rowOf_("Dark mode for the settings page")).toHaveTextContent("b3 · proposed")
})

test("a sign-off cel refuses shows cel's words, is not a not-sure, and the control works again", async () => {
  const user = userEvent.setup()
  reply = { status: 409, text: "b3 is already signed off", headers: { "x-cel-outcome": "refused" } }
  withCriteria()
  await open()
  await user.click(rowOf_("Dark mode for the settings page"))
  await signOffOn()
  await user.click(on("Sign off"))
  expect(await screen.findByRole("alert")).toHaveTextContent("Not done: b3 is already signed off")
  expect(screen.queryByText("Not sure it was done: the dashboard did not answer. Reading it again.")).toBeNull()
  expect(on("Sign off")).not.toHaveAttribute("aria-disabled", "true")
})

test("when cel does not answer at all, the page says it does not know whether it was done, and reads the backlog again", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  fail = true
  withCriteria()
  await open()
  await user.click(rowOf_("Dark mode for the settings page"))
  await signOffOn()
  const before = asked.filter((u) => u.startsWith("/api/v2/backlog?")).length
  await user.click(on("Sign off"))
  expect(screen.getByText("Signing off b3.")).toBeInTheDocument()
  resolve()
  expect(await screen.findByText("Not sure it was done: the dashboard did not answer. Reading it again.")).toBeInTheDocument()
  expect(screen.queryByText("Signed off b3")).toBeNull()
  await waitFor(() => expect(asked.filter((u) => u.startsWith("/api/v2/backlog?")).length).toBeGreaterThan(before))
})

test("Alt and an arrow say the move at once, and a second Alt press while it waits sends nothing", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  await open()
  await user.click(rowOf_("Dark mode for the settings page"))
  await user.keyboard("{Alt>}{ArrowUp}{/Alt}")
  expect(screen.getByText("Moving b3 up.")).toBeInTheDocument()
  await user.keyboard("{Alt>}{ArrowUp}{/Alt}")
  resolve()
  expect(await screen.findByText("Moved b3 up")).toBeInTheDocument()
  expect(acts).toHaveLength(1)
})

test("Drop it says it is dropping, and its form closes only once cel has answered", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  await open()
  await user.click(rowOf_("Dark mode for the settings page"))
  await user.click(on("Drop"))
  await user.type(within(change()).getByRole("textbox", { name: "Why it is not being built" }), "the design changed")
  await user.click(within(change()).getByRole("button", { name: "Drop it" }))
  expect(screen.getByText("Dropping b3.")).toBeInTheDocument()
  expect(within(change()).getByRole("textbox", { name: "Why it is not being built" })).toBeInTheDocument()
  resolve()
  expect(await screen.findByText("Dropped b3")).toBeInTheDocument()
  expect(screen.queryByRole("textbox", { name: "Why it is not being built" })).toBeNull()
})

test("Sign off sends the item's own verb and says what was done; only a proposed item with criteria has it", async () => {
  const user = userEvent.setup()
  withCriteria()
  await open()
  expect(on("Sign off")).toBeDisabled() // b1 is building
  await user.click(rowOf_("Dark mode for the settings page"))
  await signOffOn()
  await user.click(on("Sign off"))
  await waitFor(() => expect(acts).toHaveLength(1))
  expect(acts[0]).toEqual({ ws: "alpha", product: "widget", id: "b3", action: "ready" })
  expect(await screen.findByText("Signed off b3")).toBeInTheDocument()
  expect(asked.filter((u) => u.startsWith("/api/v2/backlog?")).length).toBeGreaterThan(1)
  // no criteria, nothing to sign off
  cleanup()
  feed = backlogFeed()
  await open()
  await user.click(rowOf_("Dark mode for the settings page"))
  expect(on("Sign off")).toBeDisabled()
})

test("rank moves by the buttons and by Alt with the arrows, one place at a time, and never past either end", async () => {
  const user = userEvent.setup()
  await open()
  expect(on("Move up")).toBeDisabled() // rank 1
  await user.click(on("Move down"))
  await waitFor(() => expect(acts).toHaveLength(1))
  expect(acts[0]).toEqual({ ws: "alpha", product: "widget", id: "b1", action: "rank", rank: 2 })
  await user.click(rowOf_("Dark mode for the settings page"))
  expect(on("Move down")).toBeDisabled() // the last rank, 3
  await user.keyboard("{Alt>}{ArrowDown}{/Alt}")
  expect(acts).toHaveLength(1)
  await user.keyboard("{Alt>}{ArrowUp}{/Alt}")
  await waitFor(() => expect(acts).toHaveLength(2))
  expect(acts[1]).toEqual({ ws: "alpha", product: "widget", id: "b3", action: "rank", rank: 2 })
  expect(await screen.findByText("Moved b3 up")).toBeInTheDocument()
})

// the limit a rank can move to is the product's highest rank, and cel ranks the finished items too: the first answer's top_rank
// counts a finished item's rank, so an open item at the top of the open ranks can still move down past them
test("the rank can move as far as the product's highest rank, which a finished item can hold", async () => {
  const user = userEvent.setup()
  const [active, done] = backlogFeed().items
  feed = backlogFeed({ items: [{ ...active, rank: 4 }, { ...done, id: "b5", title: "Finished at rank nine", rank: 9 }] })
  await open()
  await user.click(rowOf_("Sign-in remembers the last workspace"))
  await user.keyboard("{Alt>}{ArrowDown}{/Alt}")
  await waitFor(() => expect(acts).toHaveLength(1))
  expect(acts[0]).toEqual({ ws: "alpha", product: "widget", id: "b1", action: "rank", rank: 5 })
})

test("Drop asks why and sends it", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(rowOf_("Dark mode for the settings page"))
  await user.click(on("Drop"))
  const send = within(change()).getByRole("button", { name: "Drop it" })
  expect(send).toBeDisabled()
  await user.type(within(change()).getByRole("textbox", { name: "Why it is not being built" }), "the design changed")
  await user.click(send)
  await waitFor(() => expect(acts).toHaveLength(1))
  expect(acts[0]).toEqual({ ws: "alpha", product: "widget", id: "b3", action: "drop", why: "the design changed" })
  expect(await screen.findByText("Dropped b3")).toBeInTheDocument()
})

test("a person who may not change a backlog is refused in cel's words, and the screen says nothing was done", async () => {
  const user = userEvent.setup()
  reply = { status: 403, text: "only widget's lead seat (widget-lead, or a person holding product-lead for widget, or an owner) does this - jo holds neither product-lead for widget nor owner" }
  await open()
  await user.click(rowOf_("Dark mode for the settings page"))
  await user.click(on("Move up"))
  expect(await screen.findByRole("alert")).toHaveTextContent("Not done: only widget's lead seat")
  expect(screen.getByRole("alert")).toHaveTextContent("jo holds neither product-lead for widget nor owner")
  expect(screen.queryByText("Moved b3 up")).toBeNull()
  // choosing another item clears it
  await user.click(rowOf_("Sign-in remembers the last workspace"))
  expect(screen.queryByRole("alert")).toBeNull()
})

test("an item's PRs open from the screen, each in a new tab", async () => {
  await open()
  const link = await within(detail()).findByRole("link", { name: "widget#41" })
  expect(link).toHaveAttribute("href", "https://forge.example/widget/pull/41")
  expect(link).toHaveAttribute("target", "_blank")
})

test("the product page's Backlog tab can act too", async () => {
  const user = userEvent.setup()
  history.replaceState(null, "", "/product?product=alpha%2Fwidget&tab=backlog")
  render(<App />)
  await screen.findByRole("listbox", { name: "Backlog items" })
  await user.click(rowOf_("Dark mode for the settings page"))
  await user.click(on("Move up"))
  await waitFor(() => expect(acts).toHaveLength(1))
  expect(acts[0]).toMatchObject({ id: "b3", action: "rank", rank: 2 })
})

// b237: a product cel names as unreadable is named on the page with its own line, the others stay, and its archive's count is unknown
test("a product whose backlog or archive cel names as unreadable is named on the page, and the rest stay", async () => {
  feed = backlogFeed({ unreadable: [{ ws: "alpha", product: "widget", part: "backlog" }, { ws: "beta", product: "gadget", part: "archive" }] })
  await open()
  expect(await screen.findByText("Couldn't read widget's backlog in alpha, so what's in it is unknown.")).toBeInTheDocument()
  expect(screen.getByRole("status")).toHaveTextContent("Couldn't read gadget's archive in beta, so its archived items may be missing or out of date.")
  expect(screen.getByRole("radio", { name: "Archived unknown" })).toBeInTheDocument()
})

test("an archive that could not be read is named, and its count reads unknown rather than zero", async () => {
  feed = backlogFeed({ unavailable: ["archive:alpha"] })
  await open()
  expect(await screen.findByText("Couldn't read alpha's archive, so its archived items may be missing or out of date.")).toBeInTheDocument()
  expect(screen.getByRole("radio", { name: "Archived unknown" })).toBeInTheDocument()
  expect(screen.queryByRole("radio", { name: "Archived 0" })).toBeNull()
})

test("All products: the products with nothing under the chosen state are named in one line after the list; an unreadable one keeps its own line", async () => {
  const user = userEvent.setup()
  feed = backlogFeed({
    workspaces: ["alpha", "beta", "gamma"],
    products: [
      { ws: "alpha", name: "widget", state: "read", as_of: null, done: 1 },
      { ws: "beta", name: "gadget", state: "read", as_of: null, done: 0 },
      { ws: "beta", name: "sprocket", state: "read", as_of: null, done: 0 },
      { ws: "beta", name: "gizmo", state: "read", as_of: null, done: 0 },
      { ws: "gamma", name: "flange", state: "unavailable", as_of: null, done: 0 },
    ],
    unavailable: ["backlog:gamma"],
  })
  await open()
  // the readable products' items come first; the empty ones are not listed above them
  expect(titles()).toEqual(["Sign-in remembers the last workspace", "Dark mode for the settings page", "Offline queue for uploads"])
  // under All workspaces each is named with its workspace, as the product chips are
  expect(screen.getByText("2 products with no open items: sprocket (beta), gizmo (beta).")).toBeInTheDocument()
  // the unreadable workspace is named as unreadable, never as empty
  expect(screen.getByRole("status")).toHaveTextContent("Couldn't read gamma's backlog.")
  await user.click(within(screen.getByRole("radiogroup", { name: "Status" })).getByRole("radio", { name: "Done 1" }))
  expect(await screen.findByText("3 products with no done items: gadget (beta), sprocket (beta), gizmo (beta).")).toBeInTheDocument()
})

test("the voice showing an item clears the search box as well as the search", async () => {
  const user = userEvent.setup()
  await open()
  await user.type(screen.getByPlaceholderText("Search by id or words"), "zzz")
  expect(screen.getByPlaceholderText("Search by id or words")).toHaveValue("zzz")
  history.pushState(null, "", "/backlog?item=alpha%2Fwidget%2Fb3&shown=1")
  window.dispatchEvent(new PopStateEvent("popstate"))
  await waitFor(() => expect(screen.getByPlaceholderText("Search by id or words")).toHaveValue(""))
})

test("a product's Backlog tab opened on another product's item keeps its own status filter", async () => {
  const gadget = backlogItems().find((i) => i.product === "gadget")!
  feed = backlogFeed({ items: [...backlogItems(), { ...gadget, id: "b2", title: "Gadget export", rank: 2, status: "accepted" }] })
  await open("/product?product=alpha%2Fwidget&tab=backlog&item=beta%2Fgadget%2Fb2")
  expect(screen.getByRole("radio", { name: "Open 2" })).toBeChecked()
  expect(titles()).toEqual(["Sign-in remembers the last workspace", "Dark mode for the settings page"])
})
