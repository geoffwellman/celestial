// While a talk is live the screens the voice opens poll faster, so a change
// made during the talk shows within a few seconds, not eight. The talk
// (talkSession.tsx) says when it is live; the feeds ask for their pace, and a
// feed already waiting out its slow pace asks again the moment the talk goes live.
const LIVE_REFRESH_MS = 3000
let live = false
const listeners = new Set<() => void>()

export const setTalkLive = (on: boolean) => {
  const started = on && !live
  live = on
  if (started) for (const listener of [...listeners]) listener()
}

export const refreshMs = (base: number) => (live ? Math.min(base, LIVE_REFRESH_MS) : base)

// called when a talk goes live; returns what stops it
export const onTalkLive = (listener: () => void) => {
  listeners.add(listener)
  return () => {
    listeners.delete(listener)
  }
}
