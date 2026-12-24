import { AlertDialog, AlertDialogBackdrop, AlertDialogClose, AlertDialogContent, AlertDialogDescription, AlertDialogTitle } from "@ui-sdk/react/alert-dialog"
import { PageHelp } from "../pageHelp"
import { Button } from "@ui-sdk/react/button"
import { Checkbox, CheckboxIndicator } from "@ui-sdk/react/checkbox"
import { Dialog, DialogBackdrop, DialogClose, DialogContent, DialogDescription, DialogTitle } from "@ui-sdk/react/dialog"
import { Field, FieldDescription, FieldError, FieldLabel } from "@ui-sdk/react/field"
import { Input } from "@ui-sdk/react/input"
import { SegmentedControl, SegmentedControlIndicator, SegmentedControlItem } from "@ui-sdk/react/segmented-control"
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { Switch, SwitchThumb } from "@ui-sdk/react/switch"
import { Textarea } from "@ui-sdk/react/textarea"
import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react"
import { ago, dayTime, plural } from "../format"
import { NO_ANSWER, usePress } from "../press"
import { useListKeys } from "../listDetail"
import {
  KIND_WORD,
  KINDS,
  inKind,
  outcomeOf,
  sendChange,
  unknownOutcome,
  kindOf,
  loadSkill,
  loadedIn,
  scopeOptions,
  scopeWord,
  skillMdOf,
  tokensWord,
  unreadKey,
  unreadSet,
  useSkills,
  whyNotEdited,
  type Answer,
  type Audit,
  type KindChoice,
  type Outcome,
  type Place,
  type Skill,
  type SkillDetail,
  type SkillSet,
  type TrashRow,
  type Where,
} from "../skills"

// The rows a page shows (more on asking); search and the filters look at every skill. A
// skill is keyed by its folder path: two places can hold one name. 50 rows fill more than
// a screen and draw in a third of the time 200 did.
const PAGE = 50
const NONE: Skill[] = []
const NO_SETS: SkillSet[] = []
const NO_PLACES: Place[] = []

// The kind choice is kept in this browser, as Decisions keeps its view, so opening a
// skill, leaving the screen and coming back find it as it was left.
const KIND_KEY = "cel-app-skills-kind"
const CHOICES: KindChoice[] = ["installed", "all", ...KINDS]
const storedKind = (): KindChoice => {
  try {
    const saved = localStorage.getItem(KIND_KEY)
    return saved !== null && (CHOICES as string[]).includes(saved) ? (saved as KindChoice) : "installed"
  } catch {
    return "installed"
  }
}
const rememberKind = (choice: KindChoice) => {
  try {
    localStorage.setItem(KIND_KEY, choice)
  } catch {
    /* a browser that keeps nothing still works, it just forgets */
  }
}

// What a change sends through the page's press: its words while cel works, then cel's outcome (null when another change is still on its way).
type Act = (words: string, verb: string, body: object) => Promise<Outcome | null>

interface Notice {
  tone: "ok" | "bad"
  text: string
  restore?: string[]
}

interface Edit {
  text: string
  error: string | null
  saving: boolean
}

interface Opened {
  name: string
  path: string
}

interface Detail {
  path: string
  data: SkillDetail | null
  error: string | null
}

// When an agent last read a skill, in the row's words; a learned or workspace skill nobody was seen to read says so
const readWord = (s: Skill) => {
  if (s.last_read) {
    const a = ago(s.last_read)
    return a === "just now" ? "Read just now" : `Read ${a} ago`
  }
  return s.kind === "learned" || s.kind === "workspace" ? "Not read" : ""
}

const when = (iso: string | null | undefined) => (iso ? dayTime(iso) : "unknown")

// What a change did, in cel's words: what went, what was refused and why.
function movedWords(verb: "trash" | "scope", moved: string[], refused: string[], to?: string, unknown = false) {
  const went = moved.length
    ? verb === "trash"
      ? `Moved ${plural(moved.length, "skill")} to the trash: ${moved.join(", ")}.`
      : `Moved ${plural(moved.length, "skill")} to ${scopeWord(to ?? "")}.`
    : ""
  const not = refused.length ? `Not moved: ${refused.join("; ")}.` : ""
  return [went, not, unknown ? NO_ANSWER : ""].filter(Boolean).join(" ")
}

