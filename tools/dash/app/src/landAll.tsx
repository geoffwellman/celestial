import { Button } from "@ui-sdk/react/button"
import { Dialog, DialogBackdrop, DialogContent, DialogDescription, DialogTitle } from "@ui-sdk/react/dialog"
import { useEffect, useState } from "react"
import { sendControl, type PullRequest } from "./api"
import { clock, plural } from "./format"
import { NOT_SURE_LANDED, failedWords, usePress } from "./press"

// One PR of a Land all as the server keeps it: waiting its turn, landing now, landed or refused, with cel's words; not
// known, when cel got no answer to the merge and could not read the PR back; merged, but not shown to be the head that
// was checked; or held, not started because of another PR of its repo that `said` names.
interface Landing {
  ws: string
  ref: string
  state: "waiting" | "landing" | "landed" | "refused" | "unknown" | "merged" | "held"
  said: string
}

// The dashboard's one Land all, running or the last one done (tools/dash/actions.mjs). It lands on the server,
// whatever becomes of the page that asked, so the dialog reads it there: while it runs, and when reopened.
interface LandRun {
  started: string
  finished: string | null
  done: boolean
  prs: Landing[]
}

const LAND = "/api/actions/land-all"
const POLL_MS = 1000
// a landing not known when its run ended: the server reads the PR again at most this often, so the page asks as often
const DOUBT_MS = 15000

// Why an approved PR is not offered: its checks are not green at its head.
type NotGreen = Exclude<PullRequest["checks"], "green">
const HELD: Record<NotGreen, string> = {
  failing: "its checks failed",
  pending: "its checks are still running",
  none: "it has no checks to be green",
  unknown: "its checks could not be read",
}

// A landed PR's line is cel's own, which names it ("landed widget#7 on alpha/widget ..."); a refusal is cel's words
// after ours, since cel's ("#9 is not approved ...") does not name the repo.
function lineOf(p: Landing, done: boolean) {
  if (p.state === "landed") return p.said || `landed ${p.ref}`
  if (p.state === "refused") return `${p.ref}: not landed${p.said ? ` - ${p.said}` : ""}`
  if (p.state === "landing") return `${p.ref}: landing now`
  if (p.state === "unknown")
    return done
      ? `${p.ref}: not sure it landed - the merge got no answer and reading the PR did not settle it. Look at the PR before you land it again.`
      : `${p.ref}: not sure it landed - the merge got no answer. Reading the PR until it is known.`
  if (p.state === "merged") return `${p.ref}: merged, but look at it - ${p.said}`
  if (p.state === "held") return `${p.ref}: ${done ? "not started" : "held"} - ${p.said}`
  return `${p.ref}: waiting its turn`
}

function Lines({ label, run }: { label: string; run: LandRun }) {
  return (
    <ul aria-label={label}>
      {run.prs.map((p) => (
        <li key={`${p.ws}/${p.ref}`}>{lineOf(p, run.done)}</li>
      ))}
    </ul>
  )
}

// The PR's own page, for a landing of it that is not known: the same words as the dialog, until the server has read what
// became of it. `closed` is bumped as the page's Land dialog closes, so a landing just made is looked at.
export function LandDoubt({ ws, pr, closed }: { ws: string; pr: string; closed: number }) {
  const [line, setLine] = useState<string | null>(null)
  useEffect(() => {
    let alive = true
    let timer: ReturnType<typeof setTimeout> | undefined
    let doubted = false
    const tick = async () => {
      let again = doubted
      try {
        const response = await fetch(LAND, { headers: { accept: "application/json" } })
        if (response.ok) {
          const { run } = (await response.json()) as { run: LandRun | null }
          const mine = run?.prs.find((p) => p.ws === ws && p.ref === pr)
          if (!alive) return
          if (run && mine?.state === "unknown") doubted = true
          setLine(run && mine && doubted ? lineOf(mine, run.done) : null)
          again = mine?.state === "unknown"
        }
      } catch {
        // the line stands, and a doubted landing is asked about again
      }
      if (alive && again) timer = setTimeout(tick, DOUBT_MS)
    }
    void tick()
    return () => {
      alive = false
      clearTimeout(timer)
    }
  }, [ws, pr, closed])
  return line ? <p role="status">{line}</p> : null
}

