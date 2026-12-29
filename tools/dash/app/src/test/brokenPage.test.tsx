import { render, screen } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { afterEach, beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import { forgetBreaks } from "../boundary"
import { PR_PATH, PRODUCT_PATH, SCREENS } from "../router"
import { accountsFeed, backlogFeed, checkpointAnswer, decisionsFeed, home, newsFeed, runsFeed, shellFeed } from "./fixture"
import { openFromPalette } from "./palette-open"
import { card, pulls } from "./pulls-fixture"
import { quietCaught } from "./caught"

// Every page the app opens: each entry of SCREENS, the product page and the PR page. The table is typed by path, so a page added
// to SCREENS does not compile until it has a break here. A break is a feed whose one field the page reads while it draws throws
// (`field`), or, where no field is named, a feed that throws on every field a copy does not carry (`generic`).
type Break = { url: string; heading: string; body?: () => Promise<Record<string, unknown>> | Record<string, unknown>; field?: string | null }
const fromFixture = (value: object) => value as Record<string, unknown>
const PR_CARD = () => fromFixture(pulls([card({ ws: "alpha", repo: "widget", number: 7, title: "Add the widget" })]))
const BREAKS: Record<(typeof SCREENS)[number]["path"] | typeof PRODUCT_PATH | typeof PR_PATH, Break> = {
  // Home reads its runs feed while it draws; the rail reads the home feed, which stays whole
  "/": { url: "/api/v2/runs", heading: "Home", body: () => fromFixture(runsFeed()), field: "runs" },
  "/runs": { url: "/api/v2/runs", heading: "Runs", body: () => fromFixture(runsFeed()), field: "runs" },
  "/inbox": { url: "/api/v2/decisions", heading: "Inbox", body: () => fromFixture(decisionsFeed()), field: "deferred" },
  "/activity": { url: "/api/v2/news", heading: "Activity", body: () => fromFixture(newsFeed()), field: "unavailable" },
  "/backlog": { url: "/api/v2/backlog", heading: "Backlog", body: () => fromFixture(backlogFeed()), field: "products" },
  "/pulls": { url: "/api/v2/pulls", heading: "Pull requests", body: PR_CARD, field: "prs" },
  "/risk": { url: "/api/v2/checkpoint", heading: "Risk checkpoint", body: async () => (await checkpointAnswer("/api/v2/checkpoint").json()) as Record<string, unknown>, field: "products" },
  "/accounts": { url: "/api/v2/accounts", heading: "Accounts" },
  "/hosts": { url: "/api/v2/hosts", heading: "Hosts & spend" },
  "/skills": { url: "/api/v2/skills", heading: "Skills" },
  "/agents": { url: "/api/v2/home", heading: "Agents", body: () => fromFixture(home()), field: "unavailable" },
  "/settings": { url: "/api/v2/settings", heading: "Settings" },
  "/subagents": { url: "/api/v2/subagents", heading: "Subagent models" },
  "/talk": { url: "/api/talk/status", heading: "Talk" },
  [PRODUCT_PATH]: { url: "/api/v2/runs", heading: "widget", body: () => fromFixture(runsFeed()), field: "runs" },
  [PR_PATH]: { url: "/api/v2/pulls", heading: "Pull request", body: PR_CARD, field: "prs" },
}
const ADDRESS: Record<string, string> = { [PRODUCT_PATH]: `${PRODUCT_PATH}?product=alpha/widget&tab=overview`, [PR_PATH]: `${PR_PATH}?pr=${encodeURIComponent("alpha/widget#7")}` }
const PAGES = [
  ...SCREENS.map((s) => [s.path as string, s.label] as const),
  [PRODUCT_PATH, "Product"] as const,
  [PR_PATH, "Pull request"] as const,
]

// What a copy holds: the fields the rail and the page's own hooks read while they wait. Any other field of a generic break throws.
const COPY = { at: "2026-12-26T10:00:00Z", loading: [], unavailable: [], reasons: {}, saved: false, as_of: null, from_copy: [], last_good_as_of: null, write: { running: null, last: null, locked: false, question: null, limits: { apply_s: 1200, plan_s: 300 } } }
function brokenAnswer(field: string | null | undefined, body: Record<string, unknown> = { ...COPY }) {
  // no field named: the body is as given (its own records break)
  if (field === null) return body
  const target = field ? body : { ...COPY }
  return new Proxy(target, {
    get(t, key) {
      if (typeof key === "symbol" || key === "then") return Reflect.get(t, key)
      if (field ? key === field : !(key in t)) throw new TypeError(`the ${String(key)} field cannot be read`)
      return Reflect.get(t, key)
    },
  })
}
const answerOf = (body: unknown) => ({ ok: true, status: 200, headers: new Headers(), json: async () => body, text: async () => "" }) as unknown as Response

const logged: { url: string; body: string }[] = []
let broken: Break | null = null
let breaks = 0

beforeEach(() => {
  forgetBreaks()
  logged.length = 0
  broken = null
  breaks = 0
  localStorage.clear()
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      const u = String(url)
      if (u === "/api/client-log") {
        logged.push({ url: u, body: String(init?.body ?? "") })
        return new Response(null, { status: 204 })
      }
      if (broken && u.startsWith(broken.url)) {
        breaks++
        const body = broken.body ? await broken.body() : undefined
        return answerOf(brokenAnswer(broken.field, body))
      }
      if (u.startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (u.startsWith("/api/v2/news")) return Response.json(newsFeed())
      if (u.startsWith("/api/v2/decisions")) return Response.json(decisionsFeed())
      if (u.startsWith("/api/v2/home")) return Response.json(home())
      if (u.startsWith("/api/v2/runs")) return Response.json(runsFeed())
      if (u.startsWith("/api/v2/backlog")) return Response.json(backlogFeed())
      if (u.startsWith("/api/v2/checkpoint")) return checkpointAnswer(u)
      if (u.startsWith("/api/v2/pulls")) return Response.json(pulls([card({ ws: "alpha", repo: "widget", number: 7, title: "Add the widget" })]))
      if (u.startsWith("/api/v2/accounts")) return Response.json(accountsFeed())
      return new Response("not in this test", { status: 503 })
    })
  )
})
afterEach(() => {
  vi.restoreAllMocks()
  vi.unstubAllGlobals()
})

