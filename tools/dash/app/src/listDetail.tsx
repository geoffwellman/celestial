import { Listbox, ListboxItem } from "@ui-sdk/react/listbox"
import { useEffect, useRef, type KeyboardEvent as ReactKeyboardEvent, type ReactNode, type RefObject } from "react"
import { keysAreTaken } from "./shortcuts"
import { Boundary, DetailBroken, RowBroken } from "./boundary"

// The keys of every list on the screens: J and K move the selection to the
// next or previous row, and the list keeps focus where it was. Typing and an
// open dialog keep their letters, and a key pressed outside the screen is not ours.

export function useListKeys({
  root,
  values,
  value,
  select,
}: {
  root: RefObject<HTMLElement | null>
  values: readonly string[]
  value: string | null
  select: (value: string) => void
}) {
  const latest = useRef({ values, value, select })
  latest.current = { values, value, select }
  const refocus = useRef(false)

  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      if (event.key !== "j" && event.key !== "k") return
      if (event.altKey || event.ctrlKey || event.metaKey) return
      const target = event.target as HTMLElement | null
      if (keysAreTaken(target) || !root.current) return
      if (target !== document.body && !root.current.contains(target)) return
      const { values, value, select } = latest.current
      if (!values.length) return
      // ahead of the list's own typeahead, which would read the letter as a row's name
      event.preventDefault()
      event.stopPropagation()
      const at = value === null ? -1 : values.indexOf(value)
      const down = event.key === "j"
      const from = at < 0 ? (down ? -1 : values.length) : at
      const to = Math.min(values.length - 1, Math.max(0, from + (down ? 1 : -1)))
      refocus.current = !!target?.closest("[role=listbox]")
      if (values[to] !== value) select(values[to])
    }
    window.addEventListener("keydown", onKey, true)
    return () => window.removeEventListener("keydown", onKey, true)
  }, [root])

  useEffect(() => {
    if (!refocus.current) return
    refocus.current = false
    root.current?.querySelector<HTMLElement>("[role=option][aria-selected=true]")?.focus()
  }, [value, root])
}

export interface Row {
  value: string
  label: string
  content: ReactNode
  // the record the row draws: a new answer for it draws the row again, once
  record?: unknown
}

// THE LIST-AND-DETAIL PATTERN: the list on the left and the selected thing on
// the right. J and K move, the arrow keys select as they move, Enter moves
// focus into the detail, and Escape there brings it back to the selected row.
export function ListDetail({
  label,
  rows,
  value,
  onValueChange,
  detailLabel,
  detail,
  detailRecord,
}: {
  label: string
  rows: Row[]
  value: string | null
  onValueChange: (value: string) => void
  detailLabel: string
  detail: ReactNode
  detailRecord?: unknown
}) {
  const root = useRef<HTMLDivElement>(null)
  const into = useRef<HTMLElement>(null)
  useListKeys({ root, values: rows.map((row) => row.value), value, select: onValueChange })
  return (
    <div className="ld" ref={root}>
      <Listbox
        aria-label={label}
        className="ld-list"
        activation="automatic"
        value={value}
        onValueChange={(next) => {
          if (next) onValueChange(next)
        }}
        onKeyDown={(event: ReactKeyboardEvent<HTMLElement>) => {
          if (event.key !== "Enter") return
          event.preventDefault()
          into.current?.focus()
        }}
      >
        {rows.map((row) => (
          <ListboxItem key={row.value} value={row.value} label={row.label} className="ld-row">
            <Boundary where="a row of this list" id={row.value} answer={row.record ?? row.value} fallback={() => <RowBroken id={row.value} />}>
              {row.content}
            </Boundary>
          </ListboxItem>
        ))}
      </Listbox>
      <section
        className="ld-detail"
        ref={into}
        tabIndex={-1}
        aria-label={detailLabel}
        onKeyDown={(event) => {
          // a key an inner control uses (a menu, a dialog) is its own
          if (event.key !== "Escape" || event.defaultPrevented) return
          const row = root.current?.querySelector<HTMLElement>("[role=option][aria-selected=true]")
          if (!row) return
          event.preventDefault()
          row.focus()
        }}
      >
        <Boundary key={value ?? ""} where="the detail pane" id={value ?? ""} answer={detailRecord} fallback={() => <DetailBroken />}>
          {detail}
        </Boundary>
      </section>
    </div>
  )
}
