import type { Grant, ToolCall, ToolResponse } from "./talk"

// THE BROWSER'S HALF OF A PROVIDER ADAPTER: open the session the server
// granted and turn its traffic into these events. The talk's owner
// (talkSession.tsx) only sees the events, so another provider is one more
// entry in PROVIDERS.
export interface LiveEvents {
  ready(): void
  audio(pcm16: ArrayBuffer, rate: number): void
  interrupted(): void
  heard(who: "owner" | "model", text: string): void
  tools(calls: ToolCall[]): Promise<ToolResponse[]>
  // the provider's word for where this session can be picked up again after
  // a drop: the server mints the way back in from it (POST /api/talk/resume)
  resumable(handle: string): void
  // dropped: the connection went, not the talk - anything but a clean close
  // nobody warned of
  closed(code: number, reason: string, dropped: boolean): void
}

export interface LiveSession {
  sendAudio(pcm16: ArrayBuffer): void
  // words put to the voice that are not the owner's speech: the talk's own
  // notice of what the agent has answered, which the voice then says.
  // False when the connection could not take them: they were not said
  say(text: string): boolean
  close(): void
}

export type LiveProvider = (grant: Grant, events: LiveEvents) => LiveSession

const toBase64 = (buf: ArrayBuffer) => {
  const bytes = new Uint8Array(buf)
  let s = ""
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000))
  return btoa(s)
}
const fromBase64 = (b64: string) => {
  const s = atob(b64)
  const out = new Uint8Array(s.length)
  for (let i = 0; i < s.length; i++) out[i] = s.charCodeAt(i)
  return out.buffer
}

interface GeminiPart {
  inlineData?: { data?: string; mimeType?: string }
}
interface GeminiMessage {
  setupComplete?: unknown
  serverContent?: {
    interrupted?: boolean
    turnComplete?: boolean
    inputTranscription?: { text?: string }
    outputTranscription?: { text?: string }
    modelTurn?: { parts?: GeminiPart[] }
  }
  toolCall?: { functionCalls?: ToolCall[] }
  sessionResumptionUpdate?: { newHandle?: string; resumable?: boolean }
  goAway?: unknown
}

// THE REPLIES TO A TURN'S CALLS GO BACK TOGETHER. On the models that run a
// call without pausing the model (talk-gemini.mjs, calls "async") the model
// asks its reads one after another inside one turn and waits for none of them.
// A reply sent on its own makes the model speak again, so each read was spoken
// as it came back: Google's guide says a result sent alone "causes the model to
// generate multiple separate spoken turns", and to batch them. So the replies
// wait until the turn has ended (turnComplete) and every call asked has been
// answered, then go back as one toolResponse, which the model answers once.
// Its scheduling is left to Google's default, WHEN_IDLE, so that answer waits
// for the owner to finish speaking.
//
// A TURN THAT DOES NOT END IS NOT WAITED FOR FOR EVER. A model that pauses for
// its calls cannot end its turn before it has the replies, so once every call
// has answered, the replies go back anyway if turnComplete has not come within
// TURN_END_MS. That bound is chosen, not measured: 1500 ms is longer than the
// 300 ms the reads of a turn come apart, so a turn's reads still batch, and it
// is about a breath of silence for the owner, not dead air. A model that does
// not pause ends its turn as soon as it has finished speaking, well inside it.
// A model that pauses for each call ("blocking") is answered as each reply
// is ready, as before.
const TURN_END_MS = 1500

export const turnReplies = (batched: boolean, send: (responses: ToolResponse[]) => void) => {
  let open = 0
  let ended = false
  let held: ToolResponse[] = []
  let bound: number | undefined
  const release = () => {
    window.clearTimeout(bound)
    bound = undefined
    const out = held
    held = []
    ended = false
    send(out)
  }
  // the held replies go when the turn has ended, or at the bound once every call has answered
  const flush = () => {
    if (open > 0 || held.length === 0) return
    if (ended) return release()
    if (bound === undefined) bound = window.setTimeout(() => { bound = undefined; if (open === 0) release() }, TURN_END_MS)
  }
  return {
    asked(n: number) {
      open += n
      ended = false
      window.clearTimeout(bound)
      bound = undefined
    },
    // counted by the calls asked, not the replies given: a short answer (the
    // server answers at most 20 calls at once) must not hold every later reply
    answered(n: number, responses: ToolResponse[]) {
      open = Math.max(0, open - n)
      if (!batched) return send(responses)
      held.push(...responses)
      flush()
    },
    ended() {
      ended = true
      flush()
    },
    closed() {
      window.clearTimeout(bound)
      bound = undefined
    },
  }
}

