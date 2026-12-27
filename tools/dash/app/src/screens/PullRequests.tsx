import { Button } from "@ui-sdk/react/button"
import { Collapsible, CollapsiblePanel, CollapsibleTrigger } from "@ui-sdk/react/collapsible"
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { SegmentedControl, SegmentedControlIndicator, SegmentedControlItem } from "@ui-sdk/react/segmented-control"
import { useState } from "react"
import { LandAll } from "../landAll"
import { CI, DEFAULT_DAYS, GROUPS, PULL_DAYS, PULL_STATES, REVIEW, callShown, coverOf, isCurrentVisual, endedLabel, groupOf, landHeld, orchestratorOf, prKey, pullDays, pullState, sendToOrchestrator, tooLargeNote, usePulls, visualLabel, type Group, type PullCard, type PullState } from "../prs"
import type { Product } from "../api"
import { failedWords } from "../press"
import { QaLines } from "../visuals"
import { productKey } from "../backlog"
import { copyNote, heldWhile } from "../copied"
import { Link, PR_PATH, PRODUCT_PATH, hrefFor, navigate, useLocation } from "../router"
import { Boundary, RowBroken, hold, split, useBreakReports } from "../boundary"

// THE PULL REQUESTS SCREEN. Open (the default): every open PR across the products the filters show, grouped by what each one
// needs next, with the count inline in each group's heading. Merged and Closed: the PRs that ended within the period chosen,
// newest first, one list. Filters are chips above the lists: the state, the period (merged and closed), the product, and PRs
// with visuals only; every choice is in the address, so a view opens the same again. In View: cards every PR is a card (its
// picture, or a note on why it has none); in View: rows every PR is a compact row. Land goes through the owner-only Land all
// path; Ask to rebase asks the product's orchestrator.
type View = "cards" | "rows"
type Filters = { state: PullState; days: number; product: string; visuals: boolean; scope?: Product; show?: string | null }

// this screen's address with its filters; a default is left out of it
const filtersHref = (ws: string, f: Filters) =>
  hrefFor(f.scope ? PRODUCT_PATH : "/pulls", ws, {
    ...(f.scope ? { product: productKey(f.scope), tab: "pulls" } : f.product === "all" ? {} : { product: f.product }),
    ...(f.show && f.state === "open" ? { show: f.show } : {}),
    ...(f.state === "open" ? {} : { state: f.state }),
    ...(f.state !== "open" && f.days !== DEFAULT_DAYS ? { days: String(f.days) } : {}),
    ...(f.visuals ? { visuals: "1" } : {}),
  })

// a PR's page, opened from the list it is in: a merged or closed PR keeps its state and period, so the page finds it
const prHref = (card: PullCard, ws: string, days: number) =>
  hrefFor(PR_PATH, ws, { pr: prKey(card), ...(card.state === "open" ? {} : { state: card.state, days: String(days) }) })

