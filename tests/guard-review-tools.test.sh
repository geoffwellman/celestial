# shellcheck shell=bash
# The guard (lib/guard.sh), part 6: review sync, a reviewer's git reads and
# build slot, and old command names judged as their new ones.
# The guard's cases are split by subject over tests/guard-*.test.sh, so no one
# file sets a CI shard's floor; what they share is tests/lib/guard-fixture.sh.
source "$CEL_ROOT/tests/lib/guard-fixture.sh"

# A REVIEWER MOVES ITS OWN CHECKOUT TO THE PR'S CURRENT HEAD with `cel review
# sync` (lib/review.sh), the one door: no other role runs it, wherever it
# stands, and no launch role but reviewer opens it.
test_review_sync_is_a_reviewers_alone() {
  local role c who
  for role in other root orchestrator solo core member; do
    assert_eq "$(CEL_ROLE=reviewer guard_classify "$role" 'cel review sync')" allow || { echo "a reviewer standing as $role refused cel review sync"; return 1; }
    assert_eq "$(CEL_ROLE=reviewer guard_classify "$role" 'cd ~/.local/state/cel/reviews/widget-pr-3 && cel review sync')" allow || { echo "a reviewer standing as $role refused cd && cel review sync"; return 1; }
    for who in '' solo member lead; do
      for c in 'cel review sync' 'cd /tmp/x && cel review sync' 'cel review'; do
        _deny "$(CEL_ROLE="$who" guard_classify "$role" "$c")" "CEL_ROLE=$who standing as $role: $c" || return 1
      done
    done
  done
  # the rule reads the command, not a word in it: other cel commands that
  # name a review stay what they were
  assert_eq "$(CEL_ROLE=solo guard_classify solo 'cel solo approvals widget#3')" allow || return 1
  assert_eq "$(CEL_ROLE=solo guard_classify solo 'cel inbox send widget-pr-3-review "pushed abc - re-review; run cel review sync"')" allow || return 1
}
# A READ VERB IS NOT A READ WHEN ITS FLAGS WRITE OR RUN. diff, log, show,
# range-diff and grep stay a reviewer's, but not the flags that write a file
# (--output), run a program or pager (--ext-diff, --textconv, --filters,
# grep -O/--open-files-in-pager, --show-signature, git -p/--paginate,
# --help, git help <topic>) or change config (fetch --set-upstream,
# --upload-pack) - in every spelling: separate or attached argument,
# clustered short options, quoted, and the abbreviations parse-options takes.
_RV_FLAG_DENY=( 'git diff --output=/tmp/x' 'git diff --output /tmp/x' 'git log -p --output=x' 'git log --output x'
  'git show --output=x HEAD' 'git range-diff --output=x a...b' 'git diff --ou=x' 'git diff "--output=x"' "git diff '--output' x"
  'git diff --out""put=x' 'git diff \--output=x' 'git log --outp=x'
  'git grep -Ovim foo' 'git grep -O vim foo' 'git grep -O foo' 'git grep -iO foo' 'git grep -nOless foo'
  'git grep --open-files-in-pager foo' 'git grep --open-files-in-pager=vim foo' 'git grep --open-f foo'
  'git cat-file --textconv HEAD:f' 'git cat-file --filters HEAD:f' 'git cat-file --textc HEAD:f' 'git cat-file --filt HEAD:f'
  'git diff --textconv' 'git log -p --textconv' 'git show --textconv HEAD' 'git blame --textconv f' 'git grep --textconv x'
  'git diff --ext-diff' 'git log -p --ext-diff' 'git show --ext-diff' 'git range-diff --ext-diff a...b' 'git diff --ext'
  'git -c diff.external=x diff' 'git -cdiff.external=x diff' 'git -c core.pager=x log'
  'git fetch --upload-pack=x origin' 'git fetch --upload-pack x origin' 'git fetch --upload-p=x origin' 'git fetch --upl x origin'
  'git fetch --set-upstream origin main' 'git fetch --set-up origin main'
  'git log --show-signature' 'git show --show-signature HEAD' 'git log --show-sig'
  'git -p log' 'git --paginate log' 'git -p diff' 'git log --help' 'git --help' 'git diff --help' 'git help log' 'git help -w log'
  'git help --web log' 'git help -i log' 'git help -m log' 'git help --man log' )
