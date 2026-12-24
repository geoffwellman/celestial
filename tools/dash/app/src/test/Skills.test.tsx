import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { afterEach, beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import type { SkillsFeed } from "../skills"
import { audit, bigFeed, skill, skillDetail, skills, skillsFeed } from "./skills-fixture"
import { NO_ANSWER } from "../press"
import { home, shellFeed } from "./fixture"
import { openFromPalette } from "./palette-open"

let feed: SkillsFeed | Error = skillsFeed()
let replies: Record<string, { status: number; body: object }> = {}
const asked: string[] = []
const posted: { verb: string; body: Record<string, unknown>; csrf: string | null }[] = []
// a held answer: while `gate` is set a change's POST waits for it; `failing` makes cel give no answer at all
let gate: Promise<void> | null = null
let failing = false

// cel's answer to a change when the test does not set one
const answer = (verb: string, body: Record<string, unknown>): object => {
  if (verb === "add-check") {
    return { ok: true, name: "linked-skill", description: "Links to a skill", text: "---\nname: linked-skill\n---\n\nLinked body.\n", message: "" }
  }
  if (verb === "rm") {
    const rows = body.rows as { name: string; path: string }[]
    return { ok: true, results: rows.map(({ name, path }) => ({ name, path, ok: true, message: "" })) }
  }
  if (verb === "add") {
    const name = body.url ? "linked-skill" : String(body.text).match(/name: (\S+)/)?.[1]
    return { ok: true, name, scope: body.scope, message: "added" }
  }
  return { ok: true, name: body.name, scope: body.scope, message: "done" }
}

// the zone and the day are pinned: New York is five hours behind UTC in December, and the year is judged against 22 Dec 2026
beforeEach(() => {
  vi.stubEnv("TZ", "America/New_York")
  vi.useFakeTimers({ toFake: ["Date"] })
  vi.setSystemTime(new Date("2026-12-22T12:00:00Z"))
})
afterEach(() => {
  vi.useRealTimers()
  vi.unstubAllEnvs()
})

beforeEach(() => {
  localStorage.clear()
  feed = skillsFeed()
  replies = {}
  gate = null
  failing = false
  asked.length = 0
  posted.length = 0
  const token = document.querySelector('meta[name="cel-csrf-token"]') ?? Object.assign(document.createElement("meta"), { name: "cel-csrf-token" })
  token.setAttribute("content", "test-token")
  document.head.append(token)
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      if (String(url).startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (init?.method === "POST") {
        const verb = url.replace("/api/v2/skills/", "")
        const body = JSON.parse(String(init.body)) as Record<string, unknown>
        posted.push({ verb, body, csrf: new Headers(init.headers).get("x-cel-csrf") })
        if (gate) await gate
        if (failing) throw new TypeError("Failed to fetch")
        const reply = replies[verb]
        if (reply) return new Response(JSON.stringify(reply.body), { status: reply.status })
        return Response.json(answer(verb, body))
      }
      asked.push(url)
      if (url === "/api/v2/skills") {
        if (feed instanceof Error) throw feed
        return Response.json(feed)
      }
      if (url.startsWith("/api/v2/skill?")) {
        const query = new URL(url, "http://dash.test").searchParams
        const name = query.get("name")
        const path = query.get("path")
        const row = feed instanceof Error ? undefined : feed.skills.find((s) => s.name === name && s.path === path)
        return row ? Response.json(skillDetail({ ...row })) : new Response("no such skill", { status: 404 })
      }
      return Response.json(home())
    }),
  )
})

const open = async (path = "/skills") => {
  history.replaceState(null, "", path)
  render(<App />)
  return screen.findByRole("list", { name: "Skills" })
}
const rowsOf = () => {
  const list = screen.queryByRole("list", { name: "Skills" })
  return list ? within(list).queryAllByRole("listitem") : []
}
const rowNames = () => rowsOf().map((r) => within(r).getByRole("button").textContent)
const posts = (verb: string) => posted.filter((p) => p.verb === verb)
const dialog = () => screen.getByRole("alertdialog")
const pathOf = (name: string) => `/home/alpha/.omp/agent/managed-skills/${name}/SKILL.md`

test("the Skills screen is reached from the search and loads the list feed", async () => {
  history.replaceState(null, "", "/")
  render(<App />)
  await screen.findByRole("region", { name: "Products in the rail" })
  await openFromPalette(userEvent.setup(), "Skills")
  expect(asked).toContain("/api/v2/skills")
  expect(location.pathname).toBe("/skills")
  await waitFor(() => expect(screen.getByRole("heading", { level: 1, name: "Skills" })).toHaveFocus())
})

