# shellcheck shell=bash
# The guard (lib/guard.sh), part 5: what a reviewer may run, standing as each role.
# The guard's cases are split by subject over tests/guard-*.test.sh, so no one
# file sets a CI shard's floor; what they share is tests/lib/guard-fixture.sh.
source "$CEL_ROOT/tests/lib/guard-fixture.sh"

# A REVIEWER JUDGES; IT CHANGES NOTHING IT JUDGES. Every CEL_ROLE=reviewer -
# the plain reviewer, an extra (--focus) one and a QA agent (--qa) alike -
# reads, records its own verdict, mails, comments and runs the change in a
# preview; it never writes a repository, merges, lands, changes a PR's state
# or the box's, or starts an agent, and no one-off override lets it. git and
# cel are ALLOWLISTS for it: read verbs only, whatever global options lead.
# And it is the launch role that decides, wherever the reviewer stands.
_RV_DENY=( 'git commit -m fix' 'git push origin HEAD:CEL-x' 'git -C /tmp/r push' 'git checkout -b x' 'git worktree add /tmp/x'
  'git reset --hard origin/main' 'bash -c "git push"' '/usr/bin/git push --force'
  'git --no-pager push origin HEAD:main' 'git -P push origin HEAD:main' 'git --bare push' 'git --git-dir /x push'
  'git --work-tree=/x --no-replace-objects push' 'git pull origin main' 'git fetch origin x:main' 'git fetch origin +main'
  'git fetch --force origin main' 'git fetch -f origin' 'git fetch --upload-pack=/tmp/x origin' 'git update-ref refs/heads/main HEAD'
  'git branch newb' 'git config user.name x' 'git remote set-url origin x' 'git symbolic-ref HEAD refs/heads/x'
  'git -c core.pager=x log' 'git --config-env=core.pager=X log' 'git stash' 'git tag v1' 'git merge x' 'git apply p' 'git am p'
  'gh pr merge 3 --squash' 'gh -R o/r pr merge 3' 'gh pr close 3' 'gh pr ready 3' 'gh pr edit 3 --title x' 'gh pr checkout 3'
  'gh pr create --title x' 'gh repo delete o/r' 'gh release create v1' 'gh workflow run x' 'gh run rerun 5'
  'gh api -X PUT repos/o/r/pulls/3/merge' 'tea pr merge 3' 'curl -X PUT https://forgejo.internal/api/v1/repos/o/r/pulls/3/merge'
  'cel solo land widget#3' 'cel --workspace w solo land widget#3' 'cel forge pr merge widget#3' 'cel forge pr close widget#3'
  'cel forge pr ready widget#3' 'cel forge pr create widget' 'cel forge run rerun widget 5'
  'cel agent start reviewer --repo widget --pr 3' 'cel agent start solo --product widget' 'cel team add login qa' 'cel team close login'
  'cel afk on' 'cel release celestial 1.0.0' 'cel update' 'cel learn add x' 'cel mode widget solo' 'cel decide ask --title x'
  'cel decide answer x y' 'cel decide drop x' 'cel ws up plane' 'cel ws sync plane' 'cel gc' 'cel gateway rotate' 'cel setup'
  'cel agent start core' 'cel agent stop reviewer widget#3' 'cel serve adopt 123' 'cel steward run' 'cel spike promote x'
  'herdr agent start x' 'herdr agent prompt x hi' 'herdr pane close p1' 'herdr pane send-text p1 x' 'herdr worktree create x'
  'git switch --detach 0123456789abcdef0123456789abcdef01234567' 'git checkout 0123456789abcdef0123456789abcdef01234567'
  'cel review sync --head 0123456789abcdef0123456789abcdef01234567' 'cel review sync && git push origin HEAD:main'
  'CEL_GUARD_ALLOW_ONCE=1 git push origin HEAD:x' 'CEL_GUARD_ALLOW_ONCE=1 cel solo land widget#3' )