_RV_FLAG_ALLOW=( 'git diff origin/main...HEAD' 'git diff --stat origin/main...HEAD' 'git diff --text a b' 'git diff -a'
  'git diff --no-ext-diff' 'git diff --no-textconv' 'git log -p -3' 'git log -p --stat' 'git log --format=%H%x09%s -5'
  'git log --pretty=format:%h' 'git show HEAD' 'git show --stat HEAD' 'git show HEAD:README.md' 'git range-diff a...b'
  'git range-diff --stat a...b' 'git grep -n foo' 'git grep -in foo' 'git grep -e foo -- lib' 'git grep --count foo'
  'git cat-file -p HEAD' 'git cat-file -t HEAD' 'git rev-list --filter=blob:none HEAD' 'git diff -Oorder.txt'
  'git diff --output-indicator-new=+' 'git log -- --output=x' 'git log -h' 'git help' 'git help -a' 'git help -g'
  'git fetch origin main' 'git fetch --prune origin' 'git --no-pager log -p' 'git -P diff' )
test_a_reviewer_reads_without_flags_that_write_or_run() {
  local c
  for c in "${_RV_FLAG_DENY[@]}"; do
    _deny "$(CEL_ROLE=reviewer guard_classify other "$c")" "reviewer flag: $c" || return 1
  done
  for c in "${_RV_FLAG_ALLOW[@]}"; do
    assert_eq "$(CEL_ROLE=reviewer guard_classify other "$c")" allow || { echo "reviewer read refused: $c"; return 1; }
  done
}
# NOR WHEN THE SHELL OR GIT'S SURROUNDINGS SUPPLY WHAT THE WORDS DO NOT SAY.
# A reviewer's git command is taken literally: no $ (variables, $(...),
# $'...', $"..."), backtick, brace expansion or unquoted glob before `--` -
# any of them can become --output after the guard has read the line. No
# VAR= assignment or env/command/exec/sudo wrapper in front of git, and no
# GIT_* or PAGER variable set, exported or unset anywhere (the persistent
# shell keeps it for the next git). No --git-dir, --work-tree or
# --namespace, and -C only to its own checkout (CEL_REVIEW_CHECKOUT, from its
# launch): a PR can commit a bare-repository-shaped directory whose config
# runs programs. fetch --recurse-submodules runs git in submodules too.
_RV_ENV_DENY=( 'git diff $X' 'git diff ${X}' 'git diff "$X"' 'git diff $(echo --output=x)' 'git diff `echo --output=x`'
  "git diff \$'--output=x'" 'git diff $"--output=x"' 'git diff --{output,stat}=x' 'git diff --out{put,}=x' 'git diff {a..b}'
  'git diff HEAD *' 'git grep foo ?' 'git log [a]*' 'git grep -e foo $HOME'
  'GIT_EXTERNAL_DIFF=/tmp/x git diff' 'GIT_PAGER=x git log' 'GIT_SSH_COMMAND=x git fetch origin' 'PAGER=x git log'
  'FOO=1 git diff' 'env GIT_EXTERNAL_DIFF=x git diff' 'env git diff' 'env -u GIT_CONFIG_COUNT git diff' '/usr/bin/env git diff'
  'command git diff' 'exec git diff' 'sudo git diff' 'bash -c "GIT_PAGER=x git log"'
  'export GIT_EXTERNAL_DIFF=/tmp/x' 'export GIT_PAGER=x; git log' 'export PAGER=x' 'unset GIT_CONFIG_COUNT' 'unset PAGER'
  'export -n GIT_PAGER' 'declare -x GIT_DIR=/tmp/x' 'readonly GIT_DIR' 'read -r GIT_PAGER <<< x' 'printf -v GIT_PAGER x'
  'X=GIT_PAGER; export $X=less' 'declare -n r=GIT_PAGER' 'mapfile -t PAGER < f'
  'git --git-dir=/tmp/evil diff' 'git --git-dir /tmp/evil diff' 'git --work-tree=/tmp diff' 'git --work-tree /tmp diff'
  'git --namespace=x log' 'git --namespace x log' 'git -C sub diff' 'git -C /tmp/elsewhere diff' 'git -C /rv/pr/sub diff'
  'git -C /rv/pr -C sub diff' 'git -C ../.. diff'
  'git fetch --recurse-submodules origin' 'git fetch --recurse-submodules=yes origin' 'git fetch --recurse-sub origin'
  'git fetch --recurse-submodules-default=yes origin' 'git -c submodule.recurse=true fetch origin' )
