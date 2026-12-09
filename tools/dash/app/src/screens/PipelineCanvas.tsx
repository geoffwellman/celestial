"use client"

import { Button } from "@ui-sdk/react/button"
import { Dialog, DialogBackdrop, DialogClose, DialogContent, DialogDescription, DialogTitle } from "@ui-sdk/react/dialog"
import { Field, FieldDescription, FieldLabel } from "@ui-sdk/react/field"
import { Input } from "@ui-sdk/react/input"
import { NumberInput, NumberInputControl, NumberInputGroup } from "@ui-sdk/react/number-input"
import { createParts } from "@ui-sdk/react/primitive"
import { Select, SelectContent, SelectItem, SelectLabel, SelectTrigger, SelectValue } from "@ui-sdk/react/select"
import { Toolbar, ToolbarButton } from "@ui-sdk/react/toolbar"
import { useId, useRef, useState, type FormEvent, type ReactNode } from "react"
import { pipelineCanvas } from "../canvas"
import { plural } from "../format"
import {
  ENDS,
  aboutEnd,
  addRule,
  addStep,
  draw,
  placeProblems,
  removeRule,
  removeStep,
  setRule,
  setUnmatched,
  unreadable,
  wordsFor,
  type DrawnEdge,
  type DrawnStep,
  type Drawing,
  type End,
  type NewStep,
} from "../pipelineDraft"
import type { Pipeline, Problem } from "../pipelines"

const { Root: CanvasRoot, Item: CanvasItem } = createParts(pipelineCanvas, { root: "div", item: "button" })

const NODE_W = 240
const NODE_H = 76
const CHIP_W = 240
const CHIP_H = 26
const CHIP_H2 = 42
const DOWN_W = 96
const GAP = 8
const ROW_GAP = 56
const LANE = 14
const END_W = 120
const END_H = 76
const TOP = 24

interface Box {
  x: number
  y: number
  w: number
  h: number
}

// Steps top to bottom in file order, the end nodes in a column on the right.
// A step's moves sit beside it: to another step on its left (the arc runs
// round the left edge into the target's top), to an end on its right; the
// "otherwise" to the next step on the line between them.
interface Layout {
  box: Map<string, Box>
  left: DrawnEdge[]
  side: (e: DrawnEdge) => "left" | "right" | "down"
  width: number
  height: number
}

function layout(d: Drawing): Layout {
  const toStep = (e: DrawnEdge) => e.to.startsWith("steps")
  const left = d.edges.filter((e) => e.kind === "rule" && toStep(e))
  const side = (e: DrawnEdge) => (e.kind === "rule" ? (toStep(e) ? "left" : "right") : e.kind === "otherwise" && toStep(e) ? "down" : "right")
  const chipH = (e: DrawnEdge) => (e.limit != null || e.back ? CHIP_H2 : CHIP_H)
  const stack = (list: DrawnEdge[]) => list.reduce((h, e) => h + chipH(e), 0) + GAP * Math.max(0, list.length - 1)
  const leftX = left.length ? 16 + left.length * LANE : 0
  const nodeX = left.length ? leftX + CHIP_W + 16 : 16
  const rightX = nodeX + NODE_W + 16
  const endX = rightX + CHIP_W + 48
  const box = new Map<string, Box>()
  let y = TOP
  for (const s of d.steps) {
    const mine = d.edges.filter((e) => e.from === s.key)
    const l = mine.filter((e) => side(e) === "left")
    const r = mine.filter((e) => side(e) === "right")
    const h = Math.max(NODE_H, stack(l), stack(r))
    box.set(s.key, { x: nodeX, y, w: NODE_W, h: NODE_H })
    for (const [list, x] of [
      [l, leftX],
      [r, rightX],
    ] as const) {
      let cy = y
      for (const e of list) {
        box.set(e.key, { x, y: cy, w: CHIP_W, h: chipH(e) })
        cy += chipH(e) + GAP
      }
    }
    const down = mine.find((e) => side(e) === "down")
    if (down) box.set(down.key, { x: nodeX + (NODE_W - DOWN_W) / 2, y: y + h + (ROW_GAP - CHIP_H) / 2, w: DOWN_W, h: CHIP_H })
    y += h + ROW_GAP
  }
  const height = Math.max(y - ROW_GAP + TOP, 3 * END_H + 2 * 32 + 2 * TOP)
  ENDS.forEach((e, i) => box.set(e, { x: endX, y: TOP + (i * (height - 2 * TOP - END_H)) / 2, w: END_W, h: END_H }))
  return { box, left, side, width: endX + END_W + 12, height }
}

