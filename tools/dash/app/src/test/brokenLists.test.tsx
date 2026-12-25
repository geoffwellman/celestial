import { act, render, screen } from "@testing-library/react"
import { afterEach, beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import { forgetBreaks } from "../boundary"
import { card, pulls } from "./pulls-fixture"
import { checkpointFeed, checkpointProduct, checkpointWhole, decisionList, decisionsFeed, home, newsFeed, runRow, runsFeed, shellFeed } from "./fixture"
import { quietCaught } from "./caught"

// The lists, with their filters and counts: a broken record the list cannot draw is kept to the same scope as its neighbours,
// counted where the list counts, and reported to the server once. Each answer is a new object, as a poll gives.
type Feed = () => Response
const feeds = new Map<string, Feed>()
const json = (body: unknown): Feed => () => ({ ok: true, status: 200, headers: new Headers(), json: async () => body, text: async () => "" }) as unknown as Response
const serve = (prefix: string, feed: Feed) => feeds.set(prefix, feed)
const drive = async () => act(() => vi.advanceTimersByTimeAsync(9000))
const posts: string[] = []
const reports = () => posts.map((body) => JSON.parse(body) as Record<string, unknown>).filter((r) => r.event === "break")

beforeEach(() => {
  forgetBreaks()
  feeds.clear()
  posts.length = 0
  vi.useFakeTimers({ shouldAdvanceTime: true })
  localStorage.clear()
  serve("/api/v2/shell", json(shellFeed()))
  serve("/api/v2/news", json(newsFeed()))
  serve("/api/v2/decisions", json(decisionsFeed()))
  serve("/api/v2/home", json(home()))
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      const u = String(url)
      if (u === "/api/client-log") {
        posts.push(String(init?.body ?? ""))
        return new Response(null, { status: 204 })
      }
      const hit = [...feeds.keys()].find((prefix) => u.startsWith(prefix))
      return hit ? feeds.get(hit)!() : new Response("not in this test", { status: 503 })
    })
  )
  history.replaceState(null, "", "/")
})
afterEach(() => {
  vi.useRealTimers()
  vi.restoreAllMocks()
  vi.unstubAllGlobals()
})

// a record whose read of `field` throws: the list's own steps that read that field cannot draw it
const breaks = <T extends object>(record: T, field: string): T => {
  Object.defineProperty(record, field, {
    get() {
      throw new TypeError(`the ${field} cannot be read`)
    },
  })
  return record
}

test("Risk: a call that cannot be drawn counts as shown: no 'Showing the newest' line when every call is on the page", async () => {
  quietCaught()
  // the answer is shaped as the server shapes it; then one call's repo cannot be read, as a list step would meet it
  const feed = checkpointFeed(checkpointWhole({ products: [checkpointProduct()] }))
  const broken = breaks({ ...feed.calls[1], id: "widget#88@bad", pr: 88 } as never, "repo")
  feed.calls[1] = broken
  serve("/api/v2/checkpoint", json(feed))
  history.replaceState(null, "", "/risk")
  render(<App />)
  expect(await screen.findByText("Could not draw widget#88@bad.")).toBeInTheDocument()
  expect(screen.queryByText(/Showing the newest/)).toBeNull()
  expect(screen.queryByRole("button", { name: /Show .* more/ })).toBeNull()
})

test("Runs: when the only run cannot be drawn, its line is drawn and the page does not say No runs yet", async () => {
  quietCaught()
  const only = breaks(runRow({ id: "261208-100000-only" }), "status")
  serve("/api/v2/runs", json(runsFeed({ runs: [only] })))
  history.replaceState(null, "", "/runs")
  render(<App />)
  expect(await screen.findByText("Could not draw alpha/widget/261208-100000-only.")).toBeInTheDocument()
  expect(screen.queryByText(/No runs yet/)).toBeNull()
})

test("Runs: a run that cannot be drawn belongs to its product: another product's page does not show it; one whose product cannot be read shows everywhere", async () => {
  quietCaught()
  const other = breaks(runRow({ ws: "beta", product: "gadget", id: "261208-110000-other" }), "status")
  const unread = breaks(runRow({ id: "261208-120000-unread" }), "product")
  serve("/api/v2/runs", json(runsFeed({ runs: [runRow(), other, unread] })))
  history.replaceState(null, "", "/product?product=alpha/widget&tab=runs")
  render(<App />)
  expect(await screen.findByText(/Could not draw/)).toBeInTheDocument()
  expect(screen.queryByText("Could not draw beta/gadget/261208-110000-other.")).toBeNull()
  expect(screen.getByText(/Could not draw .*261208-120000-unread/)).toBeInTheDocument()
})

