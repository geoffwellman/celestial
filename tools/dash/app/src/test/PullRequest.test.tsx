import { render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { beforeAll, beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import type { PullCard, PullsFeed } from "../prs"
import { PullRequest } from "../screens/PullRequest"
import { backlogFeed, decisionsFeed, home, pipelinesFeed, shellFeed } from "./fixture"
import { PICTURE, card, pulls } from "./pulls-fixture"

let feed: PullsFeed
const posts: { url: string; body: Record<string, unknown> }[] = []
// a held answer for the orchestrator message: while set it waits; `actFail` makes cel give no answer at all
let actGate: Promise<void> | null = null
let actFail = false

// widget#8: a UI change with a before and after pair, a QA video, a backlog item with one criterion evidenced, and a
// floor-tripped risk call on the UI file it names
const widget8 = (over: Partial<PullCard> = {}) =>
  card({
    ws: "alpha",
    repo: "widget",
    number: 8,
    title: "Fix the gadget",
    review: "APPROVED",
    checks: "green",
    product: "widget",
    ui: true,
    summary: "The gadget page now lists every account.",
    visualsKind: "before/after",
    visuals: [
      { name: "widget-before.png", kind: "image", role: "before", src: PICTURE.before },
      { name: "widget-after.png", kind: "image", role: "after", src: PICTURE.after },
      { name: "widget-qa.mp4", kind: "video", role: "shot", src: PICTURE.clip },
    ],
    item: { id: "b91", title: "Accounts screen", status: "building", verdict: null, verdict_heads: {}, product: "widget", ws: "alpha" },
    criteria: [
      { id: "a1", text: "Lists every account", evidence: "Vitest + live screenshot" },
      { id: "a2", text: "No secret reaches the browser", evidence: null },
    ],
    risk: {
      call: "ask",
      score: null,
      rules: "r5",
      at: null,
      current: true,
      floor: { case: "ui-no-qa", title: "UI paths changed and no QA result", floor: "ask" },
      reasons: ["ask floor: ui-no-qa"],
      file: { file: "tools/dash/app/src/screens/Accounts.tsx", what: "214 lines added" },
    },
    ...over,
  })

beforeAll(() => {
  document.head.append(Object.assign(document.createElement("meta"), { name: "cel-csrf-token", content: "page-token-123" }))
})

// the dashboard's last landing, as its route gives it
let landRun: { started: string; finished: string | null; done: boolean; prs: { ws: string; ref: string; state: string; said: string }[] } | null = null

beforeEach(() => {
  posts.length = 0
  landRun = null
  actGate = null
  actFail = false
  history.replaceState(null, "", `/pr?${new URLSearchParams({ pr: "alpha/widget#8" })}`)
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      const u = String(url)
      if (u.startsWith("/api/v2/pulls")) return Response.json(feed)
      if (u.startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (u.startsWith("/api/v2/pipelines?")) return Response.json(pipelinesFeed())
      if (u.startsWith("/api/v2/backlog")) return Response.json(backlogFeed())
      if (u.startsWith("/api/v2/decisions")) return Response.json(decisionsFeed())
      if (u === "/api/actions/land-all") return Response.json({ run: landRun })
      if (u === "/api/v2/act") {
        posts.push({ url: u, body: JSON.parse(String(init?.body)) as Record<string, unknown> })
        if (actGate) await actGate
        if (actFail) throw new TypeError("Failed to fetch")
        return new Response("ok")
      }
      return Response.json(home())
    })
  )
})

test("reviewer history stays behind current shots, never paired as this PR's after picture", async () => {
  feed = pulls([widget8({ visuals: [
    { name: "now.png", kind: "image", role: "before", source: "builder", src: PICTURE.before },
    { name: "then.png", kind: "image", role: "after", source: "reviewer", headStatus: "older", head: "c".repeat(40), src: PICTURE.after },
    { name: "legacy.mp4", kind: "video", role: "shot", source: "reviewer", headStatus: "unknown", head: null, src: PICTURE.clip },
  ] })])
  render(<PullRequest ws="all" />)
  await screen.findByRole("heading", { name: "What it looks like" })
  expect(Array.from(document.querySelectorAll("figcaption"), (c) => c.textContent)).toEqual([
    "Builder screenshot · now.png", "Reviewer QA · older head cccccccccccc · then.png", "Reviewer QA · unknown head · legacy.mp4",
  ])
  expect(screen.queryByText("After (this PR)")).toBeNull()
})

