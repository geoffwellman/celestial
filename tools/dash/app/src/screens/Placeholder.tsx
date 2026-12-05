import { Button } from "@ui-sdk/react/button"
import type { Feed } from "../api"
import { plural } from "../format"

const COPY: Record<string, { title: string; body: string }> = {
  "/pipelines": {
    title: "Pipelines",
    body: "Each product's pipeline: its steps, who owns each one, and what one step hands the next. This screen arrives with the pipeline editor.",
  },
  "/runs": {
    title: "Runs",
    body: "Every run moving through a pipeline, with its step strip and the working agent's terminal beside it. This screen arrives with the run view.",
  },
  "/decisions": {
    title: "Decisions",
    body: "One card per decision: what happened, the choice, what each option does and what happens if you leave it. This screen becomes the decisions inbox next; until then, answer them on the classic dashboard.",
  },
  "/risk": {
    title: "Risk checkpoint",
    body: "The checkpoint's calls on every PR and its progress toward landing on its own. This screen arrives with the checkpoint record.",
  },
}

export function Placeholder({ path, feed }: { path: string; feed: Feed; ws: string }) {
  const copy = COPY[path]
  const needs = feed.data?.needsYou ?? null
  return (
    <div className="screen placeholder">
      <h1 tabIndex={-1}>{copy.title}</h1>
      <p>{copy.body}</p>
      {path === "/decisions" && (
        <>
          {needs && (
            <p className="lead">
              {needs.total ? `${plural(needs.total, "decision")} ${needs.total === 1 ? "needs" : "need"} you` : "Nothing needs you"}
              {needs.urgent > 0 && `, ${needs.urgent} urgent`}.
            </p>
          )}
          <Button render={<a href="/classic" />}>Answer them in Classic</Button>
        </>
      )}
    </div>
  )
}