export function PullRequests({ ws, scope }: { ws: string; scope?: Product }) {
  const { query } = useLocation()
  const state = pullState(query.get("state"))
  const days = pullDays(query.get("days"))
  const feed = usePulls(scope?.ws ?? ws, state, days)
  const [landing, setLanding] = useState<PullCard | null>(null)
  const [note, setNote] = useState<{ text: string; ok: boolean } | null>(null)
  const [asking, setAsking] = useState<string | null>(null)
  const [view, setView] = useState<View>("cards")
  // a PR whose product, state, checks, pictures or group cannot be read is drawn as one line by its id; the others as usual
  // the pictures are read as a list (a PR whose are not is set aside: it fits neither the pictured nor the compact cards)
  const { sound: prs, broken: brokenPrs, faults } = split(feed.data?.prs ?? [], (p) => [prKey(p), p.ws, p.product, p.draft, p.mergeable, p.review, p.checks, p.visuals.filter(() => true).length, groupOf(p)], (p) => prKey(p))
  useBreakReports("a pull request", faults)
  const products = [...new Set(prs.map((p) => p.product).filter((p): p is string => !!p))].sort()
  const chosen = query.get("product") ?? "all"
  const product = chosen === "all" || products.includes(chosen) ? chosen : "all"
  const withVisuals = query.get("visuals") === "1"
  const show = state === "open" ? query.get("show") : null
  const filters: Filters = { state, days, product, visuals: withVisuals, scope, show }
  // An empty product is not the standalone picker's fallback to all products.
  const matching = prs.filter((p) => scope ? p.ws === scope.ws && p.product === scope.name : product === "all" || p.product === product)
  const inView = show === "approved" ? matching.filter((p) => groupOf(p) === "Ready to land")
    : show === "stuck" ? matching.filter((p) => !p.draft && (p.mergeable === "CONFLICTING" || p.review === "CHANGES_REQUESTED")) : matching
  const shown = inView.filter((p) => !withVisuals || p.visuals.length > 0)
  // a PR that cannot be read is kept to the same scope, view and picture filters where those can be read; one whose reads fail is shown
  const brokenShown = brokenPrs.filter((p) =>
    hold(
      () =>
        (scope ? p.ws === scope.ws && p.product === scope.name : product === "all" || p.product === product) &&
        (show !== "approved" || groupOf(p) === "Ready to land") &&
        (show !== "stuck" || (!p.draft && (p.mergeable === "CONFLICTING" || p.review === "CHANGES_REQUESTED"))) &&
        (!withVisuals || p.visuals.length > 0),
      true
    )
  )
  // no PR in the view has a picture: one line says why, and only a UI PR's card or row keeps its own note
  const bare = inView.length > 0 && inView.every((p) => p.visuals.length === 0 && !p.visuals_copied)
  const items = [{ value: "all", label: "any" }, ...products.map((p) => ({ value: p, label: p }))]
  // a copy of the list (b272): Land and Ask to rebase wait for the live answer, and the page says the copy's time once
  const copyHeld = heldWhile(feed.data)
  const copied = copyNote(feed.data)
  const handlers: Handlers = { ws, days, asking, bare, copyHeld, onLand: setLanding, onAsk: askRebase }

  // Ask to rebase: the owning product's orchestrator is asked, through the dashboard's one message route
  async function askRebase(card: PullCard) {
    const to = orchestratorOf(card.product)
    if (!to || !card.product) {
      setNote({ text: `${card.repo}#${card.number} names no product, so there is no orchestrator to ask.`, ok: false })
      return
    }
    setAsking(prKey(card))
    const sent = await sendToOrchestrator(card.ws, card.product, `Rebase ${card.repo}#${card.number} onto main: it conflicts.`)
    setAsking(null)
    setNote(sent.ok ? { text: `Asked ${to} to rebase ${card.repo}#${card.number}.`, ok: true } : { text: failedWords(sent, "message"), ok: false })
  }

  const relevant = (source: string) => !scope || !source.startsWith("prs:") || scope.repos.includes(source.slice(4))
  const unavailable = (feed.data?.unavailable ?? []).filter(relevant)
  const reading = !feed.data || feed.data.loading.some(relevant)
  // the repos Home could not read, one line per reason, each with Home's own reason (no account with access, or the read failed)
  const unreadByReason = new Map<string, string[]>()
  for (const u of unavailable.filter((x) => x.startsWith("prs:"))) {
    const reason = feed.data?.reasons[u] ?? "the read failed"
    unreadByReason.set(reason, [...(unreadByReason.get(reason) ?? []), u.slice(4)])
  }
  const unreadCount = [...unreadByReason.values()].reduce((n, repos) => n + repos.length, 0)
  // the counts are known only when every repo this screen covers was read: while one is not, a group's count or "None." would
  // claim a complete list, so the heading has no count (as for a failed first read) and an empty group says "-"
  const countsUnknown = (!!feed.error && !feed.data) || (unavailable.includes("prs") && !matching.length) || unreadCount > 0
  const unreadAllNoLogin = [...unreadByReason.keys()].every((reason) => reason.startsWith("no account with access"))
  const unreadSummary = `${unreadCount} ${unreadCount === 1 ? "repo" : "repos"} not read: ${unreadAllNoLogin ? `no GitHub login for ${unreadCount === 1 ? "it" : "them"}` : "some reads failed"}`
  const unreadLines = [...unreadByReason].map(([reason, repos]) => `${repos.join(", ")} - ${reason}`)
  const stateName = PULL_STATES.find((s) => s.value === state)?.label.toLowerCase() ?? "open"
  const periodName = PULL_DAYS.find((d) => d.value === days)?.label ?? ""

  return (
    <section className="screen pulls">
      {!scope && <header className="screen-head">
        <div className="muted">Workspace {ws === "all" ? "all" : ws}</div>
        <h1 tabIndex={-1}>Pull requests</h1>
        <p>What each PR changed, shown before you approve it. {state === "open" ? "Grouped by what it needs." : `The ${stateName} ones, newest first.`}</p>
      </header>}
      {(show === "approved" || show === "stuck") && (
        <p className="meta">Showing only the {show} PRs. <Link href={filtersHref(ws, { ...filters, visuals: false, show: null })}>Show every PR</Link></p>
      )}
      {unavailable.includes("prs") && <p role="status" className="notice">PR lists could not be read.</p>}
      {copied && <p role="status" className="meta">{copied}</p>}
      {scope && !reading && !feed.error && !unavailable.includes("prs") && !unreadCount && state === "open" && !matching.length && (
        <p className="empty">No open PRs for {scope.name}.</p>
      )}
      <div className="pulls-chips" role="toolbar" aria-label="Filters">
        <SegmentedControl
          aria-label="State"
          value={state}
          onValueChange={(value) => {
            navigate(filtersHref(ws, { ...filters, state: pullState(value) }))
          }}
        >
          <SegmentedControlIndicator />
          {PULL_STATES.map((s) => (
            <SegmentedControlItem key={s.value} value={s.value}>
              {s.label}
            </SegmentedControlItem>
          ))}
        </SegmentedControl>
        {state !== "open" && (
          <SegmentedControl
            aria-label="Period"
            value={String(days)}
            onValueChange={(value) => {
              navigate(filtersHref(ws, { ...filters, days: pullDays(value) }))
            }}
          >
            <SegmentedControlIndicator />
            {PULL_DAYS.map((d) => (
              <SegmentedControlItem key={d.value} value={String(d.value)}>
                {d.label}
              </SegmentedControlItem>
            ))}
          </SegmentedControl>
        )}
        {!scope && <Select
          items={items}
          value={product}
          onValueChange={(value) => {
            if (value) navigate(filtersHref(ws, { ...filters, product: value }))
          }}
        >
          <SelectLabel className="vh">Product</SelectLabel>
          <SelectTrigger className="chip">
            <span>Product: </span>
            <SelectValue />
          </SelectTrigger>
          <SelectContent>
            {items.map((i) => (
              <SelectItem key={i.value} value={i.value}>
                {i.label}
              </SelectItem>
            ))}
          </SelectContent>
        </Select>}
        <Button className="chip" aria-pressed={withVisuals} onClick={() => navigate(filtersHref(ws, { ...filters, visuals: !withVisuals }))}>
          Has visuals
        </Button>
        <span className="chip-label">View:</span>
        <SegmentedControl
          aria-label="View"
          value={view}
          onValueChange={(value) => {
            if (value === "cards" || value === "rows") setView(value)
          }}
        >
          <SegmentedControlIndicator />
          <SegmentedControlItem value="cards">cards</SegmentedControlItem>
          <SegmentedControlItem value="rows">rows</SegmentedControlItem>
        </SegmentedControl>
      </div>
      {note && (
        <p role={note.ok ? "status" : "alert"} className="pulls-note">
          {note.text}
        </p>
      )}
      {feed.error && !feed.data && <p role="alert">The pull requests could not be read: {feed.error}</p>}
      {!feed.data && !feed.error && (
        <p role="status" className="empty">
          Reading the pull requests.
        </p>
      )}
      {feed.data && reading && !copied && (
        <p role="status" className="meta">
          Reading the {state === "open" ? "open PRs" : `${stateName} PRs`}.
        </p>
      )}
      {unreadCount > 0 && (
        <div role="status" className="notice pulls-unread">
          <Collapsible>
            <CollapsibleTrigger>{unreadSummary}</CollapsibleTrigger>
            <CollapsiblePanel>
              <ul>
                {unreadLines.map((line) => (
                  <li key={line}>{line}</li>
                ))}
              </ul>
            </CollapsiblePanel>
          </Collapsible>
        </div>
      )}
      {unavailable.includes("checkpoint") && (
        <p role="status" className="meta">
          The risk calls could not be read, so the cards show none yet.
        </p>
      )}
      {bare && <p className="meta pulls-none">{noPicturesLine(inView)}</p>}
      {state === "open" &&
        GROUPS.map((g) => (
          <Group key={g} group={g} members={shown.filter((p) => groupOf(p) === g)} reading={reading && !feed.error && !matching.length} unknown={countsUnknown} view={view} {...handlers} />
        ))}
      {state !== "open" && feed.data && (
        <section aria-labelledby="pulls-ended-h" className="pulls-group">
          <h2 id="pulls-ended-h">
            {state === "merged" ? "Merged" : "Closed"}
            {!countsUnknown && <> <span className="count">{shown.length}</span></>}
          </h2>
          <p className="meta">
            {state === "merged" ? "Merged" : "Closed without merging"} in the last {periodName}.
          </p>
          <Members members={shown} view={view} unknown={countsUnknown} {...handlers} />
        </section>
      )}
      {brokenShown.map((p, n) => (
        <RowBroken key={n} id={hold(() => prKey(p), `pull request ${n + 1}`)} reachable />
      ))}
      <LandAll
        open={landing !== null}
        onOpenChange={(open) => {
          if (!open) setLanding(null)
        }}
        prs={landing ? [landing] : []}
        title={landing ? `Land ${landing.repo}#${landing.number}` : "Land"}
        waits={copyHeld}
      />
    </section>
  )
}

