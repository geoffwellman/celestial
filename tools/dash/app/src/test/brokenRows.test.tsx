import { act, render, screen, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { afterEach, beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import { forgetBreaks } from "../boundary"
import { backlogFeed, backlogItems, checkpointAnswer, checkpointCalls, checkpointWhole, decisionList, decisionsFeed, home, newsFeed, runRow, runsFeed, shellFeed } from "./fixture"
import { card, pulls } from "./pulls-fixture"
import { quietCaught } from "./caught"

// One list, one bad record among good ones. The bad record throws while its row is drawn (an object where text goes), and only
// there: the list's own steps read it without trouble. The good rows are drawn; the bad one is one line with its id; and the next
// answer with it mended draws it. Each answer is a new object, as a poll gives.
type Feed = (url: string) => Response
const feeds = new Map<string, Feed>()
// the body is handed over as it is, not serialised: a record's getter runs when the app reads it
const json = (body: unknown): Feed => () => ({ ok: true, status: 200, headers: new Headers(), json: async () => body, text: async () => "" }) as unknown as Response
const serve = (prefix: string, feed: Feed) => feeds.set(prefix, feed)
const bad = <T extends object>(record: T, text: object): T => ({ ...record, ...(text as object) }) as T
// THE BACKLOG'S FORM (b275): the first answer holds the open items as rows; each item and each list part is asked by its own
// address. A test gives the whole feed it means, and its rows and parts are cut from it as the server cuts them.
type WholeFeed = ReturnType<typeof backlogFeed>
type WholeItem = WholeFeed["items"][number]
const DONE_STATUSES_T = ["accepted", "landed", "dropped"]
const rowOf = (i: WholeItem) => ({ ws: i.ws, product: i.product, id: i.id, title: i.title, status: i.status, rank: i.rank,
  verdict: i.verdict ? { result: i.verdict.result, by: i.verdict.by } : null, ...(i.archived ? { archived: true } : {}) })
// a row whose `verdict` throws when read: the page's own steps cannot read it
const unreadableRow = (id: string) => Object.defineProperty({ ws: "alpha", product: "widget", id, title: "Unreadable", status: "accepted", rank: null }, "verdict", { get() { throw new TypeError("no verdict") } })
const answer = (body: unknown): (() => Response) => () => ({ ok: true, status: 200, headers: new Headers(), json: async () => body, text: async () => "" }) as unknown as Response
const serveBacklog = (whole: WholeFeed, over: { search?: unknown } = {}) => {
  const open = (i: WholeItem) => !i.archived && !DONE_STATUSES_T.includes(i.status)
  serve("/api/v2/backlog/item", (u) => {
    const q = new URL(u, "http://localhost").searchParams
    return answer({ at: whole.at, item: whole.items.find((i) => i.ws === q.get("ws") && i.product === q.get("product") && i.id === q.get("id")) })()
  })
  serve("/api/v2/backlog/list", (u) => {
    const part = new URL(u, "http://localhost").searchParams.get("part") ?? ""
    const items = part === "done" ? whole.items.filter((i) => !i.archived && DONE_STATUSES_T.includes(i.status)) : part === "archived" ? whole.items.filter((i) => i.archived) : whole.items
    return answer({ at: whole.at, part, items: items.map(rowOf) })()
  })
  serve("/api/v2/backlog/search", () => answer(over.search ?? { at: whole.at, words: [], items: [], unavailable: [], loading: [] })())
  serve("/api/v2/backlog", () => answer({ ...whole, stamp: "test", items: whole.items.filter(open).map(rowOf), products: whole.products.map((p) => ({ ...p, top_rank: 0 })) })())
}
const drive = async () => act(() => vi.advanceTimersByTimeAsync(9000))
const posts: string[] = []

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
      return hit ? feeds.get(hit)!(u) : new Response("not in this test", { status: 503 })
    })
  )
  history.replaceState(null, "", "/")
})
afterEach(() => {
  vi.useRealTimers()
  vi.restoreAllMocks()
  vi.unstubAllGlobals()
})

test("Inbox: a card that cannot be drawn is one line by its id; the good cards are drawn; the next answer with it mended draws it", async () => {
  quietCaught()
  const [good, second] = decisionList()
  const badCard = bad({ ...good, id: "9001", group_key: undefined, routine: false, todo: false }, { title: { draw: "not text" } })
  serve("/api/v2/decisions", json(decisionsFeed({ items: [badCard, second] })))
  history.replaceState(null, "", "/inbox")
  render(<App />)
  expect(await screen.findByText(second.title)).toBeInTheDocument()
  expect(screen.getByText("Could not draw 9001.")).toBeInTheDocument()
  serve("/api/v2/decisions", json(decisionsFeed({ items: [{ ...badCard, title: "Mended card" } as typeof badCard, second] })))
  await drive()
  expect((await screen.findAllByText("Mended card")).length).toBeGreaterThan(0)
  expect(screen.queryByText("Could not draw 9001.")).toBeNull()
})

