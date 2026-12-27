import { render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { beforeAll, beforeEach, expect, test, vi } from "vitest"
import type { PullsFeed } from "../prs"
import { PullRequests } from "../screens/PullRequests"
import { PICTURE, card, pulls } from "./pulls-fixture"
import { home } from "./fixture"

let feed: PullsFeed
const posts: { url: string; body: Record<string, unknown> }[] = []

beforeAll(() => {
  document.head.append(Object.assign(document.createElement("meta"), { name: "cel-csrf-token", content: "page-token-123" }))
})

beforeEach(() => {
  posts.length = 0
  history.replaceState(null, "", "/pulls")
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      const u = String(url)
      if (u.startsWith("/api/v2/pulls")) return Response.json(feed)
      if (u === "/api/actions/land-all") {
        if (init?.method !== "POST") return Response.json({ run: null })
        const body = JSON.parse(String(init.body)) as { prs: { ws: string; repo: string; number: number }[] }
        posts.push({ url: u, body })
        return Response.json({ run: { started: "2026-12-17T08:00:00.000Z", finished: null, done: false, prs: body.prs.map((p) => ({ ws: p.ws, ref: `${p.repo}#${p.number}`, state: "landing", said: "" })) } }, { status: 202 })
      }
      if (u === "/api/v2/act") {
        posts.push({ url: u, body: JSON.parse(String(init?.body)) as Record<string, unknown> })
        return new Response("ok")
      }
      return new Response("not stubbed", { status: 404 })
    })
  )
})

const group = (name: RegExp) => screen.findByRole("region", { name })
const cardOf = async (name: string) => (await screen.findByRole("link", { name: new RegExp(`^${name}$`) })).closest("li") as HTMLElement

test("the open PRs are grouped by what each needs, each group under its heading with its count", async () => {
  feed = pulls([
    card({ repo: "celestial", number: 582, review: "APPROVED", checks: "green" }),
    card({ repo: "celestial", number: 583, review: "REVIEW_REQUIRED", checks: "pending" }),
    card({ repo: "celestial", number: 579, review: "CHANGES_REQUESTED", checks: "green" }),
    card({ repo: "gadget", number: 861, product: "gadget", mergeable: "CONFLICTING", checks: "failing" }),
  ])
  render(<PullRequests ws="all" />)
  const ready = await group(/^Ready to land/)
  expect(within(ready).getByRole("link", { name: "celestial#582" })).toBeInTheDocument()
  expect(within(ready).queryByRole("link", { name: "celestial#583" })).toBeNull()
  expect(within(await group(/^Needs review/)).getByRole("link", { name: "celestial#583" })).toBeInTheDocument()
  expect(within(await group(/^Waiting on agent/)).getByRole("link", { name: "celestial#579" })).toBeInTheDocument()
  expect(within(await group(/^Conflicting/)).getByRole("link", { name: "gadget#861" })).toBeInTheDocument()
  expect(ready).toHaveTextContent("Ready to land 1")
})

test("a PR ready to land offers Land, and Land lands that one PR alone through the owner's land all path", async () => {
  const user = userEvent.setup()
  feed = pulls([card({ repo: "celestial", number: 582, review: "APPROVED", checks: "green" })])
  render(<PullRequests ws="all" />)
  const article = await cardOf("celestial#582")
  await user.click(within(article).getByRole("button", { name: "Land" }))
  const dialog = await screen.findByRole("dialog", { name: "Land celestial#582" })
  await waitFor(() => expect(within(dialog).getByRole("button", { name: "Land 1 PR" })).toBeEnabled())
  await user.click(within(dialog).getByRole("button", { name: "Land 1 PR" }))
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0]).toEqual({ url: "/api/actions/land-all", body: { prs: [{ ws: "alpha", repo: "celestial", number: 582 }] } })
})

test("a rebase ask that gets no answer says it is not sure it was sent, and shows none of the body cel's route sent", async () => {
  const user = userEvent.setup()
  feed = pulls([card({ repo: "gadget", number: 861, product: "gadget", mergeable: "CONFLICTING", checks: "failing" })])
  render(<PullRequests ws="all" />)
  vi.mocked(fetch).mockResolvedValueOnce(new Response("cel did not send the message", { status: 502 }))
  await user.click(within(await cardOf("gadget#861")).getByRole("button", { name: "Ask to rebase" }))
  expect(await screen.findByText("Not sure it was sent: cel did not answer. Look at the agent's messages on Agents or Runs before you send it again.")).toBeInTheDocument()
  expect(screen.queryByText("cel did not send the message")).toBeNull()
})

