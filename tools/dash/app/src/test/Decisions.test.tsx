import { act, cleanup, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { createAgent } from "@ui-sdk/react/agent"
import { afterEach, beforeAll, beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import type { DecisionsFeed } from "../decisions"
import { decisionList, decisionsFeed, home, shellFeed } from "./fixture"

let approve = false
const agent = createAgent({ allow: (step) => !step.confirm || approve })

let feed: DecisionsFeed | Error = decisionsFeed()
let reply: { status: number; text: string } = { status: 200, text: "ok" }
const asked: string[] = []
const posts: { url: string; headers: Record<string, string>; body: Record<string, unknown> }[] = []

beforeAll(() => {
  document.head.append(Object.assign(document.createElement("meta"), { name: "cel-csrf-token", content: "page-token-123" }))
})

beforeEach(() => {
  feed = decisionsFeed()
  reply = { status: 200, text: "ok" }
  approve = false
  asked.length = 0
  posts.length = 0
  localStorage.clear()
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      if (String(url).startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (init?.method === "POST") {
        posts.push({ url, headers: init.headers as Record<string, string>, body: JSON.parse(String(init.body)) })
        return new Response(reply.text, { status: reply.status })
      }
      asked.push(url)
      if (url.startsWith("/api/v2/decisions")) {
        if (feed instanceof Error) throw feed
        return Response.json(feed)
      }
      return Response.json(home())
    })
  )
})

afterEach(() => {
  vi.useRealTimers()
})

const open = async (path = "/decisions") => {
  history.replaceState(null, "", path)
  render(<App />)
  return screen.findByRole("listbox", { name: "Waiting on you" })
}
const entries = () =>
  within(screen.getByRole("listbox", { name: "Waiting on you" }))
    .getAllByRole("option")
    .map((o) => o.querySelector(".title")!.textContent)
const card = () => screen.getByRole("region", { name: "Selected decision" })

test("a card with every new field reads as the mock: what happened, the choice, effects, recommended, if ignored", async () => {
  const list = await open()
  expect(asked).toContain("/api/v2/decisions?ws=all")
  expect(entries()).toEqual(["widget#31: migration renames a column", "widget: react 20 upgrade", "Pick a release name"])
  expect(screen.getByRole("heading", { name: /Waiting on you/ })).toHaveTextContent("3")
  const first = within(list).getAllByRole("option")[0]
  expect(first).toHaveAttribute("aria-selected", "true")
  expect(first).toHaveTextContent("alpha · widget-orch · 25 min")
  expect(first.querySelector("[data-urgency]")).toHaveAttribute("data-urgency", "urgent")

  const c = card()
  expect(c).toHaveTextContent("1 of 3")
  expect(within(c).getByText("blocking work")).toBeInTheDocument()
  expect(within(c).getByRole("heading", { level: 2 })).toHaveTextContent("widget#31: migration renames a column")
  expect(within(c).getByRole("link", { name: "widget#31" })).toHaveAttribute("href", "https://example.invalid/pr/31")
  expect(c).toHaveTextContent("What happenedThe implement step renamed invoices.total in one migration.")
  expect(c).not.toHaveTextContent("older words")
  expect(within(c).getByRole("radiogroup", { name: "Merge the rename as it is, or split it so nothing reads a missing column?" })).toBeInTheDocument()
  const split = within(c).getByRole("radio", { name: "Split it recommended" })
  expect(split).toBeChecked()
  expect(split).toHaveAccessibleDescription("Implement runs again; two PRs.")
  expect(within(c).getByRole("radio", { name: "Merge as it is" })).toHaveAccessibleDescription("Lands now; the 06:00 report fails until fixed.")
  expect(c).toHaveTextContent("If you ignore it:Nothing merges; this comes back tomorrow at 09:00.")
  for (const name of ["Choose this", "In my own words", "Already done", "No longer needed", "Next"]) {
    expect(within(c).getByRole("button", { name })).toBeEnabled()
  }
  expect(screen.getByText("1 routine notice hidden: 1 landed")).toBeInTheDocument()
})

test("an older record falls back: context for what happened, the title for the choice, tradeoffs for effects", async () => {
  const user = userEvent.setup()
  const list = await open()
  await user.click(within(list).getByRole("option", { name: /Pick a release name/ }))
  const c = card()
  expect(c).toHaveTextContent("3 of 3")
  expect(within(c).getByText("can wait")).toBeInTheDocument()
  expect(c).toHaveTextContent("What happenedThe beta release needs a name before the notes go out")
  expect(within(c).getByRole("link", { name: "https://example.invalid/notes" })).toHaveAttribute("href", "https://example.invalid/notes")
  expect(within(c).getByRole("radiogroup", { name: "Pick a release name" })).toBeInTheDocument()
  expect(within(c).getByRole("radio", { name: "Quasar recommended" })).toHaveAccessibleDescription("new, longer")
  expect(within(c).getByRole("radio", { name: "Comet" })).toHaveAccessibleDescription("short, used before")
  expect(c).not.toHaveTextContent("If you ignore it")
})

