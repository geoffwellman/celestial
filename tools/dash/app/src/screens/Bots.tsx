import { Button } from "@ui-sdk/react/button"
import { Switch, SwitchThumb } from "@ui-sdk/react/switch"
import { useState } from "react"
import { botOf, runWords, sendBot, useBotDetail, useBots, type Bot, type BotDetail, type BotRunSpec, type BotSaid, type BotScope, type BotState, type BotTemplate } from "../bots"
import { NO_ANSWER, usePress } from "../press"
import { useHome } from "../api"
import { dayTime } from "../format"
import { hrefFor, Link, useLocation } from "../router"
import { BOTS } from "../settings"

const STATE_WORD: Record<BotState, string> = {
  on: "On",
  off: "Off",
  stopped: "Stopped",
  "daily cap": "At daily cap",
  invalid: "Not valid",
  unreadable: "Unreadable",
}

const MAY_NOTE = {
  read: "reads its repos and writes its own report",
  propose: "also proposes backlog items to its product's lead",
  pr: "also opens PRs on its product's repos",
}

const usd = (n: number) => `$${n.toFixed(2)}`

const scopeWord = (scope: BotScope) => {
  if (scope.kind === "box") return `box · ${scope.workspace}`
  if (scope.kind === "workspace") return `workspace · ${scope.workspace}`
  return `product · ${scope.product ?? ""}`
}

type Verb = "enable" | "disable" | "run" | "add" | "set-workspace"
interface LineProps {
  bot: Bot
  ws: string
  busy: boolean
  // the row a successful Add has just made a declared bot: its switch takes the focus, so the keyboard is not left nowhere
  focus: boolean
  workspaces: string[]
  onAct: (verb: Verb, id: string, workspace?: string) => Promise<void>
}

// The owner's pick of a registered workspace: the one picker a template's Add and a bot's own workspace both use.
function WorkspacePick({ id, value, busy, workspaces, onChange }: { id: string; value: string; busy: boolean; workspaces: string[]; onChange: (ws: string) => void }) {
  return (
    <label>
      <span className="bots-note">Belongs to workspace</span>{" "}
      <select aria-label={`Workspace for ${id}`} value={value} aria-disabled={busy || undefined} onChange={(e) => !busy && onChange(e.target.value)}>
        <option value="">Choose a workspace</option>
        {workspaces.map((ws) => (
          <option key={ws} value={ws}>
            {ws}
          </option>
        ))}
      </select>
    </label>
  )
}

