// The loop an agent has on, read from the steward's loops.json for the Agents row (loops.mjs).
// Run directly: node --test tools/dash/loops.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { loopOn } from './loops.mjs';

const T0 = 1798320000;
const session = (over) => ({
  label: 'gizmo-orch', ws: 'sandbox', live: true, covered: null,
  lp: { kind: 'wish', bound: 'secs:86400', row: 1, started: T0, runs: 12, last_run: T0 + 600, last_act: T0 + 600, cost: 3.1, end: null },
  ...over,
});

test('a wish on now shows its end time, runs and cost', () => {
  const got = loopOn({ sessions: { a: session({}) } }, 'gizmo-orch', 'sandbox');
  assert.deepEqual(got, { kind: 'wish', until: new Date((T0 + 86400) * 1000).toISOString(), runs: 12, cost: 3.1, partial: false });
});

test('an open loop has no end time', () => {
  const s = session({ lp: { ...session({}).lp, bound: 'open' } });
  assert.equal(loopOn({ sessions: { a: s } }, 'gizmo-orch', 'sandbox').until, null);
});

test('a loop that has ended is not on', () => {
  const s = session({ lp: { ...session({}).lp, end: { how: 'bare', at: T0 + 700 } } });
  assert.equal(loopOn({ sessions: { a: s } }, 'gizmo-orch', 'sandbox'), null);
});

test('another agent, another workspace or a gone session is not this agent\'s loop', () => {
  const st = { sessions: { a: session({ label: 'widget-orch' }), b: session({ ws: 'plane' }), c: session({ live: false }) } };
  assert.equal(loopOn(st, 'gizmo-orch', 'sandbox'), null);
});

test('the newest of its sessions is the loop shown', () => {
  const old = session({ lp: { ...session({}).lp, started: T0 - 500, runs: 3 } });
  const now = session({ lp: { ...session({}).lp, started: T0, runs: 9 } });
  assert.equal(loopOn({ sessions: { a: old, b: now } }, 'gizmo-orch', 'sandbox').runs, 9);
});

test('a loop that began before its first read says its runs are partial', () => {
  const s = session({ covered: T0 + 300 });
  assert.equal(loopOn({ sessions: { a: s } }, 'gizmo-orch', 'sandbox').partial, true);
});

test('a state with no sessions, or none written yet, shows no loop', () => {
  assert.equal(loopOn({}, 'gizmo-orch', 'sandbox'), null);
  assert.equal(loopOn(null, 'gizmo-orch', 'sandbox'), null);
});
