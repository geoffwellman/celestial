import { render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import type { SkillsFeed } from "../skills"
import { audit, skill, skillDetail, skillsFeed } from "./skills-fixture"
import { home, shellFeed } from "./fixture"

// b138: when each skill was last read, the Not read in 60 days filter, what the learned list costs,
// the trash with its one-click Restore, and a bulk bar that acts only on what is shown.
let feed: SkillsFeed = skillsFeed()
const posted: { verb: string; body: Record<string, unknown> }[] = []

beforeEach(() => {
  localStorage.clear()
  posted.length = 0
  feed = skillsFeed({
    audit: audit(),
    skills: skillsFeed().skills.map((s) =>
      s.name === "widget-review" ? { ...s, last_read: new Date(Date.now() - 3 * 86400_000).toISOString() } : s,
    ),
  })
  const token = document.querySelector('meta[name="cel-csrf-token"]') ?? Object.assign(document.createElement("meta"), { name: "cel-csrf-token" })
  token.setAttribute("content", "test-token")
  document.head.append(token)
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      if (String(url).startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (init?.method === "POST") {
        posted.push({ verb: url.replace("/api/v2/skills/", ""), body: JSON.parse(String(init.body)) as Record<string, unknown> })
        return Response.json({ ok: true, name: "x", message: "done" })
      }
      if (url === "/api/v2/skills") return Response.json(feed)
      if (url.startsWith("/api/v2/skill?")) {
        const q = new URL(url, "http://dash.test").searchParams
        const row = feed.skills.find((s) => s.name === q.get("name") && s.path === q.get("path"))
        return row ? Response.json(skillDetail({ ...row })) : new Response("no such skill", { status: 404 })
      }
      return Response.json(home())
    }),
  )
})

const open = async () => {
  history.replaceState(null, "", "/skills")
  render(<App />)
  return screen.findByRole("list", { name: "Skills" })
}
const rowNames = () => {
  const list = screen.queryByRole("list", { name: "Skills" })
  return list ? within(list).queryAllByRole("listitem").map((r) => within(r).getByRole("button").textContent) : []
}

test("a learned skill says when it was last read, or that it was not read", async () => {
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("radio", { name: "Learned" }))
  const read = screen.getByRole("button", { name: "widget-review" }).closest("li") as HTMLElement
  expect(within(read).getByText(/Read 3 d ago/)).toBeInTheDocument()
  const never = screen.getByRole("button", { name: "old-draft" }).closest("li") as HTMLElement
  expect(within(never).getByText(/Not read/)).toBeInTheDocument()
  // and the skill's own page says it with a date
  await user.click(screen.getByRole("button", { name: "old-draft" }))
  const pane = await screen.findByRole("region", { name: "old-draft" })
  expect(within(pane).getByText("Last read")).toBeInTheDocument()
  expect(within(pane).getByText("Not seen read by any agent")).toBeInTheDocument()
})

test("the Not read in 60 days filter shows only the skills nobody read", async () => {
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("radio", { name: "Learned" }))
  expect(rowNames()).toContain("widget-review")
  await user.click(screen.getByRole("switch", { name: "Not read in 60 days" }))
  await waitFor(() => expect(rowNames().sort()).toEqual(["gadget-notes", "old-draft"]))
  await user.click(screen.getByRole("switch", { name: "Not read in 60 days" }))
  await waitFor(() => expect(rowNames()).toContain("widget-review"))
})

test("the screen says what the learned list costs each agent, before and after a clear-out", async () => {
  await open()
  const cost = screen.getByRole("region", { name: "What the learned list costs" })
  expect(within(cost).getByText(/Every agent carries the learned skills in its prompt: about 5,200 tokens \(4 skills\)/)).toBeInTheDocument()
  expect(within(cost).getByText(/2 skills not read in 60 days\. Clearing them out would save about 3,100 tokens an agent and leave about 2,100 tokens\./)).toBeInTheDocument()
  expect(within(cost).getByText(/4 characters a token/)).toBeInTheDocument()
  expect(within(cost).getByText(/monthly card in your Inbox asks about 2 skills; nothing moves until you answer it/)).toBeInTheDocument()
})

