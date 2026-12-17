import { Button } from "@ui-sdk/react/button"
import { Collapsible, CollapsiblePanel, CollapsibleTrigger } from "@ui-sdk/react/collapsible"
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { SegmentedControl, SegmentedControlIndicator, SegmentedControlItem } from "@ui-sdk/react/segmented-control"
import { useState } from "react"
import { LandAll } from "../landAll"
import { CI, GROUPS, REVIEW, coverOf, groupOf, landHeld, orchestratorOf, prKey, sendToOrchestrator, tooLargeNote, usePulls, type Group, type PullCard } from "../prs"
import { Link, PR_PATH, hrefFor, navigate, useLocation } from "../router"

// THE PULL REQUESTS SCREEN: every open PR across the products the filters show, grouped by what each one needs next, with
// the count inline in each group's heading. In View: cards every PR is a card (its picture or a note on why it has none);
// in View: rows every PR is a compact row. Filters are chips above the groups: the product, PRs with visuals only, and the
// view. Land goes through the owner-only Land all path; Ask to rebase asks the product's orchestrator.
type View = "cards" | "rows"

export function PullRequests({ ws }: { ws: string }) {
  const { query } = useLocation()
  const feed = usePulls(ws)
  const [landing, setLanding] = useState<PullCard | null>(null)
  const [note, setNote] = useState<{ text: string; ok: boolean } | null>(null)
  const [asking, setAsking] = useState<string | null>(null)
  const [withVisuals, setWithVisuals] = useState(false)
  const [view, setView] = useState<View>("cards")
  const prs = feed.data?.prs ?? []
  const products = [...new Set(prs.map((p) => p.product).filter((p): p is string => !!p))].sort()
  const chosen = query.get("product") ?? "all"
  const product = chosen === "all" || products.includes(chosen) ? chosen : "all"
  const shown = prs.filter((p) => (product === "all" || p.product === product) && (!withVisuals || p.visuals.length > 0))
  const items = [{ value: "all", label: "any" }, ...products.map((p) => ({ value: p, label: p }))]

  // Ask to rebase: the owning product's orchestrator is asked, through the dashboard's one message route
  const askRebase = async (card: PullCard) => {
    const to = orchestratorOf(card.product)
    if (!to || !card.product) {
      setNote({ text: `${card.repo}#${card.number} names no product, so there is no orchestrator to ask.`, ok: false })
      return
    }
    setAsking(prKey(card))
    const sent = await sendToOrchestrator(card.ws, card.product, `Rebase ${card.repo}#${card.number} onto main: it conflicts.`)
    setAsking(null)
    setNote(sent.ok ? { text: `Asked ${to} to rebase ${card.repo}#${card.number}.`, ok: true } : { text: sent.text || `${sent.status}`, ok: false })
  }

  const unavailable = feed.data?.unavailable ?? []
  // the repos Home could not read, one line per reason, each with Home's own reason (no account with access, or the read failed)
  const unreadByReason = new Map<string, string[]>()
  for (const u of unavailable.filter((x) => x.startsWith("prs:"))) {
    const reason = feed.data?.reasons[u] ?? "the read failed"
    unreadByReason.set(reason, [...(unreadByReason.get(reason) ?? []), u.slice(4)])
  }
  const unreadCount = [...unreadByReason.values()].reduce((n, repos) => n + repos.length, 0)
  const unreadAllNoLogin = [...unreadByReason.keys()].every((reason) => reason.startsWith("no account with access"))
  const unreadSummary = `${unreadCount} ${unreadCount === 1 ? "repo" : "repos"} not read: ${unreadAllNoLogin ? `no GitHub login for ${unreadCount === 1 ? "it" : "them"}` : "some reads failed"}`
  const unreadLines = [...unreadByReason].map(([reason, repos]) => `${repos.join(", ")} - ${reason}`)

  return (
    <section className="screen pulls">
      <header className="screen-head">
        <div className="muted">Workspace {ws === "all" ? "all" : ws}</div>
        <h1 tabIndex={-1}>Pull requests</h1>
        <p>What each PR changed, shown before you approve it. Grouped by what it needs.</p>
      </header>
      <div className="pulls-chips" role="toolbar" aria-label="Filters">
        <span className="chip" aria-disabled="true">
          State: open
        </span>
        <Select
          items={items}
          value={product}
          onValueChange={(value) => {
            if (value) navigate(hrefFor("/pulls", ws, value === "all" ? {} : { product: value }))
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
        </Select>
        <Button className="chip" aria-pressed={withVisuals} onClick={() => setWithVisuals(!withVisuals)}>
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
      {feed.data && feed.data.loading.length > 0 && (
        <p role="status" className="meta">
          Reading the open PRs.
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
      {GROUPS.map((g) => (
        <Group key={g} group={g} members={shown.filter((p) => groupOf(p) === g)} reading={!feed.data && !feed.error} failed={!!feed.error && !feed.data} view={view} ws={ws} asking={asking} onLand={setLanding} onAsk={askRebase} />
      ))}
      <LandAll
        open={landing !== null}
        onOpenChange={(open) => {
          if (!open) setLanding(null)
        }}
        prs={landing ? [landing] : []}
        title={landing ? `Land ${landing.repo}#${landing.number}` : "Land"}
      />
    </section>
  )
}

type Handlers = { ws: string; asking: string | null; onLand: (card: PullCard) => void; onAsk: (card: PullCard) => void }

function Group({ group, members, reading, failed, view, ...handlers }: { group: Group; members: PullCard[]; reading: boolean; failed: boolean; view: View } & Handlers) {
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
  // a first read that failed knows nothing: no count and no "None", the alert above says why
  if (failed) {
    return (
      <section aria-labelledby={id} className="pulls-group">
        <h2 id={id}>{group}</h2>
        <p className="meta">-</p>
      </section>
    )
  }
  return (
    <section aria-labelledby={id} className="pulls-group">
      <h2 id={id}>
        {group} <span className="count">{members.length}</span>
      </h2>
      {members.length > 0 && view === "cards" && (
        <ul className="pr-grid">
          {members.map((card) => (
            <Card key={prKey(card)} card={card} {...handlers} />
          ))}
        </ul>
      )}
      {members.length > 0 && view === "rows" && (
        <ul className="pr-rows">
          {members.map((card) => (
            <Row key={prKey(card)} card={card} {...handlers} />
          ))}
        </ul>
      )}
      {members.length === 0 && <p className="meta">None.</p>}
    </section>
  )
}

// what a PR without a picture says in its place
function noVisuals(card: PullCard) {
  if (card.ui === true) return "No screenshots attached · UI PRs must add them"
  if (card.ui === false) return "No visuals: this PR does not change what users see"
  return "No visuals yet"
}

// the actions a PR's card or row offers: Land is always there, and when nothing lets it land its reason is on it
function Actions({ card, ws, asking, onLand, onAsk }: { card: PullCard } & Handlers) {
  const href = hrefFor(PR_PATH, ws, { pr: prKey(card) })
  const held = landHeld(card)
  return (
    <>
      <Button className="primary" disabled={held !== null} onClick={() => onLand(card)}>
        Land
      </Button>
      {held && <span className="meta pr-held">{held}</span>}
      {groupOf(card) === "Conflicting" && (
        <Button disabled={!orchestratorOf(card.product) || asking !== null} onClick={() => onAsk(card)}>
          Ask to rebase
        </Button>
      )}
      <Button render={<Link href={href} />}>Open</Button>
    </>
  )
}

function Card({ card, ws, asking, onLand, onAsk }: { card: PullCard } & Handlers) {
  const fits = card.visuals.filter((v) => !v.too_large)
  const large = card.visuals.find((v) => v.too_large)
  const cover = coverOf(fits)
  const href = hrefFor(PR_PATH, ws, { pr: prKey(card) })
  const id = `pr-${prKey(card).replace(/[^A-Za-z0-9_-]/g, "-")}`
  const hasVideo = fits.some((v) => v.kind === "video")
  return (
    <li className="pr-card" data-group={groupOf(card)}>
      <article aria-labelledby={`${id}-title`}>
        <div className="pr-thumb">
          {cover?.kind === "image" && <img src={cover.src} alt={cover.name} loading="lazy" />}
          {cover?.kind === "video" && <video src={cover.src} muted preload="metadata" aria-label={cover.name} />}
          {!cover && large && <div className="pr-none">{tooLargeNote(large)}</div>}
          {!cover && !large && <div className="pr-none">{noVisuals(card)}</div>}
          {card.visualsKind && <span className="pr-badge">{card.visualsKind}</span>}
          {hasVideo && <span className="pr-play">▶ video</span>}
        </div>
        <div className="pr-body">
          <h3 id={`${id}-title`}>
            <Link href={href}>
              {card.repo}#{card.number}
            </Link>{" "}
            <span>{card.title}</span>
          </h3>
          <p className="pr-line">{card.summary ?? "No summary yet."}</p>
          <ul className="pr-tags" aria-label="State">
            <li className="pr-tag" data-tone={card.review === "APPROVED" ? "ok" : card.review === "CHANGES_REQUESTED" ? "bad" : undefined}>
              {REVIEW[card.review] ?? "review pending"}
            </li>
            <li className="pr-tag" data-tone={card.checks === "green" ? "ok" : card.checks === "failing" ? "bad" : undefined}>
              {CI[card.checks]}
            </li>
            <li>
              {card.risk ? (
                <span className="ck-tag" data-call={card.risk.call}>
                  risk: {card.risk.call}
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
            <Actions card={card} ws={ws} asking={asking} onLand={onLand} onAsk={onAsk} />
          </div>
        </div>
      </article>
    </li>
  )
}

// a PR as a compact row: its title, review and CI, what it says about visuals, and the group's action
function Row({ card, ws, asking, onLand, onAsk }: { card: PullCard } & Handlers) {
  const href = hrefFor(PR_PATH, ws, { pr: prKey(card) })
  return (
    <li className="pr-row" data-group={groupOf(card)}>
      <span className="pr-row-title">
        <Link href={href}>
          {card.repo}#{card.number}
        </Link>{" "}
        {card.title}
      </span>
      <span className="meta">
        {REVIEW[card.review] ?? "review pending"} · {CI[card.checks]}
      </span>
      {card.visuals.length === 0 && <span className="meta">{noVisuals(card)}</span>}
      <span className="actions">
        <Actions card={card} ws={ws} asking={asking} onLand={onLand} onAsk={onAsk} />
      </span>
    </li>
  )
}