test("similar asks are one entry; choosing answers each by its own option number", async () => {
  const user = userEvent.setup()
  const list = await open()
  const group = within(list).getByRole("option", { name: /react 20 upgrade/ })
  expect(group).toHaveTextContent("2 grouped")
  await user.click(group)
  expect(card()).toHaveTextContent("Also asks the same: gadget-ui: react 20 upgrade (widget-orch)")
  expect(within(card()).getByRole("radio", { name: "Upgrade recommended" })).toBeChecked()
  await user.click(within(card()).getByRole("button", { name: "Choose this" }))
  await waitFor(() => expect(posts).toHaveLength(2))
  expect(posts.map((p) => p.body)).toEqual([
    { id: "1003", action: "answer", option: 1, label: "Upgrade" },
    { id: "1004", action: "answer", option: 2, label: "Upgrade" },
  ])
})

// A key is no hiding place: another asker's ask under the same key, or a
// question under a routine notice's key, is an entry of its own.
test("asks from two askers, or a question and a notice, on one key stay apart", async () => {
  const user = userEvent.setup()
  const ask = (id: string, asker: string, routine = false) => ({
    id,
    workspace: "alpha",
    title: `${asker} ${routine ? "notice" : "ask"} ${id}`,
    asker,
    age_secs: 100,
    group_key: "sandbox-spend-2026-12",
    options: routine ? [] : [{ label: "Pay" }],
    ...(routine ? { routine: true, notice: "spend" } : {}),
  })
  feed = decisionsFeed({ items: [ask("3001", "widget-orch"), ask("3002", "gadget-orch"), ask("3003", "cel-sandbox", true)] })
  await open()
  expect(entries()).toEqual(["widget-orch ask 3001", "gadget-orch ask 3002"])
  await user.click(screen.getByRole("button", { name: "Show routine notices (1)" }))
  const notices = within(screen.getByRole("listbox", { name: "Routine notices" })).getAllByRole("option")
  expect(notices.map((o) => o.querySelector(".title")!.textContent)).toEqual(["cel-sandbox notice 3003"])
  expect(entries()).toEqual(["widget-orch ask 3001", "gadget-orch ask 3002"])
})

const grouped = (members: { id: string; options: string[] }[]) =>
  decisionsFeed({
    items: members.map((m, i) => ({
      id: m.id,
      workspace: "alpha",
      title: `ask ${m.id}`,
      asker: "widget-orch",
      age_secs: 1000 - i,
      group_key: "same",
      options: m.options.map((label) => ({ label })),
      recommended: i === 0 ? 1 : null,
    })),
  })

test.each([
  {
    name: "a member without the label",
    members: [{ id: "2001", options: ["Upgrade", "Hold"] }, { id: "2002", options: ["Hold"] }, { id: "2003", options: ["Later"] }],
    reason: '2 of 3 asks have no option "Upgrade": answer them one by one.',
  },
  {
    name: "a member with the label twice",
    members: [{ id: "2001", options: ["Upgrade", "Hold"] }, { id: "2002", options: ["Upgrade", "Upgrade"] }],
    reason: "1 of 2 has it more than once: answer them one by one.",
  },
])("a group with $name is never answered together, and never with text", async ({ members, reason }) => {
  const user = userEvent.setup()
  feed = grouped(members)
  await open()
  expect(entries()).toEqual(["ask 2001"])
  expect(card()).toHaveTextContent(reason)
  const choose = within(card()).getByRole("button", { name: "Choose this" })
  expect(choose).toBeDisabled()
  await user.click(choose)
  expect(posts).toHaveLength(0)

  await user.click(within(card()).getByRole("button", { name: "Answer them one by one" }))
  expect(entries()).toEqual(members.map((m) => `ask ${m.id}`))
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("ask 2001")
  expect(card()).not.toHaveTextContent("Also asks the same")
  await user.click(within(card()).getByRole("button", { name: "Choose this" }))
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0].body).toEqual({ id: "2001", action: "answer", option: 1, label: "Upgrade" })
})

