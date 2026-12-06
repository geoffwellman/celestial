const COPY: Record<string, { title: string; body: string }> = {
  "/pipelines": {
    title: "Pipelines",
    body: "Each product's pipeline: its steps, who owns each one, and what one step hands the next. This screen arrives with the pipeline editor.",
  },
  "/runs": {
    title: "Runs",
    body: "Every run moving through a pipeline, with its step strip and the working agent's terminal beside it. This screen arrives with the run view.",
  },
  "/risk": {
    title: "Risk checkpoint",
    body: "The checkpoint's calls on every PR and its progress toward landing on its own. This screen arrives with the checkpoint record.",
  },
}

export function Placeholder({ path }: { path: string }) {
  const copy = COPY[path]
  return (
    <div className="screen placeholder">
      <h1 tabIndex={-1}>{copy.title}</h1>
      <p>{copy.body}</p>
    </div>
  )
}
