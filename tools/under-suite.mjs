// IS THIS PROCESS UNDER ITS OWN CHECKOUT'S TEST SUITE? The node side of
// lib/common.sh's cel_under_suite, for the test seams a server honours (port
// 0 for the dashboard and pages servers). The environment never says so; the
// kernel does: some ancestor is a bash running, as its script, this checkout's
// own tests/run.sh - located from this file, never from CEL_ROOT. Reads only.
import { readFileSync, readlinkSync, statSync } from 'node:fs';
import { basename, dirname, isAbsolute, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const RUNNER = join(dirname(fileURLToPath(import.meta.url)), '..', 'tests', 'run.sh');

const same = (a, b) => {
  try {
    const x = statSync(a), y = statSync(b);
    return x.dev === y.dev && x.ino === y.ino;
  } catch { return false; }
};

export const underSuite = () => {
  try { statSync(RUNNER); } catch { return false; }
  let pid = process.ppid;
  for (let n = 0; pid > 1 && n < 64; n++) {
    try {
      const argv = readFileSync(`/proc/${pid}/cmdline`, 'utf8').split('\0');
      if (argv.length >= 2 && basename(readlinkSync(`/proc/${pid}/exe`)) === 'bash') {
        const arg = isAbsolute(argv[1]) ? argv[1] : `/proc/${pid}/cwd/${argv[1]}`;
        if (same(arg, RUNNER)) return true;
      }
      const stat = readFileSync(`/proc/${pid}/stat`, 'utf8');
      pid = Number(stat.slice(stat.lastIndexOf(')') + 2).split(' ')[1]);
    } catch { return false; }
  }
  return false;
};

// The port a server listens on: a configured 0 (whatever the kernel hands out)
// stays 0 only under the suite; anywhere else 0 is unset, the fallback.
export const listenPort = (configured, fallback) => (configured === 0 && underSuite() ? 0 : configured || fallback);
