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

export function clock(at: string | null | undefined) {
  if (!at) return ""
  return new Date(at).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", second: "2-digit" })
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
// `21 Dec 20:00`, in this box's zone (the zone `resetAt` reads). Nothing when there is no time.
const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
export function dayTime(at: string | null | undefined) {
  if (!at) return ""
  const t = new Date(at)
  return `${t.getDate()} ${MONTHS[t.getMonth()]} ${String(t.getHours()).padStart(2, "0")}:${String(t.getMinutes()).padStart(2, "0")}`
}
