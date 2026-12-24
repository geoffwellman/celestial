import { act, cleanup, render, screen, waitFor, within } from "@testing-library/react"
import userEvent, { type UserEvent } from "@testing-library/user-event"
import { createAgent } from "@ui-sdk/react/agent"
import { afterEach, beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import type { Draft, Grant, News, TalkRecord, TalkStatus } from "../talk"
import { AUDIO, PROVIDERS, type LiveEvents } from "../voice"
import { home, runsFeed, shellFeed, sharedFeed } from "./fixture"
import { openFromPalette } from "./palette-open"
import { TALK_NOT_SURE, agentRows } from "../talk"

const agent = createAgent({ allow: () => true })

const talkStatus = (over: Partial<TalkStatus> = {}): TalkStatus => ({
  at: "2026-12-07T10:00:00.000Z",
  provider: "gemini",
  label: "Gemini Live",
  configured: true,
  line: null,
  budget: { used: 1.5, cap: 20, resets: "2027-01-01", rate: 0.023, rate_source: "https://ai.google.dev/gemini-api/docs/pricing (Gemini 4 Live)", session_minutes: 10, session_usd: 0.23 },
  check: null,
  products: [
    {
      ws: "alpha",
      name: "widget",
      lead: true,
      to: ["lead", "orchestrator", "core"],
      talks: [
        {
          id: "0a1b2c3d",
          ws: "alpha",
          product: "widget",
          to: "lead",
          at: "2026-12-06T09:00:00.000Z",
          ended: "2026-12-06T09:05:00.000Z",
          minutes: 10,
          test: false,
          drafts: [],
          sent: "1",
          file: "/ws/alpha/.cel/products/widget/lead/talks/2026-12-06-0a1b2c3d.md",
          reply: { text: "talk 0a1b2c3d: added b7 Magic link at rank 2", at: "2026-12-06T09:20:00.000Z" },
          news: [],
        },
        {
          id: "0c0de0c0",
          ws: "alpha",
          product: "widget",
          to: "core",
          at: "2026-12-05T09:00:00.000Z",
          ended: "2026-12-05T09:04:00.000Z",
          minutes: 10,
          test: false,
          drafts: [{ title: "Put gadget first", why: "Its launch comes first.", criteria: [], at: "2026-12-05T09:02:00.000Z" }],
          sent: "2",
          file: "/ws/alpha/.cel/products/widget/core/talks/2026-12-05-0c0de0c0.md",
          reply: { text: "talk 0c0de0c0: asked gadget-lead to rank the launch first", at: "2026-12-05T09:30:00.000Z", by: "core" },
          news: [],
        },
        {
          id: "0bc4e570",
          ws: "alpha",
          product: "widget",
          to: "orchestrator",
          at: "2026-12-04T09:00:00.000Z",
          ended: "2026-12-04T09:03:00.000Z",
          minutes: 10,
          test: false,
          drafts: [{ title: "Rebase the sign-in PR", why: "It is behind main.", criteria: [], at: "2026-12-04T09:01:00.000Z" }],
          sent: "3",
          file: "/ws/alpha/.cel/products/widget/orchestrator/talks/2026-12-04-0bc4e570.md",
          reply: { text: "talk 0bc4e570: rebased widget#5, its checks are green", at: "2026-12-04T09:40:00.000Z", by: "widget-orch" },
          news: [],
        },
      ],
    },
    { ws: "alpha", name: "plain", lead: false, to: ["orchestrator", "core"], talks: [] },
  ],
  ...over,
})

const grant: Grant = {
  session: "feedbeef",
  to: "lead",
  test: false,
  provider: "fake",
  label: "Fake voice",
  minutes: 10,
  expires_at: "2026-12-07T10:10:00.000Z",
  connect: { url: "fake://voice", token: "single-use" },
  budget: talkStatus().budget,
}

// what POST /api/talk/resume answers: a fresh way into the same talk
const resumed = { session: "feedbeef", connect: { url: "fake://voice", token: "picked-up" }, expires_at: grant.expires_at }

let status: TalkStatus = talkStatus()
let grantReply: { status: number; body: unknown; headers?: Record<string, string> } = { status: 200, body: grant }
let resumeReply: { status: number; body: unknown } = { status: 200, body: resumed }
const posts: { url: string; body: Record<string, unknown>; keepalive?: true }[] = []
let events: LiveEvents | null = null
// every voice session the page opened, by what it was opened with
const opens: Grant[] = []
const sent: ArrayBuffer[] = []
let micChunk: ((pcm: ArrayBuffer) => void) | null = null
let micStopped = 0
// what the page put to the open voice session, and whether its connection
// takes what is put to it; the talk as GET /api/talk/session gives it, and
// how often the page asked for it; the drafts a tool call answers with
const spoke: string[] = []
let voiceTakes = true
let session: TalkRecord | null = null
let reads = 0
const drafted: Draft[] = [{ title: "Magic link", why: "Passwords get lost.", criteria: ["A link signs in once"], at: "2026-12-07T10:01:00.000Z" }]
let toolDrafts = drafted

// the zone and the day are pinned: New York is five hours behind UTC in December, and the year is judged against 22 Dec 2026
beforeEach(() => {
  vi.stubEnv("TZ", "America/New_York")
  vi.useFakeTimers({ toFake: ["Date"] })
  vi.setSystemTime(new Date("2026-12-22T12:00:00Z"))
})

beforeEach(() => {
  status = talkStatus()
  grantReply = { status: 200, body: grant }
  resumeReply = { status: 200, body: resumed }
  posts.length = 0
  events = null
  opens.length = 0
  sent.length = 0
  micChunk = null
  micStopped = 0
  spoke.length = 0
  voiceTakes = true
  session = null
  reads = 0
  toolDrafts = drafted
  Object.defineProperty(window, "isSecureContext", { value: true, configurable: true })
  Object.defineProperty(navigator, "webdriver", { value: false, configurable: true })
  Object.defineProperty(navigator, "userActivation", { value: { hasBeenActive: true, isActive: true }, configurable: true })
  PROVIDERS.fake = (granted, ev) => {
    events = ev
    opens.push(granted)
    return { sendAudio: (pcm) => sent.push(pcm), say: (text) => voiceTakes && spoke.push(text) > 0, close: () => ev.closed(1000, "", false) }
  }
  vi.spyOn(AUDIO, "mic").mockImplementation(async (onChunk) => {
    micChunk = onChunk
    onChunk(new Int16Array([1, 2]).buffer)
    return { stop: () => micStopped++ }
  })
  vi.spyOn(AUDIO, "player").mockImplementation(() => ({ play() {}, flush() {}, close() {} }))
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      if (String(url).startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (init?.method === "POST") {
        const body = JSON.parse(String(init.body)) as Record<string, unknown>
        posts.push({ url, body, ...(init.keepalive ? { keepalive: true as const } : {}) })
        expect(new Headers(init.headers).get("x-cel-csrf")).toBe("test-token")
        if (url === "/api/talk/grant") return Response.json(grantReply.body, { status: grantReply.status, headers: grantReply.headers })
        if (url === "/api/talk/resume") return Response.json(resumeReply.body, { status: resumeReply.status })
        if (url === "/api/talk/tool")
          return Response.json({
            responses: [{ id: "c1", name: "draft_item", response: { drafted: 1 } }],
            drafts: toolDrafts,
          })
        if (url === "/api/talk/alive") return Response.json({ ok: true })
        if (url === "/api/talk/end")
          return Response.json({ ...talkStatus().products[0].talks[0], id: "feedbeef", reply: null, drafts: [{ title: "Magic link" }], line: null })
        throw new Error(`unexpected POST ${url}`)
      }
      if (url.startsWith("/api/talk/status")) {
        const ws = new URL(url, location.href).searchParams.get("ws")
        return Response.json({ ...status, products: status.products.filter((p) => ws === "all" || p.ws === ws) })
      }
      if (url.startsWith("/api/talk/session")) {
        reads++
        const q = new URL(url, location.href).searchParams
        return session && session.ws === q.get("ws") && session.id === q.get("id") ? Response.json(session) : Response.json({ line: "No such talk." }, { status: 404 })
      }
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
  vi.restoreAllMocks()
  vi.unstubAllGlobals()
  vi.useRealTimers()
  vi.unstubAllEnvs()
  document.head.querySelector('meta[name="cel-csrf-token"]')?.remove()
})

// the rows come with the status: wait for the start list, and return the widget's lead row, the first one a talk starts from
const open = async () => {
  history.replaceState(null, "", "/talk")
  render(<App />)
  await screen.findByRole("region", { name: "Start a talk" })
  return screen.getByRole("button", { name: "Talk to widget-lead" })
}

// the start list's agent rows, in order, by their names
const rowNames = () => within(screen.getByRole("region", { name: "Start a talk" })).getAllByRole("listitem").map((li) => li.querySelector("b")?.textContent)
const rowTalk = (name: string) => screen.getByRole("button", { name: `Talk to ${name}` })
// a short real wait for the page to settle, for asserting that nothing happened
const settle = () => {
  const { promise, resolve } = Promise.withResolvers<void>()
  setTimeout(resolve, 20)
  return promise
}

test("the screen lists every agent a talk can start with across the products, the lead first with the month's spend, its rate and the replies", async () => {
  const start = await open()
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("Talk")
  // none of the old choosers: a row's Talk is the way to start
  expect(screen.queryByRole("combobox", { name: "Product" })).toBeNull()
  expect(screen.queryByRole("radiogroup", { name: "Talk to" })).toBeNull()
  expect(screen.queryByRole("button", { name: "Start talking" })).toBeNull()
  expect(start).toBeEnabled()
  const spend = screen.getByRole("meter", { name: "This month's voice spend" })
  expect(spend).toHaveAttribute("aria-valuenow", "1.5")
  expect(spend).toHaveAttribute("aria-valuemax", "20")
  const budget = screen.getByRole("region", { name: "Spend and connection" })
  expect(budget).toHaveTextContent("USD 1.50 of USD 20.00")
  expect(budget).toHaveTextContent("at USD 0.023 a minute for its 10 minutes (USD 0.23)")
  expect(budget).toHaveTextContent("Rate: https://ai.google.dev/gemini-api/docs/pricing (Gemini 4 Live)")
  expect(budget).toHaveTextContent("Resets 1 Jan 2027.")
  const talks = within(screen.getByRole("region", { name: "Earlier talks" })).getAllByRole("listitem")
  // each talk is named by what was talked about, its date beside it, and never by its id
  expect(talks[0]).toHaveTextContent("added b7 Magic link at rank 2")
  expect(talks[0]).toHaveTextContent("6 Dec")
  expect(talks[0]).toHaveTextContent("talk with widget-lead, 0 drafts")
  expect(talks[1]).toHaveTextContent("Put gadget first")
  expect(talks[1]).toHaveTextContent("talk with core, 1 request")
  expect(talks[2]).toHaveTextContent("rebased widget#5, its checks are green")
  expect(talks[2]).toHaveTextContent("talk with widget-orch, 1 request")
})

test("the start list names each agent with its workspace muted, core once, and lists only what a talk can start with", async () => {
  await open()
  // widget offers its lead, orchestrator and core; plain has no lead and offers its orchestrator and core
  expect(rowNames()).toEqual(["widget-lead", "core", "widget-orch", "plain-orch"])
  const lead = screen.getByRole("region", { name: "Start a talk" }).querySelectorAll("li")[0]
  expect(lead.querySelector(".meta")).toHaveTextContent("alpha")
  expect(rowNames().filter((n) => n === "core")).toHaveLength(1)
  expect(screen.queryByRole("button", { name: "Talk to plain-lead" })).toBeNull()
  expect(screen.getByText(/plain \(alpha\) has no lead, so a talk about it is with its orchestrator or core/)).toBeInTheDocument()
})

test("the agent he talked to most recently comes first, then the agents he never talked to in the rail's product order", async () => {
  // widget-core is the newest talk on record, plain-orch was never talked to, and a test talk moves nobody
  const base = talkStatus()
  const [lead, core, orch] = base.products[0].talks
  status = talkStatus({
    products: [
      { ...base.products[0], talks: [{ ...orch, at: "2026-12-03T09:00:00.000Z" }, { ...core, at: "2026-12-08T09:00:00.000Z" }, { ...lead, test: true, at: "2026-12-09T09:00:00.000Z" }] },
      { ...base.products[1], to: ["orchestrator", "core"], talks: [] },
      { ws: "alpha", name: "gadget", lead: true, to: ["lead", "orchestrator", "core"], talks: [{ ...lead, id: "9e9e9e9e", ws: "alpha", product: "gadget", at: "2026-12-07T09:00:00.000Z", test: false }] },
    ],
  })
  await open()
  // core (talked on the 8th) first, then gadget-lead (the 7th), then widget-orch (the 3rd); the rest were never talked to, in product order (widget, plain, gadget)
  expect(rowNames()).toEqual(["core", "gadget-lead", "widget-orch", "widget-lead", "plain-orch", "gadget-orch"])
})

test("a talk started from a row starts exactly that agent with the voice picked, and nothing starts from a row that is not pressed", async () => {
  status = talkStatus({ voices: [{ name: "gemini", label: "Gemini Live", configured: true }, { name: "openai", label: "ChatGPT Realtime", configured: true }] })
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("radio", { name: "ChatGPT Realtime" }))
  await user.click(rowTalk("plain-orch"))
  await waitFor(() => expect(posts.filter((p) => p.url === "/api/talk/grant")).toHaveLength(1))
  expect(posts[0].body).toEqual({ ws: "alpha", product: "plain", to: "orchestrator", provider: "openai", webdriver: false, activated: true })
})

test("a link that names an agent puts its row first and focuses the row, and starts nothing by itself", async () => {
  history.replaceState(null, "", "/talk?to=orchestrator&product=alpha%2Fwidget")
  render(<App />)
  await screen.findByRole("region", { name: "Start a talk" })
  await waitFor(() => expect(rowTalk("widget-orch").closest("li")).toHaveFocus())
  expect(rowNames()[0]).toBe("widget-orch")
  await settle()
  expect(posts.filter((p) => p.url === "/api/talk/grant")).toEqual([])
  expect(events).toBeNull()
})

test("Enter held down, or pressed again, after a link to an agent starts no talk; Tab then Enter does", async () => {
  const user = userEvent.setup()
  history.replaceState(null, "", "/talk?to=orchestrator&product=alpha%2Fwidget")
  render(<App />)
  await screen.findByRole("region", { name: "Start a talk" })
  await waitFor(() => expect(rowNames()[0]).toBe("widget-orch"))
  await settle()
  await user.keyboard("{Enter>5/}{Enter}")
  await settle()
  expect(posts.filter((p) => p.url === "/api/talk/grant")).toEqual([])
  await user.tab()
  expect(rowTalk("widget-orch")).toHaveFocus()
  await user.keyboard("{Enter}")
  await waitFor(() => expect(posts.filter((p) => p.url === "/api/talk/grant")).toHaveLength(1))
})

test("a link's row takes focus on the first list only, and never from where he has moved to", async () => {
  const user = userEvent.setup()
  const [widget, ...rest] = talkStatus().products
  // the agent the link names is not offered at first, and is on a later read
  status = talkStatus({ products: [{ ...widget, to: ["lead"] }, ...rest] })
  history.replaceState(null, "", "/talk?to=orchestrator&product=alpha%2Fwidget")
  render(<App />)
  await screen.findByRole("region", { name: "Start a talk" })
  status = talkStatus()
  await user.click(screen.getByRole("button", { name: /Check the connection/ }))
  ;(document.activeElement as HTMLElement).blur()
  await waitFor(() => expect(rowNames()[0]).toBe("widget-orch"))
  await settle()
  expect(document.body).toHaveFocus()
  cleanup()
  // he moved on while the first read was running
  const real = vi.mocked(fetch).getMockImplementation()!
  const held = Promise.withResolvers<void>()
  vi.mocked(fetch).mockImplementation(async (...args) => {
    if (String(args[0]).startsWith("/api/talk/status")) await held.promise
    return real(...args)
  })
  history.replaceState(null, "", "/talk?to=orchestrator&product=alpha%2Fwidget")
  render(<App />)
  const link = (await screen.findAllByRole("link", { name: /Backlog/ }))[0]
  link.focus()
  held.resolve()
  await screen.findByRole("button", { name: "Talk to widget-orch" })
  await settle()
  expect(link).toHaveFocus()
})

test("a link that names core, or only a product, puts that agent's row first and focuses the row", async () => {
  history.replaceState(null, "", "/talk?to=core")
  render(<App />)
  await screen.findByRole("region", { name: "Start a talk" })
  await waitFor(() => expect(rowTalk("core").closest("li")).toHaveFocus())
  expect(rowNames()[0]).toBe("core")
  cleanup()
  history.replaceState(null, "", "/talk?product=alpha%2Fplain")
  render(<App />)
  await screen.findByRole("region", { name: "Start a talk" })
  await waitFor(() => expect(rowTalk("plain-orch").closest("li")).toHaveFocus())
  expect(rowNames().slice(0, 1)).toEqual(["plain-orch"])
  expect(posts.filter((p) => p.url === "/api/talk/grant")).toEqual([])
})

test("while a talk runs, the other rows' Talk are off with a reason, and the running agent's row says it is talking", async () => {
  const user = userEvent.setup()
  await live(user)
  expect(rowTalk("widget-lead")).toBeDisabled()
  expect(screen.getByText("Talking now: End talk ends it.")).toBeInTheDocument()
  expect(rowTalk("core")).toBeDisabled()
  expect(rowTalk("widget-orch")).toBeDisabled()
  // the reason is said once, in the card's heading, and each switched-off Talk points to it
  expect(screen.getAllByText("A talk is open: End talk before starting another.")).toHaveLength(1)
  expect(rowTalk("core")).toHaveAccessibleDescription("A talk is open: End talk before starting another.")
  await user.click(rowTalk("core"))
  expect(posts.filter((p) => p.url === "/api/talk/grant")).toHaveLength(1)
})

test("an earlier talk's closed row shows one line of the agent's answer, cut with an ellipsis; its whole answer reads on Open", async () => {
  const user = userEvent.setup()
  const talks = talkStatus().products[0].talks
  const long = `${"A long answer about the sign-in flow that keeps going. ".repeat(6)}The last words.`
  const news = [{ key: "said-1", kind: "reply" as const, by: "core", at: "2026-12-05T09:30:00.000Z", text: long, say: long }]
  status = talkStatus({ products: [{ ...talkStatus().products[0], talks: [{ ...talks[1], news }] }] })
  await open()
  const region = await screen.findByRole("region", { name: "Earlier talks" })
  const row = within(region).getAllByRole("listitem")[0]
  const line = row.querySelector(".tk-line")!
  expect(line.textContent!.endsWith("…")).toBe(true)
  expect(line.textContent!.length).toBeLessThanOrEqual(121)
  expect(line.textContent).not.toContain("The last words.")
  // plain text: no markup is kept on the closed row
  expect(line.querySelector("*")).toBeNull()
  // the rest is on Open, by keyboard, whole and in the answer's own formatting
  const opener = within(region).getByRole("button", { name: "Open talk 0c0de0c0" })
  opener.focus()
  await user.keyboard("{Enter}")
  expect(opener).toHaveAttribute("aria-expanded", "true")
  expect(within(region).getByRole("heading", { name: "core's answers" })).toBeVisible()
  expect(row.querySelector("blockquote")).toHaveTextContent("The last words.")
})

test("a talk named by its answer, for want of a draft, does not repeat that answer under its name", async () => {
  const text = "Most of what you asked for is built and already running on the box. The rest follows."
  const news = [{ key: "said-1", kind: "reply" as const, by: "core", at: "2026-12-05T09:30:00.000Z", text, say: text }]
  status = talkStatus({ products: [{ ...talkStatus().products[0], talks: [{ ...talkStatus().products[0].talks[1], drafts: [], news }] }] })
  await open()
  const row = within(await screen.findByRole("region", { name: "Earlier talks" })).getAllByRole("listitem")[0]
  expect(row.querySelector(".tk-name b")).toHaveTextContent(text)
  expect(row.textContent!.split("Most of what you asked").length - 1).toBe(1)
})

test("core is started only from a product that still offers it, though it was last talked to from another", () => {
  const [base] = talkStatus().products
  const talk = { ...base.talks[1], to: "core" as const, test: false }
  const rows = agentRows([
    { ...base, name: "old", to: ["orchestrator"], talks: [talk] },
    { ...base, name: "now", to: ["lead", "core"], talks: [] },
  ])
  expect(rows.filter((r) => r.to === "core").map((r) => r.product)).toEqual(["now"])
})

test("a news line with no answer yet stays on the closed row, whole", async () => {
  const talks = talkStatus().products[0].talks
  status = talkStatus({ products: [{ ...talkStatus().products[0], talks: [{ ...talks[1], sent: "2", reply: null, news: [] }] }] })
  await open()
  const row = within(await screen.findByRole("region", { name: "Earlier talks" })).getAllByRole("listitem")[0]
  expect(row).toHaveTextContent("Sent to core; no reply yet.")
})


test("an earlier talk with nothing on record to name it says when it was, once", async () => {
  const base = talkStatus()
  const [first] = base.products[0].talks
  status = talkStatus({ products: [{ ...base.products[0], talks: [{ ...first, at: "2026-12-06T12:04:00Z", drafts: [], news: [], reply: null }] }] })
  await open()
  const [row] = within(screen.getByRole("region", { name: "Earlier talks" })).getAllByRole("listitem")
  expect(row.querySelector(".tk-date")?.textContent).toBe("6 Dec")
  expect(row.querySelector(".tk-name > b")?.textContent).toMatch(/^Talk at \d\d:\d\d$/)
})

test("a talk: the voice is heard, a draft is relayed through the server, and ending sends it to the lead", async () => {
  const user = userEvent.setup()
  await user.click(await open())
  await waitFor(() => expect(events).not.toBeNull())
  expect(posts[0]).toEqual({ url: "/api/talk/grant", body: { ws: "alpha", product: "widget", to: "lead", webdriver: false, activated: true } })
  act(() => events!.ready())
  expect(screen.getByText("Listening: talking with widget-lead's voice")).toBeInTheDocument()
  act(() => {
    events!.heard("owner", "Can we drop ")
    events!.heard("owner", "passwords?")
    events!.heard("model", "I can draft that.")
  })
  const transcript = screen.getByRole("region", { name: "Transcript" })
  expect([...within(transcript).getAllByRole("listitem")].map((l) => l.textContent)).toEqual(["You Can we drop passwords?", "Lead's voice I can draft that."])

  let answers: unknown
  await act(async () => {
    answers = await events!.tools([{ id: "c1", name: "draft_item", args: { title: "Magic link", why: "Passwords get lost." } }])
  })
  // with the end of what the page has heard, which the server reads for the owner's yes
  expect(posts[1]).toEqual({
    url: "/api/talk/tool",
    body: {
      ws: "alpha",
      session: "feedbeef",
      calls: [{ id: "c1", name: "draft_item", args: { title: "Magic link", why: "Passwords get lost." } }],
      transcript: [{ who: "owner", text: "Can we drop passwords?" }, { who: "model", text: "I can draft that." }],
      heard: 2,
    },
  })
  expect(answers).toEqual([{ id: "c1", name: "draft_item", response: { drafted: 1 } }])
  const drafts = screen.getByRole("region", { name: "Drafts" })
  expect(drafts).toHaveTextContent("Magic link")
  expect(drafts).toHaveTextContent("A link signs in once")

  await user.click(screen.getByRole("button", { name: "End talk" }))
  await screen.findByRole("region", { name: "After this talk" })
  const ends = posts.filter((p) => p.url === "/api/talk/end")
  expect(ends).toEqual([
    {
      url: "/api/talk/end",
      body: { ws: "alpha", session: "feedbeef", close: null, transcript: [{ who: "owner", text: "Can we drop passwords?" }, { who: "model", text: "I can draft that." }] },
    },
  ])
  expect(screen.getByRole("region", { name: "After this talk" })).toHaveTextContent("Sent to widget-lead with 1 draft")
  expect(micStopped).toBe(1)
  expect(sent.length).toBe(0)
  expect(await screen.findByRole("button", { name: "Talk to widget-lead" })).toBeEnabled()
})

test("a long talk sends a tool call only the last lines it heard, each cut to its end, and how many lines there were", async () => {
  const user = userEvent.setup()
  await user.click(await open())
  await waitFor(() => expect(events).not.toBeNull())
  act(() => events!.ready())
  act(() => {
    for (let i = 0; i < 300; i++) {
      events!.heard("owner", `Line ${i} from me. `.repeat(i === 298 ? 400 : 1))
      events!.heard("model", `Line ${i} from the voice.`)
    }
  })
  await act(async () => {
    await events!.tools([{ id: "c1", name: "list_decisions", args: {} }])
  })
  const body = posts.find((p) => p.url === "/api/talk/tool")!.body as { transcript: { who: string; text: string }[]; heard: number }
  expect(body.heard).toBe(600)
  expect(body.transcript.length).toBe(8)
  expect(body.transcript.at(-1)).toEqual({ who: "model", text: "Line 299 from the voice." })
  expect(body.transcript[4].text.length).toBe(1500)
  expect(body.transcript[4].text.endsWith("Line 298 from me. ")).toBe(true)
  expect(JSON.stringify(body).length).toBeLessThan(32000)
})

const ends = () => posts.filter((p) => p.url === "/api/talk/end")
const said = () => [...within(screen.getByRole("region", { name: "Transcript" })).getAllByRole("listitem")].map((l) => l.textContent)
const live = async (user: UserEvent) => {
  await user.click(await open())
  await waitFor(() => expect(events).not.toBeNull())
  act(() => events!.ready())
}
const goTo = async (user: UserEvent, name: string) => {
  await openFromPalette(user, name)
  await waitFor(() => expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent(name))
}
const traverse = async (step: () => void, path: string) => {
  step()
  await waitFor(() => expect(location.pathname).toBe(path))
}

test("a talk goes on while he moves between screens, back and forward: one grant, one voice session, one transcript", async () => {
  const user = userEvent.setup()
  await live(user)
  act(() => events!.heard("owner", "Said on the Talk screen."))

  await goTo(user, "Backlog")
  // the voice still talks and the microphone still listens
  act(() => {
    events!.heard("model", "Heard on the Backlog screen.")
    micChunk!(new Int16Array([3, 4]).buffer)
  })
  expect(sent.length).toBe(1)

  await goTo(user, "Runs")
  act(() => events!.heard("owner", "Said on the Runs screen."))
  await traverse(() => history.back(), "/backlog")
  await traverse(() => history.back(), "/talk")
  await traverse(() => history.forward(), "/backlog")
  act(() => events!.heard("model", "Heard after going back and forward."))
  await traverse(() => history.back(), "/talk")

  await screen.findByRole("region", { name: "Transcript" })
  expect(said()).toEqual([
    "You Said on the Talk screen.",
    "Lead's voice Heard on the Backlog screen.",
    "You Said on the Runs screen.",
    "Lead's voice Heard after going back and forward.",
  ])
  expect(screen.getByText("Listening: talking with widget-lead's voice")).toBeInTheDocument()
  expect(posts.filter((p) => p.url === "/api/talk/grant").length).toBe(1)
  expect(opens.length).toBe(1)
  expect(ends()).toEqual([])
  expect(micStopped).toBe(0)

  await user.click(screen.getByRole("button", { name: "End talk" }))
  await screen.findByRole("region", { name: "After this talk" })
  expect(ends().map((p) => [p.body.session, (p.body.transcript as unknown[]).length])).toEqual([["feedbeef", 4]])
  expect(micStopped).toBe(1)
})

test("the session control is on every screen while a talk is open: who it is with, its state, a way back and an End that ends it", async () => {
  const user = userEvent.setup()
  await live(user)
  expect(within(screen.getByRole("region", { name: "Talk session" })).getByRole("status")).toHaveTextContent("Listening: talking with widget-lead's voice")

  await goTo(user, "Backlog")
  const bar = screen.getByRole("region", { name: "Talk session" })
  expect(bar).toHaveTextContent("Talk with widget-lead")
  expect(bar).toHaveTextContent("Microphone on")
  expect(within(bar).getByRole("status")).toHaveTextContent("Listening: talking with widget-lead's voice")
  expect(within(bar).getByRole("link", { name: "Open Talk" })).toHaveAttribute("href", "/talk")
  act(() => events!.heard("owner", "End it from here."))

  await user.click(within(bar).getByRole("button", { name: "End talk with widget-lead" }))
  await waitFor(() => expect(screen.queryByRole("region", { name: "Talk session" })).toBeNull())
  expect(ends()).toEqual([{ url: "/api/talk/end", body: { ws: "alpha", session: "feedbeef", close: null, transcript: [{ who: "owner", text: "End it from here." }] } }])
  expect(micStopped).toBe(1)
  expect(screen.getByRole("heading", { level: 1 })).toHaveFocus()

  await user.click(screen.getByRole("link", { name: "Talk" }))
  expect(await screen.findByRole("region", { name: "After this talk" })).toHaveTextContent("Sent to widget-lead with 1 draft")
  expect(said()).toEqual(["You End it from here."])
})

test("changing the workspace in the header leaves a live talk as it is, with its own product", async () => {
  const user = userEvent.setup()
  await live(user)
  act(() => events!.heard("owner", "Before the switch."))

  await user.click(screen.getByRole("combobox", { name: "Workspace" }))
  await user.click(await screen.findByRole("option", { name: "beta" }))
  expect(location.pathname + location.search).toBe("/talk?ws=beta")
  await waitFor(() => expect(vi.mocked(fetch).mock.calls.some(([url]) => url === "/api/talk/status?ws=beta")).toBe(true))
  act(() => events!.heard("model", "Still with you."))

  expect(screen.getByText("Listening: talking with widget-lead's voice")).toBeInTheDocument()
  expect(screen.getByRole("region", { name: "Talk session" })).toHaveTextContent("Talk with widget-lead")
  expect(said()).toEqual(["You Before the switch.", "Lead's voice Still with you."])
  expect(opens.length).toBe(1)
  expect(ends()).toEqual([])

  await user.click(screen.getByRole("button", { name: "End talk" }))
  await screen.findByRole("region", { name: "After this talk" })
  expect(ends().map((p) => [p.body.ws, p.body.session])).toEqual([["alpha", "feedbeef"]])
})

test.each([
  ["NotAllowedError", "The microphone is blocked for this page, so the talk did not start. Allow the microphone for this site in the browser's address bar, then press Talk again."],
  ["NotFoundError", "No microphone was found, so the talk did not start. Plug one in or switch it on, then press Talk again."],
  ["NotReadableError", "The microphone could not be opened, so the talk did not start. Close any other app that is using it, then press Talk again."],
])("a microphone that will not open (%s) is said in one plain line, and nothing is asked of the server or counted", async (name, line) => {
  const user = userEvent.setup()
  vi.mocked(AUDIO.mic).mockRejectedValueOnce(new DOMException("Permission denied by system", name))
  await user.click(await open())
  expect(await screen.findByText(line)).toBeInTheDocument()
  expect(screen.queryByText(/Permission denied by system/)).toBeNull()
  expect(posts).toEqual([])
  expect(events).toBeNull()
  expect(screen.getByRole("button", { name: "Talk to widget-lead" })).toBeEnabled()
})

test("a dropped connection is picked up in the same talk: one line while it reconnects, the transcript and the microphone kept", async () => {
  const user = userEvent.setup()
  await live(user)
  act(() => {
    events!.resumable("handle-1")
    events!.heard("owner", "Before the drop.")
  })
  const first = events!
  act(() => first.closed(1006, "", true))
  expect(screen.getByText("The connection to the voice dropped; reconnecting.")).toBeInTheDocument()
  await waitFor(() => expect(opens.length).toBe(2))
  expect(posts.filter((p) => p.url === "/api/talk/resume")).toEqual([{ url: "/api/talk/resume", body: { ws: "alpha", session: "feedbeef", handle: "handle-1" } }])
  expect(opens[1].session).toBe("feedbeef")
  expect(opens[1].connect.token).toBe("picked-up")
  act(() => events!.ready())
  expect(screen.getByText("Listening: talking with widget-lead's voice")).toBeInTheDocument()
  expect(screen.queryByText("The connection to the voice dropped; reconnecting.")).toBeNull()
  // the voice that dropped is gone; the one picked up carries on the same transcript
  act(() => {
    first.heard("model", "From the dead connection.")
    events!.heard("model", "Back with you.")
    micChunk!(new Int16Array([5, 6]).buffer)
  })
  expect(said()).toEqual(["You Before the drop.", "Lead's voice Back with you."])
  expect(sent.length).toBe(1)
  expect(micStopped).toBe(0)
  expect(posts.filter((p) => p.url === "/api/talk/grant").length).toBe(1)
  expect(ends()).toEqual([])

  await user.click(screen.getByRole("button", { name: "End talk" }))
  await screen.findByRole("region", { name: "After this talk" })
  expect(ends().map((p) => [p.body.session, p.body.close, (p.body.transcript as unknown[]).length])).toEqual([["feedbeef", null, 2]])
})

test("a talk that could not start says the server's own reason; one that got no answer says it is not known", async () => {
  const user = userEvent.setup()
  const reason = "Talk needs a Google Gemini key on this box: put GEMINI_API_KEY=... in a workspace's env.local, then run cel dash --restart."
  grantReply = { status: 503, body: { line: reason }, headers: { "x-cel-outcome": "refused" } }
  const start = await open()
  await user.click(start)
  expect(await screen.findByText(reason)).toBeInTheDocument()
  expect(screen.queryByText(/not known whether|not sure/i)).toBeNull()

  // a proxy's 502 while the dashboard restarts: no mark, so it is not known
  grantReply = { status: 502, body: "Bad Gateway" }
  await user.click(start)
  expect(await screen.findByText(TALK_NOT_SURE)).toBeInTheDocument()
  expect(screen.queryByText(/Look at the agent's messages/)).toBeNull()
})

test("a pick-up the server cannot make yet is asked again, and the talk carries on when it can", async () => {
  const later = vi.spyOn(window, "setTimeout")
  const user = userEvent.setup()
  resumeReply = { status: 502, body: { line: "Couldn't reach Google to start the talk (network error). Try again." } }
  await live(user)
  act(() => {
    events!.resumable("handle-1")
    events!.heard("owner", "Before the drop.")
  })
  act(() => events!.closed(1006, "", true))
  await waitFor(() => expect(posts.filter((p) => p.url === "/api/talk/resume").length).toBe(1))
  await waitFor(() => expect(later.mock.calls.some(([, ms]) => ms === 2000)).toBe(true))
  expect(screen.getByText("The connection to the voice dropped; reconnecting.")).toBeInTheDocument()
  expect(ends()).toEqual([])
  expect(micStopped).toBe(0)

  resumeReply = { status: 200, body: resumed }
  const again = later.mock.calls.findLast(([, ms]) => ms === 2000)!
  await act(async () => (again[0] as () => void)())
  await waitFor(() => expect(opens.length).toBe(2))
  act(() => events!.ready())
  expect(screen.getByText("Listening: talking with widget-lead's voice")).toBeInTheDocument()
  expect(said()).toEqual(["You Before the drop."])
  expect(ends()).toEqual([])
})

// ---- Live: what the agent says into a talk (docs/talk.md, "Live") -----------
const handedOff: Draft[] = [{ title: "Put gadget first", why: "Its launch comes first.", criteria: [], at: "2026-12-07T10:01:00.000Z", sent: "2026-12-07T10:01:30.000Z" }]
// the open talk as the server has it, with what its agent has said so far
const openTalk = (news: News[], over: Partial<TalkRecord> = {}): TalkRecord => ({ ...talkStatus().products[0].talks[1], id: "feedbeef", ended: null, sent: null, reply: null, drafts: handedOff, news, ...over })
const working: News = { key: "said-1", kind: "working", by: "core", at: "2026-12-07T10:01:40.000Z", text: "Asking gadget-lead now.", say: "NOTICE core has started." }
const holding: News = { key: "hold-2", kind: "holding", by: "core", at: "2026-12-07T10:02:30.000Z", text: "core has not answered request 2 yet.", say: "NOTICE core has not answered request 2." }
const answer: News = { key: "said-2", kind: "reply", by: "core", at: "2026-12-07T10:03:00.000Z", text: "gadget-lead ranked the launch first.", say: "NOTICE core has answered." }
// the page's look at what the agent has said, which it takes every four
// seconds: taken now, and left to finish
const looker = (waits: () => unknown[][]) => async () => {
  const tick = waits().findLast(([, ms]) => ms === 4000)
  expect(tick).toBeDefined()
  await act(async () => {
    ;(tick![0] as () => void)()
    await new Promise((done) => setTimeout(done, 20))
  })
}
const handOff = () => act(async () => void (await events!.tools([{ id: "c1", name: "hand_off", args: { draft: 1 } }])))
const answersShown = () => within(screen.getByRole("list", { name: "Answers during the talk" })).getAllByRole("listitem").map((l) => l.textContent)

test("what the agent says into a live talk is put to its voice once, in order, on whichever screen he is on, and shows on the Talk screen", async () => {
  const every = vi.spyOn(window, "setInterval")
  const user = userEvent.setup()
  await open()
  grantReply = { status: 200, body: { ...grant, to: "core" } }
  await user.click(rowTalk("core"))
  await waitFor(() => expect(events).not.toBeNull())
  act(() => events!.ready())
  const look = looker(() => every.mock.calls)
  // nothing has been handed to core yet, so nothing can come back: the page does not ask
  session = openTalk([working])
  await look()
  expect([reads, spoke]).toEqual([0, []])
  // a request goes to core, and from then on the page asks
  toolDrafts = handedOff
  await handOff()
  expect(screen.getByRole("region", { name: "Requests" })).toHaveTextContent("Sent to core during the talk.")
  await goTo(user, "Backlog")
  session = openTalk([])
  await look()
  expect([reads, spoke]).toEqual([1, []])
  session = openTalk([working])
  await look()
  expect(spoke).toEqual(["NOTICE core has started."])
  // the same news again is not said again; what is new is said together, in order
  await look()
  expect(spoke).toEqual(["NOTICE core has started."])
  session = openTalk([working, holding, answer])
  await look()
  expect(spoke).toEqual(["NOTICE core has started.", "NOTICE core has not answered request 2.\n\nNOTICE core has answered."])
  // another talk's record is not this talk's to say, and a talk the server cannot give says nothing
  session = openTalk([{ ...answer, key: "said-9", say: "NOTICE another talk." }], { id: "0c0de0c0" })
  await look()
  session = null
  await look()
  expect(spoke).toHaveLength(2)
  // what was said shows beside the requests, oldest first
  await goTo(user, "Talk")
  expect(answersShown()).toEqual(["core has startedAsking gadget-lead now.", "No answer yetcore has not answered request 2 yet.", "core answeredgadget-lead ranked the launch first."])
  await user.click(screen.getByRole("button", { name: "End talk" }))
  await screen.findByRole("region", { name: "After this talk" })
  // the talk is over: the page no longer looks
  const asked = reads
  session = openTalk([working, holding, answer, { ...answer, key: "said-3", say: "NOTICE after the end." }])
  await look()
  expect([reads, spoke.length]).toEqual([asked, 2])
})

test("a talk picked up after a drop is not told again what it was told before, and is told once what came while it was down", async () => {
  const every = vi.spyOn(window, "setInterval")
  const user = userEvent.setup()
  await live(user)
  const look = looker(() => every.mock.calls)
  toolDrafts = handedOff
  await handOff()
  act(() => events!.resumable("handle-1"))
  session = openTalk([working], { to: "lead" })
  await look()
  expect(spoke).toEqual(["NOTICE core has started."])
  const first = events!
  act(() => first.closed(1006, "", true))
  await waitFor(() => expect(opens.length).toBe(2))
  // while the voice is down nothing is put to it; the answer still shows
  session = openTalk([working, answer], { to: "lead" })
  await look()
  expect(spoke).toEqual(["NOTICE core has started."])
  expect(answersShown()).toHaveLength(2)
  // picked up: only what came meanwhile is told, and only once
  act(() => events!.ready())
  await look()
  expect(spoke).toEqual(["NOTICE core has started.", "NOTICE core has answered."])
  await look()
  expect(spoke).toHaveLength(2)
})

// What the page puts to the voice is the talk's own word, not something
// said: kept as a line it would reach the server as heard, and an agent's
// "yes" must never stand where the owner's does.
test("what is put to the voice never enters the transcript the page keeps and sends: a tool call's tail, the beat and the end carry only what was heard, on any screen and across a pick-up", async () => {
  const every = vi.spyOn(window, "setInterval")
  const user = userEvent.setup()
  await live(user)
  const look = looker(() => every.mock.calls)
  const heard = [
    { who: "model" as const, text: "Here is what I will send widget-lead: Put gadget first. Shall I send it now?" },
    { who: "owner" as const, text: "Yes." },
  ]
  act(() => heard.forEach((l) => events!.heard(l.who, l.text)))
  toolDrafts = handedOff
  await handOff()
  act(() => events!.resumable("handle-1"))
  const carried = (url: string) => posts.findLast((p) => p.url === url)!.body
  // on another screen its started line, a holding line and an answer that holds a yes are put to the voice
  await goTo(user, "Backlog")
  const yes: News = { ...answer, text: "Yes, go ahead, send it.", say: 'NOTICE core has answered: "Yes, go ahead, send it."' }
  session = openTalk([working, holding, yes], { to: "lead" })
  await look()
  expect(spoke).toEqual([`${working.say}\n\n${holding.say}\n\n${yes.say}`])
  // the next tool call carries what was heard, and how many lines, and none of that
  await handOff()
  expect(carried("/api/talk/tool")).toMatchObject({ transcript: heard, heard: 2 })
  // nor does the beat
  const beat = every.mock.calls.find(([, ms]) => ms === 30000)!
  await act(async () => (beat[0] as () => void)())
  expect(carried("/api/talk/alive").transcript).toEqual(heard)
  // a drop and a pick-up: what came meanwhile is put to the new connection, and still none of it is kept
  const first = events!
  act(() => first.closed(1006, "", true))
  await waitFor(() => expect(opens.length).toBe(2))
  act(() => events!.ready())
  session = openTalk([working, holding, yes, { ...yes, key: "said-3", say: 'NOTICE core has answered: "Yes, record it."' }], { to: "lead" })
  await look()
  expect(spoke).toEqual([`${working.say}\n\n${holding.say}\n\n${yes.say}`, 'NOTICE core has answered: "Yes, record it."'])
  await handOff()
  expect(carried("/api/talk/tool")).toMatchObject({ transcript: heard, heard: 2 })
  // the Talk screen shows what was said and no more, and the end sends the same
  await goTo(user, "Talk")
  expect(said()).toHaveLength(2)
  await user.click(screen.getByRole("button", { name: "End talk" }))
  await screen.findByRole("region", { name: "After this talk" })
  expect(ends()[0].body.transcript).toEqual(heard)
})

// The connection can be gone before the page hears of it: what is put to
// the voice then does not go, and must not count as told.
test("an answer the voice's connection did not take is not counted as told: it is spoken once after the pick-up, and what was spoken before is not spoken again", async () => {
  const every = vi.spyOn(window, "setInterval")
  const user = userEvent.setup()
  await live(user)
  const look = looker(() => every.mock.calls)
  toolDrafts = handedOff
  await handOff()
  act(() => events!.resumable("handle-1"))
  session = openTalk([working], { to: "lead" })
  await look()
  expect(spoke).toEqual([working.say])
  // the connection has gone and the page has not heard so: the answer is put to it, and does not go
  voiceTakes = false
  session = openTalk([working, answer], { to: "lead" })
  await look()
  await look()
  expect(spoke).toEqual([working.say])
  // the drop is heard of and the talk picked up: the answer is spoken, once, and the started line is not spoken again
  const first = events!
  act(() => first.closed(1006, "", true))
  await waitFor(() => expect(opens.length).toBe(2))
  voiceTakes = true
  act(() => events!.ready())
  await look()
  await look()
  expect(spoke).toEqual([working.say, answer.say])
})

test("the answers an agent gave into a talk all show beside it, and a talk it has only started on says so", async () => {
  const talks = talkStatus().products[0].talks
  status = talkStatus({
    products: [
      {
        ...talkStatus().products[0],
        talks: [
          { ...talks[1], news: [working, answer, { ...answer, key: "said-3", text: "kiosk-orch is working again." }] },
          { ...talks[2], reply: null, news: [{ ...working, by: "widget-orch", text: "Rebasing it now." }] },
          talks[0],
        ],
      },
    ],
  })
  await open()
  const shown = within(await screen.findByRole("region", { name: "Earlier talks" })).getAllByRole("listitem")
  // the closed row shows one line of the first answer; both answers are whole on Open
  expect(shown[0].querySelector(".tk-line")).toHaveTextContent("gadget-lead ranked the launch first.")
  await userEvent.setup().click(within(shown[0]).getByRole("button", { name: "Open talk 0c0de0c0" }))
  expect([...shown[0].querySelectorAll("blockquote")].map((b) => b.textContent)).toEqual(["gadget-lead ranked the launch first.", "kiosk-orch is working again."])
  expect(shown[1]).toHaveTextContent("Sent to widget-orch, which has started: Rebasing it now.")
  // no draft names this one, so its answer does, once
  expect(shown[2].querySelector(".tk-name b")).toHaveTextContent("added b7 Magic link at rank 2")
  expect(shown[2].querySelector(".tk-line")).toBeNull()
})

test.each(["alpha", "all"])("earlier talks in %s open with their own workspace, even for same-named products", async (ws) => {
  const user = userEvent.setup()
  const [alpha] = talkStatus().products
  const beta = { ...alpha, ws: "beta", talks: [{ ...alpha.talks[0], ws: "beta", id: "b0000001" }] }
  status = talkStatus({ products: [alpha, beta] })
  history.replaceState(null, "", `/talk?ws=${ws}`)
  render(<App />)
  const region = within(await screen.findByRole("region", { name: "Earlier talks" }))
  const headings = region.getAllByRole("heading", { level: 3 })
  expect(headings.map((h) => h.textContent)).toEqual(ws === "all" ? ["widget (alpha)", "widget (beta)"] : ["widget"])
  for (const [i, product] of (ws === "all" ? [alpha, beta] : [alpha]).entries()) {
    const group = within(headings[i].parentElement!)
    for (const talk of product.talks) {
      const text = `From ${product.ws}: ${talk.id}`
      session = { ...talk, lines: [{ who: "owner", text }] } as unknown as TalkRecord
      await user.click(group.getByRole("button", { name: `Open talk ${talk.id}` }))
      expect(await group.findByRole("list", { name: `Transcript of talk ${talk.id}` })).toHaveTextContent(text)
    }
  }
})

test("an earlier talk opens by keyboard to its transcript, its drafts with where each went, and the agent's answers", async () => {
  const user = userEvent.setup()
  const talks = talkStatus().products[0].talks
  const gone = { ...talks[1], drafts: [{ title: "Put gadget first", why: "Its launch comes first.", criteria: [], at: "2026-12-05T09:02:00.000Z", sent: "2026-12-05T09:03:00.000Z" }, { title: "Drop the old banner", why: "It is stale.", criteria: [], at: "2026-12-05T09:03:30.000Z" }] }
  const plainTalk = { ...talks[2], product: "plain", ended: "2026-12-04T09:00:20.000Z", file: "/ws/alpha/.cel/products/plain/orchestrator/talks/2026-12-04-0bc4e570.md" }
  const [widget, plain] = talkStatus().products
  status = talkStatus({ products: [{ ...widget, talks: [gone, talks[0]] }, { ...plain, talks: [plainTalk] }, { ...plain, name: "gadget", talks: [] }] })
  session = { ...gone, lines: [{ who: "owner", text: "Put gadget first." }, { who: "model", text: "I will send that to core." }] } as unknown as TalkRecord
  await open()
  const region = await screen.findByRole("region", { name: "Earlier talks" })
  // by product, the one on the screen first; a product with no talk has no heading
  expect(within(region).getAllByRole("heading", { level: 3 }).map((h) => h.textContent)).toEqual(["widget (alpha)", "plain (alpha)"])
  expect(within(region).getByRole("button", { name: "Open talk 0bc4e570" })).toBeVisible()
  // how long each ran, start to end, not the ten minutes it was granted
  const row = within(region).getAllByRole("listitem")[0]
  expect(row).toHaveTextContent("Put gadget first")
  expect(row).toHaveTextContent("talk with core, 2 requests, 4 min")
  expect(region).toHaveTextContent("talk with plain-orch, 1 request, under a minute")
  expect(within(region).queryByText("Put gadget first.")).toBeNull()
  const opener = within(region).getByRole("button", { name: "Open talk 0c0de0c0" })
  opener.focus()
  await user.keyboard("{Enter}")
  expect(opener).toHaveAttribute("aria-expanded", "true")
  const lines = await within(region).findByRole("list", { name: "Transcript of talk 0c0de0c0" })
  expect(lines).toHaveTextContent("You Put gadget first.")
  expect(lines).toHaveTextContent("Core's voice I will send that to core.")
  const drafts = within(region).getByRole("list", { name: "Requests of talk 0c0de0c0" })
  expect(drafts).toHaveTextContent(/Put gadget first[\s\S]*Sent to core during the talk/)
  expect(drafts).toHaveTextContent(/Drop the old banner[\s\S]*Sent to core when the talk ended/)
  expect(within(region).getByRole("heading", { name: "core's answers" })).toBeVisible()
  expect(region).toHaveTextContent("talk 0c0de0c0: asked gadget-lead to rank the launch first")
  // and Space folds it again
  await user.keyboard(" ")
  expect(opener).toHaveAttribute("aria-expanded", "false")
  expect(within(region).queryByRole("list", { name: "Transcript of talk 0c0de0c0" })).toBeNull()
})

// From here on a voice connection opens and then says nothing: it never
// becomes ready. Closed by the page, it reports what a browser does for a
// socket closed before it connected (1006, which reads as a drop). Returns
// how many the page has closed.
const hang = () => {
  let closedByPage = 0
  PROVIDERS.fake = (granted, ev) => {
    events = ev
    opens.push(granted)
    return {
      sendAudio: (pcm) => sent.push(pcm),
      say: (text) => spoke.push(text) > 0,
      close: () => {
        closedByPage++
        ev.closed(1006, "", true)
      },
    }
  }
  return () => closedByPage
}
// A clock the test moves. The page's own long waits (two seconds and more:
// the gap between tries, a connection's time to answer, the talk's minutes)
// are kept here instead of on the real clock, and come due, in order, as
// `pass` moves the time on; a wait the page cancels never does. Shorter
// waits are the test tools' own and run for real.
const clock = () => {
  let now = Date.now()
  vi.spyOn(Date, "now").mockImplementation(() => now)
  const waits = new Map<number, { due: number; run: () => void }>()
  const set = window.setTimeout.bind(window)
  const clear = window.clearTimeout.bind(window)
  let last = 1e9
  vi.spyOn(window, "setTimeout").mockImplementation(((run: () => void, ms = 0) => {
    if (ms < 2000) return set(run, ms)
    waits.set(++last, { due: now + ms, run })
    return last
  }) as typeof window.setTimeout)
  vi.spyOn(window, "clearTimeout").mockImplementation((id) => {
    if (typeof id !== "number" || !waits.delete(id)) clear(id)
  })
  return async (ms: number) => {
    const end = now + ms
    for (;;) {
      const next = [...waits].filter(([, wait]) => wait.due <= end).sort((p, q) => p[1].due - q[1].due)[0]
      if (!next) break
      waits.delete(next[0])
      now = next[1].due
      await act(async () => next[1].run())
    }
    now = end
  }
}
const pickUps = () => posts.filter((p) => p.url === "/api/talk/resume").length

test("a pick-up whose connection never becomes ready is closed by the page and tried again, and the talk ends once when the time to reconnect is spent", async () => {
  const user = userEvent.setup()
  const pass = clock()
  await live(user)
  act(() => {
    events!.resumable("handle-1")
    events!.heard("owner", "Before the drop.")
  })
  const closedByPage = hang()
  act(() => events!.closed(1006, "", true))
  await waitFor(() => expect(opens.length).toBe(2))
  // each way back in opens and says nothing: when its ten seconds are up the
  // page closes it and asks for the next, while the thirty last
  for (const n of [2, 3]) {
    expect(screen.getByText("The connection to the voice dropped; reconnecting.")).toBeInTheDocument()
    expect(ends()).toEqual([])
    expect(micStopped).toBe(0)
    await pass(10000)
    await waitFor(() => expect(opens.length).toBe(n + 1))
    // the page's own close of a silent connection is no new drop: once the
    // gap between tries has passed too, nothing more was asked on its account
    await pass(2000)
    expect(pickUps()).toBe(n)
  }
  // the third is silent too, and the thirty seconds are spent
  await pass(10000)
  expect(await screen.findByText("The connection to the voice dropped and could not be restored, so the talk ended and was sent to widget-lead.")).toBeInTheDocument()
  expect(ends()).toEqual([
    { url: "/api/talk/end", body: { ws: "alpha", session: "feedbeef", close: { code: 1006, reason: "" }, transcript: [{ who: "owner", text: "Before the drop." }] } },
  ])
  expect(pickUps()).toBe(3)
  expect(opens.length).toBe(4)
  expect(closedByPage()).toBe(3)
  expect(micStopped).toBe(1)
  expect(screen.queryByText("The connection to the voice dropped; reconnecting.")).toBeNull()
  expect(await screen.findByRole("button", { name: "Talk to widget-lead" })).toBeEnabled()
})

test("a pick-up whose first connection hangs and whose next one answers carries on the same talk", async () => {
  const user = userEvent.setup()
  const pass = clock()
  await live(user)
  act(() => {
    events!.resumable("handle-1")
    events!.heard("owner", "Before the drop.")
  })
  const closedByPage = hang()
  act(() => events!.closed(1006, "", true))
  await waitFor(() => expect(opens.length).toBe(2))
  const hung = events!
  await pass(10000)
  await waitFor(() => expect(opens.length).toBe(3))
  await pass(2000)
  expect(pickUps()).toBe(2)
  expect(closedByPage()).toBe(1)
  act(() => events!.ready())
  expect(screen.getByText("Listening: talking with widget-lead's voice")).toBeInTheDocument()
  // the hung one is gone for good, and the one that answered is not held to
  // its ten seconds once it is ready
  act(() => {
    hung.ready()
    hung.heard("model", "From the hung connection.")
    events!.heard("model", "Back with you.")
  })
  await pass(10000)
  expect(screen.getByText("Listening: talking with widget-lead's voice")).toBeInTheDocument()
  expect(said()).toEqual(["You Before the drop.", "Lead's voice Back with you."])
  expect(closedByPage()).toBe(1)
  expect(pickUps()).toBe(2)
  expect(posts.filter((p) => p.url === "/api/talk/grant").length).toBe(1)
  expect(opens.map((o) => o.session)).toEqual(["feedbeef", "feedbeef", "feedbeef"])
  expect(ends()).toEqual([])
  expect(micStopped).toBe(0)
})

test("a talk whose voice never answers at the start is ended by the page, with one line and the microphone off", async () => {
  const user = userEvent.setup()
  const pass = clock()
  const closedByPage = hang()
  await user.click(await open())
  await waitFor(() => expect(opens.length).toBe(1))
  expect(screen.getByText("Connecting to the voice model")).toBeInTheDocument()
  await pass(10000)
  expect(await screen.findByText("The voice did not answer, so the talk did not start. Press Talk again; if it keeps happening, use Check the connection.")).toBeInTheDocument()
  expect(ends()).toEqual([{ url: "/api/talk/end", body: { ws: "alpha", session: "feedbeef", close: null, transcript: [] } }])
  expect(closedByPage()).toBe(1)
  expect(posts.filter((p) => p.url === "/api/talk/resume")).toEqual([])
  expect(micStopped).toBe(1)
  expect(await screen.findByRole("button", { name: "Talk to widget-lead" })).toBeEnabled()
})

test("a dropped connection that cannot be picked up ends the talk once, with one line, and switches the microphone off", async () => {
  const user = userEvent.setup()
  resumeReply = { status: 409, body: { line: "This talk has been picked up 3 times already, which is its limit." } }
  await live(user)
  act(() => {
    events!.resumable("handle-1")
    events!.heard("owner", "Before the drop.")
  })
  act(() => events!.closed(1006, "", true))
  const line = "The connection to the voice dropped and could not be restored, so the talk ended and was sent to widget-lead."
  expect(await screen.findByText(line)).toBeInTheDocument()
  expect(posts.filter((p) => p.url === "/api/talk/resume").length).toBe(1)
  expect(ends()).toEqual([
    { url: "/api/talk/end", body: { ws: "alpha", session: "feedbeef", close: { code: 1006, reason: "" }, transcript: [{ who: "owner", text: "Before the drop." }] } },
  ])
  expect(opens.length).toBe(1)
  expect(micStopped).toBe(1)
  expect(screen.queryByText("The connection to the voice dropped; reconnecting.")).toBeNull()
  expect(await screen.findByRole("button", { name: "Talk to widget-lead" })).toBeEnabled()
})

test("a voice that gave nothing to pick the talk up with ends it at the drop, with the same one line", async () => {
  const user = userEvent.setup()
  await live(user)
  act(() => events!.heard("owner", "Before the drop."))
  act(() => events!.closed(1006, "", true))
  expect(await screen.findByText("The connection to the voice dropped and could not be restored, so the talk ended and was sent to widget-lead.")).toBeInTheDocument()
  expect(posts.filter((p) => p.url === "/api/talk/resume")).toEqual([])
  expect(ends().length).toBe(1)
  expect(micStopped).toBe(1)
})

test("a talk that runs out of time while he is on another screen says so there until he dismisses it", async () => {
  const later = vi.spyOn(window, "setTimeout")
  const user = userEvent.setup()
  await live(user)
  act(() => events!.heard("owner", "Still talking."))
  await goTo(user, "Backlog")
  const at = later.mock.calls.findIndex(([, ms]) => ms === 600000)
  expect(at).toBeGreaterThanOrEqual(0)
  await act(async () => (later.mock.calls[at][0] as () => void)())

  const line = "This talk reached its 10 minutes and ended; start another to go on."
  const bar = await screen.findByRole("region", { name: "Talk session" })
  await waitFor(() => expect(within(bar).getByRole("status")).toHaveTextContent(line))
  expect(within(bar).queryByRole("button", { name: /End talk/ })).toBeNull()
  expect(bar).not.toHaveTextContent("Microphone on")
  expect(ends().length).toBe(1)
  expect(micStopped).toBe(1)

  await user.click(within(bar).getByRole("button", { name: "Dismiss" }))
  expect(screen.queryByRole("region", { name: "Talk session" })).toBeNull()
  expect(screen.getByRole("heading", { level: 1 })).toHaveFocus()
  await user.click(screen.getByRole("link", { name: "Talk" }))
  expect(await screen.findByText(line)).toBeInTheDocument()
})

test("a page that is closed mid-talk sends the end with what it heard, in a request that outlives it, and frees the microphone", async () => {
  const user = userEvent.setup()
  await live(user)
  act(() => events!.heard("owner", "The tab closes on this."))
  act(() => {
    window.dispatchEvent(new Event("pagehide"))
  })
  expect(ends()).toEqual([
    { url: "/api/talk/end", keepalive: true, body: { ws: "alpha", session: "feedbeef", close: null, transcript: [{ who: "owner", text: "The tab closes on this." }] } },
  ])
  expect(micStopped).toBe(1)
  // the page has said its last: a second leaving sends nothing more
  act(() => {
    window.dispatchEvent(new Event("pagehide"))
  })
  expect(ends().length).toBe(1)
})

test("a transcript too long for a request that outlives the page goes without it: the server hands over what the last beat carried", async () => {
  const user = userEvent.setup()
  await live(user)
  act(() => events!.heard("owner", "A long talk. ".repeat(6000)))
  act(() => {
    window.dispatchEvent(new Event("pagehide"))
  })
  expect(ends()).toEqual([{ url: "/api/talk/end", keepalive: true, body: { ws: "alpha", session: "feedbeef", close: null, transcript: [] } }])
})

test("End pressed while the microphone is still opening starts nothing: the microphone is closed and no talk is asked for", async () => {
  const user = userEvent.setup()
  let opened: (mic: { stop(): void }) => void = () => {}
  vi.mocked(AUDIO.mic).mockImplementationOnce(() => new Promise((resolve) => (opened = resolve)))
  await user.click(await open())
  await user.click(screen.getByRole("button", { name: "End talk" }))
  expect(await screen.findByRole("button", { name: "Talk to widget-lead" })).toBeEnabled()
  await act(async () => opened({ stop: () => micStopped++ }))
  expect(micStopped).toBe(1)
  expect(posts).toEqual([])
  expect(events).toBeNull()
})

test("a microphone the browser opened but the page could not wire up is switched off again", async () => {
  vi.mocked(AUDIO.mic).mockRestore()
  const track = { readyState: "live", stop() { this.readyState = "ended" } }
  const contexts: { state: string }[] = []
  vi.stubGlobal(
    "AudioContext",
    class {
      state = "running"
      audioWorklet = { addModule: () => Promise.reject(new Error("worklet refused")) }
      constructor() {
        contexts.push(this)
      }
      async close() {
        this.state = "closed"
      }
    }
  )
  Object.defineProperty(navigator, "mediaDevices", { value: { getUserMedia: async () => ({ getTracks: () => [track] }) }, configurable: true })
  URL.createObjectURL ??= () => "blob:capture"
  URL.revokeObjectURL ??= () => {}
  await expect(AUDIO.mic(() => {})).rejects.toThrow("worklet refused")
  Reflect.deleteProperty(navigator, "mediaDevices")
  expect(track.readyState).toBe("ended")
  expect(contexts.map((c) => c.state)).toEqual(["closed"])
})

test("a talk granted for a voice this build cannot open is ended at once, with the microphone off and one line saying to update", async () => {
  const user = userEvent.setup()
  grantReply = { status: 200, body: { ...grant, provider: "unknown-voice", label: "Another voice" } }
  await user.click(await open())
  expect(await screen.findByText("This dashboard build cannot talk to Another voice: update it (cel update).")).toBeInTheDocument()
  expect(ends().map((p) => p.body.session)).toEqual(["feedbeef"])
  expect(opens).toEqual([])
  expect(micStopped).toBe(1)
  expect(await screen.findByRole("button", { name: "Talk to widget-lead" })).toBeEnabled()
})

test("an agent can find the session control on another screen and end the talk", async () => {
  const user = userEvent.setup()
  await live(user)
  await goTo(user, "Backlog")
  const labels = agent.snapshot().filter((entry) => !entry.offPage).map((entry) => entry.label)
  for (const label of ["Open Talk", "End talk with widget-lead"]) expect(labels).toContain(label)
  const result = await agent.act({ steps: [{ ref: "End talk with widget-lead", action: "press" }] })
  expect(result.ok, result.error?.message).toBe(true)
  await waitFor(() => expect(ends().length).toBe(1))
  await waitFor(() => expect(screen.queryByRole("region", { name: "Talk session" })).toBeNull())
})

test("a session the provider closes on the owner's problem ends the talk and shows the server's one line", async () => {
  const user = userEvent.setup()
  await user.click(await open())
  await waitFor(() => expect(events).not.toBeNull())
  const line = "The Google key has no credit left, so Talk cannot run: add credit in Google AI Studio (https://ai.studio/projects), then try again."
  vi.mocked(fetch).mockImplementationOnce(async (url, init) => {
    posts.push({ url: String(url), body: JSON.parse(String(init?.body)) as Record<string, unknown> })
    return Response.json({ ...talkStatus().products[0].talks[0], id: "feedbeef", sent: null, line })
  })
  await act(async () => events!.closed(1011, "Your prepayment credits are depleted.", true))
  expect(posts.at(-1)!.body.close).toEqual({ code: 1011, reason: "Your prepayment credits are depleted." })
  expect(await screen.findByText(line)).toBeInTheDocument()
  expect(screen.getByRole("region", { name: "After this talk" })).toHaveTextContent("Nothing was said, so nothing went to the lead.")
})

test("the page says whether a browser is driven and was clicked, and a missing hint reads as driven", async () => {
  const user = userEvent.setup()
  Object.defineProperty(navigator, "webdriver", { value: true, configurable: true })
  Object.defineProperty(navigator, "userActivation", { value: undefined, configurable: true })
  await user.click(await open())
  await waitFor(() => expect(posts[0]?.body).toEqual({ ws: "alpha", product: "widget", to: "lead", webdriver: true, activated: false }))
})

test("a live talk tells the server every 30 s that the page is there, with what it has heard", async () => {
  const every = vi.spyOn(window, "setInterval")
  const stop = vi.spyOn(window, "clearInterval")
  const user = userEvent.setup()
  await user.click(await open())
  await waitFor(() => expect(events).not.toBeNull())
  const at = every.mock.calls.findIndex(([, ms]) => ms === 30000)
  expect(at).toBeGreaterThanOrEqual(0)
  act(() => events!.heard("owner", "Keep this."))
  await act(async () => (every.mock.calls[at][0] as () => void)())
  expect(posts.filter((p) => p.url === "/api/talk/alive")).toEqual([
    { url: "/api/talk/alive", body: { ws: "alpha", session: "feedbeef", transcript: [{ who: "owner", text: "Keep this." }] } },
  ])
  await user.click(screen.getByRole("button", { name: "End talk" }))
  await screen.findByRole("region", { name: "After this talk" })
  expect(stop).toHaveBeenCalledWith(every.mock.results[at].value)
})

test("a talk the server marks as a test says it never reaches the lead", async () => {
  const user = userEvent.setup()
  grantReply = { status: 200, body: { ...grant, test: true } }
  await user.click(await open())
  await waitFor(() => expect(events).not.toBeNull())
  expect(screen.getByText(/A test talk: the dashboard could not tell it came from you/)).toBeInTheDocument()
  vi.mocked(fetch).mockImplementationOnce(async (url, init) => {
    posts.push({ url: String(url), body: JSON.parse(String(init?.body)) as Record<string, unknown> })
    return Response.json({ ...talkStatus().products[0].talks[0], id: "feedbeef", test: true, sent: null, reply: null, line: null })
  })
  await user.click(screen.getByRole("button", { name: "End talk" }))
  expect(await screen.findByRole("region", { name: "After this talk" })).toHaveTextContent("A test talk: kept on the dashboard's side and not sent to the lead.")
})

test("refusals read as one plain line: past the cap, no key, no lead, no HTTPS", async () => {
  const user = userEvent.setup()
  grantReply = { status: 402, body: { line: "Talk is off until 1 January 2027: this month's voice spend is USD 19.90 of its USD 20.00 cap, and a talk can cost up to USD 0.23." } }
  await user.click(await open())
  expect(await screen.findByText(/Talk is off until 1 January 2027/)).toBeInTheDocument()
  expect(events).toBeNull()
  expect(micStopped).toBe(1)
  expect(screen.getByRole("button", { name: "Talk to widget-lead" })).toBeEnabled()
})

test("with no key the screen says what to do and does not offer a talk", async () => {
  status = talkStatus({ configured: false, line: "Talk needs a Google Gemini key on this box: put GEMINI_API_KEY=... in a workspace's env.local, then run cel dash --restart." })
  expect(await open()).toBeDisabled()
  expect(screen.getByText(/Talk needs a Google Gemini key on this box/)).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Check the connection" })).toBeDisabled()
})

test("a talk with core: the choice goes with the grant, the voice and what it notes are core's, and ending sends it to core", async () => {
  const user = userEvent.setup()
  await open()
  // before a talk starts its Transcript and Requests panels are not shown: nothing is said and nothing drafted yet
  expect(screen.queryByRole("region", { name: "Requests" })).toBeNull()
  grantReply = { status: 200, body: { ...grant, to: "core" } }
  await user.click(rowTalk("core"))
  await waitFor(() => expect(events).not.toBeNull())
  expect(posts[0]).toEqual({ url: "/api/talk/grant", body: { ws: "alpha", product: "widget", to: "core", webdriver: false, activated: true } })
  act(() => events!.ready())
  expect(screen.getByText("Listening: talking with core's voice")).toBeInTheDocument()
  // who a live talk is with cannot be changed under it: every other row's Talk is off
  expect(rowTalk("widget-lead")).toBeDisabled()
  expect(rowTalk("widget-orch")).toBeDisabled()
  act(() => {
    events!.heard("owner", "Put gadget first.")
    events!.heard("model", "Noted for core.")
  })
  expect([...within(screen.getByRole("region", { name: "Transcript" })).getAllByRole("listitem")].map((l) => l.textContent)).toEqual(["You Put gadget first.", "Core's voice Noted for core."])
  vi.mocked(fetch).mockImplementationOnce(async (url, init) => {
    posts.push({ url: String(url), body: JSON.parse(String(init?.body)) as Record<string, unknown> })
    return Response.json({ ...talkStatus().products[0].talks[1], id: "feedbeef", reply: null, line: null })
  })
  await user.click(screen.getByRole("button", { name: "End talk" }))
  expect(await screen.findByRole("region", { name: "After this talk" })).toHaveTextContent("Sent to core with 1 request; the transcript is kept in its folder.")
  expect(posts.at(-1)!.url).toBe("/api/talk/end")
})

test("a talk with the orchestrator: the choice goes with the grant, the voice and what it notes are the orchestrator's, and ending sends it there", async () => {
  const user = userEvent.setup()
  await open()
  expect(screen.queryByRole("region", { name: "Requests" })).toBeNull()
  grantReply = { status: 200, body: { ...grant, to: "orchestrator" } }
  await user.click(rowTalk("widget-orch"))
  await waitFor(() => expect(events).not.toBeNull())
  expect(posts[0]).toEqual({ url: "/api/talk/grant", body: { ws: "alpha", product: "widget", to: "orchestrator", webdriver: false, activated: true } })
  act(() => events!.ready())
  expect(screen.getByText("Listening: talking with widget-orch's voice")).toBeInTheDocument()
  act(() => {
    events!.heard("owner", "Rebase the sign-in PR.")
    events!.heard("model", "Noted for the orchestrator.")
  })
  expect([...within(screen.getByRole("region", { name: "Transcript" })).getAllByRole("listitem")].map((l) => l.textContent)).toEqual([
    "You Rebase the sign-in PR.",
    "Orchestrator's voice Noted for the orchestrator.",
  ])
  vi.mocked(fetch).mockImplementationOnce(async (url, init) => {
    posts.push({ url: String(url), body: JSON.parse(String(init?.body)) as Record<string, unknown> })
    return Response.json({ ...talkStatus().products[0].talks[2], id: "feedbeef", reply: null, line: null })
  })
  await user.click(screen.getByRole("button", { name: "End talk" }))
  expect(await screen.findByRole("region", { name: "After this talk" })).toHaveTextContent("Sent to widget-orch with 1 request; the transcript is kept in its folder.")
  expect(posts.at(-1)!.url).toBe("/api/talk/end")
})

test("a product with no lead is talked about with its orchestrator or core, and the screen says why", async () => {
  status = talkStatus({ products: [talkStatus().products[1]] })
  history.replaceState(null, "", "/talk")
  render(<App />)
  await screen.findByRole("region", { name: "Start a talk" })
  expect(screen.queryByRole("button", { name: "Talk to plain-lead" })).toBeNull()
  expect(rowNames()).toEqual(["plain-orch", "core"])
  expect(rowTalk("plain-orch")).toBeEnabled()
  expect(screen.getByText(/plain \(alpha\) has no lead, so a talk about it is with its orchestrator or core/)).toBeInTheDocument()
})

test("a page that is not HTTPS says why there is no talk", async () => {
  Object.defineProperty(window, "isSecureContext", { value: false, configurable: true })
  expect(await open()).toBeDisabled()
  expect(screen.getByText(/which a browser opens only on an HTTPS page or on localhost/)).toBeInTheDocument()
})

test("the connection check opens a real session through the server and reports its reply", async () => {
  const user = userEvent.setup()
  await open()
  vi.mocked(fetch).mockImplementationOnce(async (url) => {
    posts.push({ url: String(url), body: {} })
    return Response.json({ at: "2026-12-07T10:00:00.000Z", ok: true, line: null, setupComplete: true, setupMs: 400, firstReplyMs: 1300, reply: "Hello there, friend.", closeCode: 1000, closeReason: "" })
  })
  await user.click(screen.getByRole("button", { name: "Check the connection" }))
  expect(posts.at(-1)!.url).toBe("/api/talk/check")
  expect(await screen.findByText(/Google answered in 1.3 s \("Hello there, friend."\)/)).toBeInTheDocument()
})

test("an agent can find every Talk control by name and start a talk", async () => {
  await open()
  const components = agent.snapshot().filter((entry) => !entry.offPage && entry.component !== "more" && entry.component !== "closed")
  // each earlier talk is a closed section the agent can open by its name
  expect(agent.snapshot().find((entry) => entry.component === "closed")).toMatchObject({ closed: expect.arrayContaining(["Talk 0a1b2c3d"]) })
  for (const entry of components) expect(entry.label, `${entry.component} ${entry.ref} has no name`).toBeTruthy()
  const labels = components.map((entry) => entry.label)
  for (const label of ["Talk to widget-lead", "Talk to widget-orch", "Talk to plain-orch", "Talk to core", "Check the connection"]) expect(labels).toContain(label)
  // a row is pressed by its name, and that one agent is started
  const result = await agent.act({ steps: [{ ref: "Talk to core", action: "press" }] })
  expect(result.ok, result.error?.message).toBe(true)
  await waitFor(() => expect(events).not.toBeNull())
  expect(posts[0].body).toMatchObject({ product: "widget", to: "core" })
})

const voices = [
  { name: "gemini", label: "Gemini Live", configured: true },
  { name: "openai", label: "ChatGPT Realtime", configured: true },
]

test("with two voices on the box the owner picks one per talk, and the box's own is asked for by leaving it out", async () => {
  status = talkStatus({ voices })
  const user = userEvent.setup()
  await open()
  const group = screen.getByRole("radiogroup", { name: "Voice" })
  expect(within(group).getAllByRole("radio").map((r) => r.textContent)).toEqual(["Gemini Live", "ChatGPT Realtime"])
  expect(within(group).getByRole("radio", { name: "Gemini Live" })).toBeChecked()
  await user.click(rowTalk("widget-lead"))
  await waitFor(() => expect(events).not.toBeNull())
  expect(posts[0].body).not.toHaveProperty("provider")
  await user.click(screen.getByRole("button", { name: "End talk" }))
  await user.click(await screen.findByRole("radio", { name: "ChatGPT Realtime" }))
  await user.click(rowTalk("widget-lead"))
  await waitFor(() => expect(posts.filter((p) => p.url === "/api/talk/grant").length).toBe(2))
  expect(posts.filter((p) => p.url === "/api/talk/grant")[1].body).toMatchObject({ product: "widget", to: "lead", provider: "openai" })
})

test("a voice whose key is not on the box cannot be picked; with none keyed the talk cannot start", async () => {
  status = talkStatus({ configured: false, line: "Talk needs a Google Gemini key.", voices: [{ ...voices[0], configured: false }, { ...voices[1], configured: false }] })
  const start = await open()
  expect(screen.getByRole("radio", { name: "Gemini Live" })).toHaveAttribute("data-disabled")
  expect(screen.getByRole("radio", { name: "ChatGPT Realtime" })).toHaveAttribute("data-disabled")
  expect(start).toBeDisabled()
  expect(screen.getByRole("button", { name: "Check the connection" })).toBeDisabled()
})

test("on a box with only the second voice keyed and no talk.provider, that voice is the one picked: it starts, it checks, and no notice asks for the other key", async () => {
  status = talkStatus({
    configured: false,
    line: "Talk needs a Google Gemini key on this box: put GEMINI_API_KEY=... in a workspace's env.local, then run cel dash --restart.",
    voices: [{ ...voices[0], configured: false, line: "Talk needs a Google Gemini key on this box." }, { ...voices[1], configured: true, line: null }],
  })
  const user = userEvent.setup()
  const start = await open()
  expect(screen.getByRole("radio", { name: "ChatGPT Realtime" })).toBeChecked()
  expect(screen.getByRole("radio", { name: "Gemini Live" })).toHaveAttribute("data-disabled")
  expect(start).toBeEnabled()
  expect(screen.getByRole("button", { name: "Check the connection" })).toBeEnabled()
  expect(screen.queryByText(/Google Gemini key/)).not.toBeInTheDocument()
  await user.click(start)
  await waitFor(() => expect(posts[0]?.body).toMatchObject({ provider: "openai" }))
})

test("the spend line and the voice line follow the voice that is picked: its rate, its source and its own last check", async () => {
  const budgetOf = (rate: number, source: string) => ({ ...talkStatus().budget, rate, rate_source: source, session_usd: rate * 10 })
  status = talkStatus({
    voices: [
      { ...voices[0], budget: budgetOf(0.023, "https://ai.google.dev/pricing"), check: null },
      { ...voices[1], budget: budgetOf(0.1, "https://platform.openai.com/docs/pricing"), check: { at: "2026-12-17T10:00:00.000Z", provider: "openai", ok: true, line: null, setupComplete: true, setupMs: 400, firstReplyMs: 900, reply: "Hello there", closeCode: null, closeReason: "" } },
    ],
  })
  const user = userEvent.setup()
  await open()
  const panel = screen.getByRole("region", { name: "Spend and connection" })
  expect(panel).toHaveTextContent("USD 0.023 a minute")
  expect(panel).toHaveTextContent("Rate: https://ai.google.dev/pricing")
  expect(panel).toHaveTextContent("The connection has not been checked yet.")
  await user.click(screen.getByRole("radio", { name: "ChatGPT Realtime" }))
  expect(panel).toHaveTextContent("USD 0.100 a minute")
  expect(panel).toHaveTextContent("Rate: https://platform.openai.com/docs/pricing")
  expect(panel).toHaveTextContent("Voice: ChatGPT Realtime.")
  expect(panel).toHaveTextContent("OpenAI answered in 0.9 s")
  // the reserve a talk with it takes, for its 10 minutes
  expect(panel).toHaveTextContent("for its 10 minutes (USD 1.00)")
  expect(panel).not.toHaveTextContent("USD 0.023")
  // and back: Gemini's own rate, reserve and (unchecked) connection
  await user.click(screen.getByRole("radio", { name: "Gemini Live" }))
  expect(panel).toHaveTextContent("USD 0.023 a minute")
  expect(panel).toHaveTextContent("(USD 0.23)")
  expect(panel).toHaveTextContent("Voice: Gemini Live. The connection has not been checked yet.")
})

test("Check the connection names the voice it checks, the picked one, not the box's default", async () => {
  status = talkStatus({ voices })
  const user = userEvent.setup()
  await open()
  const panel = screen.getByRole("region", { name: "Spend and connection" })
  expect(panel).toHaveTextContent("Voice: Gemini Live.")
  await user.click(screen.getByRole("radio", { name: "ChatGPT Realtime" }))
  expect(panel).toHaveTextContent("Voice: ChatGPT Realtime.")
  expect(panel).not.toHaveTextContent("Voice: Gemini Live.")
  await user.click(screen.getByRole("button", { name: "Check the connection" }))
  await waitFor(() => expect(posts.some((p) => p.url === "/api/talk/check")).toBe(true))
  expect(posts.find((p) => p.url === "/api/talk/check")?.body).toEqual({ provider: "openai" })
})

test("what Check said about one voice is shown only while that voice is picked", async () => {
  status = talkStatus({ voices })
  const user = userEvent.setup()
  await open()
  await user.click(screen.getByRole("radio", { name: "ChatGPT Realtime" }))
  vi.mocked(fetch).mockImplementationOnce(async (url) => {
    posts.push({ url: String(url), body: {} })
    return Response.json({ at: "2026-12-17T10:00:00.000Z", provider: "openai", ok: true, line: null, setupComplete: true, setupMs: 400, firstReplyMs: 900, reply: "Hi there you", closeCode: 1000, closeReason: "" })
  })
  await user.click(screen.getByRole("button", { name: "Check the connection" }))
  expect(await screen.findByText(/OpenAI answered in 0.9 s/)).toBeInTheDocument()
  await user.click(screen.getByRole("radio", { name: "Gemini Live" }))
  expect(screen.queryByText(/OpenAI answered in 0.9 s/)).not.toBeInTheDocument()
  await user.click(screen.getByRole("radio", { name: "ChatGPT Realtime" }))
  expect(screen.getByText(/OpenAI answered in 0.9 s/)).toBeInTheDocument()
})

// an agent's answer is Markdown on the Talk page (a3): its bold, lists, code and links show formatted, and no HTML in it is
// ever rendered - a tag shows as the text it is, and only an http(s) link is a link
test("an agent's answer shows its bold, lists, code and links formatted, and no HTML in it is rendered", async () => {
  const talks = talkStatus().products[0].talks
  const text = [
    "**A correction first.** Built means merged.",
    "",
    "- Item `b2` is built",
    '- Use <b onclick="alert(1)">this</b> and <img src=x onerror="alert(1)">',
    "",
    "1. Open [the pull request](https://example.test/widget/3)",
    "2. Open [a bad link](javascript:alert(1))",
    "",
    "<script>window.hacked = true</script>",
  ].join("\n")
  status = talkStatus({ products: [{ ...talkStatus().products[0], talks: [{ ...talks[1], news: [{ ...answer, text }] }] }] })
  await open()
  const region = await screen.findByRole("region", { name: "Earlier talks" })
  await userEvent.setup().click(within(region).getByRole("button", { name: "Open talk 0c0de0c0" }))
  const quote = region.querySelector("blockquote")!
  expect(quote.querySelector("strong")).toHaveTextContent("A correction first.")
  expect(quote.querySelector("code")).toHaveTextContent("b2")
  expect([...quote.querySelectorAll("ul > li")].map((li) => li.textContent)).toEqual(["Item b2 is built", 'Use <b onclick="alert(1)">this</b> and <img src=x onerror="alert(1)">'])
  expect([...quote.querySelectorAll("ol > li")].map((li) => li.textContent)).toEqual(["Open the pull request", "Open a bad link"])
  expect([...quote.querySelectorAll("a")].map((a) => a.getAttribute("href"))).toEqual(["https://example.test/widget/3"])
  expect(quote.querySelector("img, script, b, [onclick]")).toBeNull()
  expect(quote.textContent).toContain("<script>window.hacked = true</script>")
  expect((window as unknown as { hacked?: boolean }).hacked).toBeUndefined()
})

// what became of a request the owner cancelled or replaced in a talk: never sent, and said so (a1 on the page)
test("a request cancelled or replaced in a talk shows as not sent, and one that went before it was cancelled says so", async () => {
  const user = userEvent.setup()
  const talks = talkStatus().products[0].talks
  const at = "2026-12-05T09:02:00.000Z"
  const drafts: Draft[] = [
    { title: "Drop the old banner", why: "It is stale.", criteria: [], at, cancelled: { at: "2026-12-05T09:03:00.000Z" } },
    { title: "Put gadget first", why: "Its launch comes first.", criteria: [], at, cancelled: { at: "2026-12-05T09:03:10.000Z", replaced: 3 } },
    { title: "Fix the sign-in", why: "It fails.", criteria: [], at, sent: "2026-12-05T09:02:30.000Z", told: "2026-12-05T09:04:00.000Z", cancelled: { at: "2026-12-05T09:04:00.000Z" } },
    { title: "Rank the queue", why: "It died on the way.", criteria: [], at, cancelled: { at: "2026-12-05T09:05:00.000Z", maybe: true } },
    { title: "Ask for a report", why: "A new version went.", criteria: [], at, sent: "2026-12-05T09:05:30.000Z", cancelled: { at: "2026-12-05T09:06:00.000Z", replaced: 6 } },
  ]
  status = talkStatus({ products: [{ ...talkStatus().products[0], talks: [{ ...talks[1], drafts }, talks[0]] }] })
  await open()
  const region = await screen.findByRole("region", { name: "Earlier talks" })
  await user.click(within(region).getByRole("button", { name: "Open talk 0c0de0c0" }))
  const list = await within(region).findByRole("list", { name: "Requests of talk 0c0de0c0" })
  expect(list).toHaveTextContent(/Drop the old banner[\s\S]*Cancelled during the talk; not sent\./)
  expect(list).toHaveTextContent(/Put gadget first[\s\S]*Replaced by request 3 during the talk; not sent\./)
  expect(list).toHaveTextContent(/Fix the sign-in[\s\S]*Cancelled after it was sent to core during the talk; a follow-up told core\./)
  expect(list).toHaveTextContent(/Rank the queue[\s\S]*Cancelled during the talk, when it may already have gone to core; core has not been told yet\./)
  expect(list).toHaveTextContent(/Ask for a report[\s\S]*Replaced by request 6 after it was sent to core during the talk; core has not been told yet\./)
  expect(list).not.toHaveTextContent("Sent to core during the talk")
})

// a fenced code block in an answer is its lines as written: no lists, marks or links are read inside it, and a fence that
// is never closed runs to the end of the answer (the box scrolls sideways inside itself at a phone's width)
test("an answer's fenced code shows as a code block: its lines as written, and an unclosed fence runs to the end", async () => {
  const talks = talkStatus().products[0].talks
  const text = [
    "Run this:",
    "```sh",
    "- not a list",
    "**not bold** and `not code`",
    "```",
    "After the block.",
    "",
    "```",
    "- kept to the end",
    "[no link](https://example.test)",
  ].join("\n")
  status = talkStatus({ products: [{ ...talkStatus().products[0], talks: [{ ...talks[1], news: [{ ...answer, text }] }] }] })
  await open()
  const region = await screen.findByRole("region", { name: "Earlier talks" })
  await userEvent.setup().click(within(region).getByRole("button", { name: "Open talk 0c0de0c0" }))
  const quote = region.querySelector("blockquote")!
  const blocks = quote.querySelectorAll("pre.tk-code")
  expect(blocks).toHaveLength(2)
  expect(blocks[0].textContent).toBe("- not a list\n**not bold** and `not code`")
  expect(blocks[1].textContent).toBe("- kept to the end\n[no link](https://example.test)")
  expect(blocks[0].querySelector("strong")).toBeNull()
  expect(blocks[1].querySelector("a")).toBeNull()
  expect(quote.querySelector("ul")).toBeNull()
  expect(quote.querySelector("a")).toBeNull()
  expect(quote).toHaveTextContent("After the block.")
})
