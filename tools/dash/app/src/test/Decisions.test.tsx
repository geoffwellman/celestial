import { act, cleanup, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { createAgent } from "@ui-sdk/react/agent"
import { afterEach, beforeAll, beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import type { DecisionsFeed } from "../decisions"
import { decisionList, decisionsFeed, home, runsFeed, shellFeed, sharedFeed } from "./fixture"

let approve = false
const agent = createAgent({ allow: (step) => !step.confirm || approve })

let feed: DecisionsFeed | Error = decisionsFeed()
let reply: { status: number; text: string } = { status: 200, text: "ok" }
// the cards /api/decide-bulk refuses, by id, with the words cel gave; any other card in a batch is answered
let batchRefusal: Record<string, string> = {}
// a held answer for POST /api/decide: while set it waits; `fail` makes cel give no answer at all
let gate: Promise<void> | null = null
let fail = false
const asked: string[] = []
const posts: { url: string; headers: Record<string, string>; body: Record<string, unknown> }[] = []

beforeAll(() => {
  document.head.append(Object.assign(document.createElement("meta"), { name: "cel-csrf-token", content: "page-token-123" }))
})

beforeEach(() => {
  feed = decisionsFeed()
  reply = { status: 200, text: "ok" }
  batchRefusal = {}
  gate = null
  fail = false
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
        if (url === "/api/decide-bulk") {
          const sent = JSON.parse(String(init.body)) as { items: { id: string }[] }
          return Response.json({ results: sent.items.map((it) => (batchRefusal[it.id] ? { id: it.id, ok: false, error: batchRefusal[it.id] } : { id: it.id, ok: true })) })
        }
        if (url === "/api/decide") {
          if (gate) await gate
          if (fail) throw new TypeError("Failed to fetch")
        }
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

const open = async (path = "/inbox") => {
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
  for (const name of ["Choose this", "Go with the recommendation", "Later", "In my own words", "Already done", "No longer needed", "Not for me", "Next"]) {
    expect(within(c).getByRole("button", { name })).toBeEnabled()
  }
  // the routine notice is in its own tab, never among the asks
  expect(screen.getByRole("button", { name: "Notices 1" })).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Asks 3" })).toHaveAttribute("aria-pressed", "true")
})

test("the Inbox total counts a group once plus to-dos, but uses the oldest waiting member, not notices or deferred cards", async () => {
  const items = decisionList()
  items[2] = { ...items[2], age_secs: 19 * 86400 }
  items[4] = { ...items[4], age_secs: 25 * 86400 }
  feed = decisionsFeed({ items: [...items, { ...items[0], id: "todo", todo: true, age_secs: 200 }],
    deferred: [{ ...items[0], id: "later", age_secs: 30 * 86400 }] })
  await open()
  expect(screen.getByText("4 waiting on you · Oldest: 19 d")).toBeInTheDocument()
})

test("a waiting card with no age is left out of Oldest: the aged cards still give it, never NaN", async () => {
  const items = decisionList()
  items[0] = { ...items[0], age_secs: undefined }
  items[2] = { ...items[2], age_secs: 19 * 86400 }
  feed = decisionsFeed({ items: items.slice(0, 4) })
  await open()
  expect(screen.getByText("3 waiting on you · Oldest: 19 d")).toBeInTheDocument()
})

test("with no waiting card carrying an age, the Inbox line says how many wait and nothing about age", async () => {
  feed = decisionsFeed({ items: decisionList().slice(0, 4).map((d) => ({ ...d, age_secs: undefined })) })
  await open()
  expect(screen.getByText("3 waiting on you")).toBeInTheDocument()
  expect(screen.queryByText(/Oldest:/)).not.toBeInTheDocument()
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
  await user.click(screen.getByRole("button", { name: "Notices 1" }))
  await user.click(screen.getByRole("button", { name: "Show notices here" }))
  const notices = within(screen.getByRole("listbox", { name: "Routine notices" })).getAllByRole("option")
  expect(notices.map((o) => o.querySelector(".title")!.textContent)).toEqual(["cel-sandbox notice 3003"])
  await user.click(screen.getByRole("button", { name: "Asks 2" }))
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
    reason: '1 of 2 has "Upgrade" more than once: answer them one by one.',
  },
])("a group with $name is never answered together, and never with text", async ({ members, reason }) => {
  const user = userEvent.setup()
  feed = grouped(members)
  await open()
  expect(entries()).toEqual(["ask 2001"])
  // the tab counts what it lists: a group is one ask until it is split
  expect(screen.getByRole("button", { name: "Asks 1" })).toBeInTheDocument()
  expect(card()).toHaveTextContent(reason)
  const choose = within(card()).getByRole("button", { name: "Choose this" })
  expect(choose).toBeDisabled()
  await user.click(choose)
  expect(posts).toHaveLength(0)

  await user.click(within(card()).getByRole("button", { name: "Answer them one by one" }))
  expect(entries()).toEqual(members.map((m) => `ask ${m.id}`))
  expect(screen.getByRole("button", { name: `Asks ${members.length}` })).toBeInTheDocument()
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

test.each(["light", "dark"])("Inbox chips combine with product and sort, survive reload and switch by keyboard (%s)", async (scheme) => {
  localStorage.setItem("cel-dash-scheme", scheme)
  const user = userEvent.setup()
  await open()
  const asks = screen.getByRole("button", { name: "Asks 3" })
  expect(asks).toHaveAttribute("aria-pressed", "true")
  asks.focus()
  await user.keyboard("{ArrowRight}{Enter}")
  expect(new URLSearchParams(location.search).get("tab")).toBe("todos")
  await user.click(screen.getByRole("combobox", { name: "Product" }))
  await user.click(await screen.findByRole("option", { name: "widget" }))
  await user.click(screen.getByRole("combobox", { name: "Sort" }))
  await user.click(await screen.findByRole("option", { name: "Oldest first" }))
  expect(Object.fromEntries(new URLSearchParams(location.search))).toMatchObject({ tab: "todos", product: "widget", sort: "oldest" })
  cleanup()
  render(<App />)
  expect(await screen.findByRole("button", { name: /^To-dos \d/ })).toHaveAttribute("aria-pressed", "true")
  expect(screen.getByRole("combobox", { name: "Sort" })).toHaveTextContent("Oldest first")
  expect(screen.getByRole("combobox", { name: "Product" })).toHaveTextContent("widget")
  await user.click(screen.getByRole("button", { name: "Asks 3" }))
  expect(entries()).toHaveLength(2)
})

test("the age filter keeps the cards older than 7 or 14 days, and the product filter one product's", async () => {
  const user = userEvent.setup()
  const items = decisionList()
  items[1] = { ...items[1], age_secs: 15 * 86400 }
  items[2] = { ...items[2], age_secs: 9 * 86400 }
  feed = decisionsFeed({ items })
  history.replaceState(null, "", "/inbox")
  render(<App />)
  await screen.findByRole("listbox", { name: "Waiting on you" })
  await user.click(screen.getByRole("combobox", { name: "Age" }))
  await user.click(screen.getByRole("option", { name: "Over 7 days" }))
  expect(location.search).toContain("age=7")
  expect(entries()).toEqual(["widget: react 20 upgrade", "Pick a release name"])
  await user.click(screen.getByRole("combobox", { name: "Age" }))
  await user.click(screen.getByRole("option", { name: "Over 14 days" }))
  expect(entries()).toEqual(["Pick a release name"])
  await user.click(screen.getByRole("combobox", { name: "Age" }))
  await user.click(screen.getByRole("option", { name: "Any age" }))
  expect(entries()).toHaveLength(3)
  await user.click(screen.getByRole("combobox", { name: "Product" }))
  await user.click(await screen.findByRole("option", { name: "widget" }))
  expect(entries()).toEqual(["widget#31: migration renames a column", "widget: react 20 upgrade"])
})

test("routine notices stay out of the asks and the Asks count; the Notices tab lists them", async () => {
  const user = userEvent.setup()
  await open()
  expect(screen.queryByRole("listbox", { name: "Routine notices" })).toBeNull()
  expect(screen.getByRole("heading", { name: /Waiting on you/ })).toHaveTextContent("3")
  await user.click(screen.getByRole("button", { name: "Notices 1" }))
  expect(screen.getByRole("link", { name: "Open Activity" })).toHaveAttribute("href", "/activity")
  expect(screen.queryByRole("listbox", { name: "Routine notices" })).toBeNull()
  await user.click(screen.getByRole("button", { name: "Show notices here" }))
  const routine = screen.getByRole("listbox", { name: "Routine notices" })
  expect(within(routine).getByRole("option")).toHaveTextContent("widget#30 landed")
  await user.click(screen.getByRole("button", { name: "Asks 3" }))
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
  await user.click(screen.getByRole("button", { name: "Notices 2" }))
  await user.click(screen.getByRole("button", { name: "Show notices here" }))
  expect(screen.getByText(/1 landed, 1 talk answered/)).toBeInTheDocument()
  const talk = within(screen.getByRole("listbox", { name: "Routine notices" })).getByRole("option", { name: /Talk 0a1b2c3d/ })
  expect(talk).toHaveTextContent("talk answered")
})

test("with no routine notices it says so", async () => {
  const user = userEvent.setup()
  feed = decisionsFeed({ items: decisionList().filter((d) => !d.routine) })
  await open()
  await user.click(screen.getByRole("button", { name: "Notices 0" }))
  expect(screen.getByText("No routine notices.")).toBeInTheDocument()
})

test("an answer says it is sending at once, and says it is answered only once cel has said so", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  await open()
  await user.click(within(card()).getByRole("button", { name: "Choose this" }))
  expect(screen.getByText("Sending: widget#31: migration renames a column.")).toBeInTheDocument()
  expect(screen.queryByText(/^Answered:/)).toBeNull()
  resolve()
  expect(await screen.findByText("Answered: widget#31: migration renames a column")).toBeInTheDocument()
  expect(posts.filter((p) => p.url === "/api/decide")).toHaveLength(1)
})

test("a refused answer comes back to its place with cel's reason, and says it was not sent", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  reply = { status: 409, text: "not recorded: already answered, or no such decision" }
  await open()
  await user.click(within(card()).getByRole("button", { name: "Choose this" }))
  expect(screen.getByText("Sending: widget#31: migration renames a column.")).toBeInTheDocument()
  resolve()
  expect(await screen.findByText("Not sent: widget#31: migration renames a column")).toBeInTheDocument()
  expect(within(card()).getByRole("alert")).toHaveTextContent("Not sent: not recorded: already answered, or no such decision")
  expect(within(card()).getByRole("button", { name: "Choose this" })).toBeEnabled()
})

test("when cel gives no answer, the card comes back and the page says it does not know whether it was sent", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  fail = true
  await open()
  await user.click(within(card()).getByRole("button", { name: "Choose this" }))
  expect(screen.getByText("Sending: widget#31: migration renames a column.")).toBeInTheDocument()
  resolve()
  await waitFor(() => expect(screen.getAllByText("Not sure it was done: the dashboard did not answer. Reading it again.").length).toBeGreaterThan(0))
  expect(within(card()).getByRole("alert")).toHaveTextContent("Not sure it was done: the dashboard did not answer. Reading it again.")
  expect(screen.queryByText(/^Not sent:/)).toBeNull()
  expect(screen.queryByText(/^Answered:/)).toBeNull()
  expect(within(card()).getByRole("button", { name: "Choose this" })).toBeInTheDocument()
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
// do instead, and its three answers - Make a task, Not for me (with a
// reason), Already done - each posted as action "todo". The board's Kind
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
  await open()
  // to-dos are not asks: they have a tab of their own
  expect(entries()).toEqual(["Pick a release name"])
  await user.click(screen.getByRole("button", { name: "To-dos 3" }))
  const list = screen.getByRole("listbox", { name: "To-dos waiting on you" })
  const first = within(list).getAllByRole("option")[0]
  expect(first).toHaveTextContent("Do the three dashboard steps")
  expect(first).toHaveTextContent("to-do")
  const c = card()
  expect(within(c).getByText("to-do")).toBeInTheDocument()
  expect(within(c).getByText("blocking work")).toBeInTheDocument()
  expect(c).toHaveTextContent("Why only you can do thisProduction payments need three steps")
  expect(c).toHaveTextContent("Suggested actionFinish the three steps in the payment dashboard")
  expect(within(c).getByRole("link", { name: "https://example.invalid/provider-steps" })).toHaveAttribute("href", "https://example.invalid/provider-steps")
  expect(within(c).queryByRole("radiogroup")).not.toBeInTheDocument()
  for (const name of ["Choose this", "In my own words", "No longer needed"]) {
    expect(within(c).queryByRole("button", { name })).not.toBeInTheDocument()
  }
  for (const name of ["Done", "Make it a task", "Later", "Not for me"]) {
    expect(within(c).getByRole("button", { name })).toBeEnabled()
  }

  await user.click(within(c).getByRole("button", { name: "Done" }))
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0].url).toBe("/api/decide")
  expect(posts[0].headers).toMatchObject({ "x-cel-csrf": "page-token-123" })
  expect(posts[0].body).toEqual({ id: "5001", action: "todo", outcome: "done" })
  expect(await screen.findByText("Done: Do the three dashboard steps")).toBeInTheDocument()

  // the title is what to do when it names no action
  await user.click(within(list).getByRole("option", { name: /Sign the hosting terms/ }))
  expect(card()).toHaveTextContent("Suggested actionSign the hosting terms")
  await user.click(within(card()).getByRole("button", { name: "Not for me" }))
  const send = within(card()).getByRole("button", { name: "Send" })
  expect(send).toBeDisabled()
  await user.type(within(card()).getByRole("textbox", { name: "Why it is not for you" }), "the lead signs those")
  await user.click(send)
  await waitFor(() => expect(posts).toHaveLength(2))
  expect(posts[1].body).toEqual({ id: "5002", action: "todo", outcome: "not_for_me", value: "the lead signs those" })

  await user.click(within(list).getByRole("option", { name: /Top up the credit/ }))
  await user.click(within(card()).getByRole("button", { name: "Make it a task" }))
  await waitFor(() => expect(posts).toHaveLength(3))
  expect(posts[2].body).toEqual({ id: "5003", action: "todo", outcome: "task" })
  expect(screen.getByText("No to-dos are waiting on you.")).toBeInTheDocument()
})

