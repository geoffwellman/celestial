import { useSyncExternalStore, type AnchorHTMLAttributes, type Ref } from "react"

export const SCREENS = [
  { path: "/", label: "Home" },
  { path: "/runs", label: "Runs" },
  { path: "/inbox", label: "Inbox" },
  { path: "/activity", label: "Activity" },
  { path: "/backlog", label: "Backlog" },
  { path: "/pulls", label: "Pull requests" },
  { path: "/risk", label: "Risk checkpoint" },
  { path: "/accounts", label: "Accounts" },
  { path: "/hosts", label: "Hosts & spend" },
  { path: "/skills", label: "Skills" },
  { path: "/agents", label: "Agents" },
  { path: "/settings", label: "Settings" },
  { path: "/subagents", label: "Subagent models" },
  { path: "/talk", label: "Talk" },
] as const

// A product's page: `?product=<ws>/<name>&tab=<tab>` (the tabs are its Overview, Backlog, Runs, Pull requests, Agents,
// Pipeline and Settings). `/product/<ws>/<name>` and `/product/<name>` are read as that address too.
export const PRODUCT_PATH = "/product"
// The Pull requests page's card and the PR page: `/pr?pr=<ws>/<repo>#<number>`, one open PR (see screens/PullRequest.tsx).
export const PR_PATH = "/pr"
const PRODUCT_PREFIX = `${PRODUCT_PATH}/`

// The rail's Risk count opens the Risk page, which lists the calls waiting for the owner.
export const RISK_CHECKS = { path: "/risk", open: {} } as const

export type ScreenPath = (typeof SCREENS)[number]["path"]

const listeners = new Set<() => void>()
const notify = () => {
  for (const listener of listeners) listener()
}
window.addEventListener("popstate", notify)

const subscribe = (listener: () => void) => {
  listeners.add(listener)
  return () => {
    listeners.delete(listener)
  }
}

// where the page is; a product's path form read as its `?product=` form
const here = () => {
  if (!location.pathname.startsWith(PRODUCT_PREFIX)) return location.pathname + location.search
  let named = ""
  try {
    named = decodeURIComponent(location.pathname.slice(PRODUCT_PREFIX.length)).replace(/\/+$/, "")
  } catch {
    // a malformed escape names no product; the page says no product was given
  }
  const q = new URLSearchParams(location.search)
  if (named) q.set("product", named)
  return `${PRODUCT_PATH}?${q}`
}

export function useLocation() {
  const at = useSyncExternalStore(subscribe, here)
  const url = new URL(at, location.origin)
  return { path: url.pathname, ws: url.searchParams.get("ws") || "all", query: url.searchParams }
}

export function navigate(to: string, replace = false) {
  if (to === here()) return
  if (replace) history.replaceState(null, "", to)
  else history.pushState(null, "", to)
  notify()
}

// A screen's path with the workspace filter and, for a screen that opens
// one thing (a run, a decision card), what it opens.
export function hrefFor(path: string, ws: string, open: Record<string, string> = {}) {
  const q = new URLSearchParams(ws === "all" ? open : { ws, ...open }).toString()
  return q ? `${path}?${q}` : path
}

type LinkProps = AnchorHTMLAttributes<HTMLAnchorElement> & {
  href: string
  ref?: Ref<HTMLAnchorElement>
}

// A plain click routes in the page; a modified one (new tab, download) keeps
// the browser's own behavior.
export function Link({ href, onClick, ...rest }: LinkProps) {
  return (
    <a
      href={href}
      {...rest}
      onClick={(event) => {
        onClick?.(event)
        if (event.defaultPrevented || event.button !== 0) return
        if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return
        event.preventDefault()
        navigate(href)
      }}
    />
  )
}