test("every row shows its name, its kind and when it changed, and never where it is loaded", async () => {
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("radio", { name: "All" }))
  const expected: [string, string, string][] = [
    ["widget-review", "Learned", "every agent"],
    ["gadget-notes", "Learned", "beta's agents"],
    ["widget-recipe", "Learned", "widget's agents"],
    ["old-draft", "Learned", "nobody (off)"],
    ["alpha-checklist", "Workspace", "alpha's agents"],
    ["tidy-tips", "Set", "agents in alpha"],
    ["verify", "Plane", "every agent"],
    ["publish", "Vendored", "every agent"],
    ["shared-helper", "Other", "another tool's agents"],
  ]
  for (const [name, kind, loaded] of expected) {
    const row = screen.getByRole("button", { name }).closest("li") as HTMLElement
    expect(within(row).getByText(new RegExp(`^${kind} · `)), `${name} kind and age`).toBeInTheDocument()
    expect(row.textContent, `${name} loaded by`).not.toContain(loaded)
  }
  // when it changed is the row's tooltip, the day and the clock in the box's zone: 09:00 UTC is 04:00 in New York
  expect(screen.getByRole("button", { name: "widget-review" }).closest("li")?.querySelector(".sk-meta")).toHaveAttribute("title", "12 Dec 04:00")
})

test("the open skill's pane says where it is loaded", async () => {
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("radio", { name: "All" }))
  for (const [name, loaded] of [
    ["widget-review", "every agent"],
    ["tidy-tips", "agents in alpha"],
  ]) {
    await user.click(screen.getByRole("button", { name }))
    const pane = await screen.findByRole("complementary", { name: "Selected skill" })
    expect(within(pane).getByText("Loaded by").nextElementSibling).toHaveTextContent(loaded)
  }
})

test("search finds a skill by a word of its name or of its description, across every row", async () => {
  feed = bigFeed()
  await open()
  const search = screen.getByRole("textbox", { name: "Search skills" })
  fireEvent.input(search, { target: { value: "lanterns" } })
  expect(rowNames()).toEqual(["deep-needle"])
  fireEvent.input(search, { target: { value: "generated 0100" } })
  expect(rowNames()).toEqual(["skill-0100"])
  fireEvent.input(search, { target: { value: "deep" } })
  expect(rowNames()).toEqual(["deep-needle"])
}, 20000)

test("the kind and loaded-by filters narrow the list, and All with Anywhere restores it", async () => {
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("radio", { name: "Set" }))
  expect(rowNames()).toEqual(["tidy-tips"])
  await user.click(screen.getByRole("radio", { name: "All" }))
  await user.click(screen.getByRole("combobox", { name: "Loaded by" }))
  await user.click(await screen.findByRole("option", { name: "Off" }))
  expect(rowNames()).toEqual(["old-draft"])
  await user.click(screen.getByRole("combobox", { name: "Loaded by" }))
  await user.click(await screen.findByRole("option", { name: "Workspace beta" }))
  expect(rowNames()).toEqual(["gadget-notes"])
  await user.click(screen.getByRole("combobox", { name: "Loaded by" }))
  await user.click(await screen.findByRole("option", { name: "Workspace alpha" }))
  expect(rowNames()).toEqual(["alpha-checklist", "tidy-tips"])
  await user.click(screen.getByRole("combobox", { name: "Loaded by" }))
  await user.click(await screen.findByRole("option", { name: "Anywhere" }))
  expect(rowNames()).toHaveLength(feed instanceof Error ? 0 : feed.skills.length)
})

test("a list of 1,600 skills draws one page, and search still reaches a row beyond it", async () => {
  feed = bigFeed()
  const list = await open()
  expect(within(list).getAllByRole("listitem").length).toBe(50)
  await userEvent.click(screen.getByRole("button", { name: /Show 50 more/ }))
  expect(within(list).getAllByRole("listitem").length).toBe(100)
  fireEvent.input(screen.getByRole("textbox", { name: "Search skills" }), { target: { value: "needle" } })
  expect(rowNames()).toEqual(["deep-needle"])
}, 20000)

test("opening a skill shows its text, and the other files in its folder under it", async () => {
  await open()
  await userEvent.setup().click(screen.getByRole("radio", { name: "Learned" }))
  await userEvent.setup().click(screen.getByRole("button", { name: "widget-review" }))
  expect(await screen.findByLabelText("SKILL.md text")).toHaveTextContent("Steps for widget-review.")
  const files = screen.getByRole("region", { name: "Other files in its folder" })
  expect(within(files).getByText("examples/pr.md")).toBeInTheDocument()
})

