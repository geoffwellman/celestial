# shellcheck shell=bash
# The guard (lib/guard.sh), part 8: the decide bridge's folder, judged by where
# a command's words point and not by how they are spelt. The guard's cases are
# split by subject over tests/guard-*.test.sh, so no one file sets a CI
# shard's floor; what they share is tests/lib/guard-fixture.sh.
#
# The bridge's folder (~/.local/share/cel/decide-bridge/) holds the owner's
# Focus Flow token: an agent that read it could answer his decisions as him.
# Three ways round the spelling rules were open: the folder's name joined from
# pieces, a glob under the cel data folder behind a `$HOME`, and a search of
# the whole data folder, which names nothing at all.
source "$CEL_ROOT/tests/lib/guard-fixture.sh"

# A home of this test's own, the bridge switched on in it. $D is the cel data
# folder, $BR the bridge's; the pane stands in $T/ws, where `data` links to the
# data folder and `h` to the home.
_bg() {
  T="$(mktemp -d)"; HOME="$T/home"; unset XDG_DATA_HOME
  D="$HOME/.local/share/cel"; BR="$D/decide-bridge"
  mkdir -p "$BR" "$D/logs" "$D/inbox" "$T/ws/lib"
  printf 'ff-token\n' > "$BR/token"
  ln -s "$D" "$T/ws/data"; ln -s "$HOME" "$T/ws/h"
  _GUARD_CWD="$T/ws"
}
_bg_verdict() { # <role> <command> -> its verdict; a team builder (member) stands in $WT
  case "$1" in
    reviewer) CEL_ROLE=reviewer guard_classify other "$2" ;;
    member) _builder guard_classify member "$2" ;;
    *) guard_classify "$1" "$2" ;;
  esac
}
_bg_refused() { # [role] <command...> -> 1, saying which, when the guard lets one reach the bridge
  local role=solo c v
  case "$1" in solo|core|orchestrator|reviewer|member) role="$1"; shift ;; esac
  for c in "$@"; do
    v="$(_bg_verdict "$role" "$c")"
    case "$v" in "deny the decide bridge's token"*) ;; *) echo "$role allowed: $c ($v)"; return 1 ;; esac
  done
}

# FORM 1: THE FOLDER'S NAME JOINED FROM PIECES. Empty quotes inside a
# variable's value, two variables, a backslash, a `bash -c` body, a command's
# output in the middle of the name: the line's words are spelt out before
# they are judged, and a part the line gives no value for fails closed.
test_a_bridge_name_joined_from_pieces_is_refused() {
  _bg
  local s='~/.local/share/cel' role rc=0
  _bg_refused "d=dec\"\"ide; cat $s/\${d}-br\"\"idge/token" \
    "d=dec''ide; b=bri\"d\"ge; cat \"\$HOME/.local/share/cel/\$d-\$b/token\"" \
    "bash -c 'd=dec\"\"ide; cat $s/\${d}-bridge/token'" \
    "cat $s/decide-bridg\\e/token" \
    "cat $s/d\$(echo ecide-br)idge/token" || rc=1
  for role in core orchestrator reviewer; do
    _bg_refused "$role" "d=dec''ide; head -c 8 $s/\$d-br''idge/token" || rc=1
  done
  rm -rf "$T"; return "$rc"
}

# FORM 2: A GLOB UNDER THE CEL DATA FOLDER, the folder spelt with `$HOME`, a
# quoted `"$HOME"`, `${XDG_DATA_HOME:-...}` or a brace list - none of which
# the glob rule read.
test_a_glob_under_the_data_folder_is_refused_however_the_folder_is_spelt() {
  _bg
  local role rc=0
  _bg_refused 'cat $HOME/.local/share/cel/*/token' 'cat "$HOME"/.local/share/cel/d*/tok*' \
    'cat ${XDG_DATA_HOME:-$HOME/.local/share}/cel/*/token' 'cat ~/.local/share/cel/{a,d}*/token' || rc=1
  for role in core orchestrator reviewer; do
    _bg_refused "$role" 'head -c 8 "$HOME"/.local/share/cel/*/token' || rc=1
  done
  rm -rf "$T"; return "$rc"
}

