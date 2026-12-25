import { Button } from "@ui-sdk/react/button"
import { PageHelp } from "../pageHelp"
import { Checkbox, CheckboxIndicator } from "@ui-sdk/react/checkbox"
import { Field, FieldLabel } from "@ui-sdk/react/field"
import { SegmentedControl, SegmentedControlItem } from "@ui-sdk/react/segmented-control"
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { Textarea } from "@ui-sdk/react/textarea"
import { useEffect, useRef, useState } from "react"
import { DONE_STATUSES, STATUSES, historyOf, itemKey, keepOrder, productKey, searchHit, searchSort, searchWords, useBacklog, useBacklogSearch, type BacklogAct, type Item, type LinkedPr, type SearchState } from "../backlog"
import { clock, plural } from "../format"
import { ListDetail, type Row } from "../listDetail"
import { useLocation } from "../router"
import { sendControl } from "../api"
import { NO_ANSWER, failedWords, usePress } from "../press"
import { dayOnly, hhmm } from "../format"

const short = (head: string | null) => (head ? head.slice(0, 7) : "?")
const day = (at: string | null) => (at ? dayOnly(at) : "an unrecorded day")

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
  return pr.url ? (
    <a href={pr.url} target="_blank" rel="noreferrer">
      {name}
    </a>
  ) : (
    <span>{name}</span>
  )
}

// an item's open states: what the lead seat can still rank, sign off or drop
const WORKING = ["proposed", "ready", "building", "built", "accepted", "rejected"]
const ago = (at: string | null) => (at ? day(at) : "")

// The words a change shows while cel works on it, and the words it shows once cel has said it went through.
function saying(item: Item, change: BacklogAct): { doing: string; did: string } {
  if (change.action === "ready") return { doing: `Signing off ${item.id}.`, did: `Signed off ${item.id}` }
  if (change.action === "drop") return { doing: `Dropping ${item.id}.`, did: `Dropped ${item.id}` }
  const dir = change.rank < (item.rank ?? 0) ? "up" : "down"
  return { doing: `Moving ${item.id} ${dir}.`, did: `Moved ${item.id} ${dir}` }
}

interface Doing {
  // sends one change; true when cel said it went through
  act: (item: Item, change: BacklogAct) => Promise<boolean>
  error: string
  // the words of the change on its way, until cel answers
  pressing: string | null
}