test("two places holding one name are told apart by their folder, and a change goes to the folder its row names", async () => {
  const workspacePath = "/home/alpha/ws/widget-review/SKILL.md"
  feed = skillsFeed({
    skills: [
      ...skills(),
      skill({
        name: "widget-review",
        description: "The alpha workspace's copy of the review",
        kind: "workspace",
        scope: "workspace:alpha",
        path: workspacePath,
        workspaces: ["alpha"],
        loaded_by: ["alpha's agents"],
        learned: null,
      }),
    ],
  })
  await open()
  const user = userEvent.setup()
  const workspaceRow = rowsOf().find((r) => within(r).queryByText(workspacePath)) as HTMLElement
  expect(workspaceRow).toBeDefined()
  await user.click(within(workspaceRow).getByRole("button", { name: "widget-review" }))
  expect(await screen.findByLabelText("SKILL.md text")).toHaveTextContent("Steps for widget-review.")
  expect(asked).toContain(`/api/v2/skill?${new URLSearchParams({ name: "widget-review", path: workspacePath })}`)
  await user.click(await screen.findByRole("combobox", { name: "Where it is loaded" }))
  await user.click(await screen.findByRole("option", { name: "Box-wide: every agent" }))
  await user.click(screen.getByRole("button", { name: "Move to..." }))
  expect(posts("scope").map((p) => p.body)).toEqual([{ name: "widget-review", path: workspacePath, scope: "box" }])
})

test("Edit saves the whole text through edit, and a refusal is shown in cel's words", async () => {
  replies.edit = { status: 409, body: { ok: false, message: "the name must stay widget-review: the folder is named for it" } }
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("radio", { name: "Learned" }))
  await user.click(screen.getByRole("button", { name: "widget-review" }))
  await user.click(await screen.findByRole("button", { name: "Edit" }))
  const area = screen.getByRole("textbox", { name: "SKILL.md text" })
  await user.clear(area)
  await user.type(area, "---\nname: widget-review\ndescription: Reviews\n---\n\nNew steps.\n")
  await user.click(screen.getByRole("button", { name: "Save" }))
  expect(posts("edit")).toHaveLength(1)
  expect(posts("edit")[0].body).toEqual({ name: "widget-review", path: pathOf("widget-review"), text: expect.stringContaining("New steps.") })
  expect(posts("edit")[0].csrf).toBe("test-token")
  expect(await screen.findByText("the name must stay widget-review: the folder is named for it")).toBeInTheDocument()
  expect((screen.getByRole("textbox", { name: "SKILL.md text" }) as HTMLTextAreaElement).value).toContain("New steps.")
}, 20000)

test("a saved edit leaves the editor and says agents pick it up at their next start", async () => {
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("radio", { name: "Learned" }))
  await user.click(screen.getByRole("button", { name: "widget-review" }))
  await user.click(await screen.findByRole("button", { name: "Edit" }))
  await user.click(screen.getByRole("button", { name: "Save" }))
  expect(await screen.findByText("Saved widget-review. Agents pick this up at their next start.")).toBeInTheDocument()
  expect(screen.queryByRole("textbox", { name: "SKILL.md text" })).toBeNull()
  expect(screen.getByLabelText("SKILL.md text")).toBeInTheDocument()
})

test("a plane, vendored, set or other skill has no Edit and no Delete, and says why in one line", async () => {
  await open()
  const user = userEvent.setup()
  for (const [name, why] of [
    ["verify", "Refreshed from its pinned source by cel update: change it by PR."],
    ["publish", "Refreshed from its pinned source by cel update: change it by PR."],
    ["tidy-tips", "Refreshed from its pinned source by cel update: change it by PR."],
    ["shared-helper", "Not cel's: it lives in another tool's folder, so cel does not edit it."],
  ] as const) {
    await user.click(screen.getByRole("button", { name }))
    expect(await screen.findByText(why)).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Edit" })).toBeNull()
    expect(screen.queryByRole("button", { name: "Delete" })).toBeNull()
  }
})

