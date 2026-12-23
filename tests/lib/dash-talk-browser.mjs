// A talk on the dashboard app in a real headless browser, with Chrome's fake
// microphone: it goes on across screens, back and forward and a dropped
// connection, the session control is on each screen, End really switches the
// microphone off, and a page left for good sends the talk's end with it.
//
//   node dash-talk-browser.mjs <base-url> <stand-in-base-url> [shot-dir]
//
// The page is served by the real dash server with Talk on, and its voice
// session is the stand-in's websocket (tests/lib/talk-voice-standin.mjs),
// which says a numbered line every 200 ms and counts the audio it is sent.
// Prints one JSON object of what the page and the stand-in showed at each
// step, or {skip} when the box has no headless Chrome. With a shot dir, the
// session control on two screens is saved there as PNGs.
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { findChrome, launchChrome } from './dash-browser.mjs';

const [base, standin, shotDir] = process.argv.slice(2);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const RECONNECTING = 'The connection to the voice dropped; reconnecting.';

// Every microphone track and audio context the page opens, kept where the
// test can read their state after the talk has let them go. THE PAGE IS TOLD IT IS ONLINE: the
// fence's network namespace has no address but loopback, which Chromium reads as offline
// (navigator.onLine is false, and CDP's offline emulation cannot undo that). A page that reads
// itself offline does not ask the dashboard for a way back in after a drop (talkSession.tsx,
// resume), so the talk ends with the drop. Every connection this talk makes is on loopback.
const WATCH = `(() => {
  const tracks = [], contexts = [];
  const md = navigator.mediaDevices;
  if (md) {
    const open = md.getUserMedia.bind(md);
    md.getUserMedia = async (c) => { const s = await open(c); tracks.push(...s.getTracks()); return s; };
  }
  const Real = window.AudioContext;
  window.AudioContext = class extends Real { constructor(...a) { super(...a); contexts.push(this); } };
  window.__mic = () => ({ tracks: tracks.map((t) => t.readyState), contexts: contexts.map((c) => c.state) });
  Object.defineProperty(Navigator.prototype, 'onLine', { get() { return true; }, configurable: true });
})()`;

