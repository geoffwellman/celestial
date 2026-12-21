import { Tabs, TabsList, TabsPanel, TabsTab } from "@ui-sdk/react/tabs"
import { useEffect } from "react"
import type { AgentError, Home, Product as ProductRow } from "../api"
import { productKey, useBacklog, type Item } from "../backlog"
import { type Decision, type DecisionsState } from "../decisions"
import { plural, resetAt } from "../format"
import { Link, PRODUCT_PATH, hrefFor, navigate, useLocation } from "../router"
import { useTalkStatus } from "../talk"
import { Backlog } from "./Backlog"
import { PipelinePanel } from "./Pipelines"
import { Runs } from "./Runs"
import { AgentsPanel } from "./Agents"
import { PullRequests } from "./PullRequests"
import { Settings } from "./Settings"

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
  const key = productKey(row)
  const waiting = inbox.data?.items?.filter((d: Decision) => d.workspace === row.ws && !d.routine && (d.route?.product === row.name || d.asker === `${row.name}-orch` || d.asker === `${row.name}-lead`))
  // the backlog's read of this product: read only when the server answered it read or stale, as it sends its items; a loading product is being read, anything else unknown
  const entry = backlog.data?.products.find((p) => p.ws === row.ws && p.name === row.name)
  const read = backlog.data && entry && (entry.state === "read" || entry.state === "stale") ? backlog.data : null
  const reading = backlog.data ? entry?.state === "loading" || (!entry && backlog.data.loading.includes(`backlog:${row.ws}`)) : !backlog.error
  const building = read?.items.filter((i: Item) => productKey(i) === key && i.status === "building")
  const landable = home.prs.filter((p) => p.ws === row.ws && p.product === row.name && p.review === "APPROVED")
  // THIS WEEK: the items whose current verdict the lead set in the seven days before the backlog was read, counted by that verdict
  const weekEnd = read ? Date.parse(read.at) : NaN
  const week = read?.items.filter((i: Item) => productKey(i) === key && i.verdict?.at && Number.isFinite(weekEnd) && weekEnd - Date.parse(i.verdict.at) <= 7 * 86400000 && Date.parse(i.verdict.at) <= weekEnd)
  const accepted = week?.filter((i) => i.verdict?.result === "accepted").length
  const stillRejected = week?.filter((i) => i.verdict?.result === "rejected").length
  // THE LEAD AND BUILDER: the product's two standing agents, by their names, with their state from the roster.
  // The talk feed says whether the product has a lead at all: one that has none says so, and a lead the roster lacks is unknown until that feed is read.
  const leadName = `${row.name}-lead`
  const noLead = talk.data?.products.find((p) => p.ws === row.ws && p.name === row.name)?.lead === false
  const standing = [leadName, `${row.name}-orch`].map((name) => ({ name, agent: home.agents.find((a) => a.ws === row.ws && a.name === name) ?? null }))
  return (
    <div className="grid">
      <section className="card" aria-labelledby="product-needs-h">
        <h2 id="product-needs-h">Needs you</h2>
        {waiting ? (
          waiting.length ? (
            <ul>
              {waiting.map((d) => (
                <li key={d.id}>
                  <Link href={hrefFor("/inbox", row.ws, { card: d.id })}>{d.title}</Link>
                </li>
              ))}
            </ul>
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
            <ul>
              {building.map((i) => (
                <li key={i.id}>
                  {i.id} {i.title}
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
          <ul>
            {landable.map((p) => (
              <li key={p.url}>
                {p.repo}#{p.number} {p.title}
              </li>
            ))}
          </ul>
        ) : (
          <p className="meta">No PR of {row.name} is approved at its head. Land all approved is in the search.</p>
        )}
      </section>
      <section className="card" aria-labelledby="product-agents-h">
        <h2 id="product-agents-h">Agents</h2>
        {home.loading.includes("agents") ? (
          <p className="meta">Reading the agent roster.</p>
        ) : home.unavailable.includes("agents") ? (
          <p className="meta">The agent roster could not be read, so this product's agents are unknown.</p>
        ) : (
          <p>
            {plural(row.agents.total, "agent")}, {row.agents.working} working, {row.agents.blocked} blocked.
          </p>
        )}
      </section>
      <section className="card" aria-labelledby="product-week-h">
        <h2 id="product-week-h">This week</h2>
        {week ? (
          <>
            <p>
              {accepted} accepted · {stillRejected} still rejected
            </p>
            <p className="meta">Items by their current verdict, set in the seven days before the backlog was read: a rejection a later accept replaced is not counted.</p>
          </>
        ) : (
          <p className="meta">{reading ? "Reading the backlog." : "The backlog could not be read, so this week is unknown."}</p>
        )}
        <p className="meta">Spend for one product is not read yet; Hosts &amp; spend shows the box's.</p>
      </section>
      <section className="card" aria-labelledby="product-lead-h">
        <h2 id="product-lead-h">Lead and builder</h2>
        {home.loading.includes("agents") ? (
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
          <Link href={hrefFor("/talk", row.ws)}>Talk to them</Link>
        </p>
      </section>
    </div>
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
  if (!home) return <div className="screen product"><p className="empty">Reading the product.</p></div>
  const row = home.products.find((p) => productKey(p) === key) ?? null
  if (!row) {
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
  return (
    <div className="screen product">
      <header className="screen-head">
        <div className="muted">Product · {row.ws} workspace</div>
        <h1 tabIndex={-1}>{row.name}</h1>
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
        <TabsPanel value="overview">{tab === "overview" && <Overview row={row} home={home} inbox={inbox} />}</TabsPanel>
        <TabsPanel value="backlog">{tab === "backlog" && <Backlog ws={row.ws} product={key} />}</TabsPanel>
        <TabsPanel value="runs">{tab === "runs" && <Runs ws={ws} reads={row.ws} product={key} />}</TabsPanel>
        <TabsPanel value="pulls">{tab === "pulls" && <PullRequests ws={ws} scope={row} />}</TabsPanel>
        <TabsPanel value="agents">{tab === "agents" && <AgentsPanel agents={home.agents.filter((a) => a.ws === row.ws && a.product === row.name)} reading={home.loading.includes("agents")} unavailable={home.unavailable.includes("agents")} scope={`for ${row.name}`} />}</TabsPanel>
        <TabsPanel value="pipeline">{tab === "pipeline" && <PipelinePanel ws={row.ws} product={row.name} />}</TabsPanel>
        <TabsPanel value="settings">
          {tab === "settings" && <>
            {row.lanes.filter((l) => l.error).map((l) => <p className="notice" key={l.name}>{l.name} ({stateOf(l)})</p>)}
            <Settings ws={row.ws} product={key} />
          </>}
        </TabsPanel>
      </Tabs>
    </div>
  )
}
