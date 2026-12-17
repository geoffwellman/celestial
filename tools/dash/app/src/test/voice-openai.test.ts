import { afterEach, beforeEach, expect, test, vi } from "vitest"
import type { Grant } from "../talk"
import { PROVIDERS, resample16to24, type LiveEvents } from "../voice"

// a websocket that keeps what was sent and lets the test speak as OpenAI
class FakeSocket {
  static OPEN = 1
  static CONNECTING = 0
  static last: FakeSocket
  readyState = 1
  sent: Record<string, unknown>[] = []
  closed: number | null = null
  onmessage: ((e: { data: string }) => void) | null = null
  onclose: ((e: { code: number; reason: string }) => void) | null = null
  constructor(
    public url: string,
    public protocols: string[]
  ) {
    FakeSocket.last = this
  }
  send(s: string) {
    this.sent.push(JSON.parse(s))
  }
  close(code: number) {
    this.closed = code
  }
  say(m: unknown) {
    return this.onmessage?.({ data: JSON.stringify(m) })
  }
}

const grant: Grant = {
  session: "feedbeef",
  to: "lead",
  test: false,
  provider: "openai",
  label: "ChatGPT Realtime",
  minutes: 10,
  expires_at: "2026-12-17T10:10:00.000Z",
  connect: { url: "ws://voice.test/v1/realtime?model=gpt-realtime", token: "ek_one", model: "gpt-realtime", calls: "blocking" },
  budget: { used: 0, cap: 20, resets: "2027-01-01", rate: 0.3, rate_source: "a test", session_minutes: 10, session_usd: 3 },
}

const log: string[] = []
const events = (over: Partial<LiveEvents> = {}): LiveEvents => ({
  ready: () => void log.push("ready"),
  audio: (pcm, rate) => void log.push(`audio ${pcm.byteLength}@${rate}`),
  interrupted: () => void log.push("interrupted"),
  heard: (who, text) => void log.push(`${who}: ${text}`),
  tools: async (calls) => calls.map((c) => ({ id: c.id, name: c.name, response: { read: c.args } })),
  resumable: () => void log.push("resumable"),
  closed: (code, reason, dropped) => void log.push(`closed ${code}${reason} ${dropped}`),
  ...over,
})

beforeEach(() => {
  log.length = 0
  vi.stubGlobal("WebSocket", FakeSocket)
})
afterEach(() => vi.unstubAllGlobals())

test("the session opens with the client secret in its subprotocols and is ready when OpenAI says it is created", () => {
  PROVIDERS.openai(grant, events())
  const ws = FakeSocket.last
  expect(ws.url).toBe(grant.connect.url)
  expect(ws.protocols).toEqual(["realtime", "openai-insecure-api-key.ek_one"])
  // nothing is sent to set the session up: the secret carries it
  expect(ws.sent).toEqual([])
  ws.say({ type: "session.created" })
  ws.say({ type: "session.created" })
  expect(log).toEqual(["ready"])
})

test("what is heard and said comes through as events, and the voice's audio is 24 kHz", () => {
  PROVIDERS.openai(grant, events())
  const ws = FakeSocket.last
  ws.say({ type: "conversation.item.input_audio_transcription.completed", transcript: "Add export." })
  ws.say({ type: "response.output_audio_transcript.delta", delta: "Sure." })
  ws.say({ type: "response.output_audio.delta", delta: btoa("\u0001\u0000\u0002\u0000") })
  ws.say({ type: "input_audio_buffer.speech_started" })
  expect(log).toEqual(["owner: Add export.", "model: Sure.", "audio 4@24000", "interrupted"])
})

test("the microphone's 16 kHz audio goes up as 24 kHz, and a line put to the voice is said once", () => {
  const live = PROVIDERS.openai(grant, events())
  const ws = FakeSocket.last
  live.sendAudio(new Int16Array([0, 300, 600, 900]).buffer)
  const sent = ws.sent[0] as { type: string; audio: string }
  expect(sent.type).toBe("input_audio_buffer.append")
  expect(atob(sent.audio).length).toBe(6 * 2)
  expect(live.say("The agent answered.")).toBe(true)
  expect(ws.sent.slice(1)).toEqual([
    { type: "conversation.item.create", item: { type: "message", role: "user", content: [{ type: "input_text", text: "The agent answered." }] } },
    { type: "response.create" },
  ])
  ws.readyState = 3
  expect(live.say("Too late.")).toBe(false)
})

