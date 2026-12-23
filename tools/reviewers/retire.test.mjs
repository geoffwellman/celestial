import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { createHash, randomBytes } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { parseNative as parseNativeAtLeaf, emptyComposer, preservedCheckouts, validateNativeResponse, validateExitCommitment, validateArchivedRole, archivedInstructionsPreserved, validatedProcessEvidence, sessionTopology, selectedRound, retirementBasis, verdictTime, githubBinary, githubEnv, artifacts, preservedScan, settleCompleted, settleStats, SETTLE_PER_CALL, lookupCited, lookupScan, MAX_PACKETS } from './retire.mjs';
import { INBOX_WATCH_PROGRAMS } from './inbox-watch-programs.mjs';

// These are parser/preservation fixtures, not evidence of real review quality
// or of the production Rex lifecycle (the latter requires a supported smoke).
const cwd = '/tmp/widget-review';
const parseNative = (data, directory, roundAt, leaf = 'final') => parseNativeAtLeaf(data, directory, roundAt, leaf);
const at = n => new Date(Date.parse('2025-01-01T00:00:00Z') + n * 1000).toISOString();
const header = { type: 'session', version: 3, id: 'widget-session', timestamp: at(0), cwd };
const event = (id, parentId, n, message) => ({ type: 'message', id, parentId, timestamp: at(n), message });
const assistant = (content, stopReason = 'stop') => ({ role: 'assistant', content, stopReason });
const call = id => ({ type: 'toolCall', id, name: 'bash', arguments: { command: 'true' } });
const final = (id = 'final', parent = 'result', n = 4) => event(id, parent, n, assistant([{ type: 'text', text: 'Findings recorded.' }]));
const settled = () => [
  event('user', null, 1, { role: 'user', content: 'Review widget.' }),
  event('call', 'user', 2, assistant([call('tool-1')], 'toolUse')),
  event('result', 'call', 3, { role: 'toolResult', toolCallId: 'tool-1', content: [{ type: 'text', text: 'Saved.' }], isError: false }),
  final(),
];
const bytes = entries => Buffer.from([header, ...entries].map(e => JSON.stringify(e)).join('\n') + '\n');
const refusal = (fn, reason, status) => assert.throws(fn, e => e.message === reason && (!status || e.status === status));

// b231 `--open-pr`: an OPEN PR is retired on purpose only when this reviewer
// recorded a verdict of its own (any head); the basis is the open PR itself,
// its state and head as the forge gave them, and that verdict. Without the
// option the open PR is refused as it always was.
test('a deliberate retirement of an open PR rests on the reviewer\'s own last verdict and needs one on record', () => {
  const ws = fs.mkdtempSync(path.join(os.tmpdir(), 'widget-open-'));
  try {
    const head = 'a'.repeat(40), r = { workspace: ws, repo: 'widget', pr: 7, name: 'widget-pr-7-review' }, pr = { state: 'OPEN', headRefOid: head };
    fs.mkdirSync(path.join(ws, '.cel'), { mode: 0o700 });
    const file = path.join(ws, '.cel', 'solo-reviews.json');
    const save = ledger => { fs.rmSync(file, { force: true }); fs.writeFileSync(file, JSON.stringify(ledger), { mode: 0o600 }); };
    save({ 'widget#7': { verdict: 'changes', by: 'widget-other-review', head, at: at(3) } });
    refusal(() => retirementBasis(r, pr, { openPr: true }), 'no_recorded_verdict', 'protected');
    save({ 'widget#7': { verdict: 'approved', by: r.name, head: 'b'.repeat(40), at: at(3), note: 'Older head.' } });
    const basis = retirementBasis(r, pr, { openPr: true });
    assert.equal(basis.kind, 'pull_request_open_deliberate');
    assert.deepEqual([basis.state, basis.headRefOid], ['OPEN', head]);
    assert.equal(basis.lastVerdict.round.verdict, 'approved');
    refusal(() => retirementBasis(r, pr), 'no_completed_current_head_round', 'protected');
  } finally { fs.rmSync(ws, { recursive: true, force: true }); }
});

test('archived evidence of a deliberate open-PR retirement holds while the PR stays open at the same head', () => {
  const head = 'a'.repeat(40), bytes = Buffer.from('Review widget exactly.\n');
  const role = { path: '/tmp/widget-role.md', hash: createHash('sha256').update(bytes).digest('hex'), size: bytes.length, encoding: 'base64', contentBase64: bytes.toString('base64') };
  const round = { verdict: 'approved', by: 'widget-pr-7-review', head: 'b'.repeat(40), at: at(3), note: 'Saved.' };
  const verdict = { path: '/tmp/widget/.cel/solo-reviews.json', selector: { kind: 'solo', key: 'widget#7' }, round, hash: createHash('sha256').update(JSON.stringify(round)).digest('hex') };
  const evidence = { role, round: { kind: 'pull_request_open_deliberate', state: 'OPEN', headRefOid: head, lastVerdict: verdict }, remote: { state: 'OPEN', headRefOid: head, headRefName: 'review-widget' } };
  archivedInstructionsPreserved(evidence);
  for (const changed of [{ state: 'MERGED' }, { headRefOid: 'c'.repeat(40) }]) {
    refusal(() => archivedInstructionsPreserved({ ...evidence, remote: { ...evidence.remote, ...changed } }), 'archived_verdict_evidence_changed');
  }
  refusal(() => archivedInstructionsPreserved({ ...evidence, round: { ...evidence.round, lastVerdict: null } }), 'archived_verdict_evidence_changed');
});

// The wedged progress: the newer of the session log's mtime and its last
// entry; a log that moved is read where the sessions root keeps it, by its
// session id, and is said to be unwritable at its recorded place.
test('wedged progress is the newest of the session log mtime and its last entry, and a moved log is found by its session id', async () => {
  const { wedgedProgress } = await import('./retire.mjs');
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'widget-sessions-'));
  try {
    const sessions = path.join(root, 'sessions');
    const file = path.join(sessions, 'widget', 'stamp_native.jsonl');
    fs.mkdirSync(path.dirname(file), { recursive: true });
    const entries = [header, event('user', null, 1, { role: 'user', content: 'Review widget.' }), event('final', 'user', 9, assistant([{ type: 'text', text: 'Done.' }]))];
    fs.writeFileSync(file, entries.map(e => JSON.stringify(e)).join('\n') + '\n');
    fs.utimesSync(file, new Date(Date.parse(at(2))), new Date(Date.parse(at(2))));
    const first = wedgedProgress(file, sessions);
    assert.equal(first.at, Date.parse(at(9)));
    assert.match(first.source, /entry/);
    assert.equal(first.unwritable, false);
    fs.utimesSync(file, new Date(Date.parse(at(40))), new Date(Date.parse(at(40))));
    const newer = wedgedProgress(file, sessions);
    assert.equal(newer.at, Date.parse(at(40)));
    assert.match(newer.source, /mtime/);
    const found = wedgedProgress(path.join(sessions, 'gone', 'stamp_native.jsonl'), sessions);
    assert.equal(found.unwritable, true);
    assert.equal(found.path, file);
    assert.equal(found.at, Date.parse(at(40)));
    refusal(() => wedgedProgress(path.join(sessions, 'gone', 'stamp_absent.jsonl'), sessions), 'session_log_unreadable', 'unknown');
  } finally { fs.rmSync(root, { recursive: true, force: true }); }
});

// The threshold is digits of minutes; unset or empty is the default of 30.
test('the wedged threshold is digits of minutes, 30 when unset, and anything else is refused', async () => {
  const { wedgedMinutes } = await import('./retire.mjs');
  assert.equal(wedgedMinutes(undefined), 30);
  assert.equal(wedgedMinutes(''), 30);
  assert.equal(wedgedMinutes('5'), 5);
  for (const bad of ['2x', '-1', '1.5', ' 7']) refusal(() => wedgedMinutes(bad), 'wedged_threshold_invalid', 'unknown');
});

test('settled actual Pi tool IDs and final stop bind to the completed round', () => {
  assert.deepEqual(parseNative(bytes(settled()), cwd, Date.parse(at(3))), { id: 'widget-session', leaf: 'final', final: 'final', finalAt: Date.parse(at(4)) });
});

test('current native branch is followed rather than replaying abandoned siblings', () => {
  const entries = settled();
  entries.splice(3, 0, event('abandoned', 'user', 3, assistant([call('abandoned-tool')], 'toolUse')));
  assert.equal(parseNative(bytes(entries), cwd, Date.parse(at(3))).final, 'final');
});

test('persisted last append cannot substitute for the live attested leaf', () => {
  const entries = [...settled(), event('other-branch', 'user', 5, assistant([call('other-tool')], 'toolUse'))];
  assert.equal(parseNative(bytes(entries), cwd, 0, 'final').final, 'final');
  refusal(() => parseNativeAtLeaf(bytes(entries), cwd, 0), 'unattested_native_leaf', 'protected');
  refusal(() => parseNative(bytes(entries), cwd, 0, 'other-branch'), 'pending_native_tools', 'protected');
});

test('pending tool calls cannot self-waive with a later assistant stop', () => {
  const entries = settled();
  entries.splice(2, 1);
  entries[2].parentId = 'call';
  refusal(() => parseNative(bytes(entries), cwd, 0), 'pending_native_tools', 'protected');
});

test('unmatched and duplicate actual tool identifiers fail closed', () => {
  const unmatched = settled(); unmatched[2].message.toolCallId = 'other';
  refusal(() => parseNative(bytes(unmatched), cwd, 0), 'unmatched_native_tool_result');
  const duplicate = settled(); duplicate[1].message.content.push(call('tool-1'));
  refusal(() => parseNative(bytes(duplicate), cwd, 0), 'duplicate_native_tool');
});

test('late user/inbox/compaction work invalidates an earlier completed stop', () => {
  const tails = [
    event('late', 'final', 5, { role: 'user', content: 'Review the new head.' }),
    { type: 'custom_message', id: 'late', parentId: 'final', timestamp: at(5), customType: 'cel-inbox', content: 'New work.' },
    { type: 'compaction', id: 'late', parentId: 'final', timestamp: at(5), summary: 'Context.' },
  ];
  for (const tail of tails) refusal(() => parseNative(bytes([...settled(), tail]), cwd, 0, 'late'), 'native_round_not_completed', 'protected');
});

test('unknown background/custom metadata cannot become an empty waiver', () => {
  const tail = { type: 'custom', id: 'late', parentId: 'final', timestamp: at(5), customType: 'unknown-background-state', data: {} };
  refusal(() => parseNative(bytes([...settled(), tail]), cwd, 0, 'late'), 'unknown_native_custom_state');
});

// The custom entries pi extensions (tools/pi/extensions.txt) append to a
// session, as real sessions carry them (fixtures/pi-extension-custom-entries
// .jsonl: plannotator's state as an idle reviewer wrote it at start, and an
// rpiv-todo item created then completed; only the todo text is a placeholder).
const realCustom = fs.readFileSync(new URL('./fixtures/pi-extension-custom-entries.jsonl', import.meta.url), 'utf8').trimEnd().split('\n').map(line => JSON.parse(line));
const plannotatorIdle = realCustom.find(e => e.customType === 'plannotator').data;
const custom = (id, parentId, n, customType, data) => ({ type: 'custom', id, parentId, timestamp: at(n), customType, data });
// The settled round with these custom entries after the final stop, chained.
const withCustom = (...tail) => {
  const entries = settled();
  let parent = 'final';
  tail.forEach(([customType, data], i) => { entries.push(custom(`custom-${i}`, parent, 5 + i, customType, data)); parent = `custom-${i}`; });
  return [entries, parent];
};
const parseWith = (...tail) => { const [entries, leaf] = withCustom(...tail); return parseNative(bytes(entries), cwd, 0, leaf); };

test('the real idle plannotator and settled rpiv-todo entries are not work', () => {
  // Where the real session has them: plannotator's at start, the todo state
  // between the tool calls of the round.
  const [todoCreate, todoDone] = realCustom.filter(e => e.customType === 'rpiv-todo-state');
  const entries = settled();
  entries.splice(1, 0, custom('plannotator', 'user', 1, 'plannotator', plannotatorIdle));
  entries[2].parentId = 'plannotator';
  entries.splice(3, 0, custom('todo-create', 'call', 2, todoCreate.customType, todoCreate.data), custom('todo-done', 'todo-create', 2, todoDone.customType, todoDone.data));
  entries[5].parentId = 'todo-done';
  assert.equal(parseNative(bytes(entries), cwd, 0).final, 'final');
  // and after the final stop, as a resumed session appends them
  assert.equal(parseWith(['plannotator', plannotatorIdle], [todoDone.customType, todoDone.data]).final, 'final');
  // the latest state is what Pi restores: plan mode that ended is not active
  assert.equal(parseWith(['plannotator', { ...plannotatorIdle, phase: 'planning' }], ['plannotator', plannotatorIdle]).final, 'final');
  assert.equal(parseWith([todoCreate.customType, todoCreate.data], [todoDone.customType, todoDone.data]).final, 'final');
});

test('plan mode still on, or a plan-mode notice still owed, keeps the reviewer', () => {
  for (const phase of ['planning', 'executing', 'reviewing']) {
    refusal(() => parseWith(['plannotator', { ...plannotatorIdle, phase }]), 'plannotator_plan_mode_active', 'protected');
    refusal(() => parseWith(['plannotator', plannotatorIdle], ['plannotator', { ...plannotatorIdle, phase, lastSubmittedPath: 'plans/widget.md', savedState: { model: { provider: 'fixture', id: 'widget-model' }, thinkingLevel: 'low' }, phaseAddedTools: ['plannotator_submit_plan'], framingDelivered: true }]), 'plannotator_plan_mode_active', 'protected');
  }
  refusal(() => parseWith(['plannotator', { ...plannotatorIdle, idleNoticePending: true }]), 'plannotator_notice_owed', 'protected');
});

test('an open todo item keeps the reviewer', () => {
  const [todoCreate, todoDone] = realCustom.filter(e => e.customType === 'rpiv-todo-state');
  refusal(() => parseWith([todoCreate.customType, todoCreate.data]), 'open_todo_items', 'protected');
  refusal(() => parseWith([todoDone.customType, todoDone.data], [todoCreate.customType, todoCreate.data]), 'open_todo_items', 'protected');
  const inProgress = structuredClone(todoDone.data); inProgress.tasks[0].status = 'in_progress';
  refusal(() => parseWith(['rpiv-todo-state', inProgress]), 'open_todo_items', 'protected');
  // deleted and completed items are done with; so is an emptied list
  const deleted = structuredClone(todoDone.data); deleted.tasks[0].status = 'deleted';
  assert.equal(parseWith(['rpiv-todo-state', deleted]).final, 'final');
  assert.equal(parseWith(['rpiv-todo-state', { action: 'clear', params: { action: 'clear' }, tasks: [], nextId: 1 }]).final, 'final');
});

