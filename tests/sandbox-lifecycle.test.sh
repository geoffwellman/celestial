# shellcheck shell=bash
# AN AGENT SANDBOX'S LIFECYCLE (docs/sandboxes.md "Idle, expiry and resume"):
# stopped when idle, its life extended while in use, its branches saved to
# the host before it stops or goes, kept (stopped) when they cannot be,
# resumed by mail or an attach. Against the `fake` provider, whose sandboxes
# are folders under CEL_SANDBOX_FAKE_DIR, with a fake tmux on PATH; time is
# CEL_SANDBOX_NOW for the reaper.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

_lc() { # -> T, SB, TMUXF; a fresh fake provider, a fake tmux, a box config
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  SB="$XDG_DATA_HOME/cel/sandbox"
  export CEL_SANDBOX_FAKE_DIR="$T/fake" DOCKER_HOST="unix://$T/no-docker.sock" CEL_INBOX_DIR="$T/inbox" \
    CEL_CONFIG_FILE="$T/config.yaml" TMUXF="$T/tmux"
  unset CEL_SANDBOX_FAKE_FAIL CEL_SANDBOX_NOW
  mkdir -p "$T/bin" "$TMUXF"
  # tmux in the sandbox: `new-session` runs its command in the background
  # and marks the session up. A test that writes seconds to $TMUXF/slow
  # makes `has-session` take that long: a slow runtime start after a resume.
  cat >"$T/bin/tmux" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >>"$TMUXF/tmux.log"
case "$1" in
  new-session)
    while [ $# -gt 0 ] && [ "$1" != bash ]; do shift; done
    touch "$TMUXF/agent"
    # its own session, so the pid recorded here leads everything it starts
    # (its `cel sessions wake` child too): _lc_down stops and waits for all of it.
    setsid "$@" >/dev/null 2>&1 </dev/null &
    printf '%s\n' "$!" >>"$TMUXF/pids" ;;
  has-session) [ ! -f "$TMUXF/slow" ] || sleep "$(cat "$TMUXF/slow")"; [ -f "$TMUXF/agent" ] ;;
  kill-session) rm -f "$TMUXF/agent" ;;
  attach-session) exit 0 ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$T/bin/tmux"
  # git, as the sandbox runs it: when a test has written $T/inject.sh, the
  # save's first look at a checkout's refs runs it once - activity while the
  # save is under way.
  cat >"$T/bin/git" <<SH
#!/bin/bash
if [ "\${3:-}" = for-each-ref ] && [ -f '$T/inject.sh' ] && mkdir '$T/injected' 2>/dev/null; then
  bash '$T/inject.sh' >>'$T/inject.log' 2>&1
fi
exec '$(command -v git)' "\$@"
SH
  chmod +x "$T/bin/git"
  LC_OLD_PATH="$PATH"; export PATH="$T/bin:$PATH"
}
_lc_down() {
  local p
  # The lifecycle unit is ended and waited for: until it is gone it writes
  # into $T (its log, the sandboxes it relays to). Every kill may find its
  # process already gone, which under the suite's set -e must not end the
  # test silently.
  if [ -n "${LIFE:-}" ]; then kill "$LIFE" 2>/dev/null || true; wait "$LIFE" 2>/dev/null || true; fi
  # What the unit started in a sandbox (a resume, a relay) outlives it, writes under $T and may start one more
  # launch, so every unit's session is ended before the launches are read.
  if [ -f "$T/life.pids" ]; then while read -r p; do _lc_stop_session "$p"; done <"$T/life.pids"; fi
  if [ -f "$TMUXF/pids" ]; then while read -r p; do _lc_stop_session "$p"; done <"$TMUXF/pids"; fi
  export PATH="$LC_OLD_PATH"
  unset CEL_SANDBOX_FAKE_DIR CEL_CONFIG_FILE TMUXF LIFE
  rm -rf "$T"
}
# Ends the session led by <pid> (a fake launch or a lifecycle unit, its children included) and waits until
# none of it runs. A child that outlived its launch shell was the test's flake: it
# wrote into $T while rm -rf removed it. Bounded: 10 s, then the test fails loudly.
_lc_stop_session() { # <pid of a session leader>
  local p="$1" i
  kill -TERM -- "-$p" 2>/dev/null || true
  timeout 10 tail --pid="$p" -f /dev/null 2>/dev/null || true
  for i in $(seq 1 200); do
    kill -0 -- "-$p" 2>/dev/null || return 0
    sleep 0.05
  done
  echo "launch session $p still runs after 10 s" >&2
  return 1
}
_cel() { "$CEL_ROOT/bin/cel" "$@"; }
_agent() { # [create flags...] -> an agent sandbox for w1 in demo
  _cel sandbox create --provider fake --owner w1 --workspace demo --purpose agent --agent w1 "$@" | jq -r .id
}
_field() { _cel sandbox status "$1" | jq -r ".$2"; }
_rset() { # <id> <jq filter> [jq args...] - the receipt changed as a relay or a proxy would
  local f="$SB/receipts/$1.json" q="$2"; shift 2
  jq "$@" "$q" "$f" >"$f.t" && mv "$f.t" "$f"
}
# All four idle conditions at time N: the runtime idle at its prompt with a
# fresh heartbeat, no model request for 20 minutes (no attach or exec is
# held unless a test holds one).
_idle_at() { # <id> <N>
  _rset "$1" '.session = {agent_status: "idle", ts: $n} | .wake = {state: "watching", ts: $n, seen_at: ($n - 30)}
    | .relayed_at = ($n - 30) | .last_active_at = ($n - 1200)' --argjson n "$2"
}
_reap() { CEL_SANDBOX_NOW="$1" _cel sandbox reap --once >"$T/reap.json" 2>"$T/reap.err"; }
_in() { # <id> <shell> - run in the sandbox's /cel
  _cel sandbox exec "$1" --workdir /cel -- sh -c "$2" >/dev/null
}
_git_id='git -c user.name=agent -c user.email=agent@sandbox.invalid'
_root_notes() { jq -c 'select(.to == "root" and .kind != "status")' "$T/inbox/demo.jsonl" 2>/dev/null; }
_root_status() { jq -c 'select(.to == "root" and .kind == "status")' "$T/inbox/demo.jsonl" 2>/dev/null; }
_life() {
  # its own session, as a launch's is, so _lc_down can end and wait for all it started
  setsid env CEL_SANDBOX_RELAY_SECS=0.2 CEL_SANDBOX_REAP_SECS=3600 "$@" \
    "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-lifecycle 2>>"$T/life.log" &
  LIFE=$!
  printf '%s\n' "$LIFE" >>"$T/life.pids"
}
_until() { # <shell condition> - true within 20 s, or say what never happened
  local i
  for i in $(seq 1 200); do eval "$1" && return 0; sleep 0.1; done
  echo "never happened: $1"; tail -5 "$T/life.log" 2>/dev/null; return 1
}

test_sandbox_life_idle_stop_only_when_all_four_hold() {
  _lc || return 1
  local id n
  id="$(_agent)" || { _lc_down; return 1; }
  n=$(( $(date +%s) + 1200 ))
  # Mid-turn: not idle, whatever else holds.
  _idle_at "$id" "$n"; _rset "$id" '.session.agent_status = "working"'
  _reap "$n"; assert_eq "$(_field "$id" state)" running || { cat "$T/reap.err"; _lc_down; return 1; }
  # No model call for 20 minutes is never enough alone: without a fresh
  # heartbeat it is not idle...
  _idle_at "$id" "$n"; _rset "$id" '.wake.seen_at = ($n - 1200)' --argjson n "$n"
  _reap "$n"; assert_eq "$(_field "$id" state)" running || { _lc_down; return 1; }
  _idle_at "$id" "$n"; _rset "$id" 'del(.wake)'
  _reap "$n"; assert_eq "$(_field "$id" state)" running || { _lc_down; return 1; }
  # ...nor with no turn state reported, nor with a model request 5 minutes ago.
  _idle_at "$id" "$n"; _rset "$id" 'del(.session)'
  _reap "$n"; assert_eq "$(_field "$id" state)" running || { _lc_down; return 1; }
  _idle_at "$id" "$n"; _rset "$id" '.last_active_at = ($n - 120)' --argjson n "$n"
  _reap "$n"; assert_eq "$(_field "$id" state)" running || { _lc_down; return 1; }
  # A hold whose process is gone counts for nothing; all four: stopped,
  # through the provider's stop.
  _idle_at "$id" "$n"; _rset "$id" '.life.holds = [{kind: "attach", pid: 999999, start: 1, since: 1}]'
  _reap "$n"; assert_eq "$(_field "$id" state)" stopped || { cat "$T/reap.json" "$T/reap.err"; _lc_down; return 1; }
  grep -q "^stop fake-$id" "$T/fake/calls.log" || { echo "the provider's stop was not used"; _lc_down; return 1; }
  assert_contains "$(_field "$id" note)" "stopped while idle" || { _lc_down; return 1; }
  assert_contains "$(_field "$id" note)" "(by cel)" || { _lc_down; return 1; }
  # sandbox.idle_stop_min sets the quiet time: 10 minutes, then 5, here.
  id="$(_agent)" || { _lc_down; return 1; }
  printf 'sandbox:\n  idle_stop_min: 10\n' >"$CEL_CONFIG_FILE"
  _idle_at "$id" "$n"; _rset "$id" '.last_active_at = ($n - 400)' --argjson n "$n"
  _reap "$n"; assert_eq "$(_field "$id" state)" running || { _lc_down; return 1; }
  printf 'sandbox:\n  idle_stop_min: 5\n' >"$CEL_CONFIG_FILE"
  _reap "$n"; assert_eq "$(_field "$id" state)" stopped || { cat "$T/reap.err"; _lc_down; return 1; }
  _lc_down
}

test_sandbox_life_a_long_exec_or_an_attached_client_blocks_the_idle_stop() {
  _lc || return 1
  local id n w
  id="$(_agent)" || { _lc_down; return 1; }
  n=$(( $(date +%s) + 1200 ))
  for w in exec attach; do
    _cel sandbox "$w" "$id" -- sleep 3 >/dev/null 2>&1 </dev/null &
    _until "[ \"\$(jq '.life.holds | length' '$SB/receipts/$id.json')\" = 1 ]" || { _lc_down; return 1; }
    assert_eq "$(jq -r '.life.holds[0].kind' "$SB/receipts/$id.json")" "$w" || { _lc_down; return 1; }
    _idle_at "$id" "$n"
    _reap "$n"; assert_eq "$(_field "$id" state)" running || { echo "stopped under a running $w"; _lc_down; return 1; }
    wait
    # Ended: its hold goes with it.
    assert_eq "$(jq '.life.holds // [] | length' "$SB/receipts/$id.json")" 0 || { _lc_down; return 1; }
  done
  _idle_at "$id" "$n"
  _reap "$n"; assert_eq "$(_field "$id" state)" stopped || { _lc_down; return 1; }
  _lc_down
}

# The window's terminal, as a stand-in: it runs until its keep file goes. A window
# whose terminal ends while its sandbox runs attaches again, so the window itself
# is ended here, as its owner would end it.
_window_end() { # <window pid>
  rm -f "$T/keep"
  [ -z "$1" ] || { kill "$1" 2>/dev/null; wait "$1" 2>/dev/null || true; }
}

test_sandbox_life_a_lane_at_its_prompt_with_its_window_open_idle_stops() {
  _lc || return 1
  local id n w
  id="$(_agent)" || { _lc_down; return 1; }
  n=$(( $(date +%s) + 1200 ))
  _idle_at "$id" "$n"
  # Its last activity is long ago: the window's attach must not make it active.
  _rset "$id" '.last_active_at = 1000'
  # The window as the launch runs it (--window): a terminal open until its keep file goes.
  touch "$T/keep"
  printf 'while [ -f "%s" ]; do sleep 0.2; done\n' "$T/keep" >"$T/window.sh"
  "$CEL_ROOT/bin/cel" sandbox attach "$id" --window -- sh "$T/window.sh" </dev/null >/dev/null 2>"$T/window.err" &
  w=$!
  _until "[ \"\$(jq -r '.life.holds[0].kind // \"\"' '$SB/receipts/$id.json')\" = window ]" || { _window_end "$w"; _lc_down; return 1; }
  assert_eq "$(jq -r .last_active_at "$SB/receipts/$id.json")" 1000 || { _window_end "$w"; _lc_down; return 1; }
  _reap "$n"; assert_eq "$(_field "$id" state)" stopped || { cat "$T/reap.json" "$T/reap.err"; _window_end "$w"; _lc_down; return 1; }
  grep -q "^stop fake-$id" "$T/fake/calls.log" || { echo "the provider's stop was not used"; _window_end "$w"; _lc_down; return 1; }
  _window_end "$w"
  _lc_down
}

test_sandbox_life_a_standing_window_never_resumes_a_stopped_sandbox() {
  _lc || return 1
  local id n rc=0
  id="$(_agent)" || { _lc_down; return 1; }
  n=$(( $(date +%s) + 1200 ))
  _idle_at "$id" "$n"; _reap "$n"; assert_eq "$(_field "$id" state)" stopped || { _lc_down; return 1; }
  "$CEL_ROOT/bin/cel" sandbox attach "$id" --window </dev/null >/dev/null 2>"$T/window.err" || rc=$?
  [ "$rc" != 0 ] || { echo "the window was admitted to a stopped sandbox"; _lc_down; return 1; }
  assert_contains "$(cat "$T/window.err")" "sandbox $id is stopped" || { cat "$T/window.err"; _lc_down; return 1; }
  if grep -q "^resume " "$T/fake/calls.log"; then echo "the window resumed the sandbox"; _lc_down; return 1; fi
  assert_eq "$(_field "$id" state)" stopped || { _lc_down; return 1; }
  _lc_down
}

