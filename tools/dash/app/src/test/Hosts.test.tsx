import { cleanup, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { afterEach, beforeEach, expect, test, vi } from "vitest"
import type { AccountsFeed } from "../accounts"
import type { Home } from "../api"
import type { HostsFeed } from "../hosts"
import { Hosts } from "../screens/Hosts"
import { NO_ANSWER } from "../press"
import { accountsFeed } from "./fixture"

const GIB = 1073741824

const hostsFeed = (over: Partial<HostsFeed> = {}): HostsFeed => ({
  at: "2026-12-17T09:00:00Z",
  sandboxes_at: "2026-12-17T09:00:00Z",
  week_at: "2026-12-17T09:00:00Z",
  box: {
    host: "box-1",
    at: "2026-12-17T09:00:00Z",
    load: { one: 1.5, five: 2.25, fifteen: 3 },
    cores: 8,
    memory: { total: 16 * GIB, available: 6 * GIB, used: 10 * GIB, used_pct: 63 },
    swap: { total: 4 * GIB, used: 1 * GIB, used_pct: 25 },
    disks: [{ label: "/", path: "/", free: 60 * GIB, total: 200 * GIB, used_pct: 70 }],
    disk: { free: 60 * GIB, total: 200 * GIB, used_pct: 70, floor_gib: 20, level: "ok" },
    monitor: {
      receipts: "ok",
      last_pass: { at: 1, age_s: 120, status: "target-met" },
      stale: false,
      fall: { at: 1, age_s: 120, span_s: 3000, gib_per_h: 1.2 },
      target_gib: 20,
      writers: [{ name: "Images", size: 5664000000, reclaimable: 4755000000, count: 5 }],
      writers_at: 1,
      writers_age_s: 120,
    },
    agents: { count: 21, at: new Date(Date.now() - 180_000).toISOString() },
  },
  sandboxes: {
    running: [{ id: "sbx-1", provider: "daytona", owner: "celestial-orch", workspace: "plane", purpose: "agent", since_s: 1 }],
    kept: 3,
    month_usd: 4.1,
    ceiling_usd: 100,
    offloads_today: { count: 2, why: "memory pressure" },
  },
  week: {
    since: "2026-12-10T00:00:00Z",
    rows: [
      { host: "dev", kind: "this box", steps: 212, agent_hours: 418, spend_usd: null },
      { host: "daytona", kind: "sandbox provider", steps: 9, agent_hours: 6, spend_usd: 4.1 },
    ],
    runs_read: 3,
    runs_unread: 0,
  },
  loading: [],
  ...over,
})

type Balances = NonNullable<Home["usage"]>["balances"]

const homeWith = (balances: Balances): Home => ({
  at: "2026-12-17T09:00:00Z",
  workspaces: [],
  registry: [],
  products: [],
  agents: [{ name: "a", ws: "plane", product: null, role: "lane", status: "working", runtime: null, backend: null }],
  prs: [],
  needsYou: null,
  usage: {
    summary: { at_risk: [], orch: { serving: 0, of: 0 }, below_floor: 0, funded: 0, funded_by: [] },
    groups: [],
    balances,
    reading: null,
  },
  box: { host: "box-1" },
  loading: [],
  unavailable: [],
})

let hosts: HostsFeed = hostsFeed()
let accounts: AccountsFeed = accountsFeed()
// every feed the page asks answers 503
let down = false
const asked: string[] = []
// a held answer: while `gate` is set the Stop request waits for it; `failing` makes cel give no answer at all
let gate: Promise<void> | null = null
let failing = false
// a reply to the Stop request as the server gave it (a refusal or an unknown outcome), when a test sets one
let actReply: (() => Response) | null = null

// the zone and the day are pinned: New York is five hours behind UTC in November, and the year is judged against 22 Dec 2026
beforeEach(() => {
  vi.stubEnv("TZ", "America/New_York")
  vi.useFakeTimers({ toFake: ["Date"] })
  vi.setSystemTime(new Date("2026-12-22T12:00:00Z"))
})

beforeEach(() => {
  hosts = hostsFeed()
  accounts = accountsFeed()
  down = false
  asked.length = 0
  gate = null
  failing = false
  actReply = null
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string) => {
      asked.push(String(url))
      if (down) return new Response("cel did not answer", { status: 503 })
      if (url === "/api/v2/act") {
        if (gate) await gate
        if (failing) throw new TypeError("Failed to fetch")
        if (actReply) return actReply()
        return new Response("Stopped")
      }
      if (url === "/api/v2/services?ws=all") return Response.json({ items: [
        { name: "pages", ws: "box", state: "up", age_seconds: 7200, memory_mb: 34 },
        { kind: "preview", product: "shop", name: "shop-demo", ref: "shop#12", url: "http://dev:5173", owner: "shop-orch", last_request_at: 1700000000, started_at: 123 },
        { name: "unit", ws: "box", state: "up", age_seconds: null, memory_mb: null },
        { kind: "preview", name: "persistent", permanent: true, started_at: 456 },
        { kind: "unledgered", name: "vite", port: 5678 },
      ] })
      if (String(url).startsWith("/api/v2/hosts")) return Response.json(hosts)
      if (String(url).startsWith("/api/v2/accounts")) return Response.json(accounts)
      return new Response("not in this test", { status: 503 })
    })
  )
})