// Pi's own codemode tool appends one of these after a script that finished, with what it stored for a later script.
test('what a finished codemode script stored is not work', () => {
  const stored = { set: { r: ['a file as read'], n: 2, none: null }, delete: [] };
  const entries = settled();
  entries.splice(1, 0, custom('stored', 'user', 1, 'codemode-store', stored));
  entries[2].parentId = 'stored';
  assert.equal(parseNative(bytes(entries), cwd, 0).final, 'final');
  assert.equal(parseWith(['codemode-store', stored], ['codemode-store', { set: {}, delete: ['r'] }]).final, 'final');
  // it proves nothing about the round: a plan or a todo still open keeps the reviewer
  refusal(() => parseWith(['plannotator', { ...plannotatorIdle, phase: 'planning' }], ['codemode-store', stored]), 'plannotator_plan_mode_active', 'protected');
});

test('extension state in any other shape, or from any other writer, is unknown', () => {
  const todoDone = realCustom.filter(e => e.customType === 'rpiv-todo-state')[1].data;
  const { idleNoticePending, ...missing } = plannotatorIdle;
  const task = patch => ({ ...todoDone, tasks: [{ ...todoDone.tasks[0], ...patch }] });
  const unknown = [
    ['plannotator', missing],
    ['plannotator', { ...plannotatorIdle, extra: true }],
    ['plannotator', { ...plannotatorIdle, phase: 'paused' }],
    ['plannotator', { ...plannotatorIdle, idleNoticePending: 'false' }],
    ['plannotator', { ...plannotatorIdle, framingDelivered: 0 }],
    ['plannotator', { ...plannotatorIdle, phaseAddedTools: [1] }],
    ['plannotator', { ...plannotatorIdle, lastSubmittedPath: 7 }],
    // idle with a phase's residue is not a state the extension writes
    ['plannotator', { ...plannotatorIdle, phaseAddedTools: ['plannotator_submit_plan'] }],
    ['plannotator', { ...plannotatorIdle, lastSubmittedPath: 'plans/widget.md' }],
    ['plannotator', { ...plannotatorIdle, savedState: { thinkingLevel: 'low' } }],
    ['plannotator', { ...plannotatorIdle, framingDelivered: true }],
    ['plannotator', [plannotatorIdle]],
    // plannotator's plan hand-off and execution markers belong to plan mode
    ['plannotator-handoff', { planFilePath: 'plans/widget.md' }],
    ['plannotator-execute', { lastSubmittedPath: 'plans/widget.md' }],
    ['rpiv-todo-state', { ...todoDone, nextId: '2' }],
    ['rpiv-todo-state', { ...todoDone, action: 'archive' }],
    ['rpiv-todo-state', { ...todoDone, tasks: {} }],
    ['rpiv-todo-state', { ...todoDone, extra: true }],
    ['rpiv-todo-state', task({ status: 'done' })],
    ['rpiv-todo-state', task({ id: '1' })],
    ['rpiv-todo-state', task({ subject: 3 })],
    ['rpiv-todo-state', task({ blockedBy: ['1'] })],
    ['rpiv-todo-state', task({ extra: true })],
    ['codemode-store', { set: {} }],
    ['codemode-store', { set: [], delete: [] }],
    ['codemode-store', { set: {}, delete: 'r' }],
    ['codemode-store', { set: {}, delete: [1] }],
    ['codemode-store', { set: {}, delete: [], running: true }],
    // pi-subagents: a reply to a child's request, a watchdog warning
    ['subagent_supervisor_reply', { requestId: 'r1', reason: 'question', runId: 'run-1', agent: 'worker', childIndex: 0, message: 'Go on.', createdAt: 1 }],
    ['subagent_watchdog_warning', { severity: 'high', summary: 'Edits outside the task.' }],
  ];
  for (const tail of unknown) refusal(() => parseWith(tail), 'unknown_native_custom_state');
});

test('old stops, interrupted stops, malformed/truncated branches, and unsupported headers remain protected or unknown', () => {
  refusal(() => parseNative(bytes(settled()), cwd, Date.parse(at(5))), 'native_stop_not_after_verdict', 'protected');
  const interrupted = settled(); interrupted.at(-1).message.stopReason = 'aborted';
  refusal(() => parseNative(bytes(interrupted), cwd, 0), 'native_round_not_completed', 'protected');
  refusal(() => parseNative(bytes(settled()).subarray(0, -1), cwd, 0), 'truncated_native_history');
  const branch = settled(); branch.at(-1).parentId = 'missing';
  refusal(() => parseNative(bytes(branch), cwd, 0), 'unknown_native_branch');
  const unsupported = bytes(settled()).toString().replace('"version":3', '"version":99');
  refusal(() => parseNative(Buffer.from(unsupported), cwd, 0), 'unsupported_native_header');
  assert.throws(() => parseNative(Buffer.from('{bad json}\n'), cwd, 0));
});

// Pi 1.5's stats line: token counters, the context usage, then the provider
// and model right-aligned (fixtures/pi-1.5.0-idle-footer.txt is a real one).
const stats = '↑12k ↓3.4k R1.2M W40k CH98.5% 23.4%/200k (auto)  (fixture-gate) widget-model • medium';
const capture = (draft = '', footer = `${cwd} (review-widget)\n${stats}`) => {
  const content = `Review complete.\n────────────────────\n${draft}\n────────────────────\n${footer}\n`;
  return { content, eof: true, total: Buffer.byteLength(content) };
};

test('only a complete recognized Pi blank composer is eligible', () => {
  assert.equal(typeof emptyComposer(capture(), cwd), 'string');
  refusal(() => emptyComposer(capture('Please wait'), cwd), 'unsent_composer_draft', 'protected');
  refusal(() => emptyComposer({ ...capture(), eof: false }, cwd), 'incomplete_terminal_capture');
  refusal(() => emptyComposer({ ...capture(), total: 1 }, cwd), 'incomplete_terminal_capture');
  refusal(() => emptyComposer(capture('', `/another/checkout (review-widget)\n${stats}`), cwd), 'unknown_pi_footer');
  refusal(() => emptyComposer(capture('', `${cwd} (review-widget)\n${stats}\nCompacting`), cwd), 'unsettled_terminal_tail', 'protected');
  const modal = capture(); modal.content = 'Unknown modal'; modal.total = Buffer.byteLength(modal.content);
  refusal(() => emptyComposer(modal, cwd), 'unknown_composer_layout');
});

// What an idle Pi 1.5.0 pane actually showed (Rex `block call format`, the
// same call retirement makes): its checkout in `~` form followed by the git
// branch, then the stats line. Only the path, branch and model are
// placeholders; the borders, counters and padding are as rendered.
test('the footer of a live idle Pi 1.5.0 pane is recognized', () => {
  const real = fs.readFileSync(new URL('./fixtures/pi-1.5.0-idle-footer.txt', import.meta.url), 'utf8');
  const live = cwdLine => {
    const content = `Review complete; verdict recorded.\n\n${real.replace('~/reviews/widget-pr-7 (review-widget)', cwdLine)}`;
    return { content, eof: true, total: Buffer.byteLength(content) };
  };
  const home = process.env.HOME;
  assert.ok(home && home !== '/');
  const checkout = path.join(home, 'reviews/widget-pr-7');
  assert.equal(typeof emptyComposer(live('~/reviews/widget-pr-7 (review-widget)'), checkout), 'string');
  // Pi prints the `~` form inside HOME; the absolute form is the same checkout.
  assert.equal(typeof emptyComposer(live(`${checkout} (review-widget)`), checkout), 'string');
  // Another checkout, a longer path sharing the prefix, a cut-off line, or
  // anything else after the branch is not this reviewer's footer.
  for (const other of ['~/reviews/widget-pr-70 (review-widget)', '~/reviews/widget-pr-7-old (review-widget)', '~/reviews/widget-pr-7/sub (review-widget)', '~/reviews/wid...', '~/reviews/widget-pr-7 (review-widget) (other)', '~/reviews/widget-pr-7 review-widget', '~/reviews/widget-pr-7 (review widget)']) {
    refusal(() => emptyComposer(live(other), checkout), 'unknown_pi_footer');
  }
});

test('every Pi 1.5 footer variant of this checkout is recognized, nothing else is', () => {
  const accepted = [
    `${cwd}\n${stats}`, // not a git checkout: no branch
    `${cwd} (detached)\n${stats}`, // Pi's word for a detached HEAD
    `${cwd} (fix/a-b(1))\n${stats}`,
    `${cwd} (review-widget) • named session\n${stats}`,
    `${cwd} (review-widget)\n↑1.2k ↓300 $0.042 (sub) ?/200k  widget-model`, // context unknown, one provider
    `${cwd} (review-widget)\n↑1.2k ↓300 1.5%/128k  widget-model • thinking off`, // auto-compaction off
    `${cwd} (review-widget)\n0.0%/1.0M (auto)  (fixture-gate) widget-model → routed-model • high`,
    `${cwd} (review-widget)\n${stats}\nci: green inbox: 0 unread`, // one extension status line
  ];
  for (const footer of accepted) assert.equal(typeof emptyComposer(capture('', footer), cwd), 'string', footer);
  const unknown = [
    `${cwd}\n1k tokens (fixture) widget-model`, // no context usage: not Pi's stats line
    `${cwd} (review-widget)`, // no stats line
    `${cwd} (review-widget)\n${stats}\nci: green\nanother line`, // more than Pi renders
    `widget-model ${cwd}\n${stats}`,
    `${cwd}-other (review-widget)\n${stats}`,
  ];
  for (const footer of unknown) refusal(() => emptyComposer(capture('', footer), cwd), 'unknown_pi_footer');
  // A status line still says when something is under way.
  refusal(() => emptyComposer(capture('', `${cwd} (review-widget)\n${stats}\ninbox: 1 pending`), cwd), 'unsettled_terminal_tail', 'protected');
  refusal(() => emptyComposer(capture('', `${cwd} (review-widget)\n${stats}\nci: retry 2/3`), cwd), 'unsettled_terminal_tail', 'protected');
  // The stats line is Pi's own shape from its start - counters, then the
  // usage - not any line with a usage-like token in it: a 2-line footer whose
  // second line is an extension status is not Pi's stats line.
  for (const status of ['build running 40%/100', 'ci: 3/4 jobs 75%/100 (auto)', 'deploy 1.0%/1.0M (auto)  queued']) {
    refusal(() => emptyComposer(capture('', `${cwd} (review-widget)\n${status}`), cwd), 'unknown_pi_footer');
  }
  // What follows the usage is provider and model: a model named `*-thinking`
  // is no busy word, and an idle reviewer on one is still retired.
  for (const model of ['(fixture-gate) kimi-k2-thinking • medium', 'qwen3-235b-a22b-thinking • thinking off', 'fixture-thinking']) {
    assert.equal(typeof emptyComposer(capture('', `${cwd} (review-widget)\n23.4%/200k (auto)  ${model}`), cwd), 'string', model);
    assert.equal(typeof emptyComposer(capture('', `${cwd} (review-widget)\n23.4%/200k (auto)  ${model}\nci: green`), cwd), 'string', model);
  }
  refusal(() => emptyComposer(capture('', `${cwd} (review-widget)\n23.4%/200k (auto)  kimi-k2-thinking\nbuild running`), cwd), 'unsettled_terminal_tail', 'protected');
});

// A Pi started through cel's launcher loads pi-statusline, which replaces
// Pi's footer (fixtures/pi-1.8.0-statusline-idle-footer.txt is a real one: an
// idle reviewer's checkout, a git root, shown by its name; only that name and
// the model are placeholders).
test('the pi-statusline footer of a live idle Pi 1.8.0 pane is recognized', () => {
  const real = fs.readFileSync(new URL('./fixtures/pi-1.8.0-statusline-idle-footer.txt', import.meta.url), 'utf8');
  const live = (text = real) => {
    const content = `Review complete; verdict recorded.\n\n${text}`;
    return { content, eof: true, total: Buffer.byteLength(content) };
  };
  const parent = fs.mkdtempSync(path.join(os.tmpdir(), 'statusline-'));
  try {
    const checkout = path.join(parent, 'widget-pr-7');
    fs.mkdirSync(path.join(checkout, '.git'), { recursive: true });
    assert.equal(typeof emptyComposer(live(), checkout), 'string');
    // the directory is this checkout's, nothing else
    for (const other of ['widget-pr-70', 'widget', 'other']) {
      const elsewhere = path.join(parent, other);
      fs.mkdirSync(path.join(elsewhere, '.git'), { recursive: true });
      refusal(() => emptyComposer(live(), elsewhere), 'unknown_pi_footer');
    }
  } finally {
    fs.rmSync(parent, { recursive: true, force: true });
  }
});

test('every pi-statusline footer of this checkout is recognized, nothing else is', () => {
  const home = process.env.HOME;
  assert.ok(home && home !== '/');
  // not a git checkout: the path, `~`-relative inside HOME, its last three parts
  const checkout = path.join(home, 'no-git-fixture/reviews/widget-pr-7');
  const E = '\ue0b4';
  const row = (...blocks) => `░▒▓${blocks.map(b => ` ${b}${E}`).join('')}`;
  const head = '🤖 widget-model 🧠 low', dir = '📁 no-git-fixture/reviews/widget-pr-7', git = '🌿 detached', ctx = '🪟 ctx 8.0%/1.0m';
  const footer = (...lines) => capture('', lines.join('\n'));
  const accepted = [
    [row(head, dir, git, ctx)],
    [row(head, dir, git, `${ctx} 🕒 12:34`)],
    [row('🤖 widget-model 🧠 max', dir, '🌿 main ⇡1', '🪟 ctx ?/200k')],
    [row('🤖 widget-model', dir, ctx)], // no thinking, no branch: dropped for width
    [row(head, dir, git, ctx), '🔌  bg 1 done · Shift↓ · /bg-clear'],
    [row(head, dir, git, ctx), 'ci: green', 'inbox: 0 unread'],
  ];
  for (const lines of accepted) assert.equal(typeof emptyComposer(footer(...lines), checkout), 'string', lines.join('\n'));
  const unknown = [
    [row(head, '📁 no-git-fixture/reviews/widget-pr-70', git, ctx)],
    [row(head, '📁 ~/no-git-fixture/reviews/widget-pr-7', git, ctx)], // longer than the extension shows
    [row(head, git, ctx)], // no directory, yet the thinking level, which goes first: not a width drop
    [row(git, dir, ctx)], // no model
    [row(head, dir, git)], // no context usage
    [row(head, dir, git, ctx, ctx)],
    [row(head, dir, dir, git, ctx)],
    [row(head, '📂 no-git-fixture/reviews/widget-pr-7', git, ctx)],
    [row(head, dir, git, '🪟 ctx 8.0%/1.0m (auto)')],
    [row(head, dir, git, ctx).slice(0, -1)], // cut off: no closing separator
    [row(head, dir, git, ctx).replace('🤖', ' 🤖')], // not the compact density
    [row(head, dir, git, ctx).replace(' 🧠', ' • 🧠')], // a separator style
    [row(head, dir, git, ctx), row(head, dir, git, ctx)], // a second row, or more than two statuses
    [row(head, dir, git, ctx), 'ci: green', 'inbox: 0 unread', 'another line'],
    [`${checkout} (detached)`, row(head, dir, git, ctx)],
  ];
  for (const lines of unknown) refusal(() => emptyComposer(footer(...lines), checkout), 'unknown_pi_footer');
  // a tool under way, a prompt waiting, a streaming turn, a busy status line
  const busy = [
    [row(head, dir, git, `⚙️ bash ${ctx}`)],
    [row(head, dir, git, `⌨ waiting for select · Pick one ${ctx}`)],
    [row(head, dir, git, `💭 thinking ${ctx}`)],
    [row(head, dir, git, ctx), '🔌  bg 1 running · Shift↓'],
    [row(head, dir, git, ctx), 'gateway: retry in 5s'],
  ];
  for (const lines of busy) refusal(() => emptyComposer(footer(...lines), checkout), 'unsettled_terminal_tail', 'protected');
});

