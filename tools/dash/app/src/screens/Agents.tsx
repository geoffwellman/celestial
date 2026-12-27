import { AlertDialog, AlertDialogBackdrop, AlertDialogClose, AlertDialogContent, AlertDialogDescription, AlertDialogTitle } from "@ui-sdk/react/alert-dialog"
import { Button } from "@ui-sdk/react/button"
import { Textarea } from "@ui-sdk/react/textarea"
import { Toggle, ToggleGroup } from "@ui-sdk/react/toggle"
import { useEffect, useState } from "react"
import { Attach, type Open } from "../attach"
import { sendControl, type Agent, type AgentLoop, type Home, type Sent } from "../api"
import { NO_ANSWER, failedWords, usePress } from "../press"
import { copiedLine, heldWhile } from "../copied"
import { ago, resetAt, untilAt } from "../format"
import { ListDetail, type Row } from "../listDetail"
import { Link, hrefFor, navigate, useLocation } from "../router"

const ROLE: Record<Agent["role"], string> = {
  "product agent": "orchestrator",
  "workspace agent": "workspace agent",
  lane: "lane",
  reviewer: "reviewer",
  QA: "QA",
  lead: "lead",
  core: "core",
  "team member": "team member",
}

// the box's words for a state: a blocked agent needs the owner, and an error says so
function stateOf(a: Agent): { words: string; tone: "ok" | "warn" | "bad" | "mute" } {
  if (a.error) return { words: "error", tone: "bad" }
  if (a.status === "working") return { words: "working", tone: "ok" }
  if (a.status === "blocked") return { words: "waiting on you", tone: "warn" }
  if (a.status === "idle" || a.status === "done") return { words: "idle", tone: "mute" }
  return { words: a.status || "unknown", tone: "mute" }
}

const roleOf = (a: Agent) => (a.class === "long-lived" ? "long-lived" : ROLE[a.role])
const productOf = (a: Agent) => a.product ?? "box"
const keyOf = (a: Agent) => `${a.ws}/${a.name}`
// the box's own agents (core, team members) answer to the box, not to a workspace
const scopeOf = (a: Agent) => (a.ws === "box" ? {} : { ws: a.ws })

// What the agent is doing: its PR or branch, else the last message it sent to anyone. A tool it ran is never its doing.
export function doingOf(a: Agent, recent: Recent | null) {
  if (a.role === "reviewer" || a.role === "QA") return a.pr ? `Reviewing ${a.repo}#${a.pr}${a.title ? `: ${a.title}` : ""}` : "Reviewing a PR"
  if (a.branch) return `On ${a.branch}${a.pr ? `, ${a.repo}#${a.pr}` : ""}`
  if (recent === null) return "Reading its conversation."
  if (recent.said) return `Its last message: ${recent.said}`
  if (recent.lines.length) return "No message from it in its recent conversation."
  return recent.note ?? "Nothing in its conversation yet."
}

// A model's name as the page shows it: a gateway route's last part (celgw/omp/claude-opus-5-5 is claude-opus-5-5).
// The route itself is shown only in the detail, as the Route line.
export const modelName = (model: string) => model.split("/").pop() || model

// The loop an agent has on, as its row says it: until when a bounded loop ends, how often it ran (an accident repeats its
// message; a wish runs its request), what it cost, and when the look only read part of it. Pure: the clock is `now`.
export function loopLine(loop: AgentLoop, now = Date.now()): string {
  const head = ["Loop on", loop.kind === "accident" ? "by accident" : "", loop.until ? `until ${untilAt(loop.until, now)}` : ""]
    .filter(Boolean)
    .join(" ")
  const count = loop.kind === "accident" ? `${loop.runs} repeats` : `${loop.runs} ${loop.runs === 1 ? "run" : "runs"}`
  const partial = loop.partial ? ", counted from the look's first read" : ""
  return `${head}, ${count}, $${loop.cost.toFixed(2)}${partial}`
}

function runsOn(a: Agent) {
  const host = a.sandbox ? `sandbox ${a.sandbox}` : a.host === "box" ? "the box" : "host not reported"
  // a Rex window is named by the label its product's session was opened under, never by its id
  const where = a.pane ? "a Herdr pane" : a.rex_window ? (a.rex_host ? `Rex window in "${a.rex_host}"` : "a Rex window") : null
  return [a.runtime ?? "runtime not reported", a.model ? modelName(a.model) : "model not reported", host, where].filter(Boolean).join(" · ")
}

