import { afterEach, beforeEach, expect, test, vi } from "vitest"
import type { Grant } from "../talk"
import { PROVIDERS, type LiveEvents } from "../voice"

// a websocket that keeps what was sent and lets the test speak as the relay
class FakeSocket {
  static OPEN = 1
  static CONNECTING = 0
  static last: FakeSocket
  readyState = 1
  sent: Record<string, unknown>[] = []
  onmessage: ((e: { data: string }) => void) | null = null
  onclose: ((e: { code: number; reason: string }) => void) | null = null
  constructor(public url: string) {
    FakeSocket.last = this
  }
  send(s: string) {
    this.sent.push(JSON.parse(s))
  }
  close() {}
  say(m: unknown) {
    return this.onmessage?.({ data: JSON.stringify(m) })
  }
}

const grant: Grant = {
  session: "feedbeef",
  to: "lead",
  test: false,
  provider: "qwen",
  label: "Qwen realtime",
  minutes: 10,
  expires_at: "2026-12-17T10:10:00.000Z",
  connect: { url: "/api/talk/relay", token: "t1k3t", model: "qwen3.8-omni-flash-realtime", calls: "blocking" },
  budget: { used: 0, cap: 20, resets: "2027-01-01", rate: 0.05, rate_source: "a test", session_minutes: 10, session_usd: 0.5 },
}

const log: string[] = []
const events = (): LiveEvents => ({
  ready: () => void log.push("ready"),
  audio: (pcm, rate) => void log.push(`audio ${pcm.byteLength}@${rate}`),
  interrupted: () => void log.push("interrupted"),
  heard: (who, text) => void log.push(`${who}: ${text}`),
  tools: async (calls) => calls.map((c) => ({ id: c.id, name: c.name, response: { read: c.args } })),
  resumable: () => void log.push("resumable"),
  closed: (code, reason, dropped) => void log.push(`closed ${code}${reason} ${dropped}`),
})

beforeEach(() => {
  log.length = 0
  vi.stubGlobal("WebSocket", FakeSocket)
})
afterEach(() => vi.unstubAllGlobals())

test("the page opens the dashboard's own relay with the ticket, never Alibaba, and is ready when the setup is confirmed", () => {
  PROVIDERS.qwen(grant, events())
  const ws = FakeSocket.last
  expect(ws.url).toBe(`ws://${window.location.host}/api/talk/relay?ticket=t1k3t`)
  ws.say({ type: "session.created" })
  expect(log).toEqual([])
  ws.say({ type: "session.updated" })
  ws.say({ type: "session.updated" })
  expect(log).toEqual(["ready"])
  expect(ws.sent).toEqual([])
})

test("what is heard and said comes through as events; the voice's audio is 24 kHz", () => {
  PROVIDERS.qwen(grant, events())
  const ws = FakeSocket.last
  ws.say({ type: "conversation.item.input_audio_transcription.completed", transcript: "Add export." })
  ws.say({ type: "response.audio_transcript.delta", delta: "Sure." })
  ws.say({ type: "response.audio.delta", delta: btoa("\u0001\u0000\u0002\u0000") })
  ws.say({ type: "input_audio_buffer.speech_started" })
  expect(log).toEqual(["owner: Add export.", "model: Sure.", "audio 4@24000", "interrupted"])
})

test("the microphone's audio goes up as captured, and a line put to the voice is said once", () => {
  const live = PROVIDERS.qwen(grant, events())
  const ws = FakeSocket.last
  live.sendAudio(new Int16Array([1, 2]).buffer)
  expect(ws.sent[0]).toEqual({ type: "input_audio_buffer.append", audio: btoa("\u0001\u0000\u0002\u0000") })
  expect(live.say("The agent answered.")).toBe(true)
  expect(ws.sent.slice(1)).toEqual([
    { type: "conversation.item.create", item: { type: "message", role: "user", content: [{ type: "input_text", text: "The agent answered." }] } },
    { type: "response.create" },
  ])
  ws.readyState = 3
  expect(live.say("Too late.")).toBe(false)
})

test("a turn's reads are collected until the response is done, answered together, and the voice is asked once", async () => {
  PROVIDERS.qwen(grant, events())
  const ws = FakeSocket.last
  ws.say({ type: "response.function_call_arguments.done", call_id: "c1", name: "list_backlog", arguments: '{"n":1}' })
  ws.say({ type: "response.function_call_arguments.done", call_id: "c2", name: "read_page", arguments: "not json" })
  expect(ws.sent).toEqual([])
  ws.say({ type: "response.done", response: { status: "completed" } })
  await vi.waitFor(() => expect(ws.sent.length).toBe(3))
  expect(ws.sent).toEqual([
    { type: "conversation.item.create", item: { type: "function_call_output", call_id: "c1", output: '{"read":{"n":1}}' } },
    { type: "conversation.item.create", item: { type: "function_call_output", call_id: "c2", output: '{"read":{}}' } },
    { type: "response.create" },
  ])
  ws.say({ type: "response.done", response: { status: "completed" } })
  expect(ws.sent.length).toBe(3)
})

test("a close is clean at 1000 and a drop otherwise, which ends the talk because there is no handle to pick it up", () => {
  PROVIDERS.qwen(grant, events())
  FakeSocket.last.onclose?.({ code: 1000, reason: "" })
  FakeSocket.last.onclose?.({ code: 1008, reason: "Alibaba refused: x" })
  expect(log).toEqual(["closed 1000 false", "closed 1008Alibaba refused: x true"])
})

test("a reply refused as busy is asked for again once, when that response ends", () => {
  const live = PROVIDERS.qwen(grant, events())
  const ws = FakeSocket.last
  live.say("The agent answered.")
  const creates = () => ws.sent.filter((m) => m.type === "response.create").length
  ws.say({ type: "error", error: { code: "conversation_already_has_active_response", message: "busy" } })
  expect(creates()).toBe(1)
  ws.say({ type: "response.done", response: { status: "completed" } })
  expect(creates()).toBe(2)
  ws.say({ type: "response.done", response: { status: "completed" } })
  expect(creates()).toBe(2)
})

test("a busy response that ran tool calls is not re-asked before the outputs: one reply covers both", async () => {
  const live = PROVIDERS.qwen(grant, events())
  const ws = FakeSocket.last
  live.say("The agent answered.")
  ws.say({ type: "error", error: { code: "conversation_already_has_active_response", message: "busy" } })
  ws.sent.length = 0
  ws.say({ type: "response.function_call_arguments.done", call_id: "c1", name: "list_backlog", arguments: "{}" })
  ws.say({ type: "response.done", response: { status: "completed" } })
  expect(ws.sent.filter((m) => m.type === "response.create").length).toBe(0)
  await vi.waitFor(() => expect(ws.sent.length).toBe(2))
  expect(ws.sent.map((m) => (m.item as { type?: string } | undefined)?.type ?? m.type)).toEqual(["function_call_output", "response.create"])
})

test("calls from a response that was cut off are not answered", async () => {
  const tools = vi.fn(async () => [])
  PROVIDERS.qwen(grant, { ...events(), tools })
  const ws = FakeSocket.last
  ws.say({ type: "response.function_call_arguments.done", call_id: "c1", name: "send_note", arguments: '{"text":"hal' })
  ws.say({ type: "response.done", response: { status: "cancelled" } })
  await Promise.resolve()
  expect(tools).not.toHaveBeenCalled()
  expect(ws.sent).toEqual([])
  // and they do not carry over into the next response
  ws.say({ type: "response.done", response: { status: "completed" } })
  await Promise.resolve()
  expect(tools).not.toHaveBeenCalled()
})