test("a to-do's suggested action shows its command as code, and Later puts it off", async () => {
  const user = userEvent.setup()
  feed = decisionsFeed({
    items: [{ id: "5101", workspace: "alpha", title: "Add the key", asker: "widget-orch", age_secs: 300, options: [], todo: true, happened: "The provider key is only in your account, so only you can add it here.", action: "Run `cel secrets add provider` on the box" }],
  })
  history.replaceState(null, "", "/inbox?tab=todos")
  render(<App />)
  await screen.findByRole("listbox", { name: "To-dos waiting on you" })
  expect(within(card()).getByText("cel secrets add provider").tagName).toBe("CODE")
  await user.click(within(card()).getByRole("button", { name: "Later" }))
  await user.click(within(card()).getByRole("button", { name: "Tomorrow, 09:00" }))
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0].body).toEqual({ id: "5101", action: "defer", value: "tomorrow" })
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
  await open("/inbox?group=checkpoint-labels")
  expect(entries()).toEqual(["Checkpoint: label the change as risk"])
  expect(screen.getByText("Showing only the risk checks.")).toBeInTheDocument()
  expect(screen.getByRole("link", { name: "Show everything in the Inbox" })).toHaveAttribute("href", "/inbox")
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
  expect(await within(card()).findByRole("alert")).toHaveTextContent("Not sure it was done: the dashboard did not answer. Reading it again.")
  expect(screen.queryByText(/connection refused/)).toBeNull()
})

