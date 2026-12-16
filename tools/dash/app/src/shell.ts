import { usePoll } from "./runs"

// GET /api/v2/shell?ws=: the rail's counts and the host card (tools/dash/shell.mjs).
// A count is null when its screen's source could not be read: shown as unknown. A count
// read from a last good answer comes with the age of that answer, in seconds.
export interface ShellData {
  at: string
  ws: string
  counts: { runs: number | null; backlog: number | null; risk: number | null }
  ages: { runs: number | null; backlog: number | null; risk: number | null }
  // the feeds still being read; while any is, the rail asks again soon
  loading: string[]
  box: {
    host: string
    load: number
    cores: number
    ram_pct: number | null
    sandboxes: number
    spend_usd: number
    // the free space under / in bytes, its use, the floor it is held to, and its level (see hosts.ts)
    disk: { free: number | null; used_pct: number | null; floor_gib: number; level: "ok" | "warn" | "bad" | "unknown" }
  }
}

// Every 30 s: each ask reads the Runs, Backlog and Risk feeds, which are otherwise read only on their screens.
export const useShell = (ws: string) => usePoll<ShellData>(`/api/v2/shell?${new URLSearchParams({ ws })}`, 30000)