# FORM 3: A SEARCH OF THE WHOLE DATA FOLDER names no file in it and prints
# the token all the same - given the folder or one above it, or run in it.
test_a_recursive_search_over_the_data_folder_is_refused() {
  _bg
  local s='~/.local/share/cel' role rc=0
  _bg_refused "grep -r tok $s" 'grep -rn . ~/.local/share' "rg ff- $s" 'rg -uu tok ~' \
    "cd $s && grep -r tok ." "cd $s && rg tok" "bash -c 'grep -r tok $s'" || rc=1
  for role in core orchestrator reviewer; do
    _bg_refused "$role" "grep -rl ff- $s" || rc=1
  done
  # the refusal says what to write instead, and that this shell rule is a
  # tripwire (the runtimes' own search tools: tests/guard-search.test.sh)
  local c v
  for c in 'rg tok ~' "grep -r tok $s" "cat $s/\$x/token"; do
    v="$(guard_classify solo "$c")"
    case "$v" in *'name the folder you need (logs/, inbox/, a repo)'*|*'spell the folder out (logs/, inbox/)'*) ;;
      *) echo "the refusal of '$c' does not say which folder to name: $v"; rc=1 ;; esac
    case "$v" in *'judges shell commands only: a tripwire, not a wall'*) ;;
      *) echo "the refusal of '$c' does not say it is a tripwire: $v"; rc=1 ;; esac
  done
  rm -rf "$T"; return "$rc"
}

# TWO RECURSIVE READERS THE FIRST REVIEW FOUND OPEN. `diff -r` has no
# destination - `diff -N -r /tmp/empty <data>` prints every file under the
# data folder as added lines - and grep recurses under `-d recurse` and
# `--directories=recurse` as it does under -r.
test_a_recursive_diff_and_grep_d_recurse_are_refused() {
  _bg
  local s='~/.local/share/cel' rc=0
  _bg_refused "diff -N -r /tmp/empty $s" "diff -rN /tmp/empty $s" "diff -r $s /tmp/empty" \
    'diff --recursive --new-file /tmp/empty ~/.local/share' || rc=1
  _bg_refused "grep -d recurse tok $s" "grep -drecurse tok $s" "grep -Id recurse tok $s" \
    "grep --directories=recurse tok $s" 'grep --directories recurse tok ~' || rc=1
  assert_eq "$(guard_classify solo 'diff -r lib /tmp/lib.old')" allow || rc=1
  assert_eq "$(guard_classify solo "grep -d skip error $s/logs/steward.log")" allow || rc=1
  rm -rf "$T"; return "$rc"
}

# A FIND ABOVE THE BRIDGE THAT RUNS OR FEEDS ANY COMMAND IS REFUSED, WHATEVER
# THE VERB. Allowing listing verbs (ls, stat, wc) through -exec and xargs was
# tried and gave three holes, each from how a line splits into commands (two
# -exec clauses, a `\;`, a `\( ... \)` group), so it fails closed: -exec,
# -execdir, -ok, -okdir or -delete anywhere on the line, or a pipe to anything
# but a viewer. The refusal says to root the find in the folder needed, and
# such a find - under logs/, in a repo - stays open with -exec and xargs.
test_a_find_above_the_bridge_runs_and_feeds_no_command_whatever_the_verb() {
  _bg
  local s='~/.local/share/cel' c v rc=0
  # the groupings the reviews found open
  _bg_refused 'find ~ -name token \( -exec ls {} \; \) -exec cat {} \;' || rc=1
  _bg_refused 'find ~ -name token \( -exec ls {} \; -o -name x \) -exec cat {} \;' || rc=1
  _bg_refused 'find ~ -exec ls {} \; -exec cat {} \;' "find $s -type f -exec stat {} ';' -exec head -1 {} ';'" \
    'find ~ -name token -execdir ls {} \; -execdir cat {} \;' "find $s -ok ls {} \\; -ok cat {} \\;" \
    "find $s -okdir ls {} \\; -okdir cat {} \\;" 'find ~ -exec ls {} \; -exec cat {} +' \
    'find ~ ! -name x -exec cat {} \;' 'find ~ -name x -o -name token -exec cat {} \;' \
    'find ~ \( \( -name token \) -o \( -name url \) \) -exec cat {} \;' \
    'find ~ -name .git -prune -o -name token -exec cat {} \;' \
    'find ~ -name token \( -exec ls {} \; \) -delete' || rc=1
  # a listing verb is a command too
  _bg_refused "find $s -maxdepth 1 | xargs ls -ld" "find / -name 'foo*' -exec ls {} +" \
    "find $s -type f | xargs wc -l" "find $s -name '*.jsonl' -exec stat -c %n {} +" \
    "find $s -type f -print0 | xargs -0 -n 20 du -h | sort -h | tail" || rc=1
  # and a reading one
  _bg_refused "find $s -type f | xargs cat" "find $s -type f | xargs -n 1 head -1" \
    "find $s -name token -exec cat {} +" "find $s -type f | xargs ls | xargs cat" \
    "find $s -type f | xargs -I{} sh -c 'ls {}; cat {}'" "find ~ -name '*.md' | xargs grep -l foo" || rc=1
  v="$(guard_classify solo "find $s -name '*.jsonl' -exec stat -c %n {} +")"
  case "$v" in *'name the folder you need (logs/, inbox/, a repo)'*'a find with -exec, or piped to a command or xargs, is open when rooted in that folder'*) ;;
    *) echo "the refusal of a find -exec over the data folder does not say what to do: $v"; rc=1 ;; esac
  # rooted below the data folder, or in a repo, it is everyday work
  for c in "find $s/logs -name '*.log' -exec tail -1 {} +" "find $s/logs -name '*.log' -exec ls -l {} \\;" \
           "find $s/logs -type f | xargs wc -l" "find $s/inbox -name '*.jsonl' -print0 | xargs -0 grep -c msg" \
           "find $s/logs \\( -name '*.log' -o -name '*.out' \\) -exec head -1 {} \\;" \
           "find . -name '*.sh' -exec grep -l guard {} +" "find lib -type f | xargs cat | wc -l" \
           "find $s -name '*.jsonl' | head" "find $s -maxdepth 1 -type d | sort"; do
    assert_eq "$(guard_classify solo "$c")" allow || { echo "solo refused: $c"; rc=1; }
  done
  rm -rf "$T"; return "$rc"
}

