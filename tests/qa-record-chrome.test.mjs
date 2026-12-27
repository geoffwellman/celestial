// The recorder's Chrome ends with the recorder. Real headless Chrome (sandbox: the recorder's own tests run it), no page of
// the product: a server that never answers keeps a recording capturing, then the recorder is stopped by TERM. A Chrome the
// recorder or a script started must not be left running. Both tests look for processes by their own scratch path or group.
import assert from 'node:assert/strict';
import test from 'node:test';
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { findChrome } from '../tools/qa-record/chrome.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const recorder = join(here, '..', 'tools', 'qa-record', 'record.mjs');
const chromeModule = join(here, '..', 'tools', 'qa-record', 'chrome.mjs');
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// The pids whose command line names `text` (an empty command line is a zombie and is not counted).
const processesNaming = (text) => readdirSync('/proc').filter((d) => /^\d+$/.test(d)).filter((d) => {
  try { return readFileSync(`/proc/${d}/cmdline`, 'utf8').split('\0').join(' ').includes(text); } catch { return false; }
});
const until = async (ms, check) => {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { if (await check()) return true; await sleep(200); }
  return false;
};
const groupAlive = (pgid) => { try { process.kill(-pgid, 0); return true; } catch { return false; } };

test('a recording stopped by TERM while Chrome captures leaves no Chrome, profile or scratch folder behind', async (t) => {
  if (!findChrome()) { console.log('SKIP (not proof): no headless Chrome on this box, so the recorder was not run with one'); t.skip(); return; }
  const scratch = mkdtempSync(join(tmpdir(), 'b280-chrome-'));
  const server = createServer(() => { /* never answers: the recording keeps capturing */ });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const url = `http://127.0.0.1:${server.address().port}/`;
  const cfg = join(scratch, 'cfg.json');
  writeFileSync(cfg, JSON.stringify({ shots: join(scratch, 'shots'), tag: '0123456789ab', seconds: 1, width: 400, height: 300,
    pages: [{ name: 'home', before: url, after: url }] }));
  const child = spawn(process.execPath, [recorder, cfg], { env: { ...process.env, CEL_QA_SCRATCH: scratch }, stdio: 'ignore' });
  const exited = new Promise((r) => child.once('exit', r));
  try {
    const running = await until(60000, () => processesNaming(scratch).some((p) => readFileSync(`/proc/${p}/cmdline`, 'utf8').includes('--remote-debugging-port')));
    assert.ok(running, 'Chrome started by the recording');
    child.kill('SIGTERM');
    await exited;
    const gone = await until(20000, () => processesNaming(scratch).length === 0);
    assert.deepEqual(processesNaming(scratch).map((p) => readFileSync(`/proc/${p}/cmdline`, 'utf8').split('\0').join(' ').slice(0, 120)), [],
      'nothing started by the recording is left after TERM');
    assert.ok(gone);
  } finally {
    child.kill('SIGKILL');
    server.close();
    for (const p of processesNaming(scratch)) { try { process.kill(Number(p), 'SIGKILL'); } catch { /* gone */ } }
    rmSync(scratch, { recursive: true, force: true });
  }
});

test('a script that starts Chrome and then exits leaves no Chrome group behind', async (t) => {
  if (!findChrome()) { console.log('SKIP (not proof): no headless Chrome on this box, so no Chrome was started'); t.skip(); return; }
  const scratch = mkdtempSync(join(tmpdir(), 'b280-chrome-exit-'));
  const script = join(scratch, 'probe.mjs');
  writeFileSync(script, `import { findChrome, launchChrome } from ${JSON.stringify(chromeModule)};
const { chrome } = await launchChrome(findChrome(), [], { detached: true });
console.log(String(chrome.pid));
process.exit(0);
`);
  try {
    const out = await new Promise((resolve, reject) => {
      const p = spawn(process.execPath, [script], { stdio: ['ignore', 'pipe', 'ignore'] });
      let s = '';
      p.stdout.on('data', (d) => { s += d; });
      p.once('error', reject);
      p.once('exit', () => resolve(s.trim()));
    });
    const pgid = Number(out);
    assert.ok(Number.isInteger(pgid) && pgid > 0, `the script printed Chrome's pid: ${out}`);
    const gone = await until(15000, () => !groupAlive(pgid));
    assert.ok(gone, 'the Chrome group ended with the script');
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }
});
