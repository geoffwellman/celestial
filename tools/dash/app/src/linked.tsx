import type { ReactNode } from "react"

const URL_RE = /https?:\/\/[^\s<>"']+/g

// A card's text with each web address in it a link that opens in a new tab; a trailing full stop or bracket stays text.
export function Linked({ text }: { text: string }) {
  const parts: ReactNode[] = []
  let at = 0
  for (const m of text.matchAll(URL_RE)) {
    const url = m[0].replace(/[.,;:)]+$/, "")
    parts.push(text.slice(at, m.index), (
      <a key={m.index} href={url} target="_blank" rel="noreferrer">
        {url}
      </a>
    ))
    at = m.index + url.length
  }
  parts.push(text.slice(at))
  return <>{parts}</>
}