test("Delete asks once, naming the skill, and then posts rm for its folder", async () => {
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("radio", { name: "Learned" }))
  await user.click(screen.getByRole("button", { name: "widget-review" }))
  await user.click(await screen.findByRole("button", { name: "Delete" }))
  expect(dialog()).toHaveTextContent("Delete widget-review?")
  expect(dialog()).toHaveTextContent("Moves widget-review to the trash")
  expect(posts("rm")).toHaveLength(0)
  await user.click(screen.getByRole("button", { name: "Move to trash" }))
  expect(posts("rm")).toHaveLength(1)
  expect(posts("rm")[0].body).toEqual({ rows: [{ name: "widget-review", path: pathOf("widget-review") }] })
  expect(await screen.findByText(/Moved 1 skill to the trash: widget-review\./)).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Restore widget-review from the trash" })).toBeInTheDocument()
})

test("a removal cel refuses says which skill it refused and why, and moves nothing", async () => {
  replies.rm = {
    status: 409,
    body: { ok: false, results: [{ name: "widget-review", ok: false, message: "in use by a running agent" }], message: "widget-review: in use by a running agent" },
  }
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("radio", { name: "Learned" }))
  await user.click(screen.getByRole("button", { name: "widget-review" }))
  await user.click(await screen.findByRole("button", { name: "Delete" }))
  await user.click(screen.getByRole("button", { name: "Move to trash" }))
  expect(await screen.findByText("Not moved: widget-review (in use by a running agent).")).toBeInTheDocument()
  expect(screen.queryByRole("button", { name: "Restore widget-review from the trash" })).toBeNull()
})

test("bulk Delete of several skills asks once, naming them, and posts one rm with every row", async () => {
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("radio", { name: "Learned" }))
  await user.click(screen.getByRole("checkbox", { name: "Select widget-review" }))
  await user.click(screen.getByRole("checkbox", { name: "Select old-draft" }))
  await user.click(screen.getByRole("checkbox", { name: "Select gadget-notes" }))
  expect(screen.getByText("3 skills selected")).toBeInTheDocument()
  await user.click(screen.getByRole("button", { name: "Delete 3" }))
  expect(dialog()).toHaveTextContent("Delete 3 skills?")
  expect(dialog()).toHaveTextContent("gadget-notes, old-draft, widget-review")
  await user.click(screen.getByRole("button", { name: "Move to trash" }))
  expect(posts("rm")).toHaveLength(1)
  expect(posts("rm")[0].body).toEqual({
    rows: [
      { name: "gadget-notes", path: pathOf("gadget-notes") },
      { name: "old-draft", path: pathOf("old-draft") },
      { name: "widget-review", path: pathOf("widget-review") },
    ],
  })
}, 20000)

test("bulk Delete is held when a selected skill cannot be deleted", async () => {
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("radio", { name: "All" }))
  await user.click(screen.getByRole("checkbox", { name: "Select widget-review" }))
  await user.click(screen.getByRole("checkbox", { name: "Select tidy-tips" }))
  expect(screen.getByRole("button", { name: "Delete 2" })).toHaveAttribute("aria-disabled", "true")
  await user.click(screen.getByRole("button", { name: "Delete 2" }))
  expect(screen.queryByRole("alertdialog")).toBeNull()
  expect(screen.getByText("Some of these can't be deleted here: tidy-tips.")).toBeInTheDocument()
})

test("Move to... on an open skill posts scope for its folder", async () => {
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("radio", { name: "Learned" }))
  await user.click(screen.getByRole("button", { name: "widget-review" }))
  await user.click(await screen.findByRole("combobox", { name: "Where it is loaded" }))
  await user.click(await screen.findByRole("option", { name: "Workspace beta: its agents" }))
  await user.click(screen.getByRole("button", { name: "Move to..." }))
  expect(posts("scope")).toHaveLength(1)
  expect(posts("scope")[0].body).toEqual({ name: "widget-review", path: pathOf("widget-review"), scope: "workspace:beta" })
  expect(await screen.findByText(/Moved 1 skill to Workspace beta\./)).toBeInTheDocument()
})

test("bulk Move to... posts scope for each selected skill", async () => {
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("radio", { name: "Learned" }))
  await user.click(screen.getByRole("checkbox", { name: "Select widget-review" }))
  await user.click(screen.getByRole("checkbox", { name: "Select gadget-notes" }))
  await user.click(screen.getByRole("combobox", { name: "Move the selected skills to" }))
  await user.click(await screen.findByRole("option", { name: "Off: kept, loaded by no agent" }))
  await user.click(screen.getByRole("button", { name: "Move to..." }))
  expect(posts("scope").map((p) => p.body)).toEqual([
    { name: "gadget-notes", path: pathOf("gadget-notes"), scope: "off" },
    { name: "widget-review", path: pathOf("widget-review"), scope: "off" },
  ])
})

