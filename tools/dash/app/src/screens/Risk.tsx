import { Button } from "@ui-sdk/react/button"
import { PageHelp } from "../pageHelp"
import { ListDetail, type Row as ListRow } from "../listDetail"
import { RowBroken, hold, split, useBreakReports } from "../boundary"
import { Collapsible, CollapsiblePanel, CollapsibleTrigger } from "@ui-sdk/react/collapsible"
import { Meter, MeterIndicator, MeterLabel, MeterTrack, MeterValue } from "@ui-sdk/react/meter"
import {
  SegmentedControl,
  SegmentedControlIndicator,
  SegmentedControlItem,
} from "@ui-sdk/react/segmented-control"
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { useEffect, useId, useRef, useState, type RefObject } from "react"
import {
  partPath,
  productKey,
  useCheckpoint,
  usePart,
  type Call,
  type CallPart,
  type CallRecord,
  type CallsPart,
  type Figures,
  type Filter,
  type ListedRow,
  type ProductRecord,
  type RecordPart,
  type Reset,
  type Result,
} from "../checkpoint"
import { useLocation } from "../router"
import { clock, dayOnly, dayTime, plural } from "../format"
import { copyNote } from "../copied"
import { NeedsYou } from "../riskCalls"
import type { DecisionsState } from "../decisions"

// The record page (factory plan 3.8). Every number here is the feed's, which
// is tools/checkpoint/gate.py's - the same as `cel checkpoint gate` prints:
// this screen draws them and counts nothing.

const CALLS: Call[] = ["land", "ask", "block"]
const DID: Record<Call, string> = { land: "landed", ask: "asked", block: "blocked" }
const RESULT: Record<Result, string> = { match: "match", cautious: "cautious miss", unsafe: "unsafe miss · reset", other: "other miss" }
const LABEL_NOTE = "The calls that need you are answered in the list above the calls. A label for any other call is not given from here."
const T0 = "backups, secrets, personal data, legal"
// rows drawn at once (tools/dash/risk.mjs PAGE, what the first answer holds): a record of a thousand calls draws its newest first
const PAGE = 100

const short = (head: string) => head.slice(0, 7)
const when = (at: string | null) => (at ? dayTime(at) : "an unrecorded time")
const day = (at: string | null) => (at ? dayOnly(at) : "an unrecorded day")
const refs = (ids: string[]) => ids.map((id) => id.split("@")[0]).join(", ")

const resetText = (r: Reset) =>
  r.why === "rules change"
    ? `rules ${r.rules} were replayed on your labelled calls and missed ${refs(r.unsafe)}${r.unsafe_more ? ` and ${r.unsafe_more} more` : ""} (an unsafe miss)`
    : `it called ${r.call} on ${r.repo}#${r.pr}, you said ${r.label} (an unsafe miss)`

function Tag({ call }: { call: Call }) {
  return (
    <span className="ck-tag" data-call={call}>
      {call}
    </span>
  )
}

function Outcome({ r }: { r: ListedRow }) {
  if (r.kind === "timeout") return <span className="ck-result">no call</span>
  if (r.likely) return <span className="ck-result" data-result="likely">likely miss</span>
  if (r.result) return <span className="ck-result" data-result={r.result}>{RESULT[r.result]}</span>
  return <span className="ck-result" data-result="unlabelled">unlabelled</span>
}

// one call's row in the list: drawn on its own, so a row that cannot be drawn is one line in the list
function CallRow({ r }: { r: ListedRow }) {
  return (
    <>
      <b>
        {r.repo}#{r.pr}
      </b>
      <span className="meta">
        {when(r.at)} · {r.kind === "call" ? <Tag call={r.call} /> : "timed out"}
      </span>
      <span className="meta">
        <Outcome r={r} />
      </span>
    </>
  )
}

// An outcome label stands for what happened to the PR, not for an answer of yours.
function didText(r: CallRecord) {
  if (r.label && r.source === "outcome") return r.happened ?? DID[r.label]
  if (r.label) return DID[r.label] + (r.note ? `: ${r.note}` : "")
  if (r.happened) return `${r.happened} (not labelled)`
  return "pending"
}

