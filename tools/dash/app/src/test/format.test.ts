import { afterEach, beforeEach, expect, test, vi } from "vitest"
import { dayTime } from "../format"

// the zone is pinned so each reading is the same on any box: New York is five hours behind UTC in winter and four in summer
beforeEach(() => vi.stubEnv("TZ", "America/New_York"))
afterEach(() => vi.unstubAllEnvs())

test("a date and time reads as the day, the short month and the 24-hour clock: 21 Dec 20:00", () => {
  expect(dayTime("2026-12-22T01:00:00Z")).toBe("21 Dec 20:00")
})

test("the clock is 24-hour at midnight, and the day has no leading zero", () => {
  expect(dayTime("2026-12-21T05:00:00Z")).toBe("21 Dec 00:00")
  expect(dayTime("2026-12-03T14:05:00Z")).toBe("3 Dec 09:05")
})

test("summer time is read in the same zone, so the same instant reads an hour later than in winter", () => {
  expect(dayTime("2026-07-01T23:30:00Z")).toBe("1 Jul 19:30")
})

test("a missing time reads as nothing, never as a date", () => {
  expect(dayTime(null)).toBe("")
  expect(dayTime(undefined)).toBe("")
  expect(dayTime("")).toBe("")
})
