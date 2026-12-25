# shellcheck shell=bash
# THE SEAM TO RUST (lib/rt.sh, docs/runtime.md), proven with nothing ported:
# a stub `cel` stands in for the Rust binary in this test's own
# XDG_DATA_HOME/cel/bin/current, and CEL_RT_TEST_PORTED (honoured only under
# this suite) puts a made-up subcommand in the table. The real bin/cel of this
# checkout is driven from outside.
source "$CEL_ROOT/lib/common.sh"

_seam_fixture() { # <folder-commit> -> T, OUT; a stub runtime in <folder-commit>
  T="$(mktemp -d)"
  OUT="$T/reached"
  local dir="$XDG_DATA_HOME/cel/bin/$1"
  mkdir -p "$dir"
  cat >"$dir/cel" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$$" "$@" >"$RT_PROBE_OUT"
EOS
  chmod +x "$dir/cel"
  ln -sfn "$1" "$XDG_DATA_HOME/cel/bin/current"
  export RT_PROBE_OUT="$OUT"
}
_seam_head() { git -C "$CEL_ROOT" rev-parse HEAD; }

test_rt_seam_table_hands_sandbox_to_rust_and_restarts_its_units() {
  ( unset CEL_RT_TEST_PORTED; source "$CEL_ROOT/lib/rt.sh"; rt_ported sandbox list ) \
    || { echo "cel sandbox is not in RT_PORTED"; return 1; }
  local u
  u="$(unset CEL_RT_TEST_PORTED; source "$CEL_ROOT/lib/rt.sh"; rt_units | tr '\n' ' ')"
  assert_eq "$u" "cel-sandbox-proxy.service cel-sandbox-lifecycle.service cel-a2a.service " || return 1
}

# A whole command in the table has no bash left behind it: bin/cel's own
# dispatch no longer names it (clean cutover, docs/runtime.md).
# A ported command has no arm in bin/cel - unless lib/rt.sh's RT_NEVER_VERBS
# keeps some of its verbs in bash (`steward guard`, root's, which never runs
# the owner's runtime): then the arm is there for those verbs alone, and
# refuses every other word.
test_rt_seam_table_names_only_commands_bash_no_longer_runs() {
  local e kept v
  kept="$(unset CEL_RT_TEST_PORTED; source "$CEL_ROOT/lib/rt.sh"; printf '%s\n' "${RT_NEVER_VERBS[@]}")"
  while IFS= read -r e; do
    [ -n "$e" ] || continue
    case "$e" in *" "*) continue ;; esac
    if grep -q "^$e " <<<"$kept"; then
      grep -qE "^  $e\)" "$CEL_ROOT/bin/cel" || { echo "bin/cel has no arm for the verbs of '$e' it keeps"; return 1; }
      while IFS= read -r v; do
        [ -n "$v" ] || continue
        grep -q "^$e $v\$" <<<"$kept" || { echo "bin/cel runs '$e $v' in bash, which RT_NEVER_VERBS does not keep"; return 1; }
      done < <(sed -n "/^  $e)/,/esac;;\$/p" "$CEL_ROOT/bin/cel" | sed 1d | sed -nE 's/^ +([a-z][a-z-]*)\) +shift.*/\1/p')
      continue
    fi
    ! grep -qE "^  $e\)" "$CEL_ROOT/bin/cel" || { echo "bin/cel still runs '$e' in bash"; return 1; }
  done < <(unset CEL_RT_TEST_PORTED; source "$CEL_ROOT/lib/rt.sh"; printf '%s\n' "${RT_PORTED[@]}")
}

