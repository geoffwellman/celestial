import { cleanup, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { createAgent } from "@ui-sdk/react/agent"
import { afterEach, beforeEach, expect, test, vi } from "vitest"
import type { Home, PullRequest, UsageWindow } from "../api"
import { App } from "../App"
import { resetAt } from "../format"
import { accountsFeed, checkpointAnswer, decisionList, decisionsFeed, home, runsFeed, shellFeed, newsFeed } from "./fixture"
import { openFromPalette } from "./palette-open"
import { card as prCard, pulls } from "./pulls-fixture"

afterEach(() => {
  vi.useRealTimers()
  vi.unstubAllEnvs()
})

const agent = createAgent({ allow: () => true })
let feed: Home | Error = home()
let shell = shellFeed()
let news = newsFeed()
let decisions = decisionsFeed()
let runs = runsFeed()
let accounts = accountsFeed()
const asked: string[] = []
let newsHeld = false

beforeEach(() => {
  feed = home()
  shell = shellFeed()
  news = newsFeed()
  decisions = decisionsFeed()
  runs = runsFeed()
  accounts = accountsFeed()
  asked.length = 0
  newsHeld = false
  localStorage.clear()
  history.replaceState(null, "", "/")
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string) => {
      if (String(url).startsWith("/api/v2/shell")) return Response.json(shell)
      if (String(url).startsWith("/api/v2/accounts")) return Response.json(accounts)
      if (String(url).startsWith("/api/v2/news")) return newsHeld ? new Promise<Response>(() => {}) : Response.json(news)
      if (String(url).startsWith("/api/v2/runs")) return Response.json(runs)
      if (String(url).startsWith("/api/v2/checkpoint")) return checkpointAnswer(String(url))
      if (String(url).startsWith("/api/v2/pulls")) return Response.json(pulls([prCard({ ws: "alpha", repo: "widget", number: 7, title: "Add the widget" })]))
      if (String(url).startsWith("/api/v2/skills")) return new Response("not in this test", { status: 503 })
      asked.push(String(url))
      if (feed instanceof Error) throw feed
      const body = String(url).startsWith("/api/v2/decisions") ? decisions : feed
      return new Response(JSON.stringify(body), { status: 200, headers: { "content-type": "application/json" } })
    })
  )
})

const ready = async () => {
  render(<App />)
  return screen.findByRole("region", { name: "Needs you" })
}
test("an away mode change that gets no answer says it is not sure, and shows none of the body cel sent", async () => {
  feed = home({ away: { on: true, since: "2026-12-19T12:00:00Z" } })
  await ready()
  vi.mocked(fetch).mockResolvedValueOnce(new Response("cel could not change away mode", { status: 502 }))
  await userEvent.click(screen.getByRole("button", { name: "Away mode: on" }))
  expect(await screen.findByText("Not sure it was done: the dashboard did not answer. Reading it again.")).toBeInTheDocument()
  expect(screen.queryByText("cel could not change away mode")).toBeNull()
})

test("the rail shows when away mode started and switches it off", async () => {
  vi.stubEnv("TZ", "America/New_York")
  vi.useFakeTimers({ toFake: ["Date"] })
  vi.setSystemTime(new Date("2026-12-22T12:00:00Z"))
  feed = home({ away: { on: true, since: "2026-12-19T12:00:00Z" } })
  await ready()
  expect(screen.getByText(/Since /i, { selector: "time" })).toHaveAttribute("datetime", "2026-12-19T12:00:00Z")
  expect(screen.getByText(/Since /i, { selector: "time" })).toHaveTextContent("Since 19 Dec 07:00")
  const toggle = screen.getByRole("button", { name: "Away mode: on" })
  expect(toggle).toHaveAttribute("data-agent-confirm", "Turns away mode off")
  await userEvent.click(toggle)
  expect(fetch).toHaveBeenCalledWith("/api/v2/act", expect.objectContaining({ body: JSON.stringify({ action: "afk.off" }) }))
  expect(await screen.findByRole("button", { name: "Away mode: off" })).toBeEnabled()
})

test("away mode says it is turning off at once, holds its button until cel answers, and says what cel said", async () => {
  feed = home({ away: { on: true, since: "2026-12-19T12:00:00Z" } })
  await ready()
  const inner = vi.mocked(fetch).getMockImplementation()!
  const { promise, resolve } = Promise.withResolvers<void>()
  vi.mocked(fetch).mockImplementation(async (url, init) => {
    if (url === "/api/v2/act") await promise
    return inner(url, init)
  })
  await userEvent.click(screen.getByRole("button", { name: "Away mode: on" }))
  expect(screen.getByText("Turning away mode off.")).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Away mode: on" })).toHaveAttribute("aria-disabled", "true")
  resolve()
  expect(await screen.findByRole("button", { name: "Away mode: off" })).toBeEnabled()
  expect(screen.queryByText("Turning away mode off.")).toBeNull()
})

test("when cel gives no answer to away mode, the rail says it does not know whether it changed, and the button works again", async () => {
  feed = home({ away: { on: true, since: "2026-12-19T12:00:00Z" } })
  await ready()
  const inner = vi.mocked(fetch).getMockImplementation()!
  vi.mocked(fetch).mockImplementation(async (url, init) => {
    if (url === "/api/v2/act") throw new TypeError("Failed to fetch")
    return inner(url, init)
  })
  await userEvent.click(screen.getByRole("button", { name: "Away mode: on" }))
  expect(await screen.findByRole("alert")).toHaveTextContent("Not sure it was done: the dashboard did not answer. Reading it again.")
  expect(screen.getByRole("button", { name: "Away mode: on" })).not.toHaveAttribute("aria-disabled", "true")
})

