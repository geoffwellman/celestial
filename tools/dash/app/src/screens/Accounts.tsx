import { AlertDialog, AlertDialogBackdrop, AlertDialogClose, AlertDialogContent, AlertDialogDescription, AlertDialogTitle } from "@ui-sdk/react/alert-dialog"
import { PageHelp } from "../pageHelp"
import { Button } from "@ui-sdk/react/button"
import { Field, FieldError, FieldLabel } from "@ui-sdk/react/field"
import { Input } from "@ui-sdk/react/input"
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { Switch, SwitchThumb } from "@ui-sdk/react/switch"
import { useEffect, useState } from "react"
import type { Usage } from "../api"
import { NO_ANSWER, usePress } from "../press"
import { Account, ReadingLine } from "../usageAccount"
import { clock, hhmm } from "../format"
import { copyNote, heldWhile } from "../copied"
import {
  addPool,
  bodyOf,
  mapWorkspace,
  placeAccount,
  poolNameFault,
  removePool,
  renamePool,
  sameDraft,
  savedDraftOf,
  applyLines,
  applyNotes,
  applyOf,
  needsConfirm,
  sendApply,
  sendApplyPlan,
  sendSave,
  sendSwitch,
  switchOf,
  saveOf,
  setCorePool,
  setDefaultPool,
  switchQuestion,
  useAccounts,
  type ApplyAnswer,
  type Draft,
  type GatewayAccount,
  type PoolUsage,
  type SaveAnswer,
  type WriteAnswer,
  type Window,
  type Running,
  type WriteKind,
  type WriteFeed,
  type AccountsFeed,
  pastLimitWords,
  runningOf,
  writeStateWords,
  writeWindowWords,
} from "../accounts"
import type { Sent } from "../api"
import { busyWords } from "../accounts"

// The pickers' own values for "no pool" and "the box default": a pool name starts with a letter, so these never clash with one.
const NO_POOL = "(none)"
const BOX_DEFAULT = "(box default)"
const AGENTS_DEFAULT = "(agents.yaml default)"

const windowWords = (w: Window) => `${w.name ?? "window"}${w.scope ? ` ${w.scope}` : ""} ${w.used_pct === null ? "no number" : `${Math.round(w.used_pct)}%`}`

// The pool's state in cel's words (cel quota's POOL section): free, full until a
// reset, full with nothing usable, or unknown; no usage read says so.
function stateWords(u: PoolUsage | undefined): string {
  if (!u) return "State unknown"
  if (u.state === "free") return "Has room"
  if (u.state === "full") {
    if (u.usable === 0) return "Full: no usable account"
    return u.resets_at ? `Full until ${hhmm(u.resets_at)}` : "Full, no reset known"
  }
  return "Unknown: the gateway did not say whether it has room"
}

// One pool: its usage facts in cel's words, its members' own windows, and its
// name, renamed or removed in the draft. A pool not saved yet has no usage to show.
function PoolBox({
  name,
  members,
  usage,
  saved,
  accounts,
  others,
  onRename,
  onRemove,
  blocked,
  held,
}: {
  name: string
  blocked: string | null
  held: boolean
  members: string[]
  usage: PoolUsage | undefined
  saved: boolean
  accounts: GatewayAccount[]
  others: string[]
  onRename: (to: string) => void
  onRemove: () => void
}) {
  const [text, setText] = useState(name)
  const [fault, setFault] = useState<string | null>(null)
  const facts: string[] = []
  if (usage) {
    facts.push(`${usage.usable ?? "?"} of ${usage.total ?? "?"} usable`)
    if (usage.tightest) facts.push(`tightest ${windowWords(usage.tightest)} (${usage.tightest.account ?? "?"})`)
    for (const c of usage.cooling) facts.push(c.until ? `cooling ${c.account} until ${hhmm(c.until)}` : `cooling ${c.account}`)
    if (usage.cooling_unknown.length) facts.push(`cooling unknown for ${usage.cooling_unknown.join(", ")}`)
    for (const o of usage.out) facts.push(`out: ${o.account} (${o.why})`)
    for (const u of usage.unusable) facts.push(`unusable: ${u.account} (${u.why})`)
    if (usage.overflow) facts.push(`overflow -> ${usage.overflow}`)
  }
  const rename = () => {
    const next = poolNameFault(text, others)
    if (next) setFault(next)
    else onRename(text)
  }
  return (
    <section aria-label={`Pool ${name}`} className="ac-pool">
      <h3>{name}</h3>
      <p className="ac-state">{saved ? stateWords(usage) : "Not saved yet: its usage shows once saved"}</p>
      {blocked && (
        <p className="ac-blocked" role="alert">
          <b>{held ? "Apply is on hold, and this blocks it too." : "Apply is blocked."}</b> {blocked}
        </p>
      )}
      {facts.length > 0 && (
        <ul className="ac-facts">
          {facts.map((f) => (
            <li key={f}>{f}</li>
          ))}
        </ul>
      )}
      {members.length === 0 ? (
        <p className="meta">No account is in this pool.</p>
      ) : (
        <ul aria-label={`Members of ${name}`} className="ac-members">
          {members.map((id) => {
            const a = accounts.find((x) => x.id === id)
            const m = usage?.accounts.find((x) => x.id === id)
            const parts = [a?.disabled ? "disabled" : a?.usable === false ? "not usable" : "usable"]
            if (m?.tightest) parts.push(`tightest ${windowWords(m.tightest)}`)
            if (m?.cooling === true) parts.push(m.cooling_until ? `cooling until ${hhmm(m.cooling_until)}` : "cooling")
            if (m?.cooling === null) parts.push("cooling unknown")
            if (m?.spent.length) parts.push(`spent: ${m.spent.join(", ")}`)
            return (
              <li key={id}>
                {a?.email ?? id} ({id}): {parts.join(", ")}
              </li>
            )
          })}
        </ul>
      )}
      <form
        className="ac-pool-edit"
        onSubmit={(e) => {
          e.preventDefault()
          rename()
        }}
      >
        <Field invalid={fault !== null}>
          <FieldLabel>Pool name</FieldLabel>
          <Input
            value={text}
            onValueChange={(v) => {
              setText(v)
              setFault(null)
            }}
          />
          <FieldError match>{fault}</FieldError>
        </Field>
        <Button type="submit">Rename pool</Button>
        <Button type="button" onClick={onRemove}>
          Remove pool
        </Button>
      </form>
    </section>
  )
}