test("Add by paste writes the SKILL.md with its name and description, in the place chosen", async () => {
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("button", { name: "Add a skill" }))
  await user.type(await screen.findByRole("textbox", { name: "Name" }), "field-notes")
  await user.type(screen.getByRole("textbox", { name: "Description" }), "Notes from the field")
  await user.type(screen.getByRole("textbox", { name: "Body" }), "Keep notes short.")
  await user.click(screen.getByRole("combobox", { name: "Where it lives" }))
  await user.click(await screen.findByRole("option", { name: "Workspace alpha: its agents" }))
  await user.click(screen.getByRole("button", { name: "Add skill" }))
  expect(posts("add")).toHaveLength(1)
  expect(posts("add")[0].body).toEqual({
    text: '---\nname: field-notes\ndescription: "Notes from the field"\n---\n\nKeep notes short.\n',
    scope: "workspace:alpha",
  })
  expect(await screen.findByText("Added field-notes to Workspace alpha. Agents pick this up at their next start.")).toBeInTheDocument()
})

test("Add from a URL shows cel's preview before anything is saved", async () => {
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("button", { name: "Add a skill" }))
  await user.click(await screen.findByRole("radio", { name: "From a URL" }))
  const add = screen.getByRole("button", { name: "Add skill" })
  expect(add).toHaveAttribute("aria-disabled", "true")
  await user.type(screen.getByRole("textbox", { name: "GitHub link" }), "https://github.com/alpha/skills/blob/main/linked/SKILL.md")
  await user.click(screen.getByRole("button", { name: "Check the link" }))
  expect(await screen.findByLabelText("Preview from cel")).toHaveTextContent("Links to a skill")
  expect(posts("add")).toHaveLength(0)
  await user.click(screen.getByRole("button", { name: "Add skill" }))
  expect(posts("add-check").map((p) => p.body)).toEqual([{ url: "https://github.com/alpha/skills/blob/main/linked/SKILL.md" }])
  expect(posts("add").map((p) => p.body)).toEqual([{ url: "https://github.com/alpha/skills/blob/main/linked/SKILL.md", scope: "box" }])
})

test("a link cel will not check says why in its words, and nothing can be added", async () => {
  replies["add-check"] = { status: 409, body: { ok: false, message: "not a SKILL.md: no frontmatter at the top" } }
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("button", { name: "Add a skill" }))
  await user.click(await screen.findByRole("radio", { name: "From a URL" }))
  await user.type(screen.getByRole("textbox", { name: "GitHub link" }), "https://github.com/alpha/skills/blob/main/SKILL.md")
  await user.click(screen.getByRole("button", { name: "Check the link" }))
  expect(await screen.findByRole("alert")).toHaveTextContent("not a SKILL.md: no frontmatter at the top")
  expect(screen.getByRole("button", { name: "Add skill" })).toHaveAttribute("aria-disabled", "true")
})

test("each set's switch turns it on or off in one workspace through set-on or set-off", async () => {
  await open()
  const user = userEvent.setup()
  const set = screen.getByRole("article", { name: "Set tidy-set" })
  await user.click(within(set).getByRole("switch", { name: "tidy-set in beta" }))
  expect(posts("set-on").map((p) => p.body)).toEqual([{ set: "tidy-set", ws: "beta" }])
  await user.click(within(set).getByRole("switch", { name: "tidy-set in alpha" }))
  expect(posts("set-off").map((p) => p.body)).toEqual([{ set: "tidy-set", ws: "alpha" }])
  expect(await screen.findByText("tidy-set is off in alpha. Agents pick this up at their next start.")).toBeInTheDocument()
})

test("a skill's switches say where it is off and post off or on for that workspace or product", async () => {
  feed = skillsFeed({ skills: skills().map((s) => (s.name === "widget-review" ? { ...s, off_in: ["workspace:alpha"] } : s)) })
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("radio", { name: "Learned" }))
  await user.click(screen.getByRole("button", { name: "widget-review" }))
  const alpha = await screen.findByRole("switch", { name: "widget-review in alpha" })
  expect(alpha).toHaveAttribute("aria-checked", "false")
  expect(screen.getByRole("switch", { name: "widget-review in beta" })).toHaveAttribute("aria-checked", "true")
  // widget inherits alpha's switch: its own list is empty, but its workspace holds the skill off
  const product = screen.getByRole("switch", { name: "widget-review in alpha/widget" })
  expect(product).toHaveAttribute("aria-checked", "false")
  expect(screen.getByText("off through alpha")).toBeInTheDocument()
  await user.click(alpha)
  expect(posts("on").map((p) => p.body)).toEqual([{ name: "widget-review", ws: "alpha" }])
  await user.click(screen.getByRole("switch", { name: "widget-review in beta" }))
  expect(posts("off").map((p) => p.body)).toEqual([{ name: "widget-review", ws: "beta" }])
})

