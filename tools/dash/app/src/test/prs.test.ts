import { expect, test } from "vitest"
import { coverOf, groupOf, landHeld, landable, parsePrKey, visualLabel, visualRank, type Visual } from "../prs"

test("a PR whose approval is not read yet, or could not be read, is never ready to land, and its hold says which", () => {
  const base = { mergeable: "MERGEABLE", draft: false, checks: "green" } as const
  expect(groupOf({ ...base, review: "APPROVAL_UNREAD" })).not.toBe("Ready to land")
  expect(groupOf({ ...base, review: "APPROVAL_UNAVAILABLE" })).not.toBe("Ready to land")
  expect(landable({ ...base, review: "APPROVAL_UNREAD" })).toBe(false)
  expect(landHeld({ ...base, review: "APPROVAL_UNREAD" })).toBe("Approval still being read")
  expect(landHeld({ ...base, review: "APPROVAL_UNAVAILABLE" })).toBe("Approval could not be read")
})

test("a recording of an older head never covers a PR while a picture of the current head exists, and says it is older", () => {
  const older: Visual = { source: "recording", head: "bbbbbbbbbbbb", headStatus: "older", name: "after-bbbbbbbbbbbb.png", kind: "image", role: "after", src: "old" }
  const current: Visual = { source: "recording", head: "aaaaaaaaaaaa", headStatus: "current", name: "after-aaaaaaaaaaaa.png", kind: "image", role: "after", src: "now" }
  expect(coverOf([older, current])).toBe(current)
  expect(coverOf([older])).toBe(older)
  expect(visualRank(older)).toBeGreaterThan(visualRank(current))
  expect(visualLabel(older)).toBe("Recording · older head bbbbbbbbbbbb")
})

test("a PR is grouped by what it needs next, by Home's Ready to land rule: a conflict first, then one an agent must change, then every approved one", () => {
  const base = { review: "REVIEW_REQUIRED", mergeable: "MERGEABLE", draft: false, checks: "pending" } as const
  expect(groupOf({ ...base, mergeable: "CONFLICTING", review: "APPROVED", checks: "green" })).toBe("Conflicting")
  expect(groupOf({ ...base, review: "CHANGES_REQUESTED", checks: "green" })).toBe("Waiting on agent")
  expect(groupOf({ ...base, draft: true })).toBe("Waiting on agent")
  // approved is ready to land whatever its checks say: Home's own rows give sprocket#413 checks "unknown" and still list it
  expect(groupOf({ ...base, review: "APPROVED", checks: "unknown" })).toBe("Ready to land")
  expect(groupOf({ ...base, review: "APPROVED", checks: "failing" })).toBe("Ready to land")
  expect(groupOf({ ...base, review: "APPROVED", checks: "green" })).toBe("Ready to land")
  expect(groupOf(base)).toBe("Needs review")
})

test("Land is enabled only for a PR nothing holds; each hold has its reason, and a draft or a PR not approved is held too", () => {
  const ready = { review: "APPROVED", mergeable: "MERGEABLE", draft: false, checks: "green" } as const
  expect(landable(ready)).toBe(true)
  expect(landHeld(ready)).toBeNull()
  expect(landHeld({ ...ready, checks: "unknown" })).toBe("CI not read")
  expect(landHeld({ ...ready, checks: "pending" })).toBe("CI running")
  expect(landHeld({ ...ready, checks: "failing" })).toBe("CI failing")
  expect(landHeld({ ...ready, checks: "none" })).toBe("No CI")
  expect(landHeld({ ...ready, review: "CHANGES_REQUESTED" })).toBe("Changes asked")
  expect(landHeld({ ...ready, review: "REVIEW_REQUIRED" })).toBe("Waiting on review")
  expect(landHeld({ ...ready, mergeable: "CONFLICTING" })).toBe("Conflicts")
  expect(landHeld({ ...ready, draft: true })).toBe("Draft")
  expect(landable({ ...ready, draft: true })).toBe(false)
})

test("a PR's key round-trips through the PR page's address, and a malformed key names nothing", () => {
  expect(parsePrKey("alpha/widget#8")).toEqual({ ws: "alpha", repo: "widget", number: 8 })
  expect(parsePrKey("alpha/widget")).toBeNull()
  expect(parsePrKey("alpha/../widget#8")).toBeNull()
  expect(parsePrKey(null)).toBeNull()
})

test("a card's picture is the PR's after screenshot, else its first picture, else its video", () => {
  const v = (name: string, kind: Visual["kind"], role: Visual["role"]): Visual => ({ name, kind, role, src: `/api/v2/pr-media?src=${name}` })
  expect(coverOf([v("clip.mp4", "video", "shot"), v("before.png", "image", "before"), v("after.png", "image", "after")])?.name).toBe("after.png")
  expect(coverOf([v("clip.mp4", "video", "shot"), v("shot.png", "image", "shot")])?.name).toBe("shot.png")
  expect(coverOf([v("clip.mp4", "video", "shot")])?.name).toBe("clip.mp4")
  expect(coverOf([])).toBeNull()
})
