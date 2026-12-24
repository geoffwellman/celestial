import { Button } from "@ui-sdk/react/button"
import { Collapsible, CollapsiblePanel, CollapsibleTrigger } from "@ui-sdk/react/collapsible"
import { NavigationMenu, NavigationMenuItem, NavigationMenuLink, NavigationMenuList } from "@ui-sdk/react/navigation-menu"
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { SegmentedControl, SegmentedControlIndicator, SegmentedControlItem } from "@ui-sdk/react/segmented-control"
import { useEffect, useRef, useState } from "react"
import { meta, sendControl, type Home, type Product } from "./api"
import { NO_ANSWER, failedWords, usePress } from "./press"
import { diskLevelText, gibText, pctText } from "./hosts"
import { chooseScheme, readScheme, type Scheme } from "./scheme"
import { productKey } from "./backlog"
import { copiedAge, copiedAt } from "./copied"
import { ageShort, dayTime, plural } from "./format"
import { useMedia, PHONE } from "./media"
import { Palette } from "./palette"
import { Link, PR_PATH, PRODUCT_PATH, RISK_CHECKS, hrefFor, useLocation } from "./router"
import type { ShellData } from "./shell"

// A product's health from what its screens already say: a blocked agent
// needs you, a PR with changes or a conflict is at risk, a product with no
// agent has nothing running. Anything else is fine.
type Health = "bad" | "warn" | "ok" | "none"
// `current` is decided by the rail, which knows the page being shown; `count` is
// unknown ("?") when null, and `age` says how old a last-known count is.
interface Page {
  label: string
  href: string
  current: boolean
  count?: number | null
  age?: number | null
  hot?: boolean
}

// Skills and Accounts are the Settings group until its own screen exists; they stay in view. The colour scheme,
// Classic and the build fold under the "This device" line below them, closed until opened. The page called Settings is the link above.
const SETTINGS = [
  { path: "/settings", label: "Settings" },
  { path: "/skills", label: "Skills" },
  { path: "/accounts", label: "Accounts" },
  { path: "/subagents", label: "Subagent models" },
]

function Pages({ label, pages, done }: { label: string; pages: Page[]; done: () => void }) {
  return (
    <NavigationMenu aria-label={label} orientation="vertical">
      <NavigationMenuList>
        {pages.map((p) => (
          <NavigationMenuItem key={p.label} value={p.href}>
            <NavigationMenuLink
              className="navlink"
              current={p.current}
              render={<Button render={<Link href={p.href} onClick={done} />} />}
            >
              {p.label}{" "}
              {p.count !== undefined && (
                <span className={p.hot ? "count hot" : "count"}>
                  {p.count ?? "?"}
                  {p.age != null && ` · ${ageShort(p.age)}`}
                </span>
              )}
            </NavigationMenuLink>
          </NavigationMenuItem>
        ))}
      </NavigationMenuList>
    </NavigationMenu>
  )
}
const HEALTH: Record<Health, string> = {
  bad: "needs attention",
  warn: "PRs with changes or conflicts",
  ok: "healthy",
  none: "no agent",
}
export function healthOf(p: Product): Health {
  if (p.agent?.status === "blocked" || p.agents.blocked > 0) return "bad"
  if (p.prs.changes > 0 || p.prs.conflicting > 0) return "warn"
  if (!p.agent && p.agents.total === 0) return "none"
  return "ok"
}

// THIS BOX, on every page: the name opens Hosts & spend. Disk is free space under / in GiB and its use; amber below
// the box floor and red below 10 GiB, with the level in words too.
export function HostCard({ ws, box }: { ws: string; box: ShellData["box"] | null }) {
  return (
    <section className="host" aria-label="This box">
      {box ? (
        <>
          <h2>
            <Link href={hrefFor("/hosts", ws)}>{box.host}</Link>
          </h2>
          <p>
            load {box.load} · {plural(box.cores, "core")}
          </p>
          <p>
            RAM {box.ram_pct == null ? "?" : `${box.ram_pct}%`} · {plural(box.sandboxes, "sandbox", "sandboxes")} · $
            {box.spend_usd.toFixed(2)} this month
          </p>
          <p className="disk" data-level={box.disk.level}>
            Disk {box.disk.free == null ? "?" : gibText(box.disk.free)} free · {pctText(box.disk.used_pct)} used
            {diskLevelText(box.disk.level, box.disk.floor_gib) && ` · ${diskLevelText(box.disk.level, box.disk.floor_gib)}`}
          </p>
        </>
      ) : (
        <p>Reading this box.</p>
      )}
    </section>
  )
}

