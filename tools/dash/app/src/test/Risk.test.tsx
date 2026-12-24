import { cleanup, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { createAgent } from "@ui-sdk/react/agent"
import { afterEach, beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import type { CallRecord, CheckpointFeed, Reset } from "../checkpoint"
import type { Decision, DecisionsFeed } from "../decisions"
import { checkpointCalls, checkpointFeed, checkpointProduct, decisionsFeed, home, shellFeed } from "./fixture"

const agent = createAgent({ allow: () => true })

let feed: CheckpointFeed | Error | "hang" = checkpointFeed()
const asked: string[] = []
const posts: Record<string, unknown>[] = []
// `recorded`: cel recorded the answer before it failed to say so, so the feed the page reads again no longer holds the card
let reply: { status: number; text: string; recorded?: boolean } = { status: 200, text: "ok" }

// The checkpoint's open questions, one PR each (lib/checkpoint.sh): the options are the PR's own
const optionsOf = (ref: string) =>
  ["Land - it was fine", "Ask - a person should look first", "Block - it should not have merged", "Skip this PR"].map((l) => ({ label: `${ref}: ${l}` }))
const riskCard = (id: string, ref: string, over: Partial<Decision> = {}): Decision => ({
  id,
  workspace: "alpha",
  title: `Risk check review: ${ref}`,
  asker: "checkpoint",
  age_secs: 7200,
  group_key: "checkpoint-labels:widget",
  prs: [{ ref, url: `https://example.invalid/pr/${ref.split("#")[1]}` }],
  happened: `The checker called ${ref}; it merged without anyone looking.`,
  options: optionsOf(ref),
  ...over,
})
let cards: DecisionsFeed = decisionsFeed({ items: [] })

// the zone and the day are pinned: New York is five hours behind UTC in December, and the year is judged against 22 Dec 2026
beforeEach(() => {
  vi.stubEnv("TZ", "America/New_York")
  vi.useFakeTimers({ toFake: ["Date"] })
  vi.setSystemTime(new Date("2026-12-22T12:00:00Z"))
})
afterEach(() => {
  vi.useRealTimers()
  vi.unstubAllEnvs()
})

beforeEach(() => {
  feed = checkpointFeed()
  asked.length = 0
  posts.length = 0
  reply = { status: 200, text: "ok" }
  cards = decisionsFeed({ items: [] })
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      if (String(url).startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (init?.method === "POST") {
        if (url !== "/api/decide") throw new Error(`the risk screen posted to ${url}`)
        posts.push(JSON.parse(String(init.body)))
        if (reply.recorded) cards = decisionsFeed({ items: [] })
        return new Response(reply.text, { status: reply.status })
      }
      asked.push(url)
      if (url.startsWith("/api/v2/decisions")) return Response.json(cards)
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
// the fold below the calls keeps its text in the page while closed
const numbers = () => screen.getByRole("region", { name: "Gate numbers", hidden: true })
const prs = () => within(calls()).getAllByRole("option").map((o) => o.querySelector("b")!.textContent)
const rowOf = (pr: string) => within(calls()).getByRole("option", { name: new RegExp(`^${pr}`) })
const detail = () => screen.getByRole("region", { name: "Selected call" })

test("the record reads as the mock: record-only, gate progress, calls, calls against outcomes", async () => {
  await open()
  expect(asked).toContain("/api/v2/checkpoint?ws=all")
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("Risk checkpoint")
  expect(screen.getByText(/These calls change nothing/)).toHaveTextContent("Record-only.")
  expect(screen.getByRole("combobox", { name: "Product" })).toHaveTextContent("widget (alpha)")

  // three rings toward landing low-risk PRs itself: matching calls, risky PRs caught, correct blocks - against 50, 29 and 5
  const matches = screen.getByRole("meter", { name: "Matching calls" })
  expect(matches).toHaveAttribute("aria-valuenow", "2")
  expect(matches).toHaveAttribute("aria-valuemax", "50")
  expect(matches).toHaveClass("ring")
  expect(matches).toHaveTextContent("2 of 50")
  expect(screen.getByRole("meter", { name: "Risky PRs caught" })).toHaveAttribute("aria-valuemax", "29")
  const blocks = screen.getByRole("meter", { name: "Correct blocks" })
  expect(blocks).toHaveAttribute("aria-valuenow", "1")
  expect(blocks).toHaveAttribute("aria-valuemax", "5")
  expect(screen.getAllByRole("meter")).toHaveLength(3)
  // one card: its title and the three rings, then one line of totals; the numbers behind them are in the fold below the calls
  const card = screen.getByRole("region", { name: "Gate progress" })
  expect(within(card).getByRole("heading", { name: "Before it may land low-risk PRs itself" })).toBeInTheDocument()
  expect(within(card).getAllByRole("meter")).toHaveLength(3)
  expect(card).toHaveTextContent("Gate not met")
  expect(card).not.toHaveTextContent("Floor-caught")
  const gate = numbers()
  expect(gate).toHaveTextContent("it called land on widget#29, you said ask (an unsafe miss)")
  expect(gate).toHaveTextContent("Floor-caught risky PRs: 1 (reported, not counted")
  expect(gate).toHaveTextContent("Cautious misses in the last 501 (limit 5)")
  expect(gate).toHaveTextContent("Unlabelled1")
  expect(gate).toHaveTextContent("Gatenot met")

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
  expect(numbers()).toHaveTextContent(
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
    expect.stringMatching(/^4 Dec: rules r2 were replayed on your labelled calls and missed widget#31 \(an unsafe miss\) The gate counts from here\.$/),
    expect.stringMatching(/^1 Dec: it called land on widget#29, you said ask \(an unsafe miss\)$/),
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
    expect(b).toHaveAccessibleDescription(/is not given from here/)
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
  expect(screen.getAllByRole("status").map((s) => s.textContent)).toContain("Couldn't read alpha/widget's checkpoint record.")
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

test("the numbers behind the gate are in a fold, closed until asked for", async () => {
  const user = userEvent.setup()
  await open()
  expect(numbers()).not.toBeVisible()
  await user.click(screen.getByRole("button", { name: "The numbers behind the gate" }))
  expect(numbers()).toBeVisible()
  expect(numbers()).toHaveTextContent("Floor-caught risky PRs: 1")
})

test("an agent finds every control by name, filters and opens a call; nothing it can press writes", async () => {
  await open()
  const components = agent.snapshot().filter((entry) => !entry.offPage && entry.component !== "more" && entry.component !== "closed")
  for (const entry of components) expect(entry.label, `${entry.component} ${entry.ref} has no name`).toBeTruthy()
  const labels = components.map((entry) => entry.label)
  for (const label of ["Product", "Show calls", "Matching calls", "Risky PRs caught", "Correct blocks", "Calls"]) {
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
  expect(screen.getByRole("region", { name: "Gate progress" })).toHaveTextContent("51 of 50")
  const gate = numbers()
  expect(gate).toHaveTextContent("From your answers1")
  expect(gate).toHaveTextContent("From outcomes50 (they count toward matches only, from 14 days after a PR lands)")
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
  expect(meta("widget#32")[0]).toMatch(/^4 Dec 05:00 · block$/)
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

// --- the calls that need you (b125) ---------------------------------------------------------------------------------

const needs = () => screen.getByRole("region", { name: "Calls that need you" })
const need = (ref: string) => within(needs()).getByRole("listitem", { name: ref })

test("below the rings, every product's calls that need you, each with the card's content and the file that set it off", async () => {
  const user = userEvent.setup()
  cards = decisionsFeed({
    items: [
      riskCard("9001", "widget#32", {
        prs: [{ ref: "widget#32", url: "https://example.invalid/pr/32", visuals: [
          { name: "deploy.png", kind: "image", role: "shot", source: "builder", src: "/api/v2/pr-media?src=deploy" },
          { name: "old.png", kind: "image", role: "shot", source: "reviewer", headStatus: "older", head: "d".repeat(40), src: "/api/v2/pr-media?src=old" },
          { name: "legacy.png", kind: "image", role: "shot", source: "reviewer", headStatus: "unknown", head: null, src: "/api/v2/pr-media?src=legacy" },
        ], ui: true }],
      }),
      riskCard("9002", "widget#33"),
      // another asker's card is not the checkpoint's; another product's risk card is, whichever product the page shows
      { id: "9003", workspace: "alpha", title: "Pick a release name", asker: "gadget-orch", age_secs: 60, options: [{ label: "A" }] },
      riskCard("9004", "gadget#1", { workspace: "beta", group_key: "checkpoint-labels:gadget" }),
    ],
  })
  await open()
  const section = await screen.findByRole("region", { name: "Calls that need you" })
  expect(within(section).getAllByRole("listitem").flatMap((l) => l.getAttribute("aria-label") ?? [])).toEqual(["widget#32", "widget#33", "gadget#1"])
  // the rail's count counts these same cards, so none hides behind the product picker; each says its product
  expect(need("gadget#1")).toHaveTextContent("gadget (beta)")
  expect(need("gadget#1")).toHaveTextContent("call not in the record")
  expect(need("widget#32")).toHaveTextContent("widget (alpha)")
  const a = need("widget#32")
  expect(within(a).getByRole("link", { name: "widget#32" })).toHaveAttribute("href", "https://example.invalid/pr/32")
  expect(a).toHaveTextContent("The checker called widget#32; it merged without anyone looking.")
  expect(a).toHaveTextContent("What set it off: CI, deploy, infrastructure - .github/workflows/deploy.yml - a CI workflow")
  expect(a).not.toHaveTextContent("Also fired")
  // the card's full text, its other floors and its pictures sit behind More
  await user.click(within(a).getByRole("button", { name: "More" }))
  expect(a).toHaveTextContent("Also fired: a check failed at this head.")
  expect(within(a).getByText("Builder screenshot")).toBeVisible()
  expect(within(a).getByText("Reviewer QA · older head dddddddddddd")).toBeVisible()
  expect(within(a).getByText("Reviewer QA · unknown head")).toBeVisible()
  expect(within(a).getByRole("button", { name: "Open deploy.png of widget#32" })).toBeTruthy()
  expect(within(a).queryByRole("link", { name: "attachment" })).toBeNull()
  expect(need("widget#33")).toHaveTextContent("What set it off: access-deps")
  // the rings come first, then these, then the calls, then the numbers behind the gate
  const order = [screen.getByRole("region", { name: "Gate progress" }), section, calls(), numbers()]
  for (let i = 0; i < order.length - 1; i++) expect(order[i].compareDocumentPosition(order[i + 1]) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
})

// The checkpoint writes the change's explanation as a "What changed:" paragraph after the PR's address and the call; the
// card's one line is that paragraph's first sentence, not the card's first line.
test("a call's one line is the first sentence of what changed; the whole text stays behind More", async () => {
  const user = userEvent.setup()
  const happened = [
    "Open the PR at the head the check judged (dddddddddddd): https://example.invalid/pr/32",
    'widget#32 "Sign-in rules". The check said block.',
    "It merged without changes.",
    "What changed: This PR renames and widens the sign-in code rule. It also adds an unhide endpoint.",
  ].join("\n\n")
  cards = decisionsFeed({ items: [riskCard("9001", "widget#32", { happened })] })
  await open()
  await screen.findByRole("region", { name: "Calls that need you" })
  const a = need("widget#32")
  const line = a.querySelector(".ck-what") as HTMLElement
  expect(line.textContent).toBe("What changed: This PR renames and widens the sign-in code rule.")
  expect(a).not.toHaveTextContent("It also adds an unhide endpoint.")
  await user.click(within(a).getByRole("button", { name: "More" }))
  expect(a).toHaveTextContent("It also adds an unhide endpoint.")
})

// With no floor naming a file, the one line says the score's top point; More lists every point the score found.
test("a call no floor named a file for lists what the score found behind More; a card with nothing more has no More", async () => {
  const user = userEvent.setup()
  cards = decisionsFeed({ items: [riskCard("9002", "widget#33"), riskCard("9003", "widget#77", { happened: undefined, context: undefined })] })
  await open()
  await screen.findByRole("region", { name: "Calls that need you" })
  const b = need("widget#33")
  await user.click(within(b).getByRole("button", { name: "More" }))
  const found = within(b).getByRole("list", { name: "What the score found" })
  expect(within(found).getAllByRole("listitem").map((l) => l.textContent)).toEqual(
    (checkpointCalls().find((r) => r.kind === "call" && r.pr === 33) as CallRecord).evidence.points.map((p) => p.detail || p.signal),
  )
  expect(within(need("widget#77")).queryByRole("button", { name: "More" })).toBeNull()
})

test("a card is about the call at the head its title names, not a newer call on the same PR", async () => {
  const base = checkpointFeed()
  // a newer call on widget#32 (land, another head) came after the card asking about the block at dddddddddddd
  const newer = { ...(base.calls.find((r) => r.kind === "call" && r.pr === 32) as CallRecord), head: "f".repeat(40), id: "widget#32@f", call: "land" as const, at: "2026-12-05T09:00:00.000Z" }
  feed = checkpointFeed({ calls: [newer, ...base.calls] })
  cards = decisionsFeed({ items: [riskCard("9001", "widget#32", { title: `Risk check: widget#32 at ${"d".repeat(12)}` })] })
  await open()
  await screen.findByRole("region", { name: "Calls that need you" })
  expect(need("widget#32")).toHaveTextContent("called block")
  expect(within(need("widget#32")).getByRole("button", { name: "Should have stopped it" })).toBeDisabled()
})

test("each ring is described by its note, and Matching calls says when an outcome counts", async () => {
  await open()
  expect(screen.getByRole("meter", { name: "Matching calls" })).toHaveAccessibleDescription(
    "Calls that matched what you did, since the last reset. An outcome labels its call 14 days after the PR lands; until then only your answer does.",
  )
})

test("a card's text is shown whole behind More, its paragraphs kept, and the PR address in it is a link", async () => {
  const user = userEvent.setup()
  const what = "What changed: " + "This PR moves one thing. ".repeat(60).trim()
  cards = decisionsFeed({
    items: [riskCard("9001", "widget#32", { happened: `Open the PR at the head the check judged: https://forge.example/widget/pulls/32.\n\n${what}` })],
  })
  await open()
  await screen.findByRole("region", { name: "Calls that need you" })
  await user.click(within(need("widget#32")).getByRole("button", { name: "More" }))
  const text = need("widget#32").querySelector(".ck-explain") as HTMLElement
  expect(text.textContent).toBe(`Open the PR at the head the check judged: https://forge.example/widget/pulls/32.\n\n${what}`)
  const link = within(text).getByRole("link", { name: "https://forge.example/widget/pulls/32" })
  expect(link).toHaveAttribute("href", "https://forge.example/widget/pulls/32")
  expect(link).toHaveAttribute("target", "_blank")
})

test("each answer says what it teaches and is recorded as the call's label through the card's own option", async () => {
  const user = userEvent.setup()
  cards = decisionsFeed({ items: [riskCard("9001", "widget#32"), riskCard("9002", "widget#33")] })
  await open()
  await screen.findByRole("region", { name: "Calls that need you" })
  const block = need("widget#32") // the checkpoint called block
  const right = within(block).getByRole("button", { name: "The call was right" })
  expect(right).toHaveAccessibleDescription(/learns it was right to block PRs like this one/)
  expect(within(block).getByRole("button", { name: "Too cautious" })).toHaveAccessibleDescription(/may merge without anyone looking/)
  // a call that already blocked cannot be said to have needed stopping
  expect(within(block).getByRole("button", { name: "Should have stopped it" })).toBeDisabled()
  await user.click(right)
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0]).toEqual({ id: "9001", action: "answer", option: 3, label: "widget#32: Block - it should not have merged" })
  expect(screen.queryByRole("listitem", { name: "widget#32" })).toBeNull()
  expect(screen.getByText("Answered widget#32: The call was right")).toBeInTheDocument()

  const ask = need("widget#33") // the checkpoint called ask
  await user.click(within(ask).getByRole("button", { name: "Too cautious" }))
  await waitFor(() => expect(posts).toHaveLength(2))
  expect(posts[1]).toEqual({ id: "9002", action: "answer", option: 1, label: "widget#33: Land - it was fine" })
})

test("Should have stopped it labels block; a refused answer brings the call back with the reason", async () => {
  const user = userEvent.setup()
  cards = decisionsFeed({ items: [riskCard("9002", "widget#33")] })
  reply = { status: 409, text: "9002 was already answered or dropped" }
  await open()
  await screen.findByRole("region", { name: "Calls that need you" })
  await user.click(within(need("widget#33")).getByRole("button", { name: "Should have stopped it" }))
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0]).toMatchObject({ id: "9002", option: 3 })
  expect(await screen.findByText("Not sent: 9002 was already answered or dropped")).toBeInTheDocument()
  expect(need("widget#33")).toBeInTheDocument()
})

// An answer cel gave no answer to: the card comes back with the words that say it is not sure, and the line names the call.
// The feed still holds the card, so it stays, and the reread is what would drop it.
test("an answer with no answer keeps the call, says it is not sure, and names the call", async () => {
  const user = userEvent.setup()
  cards = decisionsFeed({ items: [riskCard("9005", "widget#35")] })
  reply = { status: 502, text: "" }
  await open()
  await screen.findByRole("region", { name: "Calls that need you" })
  await user.click(within(need("widget#35")).getByRole("button", { name: "Should have stopped it" }))
  await waitFor(() => expect(posts).toHaveLength(1))
  expect((await screen.findAllByText("Not sure it was done: the dashboard did not answer. Reading it again.")).length).toBeGreaterThan(0)
  expect(screen.getByText("widget#35: Not sure it was done: the dashboard did not answer. Reading it again.")).toBeInTheDocument()
  expect(need("widget#35")).toBeInTheDocument()
})

// The same answer, where cel did record it before it failed: the reread no longer holds the card, so the card goes.
test("an answer that cel recorded before it failed to say so: the reread drops the call", async () => {
  const user = userEvent.setup()
  cards = decisionsFeed({ items: [riskCard("9006", "widget#36")] })
  reply = { status: 502, text: "", recorded: true }
  await open()
  await screen.findByRole("region", { name: "Calls that need you" })
  await user.click(within(need("widget#36")).getByRole("button", { name: "Should have stopped it" }))
  await waitFor(() => expect(screen.queryByRole("listitem", { name: "widget#36" })).toBeNull())
  expect(screen.getByText("widget#36: Not sure it was done: the dashboard did not answer. Reading it again.")).toBeInTheDocument()
})

test("a call that cannot be answered is not offered: a card with no such option, or one this login may not answer", async () => {
  cards = decisionsFeed({
    items: [
      riskCard("9001", "widget#33", { options: [{ label: "Yes, all fine" }, { label: "Skip this card" }] }),
      riskCard("9002", "widget#32", { answerable: false }),
    ],
  })
  await open()
  await screen.findByRole("region", { name: "Calls that need you" })
  for (const b of within(within(need("widget#33")).getByRole("group", { name: "Answer widget#33" })).getAllByRole("button")) expect(b).toBeDisabled()
  for (const b of within(within(need("widget#32")).getByRole("group", { name: "Answer widget#32" })).getAllByRole("button")) expect(b).toBeDisabled()
  expect(need("widget#32")).toHaveTextContent("Only the people it is routed to, or an owner, can answer this one.")
})

test("no call needing you says so, and an unreadable list is unknown, never none", async () => {
  await open()
  expect(await screen.findByText("No call needs you right now.")).toBeInTheDocument()
  cleanup()
  cards = decisionsFeed({ items: null, unavailable: ["decisions"] })
  await open()
  expect(await screen.findByText("The calls that need you could not be read, so they are unknown.")).toBeInTheDocument()
})

test("Skip this PR sends the card's own skip option and clears the call, with or without a call in the record", async () => {
  const user = userEvent.setup()
  cards = decisionsFeed({ items: [riskCard("9001", "widget#32"), riskCard("9004", "widget#90")] })
  await open()
  await screen.findByRole("region", { name: "Calls that need you" })
  const skip = within(need("widget#32")).getByRole("button", { name: "Skip this PR" })
  expect(skip).toHaveAccessibleDescription(/Clears this call without teaching the checker anything/)
  expect(skip).toHaveAttribute("data-agent-confirm", "Clears widget#32 with no label: skip records none")
  await user.click(skip)
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0]).toEqual({ id: "9001", action: "answer", option: 4, label: "widget#32: Skip this PR" })
  expect(screen.queryByRole("listitem", { name: "widget#32" })).toBeNull()
  expect(within(need("widget#90")).getByRole("button", { name: "Skip this PR" })).toBeEnabled()
})

// The card reads at a glance: its title, one line of what changed and one of what set it off, then the buttons. Every
// touch and the full text sit behind More, shut until it is opened.
test("a call card shows one line of what changed and one of what set it off; every touch sits behind More until it is opened", async () => {
  const rows = checkpointCalls()
  const base = rows.find((r): r is CallRecord => r.kind === "call" && r.pr === 32)!
  const touched: CallRecord = {
    ...base,
    evidence: {
      ...base.evidence,
      floors: [
        { ...base.evidence.floors[0], evidence: [{ file: "apps/ledger/charge.kt", what: "charging lines" }, { file: "packages/store/schema.ts", what: "a dropped column" }] },
        ...base.evidence.floors.slice(1),
      ],
    },
  }
  feed = checkpointFeed({ calls: [touched, ...rows.filter((r) => r !== base)] })
  cards = decisionsFeed({ items: [riskCard("9001", "widget#32")] })
  const user = userEvent.setup()
  await open()
  const card = need("widget#32")
  expect(within(card).getByRole("heading", { level: 3 })).toHaveTextContent("widget#32")
  expect(card).toHaveTextContent("The checker called widget#32; it merged without anyone looking.")
  expect(card).toHaveTextContent("What set it off: CI, deploy, infrastructure - apps/ledger/charge.kt - charging lines")
  expect(within(card).getByRole("button", { name: "The call was right" })).toBeEnabled()
  expect(card).not.toHaveTextContent("packages/store/schema.ts")
  expect(card).not.toHaveTextContent("Also fired")
  await user.click(within(card).getByRole("button", { name: "More" }))
  expect(card).toHaveTextContent("packages/store/schema.ts - a dropped column")
  expect(card).toHaveTextContent("Also fired: a check failed at this head.")
})

test("a call's answer buttons work without More being opened", async () => {
  const user = userEvent.setup()
  cards = decisionsFeed({ items: [riskCard("9001", "widget#32")] })
  await open()
  await user.click(within(need("widget#32")).getByRole("button", { name: "The call was right" }))
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0]).toEqual({ id: "9001", action: "answer", option: 3, label: "widget#32: Block - it should not have merged" })
})

test("the voice showing a call past the first hundred highlights that call, not the newest", async () => {
  const [, , , , one] = checkpointCalls()
  const calls = Array.from({ length: 300 }, (_, i) => ({
    ...one,
    id: `widget#${1000 - i}@${String(i).padStart(40, "0")}`,
    pr: 1000 - i,
    at: new Date(Date.UTC(2026, 11, 5) - i * 60000).toISOString(),
  }))
  feed = checkpointFeed({ products: [checkpointProduct({ calls: 300 })], calls })
  await open("/risk?ws=alpha&pr=widget%23850&shown=1")
  await waitFor(() => expect(detail()).toHaveTextContent("widget#850"))
  expect(rowOf("widget#850")).toHaveAttribute("aria-selected", "true")
})