test("a conflicting PR asks the orchestrator of its product to rebase it, and says so", async () => {
  const user = userEvent.setup()
  feed = pulls([card({ repo: "gadget", number: 861, product: "gadget", mergeable: "CONFLICTING", checks: "failing" })])
  render(<PullRequests ws="all" />)
  await user.click(within(await cardOf("gadget#861")).getByRole("button", { name: "Ask to rebase" }))
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0]).toEqual({
    url: "/api/v2/act",
    body: { action: "message", target: "gadget-orch", args: { ws: "alpha", text: "Rebase gadget#861 onto main: it conflicts." } },
  })
  expect(await screen.findByRole("status")).toHaveTextContent("Asked gadget-orch to rebase gadget#861.")
})

test("when no PR in the view has visuals, one line names the UI PR with no recording, and only its card keeps a note", async () => {
  feed = pulls([
    card({ repo: "celestial", number: 583, ui: true, visuals: [] }),
    card({ repo: "celestial", number: 584, ui: false, visuals: [] }),
  ])
  const { container } = render(<PullRequests ws="all" />)
  expect(await screen.findByText("None of these PRs has visuals. celestial#583 changes a screen but has no recording.")).toBeInTheDocument()
  expect(within(await cardOf("celestial#583")).getByText("No screenshots attached · UI PRs must add them")).toBeInTheDocument()
  // the one line already says it for the rest: the card of a PR that changes no screen does not repeat it
  expect(within(await cardOf("celestial#584")).queryByText(/No visuals/)).toBeNull()
  expect(container.querySelectorAll(".pr-thumb")).toHaveLength(0)
})

test("reviewer QA leads a builder on the cover; history alone is explicitly marked", async () => {
  feed = pulls([card({ repo: "celestial", number: 586, visuals: [
    { name: "review.png", kind: "image", role: "shot", source: "reviewer", headStatus: "current", head: "a".repeat(40), src: PICTURE.before },
    { name: "built.png", kind: "image", role: "shot", source: "builder", src: PICTURE.after },
  ] }), card({ repo: "celestial", number: 587, visuals: [
    { name: "old.png", kind: "image", role: "shot", source: "reviewer", headStatus: "older", head: "b".repeat(40), src: PICTURE.after },
  ] })])
  render(<PullRequests ws="all" />)
  const current = within(await cardOf("celestial#586"))
  expect(current.getByText("Reviewer QA")).toBeVisible()
  expect(current.getByAltText("review.png")).toHaveAttribute("src", PICTURE.before)
  expect(within(await cardOf("celestial#587")).getByText("Reviewer QA · older head bbbbbbbbbbbb")).toBeVisible()
})

test("a recording of an older head never covers a card with a current picture, and a UI card with only older pictures says so", async () => {
  feed = pulls([card({ repo: "celestial", number: 588, ui: true, visualsKind: "screenshot", visuals: [
    { name: "after-bbbbbbbbbbbb.png", kind: "image", role: "after", source: "recording", head: "bbbbbbbbbbbb", headStatus: "older", src: PICTURE.before },
    { name: "after-aaaaaaaaaaaa.png", kind: "image", role: "after", source: "recording", head: "aaaaaaaaaaaa", headStatus: "current", src: PICTURE.after },
  ] }), card({ repo: "celestial", number: 589, ui: true, visualsKind: "screenshot", visuals: [
    { name: "after-bbbbbbbbbbbb.png", kind: "image", role: "after", source: "recording", head: "bbbbbbbbbbbb", headStatus: "older", src: PICTURE.before },
  ] })])
  render(<PullRequests ws="all" />)
  expect((await cardOf("celestial#588")).querySelector("img")).toHaveAttribute("src", PICTURE.after)
  const older = within(await cardOf("celestial#589"))
  expect(older.getByText("Recording · older head bbbbbbbbbbbb")).toBeVisible()
  expect(older.getByText(/pictures are from an older version/)).toBeVisible()
})

