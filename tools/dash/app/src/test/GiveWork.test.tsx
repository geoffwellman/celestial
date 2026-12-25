import { render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { beforeAll, beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import type { PipelinesFeed } from "../pipelines"
import { backlogFeed, decisionsFeed, home, pipelinesFeed, shellFeed } from "./fixture"

let start: { status: number; text: string } = { status: 200, text: "" }
let act: { status: number; text: string } = { status: 200, text: "ok" }
let list: PipelinesFeed = pipelinesFeed()
const posts: { url: string; csrf: string | null; body: Record<string, unknown> }[] = []
// a held answer for a POST: while set it waits; `fail` makes cel give no answer at all
let gate: Promise<void> | null = null
let fail = false

beforeAll(() => {
  document.head.append(Object.assign(document.createElement("meta"), { name: "cel-csrf-token", content: "page-token-123" }))
})

beforeEach(() => {
  start = { status: 200, text: JSON.stringify({ ws: "alpha", product: "widget", id: "261209-100000-a1b2", at: "intake" }) }
  act = { status: 200, text: "ok" }
  list = pipelinesFeed()
  gate = null
  fail = false
  posts.length = 0
  history.replaceState(null, "", "/?ws=alpha")
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      const u = String(url)
      if (u.startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (init?.method === "POST") {
        posts.push({ url: u, csrf: new Headers(init.headers).get("x-cel-csrf"), body: JSON.parse(String(init.body)) })
        if (gate) await gate
        if (fail) throw new TypeError("Failed to fetch")
        const reply = u === "/api/v2/pipeline/start" ? start : act
        return new Response(reply.text, { status: reply.status })
      }
      if (u.startsWith("/api/v2/pipelines?")) return Response.json(list)
      if (u.startsWith("/api/v2/backlog")) return Response.json(backlogFeed())
      if (u.startsWith("/api/v2/decisions")) return Response.json(decisionsFeed())
      return Response.json(home())
    })
  )
})

const box = () => screen.getByRole("region", { name: "Give work" })
const ask = () => within(box()).getByRole("textbox", { name: "What you want built or fixed" })

test("Give work sits on every screen and its destinations are core and each product with a valid pipeline", async () => {
  const user = userEvent.setup()
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  await user.click(within(box()).getByRole("combobox", { name: "Where it goes" }))
  const options = (await screen.findAllByRole("option")).map((o) => o.textContent)
  expect(options).toEqual(["Core routes it", "widget pipeline"])
})

test("core routes an ask through the same message the Classic composer sent, and Enter sends it", async () => {
  const user = userEvent.setup()
  render(<App />)
  await user.type(ask(), "add a gadget beta toggle{Enter}")
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0]).toEqual({
    url: "/api/v2/act",
    csrf: "page-token-123",
    body: { action: "message", target: "root", args: { ws: "alpha", text: "add a gadget beta toggle" } },
  })
  expect(await within(box()).findByText("Sent to core, which routes it.")).toBeInTheDocument()
  expect(ask()).toHaveValue("")
})

test("core's route says it is sending at once, and says it is sent only once cel has answered", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  render(<App />)
  await user.type(ask(), "add a gadget beta toggle{Enter}")
  expect(within(box()).getByText("Sending to core.")).toBeInTheDocument()
  expect(ask()).toHaveValue("add a gadget beta toggle")
  resolve()
  expect(await within(box()).findByText("Sent to core, which routes it.")).toBeInTheDocument()
  expect(ask()).toHaveValue("")
  expect(posts).toHaveLength(1)
})

test("when cel gives no answer to an ask, the box says it does not know whether it was sent, and keeps the ask", async () => {
  const user = userEvent.setup()
  fail = true
  render(<App />)
  await user.type(ask(), "add a gadget beta toggle{Enter}")
  expect(await within(box()).findByText("Not sure it was sent: cel did not answer. Look at the agent's messages on Agents or Runs before you send it again.")).toBeInTheDocument()
  expect(ask()).toHaveValue("add a gadget beta toggle")
})

test("a product's pipeline starts a run from the ask, and the run's id links to it on the Runs screen", async () => {
  const user = userEvent.setup()
  render(<App />)
  await user.click(within(box()).getByRole("combobox", { name: "Where it goes" }))
  await user.click(await screen.findByRole("option", { name: "widget pipeline" }))
  await user.type(ask(), "Export the report as CSV")
  await user.click(within(box()).getByRole("button", { name: "Send" }))
  await waitFor(() => expect(posts).toHaveLength(1))
  expect(posts[0]).toEqual({
    url: "/api/v2/pipeline/start",
    csrf: "page-token-123",
    body: { ws: "alpha", product: "widget", request: "Export the report as CSV" },
  })
  const said = await within(box()).findByRole("link", { name: "261209-100000-a1b2" })
  expect(said).toHaveAttribute("href", "/runs?ws=alpha&run=alpha%2Fwidget%2F261209-100000-a1b2")
  expect(within(box()).getByText(/at intake: the steward's next pass starts it\./)).toBeInTheDocument()
  expect(ask()).toHaveValue("")
})

test("a start cel refuses says why in cel's words, and keeps the ask", async () => {
  const user = userEvent.setup()
  start = { status: 403, text: "cel pipeline run start: widget's pipeline is started by a2a, not owner" }
  render(<App />)
  await user.click(within(box()).getByRole("combobox", { name: "Where it goes" }))
  await user.click(await screen.findByRole("option", { name: "widget pipeline" }))
  await user.type(ask(), "Export the report as CSV")
  await user.click(within(box()).getByRole("button", { name: "Send" }))
  expect(await within(box()).findByText(`Not started: ${start.text}`)).toBeInTheDocument()
  expect(ask()).toHaveValue("Export the report as CSV")
})

test("a run is not started from a copied list of pipelines until it is read again; core takes an ask meanwhile", async () => {
  const user = userEvent.setup()
  list = { ...pipelinesFeed(), saved: true, as_of: "2026-12-05T08:30:00.000Z", loading: ["pipelines:alpha"] }
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  await user.type(ask(), "Add a dark mode")
  expect(within(box()).getByRole("button", { name: "Send" })).toBeEnabled()
  await user.click(within(box()).getByRole("combobox", { name: "Where it goes" }))
  await user.click(await screen.findByRole("option", { name: "widget pipeline" }))
  expect(within(box()).getByRole("button", { name: "Send" })).toBeDisabled()
  expect(box()).toHaveTextContent("Waits until the box is read again.")
  await user.type(ask(), "{Enter}")
  expect(posts).toEqual([])
  list = pipelinesFeed()
  await waitFor(() => expect(within(box()).getByRole("button", { name: "Send" })).toBeEnabled(), { timeout: 8000 })
  expect(box()).not.toHaveTextContent("Waits until the box is read again.")
}, 15000)

test("Send waits for words to send", async () => {
  render(<App />)
  expect(within(box()).getByRole("button", { name: "Send" })).toBeDisabled()
  await userEvent.setup().type(ask(), "   ")
  expect(within(box()).getByRole("button", { name: "Send" })).toBeDisabled()
  expect(posts).toHaveLength(0)
})