test("a product's risk-check questions are grouped but never answered together: each PR's buttons name it", async () => {
  const user = userEvent.setup()
  const risk = (n: number) =>
    ["Land - it was fine", "Ask - a person should look first", "Block - it should not have merged", "Skip this PR"].map(
      (o) => `widget#${n}: ${o}`,
    )
  feed = grouped([
    { id: "2001", options: risk(12) },
    { id: "2002", options: risk(13) },
  ])
  await open()
  expect(entries()).toEqual(["ask 2001"])
  await user.click(within(card()).getByRole("radio", { name: /widget#12: Block/ }))
  const choose = within(card()).getByRole("button", { name: "Choose this" })
  expect(choose).toBeDisabled()
  await user.click(choose)
  expect(posts).toHaveLength(0)
  await user.click(within(card()).getByRole("button", { name: "Answer them one by one" }))
  expect(entries()).toEqual(["ask 2001", "ask 2002"])
  await user.click(within(card()).getByRole("radio", { name: /widget#12: Block/ }))
  await user.click(within(card()).getByRole("button", { name: "Choose this" }))
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0].body).toEqual({ id: "2001", action: "answer", option: 3, label: "widget#12: Block - it should not have merged" })
})

test("words typed on a group go with its first member when it is answered one by one", async () => {
  const user = userEvent.setup()
  feed = grouped([{ id: "2001", options: ["Upgrade", "Hold"] }, { id: "2002", options: ["Hold"] }])
  await open()
  await user.click(within(card()).getByRole("button", { name: "In my own words" }))
  await user.type(within(card()).getByRole("textbox", { name: "Your answer" }), "Hold it until Monday")
  await user.click(within(card()).getByRole("button", { name: "Answer them one by one" }))
  expect(entries()).toEqual(["ask 2001", "ask 2002"])
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("ask 2001")
  expect(within(card()).getByRole("textbox", { name: "Your answer" })).toHaveValue("Hold it until Monday")
  expect(posts).toHaveLength(0)
})

test("a group answers each member at its own number for the same label", async () => {
  const user = userEvent.setup()
  feed = grouped([{ id: "2001", options: ["Upgrade", "Hold"] }, { id: "2002", options: ["Hold", "Later", "Upgrade"] }])
  await open()
  await user.click(within(card()).getByRole("button", { name: "Choose this" }))
  await waitFor(() => expect(posts).toHaveLength(2))
  expect(posts.map((p) => p.body)).toEqual([
    { id: "2001", action: "answer", option: 1, label: "Upgrade" },
    { id: "2002", action: "answer", option: 3, label: "Upgrade" },
  ])
  expect(posts.some((p) => "value" in p.body)).toBe(false)
})

test("a pick the question no longer has sends nothing until you pick again", async () => {
  vi.useFakeTimers({ shouldAdvanceTime: true })
  const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime })
  feed = decisionsFeed({ items: [{ ...decisionList()[0], options: [...decisionList()[0].options, { label: "Block it" }] }] })
  await open()
  await user.click(within(card()).getByRole("radio", { name: "Block it" }))
  feed = decisionsFeed({ items: [decisionList()[0]] })
  await act(() => vi.advanceTimersByTimeAsync(9000))
  await waitFor(() => expect(card()).toHaveTextContent('The question changed since you picked "Block it": pick again.'))
  const choose = within(card()).getByRole("button", { name: "Choose this" })
  expect(choose).toBeDisabled()
  expect(within(card()).queryByRole("radio", { checked: true })).toBeNull()
  await user.click(choose)
  expect(posts).toHaveLength(0)
  await user.click(within(card()).getByRole("radio", { name: "Merge as it is" }))
  expect(card()).not.toHaveTextContent("The question changed")
  expect(within(card()).getByRole("button", { name: "Choose this" })).toBeEnabled()
})

test("a re-ask that moves the picked option to another number makes the pick stale", async () => {
  vi.useFakeTimers({ shouldAdvanceTime: true })
  const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime })
  await open()
  await user.click(within(card()).getByRole("radio", { name: "Merge as it is" }))
  const [a, b] = decisionList()[0].options
  feed = decisionsFeed({ items: [{ ...decisionList()[0], options: [b, a], recommended: 2 }] })
  await act(() => vi.advanceTimersByTimeAsync(9000))
  await waitFor(() => expect(card()).toHaveTextContent('The question changed since you picked "Merge as it is"'))
  expect(within(card()).getByRole("button", { name: "Choose this" })).toBeDisabled()
})

test("the server refusing a moved option is shown, not success", async () => {
  const user = userEvent.setup()
  reply = { status: 409, text: 'the question changed: option 1 is now "Merge as it is", not "Split it" - look again and choose' }
  await open()
  await user.click(within(card()).getByRole("button", { name: "Choose this" }))
  expect(posts[0].body).toEqual({ id: "1001", action: "answer", option: 1, label: "Split it" })
  expect(await within(card()).findByRole("alert")).toHaveTextContent('Not sent: the question changed: option 1 is now "Merge as it is"')
  expect(screen.queryByText(/^Answered:/)).toBeNull()
})

