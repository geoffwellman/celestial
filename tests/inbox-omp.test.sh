# shellcheck shell=bash
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
rt_fixture_install  # `cel inbox` is the Rust runtime (lib/rt.sh)
# The omp inbox hook delivers mail out of band (ui.notify) and drains
# it into the next turn exactly once - never through the composer. Driven by a
# faithful harness of omp's hook API (pi.on + before_agent_start's
# { message } return + session_shutdown), with the real `cel inbox` behind it.
HOOK="$CEL_ROOT/tools/hooks/inbox.omp.ts"

_omp_inbox_harness() { # <inbox-dir> -> prints JSON report
  CEL_INBOX_DIR="$1" CEL_INBOX_ME=widget-orch CEL_INBOX_WS=demo CEL_ROOT="$CEL_ROOT" \
  CEL_WATCH_PARENT_POLL=1 HOOK="$HOOK" node --no-warnings - <<'JS'
const { execFileSync } = require('node:child_process');
(async () => {
  const handlers = {};
  const notes = [];
  const composer = { text: 'half-typed draft', submits: 0 };
  const pi = {
    on: (ev, fn) => { (handlers[ev] ||= []).push(fn); },
    sendUserMessage: () => { composer.submits++; },
    sendMessage: () => { composer.submits++; },
  };
  const ctx = {
    cwd: process.cwd(), hasUI: true,
    ui: {
      notify: (m, level) => notes.push({ m, level }),
      setEditorText: (t) => { composer.text = t; },
      pasteToEditor: (t) => { composer.text += t; },
    },
  };
  const fire = async (ev, e) => {
    let r; for (const fn of handlers[ev] || []) { const x = await fn({ type: ev, ...e }, ctx); if (x) r = x; } return r;
  };
  const mod = await import(process.env.HOOK);
  mod.default(pi);
  await fire('session_start', {});
  const send = (msg) => execFileSync('bash', [process.env.CEL_ROOT + '/bin/cel', 'inbox', 'send', 'widget-orch', msg, '--workspace', 'demo'], { stdio: 'ignore' });
  await new Promise((r) => setTimeout(r, 1200)); // tail -n 0 must be attached
  send('pick up WG-7 next');
  for (let i = 0; i < 50 && notes.length === 0; i++) await new Promise((r) => setTimeout(r, 100));
  const turn1 = await fire('before_agent_start', { prompt: 'hi', systemPrompt: [] });
  const turn2 = await fire('before_agent_start', { prompt: 'again', systemPrompt: [] });
  const pid = mod.__watcherPid && mod.__watcherPid(pi);
  let group = -1;
  try { group = execFileSync('ps', ['-o', 'pid=', '-g', String(pid)], { encoding: 'utf8' }).split('\n').filter(Boolean).length; } catch {}
  await fire('session_shutdown', {});
  await new Promise((r) => setTimeout(r, 500));
  let alive = false;
  if (pid) { try { process.kill(-pid, 0); alive = true; } catch {} }
  console.log(JSON.stringify({ notes, composer, turn1, turn2, pid, alive, group }));
  process.exit(0);
})().catch((e) => { console.log(JSON.stringify({ error: String(e && e.stack || e) })); process.exit(0); });
JS
}

test_omp_inbox_hook_notifies_drains_once_and_cleans_up() {
  local d; d="$(mktemp -d)"
  local out; out="$(_omp_inbox_harness "$d")"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" ""
  # out of band: one notification naming the message, composer untouched
  assert_contains "$(jq -r '.notes[0].m' <<<"$out")" "pick up WG-7 next"
  assert_eq "$(jq -r '.composer.text' <<<"$out")" "half-typed draft"
  assert_eq "$(jq -r '.composer.submits' <<<"$out")" "0"
  # the next turn gets it as context, exactly once
  assert_contains "$(jq -r '.turn1.message.content' <<<"$out")" "pick up WG-7 next"
  assert_eq "$(jq -r '.turn2 // "none"' <<<"$out")" "none"
  # and the cursor moved: nothing is left unread for this reader
  assert_eq "$(CEL_INBOX_DIR="$d" "$CEL_ROOT/bin/cel" inbox count --for widget-orch --workspace demo)" "0"
  # shutdown took the whole watcher group with it
  [ "$(jq -r '.pid // ""' <<<"$out")" != "" ] || { echo "no watcher pid"; rm -rf "$d"; return 1; }
  assert_eq "$(jq -r '.alive' <<<"$out")" "false"
  # a launched hook's watcher is a bounded group, not a tree
  local g; g="$(jq -r '.group' <<<"$out")"
  [ "$g" -ge 1 ] && [ "$g" -le 6 ] || { echo "hook watcher group has $g processes"; rm -rf "$d"; return 1; }
  rm -rf "$d"
}

# A repeat reads the same in the text an agent is woken with and in `cel inbox read` (b232): what is new, then the
# dated total.
test_omp_inbox_hook_says_a_repeat_as_the_read_does() {
  local d said out i; d="$(mktemp -d)"
  jq -nc '{id:"100",ts:"2026-11-15T09:00:00+11:00",to:"widget-orch",from:"steward",kind:"blocked",message:"a server"}' > "$d/demo.jsonl"
  for i in 101 102 103; do
    [ "$i" != 103 ] || CEL_INBOX_DIR="$d" CEL_INBOX_ME=widget-orch "$CEL_ROOT/bin/cel" inbox read --workspace demo >/dev/null 2>&1
    jq -nc --arg i "$i" '{id:$i,ts:"2026-12-22T09:00:00+11:00",to:"widget-orch",from:"steward",kind:"update",ref:"100",message:("again " + $i)}' >> "$d/demo.jsonl"
  done
  cp -r "$d" "$d.read"
  said="$(CEL_INBOX_DIR="$d.read" CEL_INBOX_ME=widget-orch "$CEL_ROOT/bin/cel" inbox read --workspace demo 2>/dev/null)"
  assert_eq "$said" "↻ steward (1 new, 4 since 15 Nov): again 103" || { rm -rf "$d" "$d.read"; return 1; }
  out="$(_omp_inbox_harness "$d")"
  assert_contains "$(jq -r '.turn1.message.content' <<<"$out")" "[103] [demo] $said" || { rm -rf "$d" "$d.read"; return 1; }
  rm -rf "$d" "$d.read"
}

# The guard's contract is unchanged by the inbox hook living beside it.
test_omp_guard_is_still_a_separate_fail_open_adapter() {
  ! grep -q "inbox" "$CEL_ROOT/tools/hooks/orchestrator-guard.omp.ts" || { echo "guard grew inbox logic"; return 1; }
}

# An idle orchestrator with an empty composer wakes itself for mail
# via pi.sendMessage({..}, {triggerTurn:true}); drafts/streaming stay notify-only.
_omp_wake_harness() { # <inbox-dir> <mode: idle|draft|streaming|burst|throws> [reader]
  CEL_INBOX_DIR="$1" MODE="$2" CEL_INBOX_ME="${3:-widget-orch}" CEL_INBOX_WS=demo CEL_ROOT="$CEL_ROOT" \
  CEL_WATCH_PARENT_POLL=1 CEL_INBOX_WAKE_MS=800 HOOK="$HOOK" node --no-warnings - <<'JS'
const { execFileSync } = require('node:child_process');
(async () => {
  const mode = process.env.MODE;
  const handlers = {}; const notes = []; const sent = [];
  const pi = { on: (ev, fn) => { (handlers[ev] ||= []).push(fn); },
    sendMessage: (m, o) => { sent.push({ m, o });
      if (mode === 'sendthrows' && sent.length === 1) throw new Error('boom');
      if (mode === 'sendrejects' && sent.length === 1) return Promise.reject(new Error('nope')); } };
  const ctx = { cwd: process.cwd(), hasUI: true,
    isIdle: () => { if (mode === 'throws') throw new Error('x'); return mode !== 'streaming'; },
    ui: { notify: (m, level) => notes.push({ m, level }),
      getEditorText: () => { if (mode === 'throws') throw new Error('y'); return mode === 'draft' ? 'draft' : '  '; } } };
  const fire = async (ev, e) => { let r; for (const fn of handlers[ev] || []) { const x = await fn({ type: ev, ...e }, ctx); if (x) r = x; } return r; };
  const mod = await import(process.env.HOOK);
  mod.default(pi);
  await fire('session_start', {});
  const send = (msg) => execFileSync('bash', [process.env.CEL_ROOT + '/bin/cel', 'inbox', 'send', process.env.CEL_INBOX_ME, msg, '--workspace', 'demo'], { stdio: 'ignore' });
  await new Promise((r) => setTimeout(r, 1200));
  const n = mode === 'burst' ? 3 : 1;
  for (let i = 0; i < n; i++) send('msg-' + i);
  for (let i = 0; i < 50 && notes.length < n; i++) await new Promise((r) => setTimeout(r, 100));
  await new Promise((r) => setTimeout(r, 1500)); // past the coalesce window
  const sentBefore = sent.length;
  if (mode === 'sendthrows' || mode === 'sendrejects') { send('msg-next'); await new Promise((r) => setTimeout(r, 2500)); }
  if (mode === 'burst') { send('msg-late'); await new Promise((r) => setTimeout(r, 2500)); } // turn still in flight
  const turn = await fire('before_agent_start', { prompt: 'hi', systemPrompt: [] });
  await fire('session_shutdown', {});
  console.log(JSON.stringify({ notes: notes.length, sentBefore, sent, turn: turn || null }));
  process.exit(0);
})().catch((e) => { console.log(JSON.stringify({ error: String(e && e.stack || e) })); process.exit(0); });
JS
}

_wake() { command -v node >/dev/null || return 1; local d; d="$(mktemp -d)"; _omp_wake_harness "$d" "$1"; rm -rf "$d"; }

test_omp_inbox_idle_empty_composer_wakes_once() {
  local out; out="$(_wake idle)"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" ""
  assert_eq "$(jq -r '.sent|length' <<<"$out")" "1"
  assert_eq "$(jq -r '.sent[0].o.triggerTurn' <<<"$out")" "true"
  assert_eq "$(jq -r '.sent[0].m.customType' <<<"$out")" "cel-inbox"
  assert_contains "$(jq -r '.sent[0].m.content' <<<"$out")" "msg-0"
  assert_eq "$(jq -r '.turn' <<<"$out")" "null"
}

# Idle reviewer mail wakes by the alias set by cel agent start reviewer.
test_pi_reviewer_inbox_mail_wakes_without_user_input() {
  local d out
  d="$(mktemp -d)"
  out="$(_omp_wake_harness "$d" idle widget-pr-12-review)"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" ""
  assert_eq "$(jq -r '.sent|length' <<<"$out")" "1"
  assert_eq "$(jq -r '.sent[0].o.triggerTurn' <<<"$out")" "true"
  assert_contains "$(jq -r '.sent[0].m.content' <<<"$out")" "msg-0"
  rm -rf "$d"
}

test_omp_inbox_draft_is_notify_only() {
  local out; out="$(_wake draft)"
  assert_eq "$(jq -r '.sent|length' <<<"$out")" "0"
  assert_eq "$(jq -r '.notes' <<<"$out")" "1"
  assert_contains "$(jq -r '.turn.message.content' <<<"$out")" "msg-0"
}