afterEach(() => {
  cleanup()
  vi.unstubAllGlobals()
  vi.useRealTimers()
  vi.unstubAllEnvs()
})

test("the week's steps say since which day, as a day in the box's zone: midnight UTC on 10 Dec is the evening of 9 Dec in New York", async () => {
  render(<Hosts ws="all" home={homeWith([])} />)
  expect(await screen.findByText(/Steps are pipeline steps that ended since/)).toHaveTextContent("ended since 9 Dec")
})

test.each(["dark", "light"])("services and a keyboard stop in %s mode", async (scheme) => {
  document.documentElement.dataset.scheme = scheme
  try {
    render(<Hosts ws="all" home={homeWith([])} />)
    const services = await screen.findByRole("table", { name: "Services" })
    expect(services).toHaveTextContent(/pagesup2 h.*34 MB/)
    const servers = screen.getByRole("table", { name: "Previews and dev servers" })
    expect(servers).toHaveTextContent("shop#12")
    expect(servers).toHaveTextContent("14 Nov 2023 17:13")
    expect(servers).toHaveTextContent("shop-orch")
    expect(within(servers).getAllByRole("button")).toHaveLength(2)
    expect(within(services).getByTitle("Service did not report uptime")).toHaveTextContent("—")
    expect(within(services).getByTitle("Service did not report memory usage")).toHaveTextContent("—")
    expect(screen.getByRole("button", { name: "Stop shop-demo" })).toHaveAttribute("data-agent-confirm")
    const link = screen.getByRole("link", { name: "http://dev:5173" })
    expect(link).toHaveAttribute("href", "http://dev:5173")
    link.focus()
    await userEvent.tab()
    expect(screen.getByRole("button", { name: "Stop shop-demo" })).toHaveFocus()
    await userEvent.keyboard("{Enter}")
    expect(fetch).toHaveBeenCalledWith("/api/v2/act", expect.objectContaining({ body: JSON.stringify({ action: "serve.stop", target: "shop-demo", args: { started_at: 123 } }) }))
    expect(await screen.findByText("Stopped")).toBeDisabled()
  } finally {
    delete document.documentElement.dataset.scheme
  }
})

test("Stop says it is stopping at once, holds the row until cel answers, and a second press sends nothing", async () => {
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  render(<Hosts ws="all" home={homeWith([])} />)
  const stop = await screen.findByRole("button", { name: "Stop shop-demo" })
  await userEvent.click(stop)
  expect(screen.getByText("Stopping shop-demo.")).toBeInTheDocument()
  expect(stop).toHaveTextContent("Stopping…")
  expect(stop).toHaveAttribute("aria-disabled", "true")
  await userEvent.click(stop)
  resolve()
  expect(await screen.findByText("Stopped")).toBeDisabled()
  expect(screen.queryByText("Stopping shop-demo.")).toBeNull()
  expect(asked.filter((u) => u === "/api/v2/act")).toHaveLength(1)
})

test("Stop cel refuses shows the server's reason, and Stop works again", async () => {
  actReply = () => new Response("Could not check the running servers.", { status: 502, headers: { "x-cel-outcome": "refused" } })
  render(<Hosts ws="all" home={homeWith([])} />)
  const stop = await screen.findByRole("button", { name: "Stop shop-demo" })
  await userEvent.click(stop)
  expect(await screen.findByText("Could not check the running servers.")).toBeInTheDocument()
  expect(screen.queryByText(/not sure/i)).toBeNull()
  expect(screen.getByRole("button", { name: "Stop shop-demo" })).not.toHaveAttribute("aria-disabled", "true")
  expect(screen.getByRole("button", { name: "Stop shop-demo" })).toHaveTextContent("Stop")
})

