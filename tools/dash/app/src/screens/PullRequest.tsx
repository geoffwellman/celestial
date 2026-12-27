import { Button } from "@ui-sdk/react/button"
import { Field, FieldLabel } from "@ui-sdk/react/field"
import { Textarea } from "@ui-sdk/react/textarea"
import { useState } from "react"
import { LandAll, LandDoubt } from "../landAll"
import { copyNote, heldWhile } from "../copied"
import { NOT_SURE_SENT, failedWords, usePress } from "../press"
import { CI, REVIEW, callShown, endedLabel, isCurrentVisual, landHeld, orchestratorOf, parsePrKey, pullDays, pullState, sendToOrchestrator, tooLargeNote, usePulls, visualLabel, visualRank, type Preview, type Visual, type PullCard, type Risk } from "../prs"
import { Link, hrefFor, useLocation } from "../router"
import { QaLines } from "../visuals"

// THE PR PAGE: one PR as the Pull requests screen opened it, open or merged or closed (the list's state and period are in
// its address). Its summary, its visuals large (the QA video playable inline, before and after side by side), the backlog
// item's criteria with the evidence each one has, and on the right: for an open PR, Land (always shown, enabled only when
// nothing holds it) and the note to its orchestrator (request changes or ask a question); for a merged or closed PR, when it
// ended. The risk call with the file that set it off is on the right for either. Land goes through the same owner-only Land
// all path the Pull requests cards use.
export function PullRequest({ ws }: { ws: string }) {
  const { query } = useLocation()
  const key = parsePrKey(query.get("pr"))
  const state = pullState(query.get("state"))
  const days = pullDays(query.get("days"))
  const feed = usePulls(key?.ws ?? ws, state, days)
  const [landing, setLanding] = useState(false)
  const [landingsClosed, setLandingsClosed] = useState(0)
  const [text, setText] = useState("")
  const { pressing, press } = usePress()
  const [note, setNote] = useState<{ text: string; ok: boolean | null } | null>(null)
  if (!key) {
    return (
      <div className="screen pr-page">
        <h1 tabIndex={-1}>Pull request</h1>
        <p className="empty">No pull request is named in this address.</p>
      </div>
    )
  }
  const card = feed.data?.prs.find((p) => p.ws === key.ws && p.repo === key.repo && p.number === key.number) ?? null
  const back = (
    <div className="muted">
      <Link className="pr-crumb" href={hrefFor("/pulls", ws, state === "open" ? {} : { state, days: String(days) })}>Pull requests</Link>
    </div>
  )
  if (!card) {
    const where = state === "open" ? "This PR is not open any more, or its workspace does not list it." : `This PR is not in the ${state} list for the last ${days} days, or its workspace does not list it.`
    return (
      <div className="screen pr-page">
        {back}
        <h1 tabIndex={-1}>
          {key.repo}#{key.number}
        </h1>
        {feed.data ? (
          <p className="empty">{where}</p>
        ) : feed.error ? (
          <p role="alert">The pull request could not be read: {feed.error}</p>
        ) : (
          <p className="empty">Reading the pull request.</p>
        )}
      </div>
    )
  }
  const open = card.state === "open"
  const shown = callShown(card)
  const to = orchestratorOf(card.product)
  // a card from the copy is not acted on: Land and the notes to the orchestrator wait for the live answer, and say so (copied.ts)
  const held = landHeld(card) ?? heldWhile(feed.data)
  // the words say at once what is being sent; cel's own answer, or that it gave none, comes after
  const send = async (prefix: string, ask: boolean, words: string) => {
    const product = card.product
    if (!to || !product) return
    setNote(null)
    const pressed = await press(words, () => sendToOrchestrator(card.ws, product, `${prefix}${text.trim()}`, ask))
    if (pressed.kind === "busy") return
    if (pressed.kind === "unknown") return setNote({ text: NOT_SURE_SENT, ok: null })
    const sent = pressed.sent
    setNote(sent.ok ? { text: `Sent to ${to}.`, ok: true } : { text: failedWords(sent, "message"), ok: false })
    if (sent.ok) setText("")
  }
  const askVisuals = async () => {
    const product = card.product
    if (!to || !product) return
    setNote(null)
    const pressed = await press(`Asking ${to} for visuals.`, () => sendToOrchestrator(card.ws, product, `Attach before and after screenshots and a short clip to ${card.repo}#${card.number}.`))
    if (pressed.kind === "busy") return
    if (pressed.kind === "unknown") return setNote({ text: NOT_SURE_SENT, ok: null })
    const sent = pressed.sent
    setNote(sent.ok ? { text: `Asked ${to} for visuals.`, ok: true } : { text: failedWords(sent, "message"), ok: false })
  }
  return (
    <div className="screen pr-page">
      {back}
      <h1 tabIndex={-1}>
        {card.repo}#{card.number} · {card.title}
      </h1>
      <p className="pr-summary">{card.summary ?? "cel has not written a summary for this head yet."}</p>
      {copyNote(feed.data) && <p className="meta" role="status">{copyNote(feed.data)}</p>}
      <div className="pr-cols">
        <div className="pr-main">
          <Visuals card={card} canAsk={open && to !== null && held === null} busy={pressing !== null} onAsk={askVisuals} />
          <Criteria card={card} ws={ws} />
        </div>
        <div className="pr-side">
          {open ? (
            <section className="card" aria-labelledby="pr-approve-h">
              <h2 id="pr-approve-h">Land</h2>
              <dl className="kv">
                <dt>Review</dt>
                <dd>{REVIEW[card.review] ?? "not approved"}</dd>
                <dt>CI</dt>
                <dd>{CI[card.checks]}</dd>
                <dt>Lead&apos;s verdict</dt>
                <dd>{leadVerdict(card)}</dd>
              </dl>
              <div className="actions">
                <Button className="primary" disabled={held !== null} onClick={() => setLanding(true)}>
                  Land
                </Button>
                {held && <span className="meta pr-held">{held}</span>}
              </div>
              <LandDoubt ws={card.ws} pr={`${card.repo}#${card.number}`} closed={landingsClosed} />
              <Field>
                <FieldLabel>{card.product ? `Note to ${card.product}'s orchestrator` : "Note to the orchestrator"}</FieldLabel>
                <Textarea rows={3} autoResize value={text} onValueChange={(value) => setText(value)} />
              </Field>
              <div className="actions">
                <Button disabled={!to || !text.trim() || held !== null} aria-disabled={pressing !== null || undefined} onClick={() => void send(`Changes requested on ${card.repo}#${card.number}: `, false, `Sending the changes request to ${to}.`)}>
                  Request changes
                </Button>
                <Button disabled={!to || !text.trim() || held !== null} aria-disabled={pressing !== null || undefined} onClick={() => void send(`About ${card.repo}#${card.number}: `, true, `Sending your question to ${to}.`)}>
                  Ask a question
                </Button>
              </div>
              {(pressing ?? note?.text) && (
                <p role={note?.ok === false && pressing === null ? "alert" : "status"} className="meta">
                  {pressing ?? note?.text}
                </p>
              )}
            </section>
          ) : (
            <section className="card" aria-labelledby="pr-ended-h">
              <h2 id="pr-ended-h">{card.state === "merged" ? "Merged" : "Closed"}</h2>
              <dl className="kv">
                <dt>When</dt>
                <dd>{endedLabel(card)}</dd>
                <dt>Lead&apos;s verdict</dt>
                <dd>{leadVerdict(card)}</dd>
              </dl>
            </section>
          )}
          <section className="card" aria-labelledby="pr-risk-h">
            <h2 id="pr-risk-h">
              Risk check{" "}
              {shown?.from === "risk" && (
                <span className="ck-tag" data-call={shown.call ?? undefined}>
                  {shown.call}
                  {shown.older && " (older version)"}
                </span>
              )}
            </h2>
            {shown?.from === "risk" && card.risk ? <RiskCall risk={card.risk} /> : card.preview ? <PreviewCall preview={card.preview} /> : <p className="meta">No risk call has been made on this PR yet.</p>}
          </section>
        </div>
      </div>
      {open && <LandAll open={landing} onOpenChange={(next) => { setLanding(next); if (!next) setLandingsClosed((n) => n + 1) }} prs={[card]} title={`Land ${card.repo}#${card.number}`} waits={heldWhile(feed.data)} />}
    </div>
  )
}