type Handlers = { ws: string; days: number; asking: string | null; bare: boolean; copyHeld: string | null; onLand: (card: PullCard) => void; onAsk: (card: PullCard) => void }

function Group({ group, members, reading, unknown, view, ...handlers }: { group: Group; members: PullCard[]; reading: boolean; unknown: boolean; view: View } & Handlers) {
  const id = `pulls-${group.toLowerCase().replace(/\W+/g, "-")}-h`
  // until the first read answers, a group is loading: it shows no count and no "None", since none is not known yet
  if (reading) {
    return (
      <section aria-labelledby={id} className="pulls-group">
        <h2 id={id}>{group}</h2>
        <p className="meta">Loading.</p>
      </section>
    )
  }
  // a count is known only when every PR of the group was read (see countsUnknown): until then the heading has none, and an empty group says "-"
  return (
    <section aria-labelledby={id} className="pulls-group">
      <h2 id={id}>
        {group}
        {!unknown && <> <span className="count">{members.length}</span></>}
      </h2>
      <Members members={members} view={view} unknown={unknown} {...handlers} />
    </section>
  )
}

// the PRs of one list in the view asked for: cards or compact rows; with none, "None." or "-" while the list is not known to be complete
function Members({ members, view, unknown = false, ...handlers }: { members: PullCard[]; view: View; unknown?: boolean } & Handlers) {
  if (members.length === 0) return <p className="meta">{unknown ? "-" : "None."}</p>
  if (view === "cards") {
    // the cards with a picture in one grid, the compact cards in a second below it: in one grid a row holding both
    // would stretch each compact card to the picture cards' height
    const pictured = members.filter((c) => c.visuals.length > 0)
    const compact = members.filter((c) => c.visuals.length === 0)
    return (
      <>
        {pictured.length > 0 && (
          <ul className="pr-grid">
            {pictured.map((card) => (
              <Guarded key={prKey(card)} card={card} view={view} {...handlers} />
            ))}
          </ul>
        )}
        {compact.length > 0 && (
          <ul className="pr-grid pr-grid-compact">
            {compact.map((card) => (
              <Guarded key={prKey(card)} card={card} view={view} {...handlers} />
            ))}
          </ul>
        )}
      </>
    )
  }
  return (
    <ul className="pr-rows">
      {members.map((card) => (
        <Guarded key={prKey(card)} card={card} view={view} {...handlers} />
      ))}
    </ul>
  )
}