// A bot's facts across one row, its switch, Run now and Details in the last column; its latest report on the line under it.
function BotLine({ bot, ws, busy, focus, workspaces, onAct }: LineProps) {
  // the workspace the owner has picked for the bot and not yet saved; none is picked while cel does not know the one it names
  const [pick, setPick] = useState<string | null>(null)
  if (!bot.valid || bot.id === null || bot.scope === null || bot.run === null || bot.cap === null || bot.may === null) {
    return (
      <tr>
        <th scope="row">{bot.file ?? "A bot file"}</th>
        <td colSpan={5}>
          <span className="bots-state">Not valid</span> <span className="bots-note">{bot.error}</span>
        </td>
      </tr>
    )
  }
  const id = bot.id
  const spent = bot.spent_today ?? 0
  const lastRun = bot.last_run
  const current = bot.workspace_known === false ? "" : bot.scope.workspace
  const chosen = pick ?? current
  const save = async () => {
    await onAct("set-workspace", id, chosen)
    setPick(null)
  }
  return (
    <>
      <tr className="bots-main">
        <th scope="row">
          <span className="bots-name">{id}</span>
          {bot.about && <span className="bots-note">{bot.about}</span>}
          <span className="bots-note">{scopeWord(bot.scope)}</span>
          {bot.workspace_known === false && (
            <span className="bots-note bots-unknown">
              This bot names workspace {bot.scope.workspace}, which cel does not know: it is not registered on this box. It cannot run or bill until one is chosen.
            </span>
          )}
        </th>
        <td data-label="Runs">
          <span>{runWords(bot.run)}</span>
          {bot.next.at && <span className="bots-note">next {dayTime(bot.next.at)}</span>}
          {bot.next.waits_for && <span className="bots-note">waits for {bot.next.waits_for.join(", ")}</span>}
        </td>
        <td data-label="May">
          <span>{bot.may}</span>
          <span className="bots-note">{MAY_NOTE[bot.may]}</span>
          {bot.outside.map((o) => (
            <code key={o}>{o}</code>
          ))}
        </td>
        <td data-label="State">
          <span className="bots-state">{STATE_WORD[bot.state]}</span>
          {lastRun ? (
            <span className="bots-note">
              last run {lastRun.outcome} {lastRun.at ? dayTime(lastRun.at) : ""}
            </span>
          ) : (
            <span className="bots-note">no run yet</span>
          )}
        </td>
        <td data-label="Cap">
          <span className="bots-cap">{`${usd(spent)} of ${usd(bot.cap.per_day_usd)} today`}</span>
          <span className="bots-note">per run {usd(bot.cap.per_run_usd)}</span>
        </td>
        <td data-label="On, run, details or add">
          <div className="bots-act">
            <Switch checked={bot.enabled} aria-disabled={busy || undefined} autoFocus={focus} aria-label={`Enable ${id}`} onCheckedChange={(on) => !busy && onAct(on ? "enable" : "disable", id)}>
              <SwitchThumb />
            </Switch>
            <Button aria-label={`Run now ${id}`} aria-disabled={busy || undefined} onClick={() => !busy && onAct("run", id)}>
              Run now
            </Button>
            <Link href={hrefFor("/settings", ws, { page: BOTS, bot: id })} aria-label={`Details for ${id}`}>
              Details
            </Link>
            <WorkspacePick id={id} value={chosen} busy={busy} workspaces={workspaces} onChange={setPick} />
            <Button aria-label={`Set workspace ${id}`} disabled={chosen === "" || chosen === current} aria-disabled={busy || undefined} onClick={() => !busy && void save()}>
              Set workspace
            </Button>
          </div>
        </td>
      </tr>
      <tr className="bots-report-row">
        <td colSpan={6}>
          <span className="bots-note">Latest report</span>{" "}
          {bot.latest_report ? (
            <>
              <span>{bot.latest_report.head}</span>
              {bot.latest_report.at && <span className="bots-note">{dayTime(bot.latest_report.at)}</span>}
            </>
          ) : (
            <span className="bots-note">no report yet</span>
          )}
        </td>
      </tr>
    </>
  )
}

// A shipped template not yet declared: a row like a bot's, marked as a template, off, with no spend and no run. Its one act
// is Add, cel's own `bot add`, which declares it off, billing the workspace the owner picks here (a template names a placeholder,
// so there is no default and Add waits for one); turning it on is the switch on the bot's row once it is declared.
function TemplateLine({ tpl, busy, workspaces, onAdd }: { tpl: BotTemplate; busy: boolean; workspaces: string[]; onAdd: (id: string, workspace: string) => Promise<void> }) {
  const [workspace, setWorkspace] = useState("")
  if (!tpl.valid || tpl.id === null || tpl.scope === null || tpl.run === null || tpl.cap === null || tpl.may === null) {
    return (
      <tr>
        <th scope="row">{tpl.file ?? "A template file"}</th>
        <td colSpan={5}>
          <span className="bots-state">Not valid</span> <span className="bots-note">{tpl.error}</span>
        </td>
      </tr>
    )
  }
  const id = tpl.id
  return (
    <tr>
      <th scope="row">
        <span className="bots-name">{id}</span>
        {tpl.about && <span className="bots-note">{tpl.about}</span>}
        <span className="bots-note">{scopeWord(tpl.scope)}</span>
      </th>
      <td data-label="Runs">
        <span>{runWords(tpl.run)}</span>
      </td>
      <td data-label="May">
        <span>{tpl.may}</span>
        <span className="bots-note">{MAY_NOTE[tpl.may]}</span>
        {tpl.outside.map((o) => (
          <code key={o}>{o}</code>
        ))}
      </td>
      <td data-label="State">
        <span className="bots-state">Template - not added</span>
        <span className="bots-note">not added, so it does not run</span>
      </td>
      <td data-label="Cap">
        <span className="bots-cap">{`up to ${usd(tpl.cap.per_day_usd)} a day`}</span>
        <span className="bots-note">{`per run ${usd(tpl.cap.per_run_usd)}`}</span>
      </td>
      <td data-label="On, run, details or add">
        <div className="bots-act">
          <Switch checked={false} disabled aria-label={`Enable ${id}`}>
            <SwitchThumb />
          </Switch>
          <WorkspacePick id={id} value={workspace} busy={busy} workspaces={workspaces} onChange={setWorkspace} />
          <Button aria-label={`Add from template ${id}`} disabled={workspace === ""} aria-disabled={busy || undefined} onClick={() => !busy && onAdd(id, workspace)}>
            Add from template
          </Button>
        </div>
      </td>
    </tr>
  )
}

