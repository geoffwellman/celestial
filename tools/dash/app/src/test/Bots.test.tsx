import { render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { afterEach, beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import type { Bot, BotDetail, BotsFeed } from "../bots"
import { NO_ANSWER } from "../press"
import { home, shellFeed } from "./fixture"

const feedOf = (): BotsFeed => ({
  at: "2026-12-21T10:00:00.000Z",
  error: null,
  gateway_pools: { set: true, applied: true },
  bots: [
    {
      id: "housekeeper",
      file: "housekeeper.yaml",
      valid: true,
      about: "Reads every repo",
      enabled: true,
      stopped: false,
      state: "on",
      scope: { kind: "box", workspace: "alpha" },
      run: { mode: "heartbeat", every_minutes: 60 },
      next: { at: "2026-12-21T10:30:00.000Z", waits_for: null },
      may: "read",
      outside: [],
      cap: { per_run_usd: 0.05, per_day_usd: 0.5 },
      spent_today: 0.12,
      day: "2026-12-21",
      last_run: { at: "2026-12-21T09:00:00.000Z", ended: "2026-12-21T09:00:04.000Z", trigger: "heartbeat", outcome: "reported", spent: 0.12, said: "one finding" },
      latest_report: { name: "2026-12-21T09-00-00-000Z.md", at: "2026-12-21T09:00:00.000Z", head: "PRs with no change for two days: widget#4" },
      reports_count: 1,
      error: null,
    },
    {
      id: "docs",
      file: "docs.yaml",
      valid: true,
      about: "Docs for merged PRs",
      enabled: false,
      stopped: false,
      state: "off",
      scope: { kind: "product", workspace: "alpha", product: "widget" },
      run: { mode: "triggered", on: ["pr_merged"] },
      next: { at: null, waits_for: null },
      may: "pr",
      outside: ["forge:open-pr"],
      cap: { per_run_usd: 0.1, per_day_usd: 1 },
      spent_today: 0,
      day: "2026-12-21",
      last_run: null,
      latest_report: null,
      reports_count: 0,
      error: null,
    },
    {
      id: "weekly",
      file: "weekly.yaml",
      valid: true,
      about: "Weekly security pass",
      enabled: false,
      stopped: false,
      state: "off",
      scope: { kind: "workspace", workspace: "alpha" },
      run: { mode: "scheduled", cron: "0 2 * * 0" },
      next: { at: null, waits_for: null },
      may: "propose",
      outside: [],
      cap: { per_run_usd: 0.1, per_day_usd: 1 },
      spent_today: 0,
      day: "2026-12-21",
      last_run: null,
      latest_report: null,
      reports_count: 0,
      error: null,
    },
  ],
  templates: [
    {
      id: "security",
      file: "security.yaml",
      valid: true,
      error: null,
      about: "Reads each repo for leaked secrets",
      scope: { kind: "box", workspace: "alpha" },
      run: { mode: "scheduled", cron: "0 3 * * *" },
      may: "read",
      outside: [],
      cap: { per_run_usd: 0.5, per_day_usd: 1 },
    },
    {
      id: "research",
      file: "research.yaml",
      valid: true,
      error: null,
      about: "Looks for news, releases and advisories",
      scope: { kind: "box", workspace: "alpha" },
      run: { mode: "scheduled", cron: "0 7 * * 1" },
      may: "read",
      outside: [],
      cap: { per_run_usd: 0.5, per_day_usd: 1 },
    },
    {
      id: null,
      file: "broken-template.yaml",
      valid: false,
      error: "not valid: cel bot validate broken-template.yaml names the field",
      about: null,
      scope: null,
      run: null,
      may: null,
      outside: [],
      cap: null,
    },
  ],
  unavailable: null,
})

const addedBot: Bot = {
  id: "security",
  file: "security.yaml",
  valid: true,
  about: "Reads each repo for leaked secrets",
  enabled: false,
  stopped: false,
  state: "off",
  error: null,
  scope: { kind: "box", workspace: "alpha" },
  run: { mode: "scheduled", cron: "0 3 * * *" },
  next: { at: null, waits_for: null },
  may: "read",
  outside: [],
  cap: { per_run_usd: 0.5, per_day_usd: 1 },
  spent_today: 0,
  day: "2026-12-21",
  last_run: null,
  latest_report: null,
  reports_count: 0,
}

const detailOf = (id: string): BotDetail =>
  id === "housekeeper"
    ? {
        id,
        error: null,
        runs: [{ at: "2026-12-21T09:00:00.000Z", ended: "2026-12-21T09:00:04.000Z", trigger: "heartbeat", outcome: "reported", spent: 0.12, said: "one finding" }],
        reports: [{ name: "2026-12-21T09-00-00-000Z.md", at: "2026-12-21T09:00:00.000Z", text: "PRs with no change for two days: widget#4\n" }],
      }
    : { id, error: null, runs: [], reports: [] }

// the zone and the day are pinned: 10:30 UTC is 05:30 in New York, and the year is judged against 22 Dec 2026
beforeEach(() => {
  vi.stubEnv("TZ", "America/New_York")
  vi.useFakeTimers({ toFake: ["Date"] })
  vi.setSystemTime(new Date("2026-12-22T12:00:00Z"))
})
afterEach(() => {
  vi.useRealTimers()
  vi.unstubAllEnvs()
})

let feed: BotsFeed = feedOf()
let reply: { status: number; text: string } | null = null
let onPost: ((url: string) => void) | null = null
const posted: { url: string; body: { id: string }; csrf: string | null }[] = []
// a held answer: while `gate` is set a POST waits for it; `failing` makes cel give no answer at all; `reads` counts the bots list reads
let gate: Promise<void> | null = null
let failing = false
let reads = 0

beforeEach(() => {
  feed = feedOf()
  reply = null
  onPost = null
  gate = null
  failing = false
  reads = 0
  posted.length = 0
  const token = document.querySelector('meta[name="cel-csrf-token"]') ?? Object.assign(document.createElement("meta"), { name: "cel-csrf-token" })
  token.setAttribute("content", "test-token")
  document.head.append(token)
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      if (String(url).startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (init?.method === "POST") {
        posted.push({ url, body: JSON.parse(String(init.body)) as { id: string }, csrf: new Headers(init.headers).get("x-cel-csrf") })
        onPost?.(url)
        if (gate) await gate
        if (failing) throw new TypeError("Failed to fetch")
        if (reply) return new Response(reply.text, { status: reply.status })
        return new Response(`${JSON.parse(String(init.body)).id} is on`, { status: 200 })
      }
      if (url === "/api/v2/settings") return Response.json({ keys: [], workspaces: [], unused: [], box_config: null, error: null })
      if (url === "/api/v2/bots") {
        reads++
        return Response.json(feed)
      }
      if (url.startsWith("/api/v2/bots/detail")) return Response.json(detailOf(new URL(url, "http://x").searchParams.get("id") ?? ""))
      return Response.json(home())
    }),
  )
})

