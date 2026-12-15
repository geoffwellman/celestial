import { Button } from "@ui-sdk/react/button"
import { Field, FieldDescription, FieldLabel } from "@ui-sdk/react/field"
import { Listbox, ListboxItem } from "@ui-sdk/react/listbox"
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { Tabs, TabsList, TabsPanel, TabsTab } from "@ui-sdk/react/tabs"
import { Textarea } from "@ui-sdk/react/textarea"
import { useEffect, useId, useRef, useState, type ReactNode } from "react"
import { useListKeys } from "../listDetail"
import { clock, plural } from "../format"
import { Link, hrefFor, navigate, useLocation } from "../router"
import {
  isFile,
  lineOf,
  parsePipelineKey,
  pipelineKey,
  placeOf,
  productsOf,
  sendDraft,
  startRun,
  usePipelineFile,
  usePipelines,
  whereOf,
  type Checked,
  type Pipeline,
  type PipelineFile,
  type PipelineJob,
  type PipelineStep,
  type Problem,
} from "../pipelines"
import { SHARED, runKey, sharedOwner, useShared, type RunsProduct, type SharedAgent } from "../runs"
import { PipelineCanvas } from "./PipelineCanvas"

const usd = (n: number | null | undefined) => (n == null ? "-" : `$${n.toFixed(2)}`)

// 3 h, 90 min, 1 h 30 min
function span(secs: number) {
  const h = Math.floor(secs / 3600)
  const m = Math.round((secs % 3600) / 60)
  return h ? (m ? `${h} h ${m} min` : `${h} h`) : `${m} min`
}

// Who does the step: its agent, its command or its decision.
function ownerOf(s: PipelineStep, product: string, shared: SharedAgent[]) {
  if (s.kind === "script") return s.run ?? "a command"
  if (s.kind === "decision") return s.decision?.call === "checkpoint" ? `checkpoint rules ${s.decision.rules} · ${s.decision.mode}` : "your decision card"
  if (s.lifespan === "long-lived") {
    if (s.owner === "product-agent") return `${product} product agent`
    if (s.owner?.startsWith(SHARED)) return sharedOwner(s.owner, shared)
    return `${s.owner}, a recurring job`
  }
  return "one-time agent"
}

function Life({ s }: { s: PipelineStep }) {
  if (s.kind !== "agent") return <span className="lifespan" data-rules="">{s.kind === "script" ? "command" : "rules"}</span>
  return (
    <span className="lifespan" data-long={s.lifespan === "long-lived" || undefined}>
      {s.lifespan === "long-lived" ? "long-lived" : "short-lived"}
    </span>
  )
}

const TRIGGER = (t: string) =>
  t === "pr_head" ? "each new head of each open PR" : t === "issue_opened" ? "each new issue" : t.startsWith("cron ") ? `on a schedule (${t})` : t

function Fields({ list, label, none }: { list: { name: string; type: string }[]; label: string; none: string }) {
  if (!list.length) return <p className="meta">{none}</p>
  return (
    <ul className="pipe-fields" aria-label={label}>
      {list.map((f) => (
        <li key={f.name}>
          <code>{f.name}</code> <span className="meta">{f.type}</span>
        </li>
      ))}
    </ul>
  )
}

