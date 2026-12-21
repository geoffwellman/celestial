import { afterEach, beforeEach, expect, test, vi } from "vitest"
import { clock, dayOnly, dayTime, hhmm } from "../format"

// the zone is pinned so each reading is the same on any box: New York is five hours behind UTC in winter and four in summer
beforeEach(() => vi.stubEnv("TZ", "America/New_York"))
afterEach(() => vi.unstubAllEnvs())

// the year is judged against this instant, so a date in 2026 reads without its year here, on any box and in any year
const NOW = Date.parse("2026-12-22T12:00:00Z")

test("a time this year reads as the day, the short month and the 24-hour clock: 21 Dec 20:00", () => {
  expect(dayTime("2026-12-22T01:00:00Z", NOW)).toBe("21 Dec 20:00")
})

test("the clock is 24-hour at midnight, and the day has no leading zero", () => {
  expect(dayTime("2026-12-21T05:00:00Z", NOW)).toBe("21 Dec 00:00")
  expect(dayTime("2026-12-03T14:05:00Z", NOW)).toBe("3 Dec 09:05")
})

test("summer time is read in the same zone, so the same instant reads an hour later than in winter", () => {
  expect(dayTime("2026-07-01T23:30:00Z", NOW)).toBe("1 Jul 19:30")
})

test("a time in an older year gives the year too: 21 Dec 2025 20:00", () => {
  expect(dayTime("2025-12-22T01:00:00Z", NOW)).toBe("21 Dec 2025 20:00")
})

test("a time in a later year gives its year, so 1 January reads as the year just begun", () => {
  expect(dayTime("2027-01-01T05:00:00Z", NOW)).toBe("1 Jan 2027 00:00")
})

test("the year is the box's own: 23:30 on 31 December in New York is this year, though it is already 1 January in UTC", () => {
  expect(dayTime("2027-01-01T04:30:00Z", NOW)).toBe("31 Dec 23:30")
})

test("a time given as epoch milliseconds reads as the same instant does in its ISO form", () => {
  expect(dayTime(Date.parse("2023-11-14T22:13:20Z"), NOW)).toBe("14 Nov 2023 17:13")
})

test("a missing time reads as nothing, never as a date", () => {
  expect(dayTime(null, NOW)).toBe("")
  expect(dayTime(undefined, NOW)).toBe("")
  expect(dayTime("", NOW)).toBe("")
})

test("a day alone reads as the day and the short month: 21 Dec, and with its year when it is not this year", () => {
  expect(dayOnly("2026-12-22T01:00:00Z", NOW)).toBe("21 Dec")
  expect(dayOnly("2025-12-22T01:00:00Z", NOW)).toBe("21 Dec 2025")
  expect(dayOnly("2027-01-02T05:00:00Z", NOW)).toBe("2 Jan 2027")
  expect(dayOnly(null, NOW)).toBe("")
})

test("a clock alone reads 24-hour, to the minute, and with its seconds when asked by clock", () => {
  expect(hhmm("2026-12-22T01:00:05Z")).toBe("20:00")
  expect(hhmm("2026-12-21T05:05:00Z")).toBe("00:05")
  expect(clock("2026-12-22T01:00:05Z")).toBe("20:00:05")
  expect(hhmm(null)).toBe("")
  expect(clock(undefined)).toBe("")
})
