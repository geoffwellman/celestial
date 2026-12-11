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
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { useState } from "react"
import { DONE_STATUSES, STATUSES, itemKey, productKey, useBacklog, useBacklogSearch, type Item, type LinkedPr } from "../backlog"
import { clock, plural } from "../format"

const short = (head: string | null) => (head ? head.slice(0, 7) : "?")
const hhmm = (at: string) => new Date(at).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" })
const day = (at: string | null) => (at ? new Date(at).toLocaleDateString([], { day: "numeric", month: "short" }) : "an unrecorded day")

function Status({ status }: { status: string }) {
  return (
    <span className="bl-status" data-status={status}>
      {status}
    </span>
  )
}

// `unknown`: the workspace's recorded reviews could not be read
function ReviewNote({ pr, unknown }: { pr: LinkedPr; unknown: boolean }) {
  if (unknown) return <span className="meta">review unknown</span>
  return (
    <>
      {pr.review ? (
        <span className="bl-review" data-verdict={pr.review.verdict}>
          {pr.review.verdict} @ {short(pr.review.head)}
        </span>
      ) : (
        <span className="meta">no review recorded</span>
      )}
      {pr.slots.map((s) => (
        <span key={s.slot} className="bl-review" data-verdict={s.verdict}>
          {" "}
          {s.slot}: {s.verdict} @ {short(s.head)}
        </span>
      ))}
    </>
  )
}

function PrRef({ pr }: { pr: LinkedPr }) {
  const name = `${pr.repo}#${pr.number}`
  return pr.url ? <a href={pr.url}>{name}</a> : <span>{name}</span>
}

function Prs({ item, unknown }: { item: Item; unknown: boolean }) {
  if (!item.prs.length) return <span className="meta">none</span>
  return (
    <ul className="bl-prs">
      {item.prs.map((pr) => (
        <li key={`${pr.repo}#${pr.number}`}>
          <PrRef pr={pr} /> <ReviewNote pr={pr} unknown={unknown} />
        </li>
      ))}
    </ul>
  )
}

function Details({ item, unknown }: { item: Item | undefined; unknown: boolean }) {
  if (!item)
    return (
      <>
        <DrawerTitle>Item details</DrawerTitle>
        <DrawerDescription>Pick an item in the list to see its why, criteria and verdict.</DrawerDescription>
      </>
    )
  const v = item.verdict
  return (
    <>
      <DrawerTitle>
        {item.id} · {item.title}
      </DrawerTitle>
      <DrawerDescription>
        {item.product} ({item.ws}) · {item.status} · rank {item.rank ?? "unranked"} · builder {item.builder ?? "none"}
      </DrawerDescription>
      <div className="ck-scroll">
        <section aria-labelledby="bl-why-h">
          <h3 id="bl-why-h">Why</h3>
          {item.why ? <p className="bl-why">{item.why}</p> : <p className="meta">No why written.</p>}
        </section>
        <section aria-labelledby="bl-criteria-h">
          <h3 id="bl-criteria-h">Criteria</h3>
          {item.acceptance.length ? (
            <ol className="bl-criteria">
              {item.acceptance.map((a, i) => (
                <li key={a.id ?? i}>
                  {a.text}
                  <span className="meta"> Evidence: {a.evidence ?? "not named"}</span>
                </li>
              ))}
            </ol>
          ) : (
            <p className="meta">No acceptance criteria yet.</p>
          )}
          <p className="meta">
            {item.ready ? `Signed off by ${item.ready.by ?? "?"} on ${day(item.ready.at)}.` : "Not signed off yet."}
          </p>
        </section>
        <section aria-labelledby="bl-prs-h">
          <h3 id="bl-prs-h">Linked PRs</h3>
          {item.prs.length ? (
            <ul className="bl-prs">
              {item.prs.map((pr) => (
                <li key={`${pr.repo}#${pr.number}`}>
                  <PrRef pr={pr} /> <ReviewNote pr={pr} unknown={unknown} />
                  {pr.review && !unknown && (
                    <span className="meta">
                      {" "}
                      by {pr.review.by ?? "?"} on {day(pr.review.at)}
                      {pr.review.note ? `: ${pr.review.note}` : ""}
                    </span>
                  )}
                </li>
              ))}
            </ul>
          ) : (
            <p className="meta">No PR linked yet.</p>
          )}
        </section>
        <section aria-labelledby="bl-verdict-h">
          <h3 id="bl-verdict-h">Verdict</h3>
          {v ? (
            <>
              <p>
                <Status status={v.result} /> by {v.by ?? "?"} on {day(v.at)}
                {v.note ? `: ${v.note}` : ""}
              </p>
              <ul className="ck-evidence">
                {Object.entries(v.heads).map(([pr, head]) => (
                  <li key={pr}>
                    {pr} at <code>{short(head)}</code>
                  </li>
                ))}
                {v.evidence.map((e) => (
                  <li key={e.path}>
                    evidence <code>{e.path}</code>
                  </li>
                ))}
              </ul>
            </>
          ) : (
            <p className="meta">The lead has not judged it yet.</p>
          )}
        </section>
      </div>
      <p className="meta bl-readonly">
        Read only: changes go through {item.product}'s lead (<code>cel backlog</code>).
      </p>
    </>
  )
}

