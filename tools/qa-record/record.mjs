// THE QA RECORDING'S CAPTURE (lib/qa-record.sh runs it): the before and after of each changed page as PNG shots, and a
// few seconds of video of the after page, in a real headless Chrome.
//
//   node tools/qa-record/record.mjs <config.json>
//
// config: { shots, tag, seconds, width, height, pages: [{ name, before: url|null, after: url }],
//           signin?: { before: url, after: url, steps: [{ fill, with } | { click } | { wait }], done } }
// Writes into <shots>: <name>-before-<tag>.png, <name>-after-<tag>.png and <name>-<tag>.webm. Prints ONE JSON line:
// { ok: true, pages: [{ name, before, after, video }] } (file names, or null for no before shot) or
// { ok: false, stage, why } - exit 0 and 1 respectively. A page that does not load, answers with an error status or
// renders nothing fails the whole recording, saying which page and why.
//
// WHAT AN OK MEANS: each page loaded (a 2xx or 3xx document) and drew something (text, or a canvas, image, svg or video).
// Nobody judged the pages: this proves they came up, not that they look right.
//
// A SIGN-IN runs once a side, before that side's pages, with the login in CEL_SIGNIN_USER and CEL_SIGNIN_SECRET (never in
// the config, which is a file). The browser then reaches this machine only, whatever proxy the environment names. The
// sign-in itself is never filmed, and no message carries what was typed. A page that shows the secret is not filmed: its
// text, form fields, open shadow roots and frames of its own origin are read, not a canvas, a picture or CSS content.
//
// A STOP (SIGTERM, SIGINT, SIGHUP) kills Chrome's whole process group, the ffmpeg in progress, and removes Chrome's
// profile and the scratch folder, then exits - so a recording cut short by its timeout or a unit stop leaves nothing
// running and no folder behind. (SIGKILL cannot be caught; lib/qa-record.sh's timeout escalates to it only if this
// process ignores TERM.)
import { readFileSync, writeFileSync, mkdtempSync, rmSync } from 'node:fs';
import { execFile } from 'node:child_process';
import { pathToFileURL } from 'node:url';
import { join } from 'node:path';
import { findChrome, launchChrome, cdpConnect, sleep, stopAllChrome } from './chrome.mjs';
import { PAGE_MASK, RULES, literalRules, maskableDuration, pageWords, railSettled } from './mask.mjs';
import { comparePicture, judgeAgainstControl, largestStep, pageGap, wordsDiffer } from './pixels.mjs';

// THE PAGE CLOCK: each document's Date starts at the recording's own moment (cfg.clock, ms, set once by the caller for the
// before, the after and the control; without it, the moment this recording starts) and runs on in real time from there. Both
// sides and the control of one recording share it, and the owner's pictures get it too, so an age of a server time reads
// what it is. The server's own clock is not changed.
export const clockScript = (startMs) => `(() => { const RealDate = Date; const t0 = RealDate.now(); const now = () => ${Math.round(startMs)} + (RealDate.now() - t0); class FixedDate extends RealDate { constructor(...a) { if (a.length === 0) super(now()); else super(...a); } static now() { return now(); } } globalThis.Date = FixedDate; })();`;

// THE RECORDER'S OWN STRINGS: each side's data folder (cfg.literals, from the caller) and each page's origin host and port,
// on every side and the control. These read as one fixed text in the page's text and before the picture.
const literalsOf = (cfg) => {
  const set = new Set(cfg.literals ?? []);
  for (const p of cfg.pages) for (const u of [p.before, p.after, p.control]) if (u) set.add(new URL(u).host);
  return [...set];
};

const LOAD_MS = 30000;
const SETTLE_MS = 1500;

// A failure we name: the stage it came from and the reason a person can act on.
class Stop extends Error {
  constructor(stage, why) { super(why); this.stage = stage; }
}

// What is running for this recording, so a stop can end it: Chrome (its process group), its profile and scratch folder,
// and the ffmpeg in progress.
const live = { chrome: null, prof: null, scratch: null, child: null };

