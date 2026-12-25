import { Button } from "@ui-sdk/react/button"
import { useEffect, useMemo, useRef, useState } from "react"
import { AllBroken, Boundary, PageBroken, PageContext, ShellBroken, hold, listOf } from "./boundary"
import { deferProduct, useDecisions, waitingOn, type DecisionsFeed } from "./decisions"
import { lastUnseen, newsOf, rememberUnseen, useMarked, useNews } from "./activity"
import { meta, useHome } from "./api"
import { copiedAt } from "./copied"
import { Link, PR_PATH, PRODUCT_PATH, SCREENS, hrefFor, navigate, useLocation } from "./router"
import { Rail } from "./rail"
import { LiveDot } from "./liveDot"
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
import { heldWhile } from "./copied"
import { LandAll } from "./landAll"
import { productKey } from "./backlog"
import { Risk } from "./screens/Risk"
import { Runs } from "./screens/Runs"
import { Skills } from "./screens/Skills"
import { Settings } from "./screens/Settings"
import { Subagents } from "./screens/Subagents"
import { Hosts } from "./screens/Hosts"
import { Talk } from "./screens/Talk"
import { PullRequests } from "./screens/PullRequests"
import { PullRequest } from "./screens/PullRequest"
import { Agents } from "./screens/Agents"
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
      <Boundary where="the dashboard" fallback={(broken) => <AllBroken broken={broken} />}>
        <Shell />
      </Boundary>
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
  // what the shell draws answers to: a new answer from any of its feeds draws the page, the rail and the top bar again (see the
  // boundary's rule). A move to another page or workspace is the `view`, which draws at once.
  const view = `${path}|${ws}|${query.get("product") ?? ""}`
  const answers = useMemo(() => ({}), [feed.data, inbox.data, news.data, shell.data])
  const productPage = path === PRODUCT_PATH
  const screen = SCREENS.find((s) => s.path === (path === PR_PATH ? "/pulls" : path)) ?? SCREENS[0]
  const main = useRef<HTMLElement>(null)
  const moved = useRef(false)
  const give = useRef<HTMLInputElement>(null)
  const [landing, setLanding] = useState(false)
  // the words of the last Defer all for a product, shown above the page until the next move
  const [deferred, setDeferred] = useState("")
  useEffect(() => setDeferred(""), [path, ws])
  useGoKeys(ws)
  // Defer all for a product, from the palette: the Inbox's own read of what waits on him, then its bulk defer for that product
  const deferAll = async (productWs: string, product: string) => {
    setDeferred(`Putting off ${product}…`)
    let words: string
    try {
      const response = await fetch(`/api/v2/decisions?ws=${encodeURIComponent(productWs)}`, { headers: { accept: "application/json" } })
      if (!response.ok) throw new Error(`${response.status} ${(await response.text()).slice(0, 120)}`)
      const read = (await response.json()) as DecisionsFeed
      if (!read.items)
        words = read.unavailable?.includes("decisions")
          ? `${product}'s asks could not be read, so nothing was put off.`
          : `${product}'s asks are still being read; try Defer all again in a moment.`
      else {
        const names = (feed.data?.products ?? []).filter((p) => p.ws === productWs).map((p) => p.name)
        words = await deferProduct(read.items, productWs, product, names)
      }
    } catch (error) {
      words = `Could not put off ${product}: ${error instanceof Error ? error.message : String(error)}`
    }
    setDeferred(words)
    inbox.refresh()
  }
  // the Inbox's old address: its query carries over, replaced not pushed
  const search = query.toString()
  useEffect(() => {
    if (path === "/decisions") navigate(`/inbox${search ? `?${search}` : ""}`, true)
  }, [path, search])
  // the home feed's own lists are read here, by the shell: one that cannot be read, or is no list, is an empty one
  const products = hold(() => listOf(feed.data?.products), [])
  const prs = hold(() => listOf(feed.data?.prs), [])
  const openProduct = products.find((p) => hold(() => productKey(p), "") === query.get("product")) ?? null

  const productParam = query.get("product")
  const title = path === "/" ? "Celestial" : `${productPage ? (openProduct?.name ?? "Product") : screen.label} - Celestial`
  // a page's heading, kept when the page cannot be drawn
  const heading = productPage ? (openProduct?.name ?? "Product") : path === PR_PATH ? "Pull request" : screen.label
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

  const registry = hold(() => (Array.isArray(feed.data?.registry) ? feed.data.registry : null), null) ?? (ws === "all" ? [] : [ws])
  const workspaces = [{ value: "all", label: "All workspaces" }, ...registry.map((n) => ({ value: n, label: n }))]
  const update = meta("cel-update")
  // the palette's actions: Give work focuses its box, Land all approved asks first
  const action = (name: "give" | "land") => {
    if (name === "give") give.current?.focus()
    else setLanding(true)
  }

  return (
    <PageContext.Provider value={path}>
      <div className="app">
        <a className="skip" href="#main">
          Skip to content
        </a>
        <div className="body">
          <Boundary where="The menu" answer={answers} view={view} fallback={() => <ShellBroken what="The menu" />}>
            <Rail
              ws={ws}
              path={path}
              home={feed.data}
              shell={shell.data}
              onAction={action}
              onDefer={(productWs, product) => void deferAll(productWs, product)}
              workspaces={workspaces}
              onWorkspace={(value) => {
                // on a product's page the filter keeps that page (its key names the product's own workspace)
                const tab = query.get("tab")
                navigate(productPage && productParam ? hrefFor(PRODUCT_PATH, value, { product: productParam, ...(tab ? { tab } : {}) }) : hrefFor(screen.path, value))
              }}
              unseen={unseen ?? lastSeen?.count ?? null}
              unseenAt={unseen === null ? (lastSeen?.at ?? null) : copiedAt(news.data)}
              inbox={inbox.data?.items ? hold(() => waitingOn(inbox.data!.items!, (feed.data?.products ?? []).map((p) => p.name)), null) : null}
              inboxAt={inbox.data?.items && inbox.data.loading.length ? inbox.data.at : null}
            />
          </Boundary>
          <div className="content">
            <header className="top">
              <Boundary where="Give work" answer={answers} view={view} fallback={() => <ShellBroken what="Give work" />}>
                <GiveWork ws={ws} input={give} />
              </Boundary>
              <LiveDot />
              {update && <span className="update">{update}</span>}
            </header>
            <Boundary where="The talk bar" answer={answers} view={view} fallback={() => <ShellBroken what="The talk bar" />}>
              <TalkBar ws={ws} onTalk={path === "/talk"} />
            </Boundary>
            {deferred && (
              <p className="meta" role="status">
                {deferred}
              </p>
            )}
            <main id="main" ref={main}>
              <Boundary where="the page" answer={answers} view={view} fallback={(broken) => <PageBroken heading={heading} page={path} broken={broken} />}>
                {path === "/decisions" ? null : path === "/pipelines" ? (
                  <PipelinesRedirect ws={ws} />
                ) : path === PR_PATH ? (
                  <PullRequest ws={ws} />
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
                  <Runs ws={ws} onStart={() => give.current?.focus()} />
                ) : screen.path === "/accounts" ? (
                  <Accounts usage={feed.data?.usage} usageAt={copiedAt(feed.data, "usage")} />
                ) : screen.path === "/hosts" ? (
                  <Hosts ws={ws} home={feed.data} homeError={feed.error} />
                ) : screen.path === "/skills" ? (
                  <Skills />
                ) : screen.path === "/pulls" ? (
                  <PullRequests ws={ws} />
                ) : screen.path === "/settings" ? (
                  <Settings ws={ws} />
                ) : screen.path === "/subagents" ? (
                  <Subagents ws={ws} />
                ) : screen.path === "/agents" ? (
                  <Agents ws={ws} home={feed.data} />
                ) : screen.path === "/talk" ? (
                  <Talk ws={ws} />
                ) : null}
              </Boundary>
            </main>
          </div>
        </div>
        <Boundary where="Land all" answer={answers} view={view} fallback={() => <ShellBroken what="Land all" />}>
          <LandAll open={landing} onOpenChange={setLanding} prs={prs} waits={heldWhile(feed.data, "prs", "approvals")} />
        </Boundary>
      </div>
    </PageContext.Provider>
  )
}