test_omp_inbox_streaming_is_notify_only() {
  local out; out="$(_wake streaming)"
  assert_eq "$(jq -r '.sent|length' <<<"$out")" "0"
  assert_contains "$(jq -r '.turn.message.content' <<<"$out")" "msg-0"
}

test_omp_inbox_burst_coalesces_to_one_turn() {
  local out; out="$(_wake burst)"
  assert_eq "$(jq -r '.sentBefore' <<<"$out")" "1"
  assert_eq "$(jq -r '.sent|length' <<<"$out")" "1"
  assert_contains "$(jq -r '.sent[0].m.content' <<<"$out")" "msg-2"
}

test_omp_inbox_ctx_throwing_falls_back_to_notify() {
  local out; out="$(_wake throws)"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" ""
  assert_eq "$(jq -r '.sent|length' <<<"$out")" "0"
  assert_contains "$(jq -r '.turn.message.content' <<<"$out")" "msg-0"
}

# A failed wake must not lose mail or wedge later wakes.
_assert_failed_send_keeps_mail() {
  local out; out="$(_wake "$1")"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" ""
  assert_eq "$(jq -r '.sent|length' <<<"$out")" "2"          # a later wake still happens
  assert_contains "$(jq -r '.sent[1].m.content' <<<"$out")" "msg-0" # and carries the lost mail
  assert_contains "$(jq -r '.sent[1].m.content' <<<"$out")" "msg-next"
}
test_omp_inbox_throwing_send_keeps_mail_and_rearms() { _assert_failed_send_keeps_mail sendthrows; }
test_omp_inbox_rejecting_send_keeps_mail_and_rearms() { _assert_failed_send_keeps_mail sendrejects; }

# Mail ALREADY waiting when the session starts produces no watcher line (the
# watcher only reacts to new lines), so session_start arms the same coalesced
# wake new mail uses.
_omp_backlog_harness() { # <inbox-dir> <mode: idle|draft|none|corrupt> (env BACKLOG_WS: the workspace, default demo; BACKLOG_ALL_WS=0 names only that one)
  CEL_INBOX_DIR="$1" MODE="$2" CEL_INBOX_ME=widget-orch CEL_INBOX_WS="${BACKLOG_WS:-demo}" CEL_INBOX_ALL_WS="${BACKLOG_ALL_WS:-1}" CEL_ROOT="$CEL_ROOT" \
  CEL_WATCH_PARENT_POLL=1 CEL_INBOX_WAKE_MS=400 HOOK="$HOOK" node --no-warnings - <<'JS'
const { execFileSync } = require('node:child_process');
(async () => {
  const mode = process.env.MODE;
  const handlers = {}; const notes = []; const sent = [];
  const pi = { on: (ev, fn) => { (handlers[ev] ||= []).push(fn); }, sendMessage: (m, o) => { sent.push({ m, o }); } };
  const ctx = { cwd: process.cwd(), hasUI: true, isIdle: () => true,
    ui: { notify: (m, level) => notes.push({ m, level }),
      getEditorText: () => (mode === 'draft' ? 'half a thought' : '') } };
  const fire = async (ev, e) => { let r; for (const fn of handlers[ev] || []) { const x = await fn({ type: ev, ...e }, ctx); if (x) r = x; } return r; };
  const send = (msg) => execFileSync('bash', [process.env.CEL_ROOT + '/bin/cel', 'inbox', 'send', 'widget-orch', msg, '--workspace', 'demo'], { stdio: 'ignore' });
  if (mode === 'corrupt') require('node:fs').writeFileSync(process.env.CEL_INBOX_DIR + '/demo.jsonl', 'not json\n');
  if (mode !== 'none') { send('backlog-1'); send('backlog-2'); }
  const mod = await import(process.env.HOOK);
  mod.default(pi);
  await fire('session_start', {});
  await new Promise((r) => setTimeout(r, 2000));
  const turn = await fire('before_agent_start', { prompt: 'hi', systemPrompt: [] });
  await fire('session_shutdown', {});
  console.log(JSON.stringify({ notes, sent, turn: turn || null }));
  process.exit(0);
})().catch((e) => { console.log(JSON.stringify({ error: String(e && e.stack || e) })); process.exit(0); });
JS
}
_backlog() { local d; d="$(mktemp -d)"; _omp_backlog_harness "$d" "$1"; rm -rf "$d"; }

# A count that FAILS is not the 0 it prints. A workspace nobody has (not registered, no mailbox) is a count that exits 2
# and prints 0: the hook reads that as unknown, and the session is told its mail could not be counted.
test_omp_inbox_unregistered_workspace_is_not_counted_as_zero() {
  local d reg out
  d="$(mktemp -d)"; reg="$(mktemp -d)"
  printf 'workspaces:\n  alpha:\n    path: %s\n' "$reg" >"$reg/registry.yaml"
  out="$(CEL_REGISTRY="$reg/registry.yaml" BACKLOG_WS=gamma BACKLOG_ALL_WS=0 _omp_backlog_harness "$d" none)"
  rm -rf "$d" "$reg"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" ""
  assert_contains "$(jq -r '[.notes[].m] | join(" ")' <<<"$out")" "could not be counted" || { echo "$out"; return 1; }
}

test_omp_inbox_backlog_at_start_wakes_idle_session_once() {
  local out; out="$(_backlog idle)"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" ""
  assert_eq "$(jq -r '.sent|length' <<<"$out")" "1"
  assert_eq "$(jq -r '.sent[0].o.triggerTurn' <<<"$out")" "true"
  assert_contains "$(jq -r '.sent[0].m.content' <<<"$out")" "backlog-1"
  assert_contains "$(jq -r '.sent[0].m.content' <<<"$out")" "backlog-2"
  assert_eq "$(jq -r '.turn' <<<"$out")" "null"
}

test_omp_inbox_backlog_with_a_draft_only_notifies() {
  local out; out="$(_backlog draft)"
  assert_eq "$(jq -r '.sent|length' <<<"$out")" "0"
  assert_contains "$(jq -r '[.notes[].m]|join(" ")' <<<"$out")" "unread"
  assert_contains "$(jq -r '.turn.message.content' <<<"$out")" "backlog-1"
}

test_omp_inbox_no_backlog_no_wake() {
  local out; out="$(_backlog none)"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" ""
  assert_eq "$(jq -r '.sent|length' <<<"$out")" "0"
  assert_eq "$(jq -r '.notes|length' <<<"$out")" "0"
}

# A mailbox torn at its first line counts as 0 to a count that swallows the
# error, and the count is what the hook asks first. A count that fails must
# still read, so the agent is told the mailbox is corrupt - once, not per turn.
test_omp_inbox_corrupt_mailbox_reaches_the_agent_once() {
  local out; out="$(_backlog corrupt)"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" ""
  assert_eq "$(jq -r '.sent|length' <<<"$out")" "1"
  assert_contains "$(jq -r '.sent[0].m.content' <<<"$out")" "demo.jsonl is corrupt"
  assert_eq "$(jq -r '.turn' <<<"$out")" "null"
}

