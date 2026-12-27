import { Button } from "@ui-sdk/react/button"
import { PageHelp } from "../pageHelp"
import { Checkbox, CheckboxIndicator } from "@ui-sdk/react/checkbox"
import { Field, FieldLabel } from "@ui-sdk/react/field"
import { SegmentedControl, SegmentedControlItem } from "@ui-sdk/react/segmented-control"
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { Textarea } from "@ui-sdk/react/textarea"
import { useEffect, useState } from "react"
import {
  DONE_STATUSES,
  STATUSES,
  backlogPath,
  historyOf,
  itemKey,
  keepOrder,
  productKey,
  rowOfItem,
  searchHit,
  searchSort,
  searchWords,
  useBacklog,
  useBacklogSearch,
  type BacklogAct,
  type BacklogProduct,
  type Item,
  type LinkedPr,
  type ItemPart,
  type ListPart,
  type Row,
  type SearchState,
} from "../backlog"
import { usePart } from "../checkpoint"
import { clock, plural } from "../format"
import { ListDetail, type Row as ListRow } from "../listDetail"
import { hold, split, useBreakReports, RowBroken } from "../boundary"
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

// the fields the page reads of a row, in its own steps (filter, count, sort, search): a row whose reads throw is set aside (split)
const readRow = (i: Row) => [i.ws, i.product, i.status, i.rank, i.archived, i.title, i.id, i.verdict?.result, i.verdict?.by]

// The words a change shows while cel works on it, and the words it shows once cel has said it went through.
function saying(item: Row, change: BacklogAct): { doing: string; did: string } {
  if (change.action === "ready") return { doing: `Signing off ${item.id}.`, did: `Signed off ${item.id}` }
  if (change.action === "drop") return { doing: `Dropping ${item.id}.`, did: `Dropped ${item.id}` }
  const dir = change.rank < (item.rank ?? 0) ? "up" : "down"
  return { doing: `Moving ${item.id} ${dir}.`, did: `Moved ${item.id} ${dir}` }
}

interface Doing {
  // sends one change; true when cel said it went through
  act: (item: Row, change: BacklogAct) => Promise<boolean>
  error: string
  // the words of the change on its way, until cel answers
  pressing: string | null
}