// the PR's pictures and video: the video inline with its own controls, the before and after pair side by side, any other
// screenshot below them; or what it lacks, with the ask for visuals when it changes what users see and is open
function Visuals({ card, canAsk, busy, onAsk }: { card: PullCard; canAsk: boolean; busy: boolean; onAsk: () => void }) {
  // a copy keeps no pictures (b272): the live list has them, so the page says they are being read and asks for none
  if (!card.visuals.length && card.visuals_copied) {
    return (
      <section className="card" aria-labelledby="pr-visuals-h">
        <h2 id="pr-visuals-h">What it looks like</h2>
        <p className="meta">The pictures are still being read.</p>
      </section>
    )
  }
  if (!card.visuals.length && card.qa?.text) {
    return (
      <section className="card" aria-labelledby="pr-visuals-h">
        <h2 id="pr-visuals-h">What it looks like</h2>
        <QaLines qa={card.qa} />
      </section>
    )
  }
  if (!card.visuals.length) {
    return (
      <section className="card" aria-labelledby="pr-visuals-h">
        <h2 id="pr-visuals-h">What it looks like</h2>
        {card.ui === true && card.state === "open" ? (
          <>
            <p>
              <b>No screenshots or video attached.</b>
            </p>
            <p className="meta">This PR changes what users see, so it needs before and after screenshots and a short clip before it can be approved.</p>
            <div className="actions">
              <Button disabled={!canAsk} aria-disabled={busy || undefined} onClick={() => void onAsk()}>
                Ask for visuals
              </Button>
            </div>
          </>
        ) : (
          <p className="meta">{card.ui === false ? "No screenshots or video: this PR does not change what users see." : "No screenshots or video attached."}</p>
        )}
      </section>
    )
  }
  // a visual over the cap is not drawn: it is named with its size, below the ones that fit
  // Pair and promote videos only within one evidence tier. A past
  // reviewer's after.png must never become “After (this PR)”.
  const tiers = [...new Set(card.visuals.map(visualRank))].sort((a, b) => a - b)
  const olderOnly = card.ui === true && card.state === "open" && !card.visuals.some(isCurrentVisual) && !card.qa?.text
  return (
    <section className="card" aria-labelledby="pr-visuals-h">
      <h2 id="pr-visuals-h">What it looks like</h2>
      {olderOnly && <p className="meta pr-reason">The pictures are from an older version. This PR changes what users see, so it needs pictures of this head.</p>}
      {card.qa && <QaLines qa={card.qa} />}
      {tiers.map((rank) => <VisualTier key={rank} visuals={card.visuals.filter((v) => visualRank(v) === rank)} />)}
    </section>
  )
}

