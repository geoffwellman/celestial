import { isMap, isScalar, isSeq, parseDocument, stringify, type Document, type Node, type Pair, type YAMLMap, type YAMLSeq } from "yaml"
import { placeOf, type Pipeline, type Problem, type RunsOn } from "./pipelines"

// The Canvas view's reading of a draft pipeline file, and its edits to it.
// The canvas draws the draft as written, so a draft cel finds invalid is still
// drawn with cel's problems on it; where cel has read the file, its words win.
// Each edit rewrites only the lines it changes, so the rest of the file -
// comments, key order, flow style, spacing - stays exactly as the owner wrote it.

export const ENDS = ["ask", "park", "done"] as const
export type End = (typeof ENDS)[number]

const ABOUT_END: Record<End, string> = {
  ask: "a decision card for you",
  park: "parked with the product agent",
  done: "the run ends",
}
export const aboutEnd = (e: End) => ABOUT_END[e]

export interface DrawnStep {
  key: string
  index: number
  id: string | null
  name: string
  kind: string | null
  where: string | null
  unmatched: "park" | "ask"
  returns: string[]
}

export interface DrawnEdge {
  key: string
  from: string
  to: string
  kind: "rule" | "otherwise" | "unmatched"
  rule: number | null
  if: string | null
  back: boolean
  limit: number | null
  limitFrom: string | null
}

export interface Drawing {
  steps: DrawnStep[]
  edges: DrawnEdge[]
}

const WORD = /^[a-z0-9][a-z0-9_-]*$/
const isEnd = (s: string): s is End => (ENDS as readonly string[]).includes(s)
type Obj = Record<string, unknown>
const obj = (v: unknown): Obj => (v && typeof v === "object" && !Array.isArray(v) ? (v as Obj) : {})
const text = (v: unknown) => (typeof v === "string" ? v : null)
const count = (v: unknown) => (typeof v === "number" && Number.isInteger(v) && v >= 1 ? v : null)

const runsOn = (v: unknown): RunsOn => {
  const o = obj(v)
  return typeof o.sandbox === "string" ? { sandbox: o.sandbox, image: text(o.image) ?? "code", size: text(o.size) } : "host"
}

// What does not read as YAML at all, in the parser's words; null when it reads.
export const unreadable = (draft: string) => parseDocument(draft).errors[0]?.message ?? null

// Each step's place as cel names it (`steps.<id>`, or `steps[<i>]` for a step
// whose id is not one), its moves, and where each goes.
export function draw(draft: string, read: Pipeline | null): Drawing {
  const top = obj(parseDocument(draft).toJS())
  const raw: Obj[] = Array.isArray(top.steps) ? top.steps.map(obj) : []
  const index = new Map<string, number>()
  raw.forEach((s, i) => {
    const id = text(s.id)
    if (id && WORD.test(id) && !isEnd(id) && !index.has(id)) index.set(id, i)
  })
  const keyAt = (i: number) => {
    const id = text(raw[i].id)
    return id && index.get(id) === i ? `steps.${id}` : `steps[${i}]`
  }
  const backEdges = count(obj(top.limits).back_edges)
  const steps: DrawnStep[] = raw.map((s, i) => {
    const id = text(s.id)
    const kind = text(s.kind)
    const cel = read?.steps.find((x) => x.id === id && index.get(id) === i)
    const where = cel
      ? placeOf(cel)
      : kind === "agent" || kind === "script" || kind === "decision"
        ? placeOf({ kind, lifespan: s.lifespan === "long-lived" ? "long-lived" : null, runs_on: runsOn(s.runs_on) })
        : null
    return {
      key: keyAt(i),
      index: i,
      id,
      name: text(s.name) ?? id ?? `step ${i + 1}`,
      kind,
      where,
      unmatched: cel ? cel.unmatched : s.unmatched === "ask" ? "ask" : "park",
      returns: cel ? cel.returns.map((f) => f.name) : Object.keys(obj(s.returns)),
    }
  })
  const edges: DrawnEdge[] = []
  raw.forEach((s, i) => {
    const from = steps[i].key
    const rules = Array.isArray(s.next) ? s.next.map(obj) : []
    rules.forEach((r, j) => {
      const to = text(r.to)
      const t = to && !isEnd(to) ? index.get(to) : undefined
      if (!to || (!isEnd(to) && t === undefined)) return
      const back = t !== undefined && t <= i
      const own = count(r.limit)
      const target = t !== undefined ? raw[t] : null
      const rounds = target && (target.kind === "agent" || target.kind === "script") ? count(target.max_rounds) : null
      const [limit, limitFrom] =
        own != null ? [own, "this rule's limit"] : !back ? [null, null] : rounds != null ? [rounds, `${to}'s max_rounds`] : backEdges != null ? [backEdges, "limits.back_edges"] : [null, null]
      edges.push({ key: `${from}.next[${j}]`, from, to: t !== undefined ? keyAt(t) : to, kind: "rule", rule: j, if: text(r.if) ?? String(r.if ?? ""), back, limit, limitFrom })
    })
    const plain = { rule: null, if: null, back: false, limit: null, limitFrom: null }
    edges.push({ key: `${from}.otherwise`, from, to: i + 1 < raw.length ? keyAt(i + 1) : "done", kind: "otherwise", ...plain })
    edges.push({ key: `${from}.unmatched`, from, to: steps[i].unmatched, kind: "unmatched", ...plain })
  })
  return { steps, edges }
}

