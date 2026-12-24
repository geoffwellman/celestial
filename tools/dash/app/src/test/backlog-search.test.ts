import { describe, expect, test } from "vitest"
import { keepOrder, searchHit, searchSort, searchWords, type Item } from "../backlog"
import golden from "./fixtures/backlog-search.json"

// The shared fixture (fixtures/backlog-search.json): the same items tests/dash-v2.test.sh writes as cel's own files, and the
// same cases it checks cel and the server against. Here the page's rule answers them.
const items = golden.items as unknown as Item[]
const key = (i: Item) => `${i.ws}/${i.product}/${i.id}`
// products in cel's declared order (the fixture's workspace.yaml lists them sorted): gadget before widget
const order = { workspaces: ["alpha", "bundle"], products: [{ ws: "alpha", name: "gadget" }, { ws: "alpha", name: "widget" }, { ws: "bundle", name: "hinge" }, { ws: "bundle", name: "spring" }] }
const item = (k: string) => items.find((i) => key(i) === k) as Item

describe("the words of a search", () => {
  test("the query splits on any white space, and only the first 200 characters count", () => {
    expect(searchWords("  alpha \t beta ")).toEqual(["alpha", "beta"])
    expect(searchWords("")).toEqual([])
    expect(searchWords("a".repeat(250))).toEqual(["a".repeat(200)])
  })
})

describe("the page's rule on the shared fixture, in the order the server answers", () => {
  for (const c of golden.cases) {
    test(`${c.query}: ${c.expect.join(", ") || "no item"}`, () => {
      const hits = searchSort(
        items.filter((i) => searchHit(i, searchWords(c.query))),
        order,
      )
      expect(hits.map(key)).toEqual(c.expect)
    })
  }
})

describe("the order of a search's rows", () => {
  test("working items before the archive, each by workspace, product, then rank (unranked last) or id", () => {
    const shuffled = [item("alpha/widget/b8"), item("bundle/hinge/b2"), item("alpha/gadget/b1"), item("alpha/widget/b2"), item("alpha/widget/b1")]
    expect(searchSort(shuffled, order).map(key)).toEqual(["alpha/gadget/b1", "alpha/widget/b1", "alpha/widget/b2", "bundle/hinge/b2", "alpha/widget/b8"])
  })
  test("a late answer adds rows after the rows on screen and never moves one", () => {
    const shown = ["alpha/widget/b2", "alpha/widget/b1"]
    expect(keepOrder(shown, [item("alpha/widget/b1"), item("alpha/widget/b2"), item("alpha/widget/b8")])).toEqual(["alpha/widget/b2", "alpha/widget/b1", "alpha/widget/b8"])
    expect(keepOrder(shown, [item("alpha/widget/b1")])).toEqual(["alpha/widget/b1"]) // a row the answer no longer holds goes
  })
})
