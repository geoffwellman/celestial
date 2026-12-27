import { Button } from "@ui-sdk/react/button"
import { useLayoutEffect, useRef, useState, type ReactNode } from "react"
import { KIND_LABEL, hrefOfRow, newsOf, seenOf, sendSeen, useMarked, type NewsFeed } from "../activity"
import { NO_ANSWER, usePress } from "../press"
import { useAccounts } from "../accounts"
import { type Feed, type PullRequest } from "../api"
import { COPY_WORDS, copiedAt, heldWhile, sourceName } from "../copied"
import { diskLevelText, gibText } from "../hosts"
import { productKey } from "../backlog"
import { entriesOf, entriesWaiting, type DecisionsState } from "../decisions"
import { age, ago, clock, plural, resetAt } from "../format"
import { LandAll } from "../landAll"
import { Link, PRODUCT_PATH, RISK_CHECKS, hrefFor } from "../router"
import { runKey, useRuns } from "../runs"
import type { ShellData } from "../shell"
import { VisualStrip, isRiskCard } from "../visuals"

// `reading` names the other sources whose first read is still running, `more` says what could not be read
function Notice({ feed, reading, lines: more, copied }: { feed: Feed; reading: string[]; lines: string[]; copied: { at: string; parts: string[] } | null }) {
  const d = feed.data
  const lines: string[] = []
  if (feed.error) lines.push(`The dashboard server did not answer (${feed.error}). Trying again.`)
  const still = [...new Set([...(d?.loading ?? []).map(sourceName), ...reading])]
  if (still.length) lines.push(`Still reading ${still.join(", ")}.`)
  // everything this page shows from a copy in one line, with the oldest time of it: Home's own, the runs' and the accounts' (b272)
  const from = [copiedAt(d), copied?.at].filter((t): t is string => !!t).sort()[0]
  if (from) lines.push(d?.saved ? `${COPY_WORDS.reading} ${clock(from)}.` : `Shown from ${clock(from)} until it is read: ${[...(d?.from_copy ?? []), ...(copied?.parts ?? [])].map(sourceName).join(", ")}.`)
  if (d?.last_good_as_of) lines.push(`${COPY_WORDS.failed} ${clock(d.last_good_as_of)}.`)
  if (d?.unavailable.length) {
    const plain = d.unavailable.filter((s) => !d.reasons?.[s])
    if (plain.length) lines.push(`Unavailable: ${plain.map(sourceName).join(", ")}. Shown as unknown, not as none.`)
    for (const s of d.unavailable.filter((x) => d.reasons?.[x])) lines.push(`Unavailable: ${sourceName(s)}, ${d.reasons![s]}.`)
  }
  lines.push(...more)
  return (
    <div role="status" className="notice">
      {lines.map((l) => (
        <p key={l}>{l}</p>
      ))}
    </div>
  )
}

const SHOWN = 5

// One card: its heading, its count when it has one, the link to the page it is about, and its rows. `more` says how many rows are not shown.
function Card({ id, title, count, see, children, more }: { id: string; title: string; count?: number; see?: { href: string; label: string }; children: ReactNode; more?: number }) {
  const rows = useRef<HTMLUListElement>(null)
  // A row's title and the status beside it are each one line cut with an ellipsis (styles.css). Each one's whole text
  // is its title, read from what the row draws, so the part cut off stays there for a pointer and for a screen reader.
  useLayoutEffect(() => {
    for (const line of rows.current?.querySelectorAll<HTMLElement>(':scope > li > :first-child:not([data-slot="button"]), :scope > li > .meta') ?? []) line.title = line.textContent ?? ""
  })
  return (
    <section className="card home-card" aria-labelledby={`${id}-h`}>
      <header className="card-head">
        <h2 id={`${id}-h`}>{title}</h2>
        {count != null && count > 0 && <span className="card-count meta">{count}</span>}
        {see && (
          <Link className="next" href={see.href}>
            {see.label}
          </Link>
        )}
      </header>
      <ul className="rows" ref={rows}>
        {children}
      </ul>
      {more ? (
        <p className="meta">
          and {more} more{see ? <>: <Link href={see.href}>{see.label}</Link></> : ""}
        </p>
      ) : null}
    </section>
  )
}

