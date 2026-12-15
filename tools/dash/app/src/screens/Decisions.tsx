import { Button } from "@ui-sdk/react/button"
import { Field, FieldDescription, FieldLabel } from "@ui-sdk/react/field"
import { Listbox, ListboxItem } from "@ui-sdk/react/listbox"
import { Radio, RadioGroup, RadioIndicator } from "@ui-sdk/react/radio"
import {
  SegmentedControl,
  SegmentedControlIndicator,
  SegmentedControlItem,
} from "@ui-sdk/react/segmented-control"
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { Textarea } from "@ui-sdk/react/textarea"
import { Fragment, useEffect, useRef, useState, type ReactNode } from "react"
import { useListKeys } from "../listDetail"
import {
  GROUPINGS,
  choiceOf,
  columnsOf,
  effectOf,
  entriesOf,
  groupAnswer,
  groupOf,
  happenedOf,
  noticeLabel,
  send,
  urgencyOf,
  useDecisions,
  type Answer,
  type TodoOutcome,
  type Decision,
  type Entry,
} from "../decisions"
import { age, clock, plural } from "../format"
import { useLocation } from "../router"

type Filter = "all" | "blocking" | "wait"
type View = "list" | "board"

// What a person has started on one card, kept by the card's key so a feed
// refresh, a re-ask or a look at another card never loses it.
// cel must confirm an answer within this, or the card comes back as it was and says so
const UNDO_AFTER_MS = 3000
interface Draft {
  // the option picked, with the label it had then: a re-ask that moves or
  // drops it makes the pick stale, and a stale pick sends nothing
  choice?: { n: number; label: string } | null
  words?: string
  open?: boolean
  error?: string
}
const working = (d: Draft | undefined) => !!d && (!!d.open || !!d.words || !!d.error)

const VIEW_KEY = "cel-app-decisions-view"
// the classic board's key, so both pages remember one grouping
const BY_KEY = "cel-ny-board"
const stored = (key: string) => {
  try {
    return localStorage.getItem(key)
  } catch {
    return null
  }
}
const store = (key: string, value: string) => {
  try {
    localStorage.setItem(key, value)
  } catch {
    /* a browser that keeps nothing still works, it just forgets */
  }
}

const URL_RE = /https?:\/\/[^\s<>"']+/g
function Linked({ text }: { text: string }) {
  const parts: ReactNode[] = []
  let at = 0
  for (const m of text.matchAll(URL_RE)) {
    const url = m[0].replace(/[.,;:)]+$/, "")
    parts.push(text.slice(at, m.index), (
      <a key={m.index} href={url} target="_blank" rel="noreferrer">
        {url}
      </a>
    ))
    at = m.index + url.length
  }
  parts.push(text.slice(at))
  return <>{parts}</>
}

const route = (d: Decision) =>
  d.route && d.route.people.length ? `${d.route.role}${d.route.product ? ` for ${d.route.product}` : ""} (${d.route.people.join(", ")})` : ""

function Meta({ d, ws, extra }: { d: Decision; ws: string; extra?: string }) {
  return <>{[ws === "all" ? d.workspace : "", d.asker ?? "", age(d.age_secs), extra ?? ""].filter(Boolean).join(" · ")}</>
}

function Dot({ d }: { d: Decision }) {
  return <span className="dot" data-urgency={d.routine ? "routine" : urgencyOf(d)} aria-hidden="true" />
}