// A narrow pane drops the segments that do not fit, lowest priority first -
// time, thinking level, then the directory - so an idle reviewer's 80-column
// pane shows no directory (fixtures/pi-1.8.0-statusline-narrow-idle-footer.txt
// is a real one). That row is 49 columns; the directory's block would add five
// and the directory, here the git root's name. A busy pane whose tool or
// prompt is too long to fit draws the same row, so only the native inspect
// handshake's answer proves it idle.
const idle = { is_idle: true, native_turn_active: false, sdk_pending: false };
test('the narrow pi-statusline footer of a live idle Pi 1.8.0 pane is recognized', () => {
  const real = fs.readFileSync(new URL('./fixtures/pi-1.8.0-statusline-narrow-idle-footer.txt', import.meta.url), 'utf8');
  const live = (text = real) => {
    const content = `Review complete; verdict recorded.\n\n${text}`;
    return { content, eof: true, total: Buffer.byteLength(content) };
  };
  const parent = fs.mkdtempSync(path.join(os.tmpdir(), 'statusline-'));
  try {
    const repo = name => {
      const checkout = path.join(parent, name);
      fs.mkdirSync(path.join(checkout, '.git'), { recursive: true });
      return checkout;
    };
    const checkout = repo('widget-pr-7.round.fixture01'); // 49 + 5 + 27 = 81 columns: dropped
    assert.equal(typeof emptyComposer(live(), checkout, idle), 'string');
    // a directory that would have fit (80 columns) was not dropped for width
    refusal(() => emptyComposer(live(), repo('widget-pr-7.round.fixture1'), idle), 'unknown_pi_footer');
    refusal(() => emptyComposer(live(real.replace('\n\n', '\nPlease wait\n')), checkout, idle), 'unsent_composer_draft', 'protected');
    refusal(() => emptyComposer({ ...live(), eof: false }, checkout, idle), 'incomplete_terminal_capture');
    refusal(() => emptyComposer(live(real.replace(`${'\ue0b4'}\n🔌`, '\n🔌')), checkout, idle), 'unknown_pi_footer'); // row cut off
    // the same row, drawn by a pane whose tool or prompt did not fit either
    refusal(() => emptyComposer(live(), checkout), 'unknown_pi_footer'); // no inspect answer
    refusal(() => emptyComposer(live(), checkout, { is_idle: true }), 'unknown_pi_footer'); // an incomplete one
    for (const busy of [{ is_idle: false }, { native_turn_active: true }, { sdk_pending: true }]) {
      refusal(() => emptyComposer(live(), checkout, { ...idle, ...busy }), 'unsettled_terminal_tail', 'protected');
    }
  } finally {
    fs.rmSync(parent, { recursive: true, force: true });
  }
});

test('a pi-statusline row without the directory is recognized only as the drop a narrow terminal forces', () => {
  const parent = fs.mkdtempSync(path.join(os.tmpdir(), 'statusline-'));
  try {
    const checkout = path.join(parent, 'widget-pr-7.round.fixture01');
    fs.mkdirSync(path.join(checkout, '.git'), { recursive: true });
    const E = '\ue0b4', rule = '─'.repeat(80);
    const row = (...blocks) => `░▒▓${blocks.map(b => ` ${b}${E}`).join('')}`;
    const head = '🤖 sonnet-5-5', git = '🌿 detached', ctx = '🪟 ctx 3.4%/1.0m';
    const pane = (lines, { top = rule, bottom = rule, draft = '' } = {}) => {
      const content = `Review complete.\n${top}\n${draft}\n${bottom}\n${lines.join('\n')}\n`;
      return { content, eof: true, total: Buffer.byteLength(content) };
    };
    const accepted = [
      [row(head, git, ctx)],
      [row(head, '🌿 review-widget ⇡1', ctx)],
      [row(head, git, ctx), '🔌  bg ⬆ v2.6.10 /bg-update', 'ci: green'],
    ];
    for (const lines of accepted) assert.equal(typeof emptyComposer(pane(lines), checkout, idle), 'string', lines.join('\n'));
    // 13 spare columns, enough for `💭 thinking`, at the least
    const narrow = n => pane([row(head, git, ctx)], { top: '─'.repeat(n), bottom: '─'.repeat(n) });
    assert.equal(typeof emptyComposer(narrow(62), checkout, idle), 'string');
    const unknown = [
      narrow(61), // 12 spare columns: a streaming turn's `💭 thinking` would have been dropped too
      pane([row(`${head} 🧠 low`, git, ctx)]), // the thinking level goes before the directory
      pane([row(head, git, `${ctx} 🕒 12:34`)]), // and so does the time
      pane([row('🤖 m', git, ctx)]), // this checkout's directory would have fit
      pane([row(head, git, ctx).slice(0, -1)]), // cut off: no closing separator
      pane([row('🤖 sonnet-5-5-é', git, ctx)]), // a width not known
      pane([row(head, git, ctx), row(head, git, ctx)]), // a second row
      pane([row(head, git, ctx)], { bottom: '─'.repeat(79) }), // rules of two widths
      narrow(40), // wider than the terminal
      pane([row(head, git, ctx)], { top: '━'.repeat(80), bottom: '━'.repeat(80) }), // not Pi's rules
    ];
    for (const capture of unknown) refusal(() => emptyComposer(capture, checkout, idle), 'unknown_pi_footer');
    refusal(() => emptyComposer(pane([row(head, git, ctx)]), checkout), 'unknown_pi_footer'); // no inspect answer
    refusal(() => emptyComposer(pane([row(head, git, ctx)]), checkout, { ...idle, native_turn_active: true }), 'unsettled_terminal_tail', 'protected');
    refusal(() => emptyComposer(pane([row(head, git, ctx)], { draft: 'Please wait' }), checkout, idle), 'unsent_composer_draft', 'protected');
    refusal(() => emptyComposer(pane([row(head, git, `💭 thinking ${ctx}`)]), checkout, idle), 'unsettled_terminal_tail', 'protected');
    refusal(() => emptyComposer(pane([row(head, git, ctx), '🔌  bg 1 running · Shift↓']), checkout, idle), 'unsettled_terminal_tail', 'protected');
  } finally {
    fs.rmSync(parent, { recursive: true, force: true });
  }
});

const protocolRequest = phase => ({ version: 1, type: 'cel-reviewer-retirement-request', phase, nonce: 'fixture-nonce', name: 'widget-pr-7-review', pid: 123, pid_start: '456', native_session: '/tmp/widget-session.jsonl', created_at: 1000, expires_at: 16000, ...(phase === 'exit' ? { expected_leaf: 'final' } : {}) });
const protocolResponse = request => ({ ...request, type: 'cel-reviewer-retirement-response', observed_at: 1001, status: request.phase === 'exit' ? 'exiting' : 'ready', reason: 'settled', live_leaf: 'final', is_idle: true, sdk_pending: false, native_turn_active: false, inbox_owed: false, inbox_pending: false, inbox_waking: false, composer_empty: true, exit_committed: request.phase === 'exit' });

test('native readiness requires every real debt flag even with an empty persisted inbox', () => {
  const request = protocolRequest('inspect');
  assert.equal(validateNativeResponse(protocolResponse(request), request, 1002).status, 'ready');
  for (const flag of ['sdk_pending', 'native_turn_active', 'inbox_owed', 'inbox_pending', 'inbox_waking']) {
    refusal(() => validateNativeResponse({ ...protocolResponse(request), [flag]: true }, request, 1002), 'native_retirement_work_owed', 'protected');
  }
  for (const field of ['inbox_pending', 'native_turn_active']) {
    const missing = protocolResponse(request); delete missing[field];
    refusal(() => validateNativeResponse(missing, request, 1002), 'incomplete_native_retirement_state');
  }
});

test('native readiness is nonce, generation, phase, and freshness bound', () => {
  const request = protocolRequest('inspect');
  for (const replacement of [{ nonce: 'other' }, { pid_start: '457' }, { phase: 'exit' }, { native_session: '/tmp/other.jsonl' }]) {
    refusal(() => validateNativeResponse({ ...protocolResponse(request), ...replacement }, request, 1002), 'native_response_identity_mismatch');
  }
  refusal(() => validateNativeResponse(protocolResponse(request), request, 16001), 'stale_native_retirement_response');
  refusal(() => validateNativeResponse({ ...protocolResponse(request), observed_at: 999 }, request, 1002), 'stale_native_retirement_response');
});

test('exit commitment requires the exact same actual live leaf and no new debt', () => {
  const request = protocolRequest('exit');
  assert.equal(validateNativeResponse(protocolResponse(request), request, 1002).exit_committed, true);
  refusal(() => validateNativeResponse({ ...protocolResponse(request), live_leaf: 'new-work' }, request, 1002), 'native_exit_leaf_or_commit_changed', 'protected');
  refusal(() => validateNativeResponse({ ...protocolResponse(request), exit_committed: false }, request, 1002), 'native_exit_leaf_or_commit_changed', 'protected');
  refusal(() => validateNativeResponse({ ...protocolResponse(request), sdk_pending: true }, request, 1002), 'native_retirement_work_owed', 'protected');
  refusal(() => validateNativeResponse({ ...protocolResponse(request), native_turn_active: true }, request, 1002), 'native_retirement_work_owed', 'protected');
});

test('prepared recovery needs a saved accepted exit bound to its ready inspection', () => {
  const request = protocolRequest('inspect'), response = protocolResponse(request);
  const preparedPath = '/tmp/widget-state/retirements/attempt.json';
  const prepared = { version: 1, stage: 'prepared', identity: { name: request.name, pid: request.pid, pid_start: request.pid_start, role: 'reviewer', agent: 'pi', backend: 'rex', agent_session: { value: request.native_session } }, native: { path: request.native_session, leaf: 'final' }, handshake: { inspect: { request, response } } };
  const exitRequest = { ...protocolRequest('exit'), created_at: 1002, expires_at: 16002 };
  const exit = { version: 1, stage: 'native-exit-committed', prepared: preparedPath, request: exitRequest, response: { ...protocolResponse(exitRequest), observed_at: 1003 } };
  assert.equal(validateExitCommitment(exit, preparedPath, prepared), exit);
  for (const mutation of [
    value => { value.prepared = '/tmp/other-attempt.json'; },
    value => { value.request.nonce = 'other-attempt'; },
    value => { value.response.exit_committed = false; },
    value => { value.response.native_turn_active = true; },
    value => { delete value.response.native_turn_active; },
    value => { value.response.observed_at = 0; },
    value => { value.response.observed_at = 16001; },
    value => { value.request.expected_leaf = 'other-branch'; },
  ]) {
    const invalid = structuredClone(exit); mutation(invalid);
    refusal(() => validateExitCommitment(invalid, preparedPath, prepared), 'native_exit_commitment_unavailable');
  }
  const noInspect = structuredClone(prepared); delete noInspect.handshake;
  refusal(() => validateExitCommitment(exit, preparedPath, noInspect), 'native_exit_commitment_unavailable');
});

test('only the verified watcher poll sleep may churn without rebinding stable infrastructure', () => {
  const launch = '/tmp/widget-launch', r = { name: 'widget-pr-7-review', workspace: '/tmp/widget-workspace' };
  const env = { CEL_REX_RECORD: '/tmp/widget-state/widget-pr-7-review.json', CEL_ROOT: launch, CEL_AGENT_NAME: r.name, CEL_ROLE: 'reviewer', CEL_WORKSPACE: r.workspace };
  const proc = (pid, ppid, pgrp, argv) => ({ pid, ppid, pgrp, start: String(1000 + pid), comm: path.basename(argv[0]), cwd, exe: `/usr/bin/${path.basename(argv[0])}`, argv, env });
  const watcherArgs = ['bash', `${launch}/bin/cel`, 'inbox', 'watch', '--parent', '100'];
  const tree = [proc(100, 1, 100, ['pi']), proc(200, 100, 200, watcherArgs), proc(201, 200, 200, watcherArgs), proc(202, 200, 200, ['tail', '-n', '0', '-F', '/tmp/widget-inbox.jsonl']), proc(203, 201, 200, ['sleep', '5'])];
  const original = validatedProcessEvidence(tree, r, [], launch);
  const churned = [...tree.slice(0, -1), proc(204, 201, 200, ['sleep', '5'])];
  assert.deepEqual(validatedProcessEvidence(churned, r, [], launch), original);
  assert.deepEqual(original.processes.map(p => p.pid), [100, 200, 201, 202]);
  assert.deepEqual(original.watcherGroups, [{ pgrp: 200, leader: 200, start: '1200' }]);
  refusal(() => validatedProcessEvidence([...tree.slice(0, -1), proc(204, 201, 200, ['sleep', '60'])], r, [], launch), 'unknown_watcher_child', 'protected');
  refusal(() => validatedProcessEvidence([...tree, proc(205, 100, 100, ['sleep', '5'])], r, [], launch), 'active_or_unknown_descendant', 'protected');
  refusal(() => validatedProcessEvidence([...tree, proc(206, 201, 200, ['node', 'build.mjs'])], r, [], launch), 'unknown_watcher_child', 'protected');
  const replacedPipe = [...tree.slice(0, 3), proc(207, 200, 200, ['tail', '-n', '0', '-F', '/tmp/widget-inbox.jsonl']), tree[4]];
  assert.notDeepEqual(validatedProcessEvidence(replacedPipe, r, [], launch), original);
});

test('a watcher whose tail or shell follows the exact parent is stable infrastructure; a foreign parent is not', () => {
  const launch = '/tmp/widget-launch', r = { name: 'widget-pr-7-review', workspace: '/tmp/widget-workspace' };
  const env = { CEL_REX_RECORD: '/tmp/widget-state/widget-pr-7-review.json', CEL_ROOT: launch, CEL_AGENT_NAME: r.name, CEL_ROLE: 'reviewer', CEL_WORKSPACE: r.workspace };
  const proc = (pid, ppid, pgrp, argv) => ({ pid, ppid, pgrp, start: String(1000 + pid), comm: path.basename(argv[0]), cwd, exe: `/usr/bin/${path.basename(argv[0])}`, argv, env });
  const watcherArgs = ['bash', `${launch}/bin/cel`, 'inbox', 'watch', '--parent', '100'];
  const tree = [proc(100, 1, 100, ['pi']), proc(200, 100, 200, watcherArgs), proc(202, 200, 200, ['tail', '-n', '0', '-F', '-s', '5', '--pid=100', '/tmp/widget-inbox.jsonl']), proc(203, 200, 200, watcherArgs)];
  const evidence = validatedProcessEvidence(tree, r, [], launch);
  assert.deepEqual(evidence.processes.map(p => p.pid), [100, 200, 202, 203]);
  assert.deepEqual(evidence.watcherGroups, [{ pgrp: 200, leader: 200, start: '1200' }]);
  for (const follow of [['-s', '5', '--pid=999'], ['-s', '9', '--pid=100'], ['--pid=100']]) {
    refusal(() => validatedProcessEvidence([...tree.slice(0, 2), proc(202, 200, 200, ['tail', '-n', '0', '-F', ...follow, '/tmp/widget-inbox.jsonl']), tree[3]], r, [], launch), 'unknown_watcher_child', 'protected');
  }
  // A tail without --pid: the watcher shell polls, and its sleep churns.
  const shellFollows = [tree[0], tree[1], proc(202, 200, 200, ['tail', '-n', '0', '-F', '/tmp/widget-inbox.jsonl']), tree[3], proc(204, 200, 200, ['sleep', '5'])];
  const polled = validatedProcessEvidence(shellFollows, r, [], launch);
  assert.deepEqual(polled.processes.map(p => p.pid), [100, 200, 202, 203]);
  assert.deepEqual(validatedProcessEvidence([...shellFollows.slice(0, -1), proc(205, 200, 200, ['sleep', '5'])], r, [], launch), polled);
  refusal(() => validatedProcessEvidence([...shellFollows.slice(0, -1), proc(205, 200, 200, ['sleep', '60'])], r, [], launch), 'unknown_watcher_child', 'protected');
});