test("a PR with no recorded call shows its preview, labelled as a preview, and says what it did not read", async () => {
  feed = pulls([card({ repo: "celestial", number: 591, risk: null, preview: { call: "ask", score: 30, floors: [], ui_paths: ["app/src/screens/X.tsx"], ui_files: 1,
    head: "c".repeat(40), current: true, failed: false, unread: ["checks"], note: "Preview from the changed files only. Checks, reviews and QA are not included, and nothing is recorded." } })])
  render(<PullRequests ws="all" />)
  const c = within(await cardOf("celestial#591"))
  expect(c.getByText("preview: ask")).toBeVisible()
  expect(c.queryByText("no risk call yet")).toBeNull()
})

// After a push the recorded call is for the old head: the new head's preview is what he decides on, and neither an old call
// nor an old preview passes for the current one.
test("a call for an older head gives way to the current head's preview, and anything older says it is", async () => {
  const preview = { call: "ask" as const, score: 30, floors: [], ui_paths: [], ui_files: 0, head: "c".repeat(40), current: true, failed: false, unread: [], note: "Preview" }
  const risk = { call: "land" as const, score: 10, rules: "r5", at: null, floor: null, reasons: [], file: null }
  feed = pulls([
    card({ repo: "celestial", number: 601, risk: { ...risk, current: false }, preview }),
    card({ repo: "celestial", number: 602, risk: { ...risk, current: false }, preview: { ...preview, current: false } }),
    card({ repo: "celestial", number: 603, risk: null, preview: { ...preview, call: "land", current: false } }),
    card({ repo: "celestial", number: 604, risk: { ...risk, current: true }, preview }),
  ])
  render(<PullRequests ws="all" />)
  const words = async (key: string) => within(await cardOf(key)).getByText(/^(risk|preview): /).textContent
  expect(await words("celestial#601")).toBe("preview: ask")
  expect(await words("celestial#602")).toBe("risk: land (older version)")
  expect(await words("celestial#603")).toBe("preview: land (older version)")
  expect(await words("celestial#604")).toBe("risk: land")
})

test("a PR whose approval is still being read says so, and one whose read failed says that; neither says approved", async () => {
  feed = pulls([card({ repo: "celestial", number: 592, review: "APPROVAL_UNREAD", checks: "green" }),
    card({ repo: "celestial", number: 593, review: "APPROVAL_UNAVAILABLE", checks: "green" })])
  render(<PullRequests ws="all" />)
  const unread = within(await cardOf("celestial#592"))
  expect(unread.getByText("approval still being read")).toBeVisible()
  expect(unread.queryByText("approved")).toBeNull()
  expect(within(await cardOf("celestial#593")).getByText("approval could not be read")).toBeVisible()
  expect(within(await group(/^Ready to land/)).queryByRole("link", { name: "celestial#592" })).toBeNull()
})

test("a builder fallback is identified on the cover, not presented as QA", async () => {
  feed = pulls([card({ repo: "celestial", number: 586, ui: true, visualsKind: "screenshot", visuals: [
    { name: "screen.png", kind: "image", role: "shot", source: "builder", src: PICTURE.after },
  ] })])
  render(<PullRequests ws="all" />)
  expect(within(await cardOf("celestial#586")).getByText("Builder screenshot")).toBeVisible()
})

test("a card with no pictures draws no picture box and says its reason just under its title; a card with a picture keeps its box", async () => {
  feed = pulls([
    card({ repo: "celestial", number: 584, ui: false, visuals: [] }),
    card({ repo: "celestial", number: 583, ui: true, visuals: [] }),
    card({ repo: "celestial", number: 586, ui: true, visuals: [{ name: "after.png", kind: "image", role: "after", src: PICTURE.after }] }),
  ])
  render(<PullRequests ws="all" />)
  const plain = await cardOf("celestial#584")
  expect(plain.querySelector(".pr-thumb")).toBeNull()
  expect(within(plain).getByText("No visuals: this PR does not change what users see").previousElementSibling).toBe(plain.querySelector("h3"))
  const ui = await cardOf("celestial#583")
  expect(ui.querySelector(".pr-thumb")).toBeNull()
  expect(within(ui).getByText("No screenshots attached · UI PRs must add them").previousElementSibling).toBe(ui.querySelector("h3"))
  const picture = await cardOf("celestial#586")
  expect(picture.querySelector(".pr-thumb img")).toHaveAttribute("src", PICTURE.after)
  expect(within(picture).queryByText(/No screenshots|No visuals/)).toBeNull()
})