test("a single answer cel refuses comes back with its reason, and is not a not-sure", async () => {
  const user = userEvent.setup()
  await open()
  vi.mocked(fetch).mockImplementationOnce(async () => new Response("the question moved on: option 1 is now another", { status: 503, headers: { "x-cel-outcome": "refused" } }))
  await user.click(within(card()).getByRole("button", { name: "Choose this" }))
  expect(await within(card()).findByRole("alert")).toHaveTextContent("Not sent: the question moved on: option 1 is now another")
  expect(within(card()).queryByText(/not sure/i)).toBeNull()
  // and he can answer again: the same answer goes out a second time
  const posts = () => vi.mocked(fetch).mock.calls.filter(([url]) => url === "/api/decide").map(([, init]) => String(init?.body))
  expect(posts()).toHaveLength(1)
  await user.click(within(card()).getByRole("button", { name: "Choose this" }))
  await waitFor(() => expect(posts()).toHaveLength(2))
  expect(posts()[1]).toBe(posts()[0])
})

test("a bulk answer the whole request of which cel refuses brings every card back with the reason, and says nothing is not sure", async () => {
  const user = userEvent.setup()
  const titles = ["case 000", "case 001"]
  feed = decisionsFeed({ items: titles.map((t, i) => pick(`${1500 + i}`, t)) })
  await open()
  await user.click(screen.getByRole("button", { name: "Select several" }))
  for (const t of titles) await user.click(chosen(t))
  const inner = vi.mocked(fetch).getMockImplementation()!
  vi.mocked(fetch).mockImplementation(async (url, init) => {
    if (url === "/api/decide-bulk") return new Response("the box is paused by its owner", { status: 503, headers: { "x-cel-outcome": "refused" } })
    return inner(url, init)
  })
  await user.click(within(bar()).getByRole("button", { name: "Put off until tomorrow" }))
  expect(await screen.findByText("Put off until tomorrow: 0 done; not done: case 000: the box is paused by its owner; case 001: the box is paused by its owner")).toBeInTheDocument()
  expect(screen.queryByText(/not sure/i)).toBeNull()
  expect(screen.getAllByText("case 000").length).toBeGreaterThan(0)
  expect(screen.getAllByText("case 001").length).toBeGreaterThan(0)
})