function StepDetails({ s, product, shared }: { s: PipelineStep; product: string; shared: SharedAgent[] }) {
  return (
    <section className="pipe-step" aria-labelledby="pipe-step-h">
      <header>
        <h2 id="pipe-step-h">{s.name ?? s.id}</h2>
        <span className="badge">{s.kind}</span>
      </header>
      {s.about && <p className="meta">{s.about}</p>}
      <dl className="kv">
        <dt>Lifespan</dt>
        <dd>{s.lifespan ?? (s.kind === "script" ? "a command, run for the step" : "a decision, made in the steward")}</dd>
        <dt>Runs on</dt>
        <dd>{placeOf(s)}</dd>
        <dt>Owner</dt>
        <dd>{ownerOf(s, product, shared)}</dd>
        {s.profile && (
          <>
            <dt>Profile</dt>
            <dd>{s.profile}</dd>
          </>
        )}
        <dt>Budget for this step</dt>
        <dd>{s.budget_usd != null ? usd(s.budget_usd) : "none of its own: the run's"}</dd>
        <dt>Rounds</dt>
        <dd>{s.max_rounds ? `at most ${s.max_rounds}` : "no limit of its own"}</dd>
        {s.timeout_secs != null && (
          <>
            <dt>Timeout</dt>
            <dd>{span(s.timeout_secs)} a round</dd>
          </>
        )}
        {s.when_paths.length > 0 && (
          <>
            <dt>Only when</dt>
            <dd>the change touches {s.when_paths.join(", ")}</dd>
          </>
        )}
      </dl>
      <h3>Handover in</h3>
      <Fields list={s.takes} label={`${s.id} takes`} none="It takes no fields." />
      <h3>Must return</h3>
      <Fields list={s.returns} label={`${s.id} returns`} none="It returns no fields." />
      <h3>Its rules</h3>
      <ul className="rules">
        {s.next.map((r, i) => (
          <li key={`${i}/${r.if}`} data-back={r.back_edge || undefined}>
            next[{i}]: if {r.if}, to {r.to}
            {r.limit != null && `, at most ${r.limit} times`}
            {r.back_edge && " - goes back"}
          </li>
        ))}
        <li className="meta">
          When no rule matches, on to the next step; when it fails or hands over what does not fit,{" "}
          {s.unmatched === "ask" ? "it asks you on a decision card" : "it parks and hands to the product agent"}.
        </li>
      </ul>
    </section>
  )
}

function Limits({ p }: { p: Pipeline }) {
  const back = p.steps.flatMap((s) => s.next.filter((r) => r.back_edge).map((r) => `${s.id} → ${r.to}`))
  return (
    <section className="pipe-limits" aria-labelledby="pipe-limits-h">
      <h2 id="pipe-limits-h">Run-wide limits</h2>
      <dl>
        <div>
          <dt>Budget per run</dt>
          <dd>{usd(p.limits.budget_usd)}</dd>
          <dd className="meta">Parks the run as a decision card when reached</dd>
        </div>
        <div>
          <dt>Active time</dt>
          <dd>{span(p.limits.active_time_secs)}</dd>
          <dd className="meta">The time its steps spend running</dd>
        </div>
        <div>
          <dt>Back-edges</dt>
          <dd>{p.limits.back_edges != null ? plural(p.limits.back_edges, "round") : "none run-wide: each has its own limit"}</dd>
          <dd className="meta">{back.length ? back.join(", ") : "no step goes back"}</dd>
        </div>
      </dl>
    </section>
  )
}

function Steps({ p, label }: { p: Pipeline; label: string }) {
  const [selected, setSelected] = useState<string | null>(p.steps[0]?.id ?? null)
  const s = p.steps.find((x) => x.id === selected) ?? p.steps[0]
  const grid = useRef<HTMLDivElement>(null)
  useListKeys({ root: grid, values: p.steps.map((x) => x.id), value: s?.id ?? null, select: setSelected })
  const shared = useShared(p.steps.some((x) => x.owner?.startsWith(SHARED))).data?.agents ?? []
  return (
    <div className="pipe-grid" ref={grid}>
      <div className="pipe-left">
        <Listbox aria-label={label} className="pipe-steps" value={s?.id ?? null} onValueChange={(v) => v && setSelected(v)}>
          {p.steps.map((x, i) => (
            <ListboxItem key={x.id} value={x.id} label={x.name ?? x.id} className="pipe-step-row">
              <span className="n">
                {i + 1}. {x.name ?? x.id}
              </span>
              <span className="badge">{x.kind}</span>
              <Life s={x} />
              <span className="o">
                {ownerOf(x, p.product, shared)} · {x.kind === "decision" ? "host" : x.lifespan === "long-lived" ? "where its agent lives" : whereOf(x.runs_on)}
              </span>
              {x.max_rounds ? <span className="m">max {plural(x.max_rounds, "round")}</span> : null}
            </ListboxItem>
          ))}
        </Listbox>
        <p className="meta">Kinds: agent for judgment, script for certainty, decision for control. Steps are added and changed in the Canvas or the YAML.</p>
        <Limits p={p} />
      </div>
      {s && <StepDetails s={s} product={p.product} shared={shared} />}
    </div>
  )
}

