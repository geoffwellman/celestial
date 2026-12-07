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
  type Result,
  type Row,
} from "../checkpoint"
import { clock, plural } from "../format"

const CALLS: Call[] = ["land", "ask", "block"]
const DID: Record<Call, string> = { land: "landed", ask: "asked", block: "blocked" }
const RESULT: Record<Result, string> = { match: "match", cautious: "cautious miss", unsafe: "unsafe miss · reset", other: "other miss" }
const T0 = "backups, secrets, personal data, legal"
const LABEL_NOTE = "Labelling from the dashboard comes with the checkpoint's labelling card (factory plan P8); this page only reads."

const short = (head: string) => head.slice(0, 7)
const when = (at: string | null) =>
  at ? new Date(at).toLocaleString([], { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" }) : "an unrecorded time"
const day = (at: string | null) => (at ? new Date(at).toLocaleDateString([], { day: "numeric", month: "short" }) : "an unrecorded day")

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

function didText(r: CallRecord) {
  if (r.label) return DID[r.label.label] + (r.label.note ? `: ${r.label.note}` : "")
  if (r.outcome?.happened) return `${r.outcome.happened} (not labelled)`
  return "pending"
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
  const sig = r.signals ?? {}
  return (
    <>
      <DrawerTitle>
        {r.repo}#{r.pr} · called {r.call} ({r.score ?? "?"})
      </DrawerTitle>
      <DrawerDescription>
        Head <code>{short(r.head)}</code> · rules {r.rules ?? "?"} · recorded {when(r.at)} · {r.mode === "record" ? "record-only" : r.mode} · via {r.via ?? "?"}
        {r.by ? ` by ${r.by}` : ""}
      </DrawerDescription>
      <div className="ck-scroll">
        <section aria-labelledby="ck-floors-h">
          <h3 id="ck-floors-h">Hard floors</h3>
          {r.floors.length ? (
            <ul className="ck-floors">
              {r.floors.map((f) => (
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
          {r.points.length ? (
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
                {r.points.map((p) => (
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
            Score {r.score ?? "?"}: the score alone says {r.band ?? "?"}.
          </p>
        </section>
        <section aria-labelledby="ck-process-h">
          <h3 id="ck-process-h">Process signals</h3>
          {r.process.length ? (
            <ul>
              {r.process.map((p) => (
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
                  checks {r.gates?.checks ?? "unknown"}, approval {r.gates?.approval ?? "unknown"}, QA {r.gates?.qa ?? "unknown"}
                </td>
              </tr>
              <tr>
                <th scope="row">Decide-first (T0) cases</th>
                <td>{r.t0 && r.t0.cases.length ? `${r.t0.cases.join(", ")} (${r.t0.mode})` : "none"}</td>
              </tr>
            </tbody>
          </table>
        </section>
        <dl className="ck-did">
          <dt>You did</dt>
          <dd>{didText(r)}</dd>
          <dt>Result</dt>
          <dd>
            {r.result === "match"
              ? "Match: counted"
              : r.result === "cautious"
                ? "Cautious miss: not counted, no reset"
                : r.result === "unsafe"
                  ? "Unsafe miss: the counts reset"
                  : r.result === "other"
                    ? "Miss between ask and block: not counted"
                    : "Unlabelled: not counted"}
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
  const c = p.counts
  const g = p.gate
  return (
    <section className="ck-gate" aria-label="Gate progress">
      <div className="panel ck-card">
        <Meter value={c.matches} max={g.matches} getValueLabel={(v) => `${v} of ${g.matches}`}>
          <MeterLabel>Matches since last reset</MeterLabel>
          <MeterValue>
            {c.matches} of {g.matches}
          </MeterValue>
          <MeterTrack>
            <MeterIndicator />
          </MeterTrack>
        </Meter>
        <p className="meta">
          {!p.last_reset
            ? "No unsafe miss in the last 90 days, so no reset."
            : p.last_reset.why === "rules change"
              ? `Last reset ${day(p.last_reset.at)}: rules ${p.last_reset.rules} were replayed on your labelled calls and missed ${p.last_reset.unsafe.map((id) => id.split("@")[0]).join(", ")} (an unsafe miss).`
              : `Last reset ${day(p.last_reset.at)}: it called ${p.last_reset.call} on ${p.last_reset.repo}#${p.last_reset.pr}, you said ${p.last_reset.label} (an unsafe miss).`}
        </p>
      </div>
      <div className="panel ck-card">
        <Meter value={c.score_caught} max={g.score_caught} getValueLabel={(v) => `${v} of ${g.score_caught}`}>
          <MeterLabel>Risky, no floor fired: caught by the score</MeterLabel>
          <MeterValue>
            {c.score_caught} of {g.score_caught}
          </MeterValue>
          <MeterTrack>
            <MeterIndicator />
          </MeterTrack>
        </Meter>
        <Meter value={c.correct_blocks} max={g.correct_blocks} getValueLabel={(v) => `${v} of ${g.correct_blocks}`}>
          <MeterLabel>Correct blocks</MeterLabel>
          <MeterValue>
            {c.correct_blocks} of {g.correct_blocks}
          </MeterValue>
          <MeterTrack>
            <MeterIndicator />
          </MeterTrack>
        </Meter>
        <p className="meta">
          Floor-caught risky PRs: {c.floor_caught} (reported, not counted: a floor catches them by construction).
        </p>
      </div>
      <div className="panel ck-card">
        <dl className="ck-facts">
          <div>
            <dt>Unsafe misses, last 90 days</dt>
            <dd>
              {c.unsafe_misses} <span className="meta">(each one resets the count)</span>
            </dd>
          </div>
          <div>
            <dt>Cautious misses in the last 50</dt>
            <dd data-over={c.cautious_last50 > g.cautious_limit || undefined}>
              {c.cautious_last50} <span className="meta">(limit {g.cautious_limit})</span>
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
            <dd>{p.rules ?? "none yet"}</dd>
          </div>
          <div>
            <dt>Product overlay</dt>
            <dd>{p.overlay ? "declared" : <>none <span className="meta">(it cannot leave record-only)</span></>}</dd>
          </div>
          <div>
            <dt>Unlabelled</dt>
            <dd>
              {c.unlabelled}{" "}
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
        Diagonal: a match. Called land where you asked or blocked: less careful than you, which resets the count. Asked or blocked where you landed: more careful than you, which neither counts nor resets. Labelled calls of the last 90 days.
      </p>
    </section>
  )
}

function Bands() {
  return (
    <section className="panel" aria-labelledby="ck-bands-h">
      <header>
        <h2 id="ck-bands-h">Hard floors and bands, rules r1</h2>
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
  const [drawer] = useState(() => createDrawerController<string>())

  const data = feed.data
  const products = data?.products ?? []
  const byRecent = [...products].sort((a, b) => (b.last_call ?? "").localeCompare(a.last_call ?? ""))
  const product = products.find((p) => productKey(p) === pick) ?? byRecent[0] ?? null
  const key = product ? productKey(product) : null
  const rows = data && key ? data.calls.filter((r) => productKey(r) === key) : []
  const shown = filterRows(rows, filter)
  const choices = products.map((p) => ({
    value: productKey(p),
    label: `${p.name}${ws === "all" ? ` (${p.ws})` : ""}${p.unavailable ? ", couldn't read" : ""}`,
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
    if (product.unavailable) return <p className="empty">Couldn't read {product.name}'s calls, so its progress is unknown.</p>
    if (!rows.length)
      return (
        <p className="empty">
          No calls recorded for {product.name} yet. <code>cel pr land</code> records one on each head it merges, and <code>cel checkpoint record</code> on an open PR.
        </p>
      )
    return (
      <>
        <Gate p={product} />
        <section className="panel" aria-labelledby="ck-calls-h">
          <header>
            <h2 id="ck-calls-h">Calls</h2>
            <p>{plural(shown.length, "call")}</p>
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
                {shown.map((r) => (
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
                      {r.kind === "call"
                        ? r.floors.length
                          ? r.floors.map((f) => f.case).join(", ")
                          : "none"
                        : "-"}
                      {r.kind === "call" && r.reasons[0] && !r.floors.length && <span className="meta">{r.reasons[0]}</span>}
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
            <p className="empty">None of {product.name}'s calls matches this filter.</p>
          )}
        </section>
        <div className="ck-columns">
          <Against p={product} />
          <Bands />
        </div>
      </>
    )
  }

  return (
    <div className="screen risk">
      <header className="screen-head">
        <h1 tabIndex={-1}>Risk checkpoint</h1>
        <p>
          The checkpoint's call (land, ask or block) on every PR head, against what you did. Rules {product?.rules ?? "r1"} are starting values, tuned from these calls. It may land low-risk PRs itself only after 50 matches, 29 risky PRs caught where no hard floor fired and 5 correct blocks, with no unsafe miss.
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
