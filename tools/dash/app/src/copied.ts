import { clock } from "./format"

const SOURCE: Record<string, string> = {
  agents: "the agent roster",
  fleet: "cel fleet",
  decisions: "decisions",
  prs: "open PRs",
  approvals: "review approvals",
  usage: "usage",
  runs: "runs",
  pipelines: "pipelines",
  accounts: "accounts",
  shared: "shared agents",
  talk: "talk",
}
// a source read per repo or workspace is named with it: "prs:widget" is "open PRs of widget"
export function sourceName(s: string): string {
  const cut = s.indexOf(":")
  const kind = cut < 0 ? s : s.slice(0, cut)
  return SOURCE[kind] ? (cut < 0 ? SOURCE[kind] : `${SOURCE[kind]} of ${s.slice(cut + 1)}`) : s
}

// AN ANSWER SAVED BEFORE THE DASHBOARD RESTARTED (b108): all of it while `saved`, then only the parts in `from_copy`, each
// until it is read. `as_of` is when it was read. What a page shows of it is always given with that time.
export interface Copied {
  saved?: boolean
  as_of?: string | null
  from_copy?: string[]
  // a live read that failed after the copy: the time of the last good answer (the copy stands)
  last_good_as_of?: string | null
}
// a part is asked for by its kind ("runs": any workspace's) or whole ("runs:alpha": that one's)
const partsOf = (d: Copied, parts: string[]) => (d.from_copy ?? []).filter((f) => !parts.length || parts.includes(f) || parts.includes(f.split(":")[0]))

// when these parts (none given: any part) were read, while one of them still comes from the copy; null once they are live
export function copiedAt(d: Copied | null | undefined, ...parts: string[]): string | null {
  return d?.as_of && (d.saved || partsOf(d, parts).length) ? d.as_of : null
}

// the line a page says it in: `whole` is its own words for the whole copy, and else the parts are named
export const copiedLine = (d: Copied | null | undefined, whole: string, ...parts: string[]) => copiedOnce(whole, [d, ...parts])

// the same for a page that draws several feeds: one line, with the OLDEST time any of them is from, so nothing on the page
// is older than the line says. (A figure beside others may carry its own time in its own words: a balance, a pool's usage, a
// step's shared agent. Those lines name the one thing they date.)
export function copiedOnce(whole: string, ...feeds: [Copied | null | undefined, ...string[]][]): string | null {
  const from = feeds.flatMap(([d, ...parts]) => {
    const at = copiedAt(d, ...parts)
    return d && at ? [{ at, saved: !!d.saved, parts: partsOf(d, parts) }] : []
  })
  if (!from.length) return null
  const at = clock(from.map((f) => f.at).sort()[0])
  if (from.some((f) => f.saved)) return `${whole} ${at}.`
  return `Still reading ${from.flatMap((f) => f.parts).map(sourceName).join(", ")}; shown from ${at}.`
}

// THE WORDS A COPY IS SAID IN, one set for every page (b272): the box is read again and the copy's time; a read that failed after
// the copy, with the time of the last good answer; and why an action on a copy waits. No page words these itself.
export const COPY_WORDS = {
  reading: "Reading the box again; this is the answer from",
  failed: "A read failed; the last good answer is from",
  held: "Waits until the box is read again.",
}
// the line a page shows of its copy: the failed read with its time when one failed, else the copy's time while the box is read
// again; null once the answer is live
export function copyNote(d: Copied | null | undefined, ...parts: string[]): string | null {
  if (d?.last_good_as_of) return `${COPY_WORDS.failed} ${clock(d.last_good_as_of)}.`
  return copiedLine(d, COPY_WORDS.reading, ...parts)
}
// why an action waits: the words while the answer it would act on is a copy (null once live)
export const heldWhile = (d: Copied | null | undefined, ...parts: string[]): string | null => (copiedAt(d, ...parts) ? COPY_WORDS.held : null)

// its age in seconds, for a count that shows how old it is
export const copiedAge = (at: string | null) => (at ? Math.max(0, Math.round((Date.now() - Date.parse(at)) / 1000)) : null)