function Jobs({ jobs }: { jobs: PipelineJob[] }) {
  if (!jobs.length) return <p className="empty">No recurring jobs: every step's agent is the product agent's or made for the step.</p>
  return (
    <table aria-label="Recurring jobs">
      <thead>
        <tr>
          <th scope="col">Job</th>
          <th scope="col">Runs on</th>
          <th scope="col">Where</th>
          <th scope="col">Profile</th>
          <th scope="col" className="num">
            Budget a job
          </th>
        </tr>
      </thead>
      <tbody>
        {jobs.map((j) => (
          <tr key={j.id}>
            <th scope="row">
              {j.id}
              {j.about && <div className="meta">{j.about}</div>}
            </th>
            <td>{TRIGGER(j.trigger)}</td>
            <td>{whereOf(j.runs_on)}</td>
            <td>{j.profile ?? "its role's, from workspace.yaml"}</td>
            <td className="num">{usd(j.budget_usd)}</td>
          </tr>
        ))}
      </tbody>
    </table>
  )
}

// cel's problems with the draft; `onCanvas` more are shown on the canvas, on
// the step or the rule each names.
function Problems({ list, file, onCanvas = 0 }: { list: Problem[]; file: string; onCanvas?: number }) {
  const h = useId()
  return (
    <section className="pipe-problems" aria-labelledby={h}>
      <h3 id={h}>
        cel pipeline validate: {file.split("/").pop()} is not valid - {plural(list.length + onCanvas, "problem")}
        {onCanvas > 0 && (list.length ? `, ${onCanvas} of them on the canvas` : ", each on the canvas")}
      </h3>
      {list.length > 0 && (
        <ul>
          {list.map((p) => (
            <li key={`${p.field}/${p.reason}`}>
              {lineOf(p) != null && <span className="badge">line {lineOf(p)}</span>} {p.field}: {p.reason}
            </li>
          ))}
        </ul>
      )}
    </section>
  )
}

// The owner's ask made a run, beside a pipeline whose saved start names
// owner: the server runs `cel pipeline run start`, which refuses an agent.
// The steward's next pass starts the run's first step.
function StartRun({ row, p, ws }: { row: RunsProduct; p: Pipeline; ws: string }) {
  const h = useId()
  const [text, setText] = useState("")
  const [busy, setBusy] = useState(false)
  const [said, setSaid] = useState<ReactNode>(null)
  const first = p.steps[0]
  return (
    <section className="pipe-start" aria-labelledby={h}>
      <h2 id={h}>Start a run</h2>
      <form
        onSubmit={async (event) => {
          event.preventDefault()
          const words = text.trim()
          if (!words || busy) return
          setBusy(true)
          const r = await startRun(row.ws, row.name, words)
          setBusy(false)
          if (r.ok) {
            setText("")
            setSaid(
              <>
                Started run <Link href={hrefFor("/runs", ws, { run: runKey({ ws: r.run.ws, product: r.run.product, id: r.run.id }) })}>{r.run.id}</Link>
                {r.run.at ? ` at ${r.run.at}` : ""}: the steward's next pass starts it.
              </>
            )
          } else setSaid(`Not started: ${r.text}`)
        }}
      >
        <Field>
          <FieldLabel>Your ask of {row.name}'s pipeline</FieldLabel>
          <Textarea value={text} rows={2} onValueChange={setText} placeholder="What the run is to do, in your words" />
          <FieldDescription>
            The run starts at {first ? (first.name ?? first.id) : "the first step"} on the steward's next pass, held to the saved pipeline's budget, active time and
            risk checkpoint like any run.
          </FieldDescription>
        </Field>
        <Button type="submit" disabled={busy || !text.trim()} data-agent-confirm={`Starts a run of ${row.name}'s pipeline from your ask`}>
          Start run
        </Button>
      </form>
      <p role="status" className="meta">
        {said}
      </p>
    </section>
  )
}

