import { Button } from "@ui-sdk/react/button"
import { PageHelp } from "../pageHelp"
import { Field, FieldLabel } from "@ui-sdk/react/field"
import { Input } from "@ui-sdk/react/input"
import { Meter, MeterIndicator, MeterLabel, MeterTrack, MeterValue } from "@ui-sdk/react/meter"
import { Attach } from "../attach"
import { Resizable, ResizableHandle, ResizablePanel } from "@ui-sdk/react/resizable"
import { Separator } from "@ui-sdk/react/separator"
import { Tabs, TabsList, TabsPanel, TabsTab } from "@ui-sdk/react/tabs"
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { Toggle, ToggleGroup } from "@ui-sdk/react/toggle"
import { useEffect, useRef, useState, type ReactNode } from "react"
import { ago, clock, plural } from "../format"
import { Boundary, RowBroken, hold, split, useBreakReports } from "../boundary"
import { productKey } from "../backlog"
import { TRIGGER } from "../pipelines"
import { Link, PRODUCT_PATH, hrefFor, navigate, useLocation } from "../router"
import {
  LIVE,
  SHARED,
  askOf,
  mailOf,
  sendMail,
  parseRunKey,
  runKey,
  sharedOwner,
  freshOf,
  sendFresh,
  sendStop,
  stopOf,
  usePane,
  useRun,
  useRuns,
  useShared,
  type LogEvent,
  type RecurringJob,
  type Run,
  type RunRef,
  type RunRow,
  type SharedAgent,
  type Step,
} from "../runs"
import { copyNote, heldWhile } from "../copied"
import { useListKeys } from "../listDetail"
import { NO_ANSWER, NOT_SURE_SENT, usePress } from "../press"
import { WIDE, useMedia } from "../media"

const usd = (n: number | null | undefined) => (n == null ? "-" : `$${n.toFixed(2)}`)

// 41 min, 1 h 12 min, 40 s
function span(secs: number | null | undefined) {
  if (secs == null) return "-"
  if (secs < 60) return `${Math.max(0, Math.round(secs))} s`
  const h = Math.floor(secs / 3600)
  const m = Math.round((secs % 3600) / 60)
  return h ? (m ? `${h} h ${m} min` : `${h} h`) : `${m} min`
}

// A handed-over value as text: a list by its items, an object by its fields.
function shown(v: unknown): string {
  if (v == null) return "-"
  if (typeof v === "string") return v
  if (Array.isArray(v)) return v.length ? v.map(shown).join("; ") : "none"
  if (typeof v === "object") {
    const o = v as Record<string, unknown>
    if (typeof o.text === "string") return [o.id, o.severity, o.text, o.place].filter((x) => typeof x === "string").join(" ")
    if (typeof o.outcome === "string") return `${o.id ?? ""} ${o.outcome}`.trim()
    return JSON.stringify(v)
  }
  return String(v)
}

const STATE_WORD: Record<Step["state"], string> = {
  pending: "next",
  queued: "queued",
  running: "running",
  returned: "done",
  failed: "failed",
  skipped: "skipped",
}

const whereOf = (s: Step) =>
  s.runs_on === "host" ? "host" : `sandbox · ${s.runs_on.sandbox} · ${s.runs_on.image} image${s.runs_on.size ? ` · ${s.runs_on.size}` : ""}`

// Who does the step, as the strip says it: the agent, the command or the
// decision.
function ownerOf(s: Step, product: string, shared: SharedAgent[]) {
  if (s.kind === "script") return s.run ?? "a command"
  if (s.kind === "decision") {
    if (s.decision?.call === "checkpoint") return `rules ${s.decision.rules} · ${s.decision.mode}`
    return "your decision card"
  }
  if (s.lifespan === "long-lived") {
    if (s.owner === "product-agent") return `${product} product agent`
    if (s.owner?.startsWith(SHARED)) return sharedOwner(s.owner, shared)
    return `${s.owner}, a recurring job`
  }
  return `one-time agent · ${s.runs_on === "host" ? "host" : `sandbox ${s.runs_on.sandbox}`}`
}

function metricsOf(s: Step) {
  if (s.state === "pending") return "not started"
  if (s.state === "queued" && s.queued) return `queued since ${clock(s.queued.since)}`
  if (s.state === "skipped") return "skipped"
  const parts = [`round ${s.rounds}${s.max_rounds ? ` of ${s.max_rounds}` : ""}`]
  if (s.active_secs) parts.push(span(s.active_secs))
  const v = s.verdicts.at(-1)
  if (v) parts.push(v.verdict)
  parts.push(usd(s.cost_usd))
  return parts.join(" · ")
}

function Life({ s }: { s: Step }) {
  if (s.kind !== "agent") return <span className="lifespan" data-rules="">{s.kind === "script" ? "command" : "rules"}</span>
  return (
    <span className="lifespan" data-long={s.lifespan === "long-lived" || undefined}>
      {s.lifespan === "long-lived" ? "long-lived" : "short-lived"}
    </span>
  )
}

// The run's own words for why it waits, from the move that sent it there.
function whyWaiting(run: Run) {
  const m = run.moves.at(-1)
  if (!m) return run.said
  if (m.reason) return m.reason
  if (m.rule != null) return `${m.from}'s rule next[${m.rule}] (${m.if}) sent it to ${m.to}`
  const failed = run.steps.find((s) => s.id === m.from && s.state === "failed")
  return failed?.reason ? `${failed.id} failed: ${failed.reason}` : run.said
}

