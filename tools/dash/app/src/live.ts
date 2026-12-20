import { useEffect, useState, useSyncExternalStore } from "react"

// THE LIVE FEED, shared by every screen. One EventSource for the whole page (GET /api/v2/live)
// carries the feed URLs the open screens read. When the server sees one of them change it says
// so, and the hook that reads that URL asks again at once. The polling underneath stays as it
// was: a page without the feed, or one whose feed dropped, still reads on its own pace.
//
// A screen's hook does this, and nothing else:
//     const pushed = useLive(url)      // a number that moves when `url`'s feed changed
//     useEffect(() => { ...poll... }, [url, pushed])
// usePoll (runs.ts) already does. The dot in the top bar (LiveDot) says whether the feed is up.

export type LiveState = "off" | "connecting" | "live" | "down"

const RECONNECT_MS = 3000
const REOPEN_MS = 60 // watchers that come and go in one render are one connection

const watchers = new Map<string, Set<() => void>>()
let source: EventSource | null = null
let state: LiveState = typeof EventSource === "undefined" ? "off" : "connecting"
let wasDown = false
let reopen: ReturnType<typeof setTimeout> | undefined
let retry: ReturnType<typeof setTimeout> | undefined
const listeners = new Set<() => void>()

const set = (next: LiveState) => {
  if (state === next) return
  state = next
  listeners.forEach((l) => l())
}

const fire = (url: string) => watchers.get(url)?.forEach((f) => f())
const fireAll = () => watchers.forEach((fs) => fs.forEach((f) => f()))

function close() {
  source?.close()
  source = null
}

function connect() {
  clearTimeout(retry)
  close()
  if (typeof EventSource === "undefined" || !watchers.size) return
  const query = new URLSearchParams()
  for (const url of watchers.keys()) query.append("w", url)
  const es = new EventSource(`/api/v2/live?${query}`)
  source = es
  es.addEventListener("hello", () => {
    if (source !== es) return
    set("live")
    // what changed while the feed was down is read now
    if (wasDown) fireAll()
    wasDown = false
  })
  es.addEventListener("changed", (event) => {
    if (source !== es) return
    try {
      fire(String((JSON.parse((event as MessageEvent).data) as { url?: unknown }).url))
    } catch {
      /* a message that is not ours */
    }
  })
  es.onerror = () => {
    if (source !== es) return
    wasDown = true
    set("down")
    // the browser retries by itself unless it gave up (a refused ask closes it)
    if (es.readyState === 2) {
      retry = setTimeout(connect, RECONNECT_MS)
    }
  }
}

const plan = () => {
  clearTimeout(reopen)
  reopen = setTimeout(() => {
    if (watchers.size) connect()
    else {
      close()
      set(typeof EventSource === "undefined" ? "off" : "connecting")
    }
  }, REOPEN_MS)
}

// `fire` runs when the server says `url`'s feed changed, and once more when a dropped feed is back
export function watch(url: string, run: () => void): () => void {
  const had = watchers.has(url)
  const set_ = watchers.get(url) ?? new Set()
  set_.add(run)
  watchers.set(url, set_)
  if (!had) plan()
  return () => {
    set_.delete(run)
    if (!set_.size) {
      watchers.delete(url)
      plan()
    }
  }
}

// A number that moves each time the server says this feed changed (null: nothing watched).
export function useLive(url: string | null): number {
  const [pushed, setPushed] = useState(0)
  useEffect(() => {
    if (!url) return
    return watch(url, () => setPushed((n) => n + 1))
  }, [url])
  return pushed
}
export function useLiveState(): LiveState {
  return useSyncExternalStore(
    (l) => {
      listeners.add(l)
      return () => listeners.delete(l)
    },
    () => state,
    () => state,
  )
}

// test seam: forget every connection
export function resetLive() {
  clearTimeout(reopen)
  clearTimeout(retry)
  close()
  watchers.clear()
  wasDown = false
  state = typeof EventSource === "undefined" ? "off" : "connecting"
  listeners.forEach((l) => l())
}
