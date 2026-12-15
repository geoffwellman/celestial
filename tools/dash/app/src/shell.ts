import { usePoll } from "./runs"

// GET /api/v2/shell?ws=: the rail's counts and the host card (tools/dash/shell.mjs).
// A count is null when its screen's source could not be read: shown as unknown.
export interface ShellData {
  at: string
  ws: string
  counts: { runs: number | null; backlog: number | null; risk: number | null }
  box: {
    host: string
    load: number
    cores: number
    ram_pct: number | null
    sandboxes: number
    spend_usd: number
  }
}

export const useShell = (ws: string) => usePoll<ShellData>(`/api/v2/shell?${new URLSearchParams({ ws })}`)