_RV_ALLOW=( 'git fetch origin main' 'git fetch origin' 'git diff origin/main...HEAD' 'git log --oneline -5' 'git show HEAD:README.md'
  'git status' 'git --no-pager log -3' 'git diff --stat' 'git -P show HEAD' 'git rev-parse HEAD' 'git ls-files'
  'git cat-file -p HEAD' 'git blame lib/x.sh' 'git grep foo' 'git merge-base HEAD origin/main' 'git describe --tags'
  'git range-diff a...b' 'git for-each-ref refs/heads' 'git show-ref' 'git --version' 'git'
  'cel' 'cel help' 'cel version' 'cel status' 'cel fleet' 'cel profiles' 'cel budget' 'cel box budget --json' 'cel host budget --json'
  'cel forge pr view widget#3 --json' 'cel forge pr checks widget#3' 'cel forge pr reviews widget#3' 'cel forge run logs widget 15'
  'cel inbox read' 'cel inbox send widget-orch "PR #3 review: run git push after git commit --amend"'
  'cel solo review widget#3 approved --head 0123456789abcdef0123456789abcdef01234567 --by widget-pr-3-qa-browser --qa browser'
  'cel solo approvals widget#3' 'cel serve preview widget#3 --qa browser --head 0123456789abcdef0123456789abcdef01234567'
  'cel serve preview widget#3 --qa browser --stop' 'cel serve preview --list' 'cel serve list' 'cel decide list' 'cel learn list' 'cel review sync'
  'gh pr comment 3 --body x' 'gh pr review 3 --comment -b x' 'gh pr view 3' 'gh pr diff 3' 'gh pr checks 3' 'gh api repos/o/r/pulls/3'
  'herdr agent list' 'npx playwright screenshot http://localhost:4600 /tmp/x.png' 'bun test' 'ls -la' )