const CHECK_MS = 600

// One product's pipeline: the file as cel reads it, a draft beside it, and
// cel's word on the draft. The draft is checked as it is edited; Save sends
// it to `cel pipeline save`, which checks it again and refuses an agent.
// Start run is there while the saved file's start names owner.
function Editor({ row, f, ws }: { row: RunsProduct; f: PipelineFile; ws: string }) {
  const [draft, setDraft] = useState<string | null>(null)
  const [checked, setChecked] = useState<{ text: string; c: Checked } | null>(null)
  const [justSaved, setJustSaved] = useState<{ text: string; c: Checked } | null>(null)
  const [said, setSaid] = useState("")
  const [view, setView] = useState<string | null>("steps")
  const [busy, setBusy] = useState(false)
  const base = useRef<string | null>(null)
  const gutter = useRef<HTMLPreElement>(null)
  const saved = justSaved && justSaved.text !== f.text ? justSaved : null
  const savedText = saved ? saved.text : f.text
  const text = draft ?? savedText ?? ""
  const now = checked && checked.text === text ? checked.c : null

  const validate = async () => {
    const t = text
    setSaid("Checking the draft...")
    const r = await sendDraft("check", row.ws, row.name, t)
    const c = r.checked
    if (c) setChecked({ text: t, c })
    if (c) setSaid(c.valid ? `Valid: ${plural(c.pipeline?.steps.length ?? 0, "step")}, the same check save makes.` : `Not valid: ${plural(c.problems.length, "problem")}, shown in YAML.`)
    else if (!r.ok) setSaid(`Not checked: ${r.text}`)
  }

  useEffect(() => {
    if (draft === null) return
    const t = setTimeout(() => {
      void sendDraft("check", row.ws, row.name, draft).then((r) => {
        if (r.checked) setChecked({ text: draft, c: r.checked })
      })
    }, CHECK_MS)
    return () => clearTimeout(t)
  }, [draft, row.ws, row.name])

  const dirty = draft !== null && draft !== savedText
  const canSave = dirty && !!now?.valid && !busy
  const why = !dirty ? "Nothing to save: the editor holds the saved file." : !now ? "Checking the draft." : !now.valid ? "Save waits until the draft is valid." : ""

  const save = async () => {
    if (!canSave || draft === null) return
    setBusy(true)
    const r = await sendDraft("save", row.ws, row.name, draft)
    setBusy(false)
    if (r.ok && r.checked.saved) {
      setJustSaved({ text: draft, c: r.checked })
      setDraft(null)
      base.current = null
      setSaid(`Saved ${r.checked.file}.`)
    } else if (!r.ok && r.checked) {
      setChecked({ text: draft, c: r.checked })
      setSaid(`Not saved: ${plural(r.checked.problems.length, "problem")}, shown in YAML.`)
    } else setSaid(`Not saved: ${r.ok ? "cel did not write it" : r.text}`)
  }

  const start = (t: string) => {
    base.current = f.text
    setDraft(t)
  }
  const edit = (t: string) => (draft === null ? start(t) : setDraft(t))

  // what the steps show: a valid draft, else the saved file, else (no file) the example
  const pipeline: Pipeline | null = (draft !== null && now?.valid ? now.pipeline : null) ?? saved?.c.pipeline ?? f.pipeline ?? (f.text === null ? (f.example?.pipeline ?? null) : null)
  const source =
    draft !== null && now?.valid ? "your draft, not saved yet" : saved || f.pipeline ? "the saved file" : f.text === null && f.example ? "Celestial's own pipeline, the documented example" : null
  const problems = now ? now.problems : draft === null && !saved ? f.problems : []
  const bad = new Set(problems.map(lineOf).filter((n): n is number => n != null))
  const lines = text.split("\n").length
  const exampleText = f.example ? f.example.text.replace(/^pipeline: celestial$/m, `pipeline: ${row.name}`) : null
  // the canvas draws the draft, else the saved file, else (no file) the example; cel's read of it when it has one
  const drawn = draft === null && f.text === null ? (exampleText ?? "") : text
  const read = draft !== null ? (now?.pipeline ?? null) : (saved?.c.pipeline ?? f.pipeline ?? (f.text === null ? (f.example?.pipeline ?? null) : null))
  // the saved file as cel read it: Start run is there while its start names owner
  const owners = saved?.c.pipeline ?? f.pipeline

  return (
    <>
      <div className="pipe-actions">
        <Button onClick={() => void validate()}>Validate</Button>
        <Button
          className="primary"
          disabled={!canSave}
          focusableWhenDisabled
          aria-describedby={why ? "pipe-save-why" : undefined}
          data-agent-confirm={`Saves ${row.name}'s pipeline file, ${f.file}`}
          onClick={() => void save()}
        >
          Save
        </Button>
        {why && (
          <span id="pipe-save-why" className="meta">
            {why}
          </span>
        )}
      </div>
      <div role="status" className="notice">
        {said && <p>{said}</p>}
        {draft !== null && base.current !== f.text && <p>The saved file changed since you started editing: Save would replace it.</p>}
      </div>
      {owners?.start.includes("owner") && <StartRun row={row} p={owners} ws={ws} />}
      {f.text === null && draft === null && (
        <section className="pipe-empty" aria-labelledby="pipe-empty-h">
          <h2 id="pipe-empty-h">{row.name} has no pipeline file yet</h2>
          <p>
            Without one, {row.name}'s changes go on as before: no run moves through steps. Shown below is Celestial's own pipeline, the example in
            docs/pipelines.md. To start one: open YAML or Canvas and press Start from the example (it is named {row.name}), change what you need, and Save.
            Or write <code>{f.file}</code> yourself and check it with <code>cel pipeline validate {row.name}</code>.
          </p>
        </section>
      )}
      <Tabs value={view} onValueChange={setView}>
        <TabsList aria-label="Pipeline views" className="pipe-tabs">
          <TabsTab value="steps">Steps</TabsTab>
          <TabsTab value="jobs">Recurring jobs</TabsTab>
          <TabsTab value="yaml">YAML</TabsTab>
          <TabsTab value="canvas">Canvas</TabsTab>
        </TabsList>
        <TabsPanel value="steps">
          {pipeline ? (
            <>
              <p className="meta">Showing {source}.</p>
              <Steps key={source} p={pipeline} label={`Steps of ${row.name}'s pipeline`} />
            </>
          ) : (
            <p className="empty">
              {row.name}'s pipeline file does not validate, so its steps cannot be shown: its problems are in YAML, in validate's words.
            </p>
          )}
        </TabsPanel>
        <TabsPanel value="jobs">{pipeline ? <Jobs jobs={pipeline.recurring} /> : <p className="empty">The file does not validate yet.</p>}</TabsPanel>
        <TabsPanel value="yaml" className="pipe-yaml">
          {f.text === null && draft === null && exampleText && (
            <Button onClick={() => start(exampleText)}>Start from the example</Button>
          )}
          <Field invalid={problems.length > 0}>
            <FieldLabel>{row.name}'s pipeline file (YAML)</FieldLabel>
            <div className="pipe-code">
              <pre className="pipe-gutter" ref={gutter} aria-hidden="true">
                {Array.from({ length: lines }, (_, i) => (
                  <span key={i} data-bad={bad.has(i + 1) || undefined}>
                    {i + 1}
                    {"\n"}
                  </span>
                ))}
              </pre>
              <Textarea
                value={text}
                spellCheck={false}
                rows={Math.min(40, Math.max(16, lines + 1))}
                onValueChange={edit}
                onScroll={(e) => {
                  if (gutter.current) gutter.current.scrollTop = e.currentTarget.scrollTop
                }}
              />
            </div>
            <FieldDescription>
              {f.file}
              {f.text !== null && ` · read ${clock(f.read_at)}`} · checked by cel as you type, with the same words as cel pipeline validate.
            </FieldDescription>
          </Field>
          {problems.length > 0 && <Problems list={problems} file={f.file} />}
          {now?.valid && dirty && <p className="meta">Valid. Save writes it to {f.file}.</p>}
        </TabsPanel>
        <TabsPanel value="canvas" className="pipe-canvas">
          {f.text === null && draft === null && exampleText && (
            <Button onClick={() => start(exampleText)}>Start from the example</Button>
          )}
          <PipelineCanvas
            draft={drawn}
            read={read}
            problems={draft === null && f.text === null ? [] : problems}
            product={row.name}
            onEdit={(t, words) => {
              edit(t)
              setSaid(words)
            }}
            rest={(list, onCanvas) => <Problems list={list} file={f.file} onCanvas={onCanvas} />}
          />
        </TabsPanel>
      </Tabs>
    </>
  )
}