const prRef = (p: PullRequest) => `${p.repo}#${p.number}`
// where a group of stuck PRs is seen: its product's PR list filtered to them when one product holds them all, else the workspace's PR list, filtered the same
const groupHref = (ws: string, members: PullRequest[]) => {
  const [first] = members
  const one = members.every((p) => p.ws === first.ws && p.product === first.product)
  return (one && first.product ? productHref(ws, first, "pulls", "stuck") : null) ?? hrefFor("/pulls", ws, { show: "stuck" })
}
// the product page's tab for a PR or an agent, filtered to what the card shows; the PR's own page when its product is not known
const productHref = (ws: string, p: { ws: string; product: string | null }, tab: string, show?: string) =>
  p.product ? hrefFor(PRODUCT_PATH, ws, { product: productKey({ ws: p.ws, product: p.product }), tab, ...(show ? { show } : {}) }) : null

// a PR's row: its ref and title in the ink colour, not the link colour; the link goes to its product's PR list at the filter
function PrLink({ ws, p, show }: { ws: string; p: PullRequest; show: string }) {
  const href = productHref(ws, p, "pulls", show)
  const label = (
    <>
      {prRef(p)} {p.title}
    </>
  )
  return href ? <Link href={href}>{label}</Link> : <a href={p.url} target="_blank" rel="noreferrer">{label}</a>
}

// Stuck PRs with the same problem, one group per reason: "70 PRs conflicting across 4 products". A group of one PR is
// that PR's own row, named.
function groupStuck(prs: PullRequest[]) {
  const groups = new Map<string, PullRequest[]>()
  for (const p of prs) {
    const reason = p.mergeable === "CONFLICTING" ? "conflicting" : "changes requested"
    groups.set(reason, [...(groups.get(reason) ?? []), p])
  }
  return [...groups].map(([reason, members]) => ({ reason, members }))
}