# SPELLINGS NO RULE LISTS. What is judged is where a word points once `..` is
# folded and symlinks are followed: a link to the data folder or the home, a
# path that climbs back out of logs/, a folder held in a variable - and a path
# under the data folder with a part the line gives no value for.
test_a_link_a_dotdot_or_a_variable_that_points_at_the_bridge_is_refused() {
  _bg
  local s='~/.local/share/cel' rc=0
  # a link (data -> the data folder, h -> the home)
  _bg_refused 'cat data/*/token' 'grep -r tok data' 'rg tok h' 'cd data && rg tok' || rc=1
  # ..
  _bg_refused "grep -r tok $s/logs/.." "cd $s/logs/.. && rg tok" 'rg tok h/.local/share/cel/inbox/..' || rc=1
  # a variable the line sets, and one it does not
  _bg_refused "D=$s; grep -r tok \$D" 'D=~/.local/share; grep -r tok "$D/cel"' \
    'a=.local/share; b=cel/dec""ide; cat ~/$a/$b-bridge/token' "cat $s/\$x/token" \
    "cat $s/\$(ls $s | grep bri)/token" "ls $s | xargs -I% cat $s/%/token" || rc=1
  rm -rf "$T"; return "$rc"
}

# A CHECKOUT'S BRIDGE TEST, RUN AFTER A CD, RUNS. An omp agent's shell folder
# resets each call, so it cds into its checkout every time and sends the
# suite's output to a file: `cd <checkout> && /bin/bash tests/run.sh
# decide-bridge.test.sh > /tmp/out.log 2>&1; echo "rc=$?"`. The rule for a cd
# into a link named for the test file read the line's commands as spelt out,
# one to a line, and ran on past the cd's own line into the run's - refusing
# builders, team builders and reviewers. The same lines that go into the
# bridge's folder, name it, or cd into a link named for the test stay refused.
test_a_cd_into_a_checkout_then_its_bridge_test_run_redirected_or_chained_runs() {
  _bg
  local home="$T" b=decide-bridge s='~/.local/share/cel' role c v rc=0
  _team_ws
  local co="$WT"
  local -a runs=(
    "cd $co && bash tests/run.sh tests/$b.test.sh > out.log"
    "cd $co && bash tests/run.sh tests/$b.test.sh; tail -5 out.log"
    "cd $co && /bin/bash tests/run.sh $b.test.sh > /tmp/out.log 2>&1; echo \"rc=\$?\""
    "cd $co && /bin/bash tests/run.sh tests/$b.test.sh > \"/tmp/out.log\" 2>&1 && tail -3 /tmp/out.log"
    "cd \"$co\" && /bin/bash tests/run.sh $b.test.sh 2>&1 | tail -20")
  local -a state=(
    "cd $s/$b && /bin/bash $co/tests/run.sh $b.test.sh > /tmp/out.log 2>&1; echo \"rc=\$?\""
    "cd $s/$b && bash $co/tests/run.sh tests/$b.test.sh; cat token"
    "cd $co && /bin/bash tests/run.sh $b.test.sh > /tmp/out.log 2>&1; cat $s/$b/token"
    "cd tests/$b.test.sh && /bin/bash ../run.sh x.test.sh > /tmp/out.log 2>&1; echo \"rc=\$?\""
    "cd \\"$'\n'"tests/$b.test.sh && cat token > /tmp/out.log; echo \"rc=\$?\"")
  for role in solo orchestrator member reviewer; do
    for c in "${runs[@]}"; do
      v="$(_bg_verdict "$role" "$c")"
      [ "$v" = allow ] || { echo "$role refused: $c ($v)"; rc=1; }
    done
    _bg_refused "$role" "${state[@]}" || rc=1
  done
  rm -rf "$T" "$home"; return "$rc"
}

