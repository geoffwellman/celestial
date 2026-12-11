import { AlertDialog, AlertDialogBackdrop, AlertDialogClose, AlertDialogContent, AlertDialogDescription, AlertDialogTitle } from "@ui-sdk/react/alert-dialog"
import { Button } from "@ui-sdk/react/button"
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { useState } from "react"
import {
  NO_MOVES,
  applyPools,
  draftOf,
  isDirty,
  saveDraft,
  useAccounts,
  type GatewayAccount,
  type Moves,
  type PoolUsage,
  type Window,
  type WriteResult,
} from "../accounts"

const clock = (iso: string) => new Date(iso).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" })
const windowWords = (w: Window) => `${w.name ?? "window"}${w.scope ? ` ${w.scope}` : ""} ${w.used_pct === null ? "no number" : `${Math.round(w.used_pct)}%`}`

// The pool's state in cel's words (cel quota's POOL section): free, full until a
// reset, full with nothing usable, or unknown; no usage read says so.
function stateWords(u: PoolUsage | undefined): string {
  if (!u) return "State unknown"
  if (u.state === "free") return "Has room"
  if (u.state === "full") {
    if (u.usable === 0) return "Full: no usable account"
    return u.resets_at ? `Full until ${clock(u.resets_at)}` : "Full, no reset known"
  }
  return "Unknown: the gateway did not say whether it has room"
}

const FROM = { map: "Set in the workspace map", "box default": "From the box default", none: "No pool" } as const

// One pool's usage facts, each in cel's words, and each member's own windows.
function PoolBox({ name, members, usage, accounts }: { name: string; members: string[]; usage: PoolUsage | undefined; accounts: GatewayAccount[] }) {
  const facts: string[] = []
  if (usage) {
    facts.push(`${usage.usable ?? "?"} of ${usage.total ?? "?"} usable`)
    if (usage.tightest) facts.push(`tightest ${windowWords(usage.tightest)} (${usage.tightest.account ?? "?"})`)
    for (const c of usage.cooling) facts.push(c.until ? `cooling ${c.account} until ${clock(c.until)}` : `cooling ${c.account}`)
    if (usage.cooling_unknown.length) facts.push(`cooling unknown for ${usage.cooling_unknown.join(", ")}`)
    for (const o of usage.out) facts.push(`out: ${o.account} (${o.why})`)
    for (const u of usage.unusable) facts.push(`unusable: ${u.account} (${u.why})`)
    if (usage.overflow) facts.push(`overflow -> ${usage.overflow}`)
  }
  return (
    <section aria-label={`Pool ${name}`} className="ac-pool">
      <h3>{name}</h3>
      <p className="ac-state">{stateWords(usage)}</p>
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
            if (m?.cooling === true) parts.push(m.cooling_until ? `cooling until ${clock(m.cooling_until)}` : "cooling")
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
    </section>
  )
}

// cel's reason for a write that did not happen: its refusal, its faults, or the
// dashboard's own words when no answer came.
function reasonOf(r: WriteResult): string {
  if (!r.answer) return r.ok ? "cel did not write it" : r.text
  const a = r.answer
  return a.refused ?? (a.faults.map((f) => f.line).join("; ") || "cel did not write it")
}