// Chrome gets TERM first and up to 3 s to exit on its own: a killed Chrome cannot remove its own temporary folder
// (org.chromium.Chromium.*), so a SIGKILL alone leaves one behind. Then the group is killed whatever is left.
const stopChrome = (chrome) => new Promise((done) => {
  const pid = chrome.pid;
  const killGroup = () => { try { process.kill(-pid, 'SIGKILL'); } catch { /* no group left */ } };
  const t = setTimeout(() => { killGroup(); done(); }, 3000);
  chrome.once('exit', () => { clearTimeout(t); killGroup(); done(); });
  try { process.kill(-pid, 'SIGTERM'); } catch { clearTimeout(t); done(); }
});

// Ends everything this recording started. Run once: a stop during the finally waits for the same work.
let stopping = null;
const cleanup = () => {
  if (!stopping) stopping = (async () => {
    const { chrome, prof, scratch, child } = live;
    live.chrome = live.prof = live.scratch = live.child = null;
    if (child) { try { child.kill('SIGKILL'); } catch { /* gone */ } }
    if (chrome) await stopChrome(chrome);
    // a Chrome launched while the stop was waiting (launchChrome retries) is ended too: nothing a recording starts outlives it
    stopAllChrome();
    // Chrome may still be writing into its profile (ENOTEMPTY): the exit handler in chrome.mjs takes what is left.
    if (prof) { try { rmSync(prof, { recursive: true, force: true }); } catch { /* left for cel gc */ } }
    if (scratch) rmSync(scratch, { recursive: true, force: true });
  })();
  return stopping;
};

const exec = (cmd, args, timeout) => new Promise((resolve, reject) => {
  const child = execFile(cmd, args, { timeout }, (err, stdout, stderr) => {
    if (live.child === child) live.child = null;
    if (err) reject(new Error(String(stderr || err.message).trim().slice(-400)));
    else resolve(stdout);
  });
  live.child = child;
});

// The document can be complete well before React's first feeds. Only apply Celestial's placeholder vocabulary to our
// dashboard, not other previews. Never copy page contents into the PR error.
//
// A placeholder is the dashboard's own loading line, never text it shows from people or agents: an ask's body, a PR
// title or an agent's terminal can start "Reading ..." and be loaded. So a line counts only when the whole text of
// the element holding it is a loading sentence AND that element is one of the slots the app writes those lines into
// (tools/dash/app/src):
//   [role="status"] and its lines         status lines and the notices (Decisions, Home, Activity, Runs, Backlog,
//                                          Accounts, Skills; PullRequests.tsx:162, Product.tsx:160, Settings.tsx:407)
//   p.empty                                a screen's empty or loading state (Decisions.tsx:796, Home.tsx:329, ...)
//   .rail-products > p.meta                rail.tsx:266
//   .screen.hosts section > p              Hosts.tsx:44, 305, 345, 397 and Services.tsx:60; .hosts-accounts dd :353
//   .screen.product .card > p.meta         Product.tsx:65, 83, 103
//   .sk-pane > p.meta                      Skills.tsx:776
//   .term > .d                             Runs.tsx:460 (the agent's own terminal text is the .term's, never a .d)
//   a .rail button reading exactly "Away mode: unknown"   rail.tsx:134
// p.meta elsewhere is no slot: it also holds step and skill descriptions and an ask's recommendation reasons.
// innerText and checkVisibility leave out hidden tabs.
const dashboardPending = () => {
  if (!document.querySelector('meta[name="cel-build"]')) return false;
  if (!document.body?.innerText.trim()) return true;
  const slots = '[role="status"], [role="status"] > p, p.empty, .rail-products > p.meta, .screen.hosts section > p, '
    + '.hosts-accounts dd, .screen.product .card > p.meta, .sk-pane > p.meta, .term > .d';
  const nodes = document.createTreeWalker(document.body, 4 /* SHOW_TEXT */);
  for (let node; (node = nodes.nextNode());) {
    const el = node.parentElement;
    if (!el) continue;
    if (/[Rr]eading |Away mode/.test(node.data)) {
      const line = el.textContent.replace(/\s+/g, ' ').trim();
      const placeholder = el.matches(slots)
        ? /^(?:Still reading|Reading) .*[.…]$/.test(line)
        : line === 'Away mode: unknown' && el.matches('.rail button');
      if (placeholder && el.checkVisibility({ visibilityProperty: true })) return true;
    }
    if (!/(?:^|\s)\?(?=\s|$)/.test(node.data)) continue;
    // The Inbox's permanent About button is itself a visible '?'. Look at
    // the owning element rather than treating that affordance as a count.
    // Don't exempt all buttons: Inbox tabs can carry real pending counts.
    if (el.closest('button.page-help, button[aria-label^="About "]')) continue;
    // A final '?' on Hosts is exempt ONLY in the box facts' disk-monitor and Docker-only fields (Hosts.tsx:218, 251):
    // a missing disk observation is final there, and the before checkout can predate the monitor fixture. Every
    // other '?' - on Hosts too (memory, swap, the OpenRouter balance, this month's sandbox spend), final or not -
    // still holds the shot until the deadline, like the separately fetched Agents count.
    const field = el.closest('.hosts-facts dd');
    if (field && /disk monitor|Docker only:/.test(field.innerText)) continue;
    if (el.checkVisibility({ visibilityProperty: true })) return true;
  }
  return false;
};

