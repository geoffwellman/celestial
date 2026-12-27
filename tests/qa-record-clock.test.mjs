// The recorder's page clock: each document's Date starts at the recording's own moment, the same for the before, the after
// and the control of one recording, and runs on in real time from there. A server time from the same day reads as the age
// it is; a fixed date would read it as months off (the March reading of a December clock).
import assert from 'node:assert/strict';
import test from 'node:test';
import { runInNewContext } from 'node:vm';
import { clockScript } from '../tools/qa-record/record.mjs';

test('a page shows the age of a server time from the recording moment, not from a fixed date', () => {
  const start = Date.UTC(2026, 2, 10, 12, 30);
  const server = Date.UTC(2026, 2, 10, 12, 0);
  const age = runInNewContext(`${clockScript(start)}; Math.round((new Date() - new Date(${server})) / 60000)`, {});
  assert.equal(age, 30, 'updated 30 min ago, not 107 days');
});

test('before, after and control of one recording start from the same moment', () => {
  const start = Date.UTC(2026, 2, 10, 12, 30);
  const before = runInNewContext(`${clockScript(start)}; new Date().getTime()`, {});
  const after = runInNewContext(`${clockScript(start)}; new Date().getTime()`, {});
  assert.ok(Math.abs(before - start) < 1000, 'the before starts at the recording moment');
  assert.ok(Math.abs(after - start) < 1000, 'the after starts at the same moment');
});