test("Stop with an unknown outcome says it is not sure, and Stop works again", async () => {
  actReply = () => new Response("", { status: 409, headers: { "x-cel-outcome": "unknown" } })
  render(<Hosts ws="all" home={homeWith([])} />)
  const stop = await screen.findByRole("button", { name: "Stop shop-demo" })
  await userEvent.click(stop)
  expect(await screen.findByText(NO_ANSWER)).toBeInTheDocument()
  expect(screen.queryByText(/not sent|not started|nothing was landed/i)).toBeNull()
  expect(screen.getByRole("button", { name: "Stop shop-demo" })).not.toHaveAttribute("aria-disabled", "true")
})

test("Stop that gets no answer says so, and reads the services again", async () => {
  failing = true
  render(<Hosts ws="all" home={homeWith([])} />)
  const stop = await screen.findByRole("button", { name: "Stop shop-demo" })
  const before = asked.filter((u) => u === "/api/v2/services?ws=all").length
  await userEvent.click(stop)
  expect(await screen.findByText(NO_ANSWER)).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Stop shop-demo" })).toHaveTextContent("Stop")
  await waitFor(() => expect(asked.filter((u) => u === "/api/v2/services?ws=all").length).toBeGreaterThan(before))
})

test("a permanent server needs confirmation before Stop", async () => {
  const confirm = vi.fn().mockReturnValueOnce(false).mockReturnValueOnce(true)
  vi.stubGlobal("confirm", confirm)
  render(<Hosts ws="all" home={homeWith([])} />)
  const stop = await screen.findByRole("button", { name: "Stop persistent" })
  expect(stop).toHaveAttribute("data-agent-confirm", "Stops permanent server persistent")
  await userEvent.click(stop)
  expect(confirm).toHaveBeenCalledWith(expect.stringContaining("permanent server persistent"))
  expect(asked).not.toContain("/api/v2/act")
  await userEvent.click(stop)
  expect(fetch).toHaveBeenCalledWith("/api/v2/act", expect.objectContaining({ body: JSON.stringify({ action: "serve.stop", target: "persistent", args: { started_at: 456, permanent: true } }) }))
})

const card = (name: string) => screen.getByRole("region", { name })
// the card once its own part is in: each shows at once and says "Reading ..." until then
const readCard = (name: string) =>
  waitFor(() => {
    const c = card(name)
    expect(c).not.toHaveTextContent(/Reading /)
    return c
  })

test("the box card's rows are one line each, healthy when every signal reads fine; the detail says the rest", async () => {
  render(<Hosts ws="all" home={homeWith([])} />)
  const box = await readCard("box-1 · this box")
  expect(asked).toContain("/api/v2/hosts")
  expect(box).toHaveTextContent("healthy")
  expect(box).toHaveTextContent("Load1.5 · 8 cores")
  expect(box).toHaveTextContent("Memory63% · 6.0 GiB available")
  expect(box).toHaveTextContent("Swap25%")
  expect(box).toHaveTextContent("Disk free60 GiB · 70% used")
  const detail = card("This box in detail")
  expect(detail).toHaveTextContent("1, 5 and 15 minutes: 1.5 · 2.25 · 3, as of")
  expect(detail).toHaveTextContent("10 GiB used of 16 GiB (63%), 6.0 GiB available")
  expect(detail).toHaveTextContent("1.0 GiB used of 4.0 GiB (25%)")
  expect(detail).toHaveTextContent("/: 60 GiB free, 70% used")
  expect(detail).toHaveTextContent("falling 1.2 GiB an hour over the last hour")
  expect(detail).toHaveTextContent("Biggest Docker users")
  expect(detail).toHaveTextContent("Docker only: the monitor names nothing else.")
  expect(within(detail).getByRole("cell", { name: "Images" })).toBeTruthy()
  expect(within(detail).getByRole("cell", { name: "5.7 GB" })).toBeTruthy()
})

test("the box's health is its worst signal, and the tag says which one set it", async () => {
  hosts = hostsFeed({ box: { ...hostsFeed().box!, swap: { total: 4 * GIB, used: 4 * GIB, used_pct: 100 }, load: { one: 16.9, five: 10, fifteen: 9 } } })
  render(<Hosts ws="all" home={homeWith([])} />)
  const box = await readCard("box-1 · this box")
  expect(box).toHaveTextContent("swap full")
  expect(box).not.toHaveTextContent("healthy")
})