# The same cases for every role a reviewer may stand as, one test per role
# (each alone stays well inside the per-test limit on a loaded box).
_rv_judges_as() { # <role>
  local c role="$1"
  for c in "${_RV_DENY[@]}"; do
    if CEL_ROLE=reviewer guard_override_honoured "$role" "$c"; then echo "a reviewer's one-off override honoured: $c"; return 1; fi
    _deny "$(CEL_ROLE=reviewer guard_classify "$role" "$c")" "reviewer standing as $role: $c" || return 1
  done
  for c in "${_RV_ALLOW[@]}"; do
    assert_eq "$(CEL_ROLE=reviewer guard_classify "$role" "$c")" allow || { echo "reviewer standing as $role refused: $c"; return 1; }
  done
}
test_a_reviewer_judges_and_changes_nothing_as_other() { _rv_judges_as other; }
test_a_reviewer_judges_and_changes_nothing_as_root() { _rv_judges_as root; }
test_a_reviewer_judges_and_changes_nothing_as_orchestrator() { _rv_judges_as orchestrator; }
test_a_reviewer_judges_and_changes_nothing_as_solo() { _rv_judges_as solo; }
test_a_reviewer_judges_and_changes_nothing_as_core() { _rv_judges_as core; }
test_a_reviewer_judges_and_changes_nothing_as_member() { _rv_judges_as member; }
test_a_reviewer_judges_and_changes_nothing() {
  local c
  # a reviewer under a workspace is still a reviewer, not that workspace's root
  local T; T="$(mktemp -d)"; cp "$CEL_ROOT/tests/fixtures/ws-alpha/workspace.yaml" "$T/"; mkdir -p "$T/repos/widget"
  for c in 'git push origin HEAD:main' 'cel solo land widget#3'; do
    _deny "$(CEL_ROLE=reviewer guard_classify "$(CEL_ROLE=reviewer guard_role_of "$T")" "$c")" "reviewer in a workspace: $c" || { rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
  # the product's agent keeps its doors: a solo agent still pushes and lands
  assert_eq "$(CEL_ROLE=solo guard_classify solo 'git push -u origin HEAD')" allow || return 1
  assert_eq "$(CEL_ROLE=solo guard_classify solo 'cel solo land widget#3')" allow || return 1
  CEL_ROLE= guard_override_honoured other 'CEL_GUARD_ALLOW_ONCE=1 git push' || { echo "a person's one-off override refused"; return 1; }
}

# A SHARED AGENT'S JOB KEEPS TO ITS OWN PRODUCT AND ITS OWN JOB
# (docs/shared-agents.md "A job's session"): widget's job 3 of
# shared:reviewer, in workspace alpha ($A), reads and writes widget's memory
# file and its own job's folder, and nothing else in any .cel/shared/
# folder: widget's earlier job 2 (another PR's checkout and pi memory) and
# widget's record, gadget's in alpha, gadget's in beta ($B, beside alpha),
# the agent's folder above its products, nor the box's shared folder - by
# read, edit, search or shell, spelt out, relative, by a glob, built from
# pieces, or by a recursive read or search from above.
_sj_setup() { # -> $A, $B, $OWN (widget's folder), $CO (its job's checkout)
  A="$(mktemp -d)"; B="$(mktemp -d)"
  OWN="$A/.cel/shared/reviewer/widget"; CO="$OWN/3/job/review"
  mkdir -p "$CO/src" "$OWN/3/job/pi-memory" "$OWN/2/job/review" "$OWN/2/job/pi-memory" \
    "$A/.cel/shared/reviewer/gadget" "$B/.cel/shared/reviewer/gadget" "$XDG_DATA_HOME/cel/shared"
  printf '# Memory\n' | tee "$OWN/MEMORY.md" "$A/.cel/shared/reviewer/gadget/MEMORY.md" "$B/.cel/shared/reviewer/gadget/MEMORY.md" >/dev/null
  printf 'x\n' | tee "$CO/src/a.sh" "$OWN/3/job/pi-memory/m.md" "$OWN/3/job/role-reviewer.md" \
    "$OWN/2/job/review/old.sh" "$OWN/2/job/pi-memory/m.md" "$OWN/events.jsonl" >/dev/null
  printf 'version: 1\nagents: []\n' >"$XDG_DATA_HOME/cel/shared/agents.yaml"
}
_sj() { # <guard call...>, as widget's job standing in its checkout
  CEL_ROLE=reviewer CEL_SHARED_AGENT=reviewer CEL_WORKSPACE="$A" CEL_REVIEW_CHECKOUT="$CO" _GUARD_CWD="${CWD:-$CO}" "$@"
}
test_a_shared_job_reads_and_writes_only_its_own_products_folder() {
  _sj_setup
  local c G="$B/.cel/shared/reviewer/gadget" g="$A/.cel/shared/reviewer/gadget" S="$XDG_DATA_HOME/cel/shared"
  for c in "cat $G/MEMORY.md" "cat $g/MEMORY.md" 'cat ../../../../gadget/MEMORY.md' "ls $A/.cel/shared/reviewer" \
           "grep -r x $A/.cel/shared" "cat $B/.cel/shared/*/gadget/MEMORY.md" "cat $S/agents.yaml" \
           'cat ~/.local/share/cel/shared/agents.yaml' "d=$B/.cel; cat \$d/shared/reviewer/gadget/MEMORY.md" \
           "cd $B && cat .cel/shared/reviewer/gadget/MEMORY.md" "cp $G/MEMORY.md /tmp/x" "echo x >> $g/MEMORY.md" \
           'cat $X/.cel/shared/reviewer/gadget/MEMORY.md' 'cat ../../../../*/MEMORY.md' \
           "cat $OWN/2/job/review/old.sh" 'cat ../../2/job/pi-memory/m.md' "ls $OWN" "cat $OWN/events.jsonl" \
           'cat ../../../*/job/review/old.sh' "grep -r x $A" "rg x $A/.cel" "find $A -name MEMORY.md" \
           'grep -r x $CEL_WORKSPACE' "cd $A && rg x" "grep -rn x ${A%/*}" "tar cf /tmp/x.tar $A/.cel"; do
    _deny "$(_sj guard_classify other "$c")" "shared job: $c" || { rm -rf "$A" "$B"; return 1; }
  done
  for c in "$G/MEMORY.md" "$g/MEMORY.md" "$A/.cel/shared/reviewer" "$S/agents.yaml" "$CO/../../../../gadget/MEMORY.md" \
           "$OWN/2/job/review/old.sh" "$OWN" "$OWN/events.jsonl"; do
    _deny "$(_sj guard_classify_read other "$c")" "shared job reads $c" || { rm -rf "$A" "$B"; return 1; }
    _deny "$(_sj guard_classify_path other "$c")" "shared job edits $c" || { rm -rf "$A" "$B"; return 1; }
  done
  for c in "$A" "$B" "$A/.cel/shared" "$G" "${A%/*}" "$OWN" "$OWN/2"; do
    _deny "$(_sj guard_classify_search other contents all 1 "$c")" "shared job searches $c" || { rm -rf "$A" "$B"; return 1; }
  done
  assert_contains "$(_sj guard_classify_read other "$OWN/2/job/review/old.sh")" "its product's memory file and its own job's folder" || { rm -rf "$A" "$B"; return 1; }
  # its own memory file and its own job's folder are its own, relative or not
  for c in "cat $OWN/MEMORY.md" 'cat ../../../MEMORY.md' "echo '- a convention' >> $OWN/MEMORY.md" \
           'git diff origin/main...HEAD' 'ls -la src' 'cat src/a.sh' "grep -rn x $CO" 'cat src/*.sh' 'cat ../../../*.md' \
           'cat ../pi-memory/m.md' "cat $OWN/3/job/role-reviewer.md" 'grep -rn x .' 'rg x src' "find . -name '*.sh'"; do
    assert_eq "$(_sj guard_classify other "$c")" allow || { echo "shared job refused: $c"; rm -rf "$A" "$B"; return 1; }
  done
  for c in "$OWN/MEMORY.md" "$CO/src/a.sh" src/a.sh "$OWN/3/job/pi-memory/m.md"; do
    assert_eq "$(_sj guard_classify_read other "$c")" allow || { echo "shared job refused to read $c"; rm -rf "$A" "$B"; return 1; }
  done
  assert_eq "$(_sj guard_classify_path other "$OWN/MEMORY.md")" allow || { rm -rf "$A" "$B"; return 1; }
  assert_eq "$(_sj guard_classify_search other contents all 1 "$CO")" allow || { rm -rf "$A" "$B"; return 1; }
  assert_eq "$(_sj guard_classify_search other contents all 1 "$OWN/3/job")" allow || { rm -rf "$A" "$B"; return 1; }
  rm -rf "$A" "$B"
}
# ...and the rule is a shared job's alone: a PR's own reviewer reads any
# product's shared folder as before; a job whose launch names no folder of
# its own (its checkout elsewhere) has none, and every one is refused.
test_the_shared_folder_rule_binds_shared_jobs_alone_and_fails_closed() {
  _sj_setup
  local G="$B/.cel/shared/reviewer/gadget/MEMORY.md"
  assert_eq "$(CEL_ROLE=reviewer CEL_WORKSPACE="$A" CEL_REVIEW_CHECKOUT="$CO" _GUARD_CWD="$CO" guard_classify other "cat $G")" allow || { rm -rf "$A" "$B"; return 1; }
  assert_eq "$(CEL_ROLE=reviewer CEL_WORKSPACE="$A" guard_classify_read other "$G")" allow || { rm -rf "$A" "$B"; return 1; }
  assert_eq "$(CEL_ROLE=reviewer guard_classify_search other contents all 1 "$B")" allow || { rm -rf "$A" "$B"; return 1; }
  local was="$CO"; CO="$A/elsewhere/review"
  _deny "$(_sj guard_classify other "cat $OWN/MEMORY.md")" "a job with no folder of its own read widget's" || { rm -rf "$A" "$B"; return 1; }
  _deny "$(_sj guard_classify_read other "$OWN/MEMORY.md")" "a job with no folder of its own read widget's" || { rm -rf "$A" "$B"; return 1; }
  CO="$was"; rm -rf "$A" "$B"
}
