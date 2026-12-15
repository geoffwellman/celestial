import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { useState } from "react"
import { DONE_STATUSES, STATUSES, itemKey, productKey, useBacklog, useBacklogSearch, type Item, type LinkedPr } from "../backlog"
import { clock } from "../format"
import { ListDetail, type Row } from "../listDetail"
import { useLocation } from "../router"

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

function Details({ item, unknown }: { item: Item | undefined; unknown: boolean }) {
  if (!item) return <p className="empty">Pick an item in the list to see its why, criteria and verdict.</p>
  const v = item.verdict
  return (
    <>
      <h2 className="bl-title-h">
        {item.id} · {item.title}
      </h2>
      <p className="meta">
        {item.product} ({item.ws}) · {item.status} · rank {item.rank ?? "unranked"} · builder {item.builder ?? "none"}
      </p>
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

// The backlog as one list of items, each product's in rank order, with the
// selected item's details on the right. `?item=` opens one item.
export function Backlog({ ws, product: onlyProduct }: { ws: string; product?: string }) {
  const feed = useBacklog(ws)
  const asked = useLocation().query.get("item")
  const [chosen, setChosen] = useState("all")
  const product = onlyProduct ?? chosen
  const [status, setStatus] = useState("open")
  const [picked, setPicked] = useState<string | null>(null)
  const [query, setQuery] = useState("")
  const [words, setWords] = useState("")
  const search = useBacklogSearch(ws, words)

  const data = feed.data
  const products = data?.products ?? []
  const productChoices = [
    { value: "all", label: "All products" },
    ...products.map((p) => ({ value: productKey(p), label: `${p.name}${ws === "all" ? ` (${p.ws})` : ""}` })),
  ]
  const doneCount = products.filter((p) => product === "all" || productKey(p) === product).reduce((n, p) => n + p.done, 0)
  const statusChoices = [
    { value: "open", label: "Open items" },
    { value: "done", label: `Done items (${doneCount})` },
    ...STATUSES.map((s) => ({ value: s, label: s })),
  ]
  const statusOk = (i: Item) =>
    status === "open" ? !DONE_STATUSES.includes(i.status) : status === "done" ? DONE_STATUSES.includes(i.status) : i.status === status
  const inStatus = (i: Item) => statusOk(i) && (product === "all" || productKey(i) === product)
  const searching = words.trim() !== ""
  const list = searching ? (search.data?.items ?? []) : (data?.items ?? []).filter(inStatus)
  const current = list.find((i) => itemKey(i) === (picked ?? asked)) ?? list[0] ?? null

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

  const rows: Row[] = list.map((i) => ({
    value: itemKey(i),
    label: `${i.id} ${i.title}`,
    content: (
      <>
        <span className="meta">
          {i.product} ({i.ws}) · rank {i.rank ?? "-"}
        </span>
        <b>{i.title}</b>
        <span className="meta">
          {i.id} · <Status status={i.status} /> · {i.verdict ? `${i.verdict.result} by ${i.verdict.by ?? "?"}` : "no verdict yet"}
          {i.archived ? " · archived" : ""}
        </span>
      </>
    ),
  }))

  const filtered = products.filter((p) => product === "all" || productKey(p) === product)
  const noteFor = (p: (typeof products)[number]) =>
    p.state === "loading"
      ? `Reading ${p.name}'s backlog.`
      : p.state === "unavailable"
        ? `Couldn't read ${p.name}'s backlog, so what's in it is unknown.`
        : `${p.name}'s backlog has no ${status === "open" ? "open" : status === "done" ? "done" : status} items.`
  const hasRows = (p: (typeof products)[number]) => (data?.items ?? []).some((i) => productKey(i) === productKey(p) && statusOk(i))

  const body = () => {
    if (!data && !searching) return <p className="empty">{feed.error ? "Couldn't read the backlog, so what's in it is unknown." : "Reading the backlog."}</p>
    if (!products.length && !searching) return <p className="empty">No product here has a backlog yet.</p>
    if (searching && !list.length) return <p className="empty">{search.data ? `Nothing in a backlog or its archive matches ${words.trim()}.` : "Searching."}</p>
    // Rows showing: a loaded product with none under this status still gets its note; loading and unavailable are already in the lines above.
    const notes = searching
      ? []
      : filtered.filter((p) => list.length === 0 || (p.state !== "loading" && p.state !== "unavailable" && !hasRows(p)))
    return (
      <>
        {notes.map((p) => (
          <p key={productKey(p)} className="empty">
            {noteFor(p)}
          </p>
        ))}
        {list.length > 0 && (
          <ListDetail
            label={searching ? `Search: ${words.trim()}` : "Backlog items"}
            rows={rows}
            value={current ? itemKey(current) : null}
            onValueChange={setPicked}
            detailLabel="Selected item"
            detail={<Details item={current ?? undefined} unknown={!!current && reviewsUnknown(current.ws)} />}
          />
        )}
      </>
    )
  }

  return (
    <div className="screen backlog">
      {!onlyProduct && (
        <header className="screen-head">
          <h1 tabIndex={-1}>Backlog</h1>
          <p>
            Each product's backlog in rank order: its status, who builds it, the PRs linked to it with their review, and the lead's verdict.
            {data && ` Updated ${clock(data.at)}.`}
          </p>
        </header>
      )}
      <div className="toolbar">
        {!onlyProduct && (
          <Select
            items={productChoices}
            value={product}
            onValueChange={(value) => {
              if (value) setChosen(value)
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
        )}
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
      <form
        role="search"
        className="bl-search"
        onSubmit={(e) => {
          e.preventDefault()
          setWords(query)
          setPicked(null)
        }}
      >
        <label htmlFor="bl-q">Search the backlog and its archive, by id or words</label>
        <input id="bl-q" type="search" value={query} onChange={(e) => setQuery(e.target.value)} />
      </form>
      {searching && search.error && <p className="meta">The search did not answer ({search.error}).</p>}
      {body()}
    </div>
  )
}