test("filters: blocking work and can wait", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("radio", { name: "Blocking work" }))
  expect(entries()).toEqual(["widget#31: migration renames a column", "widget: react 20 upgrade"])
  expect(card()).toHaveTextContent("1 of 2")
  await user.click(screen.getByRole("radio", { name: "Can wait" }))
  expect(entries()).toEqual(["Pick a release name"])
  expect(card()).toHaveTextContent("1 of 1")
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("Pick a release name")
})

test("routine notices stay out of the count and show on request", async () => {
  const user = userEvent.setup()
  await open()
  expect(screen.queryByRole("listbox", { name: "Routine notices" })).toBeNull()
  await user.click(screen.getByRole("button", { name: "Show routine notices (1)" }))
  const routine = screen.getByRole("listbox", { name: "Routine notices" })
  expect(within(routine).getByRole("option")).toHaveTextContent("widget#30 landed")
  expect(screen.getByRole("heading", { name: /Waiting on you/ })).toHaveTextContent("3")
  await user.click(screen.getByRole("button", { name: "Hide routine notices (1)" }))
  expect(screen.queryByRole("listbox", { name: "Routine notices" })).toBeNull()
})

test("a lead's answer to a voice talk is a routine notice that reads as a talk answered", async () => {
  const user = userEvent.setup()
  feed = decisionsFeed({
    items: [
      ...decisionList(),
      { id: "1009", workspace: "alpha", title: "Talk 0a1b2c3d (widget): Added b12 at rank 2", asker: "widget-lead", age_secs: 60, routine: true, notice: "talk", group_key: "talk:widget", options: [] },
    ],
  })
  await open()
  expect(screen.getByText("2 routine notices hidden: 1 landed, 1 talk answered")).toBeInTheDocument()
  await user.click(screen.getByRole("button", { name: "Show routine notices (2)" }))
  const talk = within(screen.getByRole("listbox", { name: "Routine notices" })).getByRole("option", { name: /Talk 0a1b2c3d/ })
  expect(talk).toHaveTextContent("talk answered")
  expect(screen.getByRole("heading", { name: /Waiting on you/ })).toHaveTextContent("3")
})

test("with no routine notices it says so", async () => {
  feed = decisionsFeed({ items: decisionList().filter((d) => !d.routine) })
  await open()
  expect(screen.getByText("No routine notices")).toBeInTheDocument()
  expect(screen.queryByRole("button", { name: /routine notices/ })).toBeNull()
})

test("the board groups the same decisions in columns, by urgency first, and remembers the choice", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("radio", { name: "Board" }))
  const columns = () =>
    screen.getAllByRole("region", { name: /column/ }).map((col) => [
      col.querySelector("h3")!.textContent,
      within(col).queryAllByRole("article").map((a) => a.querySelector(".title")!.textContent),
    ])
  expect(columns()).toEqual([
    ["Urgent1", ["widget#31: migration renames a column"]],
    ["Blocks work1", ["widget: react 20 upgrade"]],
    ["Can wait1", ["Pick a release name"]],
  ])
  await user.click(screen.getByRole("combobox", { name: "Group by" }))
  await user.click(await screen.findByRole("option", { name: "Asked by" }))
  expect(columns()).toEqual([
    ["widget-orch2", ["widget#31: migration renames a column", "widget: react 20 upgrade"]],
    ["gadget-orch1", ["Pick a release name"]],
  ])
  await user.click(screen.getByRole("combobox", { name: "Group by" }))
  await user.click(await screen.findByRole("option", { name: "Age" }))
  expect(columns().map((c) => c[0])).toEqual(["Today2", "This week1", "Older0"])

  cleanup()
  render(<App />)
  await screen.findAllByRole("region", { name: /column/ })
  expect(screen.getByRole("radio", { name: "Board" })).toBeChecked()
  expect(columns().map((c) => c[0])).toEqual(["Today2", "This week1", "Older0"])

  await user.click(screen.getByRole("button", { name: "Answer Pick a release name" }))
  expect(screen.getByRole("radio", { name: "List" })).toBeChecked()
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("Pick a release name")
})