const main = async () => {
  const bin = process.env.CEL_TEST_CHROME || findChrome();
  if (!bin) { console.log(JSON.stringify({ skip: 'no headless chrome on this box' })); return; }
  const { chrome, port } = await launchChrome(bin, ['--window-size=1280,900',
    '--use-fake-device-for-media-stream', '--use-fake-ui-for-media-stream', '--autoplay-policy=no-user-gesture-required']);
  const out = { errors: [], screens: [] };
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
    await send('Page.addScriptToEvaluateOnNewDocument', { source: WATCH });
    const ev = async (expr) => (await send('Runtime.evaluate', { expression: expr, returnByValue: true, awaitPromise: true })).result.result.value;
    const until = async (expr, ms = 30000) => { const t = Date.now(); while (Date.now() - t < ms) { if (await ev(`!!(${expr})`)) return true; await sleep(100); } return false; };
    // a real press, where the element is: the page sees a person's click
    const click = async (expr) => {
      const at = await ev(`(() => { const e = ${expr}; if (!e) return null; e.scrollIntoView({ block: 'center' });
        const b = e.getBoundingClientRect(); return { x: b.left + b.width / 2, y: b.top + b.height / 2 }; })()`);
      if (!at) throw new Error(`nothing to click: ${expr}`);
      for (const type of ['mousePressed', 'mouseReleased']) await send('Input.dispatchMouseEvent', { type, x: at.x, y: at.y, button: 'left', clickCount: 1 });
    };
    const shot = async (name) => {
      if (!shotDir) return;
      await ev('window.scrollTo(0, 0)');
      const r = await send('Page.captureScreenshot', { format: 'png' });
      writeFileSync(join(shotDir, name), Buffer.from(r.result.data, 'base64'));
    };
    const voice = async () => (await fetch(`${standin}/control/state`)).json();
    // widget's talks, as the server lists them
    const served = async () => (await (await fetch(`${base}/api/talk/status?ws=alpha`)).json()).products.find((p) => p.name === 'widget').talks;
    const BAR = `document.querySelector('section[aria-label="Talk session"]')`;
    const STATE = `(${BAR} && ${BAR}.querySelector('[role=status]').textContent)`;
    // a button by its accessible name: its label when it has one, else its text
    const button = (name) => `[...document.querySelectorAll('#main button')].find((b) => (b.getAttribute('aria-label') ?? b.textContent.trim()) === ${JSON.stringify(name)} && !b.disabled)`;
    const nav = (label) => `[...document.querySelectorAll('nav a')].find((a) => a.textContent.trim().startsWith(${JSON.stringify(label)}))`;
    const said = () => ev(`[...document.querySelectorAll('.tk-lines li')].map((l) => l.textContent)`);
    const listening = () => until(`String(${STATE}).startsWith('Listening: talking with widget-lead')`);
    const path = () => ev('location.pathname');
    // what a screen shows of the talk, and what the voice has of it by then
    const look = async () => {
      const v = await voice();
      return {
        path: await path(), h1: await ev(`document.querySelector('#main h1').textContent`), state: await ev(STATE),
        mic: await ev(`!!${BAR} && ${BAR}.textContent.includes('Microphone on')`),
        end: await ev(`!!${BAR} && !!${BAR}.querySelector('button[aria-label="End talk with widget-lead"]')`),
        toTalk: await ev(`${BAR} && [...${BAR}.querySelectorAll('a')].map((a) => a.textContent + ' ' + a.getAttribute('href')).join()`),
        sessions: (await served()).length, talks: v.talks.length, lines: v.talks[0].lines, audio: v.talks[0].audio, connections: v.talks[0].connections,
      };
    };
    // the rail's link, then the screen's heading
    const go = async (link, heading = link) => {
      await click(nav(link));
      if (!(await until(`document.querySelector('#main h1') && document.querySelector('#main h1').textContent === ${JSON.stringify(heading)}`))) throw new Error(`the ${heading} screen never showed`);
      // long enough for the voice to say more and the microphone to send more
      await sleep(700);
      out.screens.push(await look());
    };
    const travel = async (step, to) => {
      await ev(step);
      if (!(await until(`location.pathname === ${JSON.stringify(to)}`))) throw new Error(`${step} never reached ${to}`);
      await sleep(300);
    };
    const start = async () => {
      if (!(await until(button('Talk to widget-lead')))) throw new Error('the widget-lead row Talk was never offered');
      await click(button('Talk to widget-lead'));
      if (!(await listening())) throw new Error(`the talk never went live: ${await ev(STATE)}`);
      if (!(await until(`document.querySelectorAll('.tk-lines li').length >= 2`))) throw new Error('nothing was transcribed');
    };

    // ---- one talk, across the screens
    await send('Page.navigate', { url: `${base}/talk?ws=alpha` });
    await start();
    out.started = await look();
    out.micLive = await ev('window.__mic()');
    await go('Backlog');
    await shot('talk-control-backlog.png');
    await go('Inbox');
    await shot('talk-control-decisions.png');
    await go('Home');
    await travel('history.back()', '/inbox');
    await travel('history.back()', '/backlog');
    await travel('history.forward()', '/inbox');
    out.afterHistory = await look();

    // ---- its connection is cut, and it is picked up as the same talk
    await ev(`(() => { window.__states = []; const s = ${BAR}.querySelector('[role=status]');
      new MutationObserver(() => window.__states.push(s.textContent)).observe(s, { childList: true, characterData: true, subtree: true }); })()`);
    const before = (await voice()).talks[0].lines;
    await fetch(`${standin}/control/drop`, { method: 'POST' });
    const back = await until(`window.__states.includes(${JSON.stringify(RECONNECTING)}) && String(${STATE}).startsWith('Listening')`);
    await sleep(700);
    const v = await voice();
    out.dropped = { back, states: await ev('window.__states'), talks: v.talks.length, connections: v.talks[0].connections, linesBefore: before, linesAfter: v.talks[0].lines, mic: await ev('window.__mic()') };

    // ---- back on the Talk screen: the one transcript, whole
    await go('Talk');
    const lines = await said();
    out.transcript = { count: lines.length, first: lines[0], last: lines[lines.length - 1],
      numbers: lines.map((l) => Number((/line (\d+)\./.exec(l) || [])[1])) };

    // ---- End, from another screen's session control: the microphone is off
    await go('Backlog');
    await click(`${BAR}.querySelector('button[aria-label="End talk with widget-lead"]')`);
    out.ended = await until(`!${BAR}`);
    out.micEnded = await ev('window.__mic()');
    out.focusAfterEnd = await ev(`document.activeElement === document.querySelector('#main h1')`);

    // ---- a second talk, and the page leaves for good (a link out of the app)
    await click(nav('Talk'));
    await start();
    // the Classic link sits in the rail's Settings, closed until opened
    if (await ev(`document.querySelector('#rail-settings-panel').hidden`)) await click(`document.querySelector('.rail-settings-line')`);
    await until(`!document.querySelector('#rail-settings-panel').hidden`);
    await click(`[...document.querySelectorAll('aside.rail a')].find((a) => a.textContent.trim() === 'Classic dashboard')`);
    out.left = await until(`location.pathname === '/classic'`);
    // the server heard the page's closing word: both talks are ended there
    let talks = [];
    for (let i = 0; i < 100; i++) {
      talks = await served();
      if (talks.length === 2 && talks.every((t) => t.ended)) break;
      await sleep(100);
    }
    out.talks = talks.map((t) => ({ id: t.id, ended: !!t.ended, unended: t.unended, test: t.test, file: t.file }));
    out.voice = (await voice()).talks;
  } finally {
    // Chrome's profile folder is left to the run's own temp dir, which goes
    // with the run (as dash-card-phone.mjs leaves its): the kill only sends
    // the signal, and removing the folder here raced Chrome's processes still
    // writing in it, failing a talk that had passed ("Directory not empty").
    chrome.kill('SIGKILL');
  }
  console.log(JSON.stringify(out));
};
main().catch((e) => { console.log(JSON.stringify({ errors: [String(e && e.stack || e)] })); process.exit(1); });