function EntryLine({ e, ws }: { e: Entry; ws: string }) {
  const d = e.lead
  return (
    <>
      <Dot d={d} />
      <span className="line">
        <span className="title">{d.title}</span>
        <span className="meta">
          <Meta d={d} ws={ws} extra={e.members.length > 1 ? `${e.members.length} grouped` : d.routine ? noticeLabel(d.notice) : d.todo ? "to-do" : ""} />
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
  const why = [
    missing ? `${missing} of ${of} asks ${missing === 1 ? "has" : "have"} no option "${choice?.label}"` : "",
    unsure.length - missing ? `${unsure.length - missing} of ${of} ${unsure.length - missing === 1 ? "has" : "have"} it more than once` : "",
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
      {media.length > 0 && (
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
            <h3>What to do</h3>
            <p className="question">{d.action || d.title}</p>
            {d.link && (
              <p>
                <Linked text={d.link} />
              </p>
            )}
          </div>
          {draft.error && (
            <p className="error" role="alert">
              Not sent: {draft.error}
            </p>
          )}
          <div className="actions">
            <Button
              className="primary"
              disabled={blocked}
              data-agent-confirm={`Records that you made it a task of yours; ${d.asker ?? "the asker"} is told`}
              onClick={() => todo("task", "Made a task")}
            >
              Make a task
            </Button>
            <Button disabled={blocked && !draft.open} aria-expanded={!!draft.open} onClick={() => edit({ ...draft, open: !draft.open })}>
              Not for me
            </Button>
            <Button disabled={blocked} data-agent-confirm={`Records it as done; ${d.asker ?? "the asker"} is told`} onClick={() => todo("done", "Done")}>
              Already done
            </Button>
          </div>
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
        {draft.error && (
          <p className="error" role="alert">
            Not sent: {draft.error}
          </p>
        )}
        <div className="actions">
          <Button type="submit" className="primary" disabled={blocked || !choice || unsure.length > 0} data-agent-confirm={confirm}>
            Choose this
          </Button>
          <Button disabled={blocked && !draft.open} aria-expanded={!!draft.open} onClick={() => edit({ ...draft, open: !draft.open })}>
            In my own words
          </Button>
          <Button disabled={blocked} data-agent-confirm={`Withdraws this question as already done; ${d.asker ?? "the asker"} is told`} onClick={() => drop("already done")}>
            Already done
          </Button>
          <Button disabled={blocked} data-agent-confirm={`Withdraws this question as no longer needed; ${d.asker ?? "the asker"} is told`} onClick={() => drop("no longer needed")}>
            No longer needed
          </Button>
        </div>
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

const FILTERS: Record<Filter, (e: Entry) => boolean> = {
  all: () => true,
  blocking: (e) => urgencyOf(e.lead) !== "wait",
  wait: (e) => urgencyOf(e.lead) === "wait",
}

export function Decisions({ ws }: { ws: string }) {
  const feed = useDecisions(ws)
  const [filter, setFilter] = useState<Filter>("all")
  const [view, setView] = useState<View>(() => (stored(VIEW_KEY) === "board" ? "board" : "list"))
  const [by, setBy] = useState(() => {
    const v = stored(BY_KEY)
    return v && Object.hasOwn(GROUPINGS, v) ? v : "urgency"
  })
  const [showRoutine, setShowRoutine] = useState(false)
  const [selected, setSelected] = useState<string | null>(null)
  const [drafts, setDrafts] = useState<Record<string, Draft>>({})
  // closed from this page: gone at once, never "closed elsewhere"
  const [closed, setClosed] = useState<Record<string, true>>({})
  const [apart, setApart] = useState<ReadonlySet<string>>(new Set())
  const [said, setSaid] = useState("")
  const known = useRef(new Map<string, Entry>())
  const card = useRef<HTMLElement>(null)
  const root = useRef<HTMLDivElement>(null)

  const items = feed.data?.items ?? null
  const live = (items ?? []).filter((d) => !closed[d.id])
  const waiting = entriesOf(live.filter((d) => !d.routine), apart)
  const routine = entriesOf(live.filter((d) => d.routine), apart)
  const shown = waiting.filter(FILTERS[filter])
  const visible = showRoutine ? [...shown, ...routine] : shown
  const liveKeys = new Set([...waiting, ...routine].map((e) => e.key))
  const kept = selected && !liveKeys.has(selected) ? known.current.get(selected) : undefined
  const gone = kept && working(drafts[kept.key]) && !kept.members.every((m) => closed[m.id]) ? kept : undefined
  const current = gone ?? visible.find((e) => e.key === selected) ?? visible[0]
  const index = current ? visible.indexOf(current) : -1

  useEffect(() => {
    for (const e of [...waiting, ...routine]) known.current.set(e.key, e)
  })

  // a link to one card (a run's banner): that card, once the feed has it
  const asked = useLocation().query.get("card")
  const opened = useRef<string | null>(null)
  const linked = asked ? [...waiting, ...routine].find((e) => e.members.some((m) => m.id === asked)) : undefined
  useEffect(() => {
    if (!asked || opened.current === asked || !items) return
    opened.current = asked
    if (linked) {
      setSelected(linked.key)
      if (linked.lead.routine) setShowRoutine(true)
    }
  }, [asked, items, linked])

  const move = (delta: number, wrap: boolean) => {
    if (!visible.length) return
    const from = index < 0 ? (delta > 0 ? -1 : visible.length) : index
    let to = from + delta
    if (wrap) to = (to + visible.length) % visible.length
    to = Math.min(visible.length - 1, Math.max(0, to))
    setSelected(visible[to].key)
  }

  useListKeys({ root, values: view === "list" ? visible.map((e) => e.key) : [], value: current?.key ?? null, select: setSelected })

  const edit = (key: string) => (next: Draft) => {
    setSelected(key)
    setDrafts((all) => ({ ...all, [key]: next }))
  }

  // The card moves on at once and the answer is sent behind it: cel takes seconds on a busy box. cel
  // must confirm within UNDO_AFTER_MS, or the card comes back as it was and says so; the list is read
  // again, which shows whether cel took it. One the server refuses comes back, selected, with cel's
  // words typed on it; what was sent stays closed.
  const answer = async (entry: Entry, bodies: Answer[], verb: string) => {
    const after = visible[index + 1] ?? visible[index - 1]
    const draft = drafts[entry.key]
    const ids = bodies.map((b) => b.id)
    setClosed((c) => ({ ...c, ...Object.fromEntries(ids.map((id) => [id, true as const])) }))
    setDrafts(({ [entry.key]: _, ...rest }) => rest)
    setSelected(after && after.key !== entry.key ? after.key : null)
    setSaid(`${verb}: ${entry.lead.title}`)
    let undone = false
    const timer = window.setTimeout(() => {
      undone = true
      setClosed((c) => Object.fromEntries(Object.entries(c).filter(([id]) => !ids.includes(id))) as Record<string, true>)
      setDrafts((all) => ({ ...all, [entry.key]: draft }))
      setSelected(entry.key)
      setSaid(`Not confirmed: ${entry.lead.title}. cel did not answer within ${UNDO_AFTER_MS / 1000} seconds, so the card is back; the list is read again.`)
      feed.refresh()
    }, UNDO_AFTER_MS)
    const sent: string[] = []
    let failed = ""
    for (const body of bodies) {
      const r = await send(body)
      if (r.ok) sent.push(body.id)
      else if (!failed) failed = r.text
    }
    window.clearTimeout(timer)
    if (undone) {
      // cel answered after the card came back: its refusal is said on the card, its answer in the line
      if (failed) setDrafts((all) => ({ ...all, [entry.key]: { ...draft, error: failed } }))
      else setSaid(`Answered after all: ${entry.lead.title}`)
      feed.refresh()
      return
    }
    if (failed) {
      const note = sent.length ? `${sent.length} of ${bodies.length} sent; the rest: ${failed}` : failed
      setClosed((c) => Object.fromEntries(Object.entries(c).filter(([id]) => sent.includes(id) || !ids.includes(id))) as Record<string, true>)
      setDrafts((all) => ({ ...all, [entry.key]: { ...draft, error: note } }))
      setSelected(entry.key)
      setSaid(`Not sent: ${entry.lead.title}`)
    }
    feed.refresh()
  }

  const lines: string[] = []
  if (feed.error) lines.push(`The dashboard server did not answer (${feed.error}). Trying again.`)
  if (feed.data?.loading.length) lines.push(items ? `Reading decisions again; this is the list from ${clock(feed.data.at)}.` : "Still reading decisions.")
  if (feed.data?.unavailable.length && items) lines.push(`Decisions could not be read just now; this is the list from ${clock(feed.data.at)}.`)
  if (asked && items && !linked) lines.push(`Card ${asked} is not waiting on you any more: it was answered or closed.`)

  const notices = routine.flatMap((e) => e.members)
  const kinds = new Map<string, number>()
  for (const d of notices) kinds.set(noticeLabel(d.notice), (kinds.get(noticeLabel(d.notice)) ?? 0) + 1)

  const listOf = (name: string, entries: Entry[]) => (
    <Listbox
      aria-labelledby={name}
      className="queue"
      value={current && entries.includes(current) ? current.key : null}
      onValueChange={(value) => {
        if (value) setSelected(value)
      }}
      onKeyDown={(event) => {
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
        <ListboxItem key={e.key} value={e.key} label={e.lead.title}>
          <EntryLine e={e} ws={ws} />
        </ListboxItem>
      ))}
    </Listbox>
  )

  const body = () => {
    if (!feed.data) return !feed.error && <p className="empty">Reading decisions.</p>
    if (!items)
      return (
        <p className="empty">
          {feed.data.loading.length ? "Reading decisions." : "Decisions could not be read, so what waits on you is unknown."}
        </p>
      )
    if (!waiting.length && !routine.length && !gone) return <p className="empty">Nothing is waiting on you.</p>
    if (view === "board") {
      return (
        <div className="board">
          {columnsOf(visible, by).map((col) => (
            <section key={col.key} className="column" aria-label={`${col.title} column`}>
              <h3>
                {col.title}
                <span className="n">{col.entries.length}</span>
              </h3>
              {col.entries.map((e) => (
                <article key={e.key} className="bcard">
                  <EntryLine e={e} ws={ws} />
                  <Button
                    onClick={() => {
                      setSelected(e.key)
                      setView("list")
                      store(VIEW_KEY, "list")
                    }}
                  >
                    Answer <span className="vh">{e.lead.title}</span>
                  </Button>
                </article>
              ))}
            </section>
          ))}
        </div>
      )
    }
    return (
      <div className="inbox">
        <div className="queue-col">
          <h2 className="queue-head">
            <span id="waiting-h">Waiting on you</span>
            <span className="n">{shown.length}</span>
          </h2>
          {shown.length ? listOf("waiting-h", shown) : <p className="empty">{waiting.length ? "None of them matches this filter." : "Nothing is waiting on you."}</p>}
          <div className="routine">
            {notices.length ? (
              <>
                {!showRoutine && (
                  <p className="meta">
                    {plural(notices.length, "routine notice")} hidden:{" "}
                    {[...kinds]
                      .sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]))
                      .map(([k, n]) => `${n} ${k}`)
                      .join(", ")}
                  </p>
                )}
                <Button aria-expanded={showRoutine} onClick={() => setShowRoutine(!showRoutine)}>
                  {showRoutine ? "Hide" : "Show"} routine notices ({notices.length})
                </Button>
                {showRoutine && (
                  <>
                    <h3 id="routine-h">Routine notices</h3>
                    {listOf("routine-h", routine)}
                  </>
                )}
              </>
            ) : (
              <p className="meta">No routine notices</p>
            )}
          </div>
        </div>
        {current && (
          <Card
            key={current.key}
            entry={current}
            ws={ws}
            draft={drafts[current.key] ?? {}}
            gone={current === gone}
            position={current === gone ? "" : current.lead.routine ? "routine notice" : `${index + 1} of ${shown.length}`}
            edit={edit(current.key)}
            next={() => move(1, true)}
            dismiss={() => {
              setDrafts(({ [current.key]: _, ...rest }) => rest)
              setSelected(null)
            }}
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
        )}
      </div>
    )
  }

  return (
    <div className="screen decisions" ref={root}>
      <header className="screen-head">
        <h1 tabIndex={-1}>Decisions</h1>
        <p>
          One at a time. Each card says what happened, the choice, what each option does, the recommendation, and what happens if you
          ignore it; a to-do says what only you can do, to make a task of, pass back as not for you, or mark done. j and k move, Enter
          chooses.
          {feed.data && ` Updated ${clock(feed.data.at)}.`}
        </p>
      </header>
      <div className="toolbar">
        <SegmentedControl aria-label="Show decisions" value={filter} onValueChange={(v) => setFilter((v as Filter) ?? "all")}>
          <SegmentedControlIndicator />
          <SegmentedControlItem value="all">All</SegmentedControlItem>
          <SegmentedControlItem value="blocking">Blocking work</SegmentedControlItem>
          <SegmentedControlItem value="wait">Can wait</SegmentedControlItem>
        </SegmentedControl>
        <SegmentedControl
          aria-label="View"
          value={view}
          onValueChange={(v) => {
            const next = v === "board" ? "board" : "list"
            setView(next)
            store(VIEW_KEY, next)
          }}
        >
          <SegmentedControlIndicator />
          <SegmentedControlItem value="list">List</SegmentedControlItem>
          <SegmentedControlItem value="board">Board</SegmentedControlItem>
        </SegmentedControl>
        {view === "board" && (
          <Select
            items={Object.entries(GROUPINGS).map(([value, g]) => ({ value, label: g.label }))}
            value={by}
            onValueChange={(value) => {
              if (!value) return
              setBy(value)
              store(BY_KEY, value)
            }}
          >
            <SelectLabel>Group by</SelectLabel>
            <SelectTrigger>
              <SelectValue />
            </SelectTrigger>
            <SelectContent>
              {Object.entries(GROUPINGS).map(([value, g]) => (
                <SelectItem key={value} value={value}>
                  {g.label}
                </SelectItem>
              ))}
            </SelectContent>
          </Select>
        )}
      </div>
      <div role="status" className="notice">
        {lines.map((l) => (
          <p key={l}>{l}</p>
        ))}
        {said && <p>{said}</p>}
      </div>
      {body()}
    </div>
  )
}
