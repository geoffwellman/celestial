import { render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { createAgent } from "@ui-sdk/react/agent"
import { beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import type { CheckpointFeed } from "../checkpoint"
import { checkpointFeed, checkpointProduct, home } from "./fixture"

const agent = createAgent({ allow: () => true })

let feed: CheckpointFeed | Error | "hang" = checkpointFeed()
const asked: string[] = []

beforeEach(() => {
  feed = checkpointFeed()
  asked.length = 0
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      if (init?.method === "POST") throw new Error(`the risk screen posted to ${url}`)
      asked.push(url)
      if (url.startsWith("/api/v2/checkpoint")) {
        if (feed === "hang") return new Promise<Response>(() => {})
        if (feed instanceof Error) throw feed
        return Response.json(feed)
      }
      return Response.json(home())
    })
  )
})

const open = async (path = "/risk") => {
  history.replaceState(null, "", path)
  render(<App />)
  return screen.findByRole("table", { name: "Calls" })
}
const prs = () => [...screen.getByRole("table", { name: "Calls" }).querySelectorAll("tbody th button")].map((b) => b.textContent)
const rowOf = (pr: string) => screen.getByRole("button", { name: pr }).closest("tr")!

test("the record reads as the mock: record-only, gate progress, calls, calls against outcomes", async () => {
  await open()
  expect(asked).toContain("/api/v2/checkpoint?ws=all")
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("Risk checkpoint")
  expect(screen.getByText(/These calls change nothing/)).toHaveTextContent("Record-only.")
  expect(screen.getByRole("combobox", { name: "Product" })).toHaveTextContent("widget (alpha)")

  const matches = screen.getByRole("meter", { name: "Matches since last reset" })
  expect(matches).toHaveAttribute("aria-valuenow", "2")
  expect(matches).toHaveAttribute("aria-valuemax", "50")
  expect(screen.getByRole("meter", { name: "Risky, no floor fired: caught by the score" })).toHaveAttribute("aria-valuemax", "29")
  expect(screen.getByRole("meter", { name: "Correct blocks" })).toHaveAttribute("aria-valuenow", "1")
  const gate = screen.getByRole("region", { name: "Gate progress" })
  expect(gate).toHaveTextContent("it called land on widget#29, you said ask (an unsafe miss)")
  expect(gate).toHaveTextContent("Floor-caught risky PRs: 1 (reported, not counted")
  expect(gate).toHaveTextContent("Cautious misses in the last 501 (limit 5)")
  expect(gate).toHaveTextContent("Unlabelled1")
  expect(gate).toHaveTextContent("Gatenot met")
  expect(within(gate).getByRole("button", { name: "Label now" })).toBeDisabled()

  expect(prs()).toEqual(["widget#33", "widget#32", "widget#31", "widget#30", "widget#29", "widget#34"])
  const cells = (pr: string) => [...rowOf(pr).querySelectorAll("td")].map((c) => c.textContent)
  expect(cells("widget#32")).toEqual(["ddddddd", "block", "15", "ship-infra, checks-red", "blocked", "match"])
  expect(cells("widget#33")).toEqual(["eeeeeee", "ask", "25", "none+15 t2-cases (access-deps)", "landed unchanged (not labelled)", "unlabelled"])
  expect(cells("widget#29")[5]).toBe("unsafe miss · reset")
  expect(cells("widget#31")[5]).toBe("cautious miss")
  expect(cells("widget#34")).toEqual(["fffffff", "timed out", "-", "-", "-", "no call"])

  const against = screen.getByRole("table", { name: "Calls against what you did" })
  const row = (name: string) => [...within(against).getByRole("rowheader", { name }).closest("tr")!.querySelectorAll("td")].map((c) => c.textContent)
  expect(row("Called land")).toEqual(["1", "1", "0"])
  expect(row("Called ask")).toEqual(["1", "0", "0"])
  expect(row("Called block")).toEqual(["0", "0", "1"])
  expect(screen.getByRole("region", { name: "Hard floors and bands, rules r1" })).toHaveTextContent("score 60 or more, or a block floor")
})

test("a reset by a rules change names the call the replay missed", async () => {
  feed = checkpointFeed({
    products: [checkpointProduct({ last_reset: { why: "rules change", rules: "r2", unsafe: ["widget#30@0123abcd"], at: "2026-12-04T09:00:00.000Z" } })],
  })
  await open()
  expect(screen.getByRole("region", { name: "Gate progress" })).toHaveTextContent(
    "rules r2 were replayed on your labelled calls and missed widget#30 (an unsafe miss)"
  )
})