test("Risk: a call that cannot be drawn is one line by its id; the others are drawn; the next answer with it mended draws it", async () => {
  quietCaught()
  const calls = checkpointCalls()
  const good = calls[0]
  const broken = { ...good, id: "widget#77@bad", pr: 77, kind: "call", call: { draw: "not text" } } as unknown as (typeof calls)[number]
  const answer = (rows: typeof calls) => () => checkpointAnswer("/api/v2/checkpoint", checkpointWhole({ calls: rows }))
  serve("/api/v2/checkpoint", answer([good, broken, calls[1]]))
  history.replaceState(null, "", "/risk")
  render(<App />)
  expect(await screen.findByText(`widget#${calls[1].pr}`, { selector: "b" })).toBeInTheDocument()
  expect(screen.getByText("Could not draw widget#77@bad.")).toBeInTheDocument()
  serve("/api/v2/checkpoint", answer([good, { ...broken, call: "ask" } as typeof broken, calls[1]]))
  await drive()
  expect(await screen.findByText("widget#77", { selector: "b" })).toBeInTheDocument()
  expect(screen.queryByText("Could not draw widget#77@bad.")).toBeNull()
})

test("Pull requests: a card that cannot be drawn is one line by its id; the others are drawn; the next answer with it mended draws it", async () => {
  quietCaught()
  const bad8 = { ...card({ repo: "widget", number: 8, title: "Broken card" }), visuals: 5 } as never
  serve("/api/v2/pulls", json(pulls([card({ repo: "widget", number: 7, title: "Add the widget" }), bad8])))
  history.replaceState(null, "", "/pulls")
  render(<App />)
  expect(await screen.findByText("Add the widget")).toBeInTheDocument()
  expect(screen.getByText("Could not draw alpha/widget#8.")).toBeInTheDocument()
  serve("/api/v2/pulls", json(pulls([card({ repo: "widget", number: 7, title: "Add the widget" }), card({ repo: "widget", number: 8, title: "Broken card" })])))
  await drive()
  expect(await screen.findByText("Broken card")).toBeInTheDocument()
  expect(screen.queryByText("Could not draw alpha/widget#8.")).toBeNull()
})

test("Runs: a run that cannot be drawn is one line by its id; the others are drawn; the next answer with it mended draws it", async () => {
  quietCaught()
  const broken = runRow({ id: "261208-100000-bad1", input: { request: "Broken run" }, start: { draw: "not text" } as never })
  const shown = (run: typeof broken) => runsFeed({ runs: [runRow({ input: { request: "Good run" } }), run] })
  serve("/api/v2/runs", json(shown(broken)))
  history.replaceState(null, "", "/runs")
  render(<App />)
  expect(await screen.findByText("Good run")).toBeInTheDocument()
  expect(screen.getByText("Could not draw alpha/widget/261208-100000-bad1.")).toBeInTheDocument()
  serve("/api/v2/runs", json(shown(runRow({ id: "261208-100000-bad1", input: { request: "Broken run" }, start: "owner" }))))
  await drive()
  expect(await screen.findByText("Broken run")).toBeInTheDocument()
  expect(screen.queryByText("Could not draw alpha/widget/261208-100000-bad1.")).toBeNull()
})

test("Backlog: an item that cannot be drawn is one line by its id; the others are drawn; the next answer with it mended draws it", async () => {
  quietCaught()
  const [proposed] = backlogItems().filter((i) => i.status === "proposed")
  const good = { ...proposed, id: "b8" }
  const second = { ...proposed, id: "b9", title: "Second proposal" }
  const badItem = bad({ ...good, id: "bad9" }, { title: { draw: "not text" } })
  serveBacklog(backlogFeed({ items: [badItem, second] }))
  history.replaceState(null, "", "/backlog")
  render(<App />)
  expect(await screen.findByText(second.title)).toBeInTheDocument()
  expect(screen.getByText("Could not draw alpha/widget/bad9.")).toBeInTheDocument()
  serveBacklog(backlogFeed({ items: [{ ...badItem, title: "Mended item" } as typeof badItem, second] }))
  await drive()
  expect(await screen.findByText("Mended item")).toBeInTheDocument()
  expect(screen.queryByText("Could not draw alpha/widget/bad9.")).toBeNull()
})

test("Backlog: a finished item that cannot be drawn is one line in the Done list, and the others are drawn", async () => {
  quietCaught()
  const [proposed] = backlogItems().filter((i) => i.status === "proposed")
  const finished = { ...proposed, id: "b6", status: "accepted", rank: null, title: "Finished good" }
  const badFinished = bad({ ...finished, id: "bad7" }, { title: { draw: "not text" } })
  serveBacklog(backlogFeed({ items: [proposed, finished, badFinished] }))
  history.replaceState(null, "", "/backlog")
  const user = userEvent.setup()
  render(<App />)
  await screen.findByRole("listbox", { name: "Backlog items" })
  await user.click(screen.getByRole("radio", { name: /^Done/ }))
  expect(await screen.findByText("Finished good")).toBeInTheDocument()
  expect(screen.getByText("Could not draw alpha/widget/bad7.")).toBeInTheDocument()
})

