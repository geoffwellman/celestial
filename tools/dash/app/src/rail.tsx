import { Button } from "@ui-sdk/react/button"
import { Collapsible, CollapsiblePanel, CollapsibleTrigger } from "@ui-sdk/react/collapsible"
import { NavigationMenu, NavigationMenuItem, NavigationMenuLink, NavigationMenuList } from "@ui-sdk/react/navigation-menu"
import { useState } from "react"
import type { Home, Product } from "./api"
import { plural } from "./format"
import { useMedia, PHONE } from "./media"
import { Palette } from "./palette"
import { Link, hrefFor } from "./router"
import type { ShellData } from "./shell"

// A product's health from what its screens already say: a blocked agent
// needs you, a PR with changes or a conflict is at risk, a product with no
// agent has nothing running. Anything else is fine.
type Health = "bad" | "warn" | "ok" | "none"
type Page = { path: string; label: string; count?: number | null }

// The screens that move under Settings and a product's Pipeline tab when those pages come; until then the rail
// keeps them at its foot, where Settings sits.
const SETTINGS: Page[] = [
  { path: "/skills", label: "Skills" },
  { path: "/accounts", label: "Accounts" },
  { path: "/pipelines", label: "Pipelines" },
]

function Pages({ label, pages, path, ws, done }: { label: string; pages: Page[]; path: string; ws: string; done: () => void }) {
  return (
    <NavigationMenu aria-label={label} orientation="vertical">
      <NavigationMenuList>
        {pages.map((p) => (
          <NavigationMenuItem key={p.path} value={p.path}>
            <NavigationMenuLink
              className="navlink"
              current={p.path === path}
              render={<Button render={<Link href={hrefFor(p.path, ws)} onClick={done} />} />}
            >
              {p.label}{" "}
              {p.count !== undefined && <span className="count">{p.count ?? "?"}</span>}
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
export function Rail({ ws, path, home, shell }: { ws: string; path: string; home: Home | null; shell: ShellData | null }) {
  const phone = useMedia(PHONE)
  const [menu, setMenu] = useState(false)
  const pages: Page[] = [
    { path: "/", label: "Home" },
    { path: "/decisions", label: "Inbox", count: home?.needsYou?.total ?? null },
    { path: "/runs", label: "Runs", count: shell?.counts.runs ?? null },
    { path: "/backlog", label: "Backlog", count: shell?.counts.backlog ?? null },
    // the risk checks waiting for his answer; none waiting shows no count
    { path: "/risk", label: "Risk", count: shell?.counts.risk === 0 ? undefined : (shell?.counts.risk ?? null) },
    { path: "/talk", label: "Talk" },
  ]
  const here = [...pages, ...SETTINGS].find((p) => p.path === path) ?? pages[0]
  const done = () => setMenu(false)
  const products = home?.products ?? []
  return (
    <aside className="rail">
      <div className="brand">
        <i aria-hidden="true" />
        Celestial
      </div>
      <Palette ws={ws} home={home} />
      <Collapsible open={!phone || menu} onOpenChange={setMenu} aria-label="Screens">
        {phone && <CollapsibleTrigger className="menu-toggle">Menu · {here.label}</CollapsibleTrigger>}
        <CollapsiblePanel className="rail-panel">
          <Pages label="Screens" pages={pages} path={path} ws={ws} done={done} />
          <section className="rail-products" aria-label="Products in the rail">
            <h2>Products</h2>
            {products.length ? (
              <ul>
                {products.map((p) => {
                  const health = healthOf(p)
                  return (
                    <li key={`${p.ws}/${p.name}`}>
                      <Link className="prod" href={hrefFor("/", p.ws)} onClick={done}>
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
            <Pages label="Settings" pages={SETTINGS} path={path} ws={ws} done={done} />
          </section>
          <HostCard box={shell?.box ?? null} />
        </CollapsiblePanel>
      </Collapsible>
    </aside>
  )
}
