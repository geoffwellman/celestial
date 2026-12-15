import { Button } from "@ui-sdk/react/button"
import { Dialog, DialogBackdrop, DialogContent, DialogDescription, DialogTitle } from "@ui-sdk/react/dialog"
import { useState } from "react"
import { sendControl, type PullRequest } from "./api"
import { plural } from "./format"

// What cel said about one PR the dialog sent to land: cel's words, as they came back.
interface Landing {
  ws: string
  ref: string
  ok: boolean
  said: string
}

type Phase = { kind: "ask" } | { kind: "landing" } | { kind: "done"; results: Landing[] } | { kind: "failed"; text: string }

// Why an approved PR is not offered: its checks are not green at its head.
type NotGreen = Exclude<PullRequest["checks"], "green">
const HELD: Record<NotGreen, string> = {
  failing: "its checks failed",
  pending: "its checks are still running",
  none: "it has no checks to be green",
  unknown: "its checks could not be read",
}

// Land all approved: the PRs the page showed as approved at their head with their checks green,
// one `cel pr land` each, in turn. An approved PR whose checks are not green is named, with why,
// and not sent. The dialog names them first and reports cel's words for each after.
export function LandAll({ open, onOpenChange, prs, title = "Land all approved" }: { open: boolean; onOpenChange: (open: boolean) => void; prs: PullRequest[]; title?: string }) {
  const approved = prs.filter((p) => p.review === "APPROVED")
  const offered = approved.filter((p) => p.checks === "green")
  const held = approved.filter((p): p is PullRequest & { checks: NotGreen } => p.checks !== "green")
  const refs = offered.map((p) => `${p.repo}#${p.number}`)
  const [phase, setPhase] = useState<Phase>({ kind: "ask" })

  const change = (next: boolean) => {
    if (phase.kind === "landing") return
    if (!next) setPhase({ kind: "ask" })
    onOpenChange(next)
  }

  const land = async () => {
    setPhase({ kind: "landing" })
    try {
      const sent = await sendControl("/api/actions/land-all", JSON.stringify({ prs: offered.map((p) => ({ ws: p.ws, repo: p.repo, number: p.number })) }))
      if (!sent.ok) return setPhase({ kind: "failed", text: sent.text || String(sent.status) })
      const body = JSON.parse(sent.text) as { results: Landing[] }
      setPhase({ kind: "done", results: body.results })
    } catch (error) {
      setPhase({ kind: "failed", text: error instanceof Error ? error.message : String(error) })
    }
  }

  return (
    <Dialog open={open} onOpenChange={change}>
      <DialogBackdrop />
      <DialogContent className="action-dialog">
        <DialogTitle>{title}</DialogTitle>
        <DialogDescription>
          {phase.kind === "done"
            ? "What cel said for each PR:"
            : offered.length
              ? `This lands ${plural(offered.length, "PR")} one at a time, each one only if cel finds it approved at its head with its checks green: ${refs.join(", ")}.`
              : "No PR is approved at its head with its checks green right now, so there is nothing to land."}
        </DialogDescription>
        {phase.kind === "ask" && held.length > 0 && (
          <ul aria-label="Approved, not offered">
            {held.map((p) => (
              <li key={`${p.ws}/${p.repo}#${p.number}`}>
                {p.repo}#{p.number}: {HELD[p.checks]}
              </li>
            ))}
          </ul>
        )}
        {phase.kind === "landing" && <p aria-live="polite">Landing, one PR at a time.</p>}
        {phase.kind === "done" && (
          <ul aria-label="Results">
            {phase.results.map((r) => (
              <li key={`${r.ws}/${r.ref}`}>
                {r.ref}: {r.ok ? "Landed" : "Not landed"}{r.said ? ` - ${r.said}` : ""}
              </li>
            ))}
          </ul>
        )}
        {phase.kind === "failed" && <p role="alert">Nothing was landed: {phase.text}</p>}
        <div className="actions">
          {phase.kind === "ask" && (
            <>
              <Button onClick={() => change(false)}>Cancel</Button>
              <Button className="primary" disabled={!offered.length} data-agent-confirm={`Lands ${plural(offered.length, "PR")} with cel pr land`} onClick={() => void land()}>
                Land {plural(offered.length, "PR")}
              </Button>
            </>
          )}
          {(phase.kind === "done" || phase.kind === "failed") && <Button onClick={() => change(false)}>Close</Button>}
        </div>
      </DialogContent>
    </Dialog>
  )
}
