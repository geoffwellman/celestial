import { Button } from "@ui-sdk/react/button"
import { Collapsible, CollapsiblePanel, CollapsibleTrigger } from "@ui-sdk/react/collapsible"
import { PageHelp } from "../pageHelp"
import { Field, FieldLabel } from "@ui-sdk/react/field"
import { Meter, MeterIndicator, MeterLabel, MeterTrack, MeterValue } from "@ui-sdk/react/meter"
import { SegmentedControl, SegmentedControlIndicator, SegmentedControlItem } from "@ui-sdk/react/segmented-control"
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { useEffect, useRef, useState } from "react"
import { dayOnly, dayTime, plural } from "../format"
import { ORDER, WITH, post, usd, useTalkStatus, type Check, readTranscript, type Draft, type Line, type News, type Recipient, type TalkProduct, type TalkRecord } from "../talk"
import { Markdown } from "../markdown"
import { useTalkSession } from "../talkSession"
import { useLocation } from "../router"
import { plainLine } from "./Agents"

const keyOf = (ws: string, name: string) => `${ws}/${name}`
const when = (at: string) => dayTime(at)
// how long a talk ran, start to end; the minutes it was granted are not that
const ran = (at: string, ended: string) => {
  const m = Math.round((Date.parse(ended) - Date.parse(at)) / 60000)
  return m < 1 ? "under a minute" : `${m} min`
}
// a reset day is a calendar date from cel: read at noon it is that date in any zone, and dayOnly gives its day alone
const resetDay = (day: string) => dayOnly(`${day}T12:00:00`)
const INSECURE = "Talk needs the microphone, which a browser opens only on an HTTPS page or on localhost. Open the dashboard over HTTPS to talk."

const who = (c: Check) => (c.provider === "openai" ? "OpenAI" : c.provider === "qwen" ? "Alibaba" : "Google")

// A talk's name is what was talked about, from its own record and nothing else: its first draft's title, else the first line
// of what the agent answered. Null when the record holds neither; the talk is then named by its date, never by its id.
const talkName = (t: TalkRecord) => {
  const draft = t.drafts[0]?.title.trim()
  if (draft) return draft
  const answer = t.news.find((n) => n.kind === "reply")?.text ?? t.reply?.text ?? ""
  // a reply opens with its talk's own id ("talk 0a1b2c3d: ..."), which the name leaves out
  return plainLine(answer).replace(/^talk [0-9a-f]{4,}:\s*/i, "") || null
}

function checkLine(c: Check) {
  if (c.ok) return `Last connection check ${when(c.at)}: ${who(c)} answered in ${((c.firstReplyMs ?? 0) / 1000).toFixed(1)} s${c.reply ? ` ("${c.reply.trim()}")` : ""}.`
  return `Last connection check ${when(c.at)} failed: ${c.line ?? "the voice model did not answer."}`
}

// what became of a draft the owner cancelled or replaced in the talk: it is never sent, though one that already went to the
// agent cannot be unsent, so the agent is told by a follow-up
function cancelledWords(d: Draft, word: string, agent: string) {
  if (!d.cancelled) return null
  const what = d.cancelled.replaced ? `Replaced by ${word} ${d.cancelled.replaced}` : "Cancelled"
  const maybe = d.cancelled.maybe || d.sending
  if (!d.sent && !maybe) return `${what} during the talk; not sent.`
  const told = d.told ? `a follow-up told ${agent}` : `${agent} has not been told yet`
  return d.sent ? `${what} after it was sent to ${agent} during the talk; ${told}.` : `${what} during the talk, when it may already have gone to ${agent}; ${told}.`
}

function Drafts({ drafts, empty, sentTo, word }: { drafts: Draft[]; empty: string; sentTo: string; word: string }) {
  if (!drafts.length) return <p className="empty">{empty}</p>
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
          {d.cancelled ? <p className="meta">{cancelledWords(d, word, sentTo)}</p> : d.sent && <p className="meta">Sent to {sentTo} during the talk.</p>}
        </li>
      ))}
    </ol>
  )
}

// what the agent has said into the talk, oldest first
function Said({ news }: { news: News[] }) {
  if (!news.length) return null
  return (
    <ol className="tk-talks" aria-label="Answers during the talk">
      {news.map((n) => (
        <li key={n.key}>
          <p className="meta">{n.kind === "reply" ? `${n.by} answered` : n.kind === "working" ? `${n.by} has started` : "No answer yet"}</p>
          {n.kind === "holding" ? <p>{n.text}</p> : <blockquote><Markdown text={n.text} /></blockquote>}
        </li>
      ))}
    </ol>
  )
}