test("a landing of this PR that is not known is said on its page, and corrects itself once the PR has been read", async () => {
  vi.useFakeTimers({ shouldAdvanceTime: true })
  try {
    const at = "2026-12-05T10:00:00.000Z"
    landRun = { started: at, finished: at, done: true, prs: [{ ws: "alpha", ref: "widget#8", state: "unknown", said: "" }] }
    feed = pulls([widget8({})])
    render(<PullRequest ws="all" />)
    expect(await screen.findByText("widget#8: not sure it landed - the merge got no answer and reading the PR did not settle it. Look at the PR before you land it again.")).toBeInTheDocument()
    landRun = { ...landRun, prs: [{ ws: "alpha", ref: "widget#8", state: "refused", said: "the merge got no answer, and the PR is still open" }] }
    await vi.advanceTimersByTimeAsync(15_000)
    expect(await screen.findByText("widget#8: not landed - the merge got no answer, and the PR is still open")).toBeInTheDocument()
    expect(screen.queryByText(/not sure it landed/)).toBeNull()
  } finally {
    vi.useRealTimers()
  }
})

test("a landing whose outcome is known, or another PR's, says nothing on this PR's page", async () => {
  const at = "2026-12-05T10:00:00.000Z"
  landRun = { started: at, finished: at, done: true, prs: [{ ws: "alpha", ref: "widget#8", state: "refused", said: "not approved" }, { ws: "alpha", ref: "widget#7", state: "unknown", said: "" }] }
  feed = pulls([widget8({})])
  render(<PullRequest ws="all" />)
  await screen.findByRole("heading", { name: "Land" })
  await waitFor(() => expect(vi.mocked(fetch).mock.calls.some(([u]) => String(u) === "/api/actions/land-all")).toBe(true))
  expect(screen.queryByText(/not sure it landed|not landed/)).toBeNull()
})

test("on the PR page an oversize clip is named with its size and not played", async () => {
  feed = pulls([widget8({ visuals: [{ name: "clip.webm", kind: "video", role: "shot", src: PICTURE.clip, size: 26 * 1048576, too_large: true }], visualsKind: "video" })])
  render(<PullRequest ws="all" />)
  expect(await screen.findByText("video too large to show (26.0 MB): clip.webm")).toBeInTheDocument()
  expect(document.querySelector(".pr-video video")).toBeNull()
})

test("the PR page shows the QA video playable, before and after side by side, the criteria ticked, and the risk call with its file", async () => {
  feed = pulls([widget8()])
  render(<PullRequest ws="all" />)
  expect(await screen.findByRole("heading", { name: "widget#8 · Fix the gadget" })).toBeInTheDocument()
  const video = screen.getByLabelText("Video: widget-qa.mp4")
  expect(video.tagName).toBe("VIDEO")
  expect(video).toHaveAttribute("controls")
  expect(video).toHaveAttribute("src", PICTURE.clip)
  const pair = document.querySelector(".pr-ba") as HTMLElement
  expect(within(pair).getByRole("img", { name: "Before: widget-before.png" })).toBeInTheDocument()
  expect(within(pair).getByRole("img", { name: "After: widget-after.png" })).toBeInTheDocument()
  const criteria = screen.getByRole("region", { name: "Backlog item b91: criteria" })
  expect(within(criteria).queryByText("✓")).toBeNull()
  expect(within(criteria).getByText("Lists every account")).toBeInTheDocument()
  expect(within(criteria).getByText(/builder says: evidenced/)).toBeInTheDocument()
  const risk = screen.getByRole("region", { name: /^Risk check/ })
  expect(within(risk).getByText("UI paths changed and no QA result")).toBeInTheDocument()
  expect(within(risk).getByText("tools/dash/app/src/screens/Accounts.tsx")).toBeInTheDocument()
  expect(within(risk).getByText(/214 lines added/)).toBeInTheDocument()
  const land = screen.getByRole("region", { name: "Land" })
  expect(within(land).getByRole("button", { name: "Land" })).toBeEnabled()
  expect(within(land).getByRole("button", { name: "Request changes" })).toBeInTheDocument()
  expect(within(land).getByRole("button", { name: "Ask a question" })).toBeInTheDocument()
})

test("Land is always shown, and disabled with its reason on it: changes asked, waiting on review, CI running, CI failing, CI not read, conflicts, draft", async () => {
  const cases: [Partial<Parameters<typeof widget8>[0]>, string][] = [
    [{ review: "CHANGES_REQUESTED" }, "Changes asked"],
    [{ review: "REVIEW_REQUIRED" }, "Waiting on review"],
    [{ review: "APPROVED", checks: "pending" }, "CI running"],
    [{ review: "APPROVED", checks: "failing" }, "CI failing"],
    [{ review: "APPROVED", checks: "unknown" }, "CI not read"],
    [{ review: "APPROVED", checks: "green", mergeable: "CONFLICTING" }, "Conflicts"],
    [{ review: "APPROVED", checks: "green", draft: true }, "Draft"],
  ]
  for (const [over, reason] of cases) {
    feed = pulls([widget8(over)])
    const { unmount } = render(<PullRequest ws="all" />)
    const land = await screen.findByRole("region", { name: "Land" })
    expect(within(land).getByRole("button", { name: "Land" })).toBeDisabled()
    expect(land.querySelector(".pr-held")).toHaveTextContent(reason)
    unmount()
  }
})

