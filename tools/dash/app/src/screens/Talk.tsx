import { Button } from "@ui-sdk/react/button"
import { Meter, MeterIndicator, MeterLabel, MeterTrack, MeterValue } from "@ui-sdk/react/meter"
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { useEffect, useRef, useState } from "react"
import { plural } from "../format"
import {
  post,
  usd,
  useTalkStatus,
  type Check,
  type Draft,
  type Grant,
  type Line,
  type TalkProduct,
  type TalkRecord,
  type ToolCall,
  type ToolResponse,
} from "../talk"
import { AUDIO, PROVIDERS, type LiveSession, type Mic, type Player } from "../voice"

type Phase = "idle" | "connecting" | "live" | "ending"
type Ended = TalkRecord & { line: string | null }

const key = (p: { ws: string; name: string }) => `${p.ws}/${p.name}`
const when = (at: string) => new Date(at).toLocaleString([], { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" })
const resetDay = (day: string) => new Date(`${day}T00:00:00Z`).toLocaleDateString([], { day: "numeric", month: "long", year: "numeric", timeZone: "UTC" })
const TEST = "A test talk: the dashboard could not tell it came from you in a browser, so it stays here and never reaches the lead."
const INSECURE = "Talk needs the microphone, which a browser opens only on an HTTPS page or on localhost. Open the dashboard over HTTPS to talk."
// how often a live talk tells the server the page is still here
const ALIVE_MS = 30000
// what a tool call carries of the transcript (tools/dash/talk.mjs TAIL_LINES, TAIL_CHARS)
const TAIL_LINES = 8
const TAIL_CHARS = 1500

function checkLine(c: Check) {
  if (c.ok) return `Last connection check ${when(c.at)}: Google answered in ${((c.firstReplyMs ?? 0) / 1000).toFixed(1)} s${c.reply ? ` ("${c.reply.trim()}")` : ""}.`
  return `Last connection check ${when(c.at)} failed: ${c.line ?? "the voice model did not answer."}`
}

function Drafts({ drafts }: { drafts: Draft[] }) {
  if (!drafts.length) return <p className="empty">No drafts yet. Ask the voice to draft an item when you settle on something worth building.</p>
  return (
    <ol className="tk-drafts">
      {drafts.map((d) => (
        <li key={d.at + d.title}>
          <b>{d.title}</b>
          <p>{d.why}</p>
          {d.criteria.length > 0 && (
            <ul>
              {d.criteria.map((c) => (
                <li key={c}>{c}</li>
              ))}
            </ul>
          )}
        </li>
      ))}
    </ol>
  )
}

function Talks({ product }: { product: TalkProduct }) {
  if (!product.talks.length) return <p className="empty">No talks about {product.name} yet.</p>
  return (
    <ol className="tk-talks">
      {product.talks.map((t) => (
        <li key={t.id}>
          <p>
            <b>{when(t.at)}</b> <span className="meta">{t.test ? "test talk" : "talk"} {t.id}, {plural(t.drafts.length, "draft")}</span>
          </p>
          {t.reply ? (
            <blockquote>{t.reply.text}</blockquote>
          ) : !t.ended ? (
            <p className="meta">Still open, or the page closed before it ended.</p>
          ) : t.test ? (
            <p className="meta">A test: kept here, never sent to the lead.</p>
          ) : t.sent ? (
            <p className="meta">Sent to {product.name}-lead; no reply yet.</p>
          ) : (
            <p className="meta">Nothing was said, so nothing went to the lead.</p>
          )}
        </li>
      ))}
    </ol>
  )
}

export function Talk({ ws }: { ws: string }) {
  const status = useTalkStatus(ws)
  const [pick, setPick] = useState<string | null>(null)
  const [phase, setPhase] = useState<Phase>("idle")
  const [lines, setLines] = useState<Line[]>([])
  const [drafts, setDrafts] = useState<Draft[]>([])
  const [said, setSaid] = useState<string | null>(null)
  const [ended, setEnded] = useState<Ended | null>(null)
  const [checking, setChecking] = useState<string | null>(null)
  const grant = useRef<Grant | null>(null)
  const live = useRef<LiveSession | null>(null)
  const mic = useRef<Mic | null>(null)
  const player = useRef<Player | null>(null)
  const heard = useRef<Line[]>([])
  const ending = useRef(false)
  const timer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined)
  const beat = useRef<ReturnType<typeof setInterval> | undefined>(undefined)

  const data = status.data
  const products = data?.products ?? []
  const product = products.find((p) => key(p) === pick) ?? products.find((p) => p.lead) ?? products[0] ?? null
  const secure = window.isSecureContext
  const choices = products.map((p) => ({ value: key(p), label: `${p.name}${ws === "all" ? ` (${p.ws})` : ""}${p.lead ? "" : ", no lead"}` }))

  const stopAudio = () => {
    clearTimeout(timer.current)
    clearInterval(beat.current)
    mic.current?.stop()
    mic.current = null
    live.current?.close()
    live.current = null
    player.current?.close()
    player.current = null
  }

  const finish = async (close: { code: number; reason: string } | null) => {
    const g = grant.current
    if (!g || ending.current) return
    ending.current = true
    stopAudio()
    setPhase("ending")
    const r = await post<Ended>("end", { session: g.session, transcript: heard.current, close })
    if (r.ok) {
      setEnded(r.value)
      if (r.value.line) setSaid(r.value.line)
    } else setSaid(r.line)
    grant.current = null
    ending.current = false
    setPhase("idle")
    status.refresh()
  }

  // leaving the screen mid-talk ends it, so the lead still gets what was said
  useEffect(() => () => void finish(null), [])

  const hear = (who: Line["who"], text: string) => {
    const all = heard.current
    const last = all[all.length - 1]
    const next = last && last.who === who ? [...all.slice(0, -1), { who, text: last.text + text }] : [...all, { who, text }]
    heard.current = next
    setLines(next)
  }

  // the end of what the page has heard goes with every call - its last
  // lines, each cut to its last characters, and how many lines it heard in
  // all - never the whole talk: the server records an answer by voice only
  // once it hears him say yes after the read-back
  const relay = async (calls: ToolCall[]): Promise<ToolResponse[]> => {
    const g = grant.current
    const all = heard.current
    const transcript = all.slice(-TAIL_LINES).map((l) => ({ who: l.who, text: l.text.slice(-TAIL_CHARS) }))
    const r = g ? await post<{ responses: ToolResponse[]; drafts: Draft[] }>("tool", { session: g.session, calls, transcript, heard: all.length }) : null
    if (!r || !r.ok) return calls.map((c) => ({ id: c.id, name: c.name, response: { error: r ? r.line : "This talk has ended." } }))
    setDrafts(r.value.drafts)
    return r.value.responses
  }

  const start = async () => {
    if (!product) return
    // read at the click: the server counts a talk as the owner's only when
    // the page says it is not driven by automation and was clicked by hand
    const hints = { webdriver: navigator.webdriver !== false, activated: navigator.userActivation?.hasBeenActive === true }
    setSaid(null)
    setEnded(null)
    setLines([])
    setDrafts([])
    heard.current = []
    player.current = AUDIO.player()
    setPhase("connecting")
    try {
      mic.current = await AUDIO.mic((chunk) => live.current?.sendAudio(chunk))
    } catch (error) {
      stopAudio()
      setPhase("idle")
      setSaid(`The microphone did not open (${error instanceof Error ? error.message : String(error)}). Allow it for this page, then try again.`)
      return
    }
    const r = await post<Grant>("grant", { ws: product.ws, product: product.name, ...hints })
    if (!r.ok) {
      stopAudio()
      setPhase("idle")
      setSaid(r.line)
      status.refresh()
      return
    }
    grant.current = r.value
    if (r.value.test) setSaid(TEST)
    const open = PROVIDERS[r.value.provider]
    if (!open) {
      setSaid(`This dashboard build cannot talk to ${r.value.label}: update it (cel update).`)
      void finish(null)
      return
    }
    live.current = open(r.value, {
      ready: () => setPhase("live"),
      audio: (pcm, rate) => player.current?.play(pcm, rate),
      interrupted: () => player.current?.flush(),
      heard: hear,
      tools: relay,
      closed: (code, reason) => void finish({ code, reason }),
    })
    timer.current = setTimeout(() => {
      setSaid(`This talk reached its ${r.value.minutes} minutes and ended; start another to go on.`)
      void finish(null)
    }, r.value.minutes * 60000)
    // the page is still here, with what it has heard: a talk whose tab is
    // closed without End still reaches the lead (the server's sweep)
    const session = r.value.session
    beat.current = setInterval(() => void post("alive", { session, transcript: heard.current }), ALIVE_MS)
  }

  const check = async () => {
    setChecking("Opening a short real session with the voice model.")
    const r = await post<Check>("check", {})
    setChecking(r.ok ? checkLine(r.value) : r.line)
    status.refresh()
  }

  const notices: string[] = []
  if (status.error) notices.push(`The dashboard server did not answer (${status.error}). Trying again.`)
  if (data?.line) notices.push(data.line)
  if (!secure) notices.push(INSECURE)
  if (product && !product.lead) notices.push(`${product.name} has no lead to hand a talk to: set lead: true on it in workspace.yaml and start it.`)
  if (said) notices.push(said)

  const budget = data?.budget
  const busy = phase !== "idle"
  const canStart = !!product && product.lead && !!data?.configured && secure && !busy

  return (
    <div className="screen talk">
      <header className="screen-head">
        <h1 tabIndex={-1}>Talk</h1>
        <p>
          Talk an idea through with a product's lead by voice. The voice reads that product's backlog, plan and spec pages and open pull requests, and drafts items; it never changes the backlog. It reads your open decision cards and records your answer once it has read the card and your option back and you say yes (never a decide-first card), says what is in flight, and sends your note to the lead or the builder. When you end, the transcript and the drafts go to the product's lead, which turns them into proposed items, ranks them and replies here.
        </p>
      </header>
      <div className="toolbar">
        {products.length > 0 && (
          <Select
            items={choices}
            value={product ? key(product) : null}
            disabled={busy}
            onValueChange={(value) => {
              if (value) setPick(value)
            }}
          >
            <SelectLabel>Product</SelectLabel>
            <SelectTrigger>
              <SelectValue />
            </SelectTrigger>
            <SelectContent>
              {choices.map((c) => (
                <SelectItem key={c.value} value={c.value}>
                  {c.label}
                </SelectItem>
              ))}
            </SelectContent>
          </Select>
        )}
        {phase === "idle" ? (
          <Button className="tk-mic" disabled={!canStart} onClick={start}>
            Start talking
          </Button>
        ) : (
          <Button className="tk-mic" data-live={phase === "live" || undefined} disabled={phase === "ending"} onClick={() => finish(null)}>
            End talk
          </Button>
        )}
        <span className="tk-phase" role="status">
          {phase === "connecting" ? "Connecting to the voice model" : phase === "live" ? `Listening: talking with ${product?.name ?? "the"}-lead's voice` : phase === "ending" ? "Sending the talk to the lead" : ""}
        </span>
      </div>
      <div role="status" className="notice">
        {notices.map((l) => (
          <p key={l}>{l}</p>
        ))}
      </div>
      {!data ? (
        <p className="empty">{status.error ? "Couldn't read Talk's state from the dashboard server." : "Reading Talk's state."}</p>
      ) : !products.length ? (
        <p className="empty">No workspace here builds a product yet.</p>
      ) : (
        <>
          <div className="tk-columns">
            <section className="panel" aria-labelledby="tk-transcript-h">
              <header>
                <h2 id="tk-transcript-h">Transcript</h2>
                <p>{ended ? `Talk ${ended.id}` : busy ? `Talk with ${product?.name}-lead's voice` : "Starts when you talk"}</p>
              </header>
              {lines.length ? (
                <ol className="tk-lines" aria-live="polite">
                  {lines.map((l, i) => (
                    <li key={`${i}-${l.who}`} data-who={l.who}>
                      <b>{l.who === "owner" ? "You" : "Lead's voice"}</b> {l.text.trim()}
                    </li>
                  ))}
                </ol>
              ) : (
                <p className="empty">{busy ? "Say something; what you both say shows here." : "Nothing said yet."}</p>
              )}
            </section>
            <section className="panel" aria-labelledby="tk-drafts-h">
              <header>
                <h2 id="tk-drafts-h">Drafts</h2>
                <p>For the lead to add; nothing here is in the backlog yet.</p>
              </header>
              <Drafts drafts={drafts} />
            </section>
          </div>
          {ended && (
            <section className="panel" aria-labelledby="tk-sent-h">
              <header>
                <h2 id="tk-sent-h">After this talk</h2>
              </header>
              <div className="tk-pad">
                {ended.test ? (
                  <p>A test talk: kept on the dashboard's side and not sent to the lead.</p>
                ) : ended.sent ? (
                  <p>
                    Sent to {ended.product}-lead with {plural(ended.drafts.length, "draft")}; the transcript is kept in its folder. Its reply shows below when it comes.
                  </p>
                ) : (
                  <p>Nothing was said, so nothing went to the lead.</p>
                )}
              </div>
            </section>
          )}
          {product && (
            <section className="panel" aria-labelledby="tk-talks-h">
              <header>
                <h2 id="tk-talks-h">Talks about {product.name} and the lead's replies</h2>
              </header>
              <Talks product={product} />
            </section>
          )}
          {budget && (
            <section className="panel tk-budget" aria-labelledby="tk-budget-h">
              <header>
                <h2 id="tk-budget-h">Spend and connection</h2>
              </header>
              <div className="tk-pad">
                <Meter value={Math.min(budget.used, budget.cap)} max={budget.cap || 1} getValueLabel={() => `${usd(budget.used)} of ${usd(budget.cap)}`}>
                  <MeterLabel>This month's voice spend</MeterLabel>
                  <MeterValue>
                    {usd(budget.used)} of {usd(budget.cap)}
                  </MeterValue>
                  <MeterTrack>
                    <MeterIndicator />
                  </MeterTrack>
                </Meter>
                <p className="meta">
                  Counted when a talk starts, at USD {budget.rate.toFixed(3)} a minute for its {budget.session_minutes} minutes ({usd(budget.session_usd)}), and settled to the minutes used when it ends. Resets {resetDay(budget.resets)}. Rate: {budget.rate_source}.
                </p>
                <p className="meta">
                  Voice: {data.label}.{data.check ? ` ${checkLine(data.check)}` : " The connection has not been checked yet."}
                </p>
                <Button disabled={!data.configured || busy || !!checking?.startsWith("Opening")} onClick={check}>
                  Check the connection
                </Button>
                <p className="meta">Opens a short real session and waits for a reply; counted as two minutes.</p>
                {checking && <p role="status">{checking}</p>}
              </div>
            </section>
          )}
        </>
      )}
    </div>
  )
}