test("a batch with one done, one refused, one unknown and one missing from the results names the refused and the not-known cards, and only the done one leaves", async () => {
  const user = userEvent.setup()
  const titles = ["case 000", "case 001", "case 002", "case 003"]
  feed = decisionsFeed({ items: titles.map((t, i) => pick(`${1500 + i}`, t)) })
  await open()
  await user.click(screen.getByRole("button", { name: "Select several" }))
  for (const t of titles) await user.click(chosen(t))
  const inner = vi.mocked(fetch).getMockImplementation()!
  vi.mocked(fetch).mockImplementation(async (url, init) => {
    if (url === "/api/decide-bulk") {
      return Response.json({
        results: [
          { id: "1500", ok: true },
          { id: "1501", ok: false, error: "not recorded: already answered, or no such decision", outcome: "refused" },
          { id: "1502", ok: false, error: "Not sure it was done: the dashboard did not answer. Reading it again.", outcome: "unknown" },
        ],
      })
    }
    return inner(url, init)
  })
  await user.click(within(bar()).getByRole("button", { name: "Put off until tomorrow" }))
  expect(await screen.findByText("Put off until tomorrow: 1 done; not done: case 001: not recorded: already answered, or no such decision; not known, so it may or may not have been recorded: case 002; case 003. Reading them again.")).toBeInTheDocument()
  expect(screen.queryByText("Not sent: case 001")).toBeNull()
})

test("a delayed refusal restores the question, count and reason after the next card opened", async () => {
  const user = userEvent.setup()
  await open()
  let refuse!: (response: Response) => void
  const pending = new Promise<Response>((resolve) => { refuse = resolve })
  vi.mocked(fetch).mockImplementationOnce(() => pending)
  await user.click(within(card()).getByRole("button", { name: "Choose this" }))
  expect(card()).not.toHaveTextContent("widget#31: migration renames a column")
  expect(screen.getByText("2 waiting on you · Oldest: 3 d")).toBeInTheDocument()
  refuse(new Response("recommendation changed", { status: 409 }))
  expect(await screen.findByRole("alert")).toHaveTextContent("Not sent: recommendation changed")
  expect(card()).toHaveTextContent("widget#31: migration renames a column")
  expect(screen.getByText("3 waiting on you · Oldest: 3 d")).toBeInTheDocument()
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
  expect(screen.getByText(`Sending: ${title}.`)).toBeInTheDocument()
  expect(screen.queryByText(`Answered: ${title}`)).toBeNull()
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
  await open("/inbox?ws=beta")
  expect(asked).toContain("/api/v2/decisions?ws=beta")
  expect(entries()).toEqual(["Pick a release name"])
  expect(within(screen.getByRole("listbox", { name: "Waiting on you" })).getByRole("option")).not.toHaveTextContent("beta ·")
})

test("decisions that cannot be read are unknown, never nothing waiting", async () => {
  feed = decisionsFeed({ items: null, unavailable: ["decisions"] })
  history.replaceState(null, "", "/inbox")
  render(<App />)
  expect(await screen.findByText("Decisions could not be read, so what waits on you is unknown.")).toBeInTheDocument()
  expect(screen.queryByText(/are waiting on you/)).toBeNull()
  feed = new Error("connection refused")
  cleanup()
  render(<App />)
  expect(await screen.findByText(/The dashboard server did not answer \(connection refused\)/)).toBeInTheDocument()
})