# An orchestrator with an explicit identity (CEL_INBOX_ME)
# is reached in EVERY registered workspace, not only the one its launch named,
# while other recipients' mail is never touched; a dead watcher is recovered
# and its downtime backlog delivered once; a wake withheld for a draft or an
# active turn is retried until it lands. One scenario harness, real `cel inbox`.
_omp_delivery_harness() { # <scenario> -> JSON report (env: D=inbox dir, REG=registry)
  CEL_INBOX_DIR="$D" CEL_REGISTRY="$REG/registry.yaml" SCENARIO="$1" \
  CEL_INBOX_ME="${CEL_INBOX_ME:-widget-orch}" CEL_INBOX_WS=alpha CEL_ROOT="$CEL_ROOT" \
  CEL_WATCH_PARENT_POLL=1 CEL_INBOX_WAKE_MS=300 CEL_INBOX_RETRY_MS=400 \
  CEL_INBOX_RESTART_MS=300 CEL_INBOX_WAKE_STUCK_MS=1500 CEL_INBOX_WATCH_CHECK_MS="${CEL_INBOX_WATCH_CHECK_MS:-60000}" \
  HOOK="$HOOK" node --no-warnings - <<'JS'
const cp = require('node:child_process');
const { execFileSync } = cp;
// A runtime that never delivers a child's 'exit' (the case the hook must
// survive): while set, the event is swallowed before any listener sees it.
const emit = cp.ChildProcess.prototype.emit;
cp.ChildProcess.prototype.emit = function (ev, ...a) { return globalThis.__dropExit && ev === 'exit' ? false : emit.call(this, ev, ...a); };
// Reviewer retirement, stubbed to hand its prepare/restore callbacks out and
// count its starts; while __retireRefuse is set it cannot arm (returns null).
require('node:module').registerHooks({ resolve: (spec, c, next) => spec === './reviewer-retirement.mjs'
  ? { url: 'data:text/javascript,export function startReviewerRetirement(o){globalThis.__retire=o;globalThis.__retireStarts=(globalThis.__retireStarts||0)+1;if(globalThis.__retireRefuse)return null;return{dispose(){}}}', shortCircuit: true }
  : next(spec, c) });
// Every child the hook spawns, so a scenario can stand in for the kernel.
const spawned = []; const spawn0 = cp.spawn;
cp.spawn = function (...a) { const c = spawn0.apply(this, a); spawned.push(c); return c; };
require('node:module').syncBuiltinESMExports();
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
(async () => {
  const sc = process.env.SCENARIO;
  globalThis.__retireRefuse = sc === 'retire-late';
  const handlers = {}; const notes = []; const sent = [];
  const st = { idle: true, draft: '' };
  if (sc === 'draft-then-clear') st.draft = 'half a thought';
  if (sc === 'busy-then-idle') st.idle = false;
  const pi = { on: (ev, fn) => { (handlers[ev] ||= []).push(fn); },
    sendMessage: (m, o) => { sent.push({ m, o }); } };
  const ctx = { cwd: process.cwd(), hasUI: true, isIdle: () => st.idle,
    ui: { notify: (m, level) => notes.push({ m, level }), getEditorText: () => st.draft,
      setEditorText: () => { throw new Error('composer touched'); } } };
  const fire = async (ev, e) => { let r; for (const fn of handlers[ev] || []) { const x = await fn({ type: ev, ...e }, ctx); if (x) r = x; } return r; };
  const cel = (...a) => execFileSync('bash', [process.env.CEL_ROOT + '/bin/cel', 'inbox', ...a], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim();
  const send = (to, msg, ws) => cel('send', to, msg, '--workspace', ws);
  const mod = await import(process.env.HOOK);
  mod.default(pi);
  const livePid = () => { const p = mod.__watcherPid(pi); if (!p) return 0; try { process.kill(p, 0); return p; } catch { return 0; } };
  const waitLive = async (ms, not) => { for (let i = 0; i < ms / 100 && !(livePid() && livePid() !== not); i++) await sleep(100); return livePid(); };
  const path0 = process.env.PATH;
  if (sc === 'spawn-fails') process.env.PATH = '/nonexistent';   // fork/exec refused: 'error', never 'exit'
  await fire('session_start', {});
  process.env.PATH = path0;
  await sleep(1500);
  const r = {};
  if (sc === 'cross-ws') {
    send('widget-orch', 'beta-for-me', 'beta');
    send('other-orch', 'beta-for-other', 'beta');
    send('root', 'beta-for-root', 'beta');
    await sleep(2000);
  } else if (sc === 'watcher-dies') {
    r.pid1 = mod.__watcherPid(pi);
    process.kill(-r.pid1, 'SIGKILL');
    await sleep(50);
    send('widget-orch', 'during-downtime', 'beta');
    for (let i = 0; i < 40 && !(mod.__watcherPid(pi) && mod.__watcherPid(pi) !== r.pid1); i++) await sleep(100);
    r.pid2 = mod.__watcherPid(pi);
    await sleep(2500);
    send('widget-orch', 'after-recovery', 'alpha');
    await sleep(2000);
  } else if (sc === 'old-build') {
    const build = (p) => { try { return require('node:fs').readlinkSync(`/proc/${p}/exe`).split('/').at(-2); } catch { return 'gone'; } };
    const steward = () => execFileSync('bash', [process.env.CEL_ROOT + '/bin/cel', 'steward', '--step', 'old_watchers'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] });
    r.pid1 = livePid();
    r.build1 = build(r.pid1);
    r.saidBefore = steward();
    r.pidBefore = livePid();
    execFileSync('ln', ['-sfn', 'now', process.env.XDG_DATA_HOME + '/cel/bin/current']);
    r.said = steward();
    send('widget-orch', 'during-downtime', 'beta');
    r.pid2 = await waitLive(4000, r.pid1);
    await sleep(2500);
    r.build2 = build(r.pid2);
    r.saidAgain = steward();
    send('widget-orch', 'after-recovery', 'alpha');
    await sleep(2000);
    r.pid3 = livePid();
  } else if (sc === 'draft-then-clear' || sc === 'busy-then-idle') {
    send('widget-orch', 'held-msg', 'alpha');
    await sleep(1500);
    r.sentWhileBlocked = sent.length;
    st.draft = ''; st.idle = true;
    await sleep(1500);
  } else if (sc === 'worker') {
    send('widget-wg-8-other', 'for-someone-else', 'alpha');
    send('widget-orch', 'for-someone-else', 'alpha');
    await sleep(2000);
    r.sentOthers = sent.length;
    send(process.env.CEL_INBOX_ME, 'changes-for-worker', 'alpha');
    await sleep(2000);
  } else if (sc === 'idle-backlog') {
    await sleep(2500);
  } else if (sc === 'no-agent-end') {
    send('widget-orch', 'first', 'alpha');
    await sleep(1200);           // woken; agent_end never arrives
    send('widget-orch', 'second', 'beta');
    await sleep(3000);           // past the stuck window
  } else if (sc === 'spawn-fails') {
    r.pid = await waitLive(2000);
    send('widget-orch', 'after-heal', 'alpha');
    await sleep(2000);
  } else if (sc === 'shutdown-then-turn') {
    // session_shutdown with no session_start after it. The turn that was
    // ending reports agent_end late: no proof, the watcher stays down.
    await fire('session_shutdown', {});
    r.pidAfterShutdown = livePid();
    await fire('agent_end', {});
    await sleep(1000);
    r.pidAfterLateEnd = livePid();
    // A new turn starting is proof the session went on.
    await fire('agent_start', {});
    await fire('agent_end', {});
    r.pid = await waitLive(1000);
    send('widget-orch', 'after-heal', 'alpha');
    await sleep(2000);
  } else if (sc === 'pid-reused') {
    // The watcher dies and the runtime never says so; the kernel hands its
    // pid to another child of this process (a bash tool).
    const w = spawned.find((c) => c.pid === livePid());
    const other = spawn0('sleep', ['30'], { detached: true, stdio: 'ignore' });
    globalThis.__dropExit = true;
    process.kill(-w.pid, 'SIGKILL');
    await sleep(1000);
    globalThis.__dropExit = false;
    w.exitCode = null; w.signalCode = null; w.pid = other.pid;
    r.otherPid = other.pid;
    await fire('agent_end', {});
    r.pid = await waitLive(2000, other.pid);
    try { process.kill(other.pid, 0); r.otherAlive = true; } catch { r.otherAlive = false; }
    try { process.kill(-other.pid, 'SIGKILL'); } catch {}
    send('widget-orch', 'after-heal', 'alpha');
    await sleep(2000);
  } else if (sc === 'exit-lost' || sc === 'exit-lost-idle') {
    const pid1 = livePid();
    globalThis.__dropExit = true;
    process.kill(-pid1, 'SIGKILL');
    await sleep(1000);
    globalThis.__dropExit = false;
    r.pidBeforeTurn = livePid();
    if (sc === 'exit-lost') await fire('agent_end', {});
    r.pid = await waitLive(2000, pid1);
    send('widget-orch', 'after-heal', 'alpha');
    await sleep(2000);
  } else if (sc === 'retiring') {
    globalThis.__retire.prepareExit();
    await fire('agent_end', {});
    await sleep(1000);
    r.pidWhileRetiring = livePid();
    globalThis.__retire.restoreAfterFailedExit();
    r.pid = await waitLive(1000);
  } else if (sc === 'retire-late') {
    // session_start could not arm it (its receipt lacked the native session):
    // each agent_end tries again until it arms, and then leaves it be.
    r.starts = [globalThis.__retireStarts];
    await fire('agent_end', {});
    r.starts.push(globalThis.__retireStarts);
    globalThis.__retireRefuse = false;
    await fire('agent_end', {});
    r.starts.push(globalThis.__retireStarts);
    await fire('agent_end', {});
    r.starts.push(globalThis.__retireStarts);
    await fire('session_shutdown', {});
    globalThis.__retireRefuse = true;
    await fire('agent_end', {});
    r.starts.push(globalThis.__retireStarts);
  }
  r.turn = (await fire('before_agent_start', { prompt: 'hi', systemPrompt: [] })) || null;
  const pid = mod.__watcherPid(pi);
  await fire('session_shutdown', {});
  await sleep(400);
  r.alive = false; if (pid) { try { process.kill(-pid, 0); r.alive = true; } catch {} }
  r.otherUnread = cel('count', '--for', 'other-orch', '--workspace', 'beta');
  r.rootUnread = cel('count', '--for', 'root', '--workspace', 'beta');
  r.meUnread = cel('count', '--for', 'widget-orch', '--all-workspaces');
  console.log(JSON.stringify({ ...r, notes, sent }));
  process.exit(0);
})().catch((e) => { console.log(JSON.stringify({ error: String(e && e.stack || e) })); process.exit(0); });
JS
}
_delivery() {
  D="$(mktemp -d)"; REG="$(mktemp -d)"
  mkdir -p "$REG/alpha" "$REG/beta"
  printf 'workspaces:\n  alpha:\n    path: %s\n  beta:\n    path: %s\n' "$REG/alpha" "$REG/beta" > "$REG/registry.yaml"
  _omp_delivery_harness "$1"; rm -rf "$D" "$REG"
}
_sent_text() { jq -r '[.sent[].m.content]|join("\n")' <<<"$1"; }

test_omp_inbox_orch_gets_its_mail_from_another_workspace_only_its_own() {
  local out; out="$(_delivery cross-ws)"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" ""
  assert_eq "$(jq -r '.sent|length' <<<"$out")" "1"
  assert_contains "$(_sent_text "$out")" "beta-for-me"
  ! grep -q "beta-for-other\|beta-for-root" <<<"$(_sent_text "$out")" || { echo "read someone else's mail"; return 1; }
  assert_eq "$(jq -r '.otherUnread' <<<"$out")" "1"
  assert_eq "$(jq -r '.rootUnread' <<<"$out")" "1"
  assert_eq "$(jq -r '.meUnread' <<<"$out")" "0"
  assert_eq "$(jq -r '.alive' <<<"$out")" "false"
}

test_omp_inbox_dead_watcher_is_recovered_and_downtime_mail_lands_once() {
  local out; out="$(_delivery watcher-dies)"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" ""
  [ "$(jq -r '.pid2 // ""' <<<"$out")" != "" ] || { echo "watcher not restarted"; return 1; }
  [ "$(jq -r '.pid1' <<<"$out")" != "$(jq -r '.pid2' <<<"$out")" ] || { echo "same pid"; return 1; }
  assert_eq "$(_sent_text "$out" | grep -c during-downtime)" "1"
  assert_eq "$(_sent_text "$out" | grep -c after-recovery)" "1"
  assert_eq "$(jq -r '.turn' <<<"$out")" "null"
  assert_eq "$(jq -r '.meUnread' <<<"$out")" "0"
  assert_eq "$(jq -r '.alive' <<<"$out")" "false"
}

# AN UPDATE REACHES A WATCHER THAT IS ALREADY RUNNING (b277). The hook starts one per session, so it runs the build that
# was installed then for as long as the agent lives. The steward's old_watchers step ends it, once, and the hook starts
# one of the installed build; mail sent while none ran wakes the agent like any other, and one of this build is left alone.
test_omp_inbox_watcher_of_an_old_build_is_replaced_after_an_update_and_no_mail_is_lost() {
  local data out b f; data="$(mktemp -d)"
  for b in was now; do
    mkdir -p "$data/cel/bin/$b"
    for f in cel cel-watchdog cel-agent; do # files of its own, so /proc names the build
      ln -L "${CEL_SUITE_RT_BIN%/*}/$f" "$data/cel/bin/$b/$f" 2>/dev/null || cp -L "${CEL_SUITE_RT_BIN%/*}/$f" "$data/cel/bin/$b/$f" || return 1
    done
  done
  ln -s was "$data/cel/bin/current"
  out="$(XDG_DATA_HOME="$data" CEL_RT_ALLOW_SKEW=1 CEL_STEWARD_LOCK="$data/tick.lock" CEL_STEWARD_STATE="$data/steward/state" _delivery old-build)"
  rm -rf "$data"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" "" || return 1
  assert_eq "$(jq -r '[.build1, .build2] | join(" ")' <<<"$out")" "was now" || return 1
  # before the update there is nothing to end, and the new one is not ended again
  jq -e '.saidBefore == "" and .pidBefore == .pid1 and .saidAgain == "" and .pid3 == .pid2' <<<"$out" >/dev/null || { jq 'del(.sent, .notes)' <<<"$out"; return 1; }
  assert_contains "$(jq -r '.said' <<<"$out")" "ended 1 mail watcher of an earlier build" || return 1
  assert_eq "$(_sent_text "$out" | grep -c during-downtime)" "1" || return 1
  assert_eq "$(_sent_text "$out" | grep -c after-recovery)" "1" || return 1
  assert_eq "$(jq -r '.meUnread' <<<"$out")" "0"
}

