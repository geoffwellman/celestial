import { AlertDialog, AlertDialogBackdrop, AlertDialogClose, AlertDialogContent, AlertDialogDescription, AlertDialogTitle } from "@ui-sdk/react/alert-dialog"
import { Button } from "@ui-sdk/react/button"
import { Checkbox, CheckboxIndicator } from "@ui-sdk/react/checkbox"
import { Dialog, DialogBackdrop, DialogClose, DialogContent, DialogDescription, DialogTitle } from "@ui-sdk/react/dialog"
import { Field, FieldDescription, FieldError, FieldLabel } from "@ui-sdk/react/field"
import { Input } from "@ui-sdk/react/input"
import { SegmentedControl, SegmentedControlIndicator, SegmentedControlItem } from "@ui-sdk/react/segmented-control"
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { Switch, SwitchThumb } from "@ui-sdk/react/switch"
import { Textarea } from "@ui-sdk/react/textarea"
import { memo, useCallback, useEffect, useMemo, useState } from "react"
import { ago, plural } from "../format"
import {
  KIND_WORD,
  KINDS,
  change,
  changeEach,
  kindOf,
  loadSkill,
  loadedIn,
  scopeOptions,
  scopeWord,
  skillMdOf,
  useSkills,
  whyNotEdited,
  type Answer,
  type Kind,
  type Place,
  type Result,
  type Skill,
  type SkillDetail,
  type SkillSet,
  type Where,
} from "../skills"

// The rows a page shows; search and the filters look at every skill.
const PAGE = 200
const NONE: Skill[] = []
const NO_SETS: SkillSet[] = []
const NO_PLACES: Place[] = []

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

const when = (iso: string | null | undefined) => (iso ? new Date(iso).toLocaleString([], { dateStyle: "medium", timeStyle: "short" }) : "unknown")

// What a change did, in cel's words: what went, what was refused and why.
function movedWords(verb: "trash" | "scope", moved: string[], refused: Result[], to?: string) {
  const went = moved.length
    ? verb === "trash"
      ? `Moved ${plural(moved.length, "skill")} to the trash: ${moved.join(", ")}.`
      : `Moved ${plural(moved.length, "skill")} to ${scopeWord(to ?? "")}.`
    : ""
  const not = refused.length ? `Not moved: ${refused.map((r) => `${r.name ?? "a skill"} (${r.message || "refused"})`).join("; ")}.` : ""
  return [went, not].filter(Boolean).join(" ")
}

