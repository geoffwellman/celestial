import { Button } from "@ui-sdk/react/button"
import { PageHelp } from "../pageHelp"
import { Checkbox, CheckboxIndicator } from "@ui-sdk/react/checkbox"
import { Field, FieldDescription, FieldLabel } from "@ui-sdk/react/field"
import { Listbox, ListboxItem } from "@ui-sdk/react/listbox"
import { Radio, RadioGroup, RadioIndicator } from "@ui-sdk/react/radio"
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { Toggle, ToggleGroup } from "@ui-sdk/react/toggle"
import { Textarea } from "@ui-sdk/react/textarea"
import { Input } from "@ui-sdk/react/input"
import { Fragment, useEffect, useMemo, useRef, useState } from "react"
import { Boundary, DetailBroken, RowBroken, hold, split, useBreakReports } from "../boundary"
import { useHome } from "../api"
import { useListKeys } from "../listDetail"
import { keysAreTaken } from "../shortcuts"
import {
  choiceOf,
  effectOf,
  entriesOf,
  groupAnswer,
  groupOf,
  happenedOf,
  cardProbe,
  noticeLabel,
  productOf,
  recommendRefusal,
  recommendedAnswers,
  send,
  sendBatch,
  type CardOutcome,
  BATCH_MAX,
  urgencyOf,
  type DecisionsState,
  type Answer,
  type TodoOutcome,
  type Decision,
  type Entry,
} from "../decisions"
import { NO_ANSWER } from "../press"
import { age, clock } from "../format"
import { Linked } from "../linked"
import { Link, hrefFor, navigate, useLocation } from "../router"
import { VisualStrip, isRiskCard } from "../visuals"

// The Inbox's tabs: what needs a choice, what only the owner can do, what he put off, and the routine notices.
type Tab = "asks" | "todos" | "deferred" | "notices"
const TABS: { value: Tab; label: string; heading: string }[] = [
  { value: "asks", label: "Asks", heading: "Waiting on you" },
  { value: "todos", label: "To-dos", heading: "To-dos waiting on you" },
  { value: "deferred", label: "Deferred", heading: "Put off until later" },
  { value: "notices", label: "Notices", heading: "Routine notices" },
]
// the age filter: how old a card is, from when it was asked (or came back)
type Older = "any" | "7" | "14"
// the names a `?group=` filter's groups go by in the words the screen shows
const GROUP_LABELS: Record<string, string> = { "checkpoint-labels": "risk checks" }

// What a person has started on one card, kept by the card's key so a feed
// refresh, a re-ask or a look at another card never loses it.
interface Draft {
  // the option picked, with the label it had then: a re-ask that moves or
  // drops it makes the pick stale, and a stale pick sends nothing
  choice?: { n: number; label: string } | null
  words?: string
  open?: boolean
  // the "put it off until" choices are open
  defer?: boolean
  error?: string
}
const working = (d: Draft | undefined) => !!d && (!!d.open || !!d.defer || !!d.words || !!d.error)