// Open a URL and wait for it to finish loading. A document that answered with an error status, or nothing, is the
// page's failure, not the browser's.
export const open = async (cdp, state, url, name, side) => {
  state.status = undefined;
  const nav = await cdp.send('Page.navigate', { url });
  if (nav.errorText) throw new Stop('load', `the ${side} page ${name} did not load (${nav.errorText})`);
  const t0 = Date.now();
  for (;;) {
    const r = await cdp.send('Runtime.evaluate', { expression: 'document.readyState', returnByValue: true });
    if (r.result?.value === 'complete') break;
    if (Date.now() - t0 > LOAD_MS) throw new Stop('load', `the ${side} page ${name} did not finish loading in ${LOAD_MS / 1000} s`);
    await sleep(100);
  }
  if (!(state.status >= 200 && state.status < 400)) {
    throw new Stop('load', `the ${side} page ${name} answered HTTP ${state.status ?? 'with no document'}`);
  }
  await sleep(SETTLE_MS);
  const expression = `(${dashboardPending.toString()})()`;
  for (;;) {
    const probe = await cdp.send('Runtime.evaluate', { expression, returnByValue: true });
    if (probe.result?.value === false) break;
    if (Date.now() - t0 >= LOAD_MS) {
      throw new Stop('load', `the ${side} page ${name} did not finish loading in ${LOAD_MS / 1000} s (dashboard data still pending)`);
    }
    await sleep(200);
  }
  const drawn = await cdp.send('Runtime.evaluate', {
    expression: `(() => { const b = document.body; return !!b && (b.innerText.trim().length > 0 || b.querySelector('canvas,img,svg,video') !== null); })()`,
    returnByValue: true,
  });
  if (drawn.result?.value !== true) throw new Stop('render', `the ${side} page ${name} rendered nothing`);
};

const shot = async (cdp, file) => {
  const r = await cdp.send('Page.captureScreenshot', { format: 'png' });
  writeFileSync(file, Buffer.from(r.data, 'base64'));
};

// A screencast of the page as it is for `seconds`, assembled into a VP8 WebM. A page that paints nothing new sends no
// frames: then the one still frame stands for the whole length.
const video = async (cdp, state, cfg, file, scratch) => {
  state.frames = [];
  const start = Date.now() / 1000;
  await cdp.send('Page.startScreencast', { format: 'jpeg', quality: 70, maxWidth: cfg.width, maxHeight: cfg.height, everyNthFrame: 1 });
  await sleep(cfg.seconds * 1000);
  await cdp.send('Page.stopScreencast').catch(() => {});
  let frames = state.frames;
  state.frames = null;
  if (frames.length === 0) {
    const r = await cdp.send('Page.captureScreenshot', { format: 'jpeg', quality: 70 });
    frames = [{ ts: start, data: r.data }];
  }
  const end = start + cfg.seconds;
  const lines = [];
  frames.forEach((f, i) => {
    writeFileSync(join(scratch, `f${i}.jpg`), Buffer.from(f.data, 'base64'));
    const next = i + 1 < frames.length ? frames[i + 1].ts : end;
    lines.push(`file 'f${i}.jpg'`, `duration ${Math.max(next - f.ts, 0.04).toFixed(3)}`);
  });
  lines.push(`file 'f${frames.length - 1}.jpg'`);
  const list = join(scratch, 'list.txt');
  writeFileSync(list, lines.join('\n') + '\n');
  await exec('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-nostdin', '-y', '-f', 'concat', '-safe', '0', '-i', list,
    '-vf', 'fps=10,format=yuv420p', '-c:v', 'libvpx', '-b:v', '0', '-crf', '40', '-deadline', 'realtime', '-cpu-used', '8',
    '-an', file], 120000);
  const dur = Number((await exec('ffprobe', ['-v', 'error', '-show_entries', 'format=duration', '-of', 'csv=p=0', file], 30000)).trim());
  if (!(dur >= 1)) throw new Stop('video', `the video came out ${Number.isFinite(dur) ? dur.toFixed(1) : 'empty'} s long`);
};

