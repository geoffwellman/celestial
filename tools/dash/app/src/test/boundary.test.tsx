import { useEffect, useState, type ReactElement } from "react"
import { act, fireEvent, render, screen } from "@testing-library/react"
import { afterEach, beforeEach, expect, test, vi } from "vitest"
import { AllBroken, Boundary, PageBroken, faultOf, forgetBreaks } from "../boundary"
import { quietCaught } from "./caught"

// The boundary alone: a child that throws on every draw, counted. A draw is a render of the child: React may render it twice
// on one break, so the counts are read per step of time, never as an exact number of renders.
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
const page = (answer: object, view = "/runs") => (
  <Boundary where="the page" view={view} answer={answer} fallback={(broken) => <PageBroken heading="Runs" page="/runs" broken={broken} />}>
    <Broken />
  </Boundary>
)
const shell = (answer: object) => (
  <Boundary where="the dashboard" answer={answer} fallback={(broken) => <AllBroken broken={broken} />}>
    <Broken />
  </Boundary>
)
// one answer, drawn: a new object each time, as a poll gives
const tick = (rerender: (ui: ReactElement) => void, ui: (answer: object) => ReactElement, seconds = 4) => {
  act(() => vi.advanceTimersByTime(seconds * 1000))
  act(() => rerender(ui({})))
}

beforeEach(() => {
  attempts = 0
  forgetBreaks()
  vi.useFakeTimers({ shouldAdvanceTime: true })
})
afterEach(() => {
  vi.useRealTimers()
  vi.restoreAllMocks()
  vi.unstubAllGlobals()
})

test("no loop: the same answer draws nothing again, and a new answer draws the child at once only after the first break", async () => {
  quietCaught()
  const first = {}
  const { rerender } = render(row(first))
  expect(screen.getByText("fallen")).toBeInTheDocument()
  const once = attempts
  expect(once).toBeGreaterThan(0)
  for (let i = 0; i < 3; i++) act(() => rerender(row(first)))
  expect(attempts).toBe(once)
  // the first new answer draws again; the next one, straight after, does not (it is less than 30 s after that break)
  const before = attempts
  act(() => rerender(row({})))
  const second = attempts - before
  expect(second).toBeGreaterThan(0)
  const later = attempts
  act(() => rerender(row({})))
  expect(attempts).toBe(later)
})

test("a new answer every 4 s: the child is drawn at the first answer after a break, then not again for 30 s", () => {
  quietCaught()
  const { rerender } = render(page({}))
  const drawn: boolean[] = []
  for (let t = 4; t <= 60; t += 4) {
    const before = attempts
    tick(rerender, (answer) => page(answer))
    drawn.push(attempts > before)
  }
  // answers at 4, 8 ... 60 s: the first (4 s) draws; then none until 30 s after that break, which is the answer at 36 s
  expect(drawn).toEqual(Array.from({ length: 15 }, (_, i) => i === 0 || i === 8))
})

// a page as pages are: it draws its waiting words first, and its own data breaks it half a second later
let mounts = 0
function BreaksLater() {
  const [data, setData] = useState(false)
  useEffect(() => {
    mounts++
    const timer = setTimeout(() => setData(true), 500)
    return () => clearTimeout(timer)
  }, [])
  if (data) throw new Error("the data cannot be drawn")
  return <p>Reading.</p>
}

test("a page that draws its waiting words first and then breaks keeps to the same pace, and is announced once", () => {
  quietCaught()
  mounts = 0
  const late = (answer: object) => (
    <Boundary where="the page" view="/runs" answer={answer} fallback={(broken) => <PageBroken heading="Runs" page="/runs" broken={broken} />}>
      <BreaksLater />
    </Boundary>
  )
  const { rerender } = render(late({}))
  act(() => vi.advanceTimersByTime(500))
  expect(screen.getByRole("alert")).toBeInTheDocument()
  // an answer every 4 s, and the half second in which the page's own data breaks it
  const drawn: number[] = []
  for (let n = 1; n <= 15; n++) {
    const before = mounts
    tick(rerender, late, 3.5)
    if (mounts > before) drawn.push(n)
    act(() => vi.advanceTimersByTime(500))
    if (n > 1) expect(screen.queryByRole("alert")).toBeNull()
  }
  // the first answer after the break (4 s), then the first one 30 s or more after the second break (36 s)
  expect(drawn).toEqual([1, 9])
})