function Banner({ run, ws }: { run: Run; ws: string }) {
  const card = run.status === "halted" ? run.halt_card : run.card
  const link = card ? (
    <Button render={<Link href={hrefFor("/inbox", ws, { card })} />}>Open its decision card</Button>
  ) : (
    <p>Its decision card has not been filed yet; the run engine files it on its next pass.</p>
  )
  if (run.status === "halted") {
    return (
      <section className="run-banner" data-kind="halted" aria-labelledby="run-banner-h">
        <h2 id="run-banner-h">Halted: its record has a problem</h2>
        {/* the problems themselves, once; run.halted repeats the first, so it
            is the words only for a halt with none (a card, or ended) */}
        {run.problems.length > 0 ? (
          <ul>
            {run.problems.map((p) => (
              <li key={p}>{p}</li>
            ))}
          </ul>
        ) : (
          <p>{run.halted}</p>
        )}
        <p>
          Nothing is written to it and no step of it runs until you acknowledge it. Only you can: fix or remove the bad lines in{" "}
          <code>{run.record}</code> by hand, then answer its card, repaired or end. No command repairs a record.
        </p>
        {link}
      </section>
    )
  }
  if (run.status !== "waiting" && run.status !== "parked") return null
  return (
    <section className="run-banner" data-kind={run.status} aria-labelledby="run-banner-h">
      <h2 id="run-banner-h">{run.status === "waiting" ? "Waiting on your decision" : "Parked with the product agent"}</h2>
      <p>{whyWaiting(run)}</p>
      {run.parked_at && <p>It reached {run.parked_at}.</p>}
      {link}
    </section>
  )
}

function LogLine({ e }: { e: LogEvent }) {
  const s = (k: string) => (typeof e[k] === "string" ? (e[k] as string) : e[k] == null ? "" : String(e[k]))
  let what: ReactNode = `${e.event.replace(/_/g, " ")}${e.step ? ` · ${s("step")}` : ""}`
  let why = ""
  switch (e.event) {
    case "moved":
      what = `${s("from")} → ${s("to")}`
      why = e.rule != null ? `rule: next[${s("rule")}] ${s("if")}` : e.limit ? `at ${s("limit")}` : e.reason ? s("reason") : "next step in the file"
      break
    case "decided":
      what = `your decision → ${s("to")}`
      why = s("note")
      break
    case "cost":
    case "late_cost":
      what = `${e.event === "cost" ? "cost" : "late bill"}${e.step ? ` · ${s("step")}` : ""} ${usd(Number(e.usd))}`
      why = s("note")
      break
    case "verdict":
      what = `verdict · ${s("step")} ${s("verdict")}`
      why = s("note")
      break
    case "card":
      what = `card filed · ${s("card")}`
      break
    case "acknowledged":
      what = `you accepted the record from seq ${s("from")}`
      why = s("note")
      break
    case "step_failed":
    case "step_skipped":
      why = s("reason")
      break
  }
  return (
    <tr>
      <td className="num meta">{clock(e.at)}</td>
      <td>{what}</td>
      <td className="meta">{why}</td>
    </tr>
  )
}

function StepDetails({ s, queued }: { s: Step; queued: string | null }) {
  const out = s.handover
  return (
    <div className="run-step">
      <h2>
        {s.name ?? s.id} · {STATE_WORD[s.state] === "next" ? "not started" : STATE_WORD[s.state]}
      </h2>
      {s.about && <p className="meta">{s.about}</p>}
      <dl className="kv">
        <dt>Kind</dt>
        <dd>
          {s.kind}
          {s.lifespan && `, ${s.lifespan}`}
          {s.kind === "decision" && s.decision?.call === "owner" && ", your decision card"}
        </dd>
        {s.agent && (
          <>
            <dt>Agent</dt>
            <dd>{s.agent}</dd>
          </>
        )}
        {s.run && (
          <>
            <dt>Command</dt>
            <dd>
              <code>{s.run}</code>
            </dd>
          </>
        )}
        <dt>Runs on</dt>
        <dd>{s.kind === "decision" ? "host, in the steward" : whereOf(s)}</dd>
        <dt>Timing</dt>
        <dd>
          {s.started_at ? `round ${s.rounds} started ${clock(s.started_at)}` : "not started"}
          {s.ended_at && s.state !== "running" && `, ended ${clock(s.ended_at)}`}
          {s.active_secs > 0 && ` · active ${span(s.active_secs)}`}
          {s.timeout_secs != null && ` · times out after ${span(s.timeout_secs)} a round`}
        </dd>
        <dt>Limits</dt>
        <dd>
          {[
            s.max_rounds ? `round ${s.rounds} of ${s.max_rounds}` : `${plural(s.rounds, "round")}, no limit of its own`,
            s.budget_usd != null ? `${usd(s.cost_usd)} of ${usd(s.budget_usd)}` : `${usd(s.cost_usd)} spent`,
          ].join(" · ")}
        </dd>
        {queued && (
          <>
            <dt>Its job</dt>
            <dd className="run-queue">
              {queued.split("\n").map((l) => (
                <div key={l}>{l}</div>
              ))}
            </dd>
          </>
        )}
        {s.reason && (
          <>
            <dt>{s.state === "skipped" ? "Skipped" : s.state === "failed" ? "Why it failed" : "Why"}</dt>
            <dd>{s.reason}</dd>
          </>
        )}
        {s.verdicts.length > 0 && (
          <>
            <dt>Verdicts</dt>
            <dd>
              {s.verdicts.map((v) => (
                <div key={`${v.at}/${v.verdict}/${v.by}`}>
                  {v.verdict}
                  {v.head && ` at ${v.head.slice(0, 7)}`} by {v.by}
                  {v.note && `: ${v.note}`}
                </div>
              ))}
            </dd>
          </>
        )}
      </dl>
      <h3>Handover in</h3>
      {s.takes.length ? (
        <table className="small fields" aria-label={`${s.id} takes`}>
          <tbody>
            {s.takes.map((f) => (
              <tr key={f.name}>
                <th scope="row">
                  {f.name}
                  <span className="meta">{f.type}</span>
                </th>
                <td>{f.from == null ? "not handed over yet" : shown(f.value)}</td>
                <td className="meta">{f.from == null ? "" : f.from === "input" ? "from the run's input" : `from ${f.from}`}</td>
              </tr>
            ))}
          </tbody>
        </table>
      ) : (
        <p className="meta">It takes no fields.</p>
      )}
      <h3>Handover out</h3>
      {s.returns.length ? (
        <table className="small fields" aria-label={`${s.id} returns`}>
          <tbody>
            {s.returns.map((f) => (
              <tr key={f.name}>
                <th scope="row">
                  {f.name}
                  <span className="meta">{f.type}</span>
                </th>
                <td>{out && f.name in out ? shown(out[f.name]) : s.state === "returned" ? "-" : "not yet"}</td>
              </tr>
            ))}
          </tbody>
        </table>
      ) : (
        <p className="meta">It returns no fields.</p>
      )}
      {s.next.length > 0 && (
        <>
          <h3>Its rules</h3>
          <ul className="rules">
            {s.next.map((r, i) => (
              <li key={`${i}/${r.if}`} data-back={r.back_edge || undefined}>
                next[{i}]: if {r.if}, to {r.to}
                {r.back_edge && ` - goes back${r.limit_key ? `, ${r.used} of ${r.may} (${r.limit_key})` : ""}`}
              </li>
            ))}
            <li className="meta">otherwise on to the next step; if it fails, to {s.unmatched}</li>
          </ul>
        </>
      )}
    </div>
  )
}