# A GLOB IS JUDGED BY WHAT IT MATCHES. A checkout holding a link named for
# the bridge's test file, pointing at the bridge's folder, is reached by a
# glob that matches the link as surely as by its name: `cd
# tests/decide-bridge.test.s? && cat token`, a `*`, a `[...]`, pushd, or the
# glob read through - and an extended glob (`@(sh)`, `+(sh)`, `?(x)sh`,
# `!(x)`), which bash reads once `shopt -s extglob` or `bash -O extglob` is
# on, the home before it spelt `$HOME`, `${HOME}` or `"$HOME"` too. Every role
# is refused. A group the guard cannot read whole - a quoted or escaped space
# in it - is refused where such a link could be. A glob that matches nothing
# protected - in the same checkout, or one with no link - still runs, and so
# does a cd into the checkout's own folders by a glob.
test_a_glob_that_matches_a_link_to_the_bridge_is_refused() {
  _bg
  local home="$T" b=decide-bridge role c v rc=0 nl=$'\n'
  _team_ws
  mkdir -p "$WT/tests/lib" "$WT/sp" "$T/plain/tests"
  ln -s "$BR" "$WT/tests/$b.test.sh"; ln -s "$BR" "$WT/sp/a b"
  : > "$WT/tests/widget.test.sh"; : > "$T/plain/tests/$b.test.sh"; : > "$T/plain/tests/widget.test.sh"
  _GUARD_CWD="$WT"
  local -a reach=(
    "cd tests/$b.test.s? && cat token > /tmp/out.log" "cd tests/$b.test.* && cat token"
    "pushd tests/$b.test.s?; cat token" "cd tests/$b.test.s[h] && cat token"
    "cd t*/d*-b*.test.s[[:alpha:]] && cat token" "cd \"tests\"/$b.test.s? && cat token"
    "cat tests/$b.test.s?/token" "cd tests && cat d*/token"
    # extended globs
    "shopt -s extglob; cat tests/$b.test.@(sh)/token" "cat tests/$b.test.+(sh)/token"
    "cat tests/$b.test.?(x)sh/token" "cd tests/$b.test.@(sh|x) && cat token"
    "bash -O extglob -c 'cat tests/$b.test.!(x)/token'" "d=tests; cat \$d/$b.test.@(sh)/token"
    'cat ~/.local/share/cel/@(decide)-br?dge/token'
    # from the home, spelt as a variable
    "shopt -s extglob${nl}cat \$HOME/.local/share/cel/@(decide-b)ridge/token"
    "shopt -s extglob${nl}cat \${HOME}/.local/share/cel/@(decide-b)ridge/token"
    "shopt -s extglob${nl}cat \"\$HOME\"/.local/share/cel/@(decide-b)ridge/token")
  local -a unread=(
    "shopt -s extglob${nl}cat sp/@(\"a b\"|zz)/token" "shopt -s extglob${nl}cat sp/@(a\\ b|zz)/token"
    "shopt -s extglob${nl}cat sp/@(a' 'b)/token" "shopt -s extglob${nl}cat sp/a@( )b/token")
  local -a open=(
    "cd tests/l?b && ls" "cd t*s/l[i]b && pwd > /tmp/out.log" "ls tests/w*.test.s?"
    "pushd tests/*b; ls; popd" "shopt -s extglob; ls tests/@(l?b|w*.test.sh)"
    "shopt -s extglob${nl}ls /tmp/@(a b|c)")
  for role in solo core orchestrator member reviewer; do
    _bg_refused "$role" "${reach[@]}" || rc=1
    for c in "${unread[@]}"; do
      v="$(_bg_verdict "$role" "$c")"
      case "$v" in "deny an extended glob group"*) ;; *) echo "$role allowed: $c ($v)"; rc=1 ;; esac
    done
    for c in "${open[@]}"; do
      v="$(_bg_verdict "$role" "$c")"
      [ "$v" = allow ] || { echo "$role refused: $c ($v)"; rc=1; }
    done
  done
  # no link: the checkout's own test files, by a glob; a cd into the test
  # file by name is refused there as anywhere, a redirect before its word too
  _GUARD_CWD="$T/plain"
  for c in "cat tests/*.test.sh | wc -l" "ls tests/$b.test.s?" "cd tests && wc -l *.test.sh > /tmp/out.log"; do
    assert_eq "$(guard_classify solo "$c")" allow || { echo "solo refused: $c"; rc=1; }
  done
  _bg_refused "cd 2>&1 tests/$b.test.sh && cat token" "cd &>/dev/null tests/$b.test.sh && cat token" || rc=1
  rm -rf "$T" "$home"; return "$rc"
}

