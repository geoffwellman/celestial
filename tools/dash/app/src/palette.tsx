import {
  Command,
  CommandEmpty,
  CommandGroup,
  CommandGroupLabel,
  CommandInput,
  CommandItem,
  CommandList,
  CommandSeparator,
  type CommandData,
} from "@ui-sdk/react/command"
import { fuzzyScore } from "@ui-sdk/core/text-match"
import { Dialog, DialogBackdrop, DialogContent, DialogShortcut, DialogTitle, DialogTrigger } from "@ui-sdk/react/dialog"
import { useMemo, useState } from "react"
import type { Home } from "./api"
import type { ListPart } from "./backlog"
import { DONE_STATUSES, backlogPath, itemKey } from "./backlog"
import { PRODUCT_PATH, PR_PATH, SCREENS, hrefFor, navigate } from "./router"
import { usePoll } from "./runs"

// words a screen answers to besides its name, so the rail's and the palette's names meet
const KEYWORDS: Record<string, string[]> = {
  "/": ["home", "factory"],
  "/inbox": ["inbox", "decisions", "needs you"],
  "/risk": ["risk checkpoint", "checkpoint"],
  "/settings": ["settings", "preferences", "config", "configure", "options"],
  "/subagents": ["subagents", "models", "task classes", "tokens"],
}

// THE ORDER OF THE RESULTS: the groups keep their order whatever matches best (pages, actions,
// products, then items, PRs and agents), open items come before done ones, and within that the
// best match is first. Each kind gets its own band of scores, so a group's best match never lifts
// it above an earlier group. In the long lists (items, PRs, agents) letters scattered through a
// title are noise: they need the typed text as written.
const BAND: Record<string, number> = { page: 10, action: 8, product: 6, item: 4, pr: 2, agent: 0 }
const SCATTERED = 0.6
export function rank(closed: ReadonlySet<string>) {
  return ({ value, label, keywords }: { value: string; label: string; keywords?: string[] }, query: string) => {
    const kind = value.slice(0, value.indexOf(":"))
    let best = fuzzyScore(label, query)
    for (const word of keywords ?? []) best = Math.max(best, fuzzyScore(word, query) * 0.95)
    if (best <= 0 || (BAND[kind] < BAND.product && best < SCATTERED)) return 0
    return (BAND[kind] ?? 0) + (closed.has(value) ? 0 : 1) + best
  }
}

// Runs the palette's value for the page it is in: `page:<path>`, `product:<ws>/<name>`,
// `item:<ws>/<product>/<id>`, `pr:<ws>/<repo>#<number>`, `agent:<ws>/<name>`, `action:<name>`, and
// `action:defer:<ws>/<product>` for that product's Defer all.
function run(
  value: string,
  ws: string,
  onAction: (action: "give" | "land") => void,
  onDefer: (ws: string, product: string) => void,
) {
  const cut = value.indexOf(":")
  const kind = value.slice(0, cut)
  const rest = value.slice(cut + 1)
  const slash = rest.indexOf("/")
  if (kind === "page") navigate(hrefFor(rest, ws))
  else if (kind === "product") navigate(hrefFor(PRODUCT_PATH, ws, { product: rest }))
  else if (kind === "item") navigate(hrefFor("/backlog", rest.slice(0, slash), { item: rest }))
  // core and the box's other agents are in no workspace, so they open under every one
  else if (kind === "agent") navigate(hrefFor("/agents", rest.startsWith("box/") ? "all" : rest.slice(0, slash), { agent: rest }))
  // a PR opens its own page, on its workspace, never the forge
  else if (kind === "pr") navigate(hrefFor(PR_PATH, rest.slice(0, slash), { pr: rest }))
  else if (kind === "action" && rest === "give") onAction("give")
  else if (kind === "action" && rest === "land") onAction("land")
  else if (kind === "action" && rest === "talk") navigate(hrefFor("/talk", ws))
  else if (kind === "action" && rest.startsWith("defer:")) {
    const key = rest.slice("defer:".length)
    const at = key.indexOf("/")
    onDefer(key.slice(0, at), key.slice(at + 1))
  }
}

function Commands({ items }: { items: CommandData }) {
  return items.map((entry, index) => {
    if (typeof entry === "string") return null
    if ("type" in entry) {
      if (entry.type === "separator") return <CommandSeparator key={`sep-${index}`} />
      return (
        <CommandGroup key={entry.label}>
          <CommandGroupLabel>{entry.label}</CommandGroupLabel>
          <Commands items={entry.items} />
        </CommandGroup>
      )
    }
    return (
      <CommandItem key={entry.value} value={entry.value} keywords={entry.keywords}>
        {entry.label}
      </CommandItem>
    )
  })
}

