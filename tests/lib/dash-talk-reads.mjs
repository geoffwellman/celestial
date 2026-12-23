// A talk whose voice makes three reads in one turn, in a real headless browser
// with Chrome's fake microphone (tests/dash-talk-browser.test.sh): the page is
// the real dash app with Talk on, and its voice session is the stand-in's
// websocket in "reads" mode (tests/lib/talk-voice-standin.mjs). The owner's
// fake microphone starts the turn; the stand-in asks three reads, each in a
// message of its own, and records every reply the page sends back.
//
//   node dash-talk-reads.mjs <base-url> <stand-in-base-url>
//
// Prints one JSON object: the reads the stand-in asked (with their times), the
// replies it received (with their times and the call ids in each), the
// answered count of the first reply, the lines the page showed, and how many
// of them carry the voice's answer. Or {skip} when the box has no headless
// Chrome.
import { findChrome, launchChrome } from './dash-browser.mjs';

const [base, standin] = process.argv.slice(2);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const ANSWER = 'Here is what the reads found.';

const main = async () => {
  const bin = process.env.CEL_TEST_CHROME || findChrome();
  if (!bin) { console.log(JSON.stringify({ skip: 'no headless chrome on this box' })); return; }
  const { chrome, port } = await launchChrome(bin, ['--window-size=1280,900',
    '--use-fake-device-for-media-stream', '--use-fake-ui-for-media-stream', '--autoplay-policy=no-user-gesture-required']);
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
    const ev = async (expr) => (await send('Runtime.evaluate', { expression: expr, returnByValue: true, awaitPromise: true })).result.result.value;
    const until = async (expr, ms = 30000) => {
      const t = Date.now();
      while (Date.now() - t < ms) { if (await ev(`!!(${expr})`)) return true; await sleep(100); }
      return false;
    };
    // a real press, where the element is: the page sees a person's click
    const click = async (expr) => {
      const at = await ev(`(() => { const e = ${expr}; if (!e) return null; e.scrollIntoView({ block: 'center' });
        const b = e.getBoundingClientRect(); return { x: b.left + b.width / 2, y: b.top + b.height / 2 }; })()`);
      if (!at) throw new Error(`nothing to click: ${expr}`);
      for (const type of ['mousePressed', 'mouseReleased']) await send('Input.dispatchMouseEvent', { type, x: at.x, y: at.y, button: 'left', clickCount: 1 });
    };
    // a button by its accessible name: its label when it has one, else its text
    const button = (name) => `[...document.querySelectorAll('#main button')].find((b) => (b.getAttribute('aria-label') ?? b.textContent.trim()) === ${JSON.stringify(name)} && !b.disabled)`;
    const voice = async () => (await (await fetch(`${standin}/control/state`)).json()).talks[0];

    await send('Page.navigate', { url: `${base}/talk?ws=alpha` });
    if (!(await until(button('Talk to widget-lead')))) throw new Error('the widget-lead row Talk was never offered');
    await click(button('Talk to widget-lead'));
    // the three reads are asked and the first reply is in; the page's later
    // replies, if it sends any, would follow within a second or so
    const asked = await (async () => {
      const t = Date.now();
      while (Date.now() - t < 30000) {
        const r = ((await voice()) || {}).reads;
        if (r && r.calls.length === 3 && r.replies.length >= 1) return true;
        await sleep(100);
      }
      return false;
    })();
    if (!asked) throw new Error(`the voice's reads never came back: ${JSON.stringify((await voice()) || null)} state: ${await ev(`document.querySelector('section[aria-label="Talk session"] [role=status]')?.textContent ?? "no session bar"`)}`);
    await sleep(1500);
    const reads = (await voice()).reads;
    out.audioAfter = (await voice()).audio;
    const lines = await ev(`[...document.querySelectorAll('.tk-lines li')].map((l) => l.textContent)`);
    out.calls = reads.calls;
    out.replies = reads.replies;
    out.answered = reads.replies.length ? reads.replies[0].answered : null;
    out.lines = lines;
    out.said = lines.join('\n').split(ANSWER).length - 1;
  } finally {
    // as dash-talk-browser.mjs: the profile folder goes with the run's temp dir
    chrome.kill('SIGKILL');
  }
  console.log(JSON.stringify(out));
};
main().catch((e) => { console.log(JSON.stringify({ errors: [String(e && e.stack || e)] })); process.exit(1); });