// where a Rex agent's terminal is, named: its session, its window and the block the command focuses
function placeOf(a: Agent, open: Open) {
  const block = open.target?.split("/").pop()
  const window = a.rex_host ? `window "${a.rex_host}"` : "its Rex window"
  return `${a.name} is in ${open.app} session ${a.rex_session ?? "not recorded"}, ${window}, block ${block ?? "not recorded"}.`
}

function billsOf(a: Agent) {
  if (!a.pool) return "no gateway pool is set for its workspace"
  return a.pool_applied ? `${a.pool} pool` : `${a.pool} pool, not applied yet: every agent can use every account`
}

// THE WORDS OF THE RECENT FEED: the last few things an agent's conversation shows, newest first
interface TailEvent {
  kind: string
  text?: string
  tool?: string | { name?: string; summary?: string; isError?: boolean }
}
interface Recent {
  lines: string[]
  // the last message the agent sent, as one plain line; null when its conversation has none
  said: string | null
  note: string | null
}

// A message's first line as the page shows it: markdown's marks taken out (a bold or code span keeps its words, a link its
// text, a heading or list marker goes), so no asterisks, backticks or brackets reach the page.
export function plainLine(text: string): string {
  const line = text.split("\n").find((l) => l.trim()) ?? ""
  return line
    .replace(/^\s{0,3}#{1,6}\s+/, "")
    .replace(/^\s{0,3}(?:>\s?|[-*+]\s+|\d+[.)]\s+)/, "")
    .replace(/!\[([^\]]*)\]\([^)]*\)/g, "$1")
    .replace(/\[([^\]]*)\]\([^)]*\)/g, "$1")
    .replace(/`([^`]*)`/g, "$1")
    // emphasis only where it hugs its words, so arithmetic ("2 * 3 * 4"), globs ("*.js") and identifiers
    // ("a_b__c__d") keep their characters
    .replace(/\*\*(?=\S)([^*]*?\S)\*\*/g, "$1")
    .replace(/(^|\W)__(?=\S)([^_]*?\S)__(?=\W|$)/g, "$1$2")
    .replace(/(^|[^\w*])\*(?=\S)([^*\n]*?\S)\*(?=[^\w*]|$)/g, "$1$2")
    .trim()
    .slice(0, 200)
}

// What the agent did, newest first, as its recorded steps say it: a tool step by what it was run on (its recorded summary),
// a message by its first line. A line the feed already shows is not shown again, so a repeated step reads once.
export function recentLines(events: TailEvent[]): string[] {
  const out: string[] = []
  for (let i = events.length - 1; i >= 0 && out.length < 5; i--) {
    const e = events[i]
    let line: string | null = null
    if (e.kind === "tool") {
      const tool = typeof e.tool === "string" ? { name: e.tool } : (e.tool ?? {})
      const what = plainLine(tool.summary ?? tool.name ?? "a tool")
      line = tool.isError ? `failed: ${what}` : `ran ${what}`
    } else if (e.kind === "assistant" && e.text?.trim()) {
      line = plainLine(e.text) || null
    }
    if (line && !out.includes(line)) out.push(line)
  }
  return out
}

// The last message the agent sent, however far back its conversation has it: a tool step after it does not hide it.
export function saidOf(events: TailEvent[]): string | null {
  for (let i = events.length - 1; i >= 0; i--) {
    const e = events[i]
    if (e.kind === "assistant" && e.text?.trim()) {
      const line = plainLine(e.text)
      if (line) return line
    }
  }
  return null
}

// one read of an agent's conversation, and another every 15 s while its detail is open
function useRecent(name: string): Recent | null {
  const [recent, setRecent] = useState<Recent | null>(null)
  useEffect(() => {
    let alive = true
    let timer: ReturnType<typeof setTimeout> | undefined
    const tick = async () => {
      try {
        const response = await fetch(`/api/v2/drive/tail?orch=${encodeURIComponent(name)}`, { headers: { accept: "application/json" } })
        if (!alive) return
        if (response.status === 404) setRecent({ lines: [], said: null, note: "cel has no conversation to read for this agent yet." })
        else if (!response.ok) setRecent({ lines: [], said: null, note: "The conversation did not answer, so its recent activity is unknown." })
        else {
          const data = (await response.json()) as { events?: TailEvent[] }
          const events = data.events ?? []
          const lines = recentLines(events)
          setRecent({ lines, said: saidOf(events), note: lines.length ? null : "Nothing in its conversation yet." })
        }
      } catch {
        if (alive) setRecent({ lines: [], said: null, note: "The conversation did not answer, so its recent activity is unknown." })
      }
      if (alive) timer = setTimeout(tick, 15000)
    }
    void tick()
    return () => {
      alive = false
      clearTimeout(timer)
    }
  }, [name])
  return recent
}

// `held`: why a Restart and a Stop wait, while the roster is a copy: the agent may have ended since. A message goes to a
// mailbox by name, and waits there.
function Detail({ a, held }: { a: Agent; held: string | null }) {
  const state = stateOf(a)
  const { pressing, press } = usePress()
  const [note, setNote] = useState<string | null>(null)
  const [messaging, setMessaging] = useState(false)
  const [text, setText] = useState("")
  // the act the owner is asked to confirm first (core's restart, and a Stop): its title, words, button and what it sends
  const [ask, setAsk] = useState<{ title: string; text: string; confirm: string; body: Record<string, unknown>; doing: string; done: string } | null>(null)
  // what the box's own record of each role allows: a restart for an orchestrator (a product's or the workspace's), lane,
  // lead or core, Talk for the three that talk, Stop for a reviewer (cel's own retirement), and a conversation read for
  // orchestrators, leads and lanes
  const restart = a.role === "product agent" || a.role === "workspace agent" || a.role === "lane" || a.role === "lead" || a.role === "core"
  const stop = a.role === "reviewer" || a.role === "QA"
  const talk = a.role === "product agent" || a.role === "lead" || a.role === "core"
  const recent = useRecent(a.name)

  // one owner act through the dashboard's control path: the words say at once that it is being done, and cel's answer,
  // in its own words, comes after. When cel gives no answer at all the page says it does not know.
  const answer = async (send: () => Promise<Sent>, doing: string, done: string) => {
    setNote(null)
    const pressed = await press(doing, send)
    if (pressed.kind === "busy") return false
    if (pressed.kind === "unknown") {
      setNote(NO_ANSWER)
      return false
    }
    const sent = pressed.sent
    setNote(sent.ok ? done : failedWords(sent))
    return sent.ok
  }
  const act = (body: Record<string, unknown>, doing: string, done: string) => answer(() => sendControl("/api/v2/act", JSON.stringify(body)), doing, done)
  const talkTo = a.role === "lead" ? "lead" : a.role === "core" ? "core" : "orchestrator"
  const restartBody = { action: "orch.restart", target: a.name, args: scopeOf(a) }
  const stopBody = { action: "agent.stop", target: a.name, args: scopeOf(a) }

  return (
    <>
      <div className="muted">
        {productOf(a)} · {roleOf(a)}
      </div>
      <h2 tabIndex={-1} className="ag-title">
        {a.name}
      </h2>
      <dl className="kv ag-facts">
        <dt>State</dt>
        <dd>
          <span className="tag" data-state={state.tone}>
            {state.words}
          </span>
        </dd>
        {a.error && (
          <>
            <dt>Error</dt>
            <dd>{`error since ${resetAt(a.error.since)}: ${a.error.message}`}</dd>
          </>
        )}
        <dt>Doing</dt>
        <dd>{doingOf(a, recent)}</dd>
        <dt>Runs on</dt>
        <dd>{runsOn(a)}</dd>
        {a.model?.includes("/") && (
          <>
            <dt>Route</dt>
            <dd>{a.model}</dd>
          </>
        )}
        <dt>Bills</dt>
        <dd>{billsOf(a)}</dd>
        <dt>Memory</dt>
        <dd>{a.memory_mb != null ? `${a.memory_mb} MB` : a.host === "sandbox" ? "in its sandbox" : "not reported"}</dd>
        <dt>Running</dt>
        <dd>{a.since ? `${ago(a.since)}` : "start not reported"}</dd>
        <dt>Cost</dt>
        <dd>
          cel reports cost per run, not per agent. <Link href={hrefFor("/runs", a.ws === "box" ? "all" : a.ws)}>See its runs</Link>
        </dd>
      </dl>
      <div className="ag-actions" role="group" aria-label={`Actions for ${a.name}`}>
        {a.pane ? (
          <Button aria-disabled={pressing !== null || undefined} onClick={() => void answer(() => sendControl("/api/focus", JSON.stringify({ pane: a.pane })), "Focusing its pane.", "Focused its pane.")}>
            Attach
          </Button>
        ) : a.open ? (
          <Attach agent={a.name} open={a.open} where={placeOf(a, a.open)} />
        ) : (
          <>
            <Button disabled aria-describedby={`ag-attach-${a.name}`}>
              Attach
            </Button>
            <span className="meta" id={`ag-attach-${a.name}`}>
              cel names no terminal for this agent, so there is nothing to attach to.
            </span>
          </>
        )}
        {talk && (
          <Button
            aria-disabled={pressing !== null || undefined}
            onClick={() => navigate(`/talk?to=${talkTo}${a.product && a.ws !== "box" ? `&product=${encodeURIComponent(`${a.ws}/${a.product}`)}` : ""}`)}
          >
            Talk
          </Button>
        )}
        <Button aria-disabled={pressing !== null || undefined} aria-expanded={messaging} onClick={() => setMessaging(!messaging)}>
          Message
        </Button>
        {restart && (
          <Button
            disabled={held !== null}
            aria-disabled={pressing !== null || undefined}
            data-agent-confirm={`Restarts ${a.name} in its saved session`}
            onClick={() =>
              a.role === "core"
                ? setAsk({ title: "Restart core?", text: "Restarts core in its saved session with cel agent restart core.", confirm: "Restart core", body: restartBody, doing: "Restarting core.", done: "Restarted in its saved session." })
                : void act(restartBody, `Restarting ${a.name}.`, "Restarted in its saved session.")
            }
          >
            Restart
          </Button>
        )}
        {stop && (
          <Button
            disabled={held !== null}
            aria-disabled={pressing !== null || undefined}
            data-agent-confirm={`Stops ${a.name}, a PR's reviewer`}
            onClick={() => setAsk({ title: `Stop ${a.name}?`, text: "Stops this PR's reviewer with cel agent stop reviewer.", confirm: "Stop reviewer", body: stopBody, doing: "Stopping its reviewer.", done: "Stopped its reviewer." })}
          >
            Stop
          </Button>
        )}
        {(restart || stop) && held && <span className="meta">{held}</span>}
      </div>
      {messaging && (
        <form
          className="ag-message"
          onSubmit={async (event) => {
            event.preventDefault()
            const body = text.trim()
            if (!body) return
            if (await act({ action: "message", target: a.name, args: { ...scopeOf(a), text: body } }, `Sending to ${a.name}'s inbox.`, `Sent to ${a.name}'s inbox.`)) setText("")
          }}
        >
          <Textarea aria-label={`Message to ${a.name}`} rows={2} autoResize value={text} onValueChange={(value) => setText(value)} />
          <Button type="submit" disabled={!text.trim()} aria-disabled={pressing !== null || undefined} data-agent-confirm={`Sends your message to ${a.name}'s inbox`}>
            Send
          </Button>
        </form>
      )}
      <AlertDialog open={ask !== null} onOpenChange={(open) => !open && setAsk(null)}>
        <AlertDialogBackdrop />
        <AlertDialogContent>
          <div data-slot="stack">
            <AlertDialogTitle>{ask?.title}</AlertDialogTitle>
            <AlertDialogDescription>{ask?.text}</AlertDialogDescription>
          </div>
          <div data-slot="row">
            <AlertDialogClose>Cancel</AlertDialogClose>
            <AlertDialogClose
              data-variant="solid"
              disabled={held !== null}
              onClick={() => {
                const pending = ask
                setAsk(null)
                if (pending) void act(pending.body, pending.doing, pending.done)
              }}
            >
              {ask?.confirm}
            </AlertDialogClose>
          </div>
        </AlertDialogContent>
      </AlertDialog>
      <p role="status" className="meta ag-note">
        {pressing ?? note ?? ""}
      </p>
      <h3 className="ag-recent-h">Recent</h3>
      {recent === null ? (
        <p className="meta">Reading its recent activity.</p>
      ) : recent.note ? (
        <p className="meta">{recent.note}</p>
      ) : (
        <ul className="ag-recent">
          {recent.lines.map((line, i) => (
            <li key={`${i}-${line}`}>{line}</li>
          ))}
        </ul>
      )}
    </>
  )
}

