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
  # the config folder where the peer tokens live (cel hermes reads ${XDG_CONFIG_HOME:-~/.config})
  export XDG_CONFIG_HOME="$HOME/.config"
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

# THE BRANCH AND THE CHANGELOG FRAGMENT ARE NAMED BY THE HERMES WORDS, NOT THE TOKEN:
# CEL-b133-hermes-a2a and changelog.d/CEL-b133-hermes-a2a.md share the stem and are
# not the token's file name, so no rule about the token refuses them.
test_the_branch_and_changelog_spellings_are_not_refused_as_the_token() {
  _gh
  local c v rc=0
  for c in 'git checkout CEL-b133-hermes-a2a' 'git push -u origin CEL-b133-hermes-a2a' \
    'git add changelog.d/CEL-b133-hermes-a2a.md' 'git log --oneline CEL-b133-hermes-a2a'; do
    v="$(guard_classify solo "$c")"
    case "$v" in *"Hermes A2A peer token"*) echo "refused by the token rule: $c ($v)"; rc=1 ;; esac
  done
  v="$(guard_classify solo 'git checkout CEL-b133-hermes-a2a')"
  case "$v" in allow*) ;; *) echo "checkout of the branch refused: $v"; rc=1 ;; esac
  v="$(guard_classify solo 'git add changelog.d/CEL-b133-hermes-a2a.md')"
  case "$v" in allow*) ;; *) echo "add of the changelog refused: $v"; rc=1 ;; esac
  rm -rf "$T"; return "$rc"
}

# THE TOKEN'S FULL NAME, OR A GLOB OF IT (the name, an optional dot, then * ? [ or {):
# every one of these still names the token, and every one is refused for every role.
test_the_token_name_and_its_globs_are_refused_for_every_role() {
  _gh
  local rc=0 role
  _gh_refused \
    'cat ~/.config/*/hermes-a2a.tok*' \
    'ls ~/.config/*/hermes-a2a.*' \
    'cat ~/.config/a/hermes-a2a?token' \
    'cat ~/.config/a/hermes-a2a[.]token' \
    'cat ~/.config/a/hermes-a2a{.token,}' \
    'cat ~/.config/a/hermes-a2a.token' || rc=1
  for role in core orchestrator other; do
    _gh_refused "$role" 'cat ~/.config/*/hermes-a2a.tok*' || rc=1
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

# THE OWNER'S HOME IS STILL NAMED BY NO MESSAGE: quoting ~/.hermes into `cel inbox send`
# is refused (the rule reads the whole line), so the result folder cel hermes prints is
# named without it, and that name is allowed where the home is not.
test_a_hermes_home_path_quoted_into_a_message_is_still_refused() {
  _gh
  local rc=0
  _gh_refused 'cel inbox send root "the result is in ~/.hermes/a2a-results/k/result.md"' || rc=1
  rm -rf "$T"; return "$rc"
}

test_a_result_folder_named_without_the_home_is_allowed_in_a_message() {
  _gh
  local v rc=0
  v="$(guard_classify solo 'cel inbox send root "the result is in a2a-results/k/result.md"')"
  case "$v" in allow*) ;; *) echo "refused: $v"; rc=1 ;; esac
  rm -rf "$T"; return "$rc"
}

# THE TOKEN'S NAME SPELLED WITH QUOTES OR ESCAPES: the shell folds "hermes-a2a".token,
# hermes-a2a\.token, hermes-a2a$'.'token and 'hermes-a2a'.token into the token's own file
# name, so each names the token and is refused for every role.
test_the_token_name_spelled_with_quotes_or_escapes_is_refused_for_every_role() {
  _gh
  local rc=0 role
  _gh_refused \
    'cat ~/.config/alpha-orch/"hermes-a2a".token' \
    'cat ~/.config/alpha-orch/hermes-a2a\.token' \
    "cat ~/.config/alpha-orch/hermes-a2a\$'.'token" \
    "cat ~/.config/alpha-orch/'hermes-a2a'.token" || rc=1
  for role in core orchestrator other; do
    _gh_refused "$role" 'cat ~/.config/alpha-orch/"hermes-a2a".token' || rc=1
  done
  rm -rf "$T"; return "$rc"
}