_RV_ENV_ALLOW=( 'git -C /rv/pr diff --stat' 'git -C /rv/pr/ log -3' 'git diff -- *.sh' 'git log -- lib/*'
  "git log --format='%h [%s]'" 'git grep -e "foo.*bar"' "git diff -- 'lib/*.sh'" 'git fetch --no-recurse-submodules origin'
  'cd sub && git diff' 'timeout 60 git fetch origin' 'echo $HOME' 'ls $PWD' 'git diff 2>&1'
  'cel inbox send widget-orch "set GIT_PAGER and git diff a b"' 'gh pr comment 3 --body "PAGER=less is fine"'
  # a redirect writes a file, not a repository: notes and evidence are a reviewer's to write
  'git diff HEAD > /tmp/notes.txt' 'git diff origin/main...HEAD | tee review.txt' )
test_a_reviewer_git_command_is_taken_literally() {
  local c
  for c in "${_RV_ENV_DENY[@]}"; do
    _deny "$(CEL_REVIEW_CHECKOUT=/rv/pr CEL_ROLE=reviewer guard_classify other "$c")" "reviewer env/expansion: $c" || return 1
  done
  for c in "${_RV_ENV_ALLOW[@]}"; do
    assert_eq "$(CEL_REVIEW_CHECKOUT=/rv/pr CEL_ROLE=reviewer guard_classify other "$c")" allow || { echo "reviewer read refused: $c"; return 1; }
  done
  assert_eq "$(HOME=/home/x CEL_REVIEW_CHECKOUT=/home/x/rv CEL_ROLE=reviewer guard_classify other 'git -C ~/rv diff')" allow || return 1
  # no checkout from the launch: -C goes nowhere
  _deny "$(CEL_REVIEW_CHECKOUT= CEL_ROLE=reviewer guard_classify other 'git -C /rv/pr diff')" "reviewer -C without a checkout" || return 1
}

# A REVIEWER RUNS THE PR'S CARGO CHECKS IN THE BOX'S BUILD SLOT, from its own
# checkout (CEL_REVIEW_CHECKOUT, or below it) and into the cargo target its
# launch set, through its own `cargo` (tools/reviewers/bin/cargo):
# `cel build-slot [--] cargo test|clippy|fmt --check`. Nothing else runs in
# the slot: another command, a fmt or clippy that rewrites the PR's files,
# another directory, a manifest, target folder, config or toolchain from
# elsewhere, or an assignment or wrapper in front of cel. A real checkout, as
# the PR could shape it: a symlink out of it, and files named like flags for a
# glob to pick up.
_rv_slot_fixture() { # -> T, CO (the checkout, real), OUT (a folder beside it)
  T="$(mktemp -d)" && T="$(cd "$T" && pwd -P)"
  CO="$T/rv/pr" OUT="$T/out"
  mkdir -p "$CO/rust" "$OUT" "$T/rv/prx"
  : >"$CO/rust/Cargo.toml"; : >"$OUT/Cargo.toml"
  ln -s "$OUT" "$CO/evil"
  : >"$CO/--target-dir=evil"; : >"$CO/--config=build.rustc-wrapper=evil"
}
_rvs() { # <command> - a reviewer's verdict on it, standing in CWD (default the checkout)
  _GUARD_CWD="${CWD:-$CO}" CEL_REVIEW_CHECKOUT="$CO" CEL_ROLE=reviewer guard_classify other "$1"
}
_RV_SLOT_ALLOW=( 'cel build-slot -- cargo test' 'cel build-slot cargo test' 'cel build-slot -- cargo test --locked -p cel-gc'
  'cd rust && cel build-slot -- cargo test --locked' 'cel build-slot -- cargo test --manifest-path rust/Cargo.toml'
  'cel build-slot -- cargo test --locked -- --nocapture --test-threads=1'
  'cel build-slot -- cargo clippy --locked --all-targets -- -D warnings' 'cel build-slot -- cargo clippy -- -Dwarnings -W clippy::pedantic'
  'cel build-slot -- cargo fmt --check' 'cel build-slot -- cargo fmt --all --check' 'cel build-slot -- cargo fmt --check -p cel-gc'
  'cel build-slot -- cargo fmt --check --package cel-gc' 'cel build-slot -- cargo fmt --check 2>&1'
  'cel build-slot -- cargo test 2>&1 | tail -20' 'cel build-slot -- cargo test > /tmp/review-test.txt' )
