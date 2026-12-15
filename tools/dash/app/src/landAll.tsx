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

// Land all approved: the PRs the page showed as approved at their head, one `cel pr land`
// each, in turn. The dialog names them first and reports cel's words for each after.
export function LandAll({ open, onOpenChange, prs, title = "Land all approved" }: { open: boolean; onOpenChange: (open: boolean) => void; prs: PullRequest[]; title?: string }) {
  const approved = prs.filter((p) => p.review === "APPROVED")
  const refs = approved.map((p) => `${p.repo}#${p.number}`)
  const [phase, setPhase] = useState<Phase>({ kind: "ask" })

  const change = (next: boolean) => {
    if (phase.kind === "landing") return
    if (!next) setPhase({ kind: "ask" })
    onOpenChange(next)
  }

  const land = async () => {
    setPhase({ kind: "landing" })
    try {
      const sent = await sendControl("/api/actions/land-all", JSON.stringify({ prs: approved.map((p) => ({ ws: p.ws, repo: p.repo, number: p.number })) }))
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
            : approved.length
              ? `This lands ${plural(approved.length, "PR")} one at a time, each one only if cel finds it approved at its head with its checks green: ${refs.join(", ")}.`
              : "No PR is approved at its head right now, so there is nothing to land."}
        </DialogDescription>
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
              <Button className="primary" disabled={!approved.length} data-agent-confirm={`Lands ${plural(approved.length, "PR")} with cel pr land`} onClick={() => void land()}>
                Land {plural(approved.length, "PR")}
              </Button>
            </>
          )}
          {(phase.kind === "done" || phase.kind === "failed") && <Button onClick={() => change(false)}>Close</Button>}
        </div>
      </DialogContent>
    </Dialog>
  )
}