// THE RAIL: the search, the pages with their counts, the products with a
// health dot and their workspace, and this box. Below the phone width the
// pages, products and box fold into a menu the page's title opens. A count
// the screen could not read is unknown ("?"), never zero.
function AwayMode({ status }: { status: Home["away"] }) {
  const { pressing, press } = usePress()
  const [error, setError] = useState("")
  const [changed, setChanged] = useState<boolean | null>(null)
  useEffect(() => setChanged(null), [status])
  const on = changed ?? status?.on
  async function toggle() {
    setError("")
    const pressed = await press(on ? "Turning away mode off." : "Turning away mode on.", () => sendControl("/api/v2/act", JSON.stringify({ action: on ? "afk.off" : "afk.on" })))
    if (pressed.kind === "busy") return
    if (pressed.kind === "unknown") return setError(NO_ANSWER)
    if (pressed.sent.ok) setChanged(!on)
    else setError(failedWords(pressed.sent))
  }
  return (
    <div>
      <Button className="navlink" disabled={!status} aria-disabled={pressing !== null || undefined} aria-pressed={on} data-agent-confirm={`Turns away mode ${on ? "off" : "on"}`} onClick={toggle}>
        Away mode: {on === undefined ? "unknown" : on ? "on" : "off"}
      </Button>
      {on && status?.on && status.since && <time className="meta" dateTime={status.since}>Since {dayTime(status.since)}</time>}
      {pressing && <p role="status">{pressing}</p>}
      {error && <p role="alert">{error}</p>}
    </div>
  )
}

