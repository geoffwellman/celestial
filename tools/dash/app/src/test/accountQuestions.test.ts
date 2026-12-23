import { readFileSync } from "node:fs"
import { resolve } from "node:path"
import { describe, expect, test } from "vitest"
import { bodyOf, savedDraftOf, switchQuestion, type AccountsFeed, type GatewayAccount } from "../accounts"
import { accountsFeed } from "./fixture"

// THE SAME TABLE THE GATEWAY SUITE READS (tests/fixtures/account-questions.json): one row per provider x pooled x applied x on/off.
// vitest runs from the app folder, so the repo's fixture is three folders up.
const table = JSON.parse(readFileSync(resolve(process.cwd(), "../../../tests/fixtures/account-questions.json"), "utf8")) as {
  unknown_last: string
  cases: { id: string; provider: string; pooled: boolean; applied: boolean; on: boolean; lines: string[]; warnings: string[] }[]
}

// The setup the table names: pool work holds one usable account (a21332) and one disabled (51ac05), alpha is its only
// workspace, core bills personal; fa863d is in no pool; 9e7a10 is codex.
function setupFor(row: (typeof table.cases)[number]): { feed: AccountsFeed; account: GatewayAccount } {
  const base = accountsFeed()
  const feed: AccountsFeed = {
    ...base,
    applied: row.applied,
    core: { pool: "personal", from: "box default" },
    pools: [
      { name: "work", accounts: [{ id: "a21332", org: "bfdc73", usable: true }, { id: "51ac05", org: "0c9f1e", usable: false }] },
      ...base.pools.filter((p) => p.name === "personal"),
    ],
    accounts: base.accounts.map((a) => (a.id === "51ac05" ? { ...a, disabled: true, usable: false } : a)),
  }
  const id = row.provider === "codex" ? "9e7a10" : row.pooled ? (row.on ? "51ac05" : "a21332") : "fa863d"
  const found = feed.accounts.find((a) => a.id === id)
  if (!found) throw new Error(`no account ${id} in the setup`)
  return { feed, account: row.on ? { ...found, disabled: true, usable: false } : found }
}

describe("the question a switch asks is the table's, by provider, pooled, applied and on or off", () => {
  for (const row of table.cases) {
    test(row.id, () => {
      const { feed, account } = setupFor(row)
      const q = switchQuestion(feed, account, row.on)
      expect({ lines: q.lines, warnings: q.warnings }).toEqual({ lines: row.lines, warnings: row.warnings })
    })
  }
})

describe("turning off an account in an applied pool when a sign-in could not be read", () => {
  const row = table.cases.find((c) => c.id === "claude-pooled-applied-off")!
  const unknown = { state: "unknown" as const, read: null, why: "its last reading cannot be read" }
  // pool work: the account being switched, and one other
  const ask = (self: "good" | "unknown", other: "good" | "unknown") => {
    const { feed, account } = setupFor(row)
    feed.pools = feed.pools.map((p) =>
      p.name === "work" ? { ...p, accounts: [{ id: "a21332", org: null, usable: self === "good" }, { id: "51ac05", org: null, usable: other === "good" }] } : p,
    )
    return switchQuestion(feed, self === "good" ? account : { ...account, usable: false, sign_in: unknown }, false).warnings
  }
  const maybeLast = table.unknown_last.replace("POOL", "work").replace("NAMES", "alpha")

  test("it may be the last one that works, and the question says its sign-in could not be read", () => {
    expect(ask("unknown", "unknown")).toEqual([maybeLast])
  })
  test("a known good account left in the pool: no warning", () => {
    expect(ask("unknown", "good")).toEqual([])
  })
  test("the last known good account, beside one that could not be read, is still the last usable one", () => {
    expect(ask("good", "unknown")).toEqual(row.warnings)
  })
})

describe("the save body carries core_pool only when the owner changed it", () => {
  test("an unchanged core pool is left out, so a save that predates core cannot clear core.pool", () => {
    const feed = accountsFeed({ set: false, core: { pool: "work", from: "core.pool" } })
    const saved = savedDraftOf(feed)
    expect(saved.core_pool).toBe("work")
    expect("core_pool" in bodyOf(saved, saved)).toBe(false)
  })

  test("a changed core pool is sent, and null clears it", () => {
    const feed = accountsFeed({ core: { pool: "work", from: "core.pool" } })
    const saved = savedDraftOf(feed)
    expect(bodyOf({ ...saved, core_pool: "personal" }, saved)).toHaveProperty("core_pool", "personal")
    expect(bodyOf({ ...saved, core_pool: null }, saved)).toHaveProperty("core_pool", null)
  })
})