test("a switched-off learned skill is honoured by omp, so no runtime is named as still loading it", async () => {
  feed = skillsFeed({ skills: skills().map((s) => (s.name === "widget-review" ? { ...s, off_in: ["workspace:beta"] } : s)) })
  await open()
  await userEvent.setup().click(screen.getByRole("radio", { name: "Learned" }))
  await userEvent.setup().click(screen.getByRole("button", { name: "widget-review" }))
  await screen.findByRole("heading", { name: "widget-review" })
  expect(screen.getByText("Off in")).toBeInTheDocument()
  expect(screen.queryByText(/still loaded by/)).toBeNull()
})

test("a skill switched off in some places says so on its list row", async () => {
  feed = skillsFeed({ skills: skills().map((s) => (s.name === "widget-review" ? { ...s, off_in: ["workspace:alpha", "product:alpha/widget"] } : s)) })
  await open()
  await userEvent.setup().click(screen.getByRole("radio", { name: "Learned" }))
  const row = screen.getByRole("button", { name: "widget-review" }).closest("li")
  expect(row).toHaveTextContent("Off in 2 places")
})

test("a set's switch says it is turning on at once, holds until cel answers, and a second press sends nothing", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  await open()
  const sw = within(screen.getByRole("article", { name: "Set tidy-set" })).getByRole("switch", { name: "tidy-set in beta" })
  await user.click(sw)
  expect(screen.getByText("Turning tidy-set on in beta.")).toBeInTheDocument()
  expect(sw).toHaveAttribute("aria-checked", "false")
  expect(sw).toHaveAttribute("aria-disabled", "true")
  await user.click(sw)
  resolve()
  expect(await screen.findByText("tidy-set is on in beta. Agents pick this up at their next start.")).toBeInTheDocument()
  expect(screen.queryByText("Turning tidy-set on in beta.")).toBeNull()
  expect(posts("set-on")).toHaveLength(1)
})

test("a skill's switch says what it is turning at once, does not flip until cel answers, and a refusal says cel's reason", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  replies.off = { status: 409, body: { ok: false, message: "widget-review is the only copy in beta" } }
  await open()
  await user.click(screen.getByRole("radio", { name: "Learned" }))
  await user.click(screen.getByRole("button", { name: "widget-review" }))
  const beta = await screen.findByRole("switch", { name: "widget-review in beta" })
  await user.click(beta)
  expect(screen.getByText("Turning widget-review off in beta.")).toBeInTheDocument()
  expect(beta).toHaveAttribute("aria-checked", "true")
  expect(beta).toHaveAttribute("aria-disabled", "true")
  resolve()
  expect(await screen.findByText("widget-review is the only copy in beta")).toBeInTheDocument()
  expect(screen.queryByText("Turning widget-review off in beta.")).toBeNull()
  expect(screen.getByRole("switch", { name: "widget-review in beta" })).toHaveAttribute("aria-checked", "true")
  expect(screen.getByRole("switch", { name: "widget-review in beta" })).not.toHaveAttribute("aria-disabled", "true")
  expect(posts("off")).toHaveLength(1)
})

test("Move to trash says it is moving the skill at once, and the row stays until cel answers", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  await open()
  await user.click(screen.getByRole("radio", { name: "Learned" }))
  await user.click(screen.getByRole("button", { name: "widget-review" }))
  await user.click(await screen.findByRole("button", { name: "Delete" }))
  await user.click(screen.getByRole("button", { name: "Move to trash" }))
  expect(screen.getByText("Moving widget-review to the trash.")).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Delete" })).toHaveAttribute("aria-disabled", "true")
  expect(rowNames()).toContain("widget-review")
  resolve()
  expect(await screen.findByText(/Moved 1 skill to the trash: widget-review\./)).toBeInTheDocument()
  expect(posts("rm")).toHaveLength(1)
})

