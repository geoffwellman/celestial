import { render, screen, waitFor, within } from "@testing-library/react"
import userEvent, { type UserEvent } from "@testing-library/user-event"
import { beforeAll, beforeEach, expect, test, vi } from "vitest"
import type { Home, PullRequest } from "../api"
import { App } from "../App"
import { backlogFeed, decisionsFeed, home, newsFeed, pipelinesFeed, shellFeed } from "./fixture"
import { openFromPalette } from "./palette-open"

// The server's one Land all, as tools/dash/actions.mjs keeps it: the POST starts it, a GET reads it.
interface Landing {
  ws: string
  ref: string
  state: "waiting" | "landing" | "landed" | "refused" | "unknown" | "merged" | "held"
  said: string
}
interface LandRun {
  started: string
  finished: string | null
  done: boolean
  prs: Landing[]
}

let feed: Home = home()
const posts: { url: string; csrf: string | null; body: Record<string, unknown> }[] = []
// each POST to the Inbox's bulk decide, as its items were sent
const bulk: { items: { id: string; action: string; value?: string }[] }[] = []
// the stand-in server: its run, whether it answers at all, and a refusal it gives a POST instead of starting one
const server: { run: LandRun | null; down: boolean; refuse: { status: number; text: string } | null } = { run: null, down: false, refuse: null }
// a held answer for the Land all POST: while set it waits; `landFail` makes cel give no answer to it at all
let landGate: Promise<void> | null = null
let landFail = false

const changes: PullRequest = { ws: "alpha", repo: "widget", number: 8, title: "Fix the gadget", url: "https://example.invalid/pr/8", branch: "ABC-2-y", review: "CHANGES_REQUESTED", mergeable: "CONFLICTING", draft: false, checks: "green", product: "widget" }
const approvedWith = (number: number, checks: PullRequest["checks"]): PullRequest => ({ ws: "alpha", repo: "widget", number, title: `Change ${number}`, url: `https://example.invalid/pr/${number}`, branch: `ABC-${number}-z`, review: "APPROVED", mergeable: "MERGEABLE", draft: false, checks, product: "widget" })

const LANDED_7 = "landed widget#7 on alpha/widget (approved via verdict by widget-pr-review)"
const REFUSED_9 = "#9 is not approved (review decision=none, recorded verdict=changes)"
// the server's run moved on: each PR's state and cel's words, in order
const progress = (done: boolean, ...prs: [Landing["state"], string][]) => {
  server.run = { started: "2026-12-05T10:00:00.000Z", finished: done ? "2026-12-05T10:02:00.000Z" : null, done, prs: prs.map(([state, said], i) => ({ ws: "alpha", ref: `widget#${[7, 9][i]}`, state, said })) }
}

beforeAll(() => {
  document.head.append(Object.assign(document.createElement("meta"), { name: "cel-csrf-token", content: "page-token-123" }))
})

beforeEach(() => {
  feed = home()
  posts.length = 0
  bulk.length = 0
  server.run = null
  server.down = false
  server.refuse = null
  landGate = null
  landFail = false
  history.replaceState(null, "", "/")
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      const u = String(url)
      if (u.startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (u === "/api/actions/land-all") {
        if (server.down) throw new TypeError("Failed to fetch")
        if (init?.method !== "POST") return Response.json({ run: server.run })
        const body = JSON.parse(String(init.body)) as { prs: { ws: string; repo: string; number: number }[] }
        posts.push({ url: u, csrf: new Headers(init.headers).get("x-cel-csrf"), body })
        if (landGate) await landGate
        if (landFail) throw new TypeError("Failed to fetch")
        if (server.refuse) return new Response(server.refuse.text, { status: server.refuse.status })
        server.run = { started: "2026-12-05T10:00:00.000Z", finished: null, done: false, prs: body.prs.map((p, i) => ({ ws: p.ws, ref: `${p.repo}#${p.number}`, state: i ? "waiting" : "landing", said: "" })) }
        return Response.json({ run: server.run }, { status: 202 })
      }
      if (u.startsWith("/api/v2/pipelines?")) return Response.json(pipelinesFeed())
      if (u.startsWith("/api/v2/backlog")) return Response.json(backlogFeed())
      if (u === "/api/decide-bulk") {
        const body = JSON.parse(String(init?.body)) as { items: { id: string; action: string; value?: string }[] }
        bulk.push(body)
        return Response.json({ results: body.items.map((i) => ({ id: i.id, ok: true, error: "" })) })
      }
      if (u.startsWith("/api/v2/decisions")) return Response.json(decisionsFeed())
      if (u.startsWith("/api/v2/news")) return Response.json(newsFeed())
      return Response.json(feed)
    })
  )
})

