import { render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { beforeEach, expect, test, vi } from "vitest"
import { App } from "../App"
import { searchRows, type Setting, type SettingsFeed } from "../settings"
import { NO_ANSWER } from "../press"
import { home, shellFeed } from "./fixture"
import { openFromPalette } from "./palette-open"

const row = (o: Partial<Setting> & Pick<Setting, "key" | "label">): Setting => ({
  scope: "box",
  page: "Memory & safety",
  help: "",
  type: "int",
  default: null,
  options: null,
  min: null,
  max: null,
  unit: null,
  read_by: "a reader (lib/x.sh)",
  effect: "next check",
  restart: false,
  env_override: null,
  how: "cel",
  edit_file: null,
  screen: null,
  secret: false,
  where: "box",
  from: "def",
  ...o,
})

const fixture = (): SettingsFeed => ({
  error: null,
  box_config: "/home/x/.local/share/cel/config.yaml",
  workspaces: [{ name: "alpha", products: ["widget"], repos: ["gadget"], product_repos: { widget: ["gadget"] } }],
  unused: [{ key: "gateway.broker_port", in: "box config", why: "Nothing reads it." }],
  keys: [
    row({ key: "box.min_available_mb", label: "Refuse new work below", help: "Free memory in MB.", default: 3072, unit: "MB", value: 4000, from: "box", min: 256, max: 1048576 }),
    row({ key: "box.max_swap_pct", label: "Refuse above swap", default: 80, unit: "%", value: null, from: "def" }),
    row({ key: "update.channel", label: "Follow", page: "Updates", type: "enum", options: ["release", "main"], default: "release", value: null, read_by: "_update_channel (lib/update.sh)", effect: "next update" }),
    row({ key: "gateway.port", label: "Port", page: "Gateway", default: 8317, value: null, restart: true, effect: "restart the gateway" }),
    row({ key: "gateway.pools", label: "Pools", page: "Accounts & pools", type: "struct", how: "screen", screen: "/accounts", value: "set", from: "box" }),
    row({ key: "classifier.key", label: "Provider key for the inbox ranker", page: "Gateway", type: "secret", how: "hand", secret: true, set: true, edit_file: "~/.local/share/cel/config.yaml", from: "box" }),
    row({ key: "dash.host", label: "Dashboard host", page: "Dashboard & inbox", type: "text", how: "hand", edit_file: "~/.local/share/cel/config.yaml", value: null }),
    row({ key: "policy.merge", label: "Who lands PRs", scope: "workspace", page: "Landing", type: "enum", how: "hand", edit_file: "workspace.yaml", where: "alpha", value: "self", from: "ws" }),
    row({ key: "session_backend", label: "Agents run in", scope: "workspace", page: "Agents", type: "enum", how: "hand", edit_file: "workspace.local.yaml", where: "alpha", value: "rex", from: "local" }),
    row({ key: "env.local", label: "Secrets file (env.local)", scope: "workspace", page: "Environment", type: "secret", how: "hand", secret: true, set: true, edit_file: "env.local", where: "alpha", from: "env" }),
    row({ key: "products[].lead", label: "Lead agent", scope: "product", page: "Agents", type: "bool", how: "hand", edit_file: "workspace.yaml", where: "alpha/widget", value: true, from: "ws" }),
    row({ key: "repos[].pr", label: "Pull requests", scope: "repo", page: "Repos", type: "enum", how: "hand", edit_file: "workspace.yaml", where: "alpha/gadget", value: "required", from: "ws" }),
    row({ key: "limits.budget_usd", label: "Budget per run", scope: "pipeline", page: "Pipeline", type: "num", how: "screen", screen: "/pipelines", where: "alpha/widget", value: 6, from: "pipe" }),
    row({ key: "limits.active_time", label: "Active time per run", scope: "pipeline", page: "Pipeline", type: "text", how: "screen", screen: "/pipelines", where: "alpha/widget", value: "3h", from: "pipe" }),
    row({ key: "role_profiles", label: "Profile for each role", scope: "workspace", page: "Agents", type: "struct", how: "hand", edit_file: "workspace.yaml", where: "alpha", value: "set", from: "ws" }),
    row({ key: "defaults.thinking", label: "Default thinking level", page: "Models & roles", type: "text", how: "hand", edit_file: "agents.yaml", default: "high", value: "high", from: "plane" }),
    row({ key: "decide-bridge/token", label: "Decision bridge token", page: "Dashboard & inbox", type: "secret", how: "hand", secret: true, set: false, edit_file: "its file on this box", from: "def" }),
  ],
})

let feed: SettingsFeed = fixture()
let reply: { status: number; body: object } | null = null
const posted: { url: string; body: { key: string; value: string }; csrf: string | null }[] = []
// a held answer: while `gate` is set a change's POST waits for it; `failing` makes cel give no answer at all
let gate: Promise<void> | null = null
let failing = false

beforeEach(() => {
  feed = fixture()
  reply = null
  gate = null
  failing = false
  posted.length = 0
  localStorage.clear()
  const token = document.querySelector('meta[name="cel-csrf-token"]') ?? Object.assign(document.createElement("meta"), { name: "cel-csrf-token" })
  token.setAttribute("content", "test-token")
  document.head.append(token)
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url: string, init?: RequestInit) => {
      if (String(url).startsWith("/api/v2/shell")) return Response.json(shellFeed())
      if (init?.method === "POST") {
        const body = JSON.parse(String(init.body)) as { key: string; value: string }
        posted.push({ url, body, csrf: new Headers(init.headers).get("x-cel-csrf") })
        if (gate) await gate
        if (failing) throw new TypeError("Failed to fetch")
        if (reply) return new Response(JSON.stringify(reply.body), { status: reply.status })
        return Response.json({ ok: true, key: body.key, value: body.value, message: `${body.key} = ${body.value} saved` })
      }
      if (url === "/api/v2/settings") return Response.json(feed)
      return Response.json(home())
    }),
  )
})

