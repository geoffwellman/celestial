const COPY: Record<string, { title: string; body: string }> = {
  "/pipelines": {
    title: "Pipelines",
    body: "Each product's pipeline: its steps, who owns each one, and what one step hands the next. This screen arrives with the pipeline editor.",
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