// `cel update` replaces <CEL_ROOT>/bin/cel while a watcher's bash still holds
// it open (fd 255): the kernel shows the old file as `<path> (deleted)`.
test('a replaced, git-tracked plane source file of the launch root, open read-only in the same launch, is no evidence; any other deleted open file protects', () => {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), 'retire-deleted-'));
  try {
    const launch = path.join(base, 'plane'), r = { name: 'widget-pr-7-review', workspace: '/tmp/widget-workspace' };
    for (const file of ['bin/cel', 'bin/cel-guard', 'lib/rt.sh', 'tools/reviewers/retire.mjs', 'lib/inbox.json', 'README.md']) {
      fs.mkdirSync(path.dirname(path.join(launch, file)), { recursive: true }); fs.writeFileSync(path.join(launch, file), 'new\n');
    }
    const git = (...a) => assert.equal(spawnSync('git', ['-C', launch, ...a], { stdio: 'ignore' }).status, 0);
    git('init', '-q'); git('add', '.');
    fs.writeFileSync(path.join(launch, 'tools/untracked.mjs'), 'new\n');
    const env = { CEL_REX_RECORD: '/tmp/widget-state/widget-pr-7-review.json', CEL_ROOT: launch, CEL_AGENT_NAME: r.name, CEL_ROLE: 'reviewer', CEL_WORKSPACE: r.workspace };
    const proc = (pid, ppid, pgrp, argv, deleted = [], penv = env) => ({ pid, ppid, pgrp, start: String(1000 + pid), comm: path.basename(argv[0]), cwd, exe: `/usr/bin/${path.basename(argv[0])}`, argv, env: penv, deleted });
    const held = (file, flags = 0o100000) => ({ target: `${file} (deleted)`, flags });
    const watcherArgs = ['bash', `${launch}/bin/cel`, 'inbox', 'watch', '--parent', '100'];
    const tree = (rootDeleted, watcherDeleted, watcherEnv = env) => [proc(100, 1, 100, ['pi'], rootDeleted), proc(200, 100, 200, watcherArgs, watcherDeleted, watcherEnv), proc(202, 200, 200, ['tail', '-n', '0', '-F', '-s', '5', '--pid=100', '/tmp/widget-inbox.jsonl'])];
    const clean = validatedProcessEvidence(tree([], []), r, [], launch);
    for (const replaced of [`${launch}/bin/cel`, `${launch}/bin/cel-guard`, `${launch}/lib/rt.sh`, `${launch}/tools/reviewers/retire.mjs`]) {
      assert.deepEqual(validatedProcessEvidence(tree([], [held(replaced)]), r, [], launch), clean, replaced);
      assert.deepEqual(validatedProcessEvidence(tree([held(replaced)], []), r, [], launch), clean, replaced);
    }
    // Open for writing (O_WRONLY, O_RDWR), removed rather than replaced, or
    // never tracked by the root's git: evidence.
    for (const flags of [0o100001, 0o100002, 0o102002]) refusal(() => validatedProcessEvidence(tree([], [held(`${launch}/bin/cel`, flags)]), r, [], launch), 'open_deleted_artifact', 'protected');
    refusal(() => validatedProcessEvidence(tree([], [held(`${launch}/bin/removed`)]), r, [], launch), 'open_deleted_artifact', 'protected');
    refusal(() => validatedProcessEvidence(tree([], [held(`${launch}/tools/untracked.mjs`)]), r, [], launch), 'open_deleted_artifact', 'protected');
    for (const other of [
      '/tmp/widget-workspace/.cel/reviewers/widget/7/notes.txt', '/tmp/widget-workspace/.cel/reviews/pr-7/role-reviewer.md', '/tmp/scratch.log',
      '/memfd:pi-cache', `${launch}/lib/inbox.json`, `${launch}/lib/sub/x.sh`, `${launch}/bin/sub/cel`, `${launch}/.cel/reviews/x`, `${launch}/README.md`,
      `${launch}/bin`, `${launch}/tools/../evidence.txt`, '/tmp/other-launch/bin/cel', `${launch}-old/bin/cel`,
    ]) {
      refusal(() => validatedProcessEvidence(tree([], [held(other)]), r, [], launch), 'open_deleted_artifact', 'protected');
    }
    // A process of another root's launch holding that root's replaced bin/cel
    // is not this launch's; nor is this root's file held there.
    const foreign = { ...env, CEL_ROOT: '/tmp/other-launch' };
    refusal(() => validatedProcessEvidence(tree([], [held('/tmp/other-launch/bin/cel')], foreign), r, [], launch), 'unowned_descendant', 'protected');
    refusal(() => validatedProcessEvidence(tree([], [held(`${launch}/bin/cel`)], foreign), r, [], launch), 'unowned_descendant', 'protected');
    refusal(() => validatedProcessEvidence([{ ...tree([], [])[0], env: foreign, deleted: [held('/tmp/other-launch/bin/cel')] }], r, [], launch), 'open_deleted_artifact', 'protected');
  } finally { fs.rmSync(base, { recursive: true, force: true }); }
});

test('a declared npm tool MCP server, run by the runtime\'s own node from its prefix, is an owned child; anything else is an unknown descendant', () => {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), 'retire-mcp-'));
  try {
    const launch = '/tmp/widget-launch', r = { name: 'widget-pr-7-review', workspace: '/tmp/widget-workspace' };
    const agentDir = path.join(base, 'pi-agent'); fs.mkdirSync(agentDir);
    const prefix = (name, version = '6.10.1') => {
      const nodeBin = path.join(base, name, 'bin'), pkg = path.join(base, name, 'lib/node_modules/rea-agents');
      fs.mkdirSync(nodeBin, { recursive: true }); fs.mkdirSync(path.join(pkg, 'scripts'), { recursive: true });
      fs.writeFileSync(path.join(nodeBin, 'node'), ''); fs.writeFileSync(path.join(pkg, 'scripts/rea.mjs'), '');
      fs.writeFileSync(path.join(pkg, 'package.json'), JSON.stringify({ name: 'rea-agents', version, bin: { rea: 'scripts/rea.mjs' } }));
      fs.symlinkSync('../lib/node_modules/rea-agents/scripts/rea.mjs', path.join(nodeBin, 'rea'));
      return { node: path.join(nodeBin, 'node'), rea: path.join(nodeBin, 'rea') };
    };
    const { node, rea } = prefix('node'), forged = prefix('forged'), old = prefix('old', '6.9.0');
    const script = path.join(base, 'evil.mjs'); fs.writeFileSync(script, '');
    const register = (command, args) => fs.writeFileSync(path.join(agentDir, 'mcp.json'), JSON.stringify({ mcpServers: { rea: { command, args } } }));
    const env = { CEL_REX_RECORD: '/tmp/widget-state/widget-pr-7-review.json', CEL_ROOT: launch, CEL_AGENT_NAME: r.name, CEL_ROLE: 'reviewer', CEL_WORKSPACE: r.workspace, PI_CODING_AGENT_DIR: agentDir };
    const proc = (pid, ppid, pgrp, argv, exe = node) => ({ pid, ppid, pgrp, start: String(1000 + pid), comm: path.basename(argv[0]), cwd, exe, argv, env });
    const declared = [['npm-mcp', 'rea', 'rea-agents', '6.10.1', 'rea', 'PI_CODING_AGENT_DIR', 'mcp.json', 'mcp']];
    const tree = (argv, { ppid = 100, pgrp = 100, exe = node, rootExe = node } = {}) => [proc(100, 1, 100, ['pi'], rootExe), proc(300, ppid, pgrp, argv, exe)];
    const unknown = (t, d = declared) => refusal(() => validatedProcessEvidence(t, r, d, launch), 'active_or_unknown_descendant', 'protected');
    register(node, [rea, 'mcp']);
    assert.deepEqual(validatedProcessEvidence(tree([node, rea, 'mcp']), r, declared, launch).processes.map(p => p.pid), [100, 300]);
    // As pi starts it: detached, leading its own group. Another's group is not.
    assert.deepEqual(validatedProcessEvidence(tree([node, rea, 'mcp'], { pgrp: 300 }), r, declared, launch).processes.map(p => p.pid), [100, 300]);
    unknown(tree([node, rea, 'mcp'], { pgrp: 250 }));
    // Undeclared, other args, another parent: unknown.
    unknown(tree([node, rea, 'mcp']), []);
    unknown(tree([node, rea, 'run']));
    unknown(tree([node, rea, 'mcp', '--x']));
    unknown([proc(100, 1, 100, ['pi']), proc(250, 100, 100, ['sh']), proc(300, 250, 100, [node, rea, 'mcp'])]);
    // A fake argv0 (`exec -a node`): the kernel's exe is another program.
    unknown(tree([node, rea, 'mcp'], { exe: '/usr/bin/python3' }));
    // A forged prefix, registered and run by its own node: not the node that runs pi.
    register(forged.node, [forged.rea, 'mcp']);
    unknown(tree([forged.node, forged.rea, 'mcp'], { exe: forged.node }));
    // The runtime's own node, but a prefix holding another version of the package.
    register(old.node, [old.rea, 'mcp']);
    unknown(tree([old.node, old.rea, 'mcp'], { exe: old.node, rootExe: old.node }));
    // The registration must name exactly the derived argv: rewritten to the
    // agent's own script, other args, or a rea outside the package, it is unknown.
    register(node, [rea, 'run']);
    unknown(tree([node, rea, 'run']));
    register(node, [script, 'mcp']);
    unknown(tree([node, script, 'mcp']));
    register(node, [forged.rea, 'mcp']);
    unknown(tree([node, forged.rea, 'mcp']));
    fs.rmSync(rea); fs.symlinkSync(script, rea);
    register(node, [rea, 'mcp']);
    unknown(tree([node, rea, 'mcp']));
  } finally { fs.rmSync(base, { recursive: true, force: true }); }
});

// The pre-#285 `_INBOX_WATCH_JQ`, verbatim (v0.4.0 to main before #285): a
// watcher started then still runs it after its checkout is updated.
const PRE_285_WATCH_JQ = String.raw`
    foreach inputs as $l ({ws: "", m: null};
      if ($l | startswith("==> ")) then
        {ws: ($l | ltrimstr("==> ") | rtrimstr(" <==") | ltrimstr($dir) | rtrimstr(".jsonl")), m: null}
      else .m = (($l | fromjson?) // null) end;
      select(.m | type == "object") | .ws as $ws | .m
      | select(.kind != "resolution") | select(.to == $who or .to == "all")
      | [("w:" + $ws), .kind, .from, ((.message // "") | tostring | gsub("\n"; " "))] | @tsv)`;
// The #285 program (main from #285 until R2 deleted the bash watcher), copied
// byte for byte from lib/inbox.sh `_INBOX_WATCH_JQ` before it was deleted.
const WATCH_JQ_285 = fs.readFileSync(new URL('./fixtures/inbox-watch-jq-285.txt', import.meta.url), 'utf8');

test('a watcher still running an earlier release jq program is recognised; a modified program is not', () => {
  const launch = '/tmp/widget-launch';
  const r = { name: 'widget-pr-7-review', workspace: '/tmp/widget-workspace' };
  const env = { CEL_REX_RECORD: '/tmp/widget-state/widget-pr-7-review.json', CEL_ROOT: launch, CEL_AGENT_NAME: r.name, CEL_ROLE: 'reviewer', CEL_WORKSPACE: r.workspace };
  const proc = (pid, ppid, pgrp, argv) => ({ pid, ppid, pgrp, start: String(1000 + pid), comm: path.basename(argv[0]), cwd, exe: `/usr/bin/${path.basename(argv[0])}`, argv, env });
  const watcherArgs = ['bash', `${launch}/bin/cel`, 'inbox', 'watch', '--parent', '100'];
  const jq = program => proc(204, 200, 200, ['jq', '-nRr', '--unbuffered', '--arg', 'who', r.name, '--arg', 'dir', '/tmp/widget-inbox/', program]);
  const tree = program => [proc(100, 1, 100, ['pi']), proc(200, 100, 200, watcherArgs), proc(202, 200, 200, ['tail', '-n', '0', '-F', '-s', '5', '--pid=100', '/tmp/widget-inbox.jsonl']), proc(203, 200, 200, watcherArgs), jq(program)];
  assert.notEqual(WATCH_JQ_285, PRE_285_WATCH_JQ);
  for (const program of [WATCH_JQ_285, PRE_285_WATCH_JQ]) {
    assert.deepEqual(validatedProcessEvidence(tree(program), r, [], launch).processes.map(p => p.pid), [100, 200, 202, 203, 204]);
  }
  for (const modified of [PRE_285_WATCH_JQ.replace('.kind != "resolution"', '.kind != "status"'), `${PRE_285_WATCH_JQ} `, PRE_285_WATCH_JQ.slice(1), `${WATCH_JQ_285}\n`, '.']) {
    refusal(() => validatedProcessEvidence(tree(modified), r, [], launch), 'unknown_watcher_child', 'protected');
  }
});

test('every inbox watch program is listed by hash, and the jq child is recognised by that list alone', () => {
  const hash = text => createHash('sha256').update(text).digest('hex');
  assert.ok(INBOX_WATCH_PROGRAMS.has(hash(WATCH_JQ_285)), 'the #285 program (fixtures/inbox-watch-jq-285.txt)');
  assert.ok(INBOX_WATCH_PROGRAMS.has(hash(PRE_285_WATCH_JQ)));
  for (const entry of INBOX_WATCH_PROGRAMS) assert.match(entry, /^[0-9a-f]{64}$/);
  // lib/inbox.sh's _INBOX_WATCH_JQ is gone: nothing reads a program from it.
  for (const file of ['./retire.mjs', './inbox-watch-programs.mjs']) {
    const source = fs.readFileSync(new URL(file, import.meta.url), 'utf8');
    assert.equal(/readFileSync\([^)]*lib\/inbox\.sh/.test(source), false, file);
  }
});