export function Skills() {
  const { feed, error, refresh, pushed } = useSkills()
  const [query, setQuery] = useState("")
  const [kind, setKind] = useState<KindChoice>(storedKind)
  const [where, setWhere] = useState<Where>("all")
  const [shown, setShown] = useState(PAGE)
  const [unreadOnly, setUnreadOnly] = useState(false)
  const [picked, setPicked] = useState<Set<string>>(() => new Set())
  const [opened, setOpened] = useState<Opened | null>(null)
  const [detail, setDetail] = useState<Detail | null>(null)
  const [reread, setReread] = useState(0)
  const [moveTo, setMoveTo] = useState<string | null>(null)
  const [bulkTo, setBulkTo] = useState<string | null>(null)
  const [askDelete, setAskDelete] = useState<Skill[] | null>(null)
  const [addOpen, setAddOpen] = useState(false)
  const [notice, setNotice] = useState<Notice | null>(null)
  const [busy, setBusy] = useState(false)
  const { pressing, press } = usePress()
  const working = busy || pressing !== null
  // One change through the press: its words show on the status line at once, and cel's answer comes back as an outcome. No answer at all is unknown,
  // so the page says so and reads the skills again.
  const change: Act = async (words, verb, body) => {
    const pressed = await press(words, () => sendChange(verb, body))
    if (pressed.kind === "busy") return null
    const out = pressed.kind === "answered" ? outcomeOf(pressed.sent) : unknownOutcome()
    if (out.unknown) {
      setReread((n) => n + 1)
      refresh()
    }
    return out
  }

  const skills = feed ? feed.skills : NONE
  const sets = feed ? feed.sets : NO_SETS
  const places = feed ? feed.workspaces : NO_PLACES
  const rows = useMemo(
    () =>
      skills
        .map((s) => ({ s, hay: `${s.name} ${s.description}`.toLowerCase() }))
        .sort((a, b) => (a.s.name < b.s.name ? -1 : a.s.name > b.s.name ? 1 : a.s.path < b.s.path ? -1 : a.s.path > b.s.path ? 1 : 0)),
    [skills],
  )
  const audit = feed?.audit ?? null
  const unread = useMemo(() => unreadSet(audit), [audit])
  const byPath = useMemo(() => new Map(skills.map((s) => [s.path, s])), [skills])
  const dupNames = useMemo(() => {
    const counts = new Map<string, number>()
    for (const s of skills) counts.set(s.name, (counts.get(s.name) ?? 0) + 1)
    return new Set([...counts].filter(([, n]) => n > 1).map(([name]) => name))
  }, [skills])
  const labelOf = (name: string, path: string) => (dupNames.has(name) ? `${name} at ${path}` : name)
  const { matched, learnedHits } = useMemo(() => {
    const words = query.trim().toLowerCase().split(/\s+/).filter(Boolean)
    const found: typeof rows = []
    let learned = 0
    for (const row of rows) {
      if (!loadedIn(row.s, where) || !words.every((w) => row.hay.includes(w))) continue
      if (unreadOnly && !unread.has(unreadKey(row.s.name, row.s.scope))) continue
      if (inKind(row.s, kind)) found.push(row)
      else if (kind === "installed") learned++
    }
    return { matched: found, learnedHits: learned }
  }, [rows, query, kind, where, unreadOnly, unread])
  const inChoice = useMemo(() => skills.filter((s) => inKind(s, kind)).length, [skills, kind])
  const noun = kind === "installed" ? "installed skill" : kind === "all" ? "skill" : `${KIND_WORD[kind].toLowerCase()} skill`
  const counted = matched.length === inChoice ? plural(inChoice, noun) : `${matched.length} of ${plural(inChoice, noun)}`
  const learnedNote =
    learnedHits === 0 ? "" : query.trim() ? ` · ${learnedHits.toLocaleString()} more in Learned` : ` · ${learnedHits.toLocaleString()} learned (Learned shows them)`
  const visible = matched.slice(0, shown)
  const root = useRef<HTMLDivElement>(null)
  useListKeys({
    root,
    values: visible.map((r) => r.s.path),
    value: opened?.path ?? null,
    select: (path) => {
      const row = visible.find((r) => r.s.path === path)
      if (row) open(row.s)
    },
  })
  // THE BAR ACTS ON WHAT IS SHOWN. A pick the kind, the search, Loaded by or the unread filter no longer shows is
  // dropped (the effect below), and until it is the bar does not count it or act on it.
  const shownPaths = useMemo(() => new Set(matched.map((r) => r.s.path)), [matched])
  useEffect(() => {
    setPicked((p) => {
      const keep = [...p].filter((path) => shownPaths.has(path))
      return keep.length === p.size ? p : new Set(keep)
    })
  }, [shownPaths])
  const chosenRows = [...picked]
    .filter((p) => shownPaths.has(p))
    .map((p) => byPath.get(p))
    .filter((s): s is Skill => !!s)
    .sort((a, b) => (a.path < b.path ? -1 : a.path > b.path ? 1 : 0))
  const allDeletable = chosenRows.length > 0 && chosenRows.every((s) => s.deletable)
  const allScopable = chosenRows.length > 0 && chosenRows.every((s) => s.scopable)
  const scopeItems = scopeOptions(places)
  const whereItems = [
    { value: "all", label: "Anywhere" },
    { value: "box", label: "Box-wide" },
    { value: "off", label: "Off" },
    ...places.map((p) => ({ value: `workspace:${p.name}`, label: `Workspace ${p.name}` })),
    ...places.flatMap((p) => p.products.map((n) => ({ value: `product:${p.name}/${n}`, label: `Product ${p.name}/${n}` }))),
  ]
  const openSkill = opened ? byPath.get(opened.path) ?? null : null

  // the open skill's text, at its own folder, read again after a change to it
  useEffect(() => {
    if (!opened) return
    const controller = new AbortController()
    const path = opened.path
    setDetail((d) => (d && d.path === path ? d : { path, data: null, error: null }))
    loadSkill(opened.name, path, controller.signal).then(
      (data) => setDetail({ path, data, error: null }),
      (err: unknown) => {
        if (controller.signal.aborted) return
        setDetail({ path, data: null, error: err instanceof Error ? err.message : String(err) })
      },
    )
    return () => controller.abort()
  }, [opened, reread, pushed])

  const open = useCallback((s: Skill) => {
    setOpened({ name: s.name, path: s.path })
    setMoveTo(null)
  }, [])
  const toggle = useCallback((path: string, on: boolean) => {
    setPicked((p) => {
      const next = new Set(p)
      if (on) next.add(path)
      else next.delete(path)
      return next
    })
  }, [])

  const savedEdit = (name: string) => {
    setNotice({ tone: "ok", text: `Saved ${name}. Agents pick this up at their next start.` })
    setReread((n) => n + 1)
    refresh()
  }

  // one rm call for the rows, each at its own folder: cel names each answer
  const runDelete = async (rowsToDelete: Skill[]) => {
    if (working) return
    setAskDelete(null)
    setBusy(true)
    const words = rowsToDelete.length === 1 ? `Moving ${rowsToDelete[0].name} to the trash.` : `Moving ${plural(rowsToDelete.length, "skill")} to the trash.`
    const out = await change(words, "rm", { rows: rowsToDelete.map((r) => ({ name: r.name, path: r.path })) })
    setBusy(false)
    if (!out) return
    const results = out.answer?.results
    if (!results) {
      setNotice({ tone: "bad", text: out.message || "cel did not answer" })
      refresh()
      return
    }
    const moved = rowsToDelete.filter((r) => results.some((x) => x.ok && x.path === r.path))
    const movedPaths = moved.map((r) => r.path)
    const refused = results.filter((x) => !x.ok).map((x) => `${labelOf(x.name ?? "a skill", x.path ?? "")} (${x.message || "refused"})`)
    setPicked((p) => new Set([...p].filter((path) => !movedPaths.includes(path))))
    if (opened && movedPaths.includes(opened.path)) setOpened(null)
    setNotice({
      tone: refused.length ? "bad" : "ok",
      text: [
        movedWords("trash", moved.map((r) => labelOf(r.name, r.path)), refused),
        moved.length ? "Agents pick this up at their next start." : "",
      ]
        .filter(Boolean)
        .join(" "),
      restore: moved.length ? moved.map((r) => r.name) : undefined,
    })
    refresh()
  }

  // restore is cel's by name: a trashed skill has no row, so no folder path
  const restore = async (names: string[]) => {
    if (working) return
    setBusy(true)
    const outs: { name: string; out: Outcome | null }[] = []
    for (const name of names) outs.push({ name, out: await change(`Restoring ${name} from the trash.`, "restore", { name }) })
    setBusy(false)
    const restored = outs.filter((o) => o.out?.ok).length
    const failed = outs.filter((o) => o.out && !o.out.ok && !o.out.unknown).map((o) => `${o.name} (${o.out?.message || "refused"})`)
    const unknown = outs.some((o) => o.out?.unknown)
    setNotice({
      tone: failed.length || unknown ? "bad" : "ok",
      text:
        failed.length || unknown
          ? [failed.length ? `Not restored: ${failed.join("; ")}.` : "", unknown ? NO_ANSWER : ""].filter(Boolean).join(" ")
          : `Restored ${plural(restored, "skill")} from the trash. Agents pick this up at their next start.`,
    })
    refresh()
  }

  const move = async (rowsToMove: Skill[], to: string) => {
    if (working) return
    setBusy(true)
    const outs: { row: Skill; out: Outcome | null }[] = []
    for (const row of rowsToMove) outs.push({ row, out: await change(`Moving ${row.name} to ${scopeWord(to)}.`, "scope", { name: row.name, path: row.path, scope: to }) })
    setBusy(false)
    const movedRows = outs.filter((o) => o.out?.ok).map((o) => o.row)
    const movedPaths = movedRows.map((r) => r.path)
    const refused = outs.filter((o) => o.out && !o.out.ok && !o.out.unknown).map((o) => `${labelOf(o.row.name, o.row.path)} (${o.out?.message || "refused"})`)
    const unknown = outs.some((o) => o.out?.unknown)
    // a move changes the folder, so the moved rows are deselected and their page closed; the new folder shows on the next read
    setPicked((p) => new Set([...p].filter((path) => !movedPaths.includes(path))))
    if (opened && movedPaths.includes(opened.path)) setOpened(null)
    setNotice({
      tone: refused.length || unknown ? "bad" : "ok",
      text: [
        movedWords("scope", movedRows.map((r) => labelOf(r.name, r.path)), refused, to, unknown),
        movedRows.length ? "Agents pick this up at their next start." : "",
      ]
        .filter(Boolean)
        .join(" "),
    })
    refresh()
  }

  const toggleSet = async (set: string, ws: string, on: boolean) => {
    const out = await change(`Turning ${set} ${on ? "on" : "off"} in ${ws}.`, on ? "set-on" : "set-off", { set, ws })
    if (!out) return
    setNotice({
      tone: out.ok ? "ok" : "bad",
      text: out.ok ? `${set} is ${on ? "on" : "off"} in ${ws}. Agents pick this up at their next start.` : out.message,
    })
    refresh()
  }

  // a skill left out of one workspace or one product (cel skills off|on): its agents pick it up at their next start
  const toggleOff = async (name: string, ws: string, product: string | null, on: boolean) => {
    const where = product ? `${ws}/${product}` : ws
    const out = await change(`Turning ${name} ${on ? "on" : "off"} in ${where}.`, on ? "on" : "off", product ? { name, ws, product } : { name, ws })
    if (!out) return
    setNotice({
      tone: out.ok ? "ok" : "bad",
      text: out.ok ? `${name} is ${on ? "on" : "off"} in ${where}. Agents pick this up at their next start.` : out.message,
    })
    refresh()
  }

  const addDone = (name: string, to: string, path: string) => {
    setAddOpen(false)
    setNotice({ tone: "ok", text: `Added ${name} to ${scopeWord(to)}. Agents pick this up at their next start.` })
    refresh()
    if (name && path) setOpened({ name, path })
  }

  const said: string[] = []
  if (pressing) said.push(pressing)
  if (!feed && !error) said.push("Reading the skills from cel.")
  if (error) said.push(`Couldn't reach the dashboard for the skills: ${error}. Shown as unknown, not as none.`)
  if (feed?.error) said.push(`cel could not list the skills: ${feed.error}.`)
  if (feed?.loading.length) said.push("Reading the skills from cel.")

  return (
    <div className="screen skills" ref={root}>
      <header className="screen-head">
        <h1 tabIndex={-1}>Skills</h1>
        <PageHelp page="Skills">
          <p>
            Every skill the agents on this box load, where each is on or off, and the sets you turn on per workspace. Agents pick a change up at their next start.
          </p>
        </PageHelp>
        <p>Every skill the agents on this box load.</p>
      </header>
      <div role="status" className="notice" hidden={said.length === 0}>
        {said.map((l) => (
          <p key={l}>{l}</p>
        ))}
      </div>
      <section className="sk-bar" aria-label="Find skills">
        <Field className="sk-search">
          <FieldLabel>Search skills</FieldLabel>
          <Input
            value={query}
            placeholder="Name or description words"
            onValueChange={(v) => {
              setQuery(v)
              setShown(PAGE)
            }}
          />
        </Field>
        <SegmentedControl
          className="sk-kinds"
          aria-label="Kind"
          value={kind}
          onValueChange={(v) => {
            const choice = (v ?? "installed") as KindChoice
            setKind(choice)
            rememberKind(choice)
            setShown(PAGE)
          }}
        >
          <SegmentedControlIndicator />
          <SegmentedControlItem value="installed">Installed</SegmentedControlItem>
          {KINDS.map((k) => (
            <SegmentedControlItem key={k} value={k}>
              {KIND_WORD[k]}
            </SegmentedControlItem>
          ))}
          <SegmentedControlItem value="all">All</SegmentedControlItem>
        </SegmentedControl>
        <Select
          items={whereItems}
          value={where}
          onValueChange={(v) => {
            if (!v) return
            setWhere(v as Where)
            setShown(PAGE)
          }}
        >
          <SelectLabel>Loaded by</SelectLabel>
          <SelectTrigger>
            <SelectValue />
          </SelectTrigger>
          <SelectContent>
            {whereItems.map((i) => (
              <SelectItem key={i.value} value={i.value}>
                {i.label}
              </SelectItem>
            ))}
          </SelectContent>
        </Select>
        {audit && audit.learned > 0 && (
          <label className="sk-unread">
            <Switch
              aria-label={`Not read in ${audit.days} days`}
              checked={unreadOnly}
              onCheckedChange={(v) => {
                setUnreadOnly(v === true)
                setShown(PAGE)
              }}
            >
              <SwitchThumb />
            </Switch>
            <span>
              Not read in {audit.days} days <span className="meta">({audit.count.toLocaleString()})</span>
            </span>
          </label>
        )}
        <Button onClick={() => setAddOpen(true)}>Add a skill</Button>
      </section>

      {audit && audit.cost && audit.learned > 0 && <LearnedCost audit={audit} />}

      {chosenRows.length > 0 && (
        <section className="sk-bulk" aria-label="Selected skills">
          <p>
            <strong>{plural(chosenRows.length, "skill")} selected</strong>
          </p>
          <Button
            focusableWhenDisabled
            aria-disabled={!allDeletable || working}
            onClick={() => allDeletable && !working && setAskDelete(chosenRows)}
          >
            Delete {chosenRows.length}
          </Button>
          <Select items={scopeItems} value={bulkTo} placeholder="Move to..." onValueChange={(v) => setBulkTo(v)}>
            <SelectLabel className="vh">Move the selected skills to</SelectLabel>
            <SelectTrigger>
              <SelectValue />
            </SelectTrigger>
            <SelectContent>
              {scopeItems.map((i) => (
                <SelectItem key={i.value} value={i.value}>
                  {i.label}
                </SelectItem>
              ))}
            </SelectContent>
          </Select>
          <Button
            focusableWhenDisabled
            aria-disabled={!bulkTo || !allScopable || working}
            onClick={() => bulkTo && allScopable && !working && void move(chosenRows, bulkTo)}
          >
            Move to...
          </Button>
          <Button onClick={() => setPicked(new Set())}>Clear selection</Button>
          {!allDeletable && (
            <p className="meta">Some of these can't be deleted here: {chosenRows.filter((s) => !s.deletable).map((s) => labelOf(s.name, s.path)).join(", ")}.</p>
          )}
          {!allScopable && (
            <p className="meta">Some of these can't be moved here: {chosenRows.filter((s) => !s.scopable).map((s) => labelOf(s.name, s.path)).join(", ")}.</p>
          )}
        </section>
      )}

      {notice && (
        <div role="status" className="sk-notice" data-tone={notice.tone}>
          <p>{notice.text}</p>
          {notice.restore && (
            <Button aria-disabled={working || undefined} onClick={() => void restore(notice.restore ?? [])}>
              Restore {notice.restore.length === 1 ? notice.restore[0] : `all ${notice.restore.length}`} from the trash
            </Button>
          )}
        </div>
      )}
      <div className="sk-grid">
        <section className="sk-list" aria-label="Skills list">
          <div className="sk-count">
            <p className="meta">
              {feed
                ? `${counted} · shown ${visible.length}${learnedNote}`
                : ""}
            </p>
            {visible.length > 0 && (
              <Button className="sk-all" onClick={() => setPicked((p) => new Set([...p, ...visible.map((r) => r.s.path)]))}>
                Select shown
              </Button>
            )}
          </div>
          {feed && !feed.loading.length && skills.length === 0 && !feed.error && <p className="empty">No skills on this box.</p>}
          {feed && skills.length > 0 && matched.length === 0 && learnedHits > 0 && (
            <p className="empty">No installed skill matches. Choose Learned to see the {plural(learnedHits, "learned skill")} that do.</p>
          )}
          {feed && skills.length > 0 && matched.length === 0 && learnedHits === 0 && <p className="empty">No skill matches. Clear the search or a filter.</p>}
          {visible.length > 0 && (
            <ul className="sk-rows" aria-label="Skills">
              {visible.map(({ s }) => (
                <SkillRow
                  key={s.path}
                  s={s}
                  label={labelOf(s.name, s.path)}
                  dup={dupNames.has(s.name)}
                  read={readWord(s)}
                  picked={picked.has(s.path)}
                  open={opened?.path === s.path}
                  onOpen={open}
                  onToggle={toggle}
                />
              ))}
            </ul>
          )}
          {matched.length > shown && (
            <Button onClick={() => setShown((n) => n + PAGE)}>
              Show {Math.min(PAGE, matched.length - shown)} more ({matched.length - shown} not shown)
            </Button>
          )}
        </section>

        <aside className="sk-detail" aria-label="Selected skill">
          {!openSkill && <p className="empty">Choose a skill to read its text, see where it is loaded, or change it.</p>}
          {openSkill && (
            <SkillPane
              key={openSkill.path}
              skill={openSkill}
              detail={detail && detail.path === openSkill.path ? detail : null}
              moveTo={moveTo ?? openSkill.scope}
              setMoveTo={setMoveTo}
              scopeItems={scopeItems}
              busy={working}
              act={change}
              onDelete={() => !working && setAskDelete([openSkill])}
              onMove={(to) => void move([openSkill], to)}
              onSaved={savedEdit}
              places={places}
              onSwitch={(name, ws, product, on) => void toggleOff(name, ws, product, on)}
            />
          )}
        </aside>
      </div>

      <section className="sk-sets" aria-labelledby="sk-sets-h">
        <h2 id="sk-sets-h">Sets</h2>
        <p className="meta">A set is a group of vendored skills, turned on per workspace. Changes take effect at each agent's next start.</p>
        {feed && !feed.loading.length && !feed.error && sets.length === 0 && <p className="empty">No sets on this box.</p>}
        {feed && !feed.loading.length && places.length === 0 && sets.length > 0 && <p className="empty">No workspaces to turn a set on in.</p>}
        {sets.map((s) => (
          <article key={s.set} className="sk-set" aria-label={`Set ${s.set}`}>
            <h3>{s.set}</h3>
            <p className="meta">{plural(s.skills.length, "skill")}</p>
            <ul className="sk-set-ws">
              {places.map((p) => {
                const on = s.workspaces_on.includes(p.name)
                return (
                  <li key={p.name}>
                    <Switch aria-label={`${s.set} in ${p.name}`} aria-disabled={working || undefined} checked={on} onCheckedChange={(v) => void toggleSet(s.set, p.name, v === true)}>
                      <SwitchThumb />
                    </Switch>
                    <span>{p.name}</span>
                    <span className="meta">{on ? "on" : "off"}</span>
                  </li>
                )
              })}
            </ul>
          </article>
        ))}
      </section>

      {audit && audit.trash.length > 0 && <TrashList rows={audit.trash} busy={working} onRestore={(name) => void restore([name])} />}

      <AlertDialog open={askDelete !== null} onOpenChange={(o) => !o && setAskDelete(null)}>
        <AlertDialogBackdrop />
        <AlertDialogContent>
          <div data-slot="stack">
            <AlertDialogTitle>
              {askDelete && askDelete.length === 1
                ? `Delete ${labelOf(askDelete[0].name, askDelete[0].path)}?`
                : `Delete ${plural(askDelete?.length ?? 0, "skill")}?`}
            </AlertDialogTitle>
            <AlertDialogDescription>
              Moves {askDelete?.map((r) => labelOf(r.name, r.path)).join(", ")} to the trash, where restore brings them back. Agents stop loading{" "}
              {askDelete && askDelete.length === 1 ? "it" : "them"} at their next start.
            </AlertDialogDescription>
          </div>
          <div data-slot="row">
            <AlertDialogClose>Cancel</AlertDialogClose>
            <AlertDialogClose data-variant="solid" value="confirm" onClick={() => askDelete && void runDelete(askDelete)}>
              Move to trash
            </AlertDialogClose>
          </div>
        </AlertDialogContent>
      </AlertDialog>

      <AddSkill open={addOpen} places={places} busy={working} act={change} onOpenChange={setAddOpen} onAdded={addDone} />
    </div>
  )
}