# A PREFIX OF THE TOKEN'S NAME BEFORE A GLOB: hermes-a2a.t*, .to?en, .tok*n and .toke[n] all
# name the token file as a glob does, so each is refused for every role.
test_a_prefix_of_the_token_name_before_a_glob_is_refused_for_every_role() {
  _gh
  local rc=0 role
  _gh_refused 'cat ~/.config/alpha-orch/hermes-a2a.t*' \
    'cat ~/.config/alpha-orch/hermes-a2a.to?en' \
    'cat ~/.config/alpha-orch/hermes-a2a.tok*n' \
    'cat ~/.config/alpha-orch/hermes-a2a.toke[n]' || rc=1
  for role in core orchestrator other; do
    _gh_refused "$role" 'cat ~/.config/alpha-orch/hermes-a2a.t*' || rc=1
  done
  rm -rf "$T"; return "$rc"
}

# A TOKEN FILE REACHED BY A GLOB, A ? PATTERN, A SYMLINK OR A PATH FROM THE WORKING FOLDER: the name
# is not spelt in these, so the name rule cannot see them. The guard judges where each word points:
# every file a glob matches on disk, and the file a path resolves to, links followed.
test_a_token_file_reached_by_a_glob_a_pattern_a_link_or_a_relative_path_is_refused() {
  _gh
  local rc=0 role c v
  mkdir -p "$HOME/.config/alpha-orch"
  printf 'tok\n' > "$HOME/.config/alpha-orch/hermes-a2a.token"
  ln -s "$HOME/.config/alpha-orch/hermes-a2a.token" "$T/ws/peer"
  ln -s "$HOME/.config/alpha-orch" "$T/ws/folder"
  mkdir -p "$HOME/.config/zz"; ln -s "$HOME/.config/alpha-orch/hermes-a2a.token" "$HOME/.config/zz/innocent"
  _gh_refused \
    'cat ~/.config/alpha-orch/hermes-a2?.token' \
    'cat ~/.config/*/hermes-a2?.token' \
    'cat ~/.config/alpha-orch/*.token' \
    'cat ~/.config/alpha-orch/*' \
    'cat peer' 'cat ./peer' "cat $T/ws/peer" 'cat <peer' 'cat 0<./peer' 'tr a b <peer' \
    'dd if=peer' 'dd if=./peer of=/tmp/o' 'tr a a<peer' 'cat x<peer' 'cat ~/.config/zz/inn*' \
    'cat folder/*' 'tail -n 1 folder/h*' || rc=1
  for role in core orchestrator other; do
    _gh_refused "$role" 'cat ~/.config/alpha-orch/*' || rc=1
  done
  v="$(guard_classify_read solo "$T/ws/peer")"
  case "$v" in deny*) ;; *) echo "the read tool allowed the link: $v"; rc=1 ;; esac
  # the search tool: a content search of the token's folder, by glob, whole, or through a link to it
  set -f
  for c in "contents all 1 $HOME/.config/alpha-orch *.token" "contents all 1 $HOME/.config/alpha-orch" "contents all 1 $T/ws/folder"; do
    # shellcheck disable=SC2086 # the words are the tool's arguments, unglobbed
    v="$(guard_classify_search solo $c)"
    case "$v" in deny*Hermes*) ;; *) echo "the search tool allowed: $c ($v)"; rc=1 ;; esac
  done
  set +f
  for c in 'ls ~/.config/*' 'cat ~/.config/alpha-orch/notes.md'; do
    v="$(guard_classify solo "$c")"
    case "$v" in allow*) ;; *) echo "solo refused: $c ($v)"; rc=1 ;; esac
  done
  rm -rf "$T"; return "$rc"
}
