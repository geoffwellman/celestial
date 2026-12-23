import { useEffect, useRef } from "react"
import { RISK_CHECKS, hrefFor, navigate } from "./router"

// g, then a letter: the page. Only the pages the rail links to have a key. k is the
// rail's Risk count, which opens the Inbox with the risk checks only.
export const GO_KEYS: Record<string, { path: string; open?: Record<string, string> }> = {
  h: { path: "/" },
  i: { path: "/inbox" },
  a: { path: "/activity" },
  p: { path: "/pulls" },
  r: { path: "/runs" },
  b: { path: "/backlog" },
  k: RISK_CHECKS,
  t: { path: "/talk" },
  s: { path: "/skills" },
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
      // ⌘, (Ctrl+, off a Mac) opens Settings from anywhere, even in a field
      if (event.key === "," && (event.metaKey || event.ctrlKey) && !event.altKey && !event.shiftKey) {
        event.preventDefault()
        navigate(hrefFor("/settings", ws))
        return
      }
      if (event.altKey || event.ctrlKey || event.metaKey) return
      if (keysAreTaken(event.target)) return
      if (event.key === "g") {
        armed.current = Date.now()
        return
      }
      const target = GO_KEYS[event.key]
      if (!target || Date.now() - armed.current > WAIT_MS) return
      armed.current = 0
      event.preventDefault()
      navigate(hrefFor(target.path, ws, target.open))
    }
    window.addEventListener("keydown", onKey)
    return () => window.removeEventListener("keydown", onKey)
  }, [ws])
}