// One row of the list: the name whole on the first line, its kind and changed time at the right of that line, and the
// description clamped to two lines under it. Memoized, so a keystroke in the search redraws only the rows whose own state changed.
const SkillRow = memo(function SkillRow({
  s,
  label,
  dup,
  read,
  picked,
  open,
  onOpen,
  onToggle,
}: {
  s: Skill
  label: string
  dup: boolean
  read: string
  picked: boolean
  open: boolean
  onOpen: (s: Skill) => void
  onToggle: (path: string, on: boolean) => void
}) {
  return (
    <li className="sk-item" data-open={open || undefined}>
      <div className="sk-line">
        <span className="sk-check">
          <Checkbox aria-label={`Select ${label}`} checked={picked} onCheckedChange={(v) => onToggle(s.path, v === true)}>
            <CheckboxIndicator aria-hidden="true">✓</CheckboxIndicator>
          </Checkbox>
        </span>
        <Button className="sk-open" aria-current={open || undefined} onClick={() => onOpen(s)}>
          <span className="sk-name-text" title={s.name}>
            {s.name}
          </span>
        </Button>
        <span className="meta sk-meta" title={when(s.changed_at)}>
          {`${KIND_WORD[kindOf(s)]} · ${ago(s.changed_at) || "unknown"}${read ? ` · ${read}` : ""}${(s.off_in ?? []).length ? ` · Off in ${(s.off_in ?? []).length} ${(s.off_in ?? []).length === 1 ? "place" : "places"}` : ""}`}
        </span>
      </div>
      <p className="sk-clamp" title={s.description}>
        {s.description}
      </p>
      {dup && <span className="meta sk-path">{s.path}</span>}
    </li>
  )
})