const dialog = () => screen.getByRole("dialog", { name: "Land all approved" })
const lines = (name: string) => [...within(dialog()).getByRole("list", { name }).querySelectorAll("li")].map((li) => li.textContent)
// the dialog polls the server's run about once a second
const POLLED = { timeout: 4000 }
const openDialog = async (user: UserEvent) => {
  await openFromPalette(user, "Land all approved")
  return screen.findByRole("dialog", { name: "Land all approved" })
}
// the confirm comes on once the dialog has read whether a Land all is running
const confirm = async (user: UserEvent, d: HTMLElement, name: string) => {
  await waitFor(() => expect(within(d).getByRole("button", { name })).toBeEnabled())
  await user.click(within(d).getByRole("button", { name }))
}

test("the palette finds Land all approved, and the dialog names the PRs approved at their head before anything lands", async () => {
  const user = userEvent.setup()
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  const d = await openDialog(user)
  expect(d).toHaveTextContent("This lands 1 PR one at a time")
  expect(d).toHaveTextContent("widget#7")
  expect(d).not.toHaveTextContent("widget#8")
  await waitFor(() => expect(within(d).getByRole("button", { name: "Land 1 PR" })).toBeEnabled())
  expect(posts).toHaveLength(0)
})

test("the dialog lands nothing from a copy saved before a restart, and says so, until the box is read again", async () => {
  const user = userEvent.setup()
  feed = { ...home(), saved: true, as_of: "2026-12-05T08:30:00.000Z", loading: ["prs"] } as Home
  // a finished run is shown once the dialog has read it: from then only the copy holds the button
  server.run = { started: "2026-12-05T10:00:00.000Z", finished: "2026-12-05T10:01:00.000Z", done: true, prs: [{ ws: "alpha", ref: "widget#3", state: "landed", said: "landed widget#3" }] }
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  const d = await openDialog(user)
  await within(d).findByRole("list", { name: "The last Land all" })
  expect(d).toHaveTextContent("Waits until the box is read again.")
  expect(within(d).getByRole("button", { name: "Land 1 PR" })).toBeDisabled()
  feed = home()
  await waitFor(() => expect(within(d).getByRole("button", { name: "Land 1 PR" })).toBeEnabled(), { timeout: 8000 })
  expect(d).not.toHaveTextContent("Waits until the box is read again.")
  expect(posts).toHaveLength(0)
})

test("confirming lands the PRs the page showed, one call for the list, and shows each PR's result as it comes, a landed one saying landed once", async () => {
  const user = userEvent.setup()
  feed = home({ prs: [...home().prs, approvedWith(9, "green")] })
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  await confirm(user, await openDialog(user), "Land 2 PRs")
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0]).toEqual({
    url: "/api/actions/land-all",
    csrf: "page-token-123",
    body: { prs: [{ ws: "alpha", repo: "widget", number: 7 }, { ws: "alpha", repo: "widget", number: 9 }] },
  })
  await waitFor(() => expect(lines("Results")).toEqual(["widget#7: landing now", "widget#9: waiting its turn"]))
  expect(within(dialog()).queryByRole("button", { name: /^Land / })).toBeNull()
  progress(false, ["landed", LANDED_7], ["landing", ""])
  await waitFor(() => expect(lines("Results")).toEqual([LANDED_7, "widget#9: landing now"]), POLLED)
  progress(true, ["landed", LANDED_7], ["refused", REFUSED_9])
  await waitFor(() => expect(lines("Results")).toEqual([LANDED_7, `widget#9: not landed - ${REFUSED_9}`]), POLLED)
  expect(dialog()).toHaveTextContent("What cel said for each PR:")
  expect(within(dialog()).getByRole("button", { name: "Close" })).toBeInTheDocument()
  expect(posts).toHaveLength(1)
})

