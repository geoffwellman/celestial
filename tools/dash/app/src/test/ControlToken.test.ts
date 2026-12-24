import { afterEach, beforeEach, expect, test, vi } from "vitest"
import { sendControl } from "../api"

// A dashboard that restarted: it refuses the token the page still holds, marks
// the refusal, and answers GET /api/session with the token it now has.
const PLAIN = "The dashboard restarted and refused this; reload the page and try again."
let current = "token-after-restart"
let refuseAll = false
let session: "ok" | "broken" = "ok"
let calls: { url: string; method: string; token: string | null; keepalive: boolean }[] = []

beforeEach(() => {
  current = "token-after-restart"
  refuseAll = false
  session = "ok"
  calls = []
  document.head.querySelector('meta[name="cel-csrf-token"]')?.remove()
  document.head.append(Object.assign(document.createElement("meta"), { name: "cel-csrf-token", content: "token-before-restart" }))
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      const headers = new Headers(init?.headers)
      calls.push({ url, method: init?.method ?? "GET", token: headers.get("x-cel-csrf"), keepalive: init?.keepalive === true })
      if (url === "/api/session") {
        return session === "ok" ? Response.json({ csrfToken: current }) : new Response("busy", { status: 500 })
      }
      if (refuseAll || headers.get("x-cel-csrf") !== current) {
        return new Response("invalid CSRF token; reload the page or fetch /api/session", {
          status: 403,
          headers: { "x-cel-refusal": "token" },
        })
      }
      return new Response(JSON.stringify({ saved: true }), { status: 200 })
    })
  )
})

afterEach(() => {
  vi.unstubAllGlobals()
})

test("a refused token takes the current one from the session, keeps it, and sends the action once more", async () => {
  const sent = await sendControl("/api/decide", JSON.stringify({ id: "1" }))
  expect(sent).toEqual({ ok: true, status: 200, text: '{"saved":true}', unknown: false })
  expect(calls.map((c) => [c.method, c.url, c.token])).toEqual([
    ["POST", "/api/decide", "token-before-restart"],
    ["GET", "/api/session", null],
    ["POST", "/api/decide", "token-after-restart"],
  ])
  expect(document.querySelector('meta[name="cel-csrf-token"]')?.getAttribute("content")).toBe("token-after-restart")

  calls = []
  await sendControl("/api/decide", JSON.stringify({ id: "2" }))
  expect(calls.map((c) => [c.method, c.token])).toEqual([["POST", "token-after-restart"]])
})

test("a second refusal is sent no third time and is said in plain words, never in the server's", async () => {
  refuseAll = true
  const sent = await sendControl("/api/v2/pipeline/check", JSON.stringify({ ws: "alpha" }))
  expect(sent).toEqual({ ok: false, status: 403, text: PLAIN, unknown: false })
  expect(calls.map((c) => c.method + " " + c.url)).toEqual(["POST /api/v2/pipeline/check", "GET /api/session", "POST /api/v2/pipeline/check"])
  expect(sent.text).not.toMatch(/CSRF|api\/session/)
})

test("a refusal that is not about the token is returned as the server said it, with no session fetch and no resend", async () => {
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string) => {
      calls.push({ url, method: "POST", token: null, keepalive: false })
      return new Response("cross-origin request refused", { status: 403 })
    })
  )
  expect(await sendControl("/api/decide", "{}")).toEqual({ ok: false, status: 403, text: "cross-origin request refused", unknown: false })
  expect(calls).toHaveLength(1)
})

test("when the session cannot be read the refusal is said plainly after one send", async () => {
  session = "broken"
  const sent = await sendControl("/api/decide", "{}")
  expect(sent).toEqual({ ok: false, status: 403, text: PLAIN, unknown: false })
  expect(calls.map((c) => c.method + " " + c.url)).toEqual(["POST /api/decide", "GET /api/session"])
  expect(document.querySelector('meta[name="cel-csrf-token"]')?.getAttribute("content")).toBe("token-before-restart")
})

test("a keepalive send keeps keepalive on the resend", async () => {
  await sendControl("/api/talk/grant", "{}", true)
  expect(calls.filter((c) => c.method === "POST").map((c) => c.keepalive)).toEqual([true, true])
})