test("Pull requests: a card that cannot be drawn is kept to its product: another product's card is not on this page; one whose product cannot be read is", async () => {
  quietCaught()
  const other = { ...card({ repo: "gadget", number: 9, product: "gadget", title: "Gadget change" }), visuals: 5 } as never
  serve("/api/v2/pulls", json(pulls([card({ repo: "widget", number: 7, title: "Add the widget" }), other])))
  history.replaceState(null, "", "/pulls?product=widget")
  render(<App />)
  expect(await screen.findByText("Add the widget")).toBeInTheDocument()
  expect(screen.queryByText("Could not draw alpha/gadget#9.")).toBeNull()
})

test("Activity: a row that cannot be drawn is kept to the product filter like its neighbours", async () => {
  quietCaught()
  const [first, ...rest] = newsFeed().items
  // its time cannot be read, so the list sets it aside; its product is readable and is not the one asked for
  const badRow = breaks({ ts: "2026-12-05T08:30:00.000Z", ws: "alpha", kind: "notice" as const, text: "a notice" }, "ts")
  serve("/api/v2/news", json(newsFeed({ items: [first, badRow as never, ...rest] })))
  history.replaceState(null, "", "/activity?product=alpha/gadget")
  render(<App />)
  expect(await screen.findByRole("heading", { name: "Activity" })).toBeInTheDocument()
  expect(screen.queryByText(/Could not draw/)).toBeNull()
})

test("Inbox: a card that cannot be drawn is kept to the product filter; another product's card is not on this page", async () => {
  quietCaught()
  const [good] = decisionList()
  const other = breaks({ ...good, id: "9002", routine: false, todo: false, route: { role: "orchestrator", product: "gadget", people: [] } }, "title")
  serve("/api/v2/decisions", json(decisionsFeed({ items: [good, other] })))
  history.replaceState(null, "", "/inbox?product=widget")
  render(<App />)
  expect((await screen.findAllByText(good.title)).length).toBeGreaterThan(0)
  expect(screen.queryByText("Could not draw 9002.")).toBeNull()
})

test("Inbox: a card that cannot be drawn counts as waiting on you, in the tabs as in the menu", async () => {
  quietCaught()
  const [good] = decisionList()
  const badCard = breaks({ ...good, id: "9001", group_key: undefined, routine: false, todo: false }, "title")
  serve("/api/v2/decisions", json(decisionsFeed({ items: [{ ...good, group_key: undefined, routine: false, todo: false, id: "9000" }, badCard] })))
  history.replaceState(null, "", "/inbox")
  render(<App />)
  expect(await screen.findByText("Could not draw 9001.")).toBeInTheDocument()
  expect(screen.getByText(/2 waiting on you/)).toBeInTheDocument()
})

test("Inbox: when every ask cannot be drawn, the tab does not say that no asks are waiting", async () => {
  quietCaught()
  const [good] = decisionList()
  const badCard = breaks({ ...good, id: "9003", group_key: undefined, routine: false, todo: false }, "title")
  serve("/api/v2/decisions", json(decisionsFeed({ items: [badCard] })))
  history.replaceState(null, "", "/inbox")
  render(<App />)
  expect(await screen.findByText("Could not draw 9003.")).toBeInTheDocument()
  expect(screen.queryByText("No asks are waiting on you.")).toBeNull()
})

test("a record that a list sets aside is reported to the server once, however many answers come", async () => {
  quietCaught()
  const only = breaks(runRow({ id: "261208-130000-split" }), "status")
  serve("/api/v2/runs", json(runsFeed({ runs: [only] })))
  history.replaceState(null, "", "/runs")
  render(<App />)
  expect(await screen.findByText("Could not draw alpha/widget/261208-130000-split.")).toBeInTheDocument()
  await drive()
  await drive()
  const mine = reports().filter((r) => r.id === "alpha/widget/261208-130000-split")
  expect(mine).toHaveLength(1)
  expect(mine[0]).toMatchObject({ event: "break", page: "/runs", type: "TypeError" })
})