// What the learned list costs each agent, and what a clear-out would save: the measurement on this box,
// worked out from each skill's name and description at about four characters a token.
function LearnedCost({ audit }: { audit: Audit }) {
  const cost = audit.cost
  if (!cost) return null
  const saved = cost.agent.now - cost.agent.after
  const since = audit.reads?.since ? when(audit.reads.since) : null
  return (
    <section className="sk-cost" aria-label="What the learned list costs">
      <p>
        <strong>
          Every agent carries the learned skills in its prompt: {tokensWord(cost.agent.now)} ({plural(audit.learned, "skill")}).
        </strong>{" "}
        {audit.count > 0
          ? `${plural(audit.count, "skill")} not read in ${audit.days} days. Clearing them out would save ${tokensWord(saved)} an agent and leave ${tokensWord(cost.agent.after)}.`
          : `Every one was read in the last ${audit.days} days, so a clear-out would save nothing.`}
      </p>
      <p className="meta">
        An estimate from each skill's name and description at {cost.per_token_chars} characters a token, for the busiest agent (the box's skills and its workspace's).
        {since ? ` Reads are counted from the agents' logs since ${since}${audit.reads?.covered_days != null && audit.reads.covered_days < audit.days ? ", which is less than the window: some of these may only look unread" : ""}.` : " No reads have been counted yet."}
        {audit.card
          ? audit.card.state === "open"
            ? ` The monthly card in your Inbox asks about ${plural(audit.card.count, "skill")}; nothing moves until you answer it.`
            : audit.card.state === "moved"
              ? ` Last card: ${plural(audit.card.moved ?? 0, "skill")} moved to the trash on your answer.`
              : audit.card.state === "kept"
                ? " Last card: you kept them."
                : audit.card.state === "answered"
                  ? ` You answered "${audit.card.answer ?? "the card"}"${audit.card.answered_at ? ` on ${when(audit.card.answered_at)}` : ""}. The move has not happened yet${audit.card.reason ? `: ${audit.card.reason}` : "; the next hourly check will try it"}.`
                  : ""
          : " Once a month a card in your Inbox asks about these; nothing moves until you answer it."}
      </p>
    </section>
  )
}

