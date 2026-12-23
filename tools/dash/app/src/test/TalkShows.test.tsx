import { act, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { afterEach, beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import type { Grant, TalkStatus } from "../talk"
import { AUDIO, PROVIDERS, type LiveEvents } from "../voice"
import { backlogFeed, backlogItems, checkpointFeed, decisionsFeed, home, runsFeed, shellFeed, sharedFeed } from "./fixture"

// b71: the voice opens a screen and highlights the thing it is talking about.
// The server only answers what to show (tools/dash/talk.mjs show_screen); the
// page moves. Nothing here writes: the only POSTs are the talk's own.

const budget = { used: 1.5, cap: 20, resets: "2027-01-01", rate: 0.023, rate_source: "pricing", session_minutes: 10, session_usd: 0.23 }
const status: TalkStatus = {
  at: "2026-12-07T10:00:00.000Z",
  provider: "gemini",
  label: "Gemini Live",
  configured: true,
  line: null,
  budget,
  check: null,
  products: [{ ws: "alpha", name: "widget", lead: true, to: ["lead", "orchestrator", "core"], talks: [] }],
}
const grant: Grant = {
  session: "feedbeef",
  to: "lead",
  test: false,
  provider: "fake",
  label: "Fake voice",
  minutes: 10,
  expires_at: "2026-12-07T10:10:00.000Z",
  connect: { url: "fake://voice", token: "single-use" },
  budget,
}

let events: LiveEvents | null = null
let toolReply: { name: string; response: unknown }[] = []
let backlog = backlogFeed()
const posts: string[] = []
const backlogAsks: number[] = []
const decisionAsks: number[] = []

beforeEach(() => {
  events = null
  toolReply = []
  backlog = backlogFeed()
  posts.length = 0
  backlogAsks.length = 0
  decisionAsks.length = 0
  Object.defineProperty(window, "isSecureContext", { value: true, configurable: true })
  Object.defineProperty(navigator, "webdriver", { value: false, configurable: true })
  Object.defineProperty(navigator, "userActivation", { value: { hasBeenActive: true, isActive: true }, configurable: true })
  PROVIDERS.fake = (_granted, ev) => {
    events = ev
    return { sendAudio() {}, say: () => true, close: () => ev.closed(1000, "", false) }
  }
  vi.spyOn(AUDIO, "mic").mockImplementation(async () => ({ stop() {} }))
  vi.spyOn(AUDIO, "player").mockImplementation(() => ({ play() {}, flush() {}, close() {} }))
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      if (String(url).startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (init?.method === "POST") {
        posts.push(url)
        if (url === "/api/talk/grant") return Response.json(grant)
        if (url === "/api/talk/tool") return Response.json({ responses: toolReply.map((r) => ({ id: "c1", ...r })), drafts: [] })
        if (url === "/api/talk/alive") return Response.json({ ok: true })
        if (url === "/api/talk/end") return Response.json({ ...status.products[0], id: "feedbeef", drafts: [], sent: null, reply: null, line: null })
        throw new Error(`unexpected POST ${url}`)
      }
      if (url.startsWith("/api/talk/status")) return Response.json(status)
      if (url.startsWith("/api/talk/session")) return Response.json({ line: "No such talk." }, { status: 404 })
      if (url.startsWith("/api/v2/backlog")) {
        backlogAsks.push(Date.now())
        return Response.json(backlog)
      }
      if (url.startsWith("/api/v2/decisions")) {
        decisionAsks.push(Date.now())
        return Response.json(decisionsFeed())
      }
      if (url.startsWith("/api/v2/checkpoint")) return Response.json(checkpointFeed())
      if (url.startsWith("/api/v2/runs")) return Response.json(runsFeed())
      if (url === "/api/v2/shared") return Response.json(sharedFeed())
      return Response.json(home())
    })
  )
  const token = document.createElement("meta")
  token.name = "cel-csrf-token"
  token.content = "test-token"
  document.head.append(token)
})

afterEach(() => {
  delete PROVIDERS.fake
  vi.useRealTimers()
  vi.restoreAllMocks()
  vi.unstubAllGlobals()
  document.head.querySelector('meta[name="cel-csrf-token"]')?.remove()
})

const live = async () => {
  history.replaceState(null, "", "/talk")
  render(<App />)
  await userEvent.setup().click(await screen.findByRole("button", { name: "Talk to widget-lead" }))
  await waitFor(() => expect(events).not.toBeNull())
  act(() => events!.ready())
}
// the voice calls a tool; the server's answer is `reply`
const voiceCalls = async (name: string, args: unknown, reply: unknown) => {
  toolReply = [{ name, response: reply }]
  await act(async () => {
    await events!.tools([{ id: "c1", name, args }])
  })
}

test("the voice opens the Backlog on the item it is reading, even one that is done or not first", async () => {
  await live()
  await voiceCalls("show_screen", { screen: "backlog", item: "b3" }, { shown: { screen: "backlog", item: "b3" } })
  await waitFor(() => expect(location.pathname).toBe("/backlog"))
  expect(location.search).toMatch(/^\?ws=alpha&item=alpha%2Fwidget%2Fb3&shown=\d+$/)
  const list = await screen.findByRole("listbox", { name: "Backlog items" })
  await waitFor(() => expect(within(list).getByRole("option", { name: /Dark mode for the settings page/ })).toHaveAttribute("aria-selected", "true"))
  expect(screen.getByRole("region", { name: "Selected item" })).toHaveTextContent("b3 · Dark mode for the settings page")

  // b2 is accepted, so it is not in the open list: the screen moves to Done to show it
  await voiceCalls("show_screen", { screen: "backlog", item: "b2" }, { shown: { screen: "backlog", item: "b2" } })
  await waitFor(() =>
    expect(within(screen.getByRole("listbox", { name: "Backlog items" })).getByRole("option", { name: /Export the report as CSV/ })).toHaveAttribute("aria-selected", "true")
  )
  expect(screen.getByRole("region", { name: "Selected item" })).toHaveTextContent("b2 · Export the report as CSV")
})