// THE TEST LOGIN, taken out of the environment so the browser this starts does not inherit it.
const login = { user: process.env.CEL_SIGNIN_USER || '', secret: process.env.CEL_SIGNIN_SECRET || '' };
delete process.env.CEL_SIGNIN_USER;
delete process.env.CEL_SIGNIN_SECRET;

const STEP_MS = Number(process.env.CEL_QA_STEP_MS) || 15000; // how long a step waits for its element

// Run a function in the page with JSON arguments. undefined while the page is between documents.
const ask = async (cdp, fn, ...args) => {
  let r;
  try {
    r = await cdp.send('Runtime.evaluate', { expression: `(${fn})(${args.map((a) => JSON.stringify(a)).join(',')})`, returnByValue: true });
  } catch { return undefined; }
  if (/SyntaxError/.test(r.exceptionDetails?.exception?.description || '')) throw new Stop('signin', `${JSON.stringify(args[0])} is not a CSS selector`);
  return r.result?.value;
};
const usable = (sel) => { const e = document.querySelector(sel); return !!e && !e.disabled && e.checkVisibility({ visibilityProperty: true }); };
const take = (sel) => { const e = document.querySelector(sel); e.focus(); e.select?.(); return document.activeElement === e; };
const holds = (sel, text) => document.querySelector(sel)?.value === text;
const press = (sel) => { document.querySelector(sel).click(); return true; };
const showsText = (text) => {
  const has = (s) => (s || '').toLowerCase().includes(text.toLowerCase()); // a style can change its case
  const inside = (root) => [...(root.body ? [root.body] : root.childNodes)].some((n) => has(n.innerText ?? (n.nodeType === Node.TEXT_NODE && n.data)))
    || [...root.querySelectorAll('*')].some((e) => (e.matches('input:not([type=password]), textarea') && has(e.value))
      || (e.shadowRoot && inside(e.shadowRoot)) || (e.contentDocument && inside(e.contentDocument)));
  return inside(document);
};

const until = async (ms, test) => {
  for (const t0 = Date.now(); ; await sleep(100)) {
    if (await test()) return true;
    if (Date.now() - t0 > ms) return false;
  }
};

// Sign in to one side's preview. Both sides share the host 127.0.0.1, and a browser gives a host's cookies to every port,
// so the other side's session is dropped first.
const signIn = async (cdp, state, signin, side) => {
  await cdp.send('Network.clearBrowserCookies');
  await open(cdp, state, signin[side], 'to sign in on', side);
  const { host } = new URL(signin[side]);
  const elsewhere = () => (state.host && state.host !== host ? ` (the page went to ${state.host}; a signed-in recording reaches this machine only)` : '');
  for (const [i, step] of signin.steps.entries()) {
    const sel = step.fill ?? step.click ?? step.wait;
    const no = (what) => new Stop('signin', `the ${side} sign-in stopped at step ${i + 1}: ${what}${elsewhere()}`);
    if (!(await until(STEP_MS, () => ask(cdp, usable, sel)))) throw no(`nothing to use matches ${sel}`);
    if (step.click) await ask(cdp, press, sel);
    if (step.fill) {
      const text = step.with.replaceAll('{user}', login.user).replaceAll('{secret}', login.secret);
      if (!(await ask(cdp, take, sel))) throw no(`${sel} takes no typing`);
      await cdp.send('Input.insertText', { text });
      if (!(await ask(cdp, holds, sel, text))) throw no(`${sel} did not keep what was typed`);
    }
  }
  if (!(await until(LOAD_MS, () => ask(cdp, usable, signin.done)))) {
    throw new Stop('signin', `the ${side} sign-in did not finish: nothing matched ${signin.done} in ${LOAD_MS / 1000} s${elsewhere()}`);
  }
};