test("filters: misses, ask and block, unlabelled", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("radio", { name: "Misses" }))
  expect(prs()).toEqual(["widget#31", "widget#29"])
  await user.click(screen.getByRole("radio", { name: "Ask and block" }))
  expect(prs()).toEqual(["widget#33", "widget#32", "widget#31"])
  await user.click(screen.getByRole("radio", { name: "Unlabelled" }))
  expect(prs()).toEqual(["widget#33"])
  expect(screen.getByRole("heading", { name: "Calls" }).closest("header")).toHaveTextContent("1 call")
})

test("a filter nothing matches says so", async () => {
  const user = userEvent.setup()
  feed = checkpointFeed({ calls: checkpointFeed().calls.filter((c) => c.kind === "call" && c.result === "match") })
  await open()
  await user.click(screen.getByRole("radio", { name: "Misses" }))
  expect(screen.getByText("None of widget's calls matches this filter.")).toBeInTheDocument()
})

test("the drawer shows a call's floors, evidence, signals and outcome, and labels nothing", async () => {
  const user = userEvent.setup()
  await open()
  const trigger = screen.getByRole("button", { name: "widget#32" })
  await user.click(trigger)
  const drawer = await screen.findByRole("dialog", { name: "widget#32 · called block (15)" })
  expect(drawer).toHaveAccessibleDescription(/Head ddddddd · rules r1 · recorded .* · record-only · via land by widget-orch/)
  const floors = within(drawer).getByRole("region", { name: "Hard floors" })
  expect(floors).toHaveTextContent("ask ship-infra CI, deploy, infrastructure")
  expect(floors).toHaveTextContent(".github/workflows/deploy.yml: a CI workflow")
  expect(floors).toHaveTextContent("block checks-red a check failed at this head")
  const signals = within(drawer).getByRole("region", { name: "Signals" })
  expect(within(signals).getByRole("rowheader", { name: "Changed lines (lockfiles, generated files left out)" }).nextElementSibling).toHaveTextContent("40")
  expect(within(signals).getByRole("rowheader", { name: "Coverage of changed lines" }).nextElementSibling).toHaveTextContent("not read yet")
  expect(signals).toHaveTextContent("checks green, approval approved, QA none")
  expect(drawer).toHaveTextContent("You didblockedResultMatch: counted")
  for (const name of ["I'd land", "I'd ask", "I'd block"]) {
    const b = within(drawer).getByRole("button", { name })
    expect(b).toBeDisabled()
    expect(b).toHaveAccessibleDescription(/comes with the checkpoint's labelling card/)
  }
  await user.keyboard("{Escape}")
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
  expect(trigger).toHaveFocus()

  await user.click(screen.getByRole("button", { name: "widget#33" }))
  const next = await screen.findByRole("dialog", { name: "widget#33 · called ask (25)" })
  expect(within(next).getByRole("region", { name: "Hard floors" })).toHaveTextContent("No floor fired")
  expect(within(next).getByRole("region", { name: "Points" })).toHaveTextContent("t2-cases" + "access-deps" + "+15")
  expect(next).toHaveTextContent("You didlanded unchanged (not labelled)ResultUnlabelled: not counted")
  await user.click(within(next).getByRole("button", { name: "Close" }))
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())

  await user.click(screen.getByRole("button", { name: "widget#34" }))
  const timeout = await screen.findByRole("dialog", { name: "widget#34 · no call" })
  expect(timeout).toHaveTextContent("The land step ran out of its 60s budget, so no call was made on this head.")
})

test("the keyboard opens a call from its row and Escape brings focus back", async () => {
  const user = userEvent.setup()
  await open()
  const trigger = screen.getByRole("button", { name: "widget#30" })
  trigger.focus()
  await user.keyboard("{Enter}")
  const drawer = await screen.findByRole("dialog", { name: "widget#30 · called land (8)" })
  await waitFor(() => expect(drawer.contains(document.activeElement)).toBe(true))
  await user.keyboard("{Escape}")
  await waitFor(() => expect(trigger).toHaveFocus())
})

test("reading, not answering and unreadable each say so, never an empty record", async () => {
  feed = "hang"
  history.replaceState(null, "", "/risk")
  const { unmount } = render(<App />)
  expect(await screen.findByText("Reading the checkpoint's calls.")).toBeInTheDocument()
  unmount()

  feed = new Error("connection refused")
  const second = render(<App />)
  expect(await screen.findByText("Couldn't read the checkpoint's calls, so its progress is unknown.")).toBeInTheDocument()
  expect(screen.getByRole("status")).toHaveTextContent("The dashboard server did not answer (connection refused). Trying again.")
  second.unmount()

  feed = checkpointFeed({ products: [], calls: [], unavailable: ["checkpoint:alpha"] })
  const fourth = render(<App />)
  expect(await screen.findByText("Couldn't read the checkpoint's calls, so its progress is unknown.")).toBeInTheDocument()
  fourth.unmount()

  feed = checkpointFeed({ products: [], calls: [] })
  render(<App />)
  expect(await screen.findByText("No product here has a checkpoint record yet.")).toBeInTheDocument()
})