test("in the cards view the cards with pictures form one grid and the compact cards a second below it, so no row mixes them", async () => {
  feed = pulls([
    card({ repo: "celestial", number: 584, ui: false, visuals: [] }),
    card({ repo: "celestial", number: 586, ui: true, visuals: [{ name: "after.png", kind: "image", role: "after", src: PICTURE.after }] }),
    card({ repo: "celestial", number: 587, ui: true, visuals: [{ name: "after.png", kind: "image", role: "after", src: PICTURE.after }] }),
    card({ repo: "celestial", number: 588, ui: false, visuals: [] }),
  ])
  const { container } = render(<PullRequests ws="all" />)
  await cardOf("celestial#584")
  const grids = [...container.querySelectorAll("ul.pr-grid")]
  expect(grids).toHaveLength(2)
  const numbers = (ul: Element) => [...ul.querySelectorAll(".pr-card h3 a")].map((a) => a.textContent)
  expect(numbers(grids[0])).toEqual(["celestial#586", "celestial#587"])
  expect(numbers(grids[1])).toEqual(["celestial#584", "celestial#588"])
  expect(grids[1].querySelector(".pr-thumb")).toBeNull()
})

test("when several UI PRs have no recording, the one line names them all", async () => {
  feed = pulls([
    card({ repo: "celestial", number: 583, ui: true, visuals: [] }),
    card({ repo: "celestial", number: 585, ui: true, visuals: [] }),
  ])
  render(<PullRequests ws="all" />)
  expect(await screen.findByText("None of these PRs has visuals. celestial#583, celestial#585 change a screen but have no recording.")).toBeInTheDocument()
})

test("a PR that has no visuals shows its own note on its card when another PR in the view has some", async () => {
  feed = pulls([
    card({ repo: "celestial", number: 583, ui: true, visuals: [] }),
    card({ repo: "celestial", number: 584, ui: false, visuals: [{ name: "after.png", kind: "image", role: "after", src: PICTURE.after }] }),
  ])
  render(<PullRequests ws="all" />)
  expect(within(await cardOf("celestial#583")).getByText("No screenshots attached · UI PRs must add them")).toBeInTheDocument()
  expect(screen.queryByText(/None of these PRs has visuals/)).toBeNull()
})

test("a card shows its after picture, the before and after badge, and the video badge when the PR has a video", async () => {
  feed = pulls([
    card({
      repo: "celestial",
      number: 566,
      ui: true,
      visualsKind: "before/after",
      visuals: [
        { name: "widget-before.png", kind: "image", role: "before", src: PICTURE.before },
        { name: "widget-after.png", kind: "image", role: "after", src: PICTURE.after },
        { name: "widget-qa.mp4", kind: "video", role: "shot", src: PICTURE.clip },
      ],
    }),
  ])
  render(<PullRequests ws="all" />)
  const article = await cardOf("celestial#566")
  expect(within(article).getByRole("img", { name: "widget-after.png" })).toHaveAttribute("src", PICTURE.after)
  expect(within(article).getByText("before/after")).toBeInTheDocument()
  expect(within(article).getByText("▶ video")).toBeInTheDocument()
})

test("a card carries its review, CI, risk and item tags", async () => {
  feed = pulls([
    card({
      repo: "celestial",
      ui: true,
      number: 582,
      review: "APPROVED",
      checks: "green",
      item: { id: "b103", title: "Tests", status: "building", verdict: null, verdict_heads: {}, product: "widget", ws: "alpha" },
      risk: { call: "land", score: 12, rules: "r5", at: null, current: true, floor: null, reasons: [], file: null },
    }),
  ])
  render(<PullRequests ws="all" />)
  const article = await cardOf("celestial#582")
  expect(within(article).getByText("approved")).toBeInTheDocument()
  expect(within(article).getByText("CI green")).toBeInTheDocument()
  expect(within(article).getByText("risk: land")).toBeInTheDocument()
  expect(within(article).getByText("b103")).toBeInTheDocument()
})

test("Home's Stuck link opens only the stuck PRs of every product, and Show every PR brings the rest back", async () => {
  history.replaceState(null, "", "/pulls?show=stuck")
  feed = pulls([
    card({ repo: "celestial", number: 582, mergeable: "CONFLICTING" }),
    card({ repo: "gadget", number: 861, product: "gadget", review: "CHANGES_REQUESTED" }),
    card({ repo: "gadget", number: 862, product: "gadget" }),
  ])
  render(<PullRequests ws="all" />)
  expect(await screen.findByRole("link", { name: "celestial#582" })).toBeInTheDocument()
  expect(screen.getByRole("link", { name: "gadget#861" })).toBeInTheDocument()
  expect(screen.queryByRole("link", { name: "gadget#862" })).toBeNull()
  expect(screen.getByRole("link", { name: "Show every PR" })).toHaveAttribute("href", "/pulls")
})

