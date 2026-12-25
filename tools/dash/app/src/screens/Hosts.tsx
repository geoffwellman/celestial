import { Button } from "@ui-sdk/react/button"
import { Meter, MeterIndicator, MeterTrack } from "@ui-sdk/react/meter"
import type { ReactNode } from "react"
import { useAccounts, type AccountsFeed } from "../accounts"
import type { Home } from "../api"
import { copiedAt } from "../copied"
import { clock, dayOnly, plural } from "../format"
import {
  decimalText,
  diskLevelText,
  fallText,
  gibText,
  monitorAgeText,
  useHosts,
  usdText,
  type BoxFacts,
  type HostRow,
  type HostsFeed,
} from "../hosts"
import { Services } from "./Services"
import { Link, hrefFor } from "../router"

// Hosts & spend: where work runs, how loaded this box is, and what it costs. The three cards hold one line
// per fact, label and value; the detail under them says the rest. The box, the sandboxes and the week come
// from /api/v2/hosts; the model accounts from the Accounts feed and the Home feed's balances. A figure that
// could not be read is "?", never zero. "Reading" is said only until a feed first answers, or while its answer names
// that part as still being read: an answer without it, or no answer at all, says it could not be read.
export function Hosts({ ws, home, homeError = null }: { ws: string; home: Home | null; homeError?: string | null }) {
  const hosts = useHosts()
  const accounts = useAccounts()
  const feed: HostsFeed | null = hosts.data
  const box = feed?.box ?? null
  const waiting = !feed && !hosts.error
  const pools = accounts.data?.usage?.pools ?? null
  const openrouter = home?.usage?.balances.find((b) => b.provider.toLowerCase() === "openrouter") ?? null
  // the balance comes with Home's answer: after a restart it may still be the one from before
  const copied = copiedAt(home, "usage")
  const asOf = copied ? `, as of ${clock(copied)}` : ""
  return (
    <div className="screen hosts">
      <header className="screen-head">
        <h1 tabIndex={-1}>Hosts & spend</h1>
        <p>Where work runs, how loaded it is, and what it costs.</p>
      </header>
      {hosts.error && !feed && <p className="empty">Hosts could not be read: {hosts.error}. Every figure here is unknown until it can.</p>}
      <div className="hosts-cards">
        <section className="card hosts-box" aria-labelledby="hosts-box-h">
          {box ? <BoxHead box={box} /> : <h2 id="hosts-box-h">This box</h2>}
          {box ? <BoxCard box={box} /> : <p className="meta">{waiting ? "Reading this box." : "This box could not be read."}</p>}
        </section>
        <Sandboxes feed={feed} reading={waiting || !!feed?.loading.includes("sandboxes")} />
        <ModelAccounts
          ws={ws}
          pools={pools}
          noPools={poolsText(accounts.data, accounts.error)}
          openrouter={openrouter}
          readingBalance={!home && !homeError}
          asOf={asOf}
          poolsAt={copiedAt(accounts.data, "usage")}
        />
      </div>
      <BoxDetail box={box} reading={waiting} sandboxes={feed?.sandboxes ?? null} pools={pools} openrouter={openrouter} asOf={asOf} />
      <Services />
      <Week feed={feed} reading={waiting || !!feed?.loading.includes("week")} />
    </div>
  )
}

// The box's own heading, "<host> · this box", with its health beside it: the worst of the disk, memory, swap
// and load, said in its own words. Unknown is said as unknown, never as healthy.
function BoxHead({ box }: { box: BoxFacts }) {
  const health = boxHealth(box)
  return (
    <div className="hosts-box-head">
      <h2 id="hosts-box-h">{box.host} · this box</h2>
      <span className="tag" data-state={health.state}>
        {health.text}
      </span>
    </div>
  )
}

export function boxHealth(box: BoxFacts): { state: "ok" | "warn" | "bad" | undefined; text: string } {
  const found: { rank: number; words: string }[] = []
  const note = (rank: number, words: string) => found.push({ rank, words })
  const d = box.disk.level
  if (d === "bad") note(0, "disk under 10 GiB")
  else if (d === "warn") note(1, "disk under the floor")
  else if (d === "unknown") note(2, "disk unknown")
  if (!box.memory) note(2, "memory unknown")
  else if (box.memory.used_pct >= 90) note(0, "memory nearly full")
  else if (box.memory.used_pct >= 80) note(1, "memory filling")
  if (!box.swap) note(2, "swap unknown")
  else if (box.swap.used_pct >= 90) note(0, "swap full")
  else if (box.swap.used_pct >= 50) note(1, "swap in use")
  if (!(box.cores > 0)) note(2, "load unknown")
  else if (box.load.one / box.cores > 1.5) note(0, "load well over the cores")
  else if (box.load.one / box.cores > 1) note(1, "load over the cores")
  const [worst] = [...found].sort((a, b) => a.rank - b.rank)
  if (!worst) return { state: "ok", text: "healthy" }
  return { state: worst.rank === 0 ? "bad" : worst.rank === 1 ? "warn" : undefined, text: worst.words }
}