test("Restore says it is restoring at once, and when cel gives no answer it says so and reads the skills again", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  failing = true
  feed = skillsFeed({ audit: audit() })
  await open()
  const before = asked.filter((u) => u === "/api/v2/skills").length
  await user.click(screen.getByRole("button", { name: "Restore tidy-recipe" }))
  expect(screen.getByText("Restoring tidy-recipe from the trash.")).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Restore tidy-recipe" })).toHaveAttribute("aria-disabled", "true")
  resolve()
  expect(await screen.findByText(NO_ANSWER)).toBeInTheDocument()
  await waitFor(() => expect(asked.filter((u) => u === "/api/v2/skills").length).toBeGreaterThan(before))
  expect(screen.queryByText("Restoring tidy-recipe from the trash.")).toBeNull()
})

test("Move to... says where it is moving the skill at once, and a refusal says cel's reason and moves nothing", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  replies.scope = { status: 409, body: { ok: false, message: "beta's lead holds this skill" } }
  await open()
  await user.click(screen.getByRole("radio", { name: "Learned" }))
  await user.click(screen.getByRole("button", { name: "widget-review" }))
  await user.click(await screen.findByRole("combobox", { name: "Where it is loaded" }))
  await user.click(await screen.findByRole("option", { name: "Workspace beta: its agents" }))
  await user.click(screen.getByRole("button", { name: "Move to..." }))
  expect(screen.getByText("Moving widget-review to Workspace beta.")).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Move to..." })).toHaveAttribute("aria-disabled", "true")
  resolve()
  expect(await screen.findByText("Not moved: widget-review (beta's lead holds this skill).")).toBeInTheDocument()
  expect(screen.queryByText("Moving widget-review to Workspace beta.")).toBeNull()
  expect(posts("scope")).toHaveLength(1)
})

test("Save says it is saving at once, and when cel gives no answer the editor keeps the text and says so", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  failing = true
  await open()
  await user.click(screen.getByRole("radio", { name: "Learned" }))
  await user.click(screen.getByRole("button", { name: "widget-review" }))
  await user.click(await screen.findByRole("button", { name: "Edit" }))
  await user.click(screen.getByRole("button", { name: "Save" }))
  expect(screen.getByText("Saving widget-review.")).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Save" })).toHaveAttribute("aria-disabled", "true")
  resolve()
  expect(await screen.findByText(NO_ANSWER)).toBeInTheDocument()
  expect((screen.getByRole("textbox", { name: "SKILL.md text" }) as HTMLTextAreaElement).value).toContain("Steps for widget-review.")
  expect(posts("edit")).toHaveLength(1)
})

test("Check the link says it is checking at once, and Add skill waits until cel has answered", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  await open()
  await user.click(screen.getByRole("button", { name: "Add a skill" }))
  await user.click(await screen.findByRole("radio", { name: "From a URL" }))
  await user.type(screen.getByRole("textbox", { name: "GitHub link" }), "https://github.com/alpha/skills/blob/main/linked/SKILL.md")
  await user.click(screen.getByRole("button", { name: "Check the link" }))
  expect(screen.getByText("Checking the link.")).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Add skill" })).toHaveAttribute("aria-disabled", "true")
  resolve()
  expect(await screen.findByLabelText("Preview from cel")).toHaveTextContent("Links to a skill")
  expect(screen.getByRole("button", { name: "Add skill" })).not.toHaveAttribute("aria-disabled", "true")
})

test("Add skill says what it is adding at once, and the dialog stays open until cel has answered", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  await open()
  await user.click(screen.getByRole("button", { name: "Add a skill" }))
  await user.type(await screen.findByRole("textbox", { name: "Name" }), "field-notes")
  await user.type(screen.getByRole("textbox", { name: "Description" }), "Notes from the field")
  await user.type(screen.getByRole("textbox", { name: "Body" }), "Keep notes short.")
  await user.click(screen.getByRole("combobox", { name: "Where it lives" }))
  await user.click(await screen.findByRole("option", { name: "Workspace alpha: its agents" }))
  await user.click(screen.getByRole("button", { name: "Add skill" }))
  expect(screen.getByText("Adding field-notes to Workspace alpha.")).toBeInTheDocument()
  expect(screen.getByRole("dialog")).toBeInTheDocument()
  await user.click(screen.getByRole("button", { name: "Adding…" }))
  resolve()
  expect(await screen.findByText("Added field-notes to Workspace alpha. Agents pick this up at their next start.")).toBeInTheDocument()
  expect(posts("add")).toHaveLength(1)
})

test("a loading feed is not an empty list of skills or sets", async () => {
  feed = skillsFeed({ skills: [], sets: [], loading: ["skills"] })
  history.replaceState(null, "", "/skills")
  render(<App />)
  expect(await screen.findByText(/Reading the skills from cel/)).toBeInTheDocument()
  expect(screen.queryByText(/No (skills|sets) on this box/)).toBeNull()
})

