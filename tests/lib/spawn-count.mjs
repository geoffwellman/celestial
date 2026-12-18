// Preloaded into a test dashboard (NODE_OPTIONS=--import=this file, with CEL_SPAWN_LOG=<file>):
// every child the server starts - execFile, exec, spawn, and the sync forms - adds one line to the
// log, "<epoch ms> <command> <first args>". A test counts the lines over a window. The server's own
// code is unchanged, so the count holds whichever way a feed starts its reads.
import cp, { } from 'node:child_process';
import { syncBuiltinESMExports } from 'node:module';
import { appendFileSync } from 'node:fs';

const log = process.env.CEL_SPAWN_LOG;
if (log) {
  const note = (cmd, args) => {
    const rest = Array.isArray(args) ? args.slice(0, 3).map((a) => String(a).replace(/\s+/g, ' ').slice(0, 60)).join(' ') : '';
    try { appendFileSync(log, `${Date.now()} ${String(cmd).slice(0, 80)} ${rest}\n`); } catch { /* a lost line only lowers the count */ }
  };
  for (const name of ['execFile', 'spawn', 'execFileSync', 'spawnSync', 'fork']) {
    const real = cp[name];
    cp[name] = function (cmd, args, ...more) { note(cmd, args); return real.call(this, cmd, args, ...more); };
  }
  for (const name of ['exec', 'execSync']) {
    const real = cp[name];
    cp[name] = function (cmd, ...more) { note(cmd, []); return real.call(this, cmd, ...more); };
  }
  syncBuiltinESMExports();
}
