import { usePoll } from "./runs"

// GET /api/v2/hosts (tools/dash/hosts.mjs, box-facts.mjs): the Hosts & spend screen's figures. A figure
// that could not be read is null and shown as "?", never as zero. Sizes are bytes; the disk is GiB.
export type DiskLevel = "ok" | "warn" | "bad" | "unknown"

export interface BoxDisk {
  label: string
  path: string
  free: number
  total: number
  used_pct: number | null
}

export interface MonitorFacts {
  receipts: "ok" | "absent" | "unreadable"
  last_pass: { at: number; age_s: number; status: string | null } | null
  stale: boolean | null
  fall: { at: number; age_s: number; span_s: number | null; gib_per_h: number | null } | null
  target_gib: number | null
  writers: { name: string; size: number; reclaimable: number | null; count: number | null }[] | null
  writers_at: number | null
  writers_age_s: number | null
}

export interface BoxFacts {
  host: string
  at: string
  load: { one: number; five: number; fifteen: number }
  cores: number
  memory: { total: number; available: number; used: number; used_pct: number } | null
  swap: { total: number; used: number; used_pct: number } | null
  disks: BoxDisk[]
  disk: { free: number | null; total: number | null; used_pct: number | null; floor_gib: number; level: DiskLevel }
  monitor: MonitorFacts | null
  // the box's agents as the last count read, with when it was read; null until one has been read
  agents: { count: number; at: string } | null
}

export interface SandboxRow {
  id: string
  provider: string
  owner: string | null
  workspace: string | null
  purpose: string | null
  since_s: number | null
}

export interface HostRow {
  host: string
  kind: string
  steps: number
  agent_hours: number
  spend_usd: number | null
}

export interface HostsFeed {
  at: string | null
  box: BoxFacts | null
  // each part is read on its own: when its answer was read (a saved copy keeps its own time), and `loading` names a part
  // still being read ("sandboxes", "week"); a part with no value and not loading could not be read
  sandboxes_at: string | null
  sandboxes: {
    running: SandboxRow[]
    // every sandbox not destroyed, running or stopped
    kept: number
    month_usd: number | null
    ceiling_usd: number
    offloads_today: { count: number; why: string | null } | null
  } | null
  week_at: string | null
  week: { since: string; rows: HostRow[]; runs_read: number; runs_unread: number } | null
  loading: string[]
}

// The screen asks every 15 s; a feed still reading says so in `loading`, and usePoll asks sooner.
export const useHosts = () => usePoll<HostsFeed>("/api/v2/hosts", 15000)

const GIB = 1073741824

// A byte count in GiB: one decimal under 10, whole above.
export const gibText = (bytes: number) => {
  const g = bytes / GIB
  return `${g < 10 ? g.toFixed(1) : Math.round(g)} GiB`
}

// A docker size, which docker prints in decimal units (GB, MB).
export const decimalText = (bytes: number | null | undefined) => {
  if (bytes == null) return "?"
  if (bytes < 1e9) return `${(bytes / 1e6).toFixed(bytes < 1e8 ? 1 : 0)} MB`
  const g = bytes / 1e9
  return `${g < 10 ? g.toFixed(1) : Math.round(g)} GB`
}

export const pctText = (p: number | null | undefined) => (p == null ? "?" : `${p}%`)

export const usdText = (n: number | null | undefined) => (n == null || !Number.isFinite(n) ? "?" : `$${n.toFixed(2)}`)

// The disk's words beside its number: what it is under, in words, never colour alone.
export const diskLevelText = (level: DiskLevel, floor: number) => {
  if (level === "bad") return "under 10 GiB"
  if (level === "warn") return floor > 0 ? `under the ${floor} GiB floor` : ""
  return ""
}

// How fast the free space has fallen over the monitor's last hour, in words. Positive is falling;
// a rise (a cleanup inside the hour) is said as a rise.
export const fallText = (fall: MonitorFacts["fall"] | undefined, monitor: MonitorFacts | null | undefined) => {
  if (!monitor) return "?"
  if (!fall || fall.gib_per_h === null) return "?"
  const r = fall.gib_per_h
  if (r > 0.05) return `falling ${r.toFixed(1)} GiB an hour over the last hour`
  if (r < -0.05) return `rising ${Math.abs(r).toFixed(1)} GiB an hour over the last hour`
  return "steady over the last hour"
}

// The monitor's age, in words for a reader who wants to know if it is current.
export const monitorAgeText = (age: number | null | undefined) => {
  if (age == null) return "?"
  if (age < 90) return "just now"
  if (age < 3600) return `${Math.round(age / 60)} min ago`
  return `${Math.round(age / 3600)} h ago`
}