function resultText(r: CallRecord) {
  // an outcome alone counts no miss and resets nothing (gate.py)
  if (r.source === "outcome" && r.result !== "match") return "Likely miss, by its outcome: not counted until you answer"
  const why = r.counted ? "counted" : !r.window ? "older than 90 days, not counted" : "made before the last reset, not counted"
  switch (r.result) {
    case "match":
      return `Match: ${why}`
    case "cautious":
      return "Cautious miss: not counted, no reset"
    case "unsafe":
      return "Unsafe miss: the counts reset"
    case "other":
      return "Miss between ask and block: not counted"
    default:
      return "Unlabelled: not counted"
  }
}

const sigText = (v: unknown) => {
  if (v === null || v === undefined) return "not read yet"
  if (Array.isArray(v)) return v.length ? v.map((x) => (typeof x === "string" ? x : JSON.stringify(x))).join(", ") : "none"
  return String(v)
}
const SIGNALS: [string, string][] = [
  ["files", "Files changed"],
  ["changed_lines", "Changed lines (lockfiles, generated files left out)"],
  ["code_files", "Code files"],
  ["ui_files", "UI files"],
  ["t2_cases", "Guarded (T2) cases"],
  ["suppressions_added", "Suppression comments added (ignored)"],
  ["author_kind", "Author"],
  ["review_rounds", "Review rounds"],
  ["changes_rounds", "Rounds of changes asked"],
  ["gate_failures", "CI failures on the branch"],
  ["reverted_files", "Files reverted in the last 30 days"],
  ["coverage", "Coverage of changed lines"],
  ["owned_files", "Author inside its owned files"],
  ["scope_drift", "Scope drift"],
]