# A WATCHER THAT IS GONE IS RESPAWNED, whatever took it: a spawn the kernel
# refused (EAGAIN/EMFILE/ENOENT emit 'error' and never 'exit'), an exit the
# runtime never delivered, or a session_shutdown the session went on from.
# Liveness is the child process (pid AND its kernel starttime), not the
# variable that once held it.
_assert_healed() { # <report>
  assert_eq "$(jq -r '.error // ""' <<<"$1")" ""
  [ "$(jq -r '.pid' <<<"$1")" != 0 ] || { echo "no live watcher after self-heal"; return 1; }
  assert_eq "$(_sent_text "$1" | grep -c after-heal)" "1"
  assert_eq "$(jq -r '.meUnread' <<<"$1")" "0"
  assert_eq "$(jq -r '.alive' <<<"$1")" "false"
}
test_omp_inbox_watcher_whose_spawn_failed_is_respawned() {
  _assert_healed "$(_delivery spawn-fails)"
}
test_omp_inbox_watcher_stays_down_after_shutdown_until_a_new_turn_proves_the_session_went_on() {
  local out; out="$(_delivery shutdown-then-turn)"
  assert_eq "$(jq -r '.pidAfterShutdown' <<<"$out")" "0"
  assert_eq "$(jq -r '.pidAfterLateEnd' <<<"$out")" "0"
  _assert_healed "$out"
}
# A reused pid is someone else's process: never read as the watcher, and its
# process group is never signalled.
test_omp_inbox_watcher_pid_reused_by_another_child_is_respawned_and_left_alone() {
  local out; out="$(_delivery pid-reused)"
  [ "$(jq -r '.pid' <<<"$out")" != "$(jq -r '.otherPid' <<<"$out")" ] || { echo "reused pid read as the watcher"; return 1; }
  assert_eq "$(jq -r '.otherAlive' <<<"$out")" "true"
  _assert_healed "$out"
}
test_omp_inbox_watcher_dead_without_exit_event_is_respawned_at_agent_end() {
  local out; out="$(_delivery exit-lost)"
  assert_eq "$(jq -r '.pidBeforeTurn' <<<"$out")" "0"
  _assert_healed "$out"
}
test_omp_inbox_watcher_dead_without_exit_event_is_respawned_while_idle() {
  local out; out="$(CEL_INBOX_WATCH_CHECK_MS=400 _delivery exit-lost-idle)"
  _assert_healed "$out"
}
test_omp_inbox_retiring_session_is_not_respawned_until_retirement_fails() {
  local out; out="$(_delivery retiring)"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" ""
  assert_eq "$(jq -r '.pidWhileRetiring' <<<"$out")" "0"
  [ "$(jq -r '.pid' <<<"$out")" != 0 ] || { echo "watcher not back after a failed retirement"; return 1; }
  assert_eq "$(jq -r '.alive' <<<"$out")" "false"
}
# A reviewer whose session_start could not arm its retirement (the receipt's
# native session, recorded by a `cel agent note` that missed its timeout on
# a loaded box) arms it at a later agent_end; once armed it is not restarted,
# and nothing re-arms after session_shutdown.
test_omp_inbox_reviewer_retirement_session_start_missed_arms_at_agent_end() {
  local out; out="$(_delivery retire-late)"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" ""
  assert_eq "$(jq -c '.starts' <<<"$out")" "[1,2,3,3,3]"
}

# OMP binds the same prepared extension factory to in-process task sessions.
# Their contexts have agent.kind="sub" and dispose emits session_shutdown;
# neither event means the native terminal's main session has shut down.
test_omp_inbox_subagent_lifecycle_cannot_stop_or_consume_the_main_inbox() {
  local d out; d="$(mktemp -d)"
  out="$(CEL_INBOX_DIR="$d" CEL_INBOX_ME=widget-orch CEL_INBOX_WS=demo CEL_INBOX_ALL_WS=0 \
    CEL_ROOT="$CEL_ROOT" CEL_INBOX_WATCH_CHECK_MS=100 CEL_INBOX_RESTART_MS=100 \
    CEL_INBOX_WAKE_MS=100 CEL_INBOX_RETRY_MS=100 HOOK="$HOOK" node --no-warnings - <<'JS'
const cp = require('node:child_process');
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
(async () => {
  const mod = await import(process.env.HOOK);
  const sent = [], childSent = [], notes = [];
  let draft = 'owner draft', writes = 0;
  const makeRuntime = (kind, output) => {
    const handlers = {};
    const pi = { on: (event, fn) => (handlers[event] ||= []).push(fn),
      sendMessage: (message, options) => output.push({ message, options }) };
    const ctx = { agent: { kind, id: kind, depth: kind === 'main' ? 0 : 1 },
      cwd: process.cwd(), hasUI: kind === 'main', isIdle: () => true,
      sessionManager: { getSessionFile: () => kind === 'main' ? '/fixture/main.jsonl' : '/fixture/main/Task.jsonl' },
      ui: { notify: message => notes.push({ kind, message }), getEditorText: () => kind === 'main' ? draft : '',
        setEditorText: () => { writes++; }, pasteToEditor: () => { writes++; } } };
    mod.default(pi);
    return { pi, fire: async event => { let result; for (const fn of handlers[event] || []) result = await fn({ type: event }, ctx); return result; } };
  };
  const main = makeRuntime('main', sent);
  await main.fire('session_start');
  const originalPid = mod.__watcherPid(main.pi);
  await sleep(1200);
  const mainExitListeners = process.listenerCount('exit');
  const child = makeRuntime('sub', childSent);
  await child.fire('session_start');
  const afterChildStart = mod.__watcherPid(main.pi);
  const childPid = mod.__watcherPid(child.pi) || 0;
  cp.execFileSync('bash', [process.env.CEL_ROOT + '/bin/cel', 'inbox', 'send', 'widget-orch', 'main-only-mail', '--workspace', 'demo'], { stdio: 'ignore' });
  const childTurn = await child.fire('before_agent_start');
  await child.fire('agent_start');
  await child.fire('agent_end');
  await child.fire('session_shutdown');
  await main.fire('agent_end'); // Ending main turns must not inherit child shutdown.
  await sleep(500); // More than four idle/retry checks, no main turn starts.
  const childAddedNoExitListener = process.listenerCount('exit') === mainExitListeners;
  const afterChildShutdown = mod.__watcherPid(main.pi) || 0;
  const beforeDraftClears = sent.length;
  const unreadWhileDraft = cp.execFileSync('bash', [process.env.CEL_ROOT + '/bin/cel', 'inbox', 'count', '--for', 'widget-orch', '--workspace', 'demo'], { encoding: 'utf8' }).trim();
  // A later watcher failure still recovers while idle after the task disposes.
  if (afterChildShutdown) process.kill(-afterChildShutdown, 'SIGKILL');
  for (let i = 0; i < 40; i++) {
    if (mod.__watcherPid(main.pi) && mod.__watcherPid(main.pi) !== afterChildShutdown) break;
    await sleep(100);
  }
  const recoveredPid = mod.__watcherPid(main.pi) || 0;
  draft = '';
  for (let i = 0; i < 40 && sent.length === 0; i++) await sleep(100);
  const mainTurn = await main.fire('before_agent_start');
  await main.fire('session_shutdown');
  await sleep(500);
  let alive = false;
  if (recoveredPid) { try { process.kill(-recoveredPid, 0); alive = true; } catch {} }
  console.log(JSON.stringify({ originalPid, afterChildStart, childPid, afterChildShutdown, recoveredPid,
    childTurn: childTurn || null, mainTurn: mainTurn || null, beforeDraftClears, unreadWhileDraft, childAddedNoExitListener,
    sent, childSent, childNotes: notes.filter(note => note.kind === 'sub').length, writes, alive }));
  process.exit(0);
})().catch(error => { console.log(JSON.stringify({ error: String(error.stack || error) })); process.exit(0); });
JS
  )"
  rm -rf "$d"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" ""
  [ "$(jq -r '.originalPid // 0' <<<"$out")" != 0 ] || { echo "main watcher never started"; return 1; }
  assert_eq "$(jq -r '.afterChildStart' <<<"$out")" "$(jq -r '.originalPid' <<<"$out")"
  assert_eq "$(jq -r '.afterChildShutdown' <<<"$out")" "$(jq -r '.originalPid' <<<"$out")"
  assert_eq "$(jq -r '.childPid' <<<"$out")" "0"
  assert_eq "$(jq -r '.childAddedNoExitListener' <<<"$out")" "true"
  assert_eq "$(jq -r '.childTurn' <<<"$out")" "null"
  assert_eq "$(jq -r '.childSent|length' <<<"$out")" "0"
  assert_eq "$(jq -r '.childNotes' <<<"$out")" "0"
  assert_eq "$(jq -r '.beforeDraftClears' <<<"$out")" "0"
  assert_eq "$(jq -r '.unreadWhileDraft' <<<"$out")" "1"
  [ "$(jq -r '.recoveredPid' <<<"$out")" != 0 ] || { echo "idle recovery stopped with the child"; return 1; }
  [ "$(jq -r '.recoveredPid' <<<"$out")" != "$(jq -r '.originalPid' <<<"$out")" ] || { echo "dead watcher was not replaced"; return 1; }
  assert_eq "$(jq -r '.sent|length' <<<"$out")" "1"
  assert_contains "$(jq -r '.sent[0].message.content' <<<"$out")" "main-only-mail"
  assert_eq "$(jq -r '.sent[0].options.triggerTurn' <<<"$out")" "true"
  assert_eq "$(jq -r '.mainTurn' <<<"$out")" "null"
  assert_eq "$(jq -r '.writes' <<<"$out")" "0"
  assert_eq "$(jq -r '.alive' <<<"$out")" "false"
}

_assert_held_then_delivered() {
  local out; out="$(_delivery "$1")"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" ""
  assert_eq "$(jq -r '.sentWhileBlocked' <<<"$out")" "0"
  assert_eq "$(jq -r '.sent|length' <<<"$out")" "1"
  assert_contains "$(_sent_text "$out")" "held-msg"
  assert_eq "$(jq -r '.turn' <<<"$out")" "null"
}
test_omp_inbox_wake_held_for_draft_lands_once_composer_clears() { _assert_held_then_delivered draft-then-clear; }
test_omp_inbox_wake_held_for_active_turn_lands_once_idle() { _assert_held_then_delivered busy-then-idle; }

test_omp_inbox_wake_without_agent_end_does_not_strand_later_mail() {
  local out; out="$(_delivery no-agent-end)"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" ""
  assert_eq "$(jq -r '.sent|length' <<<"$out")" "2"
  assert_contains "$(jq -r '.sent[1].m.content' <<<"$out")" "second"
}

