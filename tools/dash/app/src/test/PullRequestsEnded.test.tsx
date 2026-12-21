import { render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { afterEach, beforeEach, expect, test, vi } from "vitest"
import type { PullCard, PullsFeed } from "../prs"
import { PullRequest } from "../screens/PullRequest"
import { PullRequests } from "../screens/PullRequests"
import { PICTURE, card, pulls } from "./pulls-fixture"

// The Merged and Closed states of the Pull requests screen, and the PR page opened from them: the state and period are in
// the address, the feed is asked for them, and a merged or closed PR shows its visuals with nothing to land.

// the day the ended PRs show, in the year they ended: '16 Dec', with no year
beforeEach(() => { vi.useFakeTimers({ toFake: ["Date"] }); vi.setSystemTime(new Date("2026-12-22T12:00:00Z")) })
afterEach(() => { vi.useRealTimers() })

let feed: PullsFeed
let requested: string[] = []

beforeEach(() => {
  requested = []
  history.replaceState(null, "", "/pulls")
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string) => {
      const u = String(url)
      if (u.startsWith("/api/v2/pulls")) {
        requested.push(u)
        return Response.json(feed)
      }
      return new Response("not stubbed", { status: 404 })
    })
  )
})

const toolbar = () => screen.getByRole("toolbar", { name: "Filters" })
const endedCard = (over: Parameters<typeof card>[0]) => card({ state: "merged", merged_at: "2026-12-16T10:00:00.000Z", closed_at: "2026-12-16T10:00:00.000Z", review: "", checks: "unknown", mergeable: "", ...over })

test("the state chips show the state asked for, keep it in the address, and ask the feed for that state", async () => {
  const user = userEvent.setup()
  feed = pulls([])
  render(<PullRequests ws="all" />)
  await user.click(within(toolbar()).getByText("Merged"))
  expect(new URL(location.href).searchParams.get("state")).toBe("merged")
  await waitFor(() => expect(requested.some((u) => u.includes("state=merged") && u.includes("days=30"))).toBe(true))
  expect(await screen.findByRole("region", { name: /^Merged/ })).toBeInTheDocument()
})

test("the state can be chosen from the keyboard: an arrow key moves the choice to the next state", async () => {
  const user = userEvent.setup()
  feed = pulls([])
  render(<PullRequests ws="all" />)
  within(toolbar()).getByRole("radio", { name: "Open" }).focus()
  await user.keyboard("{ArrowRight}")
  expect(new URL(location.href).searchParams.get("state")).toBe("merged")
})

