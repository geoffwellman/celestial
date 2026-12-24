import { Button } from "@ui-sdk/react/button"
import { Switch, SwitchThumb } from "@ui-sdk/react/switch"
import { useMemo, useState } from "react"
import { PageHelp } from "../pageHelp"
import { NO_ANSWER, usePress } from "../press"
import { GO_KEYS } from "../shortcuts"
import { Bots } from "./Bots"
import { chooseScheme, readScheme, type Scheme } from "../scheme"
import { Link, PRODUCT_PATH, hrefFor, navigate, useLocation } from "../router"
import {
  ALL,
  APPEARANCE,
  BOTS,
  MODELS,
  SHARED,
  SHORTCUTS,
  SKILLS,
  SOURCE,
  UNUSED,
  effectWord,
  pageOf,
  rowsOf,
  searchRows,
  treeOf,
  useSettings,
  valueWord,
  outcomeOf,
  sendSetting,
  unknownOutcome,
  type Outcome,
  type Setting,
  type SettingsFeed,
} from "../settings"

export const SETTINGS_PATH = "/settings"
const DEFAULT_PAGE = "Memory & safety"

function Chip({ from }: { from: Setting["from"] }) {
  return (
    <span className={`st-chip${from === "local" ? " ov" : ""}${from === "def" ? " def" : ""}`} title={SOURCE[from].title}>
      {SOURCE[from].word}
    </span>
  )
}

// What a row's value is changed with, said in words: on this screen, by a cel command, on another screen, or by hand.
function howWord(s: Setting): string {
  if (s.how === "cel") return "Change it here: cel checks it, then writes it."
  if (s.how === "screen") return `Edited on its own screen: ${s.screen === "/accounts" ? "Accounts" : s.screen === "/pipelines" ? "Pipelines" : s.screen}.`
  if (s.secret) return `Secret: only set or not set is shown. Set it in ${s.edit_file ?? "its file"} - no setter yet.`
  return `Edit by hand in ${s.edit_file ?? "workspace.yaml"} · no setter yet`
}

interface RowProps {
  s: Setting
  draft: string | undefined
  note: Outcome | undefined
  ws: string
  onDraft: (key: string, value: string | null) => void
}

// One setting: its name and what it does, its control (or its value, read-only), and where it comes from.
function Row({ s, draft, note, ws, onDraft }: RowProps) {
  const id = `st-${s.scope}-${s.where}-${s.key}`.replace(/[^A-Za-z0-9_-]/g, "-")
  const current = s.value === null || s.value === undefined ? (s.default === null ? "" : String(s.default)) : String(s.value)
  const shown = draft ?? current
  const set = (v: string) => onDraft(s.key, v === current ? null : v)
  let control
  if (s.how === "cel" && s.type === "enum") {
    control = (
      <select id={id} className="st-input" value={shown} onChange={(e) => set(e.target.value)}>
        {(s.options ?? []).map((o) => (
          <option key={o}>{o}</option>
        ))}
      </select>
    )
  } else if (s.how === "cel" && s.type === "bool") {
    control = (
      <Switch id={id} checked={shown === "true"} onCheckedChange={(v) => set(v === true ? "true" : "false")}>
        <SwitchThumb />
      </Switch>
    )
  } else if (s.how === "cel") {
    control = (
      <span className="st-with-unit">
        <input
          id={id}
          className="st-input"
          inputMode={s.type === "int" || s.type === "num" ? "decimal" : undefined}
          value={shown}
          aria-describedby={`${id}-how`}
          onChange={(e) => set(e.target.value)}
        />
        {s.unit && <span aria-hidden="true">{s.unit}</span>}
      </span>
    )
  } else {
    control = (
      <span className={`st-value${s.secret ? " secret" : ""}`} id={id}>
        {valueWord(s)}
      </span>
    )
  }
  return (
    <div className="st-field" role="group" aria-labelledby={`${id}-label`}>
      <div className="st-lbl">
        {s.how === "cel" ? <label htmlFor={id} id={`${id}-label`}>{s.label}</label> : <b id={`${id}-label`}>{s.label}</b>}
        <span>{s.help}</span>
      </div>
      <div className="st-ctl">
        {control}
        <span className="st-how" id={`${id}-how`}>
          {howWord(s)}{" "}
          {s.how === "screen" && s.screen && (
            <Link href={s.scope === "pipeline" ? hrefFor(PRODUCT_PATH, ws, { product: s.where, tab: "pipeline" }) : hrefFor(s.screen, ws)}>Open it</Link>
          )}
        </span>
        {note && (
          <span role={note.ok ? "status" : "alert"} className={note.ok ? "st-ok" : "st-bad"}>
            {note.message}
          </span>
        )}
      </div>
      <div className="st-src">
        <Chip from={s.from} />
        <span>{effectWord(s)}</span>
        <span>Read by: {s.read_by}</span>
        <span>{s.default === null ? "No default" : `Default: ${s.default}${s.unit ? ` ${s.unit}` : ""}`}</span>
        <code>{s.key}</code>
      </div>
    </div>
  )
}

