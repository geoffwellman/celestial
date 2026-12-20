// flock(2) locks an open file description. The short flock process inherits
// fd 3 from Node; the lock survives until Node closes its copy (also on death).
// Keep lock files in place: unlinking would let two callers lock different inodes.
import { closeSync, openSync } from 'node:fs';
import { spawnSync } from 'node:child_process';

export function tryLock(path) {
  const fd = openSync(path, 'a', 0o600);
  const r = spawnSync('flock', ['-n', '-E', '75', '3'], { stdio: ['ignore', 'ignore', 'pipe', fd] });
  if (r.status === 0) return () => closeSync(fd);
  closeSync(fd);
  if (r.status === 75) return null;
  throw r.error || new Error(`cannot lock ${path}: ${r.stderr}`);
}