function VisualTier({ visuals }: { visuals: Visual[] }) {
  const fits = visuals.filter((v) => !v.too_large)
  const large = visuals.filter((v) => v.too_large)
  const videos = fits.filter((v) => v.kind === "video")
  const before = fits.find((v) => v.source !== "reviewer" && isCurrentVisual(v) && v.role === "before" && v.kind === "image")
  const after = fits.find((v) => v.source !== "reviewer" && isCurrentVisual(v) && v.role === "after" && v.kind === "image")
  const others = fits.filter((v) => v.kind === "image" && (!(before && after) || (v !== before && v !== after)))
  const caption = (v: Visual) => [visualLabel(v), v.name].filter(Boolean).join(" · ")
  return (
    <>
      {videos.map((v) => (
        <figure key={v.src} className="pr-video">
          <video controls preload="metadata" src={v.src} aria-label={`Video: ${v.name}`} />
          <figcaption className="meta" title={v.head ?? undefined}>{caption(v)}</figcaption>
        </figure>
      ))}
      {before && after && (
        <div className="pr-ba">
          <figure>
            <img src={before.src} alt={`Before: ${before.name}`} />
            <figcaption className="meta">Before (main)</figcaption>
          </figure>
          <figure>
            <img src={after.src} alt={`After: ${after.name}`} />
            <figcaption className="meta">After (this PR)</figcaption>
          </figure>
        </div>
      )}
      {others.length > 0 && (
        <div className="pr-shots">
          {others.map((v) => (
            <figure key={v.src}>
              <img src={v.src} alt={v.name} loading="lazy" />
              <figcaption className="meta" title={v.head ?? undefined}>{caption(v)}</figcaption>
            </figure>
          ))}
        </div>
      )}
      {large.map((v) => (
        <p key={v.src} className="meta pr-toolarge">
          {tooLargeNote(v)}: {caption(v)}
        </p>
      ))}
    </>
  )
}