const open = async (path = "/settings?page=Bots") => {
  history.replaceState(null, "", path)
  render(<App />)
  await screen.findByRole("heading", { level: 1, name: "Bots" })
  return screen.findByRole("table", { name: "Bots" })
}
const row = (table: HTMLElement, id: string) => within(table).getByText(id, { selector: ".bots-name" }).closest("tr") as HTMLElement
// a bot's latest report is the line under its row, a row of its own
const reportOf = (table: HTMLElement, id: string) => {
  const line = row(table, id).nextElementSibling as HTMLElement
  expect(line).toHaveClass("bots-report-row")
  return line
}

test("the Bots page lists every bot with its scope, how it runs, what it may do, its state, last run, spend and latest report", async () => {
  const table = await open()
  const hk = within(row(table, "housekeeper"))
  expect(hk.getByText("Reads every repo")).toBeInTheDocument()
  expect(hk.getByText("box · alpha")).toBeInTheDocument()
  expect(hk.getByText(/every 60 min/)).toBeInTheDocument()
  expect(hk.getByText("next 21 Dec 05:30")).toBeInTheDocument()
  expect(hk.getByText("read")).toBeInTheDocument()
  expect(hk.getByText("On")).toBeInTheDocument()
  expect(hk.getByText("last run reported 21 Dec 04:00")).toBeInTheDocument()
  expect(hk.getByText("$0.12 of $0.50 today")).toBeInTheDocument()
  expect(reportOf(table, "housekeeper")).toHaveTextContent("PRs with no change for two days: widget#4")
  expect(reportOf(table, "housekeeper")).toHaveTextContent("21 Dec 04:00")

  const docs = within(row(table, "docs"))
  expect(docs.getByText("product · widget")).toBeInTheDocument()
  expect(docs.getByText("when a PR merges")).toBeInTheDocument()
  expect(docs.getByText("forge:open-pr")).toBeInTheDocument()
  expect(docs.getByText("Off")).toBeInTheDocument()
  expect(docs.getByText("$0.00 of $1.00 today")).toBeInTheDocument()
  expect(reportOf(table, "docs")).toHaveTextContent("no report yet")
})

