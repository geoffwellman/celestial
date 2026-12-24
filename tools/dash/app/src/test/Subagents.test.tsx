import { act, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import type { SubagentsFeed } from "../subagents"
import { NO_ANSWER } from "../press"
import { home, shellFeed } from "./fixture"
import { openFromPalette } from "./palette-open"

const feedOf = (): SubagentsFeed => ({
  error: null,
  classes: [
    { id: "scout", label: "Scouting and search", help: "Searching and reading code", omp_role: "smol" },
    { id: "routine", label: "Routine tasks", help: "Everyday work", omp_role: "task" },
    { id: "plan", label: "Planning", help: "Planning a change", omp_role: "plan" },
  ],
  default: { scout: "claude-haiku-5-5", plan: "claude-fable-5:auto" },
  workspaces: [
    { name: "alpha", pool: "work", pool_set: "work", models: { scout: "claude-haiku-5-5", routine: "claude-sonnet-5-5", plan: "claude-fable-5:auto" }, overrides: { routine: "claude-sonnet-5-5" } },
    { name: "beta", pool: "personal", pool_set: "personal", models: { scout: "claude-haiku-5-5", plan: "claude-fable-5:auto" }, overrides: {} },
  ],
  spend: { attributable: false, message: "The gateway does not count usage per model or per task class. Spend per class cannot be shown." },
})

let feed: SubagentsFeed = feedOf()
let reply: { status: number; body: object } | null = null
// a held answer: while `gate` is set a change's POST waits for it; `failing` makes cel give no answer at all
let gate: Promise<void> | null = null
let failing = false
// list answers queued ahead of the feed: a refresh that still answers the list as it was, once
let answers: SubagentsFeed[] = []
const posted: { url: string; body: { class: string; model: string; ws?: string }; csrf: string | null }[] = []

beforeEach(() => {
  feed = feedOf()
  answers = []
  reply = null
  gate = null
  failing = false
  posted.length = 0
  const token = document.querySelector('meta[name="cel-csrf-token"]') ?? Object.assign(document.createElement("meta"), { name: "cel-csrf-token" })
  token.setAttribute("content", "test-token")
  document.head.append(token)
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      if (String(url).startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (init?.method === "POST") {
        const body = JSON.parse(String(init.body)) as { class: string; model: string; ws?: string }
        posted.push({ url, body, csrf: new Headers(init.headers).get("x-cel-csrf") })
        if (gate) await gate
        if (failing) throw new TypeError("Failed to fetch")
        if (reply) return new Response(JSON.stringify(reply.body), { status: reply.status })
        return Response.json({ ok: true, message: "saved" })
      }
      if (url === "/api/v2/subagents") return Response.json(answers.shift() ?? feed)
      return Response.json(home())
    }),
  )
})

const open = async () => {
  history.replaceState(null, "", "/subagents")
  render(<App />)
  return screen.findByRole("heading", { level: 1, name: "Subagent models" })
}
const cell = (cls: string, place: string) => screen.getByRole("textbox", { name: `${cls}, ${place}` })

test("it is reached from the search and shows each workspace's task classes beside its pool", async () => {
  const user = userEvent.setup()
  history.replaceState(null, "", "/")
  render(<App />)
  await openFromPalette(user, "Subagent models")
  expect(await screen.findByRole("heading", { level: 1, name: "Subagent models" })).toBeInTheDocument()
  const table = await screen.findByRole("table", { name: "Subagent models" })
  expect(within(table).getByRole("columnheader", { name: /alpha pool work/ })).toBeInTheDocument()
  expect(within(table).getByRole("columnheader", { name: /beta pool personal/ })).toBeInTheDocument()
  expect(within(table).getByRole("rowheader", { name: /Scouting and search/ })).toBeInTheDocument()
  expect(cell("Scouting and search", "box default")).toHaveValue("claude-haiku-5-5")
  // alpha overrides routine; beta follows the default and says so
  expect(cell("Routine tasks", "alpha")).toHaveValue("claude-sonnet-5-5")
  expect(cell("Scouting and search", "beta")).toHaveValue("")
  expect(cell("Scouting and search", "beta")).toHaveAttribute("placeholder", "follows default: claude-haiku-5-5")
  // the Accounts screen is one link away, and spend says plainly what it cannot tell
  expect(within(screen.getByRole("main")).getByRole("link", { name: "Accounts" })).toHaveAttribute("href", "/accounts")
  expect(screen.getByLabelText("Spend per task class")).toHaveTextContent("Spend per class cannot be shown")
})