_RV_SLOT_DENY=( 'cel build-slot -- cargo build' 'cel build-slot -- cargo run' 'cel build-slot -- cargo fmt'
  'cel build-slot -- cargo fmt --all' 'cel build-slot -- bash tests/run.sh' 'cel build-slot -- make' 'cel build-slot'
  'cel build-slot -- cargo test --target-dir /tmp/t' 'cel build-slot -- cargo test --target-dir=/tmp/t'
  'cel build-slot -- cargo --config build.target-dir=/tmp/t test' 'cel build-slot -- cargo test --config build.target-dir=x'
  'cel build-slot -- cargo -Zunstable-options -C /elsewhere test' 'cel build-slot -- cargo test -Zunstable-options'
  'cel build-slot -- cargo test -C /elsewhere' 'cel build-slot -- cargo +nightly test'
  'cel build-slot -- cargo test -vZunstable-options' 'cel build-slot -- cargo test -qC /elsewhere'
  'cel build-slot -- cargo test --manifest-path /elsewhere/Cargo.toml' 'cel build-slot -- cargo test --manifest-path=../x/Cargo.toml'
  'CARGO_TARGET_DIR=/tmp/t cel build-slot -- cargo test' 'env CARGO_TARGET_DIR=/tmp/t cel build-slot -- cargo test'
  'cel build-slot -- env CARGO_TARGET_DIR=/tmp/t cargo test' 'timeout 600 cel build-slot -- cargo test'
  'cel build-slot -- cargo test $X' 'cel build-slot -- cargo test --manifest-path $M'
  'cd /elsewhere && cel build-slot -- cargo test' 'cd .. && cel build-slot -- cargo test' 'cd $X && cel build-slot -- cargo test'
  'cel build-slot -- cargo test; cel build-slot -- make'
  # 1: a symlink the PR commits, as a cd target or in the manifest path
  'cd evil && cel build-slot -- cargo test' 'cd -P evil/.. && cel build-slot -- cargo test' 'cd evil/../pr && cel build-slot -- cargo test'
  'cel build-slot -- cargo test --manifest-path evil/Cargo.toml' 'cel build-slot -- cargo test --manifest-path=evil/Cargo.toml'
  'cel build-slot -- cargo test --manifest-path evil/../out/Cargo.toml' 'cel build-slot -- cargo test --manifest-path nope/Cargo.toml'
  # 2: a glob, tilde or brace - the PR names files like flags
  'cel build-slot -- cargo test *' 'cel build-slot -- cargo test -- *' 'cel build-slot -- cargo test ?*' 'cel build-slot -- cargo test [-]*'
  'cel build-slot -- cargo test --manifest-path ~/x/Cargo.toml' 'cel build-slot -- cargo test {--target-dir,/tmp/t}'
  'cd ~ && cel build-slot -- cargo test' 'cd "evil" && cel build-slot -- cargo test' 'cd ev\il && cel build-slot -- cargo test'
  # 3: an escape or quote around a refused flag
  'cel build-slot -- cargo test --tar\get-dir /tmp/t' 'cel build-slot -- cargo test "--target-dir" /tmp/t'
  "cel build-slot -- cargo test '--config' build.target-dir=x" 'cel build-slot -- cargo test --target""-dir=/tmp/t'
  'cel build-slot -- cargo test -\Z unstable-options' "cel build-slot -- cargo '+nightly' test"
  # 4: a check that rewrites the PR's files
  'cel build-slot -- cargo clippy --fix' 'cel build-slot -- cargo clippy --fix --allow-dirty' 'cel build-slot -- cargo clippy --allow-dirty --fix -- -D warnings'
  'cel build-slot -- cargo clippy --allow-staged' 'cel build-slot -- cargo clippy -- -C linker=/tmp/x'
  'cel build-slot -- cargo fmt --all -- --check' 'cel build-slot -- cargo fmt --check -- --config x' 'cel build-slot -- cargo fmt --check --'
  'cel build-slot -- cargo fmt --check --manifest-path rust/Cargo.toml' 'cel build-slot -- cargo fmt --check -p'
  # 5: a bare or second --manifest-path
  'cel build-slot -- cargo test --manifest-path' 'cel build-slot -- cargo test --manifest-path=' 'cel build-slot -- cargo test --manifest-path --release'
  'cel build-slot -- cargo test --manifest-path rust/Cargo.toml --manifest-path rust/Cargo.toml'
  'cel build-slot -- cargo test --manifest-path=rust/Cargo.toml --manifest-path /elsewhere/Cargo.toml' )
