// Headless Chrome for Celestial's own browser work: find a Chrome on this box, launch it with a DevTools port, and
// talk to a page over the DevTools protocol with node's own WebSocket - no test or runtime dependency. The QA
// recording (tools/qa-record/record.mjs) and the dashboard's browser tests (tests/lib/dash-browser.mjs and the
// scripts beside it) all drive Chrome through this one launcher.
import { spawn, execSync } from 'node:child_process';
import { existsSync, mkdtempSync, readFileSync, readdirSync, rmSync } from 'node:fs';
import { tmpdir, homedir } from 'node:os';
import { join } from 'node:path';

export const findChrome = () => {
  const c = [process.env.CEL_TEST_CHROME];
  // the tools' real home (tests/run.sh): a test's HOME is its own scratch directory
  const home = process.env.CEL_TEST_TOOLS_HOME || homedir();
  // puppeteer's own download (omp keeps one), newest first
  const pp = join(home, '.omp/puppeteer/chrome');
  if (existsSync(pp)) for (const d of readdirSync(pp).sort().reverse()) c.push(join(pp, d, 'chrome-linux64/chrome'));
  const pw = join(home, '.cache/ms-playwright');
  if (existsSync(pw)) {
    for (const d of readdirSync(pw).sort().reverse()) {
      c.push(join(pw, d, 'chrome-linux/headless_shell'), join(pw, d, 'chrome-headless-shell-linux64/chrome-headless-shell'),
        join(pw, d, 'chrome-linux64/chrome'), join(pw, d, 'chrome-linux/chrome'));
    }
  }
  for (const n of ['google-chrome', 'google-chrome-stable', 'chromium', 'chromium-browser']) {
    try { c.push(execSync(`command -v ${n}`, { stdio: ['ignore', 'pipe', 'ignore'] }).toString().trim()); } catch { /* absent */ }
  }
  return c.find((p) => p && existsSync(p)) || '';
};

export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// Under the parallel runner Chrome can take well over 10 s to write
// DevToolsActivePort. Wait a generous, bounded time (CEL_TEST_CHROME_WAIT_MS,
// default 60 s), retry the launch once, and on failure show Chrome's stderr.
export const chromeWaitMs = () => Number(process.env.CEL_TEST_CHROME_WAIT_MS) || 60000;

// Every profile this process made goes when it ends, whichever caller launched it: a probe that kills Chrome and
// returns never removes its own profile, and that folder would otherwise stay in the scratch folder for a day.
const profiles = new Set();
// A removal that fails (Chrome still writing into it: ENOTEMPTY) is left for cel gc, never thrown: a throw here
// would turn a finished run into a failed one.
process.once('exit', () => {
  for (const p of profiles) {
    try { rmSync(p, { recursive: true, force: true }); } catch { /* cel gc removes what is left */ }
  }
});

// Every Chrome this process started and has not ended: a process that ends (on exit, or a stop that calls stopAllChrome) kills
// their groups, so a Chrome launched while its script is killed cannot outlive the script. A signal the process does not
// handle ends it without an 'exit' event, so the recorder (record.mjs) calls stopAllChrome on TERM, INT and HUP itself.
const running = new Set();
const killChrome = (chrome) => {
  try { process.kill(chrome.spawnargs ? -chrome.pid : chrome.pid, 'SIGKILL'); } catch { /* already gone */ }
};
export const stopAllChrome = () => {
  for (const chrome of running) killChrome(chrome);
  running.clear();
};
process.once('exit', stopAllChrome);

// detached: Chrome leads its own process group, so a caller that must end all of it (the QA recording) kills the group.
export const launchChrome = async (bin, extra = [], { waitMs = chromeWaitMs(), tries = 2, detached = false } = {}) => {
  const tails = [];
  for (let attempt = 1; attempt <= tries; attempt++) {
    const prof = mkdtempSync(join(tmpdir(), 'cel-chrome-'));
    profiles.add(prof);
    const chrome = spawn(bin, ['--headless', '--no-sandbox', '--disable-gpu', '--remote-debugging-port=0',
      `--user-data-dir=${prof}`, ...extra, 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'], detached });
    running.add(chrome);
    chrome.once('exit', () => running.delete(chrome));
    let err = '';
    chrome.stderr.on('data', (d) => { err = (err + d).slice(-4000); });
    let exited = false;
    chrome.on('exit', () => { exited = true; });
    chrome.on('error', (e) => { err += String(e); exited = true; });
    let port = '';
    const t0 = Date.now();
    while (!port && !exited && Date.now() - t0 < waitMs) {
      await sleep(100);
      try { port = readFileSync(join(prof, 'DevToolsActivePort'), 'utf8').split('\n')[0]; } catch { /* not yet */ }
    }
    if (port) return { chrome, prof, port };
    killChrome(chrome);
    rmSync(prof, { recursive: true, force: true });
    tails.push(`attempt ${attempt} (${Date.now() - t0} ms):\n${err.split('\n').slice(-20).join('\n')}`);
  }
  throw new Error(`chrome never opened its debugging port (waited ${waitMs} ms x${tries})\n--- chrome stderr tail ---\n${tails.join('\n')}`);
};

// One DevTools connection to a page. send(method, params) resolves with the protocol's result and rejects with its
// error; on(event, fn) hears the page's events; close() ends the socket.
export const cdpConnect = async (wsUrl) => {
  const ws = new WebSocket(wsUrl);
  await new Promise((r, j) => { ws.onopen = r; ws.onerror = () => j(new Error('cannot reach the page over the DevTools socket')); });
  let seq = 0;
  const pending = new Map();
  const handlers = new Map();
  ws.onmessage = (m) => {
    const d = JSON.parse(m.data);
    if (d.id && pending.has(d.id)) {
      const { resolve, reject } = pending.get(d.id);
      pending.delete(d.id);
      if (d.error) reject(new Error(`${d.error.message}`)); else resolve(d.result || {});
      return;
    }
    for (const h of handlers.get(d.method) || []) h(d.params || {});
  };
  return {
    send: (method, params = {}) => new Promise((resolve, reject) => {
      const id = ++seq;
      pending.set(id, { resolve, reject });
      ws.send(JSON.stringify({ id, method, params }));
    }),
    on: (method, fn) => { handlers.set(method, [...(handlers.get(method) || []), fn]); },
    close: () => ws.close(),
  };
};