export function Home({ feed, ws, shell = null, news, inbox }: { feed: Feed; ws: string; shell?: ShellData | null; news: { data: NewsFeed | null; error: string | null }; inbox: DecisionsState }) {
  const d = feed.data
  const runs = useRuns(ws)
  const accounts = useAccounts()
  // what this page shows of runs and accounts from a copy: one line, with the earliest time they were saved (b272)
  const runsAt = copiedAt(runs.data)
  const accountsAt = copiedAt(accounts.data)
  const copiedParts = [runsAt && "runs", accountsAt && "accounts"].filter((p): p is string => !!p)
  const copied = copiedParts.length ? { at: [runsAt, accountsAt].filter((t): t is string => !!t).sort()[0], parts: copiedParts } : null
  const mark = useMarked()
  const { pressing, press } = usePress()
  const [markNote, setMarkNote] = useState("")
  // the same mark as Activity's: its words show at once and hold the button, and cel's answer or no answer is said
  const markNow = async () => {
    setMarkNote("")
    const pressed = await press("Marking the news as seen.", sendSeen)
    if (pressed.kind !== "answered" || pressed.sent.unknown) {
      setMarkNote(NO_ANSWER)
      return
    }
    const r = seenOf(pressed.sent)
    if (!r.ok) setMarkNote(`Not marked as seen: ${r.text}`)
  }
  const [landing, setLanding] = useState<PullRequest[] | null>(null)

  const asks = (Array.isArray(inbox.data?.items) ? inbox.data.items : []).filter((x) => !x.routine)
  // the Inbox's own count, as the rail counts it: a group is one entry, and its lead's card is the row that stands for it
  const waiting = entriesWaiting(asks)
  const rows = entriesOf(asks).map((e) => e.lead)
  const landable = (d?.prs ?? []).filter((p) => p.review === "APPROVED" && !p.draft && p.mergeable !== "CONFLICTING")
  const stuckPrs = (d?.prs ?? []).filter((p) => !p.draft && (p.mergeable === "CONFLICTING" || p.review === "CHANGES_REQUESTED"))
  const blocked = (d?.agents ?? []).filter((a) => a.status === "blocked")
  const runList = Array.isArray(runs.data?.runs) ? runs.data.runs : []
  const stuckRuns = runList.filter((r) => r.status === "parked" || r.status === "halted")
  const running = runList.filter((r) => r.status === "running" || r.status === "new")
  const working = (d?.agents ?? []).filter((a) => a.status === "working")
  // what is at risk, one row per warning: a window on pace to run out or used up, an account needing a login or
  // unreadable; healthy windows stay on Accounts. Each row names its provider and the pools its address is in on
  // Accounts, so two rows for one address never read alike, and says what to do; it wraps rather than being cut.
  // The summary's own names stand in for one the groups do not list.
  const MOVE = "Move a workspace to a pool with room on Accounts."
  const groups = d?.usage?.groups ?? []
  const labelOf = (provider: string, who: string) => {
    const title = groups.find((g) => g.provider === provider)?.title ?? provider
    const pools = [...new Set(accounts.data?.accounts?.flatMap((x) => (x.provider === provider && x.email === who && x.pool ? [x.pool] : [])) ?? [])]
    return `${who} · ${title}${pools.length ? ` · ${pools.length > 1 ? "pools" : "pool"} ${pools.join(" and ")}` : ""}`
  }
  const riskLines = groups.flatMap((g) => g.accounts.map((a) => ({ provider: g.provider, a }))).flatMap(({ provider, a }) => {
    const base = { provider, who: a.who, label: labelOf(provider, a.who) }
    if (a.state === "needs_login") {
      const hint = /^needs login: (.+)$/.exec(a.reason)
      return [{ ...base, key: `${provider}/${a.who}`, said: "needs logging in again", todo: hint ? `Run ${hint[1]}.` : "Log it in again on the box." }]
    }
    if (a.state === "unreadable") return [{ ...base, key: `${provider}/${a.who}`, said: `could not be read${a.reason ? `: ${a.reason}` : ""}`, todo: "Check it on Accounts." }]
    const lines = a.windows
      .filter((w) => w.at_risk || w.used_pct >= 100)
      .map((w) => ({
        ...base,
        key: `${provider}/${a.who}/${w.name}/${w.scope ?? ""}`,
        said: `${w.label} ${w.used_pct >= 100 ? "used up" : `on pace for ${w.projected_pct}%`}${w.resets ? ` - resets ${resetAt(w.resets)}` : ""}`,
        todo: MOVE,
      }))
    return lines.length || !a.at_risk ? lines : [{ ...base, key: `${provider}/${a.who}`, said: a.reason || "at risk", todo: MOVE }]
  })
  const usage = (d?.usage?.summary.at_risk ?? []).filter((u) => !riskLines.some((l) => l.who === u.who && l.provider === u.provider))
  const pools = (accounts.data?.usage?.pools ?? []).filter((p) => p.usable === 0)
  const risk = shell?.counts.risk ?? 0
  // the disk line shows whenever free space is under the box floor (or under 10 GiB), and links to Hosts & spend
  const disk = shell?.box.disk ?? null
  const diskLow = disk?.free != null && (disk.level === "warn" || disk.level === "bad")
  const riskCalls = (inbox.data?.items ?? []).filter(isRiskCard).flatMap((d) => (d.prs ?? []).map((p) => ({ key: `${d.id}|${p.ref}`, workspace: d.workspace, ref: p.ref, visuals: p.visuals ?? null, qa: p.qa ?? null, ui: p.ui ?? null, reading: p.reading === true })));
  // routine notices stay on Activity: Home's card is what happened, not what was reported about it
  const fresh = newsOf(news.data, mark).fresh
  const seen = fresh.filter((i) => i.kind !== "notice")

  // A first read still running has nothing to show yet: said as that, not as a read that failed. A list from before
  // stands on its own while it is read again.
  const reading: string[] = []
  if (inbox.data?.loading.length && inbox.data.items === null) reading.push("decisions")
  if (runs.data?.loading?.length && !runList.length) reading.push("runs")
  if (accounts.data?.loading.length && !accounts.data.accounts?.length) reading.push("accounts")
  if (news.data?.loading.length && !news.data.items.length) reading.push("what happened since you last looked")
  // What could not be read is unknown: said, and never drawn as an empty card.
  const unknown: string[] = []
  if (inbox.error || (inbox.data?.items === null && !inbox.data.loading.length)) unknown.push("Decisions could not be read, so what needs you is unknown.")
  if (runs.error) unknown.push("Runs could not be read, so what is running or stuck may be incomplete.")
  if (accounts.error) unknown.push("Accounts could not be read, so pools with no usable account are unknown.")
  if (news.error && !news.data) unknown.push("What happened since you last looked could not be read.")
  const settled =
    !!d && !d.loading.length && !!inbox.data && !reading.length && !inbox.data.loading.length && !!runs.data && !runs.data.loading?.length && !!accounts.data && !!news.data
  // quiet is a claim about everything: only once every feed answered and nothing was unreadable
  const quiet = settled && !unknown.length && !d?.unavailable.length

  const cards = {
    needs: asks.length > 0,
    land: landable.length > 0,
    stuck: stuckPrs.length + blocked.length + stuckRuns.length > 0,
    risk: riskLines.length + usage.length + pools.length + risk + (diskLow ? 1 : 0) > 0,
    running: running.length + working.length > 0,
    since: seen.length > 0,
  }
  const any = Object.values(cards).some(Boolean)

  return (
    <div className="screen home">
      <header className="screen-head">
        <h1 tabIndex={-1}>Home</h1>
        <p>
          Only what needs you: what is ready, stuck, at risk and running.
          {d && ` Updated ${clock(d.at)}.`}
        </p>
      </header>
      <Notice feed={feed} reading={reading} lines={unknown} copied={copied} />
      {d ? (
        <>
          {!any && (
            <p className="empty">
              {quiet
                ? "Nothing needs you, nothing is stuck or at risk, and nothing is running."
                : settled
                  ? "Nothing to show from what could be read; what could not be read is named above."
                  : "Reading the box."}
            </p>
          )}
          <div className="grid home-cards">
            {cards.needs && (
              <Card id="home-needs" title="Needs you" see={{ href: hrefFor("/inbox", ws), label: `All ${waiting} in Inbox` }} more={Math.max(0, waiting - SHOWN)}>
                {rows.slice(0, SHOWN).map((a) => (
                  <li key={a.id} className="two-line">
                    <span>
                      {a.urgent && <b className="urgent">Urgent </b>}
                      {a.title}
                    </span>{" "}
                    <span className="meta">
                      {a.workspace}
                      {a.age_secs != null ? `, asked ${age(a.age_secs)}${a.age_secs < 90 ? "" : " ago"}` : ""}
                    </span>{" "}
                    <Button render={<Link href={hrefFor("/inbox", ws, { card: a.id })} />}>
                      Answer<span className="vh">: {a.title}</span>
                    </Button>
                  </li>
                ))}
              </Card>
            )}
            {cards.land && (
              <Card id="home-land" title="Ready to land" count={landable.length} more={Math.max(0, landable.length - SHOWN)}>
                {landable.slice(0, SHOWN).map((p) => (
                  <li key={`${p.ws}/${prRef(p)}`}>
                    <PrLink ws={ws} p={p} show="approved" />
                    <Button disabled={heldWhile(d) !== null} onClick={() => setLanding([p])}>
                      Land{" "}
                      <span className="vh">{prRef(p)}</span>
                    </Button>
                  </li>
                ))}
                <li>
                  <Button className="primary" disabled={heldWhile(d) !== null} onClick={() => setLanding(landable)}>
                    Land all {landable.length}
                  </Button>
                </li>
              </Card>
            )}
            {cards.stuck && (
              <Card id="home-stuck" title="Stuck" count={stuckPrs.length + blocked.length + stuckRuns.length} more={Math.max(0, groupStuck(stuckPrs).length + blocked.length + stuckRuns.length - SHOWN)}>
                {[
                  ...groupStuck(stuckPrs).flatMap(({ reason, members }) =>
                    members.length === 1 ? (
                      <li key={`pr/${members[0].ws}/${prRef(members[0])}`}>
                        <PrLink ws={ws} p={members[0]} show="stuck" />{" "}
                        <span className="meta">{reason === "conflicting" ? "conflicts with its base" : "changes requested"}</span>
                      </li>
                    ) : (
                      <li key={`pr/${reason}`}>
                        <Link href={groupHref(ws, members)}>
                          {members.length} PRs {reason === "conflicting" ? "conflicting" : "with changes requested"} across {plural(new Set(members.map((p) => `${p.ws}/${p.product ?? p.repo}`)).size, "product")}
                        </Link>
                      </li>
                    ),
                  ),
                  ...blocked.map((a) => {
                    const href = productHref(ws, a, "agents")
                    return (
                      <li key={`agent/${a.name}`}>
                        {href ? <Link href={href}>{a.name}</Link> : a.name}{" "}
                        <span className="meta">blocked</span>
                      </li>
                    )
                  }),
                  ...stuckRuns.map((r) => (
                    <li key={`run/${runKey(r)}`}>
                      <Link href={hrefFor("/runs", ws, { run: runKey(r) })}>
                        {r.product} run {r.id}
                      </Link>{" "}
                      <span className="meta">{r.status}{r.said ? `, ${r.said}` : ""}</span>
                    </li>
                  )),
                ].slice(0, SHOWN)}
              </Card>
            )}
            {cards.risk && (
              <Card id="home-risk" title="At risk" see={{ href: hrefFor("/accounts", ws), label: "Open Accounts" }}>
                {riskLines.map((l) => (
                  <li className="two-line" key={l.key}>
                    <span>{l.label}</span>{" "}
                    <span className="meta">
                      {l.said}. {l.todo}
                    </span>
                  </li>
                ))}
                {usage.map((u) => (
                  <li className="two-line" key={`${u.provider}/${u.who}/${u.window}`}>
                    <span>{labelOf(u.provider, u.who)}</span>{" "}
                    <span className="meta">
                      {u.window} on pace to run out before it resets. {MOVE}
                    </span>
                  </li>
                ))}
                {pools.map((p) => (
                  <li key={`pool/${p.name}`}>
                    <span>Pool {p.name}</span>{" "}
                    <span className="meta">has no usable account</span>
                  </li>
                ))}
                {disk && diskLow && disk.free != null && (
                  <li>
                    <Link href={hrefFor("/hosts", ws)}>Disk: {gibText(disk.free)} free</Link>{" "}
                    <span className="meta">{diskLevelText(disk.level, disk.floor_gib)}</span>
                  </li>
                )}
                {risk > 0 && (
                  <li>
                    <Link href={hrefFor(RISK_CHECKS.path, ws, RISK_CHECKS.open)}>{plural(risk, "risk call")} to check</Link>
                  </li>
                )}
                {riskCalls.slice(0, 3).map((c) => (
                  <li className="two-line" key={c.key}>
                    <Link href={hrefFor("/risk", c.workspace, { pr: c.ref })}>{c.ref}</Link>
                    <div style={{ gridColumn: "1 / -1" }}>
                      <VisualStrip label={c.ref} visuals={c.visuals} ui={c.ui} reading={c.reading} qa={c.qa} />
                    </div>
                  </li>
                ))}
                {riskCalls.length > 3 && (
                  <li><Link href={hrefFor("/risk", ws)}>See all {riskCalls.length} on Risk</Link></li>
                )}
              </Card>
            )}
            {cards.running && (
              <Card id="home-running" title="Running now" see={{ href: hrefFor("/runs", ws), label: "Open Runs" }} more={Math.max(0, running.length + working.length - SHOWN)}>
                {[
                  ...running.map((r) => (
                    <li key={`run/${runKey(r)}`}>
                      <Link href={hrefFor("/runs", ws, { run: runKey(r) })}>
                        {r.product} run {r.id}
                      </Link>{" "}
                      <span className="meta">{r.said}</span>
                    </li>
                  )),
                  ...working.map((a) => {
                    const href = productHref(ws, a, "agents")
                    return (
                      <li key={`agent/${a.name}`}>
                        {href ? <Link href={href}>{a.name}</Link> : a.name}{" "}
                        <span className="meta">working{a.branch ? ` on ${a.branch}` : ""}</span>
                      </li>
                    )
                  }),
                ].slice(0, SHOWN)}
              </Card>
            )}
            {cards.since && (
              <Card id="home-since" title="Since you last looked" see={{ href: hrefFor("/activity", ws), label: `All ${fresh.length} in Activity` }} more={Math.max(0, seen.length - SHOWN)}>
                {seen.slice(0, SHOWN).map((i, n) => {
                  const to = hrefOfRow(i, ws, d?.products ?? [])
                  return (
                    <li key={`${i.ts}/${n}`}>
                      <span>
                        {to ? to.external ? <a href={to.href} target="_blank" rel="noreferrer">{i.text}</a> : <Link href={to.href}>{i.text}</Link> : i.text}
                      </span>{" "}
                      <span className="meta">
                        {KIND_LABEL[i.kind] ?? i.kind}, {ago(i.ts)}
                        {Date.now() - new Date(i.ts).getTime() < 90_000 ? "" : " ago"}
                      </span>
                    </li>
                  )
                })}
                <li>
                  <Button aria-disabled={pressing !== null || undefined} onClick={() => pressing === null && void markNow()}>
                    Mark as seen
                  </Button>
                  <span className="meta">
                    {pressing ?? markNote}
                  </span>
                </li>
              </Card>
            )}
          </div>
        </>
      ) : (
        !feed.error && <p className="empty">Reading the box.</p>
      )}
      <LandAll open={landing !== null} onOpenChange={(open) => !open && setLanding(null)} prs={landing ?? []} title={landing?.length === 1 ? `Land ${prRef(landing[0])}` : undefined} waits={heldWhile(d)} />
    </div>
  )
}