test.each(PAGES)("%s: a page that throws says so, keeps its heading, and the rail still opens another page", async (path) => {
  quietCaught()
  const user = userEvent.setup()
  const page = BREAKS[path as keyof typeof BREAKS]
  broken = page
  history.replaceState(null, "", ADDRESS[path] ?? path)
  render(<App />)
  expect(await screen.findByRole("alert")).toHaveTextContent("This page could not be drawn. The rest of the dashboard still works.")
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent(page.heading)
  expect(screen.getByRole("button", { name: "Try again" })).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Copy for the builder" })).toBeInTheDocument()
  expect(screen.getByRole("button", { name: /Search or do/ })).toBeInTheDocument()
  expect(breaks).toBeGreaterThan(0)
  // another page opens from the rail, and the break is gone
  const other = path === "/accounts" ? "Home" : "Accounts"
  broken = null
  await openFromPalette(user, other)
  expect(await screen.findByRole("heading", { level: 1 })).toHaveTextContent(other)
  expect(screen.queryByRole("alert")).toBeNull()
})

test("the copy holds the page, the time, the version and the first line of the error, and never the record", async () => {
  quietCaught()
  const user = userEvent.setup()
  const writeText = vi.fn(async (_text: string) => undefined)
  Object.defineProperty(navigator, "clipboard", { value: { writeText }, configurable: true })
  document.head.append(Object.assign(document.createElement("meta"), { name: "cel-build", content: "v0.5.0+test" }))
  broken = BREAKS["/runs"]
  history.replaceState(null, "", "/runs")
  render(<App />)
  await user.click(await screen.findByRole("button", { name: "Copy for the builder" }))
  const text = String(writeText.mock.calls[0]?.[0])
  expect(text.split("\n")[0]).toBe("Celestial dashboard: a page could not be drawn.")
  expect(text).toContain("Page: Runs (/runs)")
  expect(text).toMatch(/^Time: \d{1,2} [A-Z][a-z]{2} \d{2}:\d{2}$/m)
  expect(text).toContain("Version: v0.5.0+test")
  expect(text).toContain("Error: TypeError in the page: the runs field cannot be read")
  document.querySelector('meta[name="cel-build"]')?.remove()
})

test("a page that breaks is reported to the server once, however many times it is tried again", async () => {
  quietCaught()
  const user = userEvent.setup()
  broken = BREAKS["/backlog"]
  history.replaceState(null, "", "/backlog")
  render(<App />)
  await screen.findByRole("alert")
  await user.click(screen.getByRole("button", { name: "Try again" }))
  expect(await screen.findByRole("alert")).toBeInTheDocument()
  await user.click(screen.getByRole("button", { name: "Try again" }))
  expect(await screen.findByRole("alert")).toBeInTheDocument()
  expect(breaks).toBeGreaterThanOrEqual(3)
  const reports = logged.map((l) => JSON.parse(l.body) as Record<string, unknown>)
  expect(reports).toEqual([{ event: "break", page: "/backlog", id: "", type: "TypeError", place: "the page" }])
})