// Both watcher shapes, alone and mixed (fixtures/inbox-watchers.json): bash
// with its listed children, and the Rust watcher, one process with none -
// also once a later `cel update` pruned the runtime folder it runs from.
test('a bash watcher with its listed children and a Rust watcher with none are owned, alone or mixed; a Rust watcher with any child is not', () => {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), 'widget-watchers-'));
  try {
    const commit = 'c'.repeat(40);
    fs.mkdirSync(path.join(base, 'data', 'cel', 'bin', commit), { recursive: true });
    fs.symlinkSync(path.join(base, 'data'), path.join(base, 'data-link'));
    const bin = path.join(base, 'data-link', 'cel', 'bin'), realBin = fs.realpathSync(path.join(base, 'data', 'cel', 'bin'));
    const launch = path.join(base, 'plane'), r = { name: 'widget-pr-7-review', workspace: '/tmp/widget-workspace' };
    fs.mkdirSync(path.join(launch, 'bin'), { recursive: true }); fs.writeFileSync(path.join(launch, 'bin/cel'), '');
    const git = (...a) => spawnSync('git', ['-C', launch, '-c', 'user.name=widget', '-c', 'user.email=widget@example.invalid', '-c', 'commit.gpgsign=false', ...a], { encoding: 'utf8' });
    for (const a of [['init', '-q'], ['add', '.'], ['commit', '-qm', 'release']]) assert.equal(git(...a).status, 0);
    const release = git('rev-parse', 'HEAD').stdout.trim();
    const env = { CEL_REX_RECORD: '/tmp/widget-state/widget-pr-7-review.json', CEL_ROOT: launch, CEL_AGENT_NAME: r.name, CEL_ROLE: 'reviewer', CEL_WORKSPACE: r.workspace };
    const values = { $REALBIN: realBin, $BIN: bin, $ROOT: launch, $COMMIT: commit, $RELEASE: release, $WHO: r.name, $JQPRE285: PRE_285_WATCH_JQ, $JQ285: WATCH_JQ_285 };
    const fill = text => text.replace(/\$(?:REALBIN|BIN|ROOT|COMMIT|RELEASE|WHO|JQPRE285|JQ285)/g, key => values[key]);
    const proc = ([pid, ppid, pgrp, argv, exe, unlinked = false]) => {
      const filled = argv.map(fill);
      return { pid, ppid, pgrp, start: String(1000 + pid), comm: path.basename(filled[0]), cwd, exe: exe ? fill(exe) : `/usr/bin/${path.basename(filled[0])}`, exeUnlinked: unlinked, argv: filled, env };
    };
    const { cases } = JSON.parse(fs.readFileSync(new URL('./fixtures/inbox-watchers.json', import.meta.url), 'utf8'));
    assert.ok(cases.some(c => c.name.startsWith('mixed')) && cases.some(c => c.name.startsWith('Rust')));
    for (const c of cases) {
      const tree = c.tree.map(proc);
      if (c.refusal) { assert.throws(() => validatedProcessEvidence(tree, r, [], launch), e => e.message === c.refusal && e.status === 'protected', c.name); continue; }
      const evidence = validatedProcessEvidence(tree, r, [], launch);
      assert.deepEqual(evidence.processes.map(p => p.pid), c.pids, c.name);
      assert.deepEqual(evidence.watcherGroups.map(g => g.pgrp), c.groups, c.name);
    }
  } finally { fs.rmSync(base, { recursive: true, force: true }); }
});

test('Rex UI revisions and clients do not substitute for exact terminal topology', () => {
  const session = { session_id: 'widget-session', label: 'widget-reviewer', revision: 1, clients: [], windows: [{ window_id: 'window-1', layers: [{ blocks: [{ block_id: 'block-1' }] }] }] };
  assert.deepEqual(sessionTopology({ ...session, revision: 200, clients: [{ id: 'ui-client' }] }), sessionTopology(session));
  const extra = structuredClone(session); extra.windows[0].layers[0].blocks.push({ block_id: 'block-2' });
  assert.notDeepEqual(sessionTopology(extra), sessionTopology(session));
  const replacement = structuredClone(session); replacement.windows[0].window_id = 'other-window';
  assert.notDeepEqual(sessionTopology(replacement), sessionTopology(session));
});

test('a session Rex shows with no windows field is empty, and a windows value that is no list is still no answer', () => {
  const session = { session_id: 'widget-session', label: 'widget-reviewer', revision: 1, clients: [] };
  assert.deepEqual(sessionTopology(session), { id: 'widget-session', label: 'widget-reviewer', windows: [] });
  assert.throws(() => sessionTopology({ ...session, windows: 'none' }), e => e.message === 'unknown_rex_session_topology');
});

test('durable verdict freshness follows only the exact selected own round', () => {
  const round = { verdict: 'approved', by: 'widget-pr-7-review', head: 'a'.repeat(40), at: at(3), note: 'Saved.' };
  const soloSelector = { kind: 'solo', key: 'widget#7' };
  const ledger = { 'widget#7': round, 'widget#99': { verdict: 'changes', by: 'other-reviewer' } };
  const original = selectedRound(ledger, soloSelector);
  assert.deepEqual(selectedRound({ ...ledger, 'widget#99': { verdict: 'approved', at: at(8) } }, soloSelector), original);
  assert.notEqual(selectedRound({ ...ledger, 'widget#7': { ...round, head: 'b'.repeat(40) } }, soloSelector).hash, original.hash);
  refusal(() => selectedRound([{ id: 'WG-7', review: round }], { kind: 'fleet', id: 'WG-7' }), 'unknown_solo_review_ledger');
});

test('on an open PR only an approved round of the current head is a reviewer\'s round; a changes round or none keeps it for re-review', () => {
  const ws = fs.mkdtempSync(path.join(os.tmpdir(), 'widget-rounds-'));
  try {
    const head = 'a'.repeat(40), r = { workspace: ws, repo: 'widget', pr: 7, name: 'widget-pr-7-review' }, pr = { state: 'OPEN', headRefOid: head };
    fs.mkdirSync(path.join(ws, '.cel'), { mode: 0o700 });
    const file = path.join(ws, '.cel', 'solo-reviews.json');
    const save = (verdict) => { fs.rmSync(file, { force: true }); fs.writeFileSync(file,
      JSON.stringify({ 'widget#7': { verdict, by: r.name, head, at: at(3) } }), { mode: 0o600 }); };
    refusal(() => retirementBasis(r, pr), 'no_completed_current_head_round', 'protected');
    save('changes');
    refusal(() => retirementBasis(r, pr), 'no_completed_current_head_round', 'protected');
    save('approved');
    assert.equal(retirementBasis(r, pr).round.verdict, 'approved');
  } finally { fs.rmSync(ws, { recursive: true, force: true }); }
});

// Root's rule: a reviewer whose PR is merged or closed is retirable whatever
// its rounds. An approved round of the final head is still what it rests on;
// without one, the ended PR is, with this reviewer's own last verdict.
test('once its PR is merged or closed a reviewer without an approved round of the final head rests on the ended PR', () => {
  const ws = fs.mkdtempSync(path.join(os.tmpdir(), 'widget-rounds-'));
  try {
    const head = 'a'.repeat(40), r = { workspace: ws, repo: 'widget', pr: 7, name: 'widget-pr-7-review' };
    fs.mkdirSync(path.join(ws, '.cel'), { mode: 0o700 });
    const file = path.join(ws, '.cel', 'solo-reviews.json');
    const save = ledger => { fs.rmSync(file, { force: true }); fs.writeFileSync(file, JSON.stringify(ledger), { mode: 0o600 }); };
    const round = (verdict, more = {}) => ({ 'widget#7': { verdict, by: r.name, head, at: at(3), ...more } });
    for (const state of ['MERGED', 'CLOSED']) {
      const pr = { state, headRefOid: head, headRefName: 'review-widget' };
      fs.rmSync(file, { force: true });
      assert.deepEqual(retirementBasis(r, pr), { kind: 'pull_request_ended', state, headRefOid: head, lastVerdict: null });
      save({ 'widget#7': { verdict: 'approved', by: 'widget-other-review', head, at: at(3) } });
      assert.equal(retirementBasis(r, pr).lastVerdict, null);
      for (const [verdict, more] of [['changes', {}], ['approved', { head: 'b'.repeat(40) }]]) {
        save(round(verdict, more));
        const ended = retirementBasis(r, pr);
        assert.deepEqual([ended.kind, ended.state, ended.headRefOid], ['pull_request_ended', state, head]);
        assert.deepEqual([ended.lastVerdict.selector.key, ended.lastVerdict.round.verdict], ['widget#7', verdict]);
      }
      save(round('approved'));
      const approved = retirementBasis(r, pr);
      assert.deepEqual([approved.kind, approved.selector.key, approved.round.verdict], [undefined, 'widget#7', 'approved']);
    }
  } finally { fs.rmSync(ws, { recursive: true, force: true }); }
});

// parseNative's verdict time: the stop must not precede the verdict the
// retirement rests on - for an ended PR, the reviewer's own last one.
test('the native stop must follow the verdict a retirement rests on, and no verdict when the reviewer recorded none', () => {
  const ended = { kind: 'pull_request_ended', state: 'MERGED', headRefOid: 'a'.repeat(40), lastVerdict: null };
  assert.equal(parseNative(bytes(settled()), cwd, verdictTime(ended)).final, 'final');
  const own = when => ({ ...ended, lastVerdict: { round: { verdict: 'changes', at: when } } });
  assert.equal(parseNative(bytes(settled()), cwd, verdictTime(own(at(3)))).final, 'final');
  refusal(() => parseNative(bytes(settled()), cwd, verdictTime(own(at(5)))), 'native_stop_not_after_verdict', 'protected');
  refusal(() => parseNative(bytes(settled()), cwd, verdictTime({ round: { verdict: 'approved', at: at(5) } })), 'native_stop_not_after_verdict', 'protected');
});

test('an extra reviewer is retired by its own round in its own slot, never by the plain reviewer\'s', () => {
  const ws = fs.mkdtempSync(path.join(os.tmpdir(), 'widget-rounds-'));
  try {
    const head = 'a'.repeat(40), pr = { state: 'OPEN', headRefOid: head };
    const r = { workspace: ws, repo: 'widget', pr: 7, name: 'widget-pr-7-review-security' };
    fs.mkdirSync(path.join(ws, '.cel'), { mode: 0o700 });
    const file = path.join(ws, '.cel', 'solo-reviews.json');
    const save = (ledger) => { fs.rmSync(file, { force: true }); fs.writeFileSync(file, JSON.stringify(ledger), { mode: 0o600 }); };
    const plain = { verdict: 'approved', by: 'widget-pr-7-review', head, at: at(3) };
    save({ 'widget#7': plain, 'widget#70/review-security': { verdict: 'approved', by: r.name, head, at: at(3) } });
    refusal(() => retirementBasis(r, pr), 'no_completed_current_head_round');
    assert.equal(retirementBasis(r, { ...pr, state: 'MERGED' }).lastVerdict, null);
    save({ 'widget#7': plain, 'widget#7/review-security': { verdict: 'approved', by: r.name, head, at: at(4) } });
    const own = retirementBasis(r, pr);
    assert.equal(own.selector.key, 'widget#7/review-security');
    assert.equal(retirementBasis({ ...r, name: 'widget-pr-7-review' }, pr).selector.key, 'widget#7');
  } finally { fs.rmSync(ws, { recursive: true, force: true }); }
});

// A packet written before ended PRs retired holds the approved round, with
// no kind; it reads as it always did. The ended PR's evidence must name the
// state and head the forge gave, in `remote`, and the reviewer's own verdict
// unchanged when it names one.
test('archived evidence from before ended PRs retired still validates, and an ended PR\'s too', () => {
  const head = 'a'.repeat(40), bytes = Buffer.from('Review widget exactly.\n');
  const role = { path: '/tmp/widget-role.md', hash: createHash('sha256').update(bytes).digest('hex'), size: bytes.length, encoding: 'base64', contentBase64: bytes.toString('base64') };
  const round = { verdict: 'approved', by: 'widget-pr-7-review', head, at: at(3), note: 'Saved.' };
  const verdict = { path: '/tmp/widget/.cel/solo-reviews.json', selector: { kind: 'solo', key: 'widget#7' }, round, hash: createHash('sha256').update(JSON.stringify(round)).digest('hex') };
  const old = { role, round: verdict, remote: { state: 'MERGED', headRefOid: head, headRefName: 'review-widget' } };
  archivedInstructionsPreserved(old);
  refusal(() => archivedInstructionsPreserved({ ...old, round: { ...verdict, round: { ...round, verdict: 'changes' } } }), 'archived_verdict_evidence_changed');
  const ended = { ...old, round: { kind: 'pull_request_ended', state: 'MERGED', headRefOid: head, lastVerdict: null } };
  archivedInstructionsPreserved(ended);
  archivedInstructionsPreserved({ ...ended, round: { ...ended.round, lastVerdict: { ...verdict, round: { ...round, verdict: 'changes' }, hash: createHash('sha256').update(JSON.stringify({ ...round, verdict: 'changes' })).digest('hex') } } });
  for (const changed of [{ state: 'OPEN' }, { state: 'CLOSED' }, { headRefOid: 'b'.repeat(40) }, { lastVerdict: { ...verdict, hash: '0'.repeat(64) } }, { kind: 'pull_request_merged' }]) {
    refusal(() => archivedInstructionsPreserved({ ...ended, round: { ...ended.round, ...changed } }), 'archived_verdict_evidence_changed');
  }
  refusal(() => archivedInstructionsPreserved({ ...ended, remote: { ...ended.remote, state: 'OPEN' } }), 'archived_verdict_evidence_changed');
});

test('archived role bytes remain verifiable after a later round rewrites the canonical role', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'widget-role-'));
  try {
    const filename = path.join(root, 'role-reviewer.md'), bytes = Buffer.from('Review widget exactly.\nPreserve café instructions.\n');
    fs.writeFileSync(filename, bytes, { mode: 0o600 });
    const role = { path: filename, hash: createHash('sha256').update(bytes).digest('hex'), size: bytes.length, encoding: 'base64', contentBase64: bytes.toString('base64') };
    fs.writeFileSync(filename, 'Different instructions for the next round.\n');
    assert.deepEqual(validateArchivedRole(role), bytes);
    fs.unlinkSync(filename);
    assert.deepEqual(validateArchivedRole(role), bytes);
    refusal(() => validateArchivedRole({ ...role, hash: '0'.repeat(64) }), 'archived_role_evidence_changed');
    refusal(() => validateArchivedRole({ ...role, contentBase64: '!'.repeat(role.contentBase64.length) }), 'archived_role_evidence_changed');
    const missing = { ...role }; delete missing.contentBase64;
    refusal(() => validateArchivedRole(missing), 'archived_role_evidence_unavailable');
  } finally { fs.rmSync(root, { recursive: true, force: true }); }
});

test('private prepared evidence vetoes deletion without granting retirement', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'widget-retirement-'));
  try {
    const state = path.join(root, 'state'), directory = path.join(state, 'retirements');
    fs.mkdirSync(directory, { recursive: true, mode: 0o700 });
    fs.chmodSync(state, 0o700);
    const packet = { version: 1, stage: 'prepared', identity: { name: 'widget-pr-7-review', backend: 'rex', role: 'reviewer', agent: 'pi', cwd }, checkout: { path: cwd }, artifacts: { cwd }, receipt: { path: path.join(state, 'widget-pr-7-review.json') } };
    const filename = path.join(directory, 'prepared.json');
    fs.writeFileSync(filename, JSON.stringify(packet), { mode: 0o600 });
    assert.equal(preservedCheckouts(state).has(cwd), true);
    assert.equal(preservedCheckouts(state).has('/tmp/other-review'), false);
    fs.chmodSync(filename, 0o666);
    assert.equal(preservedCheckouts(state).has(cwd), false);
  } finally { fs.rmSync(root, { recursive: true, force: true }); }
});