test("a landing cel cannot vouch for is not sure, never not landed; the repo's next PR is held for it, and both correct themselves", async () => {
  const user = userEvent.setup()
  feed = home({ prs: [...home().prs, approvedWith(9, "green")] })
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  await confirm(user, await openDialog(user), "Land 2 PRs")
  await waitFor(() => expect(posts).toHaveLength(1))
  const unsure = (done: boolean) => progress(done, ["unknown", "it is not known whether #7 landed"], ["held", "not sure widget#7 landed"])
  unsure(false)
  await waitFor(() => expect(lines("Results")).toEqual([
    "widget#7: not sure it landed - the merge got no answer. Reading the PR until it is known.",
    "widget#9: held - not sure widget#7 landed",
  ]), POLLED)
  expect(dialog()).not.toHaveTextContent("not landed")
  progress(true, ["landed", LANDED_7], ["landed", "landed widget#9 on alpha/widget"])
  await waitFor(() => expect(lines("Results")).toEqual([LANDED_7, "landed widget#9 on alpha/widget"]), POLLED)
  // merged, but not shown to be what was checked: neither landed nor not landed
  const reopened = async () => {
    await user.click(within(dialog()).getByRole("button", { name: /^(Close|Cancel)$/ }))
    await openDialog(user)
  }
  progress(true, ["merged", "it is merged at bbb, not at the head that was checked (aaa)"], ["held", "widget#7 is merged, but not shown to be what was checked"])
  await reopened()
  await waitFor(() => expect(lines("The last Land all")).toEqual([
    "widget#7: merged, but look at it - it is merged at bbb, not at the head that was checked (aaa)",
    "widget#9: not started - widget#7 is merged, but not shown to be what was checked",
  ]), POLLED)
  // one that ended without knowing says what to do, and which PR was not started
  unsure(true)
  await reopened()
  await waitFor(() => expect(lines("The last Land all")).toEqual([
    "widget#7: not sure it landed - the merge got no answer and reading the PR did not settle it. Look at the PR before you land it again.",
    "widget#9: not started - not sure widget#7 landed",
  ]), POLLED)
})

test("a dropped connection loses nothing: the dialog says so and keeps what it had, and reopened it shows what landed and what did not", async () => {
  const user = userEvent.setup()
  feed = home({ prs: [...home().prs, approvedWith(9, "green")] })
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  await confirm(user, await openDialog(user), "Land 2 PRs")
  await waitFor(() => expect(lines("Results")).toEqual(["widget#7: landing now", "widget#9: waiting its turn"]))
  progress(false, ["landed", LANDED_7], ["landing", ""])
  await waitFor(() => expect(lines("Results")).toEqual([LANDED_7, "widget#9: landing now"]), POLLED)
  // the connection drops mid-run: the landing goes on on the server
  server.down = true
  expect(await within(dialog()).findByText("The dashboard did not answer (Failed to fetch). Trying again.", {}, POLLED)).toBeInTheDocument()
  expect(lines("Results")).toEqual([LANDED_7, "widget#9: landing now"])
  await user.click(within(dialog()).getByRole("button", { name: "Close" }))
  await waitFor(() => expect(screen.queryByRole("dialog", { name: "Land all approved" })).toBeNull())
  progress(true, ["landed", LANDED_7], ["refused", REFUSED_9])
  server.down = false
  // reopened: the server's record of the run, nothing landed again
  await openDialog(user)
  await waitFor(() => expect(lines("The last Land all")).toEqual([LANDED_7, `widget#9: not landed - ${REFUSED_9}`]))
  expect(posts).toHaveLength(1)
})

