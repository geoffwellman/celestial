import { useCallback, useRef, useState } from "react"
import type { Sent } from "./api"

// What the page says when cel gave no answer at all, for a change that is simply read again: it may or may not have been made.
export const NO_ANSWER = "Not sure it was done: the dashboard did not answer. Reading it again."
// The same for the writes where a resend could do it twice: each names where to look before it is sent again.
export const NOT_SURE_SENT = "Not sure it was sent: cel did not answer. Look at the agent's messages on Agents or Runs before you send it again."
export const NOT_SURE_STARTED = "Not sure it started: cel did not answer. Look at the run list on Runs before you send the ask again."
export const NOT_SURE_LANDED = "Not sure it landed: cel did not answer. Look at the PR before you land it again."

// The kinds of write a failed Sent can be: a change read again, a message, a run's start, a land.
export type WriteKind = "change" | "message" | "start" | "land"
const UNKNOWN_WORDS: Record<WriteKind, string> = { change: NO_ANSWER, message: NOT_SURE_SENT, start: NOT_SURE_STARTED, land: NOT_SURE_LANDED }

// THE WORDS OF A WRITE THAT DID NOT SUCCEED, for every failed Sent: an unknown one gives the not-sure words of its kind; a
// refusal gives cel's own words. Never a status number, and never "not sent" for an outcome that may have happened.
export const failedWords = (sent: Sent, kind: WriteKind = "change"): string => (sent.unknown ? UNKNOWN_WORDS[kind] : sent.text || "Refused.")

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