test("a turn's reads are answered together and the voice is asked for one reply", async () => {
  PROVIDERS.openai(grant, events())
  const ws = FakeSocket.last
  ws.say({
    type: "response.done",
    response: {
      status: "completed",
      output: [
        { type: "message" },
        { type: "function_call", call_id: "c1", name: "list_backlog", arguments: '{"n":1}' },
        { type: "function_call", call_id: "c2", name: "read_page", arguments: "not json" },
      ],
    },
  })
  await vi.waitFor(() => expect(ws.sent.length).toBe(3))
  expect(ws.sent).toEqual([
    { type: "conversation.item.create", item: { type: "function_call_output", call_id: "c1", output: '{"read":{"n":1}}' } },
    { type: "conversation.item.create", item: { type: "function_call_output", call_id: "c2", output: '{"read":{}}' } },
    { type: "response.create" },
  ])
  // a response with no calls asks for nothing
  ws.say({ type: "response.done", response: { output: [{ type: "message" }] } })
  expect(ws.sent.length).toBe(3)
})

test("a close is clean at 1000 and a drop otherwise, which ends the talk because there is no handle to pick it up", () => {
  PROVIDERS.openai(grant, events())
  FakeSocket.last.onclose?.({ code: 1000, reason: "" })
  FakeSocket.last.onclose?.({ code: 1006, reason: "" })
  expect(log).toEqual(["closed 1000 false", "closed 1006 true"])
})

test("resampling keeps the shape of the sound: one and a half times the samples, the same ends", () => {
  const out = new Int16Array(resample16to24(new Int16Array([0, 300, 600, 900]).buffer))
  expect([...out]).toEqual([0, 200, 400, 600, 800, 900])
})

test("a response that was cancelled carries no calls that are run", async () => {
  const tools = vi.fn(async () => [])
  PROVIDERS.openai(grant, events({ tools }))
  const ws = FakeSocket.last
  ws.say({ type: "response.done", response: { status: "cancelled", output: [{ type: "function_call", call_id: "c1", name: "list_backlog", arguments: '{"n' }] } })
  await Promise.resolve()
  expect(tools).not.toHaveBeenCalled()
  expect(ws.sent).toEqual([])
  ws.say({ type: "response.done", response: { status: "completed", output: [{ type: "function_call", call_id: "c1", name: "list_backlog", arguments: "{}" }] } })
  await vi.waitFor(() => expect(tools).toHaveBeenCalledTimes(1))
})

test("a reply asked for while a response is still going is asked again once, when that response ends", () => {
  const live = PROVIDERS.openai(grant, events())
  const ws = FakeSocket.last
  live.say("The agent answered.")
  expect(ws.sent.filter((m) => m.type === "response.create").length).toBe(1)
  ws.say({ type: "error", error: { code: "conversation_already_has_active_response", message: "busy" } })
  expect(ws.sent.filter((m) => m.type === "response.create").length).toBe(1)
  ws.say({ type: "response.done", response: { status: "completed", output: [] } })
  expect(ws.sent.filter((m) => m.type === "response.create").length).toBe(2)
  ws.say({ type: "response.done", response: { status: "completed", output: [] } })
  expect(ws.sent.filter((m) => m.type === "response.create").length).toBe(2)
})

test("a busy response that ended in tool calls gives one reply, asked for after the tool outputs, with no filler first", async () => {
  const live = PROVIDERS.openai(grant, events())
  const ws = FakeSocket.last
  live.say("The agent answered.")
  ws.say({ type: "error", error: { code: "conversation_already_has_active_response", message: "busy" } })
  ws.sent.length = 0
  ws.say({ type: "response.done", response: { status: "completed", output: [{ type: "function_call", call_id: "c1", name: "list_backlog", arguments: "{}" }] } })
  // nothing asks for a reply before the tool outputs are in
  expect(ws.sent.filter((m) => m.type === "response.create").length).toBe(0)
  await vi.waitFor(() => expect(ws.sent.length).toBe(2))
  expect(ws.sent.map((m) => (m.item as { type?: string } | undefined)?.type ?? m.type)).toEqual(["function_call_output", "response.create"])
  // and the one reply covers the re-ask: a later response asks for nothing more
  ws.say({ type: "response.done", response: { status: "completed", output: [] } })
  expect(ws.sent.filter((m) => m.type === "response.create").length).toBe(1)
})