// What went to the trash and is still restorable; one an agent read since is marked, for one click back.
function TrashList({ rows, busy, onRestore }: { rows: TrashRow[]; busy: boolean; onRestore: (name: string) => void }) {
  const sorted = [...rows].sort((a, b) => Number(b.read_since) - Number(a.read_since) || (a.name < b.name ? -1 : 1))
  return (
    <section className="sk-trash" aria-labelledby="sk-trash-h">
      <h2 id="sk-trash-h">In the trash</h2>
      <p className="meta">Kept for 30 days, then gone. Restore puts a skill back where it was.</p>
      <ul>
        {sorted.map((t) => (
          <li key={`${t.name}-${t.deleted_at}`} data-read={t.read_since || undefined}>
            <span className="sk-trash-name">{t.name}</span>
            <span className="meta">
              {t.scope ? `${scopeWord(t.scope)} · ` : ""}moved {ago(t.deleted_at) || "earlier"}
              {ago(t.deleted_at) && ago(t.deleted_at) !== "just now" ? " ago" : ""}
            </span>
            {t.read_since && <span className="sk-tag">Read again since</span>}
            <Button aria-disabled={busy || undefined} aria-label={`Restore ${t.name}`} onClick={() => !busy && onRestore(t.name)}>
              Restore
            </Button>
          </li>
        ))}
      </ul>
    </section>
  )
}