// The agents of one list, each row its state, role, runtime and model; the selected one's detail beside it.
// `asked` is the agent a link named (its key): it is the one shown until he picks another, which onPick is told.
export function AgentsPanel({
  agents,
  held,
  reading,
  unavailable,
  scope,
  asked = null,
  onPick,
}: {
  agents: Agent[]
  held: string | null
  reading: boolean
  unavailable: boolean
  scope: string
  asked?: string | null
  onPick?: () => void
}) {
  const [picked, setPicked] = useState<string | null>(null)
  if (reading) return <p className="empty">Reading the agent roster.</p>
  if (unavailable) return <p className="empty">The agent roster could not be read, so these agents are unknown.</p>
  if (!agents.length) return <p className="empty">No agents {scope} right now.</p>
  const chosen = agents.find((a) => keyOf(a) === (asked ?? picked)) ?? agents[0]
  const rows: Row[] = agents.map((a) => {
    const state = stateOf(a)
    return {
      value: keyOf(a),
      label: a.name,
      content: (
        <>
          <span className="ag-row-head">
            <b>{a.name}</b>
            <span className="tag" data-state={state.tone}>
              {state.words}
            </span>
          </span>
          <span className="meta">
            {roleOf(a)} · {a.runtime ?? "runtime not reported"} · {a.model ? modelName(a.model) : "model not reported"}
          </span>
          {a.loop ? <span className="meta" data-loop>{loopLine(a.loop)}</span> : null}
        </>
      ),
    }
  })
  return (
    <ListDetail
      label={`Agents ${scope}`}
      rows={rows}
      value={keyOf(chosen)}
      onValueChange={(value) => {
        setPicked(value)
        onPick?.()
      }}
      detailLabel={`${chosen.name}, detail`}
      detail={<Detail key={keyOf(chosen)} a={chosen} held={held} />}
    />
  )
}

