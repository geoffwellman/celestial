// The loop an agent has on, as the steward's loops step keeps it in loops.json (cel-steward, steps/loops/judge.rs), for the
// agent's row on the Agents page. Only counts and times are read: a loop's kind, its bound, its runs, its cost and when it
// began. No message text is in that file, and none is read here.
import { existsSync, readFileSync } from 'node:fs';

// The loop an agent has on in its workspace: { kind, until, runs, cost, partial }, or null. `until` is the ISO time a
// bounded loop ends (its start plus its bound), null for an open one, which ends with a bare /loop. `partial`: the
// session's first read began after the loop did, so its runs and cost are counted from that read.
export function loopOn(state, name, ws) {
  const sessions = state && state.sessions && typeof state.sessions === 'object' ? Object.values(state.sessions) : [];
  let best = null;
  for (const s of sessions) {
    const l = s && s.lp;
    if (!l || l.end != null || s.live === false || s.label !== name || s.ws !== ws) continue;
    if (!best || l.started > best.lp.started) best = s;
  }
  if (!best) return null;
  const l = best.lp;
  const secs = /^secs:(\d+)$/.exec(l.bound || '');
  return {
    kind: l.kind,
    until: secs ? new Date((l.started + Number(secs[1])) * 1000).toISOString() : null,
    runs: l.runs,
    cost: l.cost,
    partial: best.covered != null && l.started < best.covered,
  };
}

// The state the steward keeps, or an empty one while it has not been written.
export function readLoops(file) {
  if (!existsSync(file)) return {};
  try {
    return JSON.parse(readFileSync(file, 'utf8'));
  } catch {
    return {};
  }
}