// cel's reason for a write that did not happen: its refusal, its faults, or the
// dashboard's own words when no answer came.
// The page's words after a write it did not wait for has ended (cel's own answer, as the feed keeps it): the same words the answer
// gets when the page is waiting for it.
// What cel's answer to the last write said (b334): its time, its words, and the lines the owner needs after it: what to restart and his own
// Claude Code lines, as cel's answer held them. Shown while it is the last thing that happened; a new write replaces it.
interface LastParts { head: string[]; restart: string[]; claude: { text: string; block: string | null }[] }
function lastParts(last: NonNullable<WriteFeed["last"]>): LastParts {
  const sent: Sent = { ok: last.code >= 200 && last.code < 300, status: last.code, text: last.text, unknown: false }
  const at = clock(last.at)
  const affected = (answer: { affected?: { agents?: { text: string }[]; claude?: { text: string; block: string | null }[] } | null } | undefined) => ({
    restart: (answer?.affected?.agents ?? []).map((a) => a.text),
    claude: (answer?.affected?.claude ?? []).map((c) => ({ text: c.text, block: c.block })),
  })
  if (last.kind === "save") {
    const r = saveOf(sent)
    if (!(r.ok && r.answer.saved)) return { head: [`Not saved at ${at}: ${reasonOf(r)}`], restart: [], claude: [] }
    return { head: [`Saved at ${at}.`, ...r.answer.changed], ...savedInForce(r.answer) }
  }
  const r = applyOf(sent)
  if (!(r.ok && r.answer.applied)) return { head: [`Not applied at ${at}: ${reasonOf(r)}`], restart: [], claude: [] }
  return { head: [`Applied at ${at}.`, ...r.answer.changed], ...affected(r.answer) }
}
// A save that is also a real apply (pools in force, no hold, nothing unchecked: cel applies it at once) moves the prefixes of the accounts
// now, so its restart list and Claude Code lines are the owner's to act on. A save that waits for an apply, or that leaves the pools not
// applied, changed nothing in force: none of those lines.
function savedInForce(answer: SaveAnswer): { restart: string[]; claude: { text: string; block: string | null }[] } {
  if (!(answer.saved && answer.applied && !answer.apply_waits)) return { restart: [], claude: [] }
  return {
    restart: (answer.affected?.agents ?? []).map((a) => a.text),
    claude: (answer.affected?.claude ?? []).map((c) => ({ text: c.text, block: c.block })),
  }
}
function LastChange({ last }: { last: NonNullable<WriteFeed["last"]> }) {
  const parts = lastParts(last)
  return (
    <section aria-label="The last change" className="ac-last">
      {parts.head.map((l) => (
        <p key={l}>{l}</p>
      ))}
      {parts.restart.length > 0 && (
        <>
          <p>Restart these now: each is refused until it restarts on its pool.</p>
          <ul>
            {parts.restart.map((l) => (
              <li key={l}>{l}</li>
            ))}
          </ul>
        </>
      )}
      {parts.claude.map((c, i) => (
        <div key={i}>
          <p>{c.text}</p>
          {c.block && <pre>{c.block}</pre>}
        </div>
      ))}
    </section>
  )
}

function reasonOf(r: { ok: boolean; text?: string; answer?: WriteAnswer }): string {
  if (!r.answer) return r.ok ? "cel did not write it" : (r.text ?? "")
  const a = r.answer
  return a.refused ?? (a.faults.map((f) => f.line).join("; ") || "cel did not write it")
}

// Every account's windows as cel quota reads them: each one's use, reset and plan renewal. Home's At risk names only what is at risk.
function UsagePanel({ usage, asOf }: { usage: Usage; asOf: string | null }) {
  const accounts = usage.groups.flatMap((g) => g.accounts)
  return (
    <section aria-labelledby="ac-usage-h" className="ac-usage">
      <h2 id="ac-usage-h">Usage</h2>
      {asOf && <p className="meta" role="status">Reading usage again; this is from {clock(asOf)}.</p>}
      <ReadingLine r={usage.reading} />
      {accounts.length ? (
        <ul>
          {accounts.map((a) => (
            <Account key={a.who} a={a} />
          ))}
        </ul>
      ) : (
        <p className="empty">No account's usage is read on this box.</p>
      )}
    </section>
  )
}