test("a page that has drawn well for 30 s and breaks anew is a first break: announced, and drawn at the next answer", () => {
  quietCaught()
  const Fine = ({ bad }: { bad: boolean }) => {
    if (bad) throw new Error("the row cannot be drawn")
    return <p>fine</p>
  }
  const ui = (bad: boolean) => (answer: object) => (
    <Boundary where="the page" view="/runs" answer={answer} fallback={(broken) => <PageBroken heading="Runs" page="/runs" broken={broken} />}>
      <Fine bad={bad} />
    </Boundary>
  )
  const { rerender } = render(ui(true)({}))
  tick(rerender, ui(true))
  expect(screen.queryByRole("alert")).toBeNull()
  // mended: drawn at the first answer allowed, and then for more than 30 s
  for (let t = 0; t < 72; t += 4) tick(rerender, ui(false))
  expect(screen.getByText("fine")).toBeInTheDocument()
  tick(rerender, ui(true))
  expect(screen.getByRole("alert")).toBeInTheDocument()
  tick(rerender, ui(false))
  expect(screen.getByText("fine")).toBeInTheDocument()
})

test("focus inside a broken page: no attempt while it stays there; Copy keeps focus and its words; a mended answer draws once focus has left", async () => {
  quietCaught()
  Object.defineProperty(navigator, "clipboard", { value: { writeText: async () => undefined }, configurable: true })
  const { rerender } = render(page({}))
  const copy = screen.getByRole("button", { name: "Copy for the builder" })
  copy.focus()
  await act(async () => {
    fireEvent.click(copy)
  })
  expect(screen.getByText("Copied.")).toBeInTheDocument()
  const held = attempts
  for (let t = 4; t <= 20; t += 4) tick(rerender, (answer) => page(answer))
  expect(attempts).toBe(held)
  expect(document.activeElement).toBe(copy)
  expect(screen.getByText("Copied.")).toBeInTheDocument()
  act(() => copy.blur())
  tick(rerender, (answer) => page(answer))
  expect(attempts).toBeGreaterThan(held)
})

test("the first break is announced; an automatic attempt that breaks again is not; a break after Try again is", () => {
  quietCaught()
  const { rerender } = render(page({}))
  expect(screen.getByRole("alert")).toBeInTheDocument()
  // the automatic attempt, 4 s on, breaks again: the page is drawn, and not announced again
  const before = attempts
  tick(rerender, (answer) => page(answer))
  expect(attempts).toBeGreaterThan(before)
  expect(screen.getByText("This page could not be drawn. The rest of the dashboard still works.")).toBeInTheDocument()
  expect(screen.queryByRole("alert")).toBeNull()
  // Try again is announced when it breaks
  fireEvent.click(screen.getByRole("button", { name: "Try again" }))
  expect(screen.getByRole("alert")).toBeInTheDocument()
})

test("Try again and a move to another page draw at once, whatever the time since the break and wherever the focus is", () => {
  quietCaught()
  const { rerender } = render(page({}))
  screen.getByRole("button", { name: "Copy for the builder" }).focus()
  act(() => vi.advanceTimersByTime(2000))
  const retry = screen.getByRole("button", { name: "Try again" })
  retry.focus()
  const beforeRetry = attempts
  fireEvent.click(retry)
  expect(attempts).toBeGreaterThan(beforeRetry)
  screen.getByRole("button", { name: "Try again" }).focus()
  const beforeMove = attempts
  act(() => rerender(page({}, "/inbox")))
  expect(attempts).toBeGreaterThan(beforeMove)
})

test("the shell's own retry comes every 30 s, and waits while the keyboard is in the broken shell", () => {
  quietCaught()
  render(shell({}))
  const start = attempts
  act(() => vi.advanceTimersByTime(30_000))
  expect(attempts).toBeGreaterThan(start)
  const again = screen.getByRole("button", { name: "Try again" })
  again.focus()
  const held = attempts
  act(() => vi.advanceTimersByTime(60_000))
  expect(attempts).toBe(held)
  act(() => screen.getByRole("button", { name: "Try again" }).blur())
  act(() => vi.advanceTimersByTime(30_000))
  expect(attempts).toBeGreaterThan(held)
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
