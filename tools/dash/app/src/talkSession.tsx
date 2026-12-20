import { createContext, useContext, useEffect, useMemo, useState, type ReactNode } from "react"
import { WITH, post, readTalk, type Draft, type Grant, type Line, type News, type Recipient, type Resumed, type TalkRecord, type ToolCall, type ToolResponse } from "./talk"
import { setTalkLive } from "./liveTalk"
import { show, shownOf } from "./talkShow"
import { AUDIO, PROVIDERS, type LiveSession, type Mic, type Player } from "./voice"

// THE ONE LIVE TALK OF THE PAGE. It is owned here, above the router (App
// mounts the provider), so no screen holds any of it: moving between screens,
// back and forward, and the workspace select only change what is drawn. A
// talk ends when End is pressed, when its minutes are up, when the page
// itself goes (pagehide), or when its connection drops and cannot be picked
// up - never because a screen unmounted.
export type Phase = "idle" | "connecting" | "live" | "reconnecting" | "ending"
export type Ended = TalkRecord & { line: string | null }

export interface TalkTarget {
  ws: string
  product: string
  to: Recipient
  // the voice for this talk, by name; the box's own when left out
  provider?: string
}

interface View {
  phase: Phase
  // who the talk on the page is with: the live one, else the last one
  talk: TalkTarget | null
  mic: boolean
  lines: Line[]
  drafts: Draft[]
  // what the agent has said into the talk, oldest first
  news: News[]
  said: string | null
  // `said` came of something he did not press End for, and no screen has shown it yet
  unread: boolean
  ended: Ended | null
  // goes up when the server's list of talks or the month's spend may have changed
  settled: number
}

export interface TalkSession extends View {
  start(target: TalkTarget): void
  end(): void
  dismiss(): void
}

export const RECONNECTING = "The connection to the voice dropped; reconnecting."
const TEST = "A test talk: the dashboard could not tell it came from you in a browser, so it stays here and never reaches an agent."
const CLOSED = "The voice closed the session, so the talk ended."
const SILENT = "The voice did not answer, so the talk did not start. Press Start talking again; if it keeps happening, use Check the connection."
// how often a live talk tells the server the page is still here
const ALIVE_MS = 30000
// how often a live talk asks what the agent has said since
const NEWS_MS = 4000
// what a tool call carries of the transcript (tools/dash/talk.mjs TAIL_LINES, TAIL_CHARS)
const TAIL_LINES = 8
const TAIL_CHARS = 1500
// a dropped talk tries to come back for this long, asking again this often
const RESUME_WINDOW_MS = 30000
const RESUME_RETRY_MS = 2000
// A voice connection, a talk's first or a way back in, that is not ready by
// then is closed by the page. A third of the window: the server allows three
// ways back in a talk (tools/dash/talk.mjs RESUMES_MAX), and a silent one
// must not hold the window against the next.
const READY_MS = RESUME_WINDOW_MS / 3
// a voice session that closes this near the talk's last minute ran out of time; it did not drop
const TIME_UP_SLACK_MS = 3000
// the end sent as the page goes must fit the browser's 64 KiB for a request that outlives it
const KEEPALIVE_MAX = 60000

const IDLE: View = { phase: "idle", talk: null, mic: false, lines: [], drafts: [], news: [], said: null, unread: false, ended: null, settled: 0 }

type Close = { code: number; reason: string }
// the one line for an end he did not ask for, from how the server ended it
type Why = (ended: Ended) => string

const micLine = (error: unknown) => {
  const name = typeof error === "object" && error !== null && "name" in error ? String(error.name) : ""
  if (name === "NotAllowedError" || name === "SecurityError") return "The microphone is blocked for this page, so the talk did not start. Allow the microphone for this site in the browser's address bar, then press Start talking again."
  if (name === "NotFoundError" || name === "OverconstrainedError") return "No microphone was found, so the talk did not start. Plug one in or switch it on, then press Start talking again."
  return "The microphone could not be opened, so the talk did not start. Close any other app that is using it, then press Start talking again."
}
const lost: Why = (e) => `The connection to the voice dropped and could not be restored, so the talk ended${e.sent ? ` and was sent to ${WITH[e.to].name(e.product)}` : ""}.`