test("Choose this posts the option number to /api/decide with the page's CSRF token", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(within(card()).getByRole("radio", { name: "Merge as it is" }))
  await user.click(within(card()).getByRole("button", { name: "Choose this" }))
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0].url).toBe("/api/decide")
  expect(posts[0].headers).toMatchObject({ "content-type": "application/json", "x-cel-csrf": "page-token-123" })
  expect(posts[0].body).toEqual({ id: "1001", action: "answer", option: 2, label: "Merge as it is" })
  expect(await screen.findByText("Answered: widget#31: migration renames a column")).toBeInTheDocument()
  expect(entries()).not.toContain("widget#31: migration renames a column")
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("widget: react 20 upgrade")
})

test("Already done and No longer needed drop with their reason", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(within(card()).getByRole("button", { name: "Already done" }))
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0].body).toEqual({ id: "1001", action: "drop", value: "already done" })
  await screen.findByText("Withdrawn: widget#31: migration renames a column")
  await user.click(within(card()).getByRole("button", { name: "No longer needed" }))
  await waitFor(() => expect(posts).toHaveLength(3))
  expect(posts.slice(1).map((p) => p.body)).toEqual([
    { id: "1003", action: "drop", value: "no longer needed" },
    { id: "1004", action: "drop", value: "no longer needed" },
  ])
})

// An OWNER TO-DO (cel decide todo) is its own kind: no choice in it, what to
// do instead, and its two answers - Not for me (with a reason) and Already done - each posted as action "todo".
// Make a task is not an answer here: giving work is Give work's. The board's Kind
// grouping keeps to-dos in their own column.
test("an owner to-do reads as its own kind and is answered not for me or done", async () => {
  const user = userEvent.setup()
  const todo = (id: string, title: string, extra: object = {}) => ({
    id,
    workspace: "alpha",
    title,
    asker: "widget-orch",
    age_secs: 300,
    options: [],
    recommended: null,
    todo: true,
    happened: "Production payments need three steps in the payment dashboard that only the account owner can take.",
    context: "Production payments need three steps in the payment dashboard that only the account owner can take.",
    ...extra,
  })
  feed = decisionsFeed({
    items: [
      todo("5001", "Do the three dashboard steps", {
        urgent: true,
        action: "Finish the three steps in the payment dashboard",
        link: "https://example.invalid/provider-steps",
      }),
      todo("5002", "Sign the hosting terms"),
      todo("5003", "Top up the credit"),
      decisionList()[1],
    ],
  })
  const list = await open()
  const first = within(list).getAllByRole("option")[0]
  expect(first).toHaveTextContent("Do the three dashboard steps")
  expect(first).toHaveTextContent("to-do")
  const c = card()
  expect(within(c).getByText("to-do")).toBeInTheDocument()
  expect(within(c).getByText("blocking work")).toBeInTheDocument()
  expect(c).toHaveTextContent("What happenedProduction payments need three steps")
  expect(c).toHaveTextContent("What to doFinish the three steps in the payment dashboard")
  expect(within(c).getByRole("link", { name: "https://example.invalid/provider-steps" })).toHaveAttribute("href", "https://example.invalid/provider-steps")
  expect(within(c).queryByRole("radiogroup")).not.toBeInTheDocument()
  for (const name of ["Choose this", "In my own words", "No longer needed"]) {
    expect(within(c).queryByRole("button", { name })).not.toBeInTheDocument()
  }
  for (const name of ["Not for me", "Already done"]) {
    expect(within(c).getByRole("button", { name })).toBeEnabled()
  }
  expect(within(c).queryByRole("button", { name: "Make a task" })).not.toBeInTheDocument()

  await user.click(within(c).getByRole("button", { name: "Already done" }))
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0].url).toBe("/api/decide")
  expect(posts[0].headers).toMatchObject({ "x-cel-csrf": "page-token-123" })
  expect(posts[0].body).toEqual({ id: "5001", action: "todo", outcome: "done" })
  expect(await screen.findByText("Done: Do the three dashboard steps")).toBeInTheDocument()

  // the title is what to do when it names no action
  await user.click(within(list).getByRole("option", { name: /Sign the hosting terms/ }))
  expect(card()).toHaveTextContent("What to doSign the hosting terms")
  await user.click(within(card()).getByRole("button", { name: "Not for me" }))
  const send = within(card()).getByRole("button", { name: "Send" })
  expect(send).toBeDisabled()
  await user.type(within(card()).getByRole("textbox", { name: "Why it is not for you" }), "the lead signs those")
  await user.click(send)
  await waitFor(() => expect(posts).toHaveLength(2))
  expect(posts[1].body).toEqual({ id: "5002", action: "todo", outcome: "not_for_me", value: "the lead signs those" })

  await user.click(within(list).getByRole("option", { name: /Top up the credit/ }))
  await user.click(within(card()).getByRole("button", { name: "Already done" }))
  await waitFor(() => expect(posts).toHaveLength(3))
  expect(posts[2].body).toEqual({ id: "5003", action: "todo", outcome: "done" })
  expect(entries()).toEqual(["Pick a release name"])
})

