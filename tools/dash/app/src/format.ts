export function ago(at: string | null | undefined, now = Date.now()) {
  if (!at) return ""
  return age((now - new Date(at).getTime()) / 1000)
}

export function age(secs: number | null | undefined) {
  if (secs == null || !Number.isFinite(secs)) return ""
  secs = Math.max(0, secs)
  if (secs < 90) return "just now"
  if (secs < 5400) return `${Math.round(secs / 60)} min`
  if (secs < 129600) return `${Math.round(secs / 3600)} h`
  return `${Math.round(secs / 86400)} d`
}

// A count's age in the rail, one unit: `2m`, `3h`, `2d`; under a minute `<1m`.
export function ageShort(secs: number | null | undefined) {
  if (secs == null || !Number.isFinite(secs)) return ""
  secs = Math.max(0, secs)
  if (secs < 60) return "<1m"
  if (secs < 3600) return `${Math.floor(secs / 60)}m`
  if (secs < 86400) return `${Math.floor(secs / 3600)}h`
  return `${Math.floor(secs / 86400)}d`
}

export function plural(n: number, one: string, many = `${one}s`) {
  return `${n} ${n === 1 ? one : many}`
}

// A time of day in this box's zone, 24-hour: `20:00:05` (clock) and `20:00` (hhmm), for a stamp that has no day beside it.
const pad = (n: number) => String(n).padStart(2, "0")
export function clock(at: DateInput) {
  if (!at) return ""
  const t = new Date(at)
  return `${pad(t.getHours())}:${pad(t.getMinutes())}:${pad(t.getSeconds())}`
}
export function hhmm(at: DateInput) {
  if (!at) return ""
  const t = new Date(at)
  return `${pad(t.getHours())}:${pad(t.getMinutes())}`
}

export const LONG_LIVED = new Set(["product agent", "workspace agent", "lane"])

// The time left until an instant, as cel quota words it: `in 2h 14m`.
export function timeLeft(at: string | null | undefined, now = Date.now()) {
  if (!at) return ""
  const secs = Math.floor((new Date(at).getTime() - now) / 1000)
  if (secs <= 0) return "now"
  if (secs < 60) return "in under a minute"
  if (secs < 3600) return `in ${Math.floor(secs / 60)} min`
  if (secs < 86400) return `in ${Math.floor(secs / 3600)}h ${Math.floor((secs % 3600) / 60)}m`
  return `in ${Math.floor(secs / 86400)}d ${Math.floor((secs % 86400) / 3600)}h`
}

// A reset as cel quota draws it: the clock time when it is within a day of now,
// else the day with it.
export function resetAt(at: string | null | undefined, now = Date.now()) {
  if (!at) return ""
  const t = new Date(at)
  const near = Math.abs(t.getTime() - now) < 86400_000
  return t.toLocaleString([], near
    ? { hour: "2-digit", minute: "2-digit", hourCycle: "h23" }
    : { weekday: "short", hour: "2-digit", minute: "2-digit", hourCycle: "h23" })
}
// The one form a date and time take where a page says when a thing happened: the day, the short month and the 24-hour clock,
// `21 Dec 20:00`, in this box's zone (the zone `resetAt` reads). A year is added only when it is not this year, so
// `21 Dec 2025 20:00`; `now` is the instant "this year" is judged against. Nothing when there is no time.
const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
type DateInput = string | number | Date | null | undefined
function dayLabel(t: Date, now: number) {
  const year = t.getFullYear() === new Date(now).getFullYear() ? "" : ` ${t.getFullYear()}`
  return `${t.getDate()} ${MONTHS[t.getMonth()]}${year}`
}
// When a bounded loop ends, on an agent's row: the clock alone today, "tomorrow" the day after, else the day and the clock.
export function untilAt(at: string, now = Date.now()) {
  const t = new Date(at)
  const today = new Date(now)
  const days = Math.round(
    (new Date(t.getFullYear(), t.getMonth(), t.getDate()).getTime() -
      new Date(today.getFullYear(), today.getMonth(), today.getDate()).getTime()) /
      86_400_000,
  )
  if (days === 0) return hhmm(at)
  if (days === 1) return `${hhmm(at)} tomorrow`
  return resetAt(at, now)
}

// A day alone, `21 Dec` (`21 Dec 2025` in any other year): for a day with no time beside it.
export function dayOnly(at: DateInput, now = Date.now()) {
  if (!at) return ""
  return dayLabel(new Date(at), now)
}
export function dayTime(at: DateInput, now = Date.now()) {
  if (!at) return ""
  const t = new Date(at)
  return `${dayLabel(t, now)} ${pad(t.getHours())}:${pad(t.getMinutes())}`
}