// The selected call: what its row says at once, and the call whole (its evidence, your label) as it is read.
function Details({ ws, row, version }: { ws: string; row: ListedRow | undefined; version: string }) {
  const path = row?.kind === "call" ? partPath("call", { ws, product: productKey(row), id: row.id }) : null
  const part = usePart<CallPart>(path, version)
  if (!row) return <p className="empty">Pick a call in the list to see its floors, signals and evidence.</p>
  if (row.kind === "timeout")
    return (
      <>
        <h2 className="ck-detail-h">
          {row.repo}#{row.pr} · no call
        </h2>
        <p className="meta">
          Head <code>{short(row.head)}</code> · {when(row.at)}
        </p>
        <p>
          The {row.via ?? "land"} step ran out of its {row.budget_seconds ?? "?"}s budget, so no call was made on this head. <code>cel checkpoint record {row.repo}#{row.pr}</code> calls it while the PR is open.
        </p>
      </>
    )
  const heading = (
    <h2 className="ck-detail-h">
      {row.repo}#{row.pr} · called {row.call} ({row.score ?? "?"})
    </h2>
  )
  // another call's answer, or the same head's in another workspace, is not this one's
  const read = part.path === path ? part.data : null
  const r = read?.call
  if (r?.kind !== "call")
    return (
      <>
        {heading}
        <p className="meta">
          Head <code>{short(row.head)}</code> · recorded {when(row.at)}
        </p>
        <p className="empty">{read ? "This call is no longer in the record." : part.error ? `Couldn't read this call's evidence (${part.error}). Trying again.` : "Reading its evidence."}</p>
      </>
    )
  const ev = r.evidence
  const sig = ev.signals ?? {}
  const mode = r.made.mode ?? "record"
  return (
    <>
      {heading}
      <p className="meta">
        Head <code>{short(r.head)}</code> · rules {r.rules ?? "?"} · recorded {when(r.at)} · {mode === "record" ? "record-only" : mode} · via {r.made.via ?? "?"}
        {r.made.by ? ` by ${r.made.by}` : ""}
      </p>
      <div className="ck-scroll">
        <section aria-labelledby="ck-floors-h">
          <h3 id="ck-floors-h">Hard floors</h3>
          {ev.floors.length ? (
            <ul className="ck-floors">
              {ev.floors.map((f) => (
                <li key={f.case}>
                  <Tag call={f.floor} /> <b>{f.case}</b> {f.title ?? ""}
                  {f.decide_first && <span className="ck-df"> decide first</span>}
                  {f.evidence && f.evidence.length > 0 && (
                    <ul className="ck-evidence">
                      {f.evidence.map((e, i) => (
                        <li key={`${e.file}:${i}`}>
                          <code>{e.file}</code>: {e.what}
                        </li>
                      ))}
                    </ul>
                  )}
                </li>
              ))}
            </ul>
          ) : (
            <p className="meta">No floor fired: the score and process signals decided this call.</p>
          )}
        </section>
        <section aria-labelledby="ck-points-h">
          <h3 id="ck-points-h">Points</h3>
          {ev.points.length ? (
            <table>
              <thead>
                <tr>
                  <th scope="col">Signal</th>
                  <th scope="col">Why</th>
                  <th scope="col" className="num">
                    Points
                  </th>
                </tr>
              </thead>
              <tbody>
                {ev.points.map((p) => (
                  <tr key={p.signal}>
                    <th scope="row">{p.signal}</th>
                    <td>{p.detail}</td>
                    <td className="num">+{p.points}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          ) : (
            <p className="meta">No points.</p>
          )}
          <p className="meta">
            Score {r.score ?? "?"}: the score alone says {ev.band ?? "?"}.
          </p>
        </section>
        <section aria-labelledby="ck-process-h">
          <h3 id="ck-process-h">Process signals</h3>
          {ev.process.length ? (
            <ul>
              {ev.process.map((p) => (
                <li key={p.signal}>
                  <b>{p.signal}</b>: {p.detail}
                </li>
              ))}
            </ul>
          ) : (
            <p className="meta">None.</p>
          )}
        </section>
        <section aria-labelledby="ck-signals-h">
          <h3 id="ck-signals-h">Signals</h3>
          <table>
            <tbody>
              {SIGNALS.map(([key, name]) => (
                <tr key={key}>
                  <th scope="row">{name}</th>
                  <td>{sigText(sig[key])}</td>
                </tr>
              ))}
              <tr>
                <th scope="row">Gates at the call</th>
                <td>
                  checks {ev.gates?.checks ?? "unknown"}, approval {ev.gates?.approval ?? "unknown"}, QA {ev.gates?.qa ?? "unknown"}
                </td>
              </tr>
              <tr>
                <th scope="row">Decide-first (T0) cases</th>
                <td>{ev.t0?.cases?.length ? `${ev.t0.cases.join(", ")} (${ev.t0.mode ?? "ask"})` : "none"}</td>
              </tr>
            </tbody>
          </table>
        </section>
        <dl className="ck-did">
          <dt>{r.source === "outcome" ? "What happened" : "You did"}</dt>
          <dd>{didText(r)}</dd>
          <dt>Result</dt>
          <dd>{resultText(r)}</dd>
          <dt>Label from</dt>
          <dd>
            {r.label === null ? "no label yet" : r.source === "outcome" ? "its outcome, not your answer: it counts toward matches only" : "your answer"}
          </dd>
        </dl>
      </div>
      <div className="ck-label">
        <span>Wrong label?</span>
        {CALLS.map((c) => (
          <Button key={c} disabled aria-describedby="ck-label-note">
            I'd {c}
          </Button>
        ))}
        <p id="ck-label-note" className="meta">
          {LABEL_NOTE}
        </p>
      </div>
    </>
  )
}

// A progress ring: an SDK Meter (so it is a meter to a screen reader, with its value and its limit), its root drawn as a
// ring by the page's CSS from --meter-value, the number in the middle. Where the gate is: how far, of how many. Its note
// sits beside it and describes it: a meter's own children are presentational, so a note inside would never be read.
function Ring({ label, value, need, note }: { label: string; value: number; need: number; note: string }) {
  const id = useId()
  return (
    <div className="ring-wrap">
      <Meter className="ring" value={Math.min(value, need)} max={need} getValueLabel={() => `${value} of ${need}`} aria-describedby={id}>
        <MeterLabel>{label}</MeterLabel>
        <MeterValue>
          <b>{value}</b> of {need}
        </MeterValue>
        <MeterTrack>
          <MeterIndicator />
        </MeterTrack>
      </Meter>
      <p id={id} className="meta ring-note">
        {note}
      </p>
    </div>
  )
}

// The card at the top: the three rings, small, toward the point where the checkpoint may land low-risk PRs itself, and one
// line of totals. The numbers behind them are in the fold below the calls (GateNumbers).
function Gate({ p, onLikely }: { p: Figures; onLikely: () => void }) {
  const g = p.gate
  const need = p.needs
  const one = p.outcome_misses === 1
  return (
    <section className="panel ck-gate" aria-label="Gate progress">
      <h2>Before it may land low-risk PRs itself</h2>
      <div className="ck-rings">
        <Ring
          label="Matching calls"
          value={g.matches}
          need={need.matches}
          note={`Calls that matched what you did, since the last reset. An outcome labels its call ${p.outcome_days} days after the PR lands; until then only your answer does.`}
        />
        <Ring label="Risky PRs caught" value={g.score_decided_caught} need={need.score_decided_caught} note="Risky PRs the score caught, where no hard floor fired." />
        <Ring label="Correct blocks" value={g.correct_blocks} need={need.correct_blocks} note="Blocks you said were right." />
      </div>
      <p className="meta ck-totals">
        Gate {g.met ? "met" : "not met"} · {plural(g.matches_owner, "match", "matches")} from your answers, {g.matches_outcome} from outcomes ·{" "}
        {p.unlabelled} not counted yet
        {p.unlabelled > 0 && `: ${p.no_label} with no label`}
        {p.outcome_misses > 0 && (
          <>
            ,{" "}
            <button type="button" className="ck-link" onClick={onLikely}>
              {p.outcome_misses} that {one ? "looks" : "look"} like a miss and {one ? "waits" : "wait"} for your answer
            </button>
          </>
        )}{" "}
        · {p.window.unsafe_misses} unsafe {p.window.unsafe_misses === 1 ? "miss" : "misses"} in {p.window_days} days · rules {p.rules}
      </p>
    </section>
  )
}

// The numbers behind the rings, in a fold below the calls: where the matches came from, the last reset, what the floors caught,
// the misses and the other facts the gate reads.
function GateNumbers({ p }: { p: Figures }) {
  const g = p.gate
  const need = p.needs
  return (
    <Collapsible className="panel ck-fold" aria-label="The numbers behind the gate">
      <CollapsibleTrigger className="ck-fold-trigger">The numbers behind the gate</CollapsibleTrigger>
      <CollapsiblePanel keepMounted>
        <section className="ck-numbers" aria-label="Gate numbers">
          <p className="meta">
            {p.reset
              ? `Last reset ${day(p.reset.at)}: ${resetText(p.reset)}.`
              : `No unsafe miss in the last ${p.window_days} days, so no reset.`}
          </p>
          <dl className="ck-facts" aria-label="Matches by where their label came from">
            <div>
              <dt>From your answers</dt>
              <dd>{g.matches_owner}</dd>
            </div>
            <div>
              <dt>From outcomes</dt>
              <dd>
                {g.matches_outcome} <span className="meta">(they count toward matches only, from {p.outcome_days} days after a PR lands)</span>
              </dd>
            </div>
          </dl>
          <p className="meta">
            Floor-caught risky PRs: {g.floor_caught} (reported, not counted: a floor catches them by construction).
          </p>
          <p className="meta">
            Risky catches and correct blocks come from your answers only: an outcome cannot show a block was right.
          </p>
          <dl className="ck-facts">
            <div>
              <dt>Unsafe misses, last {p.window_days} days</dt>
              <dd>
                {p.window.unsafe_misses} <span className="meta">(each one resets the count)</span>
              </dd>
            </div>
            <div>
              <dt>Cautious misses in the last 50</dt>
              <dd data-over={g.cautious_misses_last_50 > need.cautious_misses_last_50 || undefined}>
                {g.cautious_misses_last_50} <span className="meta">(limit {need.cautious_misses_last_50})</span>
              </dd>
            </div>
            <div>
              <dt>Decide first while away</dt>
              <dd>
                on <span className="meta">({T0})</span>
              </dd>
            </div>
            <div>
              <dt>Rules version</dt>
              <dd>{p.rules}</dd>
            </div>
            <div>
              <dt>Product overlay</dt>
              <dd>{g.overlay ? "declared" : <>none <span className="meta">(it cannot leave record-only)</span></>}</dd>
            </div>
            <div>
              <dt>With no label</dt>
              <dd>
                {p.no_label} <span className="meta">(not counted)</span>
              </dd>
            </div>
            <div>
              <dt>Likely misses, by their outcome</dt>
              <dd>
                {p.outcome_misses} <span className="meta">(not counted until you answer)</span>
              </dd>
            </div>
            <div>
              <dt>Gate</dt>
              <dd>{g.met ? "met" : "not met"}</dd>
            </div>
          </dl>
        </section>
      </CollapsiblePanel>
    </Collapsible>
  )
}

function Against({ p }: { p: Figures }) {
  return (
    <section className="panel" aria-labelledby="ck-against-h">
      <header>
        <h2 id="ck-against-h">Calls against what you did</h2>
      </header>
      <table className="ck-against" aria-labelledby="ck-against-h">
        <thead>
          <tr>
            <td />
            {CALLS.map((l) => (
              <th key={l} scope="col">
                You {DID[l]}
              </th>
            ))}
          </tr>
        </thead>
        <tbody>
          {CALLS.map((c) => (
            <tr key={c}>
              <th scope="row">Called {c}</th>
              {CALLS.map((l) => (
                <td key={l} className="num" data-cell={c === l ? "match" : c === "land" ? "unsafe" : l === "land" ? "cautious" : "other"}>
                  {p.table[c][l]}
                </td>
              ))}
            </tr>
          ))}
        </tbody>
      </table>
      <p className="meta ck-pad">
        Diagonal: a match. Called land where you asked or blocked: less careful than you, which resets the count. Asked or blocked where you landed: more careful than you, which neither counts nor resets. Labelled calls of the last {p.window_days} days.
      </p>
    </section>
  )
}

// true once the element is near the screen: what is read only when the page is scrolled to it
function useReached(ref: RefObject<HTMLElement | null>) {
  const [reached, setReached] = useState(typeof IntersectionObserver === "undefined")
  useEffect(() => {
    if (reached || !ref.current) return
    const seen = new IntersectionObserver((entries) => entries.some((e) => e.isIntersecting) && setReached(true), { rootMargin: "400px" })
    seen.observe(ref.current)
    return () => seen.disconnect()
  }, [reached, ref])
  return reached
}

// The resets log and the replays, last on the page: counted in the first answer, listed once the page is scrolled to them.
function Logs({ ws, p, version }: { ws: string; p: Figures; version: string }) {
  const box = useRef<HTMLDivElement>(null)
  const reached = useReached(box)
  const key = productKey(p)
  const any = p.log.resets + p.log.replays + p.log.replay_due > 0
  const part = usePart<RecordPart>(reached && any ? partPath("record", { ws, product: key }) : null, version)
  const record = part.data?.product === key ? part.data.record : null
  const wait = part.error ? `Couldn't read them (${part.error}). Trying again.` : reached ? "Reading them." : "They are read when you scroll to them."
  return (
    <div className="ck-columns" ref={box}>
      <Resets p={p} record={record} wait={wait} />
      <Replays p={p} record={record} wait={wait} />
    </div>
  )
}

// every reset of the last 90 days, newest first; the gate counts from the newest
function Resets({ p, record, wait }: { p: Figures; record: ProductRecord | null; wait: string }) {
  const log = [...(record?.resets ?? [])].reverse()
  return (
    <section className="panel" aria-labelledby="ck-resets-h">
      <header>
        <h2 id="ck-resets-h">Resets</h2>
        <p>{plural(p.log.resets, "reset")} in the last {p.window_days} days</p>
      </header>
      {log.length ? (
        <ol className="ck-pad ck-log" aria-labelledby="ck-resets-h">
          {log.map((r, i) => (
            <li key={`${r.at}:${i}`}>
              <b>{day(r.at)}</b>: {resetText(r)}
              {i === 0 && <span className="meta"> The gate counts from here.</span>}
            </li>
          ))}
        </ol>
      ) : (
        <p className="meta ck-pad">{p.log.resets ? wait : `No reset in the last ${p.window_days} days: every labelled call of those days counts.`}</p>
      )}
    </section>
  )
}

// each rules version's replay on the labelled calls: carried over or reset
function Replays({ p, record, wait }: { p: Figures; record: ProductRecord | null; wait: string }) {
  const log = [...(record?.replays ?? [])].reverse()
  return (
    <section className="panel" aria-labelledby="ck-replays-h">
      <header>
        <h2 id="ck-replays-h">Rules changes replayed</h2>
        <p>
          Rules {p.rules} installed
          {p.latest_rules && p.latest_rules !== p.rules ? `; the latest call was made under ${p.latest_rules}` : ""}
        </p>
      </header>
      {p.log.replay_due > 0 && (
        <p className="ck-pad">
          A replay is due: {plural(p.log.replay_due, "labelled call")} made under other rules. The steward's next labelling step replays them, or <code>cel checkpoint replay</code>.
        </p>
      )}
      {log.length ? (
        <ol className="ck-pad ck-log" aria-labelledby="ck-replays-h">
          {log.map((r) => {
            const moved = (r.calls ?? []).filter((c) => c.was !== c.now)
            return (
              <li key={r.id ?? `${r.rules}@${r.at}`}>
                <b>
                  {day(r.at)}, rules {r.rules}
                </b>
                : {plural(r.replayed, "labelled call")} made under {r.from.join(", ")} remade from their signals, {r.changed} called differently.{" "}
                {r.reset ? `An unsafe miss on ${refs(r.new_unsafe)}: every count reset.` : "No new unsafe miss: the counts carried over."}
                {moved.length > 0 && (
                  <ul className="ck-evidence">
                    {moved.map((c) => (
                      <li key={c.id}>
                        {c.id.split("@")[0]}: {c.was} → {c.now}, you said {c.label} ({RESULT[c.result]})
                      </li>
                    ))}
                  </ul>
                )}
                {r.unreplayable.length > 0 && <span className="meta"> Not replayable, no signals stored: {refs(r.unreplayable)}.</span>}
              </li>
            )
          })}
        </ol>
      ) : (
        <p className="meta ck-pad">{p.log.replays ? wait : "No rules change replayed yet."}</p>
      )}
    </section>
  )
}

function Bands({ rules }: { rules: string }) {
  return (
    <section className="panel" aria-labelledby="ck-bands-h">
      <header>
        <h2 id="ck-bands-h">Hard floors and bands, rules {rules}</h2>
      </header>
      <div className="ck-pad ck-bands">
        <p>
          <b>Hard floors</b> (Brunel's two tests): the change can gain or lose money, or cannot be undone. A floor sets the lowest call; the score can raise it, never lower it.
        </p>
        <p>
          <Tag call="land" /> score 0 to 19, no floor and no process signal
        </p>
        <p>
          <Tag call="ask" /> score 20 to 59, an ask floor, or a process signal
        </p>
        <p>
          <Tag call="block" /> score 60 or more, or a block floor
        </p>
        <p className="meta">
          After go-live a land call still needs the reviewer's approval at the exact head and green required checks, and each week you check a random sample of its merges.
        </p>
      </div>
    </section>
  )
}

export function Risk({ ws, inbox }: { ws: string; inbox: DecisionsState }) {
  const feed = useCheckpoint(ws)
  const [pick, setPick] = useState<string | null>(null)
  const [filter, setFilter] = useState<Filter>("all")
  const [more, setMore] = useState({ at: "", n: PAGE })
  const [call, setCall] = useState<string | null>(null)
  const callsHead = useRef<HTMLHeadingElement>(null)

  const data = feed.data
  const version = data?.at ?? ""
  const products = data?.products ?? []
  const product = products.find((p) => productKey(p) === pick) ?? products.find((p) => productKey(p) === data?.first) ?? null
  const key = product ? productKey(product) : null
  // how many calls the filter has, from the first answer: every call is counted there, whatever rows are here
  const total = product && !product.unavailable ? product.counts[filter] : 0
  const view = `${key}|${filter}`
  const limit = more.at === view ? more.n : PAGE
  const wanted = Math.min(limit, total)
  // the first answer's rows are one product's newest; more of them, another product or a filter is a part of its own
  const held = data && key === data.first && filter === "all" ? data.calls : null
  const list = usePart<CallsPart>(
    key && wanted > (held?.length ?? 0) ? partPath("calls", { ws, product: key, filter, n: String(limit) }) : null,
    version,
  )
  const part = list.data?.product === key && list.data?.filter === filter ? list.data.calls : null
  const rows = held && held.length >= wanted ? held : (part ?? held)
  // a call whose id, product or PR cannot be read is drawn as one line by its id; the others are drawn as usual
  const { sound: drawn, broken: brokenCalls, faults } = split((rows ?? []).slice(0, limit), (r) => [r.id, r.repo, r.pr], (r) => r.id)
  useBreakReports("a call", faults)
  // the calls on the page: those drawn and those set aside as one line each; the count, the words and Show more all count both
  const seen = drawn.length + brokenCalls.length
  const listRows: ListRow[] = drawn.map((r) => ({ value: r.id, label: `${r.repo}#${r.pr}`, record: r, content: <CallRow r={r} /> }))
  // A link to one pull request's call (`?pr=widget#12`, the voice showing it): that product, every call, that call
  const asked = useLocation().query.get("pr")
  const linkPath = asked && data ? partPath("call", { ws, pr: asked }) : null
  const link = usePart<CallPart>(linkPath, version)
  // undefined until it is read, null when the record has no call on that pull request
  const linked = link.path === linkPath ? link.data?.call : undefined
  const place = link.data?.place ?? 0
  // a linked call past the rows here is shown while they are read
  const chosen = drawn.find((r) => r.id === call) ?? (linked && linked.id === call && productKey(linked) === key ? linked : drawn[0])
  const opened = useRef<string | null>(null)
  const showing = `${asked}#${useLocation().query.get("shown") ?? ""}`
  useEffect(() => {
    if (!asked || !linked || opened.current === showing) return
    opened.current = showing
    setPick(productKey(linked))
    setFilter("all")
    setCall(linked.id)
    // the call may be past the first page of its product's rows: draw as many pages as reach it
    setMore({ at: `${productKey(linked)}|all`, n: Math.ceil((place + 1) / PAGE) * PAGE })
  }, [asked, linked, place, showing])
  const choices = products.map((p) => ({
    value: productKey(p),
    label: `${p.product}${ws === "all" ? ` (${p.ws})` : ""}${p.unavailable ? ", couldn't read" : ""}`,
  }))

  const lines: string[] = []
  if (feed.error) lines.push(`The dashboard server did not answer (${feed.error}). Trying again.`)
  // a copy says the box is read again, with its time: the words copied.ts gives every page. An answer on a card goes to the server, which decides
  const copied = copyNote(data)
  if (copied) lines.push(copied)
  if (linkPath && !linked) {
    lines.push(linked === null ? `${asked} has no call in the last 90 days.` : link.error ? `Couldn't read ${asked}'s call (${link.error}). Trying again.` : `Reading ${asked}'s call.`)
  }
  for (const u of data?.unavailable ?? []) lines.push(`Couldn't read ${u.slice("checkpoint:".length)}'s checkpoint record.`)

  const body = () => {
    if (!data) return <p className="empty">{feed.error ? "Couldn't read the checkpoint's calls, so its progress is unknown." : "Reading the checkpoint's calls."}</p>
    // the calls that need you are every product's in the filter, whichever product is picked
    const needs = <NeedsYou ws={ws} version={version} feed={inbox} />
    if (!product)
      return (
        <>
          <p className="empty">
            {data.unavailable.length ? "Couldn't read the checkpoint's calls, so its progress is unknown." : "No product here has a checkpoint record yet."}
          </p>
          {needs}
        </>
      )
    if (product.unavailable)
      return (
        <>
          <p className="empty">Couldn't read {product.product}'s calls, so its progress is unknown.</p>
          {needs}
        </>
      )
    const older = product.older_calls
      ? ` Not shown: ${plural(product.older_calls, "older call")}, made more than ${product.window_days} days ago, which count for nothing.`
      : ""
    if (!product.counts.all)
      return (
        <>
          <p className="empty">
            {product.older_calls ? (
              `No calls for ${product.product} in the last ${product.window_days} days.${older}`
            ) : (
              <>
                No calls recorded for {product.product} yet. <code>cel pr land</code> records one on each head it merges, and <code>cel checkpoint record</code> on an open PR.
              </>
            )}
          </p>
          {needs}
        </>
      )
    return (
      <>
        <Gate
          p={product}
          onLikely={() => {
            setFilter("likely")
            callsHead.current?.focus()
          }}
        />
        {needs}
        <section className="panel" aria-labelledby="ck-calls-h">
          <header>
            <h2 id="ck-calls-h" ref={callsHead} tabIndex={-1}>
              Calls
            </h2>
            <p>
              {plural(total, "call")} in the last {product.window_days} days
              {older && <span className="meta">{older}</span>}
            </p>
            <SegmentedControl aria-label="Show calls" value={filter} onValueChange={(v) => setFilter((v as Filter) ?? "all")}>
              <SegmentedControlIndicator />
              <SegmentedControlItem value="all">All</SegmentedControlItem>
              <SegmentedControlItem value="misses">Misses</SegmentedControlItem>
              <SegmentedControlItem value="careful">Ask and block</SegmentedControlItem>
              <SegmentedControlItem value="unlabelled">Unlabelled</SegmentedControlItem>
              <SegmentedControlItem value="likely">Likely misses</SegmentedControlItem>
            </SegmentedControl>
          </header>
          {!total ? (
            <p className="empty">None of {product.product}'s calls matches this filter.</p>
          ) : !rows ? (
            <p className="empty">{list.error ? `Couldn't read these calls (${list.error}). Trying again.` : "Reading these calls."}</p>
          ) : (
            <>
              <ListDetail
                label="Calls"
                rows={listRows}
                value={chosen ? chosen.id : null}
                onValueChange={setCall}
                detailLabel="Selected call"
                detail={<Details ws={ws} row={chosen} version={version} />}
                detailRecord={chosen}
              />
              {brokenCalls.map((r, n) => (
                <RowBroken key={n} id={hold(() => r.id, `call ${n + 1}`)} reachable />
              ))}
            </>
          )}
          {rows && total > seen && (
            <p className="ck-pad ck-more">
              <span className="meta">
                Showing the newest {seen} of {total}.
                {seen < wanted && (list.error ? ` Couldn't read more (${list.error}). Trying again.` : " Reading more.")}
              </span>{" "}
              <Button disabled={seen < wanted} onClick={() => setMore({ at: view, n: limit + PAGE })}>
                Show {Math.min(PAGE, total - seen)} more
              </Button>
            </p>
          )}
        </section>
        <GateNumbers p={product} />
        <div className="ck-columns">
          <Against p={product} />
          <Bands rules={product.rules} />
        </div>
        <Logs key={key} ws={ws} p={product} version={version} />
      </>
    )
  }

  // the version is the feed's: no product read, no version shown
  const rules = product && !product.unavailable ? `Rules ${product.rules}` : "The rules"
  return (
    <div className="screen risk">
      <header className="screen-head">
        <h1 tabIndex={-1}>Risk checkpoint</h1>
        <PageHelp page="the risk checkpoint">
          <p>
            The checkpoint's call (land, ask or block) on every PR head, against what you did. {rules} are starting values, tuned from these calls.
          </p>
          <p>
            It may land low-risk PRs itself only after 50 matches, 29 risky PRs caught where no hard floor fired and 5 correct blocks, with no unsafe miss.
          </p>
        </PageHelp>
        <p>
          The checkpoint's call on every PR head, against what you did.
          {data && ` Updated ${clock(data.at)}.`}
        </p>
      </header>
      <div className="toolbar">
        {products.length > 0 && (
          <Select
            items={choices}
            value={key}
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
        <p className="banner">
          <b>Record-only.</b> These calls change nothing: <code>cel pr land</code> merges whatever the call says, and nothing on this page acts.
        </p>
      </div>
      <div role="status" className="notice">
        {lines.map((l) => (
          <p key={l}>{l}</p>
        ))}
      </div>
      {body()}
    </div>
  )
}