test("the table reads Bot, Runs, May, State, Cap and the action, and each row's action sits in its last cell", async () => {
  const table = await open()
  expect(within(table).getAllByRole("columnheader").map((h) => h.textContent)).toEqual(["Bot", "Runs", "May", "State", "Cap", "On, run, details or add"])
  const act = row(table, "housekeeper").lastElementChild as HTMLElement
  expect(within(act).getByRole("switch", { name: "Enable housekeeper" })).toBeInTheDocument()
  expect(within(act).getByRole("button", { name: "Run now housekeeper" })).toBeInTheDocument()
  expect(within(act).getByRole("link", { name: "Details for housekeeper" })).toBeInTheDocument()
  const tplAct = within(table).getByRole("button", { name: "Add from template security" }).closest("td")
  expect(tplAct).toBe(row(table, "security").lastElementChild)
})

test("the Runs column says how a bot runs in plain words, never the raw cron", async () => {
  const table = await open()
  const weekly = row(table, "weekly")
  expect(within(weekly).getByText("Sunday 02:00")).toBeInTheDocument()
  expect(weekly.querySelector("td")).not.toHaveTextContent("cron")
  expect(weekly.querySelector("td")).not.toHaveTextContent("0 2 * * 0")
  expect(within(row(table, "housekeeper")).getByText("every 60 min")).toBeInTheDocument()
})

test("a bot's Details show the raw cron, and a triggered bot's raw event names", async () => {
  const table = await open()
  await userEvent.click(within(row(table, "weekly")).getByRole("link", { name: "Details for weekly" }))
  const weekly = await screen.findByRole("region", { name: "weekly: recent runs and reports" })
  expect(within(weekly).getByText("Schedule (cron)")).toBeInTheDocument()
  expect(within(weekly).getByText("0 2 * * 0")).toBeInTheDocument()
  await userEvent.click(within(row(table, "docs")).getByRole("link", { name: "Details for docs" }))
  const docs = await screen.findByRole("region", { name: "docs: recent runs and reports" })
  expect(within(docs).getByText("Waits for (events)")).toBeInTheDocument()
  expect(within(docs).getByText("pr_merged", { selector: "code" })).toBeInTheDocument()
})