const Head = ({ title, sub, help }: { title: string; sub: string; help?: string }) => (
  <div className="screen-head">
    <h1 tabIndex={-1}>{title}</h1>
    {help && <PageHelp page={title}>{help}</PageHelp>}
    <p>{sub}</p>
  </div>
)

const SUBS: Record<string, string> = {
  "Accounts & pools": "Which account each workspace's agents bill. Edited on the Accounts screen.",
  "Budgets & caps": "Limits that stop spend or load before it happens.",
  "Memory & safety": "When the box stops starting work, and when it restarts a bloated agent.",
  "Sandboxes & hosts": "Where work runs when this box is not enough.",
  Gateway: "The model gateway every agent reaches models through.",
  Updates: "What this box installs.",
  "Voice (Talk)": "The voice you talk to products with.",
  "Dashboard & inbox": "The dashboard, and how the Inbox is ranked.",
  "Core agent": "The box-level coordinator.",
  [MODELS]: "Named profiles (an agent program, a model, a thinking level) and which role uses which.",
}

function Shortcuts() {
  const rows: [string, string, string][] = [
    ["Search or do", "⌘K", "always"],
    ["Settings", "⌘,", "always"],
    ...Object.entries(GO_KEYS).map(([k, t]): [string, string, string] => [`Go to ${t.path === "/" ? "Home" : t.path.slice(1)}`, `G then ${k.toUpperCase()}`, "not typing"]),
  ]
  return (
    <>
      <Head title="Shortcuts" sub="Every command, its keys, and when it works." />
      <div className="table-scroll">
        <table aria-label="Shortcuts">
          <thead>
            <tr>
              <th>Command</th>
              <th>Keys</th>
              <th>When</th>
            </tr>
          </thead>
          <tbody>
            {rows.map(([c, k, w]) => (
              <tr key={c}>
                <td>{c}</td>
                <td>
                  <kbd>{k}</kbd>
                </td>
                <td>{w}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </>
  )
}

// How the dashboard looks on this device. The choice is kept in this browser, as the rail's colour scheme is.
function Appearance() {
  const [scheme, setScheme] = useState<Scheme>(readScheme())
  return (
    <>
      <Head title="Appearance" sub="How the dashboard looks on this device." />
      <fieldset className="st-field st-appearance">
        <legend className="st-lbl">
          <b>Colour scheme</b>
          <span>Dark or light. Kept in this browser only.</span>
        </legend>
        <div className="st-ctl">
          {(["dark", "light"] as const).map((v) => (
            <label key={v}>
              <input
                type="radio"
                name="scheme"
                checked={scheme === v}
                onChange={() => {
                  chooseScheme(v)
                  setScheme(v)
                  window.dispatchEvent(new Event("cel-scheme"))
                }}
              />{" "}
              {v === "dark" ? "Dark" : "Light"}
            </label>
          ))}
        </div>
        <div className="st-src">
          <span className="st-chip def">this device</span>
          <span>Takes effect: now</span>
          <code>cel-dash-scheme</code>
        </div>
      </fieldset>
    </>
  )
}

function Shared({ ws }: { ws: string }) {
  return (
    <>
      <Head title="Shared agents" sub="One reviewer and one QA agent any product's pipeline can use." />
      <p>
        Shared agents are shown, and started and stopped, with the runs that use them. <Link href={hrefFor("/runs", ws)}>Open Runs</Link>
      </p>
    </>
  )
}

function AllSettings({ feed, rows, query, go }: { feed: SettingsFeed; rows: Setting[]; query: string; go: (id: string) => void }) {
  return (
    <>
      <Head
        title="All settings"
        sub={`${rows.length} of ${feed.keys.length} settings. Search by name, value, or the file key.`}
        help="Every key cel reads, at every level: this box, each workspace, each product and repo, and the pipeline. Pick a row to open its page."
      />
      <div className="table-scroll">
        <table aria-label="All settings">
          <thead>
            <tr>
              <th>Setting</th>
              <th>Where</th>
              <th>Value</th>
              <th>From</th>
              <th>Key</th>
            </tr>
          </thead>
          <tbody>
            {rows.map((s) => (
              <tr key={`${s.scope}-${s.where}-${s.key}`}>
                <td>
                  <button type="button" className="st-link" onClick={() => go(pageOf(s, feed))}>
                    {s.label}
                  </button>
                </td>
                <td>{s.where}</td>
                <td>{valueWord(s)}</td>
                <td>
                  <Chip from={s.from} />
                </td>
                <td>
                  <code>{s.key}</code>
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      {rows.length === 0 && <p className="meta">No setting matches{query ? ` "${query}"` : ""}.</p>}
    </>
  )
}

function Unused({ feed }: { feed: SettingsFeed }) {
  return (
    <>
      <Head
        title="Unused settings"
        sub="Found in your files but read by nothing. Safe to remove."
        help="These keys are in a file on this box and no code reads them. Nothing removes them from here yet: delete the line by hand."
      />
      {feed.unused.length === 0 ? (
        <p className="meta">Nothing unused found.</p>
      ) : (
        <div className="table-scroll">
          <table aria-label="Unused settings">
            <thead>
              <tr>
                <th>Key</th>
                <th>In</th>
                <th>Why unused</th>
              </tr>
            </thead>
            <tbody>
              {feed.unused.map((u) => (
                <tr key={`${u.in}-${u.key}`}>
                  <td>
                    <code>{u.key}</code>
                  </td>
                  <td>{u.in}</td>
                  <td>{u.why}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </>
  )
}

// Rows in the order of their registry page, with the page's name as a group heading when the page holds several.
function Grouped({ rows, byWhere, ...rest }: { rows: Setting[]; byWhere?: boolean } & Omit<RowProps, "s" | "draft" | "note"> & { drafts: Record<string, string>; notes: Record<string, Outcome> }) {
  const groups: [string, Setting[]][] = []
  for (const s of rows) {
    const g = byWhere ? (s.scope === "box" ? "Defaults shipped with cel" : s.where) : s.scope === "box" ? "" : s.scope === "repo" ? "Repos" : s.scope === "pipeline" ? "Pipeline" : s.page
    const last = groups[groups.length - 1]
    if (last && last[0] === g) last[1].push(s)
    else groups.push([g, [s]])
  }
  return (
    <>
      {groups.map(([g, list]) => (
        <section key={g} aria-label={g || undefined}>
          {g && <h2 className="st-group">{g}</h2>}
          {list.map((s) => (
            <Row key={`${s.where}-${s.key}`} s={s} ws={rest.ws} onDraft={rest.onDraft} draft={rest.drafts[s.key]} note={rest.notes[s.key]} />
          ))}
        </section>
      ))}
    </>
  )
}

export function Settings({ ws, product }: { ws: string; product?: string }) {
  const { feed, error, refresh } = useSettings()
  const { query } = useLocation()
  const search = query.get("q") ?? ""
  const requested = query.get("page") ?? DEFAULT_PAGE
  const page = product ? `product:${product}` : search ? ALL : requested
  const [drafts, setDrafts] = useState<Record<string, string>>({})
  const [notes, setNotes] = useState<Record<string, Outcome>>({})
  const [busy, setBusy] = useState(false)
  const [said, setSaid] = useState("")
  const { pressing, press } = usePress()
  const working = busy || pressing !== null
  const tree = useMemo(() => treeOf(feed), [feed])
  const dirty = Object.keys(drafts)

  const go = (id: string, q = "") => {
    const params = new URLSearchParams(ws === "all" ? {} : { ws })
    params.set("page", id)
    if (q) params.set("q", q)
    navigate(`${SETTINGS_PATH}?${params}`, q !== "")
  }
  const onDraft = (key: string, value: string | null) => {
    setSaid("")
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
  // Check or Save for each changed key in turn: its own words show while cel answers it, and cel's answer (or none) is kept per key.
  const run = async (verb: "check" | "save") => {
    if (working) return
    setBusy(true)
    setSaid("")
    const next: Record<string, Outcome> = {}
    const left: Record<string, string> = {}
    for (const key of dirty) {
      // the other changes in this save, for cel's rules that span keys: a floor and its warning are judged together
      const others = Object.fromEntries(dirty.filter((k) => k !== key && /^[0-9]{1,9}$/.test(drafts[k])).map((k) => [k, drafts[k]]))
      const label = feed?.keys.find((s) => s.key === key)?.label ?? key
      const pressed = await press(`${verb === "check" ? "Checking" : "Saving"} ${label}.`, () => sendSetting(verb, key, drafts[key], others))
      const out = pressed.kind === "answered" ? outcomeOf(pressed.sent) : unknownOutcome()
      next[key] = out
      if (verb === "check" || !out.ok) left[key] = drafts[key]
    }
    setNotes(next)
    const unknown = Object.values(next).some((o) => o.unknown)
    if (verb === "save") {
      setDrafts(left)
      const saved = dirty.length - Object.keys(left).length
      setSaid(unknown ? NO_ANSWER : saved ? `Saved through cel: ${saved} ${saved === 1 ? "setting" : "settings"}.${Object.keys(left).length ? " The rest were refused and are still unsaved." : ""}` : "Nothing was saved.")
      refresh()
    } else {
      const bad = Object.values(next).filter((o) => !o.ok).length
      setSaid(unknown ? NO_ANSWER : bad ? `cel refused ${bad} of ${dirty.length}.` : "cel checked: valid.")
      if (unknown) refresh()
    }
    setBusy(false)
  }

  const all = feed?.keys ?? []
  const hits = useMemo(() => searchRows(all, search), [all, search])

  let body
  if (!feed) {
    body = (
      <>
        {!product && <Head title="Settings" sub="Every setting cel reads, where it comes from, and how to change it." />}
        <p className="meta" role="status">
          {error ? `Could not read the settings: ${error}` : "Reading the settings from cel…"}
        </p>
      </>
    )
  } else if (page === SHORTCUTS) body = <Shortcuts />
  else if (page === APPEARANCE) body = <Appearance />
  else if (page === SHARED) body = <Shared ws={ws} />
  else if (page === BOTS) body = <Bots ws={ws} />
  else if (page === ALL) body = <AllSettings feed={feed} rows={search ? hits : all} query={search} go={(id) => go(id)} />
  else if (page === UNUSED) body = <Unused feed={feed} />
  else if (page === SKILLS) {
    body = (
      <>
        <Head title="Skills" sub="What agents know how to do, and where each skill comes from." />
        <p>
          Skills have their own screen. <Link href={hrefFor("/skills", ws)}>Open Skills</Link>
        </p>
      </>
    )
  } else {
    const rows = rowsOf(feed, page)
    const label = tree.flatMap((g) => g.pages).find((p) => p.id === page)?.label ?? page
    const title = page.startsWith("workspace:") ? label : page.startsWith("product:") ? label : page
    const sub = page.startsWith("workspace:")
      ? "Rules every product in this workspace shares. A product's page can override some of them."
      : page.startsWith("product:")
        ? "This product's own settings, its repos, and its pipeline."
        : (SUBS[page] ?? "")
    body = (
      <>
        {!product && (page.startsWith("workspace:") || page.startsWith("product:")) && (
          <p className="meta st-crumb">{page.startsWith("workspace:") ? "Workspace" : "Product"}</p>
        )}
        {product ? <p className="meta">{sub}</p> : <Head title={title} sub={sub} />}
        {rows.length === 0 ? (
          <p className="meta">Nothing to show here: cel lists no settings for it.</p>
        ) : (
          <Grouped rows={rows} byWhere={page === MODELS} ws={ws} drafts={drafts} notes={notes} onDraft={onDraft} />
        )}
      </>
    )
  }

  return (
    <div className={product ? "st-product" : "st"}>
      {!product && <nav className="st-tree" aria-label="Settings pages">
        <input
          className="st-input st-search"
          type="search"
          aria-label="Search settings"
          placeholder="Search settings…"
          value={search}
          onChange={(e) => go(ALL, e.target.value)}
        />
        {tree.map((g) => (
          <div key={g.name} role="group" aria-label={g.name}>
            <div className="st-g">{g.name}</div>
            {g.pages.length === 0 && <div className="st-none">None</div>}
            {g.pages.map((p) => (
              <button key={p.id} type="button" className="st-nav" aria-current={page === p.id && !search ? "page" : undefined} onClick={() => go(p.id)}>
                {p.label}
                {p.note && <span className="st-note"> {p.note}</span>}
              </button>
            ))}
          </div>
        ))}
      </nav>}
      <div className="st-pane">
        {feed?.error && (
          <p role="alert" className="st-bad">
            cel could not list the settings: {feed.error}
          </p>
        )}
        {body}
        {(dirty.length > 0 || said) && (
          <div className="st-savebar" role="region" aria-label="Save changes">
            <span className="st-saymsg">
              {dirty.length > 0 && <span>Unsaved changes: {dirty.length}. cel checks them before anything is written. </span>}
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
    </div>
  )
}