test("Request changes sends the note to the product's orchestrator, naming the PR", async () => {
  const user = userEvent.setup()
  feed = pulls([widget8()])
  render(<PullRequest ws="all" />)
  await user.type(await screen.findByRole("textbox"), "please split the file")
  await user.click(screen.getByRole("button", { name: "Request changes" }))
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0]).toEqual({
    url: "/api/v2/act",
    body: { action: "message", target: "widget-orch", args: { ws: "alpha", text: "Changes requested on widget#8: please split the file" } },
  })
  expect(await screen.findByText("Sent to widget-orch.")).toBeInTheDocument()
})

test("a request to the orchestrator says it is being sent at once, holds both buttons until it answers, and sends once", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  actGate = promise
  feed = pulls([widget8()])
  render(<PullRequest ws="all" />)
  await user.type(await screen.findByRole("textbox"), "please split the file")
  await user.click(screen.getByRole("button", { name: "Request changes" }))
  expect(screen.getByText("Sending the changes request to widget-orch.")).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Request changes" })).toHaveAttribute("aria-disabled", "true")
  expect(screen.getByRole("button", { name: "Ask a question" })).toHaveAttribute("aria-disabled", "true")
  await user.click(screen.getByRole("button", { name: "Ask a question" }))
  resolve()
  expect(await screen.findByText("Sent to widget-orch.")).toBeInTheDocument()
  expect(screen.queryByText("Sending the changes request to widget-orch.")).toBeNull()
  expect(posts).toHaveLength(1)
})

test("asking for visuals says it is asking at once, and says it is asked only once the orchestrator has answered", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  actGate = promise
  feed = pulls([widget8({ visuals: [], visualsKind: null })])
  render(<PullRequest ws="all" />)
  await user.click(await screen.findByRole("button", { name: "Ask for visuals" }))
  expect(screen.getByText("Asking widget-orch for visuals.")).toBeInTheDocument()
  expect(screen.queryByText("Asked widget-orch for visuals.")).toBeNull()
  resolve()
  expect(await screen.findByText("Asked widget-orch for visuals.")).toBeInTheDocument()
})

test("when cel gives no answer to the orchestrator message, the page says it does not know, and the text is kept", async () => {
  const user = userEvent.setup()
  actFail = true
  feed = pulls([widget8()])
  render(<PullRequest ws="all" />)
  await user.type(await screen.findByRole("textbox"), "please split the file")
  await user.click(screen.getByRole("button", { name: "Request changes" }))
  expect(await screen.findByText("Not sure it was sent: cel did not answer. Look at the agent's messages on Agents or Runs before you send it again.")).toBeInTheDocument()
  expect(screen.getByRole("textbox")).toHaveValue("please split the file")
  expect(screen.getByRole("button", { name: "Request changes" })).not.toHaveAttribute("aria-disabled", "true")
})

test("a UI PR with no screenshots or video says so, and asks its orchestrator for them", async () => {
  const user = userEvent.setup()
  feed = pulls([widget8({ visuals: [], visualsKind: null })])
  render(<PullRequest ws="all" />)
  expect(await screen.findByText("No screenshots or video attached.")).toBeInTheDocument()
  await user.click(screen.getByRole("button", { name: "Ask for visuals" }))
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0]).toEqual({
    url: "/api/v2/act",
    body: { action: "message", target: "widget-orch", args: { ws: "alpha", text: "Attach before and after screenshots and a short clip to widget#8." } },
  })
})

test("the rail lists Pull requests with the open PRs count, and the address opens the screen", async () => {
  history.replaceState(null, "", "/pulls")
  feed = pulls([widget8()])
  render(<App />)
  expect(await screen.findByRole("heading", { name: "Pull requests" })).toBeInTheDocument()
  const link = await screen.findByRole("link", { name: /^Pull requests/ })
  expect(link).toHaveTextContent(String(home().prs.length))
  expect(await screen.findByRole("link", { name: "widget#8" })).toBeInTheDocument()
})

test("a criterion is never a bare tick: with no lead verdict it says the builder's claim, and with one it shows the verdict", async () => {
  feed = pulls([widget8({
    item: { id: "b91", title: "Accounts", status: "building", verdict: null, verdict_heads: {}, product: "widget", ws: "alpha" },
    criteria: [{ id: "a1", text: "Lists every account", evidence: "unit test" }, { id: "a2", text: "Shows the pool", evidence: null }],
  })])
  render(<PullRequest ws="all" />)
  const criteria = await screen.findByRole("region", { name: /Backlog item b91: criteria/ })
  expect(within(criteria).queryByText("✓")).toBeNull()
  expect(within(criteria).getByText(/builder says: evidenced/)).toBeInTheDocument()
  expect(within(criteria).getByText(/Not evidenced yet/)).toBeInTheDocument()
})