test("a bot's detail shows its recent runs and its reports", async () => {
  const table = await open()
  await userEvent.click(within(row(table, "housekeeper")).getByRole("link", { name: "Details for housekeeper" }))
  const detail = await screen.findByRole("region", { name: "housekeeper: recent runs and reports" })
  expect(within(detail).getByRole("table", { name: "housekeeper runs" })).toHaveTextContent("reported")
  expect(within(detail).getByRole("table", { name: "housekeeper runs" })).toHaveTextContent("one finding")
  expect(within(detail).getByRole("table", { name: "housekeeper runs" })).toHaveTextContent("21 Dec 04:00")
  await userEvent.click(within(detail).getByText("2026-12-21T09-00-00-000Z.md"))
  expect(within(detail).getByText(/widget#4/)).toBeInTheDocument()
})

test("the switch enables and disables through cel's verb, with the page's token", async () => {
  const table = await open()
  await userEvent.click(within(row(table, "docs")).getByRole("switch", { name: "Enable docs" }))
  await waitFor(() => expect(posted).toEqual([{ url: "/api/v2/bots/enable", body: { id: "docs" }, csrf: "test-token" }]))
  await userEvent.click(within(row(table, "housekeeper")).getByRole("switch", { name: "Enable housekeeper" }))
  await waitFor(() => expect(posted.at(-1)).toEqual({ url: "/api/v2/bots/disable", body: { id: "housekeeper" }, csrf: "test-token" }))
})

test("Run now posts to cel's run verb and says cel's words", async () => {
  const table = await open()
  await userEvent.click(within(row(table, "housekeeper")).getByRole("button", { name: "Run now housekeeper" }))
  await waitFor(() => expect(posted.at(-1)).toEqual({ url: "/api/v2/bots/run", body: { id: "housekeeper" }, csrf: "test-token" }))
  expect(await screen.findByRole("status")).toHaveTextContent("housekeeper is on")
})

test("a refusal is shown in cel's words and the switch stays where it was", async () => {
  reply = { status: 403, text: "this dashboard is an agent's (CEL_ROLE=solo): its writes are the owner's, nothing changed" }
  const table = await open()
  const sw = within(row(table, "docs")).getByRole("switch", { name: "Enable docs" })
  await userEvent.click(sw)
  expect(await screen.findByRole("alert")).toHaveTextContent("this dashboard is an agent's (CEL_ROLE=solo)")
  expect(sw).not.toBeChecked()
})

test("the shipped templates not yet added sit beside the bots: off, what they would do, their caps, and an Add", async () => {
  const table = await open()
  const sec = within(row(table, "security"))
  expect(sec.getByText("Template - not added")).toBeInTheDocument()
  expect(sec.getByText("Reads each repo for leaked secrets")).toBeInTheDocument()
  expect(sec.getByText("box · alpha")).toBeInTheDocument()
  expect(sec.getByText("daily 03:00")).toBeInTheDocument()
  expect(sec.getByText("read")).toBeInTheDocument()
  expect(sec.getByText("up to $1.00 a day")).toBeInTheDocument()
  expect(sec.getByText("per run $0.50")).toBeInTheDocument()
  expect(sec.queryByText(/today/)).not.toBeInTheDocument()
  const sw = sec.getByRole("switch", { name: "Enable security" })
  expect(sw).not.toBeChecked()
  expect(sw).toBeDisabled()
  // Add waits for the workspace the bot belongs to: a template's own is a placeholder
  expect(sec.getByRole("button", { name: "Add from template security" })).toBeDisabled()
  await userEvent.selectOptions(sec.getByRole("combobox", { name: "Workspace for security" }), "alpha")
  expect(sec.getByRole("button", { name: "Add from template security" })).toBeEnabled()
})

test("a template that is not valid says so, and has no Add", async () => {
  const table = await open()
  const bad = within(table).getByText("broken-template.yaml").closest("tr") as HTMLElement
  expect(within(bad).getByText("Not valid")).toBeInTheDocument()
  expect(within(bad).queryByRole("button")).not.toBeInTheDocument()
})

test("the page says no bot is declared only when no template ships either", async () => {
  feed = { ...feedOf(), bots: [] }
  await open()
  expect(screen.queryByText("No bot is declared on this box.")).not.toBeInTheDocument()
})

test("with no bot and no template, the page says no bot is declared", async () => {
  feed = { ...feedOf(), bots: [], templates: [] }
  history.replaceState(null, "", "/settings?page=Bots")
  render(<App />)
  expect(await screen.findByText("No bot is declared on this box.")).toBeInTheDocument()
})

test("a failed templates read is said in its own words, and is never shown as no templates", async () => {
  feed = { ...feedOf(), bots: [], templates: [], unavailable: "cel bot templates did not answer" }
  history.replaceState(null, "", "/settings?page=Bots")
  render(<App />)
  expect(await screen.findByRole("alert")).toHaveTextContent("cel bot templates did not answer")
  expect(screen.queryByText("No bot is declared on this box.")).not.toBeInTheDocument()
})

test("Add from template cannot be sent until the owner names the workspace the bot belongs to, and then posts it", async () => {
  onPost = (url) => {
    if (url !== "/api/v2/bots/add") return
    const base = feedOf()
    feed = { ...base, bots: [...base.bots, addedBot], templates: base.templates.filter((t) => t.id !== "security") }
  }
  reply = { status: 200, text: "turn it on with: cel bot enable security" }
  const table = await open()
  const picked = within(row(table, "security")).getByRole("combobox", { name: "Workspace for security" })
  expect(within(row(table, "security")).getByRole("button", { name: "Add from template security" })).toBeDisabled()
  await userEvent.selectOptions(picked, "alpha")
  await userEvent.click(within(row(table, "security")).getByRole("button", { name: "Add from template security" }))
  await waitFor(() => expect(posted).toEqual([{ url: "/api/v2/bots/add", body: { id: "security", workspace: "alpha" }, csrf: "test-token" }]))
  expect(await screen.findByRole("status")).toHaveTextContent("turn it on with: cel bot enable security")
  const added = () => within(row(screen.getByRole("table", { name: "Bots" }), "security"))
  await waitFor(() => expect(added().getByRole("switch", { name: "Enable security" })).toBeEnabled())
  expect(added().getByText("Off")).toBeInTheDocument()
  expect(added().queryByRole("button", { name: /Add from template/ })).not.toBeInTheDocument()
  expect(added().queryByText("Template - not added")).not.toBeInTheDocument()
  expect(added().getByRole("switch", { name: "Enable security" })).toHaveFocus()
  await userEvent.click(added().getByRole("switch", { name: "Enable security" }))
  await waitFor(() => expect(posted.at(-1)).toEqual({ url: "/api/v2/bots/enable", body: { id: "security" }, csrf: "test-token" }))
})

test("with gateway pools set but not applied, the Bots page says before a switch that no bot can start until they are, and links to Accounts", async () => {
  feed = { ...feedOf(), gateway_pools: { set: true, applied: false } }
  await open()
  const notice = screen.getByText(/No bot can start until they are applied/).closest("p")!
  expect(notice).toHaveTextContent("No bot can start until they are applied, so a bot switched on now will not run until then.")
  expect(within(notice).getByRole("link", { name: "Apply the pools on the Accounts page" })).toHaveAttribute("href", "/accounts")
})

test("with no gateway pools set up, the Bots page says no bot can start without them", async () => {
  feed = { ...feedOf(), gateway_pools: { set: false, applied: null } }
  await open()
  const notice = screen.getByText(/No bot can start without them/).closest("p")!
  expect(within(notice).getByRole("link", { name: "Set up the pools on the Accounts page" })).toHaveAttribute("href", "/accounts")
})

test("once the gateway pools are applied, the Bots page says nothing about pools", async () => {
  feed = { ...feedOf(), gateway_pools: { set: true, applied: true } }
  await open()
  expect(screen.queryByText(/No bot can start/)).toBeNull()
})

test("a refused add is shown in cel's words, and the template stays a template", async () => {
  reply = { status: 409, text: "cel bot: not added: security already exists" }
  const table = await open()
  await userEvent.selectOptions(within(row(table, "security")).getByRole("combobox", { name: "Workspace for security" }), "alpha")
  await userEvent.click(within(row(table, "security")).getByRole("button", { name: "Add from template security" }))
  expect(await screen.findByRole("alert")).toHaveTextContent("security already exists")
  expect(within(row(table, "security")).getByRole("button", { name: "Add from template security" })).toBeInTheDocument()
})

// a bot names the workspace it belongs to: one cel does not know is said on its row, and the owner chooses one from the same picker Add uses
const withWorkspace = (id: string, workspace: string, known: boolean): BotsFeed => {
  const base = feedOf()
  return { ...base, bots: base.bots.map((b) => (b.id === id ? { ...b, scope: { kind: "box", workspace }, workspace_known: known } : b)) }
}

test("the switch says what it is turning on at once, holds the row until cel answers, and does not flip before", async () => {
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  const table = await open()
  const docs = within(row(table, "docs"))
  const sw = docs.getByRole("switch", { name: "Enable docs" })
  await userEvent.click(sw)
  expect(screen.getByText("Turning docs on.")).toBeInTheDocument()
  expect(sw).not.toBeChecked()
  expect(sw).toHaveAttribute("aria-disabled", "true")
  expect(docs.getByRole("button", { name: "Run now docs" })).toHaveAttribute("aria-disabled", "true")
  await userEvent.click(sw)
  resolve()
  expect(await screen.findByText("docs is on")).toBeInTheDocument()
  expect(screen.queryByText("Turning docs on.")).toBeNull()
  expect(posted).toHaveLength(1)
})

test("Run now says it is running at once, holds the row until cel answers, and a second press sends nothing", async () => {
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  const table = await open()
  const run = within(row(table, "housekeeper")).getByRole("button", { name: "Run now housekeeper" })
  await userEvent.click(run)
  expect(screen.getByText("Running housekeeper now.")).toBeInTheDocument()
  expect(run).toHaveAttribute("aria-disabled", "true")
  await userEvent.click(run)
  resolve()
  expect(await screen.findByText("housekeeper is on")).toBeInTheDocument()
  expect(screen.queryByText("Running housekeeper now.")).toBeNull()
  expect(posted).toHaveLength(1)
})

test("Add from template says it is adding at once, holds the template until cel answers, and a refusal says cel's words", async () => {
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  reply = { status: 409, text: "cel bot: not added: security already exists" }
  const table = await open()
  await userEvent.selectOptions(within(row(table, "security")).getByRole("combobox", { name: "Workspace for security" }), "alpha")
  const add = within(row(table, "security")).getByRole("button", { name: "Add from template security" })
  await userEvent.click(add)
  expect(screen.getByText("Adding security from its template to alpha.")).toBeInTheDocument()
  expect(add).toHaveAttribute("aria-disabled", "true")
  resolve()
  expect(await screen.findByRole("alert")).toHaveTextContent("security already exists")
  expect(within(row(table, "security")).getByRole("button", { name: "Add from template security" })).not.toHaveAttribute("aria-disabled", "true")
})

test("Set workspace says it is setting the workspace at once, and when cel gives no answer it says so and reads the bots again", async () => {
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  failing = true
  feed = withWorkspace("housekeeper", "gamma", false)
  const table = await open()
  const hk = within(row(table, "housekeeper"))
  const save = hk.getByRole("button", { name: "Set workspace housekeeper" })
  await userEvent.selectOptions(hk.getByRole("combobox", { name: "Workspace for housekeeper" }), "beta")
  await userEvent.click(save)
  expect(screen.getByText("Setting housekeeper's workspace to beta.")).toBeInTheDocument()
  expect(save).toHaveAttribute("aria-disabled", "true")
  const before = reads
  resolve()
  expect(await screen.findByRole("alert")).toHaveTextContent(NO_ANSWER)
  await waitFor(() => expect(reads).toBeGreaterThan(before))
})

test("a bot whose workspace cel does not know says so on its row: which workspace it names, and that it cannot run or bill until one is chosen", async () => {
  feed = withWorkspace("housekeeper", "gamma", false)
  const table = await open()
  const hk = within(row(table, "housekeeper"))
  expect(hk.getByText(/names workspace gamma, which cel does not know/)).toBeInTheDocument()
  expect(hk.getByText(/cannot run or bill until one is chosen/)).toBeInTheDocument()
  expect(within(row(table, "docs")).queryByText(/which cel does not know/)).not.toBeInTheDocument()
})

test("the owner chooses a registered workspace for a bot cel does not know, and the choice is posted to cel's verb", async () => {
  feed = withWorkspace("housekeeper", "gamma", false)
  reply = { status: 200, text: "housekeeper now belongs to workspace beta (it stays on)" }
  const table = await open()
  const hk = within(row(table, "housekeeper"))
  const save = hk.getByRole("button", { name: "Set workspace housekeeper" })
  expect(save).toBeDisabled()
  await userEvent.selectOptions(hk.getByRole("combobox", { name: "Workspace for housekeeper" }), "beta")
  expect(save).toBeEnabled()
  await userEvent.click(save)
  await waitFor(() => expect(posted).toEqual([{ url: "/api/v2/bots/set-workspace", body: { id: "housekeeper", workspace: "beta" }, csrf: "test-token" }]))
  expect(await screen.findByRole("status")).toHaveTextContent("housekeeper now belongs to workspace beta (it stays on)")
})

test("a bot whose workspace cel knows shows it as its picker's choice, and Set workspace waits for a different one", async () => {
  const table = await open()
  const docs = within(row(table, "docs"))
  expect(docs.getByRole("combobox", { name: "Workspace for docs" })).toHaveValue("alpha")
  expect(docs.getByRole("button", { name: "Set workspace docs" })).toBeDisabled()
  await userEvent.selectOptions(docs.getByRole("combobox", { name: "Workspace for docs" }), "beta")
  expect(docs.getByRole("button", { name: "Set workspace docs" })).toBeEnabled()
})