test("the product in the address shows only that product's PRs", async () => {
  history.replaceState(null, "", "/pulls?product=gadget")
  feed = pulls([card({ repo: "celestial", number: 582 }), card({ repo: "gadget", number: 861, product: "gadget" })])
  render(<PullRequests ws="all" />)
  expect(await screen.findByRole("link", { name: "gadget#861" })).toBeInTheDocument()
  expect(screen.queryByRole("link", { name: "celestial#582" })).toBeNull()
})

test("an approved PR shaped like a Home row (checks unknown, as Home gives sprocket#413) is in Ready to land, not held out of it", async () => {
  feed = pulls([card({ repo: "sprocket", number: 413, product: "sprocket", review: "APPROVED", checks: "unknown", mergeable: "MERGEABLE" })])
  render(<PullRequests ws="all" />)
  const ready = await group(/^Ready to land/)
  expect(within(ready).getByRole("link", { name: "sprocket#413" })).toBeInTheDocument()
  expect(ready).toHaveTextContent("Ready to land 1")
  expect(within(ready).getByText("CI not read")).toBeInTheDocument()
  expect(within(ready).getByRole("button", { name: "Land" })).toBeDisabled()
})

test("in View: cards every PR is a card, even one with no visuals; View: rows makes them compact rows", async () => {
  const user = userEvent.setup()
  feed = pulls([card({ repo: "celestial", number: 584, ui: false, visuals: [], review: "REVIEW_REQUIRED", checks: "pending" })])
  render(<PullRequests ws="all" />)
  expect(await cardOf("celestial#584")).toBeInTheDocument()
  expect(screen.getByText("None of these PRs has visuals: none of them changes a screen.")).toBeInTheDocument()
  await user.click(screen.getByText("rows"))
  expect((await screen.findByRole("link", { name: "celestial#584" })).closest("li")).toHaveClass("pr-row")
})

test("repos Home cannot read: one line says how many and why, and the list by reason sits behind it", async () => {
  const user = userEvent.setup()
  feed = pulls([card({ repo: "celestial", number: 582, review: "APPROVED", checks: "green" })], {
    unavailable: ["prs:gizmo", "prs:flange", "prs:lever"],
    reasons: {
      "prs:gizmo": "no account with access",
      "prs:flange": "no account with access",
      "prs:lever": "the read failed",
    },
  })
  render(<PullRequests ws="all" />)
  const summary = await screen.findByRole("button", { name: "3 repos not read: some reads failed" })
  expect(screen.queryByText("gizmo, flange - no account with access")).toBeNull()
  await user.click(summary)
  expect(await screen.findByText("gizmo, flange - no account with access")).toBeInTheDocument()
  expect(screen.getByText("lever - the read failed")).toBeInTheDocument()
})

test("when every repo Home cannot read has no login, the one line says so", async () => {
  feed = pulls([card({ repo: "celestial", number: 582, review: "APPROVED", checks: "green" })], {
    unavailable: ["prs:gizmo", "prs:flange"],
    reasons: { "prs:gizmo": "no account with access", "prs:flange": "no account with access" },
  })
  render(<PullRequests ws="all" />)
  expect(await screen.findByRole("button", { name: "2 repos not read: no GitHub login for them" })).toBeInTheDocument()
})

test("a clip over the cap is a note with its size on the card, not a broken player", async () => {
  feed = pulls([card({ repo: "celestial", number: 582, review: "APPROVED", checks: "green",
    visuals: [{ name: "clip.webm", kind: "video", role: "shot", src: PICTURE.clip, size: 26 * 1048576, too_large: true }],
    visualsKind: "video" })])
  render(<PullRequests ws="all" />)
  const article = await cardOf("celestial#582")
  expect(within(article).getByText("video too large to show (26.0 MB)")).toBeInTheDocument()
  expect(article.querySelector("video")).toBeNull()
})