test("nothing waiting is said once the feed has been read", async () => {
  feed = decisionsFeed({ items: [] })
  history.replaceState(null, "", "/inbox")
  render(<App />)
  expect(await screen.findByText("No asks are waiting on you.")).toBeInTheDocument()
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

test("the Inbox opens on one short line; the how-to text and the keys are behind the ?", async () => {
  const user = userEvent.setup()
  await open()
  expect(screen.getByText(/^One at a time\./)).toBeInTheDocument()
  expect(screen.getByText(/R takes the recommendation/)).not.toBeVisible()
  await user.click(screen.getByRole("button", { name: "About the Inbox" }))
  expect(await screen.findByText(/R takes the recommendation, D puts it off, X says it is not for you, 1 to 9 pick an option/)).toBeVisible()
  expect(screen.getByText(/An ask says what happened, the choice, what each option does/)).toBeVisible()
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

  // the title's ? is the first stop after the heading, then the page's controls as before
  await user.tab()
  expect(screen.getByRole("button", { name: "About the Inbox" })).toHaveFocus()
  await user.tab()
  await user.tab()
  await user.tab()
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
  const components = agent.snapshot().filter((entry) => !entry.offPage && entry.component !== "more" && entry.component !== "closed")
  for (const entry of components) expect(entry.label, `${entry.component} ${entry.ref} has no name`).toBeTruthy()
  const labels = components.map((entry) => entry.label)
  for (const label of ["Age", "Product", "Waiting on you", "Next", "Choose this", "Go with the recommendation", "Later", "In my own words", "Already done", "No longer needed", "Not for me"]) {
    expect(labels, `${label} is missing from the snapshot`).toContain(label)
  }

  let result = await agent.act({ steps: [{ ref: "Age", action: "setValue", args: ["7"] }] })
  expect(result.ok, result.error?.message).toBe(true)
  expect(screen.getByText("None of them matches these filters.")).toBeInTheDocument()
  result = await agent.act({ steps: [{ ref: "Age", action: "setValue", args: ["any"] }] })
  expect(result.ok, result.error?.message).toBe(true)
  result = await agent.act({ steps: [{ ref: "Next", action: "press" }] })
  expect(result.ok, result.error?.message).toBe(true)
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("widget: react 20 upgrade")

  const choose = { steps: [{ ref: "Choose this", action: "press" }] }
  expect((await agent.act(choose)).ok).toBe(false)
  expect(posts).toHaveLength(0)
  // the answer is held until the test lets it go: the agent's act waits for the press's own answer, so its settling is
  // decided here, not by how fast the box answers
  const { promise: held, resolve: release } = Promise.withResolvers<void>()
  gate = held
  approve = true
  const acting = agent.act(choose)
  await waitFor(() => expect(posts.filter((p) => p.url === "/api/decide")).toHaveLength(1))
  release()
  result = await acting
  expect(result.ok, result.error?.message).toBe(true)
  await waitFor(() => expect(posts).toHaveLength(2))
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

// --- the Inbox's keys and its Deferred tab (b124) -------------------------------------------------------------------

test("R takes the recommendation at once and the next card opens", async () => {
  const user = userEvent.setup()
  await open()
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("widget#31")
  await user.keyboard("r")
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0].body).toEqual({ id: "1001", action: "answer", option: 1, label: "Split it", ifRecommended: 1 })
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("widget: react 20 upgrade")
  expect(screen.getByText("Answered with the recommendation: widget#31: migration renames a column")).toBeInTheDocument()
})

test("a group takes the recommended label for each member; a card with no recommendation ignores R", async () => {
  const user = userEvent.setup()
  await open()
  await user.keyboard("j")
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("react 20 upgrade")
  await user.keyboard("r")
  await waitFor(() => expect(posts).toHaveLength(2))
  expect(posts.map((p) => p.body)).toEqual([
    { id: "1003", action: "answer", option: 1, label: "Upgrade", ifRecommended: 1 },
    { id: "1004", action: "answer", option: 2, label: "Upgrade" },
  ])
  cleanup()
  posts.length = 0
  feed = decisionsFeed({ items: [{ id: "7001", workspace: "alpha", title: "No view", asker: "widget-orch", age_secs: 60, options: [{ label: "A" }, { label: "B" }] }] })
  await open()
  expect(within(card()).queryByRole("button", { name: "Go with the recommendation" })).toBeNull()
  await user.keyboard("r")
  expect(posts).toHaveLength(0)
})

test("R on a group whose member recommends another option answers none of it: that member would be recorded as recommending what it never did", async () => {
  const user = userEvent.setup()
  // 1004 recommends Hold (its option 1) while the group's lead recommends Upgrade
  feed = decisionsFeed({ items: decisionList().map((d) => (d.id === "1004" ? { ...d, recommended: 1 } : d)) })
  await open()
  await user.keyboard("j")
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("react 20 upgrade")
  expect(screen.queryByText(/answer them one by one/)).toBeNull()
  await user.keyboard("r")
  await new Promise((r) => setTimeout(r, 300))
  expect(posts).toHaveLength(0)
  // and the card says why, in one line, instead of doing nothing
  expect(within(card()).getByText("Not answered together: 1 of 2 recommends another option - answer them one by one.")).toBeInTheDocument()
  cleanup()
  // a member recommending the same option is answered with its own check
  feed = decisionsFeed({ items: decisionList().map((d) => (d.id === "1004" ? { ...d, recommended: 2 } : d)) })
  await open()
  await user.keyboard("j")
  await user.keyboard("r")
  await waitFor(() => expect(posts).toHaveLength(2))
  expect(posts.map((p) => p.body)).toEqual([
    { id: "1003", action: "answer", option: 1, label: "Upgrade", ifRecommended: 1 },
    { id: "1004", action: "answer", option: 2, label: "Upgrade", ifRecommended: 2 },
  ])
})

// The reason names what each member that held R back has: a member with the label twice is not "no option with it".
test("R's refusal names each cause: a member with the recommended label twice, and one with none", async () => {
  const user = userEvent.setup()
  feed = decisionsFeed({
    items: decisionList().map((d) => (d.id === "1004" ? { ...d, options: [{ label: "Upgrade" }, { label: "Upgrade" }], recommended: 1 } : d)),
  })
  await open()
  await user.keyboard("j")
  await user.keyboard("r")
  await new Promise((r) => setTimeout(r, 300))
  expect(posts).toHaveLength(0)
  expect(within(card()).getByText('Not answered together: 1 of 2 has "Upgrade" more than once - answer them one by one.')).toBeInTheDocument()
  cleanup()
  feed = decisionsFeed({ items: decisionList().map((d) => (d.id === "1004" ? { ...d, options: [{ label: "Hold" }, { label: "Wait" }] } : d)) })
  await open()
  await user.keyboard("j")
  await user.keyboard("r")
  await new Promise((r) => setTimeout(r, 300))
  expect(posts).toHaveLength(0)
  expect(within(card()).getByText('Not answered together: 1 of 2 has no option "Upgrade" - answer them one by one.')).toBeInTheDocument()
})

test("R's refusal goes when the group changes under it", async () => {
  vi.useFakeTimers({ shouldAdvanceTime: true })
  const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime })
  feed = decisionsFeed({ items: decisionList().map((d) => (d.id === "1004" ? { ...d, recommended: 1 } : d)) })
  await open()
  await user.keyboard("j")
  await user.keyboard("r")
  expect(await within(card()).findByText(/Not answered together/)).toBeInTheDocument()
  feed = decisionsFeed({ items: decisionList().map((d) => (d.id === "1004" ? { ...d, recommended: 2 } : d)) })
  await act(() => vi.advanceTimersByTimeAsync(9000))
  await waitFor(() => expect(within(card()).queryByText(/Not answered together/)).toBeNull())
})

