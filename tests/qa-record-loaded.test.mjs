import assert from 'node:assert/strict';
import test from 'node:test';
import { runInNewContext } from 'node:vm';
import { open } from '../tools/qa-record/record.mjs';

// A small DOM, shaped like the dashboard's markup (tools/dash/app/src), for the recorder's real page expressions:
// elements with classes and attributes, their text nodes, and the selector forms the recorder uses - type, .class,
// [attr="v"], [attr^="v"], descendant and child combinators, comma lists. innerText, as in Chrome, leaves hidden
// elements out and puts a line break around each block.
const INLINE = new Set(['A', 'B', 'BUTTON', 'CODE', 'SPAN']);
class Text {
  constructor(data) { this.data = data; this.parentElement = null; }
}
const compound = (e, c) => {
  const tag = /^[a-z]*/.exec(c)[0];
  if (tag && e.tagName !== tag.toUpperCase()) return false;
  const classes = (e.attrs.class ?? '').split(' ');
  for (const [, cls] of c.replace(/\[[^\]]*\]/g, '').matchAll(/\.([\w-]+)/g)) if (!classes.includes(cls)) return false;
  for (const [, k, op, v] of c.matchAll(/\[([\w-]+)(\^?=)"([^"]*)"\]/g)) {
    const a = e.attrs[k];
    if (a == null || (op === '=' ? a !== v : !a.startsWith(v))) return false;
  }
  return true;
};
const complex = (e, sel) => {
  const parts = sel.match(/(?:[^\s>[]|\[[^\]]*\])+|>/g);
  const at = (e, i) => {
    if (!compound(e, parts[i])) return false;
    if (i === 0) return true;
    if (parts[i - 1] === '>') return !!e.parentElement && at(e.parentElement, i - 2);
    for (let a = e.parentElement; a; a = a.parentElement) if (at(a, i - 1)) return true;
    return false;
  };
  return at(e, parts.length - 1);
};
class El {
  constructor(tag, attrs, kids) {
    this.tagName = tag.toUpperCase();
    this.attrs = attrs;
    this.parentElement = null;
    this.children = kids.map((k) => (typeof k === 'string' ? new Text(k) : k));
    for (const k of this.children) k.parentElement = this;
  }
  get textContent() { return this.children.map((k) => (k instanceof Text ? k.data : k.textContent)).join(''); }
  get innerText() {
    if (this.attrs.hidden) return '';
    const text = this.children.map((k) => (k instanceof Text ? k.data : k.innerText)).join('');
    return INLINE.has(this.tagName) ? text : `\n${text}\n`;
  }
  checkVisibility() {
    for (let e = this; e; e = e.parentElement) if (e.attrs.hidden) return false;
    return true;
  }
  matches(sel) { return sel.split(/,(?![^[]*\])/).some((s) => complex(this, s.trim())); }
  closest(sel) {
    for (let e = this; e; e = e.parentElement) if (e.matches(sel)) return e;
    return null;
  }
  *texts() { for (const k of this.children) if (k instanceof Text) yield k; else yield* k.texts(); }
}
const h = (tag, attrs = {}, ...kids) => new El(tag, attrs, kids);

// The dashboard as loaded: the rail's products and away mode around a screen.
const dash = (screen, away = 'off') => h('body', {},
  h('aside', { class: 'rail' },
    h('section', { class: 'rail-products' }, h('ul', {}, h('li', {}, h('a', { class: 'prod' }, h('span', { class: 'name' }, 'celestial'))))),
    h('div', {}, h('button', { class: 'navlink' }, 'Away mode: ', away))),
  h('main', {}, screen));
const inbox = (...kids) => h('div', { class: 'screen inbox' },
  h('header', { class: 'screen-head' }, h('h1', {}, 'Inbox'), h('button', { class: 'page-help', 'aria-label': 'About Inbox' }, '?')),
  ...kids);
const tabs = (n) => h('div', { role: 'tablist' }, h('button', { role: 'tab' }, 'Agents ', h('span', { class: 'count' }, String(n))));
const hosts = (...kids) => h('div', { class: 'screen hosts' }, h('header', { class: 'screen-head' }, h('h1', {}, 'Hosts & spend')), ...kids);

