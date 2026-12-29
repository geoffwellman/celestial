import { cleanup, render, screen, waitFor, within } from "@testing-library/react"
import userEvent, { type UserEvent } from "@testing-library/user-event"
import { createAgent } from "@ui-sdk/react/agent"
import { afterEach, beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import type { AccountsFeed } from "../accounts"
import { hhmm } from "../format"
import { accountsFeed, home, shellFeed } from "./fixture"
import { openFromPalette } from "./palette-open"
import { NO_ANSWER } from "../press"

const agent = createAgent({ allow: (step) => !step.confirm })

let feed: AccountsFeed | Error = accountsFeed()
let saveReply: { status: number; body: string } | null = null
let applyReply: { status: number; body: string } | null = null
let switchReply: { status: number; body: string } | null = null
// the dry run that the Apply question is read from (null: cel's default answer, nothing to confirm)
let planReply: { status: number; body: string } | null = null
// cel's apply answer as the dashboard passes it on: its words, the list, the sum, and whether the list needs the owner's word or moved
const applyAnswer = (over: Record<string, unknown>) => ({
  ok: true, saved: false, applied: false, faults: [], warnings: [], changed: [], refused: null,
  affected: { runs: [], sandboxes: [], agents: [], unread: [], programs: [], requests: null, cannot_tell: null, claude: [], refusals: [] }, confirm: "0000000000000000", needs_confirm: false, list_changed: false,
  ...over,
})
// cel's answer to a save: its words, whether the saved pools wait for an apply (apply_waits), and cel's list and sum when it has them
const saveAnswer = (over: Record<string, unknown>) => ({
  ok: true, saved: false, applied: false, faults: [], warnings: [], changed: [], refused: null, apply_waits: false,
  affected: null, confirm: null,
  ...over,
})
// the lines of cel's list, as cel words them (the page shows them as they are)
// but for the time a step stops by: cel says it in UTC, the page in this box's zone
const stopsBy = `${new Date(Date.now() + 3 * 3600_000).toISOString().slice(0, 16)}Z`
const runWords = (by: string) => `run widget 261208-090000-a1b2, step review (widget-orch): its Claude requests are refused from then on; the step stops when it times out, by ${by}; its work is kept; start it again after the apply`
const runLine = { product: "widget", id: "261208-090000-a1b2", step: "review", agent: "widget-orch", sandbox: null, model: "claude-opus-5-5", stops_by: stopsBy, text: runWords(stopsBy) }
const sandboxLine = { id: "sbx-one", agent: "alpha-lane", workspace: "alpha", state: "running", models: ["claude-opus-5-5"], refused: "claude-opus-5-5",
  text: "sandbox sbx-one (agent alpha-lane, workspace alpha): its Claude requests are refused from then on; its work is kept; start it again after the apply" }
const agentLine = { name: "alpha-lane", runtime: "claude", workspace: "alpha", model: "claude-opus-5-5", restart: "cel agent start solo --product alpha --lane lane --session-backend rex --model claude-opus-5-5 --restart",
  text: "agent alpha-lane (workspace alpha): its Claude requests are refused from then on; restart it after the apply: cel agent start solo --product alpha --lane lane --session-backend rex --model claude-opus-5-5 --restart" }
const switchAnswer = (b: unknown) => {
  const { id, on } = b as { id: string; on: boolean }
  return { ok: true, action: on ? "on" : "off", id, provider: "claude", pool: null, disabled: !on, changed: true, applied: false, uses: [], lines: [], warnings: [], sent: true, read_back: "as_asked", refused: null }
}
const asked: string[] = []
const posted: { url: string; body: unknown; csrf: string | null }[] = []
// a held answer: while `gate` is set a POST waits for it; `failing` makes cel give no answer at all
let gate: Promise<void> | null = null
let failing = false
// the question's dry run held until it resolves (b334: a list that takes a minute)
let planGate: Promise<void> | null = null
// run when a POST is answered, to move the feed as the dashboard would after a restart or an answer (b334)
let afterApply: (() => void) | null = null
const running = (kind: "apply" | "save" | "plan", over: Record<string, unknown> = {}) => ({
  running: true, kind, since: "2026-12-29T09:00:00.000Z", past_limit_s: 1200, not_ended: true,
  state: { applied: false, applying_cut: false, undo_in_progress: false }, ...over,
})

// the zone is pinned: 15:40 UTC is 10:40 in New York, so the clock reads the same on any box
beforeEach(() => vi.stubEnv("TZ", "America/New_York"))
afterEach(() => vi.unstubAllEnvs())

beforeEach(() => {
  feed = accountsFeed()
  saveReply = null
  applyReply = null
  switchReply = null
  planReply = null
  gate = null
  failing = false
  planGate = null
  afterApply = null
  asked.length = 0
  posted.length = 0
  const token = document.querySelector('meta[name="cel-csrf-token"]') ?? Object.assign(document.createElement("meta"), { name: "cel-csrf-token" })
  token.setAttribute("content", "test-token")
  document.head.append(token)
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      if (String(url).startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (init?.method === "POST") {
        posted.push({ url, body: init.body ? JSON.parse(String(init.body)) : null, csrf: new Headers(init.headers).get("x-cel-csrf") })
        // the check of what Apply would stop serving is read, not applied: it is never held
        if (url.endsWith("/apply-plan")) {
          if (planGate) await planGate
          if (planReply) return new Response(planReply.body, { status: planReply.status })
          return Response.json(applyAnswer({}), { status: 200 })
        }
        if (gate) await gate
        if (failing) throw new TypeError("Failed to fetch")
        if (url.endsWith("/switch")) {
          const sw = switchReply ?? { status: 200, body: JSON.stringify(switchAnswer(posted[posted.length - 1].body)) }
          return new Response(sw.body, { status: sw.status })
        }
        afterApply?.()
        const reply = url.endsWith("/save") ? saveReply : applyReply
        if (reply) return new Response(reply.body, { status: reply.status })
        const answer = url.endsWith("/save")
          ? { ok: true, saved: true, applied: false, faults: [], warnings: [], changed: [], refused: null }
          : { ok: true, saved: false, applied: true, faults: [], warnings: [], changed: ["claude a21332: prefix 'work'"], refused: null }
        return Response.json(answer, { status: 200 })
      }
      asked.push(url)
      if (url === "/api/v2/accounts") {
        if (feed instanceof Error) throw feed
        return Response.json(feed)
      }
      return Response.json(home())
    })
  )
})

const open = async (path = "/accounts") => {
  history.replaceState(null, "", path)
  render(<App />)
  // the heading is on the page before the feed has loaded; the feed's "Updated" line comes with its tables and notices
  const heading = await screen.findByRole("heading", { level: 1, name: "Accounts" })
  await screen.findByText(/Updated /)
  return heading
}
const row = (table: "Accounts" | "Workspaces", text: string) => within(screen.getByRole("table", { name: table })).getByText(text).closest("tr") as HTMLElement
const pool = (name: string) => screen.getByRole("region", { name: `Pool ${name}` })
const saves = () => posted.filter((p) => p.url === "/api/v2/accounts/save")
const applies = () => posted.filter((p) => p.url === "/api/v2/accounts/apply")

test("the Accounts screen is reached from the search and loads the feed", async () => {
  history.replaceState(null, "", "/")
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  await openFromPalette(userEvent.setup(), "Accounts")
  expect(asked).toContain("/api/v2/accounts")
  expect(screen.getByRole("heading", { level: 1, name: "Accounts" })).toHaveFocus()
})

test("every gateway account is listed with provider, id, email, enabled or disabled, and its pool", async () => {
  await open()
  const claude = row("Accounts", "a21332")
  expect(claude).toHaveTextContent("claude")
  expect(claude).toHaveTextContent("one@example.invalid")
  expect(claude).toHaveTextContent("Enabled")
  expect(within(claude).getByRole("combobox", { name: "Pool of one@example.invalid" })).toHaveTextContent("work")

  expect(row("Accounts", "61e9a2")).toHaveTextContent("Disabled")
  expect(within(row("Accounts", "fa863d")).getByRole("combobox", { name: "Pool of four@example.invalid" })).toHaveTextContent("No pool")

  const codex = row("Accounts", "9e7a10")
  expect(codex).toHaveTextContent("codex")
  expect(codex).toHaveTextContent("Not pooled yet")
  expect(within(codex).queryByRole("combobox")).toBeNull()
  expect(document.body.textContent).not.toMatch(/secret|api key|token/i)
})

test("an account whose sign-in could not be read is shown as sign-in unknown, not usable, and cel's note names it", async () => {
  const base = accountsFeed()
  feed = accountsFeed({
    accounts: base.accounts.map((a) => (a.id === "a21332" ? { ...a, usable: false, sign_in: { state: "unknown", read: null, why: "its last reading cannot be read" } } : a)),
    warnings: [{ field: "gateway.sign_in", line: "gateway.sign_in: the sign-in state could not be read for a21332 - it is not counted as usable until cel quota --refresh reads it again" }],
  })
  await open()
  expect(row("Accounts", "a21332")).toHaveTextContent("Enabled, sign-in unknown")
  expect(row("Accounts", "51ac05")).toHaveTextContent("Enabled")
  expect(document.body.textContent).toContain("could not be read for a21332")
})

test("each pool shows its members' usage and says whether it is full or cooling, in cel quota's words", async () => {
  await open()
  const work = pool("work")
  expect(work).toHaveTextContent("Has room")
  expect(work).toHaveTextContent("2 of 2 usable")
  expect(work).toHaveTextContent("tightest 7d 87% (a21332)")
  expect(work).toHaveTextContent("cooling unknown for 51ac05")

  const personal = pool("personal")
  expect(personal).toHaveTextContent("Full until 10:40")
  expect(personal).toHaveTextContent("1 of 2 usable")
  expect(personal).toHaveTextContent("cooling 0a1b2c until 09:40")
  expect(personal).toHaveTextContent("out: 0a1b2c (7d 100%, cooling)")
  expect(personal).toHaveTextContent("unusable: 61e9a2 (disabled)")
})

test("a pool with no usage read says so instead of drawing it as calm", async () => {
  feed = accountsFeed({ usage: null, unavailable: ["usage"] })
  await open()
  expect(within(screen.getByRole("main")).getByRole("status")).toHaveTextContent("Couldn't read the pools' usage from cel quota, so each pool's state is unknown.")
  expect(pool("personal")).toHaveTextContent("State unknown")
  expect(pool("personal")).not.toHaveTextContent("Has room")
})