function Details({ item, unknown, doing, rankMax }: { item: Item | undefined; unknown: boolean; doing: Doing; rankMax: number }) {
  const [dropping, setDropping] = useState(false)
  const [why, setWhy] = useState("")
  if (!item) return <p className="empty">Pick an item in the list to see its why, criteria and verdict.</p>
  const v = item.verdict
  // the criteria are met when the lead accepted the item (or it landed): no criterion has a result of its own
  const met = item.verdict?.result === "accepted" || item.status === "landed"
  const live = WORKING.includes(item.status) && !item.archived
  const ranked = live && item.rank !== null
  const reason = why.trim()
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
                <li key={a.id ?? i} data-met={met || undefined}>
                  <label data-slot="label">
                    <Checkbox checked={met} readOnly aria-label={`${a.id ?? `Criterion ${i + 1}`}: ${met ? "met" : "not judged yet"}`}>
                      <CheckboxIndicator aria-hidden="true">✓</CheckboxIndicator>
                    </Checkbox>
                    <span>{a.text}</span>
                  </label>
                  <span className="meta"> Evidence: {a.evidence ?? "not named"}</span>
                </li>
              ))}
            </ol>
          ) : (
            <p className="meta">No acceptance criteria yet.</p>
          )}
          <p className="meta">
            {met ? "Ticked: the lead accepted it. " : "Ticked when the lead accepts it. "}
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
        <section aria-labelledby="bl-history-h">
          <h3 id="bl-history-h">History</h3>
          <ol className="bl-history">
            {historyOf(item).map((h, i) => (
              <li key={i}>
                {h.text}
                {h.at && <span className="meta"> · {ago(h.at)}</span>}
              </li>
            ))}
          </ol>
        </section>
      </div>
      <section className="bl-act" aria-label="Change this item">
        {doing.error && (
          <p className="error" role="alert">
            Not done: {doing.error}
          </p>
        )}
        <div className="actions">
          <Button
            disabled={item.status !== "proposed" || item.acceptance.length === 0}
            aria-disabled={doing.pressing !== null || undefined}
            data-agent-confirm={`Signs off ${item.id}'s criteria, as you`}
            onClick={() => void doing.act(item, { action: "ready" })}
          >
            Sign off
          </Button>
          <Button disabled={!ranked || (item.rank ?? 0) <= 1} aria-disabled={doing.pressing !== null || undefined} aria-keyshortcuts="Alt+ArrowUp" onClick={() => void doing.act(item, { action: "rank", rank: (item.rank ?? 2) - 1 })}>
            Move up
          </Button>
          <Button disabled={!ranked || (item.rank ?? 0) >= rankMax} aria-disabled={doing.pressing !== null || undefined} aria-keyshortcuts="Alt+ArrowDown" onClick={() => void doing.act(item, { action: "rank", rank: (item.rank ?? 0) + 1 })}>
            Move down
          </Button>
          <Button disabled={!live} aria-expanded={dropping} onClick={() => setDropping(!dropping)}>
            Drop
          </Button>
        </div>
        {dropping && (
          <div className="words">
            <Field>
              <FieldLabel>Why it is not being built</FieldLabel>
              <Textarea autoFocus autoResize rows={2} value={why} onValueChange={(value) => setWhy(value)} />
            </Field>
            <div className="actions">
              <Button
                disabled={!reason || reason.includes("\n")}
                aria-disabled={doing.pressing !== null || undefined}
                data-agent-confirm={`Drops ${item.id}: ${reason}`}
                onClick={async () => {
                  if (await doing.act(item, { action: "drop", why: reason })) {
                    setDropping(false)
                    setWhy("")
                  }
                }}
              >
                Drop it
              </Button>
              <Button onClick={() => setDropping(false)}>Close</Button>
            </div>
          </div>
        )}
      </section>
      <p className="meta bl-readonly">
        Ranking, signing off and dropping are the lead seat's: you, or whoever holds product-lead for {item.product}. <code>cel backlog</code> refuses anyone else.
      </p>
    </>
  )
}

// What the search's one status line says about the archive: while it is searched, once it has answered, or that it could not be.
function archiveSaid(search: SearchState, matches: number): string {
  if (search.archive === "pending" || search.archive === "idle") return "The archive is still being searched."
  if (search.archive === "failed") {
    const why = search.error
      ? `did not answer (${search.error})`
      : `could not be searched${search.unavailable.length ? ` for ${search.unavailable.map((u) => u.split(":")[1]).join(", ")}` : ""}`
    return `The archive search ${why}. The backlog's own matches are shown.`
  }
  return `${matches} ${matches === 1 ? "match" : "matches"} in the backlog and its archive.`
}

