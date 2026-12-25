import { Button } from "@ui-sdk/react/button"
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { SegmentedControl, SegmentedControlIndicator, SegmentedControlItem } from "@ui-sdk/react/segmented-control"
import type { Home } from "../api"
import { useState } from "react"
import { KINDS, KIND_LABEL, hrefOfRow, newsOf, productOf, seenOf, sendSeen, useMarked, type NewsFeed, type NewsRow } from "../activity"
import { NO_ANSWER, usePress } from "../press"
import { productKey } from "../backlog"
import { ago, clock, plural } from "../format"
import { Link, navigate, useLocation } from "../router"
import { Boundary, RowBroken, hold, split, useBreakReports } from "../boundary"

const when = (ts: string) => {
  const a = ago(ts)
  return a === "just now" ? a : `${a} ago`
}

function Row({ row, ws, home }: { row: NewsRow; ws: string; home: Home | null }) {
  const to = hrefOfRow(row, ws, home?.products ?? [])
  return (
    <li className="act-row" data-kind={row.kind}>
      <time className="act-time meta" dateTime={row.ts} title={clock(row.ts)}>
        {when(row.ts)}
      </time>
      <div className="act-text">
        {/* plain text, still a link for the keyboard and screen readers: the link keeps no underline or link colour */}
        {to ? (
          to.external ? (
            <a href={to.href} target="_blank" rel="noreferrer">
              {row.text}
            </a>
          ) : (
            <Link href={to.href}>{row.text}</Link>
          )
        ) : (
          <span>{row.text}</span>
        )}
        <span className="act-product meta">{row.product ?? row.repo ?? row.ws}</span>
      </div>
      <span className="tag" data-kind={row.kind}>
        {KIND_LABEL[row.kind] ?? row.kind}
      </span>
    </li>
  )
}

// What happened, newest first: what landed, what was built, items added, incidents, asks and
// notices. The rows after the time the owner last looked come first, under a marker. `?kind=` and
// `?product=` filter it; each row opens what it is about.
export function Activity({ feed, ws, home }: { feed: { data: NewsFeed | null; error: string | null }; ws: string; home: Home | null }) {
  const { query } = useLocation()
  const mark = useMarked()
  const kind = KINDS.find((k) => k.value === query.get("kind"))?.value ?? "all"
  const product = query.get("product") ?? "all"
  const { pressing, press } = usePress()
  const [markNote, setMarkNote] = useState("")
  // Mark as seen: its words show at once and hold the button; cel's answer says what came of it, and no answer at all is said so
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
  const { items, seen, fresh } = newsOf(feed.data, mark)
  const products = (home?.products ?? []).map((p) => ({ value: productKey(p), label: `${p.name}${ws === "all" ? ` (${p.ws})` : ""}` }))
  const productChoices = [{ value: "all", label: "All products" }, ...products]
  // a row whose kind, time or product cannot be read is drawn as one line by its id, and the others are filtered as usual
  const { sound, broken, faults } = split(items, (i) => [i.kind, i.ts, productOf(i, home?.products ?? [])], (i) => `${i.kind} ${i.ts}`)
  useBreakReports("a row of Activity", faults)
  const shown = sound.filter((i) => (kind === "all" || i.kind === kind) && (product === "all" || productOf(i, home?.products ?? []) === product))
  // a row that cannot be read is kept to the kind and product filters where those can be read, and shown where they cannot
  const brokenShown = broken.filter((i) => hold(() => (kind === "all" || i.kind === kind) && (product === "all" || productOf(i, home?.products ?? []) === product), true))
  const newShown = shown.filter((i) => seen && i.ts > seen)
  const older = shown.filter((i) => !seen || i.ts <= seen)
  const d = feed.data
  const reading = d?.saved && d.as_of ? `Reading what happened again; this is the list from ${clock(d.as_of)}.`
    : d?.loading.length ? `Still reading ${plural(d.loading.length, "source")}${d.from_copy?.length && d.as_of ? `; what ${d.loading.length === 1 ? "it" : "they"} brought is shown from ${clock(d.as_of)}` : ""}.` : ""
  const missing = d?.unavailable.length ? `Could not read ${d.unavailable.join(", ")}, so rows from there may be missing.` : ""

  const refine = (next: { kind?: string; product?: string }) => {
    const q = new URLSearchParams(location.search)
    for (const [k, v] of Object.entries(next)) {
      if (v === "all") q.delete(k)
      else q.set(k, v)
    }
    const s = q.toString()
    navigate(`${location.pathname}${s ? `?${s}` : ""}`, true)
  }

  return (
    <div className="screen activity">
      <header className="screen-head">
        <h1 tabIndex={-1}>Activity</h1>
        <p>
          What landed, what was built, items added, incidents and notices, newest first.
          {d && ` Updated ${clock(d.at)}.`}
        </p>
      </header>
      <div role="status" className="notice">
        {feed.error && <p>The dashboard server did not answer ({feed.error}). Trying again.</p>}
        {reading && <p>{reading}</p>}
        {missing && <p>{missing}</p>}
      </div>
      <div className="toolbar">
        <Select items={productChoices} value={product} onValueChange={(value) => value && refine({ product: value })}>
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
        <SegmentedControl aria-label="Kind" value={kind} onValueChange={(value) => refine({ kind: value ?? "all" })}>
          <SegmentedControlIndicator />
          {KINDS.map((k) => (
            <SegmentedControlItem key={k.value} value={k.value}>
              {k.label}
            </SegmentedControlItem>
          ))}
        </SegmentedControl>
        <Button disabled={!fresh.length} aria-disabled={pressing !== null || undefined} onClick={() => pressing === null && void markNow()}>
          Mark as seen
        </Button>
        <span role="status" className="meta">
          {pressing ?? markNote}
        </span>
      </div>
      {d ? (
        shown.length || items.length ? (
          <ul className="act-list" aria-label="Activity">
            <li className="act-marker" data-state={newShown.length ? "new" : "none"}>
              {newShown.length
                ? `Since you last looked${seen ? `, ${clock(seen)}` : ""}: ${plural(newShown.length, "new row")}`
                : "Nothing new since you last looked"}
            </li>
            {newShown.map((r, n) => (
              <Boundary key={`n${r.ts}/${n}`} where="a row of Activity" id={`${r.kind} ${r.ts}`} answer={r} fallback={() => <li className="act-row"><RowBroken id={`${r.kind} ${r.ts}`} reachable /></li>}>
                <Row row={r} ws={ws} home={home} />
              </Boundary>
            ))}
            {newShown.length > 0 && older.length > 0 && <li className="act-marker">Earlier</li>}
            {older.map((r, n) => (
              <Boundary key={`o${r.ts}/${n}`} where="a row of Activity" id={`${r.kind} ${r.ts}`} answer={r} fallback={() => <li className="act-row"><RowBroken id={`${r.kind} ${r.ts}`} reachable /></li>}>
                <Row row={r} ws={ws} home={home} />
              </Boundary>
            ))}
            {brokenShown.map((r, n) => (
              <li key={`b${n}`} className="act-row">
                <RowBroken id={hold(() => `${r.kind} ${r.ts}`, `row ${n + 1}`)} reachable />
              </li>
            ))}
            {!shown.length && !brokenShown.length && <li className="empty">Nothing matches these filters.</li>}
          </ul>
        ) : (
          !d.loading.length && !d.unavailable.length && <p className="empty">Nothing has happened yet.</p>
        )
      ) : (
        !feed.error && <p className="empty">Reading what happened.</p>
      )}
    </div>
  )
}
