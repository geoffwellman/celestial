import { expect, test } from "vitest"
import type { ToolResponse } from "../talk"
import { turnReplies } from "../voice"

const reply = (id: string): ToolResponse => ({ id, name: "read", response: { ok: true } })

test("a turn answered short still goes back, and the next turn's replies are not held behind it", () => {
  const sent: (string | undefined)[][] = []
  const turn = turnReplies(true, (responses) => sent.push(responses.map((r) => r.id)))
  turn.asked(3)
  turn.answered(3, [reply("a"), reply("b")])
  turn.ended()
  expect(sent).toEqual([["a", "b"]])
  turn.asked(1)
  turn.answered(1, [reply("c")])
  turn.ended()
  expect(sent).toEqual([["a", "b"], ["c"]])
})
