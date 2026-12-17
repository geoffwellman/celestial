import { hrefFor, navigate } from "./router"

// WHAT THE VOICE SHOWS. The voice's show_screen tool only asks the page to
// open one of three screens on one thing; the server checks the ask
// (tools/dash/talk.mjs show_screen) and the page moves. Moving changes
// nothing: it is a link, never a write.
export type ShownScreen = "backlog" | "decisions" | "risk"
export interface Shown {
  screen: ShownScreen
  item?: string
}

const PATH: Record<ShownScreen, string> = { backlog: "/backlog", decisions: "/inbox", risk: "/risk" }

// a show_screen answer that carries a `shown`, else null: an error answer
// shows nothing
export function shownOf(response: unknown): Shown | null {
  if (!response || typeof response !== "object" || !("shown" in response)) return null
  const s = (response as { shown: unknown }).shown
  if (!s || typeof s !== "object") return null
  const { screen, item } = s as { screen?: unknown; item?: unknown }
  if (screen !== "backlog" && screen !== "decisions" && screen !== "risk") return null
  return typeof item === "string" && item ? { screen, item } : { screen }
}

// The link that opens the screen on the item: the Backlog by its item key,
// Decisions by the card, Risk by the pull request's name
// `shown` counts the voice's showings: asking for the item he is already on, after he clicked
// elsewhere, is still a new showing, so the screen picks it again.
let showings = 0
export function showHref(talk: { ws: string; product: string }, shown: Shown, nonce = ++showings): string {
  const at = shown.item
  if (!at) return hrefFor(PATH[shown.screen], talk.ws)
  const mark = { shown: String(nonce) }
  if (shown.screen === "backlog") return hrefFor(PATH.backlog, talk.ws, { item: `${talk.ws}/${talk.product}/${at}`, ...mark })
  if (shown.screen === "decisions") return hrefFor(PATH.decisions, talk.ws, { card: at, ...mark })
  return hrefFor(PATH.risk, talk.ws, { pr: at, ...mark })
}

export const show = (talk: { ws: string; product: string }, shown: Shown) => navigate(showHref(talk, shown))
