import { render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { createAgent } from "@ui-sdk/react/agent"
import { beforeEach, expect, test, vi } from "vitest"
import type { Home } from "../api"
import { App } from "../App"
import { accountsFeed, decisionsFeed, home, shellFeed } from "./fixture"
import { openFromPalette } from "./palette-open"

const agent = createAgent({ allow: () => true })
let feed: Home | Error = home()
let shell = shellFeed()
const asked: string[] = []

beforeEach(() => {
  feed = home()
  shell = shellFeed()
  asked.length = 0
  history.replaceState(null, "", "/")
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string) => {
      if (String(url).startsWith("/api/v2/shell")) return Response.json(shell)
      if (String(url).startsWith("/api/v2/accounts")) return Response.json(accountsFeed())
      if (String(url).startsWith("/api/v2/skills")) return new Response("not in this test", { status: 503 })
      asked.push(String(url))
      if (feed instanceof Error) throw feed
      const body = String(url).startsWith("/api/v2/decisions") ? decisionsFeed() : feed
      return new Response(JSON.stringify(body), { status: 200, headers: { "content-type": "application/json" } })
    })
  )
})

const ready = async () => {
  render(<App />)
  return screen.findByRole("region", { name: "Products" })
}
const rowOf = (region: HTMLElement, name: string) =>
  within(region).getByRole("rowheader", { name: new RegExp(name) }).closest("tr") as HTMLElement
const runningNames = () =>
  within(screen.getByRole("region", { name: "Running now" }))
    .getAllByRole("rowheader")
    .map((th) => th.getAttribute("title"))

test("home draws products, agents, PRs, needs-you and usage from the feed", async () => {
  const products = await ready()
  expect(asked).toContain("/api/v2/home?ws=all")

  const widget = rowOf(products, "widget")
  expect(widget).toHaveTextContent("alpha")
  expect(within(widget).getByText("working")).toHaveAttribute("data-status", "working")
  expect(widget).toHaveTextContent("claude-opus, 2 unread")
  expect(widget).toHaveTextContent("31 working")
  expect(widget).toHaveTextContent("2 open, 1 approved, 1 changes")
  const gadget = rowOf(products, "gadget")
  expect(gadget).toHaveTextContent("none")
  expect(gadget).toHaveTextContent("?")

  const summary = screen.getByRole("region", { name: "Summary" })
  expect(summary).toHaveTextContent("Needs you31 urgent, across 2 workspaces")
  expect(summary).toHaveTextContent("Agents running31 working, 1 blocked. 2 long-lived, 1 short-lived")
  expect(summary).toHaveTextContent("Open PRs21 approved, 1 with changes requested, 1 conflicting")
  expect(summary).toHaveTextContent("Usage1window at risk")

  expect(runningNames()).toEqual(["widget-pr-8-review", "widget-orch", "widget-docs"])
  expect(screen.getByRole("link", { name: "widget#7" })).toHaveAttribute("href", "https://example.invalid/pr/7")
  expect(screen.getByRole("meter", { name: "one@example.invalid Week" })).toHaveAttribute("aria-valuenow", "80")
  expect(screen.getByText("on pace for 130% before it resets")).toBeInTheDocument()
  expect(screen.getByRole("region", { name: "This box" })).toHaveTextContent("box-1")
  expect(screen.getByRole("link", { name: /^Inbox/ })).toHaveTextContent("3")
  expect(screen.getByRole("link", { name: /^Home/ })).toHaveAttribute("aria-current", "page")
  expect(screen.getByRole("link", { name: /^Inbox/ })).not.toHaveAttribute("aria-current")
  expect(screen.getByRole("link", { name: "Classic dashboard" })).toHaveAttribute("href", "/classic")
  expect(screen.getByRole("status")).toBeEmptyDOMElement()
})

test("a source still loading or unavailable is said, never drawn as none", async () => {
  feed = home({ loading: ["prs"], unavailable: ["usage", "prs:gadget"], usage: null, prs: [] })
  await ready()
  const status = screen.getByRole("status")
  expect(status).toHaveTextContent("Still reading open PRs.")
  expect(status).toHaveTextContent("Unavailable: usage, open PRs of gadget.")
  expect(screen.getByRole("region", { name: "Summary" })).toHaveTextContent("Open PRs?Reading the PR lists")
  expect(screen.getByRole("region", { name: "Open PRs" })).toHaveTextContent("Reading the PR lists.")
  expect(screen.getByRole("region", { name: "Usage" })).toHaveTextContent("cel quota could not be read.")
})

// A source still loading or unavailable is unknown everywhere it shows: never
// 0, none or "No ..." in the summary, the product rows or the panels.
const calm = (text: string) => [/\bnone\b/, /\bNo [a-z]/, /Nothing/].filter((re) => re.test(text))
const big = (title: string) =>
  within(screen.getByRole("region", { name: "Summary" })).getByRole("heading", { name: title }).parentElement!.querySelector(".big")!.textContent