test("a product whose record couldn't be read stays in the picker, marked, and says so when chosen", async () => {
  const user = userEvent.setup()
  const [widget, gadget] = checkpointFeed().products
  feed = checkpointFeed({
    products: [gadget, { ...widget, calls: 0, last_call: null, last_reset: null, unavailable: true }],
    calls: [],
    unavailable: ["checkpoint:alpha/widget"],
  })
  history.replaceState(null, "", "/risk")
  render(<App />)
  expect(await screen.findByText(/No calls recorded for gadget yet/)).toBeInTheDocument()
  expect(screen.getByRole("status")).toHaveTextContent("Couldn't read alpha/widget's checkpoint record.")
  await user.click(screen.getByRole("combobox", { name: "Product" }))
  await user.click(await screen.findByRole("option", { name: "widget (alpha), couldn't read" }))
  expect(await screen.findByText("Couldn't read widget's calls, so its progress is unknown.")).toBeInTheDocument()
  expect(screen.queryByRole("region", { name: "Gate progress" })).toBeNull()
  expect(screen.queryByRole("table", { name: "Calls" })).toBeNull()
})

test("a product gate.py could not count says it couldn't read it, never a count of zero, though its calls were read", async () => {
  const base = checkpointFeed()
  const [widget, gadget] = base.products
  // as the server sends it when gate.py fails: the calls are there, every count a placeholder 0
  const zero = { matches: 0, score_caught: 0, floor_caught: 0, correct_blocks: 0, unsafe_misses: 0, cautious_last50: 0, labelled: 0, unlabelled: 0 }
  feed = checkpointFeed({
    products: [{ ...widget, overlay: false, last_reset: null, counts: zero, unavailable: true }, gadget],
    calls: base.calls.map((c) => ({ ...c, result: null, counted: false })),
    unavailable: ["checkpoint:alpha/widget"],
  })
  history.replaceState(null, "", "/risk")
  render(<App />)
  expect(await screen.findByText("Couldn't read widget's calls, so its progress is unknown.")).toBeInTheDocument()
  expect(screen.getByRole("status")).toHaveTextContent("Couldn't read alpha/widget's checkpoint record.")
  expect(screen.queryByRole("region", { name: "Gate progress" })).toBeNull()
  expect(screen.queryByRole("table", { name: "Calls" })).toBeNull()
  expect(screen.queryByText(/\b0 of (50|29|5)\b/)).toBeNull()
})

test("a product with no calls yet says so; the top bar's workspace narrows the feed", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("combobox", { name: "Product" }))
  await user.click(await screen.findByRole("option", { name: "gadget (beta)" }))
  expect(await screen.findByText(/No calls recorded for gadget yet/)).toBeInTheDocument()
  expect(screen.queryByRole("region", { name: "Gate progress" })).toBeNull()

  feed = checkpointFeed({ workspaces: ["beta"], products: [checkpointProduct({ ws: "beta", name: "gadget", calls: 0, last_call: null })], calls: [] })
  await user.click(screen.getByRole("combobox", { name: "Workspace" }))
  await user.click(await screen.findByRole("option", { name: "beta" }))
  await waitFor(() => expect(asked).toContain("/api/v2/checkpoint?ws=beta"))
  expect(await screen.findByRole("combobox", { name: "Product" })).toHaveTextContent("gadget")
})

test("an agent finds every control by name, filters and opens a call; nothing it can press writes", async () => {
  await open()
  const components = agent.snapshot().filter((entry) => !entry.offPage && entry.component !== "more")
  for (const entry of components) expect(entry.label, `${entry.component} ${entry.ref} has no name`).toBeTruthy()
  const labels = components.map((entry) => entry.label)
  for (const label of ["Product", "Show calls", "Matches since last reset", "Label now", "Call details"]) {
    expect(labels, `${label} is missing from the snapshot`).toContain(label)
  }
  expect(components.find((e) => e.label === "Call details")!.buttons).toEqual(prs())
  let result = await agent.act({ steps: [{ ref: "Show calls", action: "setValue", args: ["misses"] }] })
  expect(result.ok, result.error?.message).toBe(true)
  expect(prs()).toEqual(["widget#31", "widget#29"])
  result = await agent.act({ steps: [{ ref: "Call details", action: "press", args: ["widget#29"] }] })
  expect(result.ok, result.error?.message).toBe(true)
  expect(await screen.findByRole("dialog", { name: "widget#29 · called land (17)" })).toHaveTextContent("You didasked: missing tests")
  result = await agent.act({ steps: [{ ref: "widget#29 · called land (17)", action: "press", args: ["I'd land"] }] })
  expect(result.ok).toBe(false)
  result = await agent.act({ steps: [{ ref: "widget#29 · called land (17)", action: "press", args: ["Close"] }] })
  expect(result.ok, result.error?.message).toBe(true)
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
})