export function Skills() {
  const { feed, error, refresh } = useSkills()
  const [query, setQuery] = useState("")
  const [kind, setKind] = useState<"all" | Kind>("all")
  const [where, setWhere] = useState<Where>("all")
  const [shown, setShown] = useState(PAGE)
  const [picked, setPicked] = useState<Set<string>>(() => new Set())
  const [openName, setOpenName] = useState<string | null>(null)
  const [detail, setDetail] = useState<{ name: string; data: SkillDetail | null; error: string | null } | null>(null)
  const [reread, setReread] = useState(0)
  const [moveTo, setMoveTo] = useState<string | null>(null)
  const [bulkTo, setBulkTo] = useState<string | null>(null)
  const [askDelete, setAskDelete] = useState<string[] | null>(null)
  const [addOpen, setAddOpen] = useState(false)
  const [notice, setNotice] = useState<Notice | null>(null)
  const [busy, setBusy] = useState(false)

  const skills = feed ? feed.skills : NONE
  const sets = feed ? feed.sets : NO_SETS
  const places = feed ? feed.workspaces : NO_PLACES
  const rows = useMemo(
    () =>
      skills
        .map((s) => ({ s, hay: `${s.name} ${s.description}`.toLowerCase() }))
        .sort((a, b) => (a.s.name < b.s.name ? -1 : a.s.name > b.s.name ? 1 : 0)),
    [skills],
  )
  const byNameMap = useMemo(() => new Map(skills.map((s) => [s.name, s])), [skills])
  const matched = useMemo(() => {
    const words = query.trim().toLowerCase().split(/\s+/).filter(Boolean)
    return rows.filter(({ s, hay }) => (kind === "all" || kindOf(s) === kind) && loadedIn(s, where) && words.every((w) => hay.includes(w)))
  }, [rows, query, kind, where])
  const visible = matched.slice(0, shown)
  const chosen = [...picked].filter((n) => byNameMap.has(n)).sort()
  const chosenRows = chosen.map((n) => byNameMap.get(n)).filter((s): s is Skill => !!s)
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
  const openSkill = openName ? byNameMap.get(openName) ?? null : null

  // the open skill's text, read again after a change to it
  useEffect(() => {
    if (!openName) return
    const controller = new AbortController()
    setDetail((d) => (d && d.name === openName ? d : { name: openName, data: null, error: null }))
    loadSkill(openName, controller.signal).then(
      (data) => setDetail({ name: openName, data, error: null }),
      (err: unknown) => {
        if (controller.signal.aborted) return
        setDetail({ name: openName, data: null, error: err instanceof Error ? err.message : String(err) })
      },
    )
    return () => controller.abort()
  }, [openName, reread])

  const open = useCallback((name: string) => {
    setOpenName(name)
    setMoveTo(null)
  }, [])
  const toggle = useCallback((name: string, on: boolean) => {
    setPicked((p) => {
      const next = new Set(p)
      if (on) next.add(name)
      else next.delete(name)
      return next
    })
  }, [])

  const savedEdit = (name: string) => {
    setNotice({ tone: "ok", text: `Saved ${name}. Agents pick this up at their next start.` })
    setReread((n) => n + 1)
    refresh()
  }

  const runDelete = async (names: string[]) => {
    setAskDelete(null)
    setBusy(true)
    const out = await change("rm", { names })
    setBusy(false)
    const results = out.answer?.results
    if (!results) {
      setNotice({ tone: "bad", text: out.message || "cel did not answer" })
      refresh()
      return
    }
    const moved = results.filter((r) => r.ok && r.name).map((r) => r.name as string)
    const refused = results.filter((r) => !r.ok)
    setPicked((p) => new Set([...p].filter((n) => !moved.includes(n))))
    if (openName && moved.includes(openName)) setOpenName(null)
    setNotice({
      tone: refused.length ? "bad" : "ok",
      text: [movedWords("trash", moved, refused), moved.length ? "Agents pick this up at their next start." : ""].filter(Boolean).join(" "),
      restore: moved.length ? moved : undefined,
    })
    refresh()
  }

  const restore = async (names: string[]) => {
    setBusy(true)
    const results = await changeEach("restore", names, (name) => ({ name }))
    setBusy(false)
    const failed = results.filter((r) => !r.ok)
    setNotice({
      tone: failed.length ? "bad" : "ok",
      text: failed.length
        ? `Not restored: ${failed.map((r) => `${r.name ?? "a skill"} (${r.message || "refused"})`).join("; ")}.`
        : `Restored ${plural(names.length, "skill")} from the trash. Agents pick this up at their next start.`,
    })
    refresh()
  }

  const move = async (names: string[], to: string) => {
    setBusy(true)
    const results = await changeEach("scope", names, (name) => ({ name, scope: to }))
    setBusy(false)
    const ok = results.filter((r) => r.ok).map((r) => r.name as string)
    const refused = results.filter((r) => !r.ok)
    if (openName && ok.includes(openName)) setReread((n) => n + 1)
    setNotice({
      tone: refused.length ? "bad" : "ok",
      text: [movedWords("scope", ok, refused, to), ok.length ? "Agents pick this up at their next start." : ""].filter(Boolean).join(" "),
    })
    refresh()
  }

  const toggleSet = async (set: string, ws: string, on: boolean) => {
    const out = await change(on ? "set-on" : "set-off", { set, ws })
    setNotice({
      tone: out.ok ? "ok" : "bad",
      text: out.ok ? `${set} is ${on ? "on" : "off"} in ${ws}. Agents pick this up at their next start.` : out.message,
    })
    refresh()
  }

  const addDone = (name: string, to: string) => {
    setAddOpen(false)
    setNotice({ tone: "ok", text: `Added ${name} to ${scopeWord(to)}. Agents pick this up at their next start.` })
    refresh()
    if (name) open(name)
  }

  const said: string[] = []
  if (!feed && !error) said.push("Reading the skills from cel.")
  if (error) said.push(`Couldn't reach the dashboard for the skills: ${error}. Shown as unknown, not as none.`)
  if (feed?.error) said.push(`cel could not list the skills: ${feed.error}.`)
  if (feed?.loading.length) said.push("Reading the skills from cel.")

  return (
    <div className="screen skills">
      <header className="screen-head">
        <h1 tabIndex={-1}>Skills</h1>
        <p>
          Every skill the agents on this box load, where each is on or off, and the sets you turn on per workspace. Agents pick a change up at their next start.
        </p>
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
          aria-label="Kind"
          value={kind}
          onValueChange={(v) => {
            setKind(v === "all" || v === null ? "all" : (v as Kind))
            setShown(PAGE)
          }}
        >
          <SegmentedControlIndicator />
          <SegmentedControlItem value="all">All</SegmentedControlItem>
          {KINDS.map((k) => (
            <SegmentedControlItem key={k} value={k}>
              {KIND_WORD[k]}
            </SegmentedControlItem>
          ))}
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
        <Button onClick={() => setAddOpen(true)}>Add a skill</Button>
      </section>

      {chosen.length > 0 && (
        <section className="sk-bulk" aria-label="Selected skills">
          <p>
            <strong>{plural(chosen.length, "skill")} selected</strong>
          </p>
          <Button
            focusableWhenDisabled
            aria-disabled={!allDeletable || busy}
            onClick={() => allDeletable && !busy && setAskDelete(chosen)}
          >
            Delete {chosen.length}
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
            aria-disabled={!bulkTo || !allScopable || busy}
            onClick={() => bulkTo && allScopable && !busy && void move(chosen, bulkTo)}
          >
            Move to...
          </Button>
          <Button onClick={() => setPicked(new Set())}>Clear selection</Button>
          {!allDeletable && <p className="meta">Some of these can't be deleted here: {chosenRows.filter((s) => !s.deletable).map((s) => s.name).join(", ")}.</p>}
          {!allScopable && <p className="meta">Some of these can't be moved here: {chosenRows.filter((s) => !s.scopable).map((s) => s.name).join(", ")}.</p>}
        </section>
      )}

      {notice && (
        <div role="status" className="sk-notice" data-tone={notice.tone}>
          <p>{notice.text}</p>
          {notice.restore && (
            <Button disabled={busy} onClick={() => void restore(notice.restore ?? [])}>
              Restore {notice.restore.length === 1 ? notice.restore[0] : `all ${notice.restore.length}`} from the trash
            </Button>
          )}
        </div>
      )}

      <div className="sk-grid">
        <section className="sk-list" aria-label="Skills list">
          <p className="meta">
            {feed
              ? `${matched.length === skills.length ? plural(skills.length, "skill") : `${matched.length} of ${plural(skills.length, "skill")}`} · shown ${visible.length}`
              : ""}
          </p>
          {feed && skills.length === 0 && !feed.error && <p className="empty">No skills on this box.</p>}
          {feed && skills.length > 0 && matched.length === 0 && <p className="empty">No skill matches. Clear the search or a filter.</p>}
          {visible.length > 0 && (
            <table aria-label="Skills">
              <thead>
                <tr>
                  <th scope="col">
                    <Button className="sk-all" onClick={() => setPicked((p) => new Set([...p, ...visible.map((r) => r.s.name)]))}>
                      Select shown
                    </Button>
                  </th>
                  <th scope="col">Skill</th>
                  <th scope="col">Description</th>
                  <th scope="col">Kind</th>
                  <th scope="col">Loaded by</th>
                  <th scope="col">Changed</th>
                </tr>
              </thead>
              <tbody>
                {visible.map(({ s }) => (
                  <SkillRow key={s.name} s={s} picked={picked.has(s.name)} open={openName === s.name} onOpen={open} onToggle={toggle} />
                ))}
              </tbody>
            </table>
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
            <SkillPane key={openSkill.name}
              skill={openSkill}
              detail={detail && detail.name === openSkill.name ? detail : null}
              onSaved={savedEdit}
              moveTo={moveTo ?? openSkill.scope}
              setMoveTo={setMoveTo}
              scopeItems={scopeItems}
              busy={busy}
              onDelete={() => setAskDelete([openSkill.name])}
              onMove={(to) => void move([openSkill.name], to)}
            />
          )}
        </aside>
      </div>

      <section className="sk-sets" aria-labelledby="sk-sets-h">
        <h2 id="sk-sets-h">Sets</h2>
        <p className="meta">A set is a group of vendored skills, turned on per workspace. Changes take effect at each agent's next start.</p>
        {feed && sets.length === 0 && <p className="empty">No sets on this box.</p>}
        {feed && places.length === 0 && sets.length > 0 && <p className="empty">No workspaces to turn a set on in.</p>}
        {sets.map((s) => (
          <article key={s.set} className="sk-set" aria-label={`Set ${s.set}`}>
            <h3>{s.set}</h3>
            <p className="meta">{plural(s.skills.length, "skill")}</p>
            <ul className="sk-set-ws">
              {places.map((p) => {
                const on = s.workspaces_on.includes(p.name)
                return (
                  <li key={p.name}>
                    <Switch aria-label={`${s.set} in ${p.name}`} checked={on} onCheckedChange={(v) => void toggleSet(s.set, p.name, v === true)}>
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

      <AlertDialog open={askDelete !== null} onOpenChange={(o) => !o && setAskDelete(null)}>
        <AlertDialogBackdrop />
        <AlertDialogContent>
          <div data-slot="stack">
            <AlertDialogTitle>{askDelete && askDelete.length === 1 ? `Delete ${askDelete[0]}?` : `Delete ${plural(askDelete?.length ?? 0, "skill")}?`}</AlertDialogTitle>
            <AlertDialogDescription>
              Moves {askDelete?.join(", ")} to the trash, where restore brings them back. Agents stop loading {askDelete && askDelete.length === 1 ? "it" : "them"} at their next start.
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

      <AddSkill open={addOpen} places={places} onOpenChange={setAddOpen} onAdded={addDone} />
    </div>
  )
}

// One row of the list. Memoized, so a keystroke in the search redraws only the rows whose own state changed.
const SkillRow = memo(function SkillRow({
  s,
  picked,
  open,
  onOpen,
  onToggle,
}: {
  s: Skill
  picked: boolean
  open: boolean
  onOpen: (name: string) => void
  onToggle: (name: string, on: boolean) => void
}) {
  return (
    <tr data-open={open || undefined}>
      <td>
        <Checkbox aria-label={`Select ${s.name}`} checked={picked} onCheckedChange={(v) => onToggle(s.name, v === true)}>
          <CheckboxIndicator aria-hidden="true">✓</CheckboxIndicator>
        </Checkbox>
      </td>
      <th scope="row">
        <Button className="sk-open" aria-current={open || undefined} onClick={() => onOpen(s.name)}>
          {s.name}
        </Button>
      </th>
      <td>{s.description}</td>
      <td>{KIND_WORD[kindOf(s)]}</td>
      <td>{s.loaded_by.length ? s.loaded_by.join(", ") : scopeWord(s.scope)}</td>
      <td title={when(s.changed_at)}>{ago(s.changed_at) || "unknown"}</td>
    </tr>
  )
})

interface PaneProps {
  skill: Skill
  detail: { name: string; data: SkillDetail | null; error: string | null } | null
  onSaved: (name: string) => void
  moveTo: string
  setMoveTo: (to: string) => void
  scopeItems: { value: string; label: string }[]
  busy: boolean
  onDelete: () => void
  onMove: (to: string) => void
}

function SkillPane({ skill, detail, moveTo, setMoveTo, scopeItems, busy, onDelete, onMove, onSaved }: PaneProps) {
  const [editing, setEditing] = useState<Edit | null>(null)
  const data = detail?.data ?? null
  const save = async () => {
    if (!editing || !data) return
    setEditing({ ...editing, saving: true, error: null })
    const out = await change("edit", { name: data.name, text: editing.text })
    if (out.ok) {
      setEditing(null)
      onSaved(data.name)
    } else {
      setEditing((e) => (e ? { ...e, saving: false, error: out.message } : e))
    }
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
        <dt>File</dt>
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
            {skill.editable && <Button onClick={() => setEditing({ text: data.text, error: null, saving: false })}>Edit</Button>}
            {skill.deletable && (
              <Button disabled={busy} onClick={onDelete}>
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
            <Button type="submit" focusableWhenDisabled aria-disabled={editing.saving}>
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
  places: Place[]
  onOpenChange: (open: boolean) => void
  onAdded: (name: string, to: string) => void
}

// Add a skill: pasted (its name, description and body, written as SKILL.md) or
// from a GitHub link, which is previewed by cel's check before it is saved.
function AddSkill({ open, places, onOpenChange, onAdded }: AddProps) {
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
    const out = await change("add-check", { url: url.trim() })
    setChecking(false)
    if (out.ok && out.answer) setPreview(out.answer)
    else {
      setPreview(null)
      setError(out.message)
    }
  }
  const save = async () => {
    setSaving(true)
    setError(null)
    const out = how === "paste"
      ? await change("add", { text: skillMdOf(name.trim(), description.trim(), body), scope: to })
      : await change("add", { url: url.trim(), scope: to })
    setSaving(false)
    if (out.ok) onAdded(out.answer?.name ?? (how === "paste" ? name.trim() : preview?.name ?? ""), to)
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
            <Button focusableWhenDisabled aria-disabled={url.trim() === "" || checking} onClick={() => url.trim() !== "" && !checking && void check()}>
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
          <Button focusableWhenDisabled aria-disabled={!canSave || saving} onClick={() => canSave && !saving && void save()}>
            {saving ? "Adding…" : "Add skill"}
          </Button>
          <DialogClose>Cancel</DialogClose>
        </div>
      </DialogContent>
    </Dialog>
  )
}
