import { Button } from "@ui-sdk/react/button"
import {
  Drawer,
  DrawerBackdrop,
  DrawerClose,
  DrawerContent,
  DrawerDescription,
  DrawerTitle,
  DrawerTrigger,
  createDrawerController,
} from "@ui-sdk/react/drawer"
import { Meter, MeterIndicator, MeterLabel, MeterTrack, MeterValue } from "@ui-sdk/react/meter"
import {
  SegmentedControl,
  SegmentedControlIndicator,
  SegmentedControlItem,
} from "@ui-sdk/react/segmented-control"
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { useState } from "react"
import {
  filterRows,
  productKey,
  useCheckpoint,
  type Call,
  type CallRecord,
  type Filter,
  type ProductRecord,
  type Reset,
  type Result,
  type Row,
} from "../checkpoint"
import { clock, plural } from "../format"

// The record page (factory plan 3.8). Every number here is the feed's, which
// is tools/checkpoint/gate.py's - the same as `cel checkpoint gate` prints:
// this screen draws them and counts nothing.

const CALLS: Call[] = ["land", "ask", "block"]
const DID: Record<Call, string> = { land: "landed", ask: "asked", block: "blocked" }
const RESULT: Record<Result, string> = { match: "match", cautious: "cautious miss", unsafe: "unsafe miss · reset", other: "other miss" }
const T0 = "backups, secrets, personal data, legal"
const LABEL_NOTE = "Labelling from the dashboard comes with the checkpoint's labelling card (factory plan P8); this page only reads."
// rows drawn at once: a record of a thousand calls draws its newest first
const PAGE = 100