test_rt_seam_hands_a_ported_command_over_with_the_same_argv_and_pid() {
  _seam_fixture "$(_seam_head)"
  local got
  CEL_RT_TEST_PORTED=rtprobe bash -c 'printf "%s\n" "$$" >"$1"; exec "$2" rtprobe one "two words" --three' _ "$T/pid" "$CEL_ROOT/bin/cel"
  got="$(cat "$OUT")"
  assert_eq "$got" "$(cat "$T/pid")"$'\n'"rtprobe"$'\n'"one"$'\n'"two words"$'\n'"--three" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_rt_seam_matches_a_sub_verb_entry_only() {
  _seam_fixture "$(_seam_head)"
  CEL_RT_TEST_PORTED="rtprobe sub" "$CEL_ROOT/bin/cel" rtprobe sub x >/dev/null 2>&1 || true
  assert_eq "$(sed -n 2,4p "$OUT" | tr '\n' ' ')" "rtprobe sub x " || { rm -rf "$T"; return 1; }
  rm -f "$OUT"
  local rc=0
  CEL_RT_TEST_PORTED="rtprobe sub" "$CEL_ROOT/bin/cel" rtprobe other >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 2 || { rm -rf "$T"; return 1; } # bash's own "unknown command"
  [ ! -e "$OUT" ] || { echo "a verb not in the table reached the runtime"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_rt_seam_refuses_a_runtime_built_from_another_commit() {
  local other=0123456789abcdef0123456789abcdef01234567 out rc=0 short
  _seam_fixture "$other"
  short="$(git -C "$CEL_ROOT" rev-parse --short HEAD)"
  out="$(CEL_RT_TEST_PORTED=rtprobe "$CEL_ROOT/bin/cel" rtprobe 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$T"; return 1; }
  assert_eq "$out" "cel: runtime is ${other:0:${#short}}, checkout is $short: run cel update" || { rm -rf "$T"; return 1; }
  [ ! -e "$OUT" ] || { echo "a stale runtime ran"; rm -rf "$T"; return 1; }
  # The suite may allow the skew, and only when it asks.
  CEL_RT_TEST_PORTED=rtprobe CEL_RT_ALLOW_SKEW=1 "$CEL_ROOT/bin/cel" rtprobe >/dev/null 2>&1
  [ -e "$OUT" ] || { echo "CEL_RT_ALLOW_SKEW=1 under the suite did not allow it"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_rt_seam_skew_is_never_allowed_outside_the_suite() {
  local other=0123456789abcdef0123456789abcdef01234567 out rc=0
  _seam_fixture "$other"
  out="$( source "$CEL_ROOT/lib/rt.sh"
          cel_under_suite() { return 1; }
          CEL_RT_ALLOW_SKEW=1 rt_check_version 2>&1 )" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$T"; return 1; }
  assert_contains "$out" "cel: runtime is 0123456" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_rt_seam_refuses_when_no_runtime_is_built() {
  local out rc=0
  out="$(CEL_RT_TEST_PORTED=rtprobe "$CEL_ROOT/bin/cel" rtprobe 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_eq "$out" "cel: runtime not built: run cel update" || return 1
  # a `current` naming a folder with no binary is not a runtime either
  mkdir -p "$XDG_DATA_HOME/cel/bin/$(_seam_head)"
  ln -sfn "$(_seam_head)" "$XDG_DATA_HOME/cel/bin/current"
  out="$(CEL_RT_TEST_PORTED=rtprobe "$CEL_ROOT/bin/cel" rtprobe 2>&1)" || true
  assert_eq "$out" "cel: runtime not built: run cel update"
}

test_rt_seam_repair_commands_never_reach_the_runtime() {
  _seam_fixture "$(_seam_head)"
  local p=setup,update,version,doctor,shellenv out
  ( CEL_RT_TEST_PORTED=$p; source "$CEL_ROOT/lib/rt.sh"
    for c in setup update version --version -v doctor shellenv; do
      if rt_ported "$c"; then echo "$c is routed"; exit 1; fi
    done ) || { rm -rf "$T"; return 1; }
  out="$(CEL_RT_TEST_PORTED=$p "$CEL_ROOT/bin/cel" version 2>&1)"
  assert_contains "$out" "celestial v" || { rm -rf "$T"; return 1; }
  out="$(CEL_RT_TEST_PORTED=$p "$CEL_ROOT/bin/cel" shellenv 2>&1)"
  assert_contains "$out" "CEL_ROOT=" || { rm -rf "$T"; return 1; }
  # both refuse their argument in bash before doing anything
  CEL_RT_TEST_PORTED=$p "$CEL_ROOT/bin/cel" setup --no-such-option >/dev/null 2>&1 || true
  CEL_RT_TEST_PORTED=$p "$CEL_ROOT/bin/cel" update --no-such-option >/dev/null 2>&1 || true
  [ ! -e "$OUT" ] || { echo "a repair command reached the runtime: $(cat "$OUT")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# The fence: cel-watchdog and cel-agent may depend directly only on what
# rust/deny-deps.toml allows; an allowed crate's own dependencies are exempt.
_seam_meta() { # <extra dep name for cel-agent, or empty> -> metadata JSON
  local extra="$1"
  jq -n --arg extra "$extra" '
    def pkg($n): {id: ("p+" + $n), name: $n};
    def dep($n): {pkg: ("p+" + $n), dep_kinds: [{kind: null}]};
    { packages: ([pkg("cel-agent"), pkg("cel-watchdog"), pkg("cel-format"), pkg("cel-proc"), pkg("serde_json"), pkg("itoa"), pkg("hyper")]),
      resolve: { nodes: [
        {id: "p+cel-agent", deps: ([dep("cel-format")] + (if $extra == "hyper" then [dep("hyper")] else [] end))},
        {id: "p+cel-watchdog", deps: [dep("cel-proc"), {pkg: "p+hyper", dep_kinds: [{kind: "dev"}]}]},
        {id: "p+cel-format", deps: [dep("serde_json")]},
        {id: "p+serde_json", deps: (if $extra == "itoa" then [dep("itoa")] else [] end)},
        {id: "p+cel-proc", deps: []}, {id: "p+itoa", deps: []}, {id: "p+hyper", deps: []} ] } }'
}

test_rt_seam_dependency_fence() {
  local T out rc
  T="$(mktemp -d)"
  _seam_meta "" >"$T/ok.json"
  out="$(python3 "$CEL_ROOT/tools/rust/deny-deps.py" --metadata "$T/ok.json" 2>&1)" \
    || { echo "an in-fence graph (a dev-dependency aside) was refused: $out"; rm -rf "$T"; return 1; }
  _seam_meta hyper >"$T/bad.json"
  rc=0; out="$(python3 "$CEL_ROOT/tools/rust/deny-deps.py" --metadata "$T/bad.json" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$T"; return 1; }
  assert_contains "$out" "cel-agent -> hyper" || { rm -rf "$T"; return 1; }
  # serde_json's own dependencies do not count
  _seam_meta itoa >"$T/deep.json"
  out="$(python3 "$CEL_ROOT/tools/rust/deny-deps.py" --metadata "$T/deep.json" 2>&1)" \
    || { echo "an allowed crate's transitive dependency was refused: $out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# End to end with the REAL runtime this checkout builds (tests/lib/rt-fixture.sh):
# installed as `cel update` would, an entry ported only for this test reaches
# the Rust `cel` through bin/cel, past the real version check. R0's binary
# answers only `version` (which is never routed), so what comes back for the
# routed command is the Rust binary's own usage refusal - text no bash path
# prints.
test_rt_seam_reaches_the_real_built_runtime() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  rt_fixture_install || return 1
  local head out rc=0
  head="$(git -C "$CEL_ROOT" rev-parse HEAD)"
  out="$("$XDG_DATA_HOME/cel/bin/current/cel" version --json)"
  assert_contains "$out" "\"commit\":\"$head\"" || return 1
  assert_contains "$out" '"mailbox_protocol":1' || return 1
  out="$(CEL_RT_TEST_PORTED=rtprobe "$CEL_ROOT/bin/cel" rtprobe --json 2>&1)" || rc=$?
  assert_eq "$rc" 2 || return 1
  assert_eq "$out" "cel: usage: cel version [--json]" || return 1
  # without the entry, the same command is bash's unknown command
  out="$("$CEL_ROOT/bin/cel" rtprobe 2>&1)" || true
  assert_contains "$out" "unknown command: rtprobe"
}

# THE UPDATE WINDOW (lib/rt.sh): a merge has reached the checkout and `cel
# update` has not yet switched `current` to its build (it can wait long behind
# the build slot). Mail goes on through the installed runtime, saying so on
# stderr; a command whose behaviour must be the checkout's own is refused.
_SEAM_OTHER=0123456789abcdef0123456789abcdef01234567
_seam_window() { # the REAL runtime, installed under another commit's folder
  [ -x "${CEL_SUITE_RT_BIN:-}" ] || { echo "no built runtime: CEL_SUITE_RT_BIN is unset"; return 1; }
  local dir="$XDG_DATA_HOME/cel/bin/$_SEAM_OTHER" b
  mkdir -p "$dir"
  for b in cel cel-watchdog cel-agent; do ln -sfn "${CEL_SUITE_RT_BIN%/*}/$b" "$dir/$b"; done
  ln -sfn "$_SEAM_OTHER" "$XDG_DATA_HOME/cel/bin/current"
  CEL_INBOX_DIR="$(mktemp -d)"; export CEL_INBOX_DIR
}

test_rt_seam_update_window_serves_mail_from_the_installed_runtime() {
  _seam_window || return 1
  local out err rc=0 short
  short="$(git -C "$CEL_ROOT" rev-parse --short HEAD)"
  "$CEL_ROOT/bin/cel" inbox send widget-orch "during the update" --from widget-pr-7-review --workspace demo >/dev/null 2>"$CEL_INBOX_DIR/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$CEL_INBOX_DIR/err"; return 1; }
  # the window's own line comes first; what `send` itself says follows it
  err="$(head -n 1 "$CEL_INBOX_DIR/err")"
  assert_eq "$err" "cel: runtime is ${_SEAM_OTHER:0:${#short}}, checkout is $short (cel update not finished): cel inbox send served by the installed runtime, mailbox protocol 1" || return 1
  assert_eq "$(grep -c 'served by the installed runtime' "$CEL_INBOX_DIR/err")" 1 || return 1
  assert_eq "$("$CEL_ROOT/bin/cel" inbox count --for widget-orch --workspace demo 2>/dev/null)" 1 || return 1
  out="$("$CEL_ROOT/bin/cel" inbox read --for widget-orch --workspace demo 2>/dev/null)" || return 1
  assert_contains "$out" "during the update" || return 1
  # the library path every bash command mails by (decide, status, steward)
  out="$(source "$CEL_ROOT/lib/rt.sh"; cmd_inbox count --for widget-orch --workspace demo 2>/dev/null)" || return 1
  assert_eq "$out" 0 || return 1
  # and the reads the bash commands take their records from, so cel decide goes on too
  local c
  for c in "export --workspace demo" "export --all-workspaces --kind status" "cursors --workspace demo" workspaces; do
    # shellcheck disable=SC2086 # the verb and its arguments
    "$CEL_ROOT/bin/cel" inbox $c >/dev/null 2>"$CEL_INBOX_DIR/err" || { echo "cel inbox $c was refused in the window: $(cat "$CEL_INBOX_DIR/err")"; return 1; }
  done
  printf '%s\n' '{"id":"500","ts":"2026-12-20T00:00:00+00:00","to":"owner","from":"demo-orch","kind":"decision","title":"Pick one","fp":"decide:pick","asker":"demo-orch","options":[{"label":"a","tradeoff":"y"}]}' >> "$CEL_INBOX_DIR/demo.jsonl"
  assert_eq "$("$CEL_ROOT/bin/cel" decide list --json 2>/dev/null | jq -r .id)" 500 || return 1
  rm -rf "$CEL_INBOX_DIR"
}

# A runtime older than a flag the bash commands use refuses it (the same mailbox protocol, so it is served): cel decide
# then fails and says so, and never answers that there is no decision.
test_rt_seam_update_window_a_flag_the_runtime_lacks_is_a_failure_not_an_empty_answer() {
  _seam_window || return 1
  local cel="$XDG_DATA_HOME/cel/bin/$_SEAM_OTHER/cel" out rc=0
  rm -f "$cel"
  cat > "$cel" <<EOS
#!/usr/bin/env bash
case " \$* " in *" export "*" --kind "*|*" export "*" --if-exists "*) echo "cel inbox export: unknown argument '--kind'"; exit 1 ;; esac
exec "$CEL_SUITE_RT_BIN" "\$@"
EOS
  chmod +x "$cel"
  printf '%s\n' '{"id":"500","ts":"2026-12-20T00:00:00+00:00","to":"owner","from":"demo-orch","kind":"decision","title":"Pick one","fp":"decide:pick","asker":"demo-orch","options":[{"label":"a","tradeoff":"y"}]}' >> "$CEL_INBOX_DIR/demo.jsonl"
  out="$("$CEL_ROOT/bin/cel" decide list 2>"$CEL_INBOX_DIR/err")" || rc=$?
  assert_eq "$rc" 1 || return 1
  case "$out" in *"no open owner decisions"*) echo "a refused read was no decisions: $out"; return 1 ;; esac
  assert_contains "$(cat "$CEL_INBOX_DIR/err")" "a mailbox could not be read" || return 1
  rm -rf "$CEL_INBOX_DIR"
}

# A real format change is a new mailbox protocol: the window does not serve
# mail across it. A runtime that cannot say its protocol is not trusted with
# the mailbox either. Commands the window does not serve keep the refusal.
test_rt_seam_update_window_refuses_another_mailbox_protocol_and_other_commands() {
  local out rc=0 short c
  _seam_fixture "$_SEAM_OTHER"
  short="$(git -C "$CEL_ROOT" rev-parse --short HEAD)"
  cat >"$XDG_DATA_HOME/cel/bin/$_SEAM_OTHER/cel" <<'EOS2'
#!/usr/bin/env bash
if [ "$1" = version ]; then echo "cel 0123456789abcdef0123456789abcdef01234567 mailbox-protocol $RT_PROBE_PROTOCOL profile release"; exit 0; fi
printf '%s\n' "$$" "$@" >"$RT_PROBE_OUT"
EOS2
  out="$(RT_PROBE_PROTOCOL=2 "$CEL_ROOT/bin/cel" inbox count --for widget-orch --workspace demo 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$T"; return 1; }
  assert_eq "$out" "cel: runtime is ${_SEAM_OTHER:0:${#short}}, checkout is $short, and the runtime's mailbox protocol is 2 where the checkout's is 1: run cel update" || { rm -rf "$T"; return 1; }
  [ ! -e "$OUT" ] || { echo "a runtime of another mailbox protocol was handed the mailbox"; rm -rf "$T"; return 1; }
  rc=0; out="$(RT_PROBE_PROTOCOL=x "$CEL_ROOT/bin/cel" inbox count --for widget-orch --workspace demo 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$T"; return 1; }
  assert_contains "$out" "mailbox protocol is unknown" || { rm -rf "$T"; return 1; }
  [ ! -e "$OUT" ] || { echo "a runtime of unknown protocol was handed the mailbox"; rm -rf "$T"; return 1; }
  # the same protocol: served
  RT_PROBE_PROTOCOL=1 "$CEL_ROOT/bin/cel" inbox count --for widget-orch --workspace demo >/dev/null 2>&1 || { rm -rf "$T"; return 1; }
  assert_eq "$(sed -n 2p "$OUT")" inbox || { rm -rf "$T"; return 1; }
  rm -f "$OUT"
  for c in gc steward sandbox; do
    rc=0; out="$(RT_PROBE_PROTOCOL=1 "$CEL_ROOT/bin/cel" "$c" --dry-run 2>&1)" || rc=$?
    assert_eq "$rc" 1 || { echo "cel $c ran in the window"; rm -rf "$T"; return 1; }
    assert_eq "$out" "cel: runtime is ${_SEAM_OTHER:0:${#short}}, checkout is $short: run cel update" || { rm -rf "$T"; return 1; }
  done
  [ ! -e "$OUT" ] || { echo "an unserved command reached the stale runtime"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# Only the verbs that read the mailbox or append to it are served: a verb that
# rewrites mailbox files in place, one the list does not know, and `whoami`
# with an argument (it would ignore one) are refused, never reaching the
# stale runtime.
test_rt_seam_update_window_serves_read_and_append_verbs_only() {
  local out rc v short
  _seam_fixture "$_SEAM_OTHER"
  short="$(git -C "$CEL_ROOT" rev-parse --short HEAD)"
  cat >"$XDG_DATA_HOME/cel/bin/$_SEAM_OTHER/cel" <<'EOS2'
#!/usr/bin/env bash
if [ "$1" = version ]; then echo "cel 0123456789abcdef0123456789abcdef01234567 mailbox-protocol 1 profile release"; exit 0; fi
printf '%s\n' "$@" >>"$RT_PROBE_OUT"
EOS2
  for v in "send x y" read count "wait --check" watch open "resolve 1" whoami; do
    rm -f "$OUT"
    # shellcheck disable=SC2086
    "$CEL_ROOT/bin/cel" inbox $v >/dev/null 2>&1 || { echo "cel inbox $v was refused"; rm -rf "$T"; return 1; }
    assert_eq "$(sed -n 2p "$OUT")" "${v%% *}" || { rm -rf "$T"; return 1; }
  done
  rm -f "$OUT"
  for v in "prune" "prune --dry-run" "migrate --workspace demo" "migrate --workspace demo --apply" "whoami --for root" "rewrite-all" "" "--help"; do
    rc=0
    # shellcheck disable=SC2086
    out="$("$CEL_ROOT/bin/cel" inbox $v 2>&1)" || rc=$?
    assert_eq "$rc" 1 || { echo "cel inbox $v ran in the window"; rm -rf "$T"; return 1; }
    assert_eq "$out" "cel: runtime is ${_SEAM_OTHER:0:${#short}}, checkout is $short: run cel update" || { rm -rf "$T"; return 1; }
  done
  [ ! -e "$OUT" ] || { echo "a refused verb reached the stale runtime: $(cat "$OUT")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A newer caller may pass a flag the older runtime does not know. It must
# refuse it, never drop it and act: every served verb of the REAL runtime,
# in the window, with an unknown flag, fails naming it and writes nothing.
test_rt_seam_update_window_old_runtime_refuses_an_unknown_flag() {
  _seam_window || return 1
  local v out rc
  for v in "send widget-orch hi" read count "wait --check" open "resolve 1796447018191198547"; do
    rc=0
    # shellcheck disable=SC2086
    out="$(cd "$CEL_INBOX_DIR" && CEL_INBOX_ME=widget-orch "$CEL_ROOT/bin/cel" inbox $v --from-the-future x --workspace demo 2>&1)" || rc=$?
    [ "$rc" -ne 0 ] || { echo "cel inbox $v took an unknown flag: $out"; return 1; }
    assert_contains "$out" "cel inbox ${v%% *}: unknown argument '--from-the-future'" || return 1
  done
  rc=0; out="$(timeout 5 "$CEL_ROOT/bin/cel" inbox watch --from-the-future x --workspace demo 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] || { echo "cel inbox watch took an unknown flag (rc $rc): $out"; return 1; }
  assert_contains "$out" "unknown argument '--from-the-future'" || return 1
  [ -z "$(find "$CEL_INBOX_DIR" -name '*.jsonl' -print -quit)" ] || { echo "a refused call wrote to the mailbox"; return 1; }
  rm -rf "$CEL_INBOX_DIR"
}

# Landing and launching are the checkout's own code end to end: refused in
# the window before they touch anything; out of it, they go on to their own
# checks.
test_rt_seam_update_window_refuses_land_and_run() {
  _seam_fixture "$_SEAM_OTHER"
  local out rc=0 short
  short="$(git -C "$CEL_ROOT" rev-parse --short HEAD)"
  out="$(unset CEL_ROLE; "$CEL_ROOT/bin/cel" pr land widget#7 --workspace widget-nowhere 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$out" "cel pr land: runtime is ${_SEAM_OTHER:0:${#short}}, checkout is $short - cel update has not finished; retry once it has (cel update)" || { rm -rf "$T"; return 1; }
  rc=0; out="$("$CEL_ROOT/bin/cel" agent start reviewer --repo widget --pr 7 --workspace widget-nowhere 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$out" "cel agent start: runtime is ${_SEAM_OTHER:0:${#short}}, checkout is $short - cel update has not finished; retry once it has (cel update)" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
  _seam_fixture "$(_seam_head)"
  out="$(unset CEL_ROLE; "$CEL_ROOT/bin/cel" pr land widget#7 --workspace widget-nowhere 2>&1)" || true
  case "$out" in *"cel update has not finished"*) echo "refused out of the window: $out"; rm -rf "$T"; return 1 ;; esac
  rm -rf "$T"
}