test("the voice opens a decision card, and the Risk screen on a pull request's call", async () => {
  await live()
  await voiceCalls("show_screen", { screen: "decisions", item: "1002" }, { shown: { screen: "decisions", item: "1002" } })
  await waitFor(() => expect(location.pathname).toBe("/inbox"))
  expect(location.search).toMatch(/^\?ws=alpha&card=1002&shown=\d+$/)
  const card = await screen.findByRole("region", { name: "Selected decision" })
  await waitFor(() => expect(within(card).getByRole("heading", { level: 2 })).toHaveTextContent("Pick a release name"))

  await voiceCalls("show_screen", { screen: "risk", item: "widget#32" }, { shown: { screen: "risk", item: "widget#32" } })
  await waitFor(() => expect(location.pathname).toBe("/risk"))
  expect(location.search).toMatch(/^\?ws=alpha&pr=widget%2332&shown=\d+$/)
  await waitFor(() => expect(screen.getByRole("region", { name: "Selected call" })).toHaveTextContent("widget#32 · called block (15)"))
  expect(within(screen.getByRole("listbox", { name: "Calls" })).getByRole("option", { name: /^widget#32/ })).toHaveAttribute("aria-selected", "true")

  // a screen with nothing named opens just the screen
  await voiceCalls("show_screen", { screen: "backlog" }, { shown: { screen: "backlog" } })
  await waitFor(() => expect(location.pathname).toBe("/backlog"))
  expect(location.search).toBe("?ws=alpha")
})

test("only an answer of show_screen that names a screen moves the page; a refusal or any other tool does not", async () => {
  await live()
  await voiceCalls("show_screen", { screen: "backlog", item: "b99" }, { error: "widget has no item b99." })
  await voiceCalls("show_screen", { screen: "accounts" }, { shown: { screen: "accounts" } })
  await voiceCalls("list_backlog", {}, { shown: { screen: "backlog" } })
  expect(location.pathname).toBe("/talk")
  // and the talk's writes are the talk's own: showing a screen posts nothing else
  expect(posts.filter((p) => !p.startsWith("/api/talk/"))).toEqual([])
})

test("a backlog change made during the talk shows on the open screen within a few seconds", async () => {
  vi.useFakeTimers({ shouldAdvanceTime: true })
  await live()
  await voiceCalls("show_screen", { screen: "backlog", item: "b1" }, { shown: { screen: "backlog", item: "b1" } })
  expect(await screen.findByRole("listbox", { name: "Backlog items" })).toBeInTheDocument()
  expect(screen.getByRole("region", { name: "Selected item" })).toHaveTextContent("b1 · Sign-in remembers the last workspace")

  // the lead renames the item while the voice talks
  backlog = backlogFeed({ items: backlogItems().map((i) => (i.ws === "alpha" && i.id === "b1" ? { ...i, title: "Sign-in remembers the workspace you left" } : i)) })
  await act(() => vi.advanceTimersByTimeAsync(3500))
  await waitFor(() => expect(screen.getByRole("region", { name: "Selected item" })).toHaveTextContent("b1 · Sign-in remembers the workspace you left"))
})

test("without a live talk the backlog is read at its usual pace, not faster", async () => {
  vi.useFakeTimers({ shouldAdvanceTime: true })
  history.replaceState(null, "", "/backlog")
  render(<App />)
  await screen.findByRole("listbox", { name: "Backlog items" })
  backlog = backlogFeed({ items: backlogItems().map((i) => (i.ws === "alpha" && i.id === "b1" ? { ...i, title: "Renamed while nobody talks" } : i)) })
  await act(() => vi.advanceTimersByTimeAsync(3500))
  expect(screen.queryByText("Renamed while nobody talks")).toBeNull()
  await act(() => vi.advanceTimersByTimeAsync(6000))
  await waitFor(() => expect(screen.getByText("Renamed while nobody talks")).toBeInTheDocument())
})

test("showing the item he is already on, after he clicked elsewhere, picks it again", async () => {
  const user = userEvent.setup()
  await live()
  await voiceCalls("show_screen", { screen: "backlog", item: "b3" }, { shown: { screen: "backlog", item: "b3" } })
  const list = await screen.findByRole("listbox", { name: "Backlog items" })
  await waitFor(() => expect(within(list).getByRole("option", { name: /Dark mode for the settings page/ })).toHaveAttribute("aria-selected", "true"))
  await user.click(within(list).getByRole("option", { name: /Sign-in remembers the last workspace/ }))
  expect(within(list).getByRole("option", { name: /Dark mode for the settings page/ })).toHaveAttribute("aria-selected", "false")
  await voiceCalls("show_screen", { screen: "backlog", item: "b3" }, { shown: { screen: "backlog", item: "b3" } })
  await waitFor(() => expect(within(list).getByRole("option", { name: /Dark mode for the settings page/ })).toHaveAttribute("aria-selected", "true"))
})

test("the rail's decisions count, already waiting out its slow pace, asks again the moment the talk goes live", async () => {
  history.replaceState(null, "", "/talk")
  render(<App />)
  await userEvent.setup().click(await screen.findByRole("button", { name: "Talk to widget-lead" }))
  await waitFor(() => expect(events).not.toBeNull())
  const mid = decisionAsks.length
  expect(mid).toBeGreaterThan(0)
  act(() => events!.ready())
  // no timer is advanced: eight seconds would have passed otherwise
  await waitFor(() => expect(decisionAsks.length).toBeGreaterThan(mid))
})