// Each problem on the step or the rule it names; the rest name neither.
export function placeProblems(d: Drawing, problems: Problem[]) {
  const on = new Map<string, Problem[]>()
  const rest: Problem[] = []
  const keys = new Set([...d.steps.map((s) => s.key), ...d.edges.map((e) => e.key)])
  for (const p of problems) {
    const m = /^(steps(?:\.[^.[\]]+|\[\d+\]))(\.next\[\d+\])?/.exec(p.field)
    const key = m && [m[1] + (m[2] ?? ""), m[1]].find((k) => keys.has(k))
    if (key) on.set(key, [...(on.get(key) ?? []), p])
    else rest.push(p)
  }
  return { on, rest }
}

export function wordsFor(e: DrawnEdge, name: (key: string) => string) {
  const cond = e.kind === "rule" ? `if ${e.if}` : e.kind === "otherwise" ? "otherwise" : "when it fails or returns nothing"
  const limit = e.limit != null ? `${e.back ? "goes back " : ""}at most ${e.limit} times (${e.limitFrom})` : e.back ? "goes back with no limit" : ""
  return `From ${name(e.from)}, ${cond}, to ${name(e.to)}${limit ? `; ${limit}` : ""}`
}

// --- edits: each takes the draft and gives the new draft ---

interface Span {
  from: number
  to: number
  text: string
}
const lineStart = (t: string, i: number) => t.lastIndexOf("\n", i - 1) + 1
const lineEnd = (t: string, i: number) => {
  const n = t.indexOf("\n", i)
  return n === -1 ? t.length : n + 1
}
const column = (t: string, i: number) => i - lineStart(t, i)
const range = (n: Node) => n.range ?? [0, 0, 0]

