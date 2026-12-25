// The budget rules, on samples whose answers are known: inside the margin passes, over it fails; a screen with no budget,
// a button never pressed, and an owner-only write refused in the suite's own run are breaches; refused in a direct run
// is a row, not a breach. And a box whose cel lists none of its cards is refused before anything is timed.
import { chmodSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { breaches, checkBox, checkBudgets, BUDGET } from './dash-speed.mjs';

const file = {
  time: { first_ms: 3000, visible_ms: 600, confirmed_ms: 9000 },
  screens: { home: { bytes: 400000, requests: 8, longtasks: 4 } },
};
const screen = (over = {}) => ({ kind: 'screen', id: 'home', view: 'laptop', temp: 'first', rep: 1, load: 1, first_ms: 900, complete_ms: 1200,
  bytes_to_complete: 350000, requests_before_first: 6, longtasks: 2, first_split: { server_ms: 1, link_ms: 1, script_ms: 1 }, ...over });
const button = (over = {}) => ({ kind: 'button', id: 'runs.step', route: 'run', view: 'laptop', temp: 'first', rep: 1, load: 1, pressed: true,
  refused: false, visible_ms: 50, confirmed_ms: 120, split: { server_ms: 1, link_ms: 1, script_ms: 1 }, ...over });
const expect = (name, got, want) => {
  if (JSON.stringify(got) !== JSON.stringify(want)) { console.error(`FAIL ${name}: got ${JSON.stringify(got)}, want ${JSON.stringify(want)}`); process.exit(1); }
};

expect('inside every budget', checkBudgets([screen(), button()], file, { suite: true }), []);
expect('bytes over the budget', checkBudgets([screen({ bytes_to_complete: 400001 })], file, { suite: true }).length, 1);
expect('requests over the budget', checkBudgets([screen({ requests_before_first: 9 })], file, { suite: true }).length, 1);
expect('long tasks over the budget', checkBudgets([screen({ longtasks: 5 })], file, { suite: true }).length, 1);
expect('first content over the time ceiling', checkBudgets([screen({ first_ms: 3001 })], file, { suite: true }).length, 1);
expect('a screen with no budget', checkBudgets([screen({ id: 'inbox' })], file, { suite: true }).length, 1);
expect('a warm sample is held to the time ceiling only', checkBudgets([screen({ temp: 'warm', bytes_to_complete: 9e9 })], file, { suite: true }), []);
expect('visible over the ceiling', checkBudgets([button({ visible_ms: 601 })], file, { suite: true }).length, 1);
expect('confirmed over the ceiling', checkBudgets([button({ confirmed_ms: 9001 })], file, { suite: true }).length, 1);
expect('refused in the suite is a breach', checkBudgets([button({ pressed: true, refused: true, visible_ms: null, confirmed_ms: null })], file, { suite: true }).length, 1);
expect('refused in a direct run is a row, not a breach', checkBudgets([button({ pressed: true, refused: true, visible_ms: null, confirmed_ms: null })], file, { suite: false }), []);
expect('a button never pressed', checkBudgets([button({ pressed: false })], file, { suite: true }).length, 1);
expect('a write answered with an error has no time', checkBudgets([button({ failed: '409 nothing recorded', confirmed_ms: null })], file, { suite: true }),
  ['FAIL button runs.step first laptop: its request was answered with an error, so there is no time to hold: 409 nothing recorded']);
expect('a screen with no first content', checkBudgets([screen({ first_ms: null })], file, { suite: true }).length, 1);
expect('a screen that never settles', checkBudgets([screen({ complete_ms: null })], file, { suite: true }).length, 1);

// the table's own rules (the brief's budgets, with the margin): inside passes, over the margin fails
const limit = BUDGET.screen.first_ms * (1 + BUDGET.margin);
expect('inside the margin', breaches([screen({ first_ms: limit })]).length, 0);
expect('over the margin', breaches([screen({ first_ms: limit + 1 })]).length, 1);
expect('button inside', breaches([button({ visible_ms: BUDGET.button.visible_ms * 1.25, confirmed_ms: BUDGET.button.confirmed_ms * 1.25 })]).length, 0);

// a box whose cel lists nothing though its inbox holds a card is refused; one with its cards, or with none to list, is not
const root = mkdtempSync(join(tmpdir(), 'dash-speed-unit-'));
process.on('exit', () => rmSync(root, { recursive: true, force: true }));
mkdirSync(join(root, 'bin')); mkdirSync(join(root, 'inbox'));
const box = { env: { CEL_ROOT: root, CEL_INBOX_DIR: join(root, 'inbox'), XDG_DATA_HOME: root } };
const answers = async (records, script) => {
  writeFileSync(join(root, 'inbox', 'a.jsonl'), records.map((r) => `${JSON.stringify(r)}\n`).join(''));
  writeFileSync(join(root, 'bin', 'cel'), `#!/bin/sh\n${script}\n`); chmodSync(join(root, 'bin', 'cel'), 0o755);
  return checkBox(box).then(() => 'timed', (e) => (/its inbox holds 1 open card/.test(e.message) ? 'refused' : e.message));
};
const card = { id: '1', kind: 'decision', to: 'owner', title: 'A card' };
expect('a box whose cel lists no card', await answers([card], 'exit 0'), 'refused');
expect('a box whose cel fails', await answers([card], 'exit 1'), 'refused');
expect('a box whose cel lists its card', await answers([card], `echo '{"id":"1"}'`), 'timed');
expect('a box with its one card answered', await answers([card, { id: '2', kind: 'resolution', ref: '1' }], 'exit 0'), 'timed');
console.log('ok: budget rules');
