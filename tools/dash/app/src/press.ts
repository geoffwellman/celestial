import { useCallback, useRef, useState } from "react"
import type { Sent } from "./api"

// What the page says when cel gave no answer at all: the change may or may not have been made.
export const NO_ANSWER = "Not sure it was done: the dashboard did not answer. Reading it again."

// The words for a write that did not succeed and gave none of its own: no answer, or a refusal. Never a status number.
export const noWords = (sent: Sent): string => (sent.unknown ? NO_ANSWER : "Refused.")

// What a press came to: cel's answer (its own words, a refusal included), no answer at all, or a press that found one still waiting.
export type Pressed = { kind: "answered"; sent: Sent } | { kind: "unknown" } | { kind: "busy" }

// One press at a time on a screen. `pressing` is the words the page shows from the press until cel answers ("Signing off b3.");
// while it is set, the pressed control and those it would contradict are off, with aria-disabled so focus stays where it is.
export function usePress() {
  const [pressing, setPressing] = useState<string | null>(null)
  const flight = useRef(false)
  const press = useCallback(async (words: string, send: () => Promise<Sent>): Promise<Pressed> => {
    if (flight.current) return { kind: "busy" }
    flight.current = true
    setPressing(words)
    try {
      return { kind: "answered", sent: await send() }
    } catch {
      return { kind: "unknown" }
    } finally {
      flight.current = false
      setPressing(null)
    }
  }, [])
  return { pressing, press }
}