function BoxCard({ box }: { box: BoxFacts }) {
  const a = box.agents
  const m = box.memory
  const s = box.swap
  const d = box.disk
  return (
    <dl className="kv">
      <dt>Load</dt>
      <dd>{`${box.load.one} · ${plural(box.cores, "core")}`}</dd>
      <dt>Memory</dt>
      <dd>{m ? `${m.used_pct}% · ${gibText(m.available)} available` : "?"}</dd>
      <dt>Swap</dt>
      <dd>{s ? `${s.used_pct}%` : "?"}</dd>
      <dt>Disk free</dt>
      <dd className="hosts-disk-row" data-level={d.level}>
        {d.free == null ? "?" : d.used_pct == null ? gibText(d.free) : `${gibText(d.free)} · ${d.used_pct}% used`}
      </dd>
      <dt>Agents</dt>
      <dd>{a ? `${plural(a.count, "agent")} · ${monitorAgeText(Math.max(0, (Date.now() - Date.parse(a.at)) / 1000))}` : "?"}</dd>
    </dl>
  )
}

// The box in full: the load against the cores and its age, the memory, swap and each mount, the fall of the
// disk with the monitor's age, and the writers the monitor names. Below it, the sandboxes' spend and each
// account pool's tightest window, and the notes the cards leave out.
function BoxDetail({
  box,
  reading,
  sandboxes,
  pools,
  openrouter,
  asOf,
}: {
  box: BoxFacts | null
  reading: boolean
  sandboxes: HostsFeed["sandboxes"]
  pools: Pools
  openrouter: { remaining: number | null; vetoed: boolean } | null
  // when the balance was read, in words, while it is one from before a restart; else empty
  asOf: string
}) {
  return (
    <>
      <section className="card hosts-detail" aria-labelledby="hosts-detail-h">
        <h2 id="hosts-detail-h">This box in detail</h2>
        {box ? <BoxFacts box={box} /> : <p className="meta">{reading ? "Reading this box." : "This box could not be read."}</p>}
      </section>
      <section className="card hosts-sa" aria-labelledby="hosts-sa-h">
        <h2 id="hosts-sa-h">Sandboxes and accounts</h2>
        <dl className="kv">
          {sandboxes && sandboxes.month_usd != null && (
            <>
              <dt>Sandbox spend</dt>
              <dd>
                <Bar
                  label="Sandbox spend this month, against the ceiling"
                  value={sandboxes.ceiling_usd > 0 ? (sandboxes.month_usd / sandboxes.ceiling_usd) * 100 : null}
                  text={`${usdText(sandboxes.month_usd)} of ${usdText(sandboxes.ceiling_usd)} this month`}
                />
              </dd>
            </>
          )}
          {pools?.map((p) => (
            <div key={p.name} className="hosts-pool">
              <dt>{p.name} window</dt>
              <dd>{p.tightest?.used_pct != null ? `${p.tightest.used_pct}% used, the tightest` : "?"}</dd>
            </div>
          ))}
          {openrouter?.vetoed && (
            <>
              <dt>OpenRouter</dt>
              <dd>sandbox work is held back below its floor{asOf}</dd>
            </>
          )}
        </dl>
        <p className="meta">Subscription pools have usable accounts and window use, not a dollar balance.</p>
      </section>
    </>
  )
}