// The owner answered the card but nothing has moved yet: the screen says what he answered, that the move
// has not happened, and why, when cel recorded a reason.
test("a card the owner answered but nothing has moved yet says what he answered, and why it has not moved", async () => {
  feed = {
    ...feed,
    audit: audit({
      card: { id: "42", state: "answered", count: 2, filed_at: "2026-12-01T00:00:00Z", moved: null, answer: "Move them to trash", answered_at: "2026-12-16T09:00:00Z", reason: "waiting for the dashboard or his shell to do it" },
    }),
  }
  await open()
  const cost = screen.getByRole("region", { name: "What the learned list costs" })
  expect(within(cost).getByText(/You answered "Move them to trash"/)).toBeInTheDocument()
  expect(within(cost).getByText(/The move has not happened yet: waiting for the dashboard or his shell to do it/)).toBeInTheDocument()
})

test("when the reads cover fewer days than the window the screen says some may only look unread", async () => {
  feed = { ...feed, audit: audit({ reads: { since: "2026-12-10T00:00:00Z", scanned_at: null, covered_days: 7, logs: 3 } }) }
  await open()
  expect(within(screen.getByRole("region", { name: "What the learned list costs" })).getByText(/some of these may only look unread/)).toBeInTheDocument()
})

test("a skill read again after it went to trash is marked, and Restore puts it back in one click", async () => {
  await open()
  const user = userEvent.setup()
  const trash = screen.getByRole("region", { name: "In the trash" })
  const rows = within(trash).getAllByRole("listitem")
  // the one read again comes first, with the mark
  expect(within(rows[0]).getByText("widget-steps")).toBeInTheDocument()
  expect(within(rows[0]).getByText("Read again since")).toBeInTheDocument()
  expect(within(rows[1]).queryByText("Read again since")).toBeNull()
  await user.click(within(rows[0]).getByRole("button", { name: "Restore widget-steps" }))
  await waitFor(() => expect(posted).toEqual([{ verb: "restore", body: { name: "widget-steps" } }]))
  expect(await screen.findByText(/Restored 1 skill from the trash/)).toBeInTheDocument()
})

test("the bulk bar counts and acts on the picks that are shown, so changing the kind drops the rest", async () => {
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("radio", { name: "Learned" }))
  await user.click(screen.getByRole("checkbox", { name: "Select widget-review" }))
  await user.click(screen.getByRole("checkbox", { name: "Select old-draft" }))
  expect(screen.getByText("2 skills selected")).toBeInTheDocument()
  // Installed shows none of them: the bar goes with them
  await user.click(screen.getByRole("radio", { name: "Installed" }))
  await waitFor(() => expect(screen.queryByRole("region", { name: "Selected skills" })).toBeNull())
  // and they are not picked again on the way back
  await user.click(screen.getByRole("radio", { name: "Learned" }))
  expect(screen.getByRole("checkbox", { name: "Select widget-review" })).not.toBeChecked()
  expect(screen.queryByRole("region", { name: "Selected skills" })).toBeNull()
})

test("an Installed pick stays, a Learned pick goes: the bar counts only the shown", async () => {
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("radio", { name: "All" }))
  await user.click(screen.getByRole("checkbox", { name: "Select widget-review" }))
  await user.click(screen.getByRole("checkbox", { name: "Select verify" }))
  expect(screen.getByText("2 skills selected")).toBeInTheDocument()
  await user.click(screen.getByRole("radio", { name: "Installed" }))
  await waitFor(() => expect(screen.getByText("1 skill selected")).toBeInTheDocument())
  expect(screen.getByRole("button", { name: "Delete 1" })).toBeInTheDocument()
})

test("search and the unread filter drop picks they no longer show", async () => {
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("radio", { name: "Learned" }))
  await user.click(screen.getByRole("checkbox", { name: "Select widget-review" }))
  await user.click(screen.getByRole("checkbox", { name: "Select old-draft" }))
  await user.click(screen.getByRole("switch", { name: "Not read in 60 days" }))
  await waitFor(() => expect(screen.getByText("1 skill selected")).toBeInTheDocument())
  await user.type(screen.getByRole("textbox", { name: "Search skills" }), "gadget")
  await waitFor(() => expect(screen.queryByRole("region", { name: "Selected skills" })).toBeNull())
})

test("a skill that is learned in a second place keeps its own read date", async () => {
  feed = { ...feed, skills: [...feed.skills, skill({ name: "widget-review", scope: "workspace:beta", path: "/b/widget-review/SKILL.md", last_read: null })] }
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("radio", { name: "Learned" }))
  expect(rowNames().filter((n) => n === "widget-review")).toHaveLength(2)
})