// Nothing to film: a page that sent the recorder back to the sign-in form, or that shows the test login.
const fitToFilm = async (cdp, signin, name, side) => {
  const form = signin.steps.find((s) => s.fill);
  if (await ask(cdp, usable, form.fill)) throw new Stop('signin', `the ${side} page ${name} shows the sign-in form: the sign-in did not last`);
  if ((await ask(cdp, showsText, login.secret)) !== false) throw new Stop('signin', `the ${side} page ${name} shows the test login's secret, so it is not filmed`);
};

// THE RAIL, as the comparing picture waits for it: its count links' text, and whether the page has a rail at all.
const railCounts = () => {
  const links = Array.from(document.querySelectorAll('.rail .navlink'));
  const counts = Array.from(document.querySelectorAll('.rail .navlink .count')).map((c) => c.textContent.trim());
  return { has: links.length > 0, open: counts.some((c) => c === '' || c === '?'), text: links.map((a) => a.textContent.replace(/\s+/g, ' ').trim()).join(' | ') };
};
const RAIL_STILL_MS = 4500;
const RAIL_SAMPLE_MS = 500;
// The rail waits in two cases. While a count is still unread ('?' or empty) the comparing picture waits for it, on each
// side, up to LOAD_MS: a count the feeds have not answered yet is not a picture. And once per recording the rail's counts must
// hold the same text for RAIL_STILL_MS (railSettled): the first answers of a cold preview come late, and a page that shows no
// '?' can still be a late answer. Later pages then wait only for a '?'. A page with no rail waits for nothing.
const settleRail = async (cdp, rail) => {
  const t0 = Date.now();
  const samples = [];
  for (;;) {
    const r = await cdp.send('Runtime.evaluate', { expression: `(${railCounts.toString()})()`, returnByValue: true });
    const v = r.result?.value ?? { has: false, open: false, text: '' };
    if (!v.has) return true;
    if (v.open) samples.length = 0;
    else if (rail.held) return true;
    else samples.push({ at: Date.now() - t0, text: v.text });
    if (!v.open && railSettled(samples, RAIL_STILL_MS)) { rail.held = true; return true; }
    if (Date.now() - t0 >= LOAD_MS) return false;
    await sleep(RAIL_SAMPLE_MS);
  }
};
// THE COMPARING PICTURE of the page as it is now, and its words for the second look: the rail settles, the words are read (each
// time as its value, mask.mjs timesOf) and stamped with the moment they were read, then the page is masked (its times and motion,
// mask.mjs) and shot into memory. It is never written to the folder the owner's pictures go in: it is compared with the other
// side's and dropped. Throws when it cannot be made.
const MASK_SETTLE_MS = 200;
const maskedShot = async (cdp, name, side, rail, literals) => {
  if (!(await settleRail(cdp, rail))) throw new Error(`the ${side} page ${name}'s rail did not settle in ${LOAD_MS / 1000} s`);
  const t = await cdp.send('Runtime.evaluate', {
    expression: '({ text: document.body ? document.body.innerText : "", page: performance.now() })', returnByValue: true,
  });
  const words = pageWords(String(t.result?.value?.text ?? ''), literals);
  const page = t.result?.value?.page;
  const r = await cdp.send('Runtime.evaluate', {
    expression: `(${PAGE_MASK.toString()})(${JSON.stringify([...RULES, ...literalRules(literals)])}, ${maskableDuration.toString()})`, returnByValue: true,
  });
  if (r.exceptionDetails || r.result?.value !== true) throw new Error("the page's script refused the mask");
  await sleep(MASK_SETTLE_MS);
  const s = await cdp.send('Page.captureScreenshot', { format: 'png' });
  return { png: Buffer.from(s.data, 'base64'), words, page };
};