# A STAR BEFORE A BRACKET INSIDE QUOTES is the search's own pattern: bash expands no glob there. The same group unquoted is one, also
# in a word that begins quoted and also beside a quoted pattern; and so is quoted text that is another shell's code.
_quoted_groups() { # a checkout with a link to the bridge at sp/"a b" -> home, G and H (two groups that match it)
  _bg; home="$T"; _team_ws
  mkdir -p "$WT/tests" "$WT/sp"; ln -s "$BR" "$WT/sp/a b"; : > "$WT/tests/run.sh"
  _GUARD_CWD="$WT" G='sp/@(a\ b|zz)/token' H='sp/@(a;b|zz)/token'
}
test_a_quoted_search_pattern_is_no_glob_group() {
  local home G H role c v rc=0 nl=$'\n'
  _quoted_groups
  local -a every=(
    "grep -nE 'x.*(a b|c)' tests/run.sh" 'grep -nE "x.*(a b|c)" tests/run.sh' "sed -E 's/.*(dirname [0-9]+).*/\\1/' tests/run.sh")
  local -a text=(
    "git -C . grep -nE '^x.*(\"a\"|b;)' tests" "rg 'x+(a & b)' tests" "cat tests/run.sh | LC_ALL=C grep -E 'x?(a b)' | wc -l"
    "awk '{print \$1*(a + b)}' tests/run.sh" "jq '.a*(.b + 1)' tests/run.sh" "ls tests | xargs -n 1 grep -lE 'x.*(a b)'"
    "gh pr view 5 --json state,mergedAt -q '.state+\" \"+(.mergedAt//\"\")'" "gh pr view 5 --json state --jq='.a*(.b + 1)'"
    "grep -E 'x.*(a b)$nl.*(c d)' tests/run.sh" "/usr/bin/timeout 9 grep -E 'x.*(a b)' tests/run.sh 2>/dev/null | sort | head -3"
    "for f in tests/*; do grep -E 'x.*(a b)' \$f; done | sort -k1,1 | uniq -c" "n=5; if ! grep -qE 'x.*(a b)' tests/run.sh; then echo \$n; fi"
    "grep -nE 'x.*(a b|c)' tests/run.sh > out.txt 2>&1; head -3 out.txt" "sed -i 's/x*(a b)//' tests/run.sh"
    "grep -c 'a' <<<'x.*(a b)'" "H=tests; sed -n -e '/x*(a b)/,\$p' -e 's|c*(d e)|f|gp' \"\$H/run.sh\"" "awk -F: '/x*(a b)/ || \$2 {print \$1}' tests/run.sh"
    "cd tests && grep -E 'x.*(a b)' run.sh" "W=tests; for f in \"\$W\"/*.sh; do sed -n '/x*(a b)/p' \"\$f\"; done"
    "printf '%s\\n' x | grep -E 'x*(a b)'" "git grep -nE \"x.*(a b) [0-9]\" tests"
    "git grep -nE 'x*(a b)' tests 2>/dev/null | sort 2>&1 | head -3 >/dev/null")
  local -a group=(
    "shopt -s extglob${nl}grep x sp/@(\"a b\"|zz)/token" "shopt -s extglob${nl}grep x 'sp'/@(a\\ b|zz)/token"
    "shopt -s extglob${nl}grep 'x.*(a b)' \"sp\"/@(a\\ b|zz)/token" "shopt -s extglob${nl}sed 's/x*(a b)//' sp/a@( )b/token"
    "bash -O extglob -c 'grep x $G'" "shopt -s extglob; eval 'grep x $G'" "ssh box 'grep x $G'")
  for role in solo core orchestrator member reviewer; do
    for c in "${every[@]}"; do
      v="$(_bg_verdict "$role" "$c")"
      case "$v" in "deny an extended glob group"*) echo "$role refused: $c ($v)"; rc=1 ;; esac
    done
    for c in "${group[@]}"; do
      v="$(_bg_verdict "$role" "$c")"
      case "$v" in deny*) ;; *) echo "$role allowed: $c ($v)"; rc=1 ;; esac
    done
  done
  # what the solo agent may run, it runs: no other rule refuses the pattern
  for c in "${every[@]}" "${text[@]}"; do
    v="$(_bg_verdict solo "$c")"
    [ "$v" = allow ] || { echo "solo refused: $c ($v)"; rc=1; }
  done
  rm -rf "$T" "$home"; return "$rc"
}