test_a_reviewer_runs_cargo_checks_in_the_build_slot_from_its_own_checkout() {
  _rv_slot_fixture
  local c
  for c in "${_RV_SLOT_ALLOW[@]}" "cd $CO/rust && cel build-slot -- cargo test"; do
    assert_eq "$(_rvs "$c")" allow || { echo "reviewer slot refused: $c"; rm -rf "$T"; return 1; }
  done
  for c in "${_RV_SLOT_DENY[@]}" "cd $T/out && cel build-slot -- cargo test" "cel build-slot -- cargo test --manifest-path $OUT/Cargo.toml"; do
    _deny "$(_rvs "$c")" "reviewer slot: $c" || { rm -rf "$T"; return 1; }
  done
  assert_contains "$(_rvs 'cel build-slot -- make')" 'cel box build-slot -- cargo test|clippy|fmt --check' || { rm -rf "$T"; return 1; }
  # standing outside its checkout, in a sibling, or in a symlink out of it;
  # with no checkout from the launch, or one that is not there
  _deny "$(CWD="$OUT" _rvs 'cel build-slot -- cargo test')" "reviewer slot elsewhere" || { rm -rf "$T"; return 1; }
  _deny "$(CWD="$T/rv/prx" _rvs 'cel build-slot -- cargo test')" "reviewer slot in a sibling" || { rm -rf "$T"; return 1; }
  _deny "$(CWD="$CO/evil" _rvs 'cel build-slot -- cargo test')" "reviewer slot in a symlink out" || { rm -rf "$T"; return 1; }
  _deny "$(_GUARD_CWD="$CO" CEL_REVIEW_CHECKOUT= CEL_ROLE=reviewer guard_classify other 'cel build-slot -- cargo test')" "reviewer slot without a checkout" || { rm -rf "$T"; return 1; }
  _deny "$(_GUARD_CWD=/rv/pr CEL_REVIEW_CHECKOUT=/rv/pr CEL_ROLE=reviewer guard_classify other 'cel build-slot -- cargo test')" "reviewer slot in a missing checkout" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE NAME, `cel box build-slot`, and its one-day spelling `cel host
# build-slot` (lib/renames.sh) are judged exactly as the old `cel build-slot`:
# every case above, spelled either way, gets the same verdict.
test_a_reviewer_slot_is_judged_the_same_under_every_name() {
  _rv_slot_fixture
  local c name
  for name in "cel box build-slot" "cel host build-slot"; do
    for c in "${_RV_SLOT_ALLOW[@]}" "cd $CO/rust && cel build-slot -- cargo test"; do
      c="${c//cel build-slot/$name}"
      assert_eq "$(_rvs "$c")" allow || { echo "reviewer slot refused: $c"; rm -rf "$T"; return 1; }
    done
    for c in "${_RV_SLOT_DENY[@]}" "cd $T/out && cel build-slot -- cargo test"; do
      c="${c//cel build-slot/$name}"
      _deny "$(_rvs "$c")" "reviewer slot: $c" || { rm -rf "$T"; return 1; }
    done
  done
  # and the names in one line are each checked
  assert_eq "$(_rvs 'cel box build-slot -- cargo test && cel build-slot -- cargo fmt --check && cel host build-slot -- cargo clippy')" allow || { rm -rf "$T"; return 1; }
  _deny "$(_rvs 'cel box build-slot -- cargo test && cel build-slot -- make')" "old name after the new" || { rm -rf "$T"; return 1; }
  _deny "$(_rvs 'cel build-slot -- cargo test && cel box build-slot -- make')" "new name after the old" || { rm -rf "$T"; return 1; }
  _deny "$(_rvs 'cel box build-slot -- cargo test && cel host build-slot -- make')" "host name after the new" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# An old name is read as its new one before any rule: `cel budget` and `cel
# host budget` are `cel box budget` to every role, `cel box` is left as it
# is, and a word that only starts like one is not touched.
test_guard_reads_old_command_names_as_their_new_ones() {
  assert_eq "$(printf '%s\n' 'cel build-slot -- cargo test' 'cel budget --json' 'cel host space' \
    'cel --workspace w build-slot cargo test' '/opt/cel/bin/cel host diag' 'cel boxes' 'cel host budget' \
    'cel host build-slot -- cargo test' 'cel box space' 'cel hosts' | _guard_normalise)" \
    "$(printf '%s\n' 'cel box build-slot -- cargo test' 'cel box budget --json' 'cel box space' \
    'cel box build-slot cargo test' 'cel box diag' 'cel boxes' 'cel box budget' \
    'cel box build-slot -- cargo test' 'cel box space' 'cel hosts')"
}

# EVERY OLD SPELLING IS JUDGED AS ITS NEW ONE (lib/renames.sh, the guard's
# _guard_normalise): in every pane a role stands in, `cel forge ...` and
# `cel solo ...` get exactly the verdict of `cel pr`, `cel ci` and `cel repo`
# - allowed where the new one is, refused where it is, with the same words.
_GUARD_RENAMED_PAIRS=(
  'cel forge pr view widget#3 --json|cel pr view widget#3 --json'
  'cel forge pr checks widget#3|cel pr checks widget#3'
  'cel forge pr reviews widget#3|cel pr reviews widget#3'
  'cel forge pr list widget|cel pr list widget'
  'cel forge pr create widget --head b --base main --title t --body-file f|cel pr open widget --head b --base main --title t --body-file f'
  'cel forge pr close widget#3|cel pr close widget#3'
  'cel forge pr ready widget#3|cel pr ready widget#3'
  'cel forge run list widget --sha 0123|cel ci list widget --sha 0123'
  'cel forge run view widget 15|cel ci view widget 15'
  'cel forge run logs widget 15|cel ci logs widget 15'
  'cel forge run rerun widget 15|cel ci rerun widget 15'
  'cel forge repo widget|cel repo info widget'
  'cel forge whoami widget|cel repo whoami widget'
  'cel solo land widget#3|cel pr land widget#3'
  'cel solo approvals widget#3 --json|cel pr approvals widget#3 --json'
  'cel solo review widget#3 approved --head 0123456789abcdef0123456789abcdef01234567 --by widget-pr-3|cel pr review widget#3 approved --head 0123456789abcdef0123456789abcdef01234567 --by widget-pr-3'
  'cd /x && cel -C alpha solo land widget#3|cd /x && cel -C alpha pr land widget#3'
)
# One test per pane (_FV_ROLES): all nine together crossed the per-test limit
# on a loaded box. Each verdict is a verdict (allow, or deny and a reason), so
# two broken answers cannot pass as equal.
_renamed_in_pane() { # <_FV_ROLES entry: role|cwd>
  _team_ws
  local e="$1" p old new vo vn
  for p in "${_GUARD_RENAMED_PAIRS[@]}"; do
    old="${p%%|*}" new="${p#*|}"
    vo="$(_fv "${e%%|*}" "${e#*|}" "$old")"
    vn="$(_fv "${e%%|*}" "${e#*|}" "$new")"
    assert_eq "$vo" "$vn" || { echo "${e}: $old"; rm -rf "$T"; return 1; }
    case "$vn" in allow|deny\ *) ;; *) echo "${e}: no verdict for $new: $vn"; rm -rf "$T"; return 1 ;; esac
  done
  rm -rf "$T"
}
test_old_pr_ci_repo_spellings_get_the_new_ones_verdict_as_core() { _renamed_in_pane "core|repos/widget"; }
test_old_pr_ci_repo_spellings_get_the_new_ones_verdict_as_solo() { _renamed_in_pane "solo|repos/widget"; }
test_old_pr_ci_repo_spellings_get_the_new_ones_verdict_as_member() { _renamed_in_pane "member|TD"; }
test_old_pr_ci_repo_spellings_get_the_new_ones_verdict_as_lane() { _renamed_in_pane "lane|.cel/solo/widget/x"; }
test_old_pr_ci_repo_spellings_get_the_new_ones_verdict_as_lead() { _renamed_in_pane "lead|.cel/products/widget/lead"; }
test_old_pr_ci_repo_spellings_get_the_new_ones_verdict_as_reviewer() { _renamed_in_pane "reviewer|/tmp"; }
test_old_pr_ci_repo_spellings_get_the_new_ones_verdict_in_a_checkout() { _renamed_in_pane "|repos/widget"; }
test_old_pr_ci_repo_spellings_get_the_new_ones_verdict_at_the_workspace() { _renamed_in_pane "|"; }
test_old_pr_ci_repo_spellings_get_the_new_ones_verdict_outside_any_workspace() { _renamed_in_pane "|/tmp"; }
test_old_pr_ci_repo_spellings_get_the_new_ones_verdict_in_every_pane() {
  _team_ws
  local e p vn seen_allow=0 seen_deny=0
  # the tests above are every pane _FV_ROLES names
  assert_eq "${_FV_ROLES[*]}" "core|repos/widget solo|repos/widget member|TD lane|.cel/solo/widget/x lead|.cel/products/widget/lead reviewer|/tmp |repos/widget | |/tmp" \
    || { echo "a pane was added or changed: give it a test above"; rm -rf "$T"; return 1; }
  # the pairs reach both verdicts (a solo pane alone does), so the equality is not vacuous
  for p in "${_GUARD_RENAMED_PAIRS[@]}"; do
    vn="$(_fv solo repos/widget "${p#*|}")"
    case "$vn" in allow) seen_allow=1 ;; deny*) seen_deny=1 ;; esac
  done
  assert_eq "$seen_allow$seen_deny" 11 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# `cel ci runners` IS A READ like `cel ci list`: in every pane it gets the
# same verdict, so a reviewer, a team member and the product lead - who may
# run only forge reads - can see why CI waits; `cel ci rerun` stays a write.
test_cel_ci_runners_is_a_read_in_every_pane() {
  _team_ws
  local e vr vl
  for e in "${_FV_ROLES[@]}"; do
    vr="$(_fv "${e%%|*}" "${e#*|}" 'cel ci runners widget --json')"
    vl="$(_fv "${e%%|*}" "${e#*|}" 'cel ci list widget --json')"
    assert_eq "$vr" "$vl" || { echo "$e"; rm -rf "$T"; return 1; }
  done
  for e in "member|TD" "lead|.cel/products/widget/lead" "reviewer|/tmp" "solo|repos/widget"; do
    assert_eq "$(_fv "${e%%|*}" "${e#*|}" 'cel ci runners widget')" allow || { echo "$e"; rm -rf "$T"; return 1; }
    case "$(_fv "${e%%|*}" "${e#*|}" 'cel ci rerun widget 9')" in deny*) ;; *) [ "${e%%|*}" = solo ] || { echo "$e reran"; rm -rf "$T"; return 1; } ;; esac
  done
  rm -rf "$T"
}