// Run the recorder's actual browser expressions against a page that changes after
// readyState=complete. A virtual clock keeps the never-loaded case cheap in CI.
function page(t, frames, dashboard = true) {
  let now = 0;
  t.mock.method(Date, 'now', () => now);
  t.mock.method(globalThis, 'setTimeout', (fn, ms) => { now += ms; queueMicrotask(fn); });
  const state = {};
  const document = {
    readyState: 'complete',
    querySelector: (s) => dashboard && s === 'meta[name="cel-build"]' ? {} : null,
    get body() { return frames(now); },
    createTreeWalker(body, mask) {
      assert.equal(mask, 4);
      const nodes = body.texts();
      return { nextNode: () => nodes.next().value ?? null };
    },
  };
  const cdp = { async send(method, params) {
    if (method === 'Page.navigate') { state.status = 200; return {}; }
    assert.equal(method, 'Runtime.evaluate');
    return { result: { value: runInNewContext(params.expression, { document }) } };
  } };
  return { load: () => open(cdp, state, 'http://localhost/inbox', 'inbox', 'after'), text: () => frames(now).innerText.trim() };
}

test('the shot waits through the page placeholder, the rail away mode and the page counts, not just the document', async (t) => {
  const p = page(t, (ms) => ms < 2500 ? dash(inbox(h('p', { class: 'empty' }, 'Reading decisions.')))
    : ms < 3500 ? dash(inbox(tabs(3)), 'unknown')
      : ms < 5000 ? dash(inbox(tabs('?')))
        : dash(inbox(tabs(3))));
  await p.load();
  assert.match(p.text(), /Agents 3$/);
  assert.ok(Date.now() >= 5000);
});

test('a dashboard that never finishes loading fails the recording with the page and side', async (t) => {
  const p = page(t, () => dash(hosts(h('section', { class: 'card' }, h('h2', {}, 'Sandboxes'), h('p', { class: 'meta' }, 'Reading the sandboxes.')))));
  await assert.rejects(p.load(), { stage: 'load', message: /after page inbox did not finish loading/ });
});

test('a question-mark count alone prevents capture through the deadline', async (t) => {
  const p = page(t, () => dash(inbox(h('p', {}, 'To decide ', h('span', { class: 'count' }, '?')), h('p', {}, 'Ready 3'))));
  await assert.rejects(p.load(), { stage: 'load', message: /after page inbox did not finish loading in 30 s/ });
  assert.ok(Date.now() >= 30000 && Date.now() < 30500);
});

test("what people and agents wrote is loaded even when it starts 'Reading'", async (t) => {
  const ask = h('article', { class: 'card' }, h('h2', {}, 'Rename the column back?'),
    h('div', { class: 'part' }, h('h3', {}, 'What happened'), h('p', {}, 'Reading the log shows the migration renamed it.')));
  await page(t, () => dash(inbox(tabs(3), ask))).load();
  const term = h('div', { class: 'term', role: 'log' }, h('div', { class: 'd' }, '2 earlier lines not shown'), 'Reading the config.');
  await page(t, () => dash(h('div', { class: 'screen runs' }, term))).load();
});

test('Inbox help, hidden counts, ordinary questions, final Hosts disk fields and non-dashboard content are not placeholders', async (t) => {
  await page(t, () => dash(inbox(h('p', {}, 'Which option?'), h('div', { hidden: true }, h('span', { class: 'count' }, '?')), tabs(3)))).load();
  await page(t, () => dash(hosts(h('dl', { class: 'kv hosts-facts' },
    h('dt', {}, 'Falling'), h('dd', {}, '?', ' · the disk monitor last ran ', '?'),
    h('dt', {}, 'Growing'), h('dd', {}, '?', h('span', { class: 'meta' }, ' Docker only: the monitor names nothing else.')))))).load();
  await page(t, () => h('body', {}, h('p', {}, 'Reading list'), h('p', {}, '?')), false).load();
});
