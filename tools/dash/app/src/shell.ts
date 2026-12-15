import { usePoll } from "./runs"

// GET /api/v2/shell?ws=: the rail's counts and the host card (tools/dash/shell.mjs).
// A count is null when its screen's source could not be read: shown as unknown.
export interface ShellData {
  at: string
  ws: string
  counts: { runs: number | null; backlog: number | null; risk: number | null }
  // when each count was read (null: never), and whether this answer read it (false: the last good one, kept)
  counts_as_of: { runs: string | null; backlog: string | null; risk: string | null }
  counts_fresh: { runs: boolean; backlog: boolean; risk: boolean }
  // the feeds still being read; while any is, the rail asks again soon
  loading: string[]
  box: {
    host: string
    load: number
    cores: number
    ram_pct: number | null
    sandboxes: number
    spend_usd: number
  }
}

// Every 30 s: each ask reads the Runs, Backlog and Risk feeds, which are otherwise read only on their screens.
export const useShell = (ws: string) => usePoll<ShellData>(`/api/v2/shell?${new URLSearchParams({ ws })}`, 30000)