// A switch for each place a skill can be left out of, as cel reaches it (lib/skills.sh _skills_switch): a workspace's own
// skill reaches its workspace and that workspace's products, a product's own skill reaches that product alone, and a box,
// plane, vendored or set skill reaches every place. Each switch shows its effective state: off when its own list or its
// workspace's list holds the skill, and it says so when the workspace is the one holding it.
function OffSwitches({ skill, places, onSwitch, busy }: { skill: Skill; places: Place[]; onSwitch: PaneProps["onSwitch"]; busy: boolean }) {
  if (!skill.offable) return null
  const offIn = new Set(skill.off_in ?? [])
  const owner = skill.scope.startsWith("workspace:") ? skill.scope.slice("workspace:".length) : null
  const ownerProduct = skill.scope.startsWith("product:") ? skill.scope.slice("product:".length) : null
  const rows = places.flatMap((p) => {
    if (ownerProduct !== null) return p.products.filter((n) => `${p.name}/${n}` === ownerProduct).map((n) => ({ ws: p.name, product: n as string | null }))
    if (owner !== null && owner !== p.name) return []
    return [{ ws: p.name, product: null as string | null }, ...p.products.map((n) => ({ ws: p.name, product: n as string | null }))]
  })
  if (rows.length === 0) return null
  const label = (r: { ws: string; product: string | null }) => (r.product ? `${r.ws}/${r.product}` : r.ws)
  return (
    <section className="sk-off" aria-labelledby="sk-off-h">
      <h3 id="sk-off-h">Switched off</h3>
      <p className="meta">Off in a workspace or a product, its agents leave the skill out at their next start. The skill stays where it is.</p>
      {(skill.off_not_honoured_by ?? []).length > 0 && (
        <p className="meta">
          When off, it is still loaded by {(skill.off_not_honoured_by ?? []).join(", ").replace(/, ([^,]*)$/, " and $1")} agents, where the switch is not proven or absent.
        </p>
      )}
      <ul className="sk-set-ws">
        {rows.map((r) => {
          const own = r.product ? `product:${r.ws}/${r.product}` : `workspace:${r.ws}`
          const throughWs = r.product !== null && offIn.has(`workspace:${r.ws}`)
          const on = !offIn.has(own) && !throughWs
          return (
            <li key={label(r)}>
              <Switch aria-label={`${skill.name} in ${label(r)}`} aria-disabled={busy || undefined} checked={on} onCheckedChange={(v) => onSwitch(skill.name, r.ws, r.product, v === true)}>
                <SwitchThumb />
              </Switch>
              <span>{label(r)}</span>
              <span className="meta">{on ? "on" : throughWs ? `off through ${r.ws}` : "off"}</span>
            </li>
          )
        })}
      </ul>
    </section>
  )
}

