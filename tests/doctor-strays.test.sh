# shellcheck shell=bash
# cel doctor's line for mailboxes no workspace is registered under (lib/doctor.sh doctor_strays_lines):
# one warning per such mailbox - its count, when its earliest unread mail was filed, its main recipients
# and the command that reads it - and one for each mailbox that cannot be read; nothing when nothing waits.
# The warning goes once that mail is read. The function is taken from lib/doctor.sh as it stands; the
# warning is the only thing stubbed (c_warn prints it), and `cmd_inbox` runs the real `cel inbox strays`.
source "$CEL_ROOT/tests/lib/mail-workspaces.sh"

_dsy_load() {
  eval "$(sed -n '/^doctor_strays_lines() {/,/^}/p' "$CEL_ROOT/lib/doctor.sh")"
  cmd_inbox() { /bin/bash "$CEL_ROOT/bin/cel" inbox "$@"; }
  c_warn() { printf 'WARN %s\n' "$*"; }
}

_dsy_fill() { # a mailbox no workspace is registered under: one to root, two to bob
  mw_registry alpha
  mw_cel inbox send root "m1" --from steward --workspace gone --kind escalation >/dev/null 2>&1
  mw_cel inbox send bob "b1" --from steward --workspace gone >/dev/null 2>&1
  mw_cel inbox send bob "b2" --from steward --workspace gone >/dev/null 2>&1
}

test_doctor_warns_once_per_stray_mailbox_with_the_command_that_reads_it() {
  mw_setup || return 1
  _dsy_load
  _dsy_fill
  local out rc
  out="$(doctor_strays_lines)"; rc=$?
  assert_eq "$rc" 0 || return 1
  assert_eq "$(grep -c '^WARN ' <<<"$out")" 1 || { echo "$out"; return 1; }
  assert_contains "$out" "WARN gone: 3 unread since " || { echo "$out"; return 1; }
  assert_contains "$out" "for bob (2), root (1)" || { echo "$out"; return 1; }
  assert_contains "$out" "cel inbox read --for bob --workspace gone" || { echo "$out"; return 1; }
}

# Nothing waits: no line at all.
test_doctor_says_nothing_when_no_stray_mail_waits() {
  mw_setup || return 1
  _dsy_load
  mw_registry alpha
  mw_cel inbox send bob "x" --from steward --workspace alpha >/dev/null 2>&1
  local out
  out="$(doctor_strays_lines)" || return 1
  assert_eq "$out" "" || { echo "doctor said: $out"; return 1; }
}

# A mailbox that cannot be read is named as well.
test_doctor_names_a_mailbox_that_cannot_be_read() {
  mw_setup || return 1
  _dsy_load
  mw_registry alpha
  printf 'not a message\n' >"$MW/inbox/broken.jsonl"
  local out
  out="$(doctor_strays_lines)" || return 1
  assert_contains "$out" "WARN broken: its mail cannot be read" || { echo "$out"; return 1; }
}

# The warning goes once the mail is read: root's and bob's, read in turn.
test_the_warning_goes_once_its_mail_is_read() {
  mw_setup || return 1
  _dsy_load
  _dsy_fill
  mw_cel inbox read --for bob --workspace gone >/dev/null 2>&1
  local out
  out="$(doctor_strays_lines)"
  assert_contains "$out" "for root (1)" || { echo "$out"; return 1; }
  mw_cel inbox read --for root --workspace gone >/dev/null 2>&1
  out="$(doctor_strays_lines)" || return 1
  assert_eq "$out" "" || { echo "still warned after everything was read: $out"; return 1; }
}
