import { Button } from "@ui-sdk/react/button"
import { Collapsible, CollapsiblePanel, CollapsibleTrigger } from "@ui-sdk/react/collapsible"
import { NavigationMenu, NavigationMenuItem, NavigationMenuLink, NavigationMenuList } from "@ui-sdk/react/navigation-menu"
import { useState } from "react"
import type { Home, Product } from "./api"
import { productKey } from "./backlog"
import { ageShort, plural } from "./format"
import { useMedia, PHONE } from "./media"
import { Palette } from "./palette"
import { Link, PRODUCT_PATH, RISK_CHECKS, hrefFor, useLocation } from "./router"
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

// Skills and Accounts are the Settings group until its own screen exists.
const SETTINGS = [
  { path: "/skills", label: "Skills" },
  { path: "/accounts", label: "Accounts" },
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

function HostCard({ box }: { box: ShellData["box"] | null }) {
  return (
    <section className="host" aria-label="This box">
      {box ? (
        <>
          <h2>{box.host}</h2>
          <p>
            load {box.load} · {plural(box.cores, "core")}
          </p>
          <p>
            RAM {box.ram_pct == null ? "?" : `${box.ram_pct}%`} · {plural(box.sandboxes, "sandbox", "sandboxes")} · $
            {box.spend_usd.toFixed(2)} this month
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
export function Rail({
  ws,
  path,
  home,
  shell,
  onAction,
  unseen = null,
  unseenAt = null,
  inbox = null,
}: {
  ws: string
  path: string
  home: Home | null
  shell: ShellData | null
  onAction: (action: "give" | "land") => void
  // the rows of Activity after the last look; unknown (null) until the feed has answered, no count at 0
  unseen?: number | null
  // when `unseen` is the last count this browser read rather than a live one: its time, shown as an age
  unseenAt?: string | null
  // what the Inbox lists as waiting on him: its entries, a group once; unknown (null) until the Inbox has answered
  inbox?: number | null
}) {
  const phone = useMedia(PHONE)
  const [menu, setMenu] = useState(false)
  const { query } = useLocation()
  const products = home?.products ?? []
  const openProduct = products.find((p) => productKey(p) === query.get("product")) ?? null
  const risk = path === RISK_CHECKS.path
  const pages: Page[] = [
    { label: "Home", href: hrefFor("/", ws), current: path === "/" },
    { label: "Inbox", href: hrefFor("/inbox", ws), current: path === "/inbox" && !risk, count: inbox, hot: (inbox ?? 0) > 0 },
    {
      label: "Activity",
      href: hrefFor("/activity", ws),
      current: path === "/activity",
      count: unseen === 0 ? undefined : unseen,
      age: unseen === 0 || !unseenAt ? null : Math.max(0, Math.round((Date.now() - Date.parse(unseenAt)) / 1000)),
    },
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
    { label: "Talk", href: hrefFor("/talk", ws), current: path === "/talk" },
  ]
  const settings: Page[] = SETTINGS.map((p) => ({ label: p.label, href: hrefFor(p.path, ws), current: path === p.path }))
  const here = path === PRODUCT_PATH ? (openProduct?.name ?? "Product") : ([...pages, ...settings].find((p) => p.current)?.label ?? "Home")
  const done = () => setMenu(false)
  return (
    <aside className="rail">
      <div className="brand">
        <i aria-hidden="true" />
        Celestial
      </div>
      <Palette ws={ws} home={home} onAction={onAction} />
      <Collapsible open={!phone || menu} onOpenChange={setMenu} aria-label="Screens">
        {phone && <CollapsibleTrigger className="menu-toggle">Menu · {here}</CollapsibleTrigger>}
        <CollapsiblePanel className="rail-panel">
          <Pages label="Screens" pages={pages} done={done} />
          <section className="rail-products" aria-label="Products in the rail">
            <h2>Products</h2>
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
          <section className="rail-settings" aria-labelledby="rail-settings-h">
            <h2 id="rail-settings-h">Settings</h2>
            <Pages label="Settings" pages={settings} done={done} />
          </section>
          <HostCard box={shell?.box ?? null} />
        </CollapsiblePanel>
      </Collapsible>
    </aside>
  )
}