// the lead's verdict counts for this PR only when it judged THIS head: the item still stands at that verdict (`cel backlog
// built` after a reject keeps the old one; an accepted item that has since landed still stands) and the verdict was given at
// this PR's current head, not another PR's or an earlier push's. `verdict_heads` may be missing while a dashboard server from
// before it is still running.
const judgedHere = (card: PullCard) => {
  const it = card.item
  if (!it?.verdict) return false
  const stands = it.status === it.verdict || (it.verdict === "accepted" && it.status === "landed")
  return stands && it.verdict_heads?.[`${card.repo}#${card.number}`] === card.head
}

// the lead's verdict as the Land box words it: given at this head, given at an earlier head, or none yet; an item with no
// link says so
const leadVerdict = (card: PullCard) => (card.item ? (card.item.verdict ? (judgedHere(card) ? card.item.verdict : `${card.item.verdict} an earlier head`) : "none yet") : "not linked")

// the backlog item's criteria, each with the evidence cel has for it (a criterion with none is open)
function Criteria({ card, ws }: { card: PullCard; ws: string }) {
  const judged = judgedHere(card)
  return (
    <section className="card" aria-labelledby="pr-criteria-h">
      <h2 id="pr-criteria-h">{card.item ? `Backlog item ${card.item.id}: criteria` : "Backlog item"}</h2>
      {card.item ? (
        <>
          {card.criteria.length ? (
            <ul className="pr-crit">
              {card.criteria.map((c) => (
                <li key={c.id ?? c.text} data-open={judged && card.item?.verdict === "accepted" ? undefined : true}>
                  <span className="ck" aria-hidden="true">
                    {judged ? (card.item?.verdict === "accepted" ? "✓" : card.item?.verdict === "rejected" ? "✗" : "○") : "○"}
                  </span>
                  {c.text}
                  <span className="meta">
                    {" · "}
                    {judged
                      ? `lead ${card.item?.verdict}`
                      : c.evidence
                        ? "builder says: evidenced"
                        : "Not evidenced yet"}
                    {c.evidence && <> ({c.evidence})</>}
                  </span>
                </li>
              ))}
            </ul>
          ) : (
            <p className="meta">{card.item.title} lists no criteria yet.</p>
          )}
          {card.item.verdict && !judged && <p className="meta">Lead {card.item.verdict} an earlier head.</p>}
          <p className="meta">
            Status {card.item.status}. <Link href={hrefFor("/backlog", ws)}>Open the backlog</Link>
          </p>
        </>
      ) : (
        <p className="meta">Not linked to a backlog item.</p>
      )}
    </section>
  )
}

// THE PREVIEW OF A CALL: the rules' call from the changed files at this head, labelled as a preview and never recorded; it names
// what it did not read, in plain words, and the floors and UI files it went on
function PreviewCall({ preview }: { preview: Preview }) {
  return (
    <>
      <p>
        <b>Preview, not recorded:</b> {preview.call ?? "no call"}.
      </p>
      {!preview.current && <p className="meta">This preview is for an older head, so the PR has moved on since it was made.</p>}
      {preview.failed && <p className="meta">The last read of this PR failed, so this is the last one that worked.</p>}
      {preview.note && <p className="meta">{preview.note}</p>}
      {preview.floors.length > 0 && (
        <ul className="meta">
          {preview.floors.map((f) => (
            <li key={f.case}>{f.title}</li>
          ))}
        </ul>
      )}
      {preview.ui_paths.length > 0 && (
        <p className="ck-evidence">
          {preview.ui_paths.slice(0, 3).map((p) => (
            <code key={p}>{p}</code>
          ))}
        </p>
      )}
    </>
  )
}

// the call the checkpoint made on this PR's head, the hard floor it tripped (or that none did), the reasons, and the file
// that set it off, as the Risk screen words them
function RiskCall({ risk }: { risk: Risk }) {
  return (
    <>
      {!risk.current && <p className="meta">This call is for an older head, so the PR has moved on since it was made.</p>}
      {risk.floor ? (
        <p>
          <b>Hard floor:</b> {risk.floor.title}
        </p>
      ) : (
        <p>
          <b>No floor fired.</b> The score and process signals decided this call.
        </p>
      )}
      {risk.file && (
        <p className="ck-evidence">
          <code>{risk.file.file}</code>
          {risk.file.what ? `: ${risk.file.what}` : ""}
        </p>
      )}
      {risk.reasons.length > 0 && (
        <ul className="meta">
          {risk.reasons.map((r) => (
            <li key={r}>{r}</li>
          ))}
        </ul>
      )}
      <p className="meta">Rules {risk.rules ?? "?"}. Record only: it never blocks a land.</p>
    </>
  )
}