test("a feed that cannot be read is said to be unknown, never drawn as no skills", async () => {
  feed = new Error("502 cel skills list exited 1 with no answer")
  history.replaceState(null, "", "/skills")
  render(<App />)
  expect(await screen.findByText(/Shown as unknown, not as none/)).toBeInTheDocument()
  expect(screen.queryByText("No skills on this box.")).toBeNull()
})

test("the keyboard reaches search, the filters and Add; Enter opens the dialog and Escape returns focus to Add", async () => {
  const user = userEvent.setup()
  await open()
  const add = screen.getByRole("button", { name: "Add a skill" })
  const reached: Element[] = []
  for (let i = 0; i < 120 && document.activeElement !== add; i++) {
    await user.tab()
    reached.push(document.activeElement as Element)
  }
  expect(add).toHaveFocus()
  expect(reached).toContain(screen.getByRole("textbox", { name: "Search skills" }))
  expect(reached).toContain(screen.getByRole("radio", { name: "Installed" }))
  await user.keyboard("{Enter}")
  await screen.findByRole("dialog")
  await user.keyboard("{Escape}")
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
  expect(add).toHaveFocus()
})

test("the Skills screen opens on Installed: no learned skill is listed, and the count says how many are learned", async () => {
  await open()
  expect(screen.getByRole("radio", { name: "Installed" })).toBeChecked()
  expect(rowNames()).toEqual(["alpha-checklist", "publish", "shared-helper", "tidy-tips", "verify"])
  expect(screen.getByText(/5 installed skills/)).toBeInTheDocument()
  expect(screen.getByText(/4 learned \(Learned shows them\)/)).toBeInTheDocument()
})

test("choosing Learned lists the learned skills, and Installed is one click back", async () => {
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("radio", { name: "Learned" }))
  expect(rowNames()).toEqual(["gadget-notes", "old-draft", "widget-recipe", "widget-review"])
  await user.click(screen.getByRole("radio", { name: "Installed" }))
  expect(rowNames()).toEqual(["alpha-checklist", "publish", "shared-helper", "tidy-tips", "verify"])
})

test("a search that matches only learned skills shows none under Installed, says they are in Learned, and Learned lists them", async () => {
  await open()
  const user = userEvent.setup()
  fireEvent.input(screen.getByRole("textbox", { name: "Search skills" }), { target: { value: "widget" } })
  expect(rowNames()).toEqual([])
  expect(screen.getByText(/0 of 5 installed skills/)).toBeInTheDocument()
  expect(screen.getByText(/2 more in Learned/)).toBeInTheDocument()
  await user.click(screen.getByRole("radio", { name: "Learned" }))
  expect(rowNames()).toEqual(["widget-recipe", "widget-review"])
})

test("the kind choice stays while the owner opens a skill, goes to another screen and back, and after a change", async () => {
  await open()
  const user = userEvent.setup()
  await user.click(screen.getByRole("radio", { name: "Learned" }))
  await user.click(screen.getByRole("button", { name: "widget-review" }))
  await screen.findByLabelText("SKILL.md text")
  expect(screen.getByRole("radio", { name: "Learned" })).toBeChecked()
  await user.click(screen.getByRole("link", { name: "Home" }))
  await waitFor(() => expect(location.pathname).toBe("/"))
  await openFromPalette(user, "Skills")
  expect(await screen.findByRole("radio", { name: "Learned" })).toBeChecked()
  expect(rowNames()).toEqual(["gadget-notes", "old-draft", "widget-recipe", "widget-review"])
  await user.click(screen.getByRole("button", { name: "widget-review" }))
  const before = asked.filter((u) => u === "/api/v2/skills").length
  await user.click(screen.getByRole("combobox", { name: "Where it is loaded" }))
  await user.click(await screen.findByRole("option", { name: "Workspace beta: its agents" }))
  await user.click(screen.getByRole("button", { name: "Move to..." }))
  expect(posts("scope").map((p) => p.body)).toEqual([{ name: "widget-review", path: pathOf("widget-review"), scope: "workspace:beta" }])
  expect(await screen.findByText(/Moved 1 skill to/)).toBeInTheDocument()
  await waitFor(() => expect(asked.filter((u) => u === "/api/v2/skills").length).toBeGreaterThan(before))
  expect(screen.getByRole("radio", { name: "Learned" })).toBeChecked()
  expect(rowNames()).toEqual(["gadget-notes", "old-draft", "widget-recipe", "widget-review"])
})