function BoxFacts({ box }: { box: BoxFacts }) {
  const level = box.disk.level
  const floor = box.disk.floor_gib
  const diskWords = diskLevelText(level, floor)
  const m = box.memory
  const s = box.swap
  const mon = box.monitor
  return (
    <dl className="kv hosts-facts">
      <dt>Load</dt>
      <dd>
        <Bar label="Load over the last minute, against the cores" value={(box.load.one / box.cores) * 100} text={`${box.load.one} on ${box.cores} cores`} />
        <span className="meta">
          1, 5 and 15 minutes: {box.load.one} · {box.load.five} · {box.load.fifteen}, as of {ageText(box.at)}
        </span>
      </dd>
      <dt>Memory</dt>
      <dd>
        {m ? (
          <Bar label="Memory in use" value={m.used_pct} text={`${gibText(m.used)} used of ${gibText(m.total)} (${m.used_pct}%), ${gibText(m.available)} available`} />
        ) : (
          "?"
        )}
      </dd>
      <dt>Swap</dt>
      <dd>{s ? <Bar label="Swap in use" value={s.used_pct} text={`${gibText(s.used)} used of ${gibText(s.total)} (${s.used_pct}%)`} /> : "?"}</dd>
      <dt>Disk</dt>
      <dd>
        {box.disks.map((d) => (
          <div key={d.label} className="hosts-disk" data-level={d.label === "/" ? level : undefined}>
            {d.used_pct == null ? (
              <span>
                {d.label}: {gibText(d.free)} free
              </span>
            ) : (
              <Bar
                label={`${d.label} used`}
                value={d.used_pct}
                text={`${d.label}: ${gibText(d.free)} free, ${d.used_pct}% used${d.label === "/" && diskWords ? ` · ${diskWords}` : ""}`}
              />
            )}
          </div>
        ))}
        <span className="meta">The floor is {floor} GiB free: amber below it, red below 10 GiB.</span>
      </dd>
      <dt>Falling</dt>
      <dd>
        {fallText(mon?.fall, mon)}
        <span className="meta">
          {mon
            ? ` · the disk monitor last ran ${monitorAgeText(mon.last_pass?.age_s)}${mon.stale ? ", so it has stopped" : ""}`
            : " · the disk monitor is not read"}
        </span>
      </dd>
      <dt>Biggest Docker users</dt>
      <dd>
        {mon?.writers ? (
          mon.writers.length ? (
            <table className="small hosts-writers">
              <thead>
                <tr>
                  <th scope="col">Name</th>
                  <th scope="col">Size</th>
                  <th scope="col">Reclaimable</th>
                </tr>
              </thead>
              <tbody>
                {mon.writers.map((w) => (
                  <tr key={w.name}>
                    <td>{w.name}</td>
                    <td>{decimalText(w.size)}</td>
                    <td>{w.reclaimable != null ? decimalText(w.reclaimable) : "?"}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          ) : (
            "None named by the monitor"
          )
        ) : (
          "?"
        )}
        {mon?.writers_age_s != null && <span className="meta"> · as of {monitorAgeText(mon.writers_age_s)}</span>}
        <span className="meta"> Docker only: the monitor names nothing else.</span>
      </dd>
    </dl>
  )
}

// How old a part's read is, in words: a saved copy shows its own age, a fresh one "just now".
function readAgo(at: string): string {
  const t = Date.parse(at)
  return Number.isFinite(t) ? monitorAgeText(Math.max(0, (Date.now() - t) / 1000)) : "at an unknown time"
}

// How old the box's own read is: the feed answers from its last read, so the load says when it was taken.
function ageText(at: string): string {
  const t = Date.parse(at)
  if (!Number.isFinite(t)) return "?"
  return `${Math.max(0, Math.round((Date.now() - t) / 1000))} s ago`
}

// A value as its words, with the SDK meter beside them for the share it is of its whole. The meter is
// labelled by aria-label; the words are the visible value, so nothing is read twice.
function Bar({ label, value, text }: { label: string; value: number | null; text: string }) {
  if (value == null) return <>{text}</>
  return (
    <span className="hosts-bar">
      <span>{text}</span>
      <Meter value={Math.min(Math.max(value, 0), 100)} max={100} aria-label={label} getValueLabel={() => text}>
        <MeterTrack>
          <MeterIndicator />
        </MeterTrack>
      </Meter>
    </span>
  )
}

function Sandboxes({ feed, reading }: { feed: HostsFeed | null; reading: boolean }) {
  const sb = feed?.sandboxes ?? null
  return (
    <section className="card" aria-labelledby="hosts-sb-h">
      <h2 id="hosts-sb-h">Sandboxes</h2>
      {sb ? (
        <dl className="kv">
          <dt>Kept</dt>
          <dd>{sb.kept} not destroyed</dd>
          <dt>Running</dt>
          <dd className="one-line" title={sb.running.map((r) => `${[r.owner, r.workspace].filter(Boolean).join(" · ") || r.id} (${r.provider})`).join(", ")}>
            {sb.running.length
              ? sb.running.map((r) => `${[r.owner, r.workspace].filter(Boolean).join(" · ") || r.id} (${r.provider})`).join(", ")
              : "None running"}
          </dd>
          <dt>This month</dt>
          <dd>{sb.month_usd == null ? "?" : `${usdText(sb.month_usd)} of ${usdText(sb.ceiling_usd)}`}</dd>
          <dt>Offloads today</dt>
          <dd className="one-line" title={sb.offloads_today?.why ?? undefined}>
            {sb.offloads_today
              ? `${sb.offloads_today.count}${sb.offloads_today.why ? ` · ${sb.offloads_today.why}` : ""}`
              : "?"}
          </dd>
        </dl>
      ) : (
        <p className="meta">{reading ? "Reading the sandboxes." : "The sandboxes could not be read."}</p>
      )}
      {sb && feed?.sandboxes_at && <p className="meta">Read {readAgo(feed.sandboxes_at)}.</p>}
    </section>
  )
}

type Pools = { name: string; usable: number | null; total: number | null; tightest: { used_pct: number | null } | null }[] | null

const NO_POOLS = "No account pools are set. Make them on Accounts."

// What the card says while it has no pools to list, from what the Accounts feed answered.
function poolsText(feed: AccountsFeed | null, error: string | null): string {
  if (!feed) return error ? `Account pools could not be read: ${error}.` : "Reading the account pools."
  if (feed.set === false) return NO_POOLS
  // a read that failed is named in `unavailable` while the next one runs, and `loading` may name that one
  if (feed.unavailable.includes("gateway")) return `Account pools could not be read: ${feed.error ?? "cel gateway pools did not answer"}.`
  if (!feed.unavailable.includes("usage") && feed.loading.length) return "Reading the account pools."
  return "Account pools could not be read: cel quota did not say how they are used."
}

function ModelAccounts({
  ws,
  pools,
  noPools,
  openrouter,
  readingBalance,
  asOf,
  poolsAt,
}: {
  ws: string
  pools: Pools
  noPools: string
  openrouter: { remaining: number | null } | null
  readingBalance: boolean
  asOf: string
  // the usage of the pools when it is still from a copy: its time (b272)
  poolsAt: string | null
}) {
  let rows: ReactNode
  if (pools) {
    rows = pools.length ? (
      <dl className="kv">
        {pools.map((p) => (
          <div key={p.name} className="hosts-pool">
            <dt>{p.name}</dt>
            <dd>
              <span className="tag" data-state={p.usable === 0 ? "bad" : p.usable != null && p.total != null && p.usable < p.total ? "warn" : "ok"}>
                {p.usable ?? "?"} of {p.total ?? "?"} usable
              </span>
            </dd>
          </div>
        ))}
      </dl>
    ) : (
      <p className="meta">{NO_POOLS}</p>
    )
  } else {
    rows = <p className="meta">{noPools}</p>
  }
  return (
    <section className="card hosts-accounts" aria-labelledby="hosts-acc-h">
      <h2 id="hosts-acc-h">Model accounts</h2>
      {rows}
      {poolsAt && <p className="meta">Usage shown from {clock(poolsAt)} until it is read.</p>}
      <dl className="kv">
        <dt>OpenRouter</dt>
        <dd>{openrouter ? (openrouter.remaining == null ? "?" : `${usdText(openrouter.remaining)} left${asOf}`) : readingBalance ? "Reading the balance." : "?"}</dd>
      </dl>
      <div className="actions">
        <Button render={<Link href={hrefFor("/accounts", ws)} />}>Open Accounts</Button>
      </div>
    </section>
  )
}

function Week({ feed, reading }: { feed: HostsFeed | null; reading: boolean }) {
  const week = feed?.week ?? null
  return (
    <section className="hosts-week" aria-labelledby="hosts-week-h">
      <h2 id="hosts-week-h">Where work ran this week</h2>
      {week ? (
        <>
          <table className="phone-stack">
            <thead>
              <tr>
                <th scope="col">Host</th>
                <th scope="col">Kind</th>
                <th scope="col">Steps</th>
                <th scope="col">Agent hours</th>
                <th scope="col">Step spend</th>
              </tr>
            </thead>
            <tbody>
              {week.rows.map((r: HostRow) => (
                <tr key={r.host}>
                  <td data-label="Host">{r.host}</td>
                  <td data-label="Kind">{r.kind}</td>
                  <td data-label="Steps">{r.steps}</td>
                  <td data-label="Agent hours">{r.agent_hours}</td>
                  <td data-label="Step spend">{r.kind === "this box" ? "—" : usdText(r.spend_usd)}</td>
                </tr>
              ))}
            </tbody>
          </table>
          <p className="meta">
            Steps are pipeline steps that ended since {dayOnly(week.since)}, counted where they ran. Agent hours are their active time. Step spend is what those steps cost; a sandbox&apos;s month total is on Sandboxes. Runs read: {week.runs_read}
            {week.runs_unread ? `, not yet read: ${week.runs_unread}` : ""}. This box&apos;s own spend is a dash: its model spend is on Accounts.
          </p>
        </>
      ) : (
        <p className="meta">{reading ? "Reading the week." : "The week could not be read."}</p>
      )}
      {week && feed?.week_at && <p className="meta">Read {readAgo(feed.week_at)}.</p>}
    </section>
  )
}
