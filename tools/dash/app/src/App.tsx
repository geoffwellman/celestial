import { Button } from "@ui-sdk/react/button"
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { SegmentedControl, SegmentedControlIndicator, SegmentedControlItem } from "@ui-sdk/react/segmented-control"
import { chooseScheme, readScheme, type Scheme } from "./scheme"
import { useEffect, useRef, useState } from "react"
import { entriesWaiting, useDecisions } from "./decisions"
import { lastUnseen, newsOf, rememberUnseen, useMarked, useNews } from "./activity"
import { meta, useHome } from "./api"
import { Link, PRODUCT_PATH, SCREENS, hrefFor, navigate, useLocation } from "./router"
import { Rail } from "./rail"
import { useShell } from "./shell"
import { useGoKeys } from "./shortcuts"
import { Decisions } from "./screens/Decisions"
import { Backlog } from "./screens/Backlog"
import { Accounts } from "./screens/Accounts"
import { Activity } from "./screens/Activity"
import { Home } from "./screens/Home"
import { Product } from "./screens/Product"
import { PipelinesRedirect } from "./screens/Pipelines"
import { GiveWork } from "./giveWork"
import { LandAll } from "./landAll"
import { productKey } from "./backlog"
import { Risk } from "./screens/Risk"
import { Runs } from "./screens/Runs"
import { Skills } from "./screens/Skills"
import { Talk } from "./screens/Talk"
import { WITH } from "./talk"
import { RECONNECTING, TalkSessionProvider, useTalkSession } from "./talkSession"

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
  const { path, ws, query } = useLocation()
  const feed = useHome(ws)
  const shell = useShell(ws)
  const news = useNews(ws)
  const marked = useMarked()
  const unseen = news.data ? newsOf(news.data, marked).fresh.length : null
  // while the news feed has not answered, the rail shows the count this browser last read, with its time
  const lastSeen = unseen === null ? lastUnseen(ws) : null
  useEffect(() => {
    if (news.data && unseen !== null) rememberUnseen(ws, unseen, news.data.at)
  }, [ws, news.data, unseen])
  const inbox = useDecisions(ws)
  const productPage = path === PRODUCT_PATH
  const screen = SCREENS.find((s) => s.path === path) ?? SCREENS[0]
  const main = useRef<HTMLElement>(null)
  const moved = useRef(false)
  const give = useRef<HTMLInputElement>(null)
  const [landing, setLanding] = useState(false)
  const [scheme, setScheme] = useState<Scheme>(readScheme)
  useGoKeys(ws)
  // the Inbox's old address: its query carries over, replaced not pushed
  const search = query.toString()
  useEffect(() => {
    if (path === "/decisions") navigate(`/inbox${search ? `?${search}` : ""}`, true)
  }, [path, search])
  const openProduct = feed.data?.products.find((p) => productKey(p) === query.get("product")) ?? null

  const productParam = query.get("product")
  const title = path === "/" ? "Celestial" : `${productPage ? (openProduct?.name ?? "Product") : screen.label} - Celestial`
  useEffect(() => {
    document.title = title
  }, [title])
  // focus moves to the new page's heading when the page changes, and from one product's page to another's
  useEffect(() => {
    if (!moved.current) {
      moved.current = true
      return
    }
    main.current?.querySelector<HTMLElement>("h1")?.focus()
  }, [path, productParam])

  const registry = feed.data?.registry ?? (ws === "all" ? [] : [ws])
  const workspaces = [{ value: "all", label: "All workspaces" }, ...registry.map((n) => ({ value: n, label: n }))]
  const update = meta("cel-update")
  const build = meta("cel-build")
  // the palette's actions: Give work focuses its box, Land all approved asks first
  const action = (name: "give" | "land") => {
    if (name === "give") give.current?.focus()
    else setLanding(true)
  }

  return (
    <div className="app">
      <a className="skip" href="#main">
        Skip to content
      </a>
      <div className="body">
        <Rail
          ws={ws}
          path={path}
          home={feed.data}
          shell={shell.data}
          onAction={action}
          unseen={unseen ?? lastSeen?.count ?? null}
          unseenAt={unseen === null ? (lastSeen?.at ?? null) : null}
          inbox={inbox.data?.items ? entriesWaiting(inbox.data.items) : null}
        />
        <div className="content">
          <header className="top">
            <GiveWork ws={ws} input={give} />
            <Select
              items={workspaces}
              value={ws}
              onValueChange={(value) => {
                if (!value) return
                // on a product's page the filter keeps that page (its key names the product's own workspace)
                const tab = query.get("tab")
                navigate(productPage && productParam ? hrefFor(PRODUCT_PATH, value, { product: productParam, ...(tab ? { tab } : {}) }) : hrefFor(screen.path, value))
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
            {update && <span className="update">{update}</span>}
            {build && (
              <span className="build" title="The plane build this dashboard runs">
                {build}
              </span>
            )}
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
            <Button render={<a href="/classic" />}>Classic dashboard</Button>
          </header>
          <TalkBar ws={ws} onTalk={path === "/talk"} />
          <main id="main" ref={main}>
            {path === "/decisions" ? null : path === "/pipelines" ? (
              <PipelinesRedirect ws={ws} />
            ) : productPage ? (
              <Product ws={ws} home={feed.data} inbox={inbox} />
            ) : screen.path === "/" ? (
              <Home feed={feed} ws={ws} shell={shell.data} news={news} inbox={inbox} />
            ) : screen.path === "/activity" ? (
              <Activity feed={news} ws={ws} home={feed.data} />
            ) : screen.path === "/backlog" ? (
              <Backlog ws={ws} />
            ) : screen.path === "/inbox" ? (
              <Decisions ws={ws} feed={inbox} />
            ) : screen.path === "/risk" ? (
              <Risk ws={ws} inbox={inbox} />
            ) : screen.path === "/runs" ? (
              <Runs ws={ws} />
            ) : screen.path === "/accounts" ? (
              <Accounts usage={feed.data?.usage} />
            ) : screen.path === "/skills" ? (
              <Skills />
            ) : screen.path === "/talk" ? (
              <Talk ws={ws} />
            ) : null}
          </main>
        </div>
      </div>
      <LandAll open={landing} onOpenChange={setLanding} prs={feed.data?.prs ?? []} />
    </div>
  )
}
