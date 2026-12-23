import { readFileSync } from "node:fs"
import { resolve } from "node:path"
import { describe, expect, test } from "vitest"
import { bodyOf, savedDraftOf, switchQuestion, type AccountsFeed, type GatewayAccount } from "../accounts"
import { accountsFeed } from "./fixture"

// THE SAME TABLE THE GATEWAY SUITE READS (tests/fixtures/account-questions.json): one row per provider x pooled x applied x on/off.
// vitest runs from the app folder, so the repo's fixture is three folders up.
const table = JSON.parse(readFileSync(resolve(process.cwd(), "../../../tests/fixtures/account-questions.json"), "utf8")) as {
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
