import { useEffect, useRef } from "react"
import { hrefFor, navigate } from "./router"

// g, then a letter: the page. Only the pages the rail links to have a key.
export const GO_KEYS: Record<string, string> = {
  h: "/",
  i: "/decisions",
  r: "/runs",
  b: "/backlog",
  k: "/risk",
  t: "/talk",
  s: "/skills",
}

const WAIT_MS = 1000
// a field being typed in, a select's or combobox's open popup, or any open dialog keeps its letters
const TYPING = "input, textarea, select, [contenteditable], [role=combobox], [data-slot=select-content], [data-slot=combobox-content]"
export const keysAreTaken = (target: EventTarget | null) =>
  !!(target as HTMLElement | null)?.closest?.(TYPING) ||
  // an open one only: a popover kept in the page while closed (a run's "Open in") stays a hidden dialog
  !!document.querySelector("[role=dialog]:not([hidden]), [role=alertdialog]:not([hidden])")

export function useGoKeys(ws: string) {
  const armed = useRef(0)
  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      if (event.altKey || event.ctrlKey || event.metaKey) return
      if (keysAreTaken(event.target)) return
      if (event.key === "g") {
        armed.current = Date.now()
        return
      }
      const path = GO_KEYS[event.key]
      if (!path || Date.now() - armed.current > WAIT_MS) return
      armed.current = 0
      event.preventDefault()
      navigate(hrefFor(path, ws))
    }
    window.addEventListener("keydown", onKey)
    return () => window.removeEventListener("keydown", onKey)
  }, [ws])
}
