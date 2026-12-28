# shellcheck shell=bash
# A send names a workspace that exists, or says so. A name no workspace is registered under is still
# queued (status 0, the id on stdout as ever), and one line on stderr says it waits there until one is,
# with "did you mean" when a registered name plainly means it. With no name, standing in no workspace,
# root's mail waits in the first registered workspace (the one core reads), and any other recipient is
# refused with nothing queued. Run from a folder that is no workspace, through the real `cel`.
# (The runner shows a failing test's stdout: each check says its evidence there.)
source "$CEL_ROOT/tests/lib/mail-workspaces.sh"

_un_send() { # <args...> -> MW/out, MW/err and UN_RC (a refusal is a status, not the end of the test)
  UN_RC=0
  mw_cel inbox send "$@" >"$MW/out" 2>"$MW/err" || UN_RC=$?
}

_un_says() { # <what> <pattern> -> stdout evidence on failure: the stderr the send wrote
  case "$(cat "$MW/err")" in *"$2"*) return 0 ;; esac
  echo "$1: stderr has no [$2]: $(cat "$MW/err" | tr '\n' '|')"
  return 1
}

# A name that no workspace is registered under: queued, one line more on stderr than a registered name.
test_an_unregistered_name_is_queued_and_one_line_says_it_waits() {
  mw_setup || return 1
  mw_registry alpha beta
  _un_send bob "hello" --from steward --workspace gamma
  [ "$UN_RC" -eq 0 ] || { echo "status $UN_RC: $(cat "$MW/err")"; return 1; }
  [[ "$(cat "$MW/out")" =~ ^[0-9]{19}$ ]] || { echo "stdout is not one id: [$(cat "$MW/out")]"; return 1; }
  [ "$(grep -c . "$MW/err")" -eq 2 ] || { echo "stderr lines: $(cat "$MW/err" | tr '\n' '|')"; return 1; }
  _un_says "the unregistered name" "no workspace named 'gamma' is registered here" || return 1
  _un_says "the unregistered name" "cel ws list shows the names" || return 1
  [ "$(jq -r .message "$MW/inbox/gamma.jsonl")" = hello ] || { echo "not queued under gamma"; return 1; }
}

# A typo of a registered name is suggested; a name far from all of them is not.
test_a_near_name_is_suggested_and_a_far_one_is_not() {
  mw_setup || return 1
  mw_registry alpha beta
  _un_send bob x --from steward --workspace alph
  _un_says "a near name" "did you mean 'alpha'?" || return 1
  _un_send bob x --from steward --workspace gamma
  case "$(cat "$MW/err")" in *"did you mean"*) echo "a far name was suggested: $(cat "$MW/err")"; return 1 ;; esac
  _un_says "a far name" "no workspace named 'gamma'" || return 1
}

# A registered name gets only the queued line, as before.
test_a_registered_name_gets_no_line() {
  mw_setup || return 1
  mw_registry alpha beta
  _un_send bob x --from steward --workspace alpha
  [ "$UN_RC" -eq 0 ] || { echo "status $UN_RC: $(cat "$MW/err")"; return 1; }
  [ "$(grep -c . "$MW/err")" -eq 1 ] || { echo "stderr lines: $(cat "$MW/err" | tr '\n' '|')"; return 1; }
  _un_says "a registered name" "queued for bob in alpha" || return 1
}

# The same unknown name, sent again: the line says it again.
test_a_second_send_to_the_same_unknown_name_says_it_again() {
  mw_setup || return 1
  mw_registry alpha
  _un_send bob one --from steward --workspace gamma
  _un_send bob two --from steward --workspace gamma
  [ "$UN_RC" -eq 0 ] || { echo "status $UN_RC: $(cat "$MW/err")"; return 1; }
  _un_says "the second send" "no workspace named 'gamma' is registered here" || return 1
  [ "$(wc -l <"$MW/inbox/gamma.jsonl")" -eq 2 ] || { echo "gamma holds $(wc -l <"$MW/inbox/gamma.jsonl") records, want 2"; return 1; }
}

# Root from nowhere: its mail waits in the first registered workspace, where core reads it.
test_root_from_nowhere_waits_in_the_first_registered_workspace() {
  mw_setup || return 1
  mw_registry alpha beta
  _un_send root "to root" --from steward --kind escalation
  [ "$UN_RC" -eq 0 ] || { echo "status $UN_RC: $(cat "$MW/err")"; return 1; }
  _un_says "root from nowhere" "queued for root in alpha" || return 1
  [ "$(grep -c . "$MW/err")" -eq 1 ] || { echo "stderr lines: $(cat "$MW/err" | tr '\n' '|')"; return 1; }
  [ "$(jq -r .message "$MW/inbox/alpha.jsonl")" = "to root" ] || { echo "root's mail is not in alpha"; return 1; }
  [ ! -e "$MW/inbox/default.jsonl" ] || { echo "root's mail went to default"; return 1; }
}

