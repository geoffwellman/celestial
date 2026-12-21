import { expect, test } from "vitest"
import { runWords } from "../bots"

const cron = (c: string) => runWords({ mode: "scheduled", cron: c })
const events = (...on: string[]) => runWords({ mode: "triggered", on })

test("a schedule's cron shapes read as plain words in the box's local time", () => {
  expect(cron("0 * * * *")).toBe("hourly")
  expect(cron("15 * * * *")).toBe("hourly at :15")
  expect(cron("5 * * * *")).toBe("hourly at :05")
  expect(cron("*/20 * * * *")).toBe("every 20 min")
  expect(cron("*/1 * * * *")).toBe("every minute")
  expect(cron("* * * * *")).toBe("every minute")
  expect(cron("30 9 * * *")).toBe("daily 09:30")
  expect(cron("0 2 * * *")).toBe("daily 02:00")
  expect(cron("0 0 * * *")).toBe("daily 00:00")
  expect(cron("0 2 * * 0")).toBe("Sunday 02:00")
  expect(cron("0 2 * * 7")).toBe("Sunday 02:00")
  expect(cron("0 2 * * 1")).toBe("Monday 02:00")
  expect(cron("0 6 * * 6")).toBe("Saturday 06:00")
  expect(cron("0 9 * * 1-5")).toBe("weekdays 09:00")
  expect(cron("0 9 * * 1,2,3,4,5")).toBe("weekdays 09:00")
  expect(cron("0 9 * * 1,3")).toBe("Monday and Wednesday 09:00")
  expect(cron("0 9 * * 1,3,5")).toBe("Monday, Wednesday and Friday 09:00")
  expect(cron("0 9 * * 1-3")).toBe("Monday, Tuesday and Wednesday 09:00")
  expect(cron("0 9 * * 0,6")).toBe("Saturday and Sunday 09:00")
  expect(cron("0 9 1 * *")).toBe("monthly on the 1st 09:00")
  expect(cron("0 9 2 * *")).toBe("monthly on the 2nd 09:00")
  expect(cron("0 9 3 * *")).toBe("monthly on the 3rd 09:00")
  expect(cron("0 9 11 * *")).toBe("monthly on the 11th 09:00")
  expect(cron("0 9 12 * *")).toBe("monthly on the 12th 09:00")
  expect(cron("0 9 13 * *")).toBe("monthly on the 13th 09:00")
  expect(cron("0 9 21 * *")).toBe("monthly on the 21st 09:00")
  expect(cron("0 9 22 * *")).toBe("monthly on the 22nd 09:00")
  expect(cron("0 9 23 * *")).toBe("monthly on the 23rd 09:00")
  expect(cron("0 9 31 * *")).toBe("monthly on the 31st 09:00")
})

test("a cron shape outside the plain ones reads as on a schedule, never as the raw cron", () => {
  for (const c of ["*/7 * * * *", "0 */2 * * *", "*/15 9 * * *", "0 2 * * */2", "30 9 15 * 1", "0 9 1 6 *", "0 2,14 * * *"]) {
    expect(cron(c), c).toBe("on a schedule")
  }
})

test("a heartbeat reads every N min", () => {
  expect(runWords({ mode: "heartbeat", every_minutes: 60 })).toBe("every 60 min")
})

test("each event reads as a plain phrase, and several join", () => {
  expect(events("pr_merged")).toBe("when a PR merges")
  expect(events("pr_opened")).toBe("when a PR opens")
  expect(events("pr_updated")).toBe("when a PR is updated")
  expect(events("pr_opened", "pr_updated")).toBe("when a PR opens or is updated")
  expect(events("pr_opened", "pr_updated", "pr_merged")).toBe("when a PR opens, is updated or merges")
  expect(events("main_ci_failed")).toBe("when main's CI fails")
  expect(events("issue_opened")).toBe("when an issue opens")
  expect(events("card_answered")).toBe("when a card is answered")
  expect(events("pr_merged", "main_ci_failed")).toBe("when a PR merges or main's CI fails")
})

test("an unknown event falls back to its name with underscores as spaces", () => {
  expect(events("deploy_done")).toBe("when deploy done")
  expect(events("pr_merged", "deploy_done")).toBe("when a PR merges or deploy done")
})