function Timeline({ run }: { run: Run }) {
  return (
    <section aria-labelledby="run-tl-h" className="run-timeline">
      <h3 id="run-tl-h">Run timeline</h3>
      {run.earlier > 0 && <p className="meta">{plural(run.earlier, "earlier event")} not shown</p>}
      <table className="small">
        <tbody>
          {run.log.map((e) => (
            <LogLine key={e.seq} e={e} />
          ))}
        </tbody>
      </table>
    </section>
  )
}

function Limits({ run }: { run: Run }) {
  const be = run.limits.back_edges
  return (
    <section aria-labelledby="run-limits-h" className="run-limits">
      <h3 id="run-limits-h">Run limits</h3>
      <Meter value={run.cost_usd} max={run.limits.budget_usd} format={() => `${usd(run.cost_usd)} of ${usd(run.limits.budget_usd)}`}>
        <MeterLabel>Budget</MeterLabel>
        <MeterValue />
        <MeterTrack>
          <MeterIndicator />
        </MeterTrack>
      </Meter>
      <Meter
        value={run.active_secs}
        max={run.limits.active_time_secs}
        format={() => `${span(run.active_secs)} of ${span(run.limits.active_time_secs)}`}
      >
        <MeterLabel>Active time</MeterLabel>
        <MeterValue />
        <MeterTrack>
          <MeterIndicator />
        </MeterTrack>
      </Meter>
      <p className="meta">
        {be ? `Back-edges with no limit of their own: ${be.used} of ${be.may}.` : "No run-wide back-edge limit: each back-edge has its own."}{" "}
        Reaching a limit parks the run as a decision card.
      </p>
    </section>
  )
}

function Box({ r, s }: { r: RunRef; s: Step }) {
  const [text, setText] = useState("")
  const [busy, setBusy] = useState(false)
  const [said, setSaid] = useState("")
  const { press } = usePress()
  return (
    <form
      className="run-box"
      onSubmit={async (event) => {
        event.preventDefault()
        const words = text.trim()
        if (!words || busy) return
        setBusy(true)
        setSaid(`Sending your message to ${s.agent}.`)
        const pressed = await press(`Sending your message to ${s.agent}.`, () => sendMail(r, s.id, words))
        setBusy(false)
        if (pressed.kind !== "answered" || pressed.sent.unknown) {
          setSaid(NOT_SURE_SENT)
          return
        }
        const res = mailOf(pressed.sent)
        if (res.ok) {
          setText("")
          setSaid(`Sent to ${s.agent}'s inbox as one message from you.`)
        } else setSaid(`Not sent: ${res.text}`)
      }}
    >
      <Field>
        <FieldLabel className="vh">Message to {s.agent}</FieldLabel>
        <Input
          value={text}
          onValueChange={setText}
          maxLength={4000}
          placeholder={`Write to ${s.agent} (sent to its inbox, never typed into its terminal)`}
        />
      </Field>
      <Button type="submit" disabled={!text.trim()} aria-disabled={busy || undefined} data-agent-confirm={`Sends your message to ${s.agent}'s inbox`}>
        Send
      </Button>
      <span role="status" className="meta">
        {said}
      </span>
    </form>
  )
}

function Terminal({ r, run, s }: { r: RunRef; run: Run; s: Step }) {
  const pane = usePane(r, s.id)
  const p = pane.data
  const live = run.status === "running" && run.at === s.id && s.state === "running"
  return (
    <div className="run-term">
      <div className="run-term-head">
        <b>
          {s.id} · run {run.id}
        </b>
        <span className="badge">{s.kind === "decision" ? "steward" : whereOf(s)}</span>
        <span className="spacer" />
        {p?.open && <Attach agent={p.agent} open={p.open} where={`${p.agent} is at step ${s.id}, in ${p.open.app} at ${p.open.target ?? "its window"}.`} />}
      </div>
      {s.state === "failed" && (s.kind === "script" ? <p className="meta">Its output in its last round: the last lines it wrote, stdout then stderr, redacted.</p> : <p className="meta">An agent step keeps no output file: its terminal below is all there is of what it wrote.</p>)}
      <div className="term" role="log" aria-label="Agent terminal" aria-live="off" tabIndex={0}>
        {p?.earlier ? <div className="d">{plural(p.earlier, "earlier line")} not shown</div> : null}
        {p?.text != null ? p.text : <div className="d">{p?.note ?? (pane.error ? `The terminal could not be read (${pane.error}).` : "Reading the terminal.")}</div>}
      </div>
      {live && s.kind === "agent" && s.agent ? (
        <Box r={r} s={s} />
      ) : (
        <p className="run-nobox meta">{s.kind === "agent" && s.agent ? `${s.agent} has no box: ${s.id} is not running.` : "No agent to write to for this step."}</p>
      )}
    </div>
  )
}