# The CLI half: --workspace beside --all-workspaces adds that mailbox to the
# sweep, so a launch workspace missing from the registry is still read.
# Without --workspace nothing changes.
test_inbox_all_workspaces_with_workspace_includes_an_unregistered_one() {
  D="$(mktemp -d)"; REG="$(mktemp -d)"; mkdir -p "$REG/alpha"
  printf 'workspaces:\n  alpha:\n    path: %s\n' "$REG/alpha" > "$REG/registry.yaml"
  local c="$CEL_ROOT/bin/cel"
  CEL_INBOX_DIR="$D" CEL_REGISTRY="$REG/registry.yaml" "$c" inbox send me x1 --workspace alpha >/dev/null 2>&1
  CEL_INBOX_DIR="$D" CEL_REGISTRY="$REG/registry.yaml" "$c" inbox send me x2 --workspace loose >/dev/null 2>&1
  assert_eq "$(CEL_INBOX_DIR="$D" CEL_REGISTRY="$REG/registry.yaml" "$c" inbox count --for me --all-workspaces 2>/dev/null)" "1"
  assert_eq "$(CEL_INBOX_DIR="$D" CEL_REGISTRY="$REG/registry.yaml" "$c" inbox count --for me --all-workspaces --workspace loose 2>/dev/null)" "2"
  assert_eq "$(CEL_INBOX_DIR="$D" CEL_REGISTRY="$REG/registry.yaml" "$c" inbox count --for me --all-workspaces --workspace alpha 2>/dev/null)" "1"
  local out; out="$(CEL_INBOX_DIR="$D" CEL_REGISTRY="$REG/registry.yaml" CEL_INBOX_ME=me "$c" inbox read --all-workspaces --workspace loose 2>/dev/null)"
  assert_contains "$out" "[loose]"; assert_contains "$out" "[alpha]"
  rm -rf "$D" "$REG"
}

# A drain that FAILS (timeout, transient error) is not
# a drain that found nothing. It must leave the mail owed so the retry timer
# delivers it, rather than waiting for the next unrelated event.
test_omp_inbox_failed_drain_keeps_mail_owed_and_retries() {
  local T; T="$(mktemp -d)"; mkdir -p "$T/root/bin"
  cat > "$T/root/bin/cel" <<SH
if [ "\$2" = read ] && [ -f "$T/fail" ]; then rm -f "$T/fail"; exit 1; fi
exec bash "$CEL_ROOT/bin/cel" "\$@"
SH
  D="$T/inbox"; REG="$T/reg"; mkdir -p "$D" "$REG/alpha" "$REG/beta"
  printf 'workspaces:\n  alpha:\n    path: %s\n  beta:\n    path: %s\n' "$REG/alpha" "$REG/beta" > "$REG/registry.yaml"
  CEL_INBOX_DIR="$D" CEL_INBOX_ME=widget-orch CEL_INBOX_WS=alpha bash "$CEL_ROOT/bin/cel" inbox send widget-orch flaky-msg --workspace alpha >/dev/null 2>&1
  touch "$T/fail"
  local out; out="$(CEL_ROOT="$T/root" _omp_delivery_harness idle-backlog)"
  rm -rf "$T"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" ""
  assert_eq "$(jq -r '.sent|length' <<<"$out")" "1"
  assert_contains "$(jq -r '.sent[0].m.content' <<<"$out")" "flaky-msg"
  assert_eq "$(jq -r '.turn' <<<"$out")" "null"
}

# A WORKER identity (not an orchestrator) is woken by mail addressed
# to it and not by anyone else's - the pi worker launch sets CEL_INBOX_ME to
# its own alias.
test_inbox_hook_worker_identity_wakes_on_its_own_mail_only() {
  D="$(mktemp -d)"; REG="$(mktemp -d)"; mkdir -p "$REG/alpha" "$REG/beta"
  printf 'workspaces:\n  alpha:\n    path: %s\n  beta:\n    path: %s\n' "$REG/alpha" "$REG/beta" > "$REG/registry.yaml"
  local out; out="$(CEL_INBOX_ME=widget-wg-7-thing _omp_delivery_harness worker)"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" ""
  assert_eq "$(jq -r '.sentOthers' <<<"$out")" "0"
  assert_eq "$(jq -r '.sent|length' <<<"$out")" "1"
  assert_contains "$(_sent_text "$out")" "changes-for-worker"
  ! grep -q "for-someone-else" <<<"$(_sent_text "$out")" || { echo "woke on someone else's mail"; rm -rf "$D" "$REG"; return 1; }
  assert_eq "$(CEL_INBOX_DIR="$D" "$CEL_ROOT/bin/cel" inbox count --for widget-wg-8-other --workspace alpha)" "1"
  rm -rf "$D" "$REG"
}

