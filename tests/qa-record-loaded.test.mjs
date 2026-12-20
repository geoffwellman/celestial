import assert from 'node:assert/strict';
import test from 'node:test';
import { runInNewContext } from 'node:vm';
import { open } from '../tools/qa-record/record.mjs';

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
    body: { get innerText() { return `Inbox\n?\n${frames(now)}`; } },
    createTreeWalker(body, mask) {
      assert.equal(mask, 4);
      const nodes = [
        { data: '?', parentElement: { closest: (s) => s.includes('button.page-help'), checkVisibility: () => true } },
        { data: '?', parentElement: { closest: (s) => s === '.hosts-facts dd' && { innerText: '? · the disk monitor last ran ?' }, checkVisibility: () => true } },
        { data: '?', parentElement: { closest: () => null, checkVisibility: () => false } },
        { data: frames(now), parentElement: { closest: () => null, checkVisibility: () => true } },
      ];
      return { nextNode: () => nodes.shift() };
    },
  };
  const cdp = { async send(method, params) {
    if (method === 'Page.navigate') { state.status = 200; return {}; }
    assert.equal(method, 'Runtime.evaluate');
    return { result: { value: runInNewContext(params.expression, { document }) } };
  } };
  return { load: () => open(cdp, state, 'http://localhost/inbox', 'inbox', 'after'), text: () => frames(now) };
}

test('the shot waits for both the rail and the page counts, not just the document', async (t) => {
  const p = page(t, (ms) => ms < 2500 ? 'Reading decisions.' : ms < 3500 ? 'Away mode: unknown' : ms < 5000 ? 'Agents\n?' : 'Agents\n3');
  await p.load();
  assert.equal(p.text(), 'Agents\n3');
});

test('a dashboard that never finishes loading fails the recording with the page and side', async (t) => {
  const p = page(t, () => 'Hosts\nReading the sandboxes.');
  await assert.rejects(p.load(), { stage: 'load', message: /after page inbox did not finish loading/ });
});

test('a question-mark count alone prevents capture through the deadline', async (t) => {
  const p = page(t, () => 'Inbox\nTo decide ?\nReady 3');
  await assert.rejects(p.load(), { stage: 'load', message: /after page inbox did not finish loading in 30 s/ });
  assert.ok(Date.now() >= 30000 && Date.now() < 30500);
});

test('Inbox help, hidden counts, ordinary questions and non-dashboard content are not placeholders', async (t) => {
  await page(t, () => 'Inbox\nWhich option?\nReady 3').load();
  await page(t, () => 'Reading list\n?', false).load();
});
