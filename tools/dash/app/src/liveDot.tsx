import { useLiveState, type LiveState } from "./live"

const SAYS: Record<Exclude<LiveState, "off">, string> = {
  connecting: "Connecting",
  live: "Live",
  down: "Live updates dropped. Reconnecting",
}

// The small dot in the top bar: green and "Live" while the feed is up, amber and a plain line when
// it dropped. The words carry the meaning, the colour only backs them. A browser with no live
// feed shows nothing: its screens read on their own every few seconds.
export function LiveDot() {
  const state = useLiveState()
  if (state === "off") return null
  return (
    <span className="live" data-state={state} role="status" title="Changes show on this page within a few seconds">
      <i aria-hidden="true" />
      {SAYS[state]}
    </span>
  )
}