function createSession(publish: (view: View) => void) {
  let view = IDLE
  // The workspace selector can change mid-talk. Keep the original target
  // with its grant for every poll, action and page-exit handoff.
  let grant: (Grant & { ws: string }) | null = null
  let live: LiveSession | null = null
  let mic: Mic | null = null
  let player: Player | null = null
  let handle: string | null = null
  let dropped: Close = { code: 1006, reason: "" }
  // which start this is, and which voice connection: one that was ended or
  // replaced while it waited finds another number and stands down
  let run = 0
  let link = 0
  let endsAt = 0
  let until = 0
  let timer: ReturnType<typeof setTimeout> | undefined
  let beat: ReturnType<typeof setInterval> | undefined
  let watch: ReturnType<typeof setInterval> | undefined
  // the news already put to the voice in this talk, by key
  const told = new Set<string>()
  let again: ReturnType<typeof setTimeout> | undefined
  let silent: ReturnType<typeof setTimeout> | undefined

  const set = (patch: Partial<View>) => {
    view = { ...view, ...patch }
    // the screens the voice opens poll faster while the talk is live
    setTalkLive(view.phase === "live" || view.phase === "reconnecting")
    publish(view)
  }

  // the microphone, the voice session and the speaker, all let go; whoever
  // calls this says the new phase
  const stop = () => {
    clearTimeout(timer)
    clearInterval(beat)
    clearInterval(watch)
    clearTimeout(again)
    clearTimeout(silent)
    link++
    mic?.stop()
    mic = null
    live?.close()
    live = null
    player?.close()
    player = null
    view = { ...view, mic: false }
  }

  const finish = async (close: Close | null, why?: Why) => {
    const g = grant
    if (!g || view.phase === "ending") return
    stop()
    set({ phase: "ending" })
    const r = await post<Ended>("end", { ws: g.ws, session: g.session, transcript: view.lines, close })
    // the page left while this was on its way: its own end went with it
    if (grant !== g) return
    grant = null
    set({
      phase: "idle",
      ended: r.ok ? r.value : null,
      said: !r.ok ? r.line : why ? why(r.value) : view.said,
      unread: !r.ok || !!why,
      settled: view.settled + 1,
    })
  }
  const timeUp = (minutes: number): Why => () => `This talk reached its ${minutes} minutes and ended; start another to go on.`

  const hear = (who: Line["who"], text: string) => {
    const all = view.lines
    const last = all[all.length - 1]
    set({ lines: last && last.who === who ? [...all.slice(0, -1), { who, text: last.text + text }] : [...all, { who, text }] })
  }

  // the end of what the page has heard goes with every call - its last
  // lines, each cut to its last characters, and how many lines it heard in
  // all - never the whole talk: the server records an answer by voice only
  // once it hears him say yes after the read-back
  const relay = async (calls: ToolCall[]): Promise<ToolResponse[]> => {
    const g = grant
    const all = view.lines
    const transcript = all.slice(-TAIL_LINES).map((l) => ({ who: l.who, text: l.text.slice(-TAIL_CHARS) }))
    const r = g ? await post<{ responses: ToolResponse[]; drafts: Draft[] }>("tool", { ws: g.ws, session: g.session, calls, transcript, heard: all.length }) : null
    if (!r || !r.ok) return calls.map((c) => ({ id: c.id, name: c.name, response: { error: r ? r.line : "This talk has ended." } }))
    set({ drafts: r.value.drafts })
    // THE VOICE SHOWS A SCREEN: show_screen's answer names the screen and the
    // thing on it, and the page opens it. Only an answer that carries `shown`
    // moves anything; the talk goes on whichever screen he is on.
    const talk = view.talk
    if (talk)
      for (const response of r.value.responses) {
        const shown = response.name === "show_screen" ? shownOf(response.response) : null
        if (shown) show(talk, shown)
      }
    return r.value.responses
  }

  // WHAT THE AGENT HAS SAID SINCE THE LAST LOOK - its answer, its word that
  // it has started, or the holding line for a slow one (tools/dash/talk.mjs
  // newsOf) - is put to the open voice session, each item once in the talk,
  // and the voice says it, whichever screen he is on. An item counts as told
  // only once the connection has taken it: while the connection is down, or
  // gone before the page has heard so, nothing is told, and what arrived
  // meanwhile is told once the talk is picked up. What was told before the
  // drop is not told again.
  const listen = async () => {
    const g = grant
    // nothing comes back before something was handed off
    if (!g || !view.drafts.some((d) => d.sent)) return
    const t = await readTalk(g.ws, g.session)
    if (!t || grant !== g) return
    if (t.news.map((n) => n.key).join() !== view.news.map((n) => n.key).join()) set({ news: t.news })
    if (view.phase !== "live" || !live) return
    const fresh = t.news.filter((n) => !told.has(n.key))
    if (!fresh.length) return
    if (live.say(fresh.map((n) => n.say).join("\n\n"))) for (const n of fresh) told.add(n.key)
  }

  // A DROPPED CONNECTION IS PICKED UP IN THE SAME TALK: the server mints a
  // fresh way in for this session (it reserves no spend again and the talk's
  // last minute does not move), and the voice carries on from the handle it
  // last gave. The microphone stays open meanwhile. A refusal, or no way back
  // inside the window, ends the talk the ordinary way.
  const resume = async () => {
    const g = grant
    if (!g || view.phase !== "reconnecting") return
    if (Date.now() >= until) return void finish(dropped, lost)
    if (navigator.onLine === false) {
      again = setTimeout(() => void resume(), RESUME_RETRY_MS)
      return
    }
    const r = await post<Resumed>("resume", { ws: g.ws, session: g.session, handle })
    if (grant !== g || view.phase !== "reconnecting") return
    if (r.ok) open({ ...g, connect: r.value.connect })
    // no answer, or the server could not reach the voice: the network may be on its way back
    else if (r.status === 0 || r.status >= 500) again = setTimeout(() => void resume(), RESUME_RETRY_MS)
    else void finish(dropped, lost)
  }

  const open = (g: Grant) => {
    const mine = ++link
    // a way back in after a drop, not a talk's first connection
    const back = view.phase === "reconnecting"
    let ready = false
    live = PROVIDERS[g.provider](g, {
      ready() {
        if (mine !== link) return
        ready = true
        clearTimeout(silent)
        set({ phase: "live" })
      },
      audio(pcm, rate) {
        if (mine === link) player?.play(pcm, rate)
      },
      interrupted() {
        if (mine === link) player?.flush()
      },
      heard(who, text) {
        if (mine === link) hear(who, text)
      },
      tools: relay,
      resumable(next) {
        if (mine === link) handle = next
      },
      closed(code, reason, drop) {
        if (mine !== link) return
        clearTimeout(silent)
        live = null
        const close = { code, reason }
        if (Date.now() >= endsAt - TIME_UP_SLACK_MS) void finish(null, timeUp(g.minutes))
        else if (!drop || !(ready || back)) void finish(close, (e) => e.line ?? CLOSED)
        else if (!handle) void finish(close, lost)
        else {
          dropped = close
          if (ready) {
            // a live connection went: the window to pick the talk up opens
            until = Date.now() + RESUME_WINDOW_MS
            player?.flush()
            set({ phase: "reconnecting" })
            void resume()
          }
          // a way back in that closed before it was ready waits a moment before the next
          else again = setTimeout(() => void resume(), RESUME_RETRY_MS)
        }
      },
    })
    // NOT READY IN TIME: a connection that opens and then says nothing would
    // hold the talk, microphone open, until its minutes ran out. The page
    // closes it - under another number first, so the close that follows is
    // not read as a fresh drop with a window of its own. A way back in is
    // then a pick-up that failed: asked for again while the window (which it
    // never outlasts) and the server allow, else the talk ends. A talk's
    // first connection has no way back in to ask for: the talk ends.
    silent = setTimeout(
      () => {
        link++
        live?.close()
        live = null
        if (back) void resume()
        else void finish(null, () => SILENT)
      },
      back ? Math.min(READY_MS, until - Date.now()) : READY_MS
    )
  }

  const start = async (target: TalkTarget) => {
    if (view.phase !== "idle") return
    const mine = ++run
    // read at the click: the server counts a talk as the owner's only when
    // the page says it is not driven by automation and was clicked by hand
    const hints = { webdriver: navigator.webdriver !== false, activated: navigator.userActivation?.hasBeenActive === true }
    handle = null
    told.clear()
    player = AUDIO.player()
    set({ phase: "connecting", talk: target, lines: [], drafts: [], news: [], said: null, unread: false, ended: null })
    // the microphone first: a talk whose microphone will not open asks the
    // server for nothing, so nothing is counted against the month
    let opened: Mic
    try {
      opened = await AUDIO.mic((chunk) => live?.sendAudio(chunk))
    } catch (error) {
      if (mine !== run) return
      stop()
      set({ phase: "idle", said: micLine(error), unread: true })
      return
    }
    if (mine !== run) return opened.stop()
    mic = opened
    set({ mic: true })
    const r = await post<Grant>("grant", { ws: target.ws, product: target.product, to: target.to, ...(target.provider ? { provider: target.provider } : {}), ...hints })
    if (mine !== run) {
      // ended while the server was granting it: that talk is ended there too
      if (r.ok) void post("end", { ws: target.ws, session: r.value.session, transcript: [], close: null })
      return
    }
    if (!r.ok) {
      stop()
      set({ phase: "idle", said: r.line, unread: true, settled: view.settled + 1 })
      return
    }
    const g = { ...r.value, ws: target.ws }
    grant = g
    endsAt = Date.now() + g.minutes * 60000
    if (g.test) set({ said: TEST })
    if (!PROVIDERS[g.provider]) return void finish(null, () => `This dashboard build cannot talk to ${g.label}: update it (cel update).`)
    open(g)
    timer = setTimeout(() => void finish(null, timeUp(g.minutes)), g.minutes * 60000)
    // the page is still here, with what it has heard: a talk whose page dies
    // without a word still reaches the agent it was with (the server's sweep)
    beat = setInterval(() => void post("alive", { ws: g.ws, session: g.session, transcript: view.lines }), ALIVE_MS)
    watch = setInterval(() => void listen(), NEWS_MS)
  }

  const end = () => {
    if (grant) return void finish(null)
    if (view.phase !== "connecting") return
    // before the server granted anything: the start stands down
    run++
    stop()
    set({ phase: "idle" })
  }

  // THE PAGE IS GOING (a closed tab, a reload, a link out of the app): the
  // end goes with it, in a request the browser finishes after the page is
  // gone. A transcript too long for such a request is left out, and the server
  // hands over what the last alive beat carried. A page that dies without
  // this (a crash, a lost network) is the server's sweep's to end.
  const leave = () => {
    const g = grant
    grant = null
    run++
    stop()
    if (g) {
      const whole = { ws: g.ws, session: g.session, transcript: view.lines, close: null }
      const fits = new TextEncoder().encode(JSON.stringify(whole)).length <= KEEPALIVE_MAX
      void post("end", fits ? whole : { ...whole, transcript: [] }, true)
    }
    if (view.phase !== "idle") set({ phase: "idle" })
  }

  return {
    start: (target: TalkTarget) => void start(target),
    end,
    dismiss: () => set({ unread: false }),
    leave,
    // the owner itself is unmounted: nothing may keep the microphone
    dispose: () => {
      setTalkLive(false)
      grant = null
      run++
      stop()
    },
  }
}

const Session = createContext<TalkSession | null>(null)

export function TalkSessionProvider({ children }: { children: ReactNode }) {
  const [view, setView] = useState(IDLE)
  const [core] = useState(() => createSession(setView))
  useEffect(() => {
    window.addEventListener("pagehide", core.leave)
    return () => {
      window.removeEventListener("pagehide", core.leave)
      core.dispose()
    }
  }, [core])
  const session = useMemo(() => ({ ...view, start: core.start, end: core.end, dismiss: core.dismiss }), [view, core])
  return <Session value={session}>{children}</Session>
}

export function useTalkSession() {
  const session = useContext(Session)
  if (!session) throw new Error("the talk session is read under TalkSessionProvider")
  return session
}