test("the owner checks and saves a change for one workspace through cel, with the page's token", async () => {
  const user = userEvent.setup()
  await open()
  await screen.findByRole("table", { name: "Subagent models" })
  await user.type(cell("Scouting and search", "beta"), "claude-sonnet-5-5")
  const bar = screen.getByRole("region", { name: "Save changes" })
  expect(within(bar).getByText(/Unsaved changes: 1/)).toBeInTheDocument()
  await user.click(within(bar).getByRole("button", { name: "Check" }))
  await waitFor(() => expect(posted).toHaveLength(1))
  expect(posted[0]).toMatchObject({ url: "/api/v2/subagents/check", body: { class: "scout", model: "claude-sonnet-5-5", ws: "beta" }, csrf: "test-token" })
  expect(await screen.findByText("cel checked: valid.")).toBeInTheDocument()
  await user.click(within(bar).getByRole("button", { name: "Save" }))
  await waitFor(() => expect(posted).toHaveLength(2))
  expect(posted[1].url).toBe("/api/v2/subagents/save")
  expect(await screen.findByText(/Saved through cel: 1 model/)).toBeInTheDocument()
})

test("a change to the box default posts no workspace", async () => {
  const user = userEvent.setup()
  await open()
  await screen.findByRole("table", { name: "Subagent models" })
  const box = cell("Planning", "box default")
  await user.clear(box)
  await user.type(box, "claude-opus-5-5")
  await user.click(screen.getByRole("button", { name: "Save" }))
  await waitFor(() => expect(posted).toHaveLength(1))
  expect(posted[0].body).toEqual({ class: "plan", model: "claude-opus-5-5" })
})

test("a refusal shows in cel's words beside the cell and the model stays unsaved; Discard drops it", async () => {
  const user = userEvent.setup()
  reply = { status: 409, body: { ok: false, message: "cel subagents set: class plan: claude-nope-9 is refused for workspace alpha: the gateway does not serve claude-nope-9 in pool work, the pool of workspace alpha; nothing written" } }
  await open()
  await screen.findByRole("table", { name: "Subagent models" })
  const box = cell("Planning", "box default")
  await user.clear(box)
  await user.type(box, "claude-nope-9")
  await user.click(screen.getByRole("button", { name: "Save" }))
  expect(await screen.findByRole("alert")).toHaveTextContent("class plan: claude-nope-9 is refused for workspace alpha")
  expect(screen.getByText(/Nothing was saved/)).toBeInTheDocument()
  expect(screen.getByText(/Unsaved changes: 1/)).toBeInTheDocument()
  await user.click(screen.getByRole("button", { name: "Discard" }))
  expect(box).toHaveValue("claude-fable-5:auto")
  expect(screen.queryByRole("region", { name: "Save changes" })).toBeNull()
})

test("an agent's dashboard is refused the save in the owner's words", async () => {
  const user = userEvent.setup()
  reply = { status: 403, body: { ok: false, message: "a subagent model change is the owner's, and this dashboard is an agent's - nothing changed" } }
  await open()
  await screen.findByRole("table", { name: "Subagent models" })
  await user.type(cell("Routine tasks", "beta"), "claude-haiku-5-5")
  await user.click(screen.getByRole("button", { name: "Save" }))
  expect(await screen.findByRole("alert")).toHaveTextContent("is the owner's")
})

test("it works by keyboard: Tab reaches a cell, typing makes the save bar, Enter on Save sends it", async () => {
  const user = userEvent.setup()
  await open()
  await screen.findByRole("table", { name: "Subagent models" })
  cell("Routine tasks", "box default").focus()
  await user.keyboard("claude-haiku-5-5")
  const save = screen.getByRole("button", { name: "Save" })
  save.focus()
  await user.keyboard("{Enter}")
  await waitFor(() => expect(posted.at(-1)?.url).toBe("/api/v2/subagents/save"))
})

test("clearing a cell takes its model out through cel: an override goes back to following the default, and so does the box default", async () => {
  const user = userEvent.setup()
  await open()
  await screen.findByRole("table", { name: "Subagent models" })
  await user.clear(cell("Routine tasks", "alpha"))
  await user.clear(cell("Scouting and search", "box default"))
  await user.click(screen.getByRole("button", { name: "Save" }))
  await waitFor(() => expect(posted).toHaveLength(2))
  expect(posted.map((p) => p.body).sort((a, b) => a.class.localeCompare(b.class))).toEqual([
    { class: "routine", model: "", ws: "alpha" },
    { class: "scout", model: "" },
  ])
  expect(await screen.findByText(/Saved through cel: 2 models/)).toBeInTheDocument()
})