// The rail's Risk count opens the Inbox with only the risk-check cards (group key checkpoint-labels:<product>), and says so.
test("the Inbox opened by the rail's Risk shows only the risk-check cards, and says how to see every decision", async () => {
  feed = decisionsFeed({
    items: [
      ...decisionList(),
      {
        id: "1101",
        workspace: "alpha",
        title: "Checkpoint: label the change as risk",
        asker: "checkpoint",
        age_secs: 60,
        group_key: "checkpoint-labels:widget",
        options: [{ label: "Ship it" }],
        recommended: 1,
        choice: "Ship it?",
      },
    ],
  })
  await open("/decisions?group=checkpoint-labels")
  expect(entries()).toEqual(["Checkpoint: label the change as risk"])
  expect(screen.getByText("Showing only the risk checks.")).toBeInTheDocument()
  expect(screen.getByRole("link", { name: "Show every decision" })).toHaveAttribute("href", "/decisions")
})

test("the board's Kind grouping puts to-dos in their own column", async () => {
  const user = userEvent.setup()
  feed = decisionsFeed({
    items: [
      { id: "5001", workspace: "alpha", title: "Top up the credit", asker: "widget-orch", age_secs: 300, options: [], todo: true },
      ...decisionList(),
    ],
  })
  await open()
  await user.click(screen.getByRole("radio", { name: "Board" }))
  await user.click(screen.getByRole("combobox", { name: "Group by" }))
  await user.click(await screen.findByRole("option", { name: "Kind" }))
  const columns = screen.getAllByRole("region", { name: /column/ }).map((col) => [
    col.querySelector("h3")!.textContent,
    within(col).queryAllByRole("article").map((a) => a.querySelector(".title")!.textContent),
  ])
  expect(columns).toEqual([
    ["Questions3", ["widget#31: migration renames a column", "widget: react 20 upgrade", "Pick a release name"]],
    ["To-dos1", ["Top up the credit"]],
  ])
  expect(screen.getByRole("region", { name: "To-dos column" })).toHaveTextContent("to-do")
})

test("a failed post says why and keeps the card, never success", async () => {
  const user = userEvent.setup()
  reply = { status: 409, text: "not recorded: already answered, or no such decision" }
  await open()
  await user.click(within(card()).getByRole("button", { name: "Choose this" }))
  expect(await within(card()).findByRole("alert")).toHaveTextContent("Not sent: not recorded: already answered, or no such decision")
  expect(screen.queryByText(/^Answered:/)).toBeNull()
  expect(entries()).toContain("widget#31: migration renames a column")
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("widget#31: migration renames a column")
})

test("a server that does not answer the post is a failure too", async () => {
  const user = userEvent.setup()
  await open()
  vi.mocked(fetch).mockImplementationOnce(async () => {
    throw new Error("connection refused")
  })
  await user.click(within(card()).getByRole("button", { name: "Choose this" }))
  expect(await within(card()).findByRole("alert")).toHaveTextContent("Not sent: connection refused")
})

test("answering moves on at once, before the server has answered", async () => {
  const user = userEvent.setup()
  await open()
  const title = within(card()).getByRole("heading", { level: 2 }).textContent!
  let release = () => {}
  const held = new Promise<void>((resolve) => {
    release = resolve
  })
  vi.mocked(fetch).mockImplementationOnce(async (url, init) => {
    posts.push({ url: String(url), headers: init?.headers as Record<string, string>, body: JSON.parse(String(init?.body)) })
    await held
    return new Response("ok", { status: 200 })
  })
  await user.click(within(card()).getByRole("button", { name: "Choose this" }))
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(entries()).not.toContain(title)
  expect(within(card()).getByRole("heading", { level: 2 })).not.toHaveTextContent(title)
  expect(screen.getByText(`Answered: ${title}`)).toBeInTheDocument()
  release()
  await waitFor(() => expect(entries()).not.toContain(title))
})

test("a read that fails after a good one keeps the list it had, with its time", async () => {
  vi.useFakeTimers({ shouldAdvanceTime: true })
  await open()
  const before = entries()
  feed = decisionsFeed({ items: null, unavailable: ["decisions"] })
  await act(() => vi.advanceTimersByTimeAsync(9000))
  expect(await screen.findByText(/^Decisions could not be read just now; this is the list from /)).toBeInTheDocument()
  expect(entries()).toEqual(before)
  expect(screen.queryByText("Decisions could not be read, so what waits on you is unknown.")).toBeNull()
})

