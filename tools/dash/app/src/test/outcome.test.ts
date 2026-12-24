import { afterEach, beforeEach, expect, test, vi } from "vitest"
import { sendControl } from "../api"

// THE OUTCOME OF A WRITE, as the server marks it in x-cel-outcome: refused (nothing was done; the words are the reason) or
// unknown (cel was started and gave no answer, so it may have been done). The page reads the mark, never the status.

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

const reply = (status: number, text: string, outcome?: string) => {
  vi.stubGlobal("fetch", vi.fn(async () => new Response(text, { status, headers: outcome ? { "x-cel-outcome": outcome } : {} })))
}

test("a refusal marked refused keeps cel's words on a 503, and is not unknown", async () => {
  reply(503, "the pipeline is paused by its owner", "refused")
  const sent = await sendControl("/api/v2/pipeline/start", "{}")
  expect(sent).toMatchObject({ ok: false, status: 503, text: "the pipeline is paused by its owner", unknown: false })
})

test("an answer marked unknown is unknown, even on a 409", async () => {
  reply(409, "cel decide did not answer - the answer may or may not have been recorded", "unknown")
  const sent = await sendControl("/api/v2/pipeline/start", "{}")
  expect(sent).toMatchObject({ ok: false, status: 409, unknown: true })
})

test("an unmarked 502 is unknown: the server did not say it refused", async () => {
  reply(502, "cel pipeline run start did not answer")
  const sent = await sendControl("/api/v2/pipeline/start", "{}")
  expect(sent).toMatchObject({ ok: false, status: 502, unknown: true })
})

test("an unmarked 409 is a refusal, not unknown", async () => {
  reply(409, "already answered")
  const sent = await sendControl("/api/v2/decide", "{}")
  expect(sent).toMatchObject({ ok: false, status: 409, unknown: false })
})

test("a 200 is ok and not unknown", async () => {
  reply(200, "{}")
  const sent = await sendControl("/api/v2/act", "{}")
  expect(sent).toMatchObject({ ok: true, status: 200, unknown: false })
})