// a PR's card or row, drawn inside its own boundary: one that cannot be drawn is one line in its place
function Guarded({ card, view, ...handlers }: { card: PullCard; view: View } & Handlers) {
  return (
    <Boundary where="a pull request" id={prKey(card)} answer={card} fallback={() => <li className="pr-row"><RowBroken id={prKey(card)} reachable /></li>}>
      {view === "cards" ? <Card card={card} {...handlers} /> : <Row card={card} {...handlers} />}
    </Boundary>
  )
}

// what a PR without a picture says in its place
function noVisuals(card: PullCard) {
  if (card.visuals_copied) return "The pictures are still being read."
  if (card.ui === true) return "No screenshots attached · UI PRs must add them"
  if (card.ui === false) return "No visuals: this PR does not change what users see"
  return "No visuals yet"
}

// the line a view with no picture in it says: none of its PRs changes a screen, or, by name, the UI PRs that have no recording
// and those whose recording found nothing to show (their cards say what it found)
function noPicturesLine(prs: PullCard[]) {
  if (prs.every((p) => p.ui === false)) return "None of these PRs has visuals: none of them changes a screen."
  const ui = prs.filter((p) => p.ui === true)
  if (ui.length === 0) return "None of these PRs has visuals, and none is known to change a screen."
  const names = (list: PullCard[]) => list.map((p) => `${p.repo}#${p.number}`).join(", ")
  const said = ui.filter((p) => p.qa?.text)
  const missing = ui.filter((p) => !p.qa?.text)
  const parts = ["None of these PRs has visuals."]
  if (missing.length > 0) parts.push(`${names(missing)} ${missing.length === 1 ? "changes a screen but has" : "change a screen but have"} no recording.`)
  if (said.length > 0) parts.push(said.length === 1 ? `The card of ${names(said)} says what its recording found.` : `The cards of ${names(said)} say what their recordings found.`)
  return parts.join(" ")
}

