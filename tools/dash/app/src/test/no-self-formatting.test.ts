import { expect, test } from "vitest"

// Every source file of the app except format.ts and the tests: a screen takes its dates and times from format.ts.
const sources = import.meta.glob(["../**/*.{ts,tsx}", "!../test/**", "!../format.ts"], {
  query: "?raw",
  import: "default",
  eager: true,
}) as Record<string, string>

// A Date's own locale and string methods, the Date getters a page would build a date from, and Intl's date formatter.
const CALL =
  /\.(toLocaleDateString|toLocaleTimeString|toLocaleString|getDate|getDay|getMonth|getFullYear|getHours|getMinutes|getSeconds|toDateString|toTimeString|toUTCString|toGMTString)\s*\(|\bIntl\.DateTimeFormat\b/g
// toLocaleString is a date only with a date or time part in its options, or a Date built on the same line (a count's is a number)
const DATE_OPTION = /\b(dateStyle|timeStyle|weekday|era|year|month|day|hour|minute|second|hourCycle|hour12|timeZone|timeZoneName)\s*:/

// the text of the parenthesised arguments whose opening parenthesis is at `open`
function argsFrom(src: string, open: number) {
  let depth = 0
  for (let i = open; i < src.length; i++) {
    if (src[i] === "(") depth++
    else if (src[i] === ")" && --depth === 0) return src.slice(open + 1, i)
  }
  return ""
}

function selfFormatting(src: string) {
  const hits: string[] = []
  for (const m of src.matchAll(CALL)) {
    const at = m.index ?? 0
    const method = m[1]
    const line = src.slice(0, at).split("\n").length
    const text = src.split("\n")[line - 1].trim()
    if (method === undefined || method !== "toLocaleString") hits.push(`${line}: ${text}`)
    else if (DATE_OPTION.test(argsFrom(src, at + m[0].length - 1)) || /new Date\(/.test(src.slice(src.lastIndexOf("\n", at) + 1, at))) hits.push(`${line}: ${text}`)
  }
  return hits
}

test("no screen formats a date or a time itself: each one goes through format.ts", () => {
  expect(Object.keys(sources).length).toBeGreaterThan(20)
  const hits = Object.entries(sources).flatMap(([path, src]) => selfFormatting(src).map((hit) => `${path}:${hit}`))
  expect(hits).toEqual([])
})

test("the check reads a count's toLocaleString as a number, not a date", () => {
  expect(selfFormatting("const shown = `${learned.toLocaleString()} learned`")).toEqual([])
})

test("the check reads a Date's own locale string as a date, with or without options", () => {
  expect(selfFormatting("<td>{new Date(at).toLocaleString()}</td>")).toHaveLength(1)
  expect(selfFormatting('const when = (iso) => new Date(iso).toLocaleString([], { dateStyle: "medium" })')).toHaveLength(1)
  expect(selfFormatting("const hm = (t) => t.toLocaleString([], { hour: \"2-digit\" })")).toHaveLength(1)
})

test("the check reads a date's locale methods, Date getters and Intl's date formatter as dates", () => {
  expect(selfFormatting("const d = at.toLocaleDateString()")).toHaveLength(1)
  expect(selfFormatting("const t = at.toLocaleTimeString([], {})")).toHaveLength(1)
  expect(selfFormatting("const h = t.getHours()")).toHaveLength(1)
  expect(selfFormatting("const f = new Intl.DateTimeFormat()")).toHaveLength(1)
})