test("1 to 9 answer with that option at once; a number with no option does nothing", async () => {
  const user = userEvent.setup()
  await open()
  await user.keyboard("9")
  expect(posts).toHaveLength(0)
  await user.keyboard("2")
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0].body).toEqual({ id: "1001", action: "answer", option: 2, label: "Merge as it is" })
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("widget: react 20 upgrade")
})

test("X says an ask is not for me and the next card opens; typing keeps the letters", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(within(card()).getByRole("button", { name: "In my own words" }))
  await user.type(within(card()).getByRole("textbox", { name: "Your answer" }), "rx1")
  expect(posts).toHaveLength(0)
  await user.click(within(card()).getByRole("button", { name: "Close" }))
  screen.getByRole("heading", { level: 1 }).focus()
  await user.keyboard("x")
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0].body).toEqual({ id: "1001", action: "drop", value: "not for me" })
})

test("g then r goes to Runs and does not take the recommendation", async () => {
  const user = userEvent.setup()
  await open()
  const inbox = vi.mocked(fetch).getMockImplementation()!
  vi.mocked(fetch).mockImplementation(async (url, init) =>
    String(url).startsWith("/api/v2/runs") ? Response.json(runsFeed()) : String(url) === "/api/v2/shared" ? Response.json(sharedFeed()) : inbox(url, init),
  )
  await user.keyboard("gr")
  expect(location.pathname).toBe("/runs")
  expect(posts).toHaveLength(0)
  await screen.findByRole("heading", { level: 1, name: "Runs" })
  await waitFor(() => expect(vi.mocked(fetch).mock.calls.some(([u]) => String(u).startsWith("/api/v2/runs"))).toBe(true))
  await act(async () => {})
})

test("D opens the choices of when; each sends defer with its time, and a PR's landing is one of them", async () => {
  const user = userEvent.setup()
  await open()
  await user.keyboard("d")
  const group = within(card()).getByRole("group", { name: "Put it off until" })
  expect(within(group).getByRole("button", { name: "In 3 hours" })).toBeInTheDocument()
  expect(within(group).getByRole("button", { name: "Next week, Monday 09:00" })).toBeInTheDocument()
  await user.click(within(group).getByRole("button", { name: "When widget#31 lands" }))
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0].body).toEqual({ id: "1001", action: "defer", value: "landed:widget#31" })
  await user.keyboard("d")
  await user.click(within(card()).getByRole("button", { name: "Tomorrow, 09:00" }))
  // the two asks that share a key are put off together
  await waitFor(() => expect(posts).toHaveLength(3))
  expect(posts.slice(1).map((p) => p.body)).toEqual([
    { id: "1003", action: "defer", value: "tomorrow" },
    { id: "1004", action: "defer", value: "tomorrow" },
  ])
  // and an exact time
  await user.keyboard("d")
  await user.type(within(card()).getByLabelText("Or at a time"), "2026-12-20T14:30")
  await user.click(within(card()).getByRole("button", { name: "Put off until then" }))
  await waitFor(() => expect(posts).toHaveLength(4))
  expect(posts[3].body).toMatchObject({ action: "defer", value: "2026-12-20T14:30" })
})

test("a defer the server refuses brings the card back with the reason", async () => {
  const user = userEvent.setup()
  reply = { status: 409, text: "widget#31 has already landed - answer it instead" }
  await open()
  await user.keyboard("d")
  await user.click(within(card()).getByRole("button", { name: "Tomorrow, 09:00" }))
  expect(await screen.findByText("Not sent: widget#31 has already landed - answer it instead")).toBeInTheDocument()
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("widget#31")
})

test("the Deferred tab says what was put off and when it comes back; it is answerable and not an ask", async () => {
  const user = userEvent.setup()
  feed = decisionsFeed({
    items: decisionList().slice(0, 1),
    deferred: [
      { ...decisionList()[1], deferred: true, deferred_back: "Thu 17 Dec 09:00", deferred_why: "After the release" },
      { ...decisionList()[2], id: "1010", title: "Wait for the PR", deferred: true, deferred_back: "when widget#31 lands" },
    ],
  })
  await open()
  expect(entries()).toEqual(["widget#31: migration renames a column"])
  await user.click(screen.getByRole("button", { name: "Deferred 2" }))
  const list = screen.getByRole("listbox", { name: "Put off until later" })
  const rows = within(list).getAllByRole("option")
  expect(rows[0]).toHaveTextContent("Pick a release name")
  expect(rows[0]).toHaveTextContent("back Thu 17 Dec 09:00")
  expect(rows[1]).toHaveTextContent("back when widget#31 lands")
  expect(card()).toHaveTextContent("Put off until Thu 17 Dec 09:00. After the release. It comes back to Asks then; you can still answer it now.")
  await user.click(within(card()).getByRole("radio", { name: "Comet" }))
  await user.click(within(card()).getByRole("button", { name: "Choose this" }))
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0].body).toEqual({ id: "1002", action: "answer", option: 1, label: "Comet" })
})

test("a card that came back shows its new age and when it was first asked", async () => {
  feed = decisionsFeed({ items: [{ ...decisionList()[1], age_secs: 300, asked_secs: 69 * 86400, returned: "2026-12-05T09:55:00+00:00" }] })
  const list = await open()
  expect(within(list).getAllByRole("option")[0]).toHaveTextContent("5 min · back; first asked 69 d ago")
})

test("the Asks tab opened by ?tab= and a link to a deferred card open where the card is", async () => {
  feed = decisionsFeed({ items: [], deferred: [{ ...decisionList()[1], deferred: true, deferred_back: "tomorrow" }] })
  history.replaceState(null, "", "/inbox?card=1002")
  render(<App />)
  // the tab exists as soon as the feed does; the link moves to it once it finds the card there
  const deferred = await screen.findByRole("button", { name: "Deferred 1" })
  await waitFor(() => expect(deferred).toHaveAttribute("aria-pressed", "true"))
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("Pick a release name")
})