// THE AGENTS SCREEN: every agent on the box across workspaces, narrowed by the workspace filter and by product.
export function Agents({ ws, home }: { ws: string; home: Home | null }) {
  const [chip, setFilter] = useState("all")
  // a link to one agent (the palette) opens it among all of them, whichever product was chosen before
  const asked = useLocation().query.get("agent")
  const filter = asked ? "all" : chip
  const forget = () => {
    if (asked) navigate(hrefFor("/agents", ws), true)
  }
  if (!home) {
    return (
      <div className="screen agents">
        <h1 tabIndex={-1}>Agents</h1>
        <p className="empty">Reading the agents.</p>
      </div>
    )
  }
  const copied = copiedLine(home, "Reading the agents again; this is the list from", "agents", "fleet")
  const products = [...new Set(home.agents.map(productOf))]
  const shown = filter === "all" ? home.agents : home.agents.filter((a) => productOf(a) === filter)
  return (
    <div className="screen agents">
      <header className="screen-head">
        <h1 tabIndex={-1}>Agents</h1>
        <p className="sub">Every agent on the box: what each is doing, its state, and what it runs on and costs.</p>
        {copied && <p className="meta" role="status">{copied}</p>}
      </header>
      <ToggleGroup
        aria-label="Products"
        className="ag-chips"
        value={[filter]}
        deselectable={false}
        onValueChange={(next) => {
          if (!next[0]) return
          setFilter(next[0])
          forget()
        }}
      >
        <Toggle value="all">All {home.agents.length}</Toggle>
        {products.map((p) => (
          <Toggle key={p} value={p}>
            {p}
          </Toggle>
        ))}
      </ToggleGroup>
      <AgentsPanel
        agents={shown}
        held={heldWhile(home, "agents")}
        // a list from before is shown while it is read again
        reading={home.loading.includes("agents") && !home.agents.length}
        unavailable={home.unavailable.includes("agents")}
        scope={ws === "all" ? (filter === "all" ? "on this box" : `in ${filter}`) : `in ${ws}`}
        asked={asked}
        onPick={() => {
          setFilter(filter)
          forget()
        }}
      />
    </div>
  )
}
