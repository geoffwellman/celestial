import { act, render, screen, waitFor } from "@testing-library/react"
import { afterEach, beforeEach, expect, test, vi } from "vitest"
import { LiveDot } from "../liveDot"
import { resetLive } from "../live"
import { usePoll } from "../runs"

// A stand-in for the browser's EventSource: the test says what the server sends.
class FakeSource {
  static all: FakeSource[] = []
  readyState = 1
  onerror: (() => void) | null = null
  private on = new Map<string, ((e: { data: string }) => void)[]>()
  constructor(public url: string) {
    FakeSource.all.push(this)
  }
  addEventListener(name: string, f: (e: { data: string }) => void) {
    this.on.set(name, [...(this.on.get(name) ?? []), f])
  }
  close() {
    this.readyState = 2
  }
  send(name: string, data: unknown = {}) {
    this.on.get(name)?.forEach((f) => f({ data: JSON.stringify(data) }))
  }
  drop(closed = false) {
    if (closed) this.readyState = 2
    this.onerror?.()
  }
}
const current = () => FakeSource.all[FakeSource.all.length - 1]

let answers: { items: string[]; loading: string[] }[]
let asked: number

function List() {
  const { data, error } = usePoll<{ items: string[]; loading: string[] }>("/api/v2/widgets?ws=all", 60000)
  return (
    <div>
      <LiveDot />
      <ul aria-label="Widgets">{data?.items.map((i) => <li key={i}>{i}</li>)}</ul>
      {!data && <p>Reading the widgets</p>}
      {error && <p>Could not read: {error}</p>}
    </div>
  )
}

beforeEach(() => {
  FakeSource.all = []
  asked = 0
  answers = [{ items: ["widget one"], loading: [] }]
  vi.stubGlobal("EventSource", FakeSource)
  vi.stubGlobal(
    "fetch",
    vi.fn(async () => {
      asked += 1
      const body = answers[Math.min(asked - 1, answers.length - 1)]
      return { ok: true, status: 200, json: async () => body, text: async () => "" }
    }),
  )
  resetLive()
})
afterEach(() => {
  resetLive()
  vi.unstubAllGlobals()
})

const open = async () => {
  render(<List />)
  await waitFor(() => expect(FakeSource.all.length).toBe(1))
  expect(current().url).toBe("/api/v2/live?w=%2Fapi%2Fv2%2Fwidgets%3Fws%3Dall")
}

test("the dot says connecting, then live, once the server says hello", async () => {
  await open()
  expect(screen.getByRole("status")).toHaveTextContent("Connecting")
  act(() => current().send("hello", { watching: 1 }))
  expect(screen.getByRole("status")).toHaveTextContent("Live")
  expect(screen.getByRole("status")).not.toHaveTextContent("Connecting")
})

test("a change the server pushes shows on the open page without a reload or a wait", async () => {
  answers = [{ items: ["widget one"], loading: [] }, { items: ["widget one", "widget two"], loading: [] }]
  await open()
  await screen.findByText("widget one")
  act(() => current().send("hello"))
  expect(screen.queryByText("widget two")).toBeNull()
  act(() => current().send("changed", { url: "/api/v2/widgets?ws=all" }))
  // the poll is 60 s: only the push can have brought it
  await screen.findByText("widget two")
  expect(asked).toBe(2)
})

test("a change to another feed does not read this one again", async () => {
  await open()
  await screen.findByText("widget one")
  act(() => current().send("changed", { url: "/api/v2/other" }))
  await new Promise((r) => setTimeout(r, 30))
  expect(asked).toBe(1)
})

test("when the feed drops the page says so, keeps the list, reconnects and reads what it missed", async () => {
  answers = [{ items: ["widget one"], loading: [] }, { items: ["widget one", "widget three"], loading: [] }]
  await open()
  await screen.findByText("widget one")
  act(() => current().send("hello"))
  act(() => current().drop())
  expect(screen.getByRole("status")).toHaveTextContent("Live updates dropped. Reconnecting")
  // the list is not blanked while it is down
  expect(screen.getByText("widget one")).toBeInTheDocument()
  expect(screen.queryByText("Reading the widgets")).toBeNull()
  // the browser reconnects: hello again, and the page reads once for what it missed
  act(() => current().send("hello"))
  expect(screen.getByRole("status")).toHaveTextContent("Live")
  await screen.findByText("widget three")
})

test("a feed the browser gave up on is opened again", async () => {
  vi.useFakeTimers({ shouldAdvanceTime: true })
  try {
    await open()
    act(() => current().drop(true))
    expect(screen.getByRole("status")).toHaveTextContent("Reconnecting")
    await act(async () => {
      await vi.advanceTimersByTimeAsync(3100)
    })
    expect(FakeSource.all.length).toBe(2)
    act(() => current().send("hello"))
    expect(screen.getByRole("status")).toHaveTextContent("Live")
  } finally {
    vi.useRealTimers()
  }
})

test("a browser with no live feed shows no dot and still reads", async () => {
  vi.stubGlobal("EventSource", undefined)
  resetLive()
  render(<List />)
  await screen.findByText("widget one")
  expect(screen.queryByRole("status")).toBeNull()
})

test("the normal poll still runs while connected so partial reads can finish", async () => {
  function Quick() {
    const { data } = usePoll<{ items: string[]; loading: string[] }>("/api/v2/widgets?ws=all", 30)
    return <ul aria-label="Widgets">{data?.items.map((i) => <li key={i}>{i}</li>)}</ul>
  }
  render(<Quick />)
  await waitFor(() => expect(FakeSource.all.length).toBeGreaterThan(0))
  await waitFor(() => expect(asked).toBeGreaterThanOrEqual(1))
  act(() => current().send("hello", { watching: 1 }))
  const initial = asked
  await waitFor(() => expect(asked).toBeGreaterThan(initial + 1))
})
