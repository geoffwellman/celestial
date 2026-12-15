import { useSyncExternalStore } from "react"

// Whether a media query matches now, and when it changes. The phone fold keys
// on it: the rail is a menu below the phone width and a column above.
export function useMedia(query: string): boolean {
  return useSyncExternalStore(
    (notify) => {
      const list = matchMedia(query)
      list.addEventListener("change", notify)
      return () => list.removeEventListener("change", notify)
    },
    () => matchMedia(query).matches,
    () => false,
  )
}

export const PHONE = "(max-width: 720px)"

// wide enough for a list-and-detail screen to put a run's terminal beside its step rather than under it
export const WIDE = "(min-width: 1600px)"