// Past the node's own last line: its last value, then any comment under it
// indented at least `indent` deep.
function afterContent(t: string, n: Node, indent: number) {
  const [start, valueEnd, nodeEnd] = range(n)
  let p = valueEnd
  while (p > start && /\s/.test(t[p - 1])) p--
  let end = lineEnd(t, Math.max(start, p - 1))
  for (let at = end; at < nodeEnd; at = lineEnd(t, at)) {
    const line = t.slice(at, lineEnd(t, at))
    if (!line.trim()) continue
    if (!/^\s*#/.test(line) || line.length - line.trimStart().length < indent) break
    end = lineEnd(t, at)
  }
  return end
}

// Text at the end of the file starts on a line of its own.
const atEnd = (t: string, at: number, add: string) => (at === t.length && t && !t.endsWith("\n") ? `\n${add}` : add)

const scalar = (v: string | number) => stringify(v, { lineWidth: 0 }).trimEnd()
const flowText = (v: unknown, padded: boolean) => stringify(v, { collectionStyle: "flow", flowCollectionPadding: padded, lineWidth: 0 }).trimEnd()
const padded = (t: string, n: Node) => t[range(n)[0] + 1] === " "

function stepsOf(doc: Document) {
  const steps = doc.get("steps", true)
  return isSeq(steps) ? (steps as YAMLSeq<Node>) : null
}
function stepAt(doc: Document, i: number) {
  const s = stepsOf(doc)?.items[i]
  if (!isMap(s)) throw new Error(`steps[${i}] is not a step mapping`)
  return s as YAMLMap<Node, Node>
}
const pairOf = (m: YAMLMap<Node, Node>, key: string) => m.items.find((p) => isScalar(p.key) && p.key.value === key) as Pair<Node, Node> | undefined

// A block sequence item's dash: the last `-` opening a line before its
// content, past any anchor, tag or comment between them.
function dashAt(t: string, it: Node) {
  const before = t.slice(0, range(it)[0])
  const m = [...before.matchAll(/^[ \t]*-(?=[ \t\r\n])/gm)].pop()
  return m ? m.index + m[0].length - 1 : range(it)[0]
}

// Where an item starts: its dash line, or the comment lines right above it
// (as deep as the dash, with no blank line between), which are the item's.
function itemStart(t: string, it: Node) {
  const dash = dashAt(t, it)
  const col = column(t, dash)
  let start = lineStart(t, dash)
  while (start > 0) {
    const above = lineStart(t, start - 1)
    const line = t.slice(above, start)
    if (!/^\s*#/.test(line) || line.length - line.trimStart().length < col) break
    start = above
  }
  return start
}

// "- " up to the item's content column, as the items are written.
const dashText = (t: string, it: Node) => {
  const dash = dashAt(t, it)
  return `${" ".repeat(column(t, dash))}-${" ".repeat(Math.max(1, column(t, range(it)[0]) - column(t, dash) - 1))}`
}

// A sequence item out: its leading comments, its lines, and the blank lines
// after it; the next item keeps its own comments.
function dropItem(t: string, seq: YAMLSeq<Node>, k: number): Span {
  const items = seq.items
  const it = items[k]
  const ind = column(t, range(it)[0])
  if (k + 1 < items.length) {
    let to = afterContent(t, it, ind)
    while (to < itemStart(t, items[k + 1]) && !t.slice(to, lineEnd(t, to)).trim()) to = lineEnd(t, to)
    return { from: itemStart(t, it), to, text: "" }
  }
  if (k > 0) return { from: Math.min(afterContent(t, items[k - 1], ind), itemStart(t, it)), to: afterContent(t, it, ind), text: "" }
  return { from: itemStart(t, it), to: afterContent(t, it, ind), text: "" }
}

// A key's line (and what hangs under it) out of a block mapping.
function dropPair(t: string, p: Pair<Node, Node>): Span {
  const k = p.key as Node
  return { from: lineStart(t, range(k)[0]), to: afterContent(t, p.value ?? k, column(t, range(k)[0]) + 1), text: "" }
}

// key: value set in a mapping: the value replaced in a block mapping, a line
// added under its last key, or a flow mapping written again.
function setKey(t: string, m: YAMLMap<Node, Node>, key: string, value: string | number | null): Span {
  const p = pairOf(m, key)
  if (m.flow) {
    const js = { ...(m.toJSON() as Obj) }
    if (value === null) delete js[key]
    else js[key] = value
    return { from: range(m)[0], to: range(m)[1], text: flowText(js, padded(t, m)) }
  }
  if (value === null) return p ? dropPair(t, p) : { from: 0, to: 0, text: "" }
  if (isScalar(p?.value) && p.value.value !== null) return { from: range(p.value)[0], to: range(p.value)[1], text: scalar(value) }
  if (p) return { ...dropPair(t, p), text: `${" ".repeat(column(t, range(p.key as Node)[0]))}${key}: ${scalar(value)}\n` }
  const col = column(t, range(m)[0])
  const at = afterContent(t, m, col)
  return { from: at, to: at, text: atEnd(t, at, `${" ".repeat(col)}${key}: ${scalar(value)}\n`) }
}

// Every edit writes its lines with the draft's own line end.
function edit(draft: string, f: (doc: Document, t: string) => Span): string {
  const s = f(parseDocument(draft), draft)
  const text = draft.includes("\r\n") ? s.text.replace(/\r?\n/g, "\r\n") : s.text
  return draft.slice(0, s.from) + text + draft.slice(s.to)
}

export interface Rule {
  if: string
  to: string
  limit: number | null
}
const ruleJs = (r: Rule) => (r.limit != null ? { if: r.if, to: r.to, limit: r.limit } : { if: r.if, to: r.to })

export const setUnmatched = (draft: string, step: number, to: "park" | "ask") => edit(draft, (doc, t) => setKey(t, stepAt(doc, step), "unmatched", to))

export function setRule(draft: string, step: number, rule: number, r: { if: string; limit: number | null }) {
  const nextOf = (doc: Document) => {
    const it = (pairOf(stepAt(doc, step), "next")?.value as YAMLSeq<Node>).items[rule]
    if (!isMap(it)) throw new Error(`steps[${step}].next[${rule}] is not a rule mapping`)
    return it as YAMLMap<Node, Node>
  }
  return edit(edit(draft, (doc, t) => setKey(t, nextOf(doc), "if", r.if)), (doc, t) => setKey(t, nextOf(doc), "limit", r.limit))
}

export function removeRule(draft: string, step: number, rule: number) {
  return edit(draft, (doc, t) => {
    const m = stepAt(doc, step)
    const next = pairOf(m, "next")?.value as YAMLSeq<Node>
    if (next.items.length > 1)
      return next.flow
        ? { from: range(next)[0], to: range(next)[1], text: flowText((next.toJSON() as unknown[]).filter((_, i) => i !== rule), padded(t, next)) }
        : dropItem(t, next, rule)
    return m.flow ? setKey(t, m, "next", null) : dropPair(t, pairOf(m, "next")!)
  })
}

// A rule after a step's last rule, written as that rule is (docs' style,
// `- { if: ..., to: ... }`, for a step's first).
export function addRule(draft: string, step: number, r: Rule) {
  return edit(draft, (doc, t) => {
    const m = stepAt(doc, step)
    const p = pairOf(m, "next")
    const next = p?.value
    if (isSeq(next) && next.items.length && !next.flow) {
      const last = next.items[next.items.length - 1] as Node
      const col = column(t, range(last)[0])
      const dash = dashText(t, last)
      const body = isMap(last) && !last.flow ? stringify(ruleJs(r), { lineWidth: 0 }).trimEnd().replace(/\n/g, `\n${" ".repeat(col)}`) : flowText(ruleJs(r), padded(t, last))
      const at = afterContent(t, last, col)
      return { from: at, to: at, text: atEnd(t, at, `${dash}${body}\n`) }
    }
    if (isSeq(next) && next.flow) return { from: range(next)[0], to: range(next)[1], text: flowText([...(next.toJSON() as unknown[]), ruleJs(r)], padded(t, next)) }
    if (m.flow) return { from: range(m)[0], to: range(m)[1], text: flowText({ ...(m.toJSON() as Obj), next: [ruleJs(r)] }, padded(t, m)) }
    const col = column(t, range(m)[0])
    const lines = `${" ".repeat(col)}next:\n${" ".repeat(col + 2)}- ${flowText(ruleJs(r), true)}\n`
    if (p) return { ...dropPair(t, p), text: lines }
    const at = afterContent(t, m, col)
    return { from: at, to: at, text: atEnd(t, at, lines) }
  })
}

export interface NewStep {
  id: string
  kind: "agent" | "script" | "decision"
  run: string
}

// What validate needs at least for each kind: an agent's lifespan, a
// script's command (left out when none is given, for cel to ask for), a
// decision's call.
const stepJs = (s: NewStep) => ({
  id: s.id,
  kind: s.kind,
  ...(s.kind === "agent" ? { lifespan: "one-time" } : s.kind === "decision" ? { decision: "checkpoint" } : s.run.trim() ? { run: s.run.trim() } : {}),
})

// A new step at `at` (0 first), shaped and spaced as the steps around it.
export function addStep(draft: string, at: number, s: NewStep) {
  return edit(draft, (doc, t) => {
    const steps = stepsOf(doc)
    const items = steps?.items ?? []
    const js = stepJs(s)
    if (steps?.flow && items.length) {
      const all = steps.toJSON() as unknown[]
      return { from: range(steps)[0], to: range(steps)[1], text: flowText([...all.slice(0, at), js, ...all.slice(at)], padded(t, steps)) }
    }
    if (!steps || !items.length) {
      const block = `steps:\n${stringify([js], { lineWidth: 0 }).trimEnd().replace(/^/gm, "  ")}\n`
      const p = isMap(doc.contents) ? pairOf(doc.contents as YAMLMap<Node, Node>, "steps") : undefined
      if (p) return { ...dropPair(t, p), text: block }
      return { from: t.length, to: t.length, text: atEnd(t, t.length, block) }
    }
    const first = items[0] as Node
    const col = column(t, range(first)[0])
    const dash = dashText(t, first)
    const block = `${dash}${stringify(js, { lineWidth: 0 }).trimEnd().replace(/\n/g, `\n${" ".repeat(col)}`)}\n`
    const spaced = items.length > 1 && t.slice(afterContent(t, first, col), itemStart(t, items[1] as Node)).includes("\n")
    if (at < items.length) {
      const before = itemStart(t, items[at] as Node)
      return { from: before, to: before, text: block + (spaced ? "\n" : "") }
    }
    const end = afterContent(t, items[items.length - 1] as Node, col)
    return { from: end, to: end, text: atEnd(t, end, (spaced ? "\n" : "") + block) }
  })
}

// A step out, with every rule that went to it; how many rules went.
export function removeStep(draft: string, d: Drawing, step: number) {
  const s = d.steps[step]
  const gone = s.key === `steps.${s.id}` && d.steps.filter((x) => x.id === s.id).length === 1
  let t = draft
  let rules = 0
  for (;;) {
    const e = gone ? draw(t, null).edges.find((x) => x.kind === "rule" && x.to === s.key && x.from !== s.key) : undefined
    if (!e) break
    t = removeRule(t, draw(t, null).steps.findIndex((x) => x.key === e.from), e.rule!)
    rules++
  }
  return { draft: edit(t, (doc, x) => dropItem(x, stepsOf(doc)!, step)), rules }
}
