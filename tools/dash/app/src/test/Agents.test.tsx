import { render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { beforeEach, expect, test, vi } from "vitest"
import type { Home } from "../api"
import { App } from "../App"
import { backlogFeed, decisionsFeed, home, shellFeed } from "./fixture"
import { doingOf, plainLine, recentLines } from "../screens/Agents"


// the lead and the box's core sit beside the fixture's product agents here: the shared fixture keeps them out, since
// the other screens read the same roster and count it
const LEAD_AND_CORE: Home["agents"] = [
  { name: "widget-lead", ws: "alpha", product: "widget", role: "lead", status: "idle", runtime: "omp", backend: "rex", model: null, since: null, unread: 0, class: "product", host: "box", rex_window: "window:01a2-lead", rex_host: "widget", memory_mb: 343, pool: "personal", pool_applied: false },
  { name: "core", ws: "box", product: null, role: "core", status: "idle", runtime: "pi", backend: "rex", model: null, since: null, unread: 0, class: "core", host: "box", rex_window: "window:01a2-core", memory_mb: 694, pool: null, pool_applied: false },
]
const withLeadAndCore = (): Home => ({ ...home(), agents: [...home().agents, ...LEAD_AND_CORE] })

let feed: Home = withLeadAndCore()

let tail: unknown = { events: [] }
let actAnswer: Response | null = null
const posts: { url: string; body: Record<string, unknown> }[] = []
// a held answer for an owner act: while set it waits; `fail` makes cel give no answer at all
let gate: Promise<void> | null = null
let fail = false

beforeEach(() => {
  feed = withLeadAndCore()
  tail = { events: [] }
  actAnswer = null
  gate = null
  fail = false
  actAnswer = null
  posts.length = 0
  history.replaceState(null, "", "/agents")
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      const u = String(url)
      if (init?.method === "POST") {
        posts.push({ url: u, body: JSON.parse(String(init.body ?? "{}")) as Record<string, unknown> })
        if (gate) await gate
        if (fail) throw new TypeError("Failed to fetch")
        return actAnswer ?? new Response("ok", { status: 200 })
      }
      if (u.startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (u.startsWith("/api/v2/drive/tail")) return Response.json(tail)
      if (u.startsWith("/api/v2/backlog")) return Response.json(backlogFeed())
      if (u.startsWith("/api/v2/decisions")) return Response.json(decisionsFeed())
      if (u.startsWith("/api/talk/")) return new Response("not in this test", { status: 503 })
      if (u.startsWith("/api/v2/accounts") || u.startsWith("/api/v2/skills")) return new Response("not in this test", { status: 503 })
      return Response.json(feed)
    }),
  )
})

const openAgents = async () => {
  render(<App />)
  return screen.findByRole("listbox", { name: "Agents on this box" })
}

// the note an act answers with, in the selected agent's detail
const noteOf = (name: string) => within(screen.getByRole("region", { name: `${name}, detail` })).getByRole("status")

test("the Agents screen lists every agent on the box, and a product chip narrows it to that product's agents", async () => {
  const user = userEvent.setup()
  const list = await openAgents()
  for (const name of ["core", "widget-orch", "widget-lead", "widget-docs", "widget-pr-8-review"]) {
    expect(within(list).getByRole("option", { name: new RegExp(`^${name}`) })).toBeInTheDocument()
  }
  expect(screen.getByRole("button", { name: "All 5" })).toHaveAttribute("aria-pressed", "true")
  await user.click(screen.getByRole("button", { name: "widget" }))
  const narrowed = await screen.findByRole("listbox", { name: "Agents in widget" })
  expect(within(narrowed).queryByRole("option", { name: /^core/ })).toBeNull()
  expect(within(narrowed).getByRole("option", { name: /^widget-lead/ })).toBeInTheDocument()
})

test("a link to one agent opens that agent, not the first in the list, and picking another lets go of the link", async () => {
  const user = userEvent.setup()
  history.replaceState(null, "", "/agents?agent=alpha/widget-lead")
  const list = await openAgents()
  expect(screen.getByRole("region", { name: "widget-lead, detail" })).toBeInTheDocument()
  await user.click(within(list).getByRole("option", { name: /core/ }))
  expect(screen.getByRole("region", { name: "core, detail" })).toBeInTheDocument()
  expect(location.search).toBe("")
})

