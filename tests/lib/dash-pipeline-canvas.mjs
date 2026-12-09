// The Pipelines screen's Canvas view in a real headless browser, against a
// running dash server and the real `cel` behind it (nothing is faked).
//
//   node dash-pipeline-canvas.mjs <base-url> <ws>/<product> [shot-dir] [--edit]
//
// Opens the product's pipeline at 1280x900, picks the Canvas tab and prints
// one JSON object: the steps, end nodes and rules the canvas draws, whether it
// fits its panel without scrolling sideways, the lowest text contrast on it in
// each color scheme, and any page error. With --edit it then opens review's
// first rule from the keyboard, makes its condition one review cannot meet,
// and reports the problem cel's check puts on that rule; then it opens
// Connect. With a shot dir: canvas-light.png, canvas-dark.png, and with
// --edit canvas-problem.png and canvas-connect.png.
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { findChrome, launchChrome } from './dash-browser.mjs';

const args = process.argv.slice(2);
const edit = args.includes('--edit');
const [base, target, shotDir] = args.filter((a) => a !== '--edit');
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const KEYS = { Enter: 13 };

const main = async () => {
  const bin = process.env.CEL_TEST_CHROME || findChrome();
  if (!bin) { console.log(JSON.stringify({ skip: 'no headless chrome on this box' })); return; }
  const { chrome, port } = await launchChrome(bin, ['--window-size=1280,900']);
  const out = { errors: [] };
  try {
    const page = (await (await fetch(`http://127.0.0.1:${port}/json/list`)).json()).find((t) => t.type === 'page');
    const ws = new WebSocket(page.webSocketDebuggerUrl);
    await new Promise((r, j) => { ws.onopen = r; ws.onerror = j; });
    let seq = 0; const waiting = new Map();
    const send = (method, params = {}) => new Promise((r) => { const id = ++seq; waiting.set(id, r); ws.send(JSON.stringify({ id, method, params })); });
    ws.onmessage = (m) => {
      const d = JSON.parse(m.data);
      if (d.id && waiting.has(d.id)) { waiting.get(d.id)(d); waiting.delete(d.id); return; }
      if (d.method === 'Runtime.exceptionThrown') out.errors.push(d.params.exceptionDetails.text);
    };
    await send('Page.enable'); await send('Runtime.enable');
    await send('Emulation.setDeviceMetricsOverride', { width: 1280, height: 900, deviceScaleFactor: 1, mobile: false });
    const ev = async (expr) => (await send('Runtime.evaluate', { expression: expr, returnByValue: true, awaitPromise: true })).result.result.value;
    const until = async (expr, ms = 20000) => { const t = Date.now(); while (Date.now() - t < ms) { if (await ev(`!!(${expr})`)) return true; await sleep(100); } return false; };
    const key = async (k) => {
      await send('Input.dispatchKeyEvent', { type: 'keyDown', key: k, code: k, windowsVirtualKeyCode: KEYS[k], ...(k === 'Enter' ? { text: '\r' } : {}) });
      await send('Input.dispatchKeyEvent', { type: 'keyUp', key: k, code: k, windowsVirtualKeyCode: KEYS[k] });
      await sleep(200);
    };
    const shot = async (name) => {
      if (!shotDir) return;
      const { width, height } = (await send('Page.getLayoutMetrics')).result.cssContentSize;
      const r = await send('Page.captureScreenshot', { format: 'png', clip: { x: 0, y: 0, width, height, scale: 1 }, captureBeyondViewport: true });
      writeFileSync(join(shotDir, name), Buffer.from(r.result.data, 'base64'));
    };
    const surface = `document.querySelector('[data-slot=pipeline-canvas]')`;
    const items = `[...${surface}.querySelectorAll('[data-slot=pipeline-canvas-item]')]`;
    const chip = (k) => `${surface}.querySelector('[data-key=${JSON.stringify(JSON.stringify(k)).slice(1, -1)}]')`;
    // the lowest contrast of any text on the canvas against what it sits on,
    // read from the painted colors (a 1px canvas resolves oklch and light-dark)
    const contrast = () => ev(`(() => {
      const c = document.createElement('canvas').getContext('2d', { willReadFrequently: true });
      const rgb = (css) => { c.clearRect(0, 0, 1, 1); c.fillStyle = '#000'; c.fillStyle = css; c.fillRect(0, 0, 1, 1); return [...c.getImageData(0, 0, 1, 1).data].slice(0, 3); };
      const lum = (v) => { const [r, g, b] = v.map((x) => { x /= 255; return x <= 0.03928 ? x / 12.92 : ((x + 0.055) / 1.055) ** 2.4; }); return 0.2126 * r + 0.7152 * g + 0.0722 * b; };
      const bg = (el) => { for (let e = el; e; e = e.parentElement) { const b = getComputedStyle(e).backgroundColor; if (b && !/rgba\\(0, 0, 0, 0\\)|transparent/.test(b)) return b; } return getComputedStyle(document.body).backgroundColor; };
      let low = 99, where = '';
      for (const el of ${surface}.querySelectorAll('[data-slot=pipeline-canvas-item] span:not(.vh), [data-slot=pipeline-canvas-item] code')) {
        const a = lum(rgb(getComputedStyle(el).color)), b = lum(rgb(bg(el)));
        const r = (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05);
        if (r < low) { low = r; where = el.closest('[data-slot=pipeline-canvas-item]').getAttribute('aria-label') + ' / ' + el.className; }
      }
      return { low: Math.round(low * 100) / 100, where };
    })()`);

    await send('Page.navigate', { url: `${base}/pipelines?pipeline=${encodeURIComponent(target)}` });
    out.loaded = await until(`document.querySelector('h1')?.textContent === ${JSON.stringify(`${target.split("/")[1]} pipeline`)} && [...document.querySelectorAll('[role=tab]')].find((t) => t.textContent === 'Canvas')`);
    await ev(`[...document.querySelectorAll('[role=tab]')].find((t) => t.textContent === 'Canvas').click()`);
    out.canvas = await until(`${surface} && ${items}.length`);
    await sleep(400);
    out.name = await ev(`${surface}.getAttribute('aria-label')`);
    const labels = await ev(`${items}.map((b) => b.getAttribute('aria-label'))`);
    out.steps = labels.filter((l) => l.startsWith('Step '));
    out.ends = labels.filter((l) => l.startsWith('End: '));
    out.rules = await ev(`${items}.filter((b) => b.dataset.key.includes('.next[')).map((b) => b.getAttribute('aria-label'))`);
    out.implicit = await ev(`${items}.filter((b) => b.hasAttribute('data-implicit')).length`);
    out.fits = await ev(`(() => { const s = document.querySelector('.cv-scroll'); return s.scrollWidth <= s.clientWidth || s.scrollWidth + ' wide in ' + s.clientWidth; })()`);
    out.contrast = {};
    for (const scheme of ['light', 'dark']) {
      await send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: scheme }] });
      await sleep(300);
      out.contrast[scheme] = await contrast();
      await shot(`canvas-${scheme}.png`);
    }
    await send('Emulation.setEmulatedMedia', { features: [] });
    if (edit) {
      const rule = chip('steps.review.next[0]');
      await ev(`${rule}.focus()`);
      await key('Enter');
      out.dialog = await until(`document.querySelector('[role=dialog]')`) && await ev(`document.querySelector('[role=dialog] [data-slot=dialog-title]').textContent`);
      await ev(`(() => { const i = [...document.querySelectorAll('[role=dialog] input')].find((x) => x.labels[0]?.textContent === 'Condition'); i.focus(); i.select(); })()`);
      await send('Input.insertText', { text: 'verdict=maybe' });
      await key('Enter');
      await until(`!document.querySelector('[role=dialog]')`);
      out.focusBack = await ev(`document.activeElement?.dataset.key ?? ''`);
      out.invalid = await until(`${rule}?.hasAttribute('data-invalid')`);
      out.problem = await ev(`(() => { const d = ${rule}.getAttribute('aria-describedby'); return d ? document.getElementById(d).textContent : ''; })()`);
      out.status = await ev(`document.querySelector('.notice[role=status]').textContent`);
      await shot('canvas-problem.png');
      await ev(`[...document.querySelectorAll('[data-slot=toolbar-button]')].find((b) => b.textContent === 'Connect').click()`);
      await until(`document.querySelector('[role=dialog]')`);
      await sleep(400);
      out.connect = await ev(`document.querySelector('[role=dialog] [data-slot=dialog-title]').textContent`);
      await shot('canvas-connect.png');
    }
  } finally { chrome.kill('SIGKILL'); }
  console.log(JSON.stringify(out));
};
main().catch((e) => { console.log(JSON.stringify({ errors: [String(e && e.stack || e)] })); process.exitCode = 1; });
