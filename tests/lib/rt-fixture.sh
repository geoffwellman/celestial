# shellcheck shell=bash
# The real Rust runtime, installed for one test: tests/run.sh builds (or takes
# the box's matching `current`), verifies and copies the binaries into its own
# directory and names the `cel` by CEL_SUITE_RT_BIN. rt_fixture_install links
# that set into this test's $XDG_DATA_HOME/cel/bin/<HEAD>/ and points
# `current` at it - the layout `cel update` leaves - so the test calls a
# ported command through bin/cel exactly as a user does. Nothing outside the
# test's own XDG_DATA_HOME is written.
#
# Every file is sourced first in the run's shared XDG homes, several at once,
# so this runs concurrently on the same folder. `ln -sfn` is unlink-then-
# symlink and two of them race ("Already exists"); each link is made in a
# folder of its own and renamed into place, which is atomic. A pid does not
# make the name: each file has its own pid namespace, so several are pid 3.
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
rt_fixture_install() {
  local head dir src b
  if [ ! -x "${CEL_SUITE_RT_BIN:-}" ]; then
    echo "rt_fixture_install: no built runtime - CEL_SUITE_RT_BIN is unset (tests/run.sh sets it when cargo can build rust/)" >&2
    return 1
  fi
  head="$(git -C "$CEL_ROOT" rev-parse HEAD)" || return 1
  src="${CEL_SUITE_RT_BIN%/*}"
  dir="$XDG_DATA_HOME/cel/bin/$head"
  mkdir -p "$dir" || return 1
  for b in cel cel-watchdog cel-agent; do
    _rt_fixture_link "$src/$b" "$dir/$b" || return 1
  done
  _rt_fixture_link "$head" "$XDG_DATA_HOME/cel/bin/current"
}
# THE MAIL SUITES' SWITCH SEAM: the one variable. CEL_TEST_SWITCH_WS names workspaces (space-separated).
# rt_mail_switch <inbox dir> makes each of them an empty mailbox in that folder, then takes it in charge
# with `cel store switch` run as core, before the test's first command. Unset, it does nothing. A test
# that writes a mailbox file itself cannot pass switched; its suite says so where it skips it.
rt_mail_switch() { # <inbox dir>
  local ws
  for ws in ${CEL_TEST_SWITCH_WS:-}; do
    : > "$1/$ws.jsonl" || return 1
    CEL_ROLE=core CEL_INBOX_DIR="$1" "$CEL_ROOT/bin/cel" store switch "$ws" >/dev/null || {
      echo "rt_mail_switch: cannot switch $ws in $1" >&2
      return 1
    }
  done
}
# The mail of a workspace, one record a line, wherever it is kept: what a test reads in place of the mailbox file.
# Mail that cannot be read ends the test there and then: read as nothing, it would pass every check that something is
# absent or unchanged. Each test is its own process, $$, whatever subshell this runs in.
rt_mail_filed() { "$CEL_ROOT/bin/cel" inbox export --workspace "$1" --if-exists || _rt_mail_unread "$1"; } # <ws>
_rt_mail_unread() { echo "the test cannot read the mail of $1" >&2; kill "$$"; }
# Puts a workspace on files whichever way the suite runs: for a test that crosses the switch itself.
rt_mail_on_files() { ! rt_mail_in_store "$1" || CEL_ROLE=core "$CEL_ROOT/bin/cel" store back "$1" >/dev/null; } # <ws>
# Whether the store has a workspace's mail: its mailbox file is sealed then (no write bit for its owner). The .db alone
# does not say so: it stays after a bring-back.
rt_mail_in_store() { [ -f "$CEL_INBOX_DIR/$1.jsonl" ] && (( ! (8#$(stat -c %a "$CEL_INBOX_DIR/$1.jsonl") & 0200) )); } # <ws>
# Its archive, the same way: the store writes it out, the files have it beside the mailbox. Nothing when there is none.
rt_mail_archived() { # <ws>
  local d
  rt_mail_in_store "$1" || { cat "$CEL_INBOX_DIR/$1.archive.jsonl" 2>/dev/null; return 0; }
  d="$(mktemp -d)" || _rt_mail_unread "$1"
  CEL_ROLE=core "$CEL_ROOT/bin/cel" store export --from "$CEL_INBOX_DIR" --to "$d" --workspace "$1" >/dev/null || _rt_mail_unread "$1"
  cat "$d/$1.archive.jsonl" 2>/dev/null
  rm -rf "$d"
}
# A test that writes or reads a mailbox file itself cannot pass on a switched workspace: its file is sealed,
# and the store holds its mail. Under the seam it prints why and passes; unset, it does nothing and returns 1.
rt_mail_cannot_switch() { # <reason>
  [ -n "${CEL_TEST_SWITCH_WS:-}" ] || return 1
  echo "note: stepped aside on a switched workspace: $1"
  return 0
}
_rt_fixture_link() { # <target> <link>
  local tmp rc=0
  tmp="$(mktemp -d "${2%/*}/.${2##*/}.XXXXXX")" || return 1
  ln -s "$1" "$tmp/link" && mv -fT "$tmp/link" "$2" || rc=1
  rm -rf "$tmp"
  return "$rc"
}