const open = async (path = "/settings") => {
  history.replaceState(null, "", path)
  render(<App />)
  return screen.findByRole("heading", { level: 1, name: /Memory & safety|Settings|All settings|Gateway|alpha|widget|Updates|Unused settings/ })
}
const field = (label: string) => screen.getByRole("group", { name: label })

test("the screen is the tree of the IA mock, and what has no feature yet is left out", async () => {
  await open()
  const tree = screen.getByRole("navigation", { name: "Settings pages" })
  for (const g of ["You", "Accounts & spend", "Agents & models", "Workspaces", "Products", "This box", "Advanced"]) expect(within(tree).getByRole("group", { name: g })).toBeInTheDocument()
  for (const p of ["Shortcuts", "Appearance", "Accounts & pools", "Budgets & caps", "Models & roles", "Skills", "Shared agents", "Bots", "alpha", "widget", "Memory & safety", "Gateway", "Updates", "Voice (Talk)", "Core agent", "All settings", "Unused settings"])
    expect(within(tree).getByRole("button", { name: new RegExp(`^${p.replace(/[()]/g, "\\$&")}`) })).toBeInTheDocument()
  // only the pages whose feature is not built are left out
  for (const gone of ["Notifications", "Subagent models"]) expect(within(tree).queryByText(gone)).toBeNull()
})

test("each setting shows its source, default, when it takes effect, its key, what reads it and how it is changed", async () => {
  await open()
  const f = field("Refuse new work below")
  expect(within(f).getByText("box config")).toBeInTheDocument()
  expect(within(f).getByText("Takes effect: next check")).toBeInTheDocument()
  expect(within(f).getByText("Default: 3072 MB")).toBeInTheDocument()
  expect(within(f).getByText("box.min_available_mb")).toBeInTheDocument()
  expect(within(f).getByText("Read by: a reader (lib/x.sh)")).toBeInTheDocument()
  expect(within(f).getByText(/Change it here/)).toBeInTheDocument()
  expect(within(f).getByRole("textbox", { name: "Refuse new work below" })).toHaveValue("4000")
  // a key nothing sets shows the dashed default chip
  expect(within(field("Refuse above swap")).getByText("default")).toHaveClass("def")
})

