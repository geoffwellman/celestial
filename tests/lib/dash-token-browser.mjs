// A dashboard page opened before the dashboard restarted, driven after it.
//
//   node dash-token-browser.mjs <app|classic> <base-url> <go-file>
//
// The page is served by the real dash server with its control token baked in.
// The driver prints OPENED, then waits until <go-file> exists: the test restarts
// the dashboard on the same port meanwhile, so the page holds the token the
// restarted server no longer knows. Then it acts through the page's own code
// and prints one JSON object with what the owner was shown:
//   app      the Pipelines screen's Validate button (the app's sendDraft)
//   classic  the classic page's own post() to /api/v2/act, an unknown action
//            the server answers 400 once the token has been accepted
import { existsSync, rmSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { findChrome, launchChrome } from './dash-browser.mjs';

const [mode, base, go] = process.argv.slice(2);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const run = async () => {
  const bin = process.env.CEL_TEST_CHROME || findChrome();
  if (!bin) { console.log(JSON.stringify({ skip: 'no headless chrome on this box' })); return; }
  const { chrome, prof, port } = await launchChrome(bin, ['--window-size=1200,1000']);
  try {
    const page = (await (await fetch(`http://127.0.0.1:${port}/json/list`)).json()).find((t) => t.type === 'page');
    const ws = new WebSocket(page.webSocketDebuggerUrl);
    await new Promise((r, j) => { ws.onopen = r; ws.onerror = j; });
    let seq = 0;
    const waiting = new Map();
    const send = (method, params = {}) => new Promise((r) => { const id = ++seq; waiting.set(id, r); ws.send(JSON.stringify({ id, method, params })); });
    ws.onmessage = (m) => {
      const d = JSON.parse(m.data);
      if (d.id && waiting.has(d.id)) { waiting.get(d.id)(d); waiting.delete(d.id); }
    };
    await send('Page.enable');
    await send('Runtime.enable');
    const ev = async (expr) => {
      const r = await send('Runtime.evaluate', { expression: expr, returnByValue: true, awaitPromise: true });
      return r.result.result.value;
    };
    const until = async (expr, ms = 20000) => {
      const t = Date.now();
      while (Date.now() - t < ms) {
        if (await ev(`!!(${expr})`)) return true;
        await sleep(100);
      }
      return false;
    };

    const entry = mode === 'classic' ? '/classic' : '/pipelines?ws=sample';
    await send('Page.navigate', { url: base + entry });
    const ready = mode === 'classic'
      ? await until(`typeof post === 'function' && document.readyState === 'complete'`)
      : await until(`[...document.querySelectorAll('button')].some((b) => b.textContent === 'Validate')`);
    if (!ready) { console.log(JSON.stringify({ error: 'the page never showed its controls' })); return; }
    console.log('OPENED');

    const t0 = Date.now();
    while (!existsSync(go) && Date.now() - t0 < 120000) await sleep(100);

    if (mode === 'classic') {
      const r = await ev(`post('/api/v2/act', { action: 'no-such-action', target: '', args: {} })`);
      console.log(JSON.stringify({ mode, ok: r.ok, shown: r.text }));
    } else {
      await ev(`[...document.querySelectorAll('button')].find((b) => b.textContent === 'Validate').click()`);
      await until(`[...document.querySelectorAll('p')].some((p) => /^(Valid: |Not checked: )/.test(p.textContent))`);
      const shown = await ev(`[...document.querySelectorAll('p')].map((p) => p.textContent).find((t) => /^(Valid: |Not checked: )/.test(t)) || ''`);
      console.log(JSON.stringify({ mode, shown }));
    }
    ws.close();
  } finally {
    chrome.kill('SIGKILL');
    rmSync(prof, { recursive: true, force: true });
  }
};

// only as a script: the launcher module is imported by the other browser drivers
if (mode && import.meta.url === pathToFileURL(process.argv[1] || '').href) {
  run().catch((e) => { console.error(e.stack || String(e)); process.exit(1); });
}