// the actions a PR's card or row offers: an open PR can land or be asked to rebase, and every PR opens its page. A merged or
// closed PR has nothing to land, so it only opens.
function Actions({ card, ws, days, asking, copyHeld, onLand, onAsk }: { card: PullCard } & Omit<Handlers, "bare">) {
  const href = prHref(card, ws, days)
  if (card.state !== "open") {
    return <Button render={<Link href={href} />}>Open</Button>
  }
  const held = landHeld(card) ?? copyHeld
  return (
    <>
      <Button className="primary" disabled={held !== null} onClick={() => onLand(card)}>
        Land
      </Button>
      {held && <span className="meta pr-held">{held}</span>}
      {groupOf(card) === "Conflicting" && (
        <Button disabled={!orchestratorOf(card.product) || asking !== null || copyHeld !== null} onClick={() => onAsk(card)}>
          Ask to rebase
        </Button>
      )}
      <Button render={<Link href={href} />}>Open</Button>
    </>
  )
}

// the review and CI tags of an open PR, or when a merged or closed PR ended
function StateTags({ card }: { card: PullCard }) {
  if (card.state !== "open") return <li className="pr-tag" data-tone="info">{endedLabel(card)}</li>
  return (
    <>
      <li className="pr-tag" data-tone={card.review === "APPROVED" ? "ok" : card.review === "CHANGES_REQUESTED" ? "bad" : undefined}>
        {REVIEW[card.review] ?? "review pending"}
      </li>
      <li className="pr-tag" data-tone={card.checks === "green" ? "ok" : card.checks === "failing" ? "bad" : undefined}>
        {CI[card.checks]}
      </li>
    </>
  )
}