test("a merged list is one list, newest first, each PR with when it merged and no Land: its page keeps the state and period", async () => {
  history.replaceState(null, "", "/pulls?state=merged")
  feed = pulls(
    [
      endedCard({ repo: "celestial", number: 12, merged_at: "2026-12-16T10:00:00.000Z", closed_at: "2026-12-16T10:00:00.000Z", visuals: [{ name: "widget-after.png", kind: "image", role: "after", src: PICTURE.after }] }),
      endedCard({ repo: "celestial", number: 11, merged_at: "2026-12-10T10:00:00.000Z", closed_at: "2026-12-10T10:00:00.000Z", visuals: [{ name: "widget-after.png", kind: "image", role: "after", src: PICTURE.after }] }),
    ],
    { state: "merged" }
  )
  render(<PullRequests ws="all" />)
  const list = await screen.findByRole("region", { name: /^Merged/ })
  expect(list).toHaveTextContent("Merged 2")
  expect(within(list).getByText("Merged 16 Dec")).toBeInTheDocument()
  expect(within(list).queryByRole("button", { name: "Land" })).toBeNull()
  const links = within(list).getAllByRole("link", { name: /^celestial#/ })
  expect(links.map((a) => a.textContent)).toEqual(["celestial#12", "celestial#11"])
  expect(within(list).getAllByRole("link", { name: "Open" })[0]).toHaveAttribute("href", "/pr?pr=alpha%2Fcelestial%2312&state=merged&days=30")
})

test("the period chooser asks the feed for the year, and the address keeps it", async () => {
  const user = userEvent.setup()
  history.replaceState(null, "", "/pulls?state=merged")
  feed = pulls([], { state: "merged" })
  render(<PullRequests ws="all" />)
  await user.click(within(toolbar()).getByText("1 year"))
  expect(new URL(location.href).searchParams.get("days")).toBe("365")
  await waitFor(() => expect(requested.some((u) => u.includes("state=merged") && u.includes("days=365"))).toBe(true))
})

test("the state, the product and the has-visuals filter combine in the address", async () => {
  history.replaceState(null, "", "/pulls?state=merged&product=gadget&visuals=1")
  feed = pulls(
    [
      endedCard({ repo: "gadget", number: 861, product: "gadget", visuals: [{ name: "gadget-after.png", kind: "image", role: "after", src: PICTURE.after }] }),
      endedCard({ repo: "gadget", number: 862, product: "gadget", visuals: [] }),
      endedCard({ repo: "celestial", number: 582, product: "widget", visuals: [{ name: "widget-after.png", kind: "image", role: "after", src: PICTURE.after }] }),
    ],
    { state: "merged" }
  )
  render(<PullRequests ws="all" />)
  expect(await screen.findByRole("link", { name: "gadget#861" })).toBeInTheDocument()
  expect(screen.queryByRole("link", { name: "gadget#862" })).toBeNull()
  expect(screen.queryByRole("link", { name: "celestial#582" })).toBeNull()
  expect(within(toolbar()).getByRole("button", { name: "Has visuals" })).toHaveAttribute("aria-pressed", "true")
})

test("a closed PR says it closed without merging, and a closed list counts only those", async () => {
  history.replaceState(null, "", "/pulls?state=closed")
  feed = pulls([endedCard({ repo: "gadget", number: 861, product: "gadget", state: "closed", merged_at: null, closed_at: "2026-12-10T08:00:00.000Z" })], { state: "closed" })
  render(<PullRequests ws="all" />)
  const list = await screen.findByRole("region", { name: /^Closed/ })
  expect(list).toHaveTextContent("Closed 1")
  expect(within(list).getByText("Closed without merging 10 Dec")).toBeInTheDocument()
})

test("a merged or closed list where no PR has visuals says why in one line, and draws no empty boxes", async () => {
  history.replaceState(null, "", "/pulls?state=merged")
  feed = pulls([endedCard({ repo: "celestial", number: 11 }), endedCard({ repo: "celestial", number: 12 })], { state: "merged" })
  const { container } = render(<PullRequests ws="all" />)
  expect(await screen.findByText("None of these PRs has visuals, and none is known to change a screen.")).toBeInTheDocument()
  expect(container.querySelectorAll(".pr-thumb")).toHaveLength(0)
})

test("a merged PR's page opens from its list's state and period, shows its visuals, and offers no Land or note", async () => {
  history.replaceState(null, "", "/pr?pr=alpha%2Fgadget%23861&state=merged&days=30")
  feed = pulls(
    [
      endedCard({
        repo: "gadget", number: 861, product: "gadget", title: "Ended change", summary: "The gadget page lists every account.",
        visuals: [
          { name: "gadget-before.png", kind: "image", role: "before", src: PICTURE.before },
          { name: "gadget-after.png", kind: "image", role: "after", src: PICTURE.after },
        ],
      }),
    ],
    { state: "merged" }
  )
  render(<PullRequest ws="all" />)
  expect(await screen.findByRole("heading", { name: "gadget#861 · Ended change" })).toBeInTheDocument()
  expect(screen.getByRole("img", { name: "After: gadget-after.png" })).toHaveAttribute("src", PICTURE.after)
  const ended = screen.getByRole("region", { name: "Merged" })
  expect(within(ended).getByText("Merged 16 Dec")).toBeInTheDocument()
  expect(screen.queryByRole("button", { name: "Land" })).toBeNull()
  expect(screen.queryByRole("button", { name: "Request changes" })).toBeNull()
  expect(screen.getByRole("link", { name: "Pull requests" })).toHaveAttribute("href", "/pulls?state=merged&days=30")
})

test("a PR not in the list its page was opened from says which list and period it looked in", async () => {
  history.replaceState(null, "", "/pr?pr=alpha%2Fgadget%23999&state=closed&days=90")
  feed = pulls([], { state: "closed" })
  render(<PullRequest ws="all" />)
  expect(await screen.findByText("This PR is not in the closed list for the last 90 days, or its workspace does not list it.")).toBeInTheDocument()
})

const ledItem = (over: Partial<NonNullable<PullCard["item"]>>) => ({ id: "b43", title: "Verdicts", status: "rejected", verdict: "rejected", verdict_heads: {}, product: "gadget", ws: "alpha", ...over })

test("the ended page's lead's verdict counts only for the head it judged: another PR's verdict reads as given at an earlier head", async () => {
  history.replaceState(null, "", "/pr?pr=alpha%2Fgadget%23861&state=merged&days=30")
  feed = pulls([endedCard({ repo: "gadget", number: 861, product: "gadget", item: ledItem({ verdict_heads: { "gadget#800": "a".repeat(40) } }) })], { state: "merged" })
  render(<PullRequest ws="all" />)
  const ended = await screen.findByRole("region", { name: "Merged" })
  expect(within(ended).getByText("rejected an earlier head")).toBeInTheDocument()
  expect(within(ended).queryByText("rejected")).toBeNull()
})

test("the ended page says the verdict when the lead judged this PR's head, and says none yet for a linked item with no verdict", async () => {
  history.replaceState(null, "", "/pr?pr=alpha%2Fgadget%23861&state=merged&days=30")
  feed = pulls([endedCard({ repo: "gadget", number: 861, product: "gadget", item: ledItem({ verdict_heads: { "gadget#861": "a".repeat(40) } }) })], { state: "merged" })
  const { unmount } = render(<PullRequest ws="all" />)
  expect(within(await screen.findByRole("region", { name: "Merged" })).getByText("rejected")).toBeInTheDocument()
  unmount()
  feed = pulls([endedCard({ repo: "gadget", number: 861, product: "gadget", item: ledItem({ status: "building", verdict: null }) })], { state: "merged" })
  render(<PullRequest ws="all" />)
  expect(within(await screen.findByRole("region", { name: "Merged" })).getByText("none yet")).toBeInTheDocument()
})

test("the ended page says not linked for a PR with no backlog item", async () => {
  history.replaceState(null, "", "/pr?pr=alpha%2Fgadget%23861&state=merged&days=30")
  feed = pulls([endedCard({ repo: "gadget", number: 861, product: "gadget", item: null })], { state: "merged" })
  render(<PullRequest ws="all" />)
  expect(within(await screen.findByRole("region", { name: "Merged" })).getByText("not linked")).toBeInTheDocument()
})