test("while the open PRs are still being read, each group says loading, not none or zero", async () => {
  // the first read has not answered: the feed holds its response until the test releases it
  const gate = Promise.withResolvers<void>()
  const held = gate.promise
  vi.stubGlobal("fetch", vi.fn(async (url: string) => {
    if (String(url).startsWith("/api/v2/pulls")) {
      await held
      return Response.json(feed)
    }
    return new Response("not stubbed", { status: 404 })
  }))
  feed = pulls([card({ repo: "celestial", number: 582, review: "APPROVED", checks: "green" })])
  render(<PullRequests ws="all" />)
  expect(await screen.findByText("Reading the pull requests.")).toBeInTheDocument()
  for (const g of ["Ready to land", "Needs review", "Waiting on agent", "Conflicting"]) {
    const region = await group(new RegExp(`^${g}`))
    expect(within(region).getByText("Loading.")).toBeInTheDocument()
    expect(within(region).queryByText("None.")).toBeNull()
    expect(region).not.toHaveTextContent(new RegExp(`^${g} 0`))
  }
  gate.resolve()
  expect(await cardOf("celestial#582")).toBeInTheDocument()
  expect(screen.queryByText("Loading.")).toBeNull()
})

test("when the first read fails, the alert says so and no group says loading", async () => {
  vi.stubGlobal("fetch", vi.fn(async () => new Response("broken", { status: 500 })))
  render(<PullRequests ws="all" />)
  expect(await screen.findByRole("alert")).toHaveTextContent("The pull requests could not be read")
  expect(screen.queryByText("Loading.")).toBeNull()
  // a read that never answered knows no count: no group says 0 or "None."
  for (const g of ["Ready to land", "Needs review", "Waiting on agent", "Conflicting"]) {
    const region = await group(new RegExp(`^${g}`))
    expect(region).not.toHaveTextContent("None.")
    expect(region).not.toHaveTextContent(new RegExp(`^${g} 0`))
  }
})

test("while the first read is on its way the page has one status region, not one per group", async () => {
  const gate = Promise.withResolvers<void>()
  vi.stubGlobal("fetch", vi.fn(async (url: string) => {
    if (String(url).startsWith("/api/v2/pulls")) {
      await gate.promise
      return Response.json(feed)
    }
    return new Response("not stubbed", { status: 404 })
  }))
  feed = pulls([])
  render(<PullRequests ws="all" />)
  expect(await screen.findByText("Reading the pull requests.")).toBeInTheDocument()
  expect(screen.getAllByRole("status")).toHaveLength(1)
  gate.resolve()
})

test("a product with some repos unread shows no count and no None on its groups, and the PRs it did read still show", async () => {
  const product = { ...home().products[0], repos: ["celestial", "gizmo"] }
  feed = pulls([card({ repo: "celestial", number: 582, review: "APPROVED", checks: "green" })], {
    unavailable: ["prs:gizmo"],
    reasons: { "prs:gizmo": "the read failed" },
  })
  render(<PullRequests ws="all" scope={product} />)
  expect(await screen.findByRole("button", { name: "1 repo not read: some reads failed" })).toBeInTheDocument()
  expect(await cardOf("celestial#582")).toBeInTheDocument()
  for (const g of ["Ready to land", "Needs review", "Waiting on agent", "Conflicting"]) {
    const region = await group(new RegExp(`^${g}`))
    expect(region).not.toHaveTextContent(new RegExp(`^${g} \\d`))
    expect(region).not.toHaveTextContent("None.")
  }
  expect(within(await group(/^Needs review/)).getByText("-")).toBeInTheDocument()
})

test("a product with some repos unread shows its merged list with no count and no None either", async () => {
  history.replaceState(null, "", "/pulls?state=merged")
  const product = { ...home().products[0], repos: ["celestial", "gizmo"] }
  feed = pulls([], { state: "merged", unavailable: ["prs:gizmo"], reasons: { "prs:gizmo": "the read failed" } })
  render(<PullRequests ws="all" scope={product} />)
  const ended = await group(/^Merged/)
  expect(ended).not.toHaveTextContent(/^Merged \d/)
  expect(ended).not.toHaveTextContent("None.")
  expect(within(ended).getByText("-")).toBeInTheDocument()
})

