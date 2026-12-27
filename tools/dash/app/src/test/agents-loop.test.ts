import { expect, test } from "vitest"
import type { AgentLoop } from "../api"
import { untilAt } from "../format"
import { loopLine } from "../screens/Agents"

// THE LOOP ON AN AGENT'S ROW: the words the steward's state gives, through the feed's loop object.
const now = new Date(2026, 11, 27, 14, 0).getTime()
const at = (day: number, hour: number, minute: number) => new Date(2026, 11, day, hour, minute).toISOString()

test("a bounded wish says when it ends, how often it ran and what the turns it started cost", () => {
  const loop: AgentLoop = { kind: "wish", until: at(28, 8, 30), runs: 12, cost: 3.1, partial: false }
  expect(loopLine(loop, now)).toBe("Loop on until 08:30 tomorrow, 12 runs, $3.10")
})

test("an accident says it is by accident and counts its repeats", () => {
  const loop: AgentLoop = { kind: "accident", until: null, runs: 57, cost: 7.5, partial: false }
  expect(loopLine(loop, now)).toBe("Loop on by accident, 57 repeats, $7.50")
})

test("an open wish has no end time, and a single run is one run", () => {
  const loop: AgentLoop = { kind: "wish", until: null, runs: 1, cost: 0.1, partial: false }
  expect(loopLine(loop, now)).toBe("Loop on, 1 run, $0.10")
})

test("a loop that the look only read part of says so on the row", () => {
  const loop: AgentLoop = { kind: "wish", until: null, runs: 19, cost: 9.35, partial: true }
  expect(loopLine(loop, now)).toBe("Loop on, 19 runs, $9.35, counted from the look's first read")
})

test("an end later today names the clock alone, and one that is further off names its day", () => {
  expect(untilAt(at(27, 20, 15), now)).toBe("20:15")
  expect(untilAt(at(28, 8, 30), now)).toBe("08:30 tomorrow")
})