export function Backlog({ ws }: { ws: string }) {
  const feed = useBacklog(ws)
  const [product, setProduct] = useState("all")
  const [status, setStatus] = useState("open")
  const [drawer] = useState(() => createDrawerController<string>())
  const [query, setQuery] = useState("")
  const [words, setWords] = useState("")
  const search = useBacklogSearch(ws, words)

  const data = feed.data
  const products = data?.products ?? []
  const productChoices = [
    { value: "all", label: "All products" },
    ...products.map((p) => ({ value: productKey(p), label: `${p.name}${ws === "all" ? ` (${p.ws})` : ""}` })),
  ]
  const picked = products.filter((p) => product === "all" || productKey(p) === product)
  const doneCount = picked.reduce((n, p) => n + p.done, 0)
  const statusChoices = [
    { value: "open", label: "Open items" },
    { value: "done", label: `Done items (${doneCount})` },
    ...STATUSES.map((s) => ({ value: s, label: s })),
  ]
  const items = (data?.items ?? []).filter((i) =>
    status === "open" ? !DONE_STATUSES.includes(i.status) : status === "done" ? DONE_STATUSES.includes(i.status) : i.status === status
  )

  const lines: string[] = []
  if (feed.error) lines.push(`The dashboard server did not answer (${feed.error}). Trying again.`)
  for (const u of data?.unavailable ?? []) {
    const [kind, name] = u.split(":")
    lines.push(kind === "reviews" ? `Couldn't read ${name}'s PR reviews, so review verdicts are unknown.` : `Couldn't read ${name}'s backlog.`)
  }
  for (const u of data?.loading ?? []) lines.push(`Still reading ${u.slice("backlog:".length)}'s backlog.`)
  for (const p of products)
    if (p.state === "stale" && p.as_of) {
      const line = `Couldn't refresh ${p.ws}'s backlog; showing it as of ${hhmm(p.as_of)}.`
      if (!lines.includes(line)) lines.push(line)
    }
  const reviewsUnknown = (w: string) => data?.unavailable.includes(`reviews:${w}`) ?? false

  const body = () => {
    if (!data) return <p className="empty">{feed.error ? "Couldn't read the backlog, so what's in it is unknown." : "Reading the backlog."}</p>
    if (!products.length) return <p className="empty">No product here has a backlog yet.</p>
    return picked.map((p) => {
      const key = productKey(p)
      const own = items.filter((i) => productKey(i) === key)
      const title = `${p.name}${ws === "all" ? ` (${p.ws})` : ""}`
      const hid = `bl-h-${key.replace(/[^A-Za-z0-9_-]/g, "-")}`
      return (
        <section key={key} className="panel" aria-labelledby={hid}>
          <header>
            <h2 id={hid}>{title}</h2>
            {(p.state === "read" || p.state === "stale") && <p>{plural(own.length, "item")}</p>}
            {p.done > 0 && <p className="meta">{p.done} done</p>}
            {p.state === "stale" && p.as_of && <p className="meta">as of {hhmm(p.as_of)}, couldn't refresh</p>}
          </header>
          {p.state === "loading" ? (
            <p className="empty">Reading {p.name}'s backlog.</p>
          ) : p.state === "unavailable" ? (
            <p className="empty">Couldn't read {p.name}'s backlog, so what's in it is unknown.</p>
          ) : own.length ? (
            <table className="ck-calls bl-items" aria-labelledby={hid}>
              <thead>
                <tr>
                  <th scope="col" className="num">
                    Rank
                  </th>
                  <th scope="col">Item</th>
                  <th scope="col">Status</th>
                  <th scope="col">Builder</th>
                  <th scope="col">Linked PRs</th>
                  <th scope="col">Verdict</th>
                </tr>
              </thead>
              <tbody>
                {own.map((i) => (
                  <tr key={itemKey(i)}>
                    <td className="num">{i.rank ?? "-"}</td>
                    <th scope="row" className="bl-title">
                      <DrawerTrigger controller={drawer} payload={itemKey(i)} className="ck-open">
                        {i.title}
                      </DrawerTrigger>
                      <span className="meta">{i.id}</span>
                    </th>
                    <td>
                      <Status status={i.status} />
                    </td>
                    <td>{i.builder ?? <span className="meta">none</span>}</td>
                    <td>
                      <Prs item={i} unknown={reviewsUnknown(i.ws)} />
                    </td>
                    <td>{i.verdict ? `${i.verdict.result} by ${i.verdict.by ?? "?"}` : "none yet"}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          ) : (
            <p className="empty">
              {status === "open" ? `${p.name}'s backlog has no open items.` : status === "done" ? `${p.name}'s backlog has no done items.` : `No ${status} item in ${p.name}'s backlog.`}
            </p>
          )}
        </section>
      )
    })
  }

  return (
    <div className="screen backlog">
      <header className="screen-head">
        <h1 tabIndex={-1}>Backlog</h1>
        <p>
          Each product's backlog in rank order: its status, who builds it, the PRs linked to it with their review, and the lead's verdict.
          {data && ` Updated ${clock(data.at)}.`}
        </p>
      </header>
      <div className="toolbar">
        <Select
          items={productChoices}
          value={product}
          onValueChange={(value) => {
            if (value) setProduct(value)
          }}
        >
          <SelectLabel>Product</SelectLabel>
          <SelectTrigger>
            <SelectValue />
          </SelectTrigger>
          <SelectContent>
            {productChoices.map((c) => (
              <SelectItem key={c.value} value={c.value}>
                {c.label}
              </SelectItem>
            ))}
          </SelectContent>
        </Select>
        <Select
          items={statusChoices}
          value={status}
          onValueChange={(value) => {
            if (value) setStatus(value)
          }}
        >
          <SelectLabel>Status</SelectLabel>
          <SelectTrigger>
            <SelectValue />
          </SelectTrigger>
          <SelectContent>
            {statusChoices.map((c) => (
              <SelectItem key={c.value} value={c.value}>
                {c.label}
              </SelectItem>
            ))}
          </SelectContent>
        </Select>
        <p className="banner">
          <b>Read only.</b> Nothing on this page changes a backlog: each product's lead ranks, signs off and judges with <code>cel backlog</code>.
        </p>
      </div>
      <div role="status" className="notice">
        {lines.map((l) => (
          <p key={l}>{l}</p>
        ))}
      </div>
      <form role="search" className="bl-search" onSubmit={(e) => { e.preventDefault(); setWords(query) }}>
        <label htmlFor="bl-q">Search the backlog and its archive, by id or words</label>
        <input id="bl-q" type="search" value={query} onChange={(e) => setQuery(e.target.value)} />
      </form>
      {words.trim() && (
        <section className="panel" aria-labelledby="bl-search-h">
          <header>
            <h2 id="bl-search-h">Search: {words.trim()}</h2>
            {search.pending && <p className="meta">Searching.</p>}
            {search.error && <p className="meta">The search did not answer ({search.error}).</p>}
          </header>
          {search.data && search.data.items.length > 0 ? (
            <table className="ck-calls bl-items" aria-labelledby="bl-search-h">
              <thead>
                <tr>
                  <th scope="col">Item</th>
                  <th scope="col">Status</th>
                  <th scope="col">Where</th>
                  <th scope="col">Verdict</th>
                </tr>
              </thead>
              <tbody>
                {search.data.items.map((i) => (
                  <tr key={itemKey(i)}>
                    <th scope="row" className="bl-title">
                      <DrawerTrigger controller={drawer} payload={itemKey(i)} className="ck-open">
                        {i.title}
                      </DrawerTrigger>
                      <span className="meta">{i.id}</span>
                    </th>
                    <td>
                      <Status status={i.status} />
                    </td>
                    <td>{i.archived ? "archived" : "working list"}</td>
                    <td>{i.verdict ? `${i.verdict.result} by ${i.verdict.by ?? "?"}` : "none yet"}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          ) : search.data ? (
            <p className="empty">Nothing in a backlog or its archive matches {words.trim()}.</p>
          ) : null}
        </section>
      )}
      {body()}
      <Drawer controller={drawer} side="end">
        <DrawerBackdrop />
        <DrawerContent<string> className="ck-drawer" keepMounted>
          {(state) => {
            const item = data?.items.find((i) => itemKey(i) === state.payload) ?? search.data?.items.find((i) => itemKey(i) === state.payload)
            return (
              <>
                <Details item={item} unknown={!!item && reviewsUnknown(item.ws)} />
                <DrawerClose className="ck-close">Close</DrawerClose>
              </>
            )
          }}
        </DrawerContent>
      </Drawer>
    </div>
  )
}
