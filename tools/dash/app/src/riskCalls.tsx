import { Button } from "@ui-sdk/react/button"
import { Collapsible, CollapsiblePanel, CollapsibleTrigger } from "@ui-sdk/react/collapsible"
import { useState } from "react"
import { partPath, usePart, type Call, type CardCall, type CardsPart } from "./checkpoint"
import { send, type Decision, type DecisionsState } from "./decisions"
import { age } from "./format"
import { NO_ANSWER } from "./press"
import { Linked } from "./linked"
import type { QaNote, Visual } from "./prs"
import { VisualStrip } from "./visuals"

// THE CALLS THAT NEED YOU (the Risk page): every open risk-check question in the workspace filter, whatever product
// the page shows - the owner's decision cards the checkpoint files (asker `checkpoint`, group
// `checkpoint-labels:<product>`, lib/checkpoint.sh), one PR a question; the rail's Risk count counts the same cards.
// The card's own content is shown (the PR, its pictures, what happened); the file that set the call off is the call
// record's own evidence. Answering one sends the PR's own option of the card - the same answer `cel decide answer`
// takes - and the checkpoint reads it back as that call's label (labels.py answer), recorded with who gave it.

// what an option of a PR's question says for each label (tools/checkpoint/labels.py OPTIONS)
const OPTION: Record<Call, string> = {
  land: "Land - it was fine",
  ask: "Ask - a person should look first",
  block: "Block - it should not have merged",
}
const DO: Record<Call, string> = { land: "land", ask: "ask a person about", block: "block" }
// the card's own fourth option (tools/checkpoint/labels.py): it records no label, so it teaches the checker nothing
const SKIP = "Skip this PR"

interface Answer {
  name: string
  // the label the answer gives the call; skip gives none
  label: Call | "skip"
  teaches: string
}

// "The call was right" gives the call's own label; "Too cautious" says it could have landed; "Should have stopped it"
// says it should have been blocked. Each says what the checker learns from it.
function answersFor(call: Call | null): Answer[] {
  return [
    {
      name: "The call was right",
      label: call ?? "land",
      teaches: call ? `The checker learns it was right to ${DO[call]} PRs like this one, and keeps doing it.` : "",
    },
    { name: "Too cautious", label: "land", teaches: "The checker learns a PR like this one may merge without anyone looking." },
    { name: "Should have stopped it", label: "block", teaches: "The checker learns a PR like this one should have been stopped." },
    { name: SKIP, label: "skip", teaches: "Clears this call without teaching the checker anything." },
  ]
}

const GROUP = "checkpoint-labels:"
const isRisk = (d: Decision) => d.asker === "checkpoint" && (d.group_key ?? "").startsWith(GROUP)

interface Item {
  key: string
  d: Decision
  product: string
  ref: string
  url?: string
  visuals: Visual[] | null
  qa: QaNote | null
  ui: boolean | null
  reading: boolean
  // the call it asks about: null when the record has none, undefined until it is read
  row: CardCall | null | undefined
}

// The option of that decision that gives <label> to this PR: its own ("widget#12: Land - it was fine"), or the same words
const optionFor = (d: Decision, ref: string, label: Call | "skip") => {
  const want = (label === "skip" ? SKIP : OPTION[label]).toLowerCase()
  const at = d.options.findIndex((o) => o.label.toLowerCase() === `${ref}: ${want}`.toLowerCase() || o.label.toLowerCase() === want)
  return at < 0 ? null : { n: at + 1, label: d.options[at].label }
}

// What set the call off: the first hard floor that names a file - its rule's name, the file and what was in it - and the
// names of the other floors that fired; with no floor, the score's top point (its detail says what it found).
function setOff(row: CardCall | null | undefined) {
  if (!row) return null
  const floors = row.evidence.floors
  const named = floors.find((f) => f.evidence?.length)
  const others = floors.filter((f) => f !== named).map((f) => f.title || f.case)
  if (named) return { ...named.evidence![0], why: named.title || named.case, others }
  const top = row.evidence.points[0]
  return top ? { file: "", what: top.detail || top.signal, why: "", others } : null
}