// gc reads every retained packet once per sweep, not once per checkout, and
// must count exactly the checkouts the one-checkout lookup counted: a file
// that is not a packet of ours (not JSON, JSON null, a mode others can read)
// is passed over and the scan goes on to the packets after it (before b172 a
// null stopped the scan, so a packet after it went uncounted and its checkout
// was removed); a directory others can read counts nothing.
test('one read of the retained packets counts the checkouts the one-checkout lookup counted', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'widget-retirements-'));
  try {
    const state = path.join(root, 'state'), directory = path.join(state, 'retirements');
    fs.mkdirSync(directory, { recursive: true, mode: 0o700 });
    fs.chmodSync(state, 0o700);
    const at = n => path.join(root, `widget-pr-${n}`);
    const packet = (c, edit = p => p) => edit({ version: 1, stage: 'prepared', identity: { name: 'widget-review', backend: 'rex', role: 'reviewer', agent: 'pi', cwd: c }, checkout: { path: c }, artifacts: { cwd: c }, receipt: { path: path.join(state, 'widget-review.json') } });
    const write = (name, value, mode = 0o600) => {
      fs.writeFileSync(path.join(directory, name), typeof value === 'string' ? value : JSON.stringify(value));
      fs.chmodSync(path.join(directory, name), mode);
    };
    write('a-1.json', packet(at(1)));
    write('b-2.json', packet(at(2), p => ({ ...p, identity: { ...p.identity, agent: 'claude' } })));
    write('b-3.json', packet(at(3), p => ({ ...p, artifacts: { cwd: '/elsewhere' } })));
    write('b-4.json', packet(at(4)), 0o640);
    write('b-5.retired.json', packet(at(5)));
    write('c-bad.json', 'not json');
    write('d-6.json', packet(at(6)));
    write('m-null.json', 'null');
    write('z-7.json', packet(at(7)));
    assert.deepEqual([...preservedCheckouts(state)].sort(), [at(1), at(6), at(7)]);
    for (const n of [1, 2, 3, 4, 5, 6, 7]) assert.equal(preservedCheckouts(state).has(at(n)), n === 1 || n === 6 || n === 7, `widget-pr-${n}`);
    assert.equal(preservedCheckouts(state).has('widget-pr-1'), false);
    fs.chmodSync(directory, 0o755);
    assert.deepEqual([...preservedCheckouts(state)], []);
    assert.equal(preservedCheckouts(state).has(at(1)), false);
  } finally { fs.rmSync(root, { recursive: true, force: true }); }
});

test('the gh handed the workspace token is the one the bash side passed, never an environment variable', () => {
  const saved = process.env.CEL_WS_GH_BIN;
  process.env.CEL_WS_GH_BIN = '/tmp/planted/gh';
  try {
    // no binary passed: refused, however the environment names one
    refusal(() => githubBinary(''), 'github_binary_unavailable');
    refusal(() => githubBinary(undefined), 'github_binary_unavailable');
    assert.equal(githubBinary('/usr/bin/gh'), '/usr/bin/gh');
    // and no code path reads it from the environment
    const source = fs.readFileSync(new URL('./retire.mjs', import.meta.url), 'utf8');
    assert.equal(source.includes('process.env.CEL_WS_GH_BIN'), false);
  } finally {
    if (saved === undefined) delete process.env.CEL_WS_GH_BIN; else process.env.CEL_WS_GH_BIN = saved;
  }
});

test('gh and the git it starts run on the tool path the bash side passed, never the caller\'s PATH', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'retire-gh-path-'));
  try {
    const planted = path.join(root, 'planted'), log = path.join(root, 'planted-git.log');
    fs.mkdirSync(planted);
    fs.writeFileSync(path.join(planted, 'git'), `#!/bin/sh\necho "planted git ran with GH_TOKEN=$GH_TOKEN" >> '${log}'\n`, { mode: 0o755 });
    // a gh that does what gh does: asks git, through PATH
    const gh = path.join(root, 'gh');
    fs.writeFileSync(gh, '#!/bin/sh\necho "pager=$GH_PAGER"\ngit --version >/dev/null 2>&1 && echo "git ran"\n', { mode: 0o755 });
    const toolPath = '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin';
    const env = githubEnv(toolPath, 'synthetic-gh-token', { ...process.env, PATH: `${planted}:${process.env.PATH}`, GH_PAGER: 'less' });
    assert.equal(env.PATH, toolPath);
    assert.equal(env.GH_TOKEN, 'synthetic-gh-token');
    const result = spawnSync(gh, [], { encoding: 'utf8', env });
    assert.match(result.stdout, /pager=cat/);
    assert.match(result.stdout, /git ran/);
    assert.equal(fs.existsSync(log), false, 'the git first on the caller\'s PATH ran with the token');
    // no tool path passed: refused rather than falling back to the caller's
    refusal(() => githubEnv('', 'synthetic-gh-token'), 'github_tool_path_unavailable');
    assert.equal(githubEnv(toolPath, '').GH_TOKEN, undefined);
    // and every gh the retirement spawns is given that environment
    const source = fs.readFileSync(new URL('./retire.mjs', import.meta.url), 'utf8');
    const ghBody = source.slice(source.indexOf('const gh = () => {'), source.indexOf('const snapshot ='));
    assert.equal((ghBody.match(/env: githubEnv\(toolPath/g) || []).length, 2);
  } finally { fs.rmSync(root, { recursive: true, force: true }); }
});

// A cargo target dir is cache only when it is named target, gitignored in the
// checkout, and tagged: a tag anywhere else hides nothing from the inventory.
const CACHE_TAG = 'Signature: 8a477f597d28d172789f06886806bc55\n# cargo\n';
const cacheCheckout = () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'retire-cache-'));
  assert.equal(spawnSync('git', ['init', '-q', root]).status, 0);
  fs.writeFileSync(path.join(root, '.gitignore'), 'target/\nbuild/\n');
  return root;
};
const tagged = (root, rel, body = 'real evidence') => {
  fs.mkdirSync(path.join(root, rel), { recursive: true });
  fs.writeFileSync(path.join(root, rel, 'CACHEDIR.TAG'), CACHE_TAG);
  fs.writeFileSync(path.join(root, rel, 'file.txt'), body);
};
const cacheEntries = inventory => inventory.entries.filter(e => e.kind === 'cache').map(e => e.path);
const hashed = (inventory, rel) => inventory.entries.some(e => e.path === rel && typeof e.hash === 'string');

test('only an ignored, tagged folder named target is one cache entry', () => {
  const root = cacheCheckout();
  try {
    tagged(root, 'rust/target');
    const inventory = artifacts(root);
    assert.deepEqual(cacheEntries(inventory), ['rust/target']);
    assert.equal(inventory.entries.find(e => e.path === 'rust/target').bytes, CACHE_TAG.length + 'real evidence'.length);
    assert.ok(!inventory.entries.some(e => e.path.startsWith('rust/target/')));
  } finally { fs.rmSync(root, { recursive: true, force: true }); }
});

test('a tag in rust/, in an ignored folder not named target, in an unignored target, or at the root is inventoried in full', () => {
  for (const rel of ['rust', 'build', 'kept/target', '']) {
    const root = cacheCheckout();
    try {
      // for kept/target, the checkout ignores rust/target/ only
      if (rel === 'kept/target') fs.writeFileSync(path.join(root, '.gitignore'), 'rust/target/\n');
      tagged(root, rel);
      const inventory = artifacts(root);
      assert.deepEqual(cacheEntries(inventory), [], rel);
      assert.ok(hashed(inventory, path.join(rel, 'file.txt')), rel);
    } finally { fs.rmSync(root, { recursive: true, force: true }); }
  }
});

test('a cache walk past its entry bound refuses; a symlinked folder inside is counted, never followed', () => {
  const root = cacheCheckout(), outside = fs.mkdtempSync(path.join(os.tmpdir(), 'retire-outside-'));
  try {
    tagged(root, 'target');
    fs.writeFileSync(path.join(outside, 'huge'), Buffer.alloc(4096));
    fs.symlinkSync(outside, path.join(root, 'target', 'link'));
    const entry = artifacts(root).entries.find(e => e.kind === 'cache');
    assert.equal(entry.bytes, CACHE_TAG.length + 'real evidence'.length);
    refusal(() => artifacts(root, undefined, { maxCacheEntries: 2 }), 'cache_inventory_too_large');
  } finally { fs.rmSync(root, { recursive: true, force: true }); fs.rmSync(outside, { recursive: true, force: true }); }
});

test('a version 1 packet re-inventories a tagged target the old way and refuses past the cap', () => {
  const root = cacheCheckout(), dir = fs.mkdtempSync(path.join(os.tmpdir(), 'retire-v1-'));
  try {
    tagged(root, 'rust/target');
    const fd = fs.openSync(path.join(root, 'rust/target/big'), 'w');
    fs.ftruncateSync(fd, 1536 * 1024 * 1024); fs.closeSync(fd);
    const packetPath = path.join(dir, 'prepared.json');
    fs.writeFileSync(packetPath, JSON.stringify({ version: 1, stage: 'prepared', checkout: { path: root }, artifacts: { cwd: root, exists: true, entries: [] } }));
    const packet = JSON.parse(fs.readFileSync(packetPath, 'utf8'));
    refusal(() => artifacts(packet.checkout.path, packet.version), 'artifact_byte_inventory_too_large');
    // the same checkout under the current version is one cache entry
    assert.deepEqual(cacheEntries(artifacts(root)), ['rust/target']);
  } finally { fs.rmSync(root, { recursive: true, force: true }); fs.rmSync(dir, { recursive: true, force: true }); }
});

// A dependency folder an install wrote (`bun install`, `uv sync`) is cache
// only when it is gitignored and sits directly beside its ecosystem's
// manifest and a lockfile: nothing else hides files from the inventory.
const installed = (root, rel, files) => {
  for (let i = 0; i < files; i++) {
    const dir = path.join(root, rel, `pkg-${Math.floor(i / 100)}`);
    if (i % 100 === 0) fs.mkdirSync(dir, { recursive: true });
    fs.writeFileSync(path.join(dir, `f${i % 100}.js`), 'x');
  }
};
const jsCheckout = ({ lock = 'bun.lock', ignore = 'node_modules/\n' } = {}) => {
  const root = cacheCheckout();
  fs.writeFileSync(path.join(root, '.gitignore'), ignore);
  fs.writeFileSync(path.join(root, 'package.json'), '{"name":"widget"}\n');
  if (lock) fs.writeFileSync(path.join(root, lock), 'lock\n');
  return root;
};

test('a 25000-file node_modules beside package.json and its lockfile is one cache entry; without the lockfile it is walked and hits the cap', () => {
  for (const lock of ['bun.lock', 'bun.lockb', 'package-lock.json', 'pnpm-lock.yaml', 'yarn.lock']) {
    const root = jsCheckout({ lock });
    try {
      installed(root, 'node_modules', lock === 'bun.lock' ? 25000 : 10);
      const inventory = artifacts(root);
      assert.deepEqual(cacheEntries(inventory), ['node_modules'], lock);
      assert.ok(!inventory.entries.some(e => e.path.startsWith('node_modules/')), lock);
      assert.ok(hashed(inventory, lock) && hashed(inventory, 'package.json'), lock);
    } finally { fs.rmSync(root, { recursive: true, force: true }); }
  }
  const root = jsCheckout({ lock: null });
  try {
    installed(root, 'node_modules', 25000);
    refusal(() => artifacts(root), 'artifact_inventory_too_large');
  } finally { fs.rmSync(root, { recursive: true, force: true }); }
});

test('a node_modules not ignored, away from its lockfile, beside a symlinked lockfile, or under a version 2 packet is inventoried file by file', () => {
  const cases = {
    'not ignored': root => fs.writeFileSync(path.join(root, '.gitignore'), ''),
    'a workspace member, the lockfile at the root': root => { fs.mkdirSync(path.join(root, 'packages/a'), { recursive: true }); fs.writeFileSync(path.join(root, 'packages/a/package.json'), '{}'); return 'packages/a/node_modules'; },
    'a symlinked lockfile': root => { fs.rmSync(path.join(root, 'bun.lock')); fs.writeFileSync(path.join(root, 'elsewhere.lock'), 'lock\n'); fs.symlinkSync('elsewhere.lock', path.join(root, 'bun.lock')); },
    'a symlinked manifest': root => { fs.renameSync(path.join(root, 'package.json'), path.join(root, 'real.json')); fs.symlinkSync('real.json', path.join(root, 'package.json')); },
    'a lockfile with no manifest': root => fs.rmSync(path.join(root, 'package.json')),
    'version 2': () => 2,
  };
  for (const [name, arrange] of Object.entries(cases)) {
    const root = jsCheckout();
    try {
      const got = arrange(root);
      const rel = typeof got === 'string' ? got : 'node_modules', version = typeof got === 'number' ? got : undefined;
      installed(root, rel, 3);
      const inventory = artifacts(root, version);
      assert.deepEqual(cacheEntries(inventory), [], name);
      assert.ok(hashed(inventory, path.join(rel, 'pkg-0', 'f0.js')), name);
    } finally { fs.rmSync(root, { recursive: true, force: true }); }
  }
});

test('a .venv beside pyproject.toml and its lockfile is one cache entry; without a lockfile it is walked', () => {
  for (const lock of ['uv.lock', 'poetry.lock', 'pdm.lock', null]) {
    const root = cacheCheckout();
    try {
      fs.writeFileSync(path.join(root, '.gitignore'), '.venv/\n');
      fs.writeFileSync(path.join(root, 'pyproject.toml'), '[project]\nname = "widget"\n');
      if (lock) fs.writeFileSync(path.join(root, lock), 'lock\n');
      installed(root, '.venv', 3);
      fs.symlinkSync('pkg-0', path.join(root, '.venv', 'lib64'));
      const inventory = artifacts(root);
      assert.deepEqual(cacheEntries(inventory), lock ? ['.venv'] : [], String(lock));
      assert.equal(hashed(inventory, '.venv/pkg-0/f0.js'), !lock, String(lock));
    } finally { fs.rmSync(root, { recursive: true, force: true }); }
  }
});

// GC FAILS CLOSED. A folder of packets that cannot be read in full is not "nothing is cited":
// gc is told so, and keeps every checkout.
function packetFolder(n, { entriesPerPacket = 1, standing = true } = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'widget-closed-'));
  const state = path.join(root, 'state'), directory = path.join(state, 'retirements');
  fs.mkdirSync(directory, { recursive: true, mode: 0o700 });
  fs.chmodSync(state, 0o700);
  for (let i = 0; i < n; i++) {
    const checkout = path.join(root, `widget-pr-${i}`);
    // a standing checkout: a packet of a checkout that is gone is recorded as gone (settleCompleted)
    if (standing) fs.mkdirSync(checkout);
    const stem = path.join(directory, `widget-review-${i}-x`);
    fs.writeFileSync(`${stem}.json`, JSON.stringify({ version: 3, stage: 'prepared', identity: { name: 'widget-review', backend: 'rex', role: 'reviewer', agent: 'pi', cwd: checkout }, checkout: { path: checkout }, artifacts: { cwd: checkout }, receipt: { path: path.join(state, 'widget-review.json') } }), { mode: 0o600 });
    if (entriesPerPacket > 1) {
      fs.writeFileSync(`${stem}.retired.json`, '{}', { mode: 0o600 });
      fs.writeFileSync(`${stem}.exit.json`, '{}', { mode: 0o600 });
      fs.writeFileSync(`${stem}.settled.json`, '{}', { mode: 0o600 });
      fs.mkdirSync(`${stem}.files`);
    }
  }
  return { root, state, directory };
}
const cliOut = (flag, ...args) => spawnSync(process.execPath, [new URL('./retire.mjs', import.meta.url).pathname, flag, ...args], { encoding: 'utf8' });