export function Rail({
  ws,
  path,
  home,
  shell,
  onAction,
  onDefer,
  workspaces,
  onWorkspace,
  unseen = null,
  unseenAt = null,
  inbox = null,
  inboxAt = null,
}: {
  ws: string
  path: string
  home: Home | null
  shell: ShellData | null
  onAction: (action: "give" | "land") => void
  // the palette's Defer all for a product: its workspace and name
  onDefer: (ws: string, product: string) => void
  // the workspace picker: "all" and each workspace, and what choosing one does
  workspaces: { value: string; label: string }[]
  onWorkspace: (value: string) => void
  // the rows of Activity after the last look; unknown (null) until the feed has answered, no count at 0
  unseen?: number | null
  // when `unseen` is not a live count (the last one this browser read, or a copy from before a restart): its time, shown as an age
  unseenAt?: string | null
  // what the Inbox lists as waiting on him: its entries, a group once; unknown (null) until the Inbox has answered
  inbox?: number | null
  // when that list is from before, still being read again: its time, shown as an age
  inboxAt?: string | null
}) {
  const phone = useMedia(PHONE)
  const [menu, setMenu] = useState(false)
  const [scheme, setScheme] = useState<Scheme>(readScheme)
  // the Appearance page changes the same choice: this control follows it
  useEffect(() => {
    const follow = () => setScheme(readScheme())
    window.addEventListener("cel-scheme", follow)
    return () => window.removeEventListener("cel-scheme", follow)
  }, [])
  const [settingsOpen, setSettingsOpen] = useState(false)
  const build = meta("cel-build")
  const { query } = useLocation()
  const products = home?.products ?? []
  const productsAge = copiedAge(copiedAt(home, "agents", "fleet", "prs"))
  const openProduct = products.find((p) => productKey(p) === query.get("product")) ?? null
  const risk = path === RISK_CHECKS.path
  const pages: Page[] = [
    { label: "Home", href: hrefFor("/", ws), current: path === "/" },
    { label: "Inbox", href: hrefFor("/inbox", ws), current: path === "/inbox" && !risk, count: inbox, age: copiedAge(inboxAt), hot: (inbox ?? 0) > 0 },
    {
      label: "Activity",
      href: hrefFor("/activity", ws),
      current: path === "/activity",
      count: unseen === 0 ? undefined : unseen,
      age: unseen === 0 ? null : copiedAge(unseenAt),
    },
    // the open PRs across the products, as cards grouped by what each needs; the count is the workspace's open PRs
    { label: "Pull requests", href: hrefFor("/pulls", ws), current: path === "/pulls" || path === PR_PATH, count: home ? home.prs.length : null, age: copiedAge(copiedAt(home, "prs")) },
    { label: "Runs", href: hrefFor("/runs", ws), current: path === "/runs", count: shell?.counts.runs ?? null, age: shell?.ages.runs },
    { label: "Backlog", href: hrefFor("/backlog", ws), current: path === "/backlog", count: shell?.counts.backlog ?? null, age: shell?.ages.backlog },
    // the risk checks waiting for his answer; none waiting shows no count
    {
      label: "Risk",
      href: hrefFor(RISK_CHECKS.path, ws, RISK_CHECKS.open),
      current: risk,
      count: shell?.counts.risk === 0 ? undefined : (shell?.counts.risk ?? null),
      age: shell?.counts.risk === 0 ? null : shell?.ages.risk,
    },
    { label: "Agents", href: hrefFor("/agents", ws), current: path === "/agents", count: home ? home.agents.length : null, age: copiedAge(copiedAt(home, "agents")) },
    { label: "Talk", href: hrefFor("/talk", ws), current: path === "/talk" },
  ]
  // the Settings link is the footer's; the other settings pages scroll with the screens and products
  const settingsAll: Page[] = SETTINGS.map((p) => ({ label: p.label, href: hrefFor(p.path, ws), current: path === p.path }))
  const settings = settingsAll.slice(0, 1)
  const moreSettings = settingsAll.slice(1)
  const here = path === PRODUCT_PATH ? (openProduct?.name ?? "Product") : ([...pages, ...settingsAll].find((p) => p.current)?.label ?? "Home")
  const done = () => setMenu(false)
  // the open product may be below the fold of the scrolling rail: bring it into view when it opens, and once more when this
  // box's card has loaded, which takes room from the list; never on a later read, so it does not undo his own scrolling
  const boxRead = Boolean(shell?.box)
  const openRow = useRef<HTMLElement>(null)
  const openKey = path === PRODUCT_PATH && openProduct ? productKey(openProduct) : null
  useEffect(() => {
    if (openKey && !phone) openRow.current?.querySelector('.prod[aria-current="page"]')?.scrollIntoView({ block: "nearest" })
  }, [openKey, phone, boxRead])
  return (
    <aside className="rail">
      <div className="brand">
        <i aria-hidden="true" />
        Celestial
      </div>
      <Palette ws={ws} home={home} onAction={onAction} onDefer={onDefer} />
      <Collapsible className="rail-screens" open={!phone || menu} onOpenChange={setMenu} aria-label="Screens">
        {phone && <CollapsibleTrigger className="menu-toggle">Menu · {here}</CollapsibleTrigger>}
        <CollapsiblePanel className="rail-panel">
          <Pages label="Screens" pages={pages} done={done} />
          <Select
            items={workspaces}
            value={ws}
            onValueChange={(value) => {
              if (value) onWorkspace(value)
            }}
          >
            <SelectLabel>Workspace</SelectLabel>
            <SelectTrigger>
              <SelectValue />
            </SelectTrigger>
            <SelectContent>
              {workspaces.map((w) => (
                <SelectItem key={w.value} value={w.value}>
                  {w.label}
                </SelectItem>
              ))}
            </SelectContent>
          </Select>
          <section className="rail-products" aria-label="Products in the rail" ref={openRow}>
            <h2>
              Products
              {productsAge !== null && <span className="count"> · {ageShort(productsAge)}</span>}
            </h2>
            {products.length ? (
              <ul>
                {products.map((p) => {
                  const health = healthOf(p)
                  const key = productKey(p)
                  return (
                    <li key={key}>
                      <Link
                        className="prod"
                        href={hrefFor(PRODUCT_PATH, ws, { product: key })}
                        aria-current={path === PRODUCT_PATH && openProduct && productKey(openProduct) === key ? "page" : undefined}
                        onClick={done}
                      >
                        <span className="dot" data-health={health} aria-hidden="true" />
                        <span className="vh">{HEALTH[health]}, </span>
                        <span className="name">{p.name}</span>
                        <span className="meta">{p.ws}</span>
                      </Link>
                    </li>
                  )
                })}
              </ul>
            ) : (
              <p className="meta">{home ? "No products yet." : "Reading the products."}</p>
            )}
          </section>
          <AwayMode status={home?.away} />
          <section className="rail-settings-more">
            <Pages label="More settings" pages={moreSettings} done={done} />
            <button
              type="button"
              className="navlink rail-settings-line"
              aria-expanded={settingsOpen}
              aria-controls="rail-settings-panel"
              onClick={() => setSettingsOpen(!settingsOpen)}
            >
              This device <span aria-hidden="true">{settingsOpen ? "▴" : "▾"}</span>
            </button>
            <div id="rail-settings-panel" className="rail-settings-panel" hidden={!settingsOpen}>
              <SegmentedControl
                aria-label="Colour scheme"
                value={scheme}
                onValueChange={(value) => {
                  if (value !== "dark" && value !== "light") return
                  chooseScheme(value)
                  setScheme(value)
                }}
              >
                <SegmentedControlIndicator />
                <SegmentedControlItem value="dark">Dark</SegmentedControlItem>
                <SegmentedControlItem value="light">Light</SegmentedControlItem>
              </SegmentedControl>
              <Button className="navlink" render={<a href="/classic" />}>
                Classic dashboard
              </Button>
              {build && (
                <p className="build meta" title="The plane build this dashboard runs">
                  {build}
                </p>
              )}
            </div>
          </section>
        </CollapsiblePanel>
        {/* Settings and this box stay in view below the scrolling screens and products */}
        {(!phone || menu) && (
          <div className="rail-foot">
            <section className="rail-settings">
              <Pages label="Settings" pages={settings} done={done} />
            </section>
            <HostCard ws={ws} box={shell?.box ?? null} />
          </div>
        )}
      </Collapsible>
    </aside>
  )
}
