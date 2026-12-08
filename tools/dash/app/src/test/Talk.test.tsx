import { act, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { createAgent } from "@ui-sdk/react/agent"
import { afterEach, beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import type { Grant, TalkStatus } from "../talk"
import { AUDIO, PROVIDERS, type LiveEvents } from "../voice"
import { home } from "./fixture"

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

let status: TalkStatus = talkStatus()
let grantReply: { status: number; body: unknown } = { status: 200, body: grant }
const posts: { url: string; body: Record<string, unknown> }[] = []
let events: LiveEvents | null = null
const sent: ArrayBuffer[] = []
let micStopped = 0

beforeEach(() => {
  status = talkStatus()
  grantReply = { status: 200, body: grant }
  posts.length = 0
  events = null
  sent.length = 0
  micStopped = 0
  Object.defineProperty(window, "isSecureContext", { value: true, configurable: true })
  Object.defineProperty(navigator, "webdriver", { value: false, configurable: true })
  Object.defineProperty(navigator, "userActivation", { value: { hasBeenActive: true, isActive: true }, configurable: true })
  PROVIDERS.fake = (_grant, ev) => {
    events = ev
    return { sendAudio: (pcm) => sent.push(pcm), close: () => ev.closed(1000, "") }
  }
  vi.spyOn(AUDIO, "mic").mockImplementation(async (onChunk) => {
    onChunk(new Int16Array([1, 2]).buffer)
    return { stop: () => micStopped++ }
  })
  vi.spyOn(AUDIO, "player").mockImplementation(() => ({ play() {}, flush() {}, close() {} }))
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      if (init?.method === "POST") {
        const body = JSON.parse(String(init.body)) as Record<string, unknown>
        posts.push({ url, body })
        expect(new Headers(init.headers).get("x-cel-csrf")).toBe("test-token")
        if (url === "/api/talk/grant") return Response.json(grantReply.body, { status: grantReply.status })
        if (url === "/api/talk/tool")
          return Response.json({
            responses: [{ id: "c1", name: "draft_item", response: { drafted: 1 } }],
            drafts: [{ title: "Magic link", why: "Passwords get lost.", criteria: ["A link signs in once"], at: "2026-12-07T10:01:00.000Z" }],
          })
        if (url === "/api/talk/alive") return Response.json({ ok: true })
        if (url === "/api/talk/end")
          return Response.json({ ...talkStatus().products[0].talks[0], id: "feedbeef", reply: null, drafts: [{ title: "Magic link" }], line: null })
        throw new Error(`unexpected POST ${url}`)
      }
      if (url.startsWith("/api/talk/status")) return Response.json(status)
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
  document.head.querySelector('meta[name="cel-csrf-token"]')?.remove()
})

const open = async () => {
  history.replaceState(null, "", "/talk")
  render(<App />)
  return screen.findByRole("button", { name: "Start talking" })
}

test("the screen offers a talk per product with its lead, its orchestrator or core, the lead first, with the month's spend, its rate and the replies", async () => {
  const start = await open()
  expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("Talk")
  expect(screen.getByRole("combobox", { name: "Product" })).toHaveTextContent("widget (alpha)")
  const to = screen.getByRole("radiogroup", { name: "Talk to" })
  expect(within(to).getAllByRole("radio").map((r) => r.textContent)).toEqual(["Lead", "Orchestrator", "Core"])
  expect(within(to).getByRole("radio", { name: "Orchestrator" })).not.toBeChecked()
  expect(within(to).getByRole("radio", { name: "Lead" })).toBeChecked()
  expect(within(to).getByRole("radio", { name: "Core" })).not.toBeChecked()
  expect(start).toBeEnabled()
  const spend = screen.getByRole("meter", { name: "This month's voice spend" })
  expect(spend).toHaveAttribute("aria-valuenow", "1.5")
  expect(spend).toHaveAttribute("aria-valuemax", "20")
  const budget = screen.getByRole("region", { name: "Spend and connection" })
  expect(budget).toHaveTextContent("USD 1.50 of USD 20.00")
  expect(budget).toHaveTextContent("at USD 0.023 a minute for its 10 minutes (USD 0.23)")
  expect(budget).toHaveTextContent("Rate: https://ai.google.dev/gemini-api/docs/pricing (Gemini 4 Live)")
  expect(budget).toHaveTextContent(/Resets (1 January|January 1,) 2027/)
  const talks = within(screen.getByRole("region", { name: "Talks about widget and their replies" })).getAllByRole("listitem")
  expect(talks[0]).toHaveTextContent("talk 0a1b2c3d with widget-lead, 0 drafts")
  expect(talks[0]).toHaveTextContent("talk 0a1b2c3d: added b7 Magic link at rank 2")
  expect(talks[1]).toHaveTextContent("talk 0c0de0c0 with core, 1 request")
  expect(talks[1]).toHaveTextContent("talk 0c0de0c0: asked gadget-lead to rank the launch first")
  expect(talks[2]).toHaveTextContent("talk 0bc4e570 with widget-orch, 1 request")
  expect(talks[2]).toHaveTextContent("talk 0bc4e570: rebased widget#5, its checks are green")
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
      body: { session: "feedbeef", close: null, transcript: [{ who: "owner", text: "Can we drop passwords?" }, { who: "model", text: "I can draft that." }] },
    },
  ])
  expect(screen.getByRole("region", { name: "After this talk" })).toHaveTextContent("Sent to widget-lead with 1 draft")
  expect(micStopped).toBe(1)
  expect(sent.length).toBe(0)
  expect(await screen.findByRole("button", { name: "Start talking" })).toBeEnabled()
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

test("a session the provider closes on the owner's problem ends the talk and shows the server's one line", async () => {
  const user = userEvent.setup()
  await user.click(await open())
  await waitFor(() => expect(events).not.toBeNull())
  const line = "The Google key has no credit left, so Talk cannot run: add credit in Google AI Studio (https://ai.studio/projects), then try again."
  vi.mocked(fetch).mockImplementationOnce(async (url, init) => {
    posts.push({ url: String(url), body: JSON.parse(String(init?.body)) as Record<string, unknown> })
    return Response.json({ ...talkStatus().products[0].talks[0], id: "feedbeef", sent: null, line })
  })
  await act(async () => events!.closed(1011, "Your prepayment credits are depleted."))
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
    { url: "/api/talk/alive", body: { session: "feedbeef", transcript: [{ who: "owner", text: "Keep this." }] } },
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
  expect(screen.getByRole("button", { name: "Start talking" })).toBeEnabled()
})

test("with no key the screen says what to do and does not offer a talk", async () => {
  status = talkStatus({ configured: false, line: "Talk needs a Google Gemini key on this box: put GEMINI_API_KEY=... in a workspace's env.local, then run cel dash --restart." })
  expect(await open()).toBeDisabled()
  expect(screen.getByText(/Talk needs a Google Gemini key on this box/)).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Check the connection" })).toBeDisabled()
})

test("a talk with core: the choice goes with the grant, the voice and what it notes are core's, and ending sends it to core", async () => {
  const user = userEvent.setup()
  const start = await open()
  await user.click(screen.getByRole("radio", { name: "Core" }))
  expect(screen.getByRole("radio", { name: "Core" })).toBeChecked()
  expect(screen.getByRole("region", { name: "Requests" })).toHaveTextContent("No requests yet. Tell the voice what you want core to do")
  grantReply = { status: 200, body: { ...grant, to: "core" } }
  await user.click(start)
  await waitFor(() => expect(events).not.toBeNull())
  expect(posts[0]).toEqual({ url: "/api/talk/grant", body: { ws: "alpha", product: "widget", to: "core", webdriver: false, activated: true } })
  act(() => events!.ready())
  expect(screen.getByText("Listening: talking with core's voice")).toBeInTheDocument()
  // who a live talk is with cannot be changed under it
  expect(screen.getByRole("radio", { name: "Lead" })).toHaveAttribute("data-disabled")
  await user.click(screen.getByRole("radio", { name: "Lead" }))
  expect(screen.getByRole("radio", { name: "Core" })).toBeChecked()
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
  const start = await open()
  await user.click(screen.getByRole("radio", { name: "Orchestrator" }))
  expect(screen.getByRole("radio", { name: "Orchestrator" })).toBeChecked()
  expect(screen.getByRole("region", { name: "Requests" })).toHaveTextContent("No requests yet. Tell the voice what you want the orchestrator to do")
  grantReply = { status: 200, body: { ...grant, to: "orchestrator" } }
  await user.click(start)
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
  const start = await open()
  expect(screen.getByRole("radio", { name: "Lead" })).toBeDisabled()
  expect(screen.getByRole("radio", { name: "Orchestrator" })).toBeChecked()
  expect(screen.getByRole("radio", { name: "Core" })).toBeEnabled()
  expect(screen.getByText(/plain has no lead, so a talk about it is with its orchestrator or core/)).toBeInTheDocument()
  expect(start).toBeEnabled()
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
  const components = agent.snapshot().filter((entry) => !entry.offPage && entry.component !== "more")
  for (const entry of components) expect(entry.label, `${entry.component} ${entry.ref} has no name`).toBeTruthy()
  const labels = components.map((entry) => entry.label)
  for (const label of ["Product", "Talk to", "Start talking", "Check the connection", "Talk"]) expect(labels).toContain(label)
  const found = await agent.query({ within: "Product", text: "plain" })
  if ("error" in found) throw new Error(found.error)
  let result = await agent.act({ steps: [{ ref: "Product", action: "setValue", args: [found[0].items![0].value] }] })
  expect(result.ok, result.error?.message).toBe(true)
  expect(await screen.findByText(/plain has no lead, so a talk about it is with its orchestrator or core/)).toBeInTheDocument()
  expect(screen.getByRole("radio", { name: "Orchestrator" })).toBeChecked()
  const widget = await agent.query({ within: "Product", text: "widget" })
  if ("error" in widget) throw new Error(widget.error)
  result = await agent.act({ steps: [{ ref: "Product", action: "setValue", args: [widget[0].items![0].value] }] })
  expect(result.ok, result.error?.message).toBe(true)
  result = await agent.act({ steps: [{ ref: "Talk to", action: "setValue", args: ["core"] }] })
  expect(result.ok, result.error?.message).toBe(true)
  result = await agent.act({ steps: [{ ref: "Start talking", action: "press" }] })
  expect(result.ok, result.error?.message).toBe(true)
  await waitFor(() => expect(events).not.toBeNull())
  expect(posts[0].body.to).toBe("core")
})