test("it says plainly whether the saved pools are applied or waiting, and maps each workspace's pool and where it comes from", async () => {
  await open()
  expect(screen.getByText("Saved, not applied yet: every agent still uses every account. Apply to start.")).toBeInTheDocument()
  const alpha = row("Workspaces", "alpha")
  expect(within(alpha).getByRole("combobox", { name: "Pool for alpha" })).toHaveTextContent("work")
  expect(alpha).toHaveTextContent("Set in the workspace map")
  const beta = row("Workspaces", "beta")
  expect(within(beta).getByRole("combobox", { name: "Pool for beta" })).toHaveTextContent("Box default (personal)")
  expect(beta).toHaveTextContent("Not on the map: falls to the box default")
})

test("once applied, the screen says the gateway serves each pool only to its workspaces' agents", async () => {
  feed = accountsFeed({ applied: true, warnings: [] })
  await open()
  expect(screen.getByText("Applied: the gateway serves each pool only to its workspaces' agents.")).toBeInTheDocument()
  expect(screen.queryByText(/Saved, not applied yet/)).toBeNull()
})

test("with no pools set, the screen says what pools are and that agents share every account today", async () => {
  feed = accountsFeed({ set: false, pools: [], workspaces: [], warnings: [], usage: null, default_pool: null, accounts: feed instanceof Error ? [] : feed.accounts.map((a) => ({ ...a, pool: null })) })
  await open()
  const empty = screen.getByRole("region", { name: "No pools are set" })
  expect(empty).toHaveTextContent("A pool is a group of accounts that only its workspaces' agents may use")
  expect(empty).toHaveTextContent("Every agent on this box shares every account today")
  expect(screen.queryByRole("table", { name: "Workspaces" })).toBeNull()
})

test("a feed cel could not read is said in cel's words, never drawn as no accounts", async () => {
  feed = accountsFeed({ set: null, ok: null, applied: null, accounts: [], pools: [], workspaces: [], usage: null, error: "gateway.pools is unreadable", unavailable: ["gateway"] })
  await open()
  expect(within(screen.getByRole("main")).getByRole("status")).toHaveTextContent("Couldn't read the gateway's accounts: gateway.pools is unreadable.")
  expect(screen.queryByText(/No pools are set/)).toBeNull()
  expect(screen.queryByRole("button", { name: "Save" })).toBeNull()
})

test("the owner moves an account between pools, out of every pool, and maps a workspace; Save posts the whole draft with the page's token", async () => {
  const user = userEvent.setup()
  await open()
  expect(screen.getByRole("button", { name: "Save" })).toHaveAttribute("aria-disabled", "true")
  await user.click(screen.getByRole("combobox", { name: "Pool of four@example.invalid" }))
  await user.click(await screen.findByRole("option", { name: "work" }))
  await user.click(screen.getByRole("combobox", { name: "Pool of five@example.invalid" }))
  await user.click(await screen.findByRole("option", { name: "No pool" }))
  await user.click(screen.getByRole("combobox", { name: "Pool for beta" }))
  await user.click(await screen.findByRole("option", { name: "personal" }))

  const save = screen.getByRole("button", { name: "Save" })
  await waitFor(() => expect(save).not.toHaveAttribute("aria-disabled", "true"))
  await user.click(save)
  await waitFor(() => expect(saves()).toHaveLength(1))
  expect(saves()[0]).toEqual({
    url: "/api/v2/accounts/save",
    csrf: "test-token",
    body: {
      pools: { work: ["a21332", "51ac05", "fa863d"], personal: ["61e9a2"] },
      default_pool: "personal",
      default_overflow: null,
      workspace_pools: { alpha: "work", bundle: "personal", beta: "personal" },
    },
  })
  expect(await screen.findByRole("status")).toHaveTextContent(/Saved at \d\d:\d\d:\d\d\./)
})

test("a save cel refuses says why in its words and keeps the draft", async () => {
  saveReply = { status: 403, body: "cel gateway pools set: this is an agent (widget-orch) - nothing written" }
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("combobox", { name: "Pool of four@example.invalid" }))
  await user.click(await screen.findByRole("option", { name: "personal" }))
  await user.click(screen.getByRole("button", { name: "Save" }))
  expect(await screen.findByText(`Not saved: ${saveReply.body}`)).toBeInTheDocument()
  expect(screen.getByRole("combobox", { name: "Pool of four@example.invalid" })).toHaveTextContent("personal")
  expect(screen.getByRole("button", { name: "Save" })).not.toHaveAttribute("aria-disabled", "true")
})

test("Apply waits for a saved draft, asks first, and posts to the owner's apply door when confirmed", async () => {
  const user = userEvent.setup()
  await open()
  const apply = screen.getByRole("button", { name: "Apply" })
  await user.click(apply)
  const dialog = await screen.findByRole("alertdialog")
  expect(dialog).toHaveTextContent("Apply makes each pool serve only its workspaces' agents")
  expect(dialog).toHaveTextContent("Nothing running now would lose its model")
  await user.click(within(dialog).getByRole("button", { name: "Cancel" }))
  expect(applies()).toHaveLength(0)

  await user.click(apply)
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Apply pools" }))
  await waitFor(() => expect(applies()).toHaveLength(1))
  expect(applies()[0]).toEqual({ url: "/api/v2/accounts/apply", body: null, csrf: "test-token" })
  expect(await screen.findByRole("status")).toHaveTextContent(/Applied at \d\d:\d\d:\d\d\./)
})

test("Apply asks with cel's own list: each line as cel words it, and the button accepts that list by its sum", async () => {
  planReply = { status: 200, body: JSON.stringify(applyAnswer({ affected: { runs: [runLine], sandboxes: [sandboxLine], agents: [agentLine], unread: [], programs: [], requests: null, cannot_tell: null, claude: [], refusals: [] }, confirm: "0123456789abcdef", needs_confirm: true })) }
  feed = accountsFeed({ applied: false })
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  const dialog = await screen.findByRole("alertdialog")
  expect(dialog).toHaveTextContent("Apply the pools and accept these?")
  expect(dialog).toHaveTextContent("Read what it does to work running now:")
  expect(dialog).not.toHaveTextContent("Nothing running now")
  const list = within(dialog).getByRole("list", { name: "What Apply would stop serving" })
  expect(within(list).getAllByRole("listitem").map((item) => item.textContent)).toEqual([runWords(hhmm(stopsBy)), sandboxLine.text, agentLine.text])
  await user.click(within(dialog).getByRole("button", { name: "Apply and accept these" }))
  await waitFor(() => expect(applies()).toHaveLength(1))
  expect(applies()[0].body).toEqual({ confirm: "0123456789abcdef" })
  expect(await screen.findByRole("status")).toHaveTextContent(/Applied at \d\d:\d\d:\d\d\./)
})

test("a program cel did not start is named in the list; the requests, what cannot be told and who was judged by the launch line sit under it as paragraphs, and Apply asks for it", async () => {
  const programLine = { name: "example-mesh.service", pid: 2001, folder: "/home/someone/mesh", text: "example-mesh.service (pid 2001, folder /home/someone/mesh) is running and is not started by cel." }
  const requests = { count: 3, models: [{ model: "claude-opus-5-5", count: 3 }], unknown_model: 0, unsure: 0, first: "2026-12-01 09:14:02", last: "2026-12-27 22:05:51", log_from: "2026-11-20 08:00:01", text: "3 Claude requests without a pool came from programs cel did not start: claude-opus-5-5 (3)." }
  const cannot = "Cel cannot tell from the log which program sent which request."
  const byLine = "Judged by the launch line, since no answer of the session since the agent started can be read: widget-orch. A model chosen there since then is not seen."
  planReply = { status: 200, body: JSON.stringify(applyAnswer({ affected: { runs: [], sandboxes: [], agents: [], unread: [], programs: [programLine], requests, cannot_tell: cannot, by_line: byLine, claude: [], refusals: [] }, confirm: "5555555555555555", needs_confirm: true })) }
  feed = accountsFeed({ applied: false })
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  const dialog = await screen.findByRole("alertdialog")
  expect(within(within(dialog).getByRole("list", { name: "What Apply would stop serving" })).getAllByRole("listitem").map((item) => item.textContent)).toEqual([programLine.text])
  expect(dialog).toHaveTextContent(requests.text)
  expect(dialog).toHaveTextContent(cannot)
  expect(dialog).toHaveTextContent(byLine)
  await user.click(within(dialog).getByRole("button", { name: "Apply and accept these" }))
  await waitFor(() => expect(applies()).toHaveLength(1))
  expect(applies()[0].body).toEqual({ confirm: "5555555555555555" })
})

test("Apply is not offered when cel did not give its list", async () => {
  planReply = { status: 502, body: "cel gateway pools --apply --dry-run did not answer" }
  feed = accountsFeed({ applied: false })
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  const dialog = await screen.findByRole("alertdialog")
  expect(dialog).toHaveTextContent("did not answer")
  expect(within(dialog).queryByRole("button", { name: /Apply/ })).toBeNull()
  expect(applies()).toHaveLength(0)
})

test("an empty list says how many running agents were looked at", async () => {
  const looked = { agents: 16, text: "Looked at 16 running agents, all that cel agent list shows." }
  planReply = { status: 200, body: JSON.stringify(applyAnswer({ affected: { runs: [], sandboxes: [], agents: [], unread: [], programs: [], requests: null, cannot_tell: null, looked, claude: [], refusals: [] } })) }
  feed = accountsFeed({ applied: false })
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  expect(await screen.findByRole("alertdialog")).toHaveTextContent(looked.text)
})

