// While a talk is live the screens the voice opens poll faster, so a change
// made during the talk shows within a few seconds, not eight. The talk
// (talkSession.tsx) says when it is live; the feeds ask for their pace.
const LIVE_REFRESH_MS = 3000
let live = false

export const setTalkLive = (on: boolean) => {
  live = on
}

export const refreshMs = (base: number) => (live ? Math.min(base, LIVE_REFRESH_MS) : base)