// the item's whole part: read when it is opened. Its row (the list's, or the item's own) is what the header and the controls
// use, so the page never waits on the Details to act on a row it has.
function Details({
  row,
  item,
  state,
  unknown,
  doing,
  rankMax,
}: {
  row: Row | null
  item: Item | null
  state: "reading" | "failed" | "read"
  unknown: boolean
  doing: Doing
  rankMax: number
}) {
  const [dropping, setDropping] = useState(false)
  const [why, setWhy] = useState("")
  if (!row) return <p className="empty">Pick an item in the list to see its why, criteria and verdict.</p>
  // the criteria are met when the lead accepted the item (or it landed): no criterion has a result of its own
  const met = row.verdict?.result === "accepted" || row.status === "landed"
  const live = WORKING.includes(row.status) && !row.archived
  const ranked = live && row.rank !== null
  const reason = why.trim()
  // what a part of the item says while it is read, and when it could not be
  const unread = state === "reading" ? "Reading its why, criteria and history." : "Couldn't read its why, criteria and history, so they are unknown."
  return (
    <>
      <h2 className="bl-title-h">
        {row.id} · {row.title}
      </h2>
      <p className="meta">
        {row.product} ({row.ws}) · {row.status} · rank {row.rank ?? "unranked"}
        {item ? ` · builder ${item.builder ?? "none"}` : ""}
      </p>
      <div className="ck-scroll">
        <section aria-labelledby="bl-why-h">
          <h3 id="bl-why-h">Why</h3>
          {item ? (item.why ? <p className="bl-why">{item.why}</p> : <p className="meta">No why written.</p>) : <p className="meta">{unread}</p>}
        </section>
        <section aria-labelledby="bl-criteria-h">
          <h3 id="bl-criteria-h">Criteria</h3>
          {item ? (
            <>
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
            </>
          ) : (
            <p className="meta">{unread}</p>
          )}
        </section>
        <section aria-labelledby="bl-prs-h">
          <h3 id="bl-prs-h">Linked PRs</h3>
          {item ? (
            item.prs.length !== 0 ? (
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
            )
          ) : (
            <p className="meta">{unread}</p>
          )}
        </section>
        <section aria-labelledby="bl-verdict-h">
          <h3 id="bl-verdict-h">Verdict</h3>
          {item ? (
            item.verdict ? (
              <>
                <p>
                  <Status status={item.verdict.result} /> by {item.verdict.by ?? "?"} on {day(item.verdict.at)}
                  {item.verdict.note ? `: ${item.verdict.note}` : ""}
                </p>
                <ul className="ck-evidence">
                  {Object.entries(item.verdict.heads).map(([pr, head]) => (
                    <li key={pr}>
                      {pr} at <code>{short(head)}</code>
                    </li>
                  ))}
                  {item.verdict.evidence.map((e) => (
                    <li key={e.path}>
                      evidence <code>{e.path}</code>
                    </li>
                  ))}
                </ul>
              </>
            ) : (
              <p className="meta">The lead has not judged it yet.</p>
            )
          ) : (
            <p className="meta">{unread}</p>
          )}
        </section>
        <section aria-labelledby="bl-history-h">
          <h3 id="bl-history-h">History</h3>
          {item ? (
            <ol className="bl-history">
              {historyOf(item).map((h, i) => (
                <li key={i}>
                  {h.text}
                  {h.at && <span className="meta"> · {ago(h.at)}</span>}
                </li>
              ))}
            </ol>
          ) : (
            <p className="meta">{unread}</p>
          )}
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
            disabled={!item || row.status !== "proposed" || item.acceptance.length === 0}
            aria-disabled={doing.pressing !== null || undefined}
            data-agent-confirm={`Signs off ${row.id}'s criteria, as you`}
            onClick={() => void doing.act(row, { action: "ready" })}
          >
            Sign off
          </Button>
          <Button disabled={!ranked || (row.rank ?? 0) <= 1} aria-disabled={doing.pressing !== null || undefined} aria-keyshortcuts="Alt+ArrowUp" onClick={() => void doing.act(row, { action: "rank", rank: (row.rank ?? 2) - 1 })}>
            Move up
          </Button>
          <Button disabled={!ranked || (row.rank ?? 0) >= rankMax} aria-disabled={doing.pressing !== null || undefined} aria-keyshortcuts="Alt+ArrowDown" onClick={() => void doing.act(row, { action: "rank", rank: (row.rank ?? 0) + 1 })}>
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
                data-agent-confirm={`Drops ${row.id}: ${reason}`}
                onClick={async () => {
                  if (await doing.act(row, { action: "drop", why: reason })) {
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
        Ranking, signing off and dropping are the lead seat's: you, or whoever holds product-lead for {row.product}. <code>cel backlog</code> refuses anyone else.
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

// the same row, as the page's search matches it: the same words and the same fields
const sameVersion = (a: Row, b: Row) => a.title === b.title && a.status === b.status && (a.archived === true) === (b.archived === true)

// the item's part address from its key (ws/product/id)
const itemPathOf = (key: string) => {
  const [ws, product, id] = key.split("/")
  return backlogPath("item", { ws, product, id })
}

// The backlog as one list of items, each product's in rank order, with the selected item's details on the right. The first answer
// holds the open items; the finished items and the archive are read when their filter is opened, and an item's why, criteria and
// history when it is opened. `?item=` opens one item, wherever it is.
export function Backlog({ ws, product: onlyProduct }: { ws: string; product?: string }) {
  const feed = useBacklog(ws)
  const location = useLocation()
  const asked = location.query.get("item")
  const shownMark = location.query.get("shown") ?? ""
  const [chosen, setChosen] = useState("all")
  const product = onlyProduct ?? chosen
  const [status, setStatus] = useState("open")
  const [picked, setPicked] = useState<string | null>(null)
  const [query, setQuery] = useState("")
  const [error, setError] = useState("")
  const [said, setSaid] = useState("")
  // the link (?item=, with its shown mark) the page has opened: a link opens once, and a later link of the same item opens again
  const [opened, setOpened] = useState<string | null>(null)
  // the view (status, product and search) the link opened in: the linked item stands while the view is still that one
  const [openedView, setOpenedView] = useState("")
  const { pressing, press } = usePress()
  const data = feed.data
  // every part is read again when the first answer moves: a change to the backlog moves it
  const version = data?.stamp ?? ""
  const products = data?.products ?? []
  const inProduct = (x: { ws: string; product?: string; name?: string }) => product === "all" || productKey(x) === product

  // the finished items (for the Done chip and the done stages) and the archive, each read when its filter is opened
  const finished = status === "done" || DONE_STATUSES.includes(status)
  const doneWant = data && finished ? backlogPath("list", { ws, part: "done" }) : null
  const doneList = usePart<ListPart>(doneWant, version)
  const archiveWant = data && status === "archived" ? backlogPath("list", { ws, part: "archived" }) : null
  const archiveList = usePart<ListPart>(archiveWant, version)
  const doneRows = doneWant && doneList.path === doneWant ? (doneList.data?.items ?? null) : null
  const archiveRows = archiveWant && archiveList.path === archiveWant ? (archiveList.data?.items ?? null) : null
  // the rows the page can use: the sound ones of each part (b276: a bad record is one line, reported, kept to its product)
  const openProbe = split(data?.items ?? [], readRow, itemKey)
  const doneProbe = split(doneRows ?? [], readRow, itemKey)
  const archiveProbe = split(archiveRows ?? [], readRow, itemKey)
  const openOk = data ? openProbe.sound : null
  const doneOk = doneRows ? doneProbe.sound : null
  const archiveOk = archiveRows ? archiveProbe.sound : null
  // a list that failed after a good read keeps its rows; the words say when they were read
  const listAt = status === "archived" ? archiveList.at : finished ? doneList.at : null

  const productChoices = [
    { value: "all", label: "All products" },
    ...products.map((p) => ({ value: productKey(p), label: `${p.name}${ws === "all" ? ` (${p.ws})` : ""}` })),
  ]
  // the counts come from the first answer, which counts every item; the chips' counts are not read from the lists
  const doneCount = products.filter(inProduct).reduce((n, p) => n + p.done, 0)
  const archivedCount = products.filter(inProduct).reduce((n, p) => n + (p.archived ?? 0), 0)
  // an archive that could not be read is named by the feed: its count is unknown, not zero
  const archiveUnread = products.some((p) => inProduct(p) && (data?.unreadable?.some((u) => u.part === "archive" && u.ws === p.ws && u.product === p.name) || (data?.unavailable.includes(`archive:${p.ws}`) ?? false)))
  const openCount = (openOk ?? []).filter(inProduct).length
  // the chips above the list: Open, Done and Archived, with their counts; the single statuses are one chip's menu
  const statusChips = [
    { value: "open", label: data ? `Open ${openCount}` : "Open" },
    { value: "done", label: `Done ${doneCount}` },
    { value: "archived", label: `Archived ${archiveUnread ? "unknown" : archivedCount}` },
  ]
  const singleStatus = STATUSES.map((s) => ({ value: s, label: s }))
  // what a status draws, from the rows it is read from: the open ones, the finished ones, or the archive. The archive is apart from
  // the working list: Open and Done show what is in it, Archived what moved out
  const statusOk = (i: Row) => (status === "archived" ? i.archived === true : status === "open" ? true : status === "done" ? DONE_STATUSES.includes(i.status) : i.status === status)
  const sourceRows: Row[] | null = status === "archived" ? archiveOk : finished ? doneOk : openOk
  const statusRows = sourceRows && sourceRows.filter((i) => statusOk(i) && inProduct(i))
  const listError = status === "archived" ? archiveList.error : finished ? doneList.error : null
  const readingWhat = status === "archived" ? "the archive" : "the done items"

  const parts = searchWords(query)
  const words = parts.join(" ")
  const searching = parts.length > 0
  const complete = !!data && data.loading.length === 0
  // THE SEARCH'S ROWS: the page's own rows show at once, and the server's answer (every item it holds) is added when it comes;
  // rows keep their order as an answer lands (keepOrder), so none moves. A row the page holds is matched by its id and title, as
  // it is shown; one the server matched on why, criteria or notes is shown while it is as the server saw it. A row the page does not
  // hold is the server's.
  const held: Row[] = [...(openOk ?? []), ...(doneOk ?? []), ...(archiveOk ?? [])]
  const heldBy = new Map(held.map((r) => [itemKey(r), r]))
  // the server's search is asked again when the stamp moves (any item's fields, the archive's included)
  const search = useBacklogSearch(ws, query, data?.stamp ?? "")
  const searchProbe = split(search.items, readRow, itemKey)
  useBreakReports("a backlog row", [...openProbe.faults, ...doneProbe.faults, ...archiveProbe.faults, ...searchProbe.faults])
  const candidates = new Map<string, Row>()
  if (searching) {
    for (const i of held) if (searchHit(i, parts)) candidates.set(itemKey(i), i)
    for (const i of searchProbe.sound) {
      const k = itemKey(i)
      const h = heldBy.get(k)
      if (!h) candidates.set(k, i)
      else if (sameVersion(h, i) && !candidates.has(k)) candidates.set(k, h)
    }
  }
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
  const list: Row[] = searching ? searchRows : (statusRows ?? [])

  // A link to one item (the voice showing it, a run's banner) opens that item, whichever filters were on and whatever he had picked:
  // it moves the filters to where the item is. On a product's own tab an item of another product is not on that page, so it opens
  // and moves nothing. An item the first answer does not hold is read whole first, which says where it is.
  const askedOnPage = !!asked && (ws === "all" || asked.startsWith(`${ws}/`)) && (!onlyProduct || asked.startsWith(`${onlyProduct}/`))
  const showing = `${asked}#${shownMark}`
  const linkPending = askedOnPage && opened !== showing
  // A LINK THAT HAS OPENED STANDS (b275, #900): the linked item stays selected, drawn from what was read of it, until the list
  // holds it or he picks another item, changes the filters or searches. Nothing else is drawn in its place meanwhile.
  const view = `${status}|${product}|${query}`
  const pinned = askedOnPage && !linkPending && openedView === view && !picked
  const linkedKey = (linkPending || pinned) && asked ? asked : null
  const wantKey = picked ?? (askedOnPage ? asked : null)
  const inList = wantKey ? list.find((i) => itemKey(i) === wantKey) : undefined
  // while the link is still to open, or stands without the list holding it, no other item of the list is shown in its place
  const current0 = inList ?? (linkPending || pinned ? null : (list[0] ?? null))
  const detailKey = current0 ? itemKey(current0) : linkedKey
  const detailPath = detailKey ? itemPathOf(detailKey) : null
  const detail = usePart<ItemPart>(detailPath, version)
  const detailItem = detailPath && detail.path === detailPath ? (detail.data?.item ?? null) : null
  const linkedRow: Row | null = linkedKey && detailItem && itemKey(detailItem) === linkedKey ? rowOfItem(detailItem) : null
  const current = inList ?? (linkPending ? null : pinned ? linkedRow : (list[0] ?? null))
  const detailState: "reading" | "failed" | "read" = detailItem ? "read" : detail.error ? "failed" : "reading"
  const detailRow: Row | null = current ?? (linkPending && detailItem ? rowOfItem(detailItem) : null)
  useEffect(() => {
    if (!linkPending || !asked) return
    const row = openOk?.find((i) => itemKey(i) === asked)
    const it = detailItem && itemKey(detailItem) === asked ? detailItem : null
    if (!row && !it) {
      // THE SERVER SAYS (404): not in this backlog, and its workspace and archive are read. Only that gives the link up, and only
      // with the first answer in; any other answer (503 while the workspace is read, an error) keeps it pending, tried again
      if (data && detail.status === 404 && detailPath === itemPathOf(asked)) setOpened(showing)
      return
    }
    const x = row ?? rowOfItem(it!)
    const nextStatus = x.archived ? "archived" : DONE_STATUSES.includes(x.status) ? "done" : "open"
    setPicked(null)
    setQuery("")
    if (!onlyProduct) setChosen(productKey(x))
    setStatus(nextStatus)
    setOpenedView(`${nextStatus}|${onlyProduct ?? productKey(x)}|`)
    setOpened(showing)
  }, [linkPending, asked, showing, data, detailItem, detail.status, detailPath, onlyProduct])

  // One change at a time, sent as cel backlog would: the page says it is doing it at once, then what came of it. cel's refusal
  // comes in its own words; when cel gives no answer at all the page says it does not know, and reads the backlog again.
  const act = async (item: Row, change: BacklogAct): Promise<boolean> => {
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
  // the item's rank can move as far as its product's highest rank (cel ranks the finished items too): the first answer counts it
  const rankMax = (i: Row) => products.find((p) => p.ws === i.ws && p.name === i.product)?.top_rank ?? 0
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
  // a product named by cel as unreadable (b237): its own line, as a feed's fault is shown
  for (const u of data?.unreadable ?? [])
    lines.push(u.part === "archive"
      ? `Couldn't read ${u.product}'s archive in ${u.ws}, so its archived items may be missing or out of date.`
      : `Couldn't read ${u.product}'s backlog in ${u.ws}, so what's in it is unknown.`)
  for (const u of data?.loading ?? []) lines.push(`Still reading ${u.slice("backlog:".length)}'s backlog.`)
  for (const p of products)
    if (p.state === "stale" && p.as_of) {
      const line = `Couldn't refresh ${p.ws}'s backlog; showing it as of ${hhmm(p.as_of)}.`
      if (!lines.includes(line)) lines.push(line)
    }
  const reviewsUnknown = (w: string) => data?.unavailable.includes(`reviews:${w}`) ?? false

  // a row set aside (its reads threw) is one line by its id, in the part it belongs to and under its product when that can be read
  const brokenOf = searching ? searchProbe.broken : status === "archived" ? archiveProbe.broken : finished ? doneProbe.broken : openProbe.broken
  const brokenLines: ListRow[] = brokenOf
    .filter((r) => hold(() => inProduct(r), product === "all"))
    .map((r) => {
      const key = hold(() => itemKey(r), "")
      return { value: key || "unreadable-row", label: "a row that cannot be drawn", content: <RowBroken id={key} reachable /> }
    })
  const rows: ListRow[] = list.map((i) => ({
    value: itemKey(i),
    label: `${i.id} ${i.title}`,
    record: i,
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

  const filtered = products.filter(inProduct)
  const noteFor = (p: BacklogProduct) =>
    p.state === "loading"
      ? `Reading ${p.name}'s backlog.`
      : p.state === "unavailable"
        ? `Couldn't read ${p.name}'s backlog, so what's in it is unknown.`
        : `${p.name}'s backlog has no ${status === "open" ? "open" : status === "done" ? "done" : status} items.`
  // whether a product holds items under this status: null when the list it is read from is not in yet
  const holds = (p: BacklogProduct): boolean | null => {
    if (status === "done") return p.done > 0
    if (status === "archived") return (p.archived ?? 0) > 0
    if (!sourceRows) return null
    return sourceRows.some((i) => statusOk(i) && productKey(i) === productKey(p))
  }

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
    // the finished items and the archive, while their list is read: said in place, never as an empty filter
    const listSaid = !searching && statusRows === null ? (listError ? `Couldn't read ${readingWhat}, so what is in ${status === "archived" ? "it" : "them"} is unknown.` : `Reading ${readingWhat}.`) : null
    // a list that failed after a good read: its rows stay, and the words say when they were read
    const listStale = !searching && statusRows !== null && listError && listAt !== null ? `Couldn't read ${readingWhat} again, so what is in ${status === "archived" ? "it" : "them"} is as of ${hhmm(listAt)}.` : null
    // an item that failed after a good read: the same, for its why, criteria and history
    const itemStale = detailItem && detail.error && detail.at !== null ? `Couldn't read this item again, so it is shown as of ${hhmm(detail.at)}.` : null
    // All products: the readable ones with nothing under this status are named in one line after the list, so the first
    // screen shows the products that hold items. A product whose backlog could not be read keeps its own line; a loading
    // or unavailable product shows here only while nothing is listed.
    const unread = (p: BacklogProduct) => p.state === "loading" || p.state === "unavailable"
    const all = !searching && product === "all"
    // while a finished list is unread, only the products that cannot be read are named: an empty list is not yet a product with none
    const known = listSaid === null
    const notes = searching ? [] : filtered.filter((p) => (all ? unread(p) && list.length === 0 : (known || unread(p)) && (list.length === 0 || (!unread(p) && holds(p) === false))))
    const empty = all ? filtered.filter((p) => !unread(p) && holds(p) === false) : []
    return (
      <>
        {listSaid && <p className="empty">{listSaid}</p>}
        {listStale && <p className="empty">{listStale}</p>}
        {notes.map((p) => (
          <p key={productKey(p)} className="empty">
            {noteFor(p)}
          </p>
        ))}
        {pinned && !detailRow && <p className="empty">{detail.error ? "Couldn't read the item, so what is in it is unknown." : "Reading the item."}</p>}
        {itemStale && <p className="empty">{itemStale}</p>}
        {(list.length > 0 || detailRow) && (
          <ListDetail
            label={searching ? `Search: ${words}` : "Backlog items"}
            rows={[...rows, ...brokenLines]}
            detailRecord={detailItem}
            value={current ? itemKey(current) : null}
            onValueChange={(value) => {
              setPicked(value)
              setError("")
              setSaid("")
            }}
            detailLabel="Selected item"
            detail={
              <Details
                key={detailRow ? itemKey(detailRow) : ""}
                row={detailRow}
                item={detailItem}
                state={detailState}
                unknown={!!detailRow && reviewsUnknown(detailRow.ws)}
                doing={{ act, error, pressing }}
                rankMax={detailRow ? rankMax(detailRow) : 0}
              />
            }
          />
        )}
        {linkPending && !detailItem && detailState === "reading" && list.length === 0 && <p className="empty">Reading the item.</p>}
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
