import { Button } from "@ui-sdk/react/button"
import { PageHelp } from "../pageHelp"
import { Field, FieldLabel } from "@ui-sdk/react/field"
import { Input } from "@ui-sdk/react/input"
import { Meter, MeterIndicator, MeterLabel, MeterTrack, MeterValue } from "@ui-sdk/react/meter"
import { Popover, PopoverContent, PopoverDescription, PopoverTitle, PopoverTrigger } from "@ui-sdk/react/popover"
import { Resizable, ResizableHandle, ResizablePanel } from "@ui-sdk/react/resizable"
import { Separator } from "@ui-sdk/react/separator"
import { Tabs, TabsList, TabsPanel, TabsTab } from "@ui-sdk/react/tabs"
import { useEffect, useRef, useState, type ReactNode } from "react"
import { ago, clock, plural } from "../format"
import { productKey } from "../backlog"
import { Link, PRODUCT_PATH, hrefFor, navigate, useLocation } from "../router"
import {
  SHARED,
  askOf,
  mail,
  parseRunKey,
  runKey,
  sharedOwner,
  usePane,
  useRun,
  useRuns,
  useShared,
  type LogEvent,
  type Run,
  type RunRef,
  type RunRow,
  type SharedAgent,
  type Step,
} from "../runs"
import { ListDetail } from "../listDetail"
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
            <dt>{s.state === "skipped" ? "Skipped" : "Why"}</dt>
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
  return (
    <form
      className="run-box"
      onSubmit={async (event) => {
        event.preventDefault()
        const words = text.trim()
        if (!words || busy) return
        setBusy(true)
        const res = await mail(r, s.id, words)
        setBusy(false)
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
      <Button type="submit" disabled={busy || !text.trim()} data-agent-confirm={`Sends your message to ${s.agent}'s inbox`}>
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
        {p?.open && (
          <Popover>
            <PopoverTrigger>Open in {p.open.app}</PopoverTrigger>
            <PopoverContent className="run-open" keepMounted>
              <PopoverTitle>Open {p.agent} in {p.open.app}</PopoverTitle>
              <PopoverDescription>
                Run this where your {p.open.app} client is attached; the dashboard never opens or types into a terminal.
              </PopoverDescription>
              <code>{p.open.command}</code>
            </PopoverContent>
          </Popover>
        )}
      </div>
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

// "3 min ago", "just now", or "" for a time that cannot be read: how long since a run started or last moved
const since = (at: string) => {
  const a = ago(at)
  return !a || a === "just now" ? a : `${a} ago`
}

function RunView({ r, ws, focusOnLoad }: { r: RunRef; ws: string; focusOnLoad: boolean }) {
  const feed = useRun(r)
  const run = feed.data
  const [selected, setSelected] = useState<string | null>(null)
  const [announce, setAnnounce] = useState("")
  // beside the list the run has room for its terminal at the side only on a wide screen; below that it sits under the step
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
  const back = <Button render={<Link href={hrefFor("/runs", ws)} />}>All runs</Button>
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
  const current = run.steps.find((s) => s.id === selected) ?? run.steps.find((s) => s.id === run.at) ?? run.steps.findLast((s) => s.state !== "pending") ?? run.steps[0]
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
  const id = `shared-${a.name}`
  const runLink = (x: { ws: string; product: string; run: string }) => (
    <Button className="run-link" render={<Link href={hrefFor("/runs", ws, { run: runKey({ ws: x.ws, product: x.product, id: x.run }) })} />}>
      {x.run}
    </Button>
  )
  const recent = all ? a.recent : a.recent.slice(0, LATEST)
  return (
    <article className="shared-agent" aria-labelledby={`${id}-h`}>
      <header>
        <h3 id={`${id}-h`}>
          {SHARED}
          {a.name}
        </h3>
        <span className="meta">
          {a.kind === "qa" ? `QA agent${a.focus ? `, focus ${a.focus}` : ""}` : "reviewer"}, {a.concurrency} at a time
          {a.about && ` · ${a.about}`}
        </span>
      </header>
      {a.stopped ? (
        <p>
          <span className="status" data-status="waiting">
            stopped by the owner at {clock(a.stopped.at)}
          </span>
          {a.stopped.note && (
            <>
              {" "}
              <span className="stop-note" style={{ overflowWrap: "anywhere" }}>
                ("{a.stopped.note}")
              </span>
            </>
          )}
          <span className="meta">
            It takes no job from any product until you start it again: <code>cel shared start {a.name}</code>
          </span>
        </p>
      ) : (
        <p>
          <span className="status" data-status={a.state === "taking jobs" ? "running" : "halted"}>
            {a.state}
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
// a product page's own product's, the Runs screen's the filter's.
function RunList({ ws, reads, r, product }: { ws: string; reads: string; r: RunRef | null; product?: string }) {
  const picked = useRef(false)
  const feed = useRuns(reads)
  const data = feed.data
  const lines: string[] = []
  if (feed.error) lines.push(`The dashboard server did not answer (${feed.error}). Trying again.`)
  if (data?.loading.length) lines.push("Still reading runs.")
  for (const u of data?.unavailable ?? []) lines.push(`Couldn't read ${u.replace(/^runs:/, "")}'s runs, so they are unknown.`)

  const body = () => {
    if (!data) return !feed.error && <p className="empty">Reading runs.</p>
    const read = data.products.filter((p) => p.state === "read" && (!product || productKey(p) === product))
    const none = read.filter((p) => p.pipeline === "none")
    const runs = data.runs.filter((run) => !product || productKey(run) === product)
    const empty = !runs.length
    return (
      <>
        {empty && read.length > 0 && (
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
        {!empty && (
          <ListDetail
            label="Runs"
            rows={runs.map((run: RunRow) => ({
              value: runKey(run),
              label: run.id,
              content: (
                <>
                  <b>
                    {run.id}
                    {askOf(run.input) && ` · ${askOf(run.input)}`}
                  </b>
                  <span className="meta">
                    {ws === "all" ? `${run.product} (${run.ws})` : run.product} · {STATUS_WORD[run.status] ?? run.status} · {usd(run.cost_usd)}
                  </span>
                  <span className="meta">
                    {[run.created_at && since(run.created_at) && `started ${since(run.created_at)}`, run.updated_at && since(run.updated_at) && `updated ${since(run.updated_at)}`].filter(Boolean).join(" · ")}
                  </span>
                  <span className="meta">{run.said}</span>
                </>
              ),
            }))}
            value={r ? runKey(r) : null}
            onValueChange={(key) => {
              picked.current = true
              navigate(product ? hrefFor(PRODUCT_PATH, ws, { product, tab: "runs", run: key }) : hrefFor("/runs", ws, { run: key }), true)
            }}
            detailLabel="Selected run"
            detail={
              r ? (
                <RunView key={runKey(r)} r={r} ws={ws} focusOnLoad={picked.current} />
              ) : (
                <p className="empty">Pick a run in the list to see its steps, its terminal and what it cost.</p>
              )
            }
          />
        )}
        {!empty && <p className="meta">Live runs first, then each product's {data.latest} latest finished ones.</p>}
      </>
    )
  }

  return (
    <div className="screen runs">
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
            Every run moving through a product's pipeline.
            {data && ` Updated ${clock(data.at)}.`}
          </p>
        </header>
      )}
      <div role="status" className="notice">
        {lines.map((l) => (
          <p key={l}>{l}</p>
        ))}
      </div>
      {!product && <SharedAgents ws={ws} />}
      {body()}
    </div>
  )
}

export function Runs({ ws, reads = ws, product }: { ws: string; reads?: string; product?: string }) {
  const { query } = useLocation()
  const r = parseRunKey(query.get("run"))
  const bad = !!query.get("run") && !r
  useEffect(() => {
    if (bad) navigate(product ? hrefFor(PRODUCT_PATH, ws, { product, tab: "runs" }) : hrefFor("/runs", ws), true)
  }, [bad, ws, product])
  return <RunList ws={ws} reads={reads} r={r} product={product} />
}