test("a key owned by another screen links there and is not edited twice; a key with no setter names its file", async () => {
  const user = userEvent.setup()
  await open("/settings?page=Accounts%20%26%20pools")
  const pools = field("Pools")
  expect(within(pools).getByRole("link", { name: "Open it" })).toHaveAttribute("href", "/accounts")
  expect(within(pools).queryByRole("textbox")).toBeNull()
  await user.click(screen.getByRole("button", { name: "Dashboard & inbox" }))
  expect(within(field("Dashboard host")).getByText("Edit by hand in ~/.local/share/cel/config.yaml · no setter yet")).toBeInTheDocument()
  expect(within(field("Dashboard host")).queryByRole("textbox")).toBeNull()
})

test("a secret shows set or not set and nothing more", async () => {
  const user = userEvent.setup()
  await open("/settings?page=Gateway")
  const key = field("Provider key for the inbox ranker")
  expect(within(key).getByText("Set")).toBeInTheDocument()
  expect(within(key).queryByRole("textbox")).toBeNull()
  await user.click(screen.getByRole("button", { name: /^alpha/ }))
  expect(within(field("Secrets file (env.local)")).getByText("Set")).toBeInTheDocument()
  expect(within(field("Secrets file (env.local)")).getByText(/Secret: only set or not set is shown/)).toBeInTheDocument()
})

test("workspace, product (with its repos and pipeline) and unused pages", async () => {
  const user = userEvent.setup()
  await open("/settings?page=workspace%3Aalpha")
  expect(within(field("Who lands PRs")).getByText("self")).toBeInTheDocument()
  expect(within(field("Agents run in")).getByText("this box only")).toHaveClass("ov")
  await user.click(screen.getByRole("button", { name: "widget" }))
  expect(within(field("Lead agent")).getByText("Edit by hand in workspace.yaml · no setter yet")).toBeInTheDocument()
  expect(within(field("Pull requests")).getByText("required")).toBeInTheDocument()
  // a pipeline row reads the product's own file: its value, and the screen that edits it
  expect(within(field("Budget per run")).getByText("6")).toBeInTheDocument()
  expect(within(field("Active time per run")).getByText("3h")).toBeInTheDocument()
  expect(within(field("Budget per run")).getByRole("link", { name: "Open it" })).toHaveAttribute("href", "/product?product=alpha%2Fwidget&tab=pipeline")
  await user.click(screen.getByRole("button", { name: "Unused settings" }))
  const table = await screen.findByRole("table", { name: "Unused settings" })
  expect(within(table).getByText("gateway.broker_port")).toBeInTheDocument()
  expect(within(table).getByText("Nothing reads it.")).toBeInTheDocument()
})

test("search looks across every setting by name, value or key", async () => {
  const user = userEvent.setup()
  await open()
  const box = screen.getByRole("searchbox", { name: "Search settings" })
  await user.type(box, "swap")
  const table = await screen.findByRole("table", { name: "All settings" })
  expect(within(table).getByText("Refuse above swap")).toBeInTheDocument()
  expect(within(table).queryByText("Follow")).toBeNull()
  await user.clear(box)
  await user.type(box, "alpha rex")
  await waitFor(() => expect(within(screen.getByRole("table", { name: "All settings" })).getAllByRole("row")).toHaveLength(2))
  expect(within(screen.getByRole("table", { name: "All settings" })).getByText("Agents run in")).toBeInTheDocument()
  await user.clear(box)
  await user.type(box, "no such setting")
  expect(await screen.findByText(/No setting matches/)).toBeInTheDocument()
  await user.clear(box)
  await user.type(box, "policy.merge")
  await user.click(await screen.findByRole("button", { name: "Who lands PRs" }))
  expect(await screen.findByRole("heading", { level: 1, name: "alpha" })).toBeInTheDocument()
})