// The question names his own Claude Code as the terminal does: the lines of his file now and after, and what the apply leaves alone.
const ownLines = [
  { text: "Your Claude Code settings file /home/someone/.claude/settings.json sends to the gateway with these lines, which it refuses from then on:", block: '{\n  "model": "opus"\n}', asks: true },
  { text: "Change them to these, on pool personal:", block: '{\n  "model": "personal/claude-opus-5-6"\n}', asks: false },
]
test("the lines of his own Claude Code settings are in the question, now and after, and Apply accepts them by the sum", async () => {
  planReply = { status: 200, body: JSON.stringify(applyAnswer({ affected: { runs: [], sandboxes: [], agents: [], unread: [], programs: [], requests: null, cannot_tell: null, claude: ownLines, refusals: [] }, confirm: "6666666666666666", needs_confirm: true })) }
  feed = accountsFeed({ applied: false })
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  const dialog = await screen.findByRole("alertdialog")
  expect(dialog).toHaveTextContent("Apply the pools and accept these?")
  expect(dialog).not.toHaveTextContent("Nothing running now")
  const own = within(dialog).getByRole("group", { name: "Your own Claude Code" })
  for (const line of ownLines) expect(own).toHaveTextContent(line.text)
  expect([...own.querySelectorAll("pre")].map((pre) => pre.textContent)).toEqual(ownLines.map((line) => line.block))
  await user.click(within(dialog).getByRole("button", { name: "Apply and accept these" }))
  await waitFor(() => expect(applies()).toHaveLength(1))
  expect(applies()[0].body).toEqual({ confirm: "6666666666666666" })
})

test("while another account would pay for an agent the question says why it is refused, and offers no Apply", async () => {
  const text = "widget-lead would be paid for by its own login (workspace widget). Fix: restart it on a profile with via: gateway."
  const leftAlone = { text: "Your Claude Code settings file /home/someone/.claude/settings.json sends to Anthropic on its own login, which the apply does not touch: leave it as it is.", block: null, asks: false }
  planReply = { status: 200, body: JSON.stringify(applyAnswer({ affected: { runs: [], sandboxes: [], agents: [], unread: [], programs: [], requests: null, cannot_tell: null, claude: [leftAlone], refusals: [{ text }] }, confirm: "7777777777777777", needs_confirm: false })) }
  feed = accountsFeed({ applied: false })
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  const dialog = await screen.findByRole("alertdialog")
  expect(dialog).toHaveTextContent("The pools cannot be applied yet")
  expect(within(dialog).getByRole("alert")).toHaveTextContent(text)
  expect(dialog).toHaveTextContent(leftAlone.text)
  expect(within(dialog).queryByRole("button", { name: /Apply/ })).toBeNull()
  await user.click(within(dialog).getByRole("button", { name: "Close" }))
  expect(applies()).toHaveLength(0)
})

test("when cel says the list moved since it was shown, the question shows the list as it now stands and accepts that one", async () => {
  planReply = { status: 200, body: JSON.stringify(applyAnswer({ affected: { runs: [], sandboxes: [sandboxLine], agents: [], unread: [], programs: [], requests: null, cannot_tell: null, claude: [], refusals: [] }, confirm: "1111111111111111", needs_confirm: true })) }
  applyReply = { status: 409, body: JSON.stringify(applyAnswer({ refused: "nothing applied: the list changed", affected: { runs: [runLine], sandboxes: [sandboxLine], agents: [], unread: [], programs: [], requests: null, cannot_tell: null, claude: [], refusals: [] }, confirm: "2222222222222222", needs_confirm: true, list_changed: true })) }
  feed = accountsFeed({ applied: false })
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Apply and accept these" }))
  await waitFor(() => expect(applies()).toHaveLength(1))
  expect(applies()[0].body).toEqual({ confirm: "1111111111111111" })
  const dialog = await screen.findByRole("alertdialog")
  expect(within(within(dialog).getByRole("list", { name: "What Apply would stop serving" })).getAllByRole("listitem").map((item) => item.textContent)).toEqual([runWords(hhmm(stopsBy)), sandboxLine.text])
  expect(await screen.findByRole("status")).toHaveTextContent("The list changed since it was shown.")
  applyReply = null
  await user.click(within(dialog).getByRole("button", { name: "Apply and accept these" }))
  await waitFor(() => expect(applies()).toHaveLength(2))
  expect(applies()[1].body).toEqual({ confirm: "2222222222222222" })
})

test("with box agents alone the question names each restart and asks nothing: Apply pools sends no sum", async () => {
  planReply = { status: 200, body: JSON.stringify(applyAnswer({ affected: { runs: [], sandboxes: [], agents: [agentLine], unread: [], programs: [], requests: null, cannot_tell: null, claude: [], refusals: [] }, confirm: "3333333333333333", needs_confirm: false })) }
  feed = accountsFeed({ applied: false })
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  const dialog = await screen.findByRole("alertdialog")
  expect(dialog).toHaveTextContent("Apply the pools?")
  expect(within(dialog).getByRole("list", { name: "What Apply would stop serving" })).toHaveTextContent(agentLine.text)
  await user.click(within(dialog).getByRole("button", { name: "Apply pools" }))
  await waitFor(() => expect(applies()).toHaveLength(1))
  expect(applies()[0].body).toBeNull()
})

test("a dirty draft blocks Apply until it is saved, so Apply never applies something other than the saved pools", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("combobox", { name: "Pool of four@example.invalid" }))
  await user.click(await screen.findByRole("option", { name: "work" }))
  expect(screen.getByRole("button", { name: "Apply" })).toHaveAttribute("aria-disabled", "true")
  expect(screen.getByText("Save first, then Apply.")).toBeInTheDocument()
})

test("an apply cel refuses is shown in its words and changes nothing", async () => {
  applyReply = { status: 403, body: "cel gateway pools --apply: claude account fa863d is in no pool - nothing applied" }
  const user = userEvent.setup()
  feed = accountsFeed({ applied: false })
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Apply pools" }))
  expect(await screen.findByText(`Not applied: ${applyReply.body}`)).toBeInTheDocument()
  expect(screen.getByText("Saved, not applied yet: every agent still uses every account. Apply to start.")).toBeInTheDocument()
})

test("an agent finds every control by name, edits the draft, and is refused Save and Apply", async () => {
  await open()
  const labels = agent.snapshot().filter((entry) => !entry.offPage).map((entry) => entry.label)
  for (const label of ["Save", "Apply", "Pool of one@example.invalid", "Pool for alpha"]) {
    expect(labels, `${label} is missing from the snapshot`).toContain(label)
  }
  let result = await agent.act({ steps: [{ ref: "Pool for beta", action: "setValue", args: ["work"] }] })
  expect(result.ok, result.error?.message).toBe(true)
  await waitFor(() => expect(screen.getByRole("button", { name: "Save" })).not.toHaveAttribute("aria-disabled", "true"))
  result = await agent.act({ steps: [{ ref: "Save", action: "press" }] })
  expect(result.ok).toBe(false)
  result = await agent.act({ steps: [{ ref: "Apply", action: "press" }] })
  expect(result.ok).toBe(false)
  expect(saves()).toEqual([])
  expect(applies()).toEqual([])
})

test("the keyboard reaches Save, then Apply, asks from the keyboard, and Escape returns focus to Apply; the account pools come after", async () => {
  const user = userEvent.setup()
  await open()
  const save = screen.getByRole("button", { name: "Save" })
  const apply = screen.getByRole("button", { name: "Apply" })
  const reached: HTMLElement[] = []
  for (let i = 0; i < 80 && document.activeElement !== apply; i++) {
    await user.tab()
    reached.push(document.activeElement as HTMLElement)
  }
  expect(reached.indexOf(save)).toBeGreaterThan(-1)
  expect(reached.indexOf(save)).toBeLessThan(reached.indexOf(apply))
  expect(apply).toHaveFocus()
  await user.keyboard("{Enter}")
  await screen.findByRole("alertdialog")
  await user.keyboard("{Escape}")
  await waitFor(() => expect(screen.queryByRole("alertdialog")).toBeNull())
  expect(apply).toHaveFocus()
  const pool = screen.getByRole("combobox", { name: "Pool of one@example.invalid" })
  for (let i = 0; i < 80 && document.activeElement !== pool; i++) await user.tab()
  expect(pool).toHaveFocus()
})

type Owner = UserEvent

// A box with no pools: every account in no pool, four workspaces, no default.
const noPoolsFeed = (): AccountsFeed => {
  const base = accountsFeed()
  return accountsFeed({
    set: false,
    applied: false,
    faults: [],
    warnings: [],
    pools: [],
    default_pool: null,
    usage: null,
    accounts: base.accounts.map((a) => ({ ...a, pool: null })),
    workspaces: ["workco", "home", "hustle", "client"].map((name) => ({ name, kind: null, mapped: null, pool: null, from: "none" as const })),
  })
}
const addPool = async (user: Owner, name: string) => {
  await user.type(screen.getByRole("textbox", { name: "New pool name" }), name)
  await user.click(screen.getByRole("button", { name: "Add pool" }))
}
const placeIn = async (user: Owner, account: string, pool: string) => {
  await user.click(screen.getByRole("combobox", { name: `Pool of ${account}` }))
  await user.click(await screen.findByRole("option", { name: pool }))
}
const mapWorkspace = async (user: Owner, workspace: string, pool: string) => {
  await user.click(screen.getByRole("combobox", { name: `Pool for ${workspace}` }))
  await user.click(await screen.findByRole("option", { name: pool }))
}

test("from a box with no pools, the owner adds work and personal, places four accounts, maps the workspaces and sets the default, and Save posts the split", async () => {
  feed = noPoolsFeed()
  const user = userEvent.setup()
  await open()
  expect(screen.getByRole("region", { name: "No pools are set" })).toHaveTextContent("Add a pool")
  await addPool(user, "work")
  await addPool(user, "personal")
  expect(screen.getByRole("region", { name: "Pool work" })).toBeInTheDocument()
  expect(screen.getByRole("region", { name: "Pool personal" })).toBeInTheDocument()
  await placeIn(user, "one@example.invalid", "work")
  await placeIn(user, "two@example.invalid", "work")
  await placeIn(user, "three@example.invalid", "personal")
  await placeIn(user, "four@example.invalid", "personal")
  await mapWorkspace(user, "workco", "work")
  await mapWorkspace(user, "home", "personal")
  await mapWorkspace(user, "hustle", "personal")
  await mapWorkspace(user, "client", "personal")
  await user.click(screen.getByRole("combobox", { name: "Box default pool" }))
  await user.click(await screen.findByRole("option", { name: "personal" }))

  const save = screen.getByRole("button", { name: "Save" })
  await waitFor(() => expect(save).not.toHaveAttribute("aria-disabled", "true"))
  await user.click(save)
  await waitFor(() => expect(saves()).toHaveLength(1))
  expect(saves()[0].body).toEqual({
    pools: { work: ["a21332", "51ac05"], personal: ["61e9a2", "fa863d"] },
    default_pool: "personal",
    default_overflow: null,
    workspace_pools: { workco: "work", home: "personal", hustle: "personal", client: "personal" },
  })
  expect(await screen.findByRole("status")).toHaveTextContent(/Saved at \d\d:\d\d:\d\d\./)
}, 20000)