const mid = (b: Box) => b.y + b.h / 2

function path(e: DrawnEdge, l: Layout) {
  const from = l.box.get(e.from)!
  const chip = l.box.get(e.key)!
  const to = l.box.get(e.to)!
  const side = l.side(e)
  if (side === "down") return { link: `M${from.x + from.w / 2},${from.y + from.h} V${to.y}`, stub: "" }
  if (side === "right")
    return {
      stub: `M${from.x + from.w},${mid(chip)} H${chip.x}`,
      link: `M${chip.x + chip.w},${mid(chip)} C${chip.x + chip.w + 48},${mid(chip)} ${to.x - 48},${mid(to)} ${to.x},${mid(to)}`,
    }
  const lane = 8 + l.left.indexOf(e) * LANE
  const tx = to.x + 20 + l.left.indexOf(e) * 6
  return {
    stub: `M${chip.x + chip.w},${mid(chip)} H${from.x}`,
    link: `M${chip.x},${mid(chip)} H${lane} V${to.y - 12} H${tx} V${to.y}`,
  }
}

type Open = { kind: "step"; key: string } | { kind: "rule"; key: string } | { kind: "add" } | { kind: "connect"; from: string; to: string }

const KINDS = [
  { value: "agent", label: "agent: an agent's judgement" },
  { value: "script", label: "script: a command's certainty" },
  { value: "decision", label: "decision: the risk checkpoint" },
]

function Choose({ label, value, items, onChange }: { label: string; value: string; items: { value: string; label: string }[]; onChange: (v: string) => void }) {
  return (
    <Select items={items} value={value} onValueChange={(v) => v && onChange(v)}>
      <SelectLabel>{label}</SelectLabel>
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
  )
}

function Limit({ value, onChange, hint }: { value: number | null; onChange: (v: number | null) => void; hint: string }) {
  return (
    <Field>
      <FieldLabel>Limit</FieldLabel>
      <NumberInput value={value} min={1} step={1} onValueChange={(v) => onChange(v)}>
        <NumberInputGroup>
          <NumberInputControl />
        </NumberInputGroup>
      </NumberInput>
      <FieldDescription>{hint}</FieldDescription>
    </Field>
  )
}