test_sandbox_life_an_active_sandbox_gets_its_ttls_extended() {
  _lc || return 1
  local id quiet n exp tok
  id="$(_agent --ttl 20 --models m1 --max-requests 10 --max-tokens 100)" || { _lc_down; return 1; }
  quiet="$(_agent --ttl 20)" || { _lc_down; return 1; }
  exp="$(_field "$id" expires_at)"; tok="$(_field "$id" caps.token_expires_at)"
  n=$(( $(date +%s) + 120 ))
  # A model request a minute ago, under 30 minutes left: an hour more, for
  # the sandbox and its token.
  _rset "$id" '.last_active_at = ($n - 60)' --argjson n "$n"
  _reap "$n"
  assert_eq "$(_field "$id" expires_at)" "$((exp + 3600))" || { cat "$T/reap.err"; _lc_down; return 1; }
  assert_eq "$(_field "$id" caps.token_expires_at)" "$((tok + 3600))" || { _lc_down; return 1; }
  assert_eq "$(_field "$id" life.extended)" 1 || { _lc_down; return 1; }
  # More than 30 minutes left now: nothing more.
  _reap "$n"; assert_eq "$(_field "$id" expires_at)" "$((exp + 3600))" || { _lc_down; return 1; }
  # Nothing in use (no heartbeat, no request for 20 minutes): not extended.
  exp="$(_field "$quiet" expires_at)"
  _rset "$quiet" '.last_active_at = ($n - 1200)' --argjson n "$n"
  _reap "$n"; assert_eq "$(_field "$quiet" expires_at)" "$exp" || { _lc_down; return 1; }
  _lc_down
}

test_sandbox_life_expiry_with_unsaved_commits_stops_it_and_tells_root_once() {
  _lc || return 1
  local id n
  id="$(_agent)" || { _lc_down; return 1; }
  # Work with no remote and no host checkout to save it in.
  _in "$id" "git init -q -b main work && cd work && echo one >f && git add f && $_git_id commit -qm one" || { _lc_down; return 1; }
  n=$(( $(_field "$id" expires_at) + 10 ))
  _reap "$n"
  assert_eq "$(_field "$id" state)" stopped || { cat "$T/reap.json" "$T/reap.err"; _lc_down; return 1; }
  ! grep -q "^destroy fake-$id" "$T/fake/calls.log" || { echo "destroyed with work not saved"; _lc_down; return 1; }
  [ -n "$(find "$SB/saved/$id" -name '*.bundle' 2>/dev/null)" ] || { echo "no bundle kept on the host"; _lc_down; return 1; }
  _reap "$((n + 600))"
  assert_eq "$(_field "$id" state)" stopped || { _lc_down; return 1; }
  assert_eq "$(_root_notes | grep -c "$id")" 1 || { _root_notes; _lc_down; return 1; }
  assert_contains "$(_root_notes)" "work main" || { _lc_down; return 1; }
  assert_contains "$(_root_notes)" "cel sandbox destroy $id --discard" || { _lc_down; return 1; }
  _lc_down
}

