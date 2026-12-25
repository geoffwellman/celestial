import { act, fireEvent, render, screen } from "@testing-library/react"
import { afterEach, beforeEach, expect, test, vi } from "vitest"
import { Boundary, faultOf, forgetBreaks } from "../boundary"
import { quietCaught } from "./caught"

// The boundary alone: a child that throws on every draw, counted. Identical answers draw it no more than a new answer does, and
// the same answer never draws it again.
let attempts = 0
function Broken(): never {
  attempts++
  throw new Error("the row cannot be drawn")
}
const row = (answer: object, id = "row-1") => (
  <Boundary where="a row of this list" id={id} answer={answer} fallback={() => <span>fallen</span>}>
    <Broken />
  </Boundary>
)

beforeEach(() => {
  attempts = 0
  forgetBreaks()
})
afterEach(() => {
  vi.restoreAllMocks()
  vi.unstubAllGlobals()
})

test("no loop: identical answers draw the broken child once each, and a re-render with the same answer draws it not at all", async () => {
  quietCaught()
  const first = {}
  const { rerender } = render(row(first))
  expect(screen.getByText("fallen")).toBeInTheDocument()
  const once = attempts
  expect(once).toBeGreaterThan(0)
  // the same answer, drawn again and again: no attempt
  for (let i = 0; i < 3; i++) rerender(row(first))
  expect(attempts).toBe(once)
  // several identical answers, each a new object: each draws the child the same number of times, never more and never fewer
  const deltas: number[] = []
  for (let i = 0; i < 4; i++) {
    const before = attempts
    rerender(row({}))
    deltas.push(attempts - before)
  }
  expect(new Set(deltas).size).toBe(1)
  expect(deltas[0]).toBeGreaterThan(0)
  expect(deltas[0]).toBeLessThanOrEqual(2)
})

test("Try again is one attempt, and a page that breaks again stays broken", async () => {
  quietCaught()
  const answer = {}
  render(
    <Boundary where="the page" answer={answer} fallback={(broken) => <button onClick={broken.retry}>Try again</button>}>
      <Broken />
    </Boundary>
  )
  const before = attempts
  fireEvent.click(screen.getByRole("button", { name: "Try again" }))
  expect(await screen.findByRole("button", { name: "Try again" })).toBeInTheDocument()
  expect(attempts - before).toBeGreaterThan(0)
  expect(attempts - before).toBeLessThanOrEqual(2)
})

test("a new answer clears a break, and an answer that breaks again is one attempt", async () => {
  quietCaught()
  const { rerender } = render(row({}))
  const before = attempts
  act(() => rerender(row({})))
  expect(attempts - before).toBeGreaterThan(0)
  expect(attempts - before).toBeLessThanOrEqual(2)
  expect(screen.getByText("fallen")).toBeInTheDocument()
})

test("the words of a break keep the first line of an engine error and cut every other error to its type", () => {
  expect(faultOf(new TypeError("x is undefined\nsecond line"))).toEqual({ type: "TypeError", line: "x is undefined" })
  // a JSON parse error quotes the text it read: only its type is kept
  expect(faultOf(new SyntaxError(`Unexpected token 'x', "secret record text" is not valid JSON`))).toEqual({ type: "SyntaxError", line: "" })
  expect(faultOf(new Error("status is running for record 42"))).toEqual({ type: "Error", line: "" })
  expect(faultOf(Object.assign(new Error("m"), { name: "bad name!" }))).toEqual({ type: "Error", line: "" })
  expect(faultOf("a thrown string")).toEqual({ type: "thrown value", line: "" })
})

test("the log holds one report per break for the life of the page, whatever the retries", async () => {
  quietCaught()
  const posts: string[] = []
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      if (url === "/api/client-log") posts.push(String(init?.body))
      return new Response(null, { status: 204 })
    })
  )
  const { unmount } = render(row({}, "row-9"))
  unmount()
  render(row({}, "row-9"))
  expect(posts).toEqual([JSON.stringify({ event: "break", page: "/", id: "row-9", type: "Error", place: "a row of this list" })])
})