// where a draft went: during the talk when the owner said yes to it, else
// with the rest when the talk ended, unless nothing was sent at all
function whereSent(t: TalkRecord, d: Draft, agent: string) {
  if (t.test) return "Kept here; a test talk is never sent."
  if (d.cancelled) return cancelledWords(d, WITH[t.to].draft, agent)
  if (d.sent) return `Sent to ${agent} during the talk, at ${when(d.sent)}.`
  if (t.sent) return `Sent to ${agent} when the talk ended.`
  return `Not sent to ${agent}.`
}

function TalkDetail({ talk, agent, kind }: { talk: TalkRecord; agent: string; kind: (typeof WITH)[Recipient] }) {
  const [lines, setLines] = useState<Line[] | null | undefined>(undefined)
  useEffect(() => {
    let alive = true
    void readTranscript(talk.ws, talk.id).then((l) => {
      if (alive) setLines(l)
    })
    return () => {
      alive = false
    }
  }, [talk.ws, talk.id])
  const answers = talk.news.filter((n) => n.kind === "reply")
  const said = answers.length ? answers.map((n) => n.text) : talk.reply ? [talk.reply.text] : []
  return (
    <div className="tk-open">
      <h4>Transcript</h4>
      {lines === undefined ? (
        <p className="meta">Reading the transcript.</p>
      ) : !lines?.length ? (
        <p className="meta">{lines === null ? "The transcript could not be read." : "Nothing was said."}</p>
      ) : (
        <ol className="tk-lines" aria-label={`Transcript of talk ${talk.id}`}>
          {lines.map((l, i) => (
            <li key={`${i}-${l.who}`} data-who={l.who}>
              <b>{l.who === "owner" ? "You" : kind.voice}</b> {l.text.trim()}
            </li>
          ))}
        </ol>
      )}
      <h4>{kind.drafts}</h4>
      {talk.drafts.length ? (
        <ol className="tk-drafts" aria-label={`${kind.drafts} of talk ${talk.id}`}>
          {talk.drafts.map((d) => (
            <li key={d.at + d.title}>
              <b>{d.title}</b>
              <p>{d.why}</p>
              <p className="meta">{whereSent(talk, d, agent)}</p>
            </li>
          ))}
        </ol>
      ) : (
        <p className="meta">None.</p>
      )}
      <h4>{agent}'s answers</h4>
      {said.length ? said.map((s, i) => <blockquote key={i}><Markdown text={s} /></blockquote>) : <p className="meta">{talk.test ? "A test talk has no answer." : "No answer yet."}</p>}
    </div>
  )
}

function Talks({ product }: { product: TalkProduct }) {
  return (
    <ol className="tk-talks">
      {product.talks.map((t) => {
        const w = WITH[t.to]
        const agent = w.name(product.name)
        // its answers that stand, as it gave them into the talk; a talk answered before there were any has the one
        const answers = t.news.filter((n) => n.kind === "reply")
        const begun = t.news.findLast((n) => n.kind === "working")
        return (
          <li key={t.id}>
            <Collapsible aria-label={`Talk ${t.id}`}>
              <p>
                <span className="tk-date meta">{dayOnly(t.at)}</span>
                <span className="tk-name">
                  <b>{talkName(t) ?? `Talk at ${when(t.at).slice(-5)}`}</b>
                  <span className="meta">
                    {t.test ? "test talk" : "talk"} with {agent}, {plural(t.drafts.length, w.draft)}
                    {t.ended ? `, ${ran(t.at, t.ended)}` : ""}
                  </span>
                </span>
                <CollapsibleTrigger className="tk-openbtn" aria-label={`Open talk ${t.id}`}>
                  Open
                </CollapsibleTrigger>
              </p>
              {answers.length ? (
                answers.map((n) => <blockquote key={n.key}><Markdown text={n.text} /></blockquote>)
              ) : t.reply ? (
                <blockquote><Markdown text={t.reply.text} /></blockquote>
              ) : !t.ended ? (
                <p className="meta">Still open, or the page closed before it ended.{begun ? ` ${begun.by} has started: ${begun.text}` : ""}</p>
              ) : t.test ? (
                <p className="meta">A test: kept here, never sent to {w.short}.</p>
              ) : t.sent ? (
                <p className="meta">{begun ? `Sent to ${agent}, which has started: ${begun.text}` : `Sent to ${agent}; no reply yet.`}</p>
              ) : (
                <p className="meta">Nothing was said, so nothing went to {w.short}.</p>
              )}
              <CollapsiblePanel>
                <TalkDetail talk={t} agent={agent} kind={w} />
              </CollapsiblePanel>
            </Collapsible>
          </li>
        )
      })}
    </ol>
  )
}