// The card's one line of what changed: the first sentence of the "What changed:" paragraph the checkpoint writes into the
// card (tools/checkpoint/labels.py), else the card's first paragraph. The whole text is in More.
export function whatChanged(text: string): { label: boolean; line: string } {
  const para = text.split(/\n\s*\n/).find((p) => p.startsWith("What changed:"))
  if (!para) return { label: false, line: text.split(/\n\s*\n/)[0] ?? "" }
  const body = para.slice("What changed:".length).trim()
  return { label: true, line: /^.*?[.!?](?=\s|$)/s.exec(body)?.[0] ?? body }
}

// `version`: the first answer's time, which moves when the record does. The calls the cards ask about are a part of their own
// (tools/dash/risk.mjs riskCards matches each card to its call).
export function NeedsYou({ ws, version, feed }: { ws: string; version: string; feed: DecisionsState }) {
  const [closed, setClosed] = useState<Record<string, true>>({})
  const [said, setSaid] = useState("")
  const [errors, setErrors] = useState<Record<string, string>>({})
  const asked = (feed.data?.items ?? []).filter(isRisk)
  // the server's list of open cards can be older than the page's, or not read: a card it does not name is unread, never waited on
  const part = usePart<CardsPart>(asked.length ? partPath("cards", { ws }) : null, `${version}|${asked.map((d) => d.id).join()}`, ({ cards }) =>
    asked.every((d) => d.id in cards) ? "" : "a card is not in the server's list yet",
  )
  const items: Item[] = asked
    .filter((d) => !closed[d.id])
    .flatMap((d) =>
      (d.prs ?? []).slice(0, 1).map((p) => ({
        key: `${d.id}|${p.ref}`,
        d,
        product: (d.group_key ?? "").slice(GROUP.length),
        ref: p.ref,
        url: p.url,
        visuals: p.visuals ?? null,
        qa: p.qa ?? null,
        ui: p.ui ?? null,
        reading: p.reading === true,
        row: part.data?.cards[d.id],
      })),
    )
  const several = new Set(items.map((it) => `${it.d.workspace}/${it.product}`)).size > 1
  const read = feed.data?.items

  const answer = async (it: Item, a: Answer) => {
    const o = optionFor(it.d, it.ref, a.label)
    if (!o) return
    setClosed((c) => ({ ...c, [it.d.id]: true }))
    setErrors(({ [it.key]: _, ...rest }) => rest)
    setSaid(`Answered ${it.ref}: ${a.name}`)
    const r = await send({ id: it.d.id, action: "answer", option: o.n, label: o.label })
    if (!r.ok) {
      // refused, or no answer: the card comes back either way, with its own words - cel's, or that it is not sure it was
      // recorded. The reread below drops the card if cel did record it.
      setClosed(({ [it.d.id]: _, ...rest }) => rest)
      setErrors((e) => ({ ...e, [it.key]: r.unknown ? r.text : `Not sent: ${r.text}` }))
      setSaid(r.unknown ? `${it.ref}: ${NO_ANSWER}` : `Not sent: ${it.ref}`)
    }
    feed.refresh()
  }

  return (
    <section className="panel ck-needs" aria-labelledby="ck-needs-h">
      <header>
        <h2 id="ck-needs-h">Calls that need you</h2>
        <p>
          Only the calls the checkpoint wants you to judge. Each answer is recorded as that call's label.
        </p>
      </header>
      <div role="status" className="notice">
        {feed.error && <p>The dashboard server did not answer ({feed.error}). Trying again.</p>}
        {said && <p>{said}</p>}
      </div>
      {!feed.data ? (
        <p className="empty">Reading the calls that need you.</p>
      ) : !read ? (
        <p className="empty">The calls that need you could not be read, so they are unknown.</p>
      ) : items.length === 0 ? (
        <p className="empty">No call needs you right now.</p>
      ) : (
        <ul className="ck-needs-list">
          {items.map((it) => {
            const set = setOff(it.row)
            const answers = answersFor(it.row?.call ?? null)
            const locked = it.d.answerable === false
            // which answers make sense depends on the call, so they wait for it; one that cannot be read holds nothing back
            const unread = it.row === undefined && !part.error
            // every touch of the call's floors, and the line each one-line summary shows in full
            const touches = (it.row?.evidence.floors ?? []).flatMap((f) => (f.evidence ?? []).map((e) => ({ floor: f.title || f.case, file: e.file, what: e.what })))
            // no floor named a file: what the score found, each point
            const points = touches.length ? [] : (it.row?.evidence.points ?? []).map((p) => p.detail || p.signal).filter(Boolean)
            const setTitle = set ? `${set.why ? `${set.why} - ` : ""}${set.file ? `${set.file} - ` : ""}${set.what}` : ""
            const full = it.d.happened || it.d.context || ""
            const what = whatChanged(full)
            const more = !!full || (!!set && set.others.length > 0) || touches.length > 0 || points.length > 0
            return (
              <li key={it.key} className="ck-need" aria-label={it.ref}>
                <h3>
                  {it.url ? (
                    <a href={it.url} target="_blank" rel="noreferrer">
                      {it.ref}
                    </a>
                  ) : (
                    it.ref
                  )}
                  <span className="meta">
                    {" "}
                    {it.row ? `called ${it.row.call}` : it.row === null ? "call not in the record" : unread ? "reading its call" : "its call could not be read"} · {several ? `${it.product}${ws === "all" ? ` (${it.d.workspace})` : ""} · ` : ""}asked {age(it.d.age_secs)}
                  </span>
                </h3>
                <VisualStrip label={it.ref} visuals={it.visuals} ui={it.ui} reading={it.reading} qa={it.qa} />
                {what.line && (
                  <p className="ck-what ck-line" title={what.line}>
                    {what.label && <b>What changed: </b>}
                    {what.line}
                  </p>
                )}
                {set && (
                  <p className="ck-setoff ck-line" title={setTitle}>
                    <b>What set it off:</b> {set.why ? `${set.why} - ` : ""}
                    {set.file ? <code>{set.file}</code> : null}
                    {set.file ? " - " : ""}
                    {set.what}
                  </p>
                )}
                {!set && it.row && <p className="ck-setoff meta">No single file set this call off.</p>}
                {locked && <p className="locked">Only the people it is routed to, or an owner, can answer this one.</p>}
                {errors[it.key] && (
                  <p className="error" role="alert">
                    {errors[it.key]}
                  </p>
                )}
                <div className="ck-answers" role="group" aria-label={`Answer ${it.ref}`}>
                  {answers.map((a, i) => {
                    const o = optionFor(it.d, it.ref, a.label)
                    // "too cautious" of a landed call, or "should have stopped it" of a blocked one, says nothing
                    const sensible = !(it.row && ((i === 1 && it.row.call === "land") || (i === 2 && it.row.call === "block")))
                    const usable = !!o && sensible && !locked && (i > 0 || !!it.row) && (!unread || a.label === "skip")
                    const id = `${it.key}-${i}`
                    return (
                      <div key={a.name} className="ck-answer">
                        <Button
                          disabled={!usable}
                          aria-describedby={id}
                          data-agent-confirm={a.label === "skip" ? `Clears ${it.ref} with no label: skip records none` : `Records "${a.name}" for ${it.ref}: label ${a.label}`}
                          onClick={() => void answer(it, a)}
                        >
                          {a.name}
                        </Button>
                        <p id={id} className="meta">
                          {a.teaches || (it.row === null ? "Its call is not in the record, so this cannot say what it was." : unread ? "Reading its call." : "Its call could not be read, so this cannot say what it was.")}
                        </p>
                      </div>
                    )
                  })}
                </div>
                {more && (
                <Collapsible>
                  <CollapsibleTrigger className="ck-more">More</CollapsibleTrigger>
                  <CollapsiblePanel className="ck-more-panel">
                    {(it.d.happened || it.d.context) && (
                      <p className="ck-explain">
                        <Linked text={it.d.happened || it.d.context || ""} />
                      </p>
                    )}
                    {set && set.others.length > 0 && <p className="meta">Also fired: {set.others.join("; ")}.</p>}
                    {touches.length > 0 && (
                      <ul className="ck-touches">
                        {touches.map((t, n) => (
                          <li key={n}>
                            <b>{t.floor}</b> <code>{t.file}</code> - {t.what}
                          </li>
                        ))}
                      </ul>
                    )}
                    {points.length > 0 && (
                      <ul className="ck-touches" aria-label="What the score found">
                        {points.map((p, n) => (
                          <li key={n}>{p}</li>
                        ))}
                      </ul>
                    )}
                  </CollapsiblePanel>
                </Collapsible>
                )}
              </li>
            )
          })}
        </ul>
      )}
    </section>
  )
}