function BotDetailView({ id, run, detail }: { id: string; run: BotRunSpec | null; detail: BotDetail | null }) {
  return (
    <section aria-label={`${id}: recent runs and reports`} className="bots-detail">
      <h2>Recent runs and reports</h2>
      {run && (
        <dl className="bots-config">
          {run.mode === "scheduled" && (
            <>
              <dt>Schedule (cron)</dt>
              <dd>
                <code>{run.cron}</code> <span className="bots-note">box time</span>
              </dd>
            </>
          )}
          {run.mode === "triggered" && (
            <>
              <dt>Waits for (events)</dt>
              <dd>
                {(run.on ?? []).map((e) => (
                  <code key={e}>{e}</code>
                ))}
              </dd>
            </>
          )}
          {run.mode === "heartbeat" && (
            <>
              <dt>Every (minutes)</dt>
              <dd>{run.every_minutes}</dd>
            </>
          )}
        </dl>
      )}
      {detail === null ? (
        <p className="meta">Reading the runs and reports of {id}…</p>
      ) : detail.error ? (
        <p role="alert" className="st-bad">
          {detail.error}
        </p>
      ) : (
        <>
          <h3>Runs</h3>
          {detail.runs.length === 0 ? (
            <p className="meta">No run yet.</p>
          ) : (
            <table aria-label={`${id} runs`}>
              <thead>
                <tr>
                  <th scope="col">When</th>
                  <th scope="col">Trigger</th>
                  <th scope="col">Outcome</th>
                  <th scope="col">Spent</th>
                  <th scope="col">Said</th>
                </tr>
              </thead>
              <tbody>
                {detail.runs.map((r) => (
                  <tr key={r.at ?? r.ended ?? ""}>
                    <td>{r.at ? dayTime(r.at) : "—"}</td>
                    <td>{r.trigger ?? "—"}</td>
                    <td>{r.outcome ?? "—"}</td>
                    <td>{usd(r.spent)}</td>
                    <td>{r.said ?? ""}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          )}
          <h3>Reports</h3>
          {detail.reports.length === 0 ? (
            <p className="meta">No report yet.</p>
          ) : (
            <ul className="bots-reports">
              {detail.reports.map((r) => (
                <li key={r.name}>
                  <details>
                    <summary>{r.name}</summary>
                    <pre>{r.text ?? "This report could not be read."}</pre>
                  </details>
                </li>
              ))}
            </ul>
          )}
        </>
      )}
    </section>
  )
}

// The Bots page under Settings > Agents & models: every declared bot, what it is and how it runs, what it may do, its state, its
// last run, today's spend against its cap and its latest report; a bot's own recent runs and reports open beneath the table
// (`?bot=<id>`). Enable, disable and Run now are cel's verbs, the owner's, through the dashboard's control.
export function Bots({ ws }: { ws: string }) {
  const { feed, error, refresh } = useBots()
  const { query } = useLocation()
  const open = query.get("bot")
  const [said, setSaid] = useState<BotSaid | null>(null)
  const [focus, setFocus] = useState<string | null>(null)
  const { pressing, press } = usePress()
  const detail = useBotDetail(open, feed?.at ?? "")

  const home = useHome(ws)
  const workspaces = home.data?.registry ?? []
  // The words a press shows while cel answers it
  const doing = (verb: Verb, id: string, workspace?: string) => {
    if (verb === "enable") return `Turning ${id} on.`
    if (verb === "disable") return `Turning ${id} off.`
    if (verb === "run") return `Running ${id} now.`
    if (verb === "add") return `Adding ${id} from its template to ${workspace}.`
    return `Setting ${id}'s workspace to ${workspace}.`
  }
  const act = async (verb: Verb, id: string, workspace?: string) => {
    if (pressing !== null) return
    setSaid(null)
    setFocus(null)
    const pressed = await press(doing(verb, id, workspace), () => sendBot(verb, id, workspace))
    if (pressed.kind === "busy") return
    // a server error or a dropped request is no answer from cel: the change may or may not have been made, so the page says so and reads the bots again
    const got: BotSaid = pressed.kind === "answered" && pressed.sent.status < 500 ? botOf(pressed.sent) : { ok: false, text: NO_ANSWER }
    setSaid(got)
    if (verb === "add" && got.ok) setFocus(id)
    refresh()
  }

  const bots = feed?.bots ?? []
  const templates = feed?.templates ?? []
  return (
    <>
      <div className="screen-head">
        <h1 tabIndex={-1}>Bots</h1>
        <p>Standing agents outside any pipeline. All templates start off.</p>
      </div>
      {error && (
        <p role="alert" className="st-bad">
          Could not read the bots: {error}
        </p>
      )}
      {feed?.error && (
        <p role="alert" className="st-bad">
          {feed.error}
        </p>
      )}
      {!feed && !error && <p className="meta">Reading the bots from cel…</p>}
      {feed?.unavailable && (
        <p role="alert" className="st-bad">
          {feed.unavailable}
        </p>
      )}
      {feed?.gateway_pools?.set === false && (
        <p role="status" className="st-bad bots-pools">
          No gateway pools are set up on this box. No bot can start without them, so a bot switched on now will not run.{" "}
          <Link href={hrefFor("/accounts", ws)}>Set up the pools on the Accounts page</Link>.
        </p>
      )}
      {feed?.gateway_pools?.set === true && feed.gateway_pools.applied === false && (
        <p role="status" className="st-bad bots-pools">
          The gateway pools are set but not applied yet. No bot can start until they are applied, so a bot switched on now will not run until then.{" "}
          <Link href={hrefFor("/accounts", ws)}>Apply the pools on the Accounts page</Link>.
        </p>
      )}
      {feed && !feed.error && feed.unavailable === null && bots.length === 0 && templates.length === 0 && (
        <p className="meta">No bot is declared on this box.</p>
      )}
      {bots.length + templates.length > 0 && (
        <div className="table-scroll">
          <table aria-label="Bots" className="bots-table">
            <thead>
              <tr>
                <th scope="col">Bot</th>
                <th scope="col">Runs</th>
                <th scope="col">May</th>
                <th scope="col">State</th>
                <th scope="col">Cap</th>
                <th scope="col">On, run, details or add</th>
              </tr>
            </thead>
            <tbody>
              {bots.map((bot) => (
                <BotLine key={bot.file ?? bot.id ?? ""} bot={bot} ws={ws} busy={pressing !== null} focus={focus === bot.id} workspaces={workspaces} onAct={act} />
              ))}
              {templates.map((tpl) => (
                <TemplateLine key={tpl.file ?? tpl.id ?? ""} tpl={tpl} busy={pressing !== null} workspaces={workspaces} onAdd={(id, workspace) => act("add", id, workspace)} />
              ))}
            </tbody>
          </table>
        </div>
      )}
      {pressing && <p role="status" className="st-ok">{pressing}</p>}
      {said && (
        <p role={said.ok ? "status" : "alert"} className={said.ok ? "st-ok" : "st-bad"}>
          {said.text}
        </p>
      )}
      {open && <BotDetailView id={open} run={bots.find((b) => b.id === open)?.run ?? null} detail={detail} />}
    </>
  )
}
