// The budget rules, on samples whose answers are known: inside the margin passes, over it fails; whatever was not measured
// is a breach (a row never taken, a screen with no budget, a press with no effect, result or answer), and so is an
// owner-only write refused in the suite's own run; refused in a direct run is a row, not a breach. And a box whose cel
// lists none of its cards is refused before anything is timed.
import { chmodSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { breaches, checkBox, checkBudgets, rowsAsked, BUDGET, BUTTONS, SCREEN_ROUTES } from './dash-speed.mjs';

const file = {
  time: { first_ms: 3000, visible_ms: 600, confirmed_ms: 9000 },
  screens: { home: { bytes: 400000, requests: 8 } },
};
const screen = (over = {}) => ({ kind: 'screen', id: 'home', view: 'laptop', temp: 'first', rep: 1, load: 1, first_ms: 900, complete_ms: 1200,
  bytes_to_complete: 350000, requests_before_first: 6, longtasks: 2, first_split: { server_ms: 1, link_ms: 1, script_ms: 1 }, ...over });
const button = (over = {}) => ({ kind: 'button', id: 'runs.step', route: 'run', view: 'laptop', temp: 'first', rep: 1, load: 1, pressed: true,
  refused: false, visible_ms: 50, shown_ms: 60, confirmed_ms: 120, split: { server_ms: 1, link_ms: 1, script_ms: 1 }, ...over });
const expect = (name, got, want) => {
  if (JSON.stringify(got) !== JSON.stringify(want)) { console.error(`FAIL ${name}: got ${JSON.stringify(got)}, want ${JSON.stringify(want)}`); process.exit(1); }
};

const held = (samples, { suite = true, rows = [], reps = 1 } = {}) => checkBudgets(samples, file, { suite, rows, reps });
expect('inside every budget', held([screen(), button()]), []);
expect('bytes over the budget', held([screen({ bytes_to_complete: 400001 })]).length, 1);
expect('requests over the budget', held([screen({ requests_before_first: 9 })]).length, 1);
expect('long tasks are reported, not held', held([screen({ longtasks: 50 })]), []);
expect('first content over the time ceiling', held([screen({ first_ms: 3001 })]).length, 1);
expect('a screen with no budget', held([screen({ id: 'inbox' })]).length, 1);
expect('a warm sample is held to the time ceiling only', held([screen({ temp: 'warm', bytes_to_complete: 9e9 })]), []);
expect('visible over the ceiling', held([button({ visible_ms: 601 })]).length, 1);
expect('confirmed over the ceiling', held([button({ confirmed_ms: 9001 })]).length, 1);
const refused = button({ refused: true, visible_ms: null, shown_ms: null, confirmed_ms: null });
expect('refused in the suite is a breach', held([refused]).length, 1);
expect('refused in a direct run is a row, not a breach', held([refused], { suite: false }), []);
expect('a button never pressed', held([{ kind: 'button', id: 'runs.step', view: 'laptop', temp: 'first', rep: 1, load: 1, pressed: false, reason: 'no enabled control matches' }]),
  ['FAIL button runs.step first laptop: not pressed: no enabled control matches']);
expect('a write answered with an error has no time', held([button({ failed: '409 nothing recorded', confirmed_ms: null })]),
  ['FAIL button runs.step first laptop: its request was answered with an error, so there is no time to hold: 409 nothing recorded']);
expect('a press that did nothing', held([button({ visible_ms: null, confirmed_ms: null })]),
  ['FAIL button runs.step first laptop: the press changed nothing on the page', 'FAIL button runs.step first laptop: its request was never sent, or never answered']);
expect('a request that hangs', held([button({ confirmed_ms: null })]), ['FAIL button runs.step first laptop: its request was never sent, or never answered']);
expect('a result that never shows', held([button({ shown_ms: null })]), ["FAIL button runs.step first laptop: the page never showed the press's result"]);
expect('one press of three did nothing', held([button(), button({ rep: 2 }), button({ rep: 3, visible_ms: null })]).length, 1);
expect('a screen with no first content', held([screen({ first_ms: null })]).length, 1);
expect('one load of two with no first content', held([screen(), screen({ rep: 2, first_ms: null })]).length, 1);
expect('a screen that never settles', held([screen({ complete_ms: null })]).length, 1);

// what was asked for and not taken is a breach, and every listed screen and driven button is asked for
const row = { kind: 'screen', id: 'home', temp: 'first', view: 'laptop' };
expect('nothing measured', held([], { rows: [row] }), ['FAIL screen home first laptop: 0 of 1 samples taken']);
expect('a sample dropped', held([screen()], { rows: [row], reps: 2 }), ['FAIL screen home first laptop: 1 of 2 samples taken']);
expect('every sample taken', held([screen()], { rows: [row] }), []);
expect('a run asks for every screen and driven button', rowsAsked({ views: ['laptop'], temps: ['first'], only: ['screens', 'buttons'] }).map((r) => r.id),
  [...SCREEN_ROUTES, ...BUTTONS.filter((b) => !b.reason)].map((r) => r.id));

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