test("each row says the agent's role, runtime, model and state, and a blocked reviewer is waiting on the owner", async () => {
  await openAgents()
  const lead = screen.getByRole("option", { name: /^widget-lead/ })
  expect(lead).toHaveTextContent("lead · omp · model not reported")
  expect(lead).toHaveTextContent("idle")
  const reviewer = screen.getByRole("option", { name: /^widget-pr-8-review/ })
  expect(reviewer).toHaveTextContent("waiting on you")
  expect(reviewer).toHaveTextContent("reviewer · pi")
})

test("the selected agent's detail says what it is doing, where it runs, what it bills, its memory and how long it has run", async () => {
  await openAgents()
  const detail = screen.getByRole("region", { name: "widget-orch, detail" })
  expect(detail).toHaveTextContent("On ABC-1-x, widget#7")
  expect(detail).toHaveTextContent("omp · claude-opus · the box · Rex window in \"widget\"")
  expect(detail).toHaveTextContent("personal pool, not applied yet: every agent can use every account")
  expect(detail).toHaveTextContent("1458 MB")
  expect(detail).toHaveTextContent("Running")
})

test("Restart on an orchestrator goes through cel's restart, and its answer is said in cel's words", async () => {
  const user = userEvent.setup()
  await openAgents()
  await user.click(screen.getByRole("button", { name: "Restart" }))
  await waitFor(() => expect(noteOf("widget-orch")).toHaveTextContent("Restarted in its saved session."))
  expect(posts).toEqual([{ url: "/api/v2/act", body: { action: "orch.restart", target: "widget-orch", args: { ws: "alpha" } } }])
})