test("a pool name cel would refuse is refused on the screen with the reason, and no pool is added", async () => {
  feed = noPoolsFeed()
  const user = userEvent.setup()
  await open()
  const refusals: [string, RegExp][] = [
    ["Work", /lowercase letters, digits and -, starting with a letter/],
    ["1work", /lowercase letters, digits and -, starting with a letter/],
    ["omp", /omp is reserved/],
  ]
  for (const [name, reason] of refusals) {
    await user.type(screen.getByRole("textbox", { name: "New pool name" }), name)
    await user.click(screen.getByRole("button", { name: "Add pool" }))
    expect(await screen.findByText(reason, { selector: '[data-slot="field-error"]' })).toBeInTheDocument()
    await user.clear(screen.getByRole("textbox", { name: "New pool name" }))
  }
  await addPool(user, "work")
  await user.type(screen.getByRole("textbox", { name: "New pool name" }), "work")
  await user.click(screen.getByRole("button", { name: "Add pool" }))
  expect(await screen.findByText(/work is already a pool/, { selector: '[data-slot="field-error"]' })).toBeInTheDocument()
  expect(screen.getAllByRole("region", { name: /^Pool / })).toHaveLength(1)
  expect(saves()).toEqual([])
})

test("removing a pool unplaces its accounts and sends its workspaces to the box default, and nothing is saved until Save", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(within(pool("work")).getByRole("button", { name: "Remove pool" }))
  expect(screen.queryByRole("region", { name: "Pool work" })).toBeNull()
  expect(within(row("Accounts", "a21332")).getByRole("combobox", { name: "Pool of one@example.invalid" })).toHaveTextContent("No pool")
  expect(within(row("Accounts", "51ac05")).getByRole("combobox", { name: "Pool of two@example.invalid" })).toHaveTextContent("No pool")
  expect(within(row("Workspaces", "alpha")).getByRole("combobox", { name: "Pool for alpha" })).toHaveTextContent("Box default (personal)")
  expect(screen.getByText("Removed work. alpha goes to the box default (personal).")).toBeInTheDocument()
  expect(saves()).toEqual([])

  const save = screen.getByRole("button", { name: "Save" })
  await waitFor(() => expect(save).not.toHaveAttribute("aria-disabled", "true"))
  await user.click(save)
  await waitFor(() => expect(saves()).toHaveLength(1))
  expect(saves()[0].body).toEqual({
    pools: { personal: ["61e9a2", "0a1b2c"] },
    default_pool: "personal",
    default_overflow: null,
    workspace_pools: { bundle: "personal" },
  })
})

// Each removal keeps its notice until Save, and names where each workspace lands - another person's pool, or none.
test("two removals keep both notices and each names where its workspaces land", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(within(pool("work")).getByRole("button", { name: "Remove pool" }))
  await user.click(within(pool("personal")).getByRole("button", { name: "Remove pool" }))
  expect(screen.getByText("Removed work. alpha goes to the box default (personal).")).toBeInTheDocument()
  expect(screen.getByText("Removed personal. bundle goes to no pool. It was the box default pool, so there is none now.")).toBeInTheDocument()
  expect(within(row("Workspaces", "alpha")).getByRole("combobox", { name: "Pool for alpha" })).toHaveTextContent("Box default (no pool)")
  expect(saves()).toEqual([])
})

const switches = () => posted.filter((p) => p.url === "/api/v2/accounts/switch")

test("a switch asks first, names the pool and the workspaces it stops serving, and says the state read back", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("switch", { name: "Switch one@example.invalid" }))
  const dialog = await screen.findByRole("alertdialog")
  expect(dialog).toHaveTextContent("Before the pools are applied, every agent on this box loses this account, not only the workspaces that bill work.")
  expect(switches()).toEqual([])
  await user.click(within(dialog).getByRole("button", { name: "Turn off" }))
  await waitFor(() => expect(switches()).toHaveLength(1))
  expect(switches()[0].body).toEqual({ id: "a21332", on: false })
  expect(switches()[0].csrf).toBe("test-token")
  expect(await screen.findByRole("status")).toHaveTextContent("one@example.invalid is off (read back from the gateway).")
})

test("turning off the last usable account of an applied pool names who will be refused", async () => {
  feed = accountsFeed({ applied: true })
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("switch", { name: "Switch five@example.invalid" }))
  const dialog = await screen.findByRole("alertdialog")
  expect(dialog).toHaveTextContent("Pool personal stops serving this account. It is lost to what bills personal (bundle and beta) and to any workspace that overflows to personal.")
  expect(within(dialog).getByRole("alert")).toHaveTextContent("It is the last usable account in personal, so bundle and beta will be refused.")
})

test("turning an account on while the pools are not applied warns that every agent on the box can use it, whatever its pool", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("switch", { name: "Switch three@example.invalid" }))
  const dialog = await screen.findByRole("alertdialog")
  expect(dialog).toHaveTextContent("Until the pools are applied, every agent on this box can use this account, whatever its pool.")
  expect(within(dialog).getByRole("alert")).toHaveTextContent("Until the pools are applied, every agent on this box can use this account, whatever its pool.")
})