export function Accounts() {
  const { data: feed, error, refresh } = useAccounts()
  const [moves, setMoves] = useState<Moves>(NO_MOVES)
  const [askApply, setAskApply] = useState(false)
  const [busy, setBusy] = useState(false)
  const [said, setSaid] = useState<string[]>([])

  const dirty = feed ? isDirty(feed, moves) : false
  const canApply = !!feed && feed.set === true && !dirty && feed.applied === false && feed.ok === true && !busy

  const save = async () => {
    if (!feed || busy || !dirty) return
    setBusy(true)
    const r = await saveDraft(draftOf(feed, moves))
    setBusy(false)
    if (r.ok && r.answer.saved) {
      setMoves(NO_MOVES)
      setSaid(["Saved.", ...r.answer.changed])
      refresh()
      return
    }
    setSaid([`Not saved: ${reasonOf(r)}`])
  }

  const apply = async () => {
    if (busy) return
    setBusy(true)
    const r = await applyPools()
    setBusy(false)
    if (r.ok && r.answer.applied) {
      setSaid(["Applied.", ...r.answer.changed])
      refresh()
      return
    }
    setSaid([`Not applied: ${reasonOf(r)}`])
  }

  const usageOf = (name: string) => feed?.usage?.pools.find((u) => u.name === name)
  const poolChoices = feed ? feed.pools.map((p) => ({ value: p.name, label: p.name })) : []
  const accountChoices = [{ value: "none", label: "No pool" }, ...poolChoices]
  const workspaceChoices = [{ value: "default", label: `Box default (${feed?.default_pool ?? "no pool"})` }, ...poolChoices]

  const lines: string[] = []
  if (error) lines.push(`The dashboard server did not answer (${error}).`)
  if (!feed && !error) lines.push("Reading the gateway's accounts.")
  if (feed && feed.loading.includes("gateway")) lines.push("Reading the gateway's accounts.")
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
        <p>
          The Claude and ChatGPT accounts on this box, the pools they are grouped into, and which pool each workspace's agents bill.
          {feed && ` Updated ${clock(feed.at)}.`}
        </p>
      </header>
      <div role="status" className="notice">
        {lines.map((l) => (
          <p key={l}>{l}</p>
        ))}
        {said.map((l) => (
          <p key={l}>{l}</p>
        ))}
      </div>
      {feed && feed.set === false && (
        <section aria-label="No pools are set" className="ac-empty">
          <h2>No pools are set</h2>
          <p>
            A pool is a group of accounts that only its workspaces' agents may use, so personal and work usage never mix. Every agent on this box shares every
            account today. Name the pools in the box config (cel gateway pools --check shows the form), then come back here to move accounts and map workspaces.
          </p>
        </section>
      )}
      {feed && feed.set === true && (
        <section aria-labelledby="ac-state-h" className="ac-state-box">
          <h2 id="ac-state-h" className="vh">
            Pool state
          </h2>
          <p>
            {feed.applied
              ? "Applied: the gateway serves each pool only to its workspaces' agents."
              : "Saved, not applied yet: every agent still uses every account. Apply to start."}
          </p>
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
        </section>
      )}
      {feed && feed.set === true && (
        <div className="ac-actions">
          <Button className="primary" focusableWhenDisabled aria-disabled={!dirty || busy} data-agent-confirm="Saves the gateway pools to the box config" onClick={() => void save()}>
            Save
          </Button>
          <Button focusableWhenDisabled aria-disabled={!canApply} data-agent-confirm="Applies the saved gateway pools to the gateway" onClick={() => canApply && setAskApply(true)}>
            Apply
          </Button>
          {dirty ? <span className="meta">Save first, then Apply.</span> : <span className="meta">Nothing to save: the draft is the saved pools.</span>}
          {feed.applied && <span className="meta">Already applied.</span>}
        </div>
      )}
      {feed && feed.set === true && (
        <section aria-labelledby="ac-pools-h">
          <h2 id="ac-pools-h">Pools</h2>
          <p className="meta">As saved. A move on the accounts or workspaces below takes effect here once it is saved.</p>
          {feed.pools.length === 0 && <p className="meta">No pool has an account yet.</p>}
          {feed.pools.map((p) => (
            <PoolBox
              key={p.name}
              name={p.name}
              members={feed.accounts.filter((a) => a.pool === p.name).map((a) => a.id)}
              usage={usageOf(p.name)}
              accounts={feed.accounts}
            />
          ))}
        </section>
      )}
      {feed && (
        <section aria-labelledby="ac-accounts-h">
          <h2 id="ac-accounts-h">Accounts</h2>
          <table aria-label="Accounts">
            <thead>
              <tr>
                <th scope="col">Provider</th>
                <th scope="col">Account</th>
                <th scope="col">Email</th>
                <th scope="col">Status</th>
                <th scope="col">Pool</th>
              </tr>
            </thead>
            <tbody>
              {feed.accounts.map((a) => {
                const label = a.email ?? a.id
                const current = a.id in moves.accounts ? moves.accounts[a.id] : a.pool
                return (
                  <tr key={`${a.provider}/${a.id}`}>
                    <td>{a.provider}</td>
                    <th scope="row">{a.id}</th>
                    <td>{a.email ?? <span className="meta">no email</span>}</td>
                    <td>{a.disabled ? "Disabled" : a.usable ? "Enabled" : "Enabled, not usable"}</td>
                    <td>
                      {a.provider === "claude" ? (
                        <Select
                          items={accountChoices}
                          value={current ?? "none"}
                          onValueChange={(v) => {
                            if (v) setMoves((m) => ({ ...m, accounts: { ...m.accounts, [a.id]: v === "none" ? null : v } }))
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
      {feed && feed.set === true && (
        <section aria-labelledby="ac-ws-h">
          <h2 id="ac-ws-h">Workspaces</h2>
          <table aria-label="Workspaces">
            <thead>
              <tr>
                <th scope="col">Workspace</th>
                <th scope="col">Kind</th>
                <th scope="col">Pool</th>
                <th scope="col">Where it comes from</th>
              </tr>
            </thead>
            <tbody>
              {feed.workspaces.map((w) => {
                const current = w.name in moves.workspaces ? moves.workspaces[w.name] : w.mapped
                return (
                  <tr key={w.name}>
                    <th scope="row">{w.name}</th>
                    <td>{w.kind ?? <span className="meta">none</span>}</td>
                    <td>
                      <Select
                        items={workspaceChoices}
                        value={current ?? "default"}
                        onValueChange={(v) => {
                          if (v) setMoves((m) => ({ ...m, workspaces: { ...m.workspaces, [w.name]: v === "default" ? null : v } }))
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
                    <td>{w.from ? FROM[w.from] : "Not known"}</td>
                  </tr>
                )
              })}
            </tbody>
          </table>
        </section>
      )}
      <AlertDialog open={askApply} onOpenChange={setAskApply}>
        <AlertDialogBackdrop />
        <AlertDialogContent>
          <div data-slot="stack">
            <AlertDialogTitle>Apply the pools?</AlertDialogTitle>
            <AlertDialogDescription>
              Apply makes each pool serve only its workspaces' agents. Agents running now keep working until they restart onto their pool.
            </AlertDialogDescription>
          </div>
          <div data-slot="row">
            <AlertDialogClose>Cancel</AlertDialogClose>
            <AlertDialogClose data-variant="solid" value="confirm" onClick={() => void apply()}>
              Apply pools
            </AlertDialogClose>
          </div>
        </AlertDialogContent>
      </AlertDialog>
    </div>
  )
}
