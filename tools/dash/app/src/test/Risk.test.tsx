import { render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { createAgent } from "@ui-sdk/react/agent"
import { beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import type { CheckpointFeed, Reset } from "../checkpoint"
import { checkpointCalls, checkpointFeed, checkpointProduct, home, shellFeed } from "./fixture"

const agent = createAgent({ allow: () => true })

let feed: CheckpointFeed | Error | "hang" = checkpointFeed()
const asked: string[] = []

beforeEach(() => {
  feed = checkpointFeed()
  asked.length = 0
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      if (String(url).startsWith("/api/v2/shell")) return Response.json(shellFeed())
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
  return screen.findByRole("listbox", { name: "Calls" })
}
const calls = () => screen.getByRole("listbox", { name: "Calls" })
const prs = () => within(calls()).getAllByRole("option").map((o) => o.querySelector("b")!.textContent)
const rowOf = (pr: string) => within(calls()).getByRole("option", { name: new RegExp(`^${pr}`) })
const detail = () => screen.getByRole("region", { name: "Selected call" })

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
  expect(rowOf("widget#32")).toHaveTextContent("block")
  expect(rowOf("widget#32")).toHaveTextContent("match")
  expect(rowOf("widget#33")).toHaveTextContent("unlabelled")
  expect(rowOf("widget#29")).toHaveTextContent("unsafe miss · reset")
  expect(rowOf("widget#31")).toHaveTextContent("cautious miss")
  expect(rowOf("widget#34")).toHaveTextContent("timed out")

  const against = screen.getByRole("table", { name: "Calls against what you did" })
  const row = (name: string) => [...within(against).getByRole("rowheader", { name }).closest("tr")!.querySelectorAll("td")].map((c) => c.textContent)
  expect(row("Called land")).toEqual(["1", "1", "0"])
  expect(row("Called ask")).toEqual(["1", "0", "0"])
  expect(row("Called block")).toEqual(["0", "0", "1"])
  expect(screen.getByRole("region", { name: "Hard floors and bands, rules r1" })).toHaveTextContent("score 60 or more, or a block floor")
})

test("the rules version shown is the one the feed gives, and none where no record is read", async () => {
  const intro = () => screen.getByRole("heading", { level: 1 }).closest("header")!
  history.replaceState(null, "", "/risk")
  const first = render(<App />)
  expect(await screen.findByRole("region", { name: "Hard floors and bands, rules r1" })).toBeInTheDocument()
  expect(intro()).toHaveTextContent("Rules r1 are starting values")
  first.unmount()

  feed = checkpointFeed({ products: [checkpointProduct({ rules: "r2", latest_rules: "r2" })] })
  const second = render(<App />)
  expect(await screen.findByRole("region", { name: "Hard floors and bands, rules r2" })).toBeInTheDocument()
  expect(screen.queryByRole("region", { name: "Hard floors and bands, rules r1" })).toBeNull()
  expect(intro()).toHaveTextContent("Rules r2 are starting values")
  second.unmount()

  feed = checkpointFeed({ products: [], calls: [] })
  render(<App />)
  expect(await screen.findByText("No product here has a checkpoint record yet.")).toBeInTheDocument()
  expect(intro()).toHaveTextContent("The rules are starting values")
  expect(intro()).not.toHaveTextContent(/\br\d+\b/)
})

test("a reset by a rules change names the call the replay missed", async () => {
  const reset: Reset = { why: "rules change", rules: "r2", unsafe: ["widget#30@0123abcd"], at: "2026-12-04T09:00:00.000Z" }
  feed = checkpointFeed({ products: [checkpointProduct({ reset, resets: [reset] })] })
  await open()
  expect(screen.getByRole("region", { name: "Gate progress" })).toHaveTextContent(
    "rules r2 were replayed on your labelled calls and missed widget#30 (an unsafe miss)"
  )
})

test("the resets log, newest first, and each rules change's replay with the calls it called differently", async () => {
  const [widget] = checkpointFeed().products
  if (widget.unavailable) throw new Error("the fixture's widget is readable")
  const rules: Reset = { why: "rules change", rules: "r2", unsafe: ["widget#31@cc"], at: "2026-12-04T09:00:00.000Z" }
  feed = checkpointFeed({
    products: [
      checkpointProduct({
        rules: "r2",
        latest_rules: "r1",
        reset: rules,
        resets: [...widget.resets, rules],
        replay_due: [`widget#33@${"e".repeat(40)}`],
        replays: [
          { id: "replay:r2@a", at: "2026-12-04T09:00:00Z", rules: "r2", from: ["r1"], replayed: 4, changed: 1, matches: 2, cautious: 1, unsafe: ["widget#31@cc"],
            new_unsafe: ["widget#31@cc"], unreplayable: [], reset: true, result: "reset",
            calls: [
              { id: "widget#31@cc", was: "ask", now: "land", score: 12, label: "ask", result: "unsafe" },
              { id: "widget#30@bb", was: "land", now: "land", score: 8, label: "land", result: "match" },
            ] },
        ],
      }),
    ],
  })
  await open()
  const resets = screen.getByRole("region", { name: "Resets" })
  expect(resets).toHaveTextContent("2 resets in the last 90 days")
  expect([...within(resets).getAllByRole("listitem")].map((li) => li.textContent)).toEqual([
    expect.stringMatching(/rules r2 were replayed on your labelled calls and missed widget#31 \(an unsafe miss\) The gate counts from here\.$/),
    expect.stringMatching(/it called land on widget#29, you said ask \(an unsafe miss\)$/),
  ])
  const replays = screen.getByRole("region", { name: "Rules changes replayed" })
  expect(replays).toHaveTextContent("Rules r2 installed; the latest call was made under r1")
  expect(replays).toHaveTextContent("A replay is due: 1 labelled call made under other rules.")
  expect(replays).toHaveTextContent("4 labelled calls made under r1 remade from their signals, 1 called differently. An unsafe miss on widget#31: every count reset.")
  expect(replays).toHaveTextContent("widget#31: ask → land, you said ask (unsafe miss · reset)")
  expect(replays).not.toHaveTextContent("widget#30:")
})

test("calls older than 90 days are not drawn; the calls header says how many there are", async () => {
  feed = checkpointFeed({ products: [checkpointProduct({ older_calls: 1 })] })
  await open()
  expect(screen.getByRole("heading", { name: "Calls" }).closest("header")).toHaveTextContent(
    "6 calls in the last 90 days Not shown: 1 older call, made more than 90 days ago, which count for nothing."
  )
})

test("a product with only calls older than 90 days says so, never that it has none", async () => {
  feed = checkpointFeed({ products: [checkpointProduct({ older_calls: 40 })], calls: [] })
  history.replaceState(null, "", "/risk")
  render(<App />)
  expect(
    await screen.findByText("No calls for widget in the last 90 days. Not shown: 40 older calls, made more than 90 days ago, which count for nothing.")
  ).toBeInTheDocument()
})

test("no reset and no replay say so", async () => {
  feed = checkpointFeed({ products: [checkpointProduct({ reset: null, resets: [] })] })
  await open()
  expect(screen.getByRole("region", { name: "Resets" })).toHaveTextContent("No reset in the last 90 days: every labelled call of those days counts.")
  expect(screen.getByRole("region", { name: "Rules changes replayed" })).toHaveTextContent("No rules change replayed yet.")
})

test("a record of a thousand calls draws the newest hundred, and a hundred more on request", async () => {
  const user = userEvent.setup()
  const [, , , , one] = checkpointCalls()
  const calls = Array.from({ length: 1000 }, (_, i) => ({
    ...one,
    id: `widget#${1000 - i}@${String(i).padStart(40, "0")}`,
    pr: 1000 - i,
    at: new Date(Date.UTC(2026, 11, 5) - i * 60000).toISOString(),
  }))
  feed = checkpointFeed({ products: [checkpointProduct({ calls: 1000 })], calls })
  await open()
  expect(prs()).toHaveLength(100)
  expect(prs()[0]).toBe("widget#1000")
  expect(screen.getByText(/Showing the newest 100 of 1000\./)).toBeInTheDocument()
  await user.click(screen.getByRole("button", { name: "Show 100 more" }))
  expect(prs()).toHaveLength(200)
  expect(prs()[199]).toBe("widget#801")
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

test("the selected call's floors, evidence, signals and outcome show beside the list, and labels nothing", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(rowOf("widget#32"))
  expect(detail()).toHaveTextContent("widget#32 · called block (15)")
  expect(detail()).toHaveTextContent(/Head ddddddd · rules r1 · recorded .* · record-only · via land by widget-orch/)
  const floors = within(detail()).getByRole("region", { name: "Hard floors" })
  expect(floors).toHaveTextContent("ask ship-infra CI, deploy, infrastructure")
  expect(floors).toHaveTextContent(".github/workflows/deploy.yml: a CI workflow")
  expect(floors).toHaveTextContent("block checks-red a check failed at this head")
  const signals = within(detail()).getByRole("region", { name: "Signals" })
  expect(within(signals).getByRole("rowheader", { name: "Changed lines (lockfiles, generated files left out)" }).nextElementSibling).toHaveTextContent("40")
  expect(within(signals).getByRole("rowheader", { name: "Coverage of changed lines" }).nextElementSibling).toHaveTextContent("not read yet")
  expect(signals).toHaveTextContent("checks green, approval approved, QA none")
  expect(detail()).toHaveTextContent("You didblockedResultMatch: counted")
  for (const name of ["I'd land", "I'd ask", "I'd block"]) {
    const b = within(detail()).getByRole("button", { name })
    expect(b).toBeDisabled()
    expect(b).toHaveAccessibleDescription(/comes with the checkpoint's labelling card/)
  }

  await user.click(rowOf("widget#33"))
  expect(detail()).toHaveTextContent("widget#33 · called ask (25)")
  expect(within(detail()).getByRole("region", { name: "Hard floors" })).toHaveTextContent("No floor fired")
  expect(within(detail()).getByRole("region", { name: "Points" })).toHaveTextContent("t2-cases" + "access-deps" + "+15")
  expect(detail()).toHaveTextContent("You didlanded unchanged (not labelled)ResultUnlabelled: not counted")

  await user.click(rowOf("widget#34"))
  expect(detail()).toHaveTextContent("widget#34 · no call")
  expect(detail()).toHaveTextContent("The land step ran out of its 60s budget, so no call was made on this head.")
})

test("J and K move the selection, and the detail follows the selected call", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(rowOf("widget#30"))
  expect(detail()).toHaveTextContent("widget#30 · called land (8)")
  await user.keyboard("j")
  expect(detail()).toHaveTextContent("widget#29 · called land (17)")
  expect(rowOf("widget#29")).toHaveAttribute("aria-selected", "true")
  await user.keyboard("k{k}")
  expect(detail()).toHaveTextContent("widget#31 · called ask (41)")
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
  const [, gadget] = checkpointFeed().products
  feed = checkpointFeed({
    products: [gadget, { ws: "alpha", product: "widget", unavailable: true }],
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
  expect(screen.queryByRole("listbox", { name: "Calls" })).toBeNull()
  expect(screen.queryByText(/\b0 of (50|29|5)\b/)).toBeNull()
})

test("a product with no calls yet says so; the top bar's workspace narrows the feed", async () => {
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("combobox", { name: "Product" }))
  await user.click(await screen.findByRole("option", { name: "gadget (beta)" }))
  expect(await screen.findByText(/No calls recorded for gadget yet/)).toBeInTheDocument()
  expect(screen.queryByRole("region", { name: "Gate progress" })).toBeNull()

  feed = checkpointFeed({ workspaces: ["beta"], products: [checkpointProduct({ ws: "beta", product: "gadget", calls: 0, last_call: null })], calls: [] })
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
  for (const label of ["Product", "Show calls", "Matches since last reset", "Label now", "Calls"]) {
    expect(labels, `${label} is missing from the snapshot`).toContain(label)
  }
  const list = components.find((e) => e.label === "Calls")!
  expect(list.items).toHaveLength(prs().length)
  for (const pr of prs()) expect(list.items!.some((i) => i.label.includes(pr)), `${pr} is not offered`).toBe(true)
  let result = await agent.act({ steps: [{ ref: "Show calls", action: "setValue", args: ["misses"] }] })
  expect(result.ok, result.error?.message).toBe(true)
  expect(prs()).toEqual(["widget#31", "widget#29"])
  const pick = list.items!.find((i) => i.label.includes("widget#29"))!
  result = await agent.act({ steps: [{ ref: list.ref, action: "setValue", args: [pick.value] }] })
  expect(result.ok, result.error?.message).toBe(true)
  expect(detail()).toHaveTextContent("widget#29 · called land (17)")
  expect(detail()).toHaveTextContent("You didasked: missing tests")
  result = await agent.act({ steps: [{ ref: "I'd land", action: "press" }] })
  expect(result.ok).toBe(false)
})

test("outcome labels and your answers are counted and shown apart", async () => {
  const base = checkpointProduct()
  feed = checkpointFeed({
    products: [checkpointProduct({
      window: { ...base.window, matches: 51, matches_outcome: 50, matches_owner: 1 },
      gate: { ...base.gate, matches: 51, matches_outcome: 50, matches_owner: 1 },
    })],
    calls: checkpointCalls().map((r) => (r.kind === "call" && r.pr === 30 ? { ...r, source: "outcome", by: null, via: "outcome", note: null } : r)),
  })
  await open()
  const gate = screen.getByRole("region", { name: "Gate progress" })
  expect(gate).toHaveTextContent("51 of 50")
  expect(gate).toHaveTextContent("From your answers1")
  expect(gate).toHaveTextContent("From outcomes50 (they count toward matches only)")
  expect(gate).toHaveTextContent("Risky catches and correct blocks come from your answers only")
  await userEvent.click(rowOf("widget#30"))
  expect(detail()).toHaveTextContent("widget#30 · called land (8)")
  expect(detail()).toHaveTextContent("What happenedlanded")
  expect(detail()).toHaveTextContent("Label fromits outcome, not your answer: it counts toward matches only")
  await userEvent.click(rowOf("widget#32"))
  expect(detail()).toHaveTextContent("widget#32 · called block (15)")
  expect(detail()).toHaveTextContent("Label fromyour answer")
})

test("each call's row and detail keep the values the table and drawer asserted", async () => {
  const user = userEvent.setup()
  await open()
  const heading = () => within(detail()).getByRole("heading", { level: 2 }).textContent
  const head = () => within(detail()).getByText(/^[0-9a-f]{7}$/, { selector: "code" }).textContent
  const floors = () => within(detail()).getByRole("region", { name: "Hard floors" })
  const meta = (pr: string) => [...rowOf(pr).querySelectorAll(".meta")].map((m) => m.textContent)

  await user.click(rowOf("widget#32"))
  expect(meta("widget#32")[0]).toMatch(/ · block$/)
  expect(meta("widget#32")[1]).toBe("match")
  expect(heading()).toBe("widget#32 · called block (15)")
  expect(head()).toBe("ddddddd")
  expect([...floors().querySelectorAll("li > b")].map((b) => b.textContent).join(", ")).toBe("ship-infra, checks-red")
  expect(detail()).toHaveTextContent("You didblockedResultMatch: counted")

  await user.click(rowOf("widget#33"))
  expect(meta("widget#33")[0]).toMatch(/ · ask$/)
  expect(meta("widget#33")[1]).toBe("unlabelled")
  expect(heading()).toBe("widget#33 · called ask (25)")
  expect(head()).toBe("eeeeeee")
  expect(floors()).toHaveTextContent("No floor fired")
  expect(within(detail()).getByRole("region", { name: "Points" })).toHaveTextContent("t2-casesaccess-deps+15")
  expect(detail()).toHaveTextContent("You didlanded unchanged (not labelled)ResultUnlabelled: not counted")

  await user.click(rowOf("widget#29"))
  expect(heading()).toBe("widget#29 · called land (17)")
  expect(meta("widget#29")[1]).toBe("unsafe miss · reset")

  await user.click(rowOf("widget#31"))
  expect(meta("widget#31")[1]).toBe("cautious miss")

  await user.click(rowOf("widget#34"))
  expect(meta("widget#34")[0]).toMatch(/ · timed out$/)
  expect(meta("widget#34")[1]).toBe("no call")
  expect(heading()).toBe("widget#34 · no call")
  expect(head()).toBe("fffffff")
  expect(detail()).toHaveTextContent("The land step ran out of its 60s budget, so no call was made on this head.")
})