test("folded on a phone, the menu names the settings page that is open, not Home", async () => {
  const wide = window.matchMedia
  window.matchMedia = ((query: string) => ({ ...wide(query), matches: true })) as typeof window.matchMedia
  history.replaceState(null, "", "/skills")
  try {
    render(<App />)
    expect(await screen.findByRole("button", { name: "Menu · Skills" })).toBeInTheDocument()
  } finally {
    window.matchMedia = wide
    history.replaceState(null, "", "/")
  }
})

test("the rail scrolls to the product that is open, which may be below the fold", async () => {
  const seen: Element[] = []
  const stub = Element.prototype.scrollIntoView
  Element.prototype.scrollIntoView = function (this: Element) {
    seen.push(this)
  }
  history.replaceState(null, "", "/product?product=alpha%2Fwidget")
  try {
    render(<App />)
    await waitFor(() => expect(seen.some((e) => e.matches('.rail a.prod[aria-current="page"]'))).toBe(true))
  } finally {
    Element.prototype.scrollIntoView = stub
    history.replaceState(null, "", "/")
  }
})

test("Home links three of seven risk calls and leaves the missing picture text on a second line", async () => {
  decisions = decisionsFeed({ items: Array.from({ length: 7 }, (_, i) => ({
    ...decisionList()[0], id: String(i), asker: "checkpoint", group_key: "checkpoint-labels:widget",
    prs: [{ ref: `widget#${i + 1}`, url: "", visuals: [], ui: true }],
  })) })
  render(<App />)
  const risk = within(await screen.findByRole("region", { name: "At risk" }))
  expect((await risk.findByRole("link", { name: "See all 7 on Risk" })).getAttribute("href")).toBe("/risk")
  expect(risk.getAllByRole("link", { name: /^widget#/ })).toHaveLength(3)
  expect(risk.getByRole("link", { name: "widget#1" }).getAttribute("href")).toBe("/risk?ws=alpha&pr=widget%231")
  for (const note of risk.getAllByText("Changes a UI - no screenshots or video yet")) {
    expect(note.closest("li")?.classList.contains("two-line")).toBe(true)
    // The row's ellipsis rule clips a direct .meta child, including its descendants.
    expect(note.closest("li > .meta")).toBeNull()
  }
})

const card = (name: string) => screen.getByRole("region", { name })

test("home shows only the cards that have something in them, each with its rows", async () => {
  await ready()
  expect(asked).toContain("/api/v2/home?ws=all")
  const names = [...document.querySelectorAll(".home-card h2")].map((h) => h.textContent)
  expect(names).toEqual(["Needs you", "Ready to land", "Stuck", "At risk", "Running now", "Since you last looked"])

  const needs = card("Needs you")
  expect(needs).toHaveTextContent("widget#31: migration renames a column")
  expect(needs).not.toHaveTextContent("widget#30 landed")
  expect(within(needs).getAllByRole("link", { name: /^Answer/ })).toHaveLength(3)

  expect(card("Ready to land")).toHaveTextContent("widget#7 Add the widget")
  expect(card("Ready to land")).not.toHaveTextContent("widget#8")
  expect(within(card("Ready to land")).getByRole("button", { name: "Land all 1" })).toBeInTheDocument()

  const stuck = card("Stuck")
  expect(stuck).toHaveTextContent("widget#8 Fix the gadget")
  expect(stuck).toHaveTextContent("conflicts with its base")
  expect(stuck).toHaveTextContent("widget-pr-8-review")
  expect(stuck).toHaveTextContent("blocked")

  const risk = card("At risk")
  // one line per thing at risk: the account's healthy 5-hour window and its plan renewal stay on Accounts
  expect(within(risk).getAllByRole("listitem").map((li) => li.textContent)).toEqual([
    "one@example.invalid · Claude · pool work Week on pace for 130%. Move a workspace to a pool with room on Accounts.",
    "3 risk calls to check",
  ])
  expect(risk).toHaveTextContent("3 risk calls to check")

  const running = card("Running now")
  expect(running).toHaveTextContent("widget run 261208-090000-a1b2")
  expect(running).toHaveTextContent("widget-orch")

  expect(await within(card("Since you last looked")).findByRole("link", { name: "widget#6 merged: Add the export" })).toHaveAttribute("href", "https://example.invalid/pr/6")

  // the full PR table and the Products and Usage panels are gone
  expect(screen.queryByRole("table")).toBeNull()
  expect(screen.queryByRole("region", { name: "Open PRs" })).toBeNull()
  expect(screen.queryByRole("region", { name: "Products" })).toBeNull()
  expect(screen.queryByRole("region", { name: "Usage" })).toBeNull()
  expect(screen.getByRole("link", { name: /^Inbox/ })).toHaveTextContent("3")
  expect(screen.getByRole("link", { name: /^Home/ })).toHaveAttribute("aria-current", "page")
  await userEvent.click(screen.getByRole("button", { name: "This device" }))
  expect(screen.getByRole("link", { name: "Classic dashboard" })).toHaveAttribute("href", "/classic")
  expect(screen.getByRole("status")).toBeEmptyDOMElement()
})

// The second top row is gone: the workspace picker is in the rail above Products, and the colour scheme, Classic and the build are in its Settings group.
test("the workspace picker, colour scheme and Classic live in the rail, not in a second top row", async () => {
  await ready()
  const rail = document.querySelector("aside.rail") as HTMLElement
  const top = document.querySelector("header.top") as HTMLElement
  const picker = within(rail).getByRole("combobox", { name: "Workspace" })
  expect(within(top).queryByRole("combobox", { name: "Workspace" })).toBeNull()
  expect(within(top).queryByRole("radio")).toBeNull()
  expect(within(top).queryByRole("link", { name: "Classic dashboard" })).toBeNull()
  // above Products
  const products = within(rail).getByRole("heading", { name: "Products" })
  expect(picker.compareDocumentPosition(products) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
  // closed until it is opened: the colour scheme, Classic and the version sit under the Settings line
  expect(within(rail).queryByRole("radio", { name: "Dark" })).toBeNull()
  await userEvent.click(within(rail).getByRole("button", { name: "This device" }))
  expect(within(rail).getByRole("link", { name: "Classic dashboard" })).toHaveAttribute("href", "/classic")
  expect(within(rail).getByRole("radio", { name: "Dark" })).toBeInTheDocument()
  expect(within(rail).getByRole("radio", { name: "Light" })).toBeInTheDocument()
})

// The home's Inbox link says what the rail's Inbox count says: a group of asks is one entry, and its lead's card stands for it.
test("the home's Inbox link is the rail's Inbox count", async () => {
  await ready()
  const rail = /\d+/.exec(screen.getByRole("link", { name: /^Inbox/ }).textContent ?? "")?.[0]
  expect(rail).toBe("3")
  expect(within(card("Needs you")).getByRole("link", { name: `All ${rail} in Inbox` })).toBeInTheDocument()
})

// Home, Product and Risk show the Inbox App already reads: one decisions read for the whole dashboard, not one per screen.
test("the Inbox is read once; the screens that show decisions use that read", async () => {
  await ready()
  expect(asked.filter((u) => u.startsWith("/api/v2/decisions"))).toHaveLength(1)
})

// The old /decisions address opens the Inbox; the home does not mount on the way, so its reads never start.
test("the old /decisions address shows the Inbox without the home's reads", async () => {
  history.replaceState(null, "", "/decisions")
  render(<App />)
  await screen.findByRole("listbox", { name: "Waiting on you" })
  expect(vi.mocked(fetch).mock.calls.some(([u]) => String(u).startsWith("/api/v2/runs"))).toBe(false)
})

test("each card links to its page, filtered to what the card shows", async () => {
  await ready()
  const href = (region: string, name: string | RegExp) => within(card(region)).getByRole("link", { name }).getAttribute("href")
  expect(href("Needs you", "All 3 in Inbox")).toBe("/inbox")
  expect(href("Needs you", /^Answer: widget#31/)).toBe("/inbox?card=1001")
  expect(href("Ready to land", "widget#7 Add the widget")).toBe("/product?product=alpha%2Fwidget&tab=pulls&show=approved")
  expect(href("Stuck", "widget#8 Fix the gadget")).toBe("/product?product=alpha%2Fwidget&tab=pulls&show=stuck")
  expect(href("Stuck", "widget-pr-8-review")).toBe("/product?product=alpha%2Fwidget&tab=agents")
  expect(href("At risk", "3 risk calls to check")).toBe("/risk")
  expect(href("At risk", "Open Accounts")).toBe("/accounts")
  expect(href("Running now", "widget run 261208-090000-a1b2")).toBe("/runs?run=alpha%2Fwidget%2F261208-090000-a1b2")
  expect(href("Running now", "Open Runs")).toBe("/runs")
  expect(await within(card("Since you last looked")).findByRole("link", { name: "All 2 in Activity" })).toHaveAttribute("href", "/activity")
})

test("At risk names each risk in one line: a window on pace or used up with its reset, a login needed, an unreadable account", async () => {
  const resets = "2026-12-19T09:00:00.000Z"
  const win = (label: string, used: number, projected: number, at_risk: boolean, r: string | null = null): UsageWindow =>
    ({ label, name: label, scope: null, used_pct: used, projected_pct: projected, level: "ok", at_risk, resets: r })
  const acct = (who: string, state: string, reason: string, at_risk: boolean, windows: UsageWindow[]) => ({ who, state, reason, at_risk, tags: [], windows })
  feed = home({
    usage: {
      ...home().usage!,
      summary: { ...home().usage!.summary, at_risk: [] },
      groups: [{ provider: "claude", title: "Claude", accounts: [
        acct("g@example.invalid", "", "", true, [win("5 hours", 10, 20, false), win("Week", 70, 150, true, resets)]),
        acct("credits@example.invalid", "", "", true, [win("Extra usage", 100, 100, false)]),
        acct("fine@example.invalid", "", "", false, [win("Week", 30, 50, false)]),
        acct("gone@example.invalid", "needs_login", "token expired", false, [win("Week", 50, 60, false)]),
        acct("odd@example.invalid", "unreadable", "the API timed out", false, []),
      ] }],
    },
  })
  shell = shellFeed({ counts: { runs: 0, backlog: 0, risk: 0 } })
  render(<App />)
  const risk = await screen.findByRole("region", { name: "At risk" }, { timeout: 3000 })
  expect(within(risk).getAllByRole("listitem").map((li) => li.textContent)).toEqual([
    `g@example.invalid · Claude Week on pace for 150% - resets ${resetAt(resets)}. Move a workspace to a pool with room on Accounts.`,
    "credits@example.invalid · Claude Extra usage used up. Move a workspace to a pool with room on Accounts.",
    "gone@example.invalid · Claude needs logging in again. Log it in again on the box.",
    "odd@example.invalid · Claude could not be read: the API timed out. Check it on Accounts.",
  ])
  expect(risk).not.toHaveTextContent("plan renewal")
})

// An account warning is a row of its own second line: its figure, its reset and what to do wrap rather than being cut.
// The longest real one: a pooled account, a reset time, and the figure it is on pace for.
test("an account warning reads in full on a second line that wraps: its figure, its reset and what to do", async () => {
  const resets = "2026-12-19T09:00:00.000Z"
  feed = home({
    usage: {
      ...home().usage!,
      summary: { ...home().usage!.summary, at_risk: [] },
      groups: [{ provider: "claude", title: "Claude", accounts: [{ who: "one@example.invalid", state: "", reason: "", at_risk: true, tags: [], windows: [{ label: "Week", name: "7d", scope: null, used_pct: 80, projected_pct: 128, level: "warn", at_risk: true, resets }] }] }],
    },
  })
  shell = shellFeed({ counts: { runs: 0, backlog: 0, risk: 0 } })
  render(<App />)
  const risk = await screen.findByRole("region", { name: "At risk" }, { timeout: 3000 })
  const row = within(risk).getByText(/^one@example.invalid/).closest("li") as HTMLElement
  expect(row).toHaveClass("two-line")
  expect(row).toHaveTextContent(`one@example.invalid · Claude · pool work Week on pace for 128% - resets ${resetAt(resets)}. Move a workspace to a pool with room on Accounts.`)
})

// Two warnings for one address read alike unless each says its provider or pool: here one address is in two Claude pools,
// and in ChatGPT's pool too, so its two rows name where each one is.
test("two warnings for one address say their provider and pool, so no two rows read alike", async () => {
  accounts = accountsFeed({
    accounts: [
      ...accountsFeed().accounts,
      { provider: "claude", id: "zz1", org: "o2", email: "one@example.invalid", plan: null, disabled: false, usable: true, pool: "personal" },
      { provider: "codex", id: "cx1", org: "o3", email: "one@example.invalid", plan: null, disabled: false, usable: true, pool: "gpt" },
    ],
  })
  feed = home({
    usage: {
      ...home().usage!,
      summary: { ...home().usage!.summary, at_risk: [] },
      groups: [
        { provider: "claude", title: "Claude", accounts: [{ who: "one@example.invalid", state: "", reason: "", at_risk: true, tags: [], windows: [{ label: "Week", name: "7d", scope: null, used_pct: 80, projected_pct: 128, level: "warn" as const, at_risk: true, resets: null }] }] },
        { provider: "codex", title: "ChatGPT (codex)", accounts: [{ who: "one@example.invalid", state: "", reason: "", at_risk: true, tags: [], windows: [{ label: "Week", name: "7d", scope: null, used_pct: 80, projected_pct: 120, level: "warn" as const, at_risk: true, resets: null }] }] },
      ],
    },
  })
  shell = shellFeed({ counts: { runs: 0, backlog: 0, risk: 0 } })
  render(<App />)
  const risk = await screen.findByRole("region", { name: "At risk" }, { timeout: 3000 })
  const rows = within(risk).getAllByRole("listitem").map((li) => li.textContent)
  expect(rows).toEqual([
    "one@example.invalid · Claude · pools work and personal Week on pace for 128%. Move a workspace to a pool with room on Accounts.",
    "one@example.invalid · ChatGPT (codex) · pool gpt Week on pace for 120%. Move a workspace to a pool with room on Accounts.",
  ])
})

// Stuck groups PRs with the same problem: three conflicting PRs over two products read as one row, and its link opens the
// PR list (the workspace's, since two products hold them) with those PRs; a single PR stays named on its own row.
// an approved PR of one product, for the Stuck grouping tests
const pr = (product: string, repo: string, number: number, mergeable: PullRequest["mergeable"]): PullRequest => ({ ws: "alpha", repo, number, title: `${repo} change ${number}`, url: `https://example.invalid/pr/${number}`, branch: `B-${number}`, review: "APPROVED", mergeable, draft: false, checks: "green", product })

test("Stuck groups three conflicting PRs over two products into one row, linked to the PR list", async () => {
  // no blocked agent in this feed: the Stuck rows are the PRs alone
  feed = home({ agents: [], prs: [pr("widget", "widget", 21, "CONFLICTING"), pr("widget", "widget", 22, "CONFLICTING"), pr("gadget", "gadget", 23, "CONFLICTING"), pr("widget", "widget", 24, "MERGEABLE")] })
  render(<App />)
  const stuck = await screen.findByRole("region", { name: "Stuck" }, { timeout: 3000 })
  // one row for the three, counted, with the number of products; the clean PR is not stuck
  expect(within(stuck).getAllByRole("listitem").map((li) => li.textContent)).toEqual(["3 PRs conflicting across 2 products"])
  expect(stuck).not.toHaveTextContent("widget#24")
  expect(within(stuck).getByRole("link", { name: "3 PRs conflicting across 2 products" })).toHaveAttribute("href", "/pulls?show=stuck")
  expect(stuck).toHaveTextContent("3 PRs conflicting across 2 products")
  expect(stuck).not.toHaveTextContent("more")
})

// The "and N more" line counts rows not shown after grouping. Thirty conflicting PRs in one product are one row; with five
// blocked agents that is six rows, five shown, so the line says one more. Counting PRs would say 30 more.
test("Stuck's more line counts rows after grouping, not PRs", async () => {
  const conflicting = Array.from({ length: 30 }, (_, i) => pr("widget", "widget", 100 + i, "CONFLICTING"))
  const blockedAgents = Array.from({ length: 5 }, (_, i) => ({ name: `widget-rev-${i}`, ws: "alpha", product: "widget", role: "reviewer", status: "blocked", runtime: "pi", backend: "rex", model: null, since: null, unread: 0, class: "one-time", host: "box", memory_mb: 1, pool: null, pool_applied: false }))
  feed = home({ agents: blockedAgents as unknown as Home["agents"], prs: conflicting })
  render(<App />)
  const stuck = await screen.findByRole("region", { name: "Stuck" }, { timeout: 3000 })
  expect(within(stuck).getByRole("heading", { name: "Stuck" }).parentElement).toHaveTextContent("35")
  expect(within(stuck).getByText("and 1 more")).toBeInTheDocument()
})

test("Stuck names a single PR on its own row, not as a group", async () => {
  feed = home({ prs: [{ ws: "alpha", repo: "widget", number: 8, title: "Fix the gadget", url: "https://example.invalid/pr/8", branch: "B-8", review: "CHANGES_REQUESTED", mergeable: "CONFLICTING", draft: false, checks: "failing", product: "widget" }] })
  render(<App />)
  const stuck = await screen.findByRole("region", { name: "Stuck" }, { timeout: 3000 })
  expect(stuck).toHaveTextContent("widget#8 Fix the gadget")
  expect(stuck).not.toHaveTextContent("PRs conflicting")
})

test("Stuck leaves out a draft PR, as Ready to land does", async () => {
  const draft = { ...home().prs[1], number: 9, title: "WIP: the docs", draft: true }
  feed = home({ prs: [...home().prs, draft] })
  render(<App />)
  const stuck = await screen.findByRole("region", { name: "Stuck" }, { timeout: 3000 })
  expect(stuck).toHaveTextContent("widget#8 Fix the gadget")
  expect(stuck).not.toHaveTextContent("WIP: the docs")
})

test("Since you last looked leaves routine notices to Activity, whose link still counts them", async () => {
  const base = newsFeed()
  news = newsFeed({ new: 3, items: [{ ts: "2026-12-05T09:45:00.000Z", ws: "alpha", kind: "notice", text: "Landed widget#6: Add the export", card: "1006" }, ...base.items] })
  render(<App />)
  const since = await screen.findByRole("region", { name: "Since you last looked" }, { timeout: 3000 })
  expect(since).toHaveTextContent("widget#6 merged: Add the export")
  expect(since).not.toHaveTextContent("Landed widget#6")
  expect(within(since).getByRole("link", { name: "All 3 in Activity" })).toHaveAttribute("href", "/activity")
})

test("the workspace filter is carried into each card's link", async () => {
  history.replaceState(null, "", "/?ws=alpha")
  await ready()
  expect(within(card("Needs you")).getByRole("link", { name: "All 3 in Inbox" })).toHaveAttribute("href", "/inbox?ws=alpha")
  expect(within(card("Ready to land")).getByRole("link", { name: "widget#7 Add the widget" })).toHaveAttribute("href", "/product?ws=alpha&product=alpha%2Fwidget&tab=pulls&show=approved")
})

test("a card with nothing in it is not shown, and a quiet box says so only once every source has answered", async () => {
  feed = home({ prs: [], agents: [], usage: null, needsYou: { total: 0, urgent: 0, by: [] } })
  shell = shellFeed({ counts: { runs: 0, backlog: 0, risk: 0 } })
  news = newsFeed({ items: [] })
  decisions = decisionsFeed({ items: [] })
  runs = runsFeed({ runs: [] })
  render(<App />)
  expect(await screen.findByText("Nothing needs you, nothing is stuck or at risk, and nothing is running.", undefined, { timeout: 3000 })).toBeInTheDocument()
})

test.each([
  { name: "the PR lists", over: { unavailable: ["prs"] }, items: [] as unknown[] | null },
  { name: "the agent roster", over: { unavailable: ["agents"] }, items: [] as unknown[] | null },
  { name: "one repo's PRs", over: { unavailable: ["prs:widget"] }, items: [] as unknown[] | null },
  { name: "the decisions list", over: {}, items: null },
])("$name unavailable on an otherwise empty box reads as unknown, never calm", async ({ over, items }) => {
  feed = home({ prs: [], agents: [], usage: null, needsYou: { total: 0, urgent: 0, by: [] }, ...over } as Partial<Home>)
  shell = shellFeed({ counts: { runs: 0, backlog: 0, risk: 0 } })
  news = newsFeed({ items: [] })
  decisions = decisionsFeed({ items: items as never })
  runs = runsFeed({ runs: [] })
  render(<App />)
  expect(await screen.findByText("Nothing to show from what could be read; what could not be read is named above.", undefined, { timeout: 3000 })).toBeInTheDocument()
  expect(screen.queryByText(/Nothing needs you, nothing is stuck/)).toBeNull()
})

test("Land all opens the dialog for the approved PRs, and Land for the one", async () => {
  const user = userEvent.setup()
  await ready()
  await user.click(within(card("Ready to land")).getByRole("button", { name: "Land widget#7" }))
  const dialog = await screen.findByRole("dialog", { name: "Land widget#7" })
  expect(dialog).toHaveTextContent("widget#7")
})

test("a source still loading or unavailable is said, never drawn as none", async () => {
  feed = home({ loading: ["prs"], unavailable: ["usage", "prs:gadget"], usage: null, prs: [] })
  await ready()
  const status = screen.getByRole("status")
  expect(status).toHaveTextContent("Still reading open PRs.")
  expect(status).toHaveTextContent("Unavailable: usage, open PRs of gadget.")
  expect(screen.queryByRole("region", { name: "Ready to land" })).toBeNull()
  expect(screen.queryByText(/Nothing needs you, nothing is stuck/)).toBeNull()
})

// a first read still running is not a failed one: each source Home draws a card from says it is being read
test.each([
  { name: "decisions", set: () => { decisions = decisionsFeed({ items: null as never, loading: ["decisions"] }) } },
  { name: "runs", set: () => { runs = runsFeed({ runs: [], loading: ["alpha/widget"] }) } },
  { name: "accounts", set: () => { accounts = accountsFeed({ accounts: [], usage: null, loading: ["accounts"] } as never) } },
  { name: "what happened since you last looked", set: () => { news = newsFeed({ items: [], loading: ["git"] }) } },
])("a first read of $name still running says so, never that it could not be read, and the box is not called quiet", async ({ name, set }) => {
  feed = home({ prs: [], agents: [], usage: null, needsYou: { total: 0, urgent: 0, by: [] } })
  shell = shellFeed({ counts: { runs: 0, backlog: 0, risk: 0 } })
  news = newsFeed({ items: [] })
  decisions = decisionsFeed({ items: [] })
  runs = runsFeed({ runs: [] })
  set()
  render(<App />)
  expect(await screen.findByText(`Still reading ${name}.`, undefined, { timeout: 3000 })).toBeInTheDocument()
  expect(screen.getByText("Reading the box.")).toBeInTheDocument()
  expect(screen.queryByText(/could not be read/)).toBeNull()
  expect(screen.queryByText(/Nothing needs you, nothing is stuck/)).toBeNull()
})

test("a feed that cannot be read says so, and Home never calls the box quiet while it is unknown", async () => {
  feed = home({ prs: [], agents: [], usage: null })
  news = newsFeed({ items: [] })
  shell = shellFeed({ counts: { runs: 0, backlog: 0, risk: 0 } })
  vi.mocked(fetch).mockImplementation(async (url) => {
    const u = String(url)
    if (u.startsWith("/api/v2/decisions")) return new Response("down", { status: 503 })
    if (u.startsWith("/api/v2/shell")) return Response.json(shell)
    if (u.startsWith("/api/v2/accounts")) return Response.json(accountsFeed())
    if (u.startsWith("/api/v2/news")) return Response.json(news)
    if (u.startsWith("/api/v2/runs")) return Response.json(runsFeed({ runs: [] }))
    return Response.json(feed)
  })
  render(<App />)
  expect(await screen.findByText(/Decisions could not be read, so what needs you is unknown/)).toBeInTheDocument()
  await new Promise((resolve) => setTimeout(resolve, 300))
  expect(screen.queryByText(/Nothing needs you, nothing is stuck/)).toBeNull()
})

test("a repo no declared account can read says why in the banner", async () => {
  feed = home({
    unavailable: ["prs:secret", "prs:widget"],
    reasons: { "prs:secret": "no account with access: gh account 'bot' cannot read it" },
  })
  await ready()
  const status = screen.getByRole("status")
  expect(status).toHaveTextContent("Unavailable: open PRs of widget. Shown as unknown, not as none.")
  expect(status).toHaveTextContent("Unavailable: open PRs of secret, no account with access: gh account 'bot' cannot read it.")
})

test("a server that does not answer is said", async () => {
  feed = new Error("connection refused")
  render(<App />)
  expect(await screen.findByRole("status")).toHaveTextContent("The dashboard server did not answer (connection refused)")
})

test("an agent can find every control by name and use them", async () => {
  await ready()
  await userEvent.click(screen.getByRole("button", { name: "This device" }))
  const components = agent.snapshot().filter((entry) => !entry.offPage && entry.component !== "more")
  for (const entry of components) expect(entry.label, `${entry.component} ${entry.ref} has no name`).toBeTruthy()
  const labels = components.map((entry) => entry.label)
  for (const label of ["Workspace", "Screens", "Home", "Talk", "Classic dashboard", "Land all 1", "Mark as seen"]) {
    expect(labels, `${label} is missing from the snapshot`).toContain(label)
  }
  // Rail links with a count carry it in their name ("Runs 2")
  for (const page of ["Runs", "Backlog", "Risk"])
    expect(labels.some((l) => l?.startsWith(`${page} `)), `${page} is missing from the snapshot`).toBe(true)

  const found = await agent.query({ within: "Workspace", text: "beta" })
  if ("error" in found) throw new Error(found.error)
  let result = await agent.act({ steps: [{ ref: "Workspace", action: "setValue", args: [found[0].items![0].value] }] })
  expect(result.ok, result.error?.message).toBe(true)
  expect(location.search).toBe("?ws=beta")
  await waitFor(() => expect(asked).toContain("/api/v2/home?ws=beta"))

  result = await agent.act({ steps: [{ ref: "Inbox", action: "press" }] })
  expect(result.ok, result.error?.message).toBe(true)
  expect(location.pathname + location.search).toBe("/inbox?ws=beta")
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("Inbox")
  expect(await screen.findByRole("listbox", { name: "Waiting on you" })).toBeInTheDocument()
  expect(asked).toContain("/api/v2/decisions?ws=beta")
})

test("the keyboard reaches the rail and the header, moves the rail with arrows, and lands focus on each heading", async () => {
  const user = userEvent.setup()
  await ready()

  await user.tab()
  expect(screen.getByRole("link", { name: "Skip to content" })).toHaveFocus()
  await user.tab()
  expect(screen.getByRole("button", { name: /Search or do/ })).toHaveFocus()
  await user.tab()
  expect(screen.getByRole("link", { name: /^Home/ })).toHaveFocus()
  await user.keyboard("{ArrowDown}")
  expect(screen.getByRole("link", { name: /^Inbox/ })).toHaveFocus()
  await user.keyboard("{ArrowDown}{ArrowDown}{ArrowDown}{ArrowDown}")
  expect(screen.getByRole("link", { name: /^Backlog/ })).toHaveFocus()
  await user.keyboard("{Enter}")
  expect(location.pathname).toBe("/backlog")
  const heading = screen.getByRole("heading", { level: 1 })
  expect(heading).toHaveTextContent("Backlog")
  expect(heading).toHaveFocus()
  expect(screen.getByRole("link", { name: /^Backlog/ })).toHaveAttribute("aria-current", "page")

  await user.keyboard("gh")
  expect(location.pathname).toBe("/")
  await screen.findByRole("region", { name: "Products in the rail" })
  expect(screen.getByRole("heading", { level: 1 })).toHaveFocus()

  // the first card's link, then its Answer buttons, in the page's order; Enter on one opens that card in the Inbox
  await user.tab()
  expect(screen.getByRole("link", { name: "All 3 in Inbox" })).toHaveFocus()
  await user.tab()
  expect(within(card("Needs you")).getAllByRole("link", { name: /^Answer/ })[0]).toHaveFocus()
  await user.keyboard("{Enter}")
  expect(location.pathname + location.search).toBe("/inbox?card=1001")
})

test("the workspace picker works from the keyboard and keeps focus", async () => {
  const user = userEvent.setup()
  await ready()
  const workspace = screen.getByRole("combobox", { name: "Workspace" })
  workspace.focus()
  await user.keyboard("{Enter}")
  const list = await screen.findByRole("listbox")
  expect(within(list).getAllByRole("option").map((o) => o.textContent)).toEqual(["All workspaces", "alpha", "beta"])
  await user.keyboard("{ArrowDown}{Enter}")
  expect(location.search).toBe("?ws=alpha")
  await waitFor(() => expect(workspace).toHaveFocus())
})

test("Skills and Accounts stay in the rail's Settings group; g then s opens Skills; the search reaches them too", async () => {
  const user = userEvent.setup()
  await ready()
  const settings = screen.getByRole("navigation", { name: "Settings" })
  // the footer's Settings holds the Settings page alone; Skills, Accounts and Subagent models scroll with the products
  expect(within(settings).getAllByRole("link").map((l) => l.textContent?.trim())).toEqual(["Settings"])
  const more = screen.getByRole("navigation", { name: "More settings" })
  expect(within(more).getAllByRole("link").map((l) => l.textContent?.trim())).toEqual(["Skills", "Accounts", "Subagent models"])
  await user.click(within(more).getByRole("link", { name: "Accounts" }))
  expect(location.pathname).toBe("/accounts")
  expect(within(more).getByRole("link", { name: "Accounts" })).toHaveAttribute("aria-current", "page")
  screen.getByRole("heading", { level: 1 }).focus()
  await user.keyboard("gs")
  expect(location.pathname).toBe("/skills")
  await openFromPalette(user, "Accounts")
  expect(location.pathname).toBe("/accounts")
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("Accounts")
})

test("a page picked from the search before it says how many it found announces nothing on the page it opens", async () => {
  const user = userEvent.setup()
  await ready()
  await openFromPalette(user, "Accounts")
  expect(location.pathname).toBe("/accounts")
  // the search says its count half a second after typing stops: by then it is closed and must say nothing
  await new Promise((resolve) => setTimeout(resolve, 800))
  expect([...document.querySelectorAll("[data-ui-sdk-announcer]")].map((r) => r.textContent).join("")).toBe("")
})

test("the rail's Risk shows how many risk checks wait for him, no count when none do, and ? when unread", async () => {
  const risk = () => screen.getByRole("link", { name: /^Risk/ })
  shell = shellFeed({ counts: { runs: 2, backlog: 4, risk: 3 } })
  const { unmount } = render(<App />)
  await waitFor(() => expect(risk()).toHaveTextContent("Risk 3"))
  unmount()
  shell = shellFeed({ counts: { runs: 2, backlog: 4, risk: 0 } })
  const second = render(<App />)
  await waitFor(() => expect(screen.getByRole("link", { name: /^Runs/ })).toHaveTextContent("Runs 2"))
  expect(risk().textContent?.trim()).toBe("Risk")
  second.unmount()
  shell = shellFeed({ counts: { runs: 2, backlog: 4, risk: null } })
  render(<App />)
  await waitFor(() => expect(screen.getByRole("link", { name: /^Runs/ })).toHaveTextContent("Runs 2"))
  expect(risk()).toHaveTextContent("Risk ?")
})

test("a count read from a last good answer shows its age in the rail, and a count never read is unknown", async () => {
  shell = shellFeed({ counts: { runs: 2, backlog: 50, risk: null }, ages: { runs: null, backlog: 120, risk: null } })
  render(<App />)
  await waitFor(() => expect(screen.getByRole("link", { name: /^Backlog/ })).toHaveTextContent("Backlog 50 · 2m"))
  expect(screen.getByRole("link", { name: /^Runs/ }).textContent?.trim()).toBe("Runs 2")
  expect(screen.getByRole("link", { name: /^Risk/ })).toHaveTextContent("Risk ?")
})

test("the rail's Risk opens the Risk page, which lists the calls waiting for him, and the Inbox is then not the page shown", async () => {
  const user = userEvent.setup()
  shell = shellFeed({ counts: { runs: 2, backlog: 4, risk: 3 } })
  await ready()
  await user.click(screen.getByRole("link", { name: /^Risk/ }))
  expect(location.pathname + location.search).toBe("/risk")
  expect(screen.getByRole("link", { name: /^Risk/ })).toHaveAttribute("aria-current", "page")
  expect(screen.getByRole("link", { name: /^Inbox/ })).not.toHaveAttribute("aria-current")
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("Risk checkpoint")
})

test("the page is dark until Light is chosen in the top bar; the choice is kept for the next visit, and a browser that blocks storage still switches", async () => {
  localStorage.clear()
  delete document.documentElement.dataset.scheme
  const user = userEvent.setup()
  const first = render(<App />)
  await user.click(screen.getByRole("button", { name: "This device" }))
  expect(screen.getByRole("radio", { name: "Dark" })).toHaveAttribute("aria-checked", "true")
  await user.click(screen.getByRole("radio", { name: "Light" }))
  expect(document.documentElement.dataset.scheme).toBe("light")
  expect(localStorage.getItem("cel-dash-scheme")).toBe("light")
  first.unmount()

  render(<App />)
  await user.click(screen.getByRole("button", { name: "This device" }))
  expect(screen.getByRole("radio", { name: "Light" })).toHaveAttribute("aria-checked", "true")
  cleanup()

  const blocked = () => {
    throw new DOMException("storage is blocked", "SecurityError")
  }
  const getItem = vi.spyOn(Storage.prototype, "getItem").mockImplementation(blocked)
  const setItem = vi.spyOn(Storage.prototype, "setItem").mockImplementation(blocked)
  try {
    render(<App />)
    await user.click(screen.getByRole("button", { name: "This device" }))
    expect(screen.getByRole("radio", { name: "Dark" })).toHaveAttribute("aria-checked", "true")
    await user.click(screen.getByRole("radio", { name: "Light" }))
    expect(document.documentElement.dataset.scheme).toBe("light")
  } finally {
    getItem.mockRestore()
    setItem.mockRestore()
    localStorage.clear()
  }
})

test("the Inbox is at /inbox; /decisions opens it with its query, replacing that entry", async () => {
  history.replaceState(null, "", "/inbox?card=1001")
  const first = render(<App />)
  expect(await screen.findByRole("toolbar", { name: "Inbox filters" })).toBeInTheDocument()
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("Inbox")
  expect(screen.getByRole("link", { name: /^Inbox/ })).toHaveAttribute("href", "/inbox")
  expect(location.pathname + location.search).toBe("/inbox?card=1001")
  first.unmount()

  history.replaceState(null, "", "/decisions?card=1002")
  const before = history.length
  render(<App />)
  await waitFor(() => expect(location.pathname + location.search).toBe("/inbox?card=1002"))
  expect(history.length).toBe(before)
  expect(await screen.findByRole("toolbar", { name: "Inbox filters" })).toBeInTheDocument()
})

test("the rail's Inbox count is the entries the Inbox lists: a group counts once, each to-do once", async () => {
  const ask = (n: number) => ({ id: `90${n}`, workspace: "alpha", title: `ask ${n}`, asker: "widget-orch", age_secs: 60, group_key: "react-20", options: [{ label: "Upgrade" }, { label: "Hold" }], recommended: 1 })
  const todo = (n: number) => ({ id: `80${n}`, workspace: "alpha", title: `to-do ${n}`, asker: "steward", age_secs: 60, todo: true, options: [] })
  decisions = decisionsFeed({ items: [ask(1), ask(2), ask(3), todo(1), todo(2)] })
  feed = home({ needsYou: { total: 5, urgent: 0, by: [{ ws: "alpha", n: 5, urgent: 0 }] } })
  history.replaceState(null, "", "/inbox")
  render(<App />)
  await waitFor(() => expect(screen.getByRole("link", { name: /^Inbox/ })).toHaveTextContent("Inbox 3"))
  expect(await screen.findByRole("button", { name: /^Asks/ })).toHaveTextContent("Asks 1")
  expect(screen.getByRole("button", { name: /^To-dos/ })).toHaveTextContent("To-dos 2")
})

test("Activity's rail count is the count this browser last read, with its age, until the news feed answers; never ?", async () => {
  // the feed answers now: two rows after the last look, and this browser keeps that count
  const first = render(<App />)
  await waitFor(() => expect(screen.getByRole("link", { name: /^Activity/ })).toHaveTextContent("Activity 2"))
  first.unmount()
  // a restart: the feed has not answered yet, and the count shows with the time it was read
  newsHeld = true
  localStorage.setItem("cel-dash.activity-unseen:all", JSON.stringify({ count: 4, at: new Date(Date.now() - 120_000).toISOString() }))
  render(<App />)
  await waitFor(() => expect(screen.getByRole("link", { name: /^Activity/ })).toHaveTextContent("Activity 4 · 2m"))
})

// A Home row's first line is one line cut with an ellipsis (styles.css): the whole text is its title, and the answer's name holds all of it
test("a long Home row keeps its whole text: its title, and the name of its answer", async () => {
  const long = `Decide whether the export keeps every column of the monthly report, including the ${"ones nobody reads, ".repeat(6).trim()}`
  decisions = decisionsFeed({ items: decisionList().map((d) => (d.id === "1001" ? { ...d, title: long } : d)) })
  await ready()
  const row = within(card("Needs you")).getByRole("link", { name: `Answer: ${long}` }).closest("li") as HTMLElement
  expect(row.firstElementChild).toHaveAttribute("title", expect.stringContaining(long))
})

// Home's At risk shows the disk line under the box floor, linking to Hosts & spend; above it, no line.
test("At risk shows the disk line under the floor, linking to Hosts, and no line above it", async () => {
  const GIB = 1073741824
  shell = shellFeed({ box: { ...shellFeed().box, disk: { free: 15 * GIB, used_pct: 93, floor_gib: 20, level: "warn" } } })
  await ready()
  const risk = card("At risk")
  expect(within(risk).getByRole("link", { name: "Disk: 15 GiB free" })).toHaveAttribute("href", "/hosts")
  expect(risk).toHaveTextContent("under the 20 GiB floor")
  shell = shellFeed({ box: { ...shellFeed().box, disk: { free: 80 * GIB, used_pct: 75, floor_gib: 20, level: "ok" } } })
  cleanup()
  await ready()
  expect(within(card("At risk")).queryByRole("link", { name: /^Disk:/ })).toBeNull()
})

test("g then p opens Pull requests from any page", async () => {
  const user = userEvent.setup()
  await ready()
  await user.keyboard("gp")
  expect(location.pathname).toBe("/pulls")
  expect(await screen.findByRole("heading", { name: "Pull requests" })).toBeInTheDocument()
})

test("an agent in the palette opens its entry on Agents, and a PR opens our own PR page, never the forge", async () => {
  const user = userEvent.setup()
  const open = vi.spyOn(window, "open")
  await ready()
  await openFromPalette(user, "widget-orch")
  expect(location.pathname).toBe("/agents")
  expect(new URLSearchParams(location.search).get("agent")).toBe("alpha/widget-orch")
  expect(await screen.findByRole("region", { name: "widget-orch, detail" })).toBeInTheDocument()
  await user.click(screen.getByRole("button", { name: /Search or do/ }))
  await user.type(await screen.findByRole("combobox", { name: /Search pages/ }), "widget#7")
  await user.click(await screen.findByRole("option", { name: /^widget#7/ }))
  expect(location.pathname).toBe("/pr")
  expect(new URLSearchParams(location.search).get("pr")).toBe("alpha/widget#7")
  expect(open).not.toHaveBeenCalled()
  open.mockRestore()
})
