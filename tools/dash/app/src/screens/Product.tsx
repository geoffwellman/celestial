import { Tabs, TabsList, TabsPanel, TabsTab } from "@ui-sdk/react/tabs"
import { Button } from "@ui-sdk/react/button"
import { useEffect, useState } from "react"
import type { AgentError, Home, PullRequest, Product as ProductRow } from "../api"
import { backlogPath, productKey, useBacklog, type Row, type WeekPart } from "../backlog"
import { usePart } from "../checkpoint"
import { type Decision, type DecisionsState } from "../decisions"
import { copiedLine, copiedOnce, heldWhile } from "../copied"
import { plural, resetAt } from "../format"
import { parsePipelineKey } from "../pipelines"
import { LandAll } from "../landAll"
import { landHeld, usePulls } from "../prs"
import { Link, PRODUCT_PATH, hrefFor, navigate, useLocation } from "../router"
import { useRuns } from "../runs"
import { useTalkStatus } from "../talk"
import { Backlog } from "./Backlog"
import { PipelinePanel } from "./Pipelines"
import { Runs } from "./Runs"
import { AgentsPanel } from "./Agents"
import { PullRequests } from "./PullRequests"
import { Settings } from "./Settings"

// how many Needs you rows the Overview shows before its link to the rest
const NEEDS_YOU_ROWS = 3

// a tab's words for what it draws from Home's copy
const COPY_LINE = "Reading the box again; this is the list from"

const TABS = [
  { value: "overview", label: "Overview" },
  { value: "backlog", label: "Backlog" },
  { value: "runs", label: "Runs" },
  { value: "pulls", label: "Pull requests" },
  { value: "agents", label: "Agents" },
  { value: "pipeline", label: "Pipeline" },
  { value: "settings", label: "Settings" },
] as const
type Tab = (typeof TABS)[number]["value"]

