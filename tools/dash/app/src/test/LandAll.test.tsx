import { render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { beforeAll, beforeEach, expect, test, vi } from "vitest"
import type { Home, PullRequest } from "../api"
import { App } from "../App"
import { backlogFeed, decisionsFeed, home, pipelinesFeed, shellFeed } from "./fixture"
import { openFromPalette } from "./palette-open"

let feed: Home = home()
let landed: { status: number; text: string } = { status: 200, text: "" }
const posts: { url: string; csrf: string | null; body: Record<string, unknown> }[] = []

const changes: PullRequest = { ws: "alpha", repo: "widget", number: 8, title: "Fix the gadget", url: "https://example.invalid/pr/8", branch: "ABC-2-y", review: "CHANGES_REQUESTED", mergeable: "CONFLICTING", draft: false, checks: "green", product: "widget" }
const approvedWith = (number: number, checks: PullRequest["checks"]): PullRequest => ({ ws: "alpha", repo: "widget", number, title: `Change ${number}`, url: `https://example.invalid/pr/${number}`, branch: `ABC-${number}-z`, review: "APPROVED", mergeable: "MERGEABLE", draft: false, checks, product: "widget" })

beforeAll(() => {
  document.head.append(Object.assign(document.createElement("meta"), { name: "cel-csrf-token", content: "page-token-123" }))
})

beforeEach(() => {
  feed = home()
  landed = { status: 200, text: JSON.stringify({ results: [{ ws: "alpha", ref: "widget#7", ok: true, said: "merged" }] }) }
  posts.length = 0
  history.replaceState(null, "", "/")
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      const u = String(url)
      if (u.startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (init?.method === "POST") {
        posts.push({ url: u, csrf: new Headers(init.headers).get("x-cel-csrf"), body: JSON.parse(String(init.body)) })
        return new Response(landed.text, { status: landed.status })
      }
      if (u.startsWith("/api/v2/pipelines?")) return Response.json(pipelinesFeed())
      if (u.startsWith("/api/v2/backlog")) return Response.json(backlogFeed())
      if (u.startsWith("/api/v2/decisions")) return Response.json(decisionsFeed())
      if (u.startsWith("/api/v2/home")) return Response.json(feed)
      return Response.json(feed)
    })
  )
})

const dialog = () => screen.getByRole("dialog", { name: "Land all approved" })

test("the palette finds Land all approved, and the dialog names the PRs approved at their head before anything lands", async () => {
  const user = userEvent.setup()
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  await openFromPalette(user, "Land all approved")
  const d = await screen.findByRole("dialog", { name: "Land all approved" })
  expect(d).toHaveTextContent("This lands 1 PR one at a time")
  expect(d).toHaveTextContent("widget#7")
  expect(d).not.toHaveTextContent("widget#8")
  expect(posts).toHaveLength(0)
  expect(within(d).getByRole("button", { name: "Land 1 PR" })).toBeEnabled()
})

test("confirming lands the PRs the page showed, one call for the list, and reports cel's words for each", async () => {
  const user = userEvent.setup()
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  await openFromPalette(user, "Land all approved")
  await user.click(within(await screen.findByRole("dialog", { name: "Land all approved" })).getByRole("button", { name: "Land 1 PR" }))
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0]).toEqual({
    url: "/api/actions/land-all",
    csrf: "page-token-123",
    body: { prs: [{ ws: "alpha", repo: "widget", number: 7 }] },
  })
  expect(await within(dialog()).findByRole("list", { name: "Results" })).toHaveTextContent("widget#7: Landed - merged")
  expect(within(dialog()).getByRole("button", { name: "Close" })).toBeInTheDocument()
})

test("a PR cel refuses to land says cel's words, not a word of ours", async () => {
  const user = userEvent.setup()
  landed = { status: 200, text: JSON.stringify({ results: [{ ws: "alpha", ref: "widget#7", ok: false, said: "widget#7 is not approved at its head (ledger verdict=none)" }] }) }
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  await openFromPalette(user, "Land all approved")
  await user.click(within(await screen.findByRole("dialog", { name: "Land all approved" })).getByRole("button", { name: "Land 1 PR" }))
  expect(await within(dialog()).findByText("widget#7: Not landed - widget#7 is not approved at its head (ledger verdict=none)")).toBeInTheDocument()
})

test("with no PR approved at its head there is nothing to land, and the confirm is off", async () => {
  const user = userEvent.setup()
  feed = home({ prs: [changes] })
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  await openFromPalette(user, "Land all approved")
  const d = await screen.findByRole("dialog", { name: "Land all approved" })
  expect(d).toHaveTextContent("No PR is approved at its head with its checks green right now, so there is nothing to land.")
  expect(within(d).getByRole("button", { name: "Land 0 PRs" })).toBeDisabled()
  expect(posts).toHaveLength(0)
})

test("an approved PR whose checks are red or still running is not offered: the dialog says which and why, and lands only the green one", async () => {
  const user = userEvent.setup()
  feed = home({ prs: [...home().prs, approvedWith(11, "failing"), approvedWith(12, "pending")] })
  render(<App />)
  await screen.findByRole("region", { name: "Products" })
  await openFromPalette(user, "Land all approved")
  const d = await screen.findByRole("dialog", { name: "Land all approved" })
  expect(d).toHaveTextContent("This lands 1 PR one at a time")
  const held = within(d).getByRole("list", { name: "Approved, not offered" })
  expect([...held.querySelectorAll("li")].map((li) => li.textContent)).toEqual(["widget#11: its checks failed", "widget#12: its checks are still running"])
  await user.click(within(d).getByRole("button", { name: "Land 1 PR" }))
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0].body).toEqual({ prs: [{ ws: "alpha", repo: "widget", number: 7 }] })
})

test("an approved PR with red checks alone leaves nothing to land", async () => {
  const user = userEvent.setup()
  feed = home({ prs: [approvedWith(11, "failing"), changes] })
  render(<App />)
  await screen.findByRole("region", { name: "Products" })
  await openFromPalette(user, "Land all approved")
  const d = await screen.findByRole("dialog", { name: "Land all approved" })
  expect(d).toHaveTextContent("No PR is approved at its head with its checks green right now, so there is nothing to land.")
  expect(within(d).getByRole("button", { name: "Land 0 PRs" })).toBeDisabled()
  expect(posts).toHaveLength(0)
})

test("cancel closes the dialog and lands nothing", async () => {
  const user = userEvent.setup()
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  await openFromPalette(user, "Land all approved")
  await user.click(within(await screen.findByRole("dialog", { name: "Land all approved" })).getByRole("button", { name: "Cancel" }))
  await waitFor(() => expect(screen.queryByRole("dialog", { name: "Land all approved" })).toBeNull())
  expect(posts).toHaveLength(0)
})

test("Defer all for a product is not in the palette: nothing in it defers", async () => {
  const user = userEvent.setup()
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  await user.click(screen.getByRole("button", { name: /Search or do/ }))
  await user.type(await screen.findByRole("combobox", { name: /Search pages/ }), "defer")
  expect(screen.queryByRole("option", { name: /defer/i })).toBeNull()
})