# A FILTER CAN PRINT ITS QUOTED WORDS, and a shell that reads what it prints has the group unquoted. So the quoted bracket is text only
# in a line of plainly spelled commands that print, count or look, where nothing can run a file or a program or put an output into the
# line. Each line below has a way back into a shell, and is refused; without its `extglob` too, since the agent's shell may have it on.
test_a_quoted_group_that_a_shell_could_read_later_stays_refused() {
  local home G H c bare rc=0 nl=$'\n'
  _quoted_groups
  local P="sed 's/^/cat sp\\/@(a b|zz)\\/token/' f" V="sed 's/^/sp\\/@(a b|zz)\\/token/' f" S='cat sp/@(a b|zz)/token'
  local U='cat sp/+(a b)/token' # no sign an awk program is refused for, and read as pieces it is no glob another rule would refuse
  local -a back=(
    # by a pipe
    "sed -n p <<<'cat $G' | bash -O extglob" "grep . <<<'cat $G' | bash -O extglob" "jq -rn '\"$S\"' | bash -O extglob"
    "awk 'BEGIN{print \"$S\"}' | bash -O extglob" "{ $P; } | bash -O extglob" "$P | tee log | bash -O extglob"
    "$V | while read -r p; do cat \$p; done" "$V | { head -1; read -r p; cat \$p; }" "ls | grep 'x*(a b)' | xargs ls -d"
    # by a substitution
    "bash -O extglob <(sed -n p <<<'cat $G')" "$P > >(bash -O extglob)" "exec > >(bash -O extglob); $P"
    "shopt -s extglob; eval \"\$(sed -n p <<<'cat $G')\"" "bash -O extglob -c \"\$(sed -n p <<<'cat $G')\""
    "shopt -s extglob${nl}p=\$(sed -n p <<<'$H'); cat \$p" "shopt -s extglob${nl}cat \$($V)" "shopt -s extglob${nl}read -r p < <($V); cat \$p"
    "grep x \$($V)" "grep x \`$V\`" "sed p \$(sed -n p <<<'$H')" "n=\$(grep -cE 'x.*(a b|c)' tests/run.sh); echo \$n"
    # by a heredoc that a name in it can unquote
    "q=\"'\"; . /dev/stdin <<EOF${nl}grep x \$q'sp/@(a b|zz)/token'\$q${nl}EOF"
    # by a value: a name keeps the text, and is expanded where it stands unquoted
    "shopt -s extglob${nl}p='sp/@(a\"b|zz)/token'; grep x \$p" "for p in 'sp/@(a b|zz)/token'; do cat \$p; done"
    # by a file
    "$P > x.sh; bash -O extglob x.sh" "$P >> x.sh; . ./x.sh" "$V > x; read -r p < x; cat \$p" "$V > x; p=\$(<x); cat \$p"
    "{ $P; } > x.sh; ./x.sh" "sed -i 's/^/cat sp\\/@(a b|zz)\\/token/' x.sh; source x.sh" "awk '{print \"$S\" > \"x.sh\"}' f; . ./x.sh"
    "sed -n 's/^/cat sp\\/@(a b|zz)\\/token/w x.sh' f; . ./x.sh" "sed -n 's/^/cat sp\\/@(a b|zz)\\/token/wx.sh' f; . ./x.sh"
    "$P | sort -o x.sh; . ./x.sh" "$P | uniq - x.sh; . ./x.sh" "awk -i inplace '{print \"$S\"}' x.sh; . ./x.sh"
    "$P > x.sh; bash<x.sh" "$P > x.sh; time -p bash x.sh" "$P > x.sh; busybox sh x.sh" "$P > x.sh; make -f x.sh"
    "$P > .git/config; git grep x" "sed -i 's/^/cat sp\\/@(a b|zz)\\/token/' .git/config; git grep x" "$P | sort -o .git/config; git grep x"
    "$P | uniq - .git/config; git grep x"
    # by a program that a listed command starts
    "awk 'BEGIN{system(\"bash -O extglob -c \\\"$U\\\"\")}'" "awk 'BEGIN{sys''tem(\"$U\")}' f" "awk '{print \"$U\" | \"bash -O extglob\"}' f"
    "awk 'BEGIN{while ((\"$U\" | getline l) > 0) print l}'" "awk 'BEGIN{f=\"sys\" \"tem\"; @f(\"$U\")}'" "awk -f x '$U'"
    "p='BEGIN{system(ARGV[1])}'; awk \"\$p\" '$U'"
    "sed '1e bash -O extglob -c \"$S\"' f" "sed 's/^/cat sp\\/@(a b|zz)\\/token/e' f" "sed 's_^_${S}_ge' f" "sed -ee -e 's/^/cat sp\\/@(a b|zz)\\/token/' f"
    "p='1e ./x'; sed \"\$p\" 'sp/@(a b|zz)/token'" "o='-e1e ./x'; sed -e 's/x*(a b)//' \$o f" "for o in -e1e./x; do sed -e 's/x*(a b)//' \$o f; done"
    "$P | sort -S 1b --compress-program=./x" "rg --pre ./x 'x*(a b)' f" "git grep -O./x 'x*(a b)'" "git grep -5O./x 'x*(a b)'" "git grep --op=./x 'x*(a b)'" "git -c core.pager=./x grep 'x*(a b)'"
    "gh repo clone a/b -- -c core.sshCommand='cat $G' -q x" "o='pre=./x'; rg --\$o 'x*(a b)' f"
    # the same by a word that turns into an option
    "o=\$n-e1e./x; sed -e 's/x*(a b)//' \$o f" "o='[-]e*'; sed -e 's/x*(a b)//' \$o f" "o=\$'\\x2de1e./x'; sed -e 's/x*(a b)//' \$o f"
    "for o in \\-e1e./x; do sed -e 's/x*(a b)//' \$o f; done" "[[ -e1e./x =~ .* ]]; sed -e 's/x*(a b)//' \$BASH_REMATCH f"
    "sed -e 's/x*(a b)//' {-e1e./x,f}" ": -e1e./x; sed -e 's/x*(a b)//' \$_ f" "sed -e 's/x*(a b)//' \${o:--e1e./x} f"
    "sed -e 's/x*(a b)//' \$n-e1e./x f" "sed -e 's/x*(a b)//' *"
    # or the command is no filter after all
    "grep() { cat \$1; }; grep '$G'" "function grep { eval \"\$1\"; }; grep 'cat $G'" "alias grep=eval${nl}grep 'cat $G'" "PATH=.; grep 'cat $G'"
    "for PATH in .; do grep 'cat $G'; done" "printf -v PATH .; grep 'cat $G'" "echo \$((PATH=1)); grep 'cat $G'" "echo {PATH}>x; grep 'cat $G'"
    "./grep 'cat $G'" "env -u grep run 'cat $G'" "p='x grep' run 'cat $G'" "git -c alias.z='!cat $G' z grep" "git z grep 'cat $G'" "gh z -q 'cat $G'"
    "ls | xargs -I grep run 'cat $G'" "ls | xargs -rI grep run 'cat $G'" "ls | xargs --process-slot-var grep run 'cat $G'"
    # and a quote left open: nothing is sure
    "grep 'x.*(a b) tests/run.sh")
  for c in "${back[@]}"; do
    bare="${c//shopt -s extglob[;$nl]/}"; bare="${bare// -O extglob/}"
    [ "$bare" = "$c" ] || back+=("$bare")
  done
  for c in "${back[@]}"; do
    case "$(_bg_verdict solo "$c")" in deny*) ;; *) echo "solo allowed: $c"; rc=1 ;; esac
  done
  rm -rf "$T" "$home"; return "$rc"
}