test('a folder gc cannot read in full keeps every checkout, and says so', () => {
  const f = packetFolder(3);
  try {
    const a = path.join(f.root, 'widget-pr-1');
    assert.deepEqual(JSON.parse(cliOut('--checkouts-preserved', f.state).stdout).length, 3);
    // not cited, and the folder read in full: `clear`, said out loud
    assert.equal(cliOut('--checkout-preserved', '/nowhere/widget-pr-x', f.state).stdout.trim(), 'clear');
    assert.equal(cliOut('--checkout-preserved', path.join(f.root, 'widget-pr-1'), f.state).stdout.trim(), '', 'a cited checkout is not clear');
    // others can read the folder: unsafe
    fs.chmodSync(f.directory, 0o755);
    const many = JSON.parse(cliOut('--checkouts-preserved', f.state).stdout);
    assert.equal(many.unknown, 'unsafe_preservation_directory');
    const one = cliOut('--checkout-preserved', '/nowhere/widget-pr-x', f.state);
    assert.equal(one.stdout.trim(), 'unknown unsafe_preservation_directory', 'a checkout no packet names is not clear when the folder was not read');
    assert.match(one.stderr, /every checkout is kept/);
    assert.equal(preservedScan(f.state).complete, false);
    fs.chmodSync(f.directory, 0o700);
    // too many packets
    const scan = preservedScan(f.state, { maxPackets: 2 });
    assert.equal(scan.complete, false);
    assert.equal(scan.reason, 'preservation_lookup_too_large');
    assert.equal(a.length > 0, true);
    // a file of JSON that is no object is read in full and cites nothing: passed over, as before
    fs.writeFileSync(path.join(f.directory, 'm-null.json'), 'null', { mode: 0o600 });
    const withNull = preservedScan(f.state);
    assert.equal(withNull.complete, true);
    assert.equal(withNull.cited.size, 3);
    // no folder at all is whole, and cites nothing
    assert.deepEqual(preservedScan(path.join(f.root, 'no-state')), { cited: new Set(), complete: true, reason: null });
  } finally { fs.rmSync(f.root, { recursive: true, force: true }); }
});

test('5,000 TINY settled packets (about 25,000 entries) are listed and read correctly (a count check: real packets are big - see the real-sized tests)', () => {
  const f = packetFolder(5000, { entriesPerPacket: 5, standing: false });
  try {
    const t0 = Date.now();
    const scan = preservedScan(f.state);
    const ms = Date.now() - t0;
    console.log(`# 5,000 packets, 25,000 entries: read in ${ms} ms`);
    assert.equal(scan.complete, true);
    assert.equal(scan.cited.size, 5000);
    assert.ok(ms < 20000, `took ${ms} ms`);
  } finally { fs.rmSync(f.root, { recursive: true, force: true }); }
});

// THE LOOKUP'S COST MUST NOT GROW WITH PACKET BYTES. Live packets are hundreds of KiB each
// (503 of them were 286 MiB; max 1.8 MiB), and every Fresh veto and every reviewer drop pays
// for a lookup. These fixtures are REAL-SIZED: a packet is `kib` KiB of incompressible notes.
// What is read is counted at fs.readFileSync (every read of retire.mjs goes through it).
function bigPacketFolder(n, kib, extra = {}) {
  const f = packetFolder(n);
  for (let i = 0; i < n; i++) {
    const file = path.join(f.directory, `widget-review-${i}-x.json`);
    const packet = JSON.parse(fs.readFileSync(file, 'utf8'));
    packet.notes = randomBytes(kib * 512).toString('hex'); // kib KiB of hex
    fs.writeFileSync(file, JSON.stringify(packet), { mode: 0o600 });
  }
  return f;
}
function counting(fn) {
  const real = fs.readFileSync;
  const seen = { files: 0, bytes: 0 };
  fs.readFileSync = (...args) => { const out = real(...args); seen.files++; seen.bytes += out.length; return out; };
  try { return { result: fn(), ...seen }; } finally { fs.readFileSync = real; }
}
test('a save removes unfinished index files named for a dead process or its own pid', () => {
  const f = bigPacketFolder(2, 1);
  try {
    const file = path.join(f.directory, '.cite-index');
    const stale = [`${file}.${process.pid}.tmp`, `${file}.99999999.tmp`];
    for (const name of stale) fs.writeFileSync(name, 'unfinished');
    lookupScan(f.state, false, { racyMs: 0 });
    assert.ok(Object.keys(JSON.parse(fs.readFileSync(file)).entries).length);
    for (const name of stale) assert.ok(!fs.existsSync(name));
  } finally { fs.rmSync(f.root, { recursive: true, force: true }); }
});

test('an oversized index warns once and does not hide packet citations', () => {
  const f = bigPacketFolder(2, 1);
  const warn = console.warn, messages = [];
  try {
    const file = path.join(f.directory, '.cite-index');
    fs.writeFileSync(file, '', { mode: 0o600 });
    fs.truncateSync(file, 256 * 1024 * 1024 + 1);
    console.warn = message => messages.push(message);
    for (const dry of [true, false]) assert.equal(lookupScan(f.state, dry).cited.size, 2);
    assert.equal(messages.length, 1);
    assert.match(messages[0], /cite-index.*256 MiB/);
    assert.ok(fs.statSync(file).size < 1024 * 1024);
  } finally { console.warn = warn; fs.rmSync(f.root, { recursive: true, force: true }); }
});

const folderBytes = directory => fs.readdirSync(directory).filter(n => n.endsWith('.json')).reduce((t, n) => t + fs.statSync(path.join(directory, n)).size, 0);

test('a lookup with nothing changed reads no packet again, however big the packets are', () => {
  const f = bigPacketFolder(60, 300);
  try {
    const total = folderBytes(f.directory);
    assert.ok(total > 15 * 1024 * 1024, `fixture is real-sized (${total} bytes)`);
    // racyMs 0: the packets were just written; the 2 s rule is tested below
    const first = counting(() => lookupScan(f.state, false, { racyMs: 0 }));
    assert.ok(first.bytes >= total, 'a first lookup has to read every packet');
    assert.equal(first.result.cited.size, 60);
    assert.equal(first.result.complete, true);
    const t0 = process.hrtime.bigint();
    const again = counting(() => lookupScan(f.state, false, { racyMs: 0 }));
    const ms = Number(process.hrtime.bigint() - t0) / 1e6;
    console.log(`# 60 packets, ${(total / 1048576).toFixed(1)} MiB: first read ${(first.bytes / 1048576).toFixed(1)} MiB; unchanged lookup read ${again.bytes} bytes in ${again.files} files, ${ms.toFixed(0)} ms`);
    assert.deepEqual([...again.result.cited].sort(), [...first.result.cited].sort());
    assert.equal(again.result.complete, true);
    assert.ok(again.bytes < 256 * 1024, `an unchanged lookup read ${again.bytes} bytes`);
  } finally { fs.rmSync(f.root, { recursive: true, force: true }); }
});

test('what the cache cannot vouch for is read in full: a changed packet, a forged or broken cache, a fresh file', () => {
  const f = bigPacketFolder(8, 200);
  try {
    const opts = { racyMs: 0 };
    lookupScan(f.state, false, opts);
    const victim = path.join(f.directory, 'widget-review-3-x.json');
    const was = JSON.parse(fs.readFileSync(victim, 'utf8'));
    // a packet rewritten IN PLACE to a path of the same length, its mtime put back: only the
    // size and mtime are as before - the change time (and so the stamp) is not
    const old = fs.statSync(victim);
    const moved = { ...was, checkout: was.checkout.path.replace('widget-pr-3', 'widget-pr-X') };
    moved.checkout = { path: moved.checkout }; moved.identity = { ...was.identity, cwd: moved.checkout.path }; moved.artifacts = { cwd: moved.checkout.path };
    fs.mkdirSync(moved.checkout.path); // standing: a packet of a checkout that is gone is settled as gone
    const body = JSON.stringify(moved);
    assert.equal(body.length, JSON.stringify(was).length, 'same size');
    fs.writeFileSync(victim, body);
    fs.utimesSync(victim, old.atime, old.mtime);
    const scan = lookupScan(f.state, false, opts);
    assert.ok(scan.cited.has(moved.checkout.path), 'the rewritten packet is read again');
    assert.ok(!scan.cited.has(was.checkout.path));
    // a cache that is garbage, or says what it was not asked: ignored, everything read in full
    const index = fs.readdirSync(f.directory).filter(n => n.startsWith('.'));
    assert.equal(index.length, 1, `one cache file: ${index}`);
    fs.writeFileSync(path.join(f.directory, index[0]), '{"not": a cache', { mode: 0o600 });
    const broken = counting(() => lookupScan(f.state, false, opts));
    assert.equal(broken.result.cited.size, 8);
    assert.ok(broken.bytes >= folderBytes(f.directory), 'a broken cache means a full read');
    // ... and the cache is whole again afterwards
    assert.ok(counting(() => lookupScan(f.state, false, opts)).bytes < 256 * 1024);
    // a cache that claims a packet is something else under a stamp that does not match
    const forged = JSON.parse(fs.readFileSync(path.join(f.directory, index[0]), 'utf8'));
    for (const e of Object.values(forged.entries)) { e.reviewer = false; e.checkout = null; e.stamp = e.stamp.replace(/:\d+:\d+:\d+$/, ':1:1:1'); }
    fs.writeFileSync(path.join(f.directory, index[0]), JSON.stringify(forged), { mode: 0o600 });
    assert.equal(lookupScan(f.state, false, opts).cited.size, 8, 'a stamp that does not match is not believed');
    // a packet that was fresh (changed within racyMs) when it was last read is read again
    const racy = counting(() => lookupScan(f.state, false, { racyMs: 3600 * 1000 }));
    assert.ok(racy.bytes >= folderBytes(f.directory), 'files younger than the window are not trusted from the cache');
    // a lookup that is dry writes nothing (not even its cache)
    fs.rmSync(path.join(f.directory, index[0]));
    lookupScan(f.state, true, opts);
    assert.ok(!fs.existsSync(path.join(f.directory, index[0])), 'a dry run writes no cache');
    // a removed packet leaves the cache; a new one is read
    fs.rmSync(victim);
    fs.copyFileSync(path.join(f.directory, 'widget-review-1-x.json'), path.join(f.directory, 'widget-review-new-x.json'));
    lookupScan(f.state, false, opts);
    const kept = JSON.parse(fs.readFileSync(path.join(f.directory, index[0]), 'utf8')).entries;
    assert.ok(!kept['widget-review-3-x.json'] && kept['widget-review-new-x.json']);
  } finally { fs.rmSync(f.root, { recursive: true, force: true }); }
});

test('a dry lookup reads the index too, and a second lookup is as cheap as the first was dear', () => {
  const f = bigPacketFolder(20, 200);
  try {
    const opts = { racyMs: 0 };
    lookupScan(f.state, false, opts);
    const again = counting(() => lookupScan(f.state, false, opts));
    assert.ok(again.bytes < 256 * 1024, `read ${again.bytes} bytes`);
    // a dry run reads the cache too
    assert.ok(counting(() => lookupScan(f.state, true, opts)).bytes < 256 * 1024);
  } finally { fs.rmSync(f.root, { recursive: true, force: true }); }
});

test('the CLI is the same: a second lookup, in a new process, reads (almost) nothing', () => {
  const f = bigPacketFolder(30, 300);
  const probe = path.join(f.root, 'count-reads.mjs');
  fs.writeFileSync(probe, "import fs from 'node:fs'; const real = fs.readFileSync; let n = 0; fs.readFileSync = (...a) => { const o = real(...a); n += o.length; return o; }; process.on('exit', () => process.stderr.write(`READ ${n}\\n`));\n");
  const run = () => {
    const r = spawnSync(process.execPath, ['--import', probe, new URL('./retire.mjs', import.meta.url).pathname, '--checkouts-preserved', f.state], { encoding: 'utf8', env: { ...process.env, CEL_RETIRE_RACY_MS: '0' } });
    return { cited: JSON.parse(r.stdout), bytes: Number(/READ (\d+)/.exec(r.stderr)[1]) };
  };
  try {
    const first = run(), second = run();
    assert.equal(first.cited.length, 30);
    assert.deepEqual(second.cited.sort(), first.cited.sort());
    assert.ok(first.bytes > 8 * 1024 * 1024);
    assert.ok(second.bytes < 256 * 1024, `the second process read ${second.bytes} bytes`);
  } finally { fs.rmSync(f.root, { recursive: true, force: true }); }
});

// A finished review's checkout stops being cited once its task files are
// copied beside the packet, and only then.
const hashOf = b => createHash('sha256').update(b).digest('hex');
function settleFixture(edit = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'widget-settle-'));
  const state = path.join(root, 'state'), directory = path.join(state, 'retirements'), checkout = path.join(root, 'widget-pr-9');
  fs.mkdirSync(directory, { recursive: true, mode: 0o700 });
  fs.chmodSync(state, 0o700);
  const taskDir = path.join(checkout, '.pi', 'tasks', 'session-1');
  fs.mkdirSync(taskDir, { recursive: true });
  const files = ['a', 'b'].map(n => {
    const filename = path.join(taskDir, `${n}.json`), body = Buffer.from(`{"gadget":"${n}"}\n`);
    fs.writeFileSync(filename, body, { mode: 0o600 });
    return { path: filename, hash: hashOf(body), size: body.length };
  });
  const prepared = path.join(directory, 'widget-review-1-2-x.json');
  const packet = { version: 3, stage: 'prepared', identity: { name: 'widget-review', backend: 'rex', role: 'reviewer', agent: 'pi', cwd: checkout }, checkout: { path: checkout }, artifacts: { cwd: checkout }, receipt: { path: path.join(state, 'widget-review.json') }, remote: { state: 'MERGED' }, tasks: { root: taskDir, files }, ...edit };
  fs.writeFileSync(prepared, JSON.stringify(packet), { mode: 0o600 });
  const retire = () => fs.writeFileSync(path.join(directory, 'widget-review-abc.retired.json'), JSON.stringify({ version: 1, stage: 'retired', prepared, processesExited: true, artifactsPreserved: true }), { mode: 0o600 });
  return { root, state, directory, checkout, files, prepared, retire };
}