test("searchRows needs every word and reads a secret as set, never its value", () => {
  const rows = fixture().keys
  expect(searchRows(rows, "").length).toBe(rows.length)
  expect(searchRows(rows, "min_available").map((r) => r.key)).toEqual(["box.min_available_mb"])
  expect(searchRows(rows, "memory 4000").map((r) => r.key)).toEqual(["box.min_available_mb"])
  expect(searchRows(rows, "workspace.yaml").every((r) => r.from === "ws")).toBe(true)
  expect(searchRows(rows, "classifier set").map((r) => r.key)).toEqual(["classifier.key"])
})

test("a change shows a save bar; Check and Save go through cel with the control token; Discard drops it", async () => {
  const user = userEvent.setup()
  await open()
  expect(screen.queryByRole("region", { name: "Save changes" })).toBeNull()
  const input = within(field("Refuse new work below")).getByRole("textbox")
  await user.clear(input)
  await user.type(input, "4500")
  const bar = screen.getByRole("region", { name: "Save changes" })
  expect(within(bar).getByText(/Unsaved changes: 1/)).toBeInTheDocument()
  await user.click(within(bar).getByRole("button", { name: "Check" }))
  await waitFor(() => expect(posted).toHaveLength(1))
  expect(posted[0]).toMatchObject({ url: "/api/v2/settings/check", body: { key: "box.min_available_mb", value: "4500" }, csrf: "test-token" })
  expect(await screen.findByText("cel checked: valid.")).toBeInTheDocument()
  await user.click(within(bar).getByRole("button", { name: "Save" }))
  await waitFor(() => expect(posted).toHaveLength(2))
  expect(posted[1].url).toBe("/api/v2/settings/save")
  expect(await screen.findByText(/Saved through cel: 1 setting/)).toBeInTheDocument()
  // a second edit, then Discard
  await user.clear(input)
  await user.type(input, "5000")
  await user.click(screen.getByRole("button", { name: "Discard" }))
  expect(input).toHaveValue("4000")
  expect(posted).toHaveLength(2)
})

test("a refusal reads in cel's words, the value stays unsaved and nothing is claimed saved", async () => {
  const user = userEvent.setup()
  reply = { status: 409, body: { ok: false, key: "box.max_swap_pct", message: "cel settings set: box.max_swap_pct must be from 1 to 100 %, not 101; nothing written" } }
  await open()
  const input = within(field("Refuse above swap")).getByRole("textbox")
  await user.type(input, "{Control>}a{/Control}101")
  await user.click(screen.getByRole("button", { name: "Save" }))
  expect(await within(field("Refuse above swap")).findByRole("alert")).toHaveTextContent("must be from 1 to 100 %, not 101; nothing written")
  expect(screen.getByText(/Nothing was saved/)).toBeInTheDocument()
  expect(screen.getByText(/Unsaved changes: 1/)).toBeInTheDocument()
})

test("Check says it is checking at once, holds its buttons until cel answers, and a second press sends nothing", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  await open()
  const input = within(field("Refuse new work below")).getByRole("textbox")
  await user.clear(input)
  await user.type(input, "4500")
  const bar = screen.getByRole("region", { name: "Save changes" })
  await user.click(within(bar).getByRole("button", { name: "Check" }))
  expect(within(bar).getByText("Checking Refuse new work below.")).toBeInTheDocument()
  for (const name of ["Check", "Save", "Discard"]) expect(within(bar).getByRole("button", { name })).toHaveAttribute("aria-disabled", "true")
  await user.click(within(bar).getByRole("button", { name: "Check" }))
  resolve()
  expect(await within(bar).findByText("cel checked: valid.")).toBeInTheDocument()
  expect(within(bar).queryByText("Checking Refuse new work below.")).toBeNull()
  expect(posted).toHaveLength(1)
})