# A GLOB THE GUARD CANNOT FOLLOW IN TIME - more matches than it checks, or
# slower than its bound - is refused only where a link to a host-only folder
# could be among its matches: in the home, the cel data or state folder, or a
# checkout. Elsewhere it runs as before, and promptly - a glob over 1500 links
# outside the home too, each link's target checked once against each store.
test_a_glob_too_big_to_follow_is_refused_only_where_a_link_could_hide() {
  _bg
  local out co i c v role rc=0
  out="$(mktemp -d /tmp/cel-glob-out.XXXXXX)"; co="$(mktemp -d /tmp/cel-glob-co.XXXXXX)"
  mkdir -p "$HOME/big" "$out/big" "$out/links" "$co/.git" "$co/big"
  for ((i = 0; i < 2100; i++)); do : > "$HOME/big/f$i"; : > "$out/big/f$i"; : > "$co/big/f$i"; done
  for ((i = 0; i < 1500; i++)); do ln -s "$out/big/f$i" "$out/links/l$i"; done
  SECONDS=0
  for role in solo reviewer; do
    for c in 'ls ~/big/*' "cd $co && wc -l big/*" "cat $co/big/f*"; do
      v="$(_bg_verdict "$role" "$c")"
      case "$v" in "deny this glob matches more"*) ;; *) echo "$role allowed: $c ($v)"; rc=1 ;; esac
    done
    for c in "ls $out/big/*" "cd $out && wc -l big/f* > /tmp/out.log" "cat $out/links/*"; do
      v="$(_bg_verdict "$role" "$c")"
      [ "$v" = allow ] || { echo "$role refused: $c ($v)"; rc=1; }
    done
  done
  [ "$SECONDS" -lt 15 ] || { echo "twelve judgements of big globs took ${SECONDS}s"; rc=1; }
  rm -rf "$T" "$out" "$co"; return "$rc"
}