// THE VERDICT OF ONE PAGE: its two comparing pictures compared pixel by pixel (comparePicture), then the page's words (the second
// look): the pictures can agree where the words do not (a unit inside a sentence, text that does not show). Or why that cannot
// be done. A page with no before has nothing to compare (null). Never throws: a comparison that fails is said, and the pictures stay.
const compareSides = (page, still) => {
  if (!page.before) return null;
  for (const side of ['before', 'after']) {
    if (!Buffer.isBuffer(still[side]?.png)) return { state: 'failed', why: `${side} page ${page.name} could not be masked: ${still[side]?.error ?? 'no picture'}` };
  }
  const verdict = comparePicture(still.before.png, still.after.png);
  if (verdict.state === 'failed') return { state: 'failed', why: `${verdict.why}` };
  const maxStep = largestStep(still.before.png, still.after.png);
  if (verdict.state === 'same' && wordsDiffer(still.before, still.after, pageGap(still.before, still.after))) {
    return { state: "changed", differing: 0, maxStep, why: "the page's words changed: a line, a number, or a time that moved further than the page's own gap" };
  }
  return { ...verdict, maxStep };
};

// One side at a time, so a sign-in holds for all of its pages. Each page's owner pictures are as they always were; its
// comparing pictures are taken after them, masked, and compared once both sides are in.
const capture = async (cdp, state, cfg, scratch) => {
  const out = cfg.pages.map((p) => ({ name: p.name, before: null, after: null, video: null, compare: null }));
  const still = cfg.pages.map(() => ({}));
  const rail = { held: false };
  const literals = literalsOf(cfg);
  for (const side of ['before', 'after']) {
    if (cfg.signin && cfg.pages.some((p) => p[side])) await signIn(cdp, state, cfg.signin, side);
    for (const [i, page] of cfg.pages.entries()) {
      if (!page[side]) continue;
      await open(cdp, state, page[side], page.name, side);
      if (cfg.signin) await fitToFilm(cdp, cfg.signin, page.name, side);
      out[i][side] = `${page.name}-${side}-${cfg.tag}.png`;
      await shot(cdp, join(cfg.shots, out[i][side]));
      if (side === 'after') {
        out[i].video = `${page.name}-${cfg.tag}.webm`;
        await video(cdp, state, cfg, join(cfg.shots, out[i].video), scratch);
        if (cfg.signin) await fitToFilm(cdp, cfg.signin, page.name, side);
      }
      still[i][side] = await maskedShot(cdp, page.name, side, rail, literals).catch((e) => ({ error: e.message }));
    }
  }
  cfg.pages.forEach((page, i) => { out[i].compare = compareSides(page, still[i]); });
  // THE CONTROL: a page changed against the before commit is shot again from the control url (the before commit, a second
  // start), and judged against it: a before that differs from itself makes the page unjudged. Only the changed pages are shot.
  // TWO LOOKS AT THE CONTROL: each changed page is shot on the control, then every changed page a second time at the end of
  // the pass, while the control preview is still up, so a figure that stands still for one moment moves in the other look.
  // The pictures are compared in memory and never saved: the owner's folder holds only the before and after.
  const pending = cfg.pages.map((page, i) => i).filter((i) => cfg.pages[i].control && out[i].compare?.state === 'changed'
    && still[i].before?.png && still[i].after?.png);
  const looks = new Map(pending.map((i) => [i, []]));
  const cold = { held: false }; // the control has only just started, so its rail must hold like the first page's did
  if (cfg.signin && pending.length > 0) await signIn(cdp, state, cfg.signin, 'control');
  for (let look = 0; look < 2; look++) {
    for (const i of pending) {
      const page = cfg.pages[i];
      await open(cdp, state, page.control, page.name, 'control');
      if (cfg.signin) await fitToFilm(cdp, cfg.signin, page.name, 'control');
      looks.get(i).push(await maskedShot(cdp, page.name, 'control', cold, literals).catch((e) => ({ error: e.message })));
    }
  }
  for (const i of pending) out[i].compare = judgeAgainstControl(out[i].compare, still[i].before, still[i].after, looks.get(i));
  return out;
};