// What waits on the owner for this product: its routed cards, and the asks its lead and orchestrator filed.
function Overview({ row, home, inbox }: { row: ProductRow; home: Home; inbox: DecisionsState }) {
  const backlog = useBacklog(row.ws)
  const talk = useTalkStatus(row.ws)
  // THIS WEEK's landed count reads the merged PRs of the workspace; its spend reads the runs' own cost
  const merged = usePulls(row.ws, "merged", 7)
  const runs = useRuns(row.ws)
  const [landing, setLanding] = useState<PullRequest | null>(null)
  const key = productKey(row)
  const waiting = inbox.data?.items?.filter((d: Decision) => d.workspace === row.ws && !d.routine && (d.route?.product === row.name || d.asker === `${row.name}-orch` || d.asker === `${row.name}-lead`))
  // the backlog's read of this product: read only when the server answered it read or stale, as it sends its items; a loading product is being read, anything else unknown
  const entry = backlog.data?.products.find((p) => p.ws === row.ws && p.name === row.name)
  const read = backlog.data && entry && (entry.state === "read" || entry.state === "stale") ? backlog.data : null
  const reading = backlog.data ? entry?.state === "loading" || (!entry && backlog.data.loading.includes(`backlog:${row.ws}`)) : !backlog.error
  const building = read?.items.filter((i: Row) => productKey(i) === key && i.status === "building")
  const landable = home.prs.filter((p) => p.ws === row.ws && p.product === row.name && p.review === "APPROVED")
  // THIS WEEK: the items whose current verdict the lead set in the seven days before the backlog was read, counted by that verdict.
  // The verdicts come as their own part (the feed's week list), read when this overview is open: the finished items are not in the first answer.
  const weekPath = read ? backlogPath("list", { ws: row.ws, part: "week" }) : null
  // the week's verdicts are cut at the read they were asked at; a verdict set since moves the stamp, and the window is applied to
  // the current read below, so an older verdict drops out of the week without a new read
  const weekPart = usePart<WeekPart>(weekPath, backlog.data?.stamp ?? "")
  const weekRows = weekPath && weekPart.path === weekPath ? (weekPart.data?.items ?? null) : null
  const weekEnd = read ? Date.parse(read.at) : NaN
  const week = read && weekRows ? weekRows.filter((i) => productKey(i) === key && i.verdict?.at && Number.isFinite(weekEnd) && weekEnd - Date.parse(i.verdict.at) <= 7 * 86400000 && Date.parse(i.verdict.at) <= weekEnd) : undefined
  const weekReading = reading || (!!read && !weekRows && !weekPart.error)
  const accepted = week?.filter((i) => i.verdict?.result === "accepted").length
  const stillRejected = week?.filter((i) => i.verdict?.result === "rejected").length
  // landed: this product's merged PRs ended in the seven days before the merged read was taken
  const mergedAt = merged.data ? Date.parse(merged.data.at) : NaN
  const landed = merged.data?.prs.filter((p) => p.ws === row.ws && p.product === row.name && p.merged_at && Date.parse(p.merged_at) <= mergedAt && mergedAt - Date.parse(p.merged_at) <= 7 * 86400000)
  // spend: the cost cel reports for this product's runs last updated in the seven days before the runs read was taken
  const runsAt = runs.data ? Date.parse(runs.data.at) : NaN
  const spent = runs.data?.runs.filter((r) => r.ws === row.ws && r.product === row.name && r.updated_at && Date.parse(r.updated_at) <= runsAt && runsAt - Date.parse(r.updated_at) <= 7 * 86400000)
  const missingCost = spent?.filter((r) => r.cost_usd == null).length ?? 0
  const spendUsd = spent?.reduce((sum, r) => sum + (r.cost_usd ?? 0), 0) ?? 0
  // THE LEAD AND BUILDER: the product's two standing agents, by their names, with their state from the roster.
  // The talk feed says whether the product has a lead at all: one that has none says so, and a lead the roster lacks is unknown until that feed is read.
  const leadName = `${row.name}-lead`
  const noLead = talk.data?.products.find((p) => p.ws === row.ws && p.name === row.name)?.lead === false
  const standing = [leadName, `${row.name}-orch`].map((name) => ({ name, agent: home.agents.find((a) => a.ws === row.ws && a.name === name) ?? null }))
  // THIS WEEK's landed count: the merged read may still be loading, have failed, or have counted the PRs landed in the week
  const landedText = merged.data ? `${landed?.length ?? 0} landed` : merged.error ? "landed unknown" : "landed: reading"
  // what this overview shows from a copy (b272), said once: the box's own list, the runs' spend and the talk status
  const copy = copiedOnce(COPY_LINE, [home, "agents", "fleet", "prs"], [runs.data], [talk.data])
  const landWaits = heldWhile(home, "prs", "approvals")
  return (
    <>
    {copy && <p className="meta" role="status">{copy}</p>}
    <div className="grid prod-overview">
      <section className="card" aria-labelledby="product-needs-h">
        <h2 id="product-needs-h">Needs you</h2>
        {waiting ? (
          waiting.length ? (
            <>
              <ul className="ov-rows">
                {waiting.slice(0, NEEDS_YOU_ROWS).map((d) => (
                  <li key={d.id} className="ov-row">
                    <span className="ov-title">{d.title}</span>
                    <Button render={<Link href={hrefFor("/inbox", row.ws, { card: d.id })} />}>
                      Answer<span className="vh">: {d.title}</span>
                    </Button>
                  </li>
                ))}
              </ul>
              {waiting.length > NEEDS_YOU_ROWS && (
                <p className="ov-more">
                  <Link href={hrefFor("/inbox", row.ws)}>All {waiting.length} waiting on you</Link>
                </p>
              )}
            </>
          ) : (
            <p className="meta">Nothing is waiting on you for {row.name}.</p>
          )
        ) : (
          <p className="meta">{inbox.data?.loading.length ? "Reading decisions." : "Decisions could not be read, so what waits on you is unknown."}</p>
        )}
      </section>
      <section className="card" aria-labelledby="product-building-h">
        <h2 id="product-building-h">Building now</h2>
        {building ? (
          building.length ? (
            <ul className="ov-rows">
              {building.map((i) => (
                <li key={i.id} className="ov-row">
                  <span className="ov-title" title={`${i.id} ${i.title}`}>
                    {i.id} {i.title}
                  </span>
                </li>
              ))}
            </ul>
          ) : (
            <p className="meta">No item of {row.name}'s backlog is building.</p>
          )
        ) : (
          <p className="meta">{reading ? "Reading the backlog." : "The backlog could not be read, so what is building is unknown."}</p>
        )}
      </section>
      <section className="card" aria-labelledby="product-land-h">
        <h2 id="product-land-h">Ready to land</h2>
        {landable.length ? (
          <ul className="ov-rows">
            {landable.map((p) => {
              const held = landHeld(p) ?? landWaits
              const text = `${p.repo}#${p.number} ${p.title}`
              return (
                <li key={p.url} className="ov-row">
                  <span className="ov-title" title={text}>
                    {text}
                  </span>
                  <Button className="primary" disabled={held !== null} onClick={() => setLanding(p)}>
                    Land <span className="vh">{p.repo}#{p.number}</span>
                  </Button>
                  {held && <span className="meta">{held}</span>}
                </li>
              )
            })}
          </ul>
        ) : (
          <p className="meta">No PR of {row.name} is approved at its head. Land all approved is in the search.</p>
        )}
      </section>
      <section className="card" aria-labelledby="product-week-h">
        <h2 id="product-week-h">This week</h2>
        {week ? (
          <p title="Items by their current verdict, set in the seven days before the backlog was read: a rejection a later accept replaced is not counted.">
            {landedText} · {accepted} accepted · {stillRejected} rejected
          </p>
        ) : (
          <p className="meta">{weekReading ? "Reading the backlog." : "The backlog could not be read, so this week is unknown."}</p>
        )}
        {runs.data ? (
          <>
            <p>
              Spend ${spendUsd.toFixed(2)} on its runs
              {missingCost > 0 && <span className="meta"> · {plural(missingCost, "run")} with no cost read</span>}
            </p>
            <p className="meta">run cost; pool spend is per account</p>
          </>
        ) : runs.error ? (
          <p className="meta">The runs could not be read, so this week's spend is unknown.</p>
        ) : (
          <p className="meta">Reading the runs.</p>
        )}
      </section>
      <section className="card" aria-labelledby="product-lead-h">
        <h2 id="product-lead-h">Lead and builder</h2>
        {home.loading.includes("agents") && !home.agents.length ? (
          <p className="meta">Reading the agent roster.</p>
        ) : home.unavailable.includes("agents") ? (
          <p className="meta">The agent roster could not be read, so this product's agents are unknown.</p>
        ) : (
          <ul>
            {standing.map(({ name, agent }) => (
              <li key={name}>
                {name}: {name === leadName && noLead ? "no lead" : agent ? stateOf(agent) : name === leadName && !talk.data ? "unknown" : "not running"}
              </li>
            ))}
          </ul>
        )}
        <p>
          <Button render={<Link href={hrefFor("/talk", row.ws, { product: `${row.ws}/${row.name}` })} aria-label={`Talk to ${row.name}`} />}>Talk</Button>
        </p>
      </section>
      <LandAll
        open={landing !== null}
        onOpenChange={(open) => {
          if (!open) setLanding(null)
        }}
        prs={landing ? [landing] : []}
        title={landing ? `Land ${landing.repo}#${landing.number}` : "Land"}
        waits={landWaits}
      />
    </div>
    </>
  )
}