interface PaneProps {
  act: Act
  skill: Skill
  detail: Detail | null
  moveTo: string
  setMoveTo: (to: string) => void
  scopeItems: { value: string; label: string }[]
  busy: boolean
  onDelete: () => void
  onMove: (to: string) => void
  onSaved: (name: string) => void
  places: Place[]
  onSwitch: (name: string, ws: string, product: string | null, on: boolean) => void
}

function SkillPane({ skill, detail, moveTo, setMoveTo, scopeItems, busy, act, onDelete, onMove, onSaved, places, onSwitch }: PaneProps) {
  const [editing, setEditing] = useState<Edit | null>(null)
  const data = detail?.data ?? null
  const save = async () => {
    if (!editing || !data || busy) return
    setEditing({ ...editing, saving: true, error: null })
    const out = await act(`Saving ${data.name}.`, "edit", { name: data.name, path: skill.path, text: editing.text })
    if (!out) setEditing((e) => (e ? { ...e, saving: false } : e))
    else if (out.ok) {
      setEditing(null)
      onSaved(data.name)
    } else setEditing((e) => (e ? { ...e, saving: false, error: out.message } : e))
  }
  const why = whyNotEdited(skill)
  return (
    <section className="sk-pane" aria-labelledby="sk-pane-h">
      <header>
        <h2 id="sk-pane-h">{skill.name}</h2>
        <p>{skill.description}</p>
      </header>
      <dl className="kv">
        <dt>Kind</dt>
        <dd>{KIND_WORD[kindOf(skill)]}</dd>
        <dt>Loaded by</dt>
        <dd>{skill.loaded_by.length ? skill.loaded_by.join(", ") : "nobody"}</dd>
        {skill.offable && (
          <>
            <dt>Off in</dt>
            <dd>{(skill.off_in ?? []).length ? (skill.off_in ?? []).map((scope) => scope.replace(/^(workspace|product):/, "")).join(", ") : "nowhere"}</dd>
          </>
        )}
        <dt>Where it is</dt>
        <dd>{scopeWord(skill.scope)}</dd>
        {skill.set && (
          <>
            <dt>Set</dt>
            <dd>{skill.set}</dd>
          </>
        )}
        <dt>Changed</dt>
        <dd>{when(skill.changed_at)}</dd>
        {(skill.last_read || skill.kind === "learned" || skill.kind === "workspace") && (
          <>
            <dt>Last read</dt>
            <dd>{skill.last_read ? when(skill.last_read) : "Not seen read by any agent"}</dd>
          </>
        )}
        <dt>Folder</dt>
        <dd>
          <code>{skill.path}</code>
        </dd>
        {skill.learned && (
          <>
            <dt>Made</dt>
            <dd>{when(skill.learned.created)}</dd>
            <dt>Projects</dt>
            <dd>{skill.learned.projects.length ? skill.learned.projects.join(", ") : "none recorded"}</dd>
          </>
        )}
      </dl>
      {why && <p className="meta">{why}</p>}
      <OffSwitches skill={skill} places={places} onSwitch={onSwitch} busy={busy} />
      {detail?.error && (
        <p role="alert" className="sk-error">
          Couldn't read {skill.name}: {detail.error}
        </p>
      )}
      {!data && !detail?.error && <p className="meta">Reading {skill.name}…</p>}
      {data && !editing && (
        <>
          <pre className="sk-text" aria-label="SKILL.md text" tabIndex={0}>
            {data.text}
          </pre>
          {data.files.length > 0 && (
            <section aria-label="Other files in its folder">
              <h3>Other files in its folder</h3>
              <ul className="sk-files">
                {data.files.map((f) => (
                  <li key={f.path}>
                    <code>{f.path}</code> <span className="meta">{f.bytes} bytes</span>
                  </li>
                ))}
              </ul>
            </section>
          )}
          <div className="sk-row">
            {skill.editable && (
              <Button aria-disabled={busy || undefined} onClick={() => !busy && setEditing({ text: data.text, error: null, saving: false })}>
                Edit
              </Button>
            )}
            {skill.deletable && (
              <Button aria-disabled={busy || undefined} onClick={() => !busy && onDelete()}>
                Delete
              </Button>
            )}
          </div>
        </>
      )}
      {data && editing && (
        <form
          className="sk-edit"
          onSubmit={(e) => {
            e.preventDefault()
            void save()
          }}
        >
          <Field invalid={editing.error !== null}>
            <FieldLabel>SKILL.md text</FieldLabel>
            <Textarea
              rows={22}
              spellCheck={false}
              value={editing.text}
              onValueChange={(text) => setEditing((e) => (e ? { ...e, text, error: null } : e))}
            />
            {editing.error !== null && <FieldError>{editing.error}</FieldError>}
          </Field>
          <div className="sk-row">
            <Button type="submit" focusableWhenDisabled aria-disabled={editing.saving || busy}>
              Save
            </Button>
            <Button onClick={() => setEditing(null)}>Cancel</Button>
          </div>
        </form>
      )}
      {skill.scopable && (
        <div className="sk-move">
          <Field>
            <FieldLabel>Where it is loaded</FieldLabel>
            <FieldDescription>Moving it changes which agents load it. It is one copy, moved.</FieldDescription>
            <Select items={scopeItems} value={moveTo} onValueChange={(v) => v && setMoveTo(v)}>
              <SelectTrigger>
                <SelectValue />
              </SelectTrigger>
              <SelectContent>
                {scopeItems.map((i) => (
                  <SelectItem key={i.value} value={i.value}>
                    {i.label}
                  </SelectItem>
                ))}
              </SelectContent>
            </Select>
          </Field>
          <Button focusableWhenDisabled aria-disabled={moveTo === skill.scope || busy} onClick={() => moveTo !== skill.scope && !busy && onMove(moveTo)}>
            Move to...
          </Button>
        </div>
      )}
    </section>
  )
}