function Card({ card, ws, days, asking, bare, copyHeld, onLand, onAsk }: { card: PullCard } & Handlers) {
  const fits = card.visuals.filter((v) => !v.too_large)
  const large = card.visuals.find((v) => v.too_large)
  const cover = coverOf(fits)
  const badge = (cover && visualLabel(cover)) || card.visualsKind
  const href = prHref(card, ws, days)
  const id = `pr-${prKey(card).replace(/[^A-Za-z0-9_-]/g, "-")}`
  const hasVideo = fits.some((v) => v.kind === "video" && isCurrentVisual(v))
  // a UI PR whose pictures are all of an older head has none of this head: it says so, as it says a UI PR has none at all.
  // One whose recording of this head has a verdict needs none: its pages were the same, and the verdict says that.
  const shown = callShown(card)
  const olderOnly = card.ui === true && card.visuals.length > 0 && !card.visuals.some(isCurrentVisual) && !card.qa?.text
  return (
    <li className="pr-card" data-group={card.state === "open" ? groupOf(card) : card.state}>
      <article aria-labelledby={`${id}-title`}>
        {card.visuals.length > 0 && (
          <div className="pr-thumb">
            {cover?.kind === "image" && <img src={cover.src} alt={cover.name} loading="lazy" />}
            {cover?.kind === "video" && <video src={cover.src} muted preload="metadata" aria-label={cover.name} />}
            {!cover && large && <div className="pr-none">{tooLargeNote(large)}</div>}
            {badge && <span className="pr-badge" title={cover?.head ?? undefined}>{badge}</span>}
            {hasVideo && <span className="pr-play">▶ video</span>}
          </div>
        )}
        <div className="pr-body">
          <h3 id={`${id}-title`}>
            <Link href={href}>
              {card.repo}#{card.number}
            </Link>{" "}
            <span>{card.title}</span>
          </h3>
          {card.qa && <QaLines qa={card.qa} />}
          {card.visuals.length === 0 && !card.qa?.text && (card.visuals_copied || !bare || card.ui === true) && <p className="pr-reason">{noVisuals(card)}</p>}
          {olderOnly && <p className="pr-reason">The pictures are from an older version · UI PRs must add them for this head</p>}
          <p className="pr-line">{card.summary ?? "No summary yet."}</p>
          <ul className="pr-tags" aria-label="State">
            <StateTags card={card} />
            <li>
              {shown ? (
                <span
                  className={shown.from === "risk" ? "ck-tag" : "pr-tag"}
                  data-call={shown.call ?? undefined}
                  title={shown.from === "preview" ? (card.preview?.note ?? undefined) : undefined}
                >
                  {shown.from}: {shown.call ?? "unknown"}
                  {shown.older && " (older version)"}
                </span>
              ) : (
                <span className="pr-tag">no risk call yet</span>
              )}
            </li>
            {card.item && (
              <li className="pr-tag" data-tone="info">
                {card.item.id}
              </li>
            )}
          </ul>
          <div className="actions">
            <Actions card={card} ws={ws} days={days} asking={asking} copyHeld={copyHeld} onLand={onLand} onAsk={onAsk} />
          </div>
        </div>
      </article>
    </li>
  )
}

// a PR as a compact row: its title, its state, what it says about visuals, and the actions it offers
function Row({ card, ws, days, asking, bare, copyHeld, onLand, onAsk }: { card: PullCard } & Handlers) {
  const href = prHref(card, ws, days)
  return (
    <li className="pr-row" data-group={card.state === "open" ? groupOf(card) : card.state}>
      <span className="pr-row-title">
        <Link href={href}>
          {card.repo}#{card.number}
        </Link>{" "}
        {card.title}
      </span>
      <span className="meta">{card.state === "open" ? `${REVIEW[card.review] ?? "review pending"} · ${CI[card.checks]}` : endedLabel(card)}</span>
      {card.qa && <QaLines qa={card.qa} />}
      {card.visuals.length === 0 && !card.qa?.text && (card.visuals_copied || !bare || card.ui === true) && <span className="meta">{noVisuals(card)}</span>}
      <span className="actions">
        <Actions card={card} ws={ws} days={days} asking={asking} copyHeld={copyHeld} onLand={onLand} onAsk={onAsk} />
      </span>
    </li>
  )
}