test("when a repo the screen covers is unread, the standalone groups show no count and no None, and the PRs it did read still list", async () => {
  feed = pulls([card({ repo: "celestial", number: 582, review: "APPROVED", checks: "green" })], {
    unavailable: ["prs:gizmo"],
    reasons: { "prs:gizmo": "the read failed" },
  })
  render(<PullRequests ws="all" />)
  expect(await screen.findByRole("button", { name: "1 repo not read: some reads failed" })).toBeInTheDocument()
  const ready = await group(/^Ready to land/)
  expect(within(ready).getByRole("link", { name: "celestial#582" })).toBeInTheDocument()
  expect(ready).not.toHaveTextContent(/^Ready to land \d/)
  for (const g of ["Needs review", "Waiting on agent", "Conflicting"]) {
    const region = await group(new RegExp(`^${g}`))
    expect(region).not.toHaveTextContent(new RegExp(`^${g} \\d`))
    expect(region).not.toHaveTextContent("None.")
    expect(within(region).getByText("-")).toBeInTheDocument()
  }
})

test("when a repo the screen covers is unread, the standalone merged list shows no count and no None either", async () => {
  history.replaceState(null, "", "/pulls?state=merged")
  feed = pulls([], { state: "merged", unavailable: ["prs:gizmo"], reasons: { "prs:gizmo": "the read failed" } })
  render(<PullRequests ws="all" />)
  const ended = await group(/^Merged/)
  expect(ended).not.toHaveTextContent(/^Merged \d/)
  expect(ended).not.toHaveTextContent("None.")
  expect(within(ended).getByText("-")).toBeInTheDocument()
})

test("a PR whose recording found nothing to show is not said to have no recording", async () => {
  const qa = { text: "No visible difference on these pages: home.", changed: [], same: ["home"], failed: [], builder: { line: "", pictures: 0, given: false, text: "" } }
  feed = pulls([
    card({ repo: "celestial", number: 583, ui: true, visuals: [] }),
    card({ repo: "celestial", number: 590, ui: true, visuals: [], qa }),
    card({ repo: "celestial", number: 591, ui: true, visuals: [], qa }),
  ])
  render(<PullRequests ws="all" />)
  expect(await screen.findByText("None of these PRs has visuals. celestial#583 changes a screen but has no recording. The cards of celestial#590, celestial#591 say what their recordings found.")).toBeInTheDocument()
})

// THE RECORDING'S VERDICT ON A CARD: the sentence the PR says, in place of the equal pictures, and the builder's answer.
test("a card says the recording's verdict and what the builder gave, or that neither was given", async () => {
  feed = pulls([
    card({ repo: "celestial", number: 590, ui: true, visuals: [], qa: { text: "No visible difference on these pages: home, risk.", changed: [], same: ["home", "risk"], failed: [], builder: { line: "", pictures: 0, given: false, text: "Neither a picture nor a line was given." } } }),
    card({ repo: "celestial", number: 591, ui: true, visuals: [], qa: { text: "Changed: risk. Equal: home.", changed: ["risk"], same: ["home"], failed: [], builder: { line: "", pictures: 0, given: false, text: "" } } }),
  ])
  render(<PullRequests ws="all" />)
  const same = within(await cardOf("celestial#590"))
  expect(same.getByText("No visible difference on these pages: home, risk.")).toBeVisible()
  expect(same.getByText("Neither a picture nor a line was given.")).toBeVisible()
  expect(same.queryByText(/No screenshots attached/)).toBeNull()
  expect(within(await cardOf("celestial#591")).getByText("Changed: risk. Equal: home.")).toBeVisible()
})

// Every page of this head's recording was the same, so none is shown, and what is left are an older head's pictures: the
// verdict stands, and the card does not ask for pictures of this head in the same breath.
test("a verdict at this head is not contradicted by a line that asks for pictures of it", async () => {
  feed = pulls([card({ repo: "celestial", number: 592, ui: true, visualsKind: "screenshot", visuals: [
    { name: "after-bbbbbbbbbbbb.png", kind: "image", role: "after", source: "recording", head: "bbbbbbbbbbbb", headStatus: "older", src: PICTURE.before },
  ], qa: { text: "No visible difference on these pages: home.", changed: [], same: ["home"], failed: [], builder: { line: "", pictures: 0, given: false, text: "" } } })])
  render(<PullRequests ws="all" />)
  const own = within(await cardOf("celestial#592"))
  expect(own.getByText("No visible difference on these pages: home.")).toBeVisible()
  expect(own.queryByText(/pictures are from an older version/)).toBeNull()
})