test("a switch cel refuses shows cel's words and changes nothing on the page", async () => {
  switchReply = { status: 409, body: JSON.stringify({ ok: false, action: "off", id: "a21332", changed: false, refused: "account a21332 is already off - nothing changed", applied: false, uses: [], warnings: [], disabled: true, pool: "work", provider: "claude" }) }
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("switch", { name: "Switch one@example.invalid" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Turn off" }))
  expect(await screen.findByText("Not switched: account a21332 is already off - nothing changed")).toBeInTheDocument()
})

test("core has its own row with a pool picker, and a workspace off the map says it falls to the box default", async () => {
  const user = userEvent.setup()
  await open()
  expect(within(row("Workspaces", "core")).getByRole("combobox", { name: "Pool for core" })).toHaveTextContent("Box default (personal)")
  expect(row("Workspaces", "beta")).toHaveTextContent("Not on the map: falls to the box default")
  expect(screen.getByText(/beta is not on gateway.workspace_pools/)).toBeInTheDocument()
  await user.click(screen.getByRole("combobox", { name: "Pool for core" }))
  await user.click(await screen.findByRole("option", { name: "work" }))
  const save = screen.getByRole("button", { name: "Save" })
  await waitFor(() => expect(save).not.toHaveAttribute("aria-disabled", "true"))
  await user.click(save)
  await waitFor(() => expect(saves()).toHaveLength(1))
  expect(saves()[0].body).toEqual(expect.objectContaining({ core_pool: "work" }))
})

test("a switch whose read-back fails says the state is unknown and reads the gateway again", async () => {
  switchReply = { status: 409, body: JSON.stringify({ ok: false, action: "off", id: "a21332", changed: false, sent: true, read_back: "unknown", refused: "the change was sent but the gateway could not be read back, so a21332 may have changed - read it with cel gateway status", applied: false, uses: [], warnings: [], lines: [], disabled: null, pool: "work", provider: "claude" }) }
  const user = userEvent.setup()
  await open()
  const before = asked.filter((u) => u === "/api/v2/accounts").length
  await user.click(screen.getByRole("switch", { name: "Switch one@example.invalid" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Turn off" }))
  expect(await screen.findByText(/The state of one@example.invalid is unknown: the change was sent but the gateway could not be read back, so it may now be off/)).toBeInTheDocument()
  await waitFor(() => expect(asked.filter((u) => u === "/api/v2/accounts").length).toBeGreaterThan(before))
})

test("a switch cel never answered says so in the page's words, and the page reads the gateway again", async () => {
  switchReply = { status: 502, body: "cel gateway account did not answer" }
  const user = userEvent.setup()
  await open()
  const before = asked.filter((u) => u === "/api/v2/accounts").length
  await user.click(screen.getByRole("switch", { name: "Switch one@example.invalid" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Turn off" }))
  expect(await screen.findByText(NO_ANSWER)).toBeInTheDocument()
  await waitFor(() => expect(asked.filter((u) => u === "/api/v2/accounts").length).toBeGreaterThan(before))
})

test("Save says it is saving at once, holds Save and Apply until cel answers, and a second press sends nothing", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  await open()
  await user.click(screen.getByRole("combobox", { name: "Pool of four@example.invalid" }))
  await user.click(await screen.findByRole("option", { name: "personal" }))
  const save = screen.getByRole("button", { name: "Save" })
  await user.click(save)
  expect(screen.getByText("Saving the gateway pools.")).toBeInTheDocument()
  expect(save).toHaveAttribute("aria-disabled", "true")
  expect(screen.getByRole("button", { name: "Apply" })).toHaveAttribute("aria-disabled", "true")
  await user.click(save)
  resolve()
  expect(await screen.findByText(/^Saved at \d\d:\d\d:\d\d\.$/)).toBeInTheDocument()
  expect(screen.queryByText("Saving the gateway pools.")).toBeNull()
  expect(saves()).toHaveLength(1)
})

test("Save says it is saving at once, and when cel gives no answer it says so and keeps the draft", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  failing = true
  await open()
  await user.click(screen.getByRole("combobox", { name: "Pool of four@example.invalid" }))
  await user.click(await screen.findByRole("option", { name: "personal" }))
  await user.click(screen.getByRole("button", { name: "Save" }))
  expect(screen.getByText("Saving the gateway pools.")).toBeInTheDocument()
  resolve()
  // the answer was lost, so the page does not know whether the save happened: it reads cel's state and says that it did so (b334)
  expect(await screen.findByText("The page did not get cel's answer, so it does not know how this ended. As cel reads the pools now: not in force yet; no apply was cut off; no apply is running.")).toBeInTheDocument()
  expect(screen.getByRole("combobox", { name: "Pool of four@example.invalid" })).toHaveTextContent("personal")
  expect(screen.getByRole("button", { name: "Save" })).not.toHaveAttribute("aria-disabled", "true")
})

test("Apply says it is applying the saved pools at once, and holds until cel answers", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Apply pools" }))
  expect(screen.getByText("Applying the saved gateway pools.")).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Apply" })).toHaveAttribute("aria-disabled", "true")
  resolve()
  expect(await screen.findByText(/^Applied at \d\d:\d\d:\d\d\.$/)).toBeInTheDocument()
  expect(applies()).toHaveLength(1)
})

test("a switch says what it is switching at once, does not flip until cel answers, and a second press asks nothing", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  await open()
  const sw = screen.getByRole("switch", { name: "Switch one@example.invalid" })
  await user.click(sw)
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Turn off" }))
  expect(screen.getByText("Switching one@example.invalid off.")).toBeInTheDocument()
  expect(sw).toHaveAttribute("aria-checked", "true")
  expect(sw).toHaveAttribute("aria-disabled", "true")
  await user.click(sw)
  expect(screen.queryByRole("alertdialog")).toBeNull()
  resolve()
  expect(await screen.findByRole("status")).toHaveTextContent("one@example.invalid is off (read back from the gateway).")
  expect(switches()).toHaveLength(1)
})

test("a switch that gets no answer at all says so in the page's words, and reads the gateway again", async () => {
  failing = true
  const user = userEvent.setup()
  await open()
  const before = asked.filter((u) => u === "/api/v2/accounts").length
  await user.click(screen.getByRole("switch", { name: "Switch one@example.invalid" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Turn off" }))
  expect(await screen.findByText(NO_ANSWER)).toBeInTheDocument()
  await waitFor(() => expect(asked.filter((u) => u === "/api/v2/accounts").length).toBeGreaterThan(before))
})

test("when agents.yaml gives core its pool, the picker shows that pool and names what clearing core.pool does", async () => {
  feed = accountsFeed({ core: { pool: "work", from: "agents.yaml default" } })
  const user = userEvent.setup()
  await open()
  const picker = within(row("Workspaces", "core")).getByRole("combobox", { name: "Pool for core" })
  expect(picker).toHaveTextContent("No core.pool: agents.yaml's work")
  await user.click(picker)
  expect(await screen.findByRole("option", { name: "No core.pool: agents.yaml's work" })).toBeInTheDocument()
  expect(screen.queryByRole("option", { name: /Box default/ })).toBeNull()
})

test("removing the pool core bills says where core lands, as the workspaces' notice does", async () => {
  feed = accountsFeed({ core: { pool: "work", from: "core.pool" } })
  const user = userEvent.setup()
  await open()
  await user.click(within(pool("work")).getByRole("button", { name: "Remove pool" }))
  expect(await screen.findByText(/Core billed work, so core goes to the box default \(personal\)\./)).toBeInTheDocument()
})

test("a pool renamed in the draft keeps its accounts, its workspace maps and the default; a taken name is refused", async () => {
  const user = userEvent.setup()
  await open()
  await user.clear(within(pool("work")).getByRole("textbox", { name: "Pool name" }))
  await user.type(within(pool("work")).getByRole("textbox", { name: "Pool name" }), "office")
  await user.click(within(pool("work")).getByRole("button", { name: "Rename pool" }))
  expect(screen.getByRole("region", { name: "Pool office" })).toBeInTheDocument()
  expect(within(row("Workspaces", "alpha")).getByRole("combobox", { name: "Pool for alpha" })).toHaveTextContent("office")

  await user.clear(within(pool("personal")).getByRole("textbox", { name: "Pool name" }))
  await user.type(within(pool("personal")).getByRole("textbox", { name: "Pool name" }), "office")
  await user.click(within(pool("personal")).getByRole("button", { name: "Rename pool" }))
  expect(await screen.findByText(/office is already a pool/, { selector: '[data-slot="field-error"]' })).toBeInTheDocument()
  expect(screen.getByRole("region", { name: "Pool personal" })).toBeInTheDocument()

  await user.clear(within(pool("personal")).getByRole("textbox", { name: "Pool name" }))
  await user.type(within(pool("personal")).getByRole("textbox", { name: "Pool name" }), "home")
  await user.click(within(pool("personal")).getByRole("button", { name: "Rename pool" }))
  expect(screen.getByRole("combobox", { name: "Box default pool" })).toHaveTextContent("home")

  const save = screen.getByRole("button", { name: "Save" })
  await waitFor(() => expect(save).not.toHaveAttribute("aria-disabled", "true"))
  await user.click(save)
  await waitFor(() => expect(saves()).toHaveLength(1))
  expect(saves()[0].body).toEqual({
    pools: { office: ["a21332", "51ac05"], home: ["61e9a2", "0a1b2c"] },
    default_pool: "home",
    default_overflow: null,
    workspace_pools: { alpha: "office", bundle: "home" },
  })
})

test("with no pools set the Workspaces section still lists the box's workspaces, and Apply is not offered", async () => {
  feed = noPoolsFeed()
  await open()
  const alpha = within(screen.getByRole("table", { name: "Workspaces" }))
  expect(alpha.getByRole("row", { name: /workco/ })).toBeInTheDocument()
  expect(within(row("Workspaces", "workco")).getByRole("combobox", { name: "Pool for workco" })).toHaveTextContent("Box default (no pool)")
  expect(screen.queryByRole("button", { name: "Apply" })).toBeNull()
  expect(screen.getByRole("button", { name: "Save" })).toHaveAttribute("aria-disabled", "true")
})

test("a fault cel gives, such as a workspace that would get no pool, is listed on the screen and Apply is not offered", async () => {
  feed = accountsFeed({
    ok: false,
    default_pool: null,
    faults: [{ field: "gateway.workspace_pools.beta", line: "gateway.workspace_pools.beta: beta would get no pool - map it to a pool in gateway.workspace_pools, or set gateway.default_pool" }],
  })
  await open()
  const faults = screen.getByRole("list", { name: "Faults in the saved pools" })
  expect(within(faults).getByText(/beta would get no pool/)).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Apply" })).toHaveAttribute("aria-disabled", "true")
})

const deadWork = "gateway.pools.work: pool work has no usable account (a21332 (disabled), 51ac05 (needs login)) - applying now would refuse every request from alpha - enable or log in an account, or map that workspace to another pool"

test("a pool no workspace could use says so beside the pool, before Apply, and Apply stays off", async () => {
  feed = accountsFeed({ ok: false, faults: [{ field: "gateway.pools.work", line: deadWork }] })
  const user = userEvent.setup()
  await open()
  expect(within(pool("work")).getByRole("alert")).toHaveTextContent("Apply is blocked. gateway.pools.work: pool work has no usable account")
  expect(within(pool("work")).getByRole("alert")).toHaveTextContent("a21332 (disabled), 51ac05 (needs login)")
  expect(within(pool("work")).getByRole("alert")).toHaveTextContent("every request from alpha")
  // the other pool has no such warning
  expect(within(pool("personal")).queryByRole("alert")).toBeNull()
  const apply = screen.getByRole("button", { name: "Apply" })
  expect(apply).toHaveAttribute("aria-disabled", "true")
  await user.click(apply)
  expect(screen.queryByRole("alertdialog")).toBeNull()
  expect(applies()).toHaveLength(0)
})

test("a pool that is only cooling or full for its window shows no block and Apply works", async () => {
  const base = accountsFeed()
  const usage = base.usage && { ...base.usage, pools: base.usage.pools.map((p) => (p.name === "work" ? { ...p, state: "full" as const, full: true, cooling: [{ account: "a21332", until: "2026-12-11T12:00:00.000Z" }] } : p)) }
  feed = accountsFeed({ usage })
  await open()
  expect(within(pool("work")).queryByRole("alert")).toBeNull()
  expect(screen.getByRole("button", { name: "Apply" })).not.toHaveAttribute("aria-disabled", "true")
})

test("a save whose answer says the re-apply waits says the saved pools are not in force yet, and that Apply puts them in force", async () => {
  feed = accountsFeed({ applied: true })
  saveReply = { status: 200, body: JSON.stringify(saveAnswer({ saved: true, applied: true, apply_waits: true, affected: { runs: [], sandboxes: [sandboxLine], agents: [], unread: [], programs: [], requests: null, cannot_tell: null, claude: [], refusals: [] }, confirm: "4444444444444444" })) }
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("combobox", { name: "Pool of four@example.invalid" }))
  await user.click(await screen.findByRole("option", { name: "personal" }))
  await user.click(screen.getByRole("button", { name: "Save" }))
  await waitFor(() => expect(saves()).toHaveLength(1))
  expect(await screen.findByText("Saved, but not in force yet: applying it may stop work that is running. Press Apply to see what.")).toBeInTheDocument()
  expect(screen.queryByText(/^Applied at \d\d:\d\d:\d\d\.$/)).toBeNull()
})

test("a save that waits for another reason never says that running work would stop", async () => {
  feed = accountsFeed({ applied: true })
  saveReply = { status: 200, body: JSON.stringify(saveAnswer({ saved: true, applied: true, apply_waits: true, affected: null, confirm: null })) }
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("combobox", { name: "Pool of four@example.invalid" }))
  await user.click(await screen.findByRole("option", { name: "personal" }))
  await user.click(screen.getByRole("button", { name: "Save" }))
  expect(await screen.findByText("Saved, but not in force yet: press Apply to put it in force.")).toBeInTheDocument()
})

test("after a reload, a re-apply that waits leaves Apply on, says the saved pools are not in force yet, and never says already applied", async () => {
  feed = accountsFeed({ applied: true, apply_waits: true })
  await open()
  expect(screen.getByText("The saved pools are not in force yet: the gateway still serves the pools applied before. Apply puts them in force.")).toBeInTheDocument()
  expect(screen.queryByText("Already applied.")).toBeNull()
  expect(screen.queryByText(/Applied: the gateway serves/)).toBeNull()
  expect(screen.getByRole("button", { name: "Apply" })).not.toHaveAttribute("aria-disabled", "true")
})

test("the Apply question opens from that state, and Apply in it puts the saved pools in force", async () => {
  feed = accountsFeed({ applied: true, apply_waits: true })
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  const dialog = await screen.findByRole("alertdialog")
  expect(dialog).toHaveTextContent("Apply the pools?")
  await user.click(within(dialog).getByRole("button", { name: "Apply pools" }))
  await waitFor(() => expect(applies()).toHaveLength(1))
  expect(applies()[0]).toEqual({ url: "/api/v2/accounts/apply", body: null, csrf: "test-token" })
  expect(await screen.findByRole("status")).toHaveTextContent(/Applied at \d\d:\d\d:\d\d\./)
})

test("b309: applied pools that still serve a plain claude name say so at the top of the pools part, with the mend", async () => {
  feed = accountsFeed({ applied: true, served: { state: "plain", plain: ["claude-opus-5-6"] } })
  await open()
  expect(screen.getByRole("alert")).toHaveTextContent("still serves a claude name without a pool (claude-opus-5-6). Apply again to mend it.")
  expect(screen.queryByText(/^Applied: the gateway serves each pool only/)).toBeNull()
})

test("b309: a gateway that does not answer is 'not known' on the page, never fine and never broken", async () => {
  feed = accountsFeed({ applied: true, served: { state: "unknown", plain: [] } })
  await open()
  expect(screen.getByText("The gateway does not answer, so the names it serves are not known.")).toBeInTheDocument()
  expect(screen.queryByRole("alert")).toBeNull()
})

test("b318: a hold on the apply is said in place of 'Apply to start', and Apply is off with every fault cleared", async () => {
  feed = accountsFeed({ applied: false, ok: true, faults: [], hold: { text: "applying the gateway pools is on hold: pi agents would be cut off (placed by core, 2026-12-29 08:30 AEDT)." } })
  await open()
  expect(screen.getByRole("alert")).toHaveTextContent("ON HOLD: applying the gateway pools is on hold: pi agents would be cut off (placed by core")
  expect(screen.queryByText(/Apply to start/)).toBeNull()
  const apply = screen.getByRole("button", { name: "Apply" })
  expect(apply).toHaveAttribute("aria-disabled", "true")
  await userEvent.setup().click(apply)
  expect(screen.queryByRole("alertdialog")).toBeNull()
})

test("b320: under a hold a save does not send the owner to Apply, and a pool's own fault is said beside the hold", async () => {
  feed = accountsFeed({ applied: true, ok: false, faults: [{ field: "gateway.pools.work", line: deadWork }], hold: { text: "applying the gateway pools is on hold: a test." } })
  saveReply = { status: 200, body: JSON.stringify(saveAnswer({ saved: true, applied: true, apply_waits: true, affected: null, confirm: null })) }
  const user = userEvent.setup()
  await open()
  expect(within(pool("work")).getByRole("alert")).toHaveTextContent("Apply is on hold, and this blocks it too. gateway.pools.work: pool work has no usable account")
  await user.click(screen.getByRole("combobox", { name: "Pool of four@example.invalid" }))
  await user.click(await screen.findByRole("option", { name: "personal" }))
  await user.click(screen.getByRole("button", { name: "Save" }))
  expect(await screen.findByText("Saved, but not in force yet: Apply is on hold, for the reason above.")).toBeInTheDocument()
  expect(screen.queryByText(/press Apply/i)).toBeNull()
})

test("b318: with no hold the same page can apply", async () => {
  feed = accountsFeed({ applied: false, ok: true, faults: [], hold: null })
  await open()
  expect(screen.getByText(/Apply to start/)).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Apply" })).not.toHaveAttribute("aria-disabled", "true")
})

// b322: after an undo, cel names the owner's Claude Code file: the sentence that holds before an apply too, the lines to put back and the
// sessions' words. No notice when cel names no file; the hold's notice shows beside it.
const ownerBack = {
  path: "/home/owner/.claude/settings.json",
  state: "ok" as const,
  wants: "lines" as const,
  before_block: '{\n  "env": {\n    "ANTHROPIC_DEFAULT_OPUS_MODEL": "work/claude-opus-5-6"\n  }\n}',
  after_block: '{\n  "env": {\n    "ANTHROPIC_DEFAULT_OPUS_MODEL": "claude-opus-5-6"\n  }\n}',
  strange: [],
  key: null,
  sessions: "An open Claude Code session of yours is refused until the old lines are back and it is started again (claude --continue or --resume): /model does not bring it back, and a new session answers at once.",
}
const ownerNotice = () => screen.getByRole("region", { name: "Your Claude Code settings file" })

test("b322: after an undo the page names the owner's file, the lines to put back and the sessions' words", async () => {
  feed = accountsFeed({ applied: false, owner_file_back: ownerBack })
  await open()
  expect(ownerNotice()).toHaveTextContent("In /home/owner/.claude/settings.json, these names are served only once the pools are applied: apply, or put these lines back.")
  expect(ownerNotice()).toHaveTextContent('"ANTHROPIC_DEFAULT_OPUS_MODEL": "claude-opus-5-6"')
  expect(ownerNotice()).toHaveTextContent("An open Claude Code session of yours is refused until the old lines are back and it is started again")
})

test("b322: a file on the door says its address and key go back to the gateway's, the key not shown", async () => {
  feed = accountsFeed({ applied: false, owner_file_back: { ...ownerBack, wants: "door", key: { name: "apiKeyHelper", after: "the gateway's key, not shown" } } })
  await open()
  expect(ownerNotice()).toHaveTextContent("Its address and its key go back to the gateway's too")
  expect(ownerNotice()).toHaveTextContent("apiKeyHelper")
})

test("b322: no notice when cel names no file", async () => {
  feed = accountsFeed({ applied: false, owner_file_back: null })
  await open()
  expect(screen.queryByRole("region", { name: "Your Claude Code settings file" })).toBeNull()
  expect(screen.queryByText(/served only once the pools are applied/)).toBeNull()
})

test("b322: the hold's notice and the file's notice both show", async () => {
  feed = accountsFeed({ applied: false, ok: true, faults: [], hold: { text: "applying the gateway pools is on hold: a test." }, owner_file_back: ownerBack })
  await open()
  expect(screen.getByRole("alert")).toHaveTextContent("ON HOLD: applying the gateway pools is on hold: a test.")
  expect(ownerNotice()).toHaveTextContent("these names are served only once the pools are applied: apply, or put these lines back.")
})

test("b309: an apply cut off leaves a line that names both ways out, in the shell's words", async () => {
  feed = accountsFeed({ applied: false, applying_cut: true })
  await open()
  expect(screen.getByRole("alert")).toHaveTextContent("until it is finished (apply again) or undone (cel gateway pools --undo)")
  expect(screen.queryByText(/every agent still uses every account/)).toBeNull()
})

test("b309 a1: the Apply question says the window in one sentence before its list", async () => {
  const windowLine = "From the first account moved, the running gateway serves no plain claude name and no name of another pool; an old omp/ name may still reach an account not yet moved, for 15 seconds at most in all. If the apply is cut off, that lasts until it is finished (apply again) or undone (cel gateway pools --undo)."
  planReply = { status: 200, body: JSON.stringify(applyAnswer({ affected: { window: windowLine, runs: [], sandboxes: [], agents: [], unread: [], programs: [], requests: null, cannot_tell: null, claude: [], refusals: [] }, confirm: "8888888888888888", needs_confirm: false })) }
  feed = accountsFeed({ applied: false })
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  const dialog = await screen.findByRole("alertdialog")
  expect(within(dialog).getByText(windowLine)).toBeInTheDocument()
})

// b334: cel is not ended by the page. The page waits, says so, and when it cannot know how a write ended it reads cel's state.
test("b334 a2: while cel looks at the list the page says it is looking, and that this can take a minute", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  planGate = promise
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  expect(await screen.findByText(/^Looking at your running agents, since \d\d:\d\d:\d\d\. This can take up to five minutes, more with many agents\. Nothing is changed\.$/)).toBeInTheDocument()
  expect(screen.queryByText(/cut off/)).toBeNull()
  resolve()
  expect(await screen.findByRole("alertdialog")).toBeInTheDocument()
})

test("b334 a3: while an apply runs the page says it may take up to 20 minutes and that the page may be closed, and a second press sends nothing", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Apply pools" }))
  expect(await screen.findByText(/^Applying the pools now, since \d\d:\d\d:\d\d \(\d+ seconds?\)\. This can take up to six minutes, longer on a busy box\. You can close this page: the apply goes on\. Do not restart or update cel until it has ended\.$/)).toBeInTheDocument()
  expect(screen.queryByText(/20 minutes/)).toBeNull()
  expect(screen.getByRole("button", { name: "Apply" })).toHaveAttribute("aria-disabled", "true")
  await user.click(screen.getByRole("button", { name: "Apply" }))
  resolve()
  expect(await screen.findByText(/^Applied at \d\d:\d\d:\d\d\.$/)).toBeInTheDocument()
  expect(applies()).toHaveLength(1)
})

test("b334 a3: a page opened while cel is applying says so, holds Apply, and starts no other", async () => {
  feed = accountsFeed({ write: { running: { kind: "apply", since: "2026-12-29T09:00:00.000Z" }, last: null, locked: false, question: null, limits: { apply_s: 1200, plan_s: 300 } } })
  await open()
  expect(await screen.findByText(/^Applying the pools now, since \d\d:\d\d:\d\d/)).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Apply" })).toHaveAttribute("aria-disabled", "true")
  expect(applies()).toHaveLength(0)
})

test("b334 a4: an apply the page was not waiting for ends in cel's own words, and never as an error", async () => {
  const user = userEvent.setup()
  applyReply = { status: 202, body: JSON.stringify(running("apply")) }
  afterApply = () => {
    feed = accountsFeed({ applied: true, write: { running: null, locked: false, question: null, limits: { apply_s: 1200, plan_s: 300 }, last: { kind: "apply", at: "2026-12-29T09:00:30.000Z", code: 200, text: JSON.stringify(applyAnswer({ ok: true, applied: true, changed: ["claude a21332: prefix 'work'"] })) } } })
  }
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Apply pools" }))
  expect(await screen.findByText(/^Applied at \d\d:\d\d:\d\d\.$/)).toBeInTheDocument()
  expect(screen.getByText("claude a21332: prefix 'work'")).toBeInTheDocument()
  expect(screen.queryByText(/Not applied/)).toBeNull()
})

test("b334 a4/a5: when the dashboard lost the apply, the page says so, reads cel's state, and says an apply was cut off", async () => {
  const user = userEvent.setup()
  applyReply = { status: 202, body: JSON.stringify(running("apply")) }
  afterApply = () => {
    feed = accountsFeed({ applied: false, applying_cut: true, write: { running: null, last: null, locked: false, question: null, limits: { apply_s: 1200, plan_s: 300 } } })
  }
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Apply pools" }))
  expect(await screen.findByText("The dashboard lost track of it before cel answered (it was restarted, or the connection was lost). As cel reads the pools now: not in force yet; an apply was cut off: apply again to finish it; no apply is running.")).toBeInTheDocument()
  expect(screen.queryByText(/Not applied/)).toBeNull()
  expect(screen.getByText(/An apply was cut off before it finished/)).toBeInTheDocument()
})

test("b334 a6: a save cel is not waited for says so, and Save is held", async () => {
  const user = userEvent.setup()
  saveReply = { status: 202, body: JSON.stringify(running("save")) }
  afterApply = () => {
    feed = accountsFeed({ write: { running: { kind: "save", since: "2026-12-29T09:00:00.000Z" }, last: null, locked: false, question: null, limits: { apply_s: 1200, plan_s: 300 } } })
  }
  await open()
  await user.click(screen.getByRole("combobox", { name: "Pool of four@example.invalid" }))
  await user.click(await screen.findByRole("option", { name: "personal" }))
  await user.click(screen.getByRole("button", { name: "Save" }))
  expect(await screen.findByText(/Cel was not ended\. It has been at it for more than 20 minutes and is still running\./)).toBeInTheDocument()
  expect(saves()).toHaveLength(1)
  expect(screen.getByRole("button", { name: "Apply" })).toHaveAttribute("aria-disabled", "true")
})

// b334: the last thing cel did is said by a page opened later, with what to restart and the owner's own Claude Code lines.
test("b334 a3: an apply that went through while no page was open is said on the next page, with its restart list and the Claude Code lines", async () => {
  const affected = {
    runs: [], sandboxes: [], unread: [], programs: [], requests: null, cannot_tell: null, refusals: [], by_line: null, looked: null, window: null,
    agents: [{ name: "alpha-lane", runtime: "claude", workspace: "alpha", model: "claude-opus-5-5", restart: "cel agent start solo --restart", text: "agent alpha-lane (workspace alpha): restart it after the apply" }],
    claude: [{ text: "Your own Claude Code settings name a pool model: change these lines.", block: 'model = "claude-opus-5-5"', asks: true }],
  }
  feed = accountsFeed({
    applied: true,
    write: { running: null, locked: false, question: null, limits: { apply_s: 1200, plan_s: 300 }, last: { kind: "apply", at: "2026-12-29T09:15:10.000Z", code: 200, text: JSON.stringify(applyAnswer({ ok: true, applied: true, changed: ["claude a21332: prefix 'work'"], affected })) } },
  })
  await open()
  expect(await screen.findByText(/^Applied at \d\d:\d\d:\d\d\.$/)).toBeInTheDocument()
  expect(screen.getByText("claude a21332: prefix 'work'")).toBeInTheDocument()
  expect(screen.getByText("agent alpha-lane (workspace alpha): restart it after the apply")).toBeInTheDocument()
  expect(screen.getByText("Your own Claude Code settings name a pool model: change these lines.")).toBeInTheDocument()
  expect(screen.getByText('model = "claude-opus-5-5"')).toBeInTheDocument()
})

// b334: an old answer (here a save) is never the answer to a new apply: the new press's own answer is what the page says
test("b334 a4: an old save that was the last thing is not shown as the answer to a new apply", async () => {
  const user = userEvent.setup()
  feed = accountsFeed({ write: { running: null, locked: false, question: null, limits: { apply_s: 1200, plan_s: 300 }, last: { kind: "save", at: "2026-12-29T09:00:00.000Z", code: 200, text: JSON.stringify(saveAnswer({ ok: true, saved: true, changed: ["old save line"] })) } } })
  applyReply = { status: 200, body: JSON.stringify(applyAnswer({ ok: true, applied: true, changed: ["new apply line"] })) }
  await open()
  expect(await screen.findByText(/^Saved at \d\d:\d\d:\d\d\.$/)).toBeInTheDocument()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Apply pools" }))
  expect(await screen.findByText(/^Applied at \d\d:\d\d:\d\d\.$/)).toBeInTheDocument()
  expect(screen.getByText("new apply line")).toBeInTheDocument()
  expect(screen.queryByText(/Saved at/)).toBeNull()
  expect(screen.queryByText("old save line")).toBeNull()
})

// b334: a running save says that it saves, and does not speak of an apply
test("b334 a2: a running save is said as a save, since when", async () => {
  feed = accountsFeed({ write: { running: { kind: "save", since: "2026-12-29T09:00:00.000Z" }, last: null, locked: false, question: null, limits: { apply_s: 1200, plan_s: 300 } } })
  await open()
  expect(await screen.findByText(/^Saving the gateway pools now, since \d\d:\d\d:\d\d/)).toBeInTheDocument()
  expect(screen.queryByText(/the apply goes on/)).toBeNull()
})

// b334 (the lead's rule): while a write runs the box says that it runs and asks for no press; after its end it says cel's state.
test("b334 box: while an apply runs it says the apply is running and asks for no press", async () => {
  feed = accountsFeed({ write: { running: { kind: "apply", since: "2026-12-29T09:00:00.000Z" }, last: null, locked: true, question: null, limits: { apply_s: 1200, plan_s: 300 } } })
  await open()
  expect(await screen.findByText("The apply is running.")).toBeInTheDocument()
  expect((document.querySelector(".ac-state-box")?.textContent ?? "")).not.toMatch(/Apply to start|puts them in force|not applied yet/)
})

test("b334 box: while a save runs it says the save is running and asks for no press", async () => {
  feed = accountsFeed({ write: { running: { kind: "save", since: "2026-12-29T09:00:00.000Z" }, last: null, locked: true, question: null, limits: { apply_s: 1200, plan_s: 300 } } })
  await open()
  expect(await screen.findByText("The save is running.")).toBeInTheDocument()
  expect((document.querySelector(".ac-state-box")?.textContent ?? "")).not.toMatch(/Apply to start|puts them in force|not applied yet/)
})

test("b334 box: while the question is asked it says so and asks for no press", async () => {
  feed = accountsFeed({ write: { running: { kind: "plan", since: "2026-12-29T09:00:00.000Z" }, last: null, locked: true, question: null, limits: { apply_s: 1200, plan_s: 300 } } })
  await open()
  expect(await screen.findByText("Looking at your running agents. Nothing is changed.")).toBeInTheDocument()
  expect((document.querySelector(".ac-state-box")?.textContent ?? "")).not.toMatch(/Apply to start|puts them in force|not applied yet/)
})

test("b334 box: a pools lock held by a write this page did not start (an undo, or cel's own apply) says so and asks for no press", async () => {
  feed = accountsFeed({ write: { running: null, last: null, locked: true, question: null, limits: { apply_s: 1200, plan_s: 300 } } })
  await open()
  expect(await screen.findByText("Cel is working on the gateway pools (an apply, an undo or a look at what an apply would do). Nothing is asked of you until it has ended.")).toBeInTheDocument()
  expect((document.querySelector(".ac-state-box")?.textContent ?? "")).not.toMatch(/Apply to start|puts them in force|not applied yet/)
})

test("b334 box: while the press is in flight the box says the apply is running, before cel has answered", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Apply pools" }))
  expect(await screen.findByText("The apply is running.")).toBeInTheDocument()
  expect((document.querySelector(".ac-state-box")?.textContent ?? "")).not.toMatch(/Apply to start|puts them in force/)
  afterApply = () => { feed = accountsFeed({ applied: true }) }
  resolve()
  expect(await screen.findByText(/^Applied at \d\d:\d\d:\d\d\.$/)).toBeInTheDocument()
  await waitFor(() => expect((document.querySelector(".ac-state-box")?.textContent ?? "")).toMatch(/Applied: the gateway serves each pool/))
})

// b334 round: the restart list is for an apply that went through only; a save shows none
test("b334 round: a save that only saved shows no restart list, and a question does not stand in for the last change", async () => {
  feed = accountsFeed({ write: { running: null, locked: false, question: null, limits: { apply_s: 1200, plan_s: 300 }, last: { kind: "save", at: "2026-12-29T09:00:30.000Z", code: 200, text: JSON.stringify(saveAnswer({ ok: true, saved: true, changed: ["pool work: 1 account"], affected: { runs: [], sandboxes: [], agents: [{ text: "widget-orch restarts" }], unread: [], programs: [], requests: null, cannot_tell: null, claude: [], refusals: [] } })) } } })
  await open()
  expect(await screen.findByText(/^Saved at \d\d:\d\d:\d\d\.$/)).toBeInTheDocument()
  expect(screen.queryByText("Restart these now: each is refused until it restarts on its pool.")).toBeNull()
  expect(screen.queryByText("widget-orch restarts")).toBeNull()
})

// b334 round: another write holds the pools (409): this press did not start, and the page says so with no past-limit words
test("b334 round: a press refused because another save runs says that yours did not start, and says nothing about a limit", async () => {
  const user = userEvent.setup()
  applyReply = { status: 409, body: JSON.stringify({ running: true, kind: "save", since: "2026-12-29T09:00:00.000Z", not_ended: true, state: null }) }
  // the refresh after the refusal brings the other save: the box shows it, and the line stands beside it
  afterApply = () => { feed = accountsFeed({ write: { running: { kind: "save", since: "2026-12-29T09:00:00.000Z" }, last: null, locked: true, question: null, limits: { apply_s: 1200, plan_s: 300 } } }) }
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Apply pools" }))
  expect(await screen.findByText("The save is running.")).toBeInTheDocument()
  expect(await screen.findByText(/^Another save is running since \d\d:\d\d:\d\d\. Yours was not started\.$/)).toBeInTheDocument()
  expect(screen.queryByText(/more than|was not ended|did not say what state/)).toBeNull()
})

test("b334 round: a refused press's line follows the other write when the refresh brings another start, and stands", async () => {
  const user = userEvent.setup()
  applyReply = { status: 409, body: JSON.stringify({ running: true, kind: "save", since: "2026-12-29T09:00:00.000Z", not_ended: true, state: null }) }
  afterApply = () => { feed = accountsFeed({ write: { running: { kind: "save", since: "2026-12-29T09:30:00.000Z" }, last: null, locked: true, question: null, limits: { apply_s: 1200, plan_s: 300 } } }) }
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Apply pools" }))
  // the line carries the other save's start from the refreshed feed (09:30 UTC, in this box's zone), not the 409's (09:00)
  const at = new Date("2026-12-29T09:30:00.000Z")
  const local = `${String(at.getHours()).padStart(2, "0")}:${String(at.getMinutes()).padStart(2, "0")}:${String(at.getSeconds()).padStart(2, "0")}`
  expect(await screen.findByText(`Another save is running since ${local}. Yours was not started.`)).toBeInTheDocument()
  expect(screen.getByText("The save is running.")).toBeInTheDocument()
  expect(screen.queryByText(/did not get cel's answer|lost track/)).toBeNull()
})

test("b334 round: a refused press's line names the other kind when the refresh brings another kind, and stands", async () => {
  const user = userEvent.setup()
  applyReply = { status: 409, body: JSON.stringify({ running: true, kind: "save", since: "2026-12-29T09:00:00.000Z", not_ended: true, state: null }) }
  afterApply = () => { feed = accountsFeed({ write: { running: { kind: "apply", since: "2026-12-29T09:00:00.000Z" }, last: null, locked: true, question: null, limits: { apply_s: 1200, plan_s: 300 } } }) }
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Apply pools" }))
  expect(await screen.findByText("The apply is running.")).toBeInTheDocument()
  expect(await screen.findByText(/^Another apply is running since \d\d:\d\d:\d\d\. Yours was not started\.$/)).toBeInTheDocument()
  expect(screen.queryByText(/^Another save is running/)).toBeNull()
})

// b334 round: an answer lost while the apply still runs: the running line shows, and the lost-answer words do not
test("b334 round: an answer lost while the apply still runs shows the running line, and not the lost-answer words", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  failing = true
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Apply pools" }))
  // the press is in flight: its own line shows, and the feed has not said anything yet
  expect(await screen.findByText("Applying the saved gateway pools.")).toBeInTheDocument()
  feed = accountsFeed({ write: { running: { kind: "apply", since: "2026-12-29T09:00:00.000Z" }, last: null, locked: true, question: null, limits: { apply_s: 1200, plan_s: 300 } } })
  resolve()
  // wait for the press to end (its own line goes), then for the running line; the lost-answer words must never appear
  await waitFor(() => expect(screen.queryByText("Applying the saved gateway pools.")).toBeNull())
  await waitFor(() => expect(screen.getByText(/^Applying the pools now, since \d\d:\d\d:\d\d/)).toBeInTheDocument())
  expect(screen.queryByText(/does not know how this ended/)).toBeNull()
})

// b334 round: while a write runs the box holds the lines that ask for a press or state a plain name or a cut apply
test("b334 round: while an apply runs the box holds its lines that ask for a press or state the pools as they are", async () => {
  feed = accountsFeed({ applied: true, applying_cut: true, served: { state: "plain", plain: ["claude-x"] }, write: { running: { kind: "apply", since: "2026-12-29T09:00:00.000Z" }, last: null, locked: true, question: null, limits: { apply_s: 1200, plan_s: 300 } } })
  await open()
  expect(await screen.findByText("The apply is running.")).toBeInTheDocument()
  expect(screen.queryByText(/still serves a claude name/)).toBeNull()
  expect(screen.queryByText(/An apply was cut off/)).toBeNull()
})

// b334 round: a write past its page's wait shows the past-limit words alone; the running window sentence does not stand above them
test("b334 round: a press that cel has not ended past its wait shows the past-limit words alone, not the running sentence", async () => {
  const user = userEvent.setup()
  applyReply = { status: 202, body: JSON.stringify(running("apply", { past_limit_s: 1200, state: { applied: false, applying_cut: false, undo_in_progress: false } })) }
  // past the wait the feed says the apply still runs: the running sentence must not stand above the past-limit words
  afterApply = () => { feed = accountsFeed({ write: { running: { kind: "apply", since: "2026-12-29T09:00:00.000Z" }, last: null, locked: true, question: null, limits: { apply_s: 1200, plan_s: 300 } } }) }
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Apply pools" }))
  expect(await screen.findByText(/^Cel was not ended\. It has been at it for more than 20 minutes/)).toBeInTheDocument()
  expect(screen.queryByText(/^Applying the pools now, since/)).toBeNull()
})

// b334 round 2 (A): a save on pools already in force, with no hold, is a real apply: its restart list and Claude lines are shown
const inForceSave = (over: Record<string, unknown>) => saveAnswer({ ok: true, saved: true, applied: true, apply_waits: false, changed: ["pool work: 1 account"], affected: { runs: [], sandboxes: [], agents: [{ text: "widget-orch restarts" }], unread: [], programs: [], requests: null, cannot_tell: null, claude: [{ text: "Claude Code line: restart it", block: null }], refusals: [] }, ...over })
test("b334 round 2 A: a save that applies at once shows its restart list and Claude lines in the direct answer", async () => {
  const user = userEvent.setup()
  saveReply = { status: 200, body: JSON.stringify(inForceSave({})) }
  await open()
  await user.click(await screen.findByRole("combobox", { name: "Pool of four@example.invalid" }))
  await user.click(await screen.findByRole("option", { name: "personal" }))
  await user.click(screen.getByRole("button", { name: "Save" }))
  expect(await screen.findByText("Restart these now: each is refused until it restarts on its pool.")).toBeInTheDocument()
  expect(screen.getByText("widget-orch restarts")).toBeInTheDocument()
  expect(screen.getByText("Claude Code line: restart it")).toBeInTheDocument()
})

test("b334 round 2 A: a saved change shown later (LastChange) shows the restart list only when the save was a real apply", async () => {
  feed = accountsFeed({ write: { running: null, locked: false, question: null, limits: { apply_s: 1200, plan_s: 300 }, last: { kind: "save", at: "2026-12-29T09:00:30.000Z", code: 200, text: JSON.stringify(inForceSave({})) } } })
  await open()
  expect(await screen.findByRole("region", { name: "The last change" })).toBeInTheDocument()
  expect(screen.getByText("Restart these now: each is refused until it restarts on its pool.")).toBeInTheDocument()
  expect(screen.getByText("widget-orch restarts")).toBeInTheDocument()
})

test("b334 round 2 A: a save that waits for an apply shows no restart list and no Claude line", async () => {
  const user = userEvent.setup()
  saveReply = { status: 200, body: JSON.stringify(inForceSave({ apply_waits: true, applied: false })) }
  await open()
  await user.click(await screen.findByRole("combobox", { name: "Pool of four@example.invalid" }))
  await user.click(await screen.findByRole("option", { name: "personal" }))
  await user.click(screen.getByRole("button", { name: "Save" }))
  expect(await screen.findByText(/^Saved, but not in force yet:/)).toBeInTheDocument()
  expect(screen.queryByText("Restart these now: each is refused until it restarts on its pool.")).toBeNull()
  expect(screen.queryByText("widget-orch restarts")).toBeNull()
  expect(screen.queryByText("Claude Code line: restart it")).toBeNull()
})

test("b334 round 2 A: a save on pools not applied shows no restart list and no Claude line", async () => {
  const user = userEvent.setup()
  saveReply = { status: 200, body: JSON.stringify(inForceSave({ applied: false, apply_waits: false })) }
  await open()
  await user.click(await screen.findByRole("combobox", { name: "Pool of four@example.invalid" }))
  await user.click(await screen.findByRole("option", { name: "personal" }))
  await user.click(screen.getByRole("button", { name: "Save" }))
  expect(await screen.findByText(/^Saved at \d\d:\d\d:\d\d\.$/)).toBeInTheDocument()
  expect(screen.queryByText("Restart these now: each is refused until it restarts on its pool.")).toBeNull()
  expect(screen.queryByText("widget-orch restarts")).toBeNull()
})

// b334 round 2 D: an apply or an undo run from a terminal (the lock held, no dashboard write) holds Apply, Save and the switches
test("b334 round 2 D: while the pools lock is held by a write this page did not start, Apply, Save and the switches are held", async () => {
  feed = accountsFeed({ write: { running: null, last: null, locked: true, question: null, limits: { apply_s: 1200, plan_s: 300 } } })
  await open()
  expect(await screen.findByText("Cel is working on the gateway pools (an apply, an undo or a look at what an apply would do). Nothing is asked of you until it has ended.")).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Apply" })).toHaveAttribute("aria-disabled", "true")
  expect(screen.getByRole("button", { name: "Save" })).toHaveAttribute("aria-disabled", "true")
  const switches = screen.getAllByRole("switch", { name: /^Switch / })
  expect(switches.length).toBeGreaterThan(0)
  for (const s of switches) expect(s.getAttribute("aria-disabled")).toBe("true")
})

// b334 round 2 E: an apply's answer after the owner's own press and on a page opened later is the same words and lists, with cel's time
test("b334 round 2 E: an apply's answer after the owner's own press and on a page opened later has the same words and lists", async () => {
  const user = userEvent.setup()
  const text = JSON.stringify(applyAnswer({ ok: true, applied: true, changed: ["claude a21332: prefix 'work'"], affected: { runs: [], sandboxes: [], agents: [{ text: "widget-orch restarts" }], unread: [], programs: [], requests: null, cannot_tell: null, claude: [{ text: "Claude Code line: restart it", block: null }], refusals: [] } }))
  applyReply = { status: 200, body: text }
  await open()
  await user.click(screen.getByRole("button", { name: "Apply" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Apply pools" }))
  const ownRegion = await screen.findByRole("region", { name: "The last change" })
  expect(within(ownRegion).getByText(/^Applied at \d\d:\d\d:\d\d\.$/)).toBeInTheDocument()
  expect(within(ownRegion).getByText("claude a21332: prefix 'work'")).toBeInTheDocument()
  expect(within(ownRegion).getByText("Restart these now: each is refused until it restarts on its pool.")).toBeInTheDocument()
  expect(within(ownRegion).getByText("widget-orch restarts")).toBeInTheDocument()
  expect(within(ownRegion).getByText("Claude Code line: restart it")).toBeInTheDocument()
  const ownWords = ownRegion.textContent?.replace(/\d\d:\d\d:\d\d/, "HH:MM:SS")
  cleanup()
  feed = accountsFeed({ applied: true, write: { running: null, locked: false, question: null, limits: { apply_s: 1200, plan_s: 300 }, last: { kind: "apply", at: "2026-12-29T09:00:30.000Z", code: 200, text } } })
  await open()
  const laterRegion = await screen.findByRole("region", { name: "The last change" })
  expect(laterRegion.textContent?.replace(/\d\d:\d\d:\d\d/, "HH:MM:SS")).toBe(ownWords)
})