// The draft drawn as a graph, and edited from it: every edit is a new draft
// text, given to `onEdit` as if typed in the YAML tab, with what to say.
export function PipelineCanvas({
  draft,
  read,
  problems,
  product,
  onEdit,
  rest,
}: {
  draft: string
  read: Pipeline | null
  problems: Problem[]
  product: string
  onEdit: (draft: string, said: string) => void
  rest: (list: Problem[], placed: number) => ReactNode
}) {
  const base = useId()
  const arrow = `cv-arrow${base.replace(/\W/g, "")}`
  const root = useRef<HTMLDivElement>(null)
  const opener = useRef<HTMLElement | null>(null)
  const back = useRef<string | null>(null)
  const [open, setOpen] = useState<Open | null>(null)
  const [current, setCurrent] = useState<string | null>(null)
  const [form, setForm] = useState({ id: "", kind: "agent", run: "", after: "", if: "", limit: null as number | null })
  const broken = unreadable(draft)
  if (broken)
    return (
      <>
        <p className="empty">
          {product}'s draft does not read as YAML ({broken}), so it cannot be drawn: fix it in the YAML tab.
        </p>
        {rest(problems, 0)}
      </>
    )

  const d = draw(draft, read)
  const l = layout(d)
  const { on, rest: unplaced } = placeProblems(d, problems)
  const step = (key: string) => d.steps.find((s) => s.key === key)
  const edge = (key: string) => d.edges.find((e) => e.key === key)
  const nameOf = (key: string) => step(key)?.name ?? key
  const idOf = (key: string) => step(key)?.id ?? key
  const labelOf = (s: DrawnStep) =>
    `Step ${s.index + 1}, ${s.name}${s.id && s.id !== s.name ? ` (${s.id})` : ""}: ${s.kind ?? "no kind yet"}${s.where ? `, runs ${s.where === "host" ? "on the host" : s.where}` : ""}`
  const items = [
    ...d.steps.flatMap((s) => [{ value: s.key, label: labelOf(s) }, ...d.edges.filter((e) => e.from === s.key).map((e) => ({ value: e.key, label: wordsFor(e, nameOf) }))]),
    ...ENDS.map((e) => ({ value: e, label: `End: ${e}, ${aboutEnd(e)}` })),
  ]
  const itemEl = (key: string | null) => (key ? root.current?.querySelector<HTMLElement>(`[data-key=${JSON.stringify(key)}]`) : null) ?? null
  const close = () => setOpen(null)
  const finalFocus = () => itemEl(back.current) ?? opener.current ?? undefined
  const ownerOf = (key: string | null) => (key && (step(key)?.key ?? edge(key)?.from)) || d.steps[d.steps.length - 1]?.key || ""
  const targets = [...d.steps.map((s) => ({ value: s.key, label: s.id ?? s.key })), ...ENDS.map((e) => ({ value: e, label: `${e}: ${aboutEnd(e)}` }))]
  const stepItems = d.steps.map((s) => ({ value: s.key, label: s.id ?? s.key }))

  const openItem = (key: string) => {
    back.current = key
    opener.current = null
    const e = edge(key)
    if (e?.kind === "rule") {
      setForm((f) => ({ ...f, if: e.if ?? "", limit: e.limit != null && e.limitFrom === "this rule's limit" ? e.limit : null }))
      setOpen({ kind: "rule", key })
    } else if (e || step(key)) setOpen({ kind: "step", key: e ? e.from : key })
    else if (d.steps.length) startConnect(current ?? d.steps[0].key, key)
  }
  function startConnect(from: string, to: string) {
    setForm((f) => ({ ...f, if: "", limit: null }))
    setOpen({ kind: "connect", from, to })
  }

  const remove = (key: string): string | undefined => {
    const s = step(key)
    const e = edge(key)
    if (s) {
      const r = removeStep(draft, d, s.index)
      onEdit(r.draft, r.rules ? `Removed step ${s.id ?? s.key} and ${plural(r.rules, "rule")} that went to it.` : `Removed step ${s.id ?? s.key}; no rule went to it.`)
      return (d.steps[s.index + 1] ?? d.steps[s.index - 1])?.key ?? "done"
    }
    if (e?.kind === "rule") {
      onEdit(removeRule(draft, step(e.from)!.index, e.rule!), `Removed ${idOf(e.from)}'s rule: if ${e.if}, to ${idOf(e.to)}.`)
      return edge(`${e.from}.next[${e.rule! + 1}]`) ? e.key : `${e.from}.otherwise`
    }
    onEdit(
      draft,
      e?.kind === "otherwise"
        ? `"Otherwise" is where ${idOf(e.from)} goes when no rule matches: it is not a rule, so it cannot be removed.`
        : e
          ? `Where ${idOf(e.from)} goes when it fails is its unmatched, park or ask: open the step to change it.`
          : `${key} is where a run can end: it cannot be removed.`,
    )
    return undefined
  }

  const submitAdd = (ev: FormEvent) => {
    ev.preventDefault()
    const id = form.id.trim()
    if (!id) return
    const at = form.after === "" ? 0 : step(form.after)!.index + 1
    const next = addStep(draft, at, { id, kind: form.kind as NewStep["kind"], run: form.run })
    onEdit(next, `Added step ${id}${at ? ` after ${d.steps[at - 1].id ?? d.steps[at - 1].key}` : " first"}.`)
    back.current = draw(next, null).steps[at]?.key ?? null
    close()
  }
  const submitConnect = (ev: FormEvent, from: string, to: string) => {
    ev.preventDefault()
    const cond = form.if.trim()
    if (!cond) return
    const s = step(from)!
    const rules = d.edges.filter((e) => e.from === from && e.kind === "rule").length
    onEdit(addRule(draft, s.index, { if: cond, to: step(to)?.id ?? to, limit: form.limit }), `Added a rule to ${s.id ?? from}: if ${cond}, to ${idOf(to)}.`)
    back.current = `${from}.next[${rules}]`
    close()
  }
  const submitRule = (ev: FormEvent, e: DrawnEdge) => {
    ev.preventDefault()
    const cond = form.if.trim()
    if (!cond) return
    onEdit(setRule(draft, step(e.from)!.index, e.rule!, { if: cond, limit: form.limit }), `Changed ${idOf(e.from)}'s rule: if ${cond}, to ${idOf(e.to)}.`)
    close()
  }

  const describe = (key: string) => {
    const list = on.get(key)
    return list ? list.map((p) => `${p.field}: ${p.reason}`).join("; ") : ""
  }
  const ruleEdge = open?.kind === "rule" ? edge(open.key) : undefined
  const openStep = open?.kind === "step" ? step(open.key) : undefined

  return (
    <div className="cv">
      <Toolbar aria-label="Canvas actions" className="cv-tools">
        <ToolbarButton
          onClick={(ev) => {
            opener.current = ev.currentTarget
            back.current = null
            const after = ownerOf(current)
            setForm((f) => ({ ...f, id: "", kind: "agent", run: "", after }))
            setOpen({ kind: "add" })
          }}
        >
          Add step
        </ToolbarButton>
        <ToolbarButton
          disabled={!d.steps.length}
          onClick={(ev) => {
            opener.current = ev.currentTarget
            back.current = null
            startConnect(ownerOf(current), "done")
          }}
        >
          Connect
        </ToolbarButton>
      </Toolbar>
      <p className="meta" id={`${base}-keys`}>
        Up and Down move between steps; Right and Left go along a step's moves. Enter opens one, Delete removes it. Dashed moves are the file's own: on to the next step when no rule matches, and where a step goes when it fails.
      </p>
      {!d.steps.length && <p className="empty">The draft has no steps to draw yet: Add step puts the first one in.</p>}
      <div className="cv-scroll">
        <CanvasRoot
          ref={root}
          className="cv-surface"
          aria-label={`Canvas of ${product}'s pipeline`}
          aria-describedby={`${base}-keys`}
          items={items}
          onOpen={openItem}
          onRemove={remove}
          style={{ width: l.width, height: l.height }}
          onFocus={(ev) => setCurrent((ev.target as HTMLElement).dataset.owner ?? null)}
        >
          <svg className="cv-lines" width={l.width} height={l.height} aria-hidden="true">
            <defs>
              <marker id={arrow} viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" orient="auto-start-reverse">
                <path d="M0,0 L10,5 L0,10 z" />
              </marker>
            </defs>
            {d.edges.map((e) => {
              const p = path(e, l)
              const state = { "data-implicit": e.kind !== "rule" || undefined, "data-back": e.back || undefined, "data-invalid": on.has(e.key) || undefined }
              return (
                <g key={e.key} {...state}>
                  {p.stub && <path d={p.stub} />}
                  <path d={p.link} markerEnd={`url(#${arrow})`} />
                </g>
              )
            })}
          </svg>
          {d.steps.map((s) => (
            <StepItems key={s.key} s={s} d={d} l={l} problem={describe} label={labelOf(s)} nameOf={nameOf} idOf={idOf} base={base} />
          ))}
          {ENDS.map((e: End) => {
            const b = l.box.get(e)!
            return (
              <CanvasItem key={e} value={e} owner={e} data-key={e} data-owner={e} className="cv-node cv-end" aria-label={`End: ${e}, ${aboutEnd(e)}`} style={{ left: b.x, top: b.y, width: b.w, height: b.h }}>
                <span className="cv-n">{e}</span>
                <span className="cv-w">{aboutEnd(e)}</span>
              </CanvasItem>
            )
          })}
        </CanvasRoot>
      </div>
      {problems.length > 0 && rest(unplaced, problems.length - unplaced.length)}

      <Dialog open={open?.kind === "step"} onOpenChange={(o) => !o && close()}>
        <DialogBackdrop />
        <DialogContent className="cv-dialog" finalFocus={finalFocus}>
          {openStep && (
            <>
              <DialogTitle>Step {openStep.name}</DialogTitle>
              <DialogDescription>
                {openStep.id ?? openStep.key} · {openStep.kind ?? "no kind yet"}
                {openStep.where && ` · runs ${openStep.where}`}. Its other settings are in the YAML.
              </DialogDescription>
              {on.get(openStep.key) && <p className="cv-problem">{describe(openStep.key)}</p>}
              <Choose
                label="When it fails or returns nothing"
                value={openStep.unmatched}
                items={[
                  { value: "park", label: "park: with the product agent" },
                  { value: "ask", label: "ask: a decision card for you" },
                ]}
                onChange={(v) => {
                  if (v === openStep.unmatched) return
                  onEdit(setUnmatched(draft, openStep.index, v as "park" | "ask"), `When ${openStep.id ?? openStep.key} fails or returns nothing, the run now goes to ${v}.`)
                }}
              />
              <div className="cv-row">
                <Button
                  onClick={() => {
                    back.current = openStep.key
                    startConnect(openStep.key, "done")
                  }}
                >
                  Connect from here
                </Button>
                <Button
                  onClick={() => {
                    back.current = remove(openStep.key) ?? null
                    close()
                  }}
                >
                  Remove this step
                </Button>
                <DialogClose>Close</DialogClose>
              </div>
            </>
          )}
        </DialogContent>
      </Dialog>

      <Dialog open={open?.kind === "rule"} onOpenChange={(o) => !o && close()}>
        <DialogBackdrop />
        <DialogContent className="cv-dialog" finalFocus={finalFocus}>
          {ruleEdge && (
            <form onSubmit={(ev) => submitRule(ev, ruleEdge)}>
              <DialogTitle>
                A rule of {nameOf(ruleEdge.from)}, to {idOf(ruleEdge.to)}
              </DialogTitle>
              <DialogDescription>Rules are checked in order; the first that matches moves the run.</DialogDescription>
              {on.get(ruleEdge.key) && <p className="cv-problem">{describe(ruleEdge.key)}</p>}
              <Field>
                <FieldLabel>Condition</FieldLabel>
                <Input value={form.if} required onValueChange={(v) => setForm((f) => ({ ...f, if: v }))} />
                <FieldDescription>field=value or field!=value, a field {idOf(ruleEdge.from)} returns{fieldsHint(step(ruleEdge.from))}</FieldDescription>
              </Field>
              <Limit
                value={form.limit}
                onChange={(limit) => setForm((f) => ({ ...f, limit }))}
                hint={
                  ruleEdge.back
                    ? `It goes back. Without a limit of its own, ${ruleEdge.limitFrom && ruleEdge.limitFrom !== "this rule's limit" ? `${ruleEdge.limitFrom} (${ruleEdge.limit})` : "the target's max_rounds or limits.back_edges"} holds it.`
                    : "How often a run may take this rule; empty for no limit of its own."
                }
              />
              <div className="cv-row">
                <Button type="submit">Apply</Button>
                <Button
                  onClick={() => {
                    back.current = remove(ruleEdge.key) ?? null
                    close()
                  }}
                >
                  Remove this rule
                </Button>
                <DialogClose>Cancel</DialogClose>
              </div>
            </form>
          )}
        </DialogContent>
      </Dialog>

      <Dialog open={open?.kind === "add"} onOpenChange={(o) => !o && close()}>
        <DialogBackdrop />
        <DialogContent className="cv-dialog" finalFocus={finalFocus}>
          {open?.kind === "add" && (
            <form onSubmit={submitAdd}>
              <DialogTitle>Add a step</DialogTitle>
              <DialogDescription>It gets what validate needs for its kind; fill in the rest in the YAML.</DialogDescription>
              <Field>
                <FieldLabel>New step's id</FieldLabel>
                <Input value={form.id} required onValueChange={(v) => setForm((f) => ({ ...f, id: v }))} />
                <FieldDescription>Lower-case letters, digits, _ and -; not ask, park or done.</FieldDescription>
              </Field>
              <Choose label="New step's kind" value={form.kind} items={KINDS} onChange={(kind) => setForm((f) => ({ ...f, kind }))} />
              {form.kind === "script" && (
                <Field>
                  <FieldLabel>Command it runs</FieldLabel>
                  <Input value={form.run} onValueChange={(v) => setForm((f) => ({ ...f, run: v }))} />
                </Field>
              )}
              <Choose label="Put it after" value={form.after} items={[{ value: "", label: "nothing: first" }, ...stepItems]} onChange={(after) => setForm((f) => ({ ...f, after }))} />
              <div className="cv-row">
                <Button type="submit">Add to the draft</Button>
                <DialogClose>Cancel</DialogClose>
              </div>
            </form>
          )}
        </DialogContent>
      </Dialog>

      <Dialog open={open?.kind === "connect"} onOpenChange={(o) => !o && close()}>
        <DialogBackdrop />
        <DialogContent className="cv-dialog" finalFocus={finalFocus}>
          {open?.kind === "connect" && (
            <form onSubmit={(ev) => submitConnect(ev, open.from, open.to)}>
              <DialogTitle>Connect: a new rule</DialogTitle>
              <DialogDescription>It goes after the step's other rules; the first that matches moves the run.</DialogDescription>
              <Choose label="Rule from" value={open.from} items={stepItems} onChange={(from) => setOpen({ ...open, from })} />
              <Choose label="Rule goes to" value={open.to} items={targets} onChange={(to) => setOpen({ ...open, to })} />
              <Field>
                <FieldLabel>Condition</FieldLabel>
                <Input value={form.if} required onValueChange={(v) => setForm((f) => ({ ...f, if: v }))} />
                <FieldDescription>field=value or field!=value, a field {idOf(open.from)} returns{fieldsHint(step(open.from))}</FieldDescription>
              </Field>
              <Limit
                value={form.limit}
                onChange={(limit) => setForm((f) => ({ ...f, limit }))}
                hint="How often a run may take it. A rule back to an earlier step or the same one needs a limit: its own, the target's max_rounds or limits.back_edges."
              />
              <div className="cv-row">
                <Button type="submit">Add the rule</Button>
                <DialogClose>Cancel</DialogClose>
              </div>
            </form>
          )}
        </DialogContent>
      </Dialog>
    </div>
  )
}