// A suggested action's `commands` stand out as code, to copy
function Code({ text }: { text: string }) {
  return (
    <>
      {text.split(/(`[^`]+`)/).map((part, i) =>
        part.startsWith("`") && part.endsWith("`") && part.length > 2 ? <code key={i}>{part.slice(1, -1)}</code> : <Linked key={i} text={part} />,
      )}
    </>
  )
}
const route = (d: Decision) =>
  d.route && d.route.people.length ? `${d.route.role}${d.route.product ? ` for ${d.route.product}` : ""} (${d.route.people.join(", ")})` : ""

function Meta({ d, ws, extra }: { d: Decision; ws: string; extra?: string }) {
  // a card that came back is new: its age runs from the return, and when it was first asked stays beside it
  const back = d.returned ? `back; first asked ${age(d.asked_secs)} ago` : ""
  return <>{[ws === "all" ? d.workspace : "", d.asker ?? "", age(d.age_secs), back, extra ?? ""].filter(Boolean).join(" · ")}</>
}

function Dot({ d }: { d: Decision }) {
  return <span className="dot" data-urgency={d.routine ? "routine" : urgencyOf(d)} aria-hidden="true" />
}

function EntryLine({ e, ws, back }: { e: Entry; ws: string; back?: boolean }) {
  const d = e.lead
  return (
    <>
      <Dot d={d} />
      <span className="line">
        <span className="title">{d.title}</span>
        <span className="meta">
          <Meta d={d} ws={ws} extra={e.members.length > 1 ? `${e.members.length} grouped` : back && d.deferred_back ? `back ${d.deferred_back}` : d.routine ? noticeLabel(d.notice) : d.todo ? "to-do" : ""} />
        </span>
      </span>
    </>
  )
}

interface CardProps {
  entry: Entry
  ws: string
  draft: Draft
  gone: boolean
  position: string
  edit: (next: Draft) => void
  next: () => void
  dismiss: () => void
  apart: () => void
  answer: (entry: Entry, bodies: Answer[], verb: string) => Promise<void>
  cardRef: React.Ref<HTMLElement>
}

function Card({ entry, ws, draft, gone, position, edit, next, dismiss, apart, answer, cardRef }: CardProps) {
  const d = entry.lead
  const happened = happenedOf(d)
  const media = (d.prs ?? []).flatMap((p) => p.media ?? [])
  const rec = d.recommended && d.options[d.recommended - 1] ? { n: d.recommended, label: d.options[d.recommended - 1].label } : null
  const picked = draft.choice === undefined ? rec : draft.choice
  const choice = picked && d.options[picked.n - 1]?.label === picked.label ? picked : null
  const stale = !!picked && !choice
  const locked = entry.members.find((m) => m.answerable === false)
  const blocked = gone || !!locked
  const others = entry.members.filter((m) => m !== d)
  const each = (body: (m: Decision) => Answer) => entry.members.map(body)
  const grouped = entry.members.length > 1 && choice ? groupAnswer(entry, choice.label) : null
  const unsure = grouped ? grouped.unsure : []
  const missing = choice ? unsure.filter((m) => !m.options.some((o) => o.label === choice.label)).length : 0
  const of = entry.members.length
  // why R did nothing on this group, until the next try or until the group changes under it
  const [refused, setRefused] = useState("")
  const membersKey = entry.members.map((m) => `${m.id}:${m.recommended ?? ""}:${m.options.map((o) => o.label).join("|")}`).join(",")
  useEffect(() => setRefused(""), [membersKey])
  const why = [
    missing ? `${missing} of ${of} asks ${missing === 1 ? "has" : "have"} no option "${choice?.label}"` : "",
    unsure.length - missing ? `${unsure.length - missing} of ${of} ${unsure.length - missing === 1 ? "has" : "have"} "${choice?.label}" more than once` : "",
  ].filter(Boolean)

  const choose = () => {
    if (!choice || blocked || unsure.length) return Promise.resolve()
    const bodies: Answer[] = grouped ? grouped.bodies : [{ id: d.id, action: "answer", option: choice.n, label: choice.label }]
    return answer(entry, bodies, "Answered")
  }
  const words = (draft.words ?? "").trim()
  const confirm = `Sends this answer to ${d.asker ?? "the asker"}`
  const drop = (why: string) => answer(entry, each((m) => ({ id: m.id, action: "drop", value: why })), "Withdrawn")
  const todo = (outcome: TodoOutcome, verb: string, value?: string) =>
    answer(entry, each((m) => ({ id: m.id, action: "todo", outcome, ...(value ? { value } : {}) })), verb)
  // put off until later, tomorrow, next-week, an exact time or the day a PR lands: cel decide defer
  const putOff = (until: string, verb: string) => answer(entry, each((m) => ({ id: m.id, action: "defer", value: until })), verb)
  // the recommendation in one move: each card answers with the option its lead recommends, sent with the recommendation the
  // page shows, so cel refuses it if the question has moved on; a group stays put when one of its members has no such option
  const goRecommended = () => {
    if (!rec || blocked || d.todo || d.routine) return
    const r = recommendedAnswers(entry, rec)
    if (!r.unsure.length) {
      setRefused("")
      return answer(entry, r.bodies, "Answered with the recommendation")
    }
    // the group stays put, and the card says why instead of doing nothing
    setRefused(recommendRefusal(entry, rec, r.unsure))
  }
  // 1-9 answer at once with that option
  const pickNumber = (n: number) => {
    const o = d.options[n - 1]
    if (!o || blocked || d.todo || d.routine) return
    if (entry.members.length === 1) return answer(entry, [{ id: d.id, action: "answer", option: n, label: o.label }], "Answered")
    const g = groupAnswer(entry, o.label)
    if (!g.unsure.length) return answer(entry, g.bodies, "Answered")
  }
  // x: not for me. An ask is withdrawn as not the owner's; a to-do asks for the reason first
  const notForMe = () => {
    if (blocked) return
    if (d.todo) edit({ ...draft, open: true, defer: false })
    else return drop("not for me")
  }
  // R, D, X and 1-9, on the card that is open; "g" then a letter is a page key, never these
  const keys = useRef({ goRecommended, pickNumber, notForMe, edit, draft, blocked })
  keys.current = { goRecommended, pickNumber, notForMe, edit, draft, blocked }
  useEffect(() => {
    let armed = 0
    const onKey = (event: KeyboardEvent) => {
      if (event.altKey || event.ctrlKey || event.metaKey || keysAreTaken(event.target)) return
      if (event.key === "g") armed = Date.now()
      if (Date.now() - armed < 1000 && event.key !== "g") return
      const k = keys.current
      const key = event.key.toLowerCase()
      if (key === "r") void k.goRecommended()
      else if (key === "d" && !k.blocked) k.edit({ ...k.draft, defer: !k.draft.defer, open: false })
      else if (key === "x") void k.notForMe()
      else if (/^[1-9]$/.test(event.key)) void k.pickNumber(Number(event.key))
      else return
      event.preventDefault()
    }
    window.addEventListener("keydown", onKey)
    return () => window.removeEventListener("keydown", onKey)
  }, [])
  const [exact, setExact] = useState("")
  const deferPanel = draft.defer && (
    <div className="words defer" role="group" aria-label="Put it off until">
      <div className="actions">
        <Button disabled={blocked} onClick={() => putOff("later", "Put off for 3 hours")}>
          In 3 hours
        </Button>
        <Button disabled={blocked} onClick={() => putOff("tomorrow", "Put off until tomorrow at 09:00")}>
          Tomorrow, 09:00
        </Button>
        <Button disabled={blocked} onClick={() => putOff("next-week", "Put off until Monday at 09:00")}>
          Next week, Monday 09:00
        </Button>
        {(d.prs ?? []).map((p) => (
          <Button key={p.ref} disabled={blocked} onClick={() => putOff(`landed:${p.ref}`, `Put off until ${p.ref} lands`)}>
            When {p.ref} lands
          </Button>
        ))}
      </div>
      <Field>
        <FieldLabel>Or at a time</FieldLabel>
        <Input type="datetime-local" value={exact} onValueChange={(value) => setExact(value)} />
      </Field>
      <div className="actions">
        <Button disabled={blocked || !exact} onClick={() => putOff(exact, `Put off until ${exact.replace("T", " ")}`)}>
          Put off until then
        </Button>
        <Button onClick={() => edit({ ...draft, defer: false })}>Close</Button>
      </div>
    </div>
  )

  return (
    <section className="card" aria-label="Selected decision" ref={cardRef} data-gone={gone || undefined}>
      {gone && (
        <p className="gone">
          Closed elsewhere: nothing here will be sent
          <Button onClick={dismiss}>Dismiss</Button>
        </p>
      )}
      <header className="card-head">
        {position && <span className="pos">{position}</span>}
        {d.todo && (
          <span className="tag" data-kind="todo">
            to-do
          </span>
        )}
        {d.deferred && (
          <span className="tag" data-kind="deferred">
            put off
          </span>
        )}
        <span className="tag" data-urgency={d.routine ? "routine" : urgencyOf(d)}>
          {d.routine ? "routine notice" : urgencyOf(d) === "wait" ? "can wait" : "blocking work"}
        </span>
        <span className="meta">
          <Meta d={d} ws={ws} extra={d.blocks ? `blocks: ${d.blocks}` : ""} />
          {(d.prs ?? []).map((p) => (
            <Fragment key={p.ref}>
              {" · "}
              {p.url ? (
                <a href={p.url} target="_blank" rel="noreferrer">
                  {p.ref}
                </a>
              ) : (
                p.ref
              )}
            </Fragment>
          ))}
          {route(d) && ` · routed to ${route(d)}`}
        </span>
        <Button className="next" onClick={next}>
          Next
        </Button>
      </header>
      <h2>{d.title}</h2>
      {d.deferred && (
        <p className="deferred-note">
          Put off until {d.deferred_back}.{d.deferred_why ? ` ${d.deferred_why}.` : ""} It comes back to Asks then; you can still answer it now.
        </p>
      )}
      {others.length > 0 && (
        <p className="also">Also asks the same: {others.map((m) => `${m.title} (${m.asker ?? m.workspace})`).join("; ")}</p>
      )}
      {happened && (
        <div className="part">
          <h3>What happened</h3>
          <p>
            <Linked text={happened} />
          </p>
        </div>
      )}
      {isRiskCard(d) && (d.prs ?? []).map((p) => (
        <div className="part" key={p.ref}>
          <h3>Screenshots and video</h3>
          <VisualStrip label={p.ref} visuals={p.visuals ?? null} ui={p.ui ?? null} reading={p.reading === true} qa={p.qa ?? null} />
        </div>
      ))}
      {!isRiskCard(d) && media.length > 0 && (
        <div className="part">
          <h3>Screenshots and video</h3>
          <ul className="media">
            {media.map((m) => (
              <li key={m.url}>
                {m.inline && m.kind === "image" && (
                  <img src={m.url} alt="Screenshot from the PR" loading="lazy" referrerPolicy="no-referrer" className="shot" />
                )}
                {m.inline && m.kind === "video" && <video src={m.url} controls preload="metadata" className="shot" />}
                <a href={m.url} target="_blank" rel="noreferrer">
                  {m.kind === "link" ? "attachment" : m.kind === "video" ? "open the video" : "open the image"}
                </a>
              </li>
            ))}
          </ul>
        </div>
      )}
      {locked && (
        <p className="locked">
          Routed to {route(locked) || "other people"};{" "}
          {locked.me ? `${locked.me} cannot answer it` : "this login names no person, so it cannot answer it"}, only they or an owner can.
        </p>
      )}
      {d.todo ? (
        <div className="todo">
          <div className="part">
            <h3>Why only you can do this</h3>
            <p>{happened ? <Linked text={happened} /> : "Nothing else was said."}</p>
          </div>
          <div className="part">
            <h3>Suggested action</h3>
            <p className="question">
              <Code text={d.action || d.title} />
            </p>
            {d.link && (
              <p>
                <Linked text={d.link} />
              </p>
            )}
          </div>
          {draft.error && (
            <p className="error" role="alert">
              {draft.error}
            </p>
          )}
          <div className="actions">
            <Button disabled={blocked} data-agent-confirm={`Records it as done; ${d.asker ?? "the asker"} is told`} onClick={() => todo("done", "Done")}>
              Done
            </Button>
            <Button disabled={blocked} data-agent-confirm={`Makes a task of it; ${d.asker ?? "the asker"} is told`} onClick={() => todo("task", "Made a task")}>
              Make it a task
            </Button>
            <Button disabled={blocked} aria-keyshortcuts="d" aria-expanded={!!draft.defer} onClick={() => edit({ ...draft, defer: !draft.defer, open: false })}>
              Later <kbd aria-hidden="true">D</kbd>
            </Button>
            <Button disabled={blocked && !draft.open} aria-keyshortcuts="x" aria-expanded={!!draft.open} onClick={() => edit({ ...draft, open: !draft.open, defer: false })}>
              Not for me <kbd aria-hidden="true">X</kbd>
            </Button>
          </div>
          {deferPanel}
          {draft.open && (
            <div className="words">
              <Field>
                <FieldLabel>Why it is not for you</FieldLabel>
                <Textarea autoFocus autoResize rows={3} value={draft.words ?? ""} onValueChange={(value) => edit({ ...draft, words: value })} />
              </Field>
              <div className="actions">
                <Button
                  disabled={blocked || !words}
                  data-agent-confirm={`Sends "not for me" and your reason to ${d.asker ?? "the asker"}`}
                  onClick={() => todo("not_for_me", "Not for me", words)}
                >
                  Send
                </Button>
                <Button onClick={() => edit({ ...draft, open: false })}>Close</Button>
              </div>
            </div>
          )}
        </div>
      ) : (
      <form
        onSubmit={(event) => {
          event.preventDefault()
          void choose()
        }}
      >
        <div className="part">
          <h3>The choice</h3>
          <p className="question" id={`q-${entry.key}`}>
            {choiceOf(d)}
          </p>
          {d.options.length > 0 ? (
            <RadioGroup
              className="options"
              aria-labelledby={`q-${entry.key}`}
              value={choice ? String(choice.n) : null}
              onValueChange={(value) => {
                const n = Number(value)
                edit({ ...draft, choice: value && d.options[n - 1] ? { n, label: d.options[n - 1].label } : null })
              }}
            >
              {d.options.map((o, i) => (
                <Field key={`${i}:${o.label}`} className="option">
                  <Radio value={String(i + 1)}>
                    <RadioIndicator />
                  </Radio>
                  <div className="stack">
                    <FieldLabel>
                      {i < 9 && <kbd className="num" aria-hidden="true">{i + 1}</kbd>}
                      {o.label}
                      {d.recommended === i + 1 && (
                        <>
                          {" "}
                          <span className="rec">recommended</span>
                        </>
                      )}
                    </FieldLabel>
                    {effectOf(o) && <FieldDescription>{effectOf(o)}</FieldDescription>}
                  </div>
                </Field>
              ))}
            </RadioGroup>
          ) : (
            <p className="meta">No options were given: answer in your own words, or withdraw it.</p>
          )}
        </div>
        {d.if_ignored && (
          <p className="ignored">
            <b>If you ignore it:</b>
            {d.if_ignored}
          </p>
        )}
        {stale && (
          <p className="reason">
            The question changed since you picked "{picked!.label}": pick again.
          </p>
        )}
        {why.length > 0 && (
          <p className="reason">
            {why.join("; ")}: answer them one by one.
            <Button onClick={apart}>Answer them one by one</Button>
          </p>
        )}
        {refused && (
          <p className="reason" role="status">
            {refused}
          </p>
        )}
        {draft.error && (
          <p className="error" role="alert">
            {draft.error}
          </p>
        )}
        <div className="actions">
          <Button type="submit" className="primary" disabled={blocked || !choice || unsure.length > 0} data-agent-confirm={confirm}>
            Choose this
          </Button>
          {rec && !d.routine && (
            <Button
              disabled={blocked}
              aria-keyshortcuts="r"
              data-agent-confirm={`Answers "${rec.label}", the recommendation; ${d.asker ?? "the asker"} is told`}
              onClick={() => void goRecommended()}
            >
              Go with the recommendation <kbd aria-hidden="true">R</kbd>
            </Button>
          )}
          {!d.routine && (
            <Button disabled={blocked} aria-keyshortcuts="d" aria-expanded={!!draft.defer} onClick={() => edit({ ...draft, defer: !draft.defer, open: false })}>
              Later <kbd aria-hidden="true">D</kbd>
            </Button>
          )}
          <Button disabled={blocked && !draft.open} aria-expanded={!!draft.open} onClick={() => edit({ ...draft, open: !draft.open, defer: false })}>
            In my own words
          </Button>
          <Button disabled={blocked} data-agent-confirm={`Withdraws this question as already done; ${d.asker ?? "the asker"} is told`} onClick={() => drop("already done")}>
            Already done
          </Button>
          <Button disabled={blocked} data-agent-confirm={`Withdraws this question as no longer needed; ${d.asker ?? "the asker"} is told`} onClick={() => drop("no longer needed")}>
            No longer needed
          </Button>
          <Button
            disabled={blocked}
            aria-keyshortcuts="x"
            data-agent-confirm={`Withdraws this question as not for you; ${d.asker ?? "the asker"} is told`}
            onClick={() => drop("not for me")}
          >
            Not for me <kbd aria-hidden="true">X</kbd>
          </Button>
        </div>
        {deferPanel}
        {draft.open && (
          <div className="words">
            <Field>
              <FieldLabel>Your answer</FieldLabel>
              <Textarea autoFocus autoResize rows={3} value={draft.words ?? ""} onValueChange={(value) => edit({ ...draft, words: value })} />
            </Field>
            <div className="actions">
              <Button
                disabled={blocked || !words}
                data-agent-confirm={confirm}
                onClick={() => answer(entry, each((m) => ({ id: m.id, action: "answer", value: words })), "Answered")}
              >
                Send answer
              </Button>
              <Button onClick={() => edit({ ...draft, open: false })}>Close</Button>
            </div>
          </div>
        )}
      </form>
      )}
    </section>
  )
}

const OLDER: Record<Older, { label: string; secs: number }> = {
  any: { label: "Any age", secs: 0 },
  "7": { label: "Over 7 days", secs: 7 * 86400 },
  "14": { label: "Over 14 days", secs: 14 * 86400 },
}
const ALL = "all"

export function Decisions({ ws, feed }: { ws: string; feed: DecisionsState }) {
  const names = (useHome(ws).data?.products ?? []).map((p) => p.name)
  const where = useLocation()
  const tab = TABS.find((t) => t.value === where.query.get("tab"))?.value ?? "asks"
  const ageParam = where.query.get("age")
  const older: Older = ageParam === "7" || ageParam === "14" ? ageParam : "any"
  const product = where.query.get("product") || ALL
  const order = where.query.get("sort")
  const sort = order === "oldest" || order === "newest" ? order : "priority"
  const change = (patch: Record<string, string>) => {
    setSelected(null)
    setPicking(false)
    setMarked(new Set())
    const query = new URLSearchParams(where.query)
    for (const key of ["card", "shown", "notices"]) query.delete(key)
    for (const [key, value] of Object.entries(patch)) {
      if (value) query.set(key, value)
      else query.delete(key)
    }
    navigate(hrefFor("/inbox", ws, Object.fromEntries(query)))
  }
  const [selected, setSelected] = useState<string | null>(null)
  const [drafts, setDrafts] = useState<Record<string, Draft>>({})
  // closed from this page: gone at once, never "closed elsewhere"
  const [closed, setClosed] = useState<Record<string, true>>({})
  const [apart, setApart] = useState<ReadonlySet<string>>(new Set())
  // the select mode: cards picked on the Asks or To-dos list, answered together in one batch
  const [picking, setPicking] = useState(false)
  const [marked, setMarked] = useState<ReadonlySet<string>>(new Set())
  const [said, setSaid] = useState("")
  const known = useRef(new Map<string, Entry>())
  const card = useRef<HTMLElement>(null)
  const root = useRef<HTMLDivElement>(null)

  // a card whose id, title, group, age, product or notice cannot be read is set aside, drawn as one line by its id, and reported;
  // the others are drawn as usual
  const namesKey = names.join("\n")
  const probed = useMemo(() => {
    const probe = cardProbe(names)
    return { items: feed.data?.items ? split(feed.data.items, probe, (d) => d.id) : null, deferred: split(feed.data?.deferred ?? [], probe, (d) => d.id) }
  }, [feed.data, namesKey]) // names are read through namesKey: the same names give the same answer
  useBreakReports("a card of the Inbox", [...(probed.items?.faults ?? []), ...probed.deferred.faults])
  const items = probed.items?.sound ?? null
  // the cards that cannot be read: waiting on the owner (they may need him), and the put-off ones
  const brokenLive = probed.items?.broken ?? []
  const brokenCards = [...brokenLive, ...probed.deferred.broken]
  const live = (items ?? []).filter((d) => !closed[d.id])
  const putOff = probed.deferred.sound.filter((d) => !closed[d.id])
  // `?group=<family>` shows only the cards whose group key is that family's (the rail's Risk count opens the risk checks)
  const group = where.query.get("group")
  const inGroup = (d: Decision) => !group || (d.group_key ?? "").startsWith(`${group}:`)
  const products = [...new Set([...live, ...putOff].map((d) => productOf(d, names)).filter(Boolean))].sort()
  const keep = (d: Decision) =>
    inGroup(d) && (product === ALL || productOf(d, names) === product) && (d.age_secs ?? 0) >= OLDER[older].secs
  // a card that cannot be read is kept to the same filters where they can be read, and shown everywhere where they cannot
  const brokenShown = brokenCards.filter((d) => hold(() => keep(d), true))
  // the cards of each tab, before the filters and after (what it lists); a tab counts what it lists - cards
  // one answer settles (a group) count once - before the filters
  const sets: Record<Tab, Decision[]> = {
    asks: live.filter((d) => !d.routine && !d.todo && inGroup(d)),
    todos: live.filter((d) => !d.routine && d.todo && inGroup(d)),
    deferred: putOff.filter(inGroup),
    notices: group ? [] : live.filter((d) => d.routine),
  }
  const lists = Object.fromEntries(TABS.map((t) => [t.value, entriesOf(sets[t.value].filter(keep), apart, t.value !== "deferred")])) as Record<Tab, Entry[]>
  const all = Object.fromEntries(TABS.map((t) => [t.value, entriesOf(sets[t.value], apart, t.value !== "deferred")])) as Record<Tab, Entry[]>
  const counts = Object.fromEntries(TABS.map((t) => [t.value, all[t.value].length])) as Record<Tab, number>
  // Match the tab counts before search/age filters. One answer settles a
  // group, but the member waiting longest need not be the displayed lead.
  const waiting = counts.asks + counts.todos + brokenLive.length
  // the oldest age among the waiting cards that have one: a card with no age is skipped, never read as 0 or NaN
  const oldest = [...sets.asks, ...sets.todos].reduce<number | undefined>(
    (max, d) => (d.age_secs == null ? max : max === undefined ? d.age_secs : Math.max(max, d.age_secs)),
    undefined,
  )
  const visible = lists[tab]
  if (sort !== "priority") visible.sort((a, b) => ((b.lead.age_secs ?? 0) - (a.lead.age_secs ?? 0)) * (sort === "oldest" ? 1 : -1))
  const every = TABS.flatMap((t) => all[t.value])
  const liveKeys = new Set(every.map((e) => e.key))
  const kept = selected && !liveKeys.has(selected) ? known.current.get(selected) : undefined
  const gone = kept && working(drafts[kept.key]) && !kept.members.every((m) => closed[m.id]) ? kept : undefined
  const current = gone ?? visible.find((e) => e.key === selected) ?? visible[0]
  const index = current ? visible.indexOf(current) : -1
  const picksTab = tab === "asks" || tab === "todos"
  const pickable = (e: Entry) => e.members.every((m) => m.answerable !== false)
  const picks = picksTab ? visible.filter((e) => marked.has(e.key)) : []
  const toggle = (e: Entry) =>
    setMarked((s) => {
      const next = new Set(s)
      if (next.has(e.key)) next.delete(e.key)
      else next.add(e.key)
      return next
    })
  // a card's recommendation is its lead's recommended option: none for a to-do or a notice
  const recommendationOf = (e: Entry) => {
    const d = e.lead
    if (d.todo || d.routine || !d.recommended || !d.options[d.recommended - 1]) return null
    return { n: d.recommended, label: d.options[d.recommended - 1].label }
  }
  const noRecommendation = picks.filter((e) => !recommendationOf(e)).length
  const unsureRecommendation = picks.filter((e) => {
    const rec = recommendationOf(e)
    return !!rec && e.members.length > 1 && recommendedAnswers(e, rec).unsure.length > 0
  }).length
  const toDoPicked = picks.some((e) => e.lead.todo)
  const dropOk = picks.length > 0 && !toDoPicked
  const recommendOk = picks.length > 0 && noRecommendation === 0 && unsureRecommendation === 0
  // why an action is not offered for the cards picked
  const reasons = [
    toDoPicked ? "Not for me needs a reason for each to-do, so answer to-dos one at a time." : "",
    noRecommendation
      ? `${noRecommendation} selected ${noRecommendation === 1 ? "card has" : "cards have"} no recommendation, so going with the recommendation is unavailable for the selection.`
      : "",
    unsureRecommendation
      ? `${unsureRecommendation} selected ${unsureRecommendation === 1 ? "group has" : "groups have"} a card in it that recommends another option, has no option with the recommended label, or has that label more than once.`
      : "",
  ].filter(Boolean)
  // the picked cards go in requests of at most BATCH_MAX answers each (the server's limit; a group's members count), one after
  // another, with the count sent shown as each lands. The ones that went leave; a refused one stays, selected, with the reason cel gave
  const sendPicks = async (verb: string, plan: (e: Entry) => Answer[]) => {
    const groups = picks.map((e) => ({ entry: e, bodies: plan(e) }))
    const bodies = groups.flatMap((g) => g.bodies)
    setClosed((c) => ({ ...c, ...Object.fromEntries(bodies.map((b) => [b.id, true as const])) }))
    setMarked(new Set())
    setPicking(false)
    const results = new Map<string, CardOutcome>()
    setSaid(`Sending ${groups.length} ${groups.length === 1 ? "card" : "cards"}.`)
    for (let at = 0; at < bodies.length; at += BATCH_MAX) {
      const part = bodies.slice(at, at + BATCH_MAX)
      // sendBatch gives every card of the part its own outcome; a card with no result is unknown
      const reply = await sendBatch(part)
      for (const b of part) results.set(b.id, reply.get(b.id) ?? { ok: false, text: NO_ANSWER, unknown: true })
      setSaid(`Sending: ${at + part.length} of ${bodies.length} sent.`)
    }
    const failedIds = new Set<string>()
    const refused: { entry: Entry; why: string; unknown: boolean }[] = []
    for (const g of groups) {
      const failed = g.bodies.filter((b) => !results.get(b.id)?.ok)
      if (!failed.length) continue
      for (const b of failed) failedIds.add(b.id)
      // a card with any unanswered body is unknown; its reason is the first refusal, if any
      const refusal = failed.map((b) => results.get(b.id)).find((r) => r && !r.unknown)?.text
      const unknown = failed.some((b) => results.get(b.id)?.unknown)
      refused.push({ entry: g.entry, why: [refusal, unknown ? NO_ANSWER : ""].filter(Boolean).join("; ") || "not sent", unknown })
    }
    setClosed((c) => Object.fromEntries(Object.entries(c).filter(([id]) => !failedIds.has(id))) as Record<string, true>)
    setDrafts((all) => ({ ...all, ...Object.fromEntries(refused.map((r) => [r.entry.key, { ...all[r.entry.key], error: r.unknown ? r.why : `Not sent: ${r.why}` }])) }))
    if (refused.length) setSelected(refused[0].entry.key)
    // the line counts each outcome that is not zero: done, not done with cel's reason, and not known
    const notDone = refused.filter((r) => !r.unknown)
    const notKnown = refused.filter((r) => r.unknown)
    setSaid(
      [
        `${verb}: ${groups.length - refused.length} done`,
        notDone.length ? `not done: ${notDone.map((r) => `${r.entry.lead.title}: ${r.why}`).join("; ")}` : "",
        notKnown.length
          ? `not known, so it may or may not have been recorded: ${notKnown.map((r) => r.entry.lead.title).join("; ")}. Reading them again.`
          : "",
      ]
        .filter(Boolean)
        .join("; "),
    )
    feed.refresh()
  }

  useEffect(() => {
    for (const e of every) known.current.set(e.key, e)
  })
  // Esc leaves the select mode and clears what it picked
  useEffect(() => {
    if (!picking) return
    const onKey = (event: KeyboardEvent) => {
      if (event.key !== "Escape" || keysAreTaken(event.target)) return
      setPicking(false)
      setMarked(new Set())
    }
    window.addEventListener("keydown", onKey)
    return () => window.removeEventListener("keydown", onKey)
  }, [picking])

  // a link to one card (a run's banner): that card, in the tab that holds it, once the feed has it
  const asked = where.query.get("card")
  const opened = useRef<string | null>(null)
  const showing = `${asked}#${where.query.get("shown") ?? ""}`
  const linkedTab = TABS.find((t) => sets[t.value].some((d) => d.id === asked))?.value
  const linked = asked ? every.find((e) => e.members.some((m) => m.id === asked)) : undefined
  useEffect(() => {
    if (!asked) { opened.current = null; return }
    if (opened.current === showing || !items || !linked || !linkedTab) return
    opened.current = showing
    const query = new URLSearchParams(where.query)
    if (linkedTab === "asks") query.delete("tab")
    else query.set("tab", linkedTab)
    query.delete("product")
    query.delete("age")
    navigate(hrefFor("/inbox", ws, Object.fromEntries(query)), true)
    setSelected(linked.key)
  }, [asked, items, linked, linkedTab, showing])

  const move = (delta: number, wrap: boolean) => {
    if (!visible.length) return
    const from = index < 0 ? (delta > 0 ? -1 : visible.length) : index
    let to = from + delta
    if (wrap) to = (to + visible.length) % visible.length
    to = Math.min(visible.length - 1, Math.max(0, to))
    setSelected(visible[to].key)
  }

  useListKeys({ root, values: visible.map((e) => e.key), value: current?.key ?? null, select: setSelected })

  const edit = (key: string) => (next: Draft) => {
    setSelected(key)
    setDrafts((all) => ({ ...all, [key]: next }))
  }

  // The card moves on at once and the answer is sent behind it: cel takes
  // seconds on a busy box. One the server refuses comes back, selected, with
  // the reason and the words typed on it; what was sent stays closed.
  const answer = async (entry: Entry, bodies: Answer[], verb: string) => {
    const after = visible[index + 1] ?? visible[index - 1]
    const draft = drafts[entry.key]
    const ids = bodies.map((b) => b.id)
    setClosed((c) => ({ ...c, ...Object.fromEntries(ids.map((id) => [id, true as const])) }))
    setDrafts(({ [entry.key]: _, ...rest }) => rest)
    setSelected(after && after.key !== entry.key ? after.key : null)
    setSaid(`Sending: ${entry.lead.title}.`)
    const sent: string[] = []
    let refusal = ""
    let unknownCount = 0
    for (const body of bodies) {
      const r = await send(body)
      if (r.ok) sent.push(body.id)
      else if (r.unknown) unknownCount++
      else if (!refusal) refusal = r.text
    }
    // any body cel never answered makes the entry unknown: it may have been recorded, so it is not said to be not sent
    if (sent.length < bodies.length) {
      const unknown = unknownCount > 0
      const rest = [refusal, unknown ? NO_ANSWER : ""].filter(Boolean).join("; ")
      const note = sent.length ? `${sent.length} of ${bodies.length} sent; the rest: ${rest}` : rest
      setClosed((c) => Object.fromEntries(Object.entries(c).filter(([id]) => sent.includes(id) || !ids.includes(id))) as Record<string, true>)
      setDrafts((all) => ({ ...all, [entry.key]: { ...draft, error: unknown ? note : `Not sent: ${note}` } }))
      setSelected(entry.key)
      setSaid(unknown ? NO_ANSWER : `Not sent: ${entry.lead.title}`)
    } else setSaid(`${verb}: ${entry.lead.title}`)
    feed.refresh()
  }

  const lines: string[] = []
  if (feed.error) lines.push(`The dashboard server did not answer (${feed.error}). Trying again.`)
  if (feed.data?.loading.length) lines.push(items ? `Reading decisions again; this is the list from ${clock(feed.data.at)}.` : "Still reading decisions.")
  if (feed.data?.unavailable.length && items) lines.push(`Decisions could not be read just now; this is the list from ${clock(feed.data.at)}.`)
  if (asked && items && !linked) lines.push(`Card ${asked} is not waiting on you any more: it was answered or closed.`)

  const notices = sets.notices
  const kinds = new Map<string, number>()
  for (const d of notices) kinds.set(noticeLabel(d.notice), (kinds.get(noticeLabel(d.notice)) ?? 0) + 1)
  const empty: Record<Tab, string> = {
    asks: "No asks are waiting on you.",
    todos: "No to-dos are waiting on you.",
    deferred: "Nothing is put off.",
    notices: "No routine notices.",
  }

  const listOf = (name: string, entries: Entry[]) => (
    <Listbox
      aria-labelledby={name}
      className="queue"
      value={current && entries.includes(current) ? current.key : null}
      onValueChange={(value) => {
        if (value) setSelected(value)
      }}
      onKeyDown={(event) => {
        if (event.key === " " && picking && picksTab && current && pickable(current)) {
          event.preventDefault()
          toggle(current)
          return
        }
        if (event.key !== "Enter") return
        const into = card.current
        const radio = into?.querySelector<HTMLElement>("[role=radio][aria-checked=true]") ?? into?.querySelector<HTMLElement>("[role=radio]")
        const target = radio ?? into?.querySelector<HTMLElement>("button:not([disabled])")
        if (target) {
          event.preventDefault()
          target.focus()
        }
      }}
    >
      {entries.map((e) => (
        <ListboxItem
          key={e.key}
          value={e.key}
          label={e.lead.title}
          onClick={(event) => {
            if (!picksTab || !(picking || event.shiftKey || event.ctrlKey || event.metaKey) || !pickable(e)) return
            event.preventDefault()
            setPicking(true)
            toggle(e)
          }}
        >
          {picking && picksTab && (
            <Checkbox checked={marked.has(e.key)} disabled={!pickable(e)} tabIndex={-1} aria-hidden="true">
              <CheckboxIndicator>✓</CheckboxIndicator>
            </Checkbox>
          )}
          <Boundary where="a card of the Inbox" id={e.lead.id} answer={e.lead} fallback={() => <RowBroken id={e.lead.id} />}>
            <EntryLine e={e} ws={ws} back={tab === "deferred"} />
          </Boundary>
          {marked.has(e.key) && <span className="vh">, selected</span>}
        </ListboxItem>
      ))}
    </Listbox>
  )

  const body = (t: (typeof TABS)[number]) => {
    if (!feed.data) return !feed.error && <p className="empty">Reading decisions.</p>
    if (!items)
      return (
        <p className="empty">
          {feed.data.loading.length ? "Reading decisions." : "Decisions could not be read, so what waits on you is unknown."}
        </p>
      )
    if (t.value === "notices" && !asked && where.query.get("notices") !== "show") return (
      <section className="card">
        <h2>Notices in Activity</h2>
        <p>{notices.length ? "Routine news does not need an answer." : empty.notices}</p>
        <div className="actions">
          <Link href={hrefFor("/activity", ws)}>Open Activity</Link>
          {!!notices.length && <Button onClick={() => change({ notices: "show" })}>Show notices here</Button>}
        </div>
      </section>
    )
    const entries = lists[t.value]
    return (
      <div className="inbox">
        <div className="queue-col">
          <h2 className="queue-head">
            <span id={`${t.value}-h`}>{t.heading}</span>
            <span className="n">{entries.length}</span>
          </h2>
          {t.value === "notices" && notices.length > 0 && (
            <p className="meta">
              {[...kinds]
                .sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]))
                .map(([k, n]) => `${n} ${k}`)
                .join(", ")}
              . They ask nothing of you: close each in one click.
            </p>
          )}
          {picking && picksTab && (
            <section className="picks" aria-label="Picked cards">
              <p>
                <b>{picks.length} selected</b>
              </p>
              <div className="actions">
                <Button
                  disabled={!picks.length}
                  onClick={() => void sendPicks("Put off until tomorrow", (e) => e.members.map((m) => ({ id: m.id, action: "defer", value: "tomorrow" })))}
                >
                  Put off until tomorrow
                </Button>
                <Button disabled={!dropOk} onClick={() => void sendPicks("Withdrawn", (e) => e.members.map((m) => ({ id: m.id, action: "drop", value: "not for me" })))}>
                  Not for me
                </Button>
                <Button
                  disabled={!recommendOk}
                  onClick={() =>
                    void sendPicks("Answered with the recommendation", (e) => {
                      const rec = recommendationOf(e)
                      return rec ? recommendedAnswers(e, rec).bodies : []
                    })
                  }
                >
                  Go with the recommendation
                </Button>
              </div>
              {reasons.map((r) => (
                <p key={r} className="meta">
                  {r}
                </p>
              ))}
            </section>
          )}
          {entries.length ? listOf(`${t.value}-h`, entries) : brokenLive.length && (t.value === "asks" || t.value === "todos") ? null : <p className="empty">{counts[t.value] ? "None of them matches these filters." : empty[t.value]}</p>}
        </div>
        {current && entries.includes(current) && (
          <Boundary key={current.key} where="the selected card" id={current.lead.id} answer={current.lead} fallback={() => <DetailBroken />}>
            <Card
              key={current.key}
              entry={current}
              ws={ws}
              draft={drafts[current.key] ?? {}}
              gone={false}
              position={`${index + 1} of ${entries.length}`}
              edit={edit(current.key)}
              next={() => move(1, true)}
              dismiss={() => undefined}
              apart={() => {
                const key = groupOf(current.lead)
                if (!key) return
                setApart((s) => new Set(s).add(key))
                // what was started on the group goes on with its first member:
                // words typed in its own-words box are not lost by the split
                setDrafts(({ [current.key]: started, ...rest }) =>
                  started ? { ...rest, [current.lead.id]: { ...started, error: undefined } } : rest,
                )
                setSelected(current.lead.id)
              }}
              answer={answer}
              cardRef={card}
            />
          </Boundary>
        )}
        {gone && tab !== "deferred" && (
          <Card
            key={`gone-${gone.key}`}
            entry={gone}
            ws={ws}
            draft={drafts[gone.key] ?? {}}
            gone
            position=""
            edit={edit(gone.key)}
            next={() => move(1, true)}
            dismiss={() => {
              setDrafts(({ [gone.key]: _, ...rest }) => rest)
              setSelected(null)
            }}
            apart={() => undefined}
            answer={answer}
            cardRef={card}
          />
        )}
      </div>
    )
  }

  return (
    <div className="screen decisions" ref={root}>
      <header className="screen-head">
        <h1 tabIndex={-1}>Inbox</h1>
        <PageHelp page="the Inbox">
          <p>
            An ask says what happened, the choice, what each option does, the recommendation, and what happens if you ignore it.
          </p>
          <p>
            R takes the recommendation, D puts it off, X says it is not for you, 1 to 9 pick an option, and the next card opens at once. j and k
            move.
          </p>
        </PageHelp>
        {items && (
          <p className="meta">
            {waiting} waiting on you{waiting > 0 && oldest !== undefined && ` · Oldest: ${age(oldest)}`}
          </p>
        )}
        <p>
          One at a time.
          {feed.data && ` Updated ${clock(feed.data.at)}.`}
        </p>
      </header>
      {group && (
        <p className="filter">
          Showing only the {GROUP_LABELS[group] ?? group}. <Link href={hrefFor("/inbox", ws)}>Show everything in the Inbox</Link>
        </p>
      )}
      <div className="toolbar runs-chips" role="toolbar" aria-label="Inbox filters">
        <ToggleGroup<Tab> aria-label="Inbox views" className="runs-chips" value={[tab]} onValueChange={([next]) => {
          if (next) change({ tab: next === "asks" ? "" : next })
        }}>
          {TABS.map((t) => (
            <Toggle key={t.value} value={t.value}>
              {t.label} {feed.data && items ? counts[t.value] : "?"}
            </Toggle>
          ))}
        </ToggleGroup>
        <Select
          items={[{ value: ALL, label: "Product: any" }, ...products.map((p) => ({ value: p, label: `Product: ${p}` }))]}
          value={product}
          onValueChange={(value) => change({ product: value === ALL ? "" : value ?? "" })}
        >
          <SelectTrigger aria-label="Product">
            <SelectValue />
          </SelectTrigger>
          <SelectContent>
            <SelectItem value={ALL}>All products</SelectItem>
            {products.map((p) => (
              <SelectItem key={p} value={p}>
                {p}
              </SelectItem>
            ))}
          </SelectContent>
        </Select>
        {[
          { label: "Sort", key: "sort", value: sort, items: [{ value: "priority", label: tab === "deferred" ? "Back soonest" : "Urgent first" }, { value: "oldest", label: "Oldest first" }, { value: "newest", label: "Newest first" }] },
          { label: "Age", key: "age", value: older, items: (["any", "7", "14"] as const).map((value) => ({ value, label: OLDER[value].label })) },
        ].map((menu) => (
          <Select key={menu.key} items={menu.items} value={menu.value} onValueChange={(v) => change({ [menu.key]: v === menu.items[0].value ? "" : v ?? "" })}>
            <SelectTrigger aria-label={menu.label}><SelectValue /></SelectTrigger>
            <SelectContent>
              {menu.items.map((item) => <SelectItem key={item.value} value={item.value}>{item.label}</SelectItem>)}
            </SelectContent>
          </Select>
        ))}
        {picksTab && (
          <Button
            onClick={() => {
              setPicking(!picking)
              setMarked(new Set())
            }}
          >
            {picking ? "Done selecting" : "Select several"}
          </Button>
        )}
      </div>
      <div role="status" className="notice">
        {lines.map((l) => (
          <p key={l}>{l}</p>
        ))}
        {said && <p>{said}</p>}
      </div>
      {brokenShown.map((d, n) => (
        <RowBroken key={n} id={hold(() => d.id, `card ${n + 1}`)} reachable />
      ))}
      {body(TABS.find((t) => t.value === tab)!)}
    </div>
  )
}