// Land all approved: the PRs the page showed as approved at their head with their checks green, one `cel pr land`
// each, in turn, on the server. An approved PR whose checks are not green is named, with why, and not sent. While
// a Land all runs the dialog shows each PR's result as it comes, and offers no second one; reopened later it shows
// what the last one landed and what it did not.
// `waits`: why nothing lands yet, while the page's list is a copy (copied.ts). Every page says it, so a dialog left open
// across a restart waits too.
export function LandAll({ open, onOpenChange, prs, title = "Land all approved", waits }: { open: boolean; onOpenChange: (open: boolean) => void; prs: PullRequest[]; title?: string; waits: string | null }) {
  const approved = prs.filter((p) => p.review === "APPROVED")
  const offered = approved.filter((p) => p.checks === "green")
  const held = approved.filter((p): p is PullRequest & { checks: NotGreen } => p.checks !== "green")
  const refs = offered.map((p) => `${p.repo}#${p.number}`)
  // the server's run: undefined until read, null when none ran since the dashboard started
  const [run, setRun] = useState<LandRun | null | undefined>(undefined)
  const [unread, setUnread] = useState<string | null>(null)
  // this opening started or joined the run shown, so it shows that run alone
  const [following, setFollowing] = useState(false)
  const [failed, setFailed] = useState<string | null>(null)
  // cel gave no answer to the last Land all press: it is not known whether it landed anything
  const [unknown, setUnknown] = useState(false)
  const { pressing, press } = usePress()
  // bumped to read the run again at once (after a Land all starts or is refused for a running one)
  const [reads, setReads] = useState(0)

  useEffect(() => {
    if (!open) return
    let alive = true
    let timer: ReturnType<typeof setTimeout> | undefined
    const tick = async () => {
      let again = true
      let pause = POLL_MS
      try {
        const response = await fetch(LAND, { headers: { accept: "application/json" } })
        if (!response.ok) throw new Error(`${response.status} ${(await response.text()).slice(0, 120)}`)
        const { run: next } = (await response.json()) as { run: LandRun | null }
        if (!alive) return
        setRun(next)
        setUnread(null)
        const doubted = !!next?.prs.some((p) => p.state === "unknown")
        again = !!next && (!next.done || doubted)
        if (next?.done) pause = DOUBT_MS
      } catch (error) {
        if (!alive) return
        setUnread(error instanceof Error ? error.message : String(error))
      }
      if (alive && again) timer = setTimeout(tick, pause)
    }
    void tick()
    return () => {
      alive = false
      clearTimeout(timer)
    }
  }, [open, reads])

  const change = (next: boolean) => {
    if (!next) {
      setFollowing(false)
      setFailed(null)
    }
    onOpenChange(next)
  }

  // the words say at once that cel is landing them; cel's own line comes with its answer
  const land = async () => {
    setFailed(null)
    setUnknown(false)
    const body = JSON.stringify({ prs: offered.map((p) => ({ ws: p.ws, repo: p.repo, number: p.number })) })
    const pressed = await press(`Landing ${plural(offered.length, "PR")}.`, () => sendControl(LAND, body))
    if (pressed.kind === "busy") return
    if (pressed.kind === "unknown") {
      setUnknown(true)
      setReads((n) => n + 1)
      return
    }
    const sent = pressed.sent
    // a refusal is cel's words, and the run is read again: a run already landing is refused with its progress in the words
    if (sent.unknown) {
      setUnknown(true)
      setReads((n) => n + 1)
    } else if (!sent.ok) {
      setFailed(failedWords(sent, "land"))
      setReads((n) => n + 1)
    } else {
      // the server's own answer to its own route: the run it started
      try {
        const started = JSON.parse(sent.text) as { run: LandRun }
        setRun(started.run)
        setFollowing(true)
        setReads((n) => n + 1)
      } catch {
        setUnknown(true)
        setReads((n) => n + 1)
      }
    }
  }

  const running = !!run && !run.done
  const shown = run && (running || following) ? run : null
  // a refused Land all keeps the confirm, so it can be sent again
  const asking = !shown

  return (
    <Dialog open={open} onOpenChange={change}>
      <DialogBackdrop />
      <DialogContent className="action-dialog">
        <DialogTitle>{title}</DialogTitle>
        <DialogDescription>
          {running
            ? `Landing one PR at a time, started ${clock(run.started)}. It goes on if you close this or the connection drops; a dashboard restart stops it, the PR it is landing included.`
            : shown
              ? "What cel said for each PR:"
              : offered.length
                ? `This lands ${plural(offered.length, "PR")} one at a time, each one only if cel finds it approved at its head with its checks green: ${refs.join(", ")}.`
                : "No PR is approved at its head with its checks green right now, so there is nothing to land."}
        </DialogDescription>
        {shown && <Lines label="Results" run={shown} />}
        {asking && held.length > 0 && (
          <ul aria-label="Approved, not offered">
            {held.map((p) => (
              <li key={`${p.ws}/${p.repo}#${p.number}`}>
                {p.repo}#{p.number}: {HELD[p.checks] ?? HELD.unknown}
              </li>
            ))}
          </ul>
        )}
        {asking && run?.done && (
          <>
            <p>The last Land all, started {clock(run.started)}:</p>
            <Lines label="The last Land all" run={run} />
          </>
        )}
        {unread && (
          <p role="status">
            The dashboard did not answer ({unread}). Trying again.
          </p>
        )}
        {asking && waits && <p role="status">{waits}</p>}
        {pressing && <p role="status">{pressing}</p>}
        {unknown && <p role="status">{NOT_SURE_LANDED}</p>}
        {failed && <p role="alert">Nothing was landed: {failed}</p>}
        <div className="actions">
          {asking ? (
            <>
              <Button onClick={() => change(false)}>Cancel</Button>
              <Button
                className="primary"
                disabled={!offered.length || run === undefined || waits !== null}
                aria-disabled={pressing !== null || undefined}
                data-agent-confirm={`Lands ${plural(offered.length, "PR")} with cel pr land`}
                onClick={() => void land()}
              >
                Land {plural(offered.length, "PR")}
              </Button>
            </>
          ) : (
            <Button onClick={() => change(false)}>Close</Button>
          )}
        </div>
      </DialogContent>
    </Dialog>
  )
}