test("while a Land all runs, reopening joins it: its progress, and no second Land all on offer", async () => {
  const user = userEvent.setup()
  progress(false, ["landed", LANDED_7], ["landing", ""])
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  await openDialog(user)
  await waitFor(() => expect(lines("Results")).toEqual([LANDED_7, "widget#9: landing now"]))
  expect(dialog()).toHaveTextContent("It goes on if you close this or the connection drops; a dashboard restart stops it, the PR it is landing included.")
  expect(within(dialog()).queryByRole("button", { name: /^Land / })).toBeNull()
  expect(posts).toHaveLength(0)
})

test("a Land all another page started first is joined, not doubled: the server refuses the second and the dialog shows the running one", async () => {
  const user = userEvent.setup()
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  const d = await openDialog(user)
  await waitFor(() => expect(within(d).getByRole("button", { name: "Land 1 PR" })).toBeEnabled())
  progress(false, ["landing", ""], ["waiting", ""])
  server.refuse = { status: 409, text: "a Land all approved is already landing (0 of 2 done, started 2026-12-05T10:00:00.000Z) - it goes on, and nothing new started" }
  await user.click(within(d).getByRole("button", { name: "Land 1 PR" }))
  await waitFor(() => expect(lines("Results")).toEqual(["widget#7: landing now", "widget#9: waiting its turn"]))
  expect(posts).toHaveLength(1)
})

test("a Land all the dashboard refuses lands nothing and says why in its words", async () => {
  const user = userEvent.setup()
  server.refuse = { status: 403, text: "land all approved is the owner's, and this dashboard is an agent's (CEL_ROLE=solo) - nothing landed" }
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  const d = await openDialog(user)
  await confirm(user, d, "Land 1 PR")
  expect(await within(dialog()).findByRole("alert")).toHaveTextContent("Nothing was landed: land all approved is the owner's, and this dashboard is an agent's (CEL_ROLE=solo) - nothing landed")
})

test("with no PR approved at its head there is nothing to land, and the confirm is off", async () => {
  const user = userEvent.setup()
  feed = home({ prs: [changes] })
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  const d = await openDialog(user)
  expect(d).toHaveTextContent("No PR is approved at its head with its checks green right now, so there is nothing to land.")
  expect(within(d).getByRole("button", { name: "Land 0 PRs" })).toBeDisabled()
  expect(posts).toHaveLength(0)
})

test("an approved PR whose checks are red or still running is not offered: the dialog says which and why, and lands only the green one", async () => {
  const user = userEvent.setup()
  feed = home({ prs: [...home().prs, approvedWith(11, "failing"), approvedWith(12, "pending")] })
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  const d = await openDialog(user)
  expect(d).toHaveTextContent("This lands 1 PR one at a time")
  expect(lines("Approved, not offered")).toEqual(["widget#11: its checks failed", "widget#12: its checks are still running"])
  await confirm(user, d, "Land 1 PR")
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0].body).toEqual({ prs: [{ ws: "alpha", repo: "widget", number: 7 }] })
})

test("an approved PR from a saved feed with no checks word is held as unreadable, never as 'undefined'", async () => {
  const user = userEvent.setup()
  const { checks: _gone, ...old } = approvedWith(13, "green")
  feed = home({ prs: [...home().prs, old as PullRequest] })
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  await openDialog(user)
  expect(lines("Approved, not offered")).toEqual(["widget#13: its checks could not be read"])
})

test("an approved PR with red checks alone leaves nothing to land", async () => {
  const user = userEvent.setup()
  feed = home({ prs: [approvedWith(11, "failing"), changes] })
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  const d = await openDialog(user)
  expect(d).toHaveTextContent("No PR is approved at its head with its checks green right now, so there is nothing to land.")
  expect(within(d).getByRole("button", { name: "Land 0 PRs" })).toBeDisabled()
  expect(posts).toHaveLength(0)
})