test("text typed in my own words survives the feed refreshing, focus and all", async () => {
  vi.useFakeTimers({ shouldAdvanceTime: true })
  const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime })
  await open()
  await user.click(within(card()).getByRole("button", { name: "In my own words" }))
  const box = within(card()).getByRole("textbox", { name: "Your answer" })
  expect(box).toHaveFocus()
  await user.type(box, "split it, but after Friday")

  const fresh = decisionsFeed()
  fresh.items!.unshift({ id: "1000", workspace: "alpha", title: "A new urgent ask", asker: "x-orch", age_secs: 30, urgent: true, options: [{ label: "Go" }] })
  fresh.items![1] = { ...fresh.items![1], title: "widget#31: migration renames a column (re-asked)" }
  feed = fresh
  const before = asked.filter((u) => u.startsWith("/api/v2/decisions")).length
  await act(() => vi.advanceTimersByTimeAsync(9000))
  await waitFor(() => expect(entries()).toContain("A new urgent ask"))
  expect(asked.filter((u) => u.startsWith("/api/v2/decisions")).length).toBeGreaterThan(before)

  const still = within(card()).getByRole("textbox", { name: "Your answer" })
  expect(still).toHaveValue("split it, but after Friday")
  expect(still).toHaveFocus()
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("(re-asked)")

  await user.click(within(card()).getByRole("button", { name: "Send answer" }))
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0].body).toEqual({ id: "1001", action: "answer", value: "split it, but after Friday" })
})

test("a decision closed elsewhere while you type stays on screen and sends nothing", async () => {
  vi.useFakeTimers({ shouldAdvanceTime: true })
  const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime })
  await open()
  await user.click(within(card()).getByRole("button", { name: "In my own words" }))
  await user.type(within(card()).getByRole("textbox", { name: "Your answer" }), "half a thought")
  feed = decisionsFeed({ items: decisionList().filter((d) => d.id !== "1001") })
  await act(() => vi.advanceTimersByTimeAsync(9000))
  await waitFor(() => expect(entries()).not.toContain("widget#31: migration renames a column"))
  expect(card()).toHaveTextContent("Closed elsewhere: nothing here will be sent")
  expect(within(card()).getByRole("textbox", { name: "Your answer" })).toHaveValue("half a thought")
  expect(within(card()).getByRole("button", { name: "Send answer" })).toBeDisabled()
  await user.click(within(card()).getByRole("button", { name: "Dismiss" }))
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("widget: react 20 upgrade")
})

test("the top bar's workspace narrows the feed", async () => {
  feed = decisionsFeed({ items: decisionList().filter((d) => d.workspace === "beta") })
  await open("/decisions?ws=beta")
  expect(asked).toContain("/api/v2/decisions?ws=beta")
  expect(entries()).toEqual(["Pick a release name"])
  expect(within(screen.getByRole("listbox", { name: "Waiting on you" })).getByRole("option")).not.toHaveTextContent("beta ·")
})

test("decisions that cannot be read are unknown, never nothing waiting", async () => {
  feed = decisionsFeed({ items: null, unavailable: ["decisions"] })
  history.replaceState(null, "", "/decisions")
  render(<App />)
  expect(await screen.findByText("Decisions could not be read, so what waits on you is unknown.")).toBeInTheDocument()
  expect(screen.queryByText(/Nothing is waiting/)).toBeNull()
  feed = new Error("connection refused")
  cleanup()
  render(<App />)
  expect(await screen.findByText(/The dashboard server did not answer \(connection refused\)/)).toBeInTheDocument()
})

test("nothing waiting is said once the feed has been read", async () => {
  feed = decisionsFeed({ items: [] })
  history.replaceState(null, "", "/decisions")
  render(<App />)
  expect(await screen.findByText("Nothing is waiting on you.")).toBeInTheDocument()
})

test("a decision this login may not answer is shown, never sent", async () => {
  feed = decisionsFeed({
    items: [{ ...decisionList()[0], answerable: false, me: "sam", route: { role: "qa", people: ["jo"] } }],
  })
  await open()
  expect(card()).toHaveTextContent("Routed to qa (jo); sam cannot answer it, only they or an owner can.")
  for (const name of ["Choose this", "In my own words", "Already done", "No longer needed"]) {
    expect(within(card()).getByRole("button", { name })).toBeDisabled()
  }
})

