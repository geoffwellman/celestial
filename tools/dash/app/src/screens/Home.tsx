import { Button } from "@ui-sdk/react/button"
import { Meter, MeterIndicator, MeterLabel, MeterTrack, MeterValue } from "@ui-sdk/react/meter"
import {
  SegmentedControl,
  SegmentedControlIndicator,
  SegmentedControlItem,
} from "@ui-sdk/react/segmented-control"
import { useState } from "react"
import type { Agent, Feed, Home as HomeData, Product, PullRequest, UsageAccount, UsageReading } from "../api"
import { LONG_LIVED, ago, age, clock, hhmm, plural, resetAt, timeLeft } from "../format"
import { Link, hrefFor } from "../router"

const SOURCE: Record<string, string> = {
  agents: "the agent roster",
  fleet: "cel fleet",
  decisions: "decisions",
  prs: "open PRs",
  approvals: "review approvals",
  usage: "usage",
}
const sourceName = (s: string) => (s.startsWith("prs:") ? `open PRs of ${s.slice(4)}` : s.startsWith("approvals:") ? `review approvals of ${s.slice(10)}` : SOURCE[s] ?? s)

const REVIEW: Record<string, string> = {
  APPROVED: "approved",
  CHANGES_REQUESTED: "changes requested",
  REVIEW_REQUIRED: "awaiting review",
}

// A source still being read, or one that failed, is unknown: never drawn as
// zero, none or "No ...".
const pending = (d: HomeData, name: string) => d.loading.includes(name) || d.unavailable.includes(name)
const rosterKnown = (d: HomeData) => !pending(d, "agents")
const unreadRepos = (d: HomeData, repos: string[]) =>
  pending(d, "prs") ? repos : repos.filter((r) => pending(d, `prs:${r}`))
const prGaps = (d: HomeData) =>
  pending(d, "prs") ? ["every repo"] : [...d.loading, ...d.unavailable].filter((n) => n.startsWith("prs:")).map((n) => n.slice(4))
const reading = (d: HomeData, name: string) => d.loading.includes(name)
// The server's approvals answer is fresh for two minutes; older than that it says its time
const APPROVALS_FRESH_MS = 120000
const approvalsAsOf = (d: HomeData) =>
  d.approvals_as_of && (d.stale || Date.now() - Date.parse(d.approvals_as_of) > APPROVALS_FRESH_MS)
    ? ` Review approvals as of ${hhmm(d.approvals_as_of)}.`
    : ""

function Status({ status }: { status: string }) {
  return (
    <span className="status" data-status={status}>
      {status}
    </span>
  )
}

const shortModel = (m: string | null | undefined) => (m ? m.split("/").pop() : "")

function Notice({ feed }: { feed: Feed }) {
  const d = feed.data
  const lines: string[] = []
  if (feed.error) lines.push(`The dashboard server did not answer (${feed.error}). Trying again.`)
  if (d?.stale && d.as_of) lines.push(`Showing what was saved at ${hhmm(d.as_of)}; reading again.`)
  if (d?.loading.length) lines.push(`Still reading ${d.loading.map(sourceName).join(", ")}.`)
  if (d?.unavailable.length) {
    const plain = d.unavailable.filter((s) => !d.reasons?.[s])
    if (plain.length) lines.push(`Unavailable: ${plain.map(sourceName).join(", ")}. Shown as unknown, not as none.`)
    for (const s of d.unavailable.filter((x) => d.reasons?.[x])) lines.push(`Unavailable: ${sourceName(s)}, ${d.reasons![s]}.`)
  }
  return (
    <div role="status" className="notice">
      {lines.map((l) => (
        <p key={l}>{l}</p>
      ))}
    </div>
  )
}