test("a search match whose reads throw is one line by its id; the other matches are drawn", async () => {
  quietCaught()
  const [proposed] = backlogItems().filter((i) => i.status === "proposed")
  const good = { ...proposed, id: "b8", title: "Read good", status: "dropped", archived: true, rank: null }
  serveBacklog(backlogFeed({ items: [proposed] }), { search: { at: "2026-12-05T10:00:00.000Z", words: ["read"], items: [rowOf(good), unreadableRow("bad4")], unavailable: [], loading: [] } })
  history.replaceState(null, "", "/backlog")
  const user = userEvent.setup()
  render(<App />)
  await screen.findByRole("listbox", { name: "Backlog items" })
  await user.type(screen.getByRole("searchbox", { name: "Search the backlog and its archive, by id or words" }), "read")
  expect(await screen.findByText("Read good")).toBeInTheDocument()
  expect(screen.getByText("Could not draw alpha/widget/bad4.")).toBeInTheDocument()
})

test("Activity: a row that cannot be drawn is one line by its id; the others are drawn; the next answer with it mended draws it", async () => {
  quietCaught()
  const [first, ...rest] = newsFeed().items
  const badRow = { ts: "2026-12-05T08:30:00.000Z", ws: "alpha", kind: "notice" as const, text: { draw: "not text" } as unknown as string }
  serve("/api/v2/news", json(newsFeed({ items: [first, badRow, ...rest] })))
  history.replaceState(null, "", "/activity")
  render(<App />)
  expect(await screen.findByText(rest[0].text)).toBeInTheDocument()
  expect(screen.getByText("Could not draw notice 2026-12-05T08:30:00.000Z.")).toBeInTheDocument()
  serve("/api/v2/news", json(newsFeed({ items: [first, { ...badRow, text: "Mended notice" }, ...rest] })))
  await drive()
  expect(await screen.findByText("Mended notice")).toBeInTheDocument()
  expect(screen.queryByText("Could not draw notice 2026-12-05T08:30:00.000Z.")).toBeNull()
})

test("No loop: a run that breaks is drawn once per new answer, however many identical answers come", async () => {
  quietCaught()
  let draws = 0
  const run = runRow({ id: "261208-100000-loop" })
  Object.defineProperty(run, "start", {
    get() {
      draws++
      throw new TypeError("the start of a run cannot be read")
    },
  })
  serve("/api/v2/runs", json(runsFeed({ runs: [run] })))
  history.replaceState(null, "", "/runs")
  render(<App />)
  expect(await screen.findByText("Could not draw alpha/widget/261208-100000-loop.")).toBeInTheDocument()
  const deltas: number[] = []
  for (let i = 0; i < 4; i++) {
    const before = draws
    serve("/api/v2/runs", json(runsFeed({ runs: [run] })))
    await drive()
    deltas.push(draws - before)
  }
  // identical answers: each draws the run the same few times, and none of them draws it on its own
  expect(new Set(deltas).size).toBe(1)
  expect(deltas[0]).toBeLessThanOrEqual(2)
})

test("the report sent to the server holds the page and the id, never the record's words", async () => {
  quietCaught()
  const run = runRow({ id: "261208-100000-words", input: { request: "marker-7731 record text" } })
  Object.defineProperty(run, "start", {
    get() {
      throw new Error("marker-7731 cannot be read")
    },
  })
  serve("/api/v2/runs", json(runsFeed({ runs: [run] })))
  history.replaceState(null, "", "/runs")
  render(<App />)
  expect(await screen.findByText("Could not draw alpha/widget/261208-100000-words.")).toBeInTheDocument()
  const reports = posts.map((body) => JSON.parse(body) as Record<string, unknown>).filter((r) => r.event === "break")
  expect(reports).toEqual([{ event: "break", page: "/runs", id: "alpha/widget/261208-100000-words", type: "Error", place: "a run" }])
  expect(posts.join("\n")).not.toContain("marker-7731")
})

test("a broken detail pane says so and the list stays, with its other rows drawn", async () => {
  quietCaught()
  const [proposed] = backlogItems().filter((i) => i.status === "proposed")
  const first = { ...proposed, id: "b8", prs: 5 } as unknown as typeof proposed
  const second = { ...proposed, id: "b9", title: "Second proposal" }
  serveBacklog(backlogFeed({ items: [first, second] }))
  history.replaceState(null, "", "/backlog")
  const user = userEvent.setup()
  render(<App />)
  expect(await screen.findByText("This could not be drawn. The list still works.")).toBeInTheDocument()
  const list = screen.getByRole("listbox", { name: "Backlog items" })
  expect(within(list).getByText(second.title)).toBeInTheDocument()
  await user.click(within(list).getByText(second.title))
  expect(screen.queryByText("This could not be drawn. The list still works.")).toBeNull()
})