test("a criterion shows the lead's verdict where the item has one", async () => {
  feed = pulls([widget8({
    item: { id: "b91", title: "Accounts", status: "accepted", verdict: "accepted", verdict_heads: { "widget#8": "a".repeat(40) }, product: "widget", ws: "alpha" },
    criteria: [{ id: "a1", text: "Lists every account", evidence: "unit test" }],
  })])
  render(<PullRequest ws="all" />)
  const criteria = await screen.findByRole("region", { name: /Backlog item b91: criteria/ })
  expect(within(criteria).getByText(/lead accepted/)).toBeInTheDocument()
  expect(within(criteria).queryByText(/builder says/)).toBeNull()
  expect(within(criteria).getByText("✓")).toBeInTheDocument()
})

test("a rejected verdict is never ticked: its criteria show a cross and say the lead rejected them", async () => {
  feed = pulls([widget8({
    item: { id: "b91", title: "Accounts", status: "rejected", verdict: "rejected", verdict_heads: { "widget#8": "a".repeat(40) }, product: "widget", ws: "alpha" },
    criteria: [{ id: "a1", text: "Lists every account", evidence: "unit test" }],
  })])
  render(<PullRequest ws="all" />)
  const criteria = await screen.findByRole("region", { name: /Backlog item b91: criteria/ })
  expect(within(criteria).queryByText("✓")).toBeNull()
  expect(within(criteria).getByText("✗")).toBeInTheDocument()
  expect(within(criteria).getByText(/lead rejected/)).toBeInTheDocument()
  expect(within(criteria).getByText("Lists every account").closest("li")).toHaveAttribute("data-open", "true")
})

test("a verdict given at another head, or kept after built, judged nothing here: no crosses, the builder's claim and an earlier-head line", async () => {
  feed = pulls([widget8({
    item: { id: "b91", title: "Accounts", status: "built", verdict: "rejected", verdict_heads: { "widget#7": "c".repeat(40) }, product: "widget", ws: "alpha" },
    criteria: [{ id: "a1", text: "Lists every account", evidence: "unit test" }],
  })])
  render(<PullRequest ws="all" />)
  const criteria = await screen.findByRole("region", { name: /Backlog item b91: criteria/ })
  expect(within(criteria).queryByText("✗")).toBeNull()
  expect(within(criteria).queryByText(/lead rejected$/)).toBeNull()
  expect(within(criteria).getByText(/builder says: evidenced/)).toBeInTheDocument()
  expect(within(criteria).getByText("Lead rejected an earlier head.")).toBeInTheDocument()
})

test("a verdict at an earlier push of this same PR is an earlier head too", async () => {
  feed = pulls([widget8({
    item: { id: "b91", title: "Accounts", status: "accepted", verdict: "accepted", verdict_heads: { "widget#8": "d".repeat(40) }, product: "widget", ws: "alpha" },
    criteria: [{ id: "a1", text: "Lists every account", evidence: "unit test" }],
  })])
  render(<PullRequest ws="all" />)
  const criteria = await screen.findByRole("region", { name: /Backlog item b91: criteria/ })
  expect(within(criteria).queryByText("✓")).toBeNull()
  expect(within(criteria).getByText("Lead accepted an earlier head.")).toBeInTheDocument()
})

test("an accepted item that has since landed still counts the lead's verdict at this head", async () => {
  feed = pulls([widget8({
    item: { id: "b91", title: "Accounts", status: "landed", verdict: "accepted", verdict_heads: { "widget#8": "a".repeat(40) }, product: "widget", ws: "alpha" },
    criteria: [{ id: "a1", text: "Lists every account", evidence: "unit test" }],
  })])
  render(<PullRequest ws="all" />)
  const criteria = await screen.findByRole("region", { name: /Backlog item b91: criteria/ })
  expect(within(criteria).getByText(/lead accepted/)).toBeInTheDocument()
  expect(within(criteria).queryByText(/earlier head/)).toBeNull()
})

test("a feed from a server that sends no verdict_heads yet does not break the page", async () => {
  const item = { id: "b91", title: "Accounts", status: "rejected", verdict: "rejected", product: "widget", ws: "alpha" }
  feed = pulls([widget8({ item: item as never, criteria: [{ id: "a1", text: "Lists every account", evidence: "unit test" }] })])
  render(<PullRequest ws="all" />)
  const criteria = await screen.findByRole("region", { name: /Backlog item b91: criteria/ })
  expect(within(criteria).getByText("Lead rejected an earlier head.")).toBeInTheDocument()
})