// Cards for the select mode: a recommendation is the option number the asker recommends, none is left out.
const pick = (id: string, title: string, recommended?: number) => ({
  id,
  workspace: "alpha",
  title,
  asker: "widget-orch",
  age_secs: 600,
  options: [{ label: "Upgrade" }, { label: "Hold" }],
  ...(recommended ? { recommended } : {}),
})
const chosen = (title: string) => screen.getByRole("option", { name: new RegExp(`^${title}`) })
const bar = () => screen.getByRole("region", { name: "Picked cards" })
const batches = () => posts.filter((p) => p.url === "/api/decide-bulk")

test("select three cards and put them off until tomorrow: one batch request with their three ids; the two that went leave, the refused one stays with its reason", async () => {
  const user = userEvent.setup()
  feed = decisionsFeed({ items: [pick("1101", "first ask"), pick("1102", "second ask"), pick("1103", "third ask")] })
  batchRefusal = { "1103": "already answered" }
  await open()
  await user.click(screen.getByRole("button", { name: "Select several" }))
  for (const title of ["first ask", "second ask", "third ask"]) await user.click(chosen(title))
  expect(screen.getByText("3 selected")).toBeInTheDocument()
  await user.click(within(bar()).getByRole("button", { name: "Put off until tomorrow" }))
  await waitFor(() => expect(batches()).toHaveLength(1))
  expect(batches()[0].body).toEqual({
    items: [
      { id: "1101", action: "defer", value: "tomorrow" },
      { id: "1102", action: "defer", value: "tomorrow" },
      { id: "1103", action: "defer", value: "tomorrow" },
    ],
  })
  expect(entries()).toEqual(["third ask"])
  expect(await screen.findByText(/third ask: already answered/)).toBeInTheDocument()
})

test("go with the recommendation on two selected cards: each is answered with its own recommended option", async () => {
  const user = userEvent.setup()
  feed = decisionsFeed({ items: [pick("1201", "rec two", 2), pick("1202", "rec one", 1), pick("1203", "no rec")] })
  await open()
  await user.click(screen.getByRole("button", { name: "Select several" }))
  await user.click(chosen("rec two"))
  await user.click(chosen("rec one"))
  await user.click(within(bar()).getByRole("button", { name: "Go with the recommendation" }))
  await waitFor(() => expect(batches()).toHaveLength(1))
  expect(batches()[0].body).toEqual({
    items: [
      { id: "1201", action: "answer", option: 2, label: "Hold", ifRecommended: 2 },
      { id: "1202", action: "answer", option: 1, label: "Upgrade", ifRecommended: 1 },
    ],
  })
  expect(entries()).toEqual(["no rec"])
})

test("a selected card with no recommendation makes going with the recommendation unavailable for the selection, and says why; Esc clears the selection", async () => {
  const user = userEvent.setup()
  feed = decisionsFeed({ items: [pick("1301", "rec card", 1), pick("1302", "no rec card")] })
  await open()
  await user.click(screen.getByRole("button", { name: "Select several" }))
  await user.click(chosen("rec card"))
  expect(within(bar()).getByRole("button", { name: "Go with the recommendation" })).toBeEnabled()
  await user.click(chosen("no rec card"))
  expect(within(bar()).getByRole("button", { name: "Go with the recommendation" })).toBeDisabled()
  expect(screen.getByText(/1 selected card has no recommendation/)).toBeInTheDocument()
  await user.keyboard("{Escape}")
  expect(screen.queryByText("2 selected")).toBeNull()
  expect(batches()).toHaveLength(0)
})

test("Select several: a group whose member recommends another option is refused for the recommendation, and the reason names both causes", async () => {
  const user = userEvent.setup()
  feed = decisionsFeed({ items: decisionList().map((d) => (d.id === "1004" ? { ...d, recommended: 1 } : d)) })
  await open()
  await user.click(screen.getByRole("button", { name: "Select several" }))
  await user.click(chosen("widget: react 20 upgrade"))
  expect(within(bar()).getByRole("button", { name: "Go with the recommendation" })).toBeDisabled()
  expect(
    screen.getByText("1 selected group has a card in it that recommends another option, has no option with the recommended label, or has that label more than once."),
  ).toBeInTheDocument()
})

// The recommendation the owner was shown travels with the answer: a re-ask that moved it since is refused by cel, the
// card keeps the words cel gave, and it shows the recommendation it has now.
test("R sends the recommendation it showed; a re-ask since is refused and the card shows what it recommends now", async () => {
  const user = userEvent.setup()
  await open()
  expect(within(card()).getByRole("radio", { name: "Split it recommended" })).toBeInTheDocument()
  feed = decisionsFeed({ items: [{ ...decisionList()[0], recommended: 2 }, ...decisionList().slice(1)] })
  reply = { status: 409, text: 'the question changed - it recommended option 1, and now recommends option 2 "Merge as it is" - look again and choose' }
  await user.keyboard("r")
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0].body).toEqual({ id: "1001", action: "answer", option: 1, label: "Split it", ifRecommended: 1 })
  expect(await within(card()).findByRole("alert")).toHaveTextContent("Not sent: the question changed - it recommended option 1, and now recommends option 2")
  await waitFor(() => expect(within(card()).getByRole("radio", { name: "Merge as it is recommended" })).toBeInTheDocument())
  expect(within(card()).queryByRole("radio", { name: "Split it recommended" })).toBeNull()
})