test_sandbox_life_branches_are_saved_to_the_host_before_a_stop_or_a_destroy() {
  _lc || return 1
  local id n tip scratch
  git init -q -b main "$T/repo" && printf 'one\n' >"$T/repo/README" && git -C "$T/repo" add README \
    && git -C "$T/repo" commit -qm one || { _lc_down; return 1; }
  id="$(_agent --host-repo "$T/repo")" || { _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' work && cd work && git checkout -q -b feature && echo two >f && git add f && $_git_id commit -qm two" || { _lc_down; return 1; }
  _in "$id" "git init -q -b main scratch && cd scratch && echo s >s && git add s && $_git_id commit -qm s" || { _lc_down; return 1; }
  tip="$(git -C "$T/fake/fake-$id/root/cel/work" rev-parse feature)"
  scratch="$(git -C "$T/fake/fake-$id/root/cel/scratch" rev-parse main)"
  n=$(( $(date +%s) + 1200 ))
  _idle_at "$id" "$n"
  _reap "$n"
  assert_eq "$(_field "$id" state)" stopped || { cat "$T/reap.err"; _lc_down; return 1; }
  assert_eq "$(git -C "$T/repo" rev-parse "refs/cel-sandbox/$id/heads/feature")" "$tip" || { _lc_down; return 1; }
  assert_eq "$(git -C "$T/repo" rev-parse "refs/cel-sandbox/$id/checkouts/scratch/heads/main")" "$scratch" || { _lc_down; return 1; }
  # Main has nothing its remote lacks: nothing to save.
  ! git -C "$T/repo" rev-parse -q --verify "refs/cel-sandbox/$id/heads/main" >/dev/null || { echo "main was saved"; _lc_down; return 1; }
  # Nothing reached a remote.
  assert_eq "$(git -C "$T/repo" for-each-ref --format='%(refname)' refs/heads)" refs/heads/main || { _lc_down; return 1; }
  assert_eq "$(_field "$id" life.saved.complete)" true || { _lc_down; return 1; }
  # Saved, it may go.
  _cel sandbox destroy "$id" >/dev/null || { _cel sandbox status "$id"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" destroyed || { _lc_down; return 1; }
  _lc_down
}

# A save its agent could work on after is not all its work: a destroy that makes no save
# of its own says so on the receipt, and one of a sandbox that stopped by itself since
# keeps it. A stop's own save stands, discarded or not.
test_sandbox_life_a_save_the_agent_worked_on_after_never_counts_as_all_its_work() {
  _lc || return 1
  local id n rc=0 commit="echo x >>f && git add f && $_git_id commit -qm more"
  _host_repo || { _lc_down; return 1; }
  # saved while it runs, worked on, then discarded
  id="$(_agent --host-repo "$T/repo")" || { _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' work && cd work && $commit" || { _lc_down; return 1; }
  _cel sandbox save "$id" >/dev/null || { _lc_down; return 1; }
  assert_eq "$(_field "$id" life.saved.complete)" true || { _lc_down; return 1; }
  _in "$id" "cd work && $commit" || { _lc_down; return 1; }
  _cel sandbox destroy "$id" --discard >/dev/null || { _lc_down; return 1; }
  assert_eq "$(_field "$id" state) $(_field "$id" life.saved.complete)" "destroyed false" || { _lc_down; return 1; }
  assert_contains "$(_field "$id" life.saved.error)" "destroyed with --discard" || { _lc_down; return 1; }
  # saved, worked on, stopped by its provider: a destroy keeps it, stopped
  id="$(_agent --host-repo "$T/repo")" || { _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' work && cd work && $commit" && _cel sandbox save "$id" >/dev/null || { _lc_down; return 1; }
  _in "$id" "cd work && $commit" || { _lc_down; return 1; }
  _provider_stops "$id"
  _cel sandbox destroy "$id" >/dev/null 2>&1 || rc=$?
  assert_eq "$rc $(_field "$id" state)" "1 stopped" || { echo "work after its last save was destroyed"; _lc_down; return 1; }
  # stopped on its save: whole, and it stays so when it is discarded; a plain destroy of a running one saves first
  id="$(_agent --host-repo "$T/repo")" || { _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' work && cd work && $commit" || { _lc_down; return 1; }
  n=$(( $(date +%s) + 1200 )); _idle_at "$id" "$n"; _reap "$n"
  assert_eq "$(_field "$id" state) $(_field "$id" 'life.saved | [.complete, (.working // false)] | tostring')" 'stopped [true,false]' || { _lc_down; return 1; }
  _cel sandbox destroy "$id" --discard >/dev/null || { _lc_down; return 1; }
  assert_eq "$(_field "$id" state) $(_field "$id" life.saved.complete)" "destroyed true" || { _lc_down; return 1; }
  id="$(_agent --host-repo "$T/repo")" || { _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' work && cd work && $commit" || { _lc_down; return 1; }
  _cel sandbox destroy "$id" >/dev/null || { _lc_down; return 1; }
  assert_eq "$(_field "$id" state) $(_field "$id" 'life.saved | [.complete, (.working // false)] | tostring')" 'destroyed [true,false]' || { _lc_down; return 1; }
  _lc_down
}

test_sandbox_life_a_failed_save_blocks_a_destroy_but_never_a_stop() {
  _lc || return 1
  local id n rc=0 out
  mkdir -p "$T/not-a-repo"
  id="$(_agent --host-repo "$T/not-a-repo")" || { _lc_down; return 1; }
  _in "$id" "git init -q -b main work && cd work && echo one >f && git add f && $_git_id commit -qm one" || { _lc_down; return 1; }
  n=$(( $(date +%s) + 1200 ))
  _idle_at "$id" "$n"
  _reap "$n"
  assert_eq "$(_field "$id" state)" stopped || { cat "$T/reap.err"; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.saved.complete)" false || { _lc_down; return 1; }
  out="$(_cel sandbox destroy "$id" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" stopped || { _lc_down; return 1; }
  assert_contains "$out" "--discard" || { _lc_down; return 1; }
  _cel sandbox destroy "$id" --discard >/dev/null || { _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" destroyed || { _lc_down; return 1; }
  _lc_down
}

# The launch `cel agent start --sandbox` writes, as a stand-in: it says how it was
# started, and the in-sandbox wake reports.
_launch_in() { # <id>
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >>"$TMUXF/launched"\n"$CEL_ROOT/bin/cel" sessions wake $$ watching\nexec sleep 300\n' >"$T/launch.sh"
  _cel sandbox put "$1" "$T/launch.sh" /cel/state/launch.sh --mode 0755 >/dev/null
}

test_sandbox_life_mail_resumes_a_saved_idle_stop_after_rex_restore_skips_it() {
  _lc || return 1
  local id n
  id="$(_agent)" || { _lc_down; return 1; }
  _launch_in "$id" || { _lc_down; return 1; }
  n=$(( $(date +%s) + 1200 ))
  _idle_at "$id" "$n"; _reap "$n"
  jq -n --arg id "$id" '{name:"w1",sandbox:$id}' > "$T/rex.json"
  (
    source "$CEL_ROOT/lib/run.sh"
    assert_eq "$(_rex_sandbox_row "$id" | jq -r .idle_stop)" idle &&
      assert_contains "$(_rex_sandbox_hold "$T/rex.json")" 'is stopped'
  ) || { _cel sandbox status "$id"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" stopped || { _lc_down; return 1; }
  _life
  CEL_INBOX_ME=boss _cel inbox send w1 'wake after restore' --workspace demo >/dev/null 2>&1 || { _lc_down; return 1; }
  _until "[ \"\$(_field '$id' life.resume.by)\" = mail ]" || { _lc_down; return 1; }
  _lc_down
}

test_sandbox_life_mail_to_a_stopped_agent_sandbox_resumes_and_relaunches_it_and_times_it() {
  _lc || return 1
  local id
  id="$(_agent)" || { _lc_down; return 1; }
  _launch_in "$id" || { _lc_down; return 1; }
  _cel sandbox stop "$id" >/dev/null || { _lc_down; return 1; }
  _life
  CEL_INBOX_ME=boss _cel inbox send w1 'wake up and read this' --workspace demo >/dev/null 2>&1 || { _lc_down; return 1; }
  _until "[ \"\$(_field '$id' state)\" = running ]" || { _lc_down; return 1; }
  # The runtime starts again from its launch, continuing its conversation,
  # and the mail reaches it.
  _until "grep -qx -- '--continue' '$TMUXF/launched' 2>/dev/null" || { cat "$TMUXF/tmux.log"; _lc_down; return 1; }
  _until "grep -q 'wake up and read this' '$T/fake/fake-$id/root/cel/inbox/demo.jsonl' 2>/dev/null" || { _lc_down; return 1; }
  # Resume to agent-ready, recorded and shown.
  _until "[ \"\$(_field '$id' life.resume.ready_ms)\" -gt 0 ]" || { _cel sandbox status "$id"; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.resume.by)" mail || { _lc_down; return 1; }
  _cel sandbox status "$id" | jq -e '.resume_secs >= 0 and .ready_secs >= .resume_secs' >/dev/null \
    || { _cel sandbox status "$id"; _lc_down; return 1; }
  # Mail to everyone wakes no stopped sandbox; it waits for the next resume.
  _cel sandbox stop "$id" >/dev/null || { _lc_down; return 1; }
  CEL_INBOX_ME=boss _cel inbox send all 'for everyone' --workspace demo >/dev/null 2>&1 || { _lc_down; return 1; }
  sleep 2
  assert_eq "$(_field "$id" state)" stopped || { _lc_down; return 1; }
  _lc_down
}

test_sandbox_life_attach_on_a_stopped_sandbox_resumes_it_first() {
  _lc || return 1
  local id
  id="$(_agent)" || { _lc_down; return 1; }
  _launch_in "$id" || { _lc_down; return 1; }
  _cel sandbox stop "$id" >/dev/null || { _lc_down; return 1; }
  _cel sandbox attach "$id" </dev/null >/dev/null 2>"$T/attach.err" || { cat "$T/attach.err"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" running || { _lc_down; return 1; }
  assert_eq "$(_field "$id" life.resume.by)" attach || { _lc_down; return 1; }
  grep -q '^new-session .*launch.sh --continue' "$TMUXF/tmux.log" || { cat "$TMUXF/tmux.log"; _lc_down; return 1; }
  grep -q '^attach-session -t agent' "$TMUXF/tmux.log" || { _lc_down; return 1; }
  _lc_down
}

_host_repo() { # -> $T/repo, a host checkout with one commit on main
  git init -q -b main "$T/repo" && printf 'one\n' >"$T/repo/README" && git -C "$T/repo" add README \
    && git -C "$T/repo" commit -qm one
}

# Work not committed, files not tracked and a detached HEAD are saved too:
# the uncommitted state as a commit made with a temporary index (the agent's
# branch, index and refs untouched), fetched as refs/cel-sandbox/<id>/wip-<ts>;
# a detached HEAD as refs/cel-sandbox/<id>/checkouts/<checkout>/HEAD-<sha>.
test_sandbox_life_uncommitted_untracked_and_detached_work_is_saved_before_a_destroy() {
  _lc || return 1
  local id wip det before after
  _host_repo || { _lc_down; return 1; }
  id="$(_agent --host-repo "$T/repo")" || { _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' work && cd work && echo changed >README && echo new >new.txt && mkdir -p sub && echo deep >sub/x.txt" || { _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' det && cd det && git checkout -q --detach && echo d >d && git add d && $_git_id commit -qm detached" || { _lc_down; return 1; }
  det="$(git -C "$T/fake/fake-$id/root/cel/det" rev-parse HEAD)"
  before="$(git -C "$T/fake/fake-$id/root/cel/work" status --porcelain)"
  _cel sandbox save "$id" >"$T/save.json" || { cat "$T/save.json"; _lc_down; return 1; }
  wip="$(git -C "$T/repo" for-each-ref --format='%(refname)' "refs/cel-sandbox/$id/wip-*")"
  [ -n "$wip" ] || { echo "no wip ref"; git -C "$T/repo" for-each-ref; cat "$T/save.json"; _lc_down; return 1; }
  assert_eq "$(git -C "$T/repo" show "$wip:README")" changed || { _lc_down; return 1; }
  assert_eq "$(git -C "$T/repo" show "$wip:new.txt")" new || { _lc_down; return 1; }
  assert_eq "$(git -C "$T/repo" show "$wip:sub/x.txt")" deep || { _lc_down; return 1; }
  assert_eq "$(git -C "$T/repo" rev-parse "refs/cel-sandbox/$id/checkouts/det/HEAD-${det:0:12}")" "$det" || { git -C "$T/repo" for-each-ref; _lc_down; return 1; }
  # The agent's own state as it was: nothing staged, nothing committed, no
  # ref left behind.
  after="$(git -C "$T/fake/fake-$id/root/cel/work" status --porcelain)"
  assert_eq "$after" "$before" || { _lc_down; return 1; }
  assert_eq "$(git -C "$T/fake/fake-$id/root/cel/work" diff --cached --name-only)" "" || { _lc_down; return 1; }
  assert_eq "$(git -C "$T/fake/fake-$id/root/cel/work" for-each-ref | grep -vc 'refs/remotes/\|refs/heads/main')" 0 || { _lc_down; return 1; }
  # The same state again is the same snapshot: no second wip ref.
  _cel sandbox save "$id" >/dev/null || { _lc_down; return 1; }
  assert_eq "$(git -C "$T/repo" for-each-ref "refs/cel-sandbox/$id/wip-*" | wc -l)" 1 || { _lc_down; return 1; }
  # All of it saved: it may go.
  _cel sandbox destroy "$id" >/dev/null || { _cel sandbox status "$id"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" destroyed || { _lc_down; return 1; }
  _lc_down
}

# A save cut off in the middle of its bundle (the host gave up waiting on the provider, the
# exec was cut) leaves git's own <bundle>.lock in the sandbox, and the next save used to fail
# on it for good: "Unable to create ... .lock: File exists" (b169). The next save removes it,
# says so once, and saves.
test_sandbox_life_a_save_cut_off_mid_bundle_leaves_no_lock_that_stops_the_next_save() {
  _lc || return 1
  local id root lock
  _host_repo || { _lc_down; return 1; }
  id="$(_agent --host-repo "$T/repo")" || { _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' work && cd work && echo two >g && git add g && $_git_id commit -qm two" || { _lc_down; return 1; }
  root="$T/fake/fake-$id/root/cel"; lock="$root/out/cel-save/0.bundle.lock"
  # what a bundle step cut off after it made its lock leaves: a lock, and a part of a bundle in it
  mkdir -p "$root/out/cel-save" && head -c 4096 /dev/urandom >"$lock"
  _cel sandbox save "$id" >"$T/save.json" 2>"$T/save.err" || { echo "the save after a cut-off save failed:"; cat "$T/save.json" "$T/save.err"; _lc_down; return 1; }
  assert_eq "$(jq -r '.saved.complete' "$T/save.json")" true || { cat "$T/save.json"; _lc_down; return 1; }
  assert_contains "$(jq -r '.saved.notes[0] // ""' "$T/save.json")" "removed a stale save lock from " || { cat "$T/save.json"; _lc_down; return 1; }
  [ ! -e "$lock" ] || { echo "the lock is still there"; _lc_down; return 1; }
  assert_eq "$(git -C "$T/repo" rev-parse "refs/cel-sandbox/$id/heads/main")" "$(git -C "$root/work" rev-parse HEAD)" || { _lc_down; return 1; }
  # and a save with no lock about says nothing of one
  _cel sandbox save "$id" >"$T/save.json" 2>/dev/null || { _lc_down; return 1; }
  assert_eq "$(jq -r '.saved.notes // [] | length' "$T/save.json")" 0 || { cat "$T/save.json"; _lc_down; return 1; }
  _lc_down
}

# A save of this sandbox in flight: a process holding the sandbox's save lock. Held means held:
# wait (bounded) until the lock really is taken, never a fixed sleep (a loaded box may be slow to
# take it, and a save then goes through and the test is red for nothing).
_hold_save_lock() { # <root> - sets HOLDER
  local lock="$1/out/cel-save/.save.lock" i
  command -v flock >/dev/null || { echo "no flock here"; return 1; }
  mkdir -p "$1/out/cel-save"
  flock "$lock" sleep 60 & HOLDER=$!
  for i in $(seq 1 100); do flock -n "$lock" true 2>/dev/null || return 0; sleep 0.1; done
  echo "the save lock was never taken"; kill "$HOLDER" 2>/dev/null; return 1
}
# Let the holder go: its own child first (killed after its parent, the sleep is reparented and no
# longer found by its parent), then the holder. Nothing else on the box is touched.
_release_save_lock() {
  [ -z "${HOLDER:-}" ] || { pkill -P "$HOLDER" 2>/dev/null || true; kill "$HOLDER" 2>/dev/null || true; wait "$HOLDER" 2>/dev/null || true; }
  HOLDER=""
}

# A second save while one is running is refused at once, naming the lock, and leaves the
# running one alone; once that one ends, a save goes through.
test_sandbox_life_a_second_save_while_one_runs_is_refused_at_once_naming_its_lock() {
  _lc || return 1
  command -v flock >/dev/null || { echo "no flock here"; _lc_down; return 1; }
  local id root holder
  _host_repo || { _lc_down; return 1; }
  id="$(_agent --host-repo "$T/repo")" || { _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' work && cd work && echo two >g && git add g && $_git_id commit -qm two" || { _lc_down; return 1; }
  root="$T/fake/fake-$id/root/cel"
  mkdir -p "$root/out/cel-save"
  # a save in flight: it holds the sandbox's save lock
  _hold_save_lock "$root" || { _lc_down; return 1; }
  holder=$HOLDER
  local rc=0 t0 t1
  t0=$SECONDS
  _cel sandbox save "$id" >"$T/save.json" 2>/dev/null || rc=$?
  t1=$SECONDS
  assert_eq "$rc" 1 || { _release_save_lock; cat "$T/save.json"; _lc_down; return 1; }
  assert_contains "$(jq -r '.saved.error // ""' "$T/save.json")" "a save of this sandbox is already running" || { _release_save_lock; cat "$T/save.json"; _lc_down; return 1; }
  assert_contains "$(jq -r '.saved.error // ""' "$T/save.json")" "runs for up to 120s from the host's side" || { _release_save_lock; cat "$T/save.json"; _lc_down; return 1; }
  assert_contains "$(jq -r '.saved.error // ""' "$T/save.json")" "out/cel-save/.save.lock" || { _release_save_lock; _lc_down; return 1; }
  [ $((t1 - t0)) -lt 20 ] || { _release_save_lock; echo "the refusal waited $((t1 - t0))s"; _lc_down; return 1; }
  _release_save_lock
  _cel sandbox save "$id" >"$T/save.json" 2>/dev/null || { cat "$T/save.json"; _lc_down; return 1; }
  assert_eq "$(jq -r '.saved.complete' "$T/save.json")" true || { cat "$T/save.json"; _lc_down; return 1; }
  _lc_down
}

# A refused second save touches nothing of the save that is running: it holds the sandbox's
# save lock mid-save, with a snapshot of dirty work in its wip ref and its bundle in out/cel-save.
# The refused save must leave that ref and that bundle as they were (b169 review: it used to
# overwrite the one wip ref, and then delete it).
test_sandbox_life_a_refused_second_save_leaves_the_running_saves_snapshot_and_bundle() {
  _lc || return 1
  command -v flock >/dev/null || { echo "no flock here"; _lc_down; return 1; }
  local id root holder wip before bsum
  _host_repo || { _lc_down; return 1; }
  id="$(_agent --host-repo "$T/repo")" || { _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' work && cd work && echo changed >README" || { _lc_down; return 1; }
  root="$T/fake/fake-$id/root/cel"
  # the running save's state: its snapshot, held by the ref it took, and its bundle so far
  wip="$(git -C "$root/work" stash create)" || { _lc_down; return 1; }
  [ -n "$wip" ] || { echo "no snapshot commit"; _lc_down; return 1; }
  git -C "$root/work" update-ref refs/cel-save/wip "$wip" && before="$(git -C "$root/work" rev-parse refs/cel-save/wip)" || { _lc_down; return 1; }
  mkdir -p "$root/out/cel-save" && head -c 2048 /dev/urandom >"$root/out/cel-save/0.bundle"
  bsum="$(cksum <"$root/out/cel-save/0.bundle")"
  _hold_save_lock "$root" || { _lc_down; return 1; }
  holder=$HOLDER
  local rc=0
  _cel sandbox save "$id" >"$T/save.json" 2>/dev/null || rc=$?
  _release_save_lock
  assert_eq "$rc" 1 || { cat "$T/save.json"; _lc_down; return 1; }
  assert_contains "$(jq -r '.saved.error // ""' "$T/save.json")" "already running" || { cat "$T/save.json"; _lc_down; return 1; }
  assert_eq "$(git -C "$root/work" rev-parse -q --verify refs/cel-save/wip || echo gone)" "$before" || { echo "the running save's wip ref was changed or deleted"; _lc_down; return 1; }
  assert_eq "$(cksum <"$root/out/cel-save/0.bundle")" "$bsum" || { echo "the running save's bundle was touched"; _lc_down; return 1; }
  # and the refused save left no ref of its own
  assert_eq "$(git -C "$root/work" for-each-ref 'refs/cel-save/*' | wc -l)" 1 || { git -C "$root/work" for-each-ref 'refs/cel-save/*'; _lc_down; return 1; }
  _lc_down
}

# A save that removed a stale lock and then failed still says it did.
test_sandbox_life_a_save_that_removed_a_stale_lock_and_then_fails_still_says_so() {
  _lc || return 1
  local id root rc=0
  _host_repo || { _lc_down; return 1; }
  id="$(_agent --host-repo "$T/repo")" || { _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' work && cd work && echo two >g && git add g && $_git_id commit -qm two" || { _lc_down; return 1; }
  root="$T/fake/fake-$id/root/cel"
  # the lock is removed, then the bundle step fails (its file is in the way, a directory)
  mkdir -p "$root/out/cel-save/0.bundle" && head -c 512 /dev/urandom >"$root/out/cel-save/0.bundle.lock"
  _cel sandbox save "$id" >"$T/save.json" 2>/dev/null || rc=$?
  assert_eq "$rc" 1 || { cat "$T/save.json"; _lc_down; return 1; }
  assert_contains "$(jq -r '.saved.notes[0] // ""' "$T/save.json")" "removed a stale save lock from " || { cat "$T/save.json"; _lc_down; return 1; }
  _lc_down
}

# An end of life (or a destroy asked for) that finds a save of the sandbox RUNNING does not treat that as a
# failed save: it stops nothing and tells no one - stopping it would cut off the very save that holds the lock -
# and tries again on the next pass, saying so. Once the save is over, the next pass saves and destroys.
test_sandbox_life_a_destroy_that_finds_a_save_running_leaves_the_sandbox_alone_and_tries_again() {
  _lc || return 1
  local id root n head
  _host_repo || { _lc_down; return 1; }
  id="$(_agent --host-repo "$T/repo")" || { _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' work && cd work && echo two >g && git add g && $_git_id commit -qm two" || { _lc_down; return 1; }
  root="$T/fake/fake-$id/root/cel"
  # the commit the save must bring home (the box folder is gone once it is destroyed)
  head="$(git -C "$root/work" rev-parse HEAD)" || { _lc_down; return 1; }
  _hold_save_lock "$root" || { _lc_down; return 1; }
  n=$(( $(_field "$id" expires_at) + 10 ))
  _reap "$n"
  assert_eq "$(_field "$id" state)" running || { _release_save_lock; cat "$T/reap.json" "$T/reap.err"; _lc_down; return 1; }
  assert_eq "$(_root_notes | grep -c "$id" || true)" 0 || { _release_save_lock; _root_notes; _lc_down; return 1; }
  assert_contains "$(cat "$T/reap.err" "$T/reap.json")" "a save of it is running" || { _release_save_lock; cat "$T/reap.json" "$T/reap.err"; _lc_down; return 1; }
  _release_save_lock
  _reap "$n"
  assert_eq "$(_field "$id" state)" destroyed || { cat "$T/reap.json" "$T/reap.err"; _lc_down; return 1; }
  assert_eq "$(git -C "$T/repo" rev-parse "refs/cel-sandbox/$id/heads/main" 2>/dev/null || echo none)" "$head" || { echo "the saved branch is not the work's commit"; _lc_down; return 1; }
  _lc_down
}

# "A save is running" is answered only by a save that was running: a busy answer kept in the receipt
# of a sandbox that has since stopped is a sandbox stopped without a complete save - kept, root told
# (b169 review: it used to be put off for ever, never kept and never told).
test_sandbox_life_a_busy_answer_kept_in_a_stopped_sandbox_is_not_put_off() {
  _lc || return 1
  local id root n
  _host_repo || { _lc_down; return 1; }
  id="$(_agent --host-repo "$T/repo")" || { _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' work && cd work && echo two >g && git add g && $_git_id commit -qm two" || { _lc_down; return 1; }
  root="$T/fake/fake-$id/root/cel"
  _hold_save_lock "$root" || { _lc_down; return 1; }
  n=$(( $(_field "$id" expires_at) + 10 ))
  _reap "$n"
  assert_eq "$(_field "$id" state)" running || { _release_save_lock; _lc_down; return 1; }
  # it stops (idle stop, owner stop, provider stop) once the save is over, and its receipt still
  # holds the busy answer the reaper's pass recorded
  _release_save_lock
  _cel sandbox stop "$id" >/dev/null 2>&1 || { echo "stop failed"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" stopped || { _lc_down; return 1; }
  _rset "$id" '.life.saved = {at: 1, complete: false, error: "a save of it is running: a save of this sandbox is already running"} | .life.kept_at = 0'
  # a destroy asked for: its save stands at what the receipt says - not complete - so it is kept,
  # stopped, as before #708; it is not left asked-for and never answered
  local rc=0 out
  out="$(_cel sandbox destroy "$id" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" stopped || { echo "$out"; _cel sandbox status "$id" | jq -c '[.state, .life.saved]'; _lc_down; return 1; }
  _lc_down
}

# A lock held past a save's own limit (and a margin) is not a live save: the sandbox is no longer put
# off but dealt with as one whose work is not saved - stopped, kept, root told.
test_sandbox_life_a_lock_held_past_a_saves_limit_stops_putting_the_destroy_off() {
  _lc || return 1
  local id root n
  _host_repo || { _lc_down; return 1; }
  id="$(_agent --host-repo "$T/repo")" || { _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' work && cd work && echo two >g && git add g && $_git_id commit -qm two" || { _lc_down; return 1; }
  root="$T/fake/fake-$id/root/cel"
  _hold_save_lock "$root" || { _lc_down; return 1; }
  n=$(( $(_field "$id" expires_at) + 10 ))
  _reap "$n"
  assert_eq "$(_field "$id" state)" running || { _release_save_lock; _lc_down; return 1; }
  _reap "$(( n + 60 ))"
  assert_eq "$(_field "$id" state)" running || { _release_save_lock; echo "put off within the bound, expected"; _lc_down; return 1; }
  _reap "$(( n + 1000 ))"
  assert_eq "$(_field "$id" state)" stopped || { _release_save_lock; cat "$T/reap.json" "$T/reap.err"; _lc_down; return 1; }
  assert_contains "$(cat "$T/reap.err")" "not a live save" || { _release_save_lock; cat "$T/reap.err"; _lc_down; return 1; }
  assert_eq "$(_root_notes | grep -c "$id" || true)" 1 || { _release_save_lock; _lc_down; return 1; }
  _release_save_lock
  _lc_down
}

# The bound on putting an end of life off runs from the first busy answer of THAT end of life. Once
# the sandbox's life is extended past now, an earlier put-off is over: at its next end of life, a
# save running then is put off again, not taken as over the bound at once and cut off
# (b169 review 3: busy_since outlived an extended life, and the next end of life stopped the
# sandbox mid-save, the #699 bug again).
test_sandbox_life_an_extended_life_starts_the_put_off_bound_afresh() {
  _lc || return 1
  local id root n m
  _host_repo || { _lc_down; return 1; }
  id="$(_agent --host-repo "$T/repo")" || { _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' work && cd work && echo two >g && git add g && $_git_id commit -qm two" || { _lc_down; return 1; }
  root="$T/fake/fake-$id/root/cel"
  _hold_save_lock "$root" || { _lc_down; return 1; }
  n=$(( $(_field "$id" expires_at) + 10 ))
  _reap "$n"
  assert_eq "$(_field "$id" state)" running || { _release_save_lock; cat "$T/reap.json" "$T/reap.err"; _lc_down; return 1; }
  [ "$(_cel sandbox status "$id" | jq -r '.life.busy_since // 0')" != 0 ] || { _release_save_lock; echo "the first busy answer was not recorded"; _lc_down; return 1; }
  _release_save_lock
  # its life is extended a day on, as agentlife::extend writes it; a quiet pass before the new end
  m=$(( n + 86400 ))
  _rset "$id" ".expires_at = $m"
  _reap "$(( n + 60 ))"
  assert_eq "$(_field "$id" state)" running || { cat "$T/reap.json" "$T/reap.err"; _lc_down; return 1; }
  assert_eq "$(_cel sandbox status "$id" | jq -r '.life.busy_since // 0')" 0 || { echo "busy_since outlived the extended life"; _lc_down; return 1; }
  # the next end of life finds a save running: put off again, not stopped as over the bound
  _hold_save_lock "$root" || { _lc_down; return 1; }
  _reap "$(( m + 10 ))"
  assert_eq "$(_field "$id" state)" running || { _release_save_lock; cat "$T/reap.json" "$T/reap.err"; _lc_down; return 1; }
  assert_eq "$(_root_notes | grep -c "$id" || true)" 0 || { _release_save_lock; _root_notes; _lc_down; return 1; }
  _release_save_lock
  _reap "$(( m + 10 ))"
  assert_eq "$(_field "$id" state)" destroyed || { cat "$T/reap.json" "$T/reap.err"; _lc_down; return 1; }
  _lc_down
}

# An explicit destroy of a running sandbox whose save is running is put off, not failed: it says so,
# exits 75 (not destroyed YET), the destroy stays asked for, and the next pass after the save destroys it.
test_sandbox_life_a_destroy_asked_while_a_save_runs_says_it_is_put_off() {
  _lc || return 1
  local id root rc=0 out
  _host_repo || { _lc_down; return 1; }
  id="$(_agent --host-repo "$T/repo")" || { _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' work && cd work && echo two >g && git add g && $_git_id commit -qm two" || { _lc_down; return 1; }
  root="$T/fake/fake-$id/root/cel"
  _hold_save_lock "$root" || { _lc_down; return 1; }
  out="$(_cel sandbox destroy "$id" 2>&1 >/dev/null)" || rc=$?
  assert_eq "$rc" 75 || { _release_save_lock; echo "$out"; _lc_down; return 1; }
  assert_contains "$out" "is not destroyed yet: a save of it is running" || { _release_save_lock; echo "$out"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" destroy_requested || { _release_save_lock; _lc_down; return 1; }
  _release_save_lock
  _reap "$(date +%s)"
  assert_eq "$(_field "$id" state)" destroyed || { cat "$T/reap.json" "$T/reap.err"; _lc_down; return 1; }
  _lc_down
}

# "Put off" is what THIS pass found, never a stamp an earlier pass left: after an earlier put-off, a
# destroy whose save is complete and whose provider destroy then fails says the provider's error and
# exits 1 - not "a save of it is running" and 75 - and the stamp is cleared (b169 review 4).
test_sandbox_life_an_earlier_put_off_does_not_mask_a_destroy_that_fails() {
  _lc || return 1
  local id root n rc=0 out
  _host_repo || { _lc_down; return 1; }
  id="$(_agent --host-repo "$T/repo")" || { _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' work && cd work && echo two >g && git add g && $_git_id commit -qm two" || { _lc_down; return 1; }
  root="$T/fake/fake-$id/root/cel"
  _hold_save_lock "$root" || { _lc_down; return 1; }
  n=$(( $(_field "$id" expires_at) + 10 ))
  _reap "$n"
  assert_eq "$(_field "$id" state)" running || { _release_save_lock; cat "$T/reap.json" "$T/reap.err"; _lc_down; return 1; }
  _release_save_lock
  out="$(CEL_SANDBOX_FAKE_FAIL=destroy _cel sandbox destroy "$id" 2>&1 >/dev/null)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; _lc_down; return 1; }
  assert_contains "$out" "destroy failed (injected)" || { echo "$out"; _lc_down; return 1; }
  case "$out" in *"a save of it is running"*) echo "an earlier put-off masked the failure: $out"; _lc_down; return 1 ;; esac
  assert_eq "$(_cel sandbox status "$id" | jq -r '.life.busy_since // 0')" 0 || { echo "busy_since outlived a complete save"; _lc_down; return 1; }
  _lc_down
}

# Uncommitted work that is not saved blocks every destroy: the end of life
# (stopped, kept, root told) and an explicit one; only --discard goes on. A
# work tree past the snapshot's bound is not saved either.
test_sandbox_life_uncommitted_work_not_saved_blocks_every_destroy() {
  _lc || return 1
  local id n rc=0 out
  id="$(_agent)" || { _lc_down; return 1; }
  _in "$id" "git init -q -b main work && cd work && echo one >f && git add f && $_git_id commit -qm one && git update-ref refs/remotes/origin/main HEAD && echo two >f" || { _lc_down; return 1; }
  n=$(( $(_field "$id" expires_at) + 10 ))
  _reap "$n"
  assert_eq "$(_field "$id" state)" stopped || { cat "$T/reap.json" "$T/reap.err"; _lc_down; return 1; }
  assert_eq "$(_root_notes | grep -c "$id")" 1 || { _root_notes; _lc_down; return 1; }
  assert_contains "$(_root_notes)" "uncommitted" || { _root_notes; _lc_down; return 1; }
  out="$(_cel sandbox destroy "$id" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" stopped || { _lc_down; return 1; }
  _cel sandbox destroy "$id" --discard >/dev/null || { _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" destroyed || { _lc_down; return 1; }
  # Bounded: more changed files than the snapshot takes is not saved.
  _host_repo || { _lc_down; return 1; }
  id="$(_agent --host-repo "$T/repo")" || { _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' work && cd work && echo a >a && echo b >b && echo c >c" || { _lc_down; return 1; }
  rc=0; out="$(CEL_SANDBOX_WIP_FILES_MAX=2 _cel sandbox destroy "$id" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" stopped || { _lc_down; return 1; }
  _lc_down
}

# A hard maximum lifetime (sandbox.max_lifetime_days, 7): extensions never
# pass it, and past it a sandbox in use is stopped and kept - never
# destroyed - root told once, and nothing resumes it.
test_sandbox_life_a_maximum_lifetime_stops_it_and_never_destroys_it() {
  _lc || return 1
  local id n made rc=0 out
  id="$(_agent --ttl 20)" || { _lc_down; return 1; }
  n=$(( $(date +%s) + 120 ))
  made=$(( n - 7 * 86400 + 600 ))
  # In use, near its end, 10 minutes short of 7 days old: extended to the
  # maximum, no further.
  _rset "$id" '.created_at = $m | .expires_at = ($n + 60) | .last_active_at = ($n - 60)' --argjson n "$n" --argjson m "$made"
  _reap "$n"
  assert_eq "$(_field "$id" expires_at)" "$((made + 7 * 86400))" || { cat "$T/reap.err"; _lc_down; return 1; }
  # Past it, still in use: stopped, kept, root told once.
  _rset "$id" '.last_active_at = ($n - 60)' --argjson n "$((n + 700))"
  _reap "$((n + 700))"
  assert_eq "$(_field "$id" state)" stopped || { cat "$T/reap.json" "$T/reap.err"; _lc_down; return 1; }
  _reap "$((n + 7200))"
  _reap "$((n + 86400))"
  assert_eq "$(_field "$id" state)" stopped || { _lc_down; return 1; }
  ! grep -q "^destroy fake-$id" "$T/fake/calls.log" || { echo "destroyed past its maximum lifetime"; _lc_down; return 1; }
  assert_eq "$(_root_notes | grep -c "$id")" 1 || { _root_notes; _lc_down; return 1; }
  assert_contains "$(_root_notes)" "maximum lifetime" || { _lc_down; return 1; }
  # Nothing resumes it: not an attach.
  out="$(_cel sandbox attach "$id" </dev/null 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; _lc_down; return 1; }
  assert_contains "$out" "maximum lifetime" || { _lc_down; return 1; }
  # The owner's explicit destroy still goes (its work saved: nothing in it).
  _cel sandbox destroy "$id" >/dev/null || { _lc_down; return 1; }
  # sandbox.max_lifetime_days sets it: 1 day here.
  printf 'sandbox:\n  max_lifetime_days: 1\n' >"$CEL_CONFIG_FILE"
  id="$(_agent)" || { _lc_down; return 1; }
  _rset "$id" '.created_at = ($n - 86400 - 10) | .last_active_at = ($n - 60)' --argjson n "$n"
  _reap "$n"
  assert_eq "$(_field "$id" state)" stopped || { cat "$T/reap.err"; _lc_down; return 1; }
  _lc_down
}

# The idle stop is decided again after the save, which takes a while: any
# activity during it - a model request, an attach, an exec, the runtime
# going busy - and the sandbox is not stopped.
test_sandbox_life_activity_during_the_save_aborts_the_idle_stop() {
  _lc || return 1
  local id n what f host_cel="$XDG_DATA_HOME/cel/bin/current/cel"
  _host_repo || { _lc_down; return 1; }
  n=$(( $(date +%s) + 1200 ))
  for what in request attach exec busy; do
    id="$(_agent --host-repo "$T/repo")" || { _lc_down; return 1; }
    _in "$id" "git clone -q '$T/repo' work && cd work && git checkout -q -b feature && echo two >f && git add f && $_git_id commit -qm two" || { _lc_down; return 1; }
    f="$SB/receipts/$id.json"
    case "$what" in
      request) printf 'jq ".last_active_at = %s" %q >%q.t && mv %q.t %q\n' "$n" "$f" "$f" "$f" "$f" >"$T/inject.sh" ;;
      busy) printf 'jq ".session.agent_status = \\"working\\"" %q >%q.t && mv %q.t %q\n' "$f" "$f" "$f" "$f" >"$T/inject.sh" ;;
      *) printf 'env -u CEL_ROOT %q sandbox %s %q -- sleep 5 >/dev/null 2>&1 </dev/null &\nfor i in $(seq 1 50); do [ "$(jq ".life.holds | length" %q)" = 1 ] && exit 0; sleep 0.1; done\n' \
           "$host_cel" "$what" "$id" "$f" >"$T/inject.sh" ;;
    esac
    rmdir "$T/injected" 2>/dev/null || true
    _idle_at "$id" "$n"
    _reap "$n"
    [ -d "$T/injected" ] || { echo "$what: the save never ran"; _lc_down; return 1; }
    assert_eq "$(_field "$id" state)" running || { echo "$what during the save, and it was stopped"; cat "$T/inject.log" "$T/reap.err"; _lc_down; return 1; }
    # The save itself happened.
    git -C "$T/repo" rev-parse -q --verify "refs/cel-sandbox/$id/heads/feature" >/dev/null || { echo "$what: not saved"; _lc_down; return 1; }
    wait
  done
  # Nothing during the save: stopped.
  rm -f "$T/inject.sh"
  _idle_at "$id" "$n"
  _reap "$n"
  assert_eq "$(_field "$id" state)" stopped || { cat "$T/reap.err"; _lc_down; return 1; }
  _lc_down
}

# Saved refs keep git's namespaces apart: a branch named tags/x and a tag
# named x are two refs on the host, never one.
test_sandbox_life_saved_refs_keep_branches_and_tags_apart() {
  _lc || return 1
  local id b t
  _host_repo || { _lc_down; return 1; }
  id="$(_agent --host-repo "$T/repo")" || { _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' work && cd work && git checkout -q -b tags/x && echo b >f && git add f && $_git_id commit -qm b && git checkout -q main && echo t >g && git add g && $_git_id commit -qm t && git tag x && git reset -q --hard origin/main" || { _lc_down; return 1; }
  b="$(_cel sandbox exec "$id" --workdir /cel -- sh -c 'cd work && git rev-parse refs/heads/tags/x' | jq -r .stdout | tr -d '\n')" || { _lc_down; return 1; }
  t="$(_cel sandbox exec "$id" --workdir /cel -- sh -c 'cd work && git rev-parse refs/tags/x' | jq -r .stdout | tr -d '\n')" || { _lc_down; return 1; }
  [ -n "$b" ] && [ "$b" != "$t" ] || { echo "setup: $b $t"; _lc_down; return 1; }
  _cel sandbox stop "$id" >/dev/null 2>"$T/stop.err" || { cat "$T/stop.err"; _lc_down; return 1; }
  assert_eq "$(git -C "$T/repo" rev-parse -q --verify "refs/cel-sandbox/$id/heads/tags/x")" "$b" || { git -C "$T/repo" for-each-ref; _lc_down; return 1; }
  assert_eq "$(git -C "$T/repo" rev-parse -q --verify "refs/cel-sandbox/$id/tags/x")" "$t" || { git -C "$T/repo" for-each-ref; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.saved.complete)" true || { _cel sandbox status "$id"; _lc_down; return 1; }
  _lc_down
}

# A destroy refused for unsaved work keeps the sandbox stopped for it: mail
# and an attach do not resume it; an explicit resume does, and --discard
# still destroys.
test_sandbox_life_a_refused_destroy_keeps_it_from_mail_and_attach() {
  _lc || return 1
  local id rc=0 out
  id="$(_agent)" || { echo "no sandbox was made"; _lc_down; return 1; }
  _launch_in "$id" || { echo "the launch could not be put in"; _lc_down; return 1; }
  out="$(_cel sandbox exec "$id" --workdir /cel -- sh -c "git init -q -b main work && cd work && echo one >f && git add f && $_git_id commit -qm one && git update-ref refs/remotes/origin/main HEAD && echo two >f")" \
    || { echo "the checkout was not made: $out"; _lc_down; return 1; }
  rc=0; out="$(_cel sandbox destroy "$id" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "a destroy with unsaved work: $out"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" stopped || { echo "after the refused destroy"; _lc_down; return 1; }
  _life
  out="$(CEL_INBOX_ME=boss _cel inbox send w1 'are you there' --workspace demo 2>&1)" \
    || { echo "the mail was not sent: $out"; _lc_down; return 1; }
  sleep 2
  assert_eq "$(_field "$id" state)" stopped || { echo "mail resumed a sandbox kept for its work"; _lc_down; return 1; }
  rc=0; out="$(_cel sandbox attach "$id" </dev/null 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an attach resumed a sandbox kept for its work"; _lc_down; return 1; }
  assert_contains "$out" "cel sandbox resume $id" || { echo "what the refused attach said"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" stopped || { echo "after the refused attach"; _lc_down; return 1; }
  out="$(_cel sandbox resume "$id" 2>&1)" || { echo "the explicit resume failed: $out"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" running || { echo "after the explicit resume"; _lc_down; return 1; }
  out="$(_cel sandbox destroy "$id" --discard 2>&1)" || { echo "destroy --discard failed: $out"; tail -5 "$T/life.log"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" destroyed || { echo "after destroy --discard"; _lc_down; return 1; }
  _lc_down
}

# Mail the relay cannot carry down wakes the sandbox once, not in a loop
# (resume, idle, stop, resume): a stopped sandbox is woken only for mail
# newer than its last wake - even by a lifecycle unit that restarted.
test_sandbox_life_mail_the_relay_cannot_carry_wakes_it_once() {
  _lc || return 1
  local id b
  id="$(_agent)" || { _lc_down; return 1; }
  _launch_in "$id" || { _lc_down; return 1; }
  # The sandbox's cel-agent refuses the relay: the mail stays waiting.
  b="$T/fake/fake-$id/root/cel/bin/cel"
  mv "$b" "$b.real" && printf '#!/bin/bash\ncase "$1" in relay*) exit 1 ;; esac\nexec "$0.real" "$@"\n' >"$b" && chmod +x "$b" || { _lc_down; return 1; }
  _cel sandbox stop "$id" >/dev/null || { _lc_down; return 1; }
  _life
  CEL_INBOX_ME=boss _cel inbox send w1 'one' --workspace demo >/dev/null 2>&1 || { _lc_down; return 1; }
  _until "[ \"\$(_field '$id' state)\" = running ]" || { _lc_down; return 1; }
  _cel sandbox stop "$id" >/dev/null || { _lc_down; return 1; }
  kill "$LIFE"; wait "$LIFE" 2>/dev/null || true; _life
  sleep 2
  assert_eq "$(_field "$id" state)" stopped || { echo "woken again for the same mail"; _lc_down; return 1; }
  assert_eq "$(grep -c '^resume ' "$T/fake/calls.log")" 1 || { _lc_down; return 1; }
  # Newer mail wakes it again.
  CEL_INBOX_ME=boss _cel inbox send w1 'two' --workspace demo >/dev/null 2>&1 || { _lc_down; return 1; }
  _until "[ \"\$(_field '$id' state)\" = running ]" || { _lc_down; return 1; }
  assert_eq "$(grep -c '^resume ' "$T/fake/calls.log")" 2 || { _lc_down; return 1; }
  _lc_down
}

# A mail wake that fails is tried again later and later; after three
# failures root is told, once. A wake that works ends it.
test_sandbox_life_failed_mail_wakes_back_off_and_tell_root_once() {
  _lc || return 1
  local id
  id="$(_agent)" || { _lc_down; return 1; }
  _launch_in "$id" || { _lc_down; return 1; }
  _cel sandbox stop "$id" >/dev/null || { _lc_down; return 1; }
  _life CEL_SANDBOX_FAKE_FAIL=resume CEL_SANDBOX_WAKE_RETRY_SECS=1
  CEL_INBOX_ME=boss _cel inbox send w1 'wake' --workspace demo >/dev/null 2>&1 || { _lc_down; return 1; }
  _until "[ \"\$(_root_notes | grep -c '$id')\" = 1 ]" || { _lc_down; return 1; }
  assert_contains "$(_root_notes)" "did not resume" || { _root_notes; _lc_down; return 1; }
  # Backed off: a try, then one a second later, two, four - not one a look.
  [ "$(grep -c '^resume ' "$T/fake/calls.log")" -le 4 ] || { grep -c '^resume ' "$T/fake/calls.log"; _lc_down; return 1; }
  sleep 3
  assert_eq "$(_root_notes | grep -c "$id")" 1 || { _root_notes; _lc_down; return 1; }
  # The wake that works: its runtime is slow to start, as on a loaded box.
  # The receipt says running and no failures in one write - never running
  # with the failures of the wakes before it.
  echo 2 >"$TMUXF/slow"
  kill "$LIFE"; wait "$LIFE" 2>/dev/null || true; _life CEL_SANDBOX_WAKE_RETRY_SECS=1
  _until "[ \"\$(_field '$id' state)\" = running ]" || { _lc_down; return 1; }
  assert_eq "$(_field "$id" life.wake_failures)" null || { echo "running, with its failed wakes still counted"; _lc_down; return 1; }
  _until "[ \"\$(_field '$id' life.woke_for)\" != null ]" || { _lc_down; return 1; }
  rm -f "$TMUXF/slow"
  _lc_down
}

# An attach and a mail wake at once resume the sandbox once: the second
# waits for the first and joins it.
test_sandbox_life_an_attach_and_a_mail_wake_resume_it_once() {
  _lc || return 1
  local id rc=0
  id="$(_agent)" || { _lc_down; return 1; }
  _launch_in "$id" || { _lc_down; return 1; }
  _cel sandbox stop "$id" >/dev/null || { _lc_down; return 1; }
  _life CEL_SANDBOX_FAKE_RESUME_SECS=2
  CEL_INBOX_ME=boss _cel inbox send w1 'wake' --workspace demo >/dev/null 2>&1 || { _lc_down; return 1; }
  sleep 0.5
  CEL_SANDBOX_FAKE_RESUME_SECS=2 _cel sandbox attach "$id" </dev/null >/dev/null 2>"$T/attach.err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/attach.err"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" running || { _lc_down; return 1; }
  sleep 3
  assert_eq "$(grep -c '^resume ' "$T/fake/calls.log")" 1 || { cat "$T/fake/calls.log"; _lc_down; return 1; }
  assert_eq "$(grep -c '^new-session' "$TMUXF/tmux.log")" 1 || { cat "$TMUXF/tmux.log"; _lc_down; return 1; }
  grep -q '^attach-session -t agent' "$TMUXF/tmux.log" || { _lc_down; return 1; }
  _lc_down
}

# The provider stops a sandbox on its own (its idle backstop, its
# dashboard): the receipt is told so (stopped, by whom and when), root and
# the sandbox's owner are told once - not every look - and the relay and the
# model link stop asking a stopped sandbox for anything.
_provider_stops() { # <id> - the fake provider stops it on its own
  local m="$T/fake/fake-$1/meta.json"
  jq '.state = "stopped"' "$m" >"$m.t" && mv "$m.t" "$m"
}
_asks() { grep -cE "^(exec|put|get|link) fake-$1 " "$T/fake/calls.log"; }
_notes_to() { jq -c --arg to "$1" 'select(.to == $to)' "$T/inbox/demo.jsonl" 2>/dev/null; }

test_sandbox_life_a_sandbox_its_provider_stopped_is_recorded_once_and_left_alone() {
  _lc || return 1
  local id n1 n2
  id="$(_cel sandbox create --provider fake --owner boss --workspace demo --purpose agent --agent w1 \
    --models m1 --max-requests 10 --max-tokens 100 | jq -r .id)" || { _lc_down; return 1; }
  _launch_in "$id" || { _lc_down; return 1; }
  _life
  _until "[ \"\$(_asks '$id')\" -gt 4 ]" || { _lc_down; return 1; }
  _provider_stops "$id"
  _until "[ \"\$(_field '$id' state)\" = stopped ]" || { _lc_down; return 1; }
  assert_eq "$(_field "$id" life.provider_stop.by)" fake || { _cel sandbox status "$id"; _lc_down; return 1; }
  [ "$(_field "$id" life.provider_stop.at)" -gt 0 ] || { _lc_down; return 1; }
  assert_contains "$(_field "$id" note)" "stopped by fake" || { _lc_down; return 1; }
  # Left alone: over 15 looks of the relay, at most a straggler.
  sleep 0.5; n1="$(_asks "$id")"
  sleep 3; n2="$(_asks "$id")"
  [ "$n2" -le $(( n1 + 1 )) ] || { echo "asked a stopped sandbox $(( n2 - n1 )) more times"; tail -5 "$T/life.log"; _lc_down; return 1; }
  # Said once, to root and to its owner; never to the agent (mail to it
  # would resume it).
  _reap "$(date +%s)"
  sleep 1
  assert_eq "$(_root_notes | grep -c "$id")" 1 || { _root_notes; _lc_down; return 1; }
  assert_eq "$(_notes_to boss | grep -c "$id")" 1 || { _notes_to boss; _lc_down; return 1; }
  assert_contains "$(_root_notes)" "stays stopped until the owner resumes it" || { _lc_down; return 1; }
  assert_eq "$(_notes_to w1 | grep -c .)" 0 || { _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" stopped || { _lc_down; return 1; }
  _lc_down
}

_human() { # <cel args...> - cel from a terminal with no agent's marks: the owner at his own shell
  env -u CEL_ROLE -u CEL_INBOX_ME -u CEL_SESSION_ID -u CEL_SANDBOX_ID -u CEL_AGENT_NAME -u CEL_AGENT_PID \
    -u CLAUDECODE -u OMPCODE -u PI_SESSION_ID -u CODEX_SANDBOX \
    script -qec "$(printf '%q ' "$CEL_ROOT/bin/cel" "$@")" /dev/null </dev/null
}

# A sandbox its provider stopped on its own is the owner's stop: nothing
# resumes it - mail to its agent waits, an attach and `cel sandbox resume`
# from an agent or a unit are refused - until the owner resumes it from his
# own shell. Then the mail that waited is carried down.
test_sandbox_life_a_sandbox_its_provider_stopped_stays_stopped_until_the_owner_resumes_it() {
  _lc || return 1
  local id rc out
  id="$(_agent)" || { _lc_down; return 1; }
  _launch_in "$id" || { _lc_down; return 1; }
  _life
  _until "[ \"\$(_asks '$id')\" -gt 4 ]" || { _lc_down; return 1; }
  _provider_stops "$id"
  _until "[ \"\$(_field '$id' state)\" = stopped ]" || { _lc_down; return 1; }
  CEL_INBOX_ME=boss _cel inbox send w1 'are you there' --workspace demo >/dev/null 2>&1 || { _lc_down; return 1; }
  sleep 2
  assert_eq "$(_field "$id" state)" stopped || { echo "mail resumed a sandbox its provider stopped"; _lc_down; return 1; }
  assert_eq "$(grep -c '^resume ' "$T/fake/calls.log")" 0 || { _lc_down; return 1; }
  grep -q 'are you there' "$T/inbox/demo.jsonl" || { echo "the mail did not queue"; _lc_down; return 1; }
  rc=0; out="$(_cel sandbox attach "$id" </dev/null 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an attach resumed it"; _lc_down; return 1; }
  assert_contains "$out" "until the owner resumes it" || { _lc_down; return 1; }
  rc=0; out="$(_cel sandbox resume "$id" </dev/null 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a resume from no terminal resumed it"; _lc_down; return 1; }
  assert_contains "$out" "until the owner resumes it" || { _lc_down; return 1; }
  rc=0; out="$(CEL_ROLE=core script -qec "$CEL_ROOT/bin/cel sandbox resume $id" /dev/null </dev/null 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an agent's resume resumed it"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" stopped || { _lc_down; return 1; }
  # The owner, at his own shell, saying so.
  rc=0; _human sandbox resume "$id" >"$T/human.out" 2>&1 || rc=$?
  [ "$rc" != 0 ] || { echo "a resume without --owner resumed it"; _lc_down; return 1; }
  assert_contains "$(cat "$T/human.out")" "--owner" || { _lc_down; return 1; }
  _human sandbox resume "$id" --owner >"$T/human.out" 2>&1 || { cat "$T/human.out"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" running || { _lc_down; return 1; }
  assert_eq "$(_field "$id" life.provider_stop)" null || { _lc_down; return 1; }
  _until "grep -q 'are you there' '$T/fake/fake-$id/root/cel/inbox/demo.jsonl' 2>/dev/null" || { _lc_down; return 1; }
  _lc_down
}

# A job its provider stopped is recorded the same way, by the reaper's pass.
test_sandbox_life_a_job_its_provider_stopped_is_recorded_by_the_reaper() {
  _lc || return 1
  local id
  id="$(_cel sandbox create --provider fake --owner boss --workspace demo --purpose job | jq -r .id)" || { _lc_down; return 1; }
  _provider_stops "$id"
  _reap "$(date +%s)"
  assert_eq "$(_field "$id" state)" stopped || { cat "$T/reap.json" "$T/reap.err"; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.provider_stop.by)" fake || { _lc_down; return 1; }
  _reap "$(date +%s)"
  assert_eq "$(_root_notes | grep -c "$id")" 1 || { _root_notes; _lc_down; return 1; }
  assert_eq "$(_notes_to boss | grep -c "$id")" 1 || { _lc_down; return 1; }
  _lc_down
}

# A stop at the provider's dashboard is the owner's: no mail wakes it -
# not ordinary mail, and not mail that says it is the owner's (`--kind
# owner --from owner` or `--from root`: any agent can write those, and core
# sends as root). It queues, and root is told ONCE for the stop how the
# owner resumes it. Nothing was saved before that stop, and the receipt
# says so.
test_sandbox_life_no_mail_wakes_an_owner_stop_and_root_is_told_once() {
  _lc || return 1
  local id m
  id="$(_agent)" || { _lc_down; return 1; }
  _launch_in "$id" || { _lc_down; return 1; }
  _life
  _until "[ \"\$(_asks '$id')\" -gt 4 ]" || { _lc_down; return 1; }
  _provider_stops "$id"
  _until "[ \"\$(_field '$id' state)\" = stopped ]" || { _lc_down; return 1; }
  assert_eq "$(_field "$id" life.stopped_by)" owner || { _cel sandbox status "$id"; _lc_down; return 1; }
  [ "$(_field "$id" life.stopped_at)" -gt 0 ] || { _lc_down; return 1; }
  assert_eq "$(_field "$id" life.saved.complete)" false || { _lc_down; return 1; }
  assert_contains "$(_field "$id" life.saved.error)" "nothing was saved" || { _lc_down; return 1; }
  CEL_INBOX_ME=boss _cel inbox send w1 'ordinary' --workspace demo >/dev/null 2>&1 || { _lc_down; return 1; }
  CEL_INBOX_ME=boss _cel inbox send w1 'pretending' --kind owner --workspace demo >/dev/null 2>&1 || { _lc_down; return 1; }
  _cel inbox send w1 'as the owner' --kind owner --from owner --workspace demo >/dev/null 2>&1 || { _lc_down; return 1; }
  _until "[ \"\$(_root_notes | grep -c 'is stopped by the owner;')\" -ge 1 ]" || { _root_notes; _lc_down; return 1; }
  _cel inbox send w1 'as root' --kind owner --from root --workspace demo >/dev/null 2>&1 || { _lc_down; return 1; }
  sleep 2
  assert_eq "$(_field "$id" state)" stopped || { echo "mail woke an owner's stop"; _lc_down; return 1; }
  assert_eq "$(grep -c '^resume ' "$T/fake/calls.log")" 0 || { _lc_down; return 1; }
  assert_eq "$(_notes_to w1 | grep -c 'as root')" 1 || { echo "the mail did not queue"; _lc_down; return 1; }
  m="$(_root_notes | grep 'is stopped by the owner;')"
  assert_eq "$(grep -c . <<<"$m")" 1 || { echo "root was told more than once:"; echo "$m"; _lc_down; return 1; }
  assert_contains "$m" "w1 is stopped by the owner; resume it with cel sandbox resume $id --owner from your own terminal" || { _lc_down; return 1; }
  # The owner's own resume carries the mail down.
  _human sandbox resume "$id" --owner >"$T/human.out" 2>&1 || { cat "$T/human.out"; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.resumed_by)" "owner (shell)" || { _lc_down; return 1; }
  _until "grep -q 'as root' '$T/fake/fake-$id/root/cel/inbox/demo.jsonl' 2>/dev/null" || { _lc_down; return 1; }
  _lc_down
}

# `cel sandbox stop` from the owner's own shell is his stop: saved first,
# then final - no resume from an agent or a unit, none without --owner, no
# attach - until he resumes it himself with --owner. A stop from an agent is
# no owner's, and is resumed as before.
test_sandbox_life_an_owner_stop_is_final_but_for_the_owner_himself() {
  _lc || return 1
  local id rc out
  id="$(_agent)" || { _lc_down; return 1; }
  _launch_in "$id" || { _lc_down; return 1; }
  _human sandbox stop "$id" >"$T/human.out" 2>&1 || { cat "$T/human.out"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" stopped || { _lc_down; return 1; }
  assert_eq "$(_field "$id" life.stopped_by)" owner || { _cel sandbox status "$id"; _lc_down; return 1; }
  assert_contains "$(_field "$id" note)" "(by the owner)" || { _cel sandbox status "$id"; _lc_down; return 1; }
  [ "$(_field "$id" life.saved.at)" -gt 0 ] || { echo "it was not saved before the stop"; _lc_down; return 1; }
  rc=0; out="$(_cel sandbox resume "$id" </dev/null 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a unit's resume resumed it"; _lc_down; return 1; }
  assert_contains "$out" "stopped by the owner" || { _lc_down; return 1; }
  rc=0; _human sandbox resume "$id" >"$T/human.out" 2>&1 || rc=$?
  [ "$rc" != 0 ] || { echo "a resume without --owner resumed it"; _lc_down; return 1; }
  assert_contains "$(cat "$T/human.out")" "--owner" || { _lc_down; return 1; }
  rc=0; out="$(CEL_ROLE=core script -qec "$CEL_ROOT/bin/cel sandbox resume $id --owner" /dev/null </dev/null 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an agent's --owner resumed it"; _lc_down; return 1; }
  assert_contains "$out" "own shell" || { _lc_down; return 1; }
  rc=0; out="$(_cel sandbox resume "$id" --owner </dev/null 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "--owner with no terminal resumed it"; _lc_down; return 1; }
  rc=0; out="$(_cel sandbox attach "$id" </dev/null 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an attach resumed it"; _lc_down; return 1; }
  assert_eq "$(grep -c '^resume ' "$T/fake/calls.log")" 0 || { _lc_down; return 1; }
  _human sandbox resume "$id" --owner >"$T/human.out" 2>&1 || { cat "$T/human.out"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" running || { _lc_down; return 1; }
  assert_eq "$(_field "$id" life.stopped_by)" null || { _lc_down; return 1; }
  _cel sandbox stop "$id" </dev/null >/dev/null 2>&1 || { _lc_down; return 1; }
  assert_eq "$(_field "$id" life.stopped_by)" host || { echo "an agent's stop was not recorded as cel's"; _lc_down; return 1; }
  _cel sandbox resume "$id" </dev/null >/dev/null 2>"$T/r.err" || { cat "$T/r.err"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" running || { _lc_down; return 1; }
  _lc_down
}

# The idle stop comes 5 minutes after the agent's turn ends when
# sandbox.idle_stop_min is unset.
test_sandbox_life_the_idle_stop_comes_five_minutes_after_the_turn() {
  _lc || return 1
  local id n
  id="$(_agent)" || { _lc_down; return 1; }
  n=$(( $(date +%s) + 1200 ))
  _idle_at "$id" "$n"; _rset "$id" '.last_active_at = ($n - 200)' --argjson n "$n"
  _reap "$n"; assert_eq "$(_field "$id" state)" running || { _lc_down; return 1; }
  _idle_at "$id" "$n"; _rset "$id" '.last_active_at = ($n - 330)' --argjson n "$n"
  _reap "$n"; assert_eq "$(_field "$id" state)" stopped || { cat "$T/reap.json" "$T/reap.err"; _lc_down; return 1; }
  _lc_down
}

# `stop --all` saves an agent sandbox's work before it stops it, as every
# other stop does.
test_sandbox_life_stop_all_saves_an_agent_sandbox_first() {
  _lc || return 1
  local id
  id="$(_agent)" || { _lc_down; return 1; }
  _in "$id" "git init -q -b main work && cd work && echo one >f && git add f && $_git_id commit -qm one" || { _lc_down; return 1; }
  _cel sandbox stop --all >"$T/out" 2>"$T/err" || { cat "$T/out" "$T/err"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" stopped || { _lc_down; return 1; }
  [ "$(_field "$id" life.saved.at)" -gt 0 ] || { echo "stop --all did not save it first"; _cel sandbox status "$id"; _lc_down; return 1; }
  _lc_down
}

# A stop cel makes is cel's, not the owner's: the receipt says the host stopped
# it, when, and who asked, and mail to its agent resumes it.
test_sandbox_life_a_stop_cel_makes_is_cels_and_mail_resumes_it() {
  _lc || return 1
  local id rc st
  id="$(_agent)" || { _lc_down; return 1; }
  _launch_in "$id" || { _lc_down; return 1; }
  CEL_INBOX_ME=widget _cel sandbox stop "$id" </dev/null >/dev/null 2>&1 || { _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" stopped || { _lc_down; return 1; }
  assert_eq "$(_field "$id" life.stopped_by)" host || { _cel sandbox status "$id"; _lc_down; return 1; }
  [ "$(_field "$id" life.stopped_at)" -gt 0 ] || { _lc_down; return 1; }
  assert_eq "$(_field "$id" life.provider_stop)" null || { _lc_down; return 1; }
  assert_contains "$(_field "$id" note)" "(by widget)" || { _lc_down; return 1; }
  st="$(_cel sandbox status "$id")"
  rc=0; ( source "$CEL_ROOT/lib/run.sh"; jq -e "$RUN_SANDBOX_OWNERS_JQ" <<<"$st" >/dev/null ) || rc=$?
  assert_eq "$rc" 1 || { echo "a stop cel made was taken for the owner's: $st"; _lc_down; return 1; }
  _life
  CEL_INBOX_ME=boss _cel inbox send w1 'wake up and read this' --workspace demo >/dev/null 2>&1 || { _lc_down; return 1; }
  _until "[ \"\$(_field '$id' state)\" = running ]" || { _lc_down; return 1; }
  _lc_down
}

# A provider stop found while cel's own stop is in flight is cel's too: a
# reaper pass that lands in that window records nothing, the receipt says the
# host stopped it, and mail resumes it.
test_sandbox_life_a_provider_stop_found_during_cels_stop_is_cels() {
  _lc || return 1
  local id sp rc
  id="$(_agent)" || { _lc_down; return 1; }
  _launch_in "$id" || { _lc_down; return 1; }
  env CEL_SANDBOX_FAKE_STOP_SECS=8 "$CEL_ROOT/bin/cel" sandbox stop "$id" </dev/null >"$T/stop.out" 2>"$T/stop.err" &
  sp=$!
  _until "[ \"\$(jq -r .state '$T/fake/fake-$id/meta.json')\" = stopped ]" || { wait "$sp"; _lc_down; return 1; }
  # The provider says stopped and cel's stop is still in flight: a reaper pass looks now.
  _reap "$(date +%s)"
  rc=0; wait "$sp" || rc=$?
  [ "$rc" = 0 ] || { cat "$T/stop.err"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" stopped || { _lc_down; return 1; }
  assert_eq "$(_field "$id" life.provider_stop)" null || { _cel sandbox status "$id"; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.stopped_by)" host || { _cel sandbox status "$id"; _lc_down; return 1; }
  _life
  CEL_INBOX_ME=boss _cel inbox send w1 'wake up' --workspace demo >/dev/null 2>&1 || { _lc_down; return 1; }
  _until "[ \"\$(_field '$id' state)\" = running ]" || { _lc_down; return 1; }
  _lc_down
}

# Once a day root gets one line per workspace: each sandbox's running hours
# that day (UTC), from its receipt's history, and its USD that day and to
# date, from the ledger. A workspace with no sandbox time that day gets
# nothing, and the line is sent once however many passes run.
test_sandbox_life_a_daily_line_to_root_per_workspace() {
  _lc || return 1
  local now d a b q month line
  now="$(date +%s)"; d=$(( now / 86400 * 86400 - 86400 ))
  month="$(date -u -d "@$d" +%Y-%m)"
  a="$(_cel sandbox create --provider fake --owner boss --workspace demo --purpose job | jq -r .id)" || { _lc_down; return 1; }
  b="$(_cel sandbox create --provider fake --owner boss --workspace demo --purpose job | jq -r .id)" || { _lc_down; return 1; }
  q="$(_cel sandbox create --provider fake --owner boss --workspace quiet --purpose job | jq -r .id)" || { _lc_down; return 1; }
  for x in "$a" "$b" "$q"; do _cel sandbox stop "$x" </dev/null >/dev/null || { _lc_down; return 1; }; done
  # a ran 3 hours yesterday, and a minute today.
  _rset "$a" '.life.history = [{at: ($d + 3600), state: "running"}, {at: ($d + 14400), state: "stopped"},
    {at: ($d + 86460), state: "running"}, {at: ($d + 86520), state: "stopped"}]' --argjson d "$d"
  {
    printf '{"ts":%d,"month":"%s","sandbox":"%s","owner":"boss","provider":"fake","kind":"compute","usd":0.5}\n' "$(( d - 3600 ))" "$(date -u -d "@$(( d - 3600 ))" +%Y-%m)" "$a"
    printf '{"ts":%d,"month":"%s","sandbox":"%s","owner":"boss","provider":"fake","kind":"compute","usd":1.5}\n' "$(( d + 7200 ))" "$month" "$a"
    printf '{"ts":%d,"month":"%s","sandbox":"%s","owner":"boss","provider":"fake","kind":"compute","usd":0.25}\n' "$(( d + 86500 ))" "$(date -u -d "@$(( d + 86500 ))" +%Y-%m)" "$a"
  } >>"$SB/spend.jsonl"
  _reap "$now"
  _reap "$now"
  assert_eq "$(_root_status | grep -c .)" 1 || { _root_status; cat "$T/reap.err"; _lc_down; return 1; }
  line="$(_root_status)"
  assert_eq "$(jq -r .kind <<<"$line")" status || { _lc_down; return 1; }
  assert_contains "$line" "$(date -u -d "@$d" +%F)" || { _lc_down; return 1; }
  assert_contains "$line" "$a" || { _lc_down; return 1; }
  assert_contains "$line" "3.0 h" || { _lc_down; return 1; }
  assert_contains "$line" "USD 1.50 that day" || { _lc_down; return 1; }
  assert_contains "$line" "USD 2.00 to date" || { _lc_down; return 1; }
  ! grep -q "$b" <<<"$line" || { echo "a sandbox with no time that day was listed"; _lc_down; return 1; }
  [ -z "$(jq -c 'select(.to == "root")' "$T/inbox/quiet.jsonl" 2>/dev/null)" ] || { echo "a quiet workspace got a line"; _lc_down; return 1; }
  _lc_down
}

_meter() { # <id> <usd> - the fake provider's meter: USD so far, at USD 0.36 an hour
  local m="$T/fake/fake-$1/meta.json"
  jq --argjson u "$2" '.cost_usd = $u | .usd_per_sec = 0.0001' "$m" >"$m.t" && mv "$m.t" "$m"
}
_line_of() { _root_status | grep -F "$(date -u -d "@$1" +%F)"; } # <a time that day>

# The hours in the daily line are the running time its USD was metered for:
# each compute charge books the seconds it is for, up to its booking, so a
# run from 10:00 to 02:00 the next day is 14 h and 2 h, at its rate.
test_sandbox_life_the_daily_hours_are_the_metered_running_time() {
  _lc || return 1
  local d a line
  d=$(( $(date +%s) / 86400 * 86400 - 3 * 86400 ))
  a="$(_cel sandbox create --provider fake --owner boss --workspace demo --purpose job | jq -r .id)" || { _lc_down; return 1; }
  # Booked at 12:00 (2 h), 23:00 (11 h), 00:30 (1.5 h, 1 h of it the day
  # before) and 02:00 (1.5 h), when it stops.
  _meter "$a" 0; _reap $(( d + 36000 ))
  _meter "$a" 0.72; _reap $(( d + 43200 ))
  _meter "$a" 4.68; _reap $(( d + 82800 ))
  _meter "$a" 5.22; _reap $(( d + 88200 ))
  _meter "$a" 5.76; _reap $(( d + 93600 ))
  _cel sandbox stop "$a" </dev/null >/dev/null || { _lc_down; return 1; }
  _reap $(( d + 2 * 86400 + 60 ))
  line="$(_line_of "$d")"
  assert_contains "$line" "$a (job of boss) 14.0 h, USD 5.04 that day, USD 5.04 to date" || { _root_status; cat "$T/reap.err"; _lc_down; return 1; }
  line="$(_line_of $(( d + 86400 )))"
  assert_contains "$line" "$a (job of boss) 2.0 h, USD 0.72 that day, USD 5.76 to date" || { _root_status; _lc_down; return 1; }
  _lc_down
}

# A receipt from before its history was kept (none at all, stopped since)
# still gets that day's hours: the ledger's metered running time.
test_sandbox_life_a_receipt_with_no_history_gets_its_metered_hours() {
  _lc || return 1
  local d a
  d=$(( $(date +%s) / 86400 * 86400 - 3 * 86400 ))
  a="$(_cel sandbox create --provider fake --owner boss --workspace demo --purpose job | jq -r .id)" || { _lc_down; return 1; }
  _rset "$a" 'del(.life.history)'
  _meter "$a" 0; _reap $(( d + 3600 ))
  _meter "$a" 1.08; _reap $(( d + 14400 ))
  _cel sandbox stop "$a" </dev/null >/dev/null || { _lc_down; return 1; }
  _rset "$a" 'del(.life.history)'
  _reap $(( d + 86400 + 60 ))
  assert_contains "$(_line_of "$d")" "$a (job of boss) 3.0 h, USD 1.08 that day" || { _root_status; cat "$T/reap.err"; _lc_down; return 1; }
  _lc_down
}

_rex_receipt() { # <name> <sandbox id> <cwd> [repo] - the agent's Rex receipt, as cel run writes it
  mkdir -p "$CEL_REX_STATE"
  jq -n --arg n "$1" --arg s "$2" --arg c "$3" --arg r "${4:-}" --arg w "$T/ws" \
    '{name: $n, pid: 4242, pid_start: "1", agent: "pi", cwd: $c, role: "solo", workspace: $w, repo: $r, pr: "",
      sandbox: $s, relaunch: ["run", "solo", "--product", "gizmo", "--lane", "x", "--sandbox", "fake"]}' >"$CEL_REX_STATE/$1.json"
}

# A sandbox made before --host-repo existed has no host checkout on its
# receipt. Its save finds the one its agent's Rex receipt runs in (the
# checkout of its cwd, as cel run --sandbox would have recorded), takes it
# only when that checkout holds what /cel/work came from, and says on the
# receipt where it came from. One that does not hold it is not guessed.
test_sandbox_life_a_sandbox_with_no_host_repo_infers_its_agents_checkout() {
  _lc || return 1
  local id other rc
  export CEL_REX_STATE="$T/rex"
  _host_repo || { echo "no host repo"; _lc_down; return 1; }
  mkdir -p "$T/repo/lane"
  id="$(_agent)" || { echo "no agent sandbox"; _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' work && cd work && echo two >g && git add g && $_git_id commit -qm two" || { echo "no work in it"; _lc_down; return 1; }
  # Its agent's checkout is another repository: not this sandbox's, not guessed.
  other="$T/other"; git init -q -b main "$other" && $_git_id -C "$other" commit -q --allow-empty -m other
  _rex_receipt w1 "$id" "$other"
  # Not all saved: exit 1.
  rc=0; _cel sandbox save "$id" >"$T/save.json" 2>/dev/null || rc=$?
  assert_eq "$rc" 1 || { cat "$T/save.json"; unset CEL_REX_STATE; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.host_repo)" null || { _cel sandbox status "$id"; unset CEL_REX_STATE; _lc_down; return 1; }
  assert_contains "$(jq -r .saved.error "$T/save.json")" "no host checkout is recorded" || { cat "$T/save.json"; unset CEL_REX_STATE; _lc_down; return 1; }
  # Its agent's lane stands in the checkout /cel/work came from: saved there.
  _rex_receipt w1 "$id" "$T/repo/lane"
  _cel sandbox save "$id" >"$T/save.json" 2>/dev/null || { cat "$T/save.json"; unset CEL_REX_STATE; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.host_repo)" "$(realpath "$T/repo")" || { _cel sandbox status "$id"; unset CEL_REX_STATE; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.host_repo_from)" commit || { _cel sandbox status "$id"; unset CEL_REX_STATE; _lc_down; return 1; }
  assert_eq "$(git -C "$T/repo" rev-parse "refs/cel-sandbox/$id/heads/main")" \
    "$(git -C "$T/fake/fake-$id/root/cel/work" rev-parse HEAD)" || { git -C "$T/repo" for-each-ref; unset CEL_REX_STATE; _lc_down; return 1; }
  unset CEL_REX_STATE
  _lc_down
}

# A fork or sibling clone shares commits with the host checkout too: the
# candidate whose origin URL is /cel/work's wins over an earlier one that
# only shares a commit, and the receipt says the proof was the URL.
test_sandbox_life_host_repo_inference_prefers_the_origin_url_over_a_shared_commit() {
  _lc || return 1
  local id
  export CEL_REX_STATE="$T/rex"
  _host_repo || { _lc_down; return 1; }
  git clone -q "$T/repo" "$T/host" && git clone -q "$T/repo" "$T/fork" \
    && git -C "$T/fork" remote set-url origin "$T/elsewhere" || { _lc_down; return 1; }
  id="$(_agent)" || { _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' work && cd work && echo two >g && git add g && $_git_id commit -qm two" || { _lc_down; return 1; }
  # the fork is the receipt's repo, tried first; the host is its cwd
  _rex_receipt w1 "$id" "$T/host" "$T/fork"
  _cel sandbox save "$id" >"$T/save.json" 2>/dev/null || { cat "$T/save.json"; unset CEL_REX_STATE; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.host_repo)" "$(realpath "$T/host")" || { _cel sandbox status "$id"; unset CEL_REX_STATE; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.host_repo_from)" url || { unset CEL_REX_STATE; _lc_down; return 1; }
  unset CEL_REX_STATE
  _lc_down
}

# A stopped sandbox is never resumed by inference: a save that starts one
# for a moment infers nothing, so its host checkout stays unrecorded.
test_sandbox_life_a_stopped_sandbox_never_infers_its_host_repo() {
  _lc || return 1
  local id rc
  export CEL_REX_STATE="$T/rex"
  _host_repo || { _lc_down; return 1; }
  id="$(_agent)" || { _lc_down; return 1; }
  _in "$id" "git clone -q '$T/repo' work && cd work && echo two >g && git add g && $_git_id commit -qm two" || { _lc_down; return 1; }
  _cel sandbox stop "$id" </dev/null >/dev/null 2>&1 || { _lc_down; return 1; }
  _rex_receipt w1 "$id" "$T/repo"
  rc=0; _cel sandbox save "$id" >"$T/save.json" 2>/dev/null || rc=$?
  assert_eq "$(_field "$id" life.host_repo)" null || { _cel sandbox status "$id"; unset CEL_REX_STATE; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" stopped || { unset CEL_REX_STATE; _lc_down; return 1; }
  unset CEL_REX_STATE
  _lc_down
}

# The owner sets where an agent sandbox's work is saved, from his own
# terminal: `cel sandbox set <id> --host-repo PATH`, a git checkout, or
# `cel sandbox save <id> --repo PATH`. An agent's is refused.
test_sandbox_life_the_owner_sets_a_sandboxs_host_repo() {
  _lc || return 1
  local id rc out
  _host_repo || { _lc_down; return 1; }
  id="$(_agent)" || { _lc_down; return 1; }
  rc=0; out="$(_cel sandbox set "$id" --host-repo "$T/repo" </dev/null 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an agent set the host checkout: $out"; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.host_repo)" null || { _lc_down; return 1; }
  # save --repo records the checkout it is given: the owner's too.
  rc=0; out="$(_cel sandbox save "$id" --repo "$T/repo" </dev/null 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an agent's save --repo was taken: $out"; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.host_repo)" null || { _lc_down; return 1; }
  mkdir -p "$T/plain"
  rc=0; _human sandbox set "$id" --host-repo "$T/plain" >"$T/human.out" 2>&1 || rc=$?
  [ "$rc" != 0 ] || { echo "a folder that is no git checkout was taken"; cat "$T/human.out"; _lc_down; return 1; }
  _human sandbox set "$id" --host-repo "$T/repo" >"$T/human.out" 2>&1 || { cat "$T/human.out"; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.host_repo)" "$(realpath "$T/repo")" || { _lc_down; return 1; }
  assert_contains "$(_field "$id" life.host_repo_from)" "the owner" || { _lc_down; return 1; }
  _lc_down
}

# The daily line lists each agent sandbox whose work is not all saved: its
# id, agent, why, and the command that fixes it.
test_sandbox_life_the_daily_line_lists_unsaved_agent_sandboxes() {
  _lc || return 1
  local id line
  id="$(_agent)" || { _lc_down; return 1; }
  _in "$id" "git init -q -b main work && cd work && echo one >f && git add f && $_git_id commit -qm one" || { _lc_down; return 1; }
  _cel sandbox stop "$id" </dev/null >/dev/null 2>&1 || { _lc_down; return 1; }
  _reap "$(date +%s)"
  line="$(_root_status)"
  assert_contains "$line" "Not saved: $id (agent w1)" || { _root_status; cat "$T/reap.err"; _lc_down; return 1; }
  assert_contains "$line" "no host checkout is recorded" || { _lc_down; return 1; }
  assert_contains "$line" "cel sandbox set $id --host-repo PATH, then cel sandbox save $id" || { _lc_down; return 1; }
  _lc_down
}

# A save of an idle-stopped sandbox is cel's stop still, now with the new save,
# and mail still wakes it. Here the save is cut off after it started the sandbox
# (its caller killed it mid-save, as a timeout does): the sandbox is left running
# at the provider with its receipt stopped. The next reaper pass stops it again
# as cel's; it is never taken for the owner's stop, and mail wakes it.
test_sandbox_life_a_save_of_an_idle_stop_cut_off_midway_stays_cels_and_mail_wakes_it() {
  _lc || return 1
  local id n
  id="$(_agent)" || { _lc_down; return 1; }
  _launch_in "$id" || { _lc_down; return 1; }
  _in "$id" "git init -q work" || { _lc_down; return 1; }
  n=$(( $(date +%s) + 1200 ))
  _idle_at "$id" "$n"; _reap "$n"
  assert_eq "$(_field "$id" state)" stopped || { _lc_down; return 1; }
  assert_eq "$(_field "$id" life.stopped_by)" host || { _cel sandbox status "$id"; _lc_down; return 1; }
  printf 'pkill -KILL -f "sandbox save %s" || true\nsleep 1\n' "$id" >"$T/inject.sh"
  _cel sandbox save "$id" </dev/null >"$T/save.out" 2>"$T/save.err" || true
  [ -d "$T/injected" ] || { echo "the save never ran"; _lc_down; return 1; }
  rm -f "$T/inject.sh"
  assert_eq "$(jq -r .state "$T/fake/fake-$id/meta.json")" running || { echo "the killed save did not start it"; _lc_down; return 1; }
  _reap "$n"
  assert_eq "$(_field "$id" state)" stopped || { echo "a reaper pass ran a sandbox its save had stopped as running"; cat "$T/reap.err"; _cel sandbox status "$id"; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.stopped_by)" host || { echo "cel's stop was recorded as the owner's"; _cel sandbox status "$id"; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.provider_stop)" null || { _lc_down; return 1; }
  assert_eq "$(jq -r .state "$T/fake/fake-$id/meta.json")" stopped || { _lc_down; return 1; }
  _life
  CEL_INBOX_ME=boss _cel inbox send w1 'wake after a cut-off save' --workspace demo >/dev/null 2>&1 || { _lc_down; return 1; }
  _until "[ \"\$(_field '$id' state)\" = running ]" || { _cel sandbox status "$id"; _lc_down; return 1; }
  _lc_down
}

# A save of a sandbox the owner stopped keeps it his stop: it is saved and stopped
# again, and no mail wakes it.
test_sandbox_life_a_save_of_an_owner_stop_keeps_it_the_owners() {
  _lc || return 1
  local id
  id="$(_agent)" || { _lc_down; return 1; }
  _launch_in "$id" || { _lc_down; return 1; }
  _human sandbox stop "$id" >"$T/human.out" 2>&1 || { cat "$T/human.out"; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.stopped_by)" owner || { _lc_down; return 1; }
  _human sandbox save "$id" >"$T/human.out" 2>&1 || { cat "$T/human.out"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" stopped || { _lc_down; return 1; }
  assert_eq "$(_field "$id" life.stopped_by)" owner || { echo "a save made the owner's stop cel's"; _cel sandbox status "$id"; _lc_down; return 1; }
  _life
  CEL_INBOX_ME=boss _cel inbox send w1 'are you there' --workspace demo >/dev/null 2>&1 || { _lc_down; return 1; }
  sleep 2
  assert_eq "$(_field "$id" state)" stopped || { echo "mail woke an owner's stop after its save"; _lc_down; return 1; }
  _lc_down
}

# A save of an idle-stopped sandbox whose own stop fails (the provider refuses
# it here) leaves the sandbox running at the provider with its receipt stopped.
# The save's mark stays, and the next reaper pass stops it again as cel's: it is
# never taken for someone else's start.
test_sandbox_life_a_save_whose_stop_fails_keeps_its_mark_and_the_reaper_stops_it_as_cels() {
  _lc || return 1
  local id n rc
  id="$(_agent)" || { _lc_down; return 1; }
  _launch_in "$id" || { _lc_down; return 1; }
  _in "$id" "git init -q work" || { _lc_down; return 1; }
  n=$(( $(date +%s) + 1200 ))
  _idle_at "$id" "$n"; _reap "$n"
  assert_eq "$(_field "$id" life.stopped_by)" host || { _cel sandbox status "$id"; _lc_down; return 1; }
  rc=0; CEL_SANDBOX_FAKE_FAIL=stop _cel sandbox save "$id" </dev/null >"$T/save.out" 2>"$T/save.err" || rc=$?
  [ "$rc" != 0 ] || { echo "a save whose stop failed said it was done"; _lc_down; return 1; }
  assert_eq "$(jq -r .state "$T/fake/fake-$id/meta.json")" running || { cat "$T/save.err"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" stopped || { _lc_down; return 1; }
  [ "$(_field "$id" life.save_start)" -gt 0 ] 2>/dev/null || { echo "the save's mark went with its failed stop"; _cel sandbox status "$id"; _lc_down; return 1; }
  _reap "$n"
  assert_eq "$(jq -r .state "$T/fake/fake-$id/meta.json")" stopped || { echo "the reaper left the save's start running"; cat "$T/reap.err"; _cel sandbox status "$id"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" stopped || { _lc_down; return 1; }
  assert_eq "$(_field "$id" life.stopped_by)" host || { echo "cel's stop was not recorded as cel's"; _cel sandbox status "$id"; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.provider_start)" null || { _lc_down; return 1; }
  assert_eq "$(_field "$id" life.save_start)" null || { echo "the save's mark outlived cel's stop"; _lc_down; return 1; }
  _lc_down
}

_provider_starts() { # <id> - started at the provider, not by cel: the owner at its dashboard, say
  local m="$T/fake/fake-$1/meta.json"
  jq '.state = "running"' "$m" >"$m.t" && mv "$m.t" "$m"
}

# A save killed after its mark and before it started the sandbox leaves the mark
# on a stopped sandbox. A resume by cel takes it off, so a start made later by
# someone else (the owner at the provider, say) is not taken for that save's:
# the reaper records it as a start not by cel, and does not stop it.
test_sandbox_life_a_resume_takes_a_saves_mark_off_and_a_later_start_is_not_stopped_for_it() {
  _lc || return 1
  local id n mark
  id="$(_agent)" || { _lc_down; return 1; }
  _launch_in "$id" || { _lc_down; return 1; }
  n=$(( $(date +%s) + 1200 ))
  _idle_at "$id" "$n"; _reap "$n"
  assert_eq "$(_field "$id" life.stopped_by)" host || { _cel sandbox status "$id"; _lc_down; return 1; }
  _rset "$id" '.life.save_start = $t' --argjson t "$(date +%s)"
  _cel sandbox resume "$id" </dev/null >/dev/null 2>"$T/r.err" || { cat "$T/r.err"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" running || { _lc_down; return 1; }
  mark="$(_field "$id" life.save_start)"
  _idle_at "$id" "$n"; _reap "$n"
  assert_eq "$(_field "$id" state)" stopped || { cat "$T/reap.err"; _lc_down; return 1; }
  _provider_starts "$id"
  _reap "$n"
  assert_eq "$(jq -r .state "$T/fake/fake-$id/meta.json")" running || { echo "the reaper stopped a later start for a save's"; cat "$T/reap.err"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" running || { _cel sandbox status "$id"; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.provider_start.by)" fake || { _cel sandbox status "$id"; _lc_down; return 1; }
  assert_eq "$mark" null || { echo "a resume left the save's mark"; _lc_down; return 1; }
  _lc_down
}

# A mark older than any save runs, left on a stopped sandbox by a save killed
# before it started it, says nothing of a start made since: the owner's at the
# provider, whose audit log this host cannot read (the fake keeps none) is not
# stopped for that save's. The reaper records it as a start not by cel.
test_sandbox_life_a_stale_save_mark_does_not_stop_a_later_start() {
  _lc || return 1
  local id n
  id="$(_agent)" || { _lc_down; return 1; }
  _launch_in "$id" || { _lc_down; return 1; }
  n=$(( $(date +%s) + 1200 ))
  _idle_at "$id" "$n"; _reap "$n"
  assert_eq "$(_field "$id" life.stopped_by)" host || { _cel sandbox status "$id"; _lc_down; return 1; }
  _rset "$id" '.life.save_start = $t' --argjson t "$(( $(date +%s) - 7200 ))"
  _provider_starts "$id"
  _reap "$n"
  assert_eq "$(jq -r .state "$T/fake/fake-$id/meta.json")" running || { echo "the reaper stopped a later start for a stale save's"; cat "$T/reap.err"; _lc_down; return 1; }
  assert_eq "$(_field "$id" state)" running || { _cel sandbox status "$id"; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.provider_start.by)" fake || { _cel sandbox status "$id"; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.save_start)" null || { echo "the stale mark stayed"; _lc_down; return 1; }
  _lc_down
}

# The reaper records a provider's stop of a sandbox its receipt said was running
# as the owner's. `correct-stop` from the owner's own terminal puts cel's stop
# back: stopped_by host, mail wakes the sandbox again, and the verb prints the
# record before and after and what changed. An agent is refused, at a terminal
# of its own or not.
_agent_term() { # <cel args...> - cel from a terminal, with an agent's mark: an agent's own shell
  env CEL_INBOX_ME=w1 script -qec "$(printf '%q ' "$CEL_ROOT/bin/cel" "$@")" /dev/null </dev/null
}
test_sandbox_life_correct_stop_puts_a_provider_stop_back_as_cels_and_mail_wakes_it() {
  _lc || return 1
  local id rc out
  id="$(_agent)" || { _lc_down; return 1; }
  _launch_in "$id" || { _lc_down; return 1; }
  _provider_stops "$id"
  _reap "$(date +%s)"
  assert_eq "$(_field "$id" life.stopped_by)" owner || { _cel sandbox status "$id"; _lc_down; return 1; }
  rc=0; out="$(_cel sandbox correct-stop "$id" </dev/null 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an agent's correct-stop put the stop back"; _lc_down; return 1; }
  assert_contains "$out" "owner's" || { _lc_down; return 1; }
  rc=0; out="$(_agent_term sandbox correct-stop "$id" 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an agent at its own terminal put the stop back"; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.stopped_by)" owner || { echo "a refused correction changed the record"; _lc_down; return 1; }
  _human sandbox correct-stop "$id" >"$T/human.out" 2>&1 || { cat "$T/human.out"; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.stopped_by)" host || { cat "$T/human.out"; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.provider_stop)" null || { _lc_down; return 1; }
  assert_contains "$(_field "$id" note)" "put back as cel's own stop by the owner" || { _lc_down; return 1; }
  jq -e '(.changed | contains(["stopped_by"])) and (.changed | contains(["provider_stop"]))' "$T/human.out" >/dev/null \
    || { echo "the verb did not name what it changed"; cat "$T/human.out"; _lc_down; return 1; }
  jq -e '.before.stopped_by == "owner" and (.before.owner_stop | type) == "string" and .after.stopped_by == "host" and .after.resume_refused == null' "$T/human.out" >/dev/null \
    || { echo "the verb did not print the record before and after"; cat "$T/human.out"; _lc_down; return 1; }
  _life
  CEL_INBOX_ME=boss _cel inbox send w1 'wake after the correction' --workspace demo >/dev/null 2>&1 || { _lc_down; return 1; }
  _until "[ \"\$(_field '$id' state)\" = running ]" || { _cel sandbox status "$id"; _lc_down; return 1; }
  _lc_down
}

# The verb is the owner's alone, at his own terminal: core is refused a misread
# stop as any agent is. The owner's own refusals hold for him too: a running
# sandbox, cel's own stop and his own stop from his shell are not put back.
test_sandbox_life_correct_stop_is_the_owners_alone_and_refuses_what_is_not_a_misread() {
  _lc || return 1
  local id rc out
  id="$(_agent)" || { _lc_down; return 1; }
  _launch_in "$id" || { _lc_down; return 1; }
  _provider_stops "$id"
  _reap "$(date +%s)"
  rc=0; out="$(CEL_ROLE=core _cel sandbox correct-stop "$id" </dev/null 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "core put a misread stop back"; _lc_down; return 1; }
  assert_contains "$out" "owner's" || { _lc_down; return 1; }
  assert_eq "$(_field "$id" life.stopped_by)" owner || { echo "core's refusal changed the record"; _lc_down; return 1; }
  _human sandbox correct-stop "$id" >"$T/human.out" 2>&1 || { cat "$T/human.out"; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.stopped_by)" host || { cat "$T/human.out"; _lc_down; return 1; }
  rc=0; _human sandbox correct-stop "$id" >"$T/human.out" 2>&1 || rc=$?
  [ "$rc" != 0 ] || { echo "a stop already cel's was put back again"; _lc_down; return 1; }
  assert_contains "$(cat "$T/human.out")" "already cel's" || { _lc_down; return 1; }
  _cel sandbox resume "$id" </dev/null >/dev/null 2>"$T/r.err" || { cat "$T/r.err"; _lc_down; return 1; }
  rc=0; _human sandbox correct-stop "$id" >"$T/human.out" 2>&1 || rc=$?
  [ "$rc" != 0 ] || { echo "a running sandbox's stop was put back"; _lc_down; return 1; }
  assert_contains "$(cat "$T/human.out")" "is running" || { cat "$T/human.out"; _lc_down; return 1; }
  _human sandbox stop "$id" >"$T/human.out" 2>&1 || { cat "$T/human.out"; _lc_down; return 1; }
  rc=0; _human sandbox correct-stop "$id" >"$T/human.out" 2>&1 || rc=$?
  [ "$rc" != 0 ] || { echo "the owner's own stop was put back"; _lc_down; return 1; }
  assert_contains "$(cat "$T/human.out")" "owner's own shell" || { cat "$T/human.out"; _lc_down; return 1; }
  assert_eq "$(_field "$id" life.stopped_by)" owner || { echo "a refused correction changed the owner's stop"; _lc_down; return 1; }
  _lc_down
}