const fieldsHint = (s: DrawnStep | undefined) => (s?.returns.length ? `: ${s.returns.join(", ")}` : "")

function StepItems({
  s,
  d,
  l,
  problem,
  label,
  nameOf,
  idOf,
  base,
}: {
  s: DrawnStep
  d: Drawing
  l: Layout
  problem: (key: string) => string
  label: string
  nameOf: (key: string) => string
  idOf: (key: string) => string
  base: string
}) {
  const at = (key: string) => {
    const b = l.box.get(key)!
    return { left: b.x, top: b.y, width: b.w, height: b.h }
  }
  const desc = (key: string) => (problem(key) ? `${base}-p-${key}` : undefined)
  return (
    <>
      <CanvasItem
        value={s.key}
        owner={s.key}
        problem={problem(s.key)}
        data-key={s.key}
        data-owner={s.key}
        className="cv-node"
        aria-label={label}
        aria-describedby={desc(s.key)}
        aria-haspopup="dialog"
        title={problem(s.key) ? `Problem: ${problem(s.key)}` : undefined}
        style={at(s.key)}
      >
        <span className="cv-n">
          {s.index + 1}. {s.name}
        </span>
        <span className="cv-k">
          <span className="badge">{s.kind ?? "no kind"}</span> <code>{s.id ?? s.key}</code>
        </span>
        {s.where && <span className="cv-w">{s.where}</span>}
        {problem(s.key) && (
          <span className="vh" id={desc(s.key)}>
            Problem: {problem(s.key)}
          </span>
        )}
      </CanvasItem>
      {d.edges
        .filter((e) => e.from === s.key)
        .map((e) => (
          <CanvasItem
            key={e.key}
            value={e.key}
            owner={s.key}
            edge
            problem={problem(e.key)}
            data-key={e.key}
            data-owner={s.key}
            data-implicit={e.kind !== "rule" || undefined}
            data-back={e.back || undefined}
            className={`cv-chip${l.side(e) === "down" ? " cv-down" : ""}`}
            aria-label={wordsFor(e, nameOf)}
            aria-describedby={desc(e.key)}
            aria-haspopup="dialog"
            title={problem(e.key) ? `${wordsFor(e, nameOf)}. Problem: ${problem(e.key)}` : wordsFor(e, nameOf)}
            style={at(e.key)}
          >
            <span className="cv-c">
              {e.kind === "rule" ? e.if : e.kind === "otherwise" ? "otherwise" : "fails or returns nothing"}
              {l.side(e) !== "down" && ` → ${idOf(e.to)}`}
            </span>
            {(e.limit != null || e.back) && <span className="cv-l">{e.limit != null ? `at most ${e.limit} · ${e.limitFrom}` : "no limit"}</span>}
            {problem(e.key) && (
              <span className="vh" id={desc(e.key)}>
                Problem: {problem(e.key)}
              </span>
            )}
          </CanvasItem>
        ))}
    </>
  )
}