test("Restart is offered for the workspace's orchestrator, a lead and core, each named to cel in its own workspace or the box's", async () => {
  const user = userEvent.setup()
  feed = { ...withLeadAndCore(), agents: [...withLeadAndCore().agents, { name: "alpha-orch", ws: "alpha", product: null, role: "workspace agent", status: "idle", runtime: "omp", backend: "rex", model: null, since: null, unread: 0 }] }
  await openAgents()
  for (const name of ["alpha-orch", "widget-lead"]) {
    await user.click(screen.getByRole("option", { name: new RegExp(`^${name}`) }))
    await user.click(within(screen.getByRole("group", { name: `Actions for ${name}` })).getByRole("button", { name: "Restart" }))
    await waitFor(() => expect(noteOf(name)).toHaveTextContent("Restarted in its saved session."))
  }
  // core's restart is asked first, and goes through once confirmed
  await user.click(screen.getByRole("option", { name: /^core/ }))
  await user.click(within(screen.getByRole("group", { name: "Actions for core" })).getByRole("button", { name: "Restart" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Restart core" }))
  await waitFor(() => expect(noteOf("core")).toHaveTextContent("Restarted in its saved session."))
  expect(posts.map((p) => p.body)).toEqual([
    { action: "orch.restart", target: "alpha-orch", args: { ws: "alpha" } },
    { action: "orch.restart", target: "widget-lead", args: { ws: "alpha" } },
    { action: "orch.restart", target: "core", args: {} },
  ])
})

test("a reviewer's Stop is asked first: a declined Stop or core restart sends nothing, and a confirmed Stop goes through", async () => {
  const user = userEvent.setup()
  await openAgents()
  await user.click(screen.getByRole("option", { name: /^widget-pr-8-review/ }))
  const actions = screen.getByRole("group", { name: "Actions for widget-pr-8-review" })
  expect(within(actions).queryByRole("button", { name: "Restart" })).toBeNull()
  await user.click(within(actions).getByRole("button", { name: "Stop" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Cancel" }))
  expect(posts).toEqual([])
  await user.click(within(actions).getByRole("button", { name: "Stop" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Stop reviewer" }))
  await waitFor(() => expect(noteOf("widget-pr-8-review")).toHaveTextContent("Stopped its reviewer."))
  expect(posts).toEqual([{ url: "/api/v2/act", body: { action: "agent.stop", target: "widget-pr-8-review", args: { ws: "alpha" } } }])
  await user.click(screen.getByRole("option", { name: /^core/ }))
  await user.click(within(screen.getByRole("group", { name: "Actions for core" })).getByRole("button", { name: "Restart" }))
  await user.click(within(await screen.findByRole("alertdialog")).getByRole("button", { name: "Cancel" }))
  expect(posts).toHaveLength(1)
})

test("Restart, Stop and the Message Send carry data-agent-confirm, so the in-page agent cannot press them", async () => {
  const user = userEvent.setup()
  await openAgents()
  expect(screen.getByRole("button", { name: "Restart" })).toHaveAttribute("data-agent-confirm", "Restarts widget-orch in its saved session")
  await user.click(screen.getByRole("button", { name: "Message" }))
  await user.type(screen.getByRole("textbox", { name: "Message to widget-orch" }), "hi")
  expect(within(screen.getByRole("region", { name: "widget-orch, detail" })).getByRole("button", { name: "Send" })).toHaveAttribute("data-agent-confirm", "Sends your message to widget-orch's inbox")
  await user.click(screen.getByRole("option", { name: /^widget-pr-8-review/ }))
  expect(screen.getByRole("button", { name: "Stop" })).toHaveAttribute("data-agent-confirm", "Stops widget-pr-8-review, a PR's reviewer")
  expect(posts).toEqual([])
})

test("the page renders with no lead in the box: no lead row, and the orchestrator still lists", async () => {
  feed = { ...home(), agents: home().agents.filter((x) => x.role !== "lead") }
  const list = await openAgents()
  expect(within(list).queryByRole("option", { name: /^widget-lead/ })).toBeNull()
  expect(within(list).getByRole("option", { name: /^widget-orch/ })).toBeInTheDocument()
})

test("Message sends the owner's text to that agent's inbox, and a refused act says cel's words", async () => {
  const user = userEvent.setup()
  await openAgents()
  await user.click(screen.getByRole("button", { name: "Message" }))
  await user.type(screen.getByRole("textbox", { name: "Message to widget-orch" }), "Check the PR")
  await user.click(within(screen.getByRole("region", { name: "widget-orch, detail" })).getByRole("button", { name: "Send" }))
  await waitFor(() => expect(noteOf("widget-orch")).toHaveTextContent("Sent to widget-orch's inbox."))
  expect(posts[0].body).toEqual({ action: "message", target: "widget-orch", args: { ws: "alpha", text: "Check the PR" } })
  actAnswer = new Response("cel did not restart it", { status: 502, headers: { "x-cel-outcome": "refused" } })
  await user.click(screen.getByRole("button", { name: "Restart" }))
  await waitFor(() => expect(noteOf("widget-orch")).toHaveTextContent("cel did not restart it"))
})

test("Restart says it is restarting at once, holds its buttons until cel answers, and sends once", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  await openAgents()
  await user.click(screen.getByRole("button", { name: "Restart" }))
  expect(noteOf("widget-orch")).toHaveTextContent("Restarting widget-orch.")
  expect(screen.getByRole("button", { name: "Restart" })).toHaveAttribute("aria-disabled", "true")
  expect(screen.getByRole("button", { name: "Message" })).toHaveAttribute("aria-disabled", "true")
  await user.click(screen.getByRole("button", { name: "Restart" }))
  resolve()
  await waitFor(() => expect(noteOf("widget-orch")).toHaveTextContent("Restarted in its saved session."))
  expect(posts).toHaveLength(1)
})

test("a message says it is sending at once, and says it is sent only once cel has answered", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  await openAgents()
  await user.click(screen.getByRole("button", { name: "Message" }))
  await user.type(screen.getByRole("textbox", { name: "Message to widget-orch" }), "Check the PR")
  await user.click(within(screen.getByRole("region", { name: "widget-orch, detail" })).getByRole("button", { name: "Send" }))
  expect(noteOf("widget-orch")).toHaveTextContent("Sending to widget-orch's inbox.")
  expect(noteOf("widget-orch")).not.toHaveTextContent("Sent to widget-orch's inbox.")
  resolve()
  await waitFor(() => expect(noteOf("widget-orch")).toHaveTextContent("Sent to widget-orch's inbox."))
})

test("a restart with no answer says it is not sure, and shows none of the body cel's route sent", async () => {
  const user = userEvent.setup()
  await openAgents()
  actAnswer = new Response("cel did not restart it", { status: 502 })
  await user.click(screen.getByRole("button", { name: "Restart" }))
  await waitFor(() => expect(noteOf("widget-orch")).toHaveTextContent("Not sure it was done: the dashboard did not answer. Reading it again."))
  expect(noteOf("widget-orch")).not.toHaveTextContent("cel did not restart it")
})

test("a restart cel refuses shows cel's words, and the agent's buttons come back", async () => {
  const user = userEvent.setup()
  actAnswer = new Response("cel did not restart it", { status: 502, headers: { "x-cel-outcome": "refused" } })
  await openAgents()
  await user.click(screen.getByRole("button", { name: "Restart" }))
  await waitFor(() => expect(noteOf("widget-orch")).toHaveTextContent("cel did not restart it"))
  expect(noteOf("widget-orch")).not.toHaveTextContent("Not sure")
  expect(screen.getByRole("button", { name: "Restart" })).not.toHaveAttribute("aria-disabled", "true")
})

test("when cel gives no answer, the agent's buttons come back and the note says it does not know whether it was done", async () => {
  const user = userEvent.setup()
  fail = true
  await openAgents()
  await user.click(screen.getByRole("button", { name: "Restart" }))
  await waitFor(() => expect(noteOf("widget-orch")).toHaveTextContent("Not sure it was done: the dashboard did not answer. Reading it again."))
  expect(screen.getByRole("button", { name: "Restart" })).not.toHaveAttribute("aria-disabled", "true")
})

test("Attach focuses a Herdr pane", async () => {
  const user = userEvent.setup()
  feed = { ...withLeadAndCore(), agents: withLeadAndCore().agents.map((a) => (a.name === "widget-orch" ? { ...a, pane: "w1:p2", backend: "herdr" } : a)) }
  await openAgents()
  await user.click(screen.getByRole("button", { name: "Attach" }))
  await waitFor(() => expect(posts).toEqual([{ url: "/api/focus", body: { pane: "w1:p2" } }]))
})

test("Attach on a Rex agent shows the command that opens it, with its session, window and block, and Copy writes it", async () => {
  const user = userEvent.setup()
  const writeText = vi.fn(async () => {})
  Object.defineProperty(navigator, "clipboard", { value: { writeText }, configurable: true })
  const open = { app: "Rex", command: "rex focus -s session:fake0001 block:fake0007", target: "rex/session:fake0001/block:fake0007" }
  feed = { ...withLeadAndCore(), agents: withLeadAndCore().agents.map((a) => (a.name === "widget-lead" ? { ...a, open, rex_session: "session:fake0001" } : a)) }
  await openAgents()
  await user.click(screen.getByRole("option", { name: /^widget-lead/ }))
  await user.click(within(screen.getByRole("group", { name: "Actions for widget-lead" })).getByRole("button", { name: "Attach" }))
  const dialog = await screen.findByRole("dialog", { name: "Attach to widget-lead" })
  expect(dialog).toHaveTextContent("on your Mac, or over ssh to the box")
  expect(dialog).toHaveTextContent("widget-lead is in Rex session session:fake0001, window \"widget\", block block:fake0007.")
  expect(dialog).toHaveTextContent("rex focus -s session:fake0001 block:fake0007")
  await user.click(within(dialog).getByRole("button", { name: "Copy command" }))
  expect(writeText).toHaveBeenCalledWith("rex focus -s session:fake0001 block:fake0007")
  expect(await within(dialog).findByText("Copied.")).toBeInTheDocument()
  // nothing was sent: the owner runs the command in his own client
  expect(posts).toEqual([])
})

test("Recent shows an agent's last things newest first, a reviewer's included", async () => {
  const user = userEvent.setup()
  tail = { events: [{ kind: "assistant", text: "Landed #7" }, { kind: "tool", tool: "bash" }] }
  await openAgents()
  await waitFor(() => expect(screen.getByText("ran bash")).toBeInTheDocument())
  const items = screen.getByText("ran bash").closest("ul")!
  expect(within(items).getAllByRole("listitem").map((li) => li.textContent)).toEqual(["ran bash", "Landed #7"])
  await user.click(screen.getByRole("option", { name: /^widget-pr-8-review/ }))
  expect(await screen.findByText("ran bash")).toBeInTheDocument()
})

test("Talk opens the Talk screen with the agent's recipient and product already chosen", async () => {
  const user = userEvent.setup()
  await openAgents()
  await user.click(screen.getByRole("button", { name: "Talk" }))
  expect(window.location.pathname + window.location.search).toBe("/talk?to=orchestrator&product=alpha%2Fwidget")
})

// THE RECENT FEED AND THE DOING LINE read what cel's conversation says: an assistant's text is a line, and an agent
// with no branch or PR shows its last line; "no conversation" is said only when cel has none.
test("an assistant's first text line is a recent line", () => {
  expect(recentLines([{ kind: "assistant", text: "Rebasing the branch now\nmore detail" }])).toEqual(["Rebasing the branch now"])
})

// Recent says what a step did, from the step its conversation recorded: the same step run again reads once, and a step
// that failed says so, never the same word twice.
test("Recent says what each step did from its record, a repeated step once, and a failed step as failed", () => {
  const steps = [
    { kind: "tool", tool: { name: "bash", summary: "bash: cel pr land celestial#641", isError: false } },
    { kind: "tool", tool: { name: "bash", summary: "bash: cel pr land celestial#641", isError: false } },
    { kind: "tool", tool: { name: "edit", summary: "edit: tools/dash/app/src/rail.tsx", isError: true } },
  ]
  expect(recentLines(steps)).toEqual(["failed: edit: tools/dash/app/src/rail.tsx", "ran bash: cel pr land celestial#641"])
})

test("a lead with no branch says the last message it sent, and never the tool its last step ran", () => {
  const lead = { name: "widget-lead", role: "lead", status: "idle" } as unknown as Parameters<typeof doingOf>[0]
  expect(doingOf(lead, { lines: ["ran read", "Judging the gadget item on the live box"], said: "Judging the gadget item on the live box", note: null })).toBe(
    "Its last message: Judging the gadget item on the live box",
  )
  expect(doingOf(lead, { lines: ["ran read"], said: null, note: null })).toBe("No message from it in its recent conversation.")
  expect(doingOf(lead, { lines: [], said: null, note: "cel has no conversation to read for this agent yet." })).toBe(
    "cel has no conversation to read for this agent yet.",
  )
})

test("Doing says the last message the agent sent, never the tool its last step ran", async () => {
  tail = { events: [{ kind: "assistant", text: "Checking the b98 gate on the box" }, { kind: "tool", tool: "read" }] }
  const user = userEvent.setup()
  await openAgents()
  await user.click(screen.getByRole("option", { name: /^widget-lead/ }))
  const detail = screen.getByRole("region", { name: "widget-lead, detail" })
  const doing = within(detail).getByText("Doing").nextElementSibling as HTMLElement
  await waitFor(() => expect(doing).toHaveTextContent("Its last message: Checking the b98 gate on the box"))
  expect(doing).not.toHaveTextContent("ran read")
})

test("Recent shows a message's markdown as plain text: no asterisks, backticks or link brackets", async () => {
  tail = { events: [{ kind: "assistant", text: "**b167** is landed, see `pulls` and [the PR](https://example.invalid/pr/7)" }] }
  await openAgents()
  const line = await screen.findByText(/b167 is landed/)
  expect(line.textContent).toBe("b167 is landed, see pulls and the PR")
})

test("the markdown cleaner keeps asterisks and underscores that are text, not emphasis", () => {
  expect(plainLine("Computed 2 * 3 * 4 = 24")).toBe("Computed 2 * 3 * 4 = 24")
  expect(plainLine("Matches *.js and *.ts files")).toBe("Matches *.js and *.ts files")
  expect(plainLine("a_b__c__d and snake_case_name")).toBe("a_b__c__d and snake_case_name")
  expect(plainLine("2 ** 3 ** 4")).toBe("2 ** 3 ** 4")
  expect(plainLine("*emphasis* and **strong** and __bold__ stay words")).toBe("emphasis and strong and bold stay words")
})

test("one model, one name: the list and the detail name a model the same way, and only the detail gives its gateway route", async () => {
  feed = { ...withLeadAndCore(), agents: withLeadAndCore().agents.map((a) => (a.name === "widget-lead" ? { ...a, model: "celgw/omp/claude-opus-5-5" } : a.name === "widget-docs" ? { ...a, model: "omp/claude-opus-5-5" } : a)) }
  const user = userEvent.setup()
  const list = await openAgents()
  const lead = within(list).getByRole("option", { name: /^widget-lead/ })
  const docs = within(list).getByRole("option", { name: /^widget-docs/ })
  expect(lead).toHaveTextContent("claude-opus-5-5")
  expect(lead).not.toHaveTextContent("celgw")
  expect(docs).toHaveTextContent("claude-opus-5-5")
  expect(docs).not.toHaveTextContent("omp/")
  await user.click(lead)
  const detail = screen.getByRole("region", { name: "widget-lead, detail" })
  expect(within(detail).getByText("Runs on").nextElementSibling).toHaveTextContent("omp · claude-opus-5-5")
  expect(within(detail).getByText("Runs on").nextElementSibling).not.toHaveTextContent("celgw")
  expect(within(detail).getByText("Route").nextElementSibling).toHaveTextContent("celgw/omp/claude-opus-5-5")
})
