import { Button } from "@ui-sdk/react/button"
import { Component, createContext, useEffect, useRef, type ReactNode } from "react"
import { CopyCommand } from "./attach"
import { meta, sendControl } from "./api"
import { dayTime } from "./format"

// THE BOUNDARY: what a page, a row or detail of a list, or a piece of the shell draws in place of itself when its own drawing
// throws. Everything else on the dashboard keeps working. A new answer (the data it draws) draws it again, once; Try again is one
// attempt. Each break is reported to the server once for the life of the page: the page, the record's id where there is one,
// and the error's type and place. Never the record's text.

// The error's words can carry a record's own text (a JSON parse error quotes its input), so only the engine's own errors
// keep their first line: they name code, not data. Any other error is cut to its type and where it happened.
const WORDS_NAME_CODE = new Set(["TypeError", "ReferenceError", "RangeError"])
export interface Fault {
  type: string
  line: string
}
export function faultOf(error: unknown): Fault {
  if (!(error instanceof Error)) return { type: "thrown value", line: "" }
  const type = /^[A-Za-z]{1,40}$/.test(error.name) ? error.name : "Error"
  const first = String(error.message).split("\n")[0].replace(/[\x00-\x1f\x7f-\x9f]/g, "")
  return { type, line: WORDS_NAME_CODE.has(type) ? first.slice(0, 200) : "" }
}

// A page's place in the router, read by every boundary under it, so a report names the page.
export const PageContext = createContext("")

// one report per break, for the life of the page: a retry of the same break is not sent again
const reported = new Set<string>()
export function forgetBreaks() {
  reported.clear()
}
function report(at: string, where: string, id: string, fault: Fault) {
  // the shell's own break is above every page, so the address names it
  const page = at || location.pathname
  const key = [page, id, fault.type, where].join("\u0001")
  if (reported.has(key)) return
  reported.add(key)
  sendControl("/api/client-log", JSON.stringify({ event: "break", page, id, type: fault.type, place: where }), true).catch(() => undefined)
}

export interface Broken {
  fault: Fault
  where: string
  at: number
  retry: () => void
}
interface Props {
  where: string
  id?: string
  answer?: unknown
  fallback: (broken: Broken) => ReactNode
  children?: ReactNode
}
interface State {
  answer: unknown
  failed: { error: unknown; at: number } | null
}

export class Boundary extends Component<Props, State> {
  static contextType = PageContext
  declare context: string
  state: State = { answer: this.props.answer, failed: null }

  // a new answer clears a failure, so the drawing is tried again once; the same answer never does
  static getDerivedStateFromProps(props: Props, state: State): Partial<State> | null {
    return Object.is(props.answer, state.answer) ? null : { answer: props.answer, failed: null }
  }
  static getDerivedStateFromError(error: unknown): Partial<State> {
    return { failed: { error, at: Date.now() } }
  }
  componentDidCatch(error: unknown) {
    report(this.context, this.props.where, this.props.id ?? "", faultOf(error))
  }
  render() {
    const { failed } = this.state
    if (!failed) return this.props.children
    return this.props.fallback({
      fault: faultOf(failed.error),
      where: this.props.where,
      at: failed.at,
      retry: () => this.setState({ failed: null }),
    })
  }
}

// A read of one record that the list's own steps make (sorting, grouping, counting): a value that throws there is the
// fallback for that record, and nothing else in the list is affected.
export function hold<T>(read: () => T, fallback: T): T {
  try {
    return read()
  } catch {
    return fallback
  }
}

// A list as a list: an answer that holds something else in its place holds none.
export const listOf = <T,>(value: T[] | null | undefined): T[] => (Array.isArray(value) ? value : [])

// The records a list can use: those whose reads in its steps do not throw. The others are drawn as one line each, by id.
export function split<T>(records: readonly T[], read: (record: T) => unknown): { sound: T[]; broken: T[] } {
  const sound: T[] = []
  const broken: T[] = []
  for (const record of records) {
    try {
      read(record)
      sound.push(record)
    } catch {
      broken.push(record)
    }
  }
  return { sound, broken }
}

// The version the page is: the update note when there is one, else the build.
const versionOf = () => meta("cel-update") || meta("cel-build") || "not known"

// The words a page's copy holds, for the builder: the page, the time, the version and the first line of the error.
export function briefOf(page: string, heading: string, broken: Broken) {
  return [
    "Celestial dashboard: a page could not be drawn.",
    `Page: ${heading} (${page})`,
    `Time: ${dayTime(broken.at)}`,
    `Version: ${versionOf()}`,
    `Error: ${broken.fault.type} in ${broken.where}${broken.fault.line ? `: ${broken.fault.line}` : ""}`,
  ].join("\n")
}

// A page that could not be drawn: it keeps its heading (focus goes there on a page change), says so, and offers Try again,
// another page from the rail, and the words to send the builder.
export function PageBroken({ heading, page, broken }: { heading: string; page: string; broken: Broken }) {
  return (
    <section className="screen broken">
      <header className="screen-head">
        <h1 tabIndex={-1}>{heading}</h1>
      </header>
      <p role="alert">This page could not be drawn. The rest of the dashboard still works.</p>
      <p>
        <Button onClick={broken.retry}>Try again</Button> or open another page from the menu.
      </p>
      <p className="meta">If it keeps happening, copy this and send it to the builder:</p>
      <CopyCommand command={briefOf(page, heading, broken)} label="Copy for the builder" />
    </section>
  )
}

// The shell itself could not be drawn, so there is no rail and no page. Its feeds stopped with it: it is drawn again by itself
// every half minute, as a new answer would, and at once by Try again.
const SHELL_AGAIN_MS = 30_000
export function AllBroken({ broken }: { broken: Broken }) {
  const retry = useRef(broken.retry)
  retry.current = broken.retry
  useEffect(() => {
    const t = setTimeout(() => retry.current(), SHELL_AGAIN_MS)
    return () => clearTimeout(t)
  }, [])
  return (
    <main className="screen broken">
      <header className="screen-head">
        <h1 tabIndex={-1}>Celestial</h1>
      </header>
      <p role="alert">The dashboard could not be drawn. It tries again by itself every 30 seconds.</p>
      <p>
        <Button onClick={broken.retry}>Try again</Button>
      </p>
      <p className="meta">If it keeps happening, copy this and send it to the builder:</p>
      <CopyCommand command={briefOf(location.pathname, "Celestial", broken)} label="Copy for the builder" />
    </main>
  )
}

// A piece of the shell that could not be drawn: a line in its place
export function ShellBroken({ what }: { what: string }) {
  return (
    <p role="status" className="meta">
      {what} could not be drawn.
    </p>
  )
}

// A row of a list that could not be drawn: one line with its id. A row in a list of options is itself the keyboard stop.
export function RowBroken({ id, reachable = false }: { id: string; reachable?: boolean }) {
  return (
    <span className="meta" data-broken="row" tabIndex={reachable ? 0 : undefined}>
      Could not draw {id || "this row"}.
    </span>
  )
}

// A detail that could not be drawn: it says so in its pane, and the list beside it is not touched.
export function DetailBroken() {
  return (
    <p role="status" className="meta" data-broken="detail">
      This could not be drawn. The list still works.
    </p>
  )
}