// Gemini Live over its constrained endpoint: the token carries the whole
// setup, so the setup sent here names the model and nothing else. Google
// resets a connection from time to time and says so first (goAway): the
// close that follows is a drop, whatever its code.
const gemini: LiveProvider = (grant, ev) => {
  const ws = new WebSocket(`${grant.connect.url}?access_token=${encodeURIComponent(grant.connect.token)}`)
  let going = false
  const turn = turnReplies(grant.connect.calls === "async", (responses) => {
    if (ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify({ toolResponse: { functionResponses: responses } }))
  })
  ws.binaryType = "arraybuffer"
  ws.onopen = () => ws.send(JSON.stringify({ setup: { model: `models/${grant.connect.model ?? ""}` } }))
  ws.onmessage = async (event: MessageEvent<string | ArrayBuffer>) => {
    let m: GeminiMessage
    try {
      m = JSON.parse(typeof event.data === "string" ? event.data : new TextDecoder().decode(event.data)) as GeminiMessage
    } catch {
      return
    }
    if (m.setupComplete) ev.ready()
    if (m.goAway) going = true
    // a handle comes only while the session can be picked up whole; between
    // those points the last one still stands
    if (m.sessionResumptionUpdate?.resumable && m.sessionResumptionUpdate.newHandle) ev.resumable(m.sessionResumptionUpdate.newHandle)
    const sc = m.serverContent
    if (sc) {
      if (sc.interrupted) ev.interrupted()
      if (sc.inputTranscription?.text) ev.heard("owner", sc.inputTranscription.text)
      if (sc.outputTranscription?.text) ev.heard("model", sc.outputTranscription.text)
      for (const part of sc.modelTurn?.parts ?? []) {
        const data = part.inlineData?.data
        if (!data) continue
        const rate = Number(/rate=(\d+)/.exec(part.inlineData?.mimeType ?? "")?.[1]) || 24000
        ev.audio(fromBase64(data), rate)
      }
      if (sc.turnComplete) turn.ended()
    }
    const calls = m.toolCall?.functionCalls
    if (calls?.length) {
      turn.asked(calls.length)
      turn.answered(calls.length, await ev.tools(calls))
    }
  }
  ws.onclose = (event) => {
    turn.closed()
    ev.closed(event.code, event.reason, going || (event.code !== 1000 && event.code !== 1005))
  }
  return {
    sendAudio(pcm16) {
      if (ws.readyState !== WebSocket.OPEN) return
      ws.send(JSON.stringify({ realtimeInput: { audio: { data: toBase64(pcm16), mimeType: "audio/pcm;rate=16000" } } }))
    },
    say(text) {
      if (ws.readyState !== WebSocket.OPEN) return false
      ws.send(JSON.stringify({ clientContent: { turns: [{ role: "user", parts: [{ text }] }], turnComplete: true } }))
      return true
    },
    close() {
      if (ws.readyState === WebSocket.OPEN || ws.readyState === WebSocket.CONNECTING) ws.close(1000)
    },
  }
}

// ChatGPT Realtime (talk-openai.mjs): the session's setup is in the client
// secret, so nothing is sent to set it up. The browser says its secret in the
// websocket's subprotocols, as OpenAI's browser guide describes. OpenAI takes
// and gives 24 kHz audio; the microphone is captured at 16 kHz, so it is
// stretched here. A turn's reads come in one response.done: each is answered,
// then ONE response.create, so the voice speaks once for them. A dropped
// connection has no handle to be picked up from, so it ends the talk.
interface OpenAIItem {
  type?: string
  call_id?: string
  name?: string
  arguments?: string
}
interface OpenAIMessage {
  type?: string
  delta?: string
  transcript?: string
  response?: { status?: string; output?: OpenAIItem[] }
  error?: { code?: string; message?: string }
}

export const resample16to24 = (pcm16: ArrayBuffer): ArrayBuffer => {
  const src = new Int16Array(pcm16)
  const out = new Int16Array(Math.floor(src.length * 1.5))
  for (let i = 0; i < out.length; i++) {
    const at = i / 1.5
    const j = Math.floor(at)
    const a = src[j]
    const b = src[Math.min(j + 1, src.length - 1)]
    out[i] = Math.round(a + (b - a) * (at - j))
  }
  return out.buffer
}

const parseArgs = (s?: string): unknown => {
  try {
    return s ? JSON.parse(s) : {}
  } catch {
    return {}
  }
}