test("a Land all says it is landing the PRs at once, and its confirm is held until cel answers", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  landGate = promise
  feed = home({ prs: [...home().prs, approvedWith(9, "green")] })
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  const d = await openDialog(user)
  await waitFor(() => expect(within(d).getByRole("button", { name: "Land 2 PRs" })).toBeEnabled())
  await user.click(within(d).getByRole("button", { name: "Land 2 PRs" }))
  expect(within(dialog()).getByText("Landing 2 PRs.")).toBeInTheDocument()
  expect(within(dialog()).getByRole("button", { name: "Land 2 PRs" })).toHaveAttribute("aria-disabled", "true")
  await user.click(within(dialog()).getByRole("button", { name: "Land 2 PRs" }))
  resolve()
  await waitFor(() => expect(lines("Results")).toEqual(["widget#7: landing now", "widget#9: waiting its turn"]))
  expect(posts).toHaveLength(1)
  expect(within(dialog()).queryByText("Landing 2 PRs.")).toBeNull()
})

test("a refused Land all says cel's reason, and the confirm works again", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  landGate = promise
  server.refuse = { status: 403, text: "land all approved is the owner's, and this dashboard is an agent's (CEL_ROLE=solo) - nothing landed" }
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  await confirm(user, await openDialog(user), "Land 1 PR")
  expect(within(dialog()).getByText("Landing 1 PR.")).toBeInTheDocument()
  resolve()
  expect(await within(dialog()).findByRole("alert")).toHaveTextContent("Nothing was landed: land all approved is the owner's")
  expect(within(dialog()).queryByText("Landing 1 PR.")).toBeNull()
  expect(within(dialog()).getByRole("button", { name: "Land 1 PR" })).not.toHaveAttribute("aria-disabled", "true")
})

test("when cel gives no answer to a Land all, the dialog says it does not know whether anything landed", async () => {
  const user = userEvent.setup()
  landFail = true
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  await confirm(user, await openDialog(user), "Land 1 PR")
  expect(await within(dialog()).findByText("Not sure it landed: cel did not answer. Look at the PR before you land it again.")).toBeInTheDocument()
  expect(within(dialog()).queryByRole("alert")).toBeNull()
})

test("cancel closes the dialog and lands nothing", async () => {
  const user = userEvent.setup()
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  await user.click(within(await openDialog(user)).getByRole("button", { name: "Cancel" }))
  await waitFor(() => expect(screen.queryByRole("dialog", { name: "Land all approved" })).toBeNull())
  expect(posts).toHaveLength(0)
})

test("the palette's Defer all for a product puts off that product's waiting asks and to-dos until tomorrow, in the Inbox's bulk defer", async () => {
  const user = userEvent.setup()
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  await user.click(screen.getByRole("button", { name: /Search or do/ }))
  await user.type(await screen.findByRole("combobox", { name: /Search pages/ }), "defer")
  await user.click(await screen.findByRole("option", { name: "Defer all for widget" }))
  // widget's cards: the asker is widget's own, in its workspace, and not a routine notice or a card already put off
  const waiting = decisionsFeed().items!.filter((d) => d.workspace === "alpha" && d.asker?.startsWith("widget-") && !d.routine && !d.deferred).map((d) => d.id)
  expect(waiting.length).toBeGreaterThan(0)
  await waitFor(() => expect(bulk.flatMap((b) => b.items).length).toBe(waiting.length))
  const sent = bulk.flatMap((b) => b.items)
  expect(sent.map((i) => i.id)).toEqual(waiting)
  expect(sent.every((i) => i.action === "defer" && i.value === "tomorrow")).toBe(true)
  expect(await screen.findByText(`Put off ${waiting.length} of widget until tomorrow.`)).toBeInTheDocument()
  // the words go with the next move, never following him from page to page
  await user.keyboard("gb")
  await waitFor(() => expect(screen.queryByText(/^Put off/)).toBeNull())
})
