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
import { Accounts } from "./screens/Accounts"
import { Home } from "./screens/Home"
import { Pipelines } from "./screens/Pipelines"
import { Risk } from "./screens/Risk"
import { Runs } from "./screens/Runs"
import { Skills } from "./screens/Skills"
import { Talk } from "./screens/Talk"
import { WITH } from "./talk"
import { RECONNECTING, TalkSessionProvider, useTalkSession } from "./talkSession"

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

// The talk's session control, on every screen while a talk is open: who it is
// with, whether the microphone is on, its state in words, the way to the Talk
// screen and End. A talk that ended without End being pressed leaves its one
// line here, on the screens that do not show it themselves, until dismissed.
function TalkBar({ ws, onTalk }: { ws: string; onTalk: boolean }) {
  const session = useTalkSession()
  const { phase, talk } = session
  const over = phase === "idle"
  const shown = !!talk && (!over || (session.unread && !onTalk))
  // pressing End or Dismiss here takes the control away from under the
  // focus, which then goes to the screen's heading
  const pressed = useRef(false)
  useEffect(() => {
    if (shown || !pressed.current) return
    pressed.current = false
    document.querySelector<HTMLElement>("#main h1")?.focus()
  }, [shown])
  if (!shown || !talk) return null
  const w = WITH[talk.to]
  const name = w.name(talk.product)
  return (
    <section className="talkbar" aria-label="Talk session" data-live={phase === "live" || undefined}>
      <b>Talk with {name}</b>
      {session.mic && <span className="talkbar-mic">Microphone on</span>}
      <span role="status">
        {phase === "connecting"
          ? "Connecting to the voice model"
          : phase === "live"
            ? `Listening: talking with ${name}'s voice`
            : phase === "reconnecting"
              ? RECONNECTING
              : phase === "ending"
                ? `Sending the talk to ${w.short}`
                : session.said}
      </span>
      <Button render={<Link href={hrefFor("/talk", ws)} />}>Open Talk</Button>
      <Button
        aria-label={over ? undefined : `End talk with ${name}`}
        disabled={phase === "ending"}
        onClick={() => {
          pressed.current = true
          if (over) session.dismiss()
          else session.end()
        }}
      >
        {over ? "Dismiss" : "End talk"}
      </Button>
    </section>
  )
}

// The talk's owner sits above every screen, so a talk outlives all of them.
export function App() {
  return (
    <TalkSessionProvider>
      <Shell />
    </TalkSessionProvider>
  )
}

function Shell() {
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
      <TalkBar ws={ws} onTalk={screen.path === "/talk"} />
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
          ) : screen.path === "/runs" ? (
            <Runs ws={ws} />
          ) : screen.path === "/accounts" ? (
            <Accounts />
          ) : screen.path === "/skills" ? (
            <Skills />
          ) : screen.path === "/talk" ? (
            <Talk ws={ws} />
          ) : (
            <Pipelines ws={ws} />
          )}
        </main>
      </div>
    </div>
  )
}