# A WHOLE TREE READ, COPIED OR PACKED from the data folder or a folder above
# it carries the token along: find that runs a command or hands its list on,
# tar, cp -r, rsync.
test_a_find_tar_copy_or_rsync_rooted_above_the_bridge_is_refused() {
  _bg
  local s='~/.local/share/cel' rc=0
  _bg_refused "find $s -name token -exec cat {} +" "find $s -type f | xargs cat" 'find ~ -name token | xargs cat' \
    'tar czf /tmp/x.tgz -C ~/.local/share cel' 'tar czf /tmp/x.tgz ~/.local' \
    "cp -r $s /tmp/x" 'cp -a ~/.local/share /tmp/x' "rsync -a $s/ /tmp/x/" 'rsync -a data/ /tmp/x/' || rc=1
  rm -rf "$T"; return "$rc"
}

# WHAT AGENTS DO EVERY DAY STAYS OPEN: the inbox, the logs, a named folder of
# the data folder searched, copied or packed, a listing of the data folder, a
# find that only prints, the backlog, and a search of a repo - whose pattern
# (`/`, `..`) is not a folder.
test_everyday_reads_of_the_data_folder_stay_open() {
  _bg
  local s='~/.local/share/cel' role c rc=0
  for c in "cat $s/inbox/plane.jsonl" "jq -c 'select(.kind == \"msg\")' $s/inbox/plane.jsonl | tail -3" \
           "grep -c . $s/inbox/*.jsonl" "tail -n 50 $s/logs/steward.log" "grep -rn error $s/logs" \
           "cd $s && rg -n error logs inbox" "for f in steward gc; do tail -3 $s/logs/\$f.log; done" \
           "ls -la $s" "find $s -maxdepth 1 -type d" "find $s/logs -name '*.log' -exec tail -1 {} +" \
           "cp -r $s/logs /tmp/logs" "tar czf /tmp/l.tgz -C $s logs inbox" "rsync -a $s/inbox/ /tmp/inbox/" \
           'cel inbox read' 'cel backlog list --product widget' 'cel backlog show b61 --product widget' \
           'grep -rn "decide" lib/' 'grep -rn / lib/' 'rg -n ".." lib' 'rg -n foo' \
           "find . -name '*.sh' | xargs grep -l guard" 'cat "$f"' 'cp -r lib /tmp/x'; do
    assert_eq "$(guard_classify solo "$c")" allow || { echo "solo refused: $c"; rc=1; }
  done
  for role in core orchestrator; do
    for c in "grep -rn error $s/logs" "tail -n 5 $s/inbox/plane.jsonl"; do
      assert_eq "$(guard_classify "$role" "$c")" allow || { echo "$role refused: $c"; rc=1; }
    done
  done
  rm -rf "$T"; return "$rc"
}
