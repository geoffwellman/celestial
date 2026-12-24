import { describe, expect, test } from "vitest"
import type { Sent } from "../api"
import { NOT_SURE_LANDED, NOT_SURE_SENT, NOT_SURE_STARTED, NO_ANSWER, failedWords, type WriteKind } from "../press"

// THE ONE RULE FOR A FAILED WRITE: an unknown one says its own not-sure words, whatever body came with it; a refusal gives
// cel's own words. One table for every kind of write a screen sends.
const KINDS: [WriteKind, string][] = [
  ["change", NO_ANSWER],
  ["message", NOT_SURE_SENT],
  ["start", NOT_SURE_STARTED],
  ["land", NOT_SURE_LANDED],
]
const REASON = "the pipeline is paused by its owner"
const BODIES: [string, string][] = [
  ["no body", ""],
  ["a sentence from cel's own route", "cel did not send the message"],
  ["a proxy page", "<html>Bad Gateway</html>"],
]

describe.each(KINDS)("an unknown %s write says its not-sure words, never the body that came with it", (kind, words) => {
  test.each(BODIES)("%s", (_name, body) => {
    expect(failedWords({ ok: false, status: 502, text: body, unknown: true }, kind)).toBe(words)
  })
  test("never says failed, not sent, not started or nothing changed", () => {
    expect(words).not.toMatch(/failed|nothing changed|not sent|not started|nothing was landed/i)
  })
})

describe.each(KINDS)("a refused %s write gives cel's own words", (kind) => {
  test("cel's words", () => {
    expect(failedWords({ ok: false, status: 503, text: REASON, unknown: false }, kind)).toBe(REASON)
  })
  test("no words from cel: Refused.", () => {
    expect(failedWords({ ok: false, status: 409, text: "", unknown: false }, kind)).toBe("Refused.")
  })
})

test("the change kind is the default", () => {
  const unknown: Sent = { ok: false, status: 500, text: "", unknown: true }
  expect(failedWords(unknown)).toBe(NO_ANSWER)
})