// one item's row, drawn on its own so a row that cannot be drawn is one line in the list
function RowCells({ item: i }: { item: Item }) {
  return (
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
  const [error, setError] = useState("")
  const [said, setSaid] = useState("")
  const { pressing, press } = usePress()
  // the page's feed, as a stamp: a change of any item's status, title or archive place asks the server again, quietly
  const pageStamp = (feed.data?.items ?? []).map((i) => `${itemKey(i)}\u0001${i.status}\u0001${i.archived === true ? 1 : 0}\u0001${i.title}`).join("\u0002")
  const search = useBacklogSearch(ws, query, pageStamp)

  const data = feed.data
  const products = data?.products ?? []
  const productChoices = [
    { value: "all", label: "All products" },
    ...products.map((p) => ({ value: productKey(p), label: `${p.name}${ws === "all" ? ` (${p.ws})` : ""}` })),
  ]
  const doneCount = products.filter((p) => product === "all" || productKey(p) === product).reduce((n, p) => n + p.done, 0)
  const archivedCount = products.filter((p) => product === "all" || productKey(p) === product).reduce((n, p) => n + (p.archived ?? 0), 0)
  // an archive that could not be read is named by the feed: its count is unknown, not zero
  const archiveUnread = products.some((p) => (product === "all" || productKey(p) === product) && (data?.unavailable.includes(`archive:${p.ws}`) ?? false))
  const openCount = (data?.items ?? []).filter(
    (i) => i.archived !== true && !DONE_STATUSES.includes(i.status) && (product === "all" || productKey(i) === product),
  ).length
  // the chips above the list: Open, Done and Archived, with their counts; the single statuses are one chip's menu
  const statusChips = [
    { value: "open", label: data ? `Open ${openCount}` : "Open" },
    { value: "done", label: `Done ${doneCount}` },
    { value: "archived", label: `Archived ${archiveUnread ? "unknown" : archivedCount}` },
  ]
  const singleStatus = STATUSES.map((s) => ({ value: s, label: s }))
  // the archive is apart from the working list: Open and Done show what is in it, Archived what moved out
  const statusOk = (i: Item) =>
    status === "archived"
      ? i.archived === true
      : i.archived !== true &&
        (status === "open" ? !DONE_STATUSES.includes(i.status) : status === "done" ? DONE_STATUSES.includes(i.status) : i.status === status)
  const inStatus = (i: Item) => statusOk(i) && (product === "all" || productKey(i) === product)
  const parts = searchWords(query)
  const words = parts.join(" ")
  const searching = parts.length > 0
  const complete = !!data && data.loading.length === 0
  // THE SEARCH'S ROWS: the page's own matches show at once and the archive's answer is added when it comes; rows keep their order
  // as an answer lands (keepOrder), so none moves. THE PAGE DECIDES ITS OWN ITEMS, both ways: a page item is shown when the page's own feed matches it, and only then, whatever the
  // server's answer says. The server adds only the items the page does not hold (the archive it has not read); an item the page holds
  // is shown once, with the page's version.
  const candidates = new Map<string, Item>()
  for (const i of searching && data ? data.items.filter((x) => searchHit(x, parts)) : []) candidates.set(itemKey(i), i)
  const pageHeld = new Set((data?.items ?? []).map(itemKey))
  for (const i of search.items) if (!pageHeld.has(itemKey(i)) && !candidates.has(itemKey(i))) candidates.set(itemKey(i), i)
  // The order the rows were last shown in is state, written by an effect once a render has been committed: a render that React
  // throws away changes nothing, and what is drawn is always what the effect stores (the same keepOrder over the same state).
  const [shown, setShown] = useState<{ key: string; order: string[] }>({ key: "", order: [] })
  const searchKey = `${ws} ${words}`
  const shownKeys = keepOrder(shown.key === searchKey ? shown.order : [], searchSort([...candidates.values()], { workspaces: data?.workspaces ?? [], products: data?.products ?? [] }))
  const shownJoined = shownKeys.join("\n")
  useEffect(() => {
    setShown((prev) => (prev.key === searchKey && prev.order.join("\n") === shownJoined ? prev : { key: searchKey, order: shownJoined === "" ? [] : shownJoined.split("\n") }))
  }, [searchKey, shownJoined])
  const searchRows = shownKeys.map((k) => candidates.get(k)!)
  const list = searching ? searchRows : (data?.items ?? []).filter(inStatus)
  const current = list.find((i) => itemKey(i) === (picked ?? asked)) ?? list[0] ?? null

  // A link to one item (the voice showing it, a run's banner) opens that item, whichever filters were
  // on and whatever he had picked: it picks the item, and moves the filters to where the item is. On a
  // product's own tab an item of another product is not on that page, so it opens and moves nothing.
  const linked = asked ? (data?.items ?? []).find((i) => itemKey(i) === asked && (!onlyProduct || productKey(i) === onlyProduct)) : undefined
  const opened = useRef<string | null>(null)
  const showing = `${asked}#${useLocation().query.get("shown") ?? ""}`
  useEffect(() => {
    if (!asked || !linked || opened.current === showing) return
    opened.current = showing
    setPicked(null)
    setQuery("")
    if (!onlyProduct) setChosen(productKey(linked))
    setStatus(linked.archived === true ? "archived" : DONE_STATUSES.includes(linked.status) ? "done" : "open")
  }, [asked, linked, onlyProduct, showing])

  // One change at a time, sent as cel backlog would: the page says it is doing it at once, then what came of it. cel's refusal
  // comes in its own words; when cel gives no answer at all the page says it does not know, and reads the backlog again.
  const act = async (item: Item, change: BacklogAct): Promise<boolean> => {
    const words = saying(item, change)
    setError("")
    setSaid("")
    const pressed = await press(words.doing, () => sendControl("/api/v2/backlog/act", JSON.stringify({ ws: item.ws, product: item.product, id: item.id, ...change })))
    if (pressed.kind === "busy") return false
    if (pressed.kind === "unknown") setSaid(NO_ANSWER)
    else if (pressed.sent.ok) {
      setSaid(words.did)
      setPicked(itemKey(item))
    } else setError(failedWords(pressed.sent))
    feed.refresh()
    return pressed.kind === "answered" && pressed.sent.ok
  }
  // the item's rank can move as far as its product's last ranked item
  const rankMax = (i: Item) =>
    Math.max(0, ...(data?.items ?? []).filter((x) => x.ws === i.ws && x.product === i.product && !x.archived && x.rank !== null).map((x) => x.rank ?? 0))
  // Alt and the arrows rank the selected item up or down, from the list
  const rankKey = (event: React.KeyboardEvent) => {
    if (!event.altKey || event.ctrlKey || event.metaKey || !current || (event.key !== "ArrowUp" && event.key !== "ArrowDown")) return
    if ((event.target as HTMLElement).closest("textarea, input, select")) return
    event.preventDefault()
    const to = (current.rank ?? 0) + (event.key === "ArrowUp" ? -1 : 1)
    if (current.rank === null || current.archived || !WORKING.includes(current.status) || to < 1 || to > rankMax(current)) return
    void act(current, { action: "rank", rank: to })
  }

  const lines: string[] = []
  if (feed.error) lines.push(`The dashboard server did not answer (${feed.error}). Trying again.`)
  for (const u of data?.unavailable ?? []) {
    const [kind, name] = u.split(":")
    if (kind === "archive") lines.push(`Couldn't read ${name}'s archive, so its archived items may be missing or out of date.`)
    else lines.push(kind === "reviews" ? `Couldn't read ${name}'s PR reviews, so review verdicts are unknown.` : `Couldn't read ${name}'s backlog.`)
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
    record: i,
    content: <RowCells item={i} />,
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
    if (!products.length && !searching && data?.loading.length) return <p className="empty">Reading the backlog.</p>
    if (!products.length && !searching) return <p className="empty">No product here has a backlog yet.</p>
    if (searching && !list.length) {
      // no 'nothing matches' before every part has answered: the page's feed and the archive
      if (!complete || search.archive === "pending" || search.archive === "idle") return <p className="empty">{`Searching the backlog and its archive for ${words}.`}</p>
      if (search.archive === "failed") return <p className="empty">{`No item in the backlog matches ${words}, and the archive could not be searched, so a match there is unknown.`}</p>
      return <p className="empty">{`Nothing in a backlog or its archive matches ${words}.`}</p>
    }
    // All products: the readable ones with nothing under this status are named in one line after the list, so the first
    // screen shows the products that hold items. A product whose backlog could not be read keeps its own line; a loading
    // or unavailable product shows here only while nothing is listed.
    const unread = (p: (typeof products)[number]) => p.state === "loading" || p.state === "unavailable"
    const all = !searching && product === "all"
    const notes = searching ? [] : filtered.filter((p) => (all ? unread(p) && list.length === 0 : list.length === 0 || (!unread(p) && !hasRows(p))))
    const empty = all ? filtered.filter((p) => !unread(p) && !hasRows(p)) : []
    return (
      <>
        {notes.map((p) => (
          <p key={productKey(p)} className="empty">
            {noteFor(p)}
          </p>
        ))}
        {list.length > 0 && (
          <ListDetail
            label={searching ? `Search: ${words}` : "Backlog items"}
            rows={rows}
            value={current ? itemKey(current) : null}
            onValueChange={(value) => {
              setPicked(value)
              setError("")
              setSaid("")
            }}
            detailLabel="Selected item"
            detailRecord={current}
            detail={<Details key={current ? itemKey(current) : ""} item={current ?? undefined} unknown={!!current && reviewsUnknown(current.ws)} doing={{ act, error, pressing }} rankMax={current ? rankMax(current) : 0} />}
          />
        )}
        {empty.length > 0 && (
          <p className="empty">{`${plural(empty.length, "product")} with no ${status} items: ${empty.map((p) => `${p.name}${ws === "all" ? ` (${p.ws})` : ""}`).join(", ")}.`}</p>
        )}
      </>
    )
  }

  return (
    <div className="screen backlog" onKeyDown={rankKey}>
      {!onlyProduct && (
        <header className="screen-head">
          <h1 tabIndex={-1}>Backlog</h1>
          <PageHelp page="Backlog">
            <p>Each product's backlog in rank order: its status, who builds it, the PRs linked to it with their review, the lead's verdict and what has happened to it.</p>
            <p>
              <b>Alt and the up and down arrows rank the selected item.</b> Ranking, signing off and dropping go through <code>cel backlog</code>, which refuses anyone who is not the product's lead or an owner. Judging stays the lead's.
            </p>
          </PageHelp>
          <p>
            Each product's backlog, in rank order.
            {data && ` Updated ${clock(data.at)}.`}
          </p>
        </header>
      )}
      <div className="bl-chips">
        {!onlyProduct && (
          <SegmentedControl
            aria-label="Product"
            className="chips"
            value={product}
            onValueChange={(value) => {
              if (value) setChosen(String(value))
            }}
          >
            {productChoices.map((c) => (
              <SegmentedControlItem key={c.value} value={c.value}>
                {c.label}
              </SegmentedControlItem>
            ))}
          </SegmentedControl>
        )}
        <SegmentedControl
          aria-label="Status"
          className="chips"
          value={statusChips.some((c) => c.value === status) ? status : null}
          onValueChange={(value) => {
            if (value) setStatus(String(value))
          }}
        >
          {statusChips.map((c) => (
            <SegmentedControlItem key={c.value} value={c.value}>
              {c.label}
            </SegmentedControlItem>
          ))}
        </SegmentedControl>
        <Select
          items={singleStatus}
          value={singleStatus.some((c) => c.value === status) ? status : null}
          onValueChange={(value) => {
            if (value) setStatus(value)
          }}
        >
          <SelectLabel className="vh">Stage</SelectLabel>
          <SelectTrigger className="chip-select">
            <SelectValue placeholder="One stage" />
          </SelectTrigger>
          <SelectContent>
            {singleStatus.map((c) => (
              <SelectItem key={c.value} value={c.value}>
                {c.label}
              </SelectItem>
            ))}
          </SelectContent>
        </Select>
        <form
          role="search"
          className="bl-search"
          onSubmit={(e) => {
            e.preventDefault()
            setPicked(null)
          }}
        >
          <label htmlFor="bl-q" className="vh">
            Search the backlog and its archive, by id or words
          </label>
          <input id="bl-q" type="search" placeholder="Search by id or words" value={query} onChange={(e) => setQuery(e.target.value)} />
        </form>
      </div>
      {onlyProduct && (
        <p className="banner">
          <b>Alt and the up and down arrows rank the selected item.</b> Ranking, signing off and dropping go through <code>cel backlog</code>, which refuses anyone who is not the product's lead or an owner. Judging stays the lead's.
        </p>
      )}
      <div role="status" className="notice">
        {lines.map((l) => (
          <p key={l}>{l}</p>
        ))}
        {pressing && <p>{pressing}</p>}
        {said && <p>{said}</p>}
        {/* the search's one line: it changes when the archive's state does, never per keystroke */}
        {searching && <p className="meta bl-search-line">{archiveSaid(search, searchRows.length)}</p>}
      </div>
      {body()}
    </div>
  )
}
