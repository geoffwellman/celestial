import { Button } from "@ui-sdk/react/button"
import { useEffect, useState } from "react"
import { PageHelp } from "../pageHelp"
import { NO_ANSWER, usePress } from "../press"
import { Link, hrefFor } from "../router"
import { cellKey, outcomeOf, sendSubagent, unknownOutcome, useSubagents, type Outcome, type SubagentsFeed, type WorkspaceModels } from "../subagents"

// the model a list shows for one cell key: a workspace's override or the box default, "" when unset
function shownIn(feed: SubagentsFeed, key: string): string {
  const [place, cls] = key.split("\u0000")
  return place ? (feed.workspaces.find((w) => w.name === place)?.overrides[cls] ?? "") : (feed.default[cls] ?? "")
}
// a workspace's pool pays once pools apply; a set pool that does not apply yet is said so
function poolWording(w: WorkspaceModels): string {
  if (w.pool) return `pool ${w.pool}`
  if (w.pool_set) return `pool ${w.pool_set} (set, not applied)`
  return "no pool"
}
// Subagent models: a subagent is a helper an agent starts mid-task. Each task class names a model, as a box
// default and a workspace's own override. A subagent bills its parent's pool, so a model must be one that pool
// serves; cel checks that before it writes anything.
export function Subagents({ ws }: { ws: string }) {
  const { feed, error, refresh } = useSubagents()
  const [drafts, setDrafts] = useState<Record<string, string>>({})
  const [notes, setNotes] = useState<Record<string, Outcome>>({})
  const [awaiting, setAwaiting] = useState<Record<string, string>>({})
  const [said, setSaid] = useState("")
  const [busy, setBusy] = useState(false)
  const { pressing, press } = usePress()
  const working = busy || pressing !== null
  const dirty = Object.keys(drafts)
  // a saved model stays on its cell until a list shows it: a list that still answers the old model does not clear it
  useEffect(() => {
    if (!feed) return
    setAwaiting((a) => Object.fromEntries(Object.entries(a).filter(([key, model]) => shownIn(feed, key) !== model)))
  }, [feed])

  const edit = (key: string, value: string | null) => {
    setSaid("")
    setAwaiting((a) => {
      const { [key]: _gone, ...rest } = a
      return rest
    })
    setNotes((n) => {
      const { [key]: _gone, ...rest } = n
      return rest
    })
    setDrafts((d) => {
      if (value === null) {
        const { [key]: _gone, ...rest } = d
        return rest
      }
      return { ...d, [key]: value }
    })
  }
  // Check or Save for each changed cell in turn: its own words show while cel answers it, and cel's answer (or none) is kept per cell.
  const run = async (verb: "check" | "save") => {
    if (working) return
    setBusy(true)
    setSaid("")
    const next: Record<string, Outcome> = {}
    const left: Record<string, string> = {}
    const landed: Record<string, string> = {}
    for (const key of dirty) {
      const [place, cls] = key.split("\u0000")
      const label = feed?.classes.find((c) => c.id === cls)?.label ?? cls
      const pressed = await press(`${verb === "check" ? "Checking" : "Saving"} the model for ${label} ${place ? `in ${place}` : "as the box default"}.`, () =>
        sendSubagent(verb, cls, drafts[key].trim(), place || null),
      )
      const out = pressed.kind === "answered" ? outcomeOf(pressed.sent) : unknownOutcome()
      next[key] = out
      if (verb === "check" || !out.ok) left[key] = drafts[key]
      if (verb === "save" && out.ok) landed[key] = drafts[key].trim()
    }
    setNotes(next)
    const unknown = Object.values(next).some((o) => o.unknown)
    if (verb === "save") {
      setDrafts(left)
      setAwaiting((a) => ({ ...a, ...landed }))
      const saved = dirty.length - Object.keys(left).length
      setSaid(unknown ? NO_ANSWER : saved ? `Saved through cel: ${saved} ${saved === 1 ? "model" : "models"}. They take effect at each agent's next launch.${Object.keys(left).length ? " The rest were refused and are still unsaved." : ""}` : "Nothing was saved.")
      refresh()
    } else {
      const bad = Object.values(next).filter((o) => !o.ok).length
      setSaid(unknown ? NO_ANSWER : bad ? `cel refused ${bad} of ${dirty.length}.` : "cel checked: valid.")
      if (unknown) refresh()
    }
    setBusy(false)
  }

  return (
    <div className="subagents">
      <div className="screen-head">
        <h1 tabIndex={-1}>Subagent models</h1>
        <PageHelp page="Subagent models">
          A subagent is a helper an agent starts mid-task. Cheap work, like searching code or writing a commit message, can run on a cheaper model, and hard work, like planning, on a stronger one. Each task class
          names one model for the whole box, and a workspace can use its own. A subagent is billed to the same pool as the agent that started it, so a model has to be one that pool serves. Pi agents'
          subagents use their parent's model.
        </PageHelp>
        <p>Which model each kind of subagent work runs on, and which pool pays for it.</p>
      </div>
      {!feed ? (
        <p className="meta" role="status">
          {error ? `Could not read the subagent models: ${error}` : "Reading the subagent models from cel…"}
        </p>
      ) : (
        <>
          {feed.error && (
            <p role="alert" className="sa-bad">
              cel could not list the subagent models: {feed.error}
            </p>
          )}
          <div className="table-scroll">
            <table aria-label="Subagent models">
              <thead>
                <tr>
                  <th scope="col">Task class</th>
                  <th scope="col">Box default</th>
                  {feed.workspaces.map((w) => (
                    <th scope="col" key={w.name}>
                      {w.name} <span className="sa-pool">{poolWording(w)}</span>
                    </th>
                  ))}
                </tr>
              </thead>
              <tbody>
                {feed.classes.map((c) => (
                  <tr key={c.id}>
                    <th scope="row">
                      {c.label}
                      <span className="sa-help">{c.help}</span>
                    </th>
                    <td>
                      <Cell cls={c} place={null} shown={feed.default[c.id] ?? ""} own placeholder="not set" draft={drafts[cellKey(c.id, null)] ?? awaiting[cellKey(c.id, null)]} note={notes[cellKey(c.id, null)]} onEdit={edit} />
                    </td>
                    {feed.workspaces.map((w) => (
                      <td key={w.name}>
                        <Cell
                          cls={c}
                          place={w.name}
                          shown={w.overrides[c.id] ?? ""}
                          own={c.id in w.overrides}
                          placeholder={w.models[c.id] ? `follows default: ${w.models[c.id]}` : "not set"}
                          draft={drafts[cellKey(c.id, w.name)] ?? awaiting[cellKey(c.id, w.name)]}
                          note={notes[cellKey(c.id, w.name)]}
                          onEdit={edit}
                        />
                      </td>
                    ))}
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
          <p className="meta">
            Pools are set on <Link href={hrefFor("/accounts", ws)}>Accounts</Link>. A workspace column left empty follows the box default.
          </p>
          {feed.spend && (
            <p className="meta" aria-label="Spend per task class">
              {feed.spend.message}
            </p>
          )}
        </>
      )}
      {(dirty.length > 0 || said) && (
        <div className="sa-savebar" role="region" aria-label="Save changes">
          <span className="sa-saymsg">
            {dirty.length > 0 && <span>Unsaved changes: {dirty.length}. cel checks each model against its pool before anything is written. </span>}
            <span role="status">{pressing ?? said}</span>
          </span>
          <Button disabled={dirty.length === 0} aria-disabled={working || undefined} onClick={() => !working && void run("check")}>
            Check
          </Button>
          <Button disabled={dirty.length === 0} aria-disabled={working || undefined} onClick={() => !working && void run("save")}>
            Save
          </Button>
          <Button
            disabled={dirty.length === 0}
            aria-disabled={working || undefined}
            onClick={() => {
              if (working) return
              setDrafts({})
              setNotes({})
              setSaid("")
            }}
          >
            Discard
          </Button>
        </div>
      )}
    </div>
  )
}

function Cell({
  cls,
  place,
  shown,
  own,
  placeholder,
  draft,
  note,
  onEdit,
}: {
  cls: { id: string; label: string }
  place: string | null
  shown: string
  own: boolean
  placeholder: string
  draft: string | undefined
  note: Outcome | undefined
  onEdit: (key: string, value: string | null) => void
}) {
  const key = cellKey(cls.id, place)
  const label = `${cls.label}, ${place ?? "box default"}`
  return (
    <span className="sa-cell">
      <input
        className="sa-input"
        aria-label={label}
        value={draft ?? shown}
        placeholder={placeholder}
        data-own={own || undefined}
        onChange={(e) => onEdit(key, e.target.value === shown ? null : e.target.value)}
      />
      {note && (
        <span role={note.ok ? "status" : "alert"} className={note.ok ? "sa-ok" : "sa-bad"}>
          {note.message}
        </span>
      )}
    </span>
  )
}