# Owner mail to a BUSY orchestrator stays queued (no wake, cursor
# untouched) until the turn ends, then arrives at agent_end - carrying its
# `[<id>]` so `cel inbox receipt` can find it in the conversation. A
# non-empty composer is never written to on the way.
_omp_busy_harness() { # <inbox-dir>
  CEL_INBOX_DIR="$1" CEL_INBOX_ME=widget-orch CEL_INBOX_WS=demo CEL_ROOT="$CEL_ROOT" \
  CEL_WATCH_PARENT_POLL=1 CEL_INBOX_WAKE_MS=300 CEL_INBOX_RETRY_MS=300 HOOK="$HOOK" node --no-warnings - <<'JS'
const { execFileSync } = require('node:child_process');
(async () => {
  const handlers = {}; const sent = []; let idle = false; let draft = 'my draft'; let writes = 0;
  const pi = { on: (ev, fn) => { (handlers[ev] ||= []).push(fn); }, sendMessage: (m, o) => { sent.push({ m, o }); } };
  const ctx = { cwd: process.cwd(), hasUI: true, isIdle: () => idle,
    ui: { notify: () => {}, getEditorText: () => draft, setEditorText: () => { writes++; }, pasteToEditor: () => { writes++; } } };
  const fire = async (ev) => { for (const fn of handlers[ev] || []) await fn({ type: ev }, ctx); };
  const mod = await import(process.env.HOOK);
  mod.default(pi);
  await fire('session_start');
  await new Promise((r) => setTimeout(r, 1200));
  const id = execFileSync('bash', [process.env.CEL_ROOT + '/bin/cel', 'inbox', 'send', 'widget-orch', 'owner says hi',
    '--workspace', 'demo', '--from', 'owner', '--kind', 'owner'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim();
  await new Promise((r) => setTimeout(r, 1500));
  const busySent = sent.length;
  idle = true; // turn ended, but a draft is in the composer
  await fire('agent_end');
  await new Promise((r) => setTimeout(r, 1200));
  const draftSent = sent.length;
  draft = '';
  await fire('agent_end');
  await new Promise((r) => setTimeout(r, 1200));
  await fire('session_shutdown');
  console.log(JSON.stringify({ id, busySent, draftSent, writes, sent }));
  process.exit(0);
})().catch((e) => { console.log(JSON.stringify({ error: String(e && e.stack || e) })); process.exit(0); });
JS
}

test_omp_inbox_busy_owner_mail_waits_for_agent_end_and_carries_id() {
  local d; d="$(mktemp -d)"
  local out; out="$(_omp_busy_harness "$d")"
  rm -rf "$d"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" ""
  assert_eq "$(jq -r '.busySent' <<<"$out")" "0"
  assert_eq "$(jq -r '.draftSent' <<<"$out")" "0"
  assert_eq "$(jq -r '.writes' <<<"$out")" "0"
  assert_eq "$(jq -r '.sent|length' <<<"$out")" "1"
  local id; id="$(jq -r .id <<<"$out")"
  assert_contains "$(jq -r '.sent[0].m.content' <<<"$out")" "[$id]"
  assert_contains "$(jq -r '.sent[0].m.content' <<<"$out")" "owner says hi"
}

# IN A SANDBOX (docs/sandboxes.md "Mail"): the same hook, written there by
# cel-agent (`cel hooks write pi`), with cel-agent as its `cel` and the
# sandbox's own inbox, filled by the host's relay (`relay-in`). Host hooks
# never go in; this is the one copy cel-agent carries, byte for byte. It
# wakes an idle agent with an empty composer, once; never a busy one or one
# with a draft; and says it is watching ($CEL_ROOT/state/wake.json).
_omp_sandbox() { # -> SBX: a sandbox's /cel, with cel-agent as bin/cel
  SBX="$(mktemp -d)"
  mkdir -p "$SBX/bin" "$SBX/inbox" "$SBX/outbox"
  cp "$XDG_DATA_HOME/cel/bin/current/cel-agent" "$SBX/bin/cel"
  # Mail for the agent: the host's record, carried down as the relay carries
  # it - one relay pass per message, 0.4 s apart (a burst the watcher sees
  # as separate arrivals).
  cat > "$SBX/mail.sh" <<SH
#!/bin/bash
i=0
for m in "\$@"; do
  h="\$(mktemp -d)"
  CEL_INBOX_DIR="\$h" "$CEL_ROOT/bin/cel" inbox send widget-orch "\$m" --workspace demo --from alpha-orch >/dev/null 2>&1
  find "\$h" -name '*.jsonl' -exec cat {} + > "$SBX/batch-\$i.jsonl"
  rm -rf "\$h"; i=\$((i + 1))
done
for ((j = 0; j < i; j++)); do
  [ "\$j" = 0 ] || sleep 0.4
  "$SBX/bin/cel" relay-in --dir "$SBX/inbox" --ws demo "$SBX/batch-\$j.jsonl" >/dev/null
done
SH
  chmod +x "$SBX/mail.sh"
}
_omp_sandbox_env() { env CEL_ROOT="$SBX" CEL_IN_SANDBOX=1 CEL_INBOX_DIR="$SBX/inbox" CEL_OUTBOX_DIR="$SBX/outbox" \
  CEL_INBOX_WS=demo CEL_INBOX_ME=widget-orch CEL_WATCH_PARENT_POLL=1 "$@"; }
# <scenario: idle|draft|busy|sendfails|burst> -> JSON report. sendfails: the
# runtime refuses the first message. sendfails and burst follow the wake
# with the turn it starts (before_agent_start, agent_end) and then watch
# that nothing more is sent.
_omp_sandbox_harness() {
  _omp_sandbox_env CEL_INBOX_WAKE_MS="${WAKE_MS:-100}" CEL_INBOX_RETRY_MS=300 HOOK="$SBX/state/hooks/inbox.omp.ts" SCEN="$1" \
    node --no-warnings - <<'JS'
const { execFile } = require('node:child_process');
(async () => {
  const scen = process.env.SCEN;
  const handlers = {};
  const sent = [];
  const state = { idle: scen !== 'busy', draft: scen === 'draft' ? 'half a thought' : '' };
  const pi = {
    on: (ev, fn) => { (handlers[ev] ||= []).push(fn); },
    sendUserMessage: () => { throw new Error('typed into the composer'); },
    sendMessage: (m, o) => {
      const failed = scen === 'sendfails' && sent.length === 0;
      sent.push({ content: m.content, triggerTurn: !!(o && o.triggerTurn), failed });
      if (failed) throw new Error('the runtime refused the message');
    },
  };
  const ctx = {
    cwd: process.env.CEL_ROOT, hasUI: true, isIdle: () => state.idle,
    ui: { notify: () => {}, getEditorText: () => state.draft, setEditorText: () => { throw new Error('composer touched'); } },
  };
  const fire = async (ev, e) => { let r; for (const fn of handlers[ev] || []) { const x = await fn({ type: ev, ...e }, ctx); if (x) r = x; } return r; };
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  const until = async (ms, ok) => { for (let i = 0; i < ms / 100 && !ok(); i++) await sleep(100); };
  const mod = await import(process.env.HOOK);
  mod.default(pi);
  await fire('session_start', {});
  await sleep(1200); // the watcher must be attached
  const mail = scen === 'burst' ? ['burst one', 'burst two', 'burst three'] : ['pick up WG-9 next'];
  // Not blocking: the hook sees each arrival while the mail comes in.
  await new Promise((r) => execFile(process.env.CEL_ROOT + '/mail.sh', mail, () => r()));
  let before, turn = null;
  if (scen === 'sendfails' || scen === 'burst') {
    // The wake; after a failed send, its retry (no new mail, no turn between).
    await until(5000, () => sent.some((s) => !s.failed));
    before = sent.length;
    // The turn the wake started, and its end; then nothing more comes.
    turn = (await fire('before_agent_start', { prompt: '', systemPrompt: [] })) || null;
    await fire('agent_end', {});
    await sleep(1500);
  } else {
    await until(2500, () => sent.length > 0);
    before = sent.length;
    // The draft is sent, or the turn ends: the wake that was held back goes now.
    state.draft = ''; state.idle = true;
    await fire('agent_end', {});
    await until(3000, () => sent.length > 0);
  }
  const wake = JSON.parse(require('node:fs').readFileSync(process.env.CEL_ROOT + '/state/wake.json', 'utf8'));
  await fire('session_shutdown', {});
  console.log(JSON.stringify({ before, sent, turn, wake }));
  process.exit(0);
})().catch((e) => { console.log(JSON.stringify({ error: String(e && e.stack || e) })); process.exit(0); });
JS
}

test_omp_inbox_hook_in_a_sandbox_is_written_by_cel_agent_and_wakes_an_idle_agent_once() {
  _omp_sandbox
  local out args
  args="$(_omp_sandbox_env "$SBX/bin/cel" hooks write pi)" || { echo "cel hooks write pi failed: $args"; rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -c .args <<<"$args")" '["--extension","state/hooks/inbox.omp.ts"]' || { rm -rf "$SBX"; return 1; }
  cmp -s "$SBX/state/hooks/inbox.omp.ts" "$HOOK" || { echo "the hook cel-agent wrote is not tools/hooks/inbox.omp.ts"; rm -rf "$SBX"; return 1; }
  out="$(_omp_sandbox_harness idle)"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" "" || { rm -rf "$SBX"; return 1; }
  assert_eq "$(jq '.sent | length' <<<"$out")" 1 || { echo "$out"; rm -rf "$SBX"; return 1; }
  assert_contains "$(jq -r '.sent[0].content' <<<"$out")" "pick up WG-9 next" || { rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -r '.sent[0].triggerTurn' <<<"$out")" true || { rm -rf "$SBX"; return 1; }
  assert_eq "$(_omp_sandbox_env "$SBX/bin/cel" inbox count)" 0 || { rm -rf "$SBX"; return 1; }
  # It says it is watching, for the host's steward to see.
  assert_eq "$(jq -r .wake.state <<<"$out")" watching || { echo "$out"; rm -rf "$SBX"; return 1; }
  rm -rf "$SBX"
}

test_omp_inbox_hook_in_a_sandbox_never_wakes_over_a_draft_or_a_busy_turn() {
  local scen out
  for scen in draft busy; do
    _omp_sandbox
    _omp_sandbox_env "$SBX/bin/cel" hooks write pi >/dev/null || { echo "cel hooks write pi failed"; rm -rf "$SBX"; return 1; }
    out="$(_omp_sandbox_harness "$scen")"
    assert_eq "$(jq -r '.error // ""' <<<"$out")" "" || { rm -rf "$SBX"; return 1; }
    # Held back while the draft is there or the turn runs...
    assert_eq "$(jq -r .before <<<"$out")" 0 || { echo "$scen: woke anyway: $out"; rm -rf "$SBX"; return 1; }
    # ...then delivered once.
    assert_eq "$(jq '.sent | length' <<<"$out")" 1 || { echo "$scen: $out"; rm -rf "$SBX"; return 1; }
    rm -rf "$SBX"
  done
}

# A send the runtime refuses loses nothing: the mail stays owed and the wake
# is retried on its own (no new mail, no turn), delivering it once.
test_omp_inbox_hook_in_a_sandbox_keeps_mail_owed_after_a_failed_send_and_delivers_it_once() {
  _omp_sandbox
  local out
  _omp_sandbox_env "$SBX/bin/cel" hooks write pi >/dev/null || { echo "cel hooks write pi failed"; rm -rf "$SBX"; return 1; }
  out="$(_omp_sandbox_harness sendfails)"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" "" || { rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -c '[.sent[] | .failed]' <<<"$out")" '[true,false]' || { echo "$out"; rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -r '.sent[1].triggerTurn' <<<"$out")" true || { rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -r '.sent[1].content' <<<"$out" | grep -o 'pick up WG-9 next' | wc -l)" 1 || { echo "$out"; rm -rf "$SBX"; return 1; }
  # Not again at the turn it started, and none of it left unread.
  assert_eq "$(jq -c .turn <<<"$out")" null || { echo "$out"; rm -rf "$SBX"; return 1; }
  assert_eq "$(_omp_sandbox_env "$SBX/bin/cel" inbox count)" 0 || { rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -r .wake.state <<<"$out")" watching || { echo "$out"; rm -rf "$SBX"; return 1; }
  rm -rf "$SBX"
}

# Several messages in a row, each its own relay pass: one wake, carrying
# each once; the turn it starts and the time after bring none of it again.
test_omp_inbox_hook_in_a_sandbox_wakes_once_for_a_burst_and_drains_it_once() {
  _omp_sandbox
  local out m
  _omp_sandbox_env "$SBX/bin/cel" hooks write pi >/dev/null || { echo "cel hooks write pi failed"; rm -rf "$SBX"; return 1; }
  out="$(WAKE_MS=2000 _omp_sandbox_harness burst)"
  assert_eq "$(jq -r '.error // ""' <<<"$out")" "" || { rm -rf "$SBX"; return 1; }
  assert_eq "$(jq '.sent | length' <<<"$out")" 1 || { echo "$out"; rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -r '.sent[0].triggerTurn' <<<"$out")" true || { rm -rf "$SBX"; return 1; }
  for m in 'burst one' 'burst two' 'burst three'; do
    assert_eq "$(jq -r '.sent[0].content' <<<"$out" | grep -o "$m" | wc -l)" 1 || { echo "$m: $out"; rm -rf "$SBX"; return 1; }
  done
  assert_eq "$(jq -c .turn <<<"$out")" null || { echo "$out"; rm -rf "$SBX"; return 1; }
  assert_eq "$(_omp_sandbox_env "$SBX/bin/cel" inbox count)" 0 || { rm -rf "$SBX"; return 1; }
  rm -rf "$SBX"
}

# A TURN THAT ENDED ON AN ERROR: the in-sandbox hook reports it as error,
# with its message, so the host can tell a lost link from a turn that finished.
# A turn that ended normally still reports idle.
_omp_sandbox_turn_end() { # <agent_end messages JSON> -> the hook's report of the turn
  _omp_sandbox_env HOOK="$SBX/state/hooks/inbox.omp.ts" TURN_END="$1" node --no-warnings - <<'JS'
(async () => {
  const handlers = {};
  const pi = { on: (ev, fn) => { (handlers[ev] ||= []).push(fn); }, sendMessage: () => {}, sendUserMessage: () => {} };
  const ctx = {
    cwd: process.env.CEL_ROOT, hasUI: false, isIdle: () => true,
    ui: { notify: () => {}, getEditorText: () => '', setEditorText: () => {} },
    sessionManager: { getSessionFile: () => '' },
  };
  const fire = async (ev, e) => { for (const fn of handlers[ev] || []) await fn({ type: ev, ...e }, ctx); };
  const mod = await import(process.env.HOOK);
  mod.default(pi);
  await fire('before_agent_start', { prompt: 'carry on', systemPrompt: [] });
  await fire('agent_end', { messages: JSON.parse(process.env.TURN_END) });
  await fire('session_shutdown', {});
  process.exit(0);
})().catch((e) => { console.error(String(e && e.stack || e)); process.exit(1); });
JS
}
test_omp_inbox_hook_in_a_sandbox_reports_a_turn_that_ended_on_an_error() {
  _omp_sandbox
  _omp_sandbox_env "$SBX/bin/cel" hooks write pi >/dev/null || { echo "cel hooks write pi failed"; rm -rf "$SBX"; return 1; }
  _omp_sandbox_turn_end '[{"role":"user","content":"carry on"},{"role":"assistant","stopReason":"error","errorMessage":"Connection error.","content":[]}]' \
    || { echo "the hook failed"; rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -r .agent_status "$SBX/state/session.json")" error || { cat "$SBX/state/session.json"; rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -r .agent_error "$SBX/state/session.json")" "Connection error." || { rm -rf "$SBX"; return 1; }
  _omp_sandbox_turn_end '[{"role":"user","content":"carry on"},{"role":"assistant","stopReason":"stop","content":[]}]' \
    || { rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -r .agent_status "$SBX/state/session.json")" idle || { cat "$SBX/state/session.json"; rm -rf "$SBX"; return 1; }
  rm -rf "$SBX"
}

# A RETRIED TURN: pi retries a failed attempt by itself, and the retry starts with
# agent_start, not before_agent_start. The retry must show working, never the error
# it is retrying, so a relay never reads a turn that is being carried on as dead.
_omp_sandbox_fire() { # <event> <payload JSON> - one pi event, as the hook gets it
  _omp_sandbox_env HOOK="$SBX/state/hooks/inbox.omp.ts" EVENT="$1" PAYLOAD="$2" node --no-warnings - <<'JS'
(async () => {
  const handlers = {};
  const pi = { on: (ev, fn) => { (handlers[ev] ||= []).push(fn); }, sendMessage: () => {}, sendUserMessage: () => {} };
  const ctx = {
    cwd: process.env.CEL_ROOT, hasUI: false, isIdle: () => true,
    ui: { notify: () => {}, getEditorText: () => '', setEditorText: () => {} },
    sessionManager: { getSessionFile: () => '' },
  };
  const fire = async (ev, e) => { for (const fn of handlers[ev] || []) await fn({ type: ev, ...e }, ctx); };
  const mod = await import(process.env.HOOK);
  mod.default(pi);
  await fire(process.env.EVENT, JSON.parse(process.env.PAYLOAD));
  await fire('session_shutdown', {});
  process.exit(0);
})().catch((e) => { console.error(String(e && e.stack || e)); process.exit(1); });
JS
}
# A TURN THAT ENDS ON AN ERROR ON THE HOST, AND ITS NOTE (b303). A stub `cel` records each
# `agent note`; slow or refused error notes are the cases a missed note used to lose.
_omp_note_run() { # <stub mode: ok|slow|refuse> <dir> - one turn that ends on an error, as the hook sees it
  local mode="$1" dir="$2"
  mkdir -p "$dir/root/bin" "$dir/inbox"
  cat > "$dir/root/bin/cel" <<'SH'
#!/bin/bash
if [ "$1 $2" = 'agent note' ]; then
  if [ "$4" = error ]; then
    case "${NOTE_MODE:-ok}" in
      slow) sleep 4 ;;
      refuse) if [ ! -e "$NOTE_LOG.refused" ]; then : > "$NOTE_LOG.refused"; exit 1; fi ;;
    esac
  fi
  printf '%s\t' "$@" >> "$NOTE_LOG"; printf '\n' >> "$NOTE_LOG"
  exit 0
fi
exec bash "$REAL_CEL" "$@"
SH
  chmod +x "$dir/root/bin/cel"
  NOTE_MODE="$mode" NOTE_LOG="$dir/notes.log" CEL_ROOT="$dir/root" REAL_CEL="$CEL_ROOT/bin/cel" \
    CEL_INBOX_DIR="$dir/inbox" CEL_SESSION_BACKEND=rex CEL_INBOX_ME=widget-orch CEL_INBOX_WS=demo HOOK="$HOOK" \
    node --no-warnings - <<'JS'
const fs = require('node:fs');
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
(async () => {
  const handlers = {};
  const pi = { on: (ev, fn) => { (handlers[ev] ||= []).push(fn); }, sendMessage: () => {}, sendUserMessage: () => {} };
  const ctx = {
    cwd: process.env.CEL_ROOT, hasUI: false, isIdle: () => true,
    ui: { notify: () => {}, getEditorText: () => '', setEditorText: () => {} },
    sessionManager: { getSessionFile: () => '' },
  };
  const fire = async (ev, e) => { for (const fn of handlers[ev] || []) await fn({ type: ev, ...e }, ctx); };
  const mod = await import(process.env.HOOK);
  mod.default(pi);
  await fire('session_start', {});
  await fire('before_agent_start', { prompt: 'carry on', systemPrompt: [] });
  await fire('agent_end', { messages: [{ role: 'user', content: 'carry on' },
    { role: 'assistant', stopReason: 'error', errorMessage: 'Connection error.', content: [] }] });
  for (let i = 0; i < 150; i++) {
    const log = fs.existsSync(process.env.NOTE_LOG) ? fs.readFileSync(process.env.NOTE_LOG, 'utf8') : '';
    if (log.split('\n').some((line) => line.split('\t')[3] === 'error')) break;
    await sleep(100);
  }
  await fire('session_shutdown', {});
  process.exit(0);
})().catch((e) => { console.error(String(e && e.stack || e)); process.exit(1); });
JS
}
test_omp_host_turn_error_is_written_as_an_error_with_its_reason() {
  local dir; dir="$(mktemp -d)"
  _omp_note_run ok "$dir" || { rm -rf "$dir"; return 1; }
  assert_eq "$(awk -F'\t' '$4 == "error" { reason = $6 } END { print reason }' "$dir/notes.log")" connection || { cat "$dir/notes.log"; rm -rf "$dir"; return 1; }
  assert_eq "$(awk -F'\t' '{ state = $4 } END { print state }' "$dir/notes.log")" error || { rm -rf "$dir"; return 1; }
  rm -rf "$dir"
}
test_omp_error_note_that_takes_four_seconds_is_still_written() {
  local dir; dir="$(mktemp -d)"
  _omp_note_run slow "$dir" || { rm -rf "$dir"; return 1; }
  assert_eq "$(awk -F'\t' '{ state = $4 } END { print state }' "$dir/notes.log")" error || { cat "$dir/notes.log"; rm -rf "$dir"; return 1; }
  rm -rf "$dir"
}
test_omp_error_note_refused_once_is_tried_again_until_written() {
  local dir; dir="$(mktemp -d)"
  _omp_note_run refuse "$dir" || { rm -rf "$dir"; return 1; }
  assert_eq "$(awk -F'\t' '{ state = $4 } END { print state }' "$dir/notes.log")" error || { cat "$dir/notes.log"; rm -rf "$dir"; return 1; }
  rm -rf "$dir"
}