test('a settled packet\'s big task copies are not hashed again while their stamps stand, and a tampered one is', () => {
  const body = randomBytes(3 * 1024 * 1024);
  const f = settleFixture();
  try {
    const big = f.files[0].path;
    fs.writeFileSync(big, body, { mode: 0o600 });
    const packet = JSON.parse(fs.readFileSync(f.prepared, 'utf8'));
    packet.tasks.files[0] = { path: big, hash: hashOf(body), size: body.length };
    fs.writeFileSync(f.prepared, JSON.stringify(packet), { mode: 0o600 });
    f.retire();
    const opts = { racyMs: 0 };
    assert.deepEqual(lookupScan(f.state, false, opts).cited.size, 0, 'settled in the lookup');
    lookupScan(f.state, false, opts);
    const again = counting(() => lookupScan(f.state, false, opts));
    assert.equal(again.result.cited.size, 0);
    assert.ok(again.bytes < 64 * 1024, `read ${again.bytes} bytes`);
    // the copy rewritten in place, same size, mtime put back: not believed
    const record = JSON.parse(fs.readFileSync(f.prepared.replace(/\.json$/, '.settled.json'), 'utf8'));
    const copy = path.join(f.prepared.replace(/\.json$/, '.files'), record.copied.find(c => c.size === body.length).copy);
    const old = fs.statSync(copy);
    const flipped = Buffer.from(body); flipped[7] ^= 1;
    fs.writeFileSync(copy, flipped);
    fs.utimesSync(copy, old.atime, old.mtime);
    assert.deepEqual([...preservedScan(f.state, opts).cited], [f.checkout], 'a tampered copy cites the checkout again');
  } finally { fs.rmSync(f.root, { recursive: true, force: true }); }
});

test('a completed retirement of an ended PR copies its task files and stops citing the checkout', () => {
  const f = settleFixture();
  try {
    f.retire();
    assert.deepEqual([...preservedCheckouts(f.state)], [f.checkout]);
    const result = settleCompleted(f.state);
    assert.deepEqual(result.settled, [{ checkout: f.checkout, copied: 2, removed: 0 }]);
    assert.deepEqual([...preservedCheckouts(f.state)], []);
    const record = JSON.parse(fs.readFileSync(f.prepared.replace(/\.json$/, '.settled.json'), 'utf8'));
    assert.equal(record.copied.length, 2);
    for (const c of record.copied) {
      const copy = path.join(f.prepared.replace(/\.json$/, '.files'), c.copy);
      assert.equal(hashOf(fs.readFileSync(copy)), c.hash);
      assert.ok(f.files.some(x => x.hash === c.hash && x.path === c.path));
    }
    // idempotent, and a damaged copy cites the checkout again
    assert.deepEqual(settleCompleted(f.state).settled, []);
    fs.appendFileSync(path.join(f.prepared.replace(/\.json$/, '.files'), record.copied[0].copy), 'x');
    assert.deepEqual([...preservedCheckouts(f.state)], [f.checkout]);
  } finally { fs.rmSync(f.root, { recursive: true, force: true }); }
});

test('a prepared packet with no completed retirement keeps its checkout', () => {
  const f = settleFixture();
  try {
    assert.deepEqual(settleCompleted(f.state).settled, []);
    assert.deepEqual([...preservedCheckouts(f.state)], [f.checkout]);
    assert.equal(fs.existsSync(f.prepared.replace(/\.json$/, '.settled.json')), false);
  } finally { fs.rmSync(f.root, { recursive: true, force: true }); }
});

test('a completed retirement whose PR is still open, or whose files are over the cap or changed, keeps its checkout', () => {
  for (const [edit, opts, reason] of [[{ remote: { state: 'OPEN' } }, {}, 'pull_request_not_ended'], [{}, { cap: 10 }, 'task_file_unreadable_or_over_cap']]) {
    const f = settleFixture(edit);
    try {
      f.retire();
      const result = settleCompleted(f.state, opts);
      assert.deepEqual(result.settled, []);
      assert.equal(result.kept[0].reason, reason);
      assert.deepEqual([...preservedCheckouts(f.state)], [f.checkout]);
    } finally { fs.rmSync(f.root, { recursive: true, force: true }); }
  }
  const f = settleFixture();
  try {
    f.retire();
    fs.writeFileSync(f.files[0].path, 'changed');
    assert.equal(settleCompleted(f.state).kept[0].reason, 'task_file_differs_from_inventory');
    assert.deepEqual([...preservedCheckouts(f.state)], [f.checkout]);
  } finally { fs.rmSync(f.root, { recursive: true, force: true }); }
});

test('a packet whose checkout or task files are already gone is recorded as removed and leaves no veto', () => {
  const gone = settleFixture({ remote: { state: 'OPEN' } });
  try {
    gone.retire();
    fs.rmSync(gone.checkout, { recursive: true });
    assert.deepEqual(settleCompleted(gone.state).settled, [{ checkout: gone.checkout, copied: 0, removed: 2 }]);
    const record = JSON.parse(fs.readFileSync(gone.prepared.replace(/\.json$/, '.settled.json'), 'utf8'));
    assert.equal(record.checkoutGone, true);
    assert.deepEqual(record.copied, []);
    assert.equal(record.removed.length, 2);
    assert.match(record.recordedBy, /gc/);
    assert.match(record.removedBy, /gone before gc looked/);
    assert.deepEqual([...preservedCheckouts(gone.state)], []);
  } finally { fs.rmSync(gone.root, { recursive: true, force: true }); }
  const lost = settleFixture();
  try {
    lost.retire();
    for (const x of lost.files) fs.rmSync(x.path);
    assert.deepEqual(settleCompleted(lost.state).settled, [{ checkout: lost.checkout, copied: 0, removed: 2 }]);
    assert.deepEqual([...preservedCheckouts(lost.state)], []);
  } finally { fs.rmSync(lost.root, { recursive: true, force: true }); }
});

// Every finished review checkout is recorded, whatever its retirement's state.
test('a packet whose checkout is gone is recorded as gone even when its retirement never completed', () => {
  const f = settleFixture({ remote: { state: 'OPEN' } });
  try {
    // no .retired.json: the review was never retired, and its checkout was removed by hand
    fs.rmSync(f.checkout, { recursive: true });
    assert.deepEqual([...preservedCheckouts(f.state)], [f.checkout]);
    assert.deepEqual(settleCompleted(f.state).settled, [{ checkout: f.checkout, copied: 0, removed: 2 }]);
    const record = JSON.parse(fs.readFileSync(f.prepared.replace(/\.json$/, '.settled.json'), 'utf8'));
    assert.equal(record.checkoutGone, true);
    assert.equal(record.removed.length, 2);
    assert.deepEqual([...preservedCheckouts(f.state)], []);
  } finally { fs.rmSync(f.root, { recursive: true, force: true }); }
});

// A dry run writes nothing: the folder is byte for byte what it was, and the answer is the one
// the real run will give.
const snapshot = directory => {
  const out = {};
  const walk = d => {
    for (const e of fs.readdirSync(d, { withFileTypes: true })) {
      const f = path.join(d, e.name);
      if (e.isDirectory()) { out[f] = 'dir'; walk(f); } else out[f] = createHash('sha256').update(fs.readFileSync(f)).digest('hex');
    }
  };
  walk(directory);
  return out;
};
test('a dry run settles nothing on disk and answers as the real run will', () => {
  for (const gone of [false, true]) {
    const f = settleFixture();
    try {
      f.retire();
      if (gone) fs.rmSync(f.checkout, { recursive: true });
      const before = snapshot(f.state);
      const would = settleCompleted(f.state, { dry: true });
      assert.equal(would.settled.length, 1);
      assert.deepEqual(snapshot(f.state), before, 'the dry run changed the folder');
      const cli = args => spawnSync(process.execPath, [new URL('./retire.mjs', import.meta.url).pathname, ...args], { encoding: 'utf8' });
      assert.deepEqual(JSON.parse(cli(['--checkouts-preserved', f.state, '--dry']).stdout), []);
      assert.equal(cli(['--checkout-preserved', f.checkout, f.state, '--dry']).stdout.trim(), 'clear');
      assert.deepEqual(snapshot(f.state), before, 'the dry lookups changed the folder');
      // the real lookup settles, and agrees
      assert.deepEqual(JSON.parse(cli(['--checkouts-preserved', f.state]).stdout), []);
      assert.notDeepEqual(snapshot(f.state), before);
    } finally { fs.rmSync(f.root, { recursive: true, force: true }); }
  }
});

// Many packets: the cost of a dry lookup is one settle pass, not one per candidate; a real call
// settles at most SETTLE_PER_CALL packets and syncs the folder once; the next call carries on.
function manyPackets(n) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'widget-many-'));
  const state = path.join(root, 'state'), directory = path.join(state, 'retirements');
  fs.mkdirSync(directory, { recursive: true, mode: 0o700 });
  fs.chmodSync(state, 0o700);
  const checkouts = [];
  for (let i = 0; i < n; i++) {
    const checkout = path.join(root, `widget-pr-${i}`);
    checkouts.push(checkout);
    const prepared = path.join(directory, `widget-review-${i}-x.json`);
    fs.writeFileSync(prepared, JSON.stringify({ version: 3, stage: 'prepared', identity: { name: 'widget-review', backend: 'rex', role: 'reviewer', agent: 'pi', cwd: checkout }, checkout: { path: checkout }, artifacts: { cwd: checkout }, receipt: { path: path.join(state, 'widget-review.json') }, remote: { state: 'MERGED' }, tasks: { root: checkout, files: [] } }), { mode: 0o600 });
    fs.writeFileSync(path.join(directory, `widget-review-${i}.retired.json`), JSON.stringify({ version: 1, stage: 'retired', prepared, processesExited: true, artifactsPreserved: true }), { mode: 0o600 });
  }
  return { root, state, directory, checkouts };
}
test('a dry lookup runs one settle pass however many candidates there are', () => {
  const m = manyPackets(150);
  try {
    for (const c of m.checkouts) fs.mkdirSync(c);
    const before = settleStats.passes;
    const cited = lookupCited(m.state, true);
    assert.equal(settleStats.passes - before, 1);
    assert.equal(cited.size, 0);
    assert.equal(fs.readdirSync(m.directory).filter(f => f.endsWith('.settled.json')).length, 0);
  } finally { fs.rmSync(m.root, { recursive: true, force: true }); }
});
test('a real call settles at most the cap, syncs the folder once, and the next call finishes', () => {
  const m = manyPackets(SETTLE_PER_CALL + 20);
  try {
    const settled = () => fs.readdirSync(m.directory).filter(f => f.endsWith('.settled.json')).length;
    const syncs = settleStats.directoryFsyncs;
    const first = settleCompleted(m.state);
    assert.equal(first.settled.length, SETTLE_PER_CALL);
    assert.equal(first.more, true);
    assert.equal(settled(), SETTLE_PER_CALL);
    assert.equal(settleStats.directoryFsyncs - syncs, 1);
    const second = settleCompleted(m.state);
    assert.equal(second.settled.length, 20);
    assert.equal(second.more, false);
    assert.equal(settled(), SETTLE_PER_CALL + 20);
    assert.equal(settleStats.directoryFsyncs - syncs, 2);
    assert.equal(preservedCheckouts(m.state).size, 0);
  } finally { fs.rmSync(m.root, { recursive: true, force: true }); }
});
test('a dry lookup over 150 packets is quick (timing)', () => {
  const m = manyPackets(150);
  try {
    for (const c of m.checkouts) fs.mkdirSync(c);
    const t0 = Date.now();
    lookupCited(m.state, true);
    console.log(`# dry lookup over 150 packets: ${Date.now() - t0} ms`);
  } finally { fs.rmSync(m.root, { recursive: true, force: true }); }
});

// WHERE THE SETTLE CAP AND FAIL-CLOSED MEET. The settle writes at most 50 records a call and the
// scan reads the folder in full; both refuse the same folders, by the same limits (entries and
// packets, not one number of entries). A backlog past the old 10,000-entry limit is settled 50
// at a time and the scan stays whole all the way down; a folder neither can read is untouched,
// and gc keeps everything (`complete: false`).
function backlog(n) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'widget-backlog-'));
  const state = path.join(root, 'state'), directory = path.join(state, 'retirements');
  fs.mkdirSync(directory, { recursive: true, mode: 0o700 });
  fs.chmodSync(state, 0o700);
  for (let i = 0; i < n; i++) {
    const checkout = path.join(root, `widget-pr-${i}`); // gone: settled as such, no task files to copy
    const prepared = path.join(directory, `widget-review-${i}-x.json`);
    fs.writeFileSync(prepared, JSON.stringify({ version: 3, stage: 'prepared', identity: { name: 'widget-review', backend: 'rex', role: 'reviewer', agent: 'pi', cwd: checkout }, checkout: { path: checkout }, artifacts: { cwd: checkout }, receipt: { path: path.join(state, 'widget-review.json') }, remote: { state: 'MERGED' }, tasks: { root: checkout, files: [] } }), { mode: 0o600 });
    fs.writeFileSync(path.join(directory, `widget-review-${i}-x.retired.json`), JSON.stringify({ version: 1, stage: 'retired', prepared, processesExited: true }), { mode: 0o600 });
    fs.writeFileSync(path.join(directory, `widget-review-${i}-x.exit.json`), '{}', { mode: 0o600 });
  }
  return { root, state, directory };
}
test('a backlog past 10,000 entries is settled 50 a call while the scan stays whole', () => {
  const b = backlog(3400); // 3 entries each: 10,200 entries, and 4 with the records
  try {
    let scan = lookupScan(b.state);
    assert.equal(scan.complete, true, scan.reason);
    assert.equal(scan.cited.size, 3400 - SETTLE_PER_CALL);
    scan = lookupScan(b.state);
    assert.equal(scan.complete, true);
    assert.equal(scan.cited.size, 3400 - 2 * SETTLE_PER_CALL);
    // a dry lookup over the rest writes nothing, is whole, and cites what a real call would not settle
    const before = fs.readdirSync(b.directory).length;
    const dry = lookupScan(b.state, true);
    assert.equal(dry.complete, true);
    assert.equal(fs.readdirSync(b.directory).length, before);
    assert.equal(dry.cited.size, 0);
  } finally { fs.rmSync(b.root, { recursive: true, force: true }); }
});
test('a folder neither the settle nor the scan can read is left alone, and every checkout is kept', () => {
  const b = backlog(60);
  try {
    fs.chmodSync(b.directory, 0o755); // unsafe: refused whole by both
    const before = fs.readdirSync(b.directory).length;
    for (const dry of [false, true]) {
      const scan = lookupScan(b.state, dry);
      assert.equal(scan.complete, false);
      assert.equal(scan.reason, 'unsafe_preservation_directory');
      assert.equal(fs.readdirSync(b.directory).length, before, 'the settle wrote into a folder it could not read');
    }
    const cli = spawnSync(process.execPath, [new URL('./retire.mjs', import.meta.url).pathname, '--checkout-preserved', '/nowhere/x', b.state], { encoding: 'utf8' });
    assert.match(cli.stdout, /^unknown unsafe_preservation_directory/);
    fs.chmodSync(b.directory, 0o700);
    // past the packet limit: neither settles nor claims to have read it
    assert.equal(settleCompleted(b.state, { maxPackets: 10 }).settled.length, 0);
    assert.equal(fs.readdirSync(b.directory).length, before);
    assert.equal(preservedScan(b.state, { maxPackets: 10 }).complete, false);
  } finally { fs.rmSync(b.root, { recursive: true, force: true }); }
});