// Search and actions, opened with ⌘K from the rail's search field. Pages,
// products, PRs and agents come from the home feed the page already reads;
// backlog items are read when the palette opens.
export function Palette({
  ws,
  home,
  onAction,
  onDefer,
}: {
  ws: string
  home: Home | null
  onAction: (action: "give" | "land") => void
  onDefer: (ws: string, product: string) => void
}) {
  const [open, setOpen] = useState(false)
  const [query, setQuery] = useState("")
  // Closing empties the search first and closes a moment later, so the list draws once with no search
  // before it goes: its count is said half a second after typing, and with no search it says nothing,
  // rather than "1 result" over the page the pick opened.
  const close = () => {
    setQuery("")
    queueMicrotask(() => setOpen(false))
  }
  // every item, as rows: the palette finds finished and archived items too (the Backlog screen's own first answer holds the open ones)
  const backlog = usePoll<ListPart>(open ? backlogPath("list", { ws, part: "all" }) : null, 60000)

  const closed = useMemo(
    () => new Set((backlog.data?.items ?? []).filter((i) => DONE_STATUSES.includes(i.status)).map((i) => `item:${itemKey(i)}`)),
    [backlog.data],
  )
  const filter = useMemo(() => rank(closed), [closed])
  const data = useMemo<CommandData>(() => {
    const pages = SCREENS.map((s) => ({ value: `page:${s.path}`, label: s.label, keywords: KEYWORDS[s.path] }))
    const products = (home?.products ?? []).map((p) => ({
      value: `product:${p.ws}/${p.name}`,
      label: `${p.name} (${p.ws})`,
      keywords: [p.ws, "product"],
    }))
    // one Defer all per product: its asks and to-dos, put off until tomorrow, as the Inbox's picked cards are
    const defers = (home?.products ?? []).map((p) => ({
      value: `action:defer:${p.ws}/${p.name}`,
      label: `Defer all for ${p.name}`,
      keywords: ["defer", "put off", "later", "tomorrow", p.ws, p.name],
    }))
    const items = (backlog.data?.items ?? []).map((i) => ({
      value: `item:${itemKey(i)}`,
      label: `${i.id} ${i.title}`,
      keywords: [i.product, i.ws, i.status],
    }))
    const prs = (home?.prs ?? []).map((p) => ({
      value: `pr:${p.ws}/${p.repo}#${p.number}`,
      label: `${p.repo}#${p.number} ${p.title}`,
      keywords: [p.repo, p.product ?? p.ws, p.review],
    }))
    const agents = (home?.agents ?? []).map((a) => ({
      value: `agent:${a.ws}/${a.name}`,
      label: a.name,
      keywords: [a.product ?? a.ws, a.role, a.status],
    }))
    const actions = [
      { value: "action:give", label: "Give work", keywords: ["give", "work", "start", "run", "task", "pipeline"] },
      { value: "action:land", label: "Land all approved", keywords: ["land", "merge", "approved", "pr"] },
      { value: "action:talk", label: "Talk to an agent", keywords: ["talk", "voice", "agent"] },
      ...defers,
    ]
    return [
      { type: "group", label: "Pages", items: pages },
      { type: "group", label: "Actions", items: actions },
      { type: "group", label: "Products", items: products },
      { type: "group", label: "Items", items },
      { type: "group", label: "Pull requests", items: prs },
      { type: "group", label: "Agents", items: agents },
    ]
  }, [home, backlog.data])

  return (
    <Dialog open={open} onOpenChange={(next) => (next ? setOpen(true) : close())}>
      <DialogTrigger shortcut="mod+k" className="search">
        <span>Search or do…</span>
        <DialogShortcut />
      </DialogTrigger>
      <DialogBackdrop />
      <DialogContent className="palette">
        <DialogTitle className="vh">Search and actions</DialogTitle>
        <Command
          items={data}
          filter={filter}
          query={query}
          onQueryChange={setQuery}
          onAction={(value) => {
            close()
            run(value, ws, onAction, onDefer)
          }}
        >
          <CommandInput aria-label="Search pages, products, items, PRs and agents" placeholder="Go to, search, or do…" />
          <CommandEmpty>Nothing matches.</CommandEmpty>
          <CommandList>{(state) => <Commands items={state.items} />}</CommandList>
        </Command>
      </DialogContent>
    </Dialog>
  )
}