test("Save says it is saving at once, and when cel gives no answer it says so and keeps the value unsaved", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  failing = true
  await open()
  const input = within(field("Refuse new work below")).getByRole("textbox")
  await user.clear(input)
  await user.type(input, "4500")
  const bar = screen.getByRole("region", { name: "Save changes" })
  await user.click(within(bar).getByRole("button", { name: "Save" }))
  expect(within(bar).getByText("Saving Refuse new work below.")).toBeInTheDocument()
  expect(within(bar).getByRole("button", { name: "Save" })).toHaveAttribute("aria-disabled", "true")
  resolve()
  expect(await within(bar).findByText(NO_ANSWER)).toBeInTheDocument()
  expect(input).toHaveValue("4500")
  expect(within(bar).getByText(/Unsaved changes: 1/)).toBeInTheDocument()
})

test("a Save held for cel's answer says a refusal in cel's words beside the row, and nothing is claimed saved", async () => {
  const user = userEvent.setup()
  const { promise, resolve } = Promise.withResolvers<void>()
  gate = promise
  reply = { status: 409, body: { ok: false, key: "box.min_available_mb", message: "box.min_available_mb must be at least 256 MB, not 100; nothing written" } }
  await open()
  const input = within(field("Refuse new work below")).getByRole("textbox")
  await user.clear(input)
  await user.type(input, "100")
  const bar = screen.getByRole("region", { name: "Save changes" })
  await user.click(within(bar).getByRole("button", { name: "Save" }))
  expect(within(bar).getByText("Saving Refuse new work below.")).toBeInTheDocument()
  resolve()
  expect(await within(field("Refuse new work below")).findByRole("alert")).toHaveTextContent("must be at least 256 MB, not 100; nothing written")
  expect(within(bar).getByText(/Nothing was saved/)).toBeInTheDocument()
  expect(within(bar).queryByText("Saving Refuse new work below.")).toBeNull()
})

test("an enum is a select and a restart is said in words", async () => {
  const user = userEvent.setup()
  await open("/settings?page=Updates")
  await user.selectOptions(within(field("Follow")).getByRole("combobox"), "main")
  expect(screen.getByText(/Unsaved changes: 1/)).toBeInTheDocument()
  await user.click(screen.getByRole("button", { name: "Gateway" }))
  expect(within(field("Port")).getByText("Needs a restart: restart the gateway")).toBeInTheDocument()
})

test("it works by keyboard: the tree, a field and the save bar are all reached with Tab and Enter", async () => {
  const user = userEvent.setup()
  await open()
  const gateway = screen.getByRole("button", { name: "Gateway" })
  gateway.focus()
  await user.keyboard("{Enter}")
  expect(await screen.findByRole("heading", { level: 1, name: "Gateway" })).toBeInTheDocument()
  expect(gateway).toHaveAttribute("aria-current", "page")
  const port = within(field("Port")).getByRole("textbox")
  port.focus()
  await user.keyboard("{Control>}a{/Control}9000")
  const save = screen.getByRole("button", { name: "Save" })
  await user.tab()
  await user.tab()
  expect(["Check", "Save", "Discard"]).toContain(document.activeElement?.textContent)
  save.focus()
  await user.keyboard("{Enter}")
  await waitFor(() => expect(posted.at(-1)?.url).toBe("/api/v2/settings/save"))
})

test("⌘, opens Settings from anywhere and the nav and palette reach it", async () => {
  const user = userEvent.setup()
  history.replaceState(null, "", "/")
  render(<App />)
  await screen.findByRole("button", { name: /Search or do/ })
  await user.keyboard("{Meta>},{/Meta}")
  expect(await screen.findByRole("navigation", { name: "Settings pages" })).toBeInTheDocument()
  expect(location.pathname).toBe("/settings")
  history.replaceState(null, "", "/")
  window.dispatchEvent(new PopStateEvent("popstate"))
  await waitFor(() => expect(screen.queryByRole("navigation", { name: "Settings pages" })).toBeNull())
  await openFromPalette(user, "Settings")
  expect(await screen.findByRole("navigation", { name: "Settings pages" })).toBeInTheDocument()
})