test("a saved model stays on its cell until a refreshed list shows it, even when the refresh still answers the list as it was", async () => {
  const user = userEvent.setup()
  await open()
  await screen.findByRole("table", { name: "Subagent models" })
  // the refresh after the save still answers the list as it was; the refresh after the next save has the new one
  answers.push(feedOf())
  feed = { ...feedOf(), workspaces: feedOf().workspaces.map((w) => (w.name === "beta" ? { ...w, models: { ...w.models, scout: "claude-sonnet-5-5" }, overrides: { scout: "claude-sonnet-5-5" } } : w)) }
  await user.type(cell("Scouting and search", "beta"), "claude-sonnet-5-5")
  await user.click(within(screen.getByRole("region", { name: "Save changes" })).getByRole("button", { name: "Save" }))
  expect(await screen.findByText(/Saved through cel: 1 model/)).toBeInTheDocument()
  expect(cell("Scouting and search", "beta")).toHaveValue("claude-sonnet-5-5")
  await waitFor(() => expect(vi.mocked(fetch).mock.calls.filter(([url]) => url === "/api/v2/subagents")).toHaveLength(2))
  const { promise: landed, resolve: landedNow } = Promise.withResolvers<void>()
  setTimeout(landedNow, 30)
  await act(() => landed)
  expect(cell("Scouting and search", "beta")).toHaveValue("claude-sonnet-5-5")
  await user.clear(cell("Planning", "box default"))
  await user.type(cell("Planning", "box default"), "claude-opus-5-5")
  await user.click(within(screen.getByRole("region", { name: "Save changes" })).getByRole("button", { name: "Save" }))
  await waitFor(() => expect(vi.mocked(fetch).mock.calls.filter(([url]) => url === "/api/v2/subagents")).toHaveLength(3))
  const { promise: shown, resolve: shownNow } = Promise.withResolvers<void>()
  setTimeout(shownNow, 30)
  await act(() => shown)
  expect(cell("Scouting and search", "beta")).toHaveValue("claude-sonnet-5-5")
  expect(screen.queryByText(/Unsaved changes/)).toBeNull()
})

test("Check says it is checking at once, holds its buttons until cel answers, and a second press sends nothing", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  await open()
  await screen.findByRole("table", { name: "Subagent models" })
  await user.type(cell("Scouting and search", "beta"), "claude-sonnet-5-5")
  const bar = screen.getByRole("region", { name: "Save changes" })
  await user.click(within(bar).getByRole("button", { name: "Check" }))
  expect(within(bar).getByText("Checking the model for Scouting and search in beta.")).toBeInTheDocument()
  for (const name of ["Check", "Save", "Discard"]) expect(within(bar).getByRole("button", { name })).toHaveAttribute("aria-disabled", "true")
  await user.click(within(bar).getByRole("button", { name: "Check" }))
  resolve()
  expect(await within(bar).findByText("cel checked: valid.")).toBeInTheDocument()
  expect(posted).toHaveLength(1)
})

test("Save says it is saving at once, and when cel gives no answer it says so and keeps the model unsaved", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  failing = true
  await open()
  await screen.findByRole("table", { name: "Subagent models" })
  await user.type(cell("Scouting and search", "beta"), "claude-sonnet-5-5")
  const bar = screen.getByRole("region", { name: "Save changes" })
  await user.click(within(bar).getByRole("button", { name: "Save" }))
  expect(within(bar).getByText("Saving the model for Scouting and search in beta.")).toBeInTheDocument()
  expect(within(bar).getByRole("button", { name: "Save" })).toHaveAttribute("aria-disabled", "true")
  resolve()
  expect(await within(bar).findByText(NO_ANSWER)).toBeInTheDocument()
  expect(cell("Scouting and search", "beta")).toHaveValue("claude-sonnet-5-5")
  expect(within(bar).getByText(/Unsaved changes: 1/)).toBeInTheDocument()
})

test("a Save held for cel's answer says a refusal in cel's words beside the cell, and the model stays unsaved", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  reply = { status: 409, body: { ok: false, message: "cel subagents set: class scout: claude-nope-9 is refused for workspace beta: the gateway does not serve it; nothing written" } }
  await open()
  await screen.findByRole("table", { name: "Subagent models" })
  await user.type(cell("Scouting and search", "beta"), "claude-nope-9")
  const bar = screen.getByRole("region", { name: "Save changes" })
  await user.click(within(bar).getByRole("button", { name: "Save" }))
  expect(within(bar).getByText("Saving the model for Scouting and search in beta.")).toBeInTheDocument()
  resolve()
  expect(await screen.findByRole("alert")).toHaveTextContent("class scout: claude-nope-9 is refused for workspace beta")
  expect(within(bar).getByText(/Nothing was saved/)).toBeInTheDocument()
  expect(within(bar).queryByText("Saving the model for Scouting and search in beta.")).toBeNull()
})

test("until pools apply, a workspace's set pool is named as set, not applied", async () => {
  feed = { ...feedOf(), workspaces: feedOf().workspaces.map((w) => ({ ...w, pool: null })) }
  await open()
  const table = await screen.findByRole("table", { name: "Subagent models" })
  expect(within(table).getByRole("columnheader", { name: "alpha pool work (set, not applied)" })).toBeInTheDocument()
  expect(within(table).getByRole("columnheader", { name: "beta pool personal (set, not applied)" })).toBeInTheDocument()
})

test("once pools apply, a workspace's pool is the one that pays for it", async () => {
  await open()
  const table = await screen.findByRole("table", { name: "Subagent models" })
  expect(within(table).getByRole("columnheader", { name: "alpha pool work" })).toBeInTheDocument()
  expect(within(table).getByRole("columnheader", { name: "beta pool personal" })).toBeInTheDocument()
})
