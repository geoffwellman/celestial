# shellcheck shell=bash
# The guard (lib/guard.sh), the Hermes A2A peer tokens and the owner's ~/.hermes,
# judged by the name a command or path spells. Each caller's peer token is
# ~/.config/<alias>/hermes-a2a.token; `cel hermes` reads it, and no agent does.
# ~/.hermes is the owner's Hermes state on this box, host-only. The guard's
# cases are split by subject over tests/guard-*.test.sh; what they share is
# tests/lib/guard-fixture.sh.
source "$CEL_ROOT/tests/lib/guard-fixture.sh"

_gh() { # a home and a pane of this test's own -> $T; the pane's cwd is $T/ws
  T="$(mktemp -d)"; HOME="$T/home"; export HOME; mkdir -p "$HOME" "$T/ws/docs"
  _GUARD_CWD="$T/ws"
}

_gh_refused() { # [role] <command...> -> 1, saying which, when the guard lets one through
  local role=solo c v
  case "$1" in solo|core|orchestrator|other) role="$1"; shift ;; esac
  for c in "$@"; do
    v="$(guard_classify "$role" "$c")"
    case "$v" in deny*) ;; *) echo "$role allowed: $c ($v)"; return 1 ;; esac
  done
}

# THE PEER TOKEN, BY ANY SPELLING THAT NAMES IT: literal, under a variable or
# glob, in a pattern - and for every role, the reviewer's and the core's too.
test_a_hermes_peer_token_is_refused_for_every_role_and_spelling() {
  _gh
  local rc=0 role
  _gh_refused \
    'cat ~/.config/alpha-orch/hermes-a2a.token' \
    'cp "$HOME"/.config/*/hermes-a2a.token /tmp/copy' \
    'head -c 4 ~/.config/beta-orch/hermes-a2a.token | wc -c' \
    'grep -r tok ~/.config/*/hermes-a2a*' \
    'cat ${XDG_CONFIG_HOME:-$HOME/.config}/alpha-orch/hermes-a2a.token' \
    'sed -n 1p ~/.config/beta-orch/hermes-a2a.token' || rc=1
  for role in core orchestrator other; do
    _gh_refused "$role" 'cat ~/.config/alpha-orch/hermes-a2a.token' || rc=1
  done
  rm -rf "$T"; return "$rc"
}

# THE OWNER'S HERMES STATE: ~/.hermes, listed, read or copied - by its spelling.
test_the_owners_hermes_state_is_refused() {
  _gh
  local rc=0
  _gh_refused 'ls ~/.hermes' 'cat ~/.hermes/a2a_audit.jsonl' 'tail -n 3 "$HOME"/.hermes/x' \
    'cp -r ~/.hermes /tmp/hermes-copy' || rc=1
  _gh_refused other 'ls $HOME/.hermes' || rc=1
  rm -rf "$T"; return "$rc"
}

# NOT OVER-REACHED: the command that uses the box's Hermes, its status files, and
# a name that only looks alike (another tool's helper, a brief called after Hermes).
test_cel_hermes_its_status_and_look_alike_names_are_allowed() {
  _gh
  local c v rc=0
  for c in 'cel hermes send --brief-file /tmp/brief.md --title t' 'cel hermes get task-1' \
    'cel hermes list' 'cat ~/.local/share/cel/hermes/alpha-orch/task-1.json' \
    'cat docs/hermes.md' 'cp /tmp/hermes-brief.md ./brief.md' 'cat ~/bin/hermes-a2a-get.sh'; do
    v="$(guard_classify solo "$c")"
    case "$v" in allow*) ;; *) echo "solo refused: $c ($v)"; rc=1 ;; esac
  done
  rm -rf "$T"; return "$rc"
}

# THE READ TOOL AND THE WRITE TOOL, which take a path, not a command line.
test_the_read_and_write_tools_refuse_the_peer_token_and_the_owners_state() {
  _gh
  local p v rc=0
  for p in "$HOME/.config/alpha-orch/hermes-a2a.token" "$HOME/.hermes/a2a_audit.jsonl"; do
    v="$(guard_classify_read solo "$p")"
    case "$v" in deny*) ;; *) echo "read allowed: $p ($v)"; rc=1 ;; esac
    v="$(guard_classify_path solo "$p")"
    case "$v" in deny*) ;; *) echo "write allowed: $p ($v)"; rc=1 ;; esac
  done
  v="$(guard_classify_read solo "$T/ws/docs/hermes.md")"
  case "$v" in allow*) ;; *) echo "read refused: docs/hermes.md ($v)"; rc=1 ;; esac
  rm -rf "$T"; return "$rc"
}