function Stats({ d, ws }: { d: HomeData; ws: string }) {
  const working = d.agents.filter((a) => a.status === "working").length
  const blocked = d.agents.filter((a) => a.status === "blocked").length
  const long = d.agents.filter((a) => LONG_LIVED.has(a.role)).length
  const approved = d.prs.filter((p) => p.review === "APPROVED").length
  const changes = d.prs.filter((p) => p.review === "CHANGES_REQUESTED").length
  const conflicting = d.prs.filter((p) => p.mergeable === "CONFLICTING").length
  const roster = rosterKnown(d)
  const prsKnown = !pending(d, "prs")
  const prsGaps = prsKnown ? prGaps(d) : []
  const u = d.usage
  // a saved answer carries its time on every count; a count read again since shows what it reads
  const saved = d.stale && d.as_of ? ` as of ${hhmm(d.as_of)}.` : ""
  const needs = d.needsYou
  // the last known count keeps the time it was read; a count from a saved answer keeps its own
  const needsNote = needs?.as_of && (d.stale || needs.last_known)
    ? ` as of ${hhmm(needs.as_of)}${needs.last_known ? "; reading again" : ""}.`
    : ""
  return (
    <section className="stats" aria-label="Summary">
      <div className="stat">
        <h2>Needs you</h2>
        <p className="big">{needs ? needs.total : "…"}</p>
        <p>
          {needs
            ? `${needs.total
              ? `${needs.urgent ? `${needs.urgent} urgent, ` : ""}across ${plural(needs.by.length, "workspace")}`
              : "Nothing is waiting on you"}${needsNote}`
            : reading(d, "decisions")
              ? "Reading decisions..."
              : "Decisions could not be read"}
        </p>
        <Button render={<Link href={hrefFor("/decisions", ws)} />}>See what needs you</Button>
      </div>
      <div className="stat">
        <h2>Agents running</h2>
        <p className="big">{roster ? d.agents.length : "…"}</p>
        <p>
          {roster
            ? `${working} working${blocked ? `, ${blocked} blocked` : ""}. ${long} long-lived, ${d.agents.length - long} short-lived${saved}`
            : reading(d, "agents")
              ? "Reading the agent roster..."
              : "The agent roster could not be read"}
        </p>
      </div>
      <div className="stat">
        <h2>Open PRs</h2>
        <p className="big">{!prsKnown ? "…" : prsGaps.length ? (d.prs.length ? `${d.prs.length}+` : "…") : d.prs.length}</p>
        <p>
          {!prsKnown
            ? reading(d, "prs")
              ? "Reading the PR lists..."
              : "The PR lists could not be read"
            : `${approved} approved, ${changes} with changes requested${conflicting ? `, ${conflicting} conflicting` : ""}${prsGaps.length ? `. Unknown for ${prsGaps.join(", ")}` : ""}${saved}${approvalsAsOf(d)}`}
        </p>
      </div>
      <div className="stat">
        <h2>Usage</h2>
        <p className="big">{u ? u.summary.at_risk.length : "…"}</p>
        <p>
          {u
            ? `${u.summary.at_risk.length === 1 ? "window" : "windows"} at risk. Orchestrators on ${u.summary.orch.serving} of ${plural(u.summary.orch.of, "Claude account")}${saved}`
            : d.loading.includes("usage")
              ? "Reading cel quota..."
              : "cel quota could not be read"}
        </p>
      </div>
    </section>
  )
}

function PrStrip({ prs }: { prs: PullRequest[] }) {
  if (!prs.length) return null
  return (
    <span className="strip" aria-hidden="true">
      {prs.slice(0, 12).map((p) => (
        <span key={`${p.repo}#${p.number}`} data-review={p.draft ? "draft" : p.review} />
      ))}
    </span>
  )
}

function Products({ d }: { d: HomeData }) {
  const prsOf = (p: Product) => d.prs.filter((x) => x.ws === p.ws && p.repos.includes(x.repo))
  const roster = rosterKnown(d)
  return (
    <section className="panel" aria-labelledby="products-h">
      <header>
        <h2 id="products-h">Products</h2>
        <p>Each product's agent, everything else running for it, and its open PRs</p>
      </header>
      {d.products.length ? (
        <table>
          <thead>
            <tr>
              <th scope="col">Product</th>
              <th scope="col">Product agent</th>
              <th scope="col">Agents</th>
              <th scope="col">Open PRs</th>
              <th scope="col" className="num">Worktrees</th>
            </tr>
          </thead>
          <tbody>
            {d.products.map((p) => {
              return (
                <tr key={`${p.ws}/${p.name}`}>
                  <th scope="row">
                    <span className="name">{p.name}</span>
                    <span className="meta">
                      {p.ws}
                      {p.repos.length && p.repos.join() !== p.name ? `, ${p.repos.join(", ")}` : ""}
                    </span>
                  </th>
                  <td>
                    {p.agent ? (
                      <>
                        <Status status={roster ? p.agent.status : "unknown"} />
                        <span className="meta">
                          {[shortModel(p.agent.model), p.agent.unread ? `${p.agent.unread} unread` : ""].filter(Boolean).join(", ")}
                        </span>
                      </>
                    ) : roster ? (
                      <span className="meta">none</span>
                    ) : (
                      <Status status="unknown" />
                    )}
                  </td>
                  <td>
                    {roster ? p.agents.total : "…"}
                    {roster && p.agents.working > 0 && <span className="meta">{p.agents.working} working</span>}
                  </td>
                  <td>
                    <PrStrip prs={prsOf(p)} />
                    {unreadRepos(d, p.repos).length
                      ? p.prs.open
                        ? `${p.prs.open}+ open, unknown for ${unreadRepos(d, p.repos).join(", ")}`
                        : "unknown"
                      : p.prs.open
                        ? `${p.prs.open} open${p.prs.approved ? `, ${p.prs.approved} approved` : ""}${p.prs.changes ? `, ${p.prs.changes} changes` : ""}`
                        : "none"}
                  </td>
                  <td className="num">{p.worktrees ?? "…"}</td>
                </tr>
              )
            })}
          </tbody>
        </table>
      ) : (
        <p className="empty">No products in this workspace's workspace.yaml.</p>
      )}
    </section>
  )
}