test.each([
  { name: "the PR lists", over: { unavailable: ["prs"], prs: [] }, tile: "Open PRs" },
  { name: "the agent roster", over: { unavailable: ["agents"], agents: [] }, tile: "Agents running" },
  { name: "one repo's PRs", over: { unavailable: ["prs:widget"], prs: [] }, tile: "Open PRs" },
])("$name unavailable reads as unknown, never calm", async ({ over, tile }) => {
  const base = home()
  feed = home({
    ...over,
    products: base.products.map((p) => ({
      ...p,
      agent: "agents" in over ? (p.agent ? { ...p.agent, status: "unknown" } : null) : p.agent,
      agents: "agents" in over ? { total: 0, working: 0, blocked: 0 } : p.agents,
      prs: "prs" in over ? { open: 0, approved: 0, changes: 0, draft: 0, conflicting: 0 } : p.prs,
    })),
  } as Partial<Home>)
  await ready()
  expect(big(tile)).toBe("?")
  const products = screen.getByRole("region", { name: "Products" })
  const widget = rowOf(products, "widget")
  expect(calm(widget.textContent!), widget.textContent!).toEqual([])
  if ("agents" in over) {
    const [agent, count] = [...rowOf(products, "gadget").querySelectorAll("td")]
    expect(agent).toHaveTextContent("unknown")
    expect(count).toHaveTextContent("?")
    expect(within(widget).getByText("unknown")).toHaveAttribute("data-status", "unknown")
    expect(screen.getByRole("region", { name: "Running now" })).toHaveTextContent("could not be read")
    expect(calm(screen.getByRole("region", { name: "Running now" }).textContent!)).toEqual([])
  } else {
    expect(widget).toHaveTextContent("unknown")
    const prs = screen.getByRole("region", { name: "Open PRs" })
    expect(prs).toHaveTextContent(/unknown/)
    expect(calm(prs.textContent!)).toEqual([])
  }
  expect(calm(screen.getByRole("region", { name: "Summary" }).textContent!.replace("Nothing is waiting on you", ""))).toEqual([])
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
  const components = agent.snapshot().filter((entry) => !entry.offPage && entry.component !== "more")
  for (const entry of components) expect(entry.label, `${entry.component} ${entry.ref} has no name`).toBeTruthy()
  const labels = components.map((entry) => entry.label)
  for (const label of ["Workspace", "Screens", "Home", "Talk", "Classic dashboard", "See what needs you", "Show agents", "one@example.invalid Week"]) {
    expect(labels, `${label} is missing from the snapshot`).toContain(label)
  }
  // Rail links with a count carry it in their name ("Runs 2")
  for (const page of ["Runs", "Backlog", "Risk"])
    expect(labels.some((l) => l?.startsWith(`${page} `)), `${page} is missing from the snapshot`).toBe(true)

  const show = components.find((entry) => entry.label === "Show agents")!
  const short = show.items!.find((item) => item.label === "Short-lived")!
  let result = await agent.act({ steps: [{ ref: "Show agents", action: "setValue", args: [short.value] }] })
  expect(result.ok, result.error?.message).toBe(true)
  expect(runningNames()).toEqual(["widget-pr-8-review"])

  const found = await agent.query({ within: "Workspace", text: "beta" })
  if ("error" in found) throw new Error(found.error)
  result = await agent.act({ steps: [{ ref: "Workspace", action: "setValue", args: [found[0].items![0].value] }] })
  expect(result.ok, result.error?.message).toBe(true)
  expect(location.search).toBe("?ws=beta")
  await waitFor(() => expect(asked.at(-1)).toBe("/api/v2/home?ws=beta"))

  result = await agent.act({ steps: [{ ref: "Inbox", action: "press" }] })
  expect(result.ok, result.error?.message).toBe(true)
  expect(location.pathname + location.search).toBe("/decisions?ws=beta")
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("Decisions")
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
  await user.keyboard("{ArrowDown}{ArrowDown}")
  expect(screen.getByRole("link", { name: /^Backlog/ })).toHaveFocus()
  await user.keyboard("{Enter}")
  expect(location.pathname).toBe("/backlog")
  const heading = screen.getByRole("heading", { level: 1 })
  expect(heading).toHaveTextContent("Backlog")
  expect(heading).toHaveFocus()
  expect(screen.getByRole("link", { name: /^Backlog/ })).toHaveAttribute("aria-current", "page")

  await user.keyboard("gh")
  expect(location.pathname).toBe("/")
  await screen.findByRole("region", { name: "Products" })
  expect(screen.getByRole("heading", { level: 1 })).toHaveFocus()

  await user.tab()
  expect(screen.getByRole("link", { name: "See what needs you" })).toHaveFocus()
  await user.tab()
  const all = screen.getByRole("radio", { name: "All agents" })
  expect(all).toHaveFocus()
  await user.keyboard("{ArrowRight}")
  expect(screen.getByRole("radio", { name: "Long-lived" })).toBeChecked()
  expect(runningNames()).toEqual(["widget-orch", "widget-docs"])
  await user.keyboard("{ArrowRight}")
  expect(runningNames()).toEqual(["widget-pr-8-review"])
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
  expect(within(settings).getAllByRole("link").map((l) => l.textContent?.trim())).toEqual(["Skills", "Accounts"])
  await user.click(within(settings).getByRole("link", { name: "Accounts" }))
  expect(location.pathname).toBe("/accounts")
  expect(within(settings).getByRole("link", { name: "Accounts" })).toHaveAttribute("aria-current", "page")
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

test("the rail's Risk opens the Inbox with only the risk checks, and the Inbox is then not the page shown", async () => {
  const user = userEvent.setup()
  shell = shellFeed({ counts: { runs: 2, backlog: 4, risk: 3 } })
  await ready()
  await user.click(screen.getByRole("link", { name: /^Risk/ }))
  expect(location.pathname + location.search).toBe("/decisions?group=checkpoint-labels")
  expect(screen.getByRole("link", { name: /^Risk/ })).toHaveAttribute("aria-current", "page")
  expect(screen.getByRole("link", { name: /^Inbox/ })).not.toHaveAttribute("aria-current")
  expect(screen.getByText("Showing only the risk checks.")).toBeInTheDocument()
})
