import { type ReactNode } from "react"

// An agent's answer as Markdown, for the Talk page: paragraphs, bulleted and numbered lists, **bold**, `code`, [text](address)
// links, and fenced code blocks. It builds React elements and nothing else, so no HTML an answer holds is ever rendered: a
// tag shows as the text it is. A link is kept only for an http or https address; any other (javascript:, data:, a relative
// one) shows as its words alone. Inside a fence nothing is read but the lines themselves: no lists, no marks, no links.

const HTTP_LINK = /^https?:\/\/[^\s<>"'`]+$/i
const BULLET = /^\s*[-*+]\s+(.*)$/
const NUMBERED = /^\s*\d{1,3}[.)]\s+(.*)$/
const HEADING = /^\s{0,3}#{1,6}\s+(.*)$/
const FENCE = /^\s*```/

type Block = { kind: "p" | "ul" | "ol" | "code"; items: string[] }

// The answer's blocks: a paragraph is the lines between blank ones; a list item takes the lines indented under it; a fence
// is every line up to its closing fence, or to the end of the answer when it is never closed
export function blocksOf(text: string): Block[] {
  const out: Block[] = []
  let open = null as Block | null
  let fence = null as string[] | null
  const take = (kind: "ul" | "ol", line: string) => {
    if (open && open.kind === kind) open.items.push(line)
    else {
      open = { kind, items: [line] }
      out.push(open)
    }
  }
  for (const raw of text.replace(/\r\n?/g, "\n").split("\n")) {
    if (fence) {
      if (FENCE.test(raw)) {
        out.push({ kind: "code", items: fence })
        fence = null
      } else fence.push(raw)
      continue
    }
    if (FENCE.test(raw)) {
      open = null
      fence = []
      continue
    }
    const line = raw.replace(/\s+$/, "")
    if (!line.trim()) {
      open = null
      continue
    }
    const bullet = BULLET.exec(line)
    const numbered = NUMBERED.exec(line)
    const heading = HEADING.exec(line)
    if (bullet) take("ul", bullet[1])
    else if (numbered) take("ol", numbered[1])
    else if (open && open.kind !== "p" && /^\s+\S/.test(line)) open.items[open.items.length - 1] += ` ${line.trim()}`
    else if (heading) {
      open = null
      out.push({ kind: "p", items: [`**${heading[1]}**`] })
    } else if (open && open.kind === "p") open.items[0] += ` ${line.trim()}`
    else {
      open = { kind: "p", items: [line.trim()] }
      out.push(open)
    }
  }
  if (fence) out.push({ kind: "code", items: fence })
  return out
}

// The inline marks of one line or item, in the order they appear; everything else is text as it is
// (a link address may hold one pair of parentheses, as in javascript:alert(1), so that it is cut as one whole)
const INLINE = /`([^`\n]+)`|\*\*(?=\S)([\s\S]*?\S)\*\*|\[([^\]\n]+)\]\(((?:[^()\s]|\([^()\s]*\))+)\)/g

export function inline(text: string, key = "m"): ReactNode[] {
  const out: ReactNode[] = []
  const re = new RegExp(INLINE.source, "g")
  let last = 0
  let n = 0
  for (let m = re.exec(text); m; m = re.exec(text)) {
    if (m.index > last) out.push(text.slice(last, m.index))
    const k = `${key}-${n++}`
    if (m[1] !== undefined) out.push(<code key={k}>{m[1]}</code>)
    else if (m[2] !== undefined) out.push(<strong key={k}>{inline(m[2], k)}</strong>)
    else if (HTTP_LINK.test(m[4])) out.push(<a key={k} href={m[4]} target="_blank" rel="noopener noreferrer">{inline(m[3], k)}</a>)
    else out.push(...inline(m[3], k))
    last = re.lastIndex
  }
  if (last < text.length) out.push(text.slice(last))
  return out
}

export function Markdown({ text }: { text: string }) {
  return (
    <>
      {blocksOf(text).map((b, i) => {
        if (b.kind === "code") return <pre key={i} className="tk-code"><code>{b.items.join("\n")}</code></pre>
        if (b.kind === "p") return <p key={i}>{inline(b.items[0] ?? "", `p${i}`)}</p>
        const items = b.items.map((item, j) => <li key={j}>{inline(item, `l${i}-${j}`)}</li>)
        return b.kind === "ul" ? <ul key={i}>{items}</ul> : <ol key={i}>{items}</ol>
      })}
    </>
  )
}
