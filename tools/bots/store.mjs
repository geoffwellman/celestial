// WHAT A BOT KEEPS BETWEEN RUNS, one folder per bot (docs/bots.md):
//   state.json   the owner's stop, each day's spend, the last findings'
//                fingerprint, the runs (newest last) and the day's cap notice
//   MEMORY.md    the bot's own memory, made once and never written over here
//   reports/     one file per report, newest last
import { mkdirSync, readFileSync, writeFileSync, existsSync, readdirSync, renameSync, openSync, closeSync, unlinkSync, statSync } from 'node:fs';
import { join } from 'node:path';

const RUNS_KEPT = 200;
// a day is the UTC date: the daily cap resets at 00:00 UTC (docs/bots.md)
export const dayOf = (t) => new Date(t).toISOString().slice(0, 10);

export const openStore = (root, id) => {
  const dir = join(root, id);
  mkdirSync(join(dir, 'reports'), { recursive: true });
  const file = join(dir, 'state.json');
  // A state file that is there but cannot be read is NOT an empty one: it
  // would clear the owner's stop. It throws, and nothing writes over it.
  const read = () => {
    if (!existsSync(file)) return { stopped: false, days: {}, fingerprint: null, runs: [] };
    let s;
    try { s = JSON.parse(readFileSync(file, 'utf8')); } catch (e) { throw Object.assign(new Error(`state unreadable (${file}): ${e.message}`), { code: 'STATE_UNREADABLE' }); }
    if (s === null || typeof s !== 'object' || Array.isArray(s)) throw Object.assign(new Error(`state unreadable (${file}): not a map`), { code: 'STATE_UNREADABLE' });
    return s;
  };
  // one writer at a time per bot: a lock file held for the read-modify-write
  const lock = `${file}.lock`;
  const NAP = new Int32Array(new SharedArrayBuffer(4));
  const locked = (fn) => {
    const until = Date.now() + 10000;
    let fd;
    for (;;) {
      try { fd = openSync(lock, 'wx'); break; } catch (e) {
        if (e.code !== 'EEXIST') throw e;
        try { if (Date.now() - statSync(lock).mtimeMs > 10000) unlinkSync(lock); } catch { /* gone */ }
        if (Date.now() > until) throw new Error(`state busy (${lock})`);
        Atomics.wait(NAP, 0, 0, 5);
      }
    }
    try { return fn(); } finally { closeSync(fd); try { unlinkSync(lock); } catch { /* gone */ } }
  };
  const write = (s) => { const tmp = `${file}.${process.pid}.tmp`; writeFileSync(tmp, JSON.stringify(s, null, 1)); renameSync(tmp, file); };
  const update = (fn) => locked(() => { const s = read(); fn(s); write(s); return s; });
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