test("a signal that could not be read makes the box unknown, never healthy; a disk under its floor says so in words", async () => {
  hosts = hostsFeed({ box: { ...hostsFeed().box!, memory: null } })
  render(<Hosts ws="all" home={homeWith([])} />)
  const unknown = await readCard("box-1 · this box")
  expect(unknown).toHaveTextContent("memory unknown")
  expect(unknown).not.toHaveTextContent("healthy")
  cleanup()
  const disk = { free: 15 * GIB, total: 200 * GIB, used_pct: 93, floor_gib: 20, level: "warn" as const }
  hosts = hostsFeed({
    box: { ...hostsFeed().box!, disk, disks: [{ label: "/", path: "/", free: 15 * GIB, total: 200 * GIB, used_pct: 93 }], monitor: null },
  })
  render(<Hosts ws="all" home={null} />)
  const box = await readCard("box-1 · this box")
  expect(box).toHaveTextContent("disk under the floor")
  expect(box).toHaveTextContent("Disk free15 GiB · 93% used")
  const detail = card("This box in detail")
  expect(detail).toHaveTextContent("/: 15 GiB free, 93% used · under the 20 GiB floor")
  expect(detail).toHaveTextContent("Falling?")
  expect(detail).toHaveTextContent("Biggest Docker users?")
})

test("sandboxes show who runs, the month's spend against its ceiling, and today's offloads", async () => {
  render(<Hosts ws="all" home={homeWith([])} />)
  const sb = await readCard("Sandboxes")
  expect(sb).toHaveTextContent("celestial-orch · plane")
  expect(sb).toHaveTextContent("$4.10 of $100.00")
  expect(sb).toHaveTextContent("Kept3 not destroyed")
  expect(sb).toHaveTextContent("2 · memory pressure")
})

test("a sandbox list that could not be read is said, not shown as none running", async () => {
  hosts = hostsFeed({ sandboxes: null, week: null })
  render(<Hosts ws="all" home={homeWith([])} />)
  const sb = await readCard("Sandboxes")
  expect(sb).toHaveTextContent("The sandboxes could not be read.")
  expect(sb).not.toHaveTextContent("None running")
  expect(card("Where work ran this week")).toHaveTextContent("The week could not be read.")
})

test("the week lists each host's steps, agent hours and spend; this box's spend is a dash", async () => {
  render(<Hosts ws="all" home={homeWith([])} />)
  const week = await readCard("Where work ran this week")
  const rows = within(week).getAllByRole("row").slice(1)
  const cells = rows.map((r) => within(r).getAllByRole("cell").map((c) => c.textContent))
  expect(cells).toEqual([
    ["dev", "this box", "212", "418", "—"],
    ["daytona", "sandbox provider", "9", "6", "$4.10"],
  ])
})

test("model accounts show OpenRouter's money left, say pools hold no dollars, and link to Accounts", async () => {
  const balances = [{ provider: "openrouter", workspaces: ["plane"], remaining: 49.5, vetoed: false }]
  render(<Hosts ws="all" home={homeWith(balances)} />)
  const acc = await readCard("Model accounts")
  expect(acc).toHaveTextContent("OpenRouter$49.50 left")
  expect(card("Sandboxes and accounts")).toHaveTextContent("Subscription pools have usable accounts and window use, not a dollar balance.")
  expect(within(acc).getByRole("link", { name: "Open Accounts" })).toHaveAttribute("href", "/accounts")
})

test("a box with no account pools says so and where to make them, and is not said to be read for ever", async () => {
  accounts = accountsFeed({ set: false, applied: null, pools: [], usage: null })
  render(<Hosts ws="all" home={homeWith([])} />)
  const acc = await readCard("Model accounts")
  expect(acc).toHaveTextContent("No account pools are set. Make them on Accounts.")
  expect(acc).not.toHaveTextContent("could not be read")
})

test("pools whose use could not be read say why, and are listed once a later read works", async () => {
  const read = accounts.usage
  accounts = accountsFeed({ usage: null, unavailable: ["usage"] })
  const { unmount } = render(<Hosts ws="all" home={homeWith([])} />)
  expect(await readCard("Model accounts")).toHaveTextContent("Account pools could not be read: cel quota did not say how they are used.")
  unmount()
  accounts = accountsFeed({ set: null, pools: [], usage: null, unavailable: ["gateway", "usage"], error: "the vault is locked" })
  render(<Hosts ws="all" home={homeWith([])} />)
  expect(await readCard("Model accounts")).toHaveTextContent("Account pools could not be read: the vault is locked.")
  // the next run of a read that failed: still said to have failed, not to be read
  accounts = accountsFeed({ set: null, pools: [], usage: null, unavailable: ["gateway"], loading: ["gateway"], error: "the vault is still locked" })
  await waitFor(() => expect(card("Model accounts")).toHaveTextContent("could not be read: the vault is still locked."), { timeout: 20000 })
  accounts = accountsFeed({ usage: read })
  await waitFor(() => expect(card("Model accounts")).toHaveTextContent(read!.pools[0].name), { timeout: 12000 })
  expect(card("Model accounts")).not.toHaveTextContent("could not be read")
}, 30000)