# A registry a person has edited (a comment, a blank line, another indent) names the same first workspace to a
# send as to the shell's own reading of it.
test_root_from_nowhere_reads_a_registry_edited_by_hand_as_the_shell_does() {
  local text want n=0
  mw_setup || return 1
  for text in 'workspaces:\n\n  alpha:\n    path: /x\n\n  beta:\n    path: /y\n' \
    'workspaces:\n    alpha:\n        path: /x\n    beta:\n        path: /y\n' \
    'workspaces: # all\n  # note: mine\n  "alpha": # one\n    path: /x\n# note: the other\n  beta:\n    path: /y\n'; do
    n=$((n + 1))
    printf '%b' "$text" >"$CEL_REGISTRY"
    want="$(source "$CEL_ROOT/lib/common.sh"; source "$CEL_ROOT/lib/registry.sh"; registry_names | sed -n 1p)"
    [ "$want" = alpha ] || { echo "file $n: the shell reads [$want] first"; return 1; }
    _un_send root "to root $n" --from steward --kind escalation
    [ "$UN_RC" -eq 0 ] || { echo "file $n: status $UN_RC: $(cat "$MW/err")"; return 1; }
    _un_says "file $n" "queued for root in alpha" || return 1
  done
  [ "$(find "$MW/inbox" -name '*.jsonl' | wc -l)" -eq 1 ] || { echo "mail in: $(ls "$MW/inbox" | tr '\n' ' ')"; return 1; }
}

# Any other recipient from nowhere: refused, status not 0, nothing on stdout, one line on stderr asking
# for --workspace, and no mailbox written at all.
test_another_reader_from_nowhere_is_refused_and_nothing_is_written() {
  mw_setup || return 1
  mw_registry alpha
  _un_send bob "not for you" --from steward
  [ "$UN_RC" -ne 0 ] || { echo "a send to bob from nowhere was queued"; return 1; }
  [ -z "$(cat "$MW/out")" ] || { echo "stdout: $(cat "$MW/out")"; return 1; }
  [ "$(grep -c . "$MW/err")" -eq 1 ] || { echo "stderr lines: $(cat "$MW/err" | tr '\n' '|')"; return 1; }
  _un_says "the refusal" "--workspace <name>" || return 1
  [ -z "$(find "$MW/inbox" -name '*.jsonl')" ] || { echo "a mailbox was written: $(find "$MW/inbox" -name '*.jsonl')"; return 1; }
}

# No workspace registered at all: root from nowhere is refused the same way, nothing written.
test_with_no_workspace_registered_root_from_nowhere_is_refused() {
  mw_setup || return 1
  mw_registry
  _un_send root "anyone?" --from steward --kind escalation
  [ "$UN_RC" -ne 0 ] || { echo "root's mail was queued with no workspace registered"; return 1; }
  [ -z "$(cat "$MW/out")" ] || { echo "stdout: $(cat "$MW/out")"; return 1; }
  [ "$(grep -c . "$MW/err")" -eq 1 ] || { echo "stderr lines: $(cat "$MW/err" | tr '\n' '|')"; return 1; }
  [ -z "$(find "$MW/inbox" -name '*.jsonl')" ] || { echo "a mailbox was written: $(find "$MW/inbox" -name '*.jsonl')"; return 1; }
}

# A registry that cannot be read: nothing is known, so a named unregistered name gets no line.
test_with_no_registry_file_a_named_send_says_nothing_extra() {
  mw_setup || return 1
  rm -f "$CEL_REGISTRY"
  _un_send bob x --from steward --workspace gamma
  [ "$UN_RC" -eq 0 ] || { echo "status $UN_RC: $(cat "$MW/err")"; return 1; }
  [ "$(grep -c . "$MW/err")" -eq 1 ] || { echo "stderr lines: $(cat "$MW/err" | tr '\n' '|')"; return 1; }
}

# Inside a sandbox: the launcher names the mailbox and there is no registry, so nothing extra is said.
test_inside_a_sandbox_nothing_extra_is_said() {
  mw_setup || return 1
  mw_registry alpha
  mkdir -p "$MW/outbox"
  UN_RC=0
  ( cd "$MW/empty" && CEL_INBOX_WS=gamma CEL_INBOX_ME=w1 CEL_INBOX_DIR="$MW/inbox" CEL_OUTBOX_DIR="$MW/outbox" \
      "$XDG_DATA_HOME/cel/bin/current/cel-agent" inbox send bob x >"$MW/out" 2>"$MW/err" ) || UN_RC=$?
  [ "$UN_RC" -eq 0 ] || { echo "status $UN_RC: $(cat "$MW/err")"; return 1; }
  [ "$(grep -c . "$MW/err")" -eq 1 ] || { echo "stderr lines: $(cat "$MW/err" | tr '\n' '|')"; return 1; }
  _un_says "the sandbox send" "outbox" || return 1
}