# ONE RUN OF OMP'S OWN TRIES (b303): every failed attempt is an agent_end; omp says a retry is coming
# with auto_retry_start, and the next attempt starts with agent_start. The failure is final at
# auto_retry_end (success false). Only the final failure counts, and core is told once for it.
# The stub cel records each call (agent note, inbox send); the hook sees only the events given.
_omp_turn_run() { # <dir> <events: JSON [[event, payload], ...]> [timer ms to fire]
  local dir="$1" events="$2" fire="${3:-}"
  mkdir -p "$dir/root/bin" "$dir/inbox"
  cat > "$dir/root/bin/cel" <<'SH'
#!/bin/bash
printf '%s\t' "$@" >> "$NOTE_LOG"; printf '\n' >> "$NOTE_LOG"
# MAIL_FROM: one message from that sender, there from the moment the run's `mail` event makes $MAIL_NOW, until it is read
row() { [ -n "${MAIL_FROM:-}" ] && [ -e "$MAIL_NOW" ] && [ ! -e "$MAIL_NOW.read" ] \
  && printf '{"id":"7","ts":"2026-12-28T09:00:00Z","kind":"status","from":"%s","message":"carry on please"}' "$MAIL_FROM"; }
case "$1 $2" in
  # COUNT_FAILS: so many counts fail once the message is there, before one answers
  'inbox count') if [ -e "$MAIL_NOW" ] && [ "$(cat "$MAIL_NOW.fails" 2>/dev/null | wc -l)" -lt "${COUNT_FAILS:-0}" ]; then
      echo x >> "$MAIL_NOW.fails"; exit 1; fi
    printf '{"items":[%s]}\n' "$(row)" ;;
  'inbox read') row && : > "$MAIL_NOW.read" ;;
  'inbox watch') if [ -n "${MAIL_FROM:-}" ]; then
      for ((i = 0; i < 300; i++)); do [ ! -e "$MAIL_NOW" ] || break; sleep 0.05; done
      echo "INBOX status from $MAIL_FROM"; exec sleep 30; fi ;;
esac
if [ "$1 $2" = 'agent note' ] && [ "$4" = error ] && [ -n "${REFUSE_ERROR:-}" ]; then exit 1; fi
exit 0
SH
  chmod +x "$dir/root/bin/cel"
  : > "$dir/notes.log"
  NOTE_LOG="$dir/notes.log" MAIL_NOW="$dir/mail-now" EVENTS="$events" FIRE_MS="$fire" CEL_ROOT="$dir/root" \
    CEL_INBOX_WAKE_MS=100 CEL_INBOX_RETRY_MS=200 \
    CEL_INBOX_DIR="$dir/inbox" CEL_SESSION_BACKEND=rex CEL_INBOX_ME=widget-orch CEL_INBOX_WS=demo HOOK="$HOOK" \
    node --no-warnings - <<'JS'