export function Pipelines({ ws }: { ws: string }) {
  const { query } = useLocation()
  const feed = usePipelines(ws)
  const products = productsOf(feed.data)
  const want = parsePipelineKey(query.get("pipeline"))
  const row = (want && products.find((p) => p.ws === want.ws && p.name === want.name)) ?? products.find((p) => p.pipeline !== "none") ?? products[0] ?? null
  const file = usePipelineFile(row?.ws ?? null, row?.name ?? null)
  const f = isFile(file.data) ? file.data : null
  const items = products.map((p) => ({ value: pipelineKey(p), label: ws === "all" ? `${p.name} (${p.ws})` : p.name }))

  const lines: string[] = []
  if (feed.error) lines.push(`The dashboard server did not answer (${feed.error}). Trying again.`)
  for (const u of feed.data?.unavailable ?? []) lines.push(`Couldn't read ${u.replace(/^pipelines:/, "")}'s pipeline files, so its products are unknown.`)
  if (file.error) lines.push(`${row?.name}'s pipeline file could not be read (${file.error}).`)

  return (
    <div className="screen pipelines">
      <header className="screen-head pipe-head">
        <div>
          <h1 tabIndex={-1}>{row ? `${row.name} pipeline` : "Pipelines"}</h1>
          <p>Steps run in order. Fixed rules move work between steps; the product agent handles only what no rule covers.</p>
        </div>
        {items.length > 0 && (
          <Select
            items={items}
            value={row ? pipelineKey(row) : null}
            onValueChange={(v) => {
              if (v) navigate(hrefFor("/pipelines", ws, { pipeline: v }))
            }}
          >
            <SelectLabel className="vh">Product</SelectLabel>
            <SelectTrigger>
              <SelectValue />
            </SelectTrigger>
            <SelectContent>
              {items.map((i) => (
                <SelectItem key={i.value} value={i.value}>
                  {i.label}
                </SelectItem>
              ))}
            </SelectContent>
          </Select>
        )}
      </header>
      {lines.length > 0 && (
        <div role="status" className="notice">
          {lines.map((l) => (
            <p key={l}>{l}</p>
          ))}
        </div>
      )}
      {!feed.data && !feed.error && <p className="empty">Reading pipelines.</p>}
      {feed.data && !products.length && !feed.data.loading.length && <p className="empty">No product here: a pipeline is a product's.</p>}
      {row && !f && !file.error && <p className="empty">Reading {row.name}'s pipeline file.</p>}
      {row && f && <Editor key={pipelineKey(row)} row={row} f={f} ws={ws} />}
    </div>
  )
}