// `usageAt`: when the usage was read, while it still comes from before a restart
export function Accounts({ usage, usageAt = null }: { usage: Usage | null | undefined; usageAt?: string | null }) {
  const { data: feed, error, refresh } = useAccounts()
  const [draft, setDraft] = useState<Draft | null>(null)
  const [askApply, setAskApply] = useState(false)
  // the Apply question: cel's answer to its last check of what Apply would stop serving, or the words cel gave when it could not
  // check (never a list worked out on this page), and whether a check is under way
  const [plan, setPlan] = useState<ApplyAnswer | null>(null)
  const [planText, setPlanText] = useState<string | null>(null)
  const [planning, setPlanning] = useState(false)
  const [busy, setBusy] = useState(false)
  // the window the page says before cel answers (b334): which write is being pressed
  const [windowFor, setWindowFor] = useState<{ kind: WriteKind; since: string } | null>(null)
  // the running line's clock: it moves while a write runs
  const [, setTick] = useState(0)
  const running = windowFor !== null || feed?.write.running != null
  useEffect(() => {
    if (!running) return
    const timer = setInterval(() => setTick((n) => n + 1), 1000)
    return () => clearInterval(timer)
  }, [running])
  // a write cel was not ended for, or a write whose answer the page lost: the kind (null when lost) and its server start, and the feed it
  // was waiting from. The next feed says how it ended; when it cannot say, the page reads cel's state and says so.
  const [waiting, setWaiting] = useState<{ kind: WriteKind | null; since: string | null; from: AccountsFeed | null; refused?: boolean } | null>(null)
  useEffect(() => {
    if (!feed || !waiting || feed === waiting.from) return
    const w = feed.write
    // the feed says a write runs: the page takes its kind and start, so the running line and the answer later are this write's.
    // Said is cleared only where the lost answer's words are replaced by the running line, which is truer; a refused press's line
    // and a past-limit line stay with their press (a refused line is shown from the state, so it follows the feed)
    if (w.running && (waiting.kind !== w.running.kind || waiting.since !== w.running.since)) {
      setWaiting({ ...waiting, kind: w.running.kind, since: w.running.since })
      if (waiting.kind === null) setSaid([])
      return
    }
    // the feed says it runs and the page knows it: the running line says so (the box holds the rest)
    if (w.running) return
    // the other write a refused press waited for has ended: that is said, and the press is not started
    if (waiting.refused) {
      setWaiting(null)
      setSaid(["The other write has ended. Yours was not started: press again to start it."])
      return
    }
    // cel's answer to this write is the feed's last CHANGE (LastChange shows it), not the page's own: a question's answer is kept apart
    if (waiting.kind && waiting.kind !== "plan" && w.last && w.last.kind === waiting.kind && waiting.since && w.last.at >= waiting.since) {
      setWaiting(null)
      setSaid([])
      return
    }
    if (waiting.kind === "plan" && w.question && waiting.since && w.question.at >= waiting.since) {
      setWaiting(null)
      setSaid([`Cel finished looking at your running agents at ${clock(w.question.at)}. Press Apply to see the list.`])
      return
    }
    if (w.running) return
    setWaiting(null)
    if (waiting.kind === "plan") {
      setSaid(["The dashboard lost track of the question before cel answered (it was restarted, or the connection was lost). Nothing is changed. Press Apply to look again."])
      return
    }
    const lead = waiting.kind
      ? "The dashboard lost track of it before cel answered (it was restarted, or the connection was lost). "
      : "The page did not get cel's answer, so it does not know how this ended. "
    setSaid([lead + writeStateWords({ applied: feed.applied === true, applying_cut: feed.applying_cut === true }, null)])
  }, [feed, waiting])
  // refused: another write holds the pools (409), so this press was not started; the page says which write runs and waits for it
  const awaitWrite = (kind: WriteKind, running: Running, refused: boolean) => {
    setOwn(null)
    if (refused) {
      // the line is shown from the state below, so it follows the feed's kind and start while the other write runs
      setWaiting({ kind: running.kind, since: running.since, from: feed, refused: true })
      setSaid([])
    } else {
      setWaiting({ kind, since: running.since, from: feed })
      setSaid([pastLimitWords(running, feed?.write.limits ?? null)])
    }
    refresh()
  }
  const unknownEnd = () => {
    // the feed already says the write runs: the page knows its kind and start, and no lost-answer words are true
    if (feed?.write.running) {
      setWaiting({ kind: feed.write.running.kind, since: feed.write.running.since, from: null })
      setSaid([])
      setOwn(null)
      refresh()
      return
    }
    setWaiting({ kind: null, since: null, from: feed })
    setSaid(["The page did not get cel's answer, so it does not know how this ended. It reads cel's state now."])
    refresh()
  }
  const [said, setSaid] = useState<string[]>([])
  // cel's answer to THIS page's own press (an apply, or a save), shown as LastChange from the same text until the feed carries it (E)
  const [own, setOwn] = useState<{ kind: "apply" | "save"; at: string; code: number; text: string } | null>(null)
  const [newName, setNewName] = useState("")
  const [newFault, setNewFault] = useState<string | null>(null)
  // an account's switch the owner is asked about: the account and the state it would be set to
  const [askSwitch, setAskSwitch] = useState<{ account: GatewayAccount; on: boolean } | null>(null)
  const { pressing, press } = usePress()
  // a copy is not acted on: Save, Apply and each switch wait for the gateway's live answer, and the page says so (copied.ts).
  // The usage is not what they act on, so a usage still from a copy holds nothing.
  const held = heldWhile(feed, "gateway")
  const working = busy || pressing !== null || held !== null || !!feed?.write.running || feed?.write.locked === true || waiting !== null
  // what the box says while a write runs (b334): the write, and nothing that asks for a press
  const runningWords = feed ? busyWords(feed.write, windowFor?.kind ?? null, waiting !== null) : null
  // the answer shown: this page's own press until the feed carries the same answer; then the feed's copy (the same text, with cel's time)
  const lastShown = own && feed?.write.last?.text === own.text ? feed.write.last : (own ?? feed?.write.last ?? null)

  // The draft starts as the saved pools and is what Save posts; nothing is written until Save. An unreadable
  // gateway has no saved pools to start from, so there is no draft to edit or save.
  const current: Draft | null = feed && feed.set !== null ? (draft ?? savedDraftOf(feed)) : null
  const dirty = feed !== null && current !== null && draft !== null && !sameDraft(draft, savedDraftOf(feed))
  // the saved pools wait for an apply: applied, and a re-apply would still change an account's prefix (cel's apply_waits)
  const waits = !!feed && feed.applied === true && feed.apply_waits === true
  const canApply = !!feed && !feed.hold && feed.set === true && !dirty && (feed.applied === false || waits) && feed.ok === true && !working

  const edit = (change: (d: Draft) => Draft) => {
    if (current) setDraft(change(current))
  }

  const save = async () => {
    if (!feed || !current || working || !dirty) return
    const sent = current
    setBusy(true)
    setOwn(null)
    setSaid([])
    setWindowFor({ kind: "save", since: new Date().toISOString() })
    const pressed = await press("Saving the gateway pools.", () => sendSave(bodyOf(sent, savedDraftOf(feed))))
    setBusy(false)
    setWindowFor(null)
    if (pressed.kind === "answered") {
      const running = runningOf(pressed.sent)
      if (running) {
        awaitWrite("save", running, pressed.sent.status === 409)
        return
      }
    }
    // a server error is no answer from cel either: the change may or may not have been made
    if (pressed.kind !== "answered" || pressed.sent.unknown) {
      unknownEnd()
      return
    }
    const r = saveOf(pressed.sent)
    if (r.ok && r.answer.saved) {
      setDraft((d) => (d === sent ? null : d))
      // under a hold Apply is off, so the owner is not sent to it
      const why = feed.hold
        ? "Apply is on hold, for the reason above."
        : needsConfirm(r.answer.affected) ? "applying it may stop work that is running. Press Apply to see what." : "press Apply to put it in force."
      // one answer, shown once: LastChange has the time, the changes, and the restart list and Claude lines when it applied
      setOwn({ kind: "save", at: new Date().toISOString(), code: pressed.sent.status, text: pressed.sent.text })
      setSaid(r.answer.apply_waits ? [`Saved, but not in force yet: ${why}`] : [])
      refresh()
      return
    }
    setSaid([`Not saved: ${reasonOf(r)}`])
  }

  // Apply asks cel first what it would stop serving, and the question shows cel's own list. Apply is held until cel has answered.
  const openApply = async () => {
    if (!canApply || working || planning) return
    setPlanning(true)
    setOwn(null)
    setSaid([])
    setWindowFor({ kind: "plan", since: new Date().toISOString() })
    const pressed = await press("Checking what Apply would stop serving.", sendApplyPlan)
    setPlanning(false)
    setWindowFor(null)
    if (pressed.kind === "answered") {
      const running = runningOf(pressed.sent)
      if (running) {
        awaitWrite("plan", running, pressed.sent.status === 409)
        return
      }
    }
    const r = pressed.kind === "answered" && !pressed.sent.unknown ? applyOf(pressed.sent) : null
    setPlan(r?.answer ?? null)
    setPlanText(r?.answer ? null : r && !r.ok ? r.text : NO_ANSWER)
    setAskApply(true)
  }

  // The owner's Apply, on the list he was shown when `confirm` is its sum: cel applies that list or refuses. A list that needs
  // his word, or that moved since he was shown it, is cel's answer, and the question shows the list as it now stands.
  const apply = async (confirm: string | null) => {
    if (working) return
    setBusy(true)
    setOwn(null)
    setSaid([])
    setWindowFor({ kind: "apply", since: new Date().toISOString() })
    const pressed = await press("Applying the saved gateway pools.", () => sendApply(confirm))
    setBusy(false)
    setWindowFor(null)
    if (pressed.kind === "answered") {
      const running = runningOf(pressed.sent)
      if (running) {
        awaitWrite("apply", running, pressed.sent.status === 409)
        return
      }
    }
    if (pressed.kind !== "answered" || pressed.sent.unknown) {
      unknownEnd()
      return
    }
    const r = applyOf(pressed.sent)
    if (r.ok && r.answer.applied) {
      setPlan(null)
      setOwn({ kind: "apply", at: new Date().toISOString(), code: pressed.sent.status, text: pressed.sent.text })
      setSaid([])
      refresh()
      return
    }
    if (r.answer?.affected && (r.answer.list_changed || (r.answer.needs_confirm && confirm === null))) {
      setPlan(r.answer)
      setPlanText(null)
      setAskApply(true)
      setSaid([r.answer.list_changed ? "The list changed since it was shown. The question has the list as it stands now." : "Apply needs your word on the list the question shows."])
      return
    }
    setSaid([`Not applied: ${reasonOf(r)}`])
  }

  // Switch one account on or off: cel's own verb, its answer (the state it reads back, or its words) said as it is.
  const doSwitch = async () => {
    if (!askSwitch || working) return
    const { account, on } = askSwitch
    setAskSwitch(null)
    setBusy(true)
    const label = account.email ?? account.id
    const word = on ? "on" : "off"
    const pressed = await press(`Switching ${label} ${word}.`, () => sendSwitch(account.id, on))
    setBusy(false)
    // no answer at all, or a server error: the change may or may not have been made, so the page says so and reads the gateway again
    if (pressed.kind !== "answered") {
      setSaid([NO_ANSWER])
      refresh()
      return
    }
    const r = switchOf(pressed.sent)
    // no answer at all says so; cel's own answer, even one that could not read the change back, is said as it is
    if (!r.ok && !r.answer && pressed.sent.unknown) {
      setSaid([NO_ANSWER])
      refresh()
      return
    }
    // three answers: read back as asked, read back as not asked (cel's words), or not read back, so the state is unknown
    if (r.ok && r.answer.read_back === "as_asked") {
      setSaid([`${label} is ${word} (read back from the gateway).`, ...r.answer.warnings])
    } else if (r.answer?.read_back === "unknown") {
      setSaid([`The state of ${label} is unknown: the change was sent but the gateway could not be read back, so it may now be ${word}. The page is reading it again.`])
    } else if (r.answer) {
      setSaid([`Not switched: ${r.answer.refused ?? "cel did not switch it"}`])
    } else {
      setSaid([`Not switched: ${(!r.ok && r.text) || "cel did not switch it"}`])
    }
    refresh()
  }

  const addNew = () => {
    if (!current) return
    const fault = poolNameFault(newName, Object.keys(current.pools))
    if (fault) {
      setNewFault(fault)
      return
    }
    edit((d) => addPool(d, newName))
    setNewName("")
  }

  const rename = (from: string, to: string) => edit((d) => renamePool(d, from, to))

  // A workspace mapped to the removed pool bills the box default from Save on: name where it lands, since that
  // can be another person's pool. Notices add up until a Save or Apply replaces them.
  const remove = (name: string) => {
    if (!current) return
    const { draft: next, unmapped, defaultCleared } = removePool(current, name)
    setDraft(next)
    const lands = next.default_pool ? `the box default (${next.default_pool})` : "no pool"
    const back = unmapped.length ? ` ${unmapped.join(", ")} ${unmapped.length === 1 ? "goes" : "go"} to ${lands}.` : ""
    // core bills the pool it names: when that is the one removed, core lands where its own rule sends it, as workspaces do
    const coreBills = current.core_pool ?? feed?.core.pool ?? null
    let coreNote = ""
    if (coreBills === name) {
      const agentsPool = feed?.core.from === "agents.yaml default" && feed.core.pool !== name ? feed.core.pool : null
      const dest = agentsPool ? `agents.yaml's ${agentsPool}` : next.default_pool ? `the box default (${next.default_pool})` : "no pool"
      coreNote = ` Core billed ${name}, so core goes to ${dest}.`
    }
    setSaid((s) => [...s.filter((l) => l.startsWith("Removed ")), `Removed ${name}.${back}${coreNote}${defaultCleared ? " It was the box default pool, so there is none now." : ""}`])
  }

  const usageOf = (name: string) => feed?.usage?.pools.find((u) => u.name === name)
  const coreFrom = feed?.core.from === "core.pool" ? "Set in the box config (core.pool)" : feed?.core.from === "agents.yaml default" ? "From agents.yaml" : feed?.core.from === "box default" ? "From the box default pool" : "No pool"
  const question = askSwitch && feed ? switchQuestion(feed, askSwitch.account, askSwitch.on) : null
  const savedNames = feed ? feed.pools.map((p) => p.name) : []
  const claudeOrder = feed ? feed.accounts.filter((a) => a.provider === "claude").map((a) => a.id) : []
  const poolChoices = current ? Object.keys(current.pools).map((n) => ({ value: n, label: n })) : []
  const accountChoices = [{ value: NO_POOL, label: "No pool" }, ...poolChoices]
  const defaultChoices = [{ value: NO_POOL, label: "No default pool" }, ...poolChoices]
  const workspaceChoices = [{ value: BOX_DEFAULT, label: `Box default (${current?.default_pool ?? "no pool"})` }, ...poolChoices]
  // core's picker: when agents.yaml gives core its pool, the choice names that pool and what clearing core.pool does (core
  // keeps agents.yaml's pool); the box default would only clear core.pool and leave agents.yaml's pool in place
  const agentsPool = feed?.core.from === "agents.yaml default" ? feed.core.pool : null
  const coreChoices = agentsPool ? [{ value: AGENTS_DEFAULT, label: `No core.pool: agents.yaml's ${agentsPool}` }, ...poolChoices] : workspaceChoices
  const coreValue = current?.core_pool ?? (agentsPool ? AGENTS_DEFAULT : BOX_DEFAULT)
  const applyList = plan?.affected ?? null
  const applyShown = applyLines(applyList)
  const applyNote = applyNotes(applyList)
  const asks = needsConfirm(applyList)
  const ownClaude = applyList?.claude ?? []
  const refusals = applyList?.refusals ?? []

  const lines: string[] = []
  const copied = copyNote(feed)
  if (copied) lines.push(copied)
  if (error) lines.push(`The dashboard server did not answer (${error}).`)
  if (!feed && !error) lines.push("Reading the gateway's accounts.")
  if (feed && feed.loading.includes("gateway") && !copied) lines.push("Reading the gateway's accounts.")
  if (feed && feed.error) lines.push(`Couldn't read the gateway's accounts: ${feed.error}.`)
  else if (feed && feed.unavailable.includes("gateway")) lines.push("Couldn't read the gateway's accounts: cel gateway pools did not answer.")
  if (feed && feed.set === true && feed.usage === null) {
    if (feed.unavailable.includes("usage")) lines.push("Couldn't read the pools' usage from cel quota, so each pool's state is unknown.")
    else lines.push("Reading the pools' usage.")
  }

  return (
    <div className="screen accounts">
      <header className="screen-head">
        <h1 tabIndex={-1}>Accounts</h1>
        <PageHelp page="Accounts">
          <p>The Claude and ChatGPT accounts on this box, the pools they are grouped into, and which pool each workspace's agents bill.</p>
        </PageHelp>
        <p>
          Accounts, pools, and which pool each workspace bills.
          {feed && ` Updated ${clock(feed.at)}.`}
        </p>
      </header>
      <div role="status" className="notice">
        {lines.map((l) => (
          <p key={l}>{l}</p>
        ))}
        {pressing && windowFor?.kind !== "plan" && <p>{pressing}</p>}
        {windowFor && <p>{writeWindowWords(windowFor.kind, windowFor.since)}</p>}
        {waiting?.refused && waiting.kind && waiting.since && <p>{`Another ${waiting.kind === "plan" ? "question" : waiting.kind} is running since ${clock(waiting.since)}. Yours was not started.`}</p>}
        {!windowFor && !pressing && said.length === 0 && !waiting?.refused && feed?.write.running && <p>{writeWindowWords(feed.write.running.kind, feed.write.running.since)}</p>}
        {said.map((l) => (
          <p key={l}>{l}</p>
        ))}
        {!pressing && !windowFor && !waiting && !feed?.write.running && lastShown && (said.length === 0 || own) && <LastChange last={lastShown} />}
      </div>
      {feed && current && Object.keys(current.pools).length === 0 && (
        <section aria-label="No pools are set" className="ac-empty">
          <h2>No pools are set</h2>
          <p>
            A pool is a group of accounts that only its workspaces' agents may use, so personal and work usage never mix. Every agent on this box shares every
            account today. Add a pool below, place accounts in it and map workspaces to it. Nothing is saved until you press Save.
          </p>
        </section>
      )}
      {feed && feed.set === true && (
        <section aria-labelledby="ac-state-h" className="ac-state-box">
          <h2 id="ac-state-h" className="vh">
            Pool state
          </h2>
          {feed.hold && (
            <p className="ac-warn" role="alert">
              <b>ON HOLD:</b> {feed.hold.text}
            </p>
          )}
          {/* a cut apply, or a plain name still served, makes each of these untrue: its own line below says the state instead. A hold takes
              the place of the two that ask for Apply */}
          {runningWords !== null && <p>{runningWords}</p>}
          {runningWords === null && feed.applying_cut !== true && !(feed.applied === true && feed.served?.state === "plain") && !(feed.hold && (waits || !feed.applied)) && (
            <p>
              {waits
                ? "The saved pools are not in force yet: the gateway still serves the pools applied before. Apply puts them in force."
                : feed.applied
                  ? "Applied: the gateway serves each pool only to its workspaces' agents."
                  : "Saved, not applied yet: every agent still uses every account. Apply to start."}
            </p>
          )}
          {runningWords === null && feed.applying_cut === true && (
            <p className="ac-warn" role="alert">An apply was cut off before it finished: some accounts may be in their pools and others not. That lasts until it is finished (apply again) or undone (cel gateway pools --undo).</p>
          )}
          {runningWords === null && feed.applied === true && feed.served?.state === "plain" && (
            <p className="ac-warn" role="alert">The running gateway still serves a claude name without a pool ({feed.served.plain.join(", ")}). Apply again to mend it.</p>
          )}
          {runningWords === null && feed.applied === true && feed.served?.state === "unknown" && (
            <p className="ac-warn">The gateway does not answer, so the names it serves are not known.</p>
          )}
          {feed.ok === false && (
            <ul className="ac-faults" aria-label="Faults in the saved pools">
              {feed.faults.map((f) => (
                <li key={f.line}>{f.line}</li>
              ))}
            </ul>
          )}
          {feed.warnings.length > 0 && (
            <ul className="ac-warnings" aria-label="Notes from cel">
              {feed.warnings.map((w) => (
                <li key={w.line}>{w.line}</li>
              ))}
            </ul>
          )}
          {feed.owner_file_back && (
            <section aria-label="Your Claude Code settings file" className="ac-warn">
              <p>
                In {feed.owner_file_back.path}, these names are served only once the pools are applied: apply, or put these lines back.
              </p>
              {feed.owner_file_back.wants === "door" && (
                <p>
                  Its address and its key go back to the gateway's too (key {feed.owner_file_back.key?.name ?? "apiKeyHelper"}: not shown here).
                </p>
              )}
              {feed.owner_file_back.after_block !== "{}" && <pre>{feed.owner_file_back.after_block}</pre>}
              {feed.owner_file_back.strange.length > 0 && (
                <p>Cel cannot read the model on {feed.owner_file_back.strange.join(", ")}, so it gives no line for it: check it by hand.</p>
              )}
              <p>{feed.owner_file_back.sessions}</p>
            </section>
          )}
        </section>
      )}
      {feed && current && (
        <div className="ac-actions">
          <Button className="primary" disabled={!dirty || working} focusableWhenDisabled data-agent-confirm="Saves the gateway pools to the box config" onClick={() => void save()}>
            Save
          </Button>
          {feed.set === true && (
            <Button disabled={!canApply} focusableWhenDisabled data-agent-confirm="Applies the saved gateway pools to the gateway" onClick={() => void openApply()}>
              Apply
            </Button>
          )}
          {held ? (
            <span className="meta">{held}</span>
          ) : dirty ? (
            <span className="meta">{feed.set === true ? "Save first, then Apply." : "Save the pools first."}</span>
          ) : (
            <span className="meta">Nothing to save: the draft is the saved pools.</span>
          )}
          {!held && feed.applied && !waits && <span className="meta">Already applied.</span>}
        </div>
      )}
      {feed && current && (
        <section aria-labelledby="ac-pools-h">
          <h2 id="ac-pools-h">Pools</h2>
          <p className="meta">A pool is the draft until you press Save. An account or workspace below moves with the pool it is in.</p>
          <div className="ac-pools-tools">
            <form
              className="ac-add"
              onSubmit={(e) => {
                e.preventDefault()
                addNew()
              }}
            >
              <Field invalid={newFault !== null}>
                <FieldLabel>New pool name</FieldLabel>
                <Input
                  value={newName}
                  onValueChange={(v) => {
                    setNewName(v)
                    setNewFault(null)
                  }}
                />
                <FieldError match>{newFault}</FieldError>
              </Field>
              <Button type="submit">Add pool</Button>
            </form>
            <Select
              items={defaultChoices}
              value={current.default_pool ?? NO_POOL}
              onValueChange={(v) => {
                if (v) edit((d) => setDefaultPool(d, v === NO_POOL ? null : v))
              }}
            >
              <SelectLabel>Box default pool</SelectLabel>
              <SelectTrigger>
                <SelectValue />
              </SelectTrigger>
              <SelectContent>
                {defaultChoices.map((c) => (
                  <SelectItem key={c.value} value={c.value}>
                    {c.label}
                  </SelectItem>
                ))}
              </SelectContent>
            </Select>
          </div>
          {Object.entries(current.pools).map(([name, ids]) => (
            <PoolBox
              key={name}
              name={name}
              members={ids}
              usage={usageOf(name)}
              saved={savedNames.includes(name)}
              accounts={feed.accounts}
              others={Object.keys(current.pools).filter((n) => n !== name)}
              onRename={(to) => rename(name, to)}
              onRemove={() => remove(name)}
              blocked={savedNames.includes(name) ? (feed.faults.find((f) => f.field === `gateway.pools.${name}`)?.line ?? null) : null}
              held={!!feed.hold}
            />
          ))}
        </section>
      )}
      {feed && current && (
        <section aria-labelledby="ac-accounts-h">
          <h2 id="ac-accounts-h">Accounts</h2>
          <table aria-label="Accounts" className="phone-stack">
            <thead>
              <tr>
                <th scope="col">Provider</th>
                <th scope="col">Account</th>
                <th scope="col">Email</th>
                <th scope="col">Status</th>
                <th scope="col">Switch</th>
                <th scope="col">Pool</th>
              </tr>
            </thead>
            <tbody>
              {feed.accounts.map((a) => {
                const label = a.email ?? a.id
                const pool = Object.keys(current.pools).find((n) => current.pools[n].includes(a.id)) ?? NO_POOL
                return (
                  <tr key={`${a.provider}/${a.id}`}>
                    <td data-label="Provider">{a.provider}</td>
                    <th scope="row">{a.id}</th>
                    <td data-label="Email">{a.email ?? <span className="meta">no email</span>}</td>
                    <td data-label="Status">{a.disabled ? "Disabled" : a.usable ? "Enabled" : a.sign_in?.state === "unknown" ? "Enabled, sign-in unknown" : "Enabled, not usable"}</td>
                    <td data-label="Switch">
                      <Switch checked={!a.disabled} aria-disabled={working || undefined} aria-label={`Switch ${label}`} onCheckedChange={(on) => !working && setAskSwitch({ account: a, on })}>
                        <SwitchThumb />
                      </Switch>
                    </td>
                    <td data-label="Pool">
                      {a.provider === "claude" ? (
                        <Select
                          items={accountChoices}
                          value={pool}
                          onValueChange={(v) => {
                            if (v) edit((d) => placeAccount(d, a.id, v === NO_POOL ? null : v, claudeOrder))
                          }}
                        >
                          <SelectLabel className="vh">{`Pool of ${label}`}</SelectLabel>
                          <SelectTrigger>
                            <SelectValue />
                          </SelectTrigger>
                          <SelectContent>
                            {accountChoices.map((c) => (
                              <SelectItem key={c.value} value={c.value}>
                                {c.label}
                              </SelectItem>
                            ))}
                          </SelectContent>
                        </Select>
                      ) : (
                        <span className="meta">Not pooled yet</span>
                      )}
                    </td>
                  </tr>
                )
              })}
            </tbody>
          </table>
        </section>
      )}
      {usage && <UsagePanel usage={usage} asOf={usageAt} />}
      {feed && current && feed.workspaces.length > 0 && (
        <section aria-labelledby="ac-ws-h">
          <h2 id="ac-ws-h">Workspaces</h2>
          <table aria-label="Workspaces" className="phone-stack">
            <thead>
              <tr>
                <th scope="col">Workspace</th>
                <th scope="col">Kind</th>
                <th scope="col">Pool</th>
                <th scope="col">Where it comes from</th>
              </tr>
            </thead>
            <tbody>
              <tr key="core">
                <th scope="row">core</th>
                <td data-label="Kind">
                  <span className="meta">box</span>
                </td>
                <td data-label="Pool">
                  <Select
                    items={coreChoices}
                    value={coreValue}
                    onValueChange={(v) => {
                      if (v) edit((d) => setCorePool(d, v === BOX_DEFAULT || v === AGENTS_DEFAULT ? null : v))
                    }}
                  >
                    <SelectLabel className="vh">Pool for core</SelectLabel>
                    <SelectTrigger>
                      <SelectValue />
                    </SelectTrigger>
                    <SelectContent>
                      {coreChoices.map((c) => (
                        <SelectItem key={c.value} value={c.value}>
                          {c.label}
                        </SelectItem>
                      ))}
                    </SelectContent>
                  </Select>
                </td>
                <td data-label="Where it comes from">{coreFrom}</td>
              </tr>
              {feed.workspaces.map((w) => {
                const mapped = current.workspace_pools[w.name] ?? null
                const from = mapped !== null ? "Set in the workspace map" : current.default_pool !== null ? "Not on the map: falls to the box default" : "No pool"
                return (
                  <tr key={w.name}>
                    <th scope="row">{w.name}</th>
                    <td data-label="Kind">{w.kind ?? <span className="meta">none</span>}</td>
                    <td data-label="Pool">
                      <Select
                        items={workspaceChoices}
                        value={mapped ?? BOX_DEFAULT}
                        onValueChange={(v) => {
                          if (v) edit((d) => mapWorkspace(d, w.name, v === BOX_DEFAULT ? null : v))
                        }}
                      >
                        <SelectLabel className="vh">{`Pool for ${w.name}`}</SelectLabel>
                        <SelectTrigger>
                          <SelectValue />
                        </SelectTrigger>
                        <SelectContent>
                          {workspaceChoices.map((c) => (
                            <SelectItem key={c.value} value={c.value}>
                              {c.label}
                            </SelectItem>
                          ))}
                        </SelectContent>
                      </Select>
                    </td>
                    <td data-label="Where it comes from">{from}</td>
                  </tr>
                )
              })}
            </tbody>
          </table>
        </section>
      )}
      <AlertDialog open={askSwitch !== null} onOpenChange={(open) => { if (!open) setAskSwitch(null) }}>
        <AlertDialogBackdrop />
        <AlertDialogContent>
          <div data-slot="stack">
            <AlertDialogTitle>{question?.title ?? "Switch the account?"}</AlertDialogTitle>
            <AlertDialogDescription>
              {question?.lines.map((l) => (
                <span key={l} className="ac-line">
                  {l}{" "}
                </span>
              ))}
              {question?.warnings.map((w) => (
                <span key={w} className="ac-warn" role="alert">
                  {w}
                </span>
              ))}
            </AlertDialogDescription>
          </div>
          <div data-slot="row">
            <AlertDialogClose>Cancel</AlertDialogClose>
            <AlertDialogClose data-variant="solid" value="confirm" onClick={() => void doSwitch()}>
              {askSwitch?.on ? "Turn on" : "Turn off"}
            </AlertDialogClose>
          </div>
        </AlertDialogContent>
      </AlertDialog>
      <AlertDialog
        open={askApply}
        onOpenChange={(open) => {
          setAskApply(open)
          if (!open) {
            setPlan(null)
            setPlanText(null)
          }
        }}
      >
        <AlertDialogBackdrop />
        <AlertDialogContent>
          <div data-slot="stack" className="ac-ask">
            <AlertDialogTitle>{refusals.length > 0 ? "The pools cannot be applied yet" : asks ? "Apply the pools and accept these?" : "Apply the pools?"}</AlertDialogTitle>
            <AlertDialogDescription>
              Apply makes each pool serve only its workspaces' agents.
              {applyShown.length > 0 ? " Read what it does to work running now:" : applyList && !asks && refusals.length === 0 ? " Nothing running now would lose its model." : ""}
            </AlertDialogDescription>
            {applyList?.window && <p className="ac-window">{applyList.window}</p>}
            {applyShown.length > 0 && (
              <ul aria-label="What Apply would stop serving" className="ac-affected">
                {applyShown.map((line, i) => (
                  <li key={i}>{line}</li>
                ))}
              </ul>
            )}
            {applyNote.map((line, i) => (
              <p key={i}>{line}</p>
            ))}
            {ownClaude.length > 0 && (
              <div role="group" aria-label="Your own Claude Code" tabIndex={0} className="ac-own">
                {ownClaude.map((entry, i) => (
                  <div key={i}>
                    <p>{entry.text}</p>
                    {entry.block && <pre>{entry.block}</pre>}
                  </div>
                ))}
              </div>
            )}
            {refusals.length > 0 && (
              <div role="alert" className="ac-warn">
                <p>Apply is refused until this is mended:</p>
                <ul>
                  {refusals.map((entry, i) => (
                    <li key={i}>{entry.text}</li>
                  ))}
                </ul>
              </div>
            )}
            {planText && (
              <p role="alert" className="ac-warn">
                {planText}
              </p>
            )}
          </div>
          <div data-slot="row" className="ac-ask-end">
            <AlertDialogClose>{refusals.length > 0 || !applyList ? "Close" : "Cancel"}</AlertDialogClose>
            {/* never offered without the list: he would press it without having been shown what it stops */}
            {applyList && refusals.length === 0 && (
              <AlertDialogClose data-variant="solid" value="confirm" onClick={() => void apply(asks ? (plan?.confirm ?? null) : null)}>
                {asks ? "Apply and accept these" : "Apply pools"}
              </AlertDialogClose>
            )}
          </div>
        </AlertDialogContent>
      </AlertDialog>
    </div>
  )
}
