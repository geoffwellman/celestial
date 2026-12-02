import fs from 'node:fs';
import path from 'node:path';

// The inbox watcher shapes a release has run, so retire.mjs can recognise a
// watcher started by any release that may still have one running. Never
// remove a shape or a program while a watcher of it may still be alive: an
// agent keeps the watcher it started until it restarts.
//
// bash (v0.4.0 until R2): argv `bash <root>/bin/cel inbox watch <options>`,
// with tail, jq and line-loop/poller subshell children. Its jq child runs one
// of the programs below, listed as the sha256 of its exact text (the jq argv
// element); anything else is an unknown child. lib/inbox.sh no longer holds
// the program, so this list is the only record of it.
export const INBOX_WATCH_PROGRAMS = new Set([
  // v0.4.0 (#136) through v0.5.0, and main until #285.
  '2fd6c5132bc28d767b9967af54030e9b668127e961a4bd9f2c8f64af0f2859c7',
  // main since #285 until R2: adds the route's people ("r:" field).
  '12aaae3c2d3fe3468adcab4844b69d8a2145abd8c7302ee53c39f11c56198c3a',
]);

// Rust (R2 on): ONE process with no children. bin/cel `exec`s the installed
// runtime, so argv is `<data>/cel/bin/current/cel inbox watch <options>` and
// the kernel's exe is that runtime's own file, `<data>/cel/bin/<commit>/cel`
// (lib/rt.sh rt_bin_dir, rt_install). The exe must be that file: a process
// merely named like the watcher (`exec -a`) is not one. It has no children:
// a process under it is unknown.
export const RUST_INBOX_WATCHER = Object.freeze({ argv0: path.join('current', 'cel'), exe: /^[0-9a-f]{40}(?:[0-9a-f]{24})?$/ });

function rustWatcherBinary(argv0, exe) {
  if (typeof argv0 !== 'string' || typeof exe !== 'string' || !path.isAbsolute(argv0) || path.normalize(argv0) !== argv0) return false;
  const base = path.dirname(path.dirname(argv0));
  if (argv0 !== path.join(base, RUST_INBOX_WATCHER.argv0)) return false;
  const commit = path.basename(path.dirname(exe));
  if (!RUST_INBOX_WATCHER.exe.test(commit)) return false;
  try { return exe === path.join(fs.realpathSync(base), commit, 'cel'); } catch { return false; }
}

// The watcher shape of process p ({ argv, exe }) of the launch rooted at
// rootPath, with its options (everything after `inbox watch`), or null.
export function inboxWatchShape(p, rootPath) {
  const a = p.argv;
  if (a.length >= 6 && path.basename(a[0] || '') === 'bash' && a[1] === path.join(rootPath, 'bin/cel') && a[2] === 'inbox' && a[3] === 'watch') return { shape: 'bash', options: a.slice(4) };
  if (a.length >= 5 && a[1] === 'inbox' && a[2] === 'watch' && rustWatcherBinary(a[0], p.exe)) return { shape: 'rust', options: a.slice(3) };
  return null;
}