const openai: LiveProvider = (grant, ev) => {
  const ws = new WebSocket(grant.connect.url, ["realtime", `openai-insecure-api-key.${grant.connect.token}`])
  const send = (m: unknown) => {
    if (ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify(m))
  }
  let ready = false
  let again = false
  ws.onmessage = async (event: MessageEvent<string | ArrayBuffer>) => {
    let m: OpenAIMessage
    try {
      m = JSON.parse(typeof event.data === "string" ? event.data : new TextDecoder().decode(event.data)) as OpenAIMessage
    } catch {
      return
    }
    if (m.type === "session.created" && !ready) {
      ready = true
      ev.ready()
    } else if (m.type === "input_audio_buffer.speech_started") ev.interrupted()
    else if (m.type === "conversation.item.input_audio_transcription.completed" && m.transcript) ev.heard("owner", m.transcript)
    else if (m.type === "response.output_audio_transcript.delta" && m.delta) ev.heard("model", m.delta)
    else if (m.type === "response.output_audio.delta" && m.delta) ev.audio(fromBase64(m.delta), 24000)
    else if (m.type === "error") {
      // a reply asked for while one is still going is refused: ask again once that one ends
      if (m.error?.code === "conversation_already_has_active_response") again = true
    } else if (m.type === "response.done") {
      // a response cut off (by the owner speaking over it) can hold half a call
      const calls = m.response?.status === "completed" ? (m.response?.output ?? []).filter((i) => i.type === "function_call" && i.call_id && i.name) : []
      // a reply refused as busy is asked for now - unless this response ran calls:
      // their answers ask for a reply themselves, and one reply then covers both
      if (again) {
        again = false
        if (!calls.length) send({ type: "response.create" })
      }
      if (!calls.length) return
      const answers = await ev.tools(calls.map((c) => ({ id: c.call_id, name: c.name ?? "", args: parseArgs(c.arguments) })))
      for (const a of answers) send({ type: "conversation.item.create", item: { type: "function_call_output", call_id: a.id, output: JSON.stringify(a.response) } })
      send({ type: "response.create" })
    }
  }
  ws.onclose = (event) => ev.closed(event.code, event.reason, event.code !== 1000 && event.code !== 1005)
  return {
    sendAudio(pcm16) {
      send({ type: "input_audio_buffer.append", audio: toBase64(resample16to24(pcm16)) })
    },
    say(text) {
      if (ws.readyState !== WebSocket.OPEN) return false
      send({ type: "conversation.item.create", item: { type: "message", role: "user", content: [{ type: "input_text", text }] } })
      send({ type: "response.create" })
      return true
    },
    close() {
      if (ws.readyState === WebSocket.OPEN || ws.readyState === WebSocket.CONNECTING) ws.close(1000)
    },
  }
}

// Qwen realtime (talk-qwen.mjs): the browser does not talk to Alibaba. It
// opens a WebSocket to the dashboard's own relay with the grant's single-use
// ticket, and the dashboard holds the key. The relay has set the session up
// and says it is ready with Alibaba's session.updated. Audio goes up as it
// is captured (16 kHz) and comes back at 24 kHz. A turn's reads arrive as one
// function_call_arguments.done each, before the response.done that ends the
// turn: each is answered, then ONE response.create. A dropped connection ends
// the talk: there is no handle to pick it up from.
interface QwenMessage {
  type?: string
  delta?: string
  transcript?: string
  call_id?: string
  name?: string
  arguments?: string
  response?: { status?: string }
  error?: { code?: string; message?: string }
}

const qwen: LiveProvider = (grant, ev) => {
  const secure = window.location.protocol === "https:"
  const ws = new WebSocket(`${secure ? "wss" : "ws"}://${window.location.host}${grant.connect.url}?ticket=${encodeURIComponent(grant.connect.token)}`)
  const send = (m: unknown) => {
    if (ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify(m))
  }
  let ready = false
  let calls: ToolCall[] = []
  let again = false
  ws.onmessage = async (event: MessageEvent<string | ArrayBuffer>) => {
    let m: QwenMessage
    try {
      m = JSON.parse(typeof event.data === "string" ? event.data : new TextDecoder().decode(event.data)) as QwenMessage
    } catch {
      return
    }
    if (m.type === "session.updated" && !ready) {
      ready = true
      ev.ready()
    } else if (m.type === "input_audio_buffer.speech_started") ev.interrupted()
    else if (m.type === "conversation.item.input_audio_transcription.completed" && m.transcript) ev.heard("owner", m.transcript)
    else if (m.type === "response.audio_transcript.delta" && m.delta) ev.heard("model", m.delta)
    else if (m.type === "response.audio.delta" && m.delta) ev.audio(fromBase64(m.delta), 24000)
    else if (m.type === "response.function_call_arguments.done" && m.call_id && m.name) calls.push({ id: m.call_id, name: m.name, args: parseArgs(m.arguments) })
    else if (m.type === "error") {
      // a reply asked for while one is still going is refused: ask again once that one ends
      if (m.error?.code === "conversation_already_has_active_response") again = true
    } else if (m.type === "response.done") {
      // calls of a response that was cut off (talked over) are dropped, never answered
      const asked = m.response?.status === "completed" ? calls : []
      calls = []
      // a reply refused as busy is asked for now, unless this response ran calls:
      // their answers ask for a reply themselves, and one reply covers both
      if (again) {
        again = false
        if (!asked.length) send({ type: "response.create" })
      }
      if (!asked.length) return
      const answers = await ev.tools(asked)
      for (const a of answers) send({ type: "conversation.item.create", item: { type: "function_call_output", call_id: a.id, output: JSON.stringify(a.response) } })
      send({ type: "response.create" })
    }
  }
  ws.onclose = (event) => ev.closed(event.code, event.reason, event.code !== 1000 && event.code !== 1005)
  return {
    sendAudio(pcm16) {
      send({ type: "input_audio_buffer.append", audio: toBase64(pcm16) })
    },
    say(text) {
      if (ws.readyState !== WebSocket.OPEN) return false
      send({ type: "conversation.item.create", item: { type: "message", role: "user", content: [{ type: "input_text", text }] } })
      send({ type: "response.create" })
      return true
    },
    close() {
      if (ws.readyState === WebSocket.OPEN || ws.readyState === WebSocket.CONNECTING) ws.close(1000)
    },
  }
}

