import { Button } from "@ui-sdk/react/button"
import { Switch, SwitchThumb } from "@ui-sdk/react/switch"
import { useState } from "react"
import { botAction, runWords, useBotDetail, useBots, type Bot, type BotDetail, type BotRunSpec, type BotSaid, type BotScope, type BotState } from "../bots"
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

const timeOf = (iso: string) => new Date(iso).toLocaleString([], { month: "short", day: "numeric", hour: "2-digit", minute: "2-digit" })

const scopeWord = (scope: BotScope) => {
  if (scope.kind === "box") return `box · ${scope.workspace}`
  if (scope.kind === "workspace") return `workspace · ${scope.workspace}`
  return `product · ${scope.product ?? ""}`
}

type Verb = "enable" | "disable" | "run"

interface LineProps {
  bot: Bot
  ws: string
  busy: boolean
  onAct: (verb: Verb, id: string) => Promise<void>
}

function BotLine({ bot, ws, busy, onAct }: LineProps) {
  if (!bot.valid || bot.id === null || bot.scope === null || bot.run === null || bot.cap === null || bot.may === null) {
    return (
      <tr>
        <th scope="row">{bot.file ?? "A bot file"}</th>
        <td colSpan={6}>
          <span className="bots-state">Not valid</span> <span className="bots-note">{bot.error}</span>
        </td>
        <td />
      </tr>
    )
  }
  const id = bot.id
  const spent = bot.spent_today ?? 0
  const lastRun = bot.last_run
  return (
    <tr>
      <th scope="row">
        <span className="bots-name">{id}</span>
        {bot.about && <span className="bots-note">{bot.about}</span>}
        <span className="bots-note">{scopeWord(bot.scope)}</span>
      </th>
      <td>
        <span>{runWords(bot.run)}</span>
        {bot.next.at && <span className="bots-note">next {timeOf(bot.next.at)}</span>}
        {bot.next.waits_for && <span className="bots-note">waits for {bot.next.waits_for.join(", ")}</span>}
      </td>
      <td>
        <span>{bot.may}</span>
        <span className="bots-note">{MAY_NOTE[bot.may]}</span>
        {bot.outside.map((o) => (
          <code key={o}>{o}</code>
        ))}
      </td>
      <td>
        <span className="bots-state">{STATE_WORD[bot.state]}</span>
        {lastRun ? (
          <span className="bots-note">
            last run {lastRun.outcome} {lastRun.at ? timeOf(lastRun.at) : ""}
          </span>
        ) : (
          <span className="bots-note">no run yet</span>
        )}
      </td>
      <td>
        <span className="bots-cap">{`${usd(spent)} of ${usd(bot.cap.per_day_usd)} today`}</span>
        <span className="bots-note">per run {usd(bot.cap.per_run_usd)}</span>
      </td>
      <td>
        {bot.latest_report ? (
          <>
            <span>{bot.latest_report.head}</span>
            {bot.latest_report.at && <span className="bots-note">{timeOf(bot.latest_report.at)}</span>}
          </>
        ) : (
          <span className="bots-note">no report yet</span>
        )}
      </td>
      <td>
        <Switch checked={bot.enabled} disabled={busy} aria-label={`Enable ${id}`} onCheckedChange={(on) => onAct(on ? "enable" : "disable", id)}>
          <SwitchThumb />
        </Switch>
      </td>
      <td>
        <Button aria-label={`Run now ${id}`} disabled={busy} onClick={() => onAct("run", id)}>
          Run now
        </Button>{" "}
        <Link href={hrefFor("/settings", ws, { page: BOTS, bot: id })} aria-label={`Details for ${id}`}>
          Details
        </Link>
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
                    <td>{r.at ? timeOf(r.at) : "—"}</td>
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

// The Bots page under Settings > Agents & models: every declared bot, what it is and how it runs, what it may do, its
// state, its last run, today's spend against its cap and its latest report; a bot's own recent runs and reports open
// beneath the table (`?bot=<id>`). Enable, disable and Run now are cel's verbs, the owner's, through the dashboard's control.
export function Bots({ ws }: { ws: string }) {
  const { feed, error, refresh } = useBots()
  const { query } = useLocation()
  const open = query.get("bot")
  const [pending, setPending] = useState<string | null>(null)
  const [said, setSaid] = useState<BotSaid | null>(null)
  const detail = useBotDetail(open, feed?.at ?? "")

  const act = async (verb: Verb, id: string) => {
    setPending(id)
    setSaid(null)
    const got = await botAction(verb, id)
    setSaid(got)
    setPending(null)
    refresh()
  }

  const bots = feed?.bots ?? []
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
      {feed && !feed.error && bots.length === 0 && <p className="meta">No bot is declared on this box.</p>}
      {bots.length > 0 && (
        <div className="table-scroll">
          <table aria-label="Bots" className="bots-table">
            <thead>
              <tr>
                <th scope="col">Bot</th>
                <th scope="col">Runs</th>
                <th scope="col">May</th>
                <th scope="col">State</th>
                <th scope="col">Cap</th>
                <th scope="col">Latest report</th>
                <th scope="col">On</th>
                <th scope="col">Run and details</th>
              </tr>
            </thead>
            <tbody>
              {bots.map((bot) => (
                <BotLine key={bot.file ?? bot.id ?? ""} bot={bot} ws={ws} busy={pending === bot.id} onAct={act} />
              ))}
            </tbody>
          </table>
        </div>
      )}
      {said && (
        <p role={said.ok ? "status" : "alert"} className={said.ok ? "st-ok" : "st-bad"}>
          {said.text}
        </p>
      )}
      {open && <BotDetailView id={open} run={bots.find((b) => b.id === open)?.run ?? null} detail={detail} />}
    </>
  )
}
