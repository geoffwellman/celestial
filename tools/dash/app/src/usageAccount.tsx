import { Meter, MeterIndicator, MeterLabel, MeterTrack, MeterValue } from "@ui-sdk/react/meter"
import type { UsageAccount, UsageReading } from "./api"
import { ago, age, resetAt, timeLeft } from "./format"

const TAG: Record<string, string> = { orch: "orchestrators", workers: "workers", "not orch": "not for orchestrators" }
const QUIET = new Set(["", "ok", "enabled"])

// The reading's time and state, as cel quota gives them: nothing is said that
// the reading does not say.
export function ReadingLine({ r }: { r: UsageReading | null | undefined }) {
  if (!r || r.at === null) {
    return <p className="reading">{["No reading yet", r?.refreshing ? "a read is running" : ""].filter(Boolean).join(", ")}</p>
  }
  const secs = (Date.now() - new Date(r.at).getTime()) / 1000
  const said = [
    secs < 90 ? "Read just now" : `Read ${age(secs)} ago`,
    r.refreshing ? "a read is running" : "",
    r.failed ? `the last read failed (${r.failed.why})` : "",
  ]
  return <p className="reading">{said.filter(Boolean).join(", ")}</p>
}

export function Account({ a }: { a: UsageAccount }) {
  const broken = a.state === "unreadable" || a.state === "needs_login"
  const failed = broken || !!a.read_failed
  // a broken account says why beside its name; one that goes on working says it here
  const why = !broken && a.read_failed?.why ? `: ${a.read_failed.why}` : ""
  const lastGood = a.windows.flatMap((w) => (w.read_at ? [w.read_at] : [])).sort().pop() ?? a.read_failed?.read_at
  return (
    <li className="account" data-at-risk={a.at_risk || undefined}>
      <p className="who">
        <span className="name">{a.who}</span>
        <span className="meta">
          {[a.tags.map((t) => TAG[t] ?? t).join(", "), QUIET.has(a.state) ? "" : a.reason || a.state].filter(Boolean).join(". ")}
        </span>
      </p>
      {failed && (
        <p className="refresh-failed">
          {lastGood
            ? `Refresh failed${why}. The windows are the last good reading, read ${resetAt(lastGood)} (${ago(lastGood)} ago).`
            : `Refresh failed${why}. There is no good reading to keep.`}
        </p>
      )}
      {a.windows.map((w) => (
        <Meter key={`${w.name}/${w.scope ?? ""}`} value={w.used_pct} data-level={w.level}>
          <MeterLabel>
            <span className="vh">{a.who}</span> {w.label}
          </MeterLabel>
          <MeterValue />
          <MeterTrack>
            <MeterIndicator />
          </MeterTrack>
          {w.resets && <span className="reset">resets {resetAt(w.resets)}, {timeLeft(w.resets)}</span>}
          {w.at_risk && <span className="pace">on pace for {w.projected_pct}% before it resets</span>}
        </Meter>
      ))}
      <p className="renewal">{a.renews ? `plan renews ${resetAt(a.renews)}` : "plan renewal not known"}</p>
    </li>
  )
}