// every product's earlier talks, the one on the screen first
function Earlier({ products, first, all }: { products: TalkProduct[]; first: TalkProduct | null; all: boolean }) {
  const withTalks = products.filter((p) => p.talks.length)
  const ordered = [...withTalks.filter((p) => p === first), ...withTalks.filter((p) => p !== first)]
  if (!ordered.length) return <p className="empty">No talks yet{first ? ` about ${first.name}` : ""}.</p>
  return (
    <>
      {ordered.map((p) => (
        <div key={keyOf(p.ws, p.name)} className="tk-prod">
          <h3>{p.name}{all ? ` (${p.ws})` : ""}</h3>
          <Talks product={p} />
        </div>
      ))}
    </>
  )
}

// The Talk screen draws the page's one talk (talkSession.tsx) and starts and
// ends it; it holds none of it, so leaving this screen changes nothing.
export function Talk({ ws }: { ws: string }) {
  const status = useTalkStatus(ws)
  const session = useTalkSession()
  // the Agents screen's Talk opens this page with its recipient and product chosen (`?to=&product=`)
  const asked = useLocation().query
  const askedTo = asked.get("to")
  const [pick, setPick] = useState<string | null>(asked.get("product"))
  const [toPick, setToPick] = useState<Recipient | null>(askedTo === "lead" || askedTo === "orchestrator" || askedTo === "core" ? askedTo : null)
  const [voicePick, setVoicePick] = useState<string | null>(null)
  // what Check said, by the voice it checked: one voice's answer is never shown under another
  const [checks, setChecks] = useState<Record<string, string>>({})
  const { phase, lines, drafts, news, ended, said, unread, settled, dismiss } = session
  const refresh = status.refresh

  // a talk that was refused or has ended changed the list of talks and the spend
  const counted = useRef(settled)
  useEffect(() => {
    if (counted.current === settled) return
    counted.current = settled
    refresh()
  }, [settled, refresh])
  // what a talk said as it ended on its own is shown here, so the session
  // control need not keep saying it on the other screens
  useEffect(() => {
    if (unread) dismiss()
  }, [unread, dismiss])

  const data = status.data
  const products = data?.products ?? []
  const secure = window.isSecureContext
  const busy = phase !== "idle"
  // the talk on the screen: the live one, else the last one while its
  // transcript or its end still shows. A live talk keeps its own product,
  // whatever workspace the header shows
  const on = busy || ended || lines.length > 0 ? session.talk : null
  const live = busy ? session.talk : null
  const product = live
    ? (products.find((p) => keyOf(p.ws, p.name) === keyOf(live.ws, live.product)) ?? null)
    : (products.find((p) => keyOf(p.ws, p.name) === pick) ?? products.find((p) => p.lead) ?? products[0] ?? null)
  const choices = products.map((p) => ({ value: keyOf(p.ws, p.name), label: `${p.name}${ws === "all" ? ` (${p.ws})` : ""}${p.lead ? "" : ", no lead"}` }))
  if (live && !product) choices.push({ value: keyOf(live.ws, live.product), label: `${live.product} (${live.ws})` })
  const offered = product?.to ?? []
  const to = live ? live.to : toPick && offered.includes(toPick) ? toPick : (ORDER.find((r) => offered.includes(r)) ?? null)

  // the voice for the next talk: the owner's pick, else the box's own when it
  // can start, else the first that can
  const voices = data?.voices ?? []
  const voiceNow = voices.find((v) => v.name === voicePick) ?? voices.find((v) => v.name === data?.provider && v.configured) ?? voices.find((v) => v.configured) ?? voices.find((v) => v.name === data?.provider) ?? null

  const check = async () => {
    const key = voiceNow?.name ?? data?.provider ?? ""
    setChecks((c) => ({ ...c, [key]: "Opening a short real session with the voice model." }))
    const r = await post<Check>("check", voiceNow && voiceNow.name !== data?.provider ? { provider: voiceNow.name } : {})
    setChecks((c) => ({ ...c, [key]: r.ok ? checkLine(r.value) : r.line }))
    refresh()
  }

  const notices: string[] = []
  if (status.error) notices.push(`The dashboard server did not answer (${status.error}). Trying again.`)
  if (voiceNow ? !voiceNow.configured && (voiceNow.line || data?.line) : data?.line) notices.push((voiceNow?.line || data?.line) as string)
  if (!secure) notices.push(INSECURE)
  if (product && !product.lead) notices.push(`${product.name} has no lead, so a talk about it is with its orchestrator or core. For a lead, set lead: true on it in workspace.yaml and start it.`)
  if (said) notices.push(said)

  const budget = voiceNow?.budget ?? data?.budget
  const shownCheck = voiceNow ? (voiceNow.check ?? null) : data?.check
  const checking = checks[voiceNow?.name ?? data?.provider ?? ""] ?? null
  const voiceReady = voiceNow ? voiceNow.configured : !!data?.configured
  const canStart = !!product && !!to && voiceReady && secure && !busy
  // a talk starts with the voice the owner picked (none when it is the box's own voice)
  const provider = voiceNow && voiceNow.name !== data?.provider ? { provider: voiceNow.name } : {}
  // the talk on the screen is labelled by who it was started with; before one, by the choice
  const shown = WITH[on?.to ?? to ?? "lead"]
  const voice = `${shown.name(on?.product ?? product?.name ?? "")}'s voice`

  return (
    <div className="screen talk">
      <header className="screen-head">
        <h1 tabIndex={-1}>Talk</h1>
        <PageHelp page="Talk">
          <p>
          Talk an idea through by voice with a product's lead, its orchestrator, or core. The lead's voice reads that product's backlog, plan and spec pages and open pull requests, and drafts items; it never changes the backlog. It reads your open decision cards and records your answer once it has read the card and your option back and you say yes (never a decide-first card), says what is in flight, and sends your note to the lead or the builder. The orchestrator's voice reads the same product - its backlog, its pull requests with their review and CI, what is in flight and your decision cards about it - and changes nothing itself. Core's voice reads every workspace - products, agents, backlogs, pull requests, what is in flight and your decision cards - and changes nothing itself. What you ask for, the voice reads back; when you say yes it goes to the agent you are talking to at once, and what the agent answers is spoken here while the talk is open. When you end, the transcript and anything not yet sent go to that agent: a lead turns drafts into proposed items and ranks them, the orchestrator and core act on your requests with the authority they already have, and each replies here.
          </p>
          <p>
          Whichever you talk to, the voice recalls the product's recent talks and their replies.
          </p>
        </PageHelp>
        <p>Talk an idea through by voice.</p>
      </header>
      <div className="toolbar">
        {product && (
          <Field className="tk-to">
            <FieldLabel>Talk to</FieldLabel>
            <SegmentedControl value={to} disabled={busy} onValueChange={(v) => setToPick(v as Recipient | null)}>
              <SegmentedControlIndicator />
              {ORDER.map((r) => (
                <SegmentedControlItem key={r} value={r} disabled={!offered.includes(r)}>
                  {WITH[r].pick}
                </SegmentedControlItem>
              ))}
            </SegmentedControl>
          </Field>
        )}
        {choices.length > 0 && (
          <Select
            items={choices}
            value={live ? keyOf(live.ws, live.product) : product ? keyOf(product.ws, product.name) : null}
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
        {voices.length > 1 && (
          <Field className="tk-voice">
            <FieldLabel>Voice</FieldLabel>
            <SegmentedControl value={voiceNow?.name ?? null} disabled={busy} onValueChange={(v) => setVoicePick(v as string | null)}>
              <SegmentedControlIndicator />
              {voices.map((v) => (
                <SegmentedControlItem key={v.name} value={v.name} disabled={!v.configured}>
                  {v.label}
                </SegmentedControlItem>
              ))}
            </SegmentedControl>
          </Field>
        )}
        {busy ? (
          <Button className="tk-mic" data-live={phase === "live" || undefined} disabled={phase === "ending"} onClick={session.end}>
            End talk
          </Button>
        ) : (
          <Button
            className="tk-mic"
            disabled={!canStart}
            onClick={() => {
              if (product && to) session.start({ ws: product.ws, product: product.name, to, ...provider })
            }}
          >
            Start talking
          </Button>
        )}
      </div>
      <div role="status" className="notice">
        {notices.map((l) => (
          <p key={l}>{l}</p>
        ))}
      </div>
      {!on && !data ? (
        <p className="empty">{status.error ? "Couldn't read Talk's state from the dashboard server." : "Reading Talk's state."}</p>
      ) : !on && !products.length ? (
        <p className="empty">No workspace here builds a product yet.</p>
      ) : (
        <>
          <section className="panel tk-start" aria-labelledby="tk-start-h">
            <header>
              <h2 id="tk-start-h">Start a talk</h2>
              <p>Each agent has its own talk. Talking starts it with the voice picked above.</p>
            </header>
            {product ? (
              <ul className="tk-agents">
                {ORDER.filter((r) => offered.includes(r)).map((r) => {
                  const name = WITH[r].name(product.name)
                  const picked = r === to
                  // a row's Talk starts that agent with the voice picked, exactly as Start talking does for the Talk to choice
                  const start = () => {
                    setToPick(r)
                    session.start({ ws: product.ws, product: product.name, to: r, ...provider })
                  }
                  return (
                    <li key={r} data-picked={picked || undefined}>
                      <span>{name}</span>
                      <Button className={picked ? "primary" : undefined} aria-label={`Talk to ${name}`} disabled={!voiceReady || !secure || busy} onClick={start}>
                        Talk
                      </Button>
                    </li>
                  )
                })}
              </ul>
            ) : (
              <p className="empty">No agent to talk to yet.</p>
            )}
          </section>
          <section className="panel tk-earlier" aria-labelledby="tk-talks-h">
            <header>
              <h2 id="tk-talks-h">Earlier talks</h2>
              <p>By product, newest first. Open one for its transcript, what it drafted and where that went.</p>
            </header>
            <Earlier products={products} first={product} all={ws === "all"} />
          </section>
          {(busy || ended || lines.length > 0) && (
          <div className="tk-columns">
            <section className="panel" aria-labelledby="tk-transcript-h">
              <header>
                <h2 id="tk-transcript-h">Transcript</h2>
                <p>{ended ? `Talk ${ended.id}` : busy ? `Talk with ${voice}` : "Starts when you talk"}</p>
              </header>
              {lines.length ? (
                <ol className="tk-lines" aria-live="polite">
                  {lines.map((l, i) => (
                    <li key={`${i}-${l.who}`} data-who={l.who}>
                      <b>{l.who === "owner" ? "You" : shown.voice}</b> {l.text.trim()}
                    </li>
                  ))}
                </ol>
              ) : (
                <p className="empty">{busy ? "Say something; what you both say shows here." : "Nothing said yet."}</p>
              )}
            </section>
            <section className="panel" aria-labelledby="tk-drafts-h">
              <header>
                <h2 id="tk-drafts-h">{shown.drafts}</h2>
                <p>{shown.note}</p>
              </header>
              <Drafts drafts={drafts} empty={shown.empty} sentTo={shown.name(on?.product ?? product?.name ?? "")} word={shown.draft} />
              <Said news={news} />
            </section>
          </div>
          )}
          {ended && (
            <section className="panel" aria-labelledby="tk-sent-h">
              <header>
                <h2 id="tk-sent-h">After this talk</h2>
              </header>
              <div className="tk-pad">
                {ended.test ? (
                  <p>A test talk: kept on the dashboard's side and not sent to {WITH[ended.to].short}.</p>
                ) : ended.sent ? (
                  <p>
                    Sent to {WITH[ended.to].name(ended.product)} with {plural(ended.drafts.length, WITH[ended.to].draft)}
                    {ended.drafts.some((d) => d.sent) ? ` (${ended.drafts.filter((d) => d.sent).length} already sent during the talk)` : ""}; the transcript is kept in its folder. Its reply shows below when it comes.
                  </p>
                ) : (
                  <p>Nothing was said, so nothing went to {WITH[ended.to].short}.</p>
                )}
              </div>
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
                  Voice: {voiceNow?.label ?? data?.label}.{shownCheck ? ` ${checkLine(shownCheck)}` : " The connection has not been checked yet."}
                </p>
                <Button disabled={!(voiceNow ? voiceNow.configured : data?.configured) || busy || !!checking?.startsWith("Opening")} onClick={check}>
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
