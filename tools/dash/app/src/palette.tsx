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
import { Dialog, DialogBackdrop, DialogContent, DialogShortcut, DialogTitle, DialogTrigger } from "@ui-sdk/react/dialog"
import { useMemo, useState } from "react"
import type { Home } from "./api"
import type { BacklogFeed } from "./backlog"
import { itemKey } from "./backlog"
import { SCREENS, hrefFor, navigate } from "./router"
import { usePoll } from "./runs"

// words a screen answers to besides its name, so the rail's and the palette's names meet
const KEYWORDS: Record<string, string[]> = {
  "/": ["home", "factory"],
  "/decisions": ["inbox", "decisions", "needs you"],
  "/risk": ["risk checkpoint", "checkpoint"],
}

// Runs the palette's value for the page it is in: `page:<path>`, `product:<ws>/<name>`,
// `item:<ws>/<product>/<id>`, `pr:<url>`, `agent:<ws>/<name>`, `action:<name>`.
function run(value: string, ws: string) {
  const cut = value.indexOf(":")
  const kind = value.slice(0, cut)
  const rest = value.slice(cut + 1)
  const slash = rest.indexOf("/")
  if (kind === "page") navigate(hrefFor(rest, ws))
  else if (kind === "product") navigate(hrefFor("/", rest.slice(0, slash)))
  else if (kind === "item") navigate(hrefFor("/backlog", rest.slice(0, slash), { item: rest }))
  else if (kind === "agent") navigate(hrefFor("/", rest.slice(0, slash)))
  else if (kind === "pr") window.open(rest, "_blank", "noopener")
  else if (kind === "action" && rest === "start") navigate(hrefFor("/pipelines", ws))
  else if (kind === "action" && rest === "talk") navigate(hrefFor("/talk", ws))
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
export function Palette({ ws, home }: { ws: string; home: Home | null }) {
  const [open, setOpen] = useState(false)
  const backlog = usePoll<BacklogFeed>(open ? `/api/v2/backlog?${new URLSearchParams({ ws })}` : null, 60000)

  const data = useMemo<CommandData>(() => {
    const pages = SCREENS.map((s) => ({ value: `page:${s.path}`, label: s.label, keywords: KEYWORDS[s.path] }))
    const products = (home?.products ?? []).map((p) => ({
      value: `product:${p.ws}/${p.name}`,
      label: `${p.name} (${p.ws})`,
      keywords: [p.ws, "product"],
    }))
    const items = (backlog.data?.items ?? []).map((i) => ({
      value: `item:${itemKey(i)}`,
      label: `${i.id} ${i.title}`,
      keywords: [i.product, i.ws, i.status],
    }))
    const prs = (home?.prs ?? []).map((p) => ({
      value: `pr:${p.url}`,
      label: `${p.repo}#${p.number} ${p.title}`,
      keywords: [p.repo, p.product ?? p.ws, p.review],
    }))
    const agents = (home?.agents ?? []).map((a) => ({
      value: `agent:${a.ws}/${a.name}`,
      label: a.name,
      keywords: [a.product ?? a.ws, a.role, a.status],
    }))
    const actions = [
      { value: "action:start", label: "Start a run", keywords: ["run", "pipeline", "start"] },
      { value: "action:talk", label: "Talk to an agent", keywords: ["talk", "voice", "agent"] },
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
    <Dialog open={open} onOpenChange={setOpen}>
      <DialogTrigger shortcut="mod+k" className="search">
        <span>Search or do…</span>
        <DialogShortcut />
      </DialogTrigger>
      <DialogBackdrop />
      <DialogContent className="palette">
        <DialogTitle className="vh">Search and actions</DialogTitle>
        <Command
          items={data}
          onAction={(value) => {
            setOpen(false)
            run(value, ws)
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
