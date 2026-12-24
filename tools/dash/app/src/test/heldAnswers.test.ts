import { afterEach, beforeEach, describe, expect, test, vi } from "vitest"
import type { Sent } from "../api"
import { send, sendBatch, type Answer } from "../decisions"
import { NOT_SURE_SENT, NOT_SURE_STARTED, NO_ANSWER } from "../press"
import { outcomeOf as settingsOutcome } from "../settings"
import { outcomeOf as subagentsOutcome } from "../subagents"
import { outcomeOf as skillsOutcome } from "../skills"
import { botOf } from "../bots"
import { freshOf, mailOf, stopOf, type RunRef } from "../runs"
import { seenOf } from "../activity"
import { switchOf, writeOf } from "../accounts"
import { draftOf, startRun } from "../pipelines"

// THE HELD ANSWERS, screen by screen, at the module each screen's words come from. Three answers: an unmarked 502 (no
// mark, so unknown: not-sure words), a `refused` 503 with a reason (the reason shown, no not-sure words), and an `unknown`
// 409 (not-sure words). An unknown answer is never "not sent", "not started" or "Nothing was landed".

const REASON = "the pipeline is paused by its owner"
const NEVER = /not sent|not started|nothing was landed|refused\b/i

const UNMARKED_502: Sent = { ok: false, status: 502, text: "", unknown: true }
const REFUSED_503: Sent = { ok: false, status: 503, text: REASON, unknown: false }
const UNKNOWN_409: Sent = { ok: false, status: 409, text: "", unknown: true }
const ANSWERS: [string, Sent][] = [
  ["an unmarked 502", UNMARKED_502],
  ["a refused 503", REFUSED_503],
  ["an unknown 409", UNKNOWN_409],
]
const RUN = { ws: "alpha", product: "widget", id: "261223-100000-f00d", at: "intake", agent: "widget-orch" } as RunRef
// the sentence a cel route says in its body (a write that failed on its own words), which an unknown answer must never show
const BODY_SENTENCE = "cel settings did not answer - the change may or may not have been written; look before saving again"

// screen words: what each module hands its screen for the answer, and whether it says the change may be done
const rows: [string, string, (sent: Sent) => { words: string; unknown: boolean }, string?][] = [
  ["Settings", "settings", (s) => { const o = settingsOutcome(s); return { words: o.message, unknown: o.unknown } }],
  ["Subagent models", "subagents", (s) => { const o = subagentsOutcome(s); return { words: o.message, unknown: o.unknown } }],
  ["Skills", "skills", (s) => { const o = skillsOutcome(s); return { words: o.message, unknown: o.unknown } }],
  ["Bots", "bots", (s) => ({ words: botOf(s).text, unknown: s.unknown })],
  ["Runs: stop", "runs-stop", (s) => ({ words: stopOf(RUN, s).text, unknown: s.unknown })],
  ["Runs: start fresh", "runs-fresh", (s) => ({ words: freshOf(s).text, unknown: s.unknown })],
  ["Runs: message", "runs-mail", (s) => ({ words: mailOf(s).text, unknown: s.unknown }), NOT_SURE_SENT],
  ["Activity and Home: mark as seen", "activity", (s) => ({ words: seenOf(s).text, unknown: s.unknown })],
  ["Accounts: switch", "accounts-switch", (s) => { const r = switchOf(s); return { words: r.ok ? "" : r.text, unknown: s.unknown } }],
  ["Accounts: save and apply", "accounts-write", (s) => { const r = writeOf(s); return { words: r.ok ? "" : r.text, unknown: s.unknown } }],
  ["Pipelines: check and save", "pipelines-draft", (s) => { const d = draftOf(s); return { words: "text" in d ? d.text : "", unknown: s.unknown } }],
]

describe.each(rows)("%s holds its answer", (_screen, _module, screenWords, notSure = NO_ANSWER) => {
  test.each(ANSWERS)("%s: the words for it", (_name, sent) => {
    const { words, unknown } = screenWords(sent)
    if (sent === REFUSED_503) {
      expect(words).toBe(REASON)
      expect(unknown).toBe(false)
      expect(words).not.toMatch(/not sure/i)
    } else {
      expect(words).toBe(notSure)
      expect(unknown).toBe(true)
      expect(words).not.toMatch(NEVER)
    }
  })
  // an unknown answer whose body is a sentence (a 5xx from cel's own route, or a proxy page) says the not-sure words, never the body
  test("an unknown 502 with a body: the not-sure words, not the body", () => {
    const { words, unknown } = screenWords({ ok: false, status: 502, text: BODY_SENTENCE, unknown: true })
    expect(words).toBe(notSure)
    expect(unknown).toBe(true)
  })
})

describe("give work, the run start, and the decision batch read the same answers over the wire", () => {
  beforeEach(() => {
    const token = document.createElement("meta")
    token.name = "cel-csrf-token"
    token.content = "test-token"
    document.head.append(token)
  })
  afterEach(() => {
    vi.unstubAllGlobals()
    document.head.querySelectorAll('meta[name="cel-csrf-token"]').forEach((m) => m.remove())
  })
  const reply = (status: number, outcome?: string) =>
    vi.stubGlobal("fetch", vi.fn(async () => new Response(status === 503 ? REASON : "", { status, headers: outcome ? { "x-cel-outcome": outcome } : {} })))
  const ANSWERS_WIRE: [string, number, string | undefined, string, string][] = [
    ["an unmarked 502", 502, undefined, NOT_SURE_STARTED, "unknown"],
    ["a refused 503", 503, "refused", REASON, "refused"],
    ["an unknown 409", 409, "unknown", NOT_SURE_STARTED, "unknown"],
  ]
  test.each(ANSWERS_WIRE)("give work's run start: %s", async (_n, status, mark, words, kind) => {
    reply(status, mark)
    const got = await startRun("alpha", "widget", "ship it")
    expect(got).toMatchObject({ ok: false, text: words })
    if (kind === "unknown") expect(JSON.stringify(got)).not.toMatch(NEVER)
  })
  test.each(ANSWERS_WIRE)("the decision card: %s", async (_n, status, mark, _words, kind) => {
    reply(status, mark)
    const body: Answer = { id: "1700000000001", action: "answer", option: 1, label: "Yes" }
    const got = await send(body)
    expect(got.ok).toBe(false)
    expect(got.unknown).toBe(kind === "unknown")
    expect(got.text).toBe(kind === "unknown" ? NO_ANSWER : REASON)
  })
  test.each(ANSWERS_WIRE)("the decision batch: each card, %s", async (_n, status, mark) => {
    reply(status, mark)
    const items: Answer[] = [{ id: "1700000000001", action: "defer", value: "tomorrow" }, { id: "1700000000002", action: "defer", value: "tomorrow" }]
    const got = await sendBatch(items)
    for (const item of items) {
      const card = got.get(item.id)
      expect(card?.ok).toBe(false)
      expect(card?.text).toBe(status === 503 ? REASON : NO_ANSWER)
    }
  })
})