// A roster row's state: its status, or, for a turn that ended on an error, that
// error and when the turn ended. Never a status that reads as working for it.
function stateOf(a: { status: string; error?: AgentError | null }) {
  if (!a.error) return a.status
  return a.error.since ? `error since ${resetAt(a.error.since)}: ${a.error.message}` : `error: ${a.error.message}`
}


// a product's page address naming that product, with every other option the address carries kept in its order: the bare-name
// redirect and the links to one product of several all build it this way
function productHref(query: URLSearchParams, product: string) {
  const next = new URLSearchParams({ product })
  query.forEach((value, name) => {
    if (name !== "product") next.append(name, value)
  })
  return `${PRODUCT_PATH}?${next}`
}

// A product's page: its tabs, each showing only that product's data. The tab is in the URL.
export function Product({ ws, home, inbox }: { ws: string; home: Home | null; inbox: DecisionsState }) {
  const { query } = useLocation()
  const key = query.get("product") ?? ""
  const tab: Tab = TABS.find((t) => t.value === query.get("tab"))?.value ?? "overview"
  // a bare name (`/product/celestial`) is the product of that name, when only one workspace has one
  const named = home && key && !key.includes("/") ? home.products.filter((p) => p.name === key) : []
  const only = named.length === 1 ? productKey(named[0]) : null
  // the redirect keeps every option the address carries (the tab, and a tab's filters: state, days, show) and names the product
  const search = query.toString()
  // the same address without the workspace filter, for the way to look in every workspace
  const everywhere = new URLSearchParams(search)
  everywhere.delete("ws")
  useEffect(() => {
    if (only) navigate(productHref(new URLSearchParams(search), only), true)
  }, [only, search])
  const reading = <p className="empty">Reading the product.</p>
  const row = home?.products.find((p) => productKey(p) === key) ?? null
  // the address names the workspace and the product, so a tab that needs no more than that does not wait for Home's answer (b272);
  // once it is in, a product this box has not got is said below
  const at = row ?? (home ? null : parsePipelineKey(key))
  if (!home && !at) return <div className="screen product">{reading}</div>
  if (!at) {
    return (
      <div className="screen product">
        <h1 tabIndex={-1}>Product</h1>
        {only ? (
          <p className="empty">Opening {key}.</p>
        ) : named.length > 1 ? (
          <>
            <p className="empty">More than one workspace has a product called {key}:</p>
            <ul>
              {named.map((p) => (
                <li key={productKey(p)}>
                  <Link href={productHref(query, productKey(p))}>{p.name} ({p.ws})</Link>
                </li>
              ))}
            </ul>
          </>
        ) : (
          ws !== "all" && key && !key.includes("/") ? (
            <p className="empty">
              No product {key} in {ws}. <Link href={productHref(everywhere, key)}>Look in every workspace</Link>
            </p>
          ) : (
            <p className="empty">No product {key || "given"} on this box.</p>
          )
        )}
      </div>
    )
  }
  // each tab says the time of its own copy; the agents are Home's
  const copied = tab === "agents" ? copiedLine(home, COPY_LINE, "agents", "fleet") : null
  return (
    <div className="screen product">
      <header className="screen-head">
        <p className="product-crumb muted">Product · {at.ws} workspace</p>
        <h1 tabIndex={-1}>{at.name}</h1>
        {copied && <p className="meta" role="status">{copied}</p>}
      </header>
      <Tabs
        key={key}
        value={tab}
        onValueChange={(next) => {
          if (next) navigate(hrefFor(PRODUCT_PATH, ws, { product: key, tab: next }))
        }}
      >
        <TabsList aria-label="Product views" className="product-tabs">
          {TABS.map((t) => (
            <TabsTab key={t.value} value={t.value}>
              {t.label}
            </TabsTab>
          ))}
        </TabsList>
        <TabsPanel value="overview">{tab === "overview" && (row && home ? <Overview row={row} home={home} inbox={inbox} /> : reading)}</TabsPanel>
        <TabsPanel value="backlog">{tab === "backlog" && <Backlog ws={at.ws} product={key} />}</TabsPanel>
        <TabsPanel value="runs">{tab === "runs" && <Runs ws={ws} reads={at.ws} product={key} />}</TabsPanel>
        <TabsPanel value="pulls">{tab === "pulls" && (row ? <PullRequests ws={ws} scope={row} /> : reading)}</TabsPanel>
        <TabsPanel value="agents">{tab === "agents" && (home ? <AgentsPanel held={heldWhile(home, "agents")} agents={home.agents.filter((a) => a.ws === at.ws && a.product === at.name)} reading={home.loading.includes("agents") && !home.agents.length} unavailable={home.unavailable.includes("agents")} scope={`for ${at.name}`} /> : reading)}</TabsPanel>
        <TabsPanel value="pipeline">{tab === "pipeline" && <PipelinePanel ws={at.ws} product={at.name} />}</TabsPanel>
        <TabsPanel value="settings">
          {tab === "settings" && <>
            {row?.lanes.filter((l) => l.error).map((l) => <p className="notice" key={l.name}>{l.name} ({stateOf(l)})</p>)}
            <Settings ws={at.ws} product={key} />
          </>}
        </TabsPanel>
      </Tabs>
    </div>
  )
}