test("pools still being read are said to be, not that there are none", async () => {
  accounts = accountsFeed({ usage: null, loading: ["usage"] })
  render(<Hosts ws="all" home={homeWith([])} />)
  await waitFor(() => expect(asked).toContain("/api/v2/accounts"))
  await readCard("Sandboxes")
  expect(card("Model accounts")).toHaveTextContent("Reading the account pools.")
})

test("no card stays on Reading once its feed answered without it, or did not answer", async () => {
  hosts = hostsFeed({ box: null, sandboxes: null, sandboxes_at: null, week: null, week_at: null })
  accounts = accountsFeed({ usage: null, unavailable: ["usage"] })
  const { container, unmount } = render(<Hosts ws="all" home={homeWith([])} />)
  const settled = () => {
    expect(container.ownerDocument.body).not.toHaveTextContent(/Reading /)
    for (const name of ["This box", "This box in detail"]) expect(card(name)).toHaveTextContent("This box could not be read.")
    expect(card("Sandboxes")).toHaveTextContent("The sandboxes could not be read.")
    expect(card("Where work ran this week")).toHaveTextContent("The week could not be read.")
    expect(card("Model accounts")).toHaveTextContent("Account pools could not be read")
    expect(card("Model accounts")).toHaveTextContent("OpenRouter?")
  }
  await waitFor(settled)
  unmount()
  down = true
  render(<Hosts ws="all" home={null} homeError="503 cel did not answer" />)
  await waitFor(settled)
  expect(card("Services")).toHaveTextContent("Could not refresh the services.")
})

test("keyboard: Tab from the top of the screen reaches the Accounts link", async () => {
  const user = userEvent.setup()
  render(<Hosts ws="all" home={homeWith([])} />)
  await readCard("Model accounts")
  await user.tab()
  expect(screen.getByRole("link", { name: "Open Accounts" })).toHaveFocus()
})

test("the Agents row shows the last count read with its age; it is ? only before any count has been read", async () => {
  render(<Hosts ws="all" home={homeWith([])} />)
  const box = await readCard("box-1 · this box")
  expect(box).toHaveTextContent("Agents21 agents · 3 min ago")
  cleanup()
  hosts = hostsFeed({ box: { ...hostsFeed().box!, agents: null } })
  render(<Hosts ws="all" home={homeWith([])} />)
  const unread = await readCard("box-1 · this box")
  expect(unread).toHaveTextContent("Agents?")
})

test("sandbox spend and the account pools sit in their own section, not inside the box detail", async () => {
  render(<Hosts ws="all" home={homeWith([])} />)
  const acc = await readCard("Sandboxes and accounts")
  expect(acc).toHaveTextContent("$4.10 of $100.00 this month")
  expect(acc).toHaveTextContent("Subscription pools have usable accounts")
  expect(card("This box in detail")).not.toHaveTextContent("Subscription pools")
})

// --- each part on its own: the sandboxes do not wait for the week's runs ----------------------------------------

test("while the week's runs are still being read, the sandboxes show and the week says it is being read, not that it failed", async () => {
  hosts = hostsFeed({ week: null, week_at: null, loading: ["week"] })
  render(<Hosts ws="all" home={homeWith([])} />)
  expect(await readCard("Sandboxes")).toHaveTextContent("$4.10 of $100.00")
  const week = card("Where work ran this week")
  expect(week).toHaveTextContent("Reading the week.")
  expect(week).not.toHaveTextContent("could not be read")
})

test("a saved sandbox list from before a restart shows with its age while the rest is read", async () => {
  hosts = hostsFeed({ sandboxes_at: "2026-12-22T09:00:00Z", week: null, week_at: null, loading: ["week"] })
  render(<Hosts ws="all" home={homeWith([])} />)
  const sb = await readCard("Sandboxes")
  expect(sb).toHaveTextContent("$4.10 of $100.00")
  expect(sb).toHaveTextContent("Read 3 h ago.")
})

test("nothing read yet says each part is being read: never none, zero or failed", async () => {
  hosts = hostsFeed({ sandboxes: null, sandboxes_at: null, week: null, week_at: null, loading: ["sandboxes", "week"] })
  render(<Hosts ws="all" home={homeWith([])} />)
  const sb = await waitFor(() => card("Sandboxes"))
  expect(sb).toHaveTextContent("Reading the sandboxes.")
  expect(sb).not.toHaveTextContent("could not be read")
  expect(card("Where work ran this week")).toHaveTextContent("Reading the week.")
})