const fs = require('node:fs');
const began = Date.now();
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const timers = [];
const realSetTimeout = setTimeout;
global.setTimeout = (fn, ms, ...rest) => { const h = realSetTimeout(fn, ms, ...rest); timers.push({ fn, ms, h }); return h; };
(async () => {
  const handlers = {};
  const pi = { on: (ev, fn) => { (handlers[ev] ||= []).push(fn); }, sendUserMessage: () => {},
    sendMessage: (m) => { fs.appendFileSync(process.env.NOTE_LOG, 'SENT\t' + JSON.stringify(m.content) + '\n'); } };
  const ctx = {
    cwd: process.env.CEL_ROOT, hasUI: false, isIdle: () => true,
    ui: { notify: () => {}, setEditorText: () => {},
      getEditorText: () => (Date.now() - began < Number(process.env.DRAFT_MS || 0) ? 'half a line' : '') },
    sessionManager: { getSessionFile: () => '' },
  };
  const fire = async (ev, e) => { for (const fn of handlers[ev] || []) await fn({ type: ev, ...e }, ctx); };
  const mod = await import(process.env.HOOK);
  mod.default(pi);
  await fire('session_start', {});
  for (const [ev, e] of JSON.parse(process.env.EVENTS)) {
    if (ev === 'wait') { await sleep(e.ms); continue; }
    if (ev === 'mail') { fs.writeFileSync(process.env.MAIL_NOW, ''); await sleep(e.ms); continue; }
    await fire(ev, e); await sleep(40);
  }
  if (process.env.FIRE_MS) {
    for (let i = 0; i < 100 && !timers.some((x) => x.ms === Number(process.env.FIRE_MS)); i++) await sleep(30);
    const t = timers.filter((x) => x.ms === Number(process.env.FIRE_MS)).pop();
    if (t) t.fn();
  }
  await sleep(1200);
  await fire('session_shutdown', {});
  process.exit(0);
})().catch((e) => { console.error(String(e && e.stack || e)); process.exit(1); });
JS
}
_omp_failed_attempt() { # <message> - one agent_end that ended on an error, as omp reports it
  printf '[{"role":"user","content":"carry on"},{"role":"assistant","stopReason":"error","errorMessage":"%s","content":[]}]' "$1"
}
test_omp_retries_of_one_failed_turn_count_once_and_tell_core_once() {
  local dir err fail retry start
  dir="$(mktemp -d)"
  fail="$(_omp_failed_attempt "429 rate limit reached")"
  retry='["auto_retry_start",{"attempt":1,"maxAttempts":3,"delayMs":0,"errorMessage":"429 rate limit reached"}]'
  start='["agent_start",{}]'
  err="[[\"before_agent_start\",{\"prompt\":\"carry on\",\"systemPrompt\":[]}],[\"agent_end\",{\"messages\":$fail}],$retry,$start,[\"agent_end\",{\"messages\":$fail}],$retry,$start,[\"agent_end\",{\"messages\":$fail}],[\"auto_retry_end\",{\"success\":false,\"attempt\":3,\"finalError\":\"429 rate limit reached\"}]]"
  _omp_turn_run "$dir" "$err" || { rm -rf "$dir"; return 1; }
  assert_eq "$(awk -F'\t' '$1 == "agent" && $2 == "note" && $4 == "error" { count = $9 } END { print count }' "$dir/notes.log")" 1 || { cat "$dir/notes.log"; rm -rf "$dir"; return 1; }
  assert_eq "$(awk -F'\t' '$1 == "inbox" && $2 == "send" && $3 == "core"' "$dir/notes.log" | wc -l | tr -d ' ')" 0 || { cat "$dir/notes.log"; rm -rf "$dir"; return 1; }
  rm -rf "$dir"
}
test_omp_error_taken_back_by_a_start_is_not_counted_or_told() {
  local dir err
  dir="$(mktemp -d)"
  err="[[\"before_agent_start\",{\"prompt\":\"carry on\",\"systemPrompt\":[]}],[\"agent_end\",{\"messages\":$(_omp_failed_attempt "Connection error.")}],[\"wait\",{\"ms\":800}],[\"agent_start\",{}]]"
  _omp_turn_run "$dir" "$err" || { rm -rf "$dir"; return 1; }
  assert_eq "$(awk -F'\t' '$1 == "agent" && $2 == "note" && $4 == "error" { count = $9 } END { print count }' "$dir/notes.log")" 0 || { cat "$dir/notes.log"; rm -rf "$dir"; return 1; }
  assert_eq "$(awk -F'\t' '$1 == "agent" && $2 == "note" { state = $4 } END { print state }' "$dir/notes.log")" working || { cat "$dir/notes.log"; rm -rf "$dir"; return 1; }
  assert_eq "$(awk -F'\t' '$1 == "inbox" && $2 == "send"' "$dir/notes.log" | wc -l | tr -d ' ')" 0 || { rm -rf "$dir"; return 1; }
  rm -rf "$dir"
}
test_omp_failed_turn_with_no_retry_event_settles_after_the_table_s_settling_time() {
  local dir err
  dir="$(mktemp -d)"
  err="[[\"before_agent_start\",{\"prompt\":\"carry on\",\"systemPrompt\":[]}],[\"agent_end\",{\"messages\":$(_omp_failed_attempt "Invalid API key")}]]"
  _omp_turn_run "$dir" "$err" 120000 || { rm -rf "$dir"; return 1; }
  assert_eq "$(awk -F'\t' '$1 == "agent" && $2 == "note" && $4 == "error" { count = $9 } END { print count }' "$dir/notes.log")" 1 || { cat "$dir/notes.log"; rm -rf "$dir"; return 1; }
  assert_eq "$(awk -F'\t' '$1 == "inbox" && $2 == "send" && $3 == "core"' "$dir/notes.log" | wc -l | tr -d ' ')" 1 || { cat "$dir/notes.log"; rm -rf "$dir"; return 1; }
  rm -rf "$dir"
}
test_omp_several_failed_ends_of_a_stopping_error_count_once_and_tell_core_once() {
  local dir err fail
  dir="$(mktemp -d)"
  fail="$(_omp_failed_attempt "400 invalid_request_error: the prompt is too long")"
  err="[[\"before_agent_start\",{\"prompt\":\"carry on\",\"systemPrompt\":[]}],[\"agent_end\",{\"messages\":$fail}],[\"wait\",{\"ms\":800}],[\"agent_start\",{}],[\"agent_end\",{\"messages\":$fail}],[\"wait\",{\"ms\":800}]]"
  _omp_turn_run "$dir" "$err" 120000 || { rm -rf "$dir"; return 1; }
  assert_eq "$(awk -F'\t' '$1 == "agent" && $2 == "note" && $4 == "error" { count = $9 } END { print count }' "$dir/notes.log")" 1 || { cat "$dir/notes.log"; rm -rf "$dir"; return 1; }
  assert_eq "$(awk -F'\t' '$1 == "inbox" && $2 == "send" && $3 == "core"' "$dir/notes.log" | wc -l | tr -d ' ')" 1 || { cat "$dir/notes.log"; rm -rf "$dir"; return 1; }
  rm -rf "$dir"
}
_omp_one_failure() { # <message> [events after it] - a turn that ends on an error
  printf '[["before_agent_start",{"prompt":"carry on","systemPrompt":[]}],["agent_start",{}],["agent_end",{"messages":%s}]%s]' "$(_omp_failed_attempt "$1")" "${2:-}"
}
# THE PAUSE GROWS. The turn that fails again has made the receipt say `working`, with the count of the failures before it.
test_omp_a_second_failed_turn_in_a_row_is_the_second() {
  local dir; dir="$(mktemp -d)"
  printf '{"agent_status":"working","error_count":1,"error_since":%s}\n' "$(($(date +%s) - 900))" > "$dir/receipt.json"
  CEL_REX_RECORD="$dir/receipt.json" _omp_turn_run "$dir" "$(_omp_one_failure "Connection error.")" 120000 || { rm -rf "$dir"; return 1; }
  assert_eq "$(awk -F'\t' '$1 == "agent" && $2 == "note" && $4 == "error" { count = $9 } END { print count }' "$dir/notes.log")" 2 || { cat "$dir/notes.log"; rm -rf "$dir"; return 1; }
  assert_eq "$(grep -c "$(printf 'inbox\tsend')" "$dir/notes.log")" 0 || { echo "core was told of a passing error within the hour"; rm -rf "$dir"; return 1; }
  rm -rf "$dir"
}
test_omp_an_error_that_should_pass_and_has_not_for_an_hour_is_told_to_core_once() {
  local dir; dir="$(mktemp -d)"
  printf '{"agent_status":"working","error_count":4,"error_since":%s}\n' "$(($(date +%s) - 4000))" > "$dir/receipt.json"
  CEL_REX_RECORD="$dir/receipt.json" _omp_turn_run "$dir" "$(_omp_one_failure "Connection error.")" 120000 || { rm -rf "$dir"; return 1; }
  assert_eq "$(grep "$(printf 'inbox\tsend\tcore')" "$dir/notes.log" | grep -c 'for over an hour')" 1 || { cat "$dir/notes.log"; rm -rf "$dir"; return 1; }
  rm -rf "$dir"
}
# From the failure to its settling too, only the owner's mail wakes: any other would send it straight back in, uncounted.
test_omp_mail_right_after_a_failed_turn_waits_and_the_owners_does_not() {
  local dir from want
  for from in root owner; do
    dir="$(mktemp -d)"; want=0; [ "$from" = root ] || want=1
    MAIL_FROM="$from" _omp_turn_run "$dir" "$(_omp_one_failure "Connection error." ',["wait",{"ms":600}],["mail",{"ms":1500}]')" || { rm -rf "$dir"; return 1; }
    assert_eq "$(grep -c '^SENT' "$dir/notes.log")" "$want" || { echo "mail from $from"; cat "$dir/notes.log"; rm -rf "$dir"; return 1; }
    rm -rf "$dir"
  done
}
# A count of his mail that failed is not "none of his": it is asked again, or his word would wait for the whole pause.
test_omp_the_owners_mail_wakes_it_though_the_first_counts_failed() {
  local dir; dir="$(mktemp -d)"
  COUNT_FAILS=2 MAIL_FROM=owner _omp_turn_run "$dir" "$(_omp_one_failure "Connection error." ',["wait",{"ms":600}],["mail",{"ms":2500}]')" || { rm -rf "$dir"; return 1; }
  assert_eq "$(wc -l < "$dir/mail-now.fails" | tr -d ' ')" 2 || { rm -rf "$dir"; return 1; }
  assert_eq "$(grep -c '^SENT' "$dir/notes.log")" 1 || { cat "$dir/notes.log"; rm -rf "$dir"; return 1; }
  rm -rf "$dir"
}
# A try that comes due while the owner has a line half typed is put off, not lost.
test_omp_a_due_try_waits_for_an_empty_composer_and_still_comes() {
  local dir; dir="$(mktemp -d)"
  printf '{"agent_status":"error","agent_error":"429 rate_limit","error_count":1,"ts":%s}\n' "$(($(date +%s) - 7200))" > "$dir/receipt.json"
  DRAFT_MS=1500 CEL_REX_RECORD="$dir/receipt.json" _omp_turn_run "$dir" '[["wait",{"ms":2500}]]' || { rm -rf "$dir"; return 1; }
  assert_eq "$(grep '^SENT' "$dir/notes.log" | grep -c '429 rate_limit')" 1 || { cat "$dir/notes.log"; rm -rf "$dir"; return 1; }
  rm -rf "$dir"
}
test_omp_failed_turn_is_settled_and_written_when_python_is_missing() {
  local dir err
  dir="$(mktemp -d)"
  mkdir -p "$dir/nopy"
  printf '#!/bin/sh\nexit 127\n' > "$dir/nopy/python3"
  chmod +x "$dir/nopy/python3"
  err="[[\"before_agent_start\",{\"prompt\":\"carry on\",\"systemPrompt\":[]}],[\"agent_end\",{\"messages\":$(_omp_failed_attempt "Connection error.")}]]"
  PATH="$dir/nopy:$PATH" _omp_turn_run "$dir" "$err" 120000 || { rm -rf "$dir"; return 1; }
  assert_eq "$(awk -F'\t' '$1 == "agent" && $2 == "note" && $4 == "error" { count = $9 } END { print count }' "$dir/notes.log")" 1 || { cat "$dir/notes.log"; rm -rf "$dir"; return 1; }
  assert_eq "$(awk -F'\t' '$1 == "inbox" && $2 == "send"' "$dir/notes.log" | wc -l | tr -d ' ')" 0 || { cat "$dir/notes.log"; rm -rf "$dir"; return 1; }
  rm -rf "$dir"
}
test_omp_error_note_owed_when_the_runtime_exits_is_not_written_after_it() {
  local dir err before
  dir="$(mktemp -d)"
  err="[[\"before_agent_start\",{\"prompt\":\"carry on\",\"systemPrompt\":[]}],[\"agent_end\",{\"messages\":$(_omp_failed_attempt "Connection error.")}]]"
  REFUSE_ERROR=1 _omp_turn_run "$dir" "$err" || { rm -rf "$dir"; return 1; }
  before="$(grep -c "$(printf 'error\t')" "$dir/notes.log")"
  sleep 3
  assert_eq "$(grep -c "$(printf 'error\t')" "$dir/notes.log")" "$before" || { cat "$dir/notes.log"; rm -rf "$dir"; return 1; }
  rm -rf "$dir"
}
test_omp_newer_state_replaces_an_error_note_still_owed() {
  local dir err
  dir="$(mktemp -d)"
  err="[[\"before_agent_start\",{\"prompt\":\"carry on\",\"systemPrompt\":[]}],[\"agent_end\",{\"messages\":$(_omp_failed_attempt "Connection error.")}],[\"wait\",{\"ms\":300}],[\"agent_start\",{}]]"
  REFUSE_ERROR=1 _omp_turn_run "$dir" "$err" || { rm -rf "$dir"; return 1; }
  assert_eq "$(awk -F'\t' '$1 == "agent" && $2 == "note" { state = $4 } END { print state }' "$dir/notes.log")" working || { cat "$dir/notes.log"; rm -rf "$dir"; return 1; }
  rm -rf "$dir"
}
test_omp_inbox_hook_in_a_sandbox_shows_a_retried_turn_as_working() {
  _omp_sandbox
  _omp_sandbox_env "$SBX/bin/cel" hooks write pi >/dev/null || { echo "cel hooks write pi failed"; rm -rf "$SBX"; return 1; }
  _omp_sandbox_fire agent_end '{"messages":[{"role":"user","content":"carry on"},{"role":"assistant","stopReason":"error","errorMessage":"Connection error.","content":[]}]}' \
    || { echo "the hook failed on the error"; rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -r .agent_status "$SBX/state/session.json")" error || { cat "$SBX/state/session.json"; rm -rf "$SBX"; return 1; }
  _omp_sandbox_fire agent_start '{}' || { echo "the hook failed on the retry"; rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -r .agent_status "$SBX/state/session.json")" working || { cat "$SBX/state/session.json"; rm -rf "$SBX"; return 1; }
  _omp_sandbox_fire agent_end '{"messages":[{"role":"user","content":"carry on"},{"role":"assistant","stopReason":"stop","content":[]}]}' \
    || { rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -r .agent_status "$SBX/state/session.json")" idle || { cat "$SBX/state/session.json"; rm -rf "$SBX"; return 1; }
  rm -rf "$SBX"
}
