import { Button } from "@ui-sdk/react/button"
import {
  NavigationMenu,
  NavigationMenuItem,
  NavigationMenuLink,
  NavigationMenuList,
} from "@ui-sdk/react/navigation-menu"
import {
  Select,
  SelectContent,
  SelectItem,
  SelectLabel,
  SelectTrigger,
  SelectValue,
} from "@ui-sdk/react/select"
import { useEffect, useRef } from "react"
import { meta, useHome, type Home as HomeData } from "./api"
import { plural } from "./format"
import { Link, SCREENS, hrefFor, navigate, useLocation } from "./router"
import { Decisions } from "./screens/Decisions"
import { Backlog } from "./screens/Backlog"
import { Home } from "./screens/Home"
import { Placeholder } from "./screens/Placeholder"
import { Risk } from "./screens/Risk"
import { Talk } from "./screens/Talk"

function HostCard({ data }: { data: HomeData | null }) {
  if (!data) return null
  const { box } = data
  const gb = (mb: number | null | undefined) => (mb == null ? null : `${(mb / 1024).toFixed(1)} GB`)
  return (
    <section className="host" aria-label="This box">
      <h2>{box.host}</h2>
      <p>
        {data.loading.includes("agents") || data.unavailable.includes("agents")
          ? "Agents on this box unknown"
          : `${plural(data.agents.length, "agent")} on this box`}
      </p>
      {box.used_pct != null && (
        <p>
          RAM {box.used_pct}% of {gb(box.total_mb)}
          {box.agents_rss_mb != null && <>, agents {gb(box.agents_rss_mb)}</>}
        </p>
      )}
    </section>
  )
}

export function App() {
  const { path, ws } = useLocation()
  const feed = useHome(ws)
  const screen = SCREENS.find((s) => s.path === path) ?? SCREENS[0]
  const main = useRef<HTMLElement>(null)
  const moved = useRef(false)

  useEffect(() => {
    document.title = screen.path === "/" ? "Celestial" : `${screen.label} - Celestial`
    if (!moved.current) {
      moved.current = true
      return
    }
    main.current?.querySelector<HTMLElement>("h1")?.focus()
  }, [screen.path])

  const registry = feed.data?.registry ?? (ws === "all" ? [] : [ws])
  const workspaces = [{ value: "all", label: "All workspaces" }, ...registry.map((n) => ({ value: n, label: n }))]
  const needs = feed.data?.needsYou ?? null
  const update = meta("cel-update")
  const build = meta("cel-build")

  return (
    <div className="app">
      <a className="skip" href="#main">
        Skip to content
      </a>
      <header className="top">
        <span className="brand">Celestial</span>
        <Select
          items={workspaces}
          value={ws}
          onValueChange={(value) => {
            if (value) navigate(hrefFor(screen.path, value))
          }}
        >
          <SelectLabel className="vh">Workspace</SelectLabel>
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
        <span className="spacer" />
        {update && <span className="update">{update}</span>}
        {build && (
          <span className="build" title="The plane build this dashboard runs">
            {build}
          </span>
        )}
        <Button render={<a href="/classic" />}>Classic dashboard</Button>
      </header>
      <div className="body">
        <aside className="side">
          <NavigationMenu aria-label="Screens" orientation="vertical">
            <NavigationMenuList>
              {SCREENS.map((s) => {
                const count = s.path === "/decisions" && needs && needs.total > 0 ? needs.total : 0
                return (
                  <NavigationMenuItem key={s.path} value={s.path}>
                    <NavigationMenuLink
                      className="navlink"
                      current={s.path === screen.path}
                      aria-describedby={count ? "needs-count" : undefined}
                      render={<Button render={<Link href={hrefFor(s.path, ws)} />} />}
                    >
                      {s.label}
                      {count > 0 && (
                        <span className="count" aria-hidden="true">
                          {count}
                        </span>
                      )}
                    </NavigationMenuLink>
                    {count > 0 && (
                      <span id="needs-count" hidden>
                        {plural(count, "decision")} {count === 1 ? "needs" : "need"} you
                      </span>
                    )}
                  </NavigationMenuItem>
                )
              })}
            </NavigationMenuList>
          </NavigationMenu>
          <HostCard data={feed.data} />
        </aside>
        <main id="main" ref={main}>
          {screen.path === "/" ? (
            <Home feed={feed} ws={ws} />
          ) : screen.path === "/backlog" ? (
            <Backlog ws={ws} />
          ) : screen.path === "/decisions" ? (
            <Decisions ws={ws} />
          ) : screen.path === "/risk" ? (
            <Risk ws={ws} />
          ) : screen.path === "/talk" ? (
            <Talk ws={ws} />
          ) : (
            <Placeholder path={screen.path} />
          )}
        </main>
      </div>
    </div>
  )
}