export const PROVIDERS: Record<string, LiveProvider> = { gemini, openai, qwen }

// The microphone as 16 kHz 16-bit PCM in chunks of about 40 ms, whatever rate
// the device runs at; the model's audio played back gaplessly at its own rate.
const CAPTURE = `
class Capture extends AudioWorkletProcessor {
  constructor() { super(); this.buf = []; this.pos = 0; this.step = sampleRate / 16000; }
  process(inputs) {
    const ch = inputs[0] && inputs[0][0];
    if (!ch) return true;
    for (; this.pos < ch.length; this.pos += this.step) {
      const s = Math.max(-1, Math.min(1, ch[Math.floor(this.pos)]));
      this.buf.push(s < 0 ? s * 0x8000 : s * 0x7fff);
    }
    this.pos -= ch.length;
    if (this.buf.length >= 640) {
      const out = Int16Array.from(this.buf);
      this.buf = [];
      this.port.postMessage(out.buffer, [out.buffer]);
    }
    return true;
  }
}
registerProcessor('cel-talk-capture', Capture);
`

export interface Mic {
  stop(): void
}

export interface Player {
  play(pcm16: ArrayBuffer, rate: number): void
  flush(): void
  close(): void
}

export interface Audio {
  mic(onChunk: (pcm16: ArrayBuffer) => void): Promise<Mic>
  player(): Player
}

export const AUDIO: Audio = {
  async mic(onChunk) {
    const stream = await navigator.mediaDevices.getUserMedia({ audio: { channelCount: 1, echoCancellation: true, noiseSuppression: true } })
    const ctx = new AudioContext()
    // everything the microphone holds is given back: every track ended (the
    // browser's indicator goes off) and the context closed
    const release = () => {
      for (const track of stream.getTracks()) track.stop()
      void ctx.close()
    }
    const url = URL.createObjectURL(new Blob([CAPTURE], { type: "text/javascript" }))
    try {
      await ctx.audioWorklet.addModule(url)
      const source = ctx.createMediaStreamSource(stream)
      const node = new AudioWorkletNode(ctx, "cel-talk-capture")
      node.port.onmessage = (event: MessageEvent<ArrayBuffer>) => onChunk(event.data)
      source.connect(node)
      return {
        stop() {
          node.port.onmessage = null
          source.disconnect()
          release()
        },
      }
    } catch (error) {
      release()
      throw error
    } finally {
      URL.revokeObjectURL(url)
    }
  },
  // Made inside the click that starts a talk: a phone's browser plays
  // nothing from an AudioContext created outside a gesture.
  player() {
    const ctx = new AudioContext()
    let next = 0
    const playing = new Set<AudioBufferSourceNode>()
    return {
      play(pcm16, rate) {
        const ints = new Int16Array(pcm16)
        if (!ints.length) return
        const buffer = ctx.createBuffer(1, ints.length, rate)
        const data = buffer.getChannelData(0)
        for (let i = 0; i < ints.length; i++) data[i] = ints[i] / 0x8000
        const src = ctx.createBufferSource()
        src.buffer = buffer
        src.connect(ctx.destination)
        next = Math.max(next, ctx.currentTime)
        src.start(next)
        next += buffer.duration
        playing.add(src)
        src.onended = () => playing.delete(src)
      },
      flush() {
        for (const src of playing) src.stop()
        playing.clear()
        next = 0
      },
      close() {
        this.flush()
        void ctx.close()
      },
    }
  },
}
