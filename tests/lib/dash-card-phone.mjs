// One decision card of the dashboard app at phone width, in a real headless
// browser: what its "What happened" shows, line by line, and whether anything
// runs off the side.
//
//   node dash-card-phone.mjs <base-url> <fixture-dir> <decisions-feed.json> [shot.png]
//
// The page is served by the real dash server; its /api/ requests are answered
// from <fixture-dir>, except the decisions feed, which is <decisions-feed.json>
// (one open decision, the card looked at). Prints one JSON object: the card's
// title, the lines of what happened as the browser lays them out, the page's
// and the card's sideways overflow in pixels, and any page error. With a shot
// path, the card is saved there as a PNG.
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { findChrome, launchChrome } from './dash-browser.mjs';

const [base, fixDir, feed, shotPath] = process.argv.slice(2);
const WIDTH = 390, HEIGHT = 844; // a phone, upright
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const main = async () => {
  const bin = process.env.CEL_TEST_CHROME || findChrome();
  if (!bin) { console.log(JSON.stringify({ skip: 'no headless chrome on this box' })); return; }
  const { chrome, port } = await launchChrome(bin, [`--window-size=${WIDTH},${HEIGHT}`]);
  const out = { errors: [] };
  try {
    const page = (await (await fetch(`http://127.0.0.1:${port}/json/list`)).json()).find((t) => t.type === 'page');
    const ws = new WebSocket(page.webSocketDebuggerUrl);
    await new Promise((r, j) => { ws.onopen = r; ws.onerror = j; });
    let seq = 0; const waiting = new Map();
    const send = (method, params = {}) => new Promise((r) => { const id = ++seq; waiting.set(id, r); ws.send(JSON.stringify({ id, method, params })); });
    ws.onmessage = async (m) => {
      const d = JSON.parse(m.data);
      if (d.id && waiting.has(d.id)) { waiting.get(d.id)(d); waiting.delete(d.id); return; }
      if (d.method === 'Runtime.exceptionThrown') out.errors.push(d.params.exceptionDetails.text);
      if (d.method === 'Fetch.requestPaused') {
        const { requestId, request } = d.params;
        const name = new URL(request.url).pathname.replace(/^\/api\/(v2\/)?/, '');
        let body = null;
        try { body = readFileSync(name === 'decisions' ? feed : join(fixDir, name + '.json'), 'utf8'); } catch { /* 404 */ }
        await send('Fetch.fulfillRequest', { requestId, responseCode: body === null ? 404 : 200,
          responseHeaders: [{ name: 'content-type', value: 'application/json' }], body: Buffer.from(body ?? '{}').toString('base64') });
      }
    };
    await send('Fetch.enable', { patterns: [{ urlPattern: '*/api/*', requestStage: 'Request' }] });
    await send('Page.enable'); await send('Runtime.enable');
    await send('Emulation.setDeviceMetricsOverride', { width: WIDTH, height: HEIGHT, deviceScaleFactor: 2, mobile: true });
    const ev = async (expr) => (await send('Runtime.evaluate', { expression: expr, returnByValue: true, awaitPromise: true })).result.result.value;
    const until = async (expr, ms = 15000) => { const t = Date.now(); while (Date.now() - t < ms) { if (await ev(`!!(${expr})`)) return true; await sleep(100); } return false; };
    const card = `document.querySelector('section[aria-label="Selected decision"]')`;
    await send('Page.navigate', { url: base + '/decisions' });
    out.loaded = await until(`${card} && ${card}.querySelector('h2')`);
    await sleep(300);
    out.title = await ev(`${card}.querySelector('h2').textContent`);
    // innerText is the text as laid out: a line break the page shows is a "\n" here, one it folds away is a space
    out.happened = await ev(`${card}.querySelector('.part p').innerText.split('\\n')`);
    out.width = await ev('window.innerWidth');
    out.pageOverflow = await ev('document.documentElement.scrollWidth - document.documentElement.clientWidth');
    out.cardOverflow = await ev(`Math.max(...[${card}, ...${card}.querySelectorAll('*')].map((e) => Math.ceil(e.getBoundingClientRect().right))) - window.innerWidth`);
    if (shotPath) {
      const r = await ev(`(() => { const b = ${card}.getBoundingClientRect(); return { x: 0, y: Math.max(0, b.top + window.scrollY - 8), width: window.innerWidth, height: b.height + 16 }; })()`);
      const s = await send('Page.captureScreenshot', { format: 'png', clip: { ...r, scale: 1 }, captureBeyondViewport: true });
      writeFileSync(shotPath, Buffer.from(s.result.data, 'base64'));
    }
  } finally { chrome.kill('SIGKILL'); }
  console.log(JSON.stringify(out));
};
main().catch((e) => { console.log(JSON.stringify({ errors: [String(e && e.stack || e)] })); process.exit(1); });
