import { afterEach, beforeEach, expect, test, vi } from "vitest"
import { sendBatch, type Answer } from "../decisions"
import { NO_ANSWER } from "../press"

// A batch's own outcome, card by card: each card gets its result as the server gave it; a card with no result is unknown;
// a refused request refuses every card with its words; a request that gave no answer leaves every card unknown.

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

const items: Answer[] = [
  { id: "1700000000001", action: "defer", value: "tomorrow" },
  { id: "1700000000002", action: "defer", value: "tomorrow" },
  { id: "1700000000003", action: "defer", value: "tomorrow" },
]

const reply = (status: number, body: string, outcome?: string) => {
  vi.stubGlobal("fetch", vi.fn(async () => new Response(body, { status, headers: outcome ? { "x-cel-outcome": outcome } : {} })))
}

test("a batch gives each card its own outcome: refused keeps cel's words, unknown is unknown, a card with no result is unknown", async () => {
  reply(
    200,
    JSON.stringify({
      results: [
        { id: "1700000000001", ok: true },
        { id: "1700000000002", ok: false, error: "the question moved on: option 2 is now another", outcome: "refused" },
        { id: "1700000000003", ok: false, error: NO_ANSWER, outcome: "unknown" },
      ],
    }),
  )
  const got = await sendBatch(items)
  expect(got.get("1700000000001")).toEqual({ ok: true, text: "", unknown: false })
  expect(got.get("1700000000002")).toEqual({ ok: false, text: "the question moved on: option 2 is now another", unknown: false })
  expect(got.get("1700000000003")).toEqual({ ok: false, text: NO_ANSWER, unknown: true })

  reply(200, JSON.stringify({ results: [{ id: "1700000000001", ok: true }] }))
  const missing = await sendBatch(items)
  expect(missing.get("1700000000001")?.ok).toBe(true)
  expect(missing.get("1700000000002")).toEqual({ ok: false, text: NO_ANSWER, unknown: true })
  expect(missing.get("1700000000003")).toEqual({ ok: false, text: NO_ANSWER, unknown: true })
})

test("a refused request refuses every card in its words", async () => {
  reply(400, "items: 1..100 required", "refused")
  const got = await sendBatch(items)
  for (const item of items) expect(got.get(item.id)).toEqual({ ok: false, text: "items: 1..100 required", unknown: false })
})

test("a request that gave no answer leaves every card unknown", async () => {
  reply(502, "cel decide did not answer")
  const got = await sendBatch(items)
  for (const item of items) expect(got.get(item.id)).toEqual({ ok: false, text: NO_ANSWER, unknown: true })
})
