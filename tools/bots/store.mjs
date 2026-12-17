// WHAT A BOT KEEPS BETWEEN RUNS, one folder per bot (docs/bots.md):
//   state.json   the owner's stop, each day's spend, the last findings'
//                fingerprint, the runs (newest last) and the day's cap notice
//   MEMORY.md    the bot's own memory, made once and never written over here
//   reports/     one file per report, newest last
import { mkdirSync, readFileSync, writeFileSync, existsSync, readdirSync, renameSync } from 'node:fs';
import { join } from 'node:path';

const RUNS_KEPT = 200;
export const dayOf = (t) => new Date(t).toISOString().slice(0, 10);

export const openStore = (root, id) => {
  const dir = join(root, id);
  mkdirSync(join(dir, 'reports'), { recursive: true });
  const file = join(dir, 'state.json');
  const read = () => {
    if (!existsSync(file)) return { stopped: false, days: {}, fingerprint: null, runs: [] };
    try { return JSON.parse(readFileSync(file, 'utf8')); } catch { return { stopped: false, days: {}, fingerprint: null, runs: [] }; }
  };
  const write = (s) => { writeFileSync(`${file}.tmp`, JSON.stringify(s, null, 1)); renameSync(`${file}.tmp`, file); };
  const update = (fn) => { const s = read(); fn(s); write(s); return s; };
  const memoryPath = join(dir, 'MEMORY.md');
  return {
    dir,
    state: read,
    update,
    memoryPath,
    memory: () => { if (!existsSync(memoryPath)) writeFileSync(memoryPath, `# ${id} - memory\n\nKeep this short: what you decided, what you learned, what to skip next time.\n`); return readFileSync(memoryPath, 'utf8'); },
    spentOn: (day) => (read().days[day] || { spent: 0 }).spent,
    stop: (on) => update((s) => { s.stopped = !!on; }),
    writeReport: (at, text) => {
      const name = `${at.replace(/[:.]/g, '-')}.md`;
      writeFileSync(join(dir, 'reports', name), text);
      return join(dir, 'reports', name);
    },
    reports: () => readdirSync(join(dir, 'reports')).sort(),
    RUNS_KEPT,
  };
};