const short = (head: string) => head.slice(0, 7)
const when = (at: string | null) =>
  at ? new Date(at).toLocaleString([], { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" }) : "an unrecorded time"
const day = (at: string | null) => (at ? new Date(at).toLocaleDateString([], { day: "numeric", month: "short" }) : "an unrecorded day")
const refs = (ids: string[]) => ids.map((id) => id.split("@")[0]).join(", ")

const resetText = (r: Reset) =>
  r.why === "rules change"
    ? `rules ${r.rules} were replayed on your labelled calls and missed ${refs(r.unsafe)} (an unsafe miss)`
    : `it called ${r.call} on ${r.repo}#${r.pr}, you said ${r.label} (an unsafe miss)`

function Tag({ call }: { call: Call }) {
  return (
    <span className="ck-tag" data-call={call}>
      {call}
    </span>
  )
}

function Outcome({ r }: { r: Row }) {
  if (r.kind === "timeout") return <span className="ck-result">no call</span>
  if (r.result) return <span className="ck-result" data-result={r.result}>{RESULT[r.result]}</span>
  return <span className="ck-result" data-result="unlabelled">unlabelled</span>
}

// An outcome label stands for what happened to the PR, not for an answer of yours.
function didText(r: CallRecord) {
  if (r.label && r.source === "outcome") return r.happened ?? DID[r.label]
  if (r.label) return DID[r.label] + (r.note ? `: ${r.note}` : "")
  if (r.happened) return `${r.happened} (not labelled)`
  return "pending"
}

function resultText(r: CallRecord) {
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

function Details({ row }: { row: Row | undefined }) {
  if (!row)
    return (
      <>
        <DrawerTitle>Call details</DrawerTitle>
        <DrawerDescription>Pick a call in the list to see its floors, signals and evidence.</DrawerDescription>
      </>
    )
  if (row.kind === "timeout")
    return (
      <>
        <DrawerTitle>
          {row.repo}#{row.pr} · no call
        </DrawerTitle>
        <DrawerDescription>
          Head <code>{short(row.head)}</code> · {when(row.at)}
        </DrawerDescription>
        <p>
          The {row.via ?? "land"} step ran out of its {row.budget_seconds ?? "?"}s budget, so no call was made on this head. <code>cel checkpoint record {row.repo}#{row.pr}</code> calls it while the PR is open.
        </p>
      </>
    )
  const r = row
  const ev = r.evidence
  const sig = ev.signals ?? {}
  const mode = r.made.mode ?? "record"
  return (
    <>
      <DrawerTitle>
        {r.repo}#{r.pr} · called {r.call} ({r.score ?? "?"})
      </DrawerTitle>
      <DrawerDescription>
        Head <code>{short(r.head)}</code> · rules {r.rules ?? "?"} · recorded {when(r.at)} · {mode === "record" ? "record-only" : mode} · via {r.made.via ?? "?"}
        {r.made.by ? ` by ${r.made.by}` : ""}
      </DrawerDescription>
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

function Gate({ p }: { p: ProductRecord }) {
  const g = p.gate
  const need = p.needs
  return (
    <section className="ck-gate" aria-label="Gate progress">
      <div className="panel ck-card">
        <Meter value={g.matches} max={need.matches} getValueLabel={(v) => `${v} of ${need.matches}`}>
          <MeterLabel>Matches since last reset</MeterLabel>
          <MeterValue>
            {g.matches} of {need.matches}
          </MeterValue>
          <MeterTrack>
            <MeterIndicator />
          </MeterTrack>
        </Meter>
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
              {g.matches_outcome} <span className="meta">(they count toward matches only)</span>
            </dd>
          </div>
        </dl>
      </div>
      <div className="panel ck-card">
        <Meter value={g.score_decided_caught} max={need.score_decided_caught} getValueLabel={(v) => `${v} of ${need.score_decided_caught}`}>
          <MeterLabel>Risky, no floor fired: caught by the score</MeterLabel>
          <MeterValue>
            {g.score_decided_caught} of {need.score_decided_caught}
          </MeterValue>
          <MeterTrack>
            <MeterIndicator />
          </MeterTrack>
        </Meter>
        <Meter value={g.correct_blocks} max={need.correct_blocks} getValueLabel={(v) => `${v} of ${need.correct_blocks}`}>
          <MeterLabel>Correct blocks</MeterLabel>
          <MeterValue>
            {g.correct_blocks} of {need.correct_blocks}
          </MeterValue>
          <MeterTrack>
            <MeterIndicator />
          </MeterTrack>
        </Meter>
        <p className="meta">
          Floor-caught risky PRs: {g.floor_caught} (reported, not counted: a floor catches them by construction).
        </p>
        <p className="meta">
          Risky catches and correct blocks come from your answers only: an outcome cannot show a block was right.
        </p>
      </div>
      <div className="panel ck-card">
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
            <dt>Unlabelled</dt>
            <dd>
              {p.unlabelled}{" "}
              <Button disabled aria-describedby="ck-label-note-gate">
                Label now
              </Button>
            </dd>
          </div>
          <div>
            <dt>Gate</dt>
            <dd>{g.met ? "met" : "not met"}</dd>
          </div>
        </dl>
        <p id="ck-label-note-gate" className="meta">
          {LABEL_NOTE}
        </p>
      </div>
    </section>
  )
}

function Against({ p }: { p: ProductRecord }) {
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

// every reset of the last 90 days, newest first; the gate counts from the newest
function Resets({ p }: { p: ProductRecord }) {
  const log = [...p.resets].reverse()
  return (
    <section className="panel" aria-labelledby="ck-resets-h">
      <header>
        <h2 id="ck-resets-h">Resets</h2>
        <p>{plural(log.length, "reset")} in the last {p.window_days} days</p>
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
        <p className="meta ck-pad">No reset in the last {p.window_days} days: every labelled call of those days counts.</p>
      )}
    </section>
  )
}

// each rules version's replay on the labelled calls: carried over or reset
function Replays({ p }: { p: ProductRecord }) {
  const log = [...p.replays].reverse()
  return (
    <section className="panel" aria-labelledby="ck-replays-h">
      <header>
        <h2 id="ck-replays-h">Rules changes replayed</h2>
        <p>
          Rules {p.rules} installed
          {p.latest_rules && p.latest_rules !== p.rules ? `; the latest call was made under ${p.latest_rules}` : ""}
        </p>
      </header>
      {p.replay_due.length > 0 && (
        <p className="ck-pad">
          A replay is due: {plural(p.replay_due.length, "labelled call")} made under other rules. The steward's next labelling step replays them, or <code>cel checkpoint replay</code>.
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
        <p className="meta ck-pad">No rules change replayed yet.</p>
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

export function Risk({ ws }: { ws: string }) {
  const feed = useCheckpoint(ws)
  const [pick, setPick] = useState<string | null>(null)
  const [filter, setFilter] = useState<Filter>("all")
  const [more, setMore] = useState({ at: "", n: PAGE })
  const [drawer] = useState(() => createDrawerController<string>())

  const data = feed.data
  const products = data?.products ?? []
  const byRecent = [...products].sort((a, b) => (b.last_call ?? "").localeCompare(a.last_call ?? ""))
  const product = products.find((p) => productKey(p) === pick) ?? byRecent[0] ?? null
  const key = product ? productKey(product) : null
  const rows = data && key ? data.calls.filter((r) => productKey(r) === key) : []
  const shown = filterRows(rows, filter)
  const view = `${key}|${filter}`
  const limit = more.at === view ? more.n : PAGE
  const drawn = shown.slice(0, limit)
  const choices = products.map((p) => ({
    value: productKey(p),
    label: `${p.product}${ws === "all" ? ` (${p.ws})` : ""}${p.unavailable ? ", couldn't read" : ""}`,
  }))

  const lines: string[] = []
  if (feed.error) lines.push(`The dashboard server did not answer (${feed.error}). Trying again.`)
  for (const u of data?.unavailable ?? []) lines.push(`Couldn't read ${u.slice("checkpoint:".length)}'s checkpoint record.`)

  const body = () => {
    if (!data) return <p className="empty">{feed.error ? "Couldn't read the checkpoint's calls, so its progress is unknown." : "Reading the checkpoint's calls."}</p>
    if (!product)
      return (
        <p className="empty">
          {data.unavailable.length ? "Couldn't read the checkpoint's calls, so its progress is unknown." : "No product here has a checkpoint record yet."}
        </p>
      )
    if (product.unavailable) return <p className="empty">Couldn't read {product.product}'s calls, so its progress is unknown.</p>
    const older = product.older_calls
      ? ` Not shown: ${plural(product.older_calls, "older call")}, made more than ${product.window_days} days ago, which count for nothing.`
      : ""
    if (!rows.length)
      return (
        <p className="empty">
          {product.older_calls ? (
            `No calls for ${product.product} in the last ${product.window_days} days.${older}`
          ) : (
            <>
              No calls recorded for {product.product} yet. <code>cel pr land</code> records one on each head it merges, and <code>cel checkpoint record</code> on an open PR.
            </>
          )}
        </p>
      )
    return (
      <>
        <Gate p={product} />
        <section className="panel" aria-labelledby="ck-calls-h">
          <header>
            <h2 id="ck-calls-h">Calls</h2>
            <p>
              {plural(shown.length, "call")} in the last {product.window_days} days
              {older && <span className="meta">{older}</span>}
            </p>
            <SegmentedControl aria-label="Show calls" value={filter} onValueChange={(v) => setFilter((v as Filter) ?? "all")}>
              <SegmentedControlIndicator />
              <SegmentedControlItem value="all">All</SegmentedControlItem>
              <SegmentedControlItem value="misses">Misses</SegmentedControlItem>
              <SegmentedControlItem value="careful">Ask and block</SegmentedControlItem>
              <SegmentedControlItem value="unlabelled">Unlabelled</SegmentedControlItem>
            </SegmentedControl>
          </header>
          {shown.length ? (
            <table className="ck-calls" aria-labelledby="ck-calls-h">
              <thead>
                <tr>
                  <th scope="col">PR</th>
                  <th scope="col">Head</th>
                  <th scope="col">Called</th>
                  <th scope="col" className="num">
                    Score
                  </th>
                  <th scope="col">Floors hit</th>
                  <th scope="col">You did</th>
                  <th scope="col">Result</th>
                </tr>
              </thead>
              <tbody>
                {drawn.map((r) => (
                  <tr key={r.id}>
                    <th scope="row">
                      <DrawerTrigger controller={drawer} payload={r.id} className="ck-open">
                        {r.repo}#{r.pr}
                      </DrawerTrigger>
                      <span className="meta">{day(r.at)}</span>
                    </th>
                    <td>
                      <code>{short(r.head)}</code>
                    </td>
                    <td>{r.kind === "call" ? <Tag call={r.call} /> : <span className="meta">timed out</span>}</td>
                    <td className="num">{r.kind === "call" ? r.score ?? "?" : "-"}</td>
                    <td className="ck-reason">
                      {r.kind === "call" ? (r.floors.length ? r.floors.join(", ") : "none") : "-"}
                      {r.kind === "call" && r.evidence.reasons[0] && !r.floors.length && <span className="meta">{r.evidence.reasons[0]}</span>}
                    </td>
                    <td>{r.kind === "call" ? didText(r) : "-"}</td>
                    <td>
                      <Outcome r={r} />
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          ) : (
            <p className="empty">None of {product.product}'s calls matches this filter.</p>
          )}
          {shown.length > drawn.length && (
            <p className="ck-pad ck-more">
              <span className="meta">
                Showing the newest {drawn.length} of {shown.length}.
              </span>{" "}
              <Button onClick={() => setMore({ at: view, n: limit + PAGE })}>Show {Math.min(PAGE, shown.length - drawn.length)} more</Button>
            </p>
          )}
        </section>
        <div className="ck-columns">
          <Against p={product} />
          <Bands rules={product.rules} />
        </div>
        <div className="ck-columns">
          <Resets p={product} />
          <Replays p={product} />
        </div>
      </>
    )
  }

  // the version is the feed's: no product read, no version shown
  const rules = product && !product.unavailable ? `Rules ${product.rules}` : "The rules"
  return (
    <div className="screen risk">
      <header className="screen-head">
        <h1 tabIndex={-1}>Risk checkpoint</h1>
        <p>
          The checkpoint's call (land, ask or block) on every PR head, against what you did. {rules} are starting values, tuned from these calls. It may land low-risk PRs itself only after 50 matches, 29 risky PRs caught where no hard floor fired and 5 correct blocks, with no unsafe miss.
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
      <Drawer controller={drawer} side="end">
        <DrawerBackdrop />
        <DrawerContent<string> className="ck-drawer" keepMounted>
          {(state) => (
            <>
              <Details row={rows.find((r) => r.id === state.payload)} />
              <DrawerClose className="ck-close">Close</DrawerClose>
            </>
          )}
        </DrawerContent>
      </Drawer>
    </div>
  )
}