test("j and k move through the list, Enter goes to the choice, Enter on it chooses", async () => {
  const user = userEvent.setup()
  await open()
  const heading = screen.getByRole("heading", { level: 1 })
  heading.focus()
  await user.keyboard("j")
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("widget: react 20 upgrade")
  await user.keyboard("j")
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("Pick a release name")
  await user.keyboard("k")
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("widget: react 20 upgrade")

  await user.tab()
  await user.tab()
  await user.tab()
  const selected = within(screen.getByRole("listbox", { name: "Waiting on you" })).getByRole("option", { selected: true })
  expect(selected).toHaveFocus()
  await user.keyboard("{ArrowUp}")
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("widget#31")
  await user.keyboard("{Enter}")
  const split = within(card()).getByRole("radio", { name: "Split it recommended" })
  expect(split).toHaveFocus()
  await user.keyboard("{ArrowDown}")
  expect(within(card()).getByRole("radio", { name: "Merge as it is" })).toBeChecked()
  await user.keyboard("{Enter}")
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0].body).toEqual({ id: "1001", action: "answer", option: 2, label: "Merge as it is" })
})

test("an agent finds every control by name, and answering waits for a person", async () => {
  await open()
  const components = agent.snapshot().filter((entry) => !entry.offPage && entry.component !== "more")
  for (const entry of components) expect(entry.label, `${entry.component} ${entry.ref} has no name`).toBeTruthy()
  const labels = components.map((entry) => entry.label)
  for (const label of ["Show decisions", "View", "Waiting on you", "Next", "Choose this", "In my own words", "Already done", "No longer needed", "Show routine notices (1)"]) {
    expect(labels, `${label} is missing from the snapshot`).toContain(label)
  }

  let result = await agent.act({ steps: [{ ref: "Show decisions", action: "setValue", args: ["blocking"] }] })
  expect(result.ok, result.error?.message).toBe(true)
  expect(entries()).toHaveLength(2)
  result = await agent.act({ steps: [{ ref: "Next", action: "press" }] })
  expect(result.ok, result.error?.message).toBe(true)
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("widget: react 20 upgrade")

  const choose = { steps: [{ ref: "Choose this", action: "press" }] }
  expect((await agent.act(choose)).ok).toBe(false)
  expect(posts).toHaveLength(0)
  approve = true
  result = await agent.act(choose)
  expect(result.ok, result.error?.message).toBe(true)
  await waitFor(() => expect(posts).toHaveLength(2))

  result = await agent.act({ steps: [{ ref: "View", action: "setValue", args: ["board"] }] })
  expect(result.ok, result.error?.message).toBe(true)
  expect(screen.getAllByRole("region", { name: /column/ }).length).toBe(3)
})

test("a PR's own screenshots and video show inline on its card, and an attachment is a link to open", async () => {
  const items = decisionList()
  items[0] = {
    ...items[0],
    prs: [
      {
        ref: "widget#31",
        url: "https://example.invalid/pr/31",
        media: [
          { kind: "image", url: "https://example.invalid/shots/settings.png", inline: true },
          { kind: "video", url: "https://example.invalid/demo.mp4", inline: true },
          { kind: "link", url: "https://github.com/user-attachments/assets/abc" },
        ],
      },
    ],
  }
  feed = decisionsFeed({ items })
  await open()
  const c = card()
  expect(within(c).getByRole("heading", { level: 3, name: "Screenshots and video" })).toBeInTheDocument()
  expect(within(c).getByRole("img", { name: "Screenshot from the PR" })).toHaveAttribute("src", "https://example.invalid/shots/settings.png")
  expect(c.querySelector("video")).toHaveAttribute("src", "https://example.invalid/demo.mp4")
  expect(within(c).getByRole("link", { name: "attachment" })).toHaveAttribute("href", "https://github.com/user-attachments/assets/abc")
})

test("a PR's screenshots are requested without a referrer and without credentials", async () => {
  const items = decisionList()
  items[0] = {
    ...items[0],
    prs: [{ ref: "widget#31", url: "https://example.invalid/pr/31", media: [{ kind: "image", url: "https://example.invalid/shots/settings.png", inline: true }] }],
  }
  feed = decisionsFeed({ items })
  await open()
  const img = within(card()).getByRole("img", { name: "Screenshot from the PR" })
  expect(img).toHaveAttribute("referrerpolicy", "no-referrer")
  expect(img).not.toHaveAttribute("crossorigin")
})

test("media from an address that is not an allowed PR host is a plain link, never loaded inline", async () => {
  const items = decisionList()
  items[0] = {
    ...items[0],
    prs: [{ ref: "widget#31", url: "https://example.invalid/pr/31", media: [{ kind: "image", url: "https://evil.example/track.png", inline: false }] }],
  }
  feed = decisionsFeed({ items })
  await open()
  const c = card()
  expect(c.querySelector("img[src='https://evil.example/track.png']")).toBeNull()
  expect(within(c).getByRole("link", { name: "open the image" })).toHaveAttribute("href", "https://evil.example/track.png")
})