test("a break in the rail leaves the page drawn, with a line in the rail's place", async () => {
  quietCaught()
  history.replaceState(null, "", "/runs")
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string) => {
      const u = String(url)
      if (u === "/api/client-log") return new Response(null, { status: 204 })
      if (u.startsWith("/api/v2/home")) return answerOf(brokenAnswer("products", { ...COPY, prs: [], agents: [], registry: [], workspaces: [], away: null }))
      if (u.startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (u.startsWith("/api/v2/runs")) return Response.json(runsFeed())
      if (u.startsWith("/api/v2/news")) return Response.json(newsFeed())
      if (u.startsWith("/api/v2/decisions")) return Response.json(decisionsFeed())
      return new Response("not in this test", { status: 503 })
    })
  )
  render(<App />)
  expect(await screen.findByRole("heading", { level: 1 })).toHaveTextContent("Runs")
  expect(screen.queryByRole("alert")).toBeNull()
  expect(await screen.findByText("The menu could not be drawn.")).toBeInTheDocument()
})

test("a home answer whose lists are not lists leaves the page drawn", async () => {
  quietCaught()
  broken = { url: "/api/v2/home", heading: "", field: null, body: () => ({ ...fromFixture(home()), products: {}, prs: "none", registry: {} }) }
  history.replaceState(null, "", "/runs")
  render(<App />)
  // the rail says it cannot use the answer, so the answer has been drawn
  expect(await screen.findByText("The menu could not be drawn.")).toBeInTheDocument()
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("Runs")
  expect(screen.queryByRole("alert")).toBeNull()
})

// the shell itself reads which parts of the home answer come from a saved copy, for Land all
const SHELL_BREAK: Break = { url: "/api/v2/home", heading: "", field: null, body: () => ({ ...fromFixture(home()), as_of: "2026-12-26T09:00:00Z", from_copy: 5 }) }

test("a break in the shell itself says so, is reported once by its address, and Try again draws the dashboard", async () => {
  quietCaught()
  const user = userEvent.setup()
  broken = SHELL_BREAK
  history.replaceState(null, "", "/runs")
  render(<App />)
  expect(await screen.findByRole("alert")).toHaveTextContent("The dashboard could not be drawn. It tries again by itself every 30 seconds.")
  expect(screen.getByRole("button", { name: "Copy for the builder" })).toBeInTheDocument()
  await user.click(screen.getByRole("button", { name: "Try again" }))
  expect(await screen.findByRole("alert")).toHaveTextContent("The dashboard could not be drawn.")
  expect(logged.map((l) => JSON.parse(l.body))).toEqual([{ event: "break", page: "/runs", id: "", type: "TypeError", place: "the dashboard" }])
  broken = null
  await user.click(screen.getByRole("button", { name: "Try again" }))
  expect(await screen.findByRole("heading", { level: 1, name: "Runs" })).toBeInTheDocument()
  expect(screen.queryByRole("alert")).toBeNull()
})

test("a break in the shell mends by itself, half a minute later", async () => {
  quietCaught()
  vi.useFakeTimers({ shouldAdvanceTime: true })
  try {
    broken = SHELL_BREAK
    history.replaceState(null, "", "/runs")
    render(<App />)
    await screen.findByRole("alert")
    broken = null
    await vi.advanceTimersByTimeAsync(30_000)
    expect(await screen.findByRole("heading", { level: 1, name: "Runs" })).toBeInTheDocument()
    expect(screen.queryByRole("alert")).toBeNull()
  } finally {
    vi.useRealTimers()
  }
})

test("a page whose own data stays broken is opened again at most twice in a minute, not at every answer", async () => {
  quietCaught()
  vi.useFakeTimers({ shouldAdvanceTime: true })
  try {
    // a new object for each answer, as the server sends it; the Backlog page reads its feed again each time it is drawn anew
    broken = { url: "/api/v2/backlog", heading: "Backlog", field: null, body: () => ({ ...fromFixture(backlogFeed()), products: 5 }) }
    history.replaceState(null, "", "/backlog")
    render(<App />)
    await screen.findByRole("alert")
    const first = breaks
    for (let s = 0; s < 60; s++) await vi.advanceTimersByTimeAsync(1000)
    expect(breaks).toBeGreaterThan(first)
    expect(breaks - first).toBeLessThanOrEqual(2)
  } finally {
    vi.useRealTimers()
  }
})