interface AddProps {
  open: boolean
  busy: boolean
  act: Act
  places: Place[]
  onOpenChange: (open: boolean) => void
  onAdded: (name: string, to: string, path: string) => void
}

// Add a skill: pasted (its name, description and body, written as SKILL.md) or
// from a GitHub link, which is previewed by cel's check before it is saved.
function AddSkill({ open, places, busy, act, onOpenChange, onAdded }: AddProps) {
  const [how, setHow] = useState<"paste" | "url">("paste")
  const [to, setTo] = useState("box")
  const [name, setName] = useState("")
  const [description, setDescription] = useState("")
  const [body, setBody] = useState("")
  const [url, setUrl] = useState("")
  const [preview, setPreview] = useState<Answer | null>(null)
  const [checking, setChecking] = useState(false)
  const [saving, setSaving] = useState(false)
  const [error, setError] = useState<string | null>(null)

  const pasted = name.trim() !== "" && description.trim() !== "" && body.trim() !== ""
  const canSave = how === "paste" ? pasted : preview !== null
  const scopeItems = scopeOptions(places)

  const check = async () => {
    setChecking(true)
    setError(null)
    const out = await act("Checking the link.", "add-check", { url: url.trim() })
    setChecking(false)
    if (!out) return
    if (out.ok && out.answer) setPreview(out.answer)
    else {
      setPreview(null)
      setError(out.message)
    }
  }
  const save = async () => {
    setSaving(true)
    setError(null)
    const out =
      how === "paste"
        ? await act(`Adding ${name.trim()} to ${scopeWord(to)}.`, "add", { text: skillMdOf(name.trim(), description.trim(), body), scope: to })
        : await act(`Adding the skill from the link to ${scopeWord(to)}.`, "add", { url: url.trim(), scope: to })
    setSaving(false)
    if (!out) return
    if (out.ok) onAdded(out.answer?.name ?? (how === "paste" ? name.trim() : preview?.name ?? ""), to, out.answer?.path ?? "")
    else setError(out.message)
  }

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogBackdrop />
      <DialogContent className="sk-dialog">
        <DialogTitle>Add a skill</DialogTitle>
        <DialogDescription>Paste it, or fetch it from a GitHub link. It is written where you choose, and agents pick it up at their next start.</DialogDescription>
        <SegmentedControl aria-label="How to add" value={how} onValueChange={(v) => setHow(v === "url" ? "url" : "paste")}>
          <SegmentedControlIndicator />
          <SegmentedControlItem value="paste">Paste</SegmentedControlItem>
          <SegmentedControlItem value="url">From a URL</SegmentedControlItem>
        </SegmentedControl>
        <Field>
          <FieldLabel>Where it lives</FieldLabel>
          <Select items={scopeItems} value={to} onValueChange={(v) => v && setTo(v)}>
            <SelectTrigger>
              <SelectValue />
            </SelectTrigger>
            <SelectContent>
              {scopeItems.map((i) => (
                <SelectItem key={i.value} value={i.value}>
                  {i.label}
                </SelectItem>
              ))}
            </SelectContent>
          </Select>
        </Field>
        {how === "paste" ? (
          <>
            <Field>
              <FieldLabel>Name</FieldLabel>
              <FieldDescription>Lowercase letters, digits and hyphens. It is also the folder name.</FieldDescription>
              <Input value={name} onValueChange={setName} />
            </Field>
            <Field>
              <FieldLabel>Description</FieldLabel>
              <Input value={description} onValueChange={setDescription} />
            </Field>
            <Field>
              <FieldLabel>Body</FieldLabel>
              <Textarea rows={8} spellCheck={false} value={body} onValueChange={setBody} />
            </Field>
            {pasted && (
              <section aria-label="What will be written">
                <h3>What will be written</h3>
                <pre className="sk-text">{skillMdOf(name.trim(), description.trim(), body)}</pre>
              </section>
            )}
          </>
        ) : (
          <>
            <Field>
              <FieldLabel>GitHub link</FieldLabel>
              <FieldDescription>A link to a SKILL.md, or to its folder.</FieldDescription>
              <Input
                value={url}
                placeholder="https://github.com/…/SKILL.md"
                onValueChange={(v) => {
                  setUrl(v)
                  setPreview(null)
                }}
              />
            </Field>
            <Button focusableWhenDisabled aria-disabled={url.trim() === "" || checking || busy} onClick={() => url.trim() !== "" && !checking && !busy && void check()}>
              {checking ? "Checking the link…" : "Check the link"}
            </Button>
            {preview && (
              <section aria-label="Preview from cel">
                <h3>{preview.name}</h3>
                <p className="meta">{preview.description}</p>
                <pre className="sk-text">{preview.text}</pre>
              </section>
            )}
          </>
        )}
        {error && (
          <p role="alert" className="sk-error">
            {error}
          </p>
        )}
        <div className="sk-row">
          <Button focusableWhenDisabled aria-disabled={!canSave || saving || busy} onClick={() => canSave && !saving && !busy && void save()}>
            {saving ? "Adding…" : "Add skill"}
          </Button>
          <DialogClose>Cancel</DialogClose>
        </div>
      </DialogContent>
    </Dialog>
  )
}
