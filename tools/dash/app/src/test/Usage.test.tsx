import { render, screen, within } from "@testing-library/react"
import { beforeEach, expect, test, vi } from "vitest"
import type { Home, Usage, UsageAccount, UsageReading, UsageWindow } from "../api"
import { App } from "../App"
import { accountsFeed, decisionsFeed, home, shellFeed } from "./fixture"

let feed: Home = home()

beforeEach(() => {
  // the usage of every account is on Accounts; Home's At risk names only what is at risk
  history.replaceState(null, "", "/accounts")
  feed = home()
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string) => {
      if (String(url).startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (String(url).startsWith("/api/v2/accounts")) return Response.json(accountsFeed())
      const body = String(url).startsWith("/api/v2/decisions") ? decisionsFeed() : feed
      return new Response(JSON.stringify(body), { status: 200, headers: { "content-type": "application/json" } })
    }),
  )
})

const reading = (over: Partial<UsageReading> = {}): UsageReading => ({
  at: new Date(Date.now() - 120_000).toISOString(),
  age_s: 120,
  refreshing: false,
  failed: null,
  ...over,
})

const fiveHour = (resetsInSecs: number, used = 16): UsageWindow => ({
  label: "5 hours",
  name: "5h",
  scope: null,
  used_pct: used,
  projected_pct: used,
  level: "ok",
  at_risk: false,
  resets: new Date(Date.now() + resetsInSecs * 1000).toISOString(),
})

const account = (over: Partial<UsageAccount> = {}): UsageAccount => ({
  who: "one@example.invalid",
  state: "",
  reason: "",
  at_risk: true,
  tags: ["orch"],
  windows: [fiveHour(8100)],
  ...over,
})

const withUsage = (r: UsageReading, accounts: UsageAccount[]) => {
  const usage: Usage = { summary: home().usage!.summary, groups: [{ provider: "claude", title: "Claude", accounts }], balances: [], reading: r }
  feed = home({ usage })
}

test("the Usage panel draws from the cached reading at once and says how old that reading is", async () => {
  withUsage(reading({ refreshing: true }), [account()])
  render(<App />)
  const card = await screen.findByRole("region", { name: "Usage" }, { timeout: 1000 })
  expect(card).toHaveTextContent("Read 2 min ago")
  expect(card).toHaveTextContent("a read is running")
})

test("the Usage panel updates when the background read finishes", async () => {
  withUsage(reading({ refreshing: true }), [account()])
  render(<App />)
  expect(await screen.findByRole("region", { name: "Usage" })).toHaveTextContent("Read 2 min ago")
  withUsage(reading({ at: new Date(Date.now() - 3000).toISOString(), age_s: 3, refreshing: false }), [account()])
  expect(await screen.findByText("Read just now", undefined, { timeout: 4000 })).toBeInTheDocument()
})

test("each window shows its reset as local time and time left, and says renewal is not known", async () => {
  const window = fiveHour(8100)
  withUsage(reading(), [account({ windows: [window] })])
  render(<App />)
  const card = await screen.findByRole("region", { name: "Usage" })
  const clock = new Date(window.resets!).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", hourCycle: "h23" })
  expect(card).toHaveTextContent(`resets ${clock}, in 2h 14m`)
  expect(within(card).getAllByText("plan renewal not known")).toHaveLength(1)
})

test("an account whose newest read failed goes on as it was, and says why and how old its reading is", async () => {
  const lastGood = new Date(Date.now() - 12 * 60_000).toISOString()
  const window: UsageWindow = { ...fiveHour(8100), last_known: true, read_at: lastGood }
  withUsage(reading(), [account({ state: "enabled", reason: "", read_failed: { why: "rate limited (HTTP 429), not asked again before 04:12", read_at: lastGood }, windows: [window] })])
  render(<App />)
  const card = await screen.findByRole("region", { name: "Usage" })
  expect(card).toHaveTextContent("Refresh failed: rate limited (HTTP 429), not asked again before 04:12. The windows are the last good reading")
  expect(card).toHaveTextContent("(12 min ago)")
  expect(card).not.toHaveTextContent(/unreadable|could not be read/)
})

test("a refresh that failed keeps the last good reading and says so in cel's words", async () => {
  const lastGood = new Date(Date.now() - 3 * 3600_000).toISOString()
  const window: UsageWindow = { ...fiveHour(8100), last_known: true, read_at: lastGood }
  withUsage(reading(), [account({ state: "unreadable", reason: "the usage endpoint could not be read - it may be down", windows: [window] })])
  render(<App />)
  const card = await screen.findByRole("region", { name: "Usage" })
  expect(card).toHaveTextContent("Refresh failed")
  expect(card).toHaveTextContent("the usage endpoint could not be read - it may be down")
  expect(card).toHaveTextContent("last good reading")
})
