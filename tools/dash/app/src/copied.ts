import { clock } from "./format"

const SOURCE: Record<string, string> = {
  agents: "the agent roster",
  fleet: "cel fleet",
  decisions: "decisions",
  prs: "open PRs",
  approvals: "review approvals",
  usage: "usage",
}
export const sourceName = (s: string) => (s.startsWith("prs:") ? `open PRs of ${s.slice(4)}` : SOURCE[s] ?? s)

// AN ANSWER SAVED BEFORE THE DASHBOARD RESTARTED (b108): all of it while `saved`, then only the parts in `from_copy`, each
// until it is read. `as_of` is when it was read. What a page shows of it is always given with that time.
export interface Copied {
  saved?: boolean
  as_of?: string
  from_copy?: string[]
}
const partsOf = (d: Copied, parts: string[]) => (d.from_copy ?? []).filter((f) => !parts.length || parts.includes(f.split(":")[0]))

// when these parts (none given: any part) were read, while one of them still comes from the copy; null once they are live
export function copiedAt(d: Copied | null | undefined, ...parts: string[]): string | null {
  return d?.as_of && (d.saved || partsOf(d, parts).length) ? d.as_of : null
}

// the line a page says it in: `whole` is its own words for the whole copy, and else the parts are named
export function copiedLine(d: Copied | null | undefined, whole: string, ...parts: string[]): string | null {
  const at = copiedAt(d, ...parts)
  if (!d || !at) return null
  return d.saved ? `${whole} ${clock(at)}.` : `Still reading ${partsOf(d, parts).map(sourceName).join(", ")}; shown from ${clock(at)}.`
}

// its age in seconds, for a count that shows how old it is
export const copiedAge = (at: string | null) => (at ? Math.max(0, Math.round((Date.now() - Date.parse(at)) / 1000)) : null)