const TAG: Record<string, string> = { orch: "orchestrators", workers: "workers", "not orch": "not for orchestrators" }
const QUIET = new Set(["", "ok", "enabled"])

// The reading's time and state, as cel quota gives them: nothing is said that
// the reading does not say.
function ReadingLine({ r }: { r: UsageReading | null | undefined }) {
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

function Account({ a }: { a: UsageAccount }) {
  const failed = a.state === "unreadable" || a.state === "needs_login"
  const lastGood = a.windows.flatMap((w) => (w.read_at ? [w.read_at] : [])).sort().pop()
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
            ? `Refresh failed. The windows are the last good reading, read ${resetAt(lastGood)} (${ago(lastGood)} ago).`
            : "Refresh failed. There is no good reading to keep."}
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

function UsagePanel({ d }: { d: HomeData }) {
  const u = d.usage
  return (
    <section className="panel usage" aria-labelledby="usage-h">
      <header>
        <h2 id="usage-h">Usage</h2>
        <p>Subscription windows from cel quota</p>
      </header>
      {u ? (
        <>
          <ReadingLine r={u.reading} />
          {u.groups.map((g) => (
            <div key={g.provider} className="group">
              <h3>{g.title}</h3>
              <ul>
                {g.accounts.map((a) => (
                  <Account key={a.who} a={a} />
                ))}
              </ul>
            </div>
          ))}
          {u.balances.length > 0 && (
            <div className="group">
              <h3>Pay as you go</h3>
              <ul>
                {u.balances.map((b) => (
                  <li key={`${b.provider}/${b.workspaces.join()}`} className="balance">
                    <span>
                      {b.provider}
                      {b.workspaces.length ? `, ${b.workspaces.join(", ")}` : ""}
                    </span>
                    <span className={b.vetoed ? "warn" : ""}>
                      {b.remaining == null ? "unknown" : `$${b.remaining.toFixed(2)}`}
                      {b.vetoed ? ", below its floor" : ""}
                    </span>
                  </li>
                ))}
              </ul>
            </div>
          )}
        </>
      ) : (
        <p className="empty">{d.loading.includes("usage") ? "Reading cel quota." : "cel quota could not be read."}</p>
      )}
    </section>
  )
}

const RANK: Record<string, number> = { blocked: 0, working: 1 }
const doing = (a: Agent) => {
  if (a.role === "reviewer" || a.role === "QA") return `${a.title ? `${a.title} ` : ""}(${a.repo}#${a.pr}${a.focus ? `, ${a.focus}` : ""})`
  if (a.pr) return `${a.branch ?? ""} (${a.repo}#${a.pr})`
  return a.branch ?? ""
}
const roleText = (a: Agent) => (a.role === "lane" ? `lane ${a.lane}` : a.role)

function Running({ d }: { d: HomeData }) {
  const [show, setShow] = useState<string>("all")
  const rows = d.agents
    .filter((a) => show === "all" || (show === "long") === LONG_LIVED.has(a.role))
    .sort((a, b) => (RANK[a.status] ?? 2) - (RANK[b.status] ?? 2) || a.ws.localeCompare(b.ws) || a.name.localeCompare(b.name))
  return (
    <section className="panel" aria-labelledby="running-h">
      <header>
        <h2 id="running-h">Running now</h2>
        <p>Long-lived agents keep running between jobs; short-lived ones exist for one PR</p>
        <SegmentedControl aria-label="Show agents" value={show} onValueChange={(v) => setShow(v ?? "all")}>
          <SegmentedControlIndicator />
          <SegmentedControlItem value="all">All agents</SegmentedControlItem>
          <SegmentedControlItem value="long">Long-lived</SegmentedControlItem>
          <SegmentedControlItem value="short">Short-lived</SegmentedControlItem>
        </SegmentedControl>
      </header>
      {rows.length ? (
        <table>
          <thead>
            <tr>
              <th scope="col">Agent</th>
              <th scope="col">Lifespan</th>
              <th scope="col">Status</th>
              <th scope="col">Doing</th>
              <th scope="col">Where</th>
              <th scope="col">Runtime</th>
              <th scope="col" className="num">Up</th>
            </tr>
          </thead>
          <tbody>
            {rows.map((a) => (
              <tr key={a.name}>
                <th scope="row" title={a.name}>
                  <span className="name">{a.product ?? a.ws}</span> {roleText(a)}
                </th>
                <td>
                  <span className="lifespan" data-long={LONG_LIVED.has(a.role) || undefined}>
                    {LONG_LIVED.has(a.role) ? "long-lived" : "short-lived"}
                  </span>
                </td>
                <td>
                  <Status status={a.status} />
                </td>
                <td className="doing">{doing(a) || <span className="meta">-</span>}</td>
                <td>
                  {d.box.host}
                  {a.backend && <span className="meta">{a.backend}</span>}
                </td>
                <td>{[a.runtime, shortModel(a.model)].filter(Boolean).join(", ")}</td>
                <td className="num">{ago(a.since)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      ) : (
        <p className="empty">
          {reading(d, "agents")
            ? "Reading the agent roster."
            : !rosterKnown(d)
              ? "The agent roster could not be read, so who is running is unknown."
              : "No agent is running here."}
        </p>
      )}
    </section>
  )
}

function Prs({ d }: { d: HomeData }) {
  const rows = [...d.prs].sort((a, b) => a.ws.localeCompare(b.ws) || a.repo.localeCompare(b.repo) || b.number - a.number)
  const gaps = prGaps(d)
  return (
    <section className="panel" aria-labelledby="prs-h">
      <header>
        <h2 id="prs-h">Open PRs</h2>
        <p>Approved means approved by the rule that lands it{approvalsAsOf(d)}</p>
      </header>
      {gaps.length > 0 && (
        <p className="empty">
          {pending(d, "prs")
            ? reading(d, "prs")
              ? "Reading the PR lists."
              : "The PR lists could not be read, so open PRs are unknown."
            : `Open PRs are unknown for ${gaps.join(", ")}: their lists could not be read.`}
        </p>
      )}
      {rows.length ? (
        <table>
          <thead>
            <tr>
              <th scope="col">PR</th>
              <th scope="col">Product</th>
              <th scope="col">Review</th>
              <th scope="col">Branch</th>
            </tr>
          </thead>
          <tbody>
            {rows.map((p) => (
              <tr key={`${p.ws}/${p.repo}#${p.number}`}>
                <th scope="row">
                  <a href={p.url} target="_blank" rel="noreferrer">
                    {p.repo}#{p.number}
                  </a>{" "}
                  {p.title}
                </th>
                <td>{p.product ?? p.ws}</td>
                <td>
                  <span className="review" data-review={p.review}>
                    {REVIEW[p.review] ?? p.review.toLowerCase()}
                  </span>
                  {p.waiting && p.waiting.length > 0 && <span className="meta">waiting on {p.waiting.join(", ")}</span>}
                </td>
                <td>
                  {[p.draft ? "draft" : "", p.mergeable === "CONFLICTING" ? "conflicts" : ""].filter(Boolean).join(", ") || (
                    <span className="meta">{p.branch}</span>
                  )}
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      ) : (
        gaps.length === 0 && <p className="empty">No open PRs.</p>
      )}
    </section>
  )
}

export function Home({ feed, ws }: { feed: Feed; ws: string }) {
  const d = feed.data
  return (
    <div className="screen home">
      <header className="screen-head">
        <h1 tabIndex={-1}>Home</h1>
        <p>
          Every product, the agents running for it, its open PRs and what needs you.
          {d && ` Updated ${clock(d.at)}.`}
        </p>
      </header>
      <Notice feed={feed} />
      {d ? (
        <>
          <Stats d={d} ws={ws} />
          <div className="columns">
            <div className="stack">
              <Products d={d} />
              <Running d={d} />
              <Prs d={d} />
            </div>
            <UsagePanel d={d} />
          </div>
        </>
      ) : (
        !feed.error && <p className="empty">Reading the box.</p>
      )}
    </div>
  )
}