test("Go with the recommendation from the bar sends what each card showed; a card re-asked since is refused and shows its new recommendation", async () => {
  const user = userEvent.setup()
  feed = decisionsFeed({ items: [pick("1401", "rec two", 2), pick("1402", "rec one", 1)] })
  await open()
  await user.click(screen.getByRole("button", { name: "Select several" }))
  await user.click(chosen("rec two"))
  await user.click(chosen("rec one"))
  // rec two is re-asked to recommend Upgrade before the owner clicks
  feed = decisionsFeed({ items: [pick("1401", "rec two", 1), pick("1402", "rec one", 1)] })
  batchRefusal = { "1401": 'the question changed - it recommended option 2, and now recommends option 1 "Upgrade" - look again and choose' }
  await user.click(within(bar()).getByRole("button", { name: "Go with the recommendation" }))
  await waitFor(() => expect(batches()).toHaveLength(1))
  expect(batches()[0].body).toEqual({
    items: [
      { id: "1401", action: "answer", option: 2, label: "Hold", ifRecommended: 2 },
      { id: "1402", action: "answer", option: 1, label: "Upgrade", ifRecommended: 1 },
    ],
  })
  expect(await screen.findByText(/rec two: the question changed - it recommended option 2, and now recommends option 1/)).toBeInTheDocument()
  await waitFor(() => expect(within(card()).getByRole("radio", { name: "Upgrade recommended" })).toBeInTheDocument())
})

test("a grouped answer refused first and unanswered second is not known, and says how many were sent and why one was refused", async () => {
  const user = userEvent.setup()
  feed = grouped([{ id: "2001", options: ["Upgrade", "Hold"] }, { id: "2002", options: ["Upgrade", "Hold"] }])
  await open()
  const inner = vi.mocked(fetch).getMockImplementation()!
  let decide = 0
  vi.mocked(fetch).mockImplementation(async (url, init) => {
    if (url === "/api/decide" && ++decide === 1) return new Response("not recorded: already answered, or no such decision", { status: 409 })
    if (url === "/api/decide" && decide === 2) throw new TypeError("Failed to fetch")
    return inner(url, init)
  })
  await user.click(within(card()).getByRole("button", { name: "Choose this" }))
  await waitFor(() => expect(decide).toBe(2))
  await waitFor(() => expect(within(card()).getByRole("alert")).toHaveTextContent("Not sure it was done: the dashboard did not answer. Reading it again."))
  expect(within(card()).getByRole("alert")).toHaveTextContent("not recorded: already answered, or no such decision")
  expect(within(card()).getByRole("alert")).not.toHaveTextContent("Not sent:")
})

test("a batch with one card refused and one part unanswered gives each card its own outcome, and the line counts done, not done and not known", async () => {
  const user = userEvent.setup()
  const titles = Array.from({ length: 101 }, (_, i) => `case ${String(i).padStart(3, "0")}`)
  feed = decisionsFeed({ items: titles.map((t, i) => pick(`${1500 + i}`, t)) })
  batchRefusal = { "1500": "not recorded: already answered, or no such decision" }
  await open()
  await user.click(screen.getByRole("button", { name: "Select several" }))
  for (const t of titles) await user.click(chosen(t))
  const inner = vi.mocked(fetch).getMockImplementation()!
  let decideBulk = 0
  vi.mocked(fetch).mockImplementation(async (url, init) => {
    if (url === "/api/decide-bulk" && ++decideBulk === 2) throw new TypeError("Failed to fetch")
    return inner(url, init)
  })
  await user.click(within(bar()).getByRole("button", { name: "Put off until tomorrow" }))
  expect(await screen.findByText("Put off until tomorrow: 99 done; not done: case 000: not recorded: already answered, or no such decision; not known, so it may or may not have been recorded: case 100. Reading them again.")).toBeInTheDocument()
}, 60000)

// The server takes at most 100 answers a request, so 101 picked cards go as a batch of 100 and then one; the second waits
// for the first to land, and the count sent shows meanwhile.
test("more than 100 picked cards go in batches of 100, with the count sent shown as each batch lands", async () => {
  const user = userEvent.setup()
  const titles = Array.from({ length: 101 }, (_, i) => `case ${String(i).padStart(3, "0")}`)
  feed = decisionsFeed({ items: titles.map((t, i) => pick(`${1500 + i}`, t)) })
  await open()
  await user.click(screen.getByRole("button", { name: "Select several" }))
  for (const t of titles) await user.click(chosen(t))
  expect(screen.getByText("101 selected")).toBeInTheDocument()
  // the second request is held until the test lets it go
  const inner = vi.mocked(fetch).getMockImplementation()!
  const { promise: held, resolve: release } = Promise.withResolvers<void>()
  let decideBulk = 0
  vi.mocked(fetch).mockImplementation(async (url, init) => {
    if (url === "/api/decide-bulk" && ++decideBulk === 2) await held
    return inner(url, init)
  })
  await user.click(within(bar()).getByRole("button", { name: "Put off until tomorrow" }))
  expect(await screen.findByText("Sending: 100 of 101 sent.")).toBeInTheDocument()
  expect(batches()).toHaveLength(1)
  release()
  await waitFor(() => expect(batches()).toHaveLength(2))
  expect(batches()[0].body.items).toHaveLength(100)
  expect(batches()[1].body).toEqual({ items: [{ id: "1600", action: "defer", value: "tomorrow" }] })
  expect(await screen.findByText("Put off until tomorrow: 101 done")).toBeInTheDocument()
}, 60000)

test("a card the voice showed before the feed had it is selected once the feed catches up", async () => {
  vi.useFakeTimers({ shouldAdvanceTime: true })
  feed = decisionsFeed({ items: [decisionList()[0]] })
  history.replaceState(null, "", "/inbox?card=1002&shown=1")
  render(<App />)
  await screen.findByRole("listbox", { name: "Waiting on you" })
  expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("widget#31")
  feed = decisionsFeed({ items: [decisionList()[0], decisionList()[1]] })
  await act(() => vi.advanceTimersByTimeAsync(9000))
  await waitFor(() => expect(within(card()).getByRole("heading", { level: 2 })).toHaveTextContent("Pick a release name"))
})