const validate = (cfg) => {
  if (!/^[0-9a-f]{12}$/.test(cfg.tag || '')) throw new Stop('config', 'the tag is not a 12-character head');
  if (!cfg.shots || !cfg.shots.startsWith('/')) throw new Stop('config', 'the shots folder is not an absolute path');
  if (!Array.isArray(cfg.pages) || cfg.pages.length < 1 || cfg.pages.length > 4) throw new Stop('config', 'a recording takes 1 to 4 pages');
  for (const p of cfg.pages) {
    if (!/^[a-z0-9][a-z0-9-]{0,30}$/.test(p.name || '') || /before|after/.test(p.name)) {
      throw new Stop('config', `the page name ${JSON.stringify(p.name)} is not a short lowercase name without "before" or "after"`);
    }
    if (typeof p.after !== 'string' || (p.before !== null && typeof p.before !== 'string')) throw new Stop('config', `page ${p.name} has no after url`);
  }
  if (cfg.signin && !(login.secret && Array.isArray(cfg.signin.steps) && cfg.signin.steps.some((s) => s.with?.includes('{secret}')) && cfg.signin.done)) {
    throw new Stop('config', 'the sign-in has no test login, no step that fills it or no signed-in element');
  }
};

const main = async () => {
  const cfg = JSON.parse(readFileSync(process.argv[2], 'utf8'));
  cfg.seconds = Number(cfg.seconds) || 4;
  cfg.width = Number(cfg.width) || 1280;
  cfg.height = Number(cfg.height) || 800;
  validate(cfg);
  const bin = findChrome();
  if (!bin) throw new Stop('setup', 'there is no headless Chrome on this box');
  try {
    // Chrome's singleton socket lives under TMPDIR (org.chromium.Chromium.*/SingletonSocket), and a unix socket path holds at
    // most 107 bytes, so a long TMPDIR makes Chrome exit at once. The scratch folder goes under a short root instead
    // (CEL_QA_SCRATCH, default /tmp), and TMPDIR is set to it, so Chrome's own folders are removed with it.
    live.scratch = mkdtempSync(join(process.env.CEL_QA_SCRATCH || '/tmp', 'cel-qa-record-'));
    process.env.TMPDIR = live.scratch;
    // no proxy: one from the environment would fetch other machines' pages for a browser that may not
    const local = cfg.signin ? ['--host-resolver-rules=MAP * ~NOTFOUND , EXCLUDE 127.0.0.1 , EXCLUDE localhost', '--no-proxy-server'] : [];
    const launched = await launchChrome(bin, [`--window-size=${cfg.width},${cfg.height}`, '--hide-scrollbars', ...local], { detached: true });
    live.chrome = launched.chrome;
    live.prof = launched.prof;
    const targets = await (await fetch(`http://127.0.0.1:${launched.port}/json/list`)).json();
    const target = targets.find((t) => t.type === 'page');
    if (!target) throw new Stop('setup', 'Chrome opened no page');
    const cdp = await cdpConnect(target.webSocketDebuggerUrl);
    const state = { status: undefined, frames: null, host: '' };
    cdp.on('Network.requestWillBeSent', (p) => { if (p.type === 'Document' && p.frameId === target.id) state.host = new URL(p.request.url).host; });
    cdp.on('Network.responseReceived', (p) => { if (p.type === 'Document') state.status = p.response.status; });
    cdp.on('Page.screencastFrame', (p) => {
      if (state.frames) state.frames.push({ ts: p.metadata.timestamp, data: p.data });
      cdp.send('Page.screencastFrameAck', { sessionId: p.sessionId }).catch(() => {});
    });
    await cdp.send('Page.enable');
    await cdp.send('Page.addScriptToEvaluateOnNewDocument', { source: clockScript(Number.isFinite(cfg.clock) ? cfg.clock : Date.now()) });
    await cdp.send('Network.enable');
    await cdp.send('Network.setCacheDisabled', { cacheDisabled: true });
    await cdp.send('Emulation.setDeviceMetricsOverride', { width: cfg.width, height: cfg.height, deviceScaleFactor: 1, mobile: false });
    const pages = await capture(cdp, state, cfg, live.scratch);
    cdp.close();
    console.log(JSON.stringify({ ok: true, pages }));
  } finally {
    await cleanup();
  }
};

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  for (const [sig, code] of [['SIGTERM', 143], ['SIGINT', 130], ['SIGHUP', 129]]) {
    process.on(sig, () => { cleanup().finally(() => process.exit(code)); });
  }
  main().catch((e) => {
    console.log(JSON.stringify({ ok: false, stage: e.stage || 'capture', why: String(e.message || e).split('\n')[0] }));
    process.exitCode = 1;
  });
}