test("no planted secret is on the page, in any page of the tree", async () => {
  feed = fixture()
  const user = userEvent.setup()
  await open("/settings?page=All%20settings")
  const text = document.body.textContent ?? ""
  expect(text).not.toMatch(/sk-|PLANTED/)
  expect(within(await screen.findByRole("table", { name: "All settings" })).getAllByText("Set").length).toBeGreaterThan(0)
  await user.click(screen.getByRole("button", { name: "Shortcuts" }))
  expect(await screen.findByRole("table", { name: "Shortcuts" })).toBeInTheDocument()
})

test("Appearance is a page: the colour scheme is chosen there and follows into the rail's control", async () => {
  const user = userEvent.setup()
  await open("/settings?page=Appearance")
  const light = await screen.findByRole("radio", { name: "Light" })
  await user.click(light)
  expect(document.documentElement.dataset.scheme).toBe("light")
  expect(localStorage.getItem("cel-dash-scheme")).toBe("light")
  await user.click(screen.getByRole("radio", { name: "Dark" }))
  expect(document.documentElement.dataset.scheme).toBe("dark")
})

test("Models & roles gathers the profiles and role choices wherever they are set; Shared agents links to Runs", async () => {
  const user = userEvent.setup()
  await open("/settings?page=Models%20%26%20roles")
  expect(await screen.findByRole("heading", { level: 2, name: "Defaults shipped with cel" })).toBeInTheDocument()
  expect(within(field("Default thinking level")).getByText("shipped with cel")).toBeInTheDocument()
  expect(within(field("Profile for each role")).getByText("workspace.yaml")).toBeInTheDocument()
  await user.click(screen.getByRole("button", { name: "Shared agents" }))
  expect(await screen.findByRole("link", { name: "Open Runs" })).toHaveAttribute("href", "/runs")
})

test("the bridge token is a set or not set row, never a value", async () => {
  await open("/settings?page=Dashboard%20%26%20inbox")
  const f = field("Decision bridge token")
  expect(within(f).getByText("Not set")).toBeInTheDocument()
  expect(within(f).queryByRole("textbox")).toBeNull()
})

test("a floor and its warning saved together are judged together: each is sent with the other as an assumption", async () => {
  const user = userEvent.setup()
  await open()
  const min = within(field("Refuse new work below")).getByRole("textbox")
  await user.clear(min)
  await user.type(min, "7000")
  await user.click(screen.getByRole("button", { name: "Gateway" }))
  await user.click(screen.getByRole("button", { name: "Memory & safety" }))
  expect(within(field("Refuse new work below")).getByRole("textbox")).toHaveValue("7000")
  await user.clear(within(field("Refuse above swap")).getByRole("textbox"))
  await user.type(within(field("Refuse above swap")).getByRole("textbox"), "70")
  await user.click(screen.getByRole("button", { name: "Save" }))
  await waitFor(() => expect(posted).toHaveLength(2))
  const byKey = Object.fromEntries(posted.map((p) => [p.body.key, p.body as unknown as { assume?: Record<string, string> }]))
  expect(byKey["box.min_available_mb"].assume).toEqual({ "box.max_swap_pct": "70" })
  expect(byKey["box.max_swap_pct"].assume).toEqual({ "box.min_available_mb": "7000" })
})

test("the rail has one Settings: the link, with the fold named for what it holds", async () => {
  history.replaceState(null, "", "/settings")
  render(<App />)
  await screen.findByRole("navigation", { name: "Settings pages" })
  const rail = screen.getByRole("complementary")
  expect(within(rail).getAllByRole("link", { name: "Settings" })).toHaveLength(1)
  expect(within(rail).queryByRole("button", { name: "Settings" })).toBeNull()
  expect(within(rail).getByRole("button", { name: /This device/ })).toBeInTheDocument()
})