function RunView({ r, ws, product, focusOnLoad }: { r: RunRef; ws: string; product?: string; focusOnLoad: boolean }) {
  const feed = useRun(r)
  const run = feed.data
  const [selected, setSelected] = useState<string | null>(null)
  const [note, setNote] = useState("")
  const [announce, setAnnounce] = useState("")
  // the run's terminal sits beside its steps only on a wide screen; below that it sits under the step
  const wide = useMedia(WIDE)
  const seen = useRef<string | null>(null)
  const shared = useShared(!!run?.steps.some((s) => s.owner?.startsWith(SHARED)))
  // a run picked from the list takes focus to its heading once loaded; a run opened by its link does not
  const headingRef = useRef<HTMLHeadingElement>(null)
  const focused = useRef(false)
  useEffect(() => {
    if (!run || !focusOnLoad || focused.current) return
    focused.current = true
    headingRef.current?.focus()
  }, [run, focusOnLoad])
  useEffect(() => {
    if (!run) return
    if (seen.current && seen.current !== run.status) setAnnounce(`Run ${run.id} is now ${run.status}.`)
    seen.current = run.status
  }, [run?.status, run?.id, run])

  const heading = (
    <h1 tabIndex={-1} ref={headingRef}>
      Run {r.id}
      {run && askOf(run.input) && ` · ${askOf(run.input)}`}
    </h1>
  )
  const back = <Button render={<Link href={product ? hrefFor(PRODUCT_PATH, ws, { product, tab: "runs" }) : hrefFor("/runs", ws)} />}>All runs</Button>
  if (!run) {
    return (
      <div className="screen runs">
        <header className="screen-head run-head">
          <div>
            {back}
            {heading}
          </div>
        </header>
        <div role="status" className="notice">
          {feed.error ? <p>{feed.error.startsWith("404") ? `No such run: ${feed.error.slice(4)}` : `The dashboard server did not answer (${feed.error}). Trying again.`}</p> : <p>Reading the run.</p>}
        </div>
      </div>
    )
  }
  const current =
    run.steps.find((s) => s.id === selected) ??
    run.steps.find((s) => s.state === "failed") ??
    run.steps.find((s) => s.id === run.at) ??
    run.steps.findLast((s) => s.state !== "pending") ??
    run.steps[0]
  const round = current && run.at ? (run.steps.find((s) => s.id === run.at)?.rounds ?? 0) : 0
  return (
    <div className="screen runs">
      <header className="screen-head run-head">
        <div>
          {back}
          {heading}
          <p>
            {[
              run.product,
              ws === "all" ? run.ws : "",
              `started by ${run.start === "owner" ? "you" : run.start} at ${clock(run.created_at)}`,
              round ? `round ${round}` : "",
              `${usd(run.cost_usd)} so far`,
              `active ${span(run.active_secs)}`,
              `updated ${clock(run.read_at)}`,
            ]
              .filter(Boolean)
              .join(" · ")}
          </p>
        </div>
      </header>
      <div role="status" className="notice">
        {feed.error && <p>The dashboard server did not answer ({feed.error}). Showing the run as last read.</p>}
        {announce && <p>{announce}</p>}
      </div>
      <div className="run-now">
        <RunActions r={r} status={run.status} ask={askOf(run.input)} onNote={setNote} />
        <span role="status" className="meta">
          {note}
        </span>
      </div>
      <Banner run={run} ws={ws} />
      <Tabs value={current?.id ?? null} onValueChange={(v) => setSelected(v)}>
        <TabsList aria-label={`Steps of run ${run.id}`} className="run-strip">
          {run.steps.map((s) => (
            <TabsTab key={s.id} value={s.id} className="run-step-tab" data-state={STATE_WORD[s.state]}>
              <span className="k">
                <span className="dot" data-state={STATE_WORD[s.state]} aria-hidden="true" />
                {STATE_WORD[s.state]}
                <Life s={s} />
              </span>
              <span className="n">{s.name ?? s.id}</span>
              <span className="o">{ownerOf(s, run.product, shared.data?.agents ?? [])}</span>
              <span className="m">{metricsOf(s)}</span>
              {s.next.some((x) => x.back_edge) && (
                <span className="b">
                  {s.next
                    .filter((x) => x.back_edge)
                    .map((x) => `↩ ${x.if} → ${x.to}`)
                    .join(", ")}
                </span>
              )}
            </TabsTab>
          ))}
        </TabsList>
        <p className="run-legend meta">
          <span>
            <span className="dot" data-state="done" aria-hidden="true" /> done
          </span>
          <span>
            <span className="dot" data-state="running" aria-hidden="true" /> running
          </span>
          <span>
            <span className="dot" aria-hidden="true" /> not started
          </span>
          <span className="spacer" />
          {/* a halted run's problem is told once, in the banner */}
          <span>{run.status === "halted" ? "halted" : run.said}</span>
        </p>
        {run.steps.map((s) => (
          <TabsPanel key={s.id} value={s.id} className="run-panel">
            <Resizable className="run-split" orientation={wide ? "horizontal" : "vertical"} data-wide={wide || undefined}>
              <ResizablePanel defaultSize={wide ? 46 : 60} minSize={25} className="run-left">
                <StepDetails s={s} queued={run.at === s.id ? run.queued_said : null} />
                <Separator />
                <Timeline run={run} />
                <Separator />
                <Limits run={run} />
              </ResizablePanel>
              <ResizableHandle aria-label="Resize terminal" />
              <ResizablePanel minSize={25} className="run-right">
                <Terminal r={r} run={run} s={s} />
              </ResizablePanel>
            </Resizable>
          </TabsPanel>
        ))}
      </Tabs>
    </div>
  )
}

