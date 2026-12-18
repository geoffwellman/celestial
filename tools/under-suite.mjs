// IS THIS PROCESS UNDER ITS OWN CHECKOUT'S TEST SUITE? The node side of
// lib/common.sh's cel_under_suite, for the test seams a server honours (port
// 0 for the dashboard and pages servers). The answer is a token the runner
// hands its processes (CEL_SUITE_GRANT), checked against the file the runner
// keeps in its run directory (<CEL_SUITE_FENCE>/.token) and the runner it
// names (<CEL_SUITE_FENCE>/.runner), which must be this checkout's own
// tests/run.sh - located from this file, never from CEL_ROOT, and a live runner must
// hold a lock on .token (an exclusive flock it keeps for its whole life; files someone wrote
// have no holder). A same-user process that writes the files, holds the lock and exports
// the variables is accepted: it gains nothing that user did not have. Reads only.
import { spawnSync } from 'node:child_process';
import { lstatSync, readFileSync, statSync } from 'node:fs';
import { dirname, isAbsolute, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const RUNNER = join(dirname(fileURLToPath(import.meta.url)), '..', 'tests', 'run.sh');

const same = (a, b) => {
  try {
    const x = statSync(a), y = statSync(b);
    return x.dev === y.dev && x.ino === y.ino;
  } catch { return false; }
};

// Is an exclusive lock held on this file? The probe takes a SHARED lock, which concurrent probes share
// and never collide on, and it fails (200) only while the runner's exclusive lock is there (lib/common.sh
// suite_token_locked). The first flock that can be started answers; PATH's is asked only when the
// system's cannot be started.
const held = file => {
  for (const bin of ['/usr/bin/flock', 'flock']) {
    const r = spawnSync(bin, ['-s', '-n', '-E', '200', file, '/bin/true'], { stdio: 'ignore' });
    if (!r.error) return r.status === 200;
  }
  return false;
};

export const underSuite = () => {
  try {
    const token = process.env.CEL_SUITE_GRANT ?? '', fence = process.env.CEL_SUITE_FENCE ?? '';
    if (token.length < 32 || !isAbsolute(fence)) return false;
    statSync(RUNNER);
    const uid = process.geteuid();
    const owned = f => { const s = lstatSync(f); return !s.isSymbolicLink() && s.uid === uid; };
    if (!lstatSync(fence).isDirectory() || !owned(fence)) return false;
    for (const name of ['.token', '.runner']) if (!lstatSync(join(fence, name)).isFile() || !owned(join(fence, name))) return false;
    const want = readFileSync(join(fence, '.token'), 'utf8').replace(/\n+$/, '');
    const named = readFileSync(join(fence, '.runner'), 'utf8').replace(/\n+$/, '');
    if (want !== token || !same(named, RUNNER)) return false;
    return held(join(fence, '.token'));
  } catch { return false; }
};

// The port a server listens on: a configured 0 (whatever the kernel hands out)
// stays 0 only under the suite; anywhere else 0 is unset, the fallback.
export const listenPort = (configured, fallback) => (configured === 0 && underSuite() ? 0 : configured || fallback);