const STATUS_WORD: Record<string, string> = {
  new: "new",
  running: "running",
  waiting: "waiting on you",
  parked: "parked",
  done: "done",
  halted: "halted",
}

// `widget (alpha)`: a shared agent takes jobs from every workspace of the box
const whose = (x: { ws: string; product: string }) => `${x.product} (${x.ws})`
const LATEST = 3

function SharedAgentBox({ a, ws }: { a: SharedAgent; ws: string }) {
  const [all, setAll] = useState(false)
  const [open, setOpen] = useState(false)
  const id = `shared-${a.name}`
  const runLink = (x: { ws: string; product: string; run: string }) => (
    <Button className="run-link" render={<Link href={hrefFor("/runs", ws, { run: runKey({ ws: x.ws, product: x.product, id: x.run }) })} />}>
      {x.run}
    </Button>
  )
  const recent = all ? a.recent : a.recent.slice(0, LATEST)
  const waiting = a.queue.reduce((n, q) => n + q.waiting, 0)
  return (
    <article className="shared-agent" aria-labelledby={`${id}-h`}>
      <header className="shared-line">
        <h3 id={`${id}-h`}>
          {SHARED}
          {a.name}
        </h3>
        <span className="meta">
          {a.kind === "qa" ? `QA agent${a.focus ? `, focus ${a.focus}` : ""}` : "reviewer"}, {a.concurrency} at a time
        </span>
        {a.stopped ? (
          <span className="status" data-status="waiting">
            stopped by the owner at {clock(a.stopped.at)}
          </span>
        ) : (
          <span className="status" data-status={a.state === "taking jobs" ? "running" : "halted"}>
            {a.state}
          </span>
        )}
        <span className="meta">
          {a.jobs.length} working, {waiting} waiting
        </span>
        <Button aria-expanded={open} aria-controls={`${id}-body`} onClick={() => setOpen(!open)}>
          {open ? "Hide details" : "Details"}
        </Button>
      </header>
      {open && (
        <div className="shared-body" id={`${id}-body`}>
          {a.about && <p className="meta">{a.about}</p>}
          {a.stopped && (
            <p>
              {a.stopped.note && (
                <>
                  <span className="stop-note" style={{ overflowWrap: "anywhere" }}>
                    ("{a.stopped.note}")
                  </span>{" "}
                </>
              )}
              <span className="meta">
                It takes no job from any product until you start it again: <code>cel shared start {a.name}</code>
              </span>
            </p>
          )}
          {a.unread.map((u) => (
            <p key={u} className="shared-unread">
              Not read: {u}
            </p>
          ))}
          <h4>Working on now</h4>
          {a.jobs.length ? (
            <table className="small" aria-label={`${SHARED}${a.name} working on`}>
              <thead>
                <tr>
                  <th scope="col">Product</th>
                  <th scope="col">Run</th>
                  <th scope="col">Step</th>
                  <th scope="col">PR</th>
                  <th scope="col">Head</th>
                  <th scope="col">Since</th>
                </tr>
              </thead>
              <tbody>
                {a.jobs.map((j) => (
                  <tr key={`${j.ws}/${j.product}/${j.run}/${j.step}/${j.round}`}>
                    <th scope="row">{whose(j)}</th>
                    <td>{runLink(j)}</td>
                    <td>
                      {j.step}, round {j.round}
                    </td>
                    <td>{j.pr}</td>
                    <td>
                      <code>{j.head.slice(0, 7)}</code>
                    </td>
                    <td className="meta">
                      {j.state} {clock(j.since)}
                      {j.job && ` (${j.job})`}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          ) : (
            <p className="meta">No job running.</p>
          )}
          <h4>Waiting</h4>
          {a.queue.length ? (
            <table className="small" aria-label={`${SHARED}${a.name} waiting`}>
              <thead>
                <tr>
                  <th scope="col">Product</th>
                  <th scope="col" className="num">
                    Jobs
                  </th>
                  <th scope="col">The oldest since</th>
                </tr>
              </thead>
              <tbody>
                {a.queue.map((q) => (
                  <tr key={`${q.ws}/${q.product}`}>
                    <th scope="row">{whose(q)}</th>
                    <td className="num">{q.waiting}</td>
                    <td className="meta">{clock(q.oldest)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          ) : (
            <p className="meta">No job waiting.</p>
          )}
          <h4>Recent jobs</h4>
          {a.recent.length ? (
            <>
              <table className="small" id={`${id}-recent`} aria-label={`${SHARED}${a.name} recent jobs`}>
                <thead>
                  <tr>
                    <th scope="col">Product</th>
                    <th scope="col">Run</th>
                    <th scope="col">PR</th>
                    <th scope="col">Outcome</th>
                    <th scope="col">Ended</th>
                    <th scope="col" className="num">
                      Took
                    </th>
                  </tr>
                </thead>
                <tbody>
                  {recent.map((e) => (
                    <tr key={`${e.ws}/${e.product}/${e.run}/${e.step}/${e.round}`}>
                      <th scope="row">{whose(e)}</th>
                      <td>{runLink(e)}</td>
                      <td>{e.pr}</td>
                      <td>
                        {e.outcome}
                        {e.verdict && ` · ${e.verdict}`}
                        {e.why && <span className="meta">{e.why}</span>}
                      </td>
                      <td className="meta when">{ago(e.ended)}</td>
                      <td className="num">{span(e.took_secs)}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
              {a.recent.length > LATEST && (
                <Button aria-expanded={all} aria-controls={`${id}-recent`} onClick={() => setAll(!all)}>
                  {all ? `Show the latest ${LATEST}` : `Show all ${a.recent.length} ended jobs`}
                </Button>
              )}
            </>
          ) : (
            <p className="meta">No job has ended yet.</p>
          )}
        </div>
      )}
    </article>
  )
}

// The box's shared agents, as `cel shared list --json` says them: read
// only, as the owner alone stops and starts one, from his shell.
function SharedAgents({ ws }: { ws: string }) {
  const feed = useShared(true)
  const data = feed.data
  let line = ""
  if (feed.error) line = `Could not read the shared agents: the dashboard server did not answer (${feed.error}).`
  else if (copyNote(data)) line = copyNote(data) ?? ""
  else if (!data || data.loading.length) line = "Reading the shared agents."
  else if (data.error) line = `Could not read the shared agents: ${data.error}`
  else if (!data.agents.length) line = "No shared agents are declared on this box."
  return (
    <section className="shared" aria-labelledby="shared-h">
      <h2 id="shared-h">Shared agents</h2>
      <p className="meta">
        The box's agents any product's pipeline may name for a step: each takes its jobs from every workspace, a product at a time. You stop
        and start one from your shell (<code>cel shared stop</code>, <code>cel shared start</code>).
      </p>
      {line && <p className={feed.error || data?.error ? "shared-unread" : "empty"}>{line}</p>}
      {data?.agents.map((a) => (
        <SharedAgentBox key={a.name} a={a} ws={ws} />
      ))}
    </section>
  )
}

// `ws` is the page's workspace filter, which every link and pick keeps; `reads` the workspace whose runs are read -
// a product page's own product's, the Runs screen's the filter's. A run's page takes the list's place.
function RunList({ ws, reads, r, product, onStart }: { ws: string; reads: string; r: RunRef | null; product?: string; onStart?: () => void }) {
  const picked = useRef(false)
  const feed = useRuns(reads)
  const data = feed.data
  const root = useRef<HTMLDivElement>(null)
  const [note, setNote] = useState("")
  const [shows, setShows] = useState<Chip[]>([])
  const [chosen, setChosen] = useState("any")
  // a run whose workspace, product, status or key cannot be read is drawn as one line by its id; the others as usual
  const probed = split(data?.runs ?? [], (run) => [run.ws, run.product, run.status, runKey(run)], (run) => runKey(run))
  useBreakReports("a run", probed.faults)
  const scoped = data ? probed.sound.filter((run) => !product || productKey(run) === product) : []
  const productItems = [
    { value: "any", label: "Product: any" },
    ...(data?.products ?? [])
      .filter((p) => p.state === "read" && (!product || productKey(p) === product))
      .map((p) => ({ value: productKey(p), label: ws === "all" ? `${p.name} (${p.ws})` : p.name })),
  ]
  const pick = productItems.some((c) => c.value === chosen) ? chosen : "any"
  const byProduct = scoped.filter((run) => pick === "any" || productKey(run) === pick)
  const shown = byProduct.filter((run) => !shows.length || shows.some((c) => CHIP[c].holds(run.status)))
  // a run that cannot be read is kept to the workspace and product its neighbours are, where those can be read; one whose
  // workspace or product cannot be read is shown everywhere. Its status cannot be read, so no status filter holds it.
  const brokenShown = probed.broken.filter((run) =>
    hold(() => (reads === "all" || run.ws === reads) && (!product || productKey(run) === product) && (pick === "any" || productKey(run) === pick), true)
  )
  const jobs = (data?.recurring ?? []).filter((j) => (!product || productKey(j) === product) && (pick === "any" || productKey(j) === pick))
  const unread = (data?.products ?? []).filter((p) => p.jobs_read === false && (!product || productKey(p) === product) && (pick === "any" || productKey(p) === pick)).map((p) => p.name)
  const hrefOf = (key: string) =>
    product ? hrefFor(PRODUCT_PATH, ws, { product, tab: "runs", run: key }) : hrefFor("/runs", ws, { run: key })
  // the J and K keys walk the rows, on the list and on a run's page alike
  useListKeys({
    root,
    values: shown.map(runKey),
    value: r ? runKey(r) : null,
    select: (key) => {
      picked.current = true
      navigate(hrefOf(key), true)
    },
  })
  const lines: string[] = []
  if (feed.error) lines.push(`The dashboard server did not answer (${feed.error}). Trying again.`)
  // a copy says the box is read again, with its time, in the words copied.ts gives every page; else what is still read is named
  const copied = copyNote(data, "runs")
  if (copied) lines.push(copied)
  else if (data?.loading.length) lines.push("Still reading runs.")
  if (data?.refusal) lines.push(`${data.refusal} The runs are unknown until it is.`)
  else for (const u of data?.unavailable ?? []) lines.push(`Couldn't read ${u.slice("runs:".length) || "a workspace"}'s runs, so they are unknown.`)

  if (r) {
    return (
      <div ref={root}>
        <RunView key={runKey(r)} r={r} ws={ws} product={product} focusOnLoad={picked.current} />
      </div>
    )
  }

  const count = (c: Chip) => byProduct.filter((run) => CHIP[c].holds(run.status)).length
  const body = () => {
    if (!data) return !feed.error && <p className="empty">Reading runs.</p>
    const read = data.products.filter((p) => p.state === "read" && (!product || productKey(p) === product))
    const none = read.filter((p) => p.pipeline === "none")
    // a run that cannot be drawn counts as a run here: it is one the list has, and its line says so
    const empty = !scoped.length && !brokenShown.length
    return (
      <>
        {empty && read.length > 0 && !data.loading.length && (
          <p className="empty">
            No runs yet. A run is one change going through its product's pipeline: give it its ask in Give work above, or with{" "}
            <code>cel pipeline run start</code>, and the steward's run engine (<code>cel pipeline tick</code>) moves it.
          </p>
        )}
        {empty && !read.length && !data.loading.length && !data.unavailable.length && <p className="empty">No product here has a pipeline yet.</p>}
        {none.length > 0 && (
          <p className="meta">
            {none.map((p, i) => (
              <span key={productKey(p)}>
                {i > 0 && ", "}
                <Link href={hrefFor(PRODUCT_PATH, ws, { product: productKey(p), tab: "pipeline" })}>
                  {ws === "all" ? `${p.name} (${p.ws})` : p.name}
                </Link>
              </span>
            ))}{" "}
            {none.length === 1 ? "has" : "have"} no pipeline file, so {none.length === 1 ? "it has" : "they have"} no runs. A pipeline is written on
            its product's Pipeline tab.
          </p>
        )}
        {read
          .filter((p) => p.pipeline === "invalid")
          .map((p) => (
            <p key={`${p.ws}/${p.name}`} className="meta">
              {p.name}'s pipeline file does not validate ({plural(p.problems, "problem")}): <code>cel pipeline validate {p.name}</code>
            </p>
          ))}
        {!empty && !shown.length && !brokenShown.length && <p className="empty">None of the runs matches these filters.</p>}
        {(shown.length > 0 || brokenShown.length > 0) && (
          // the eight columns keep their width in their own scroll box; at a phone's width each run stacks
          <div className="table-scroll">
          <table className="run-table phone-stack" aria-label="Runs">
            <thead>
              <tr>
                <th scope="col">Product</th>
                <th scope="col">Ask</th>
                <th scope="col">Steps</th>
                <th scope="col">State</th>
                <th scope="col">Started by</th>
                <th scope="col" className="num">
                  Cost
                </th>
                <th scope="col" className="num">
                  Time
                </th>
                <th scope="col">
                  <span className="vh">Actions</span>
                </th>
              </tr>
            </thead>
            <tbody>
              {shown.map((run) => (
                <Boundary key={runKey(run)} where="a run" id={runKey(run)} answer={run} fallback={() => <tr><td colSpan={8}><RowBroken id={runKey(run)} reachable /></td></tr>}>
                  <RunTableRow
                    key={runKey(run)}
                    ws={ws}
                    run={run}
                    held={heldWhile(data, `runs:${run.ws}`) !== null}
                    href={hrefOf(runKey(run))}
                    onNote={setNote}
                    onOpen={() => {
                      picked.current = true
                    }}
                  />
                </Boundary>
              ))}
              {brokenShown.map((run, n) => (
                <tr key={`broken${n}`}>
                  <td colSpan={8}>
                    <RowBroken id={hold(() => runKey(run), hold(() => run.id, `run ${n + 1}`))} reachable />
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
          </div>
        )}
        {!empty && <p className="meta">Live runs first, then each product's {data.latest} latest finished ones.</p>}
      </>
    )
  }

  return (
    <div className="screen runs" ref={root}>
      {!product && (
        <header className="screen-head">
          <h1 tabIndex={-1}>Runs</h1>
          <PageHelp page="Runs">
            <p>
              Every run moving through a product's pipeline: where it is, what it has cost, and whether it waits on you. Open one for its step
              strip and the working agent's terminal.
            </p>
          </PageHelp>
          <p>
            Every pipeline run: where it is, what it cost, and what you can do about it.
            {data && ` Updated ${clock(data.at)}.`}
          </p>
        </header>
      )}
      <div role="status" className="notice">
        {lines.map((l) => (
          <p key={l}>{l}</p>
        ))}
        {note && <p>{note}</p>}
      </div>
      <div className="runs-bar">
        <ToggleGroup<Chip> aria-label="Show runs" className="runs-chips" multiple value={shows} onValueChange={(v) => setShows(v)}>
          {CHIPS.map((c) => (
            <Toggle key={c} value={c}>
              {CHIP[c].label} {count(c)}
            </Toggle>
          ))}
        </ToggleGroup>
        {!product && (
          <Select
            items={productItems}
            value={pick}
            onValueChange={(v) => {
              if (v) setChosen(String(v))
            }}
          >
            <SelectLabel className="vh">Product</SelectLabel>
            <SelectTrigger className="chip-select">
              <SelectValue placeholder="Product: any" />
            </SelectTrigger>
            <SelectContent>
              {productItems.map((c) => (
                <SelectItem key={c.value} value={c.value}>
                  {c.label}
                </SelectItem>
              ))}
            </SelectContent>
          </Select>
        )}
        {onStart && (
          <Button className="runs-start" onClick={onStart}>
            Start a run
          </Button>
        )}
      </div>
      {body()}
      <RecurringJobs jobs={jobs} ws={ws} loading={!data} unread={unread} />
      {!product && <SharedAgents ws={ws} />}
    </div>
  )
}

// Each chip keeps the runs its state holds; pressed together they keep the runs any of them holds.
type Chip = "active" | "needs" | "landed"
const CHIPS: Chip[] = ["active", "needs", "landed"]
const CHIP: Record<Chip, { label: string; holds: (status: string) => boolean }> = {
  active: { label: "Active", holds: (status) => LIVE(status) },
  needs: { label: "Needs you", holds: (status) => ["waiting", "parked", "halted"].includes(status) },
  landed: { label: "Landed", holds: (status) => status === "done" },
}

const DOT_WORD: Record<string, string> = {
  pending: "not started",
  queued: "queued",
  running: "running",
  returned: "done",
  failed: "failed",
  skipped: "skipped",
}

// A run's steps as a strip of dots in pipeline order, each in its state's colour, six at most and "+N" for the rest; a
// screen reader hears every step's words.
function RunDots({ steps }: { steps: string[] }) {
  if (!steps.length) return <span className="meta">-</span>
  const shown = steps.slice(0, 6)
  return (
    <span className="run-dots" role="img" aria-label={`Steps: ${steps.map((s) => DOT_WORD[s] ?? s).join(", ")}`}>
      {shown.map((s, i) => (
        <span key={i} className="dot" data-state={s === "returned" ? "done" : s} />
      ))}
      {steps.length > shown.length && <span className="run-dots-more">+{steps.length - shown.length}</span>}
    </span>
  )
}

// The pipelines' recurring jobs as cel's validate gives them. cel has no verb to switch one on or off, nor one that reads
// its last job, so the list is read-only and its Last column waits for cel.
function RecurringJobs({ jobs, ws, loading, unread }: { jobs: RecurringJob[]; ws: string; loading: boolean; unread: string[] }) {
  return (
    <section className="recurring" aria-labelledby="recurring-h">
      <h2 id="recurring-h">Recurring jobs</h2>
      {loading ? (
        <p className="empty">Reading the recurring jobs.</p>
      ) : jobs.length ? (
        <>
          <table className="small phone-stack" aria-label="Recurring jobs">
            <thead>
              <tr>
                <th scope="col">Product</th>
                <th scope="col">Job</th>
                <th scope="col">Trigger</th>
                <th scope="col">Last</th>
              </tr>
            </thead>
            <tbody>
              {jobs.map((j) => (
                <tr key={`${j.ws}/${j.product}/${j.id}`}>
                  <th scope="row">{ws === "all" ? `${j.product} (${j.ws})` : j.product}</th>
                  <td data-label="Job">
                    {j.id}
                    {j.about && <div className="meta">{j.about}</div>}
                  </td>
                  <td data-label="Trigger">{TRIGGER(j.trigger)}</td>
                  <td data-label="Last" className="meta">-</td>
                </tr>
              ))}
            </tbody>
          </table>
          <p className="meta">Read-only: cel has no verb to switch a recurring job on or off, and none that reads its last job.</p>
        </>
      ) : unread.length ? (
        <p className="empty">The recurring jobs of {unread.join(", ")} are not known: their pipeline file does not read (see Pipelines).</p>
      ) : (
        <p className="empty">No recurring jobs: every step's agent is the product agent's or made for the step.</p>
      )}
    </section>
  )
}

// One run's row: its ask opens its page, and its own Stop and Start fresh sit in the row, so the owner acts on a run
// without opening it. The state and the said line are cel's words. `held`: the row is from a copy, so both wait until its
// workspace's runs are read.
function RunTableRow({ ws, run, held, href, onNote, onOpen }: { ws: string; run: RunRow; held: boolean; href: string; onNote: (text: string) => void; onOpen: () => void }) {
  const ask = askOf(run.input)
  const said = run.said && run.said !== STATUS_WORD[run.status] ? run.said : ""
  return (
    <tr data-status={run.status}>
      <th scope="row">{ws === "all" ? `${run.product} (${run.ws})` : run.product}</th>
      <td className="run-ask">
        <Button render={<Link href={href} onClick={onOpen} />}>{ask || run.id}</Button>
        <div className="ro">{run.id}</div>
      </td>
      <td>
        <RunDots steps={run.steps} />
      </td>
      <td className="run-state">
        <span className="status" data-status={run.status}>
          {STATUS_WORD[run.status] ?? run.status}
        </span>
        {said && (
          <span className="said" title={said}>
            {said}
          </span>
        )}
      </td>
      <td data-label="Started by">{run.start === "owner" ? "you" : run.start || "-"}</td>
      <td data-label="Cost" className="num">{`${usd(run.cost_usd)} / ${usd(run.budget_usd)}`}</td>
      <td data-label="Time" className="num">{span(run.active_secs)}</td>
      <td>
        <RunActions r={{ ws: run.ws, product: run.product, id: run.id }} status={run.status} ask={ask} held={held} compact onNote={onNote} />
      </td>
    </tr>
  )
}

// Stop and Start fresh: the owner's own writes, through cel, which refuses an agent in its own words. Stop is
// offered for a run not done; Start fresh is the run's ask begun again as a new run, and needs one.
function RunActions({
  r,
  status,
  ask,
  held = false,
  compact = false,
  onNote,
}: {
  r: RunRef
  status: string
  ask: string
  held?: boolean
  compact?: boolean
  onNote: (text: string) => void
}) {
  const [busy, setBusy] = useState<"stop" | "fresh" | null>(null)
  const { press } = usePress()
  const act = async (what: "stop" | "fresh") => {
    if (busy !== null) return
    const words = what === "stop" ? `Stopping run ${r.id}.` : `Starting run ${r.id}'s ask again.`
    setBusy(what)
    onNote(words)
    const pressed = await press(words, () => (what === "stop" ? sendStop(r) : sendFresh(r, ask)))
    setBusy(null)
    if (pressed.kind !== "answered" || pressed.sent.unknown) {
      onNote(NO_ANSWER)
      return
    }
    onNote((what === "stop" ? stopOf(r, pressed.sent) : freshOf(pressed.sent)).text)
  }
  return (
    <span className="run-actions" data-compact={compact || undefined}>
      <Button disabled={held || !LIVE(status)} aria-disabled={busy !== null || undefined} aria-label={`Stop run ${r.id}`} data-agent-confirm={`Stops run ${r.id}: nothing more of it runs, and its open card is closed`} onClick={() => act("stop")}>
        {busy === "stop" ? "Stopping…" : "Stop"}
      </Button>{" "}
      <Button disabled={held || !ask} aria-disabled={busy !== null || undefined} aria-label={`Start fresh: run ${r.id}'s ask again`} data-agent-confirm={`Starts run ${r.id}'s ask again as a new run`} onClick={() => act("fresh")}>
        {busy === "fresh" ? "Starting…" : "Start fresh"}
      </Button>
    </span>
  )
}

export function Runs({ ws, reads = ws, product, onStart }: { ws: string; reads?: string; product?: string; onStart?: () => void }) {
  const { query } = useLocation()
  const requested = parseRunKey(query.get("run"))
  const r = requested && product && productKey(requested) !== product ? null : requested
  const bad = !!query.get("run") && !r
  useEffect(() => {
    if (bad) navigate(product ? hrefFor(PRODUCT_PATH, ws, { product, tab: "runs" }) : hrefFor("/runs", ws), true)
  }, [bad, ws, product])
  return <RunList ws={ws} reads={reads} r={r} product={product} onStart={onStart} />
}
