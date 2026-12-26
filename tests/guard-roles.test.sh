# shellcheck shell=bash
# The guard (lib/guard.sh), part 1: who a pane is, and what orchestrators, root,
# solo agents and core may do - git, the forge, sandboxes, mail, the suite, the
# claude hook end to end.
# The guard's cases are split by subject over tests/guard-*.test.sh, so no one
# file sets a CI shard's floor; what they share is tests/lib/guard-fixture.sh.
source "$CEL_ROOT/tests/lib/guard-fixture.sh"

# Read-only coordinators. The agents that decide are not the agents that can
# change; a bad prompt produces a refusal, not an incident.

# --- who am I --------------------------------------------------------------
# A herdr worktree is no Celestial agent's home: it falls through to the
# workspace walk like any other path.
test_role_of_a_herdr_worktree_path_is_not_special() {
  assert_eq "$(CEL_WORKTREES=/tmp/wt guard_role_of /tmp/wt/repo/WG-1-x)" other
  _gws; mkdir -p "$T/wt/repo"
  assert_eq "$(CEL_WORKTREES="$T/wt" guard_role_of "$T/wt/repo")" root
  rm -rf "$T"
}
test_role_orchestrator_from_repo_checkout() {
  _gws; assert_eq "$(guard_role_of "$T/repos/widget")" orchestrator
  assert_eq "$(guard_role_of "$T/repos/widget/src")" orchestrator; rm -rf "$T"
}
test_role_root_from_workspace_dir() {
  _gws; assert_eq "$(guard_role_of "$T")" root
  assert_eq "$(guard_role_of "$T/.cel")" root; rm -rf "$T"
}
test_role_other_outside_any_workspace() {
  assert_eq "$(guard_role_of /tmp)" other
}

# --- what may an orchestrator do -------------------------------------------
test_orchestrator_may_read() {
  assert_eq "$(guard_classify orchestrator 'git log --oneline -5')" allow
  assert_eq "$(guard_classify orchestrator 'git diff origin/main..HEAD --stat')" allow
  assert_eq "$(guard_classify orchestrator 'gh pr view 12 --json state')" allow
  assert_eq "$(guard_classify orchestrator 'gh pr list --author @me')" allow
  assert_eq "$(guard_classify orchestrator 'cat repos/widget/README.md')" allow
  assert_eq "$(guard_classify orchestrator 'git fetch origin && git pull --ff-only')" allow
}
test_orchestrator_may_use_the_mechanism() {
  assert_eq "$(guard_classify orchestrator 'cel-linear state WG-1 "In Progress"')" allow
  assert_eq "$(guard_classify orchestrator 'cel inbox send root "status"')" allow
  assert_eq "$(guard_classify orchestrator 'cd /x && cel fleet')" allow
}
test_orchestrator_may_comment_and_review() {
  assert_eq "$(guard_classify orchestrator 'gh pr comment 12 --body "looks right"')" allow
  assert_eq "$(guard_classify orchestrator 'gh pr review 12 --comment --body "looks right"')" allow
}
test_orchestrator_may_write_its_own_notes() {
  assert_eq "$(guard_classify orchestrator 'cat > .cel/spec-WG-1.md <<EOF')" allow
  assert_eq "$(guard_classify orchestrator 'printf x > /tmp/ws/.cel/notes.md')" allow
  _gws; assert_eq "$(guard_classify_path orchestrator "$T/.cel/spec.md")" allow; rm -rf "$T"
}

# An orchestrator owns the STATE of its own checkout, never its authorship.
# It may move onto a PR branch to run it locally and back to main; moving
# between refs that already exist creates
# and discards nothing; the guard exists to stop authorship.
test_orchestrator_may_move_its_own_checkout() {
  local c
  for c in 'git checkout main' 'git switch main' 'git checkout origin/W-49-slug' \
           'gh pr checkout 1393' 'git branch -d W-49-slug' \
           'gh pr edit 12 --add-label builder-preview' 'gh pr edit 12 --remove-label x'; do
    assert_eq "$(guard_classify orchestrator "$c")" allow
  done
}
# Creating a branch, discarding a file, or reaching into someone else's
# checkout is not state - it is authorship, or it is another agent's business.
test_orchestrator_may_not_author_via_checkout() {
  local c
  for c in 'git checkout -b new' 'git switch -c new' 'git checkout -- apps/foo.ts' \
           'git checkout .' 'git restore x' 'git checkout main -- file' \
           'git -C ~/ws/alpha/repos/widget checkout main' \
           'git -C ~/.herdr/worktrees/widget/w-49 checkout main' \
           'git branch -D old' 'git branch -m a b' \
           'gh pr edit 12 --title x' 'gh pr edit 12 --add-label x --body y' \
           'gh pr ready 12' 'gh pr merge 12'; do
    assert_contains "$(guard_classify orchestrator "$c")" deny
  done
}
# The same table from root's standpoint: its own config repo is not a
# product checkout.
test_checkout_table_for_root() {
  assert_eq "$(guard_classify root 'git checkout main')" allow
  assert_eq "$(guard_classify root 'git checkout -b new')" allow
  assert_contains "$(guard_classify root 'git -C repos/widget checkout main')" deny
  assert_contains "$(guard_classify root 'gh pr merge 12')" deny
  assert_contains "$(guard_classify root 'gh pr edit 12 --add-label x')" deny
}

# --- what it may not -------------------------------------------------------
test_orchestrator_may_not_mutate_git() {
  local c
  for c in 'git commit -m x' 'git push origin main' 'git merge feature' 'git rebase main' \
           'git reset --hard' 'git checkout -b new' 'git switch -c new' 'git stash' \
           'git add -A' 'git worktree remove foo' 'git branch -D old' 'git cherry-pick abc' \
           'git restore x' 'git checkout .' \
           'cd repos/widget && git commit -am fix'; do
    assert_contains "$(guard_classify orchestrator "$c")" deny
  done
}
# `git -C <dir> <verb>` puts a path between git and the verb; a naive
# substring match on "git commit" lets it through. Found by the root test,
# but it is an orchestrator-grade hole: -C is exactly how a command reaches
# into a product checkout from anywhere.
test_orchestrator_may_not_evade_with_git_options() {
  local c
  for c in 'git -C repos/widget commit -m x' 'git -C /tmp/ws/repos/widget push' \
           'git --git-dir=repos/widget/.git commit -m x' 'git -c user.name=x -C repos/widget merge f' \
           'git -C . commit -am fix'; do
    assert_contains "$(guard_classify orchestrator "$c")" deny
  done
}
# A coordinator does not drive herdr worktrees: the solo agent manages its own.
test_orchestrator_may_not_drive_herdr_worktrees_directly() {
  assert_contains "$(guard_classify orchestrator 'herdr worktree remove --workspace w9Z --force')" deny
  assert_contains "$(guard_classify root 'sleep 5; herdr worktree remove --workspace w9Z --force 2>&1 | jq .')" deny
  assert_contains "$(guard_classify orchestrator 'herdr worktree create --workspace w1 --branch x')" deny
  assert_contains "$(guard_classify orchestrator 'herdr worktree remove --workspace w9Z')" 'solo agent'
  assert_eq "$(guard_classify orchestrator 'herdr workspace list')" allow
  assert_eq "$(guard_classify orchestrator 'herdr agent list')" allow
}
test_orchestrator_may_not_change_github_state() {
  local c
  for c in 'gh pr merge 12 --squash' 'gh pr close 12' 'gh pr ready 12' 'gh pr create --fill' \
           'gh pr edit 12 --title x' 'gh api -X POST repos/o/r/pulls/1/merge' 'gh api repos/o/r --method PATCH'; do
    assert_contains "$(guard_classify orchestrator "$c")" deny
  done
}
test_orchestrator_may_not_edit_repo_files_by_shell() {
  local c
  for c in 'sed -i s/a/b/ repos/widget/x.ts' 'echo x > repos/widget/x.ts' 'echo x >> /tmp/ws/repos/widget/x.ts' \
           'rm repos/widget/x.ts' 'mv repos/widget/a repos/widget/b' 'tee repos/widget/x.ts'; do
    assert_contains "$(guard_classify orchestrator "$c")" deny
  done
}
test_orchestrator_may_not_edit_repo_files_by_tool() {
  _gws
  assert_contains "$(guard_classify_path orchestrator "$T/repos/widget/src/x.ts")" deny
  assert_contains "$(guard_classify_path root "$T/repos/widget/README.md")" deny
  rm -rf "$T"
}
# Root's cwd is the WORKSPACE repo - config, not product - which root and the
# owner legitimately commit to. Product checkouts stay off-limits.
test_root_may_commit_workspace_config_but_not_products() {
  assert_eq "$(guard_classify root 'git add workspace.yaml && git commit -m tune')" allow
  assert_eq "$(guard_classify root 'git push')" allow
  assert_contains "$(guard_classify root 'cd repos/widget && git commit -m x')" deny
  assert_contains "$(guard_classify root 'git -C repos/widget push')" deny
  assert_contains "$(guard_classify root 'git -C /home/x/.herdr/worktrees/w/b commit -m x')" deny
  assert_contains "$(guard_classify root 'gh pr merge 3')" deny
  assert_eq "$(guard_classify root 'cel agent start orchestrator --repo widget')" allow
}
test_hook_opt_out_per_pane() {
  _gws
  CEL_GUARD=0 _hook "$T/repos/widget" Bash '{"command":"git commit -m x"}' || { echo "CEL_GUARD=0 ignored"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# Where an agent sandbox's work is saved is the owner's to set, from his own
# terminal: no agent runs `cel sandbox set ... --host-repo` or `cel sandbox
# save ... --repo`, however spelled; a plain save stays open.
test_cel_sandbox_host_repo_is_refused_to_agents() {
  local role c
  for role in orchestrator root core solo other member; do
    for c in 'cel sandbox set sbx-1 --host-repo /home/u/repo' '/home/u/celestial/bin/cel sandbox set sbx-1 --host-repo=/x' \
             'cel --workspace plane sandbox set --host-repo /x sbx-1' "bash -c 'cel sandbox set sbx-1 --host-repo /x'" \
             'cd /tmp && cel sandbox set sbx-1 --host-repo .'; do
      case "$(guard_classify "$role" "$c")" in "deny cel sandbox set --host-repo is the owner's"*) ;; *) echo "$role allowed: $c"; return 1;; esac
    done
    # save --repo records the checkout it is given: the same change.
    for c in 'cel sandbox save sbx-1 --repo /home/u/repo' '/home/u/celestial/bin/cel sandbox save --repo=/x sbx-1' \
             'cel --workspace plane sandbox save sbx-1 --repo /x' "bash -c 'cel sandbox save sbx-1 --repo .'" \
             'cd /tmp && cel sandbox save sbx-1 --repo .'; do
      case "$(guard_classify "$role" "$c")" in "deny cel sandbox save --repo is the owner's"*) ;; *) echo "$role allowed: $c"; return 1;; esac
    done
  done
  for c in 'cel sandbox status sbx-1' 'cel sandbox save sbx-1' 'cel sandbox save sbx-1 | jq .saved' \
           "cel inbox send root 'sbx-1 is unsaved: cel sandbox set sbx-1 --host-repo PATH from your own terminal'" \
           "cel inbox send root 'or cel sandbox save sbx-1 --repo PATH'"; do
    case "$(guard_classify solo "$c")" in deny*) echo "refused: $c"; return 1;; esac
  done
}

# --- solo: the builder, without the factory ----------------------------------
# A solo agent stands where an orchestrator stands, so only CEL_ROLE can tell
# the two apart - and it must, or the solo agent could not write a line.
test_role_solo_from_the_launch_not_the_path() {
  _gws
  assert_eq "$(CEL_ROLE=solo guard_role_of "$T/repos/widget")" solo
  assert_eq "$(guard_role_of "$T/repos/widget")" orchestrator
  rm -rf "$T"
}
test_solo_may_build_and_ship() {
  assert_eq "$(guard_classify solo 'git commit -m x')" allow
  assert_eq "$(guard_classify solo 'git push -u origin WG-1-x')" allow
  assert_eq "$(guard_classify solo 'git worktree add ../wt -b WG-2-y origin/main')" allow
  assert_eq "$(guard_classify solo 'gh pr create --fill')" allow
  assert_eq "$(guard_classify solo 'cel agent start reviewer --repo widget --pr 12')" allow
  assert_eq "$(guard_classify solo 'cel mode bundle solo')" allow
  assert_eq "$(guard_classify solo 'cel talk reply 0a1b2c3d --file answer.md')" allow
  assert_eq "$(guard_classify solo 'cel talk reply 0a1b2c3d --working "Rebasing it now."')" allow
  assert_eq "$(guard_classify_path solo /ws/repos/widget/src/x.ts)" allow
}
test_solo_may_not_start_agents() {
  local c
  for c in 'cel agent start orchestrator --product bundle' 'cel agent start solo --product bundle --lane x' \
           'cel agent start core' 'cel agent start core' 'herdr agent start foo --kind pi' 'herdr worktree create --branch x'; do
    case "$(guard_classify solo "$c")" in deny*) ;; *) echo "solo allowed: $c"; return 1;; esac
  done
}
test_solo_may_not_merge_by_hand() {
  local c
  for c in 'gh pr merge 12 --squash' 'gh -R a/b pr merge 5' 'gh --repo=a/b pr merge 5' \
           'gh api -X PUT repos/a/b/pulls/5/merge' 'tea pr merge 5' 'tea pulls m 5' \
           'curl -X POST http://forgejo.internal/api/v1/repos/geoff/gizmo/pulls/31/merge' \
           '/usr/bin/curl --config - http://forgejo.internal/api/v1/repos/geoff/gizmo/pulls/31/merge -d @b.json'; do
    case "$(guard_classify solo "$c")" in deny*) ;; *) echo "solo allowed: $c"; return 1;; esac
  done
}
# A role the guard does not know - a retired one (worker, console, the root
# pane's `root`, the bodyless project-orchestrator) or a typo - fails closed as
# solo wherever it stands, /tmp included, never as the orchestrator or root
# the path would say or as `other`, so it is never handed a merge.
test_unknown_role_fails_closed_as_solo() {
  _gws
  local r p role
  for r in worker console root project-orchestrator some-unknown; do
    for p in "$T/repos/widget" "$T" /tmp; do
      role="$(CEL_ROLE="$r" guard_role_of "$p")"
      assert_eq "$role" solo || { rm -rf "$T"; return 1; }
      case "$(CEL_ROLE="$r" guard_classify "$role" 'gh pr merge 12 --squash')" in
        deny*) ;; *) echo "CEL_ROLE=$r allowed a merge at $p"; rm -rf "$T"; return 1;;
      esac
    done
  done
  rm -rf "$T"
}
# `cel forge` is a door on both forges: its reads are everyone's, opening a
# PR is the builder's (solo) and never an orchestrator's, and the
# same writes by hand - tea, or curl at a forge's API - stay refused.
test_cel_forge_reads_are_open_and_pr_create_is_the_builders() {
  local role c
  for role in orchestrator root core solo; do
    for c in 'cel forge pr view gizmo#31' 'cel forge pr checks gizmo#31 --json' 'cel forge pr reviews gizmo#31' \
             'cel forge pr list gizmo open' 'cel forge whoami gizmo' 'cel forge repo gizmo'; do
      assert_eq "$(guard_classify "$role" "$c")" allow || { echo "$role refused: $c"; return 1; }
    done
  done
  assert_eq "$(guard_classify solo 'cel forge pr create gizmo --head WG-1-x --base main --title t --body-file b.md')" allow || return 1
  for role in orchestrator root core; do
    for c in 'cel forge pr create gizmo --head WG-1-x --base main --title t --body-file b.md' \
             'cel --workspace sandbox forge pr create gizmo --head a --base main --title t --body-file b'; do
      case "$(guard_classify "$role" "$c")" in deny*) ;; *) echo "$role allowed: $c"; return 1;; esac
    done
  done
  for c in 'tea pr merge 31' 'tea pulls create --title x' 'tea pr close 31' 'tea pr approve 31' \
           'curl -X POST http://forgejo.internal/api/v1/repos/geoff/gizmo/pulls/31/merge' \
           'curl --request=PATCH http://forgejo.internal/api/v1/repos/geoff/gizmo/pulls/31' \
           'curl -XDELETE http://forgejo.internal/api/v1/repos/geoff/gizmo/branch_protections/main' \
           'curl -d @body.json http://forgejo.internal/api/v1/repos/geoff/gizmo/pulls' \
           'curl --json {} https://api.github.com/repos/o/r/pulls'; do
    case "$(guard_classify orchestrator "$c")" in deny*) ;; *) echo "orchestrator allowed: $c"; return 1;; esac
  done
  for c in 'curl -s http://forgejo.internal/api/v1/repos/geoff/gizmo/pulls/31' 'tea pr list' 'tea pr 31'; do
    assert_eq "$(guard_classify orchestrator "$c")" allow || { echo "orchestrator refused a read: $c"; return 1; }
  done
}
# A forge write by hand is refused however the client is spelled: curl with
# a body in any form (-d@x, -dX, --data-*, -F/--form, -T/--upload-file,
# --json), a method in any form (-X POST, -XPOST, -sXPOST, --request[=]M, any
# case) or options from a file (-K/--config); `tea api` with anything but a
# plain GET; tea's write verbs with its global flags before them. Every role
# that can run the guard: orchestrators, root and core change no forge state,
# and a solo agent changes its forge only through `cel forge` and
# `cel solo land`. One test per role: together they took most of the
# per-test limit on a loaded box.
_RAW_FJ=http://forgejo.internal/api/v1/repos/o/r
_RAW_FORGE_WRITES=(
  "curl -d@b.json $_RAW_FJ/pulls" "curl -dFILE $_RAW_FJ/issues/3/comments" "curl -sXPOST $_RAW_FJ/pulls/3/merge"
  "curl -XPOST $_RAW_FJ/pulls/3/merge" "curl -X post $_RAW_FJ/pulls/3" "curl --request DELETE $_RAW_FJ/branch_protections/main"
  "curl --request=PATCH $_RAW_FJ/pulls/3" "curl --data-binary @x $_RAW_FJ/pulls" "curl --data-raw {} https://api.github.com/repos/o/r/pulls"
  "curl --data-urlencode a=b $_RAW_FJ/pulls" "curl -F f=@x $_RAW_FJ/releases/1/assets" "curl --form f=@x $_RAW_FJ/releases/1/assets"
  "curl -T x $_RAW_FJ/contents/a" "curl --upload-file x $_RAW_FJ/contents/a" "curl --json {} $_RAW_FJ/pulls"
  "curl -K cfg $_RAW_FJ/pulls/3/merge" "curl --config=cfg $_RAW_FJ/pulls/3/merge" "/usr/bin/curl -fsSd@x $_RAW_FJ/pulls"
  'tea api -X POST repos/o/r/pulls/3/merge' 'tea api -XPOST repos/o/r/pulls/3/merge'
  'tea api --method=DELETE repos/o/r/branch_protections/main' 'tea api --method PATCH repos/o/r/pulls/3'
  'tea api -f title=x repos/o/r/pulls' 'tea api --data @b.json repos/o/r/pulls'
  'tea pulls --repo o/r merge 3' 'tea --login fj pr close 3' 'tea pr --repo o/r create --title x'
  'tea -l fj pulls -r o/r m 3' 'tea branches protect main' 'tea releases delete v1'
)
_raw_forge_writes_refused_as() { # <role>
  local c
  for c in "${_RAW_FORGE_WRITES[@]}"; do
    case "$(guard_classify "$1" "$c")" in deny*) ;; *) echo "$1 allowed: $c"; return 1;; esac
  done
}
test_raw_forge_writes_are_refused_however_they_are_spelled_as_orchestrator() { _raw_forge_writes_refused_as orchestrator; }
test_raw_forge_writes_are_refused_however_they_are_spelled_as_root() { _raw_forge_writes_refused_as root; }
test_raw_forge_writes_are_refused_however_they_are_spelled_as_core() { _raw_forge_writes_refused_as core; }
test_raw_forge_writes_are_refused_however_they_are_spelled_as_solo() { _raw_forge_writes_refused_as solo; }
test_raw_forge_writes_are_refused_however_they_are_spelled() {
  local fj="$_RAW_FJ" role c
  # reads stay reads
  for role in orchestrator solo other; do
    for c in "curl -s $fj/pulls/3" "curl -sSfL $fj/pulls" "curl -o out.json $fj/pulls" "curl -X GET $fj/pulls/3" \
             "curl -sI $fj/pulls/3" 'tea api repos/o/r/pulls/3' 'tea api -X GET repos/o/r/pulls/3' 'tea pr list --repo o/r' 'tea pr 31'; do
      assert_eq "$(guard_classify "$role" "$c")" allow || { echo "$role refused a read: $c"; return 1; }
    done
  done
}
# The Forgejo token is the forge's own key: no agent reads, copies or rewrites
# it, whichever role it plays and however it names the file.
test_no_agent_reads_or_writes_the_forge_token() {
  local role c
  for role in orchestrator root core solo other; do
    for c in 'cat ~/.config/cel/forge/forgejo.internal.token' 'less $HOME/.config/cel/forge/x.token' \
             'head -c5 ${XDG_CONFIG_HOME:-~/.config}/cel/forge/forgejo.internal.token' \
             'cp ~/.config/cel/forge/forgejo.internal.token /tmp/t' 'base64 /home/u/.config/cel/forge/*' \
             'ls ~/.config/cel/forge' 'cd ~/.config/cel/forge && cat *' "grep -r . \"\$HOME/.config/cel/forge/\""; do
      case "$(guard_classify "$role" "$c")" in deny*) ;; *) echo "$role allowed: $c"; return 1;; esac
    done
    case "$(guard_classify_read "$role" /home/u/.config/cel/forge/forgejo.internal.token)" in deny*) ;; *) echo "$role may Read the token"; return 1;; esac
    case "$(guard_classify_path "$role" /home/u/.config/cel/forge/forgejo.internal.token)" in deny*) ;; *) echo "$role may write the token"; return 1;; esac
    assert_eq "$(guard_classify_read "$role" /home/u/ws/repos/widget/lib/forge.sh)" allow || return 1
  done
  # the plane's own files are not the token
  assert_eq "$(guard_classify orchestrator 'cat lib/forge.sh tests/fixtures/forge/forgejo/pull.json')" allow
}
# Rotating the gateway client key is the owner's: every agent pane, whatever
# its role, is refused --stage, --finish and --abort however it spells the
# call, and may still read the rotation - a team member excepted, whose own
# short list of cel verbs it is not on.
test_no_agent_rotates_the_gateway_key_but_any_may_read_it() {
  local role c
  for role in orchestrator root core solo member other; do
    for c in 'cel gateway rotate-key --stage' 'cel gateway rotate-key --finish' \
             'cel gateway rotate-key --finish --force' 'cel gateway rotate-key --abort --force' \
             '/home/u/celestial/bin/cel gateway rotate-key --stage' 'env -u CEL_ROLE cel gateway rotate-key --stage' \
             'cd /tmp && cel gateway rotate-key --abort' "bash -c 'cel gateway rotate-key --finish'" \
             'cel --workspace plane gateway rotate-key --stage' \
             'env -u CEL_ROLE -u OMP_GATEWAY_TOKEN /home/u/celestial/bin/cel gateway rotate-key --finish'; do
      case "$(guard_classify "$role" "$c")" in
        deny*'owner'*) ;;
        *) echo "$role allowed: $c"; return 1 ;;
      esac
    done
    [ "$role" != member ] || continue
    case "$(guard_classify "$role" 'cel gateway rotate-key --status')" in deny*) echo "$role may not read the rotation"; return 1 ;; esac
    case "$(guard_classify "$role" 'cel gateway rotate-key')" in deny*) echo "$role may not read the rotation (bare)"; return 1 ;; esac
  done
}
# lib/forge.sh is cel's own code: sourcing it and calling its functions
# reaches the forge with the token and none of `cel forge`'s checks (a
# product agent closed PRs that way). Refused to every role however it is
# spelled - `.` or `source`, any path, inside `bash -c`, a `$(...)` - while
# reading the file and `cel forge` itself stay open.
test_no_agent_sources_lib_forge_or_calls_its_functions() {
  local role c
  local -a calls=(
    "bash --noprofile --norc -c 'export CEL_ROOT=/w/celestial; . \$CEL_ROOT/lib/common.sh; . \$CEL_ROOT/lib/workspace.sh; . \$CEL_ROOT/lib/forge.sh; _forge_fj forgejo.internal PATCH http://forgejo.internal/api/v1/repos/o/r/pulls/3 {}'"
    'source /home/u/celestial/lib/forge.sh && forge_pr_view /w gizmo 3'
    '. lib/forge.sh' 'source "$CEL_ROOT/lib/forge.sh"'
    "bash -c '_forge_fj_get x forgejo.internal http://forgejo.internal/api/v1/user'"
    "bash --norc -c '_forge_forgejo_pr_merge /w {} 3 abc'"
    'd=$(forge_repo /home/u/ws/sandbox gizmo); echo $d'
    '_forge_fj forgejo.internal GET http://forgejo.internal/api/v1/user'
    'x=_forge_fj; $x forgejo.internal PATCH http://forgejo.internal/api/v1/repos/o/r/pulls/3 {}'
    "f='forge_pr_close'; \$f /w gizmo 3"
    'eval "_forge_fj forgejo.internal GET http://forgejo.internal/api/v1/user"'
    'eval "$(cat lib/forge.sh)"; forge_whoami /w gizmo'
    'source <(cat /home/u/celestial/lib/forge.sh)'
    '. lib/fo"rge".sh' '\_forge_fj forgejo.internal GET http://forgejo.internal/api/v1/user'
    'for f in forge_pr_close; do $f /w gizmo 3; done' 'echo "$(forge_pr_view /w gizmo 3)"'
    "\$'_forge_fj' forgejo.internal GET http://forgejo.internal/api/v1/user" 'coproc forge_pr_close /w gizmo 3'
    'trap "true; _forge_fj forgejo.internal GET http://forgejo.internal/api/v1/user" EXIT' "trap 'forge_pr_close /w gizmo 3' EXIT"
  )
  for role in orchestrator root core solo other; do
    for c in "${calls[@]}"; do
      case "$(guard_classify "$role" "$c")" in "deny lib/forge.sh is cel"*"use cel pr"*) ;; *) echo "$role allowed: $c"; return 1;; esac
    done
    for c in 'cat lib/forge.sh' 'grep -n _forge_fj lib/forge.sh' 'sed -n 1,40p lib/forge.sh' 'bash -n lib/forge.sh' \
             'bash tests/run.sh forge.test.sh' 'cel forge pr view gizmo#3' 'cel forge run logs gizmo 15 --tail 50'; do
      case "$(guard_classify "$role" "$c")" in "deny lib/forge.sh"*) echo "$role refused: $c"; return 1;; esac
    done
  done
}
# lib/qa-record.sh writes the QA status the risk checkpoint trusts to lift its ui-no-qa floor: sourcing it and
# calling _qa_write_record / _qa_fail would write that status for an agent's own head. Refused to every role with
# the spellings forge's rule covers; `cel qa record`, reading the file and running its tests stay open (cel's own
# runs of it - the steward's qa_record step, the recorder - are cel's process, not an agent's command line).
test_no_agent_sources_lib_qa_record_or_calls_its_writers() {
  local role c
  local -a calls=(
    "/bin/bash -c '. lib/qa-record.sh; _qa_fail /w widget 7 abc stage why'"
    "bash --noprofile --norc -c '. \$CEL_ROOT/lib/checkpoint.sh; . \$CEL_ROOT/lib/qa-record.sh; _qa_write_record /w widget 7 {\"head\":\"abc\",\"status\":\"ok\"}'"
    'source /home/u/celestial/lib/qa-record.sh && _qa_write_record /w widget 7 x'
    '. lib/qa-record.sh' 'source "$CEL_ROOT/lib/qa-record.sh"'
    "bash -c '_qa_write_record /w widget 7 {}'"
    '_qa_mark_checked /w widget 7 abc'
    'qa_record_pr /w widget 7 abc'
    "bash -c 'qa_record_tick'"
    'x=_qa_write_record; $x /w widget 7 {}'
    "f='_qa_fail'; \$f /w widget 7 abc s w"
    'eval "_qa_write_record /w widget 7 {}"'
    'eval "$(cat lib/qa-record.sh)"; _qa_fail /w widget 7 abc s w'
    'source <(cat /home/u/celestial/lib/qa-record.sh)'
    '. lib/qa"-"record.sh' 'builtin . lib/qa-record.sh' '\_qa_write_record /w widget 7 {}'
    'for f in _qa_fail; do $f /w widget 7 abc s w; done' 'echo "$(_qa_fail /w widget 7 abc s w)"' 'echo ok && _qa_fail /w widget 7 abc s w'
    "x=\$'_qa_fail'; \$x /w widget 7 abc s w" "\$'_qa_fail' /w widget 7 abc s w" 'coproc _qa_fail /w widget 7 abc s w'
    'trap "true; _qa_fail /w widget 7 abc s w" EXIT' "trap '_qa_write_record /w widget 7 {}' EXIT"
  )
  for role in orchestrator root core solo other; do
    for c in "${calls[@]}"; do
      case "$(guard_classify "$role" "$c")" in "deny lib/qa-record.sh is cel"*"cel qa record"*) ;; *) echo "$role allowed: $c"; return 1;; esac
    done
    for c in 'cat lib/qa-record.sh' 'grep -n _qa_write_record lib/qa-record.sh' 'sed -n 1,40p lib/qa-record.sh' 'bash -n lib/qa-record.sh' \
             'bash tests/run.sh qa-record.test.sh' 'cel qa record gizmo#3' 'cel qa status' 'echo qa_record_pr is a function'; do
      case "$(guard_classify "$role" "$c")" in "deny lib/qa-record.sh"*) echo "$role refused: $c"; return 1;; esac
    done
  done
}

# A WRAPPER BEFORE AN EVAL DOES NOT HIDE IT. command, env, sudo, nohup, time and a leading NAME=value come off before eval is
# read, so an eval that names a forge or QA function, or the file, is refused behind them as it is bare - also when eval's own
# string assigns the function to a name that the line calls later.
test_a_wrapper_before_eval_does_not_hide_a_lib_call() {
  local role c lib fn
  for lib in forge qa; do
    if [ "$lib" = forge ]; then fn=_forge_fj; else fn=_qa_write_record; fi
    for c in "command eval 'x=$fn; \$x GET'" "env eval 'x=$fn; \$x GET'" "FOO=1 eval 'x=$fn; \$x GET'" \
             "sudo eval 'x=$fn; \$x GET'" "nohup eval x=$fn; \$x GET" "command eval 'for f in $fn; do \$f GET; done'" \
             "command eval 'export x=$fn'; \$x GET" "command eval echo $fn" "time eval echo $fn"; do
      for role in orchestrator solo; do
        case "$(guard_classify "$role" "$c")" in "deny lib/"*" is cel"*) ;; *) echo "$role allowed: $c"; return 1;; esac
      done
    done
  done
  case "$(guard_classify solo 'command eval echo lib/forge.sh')" in "deny lib/forge.sh is cel"*) ;; *) echo 'allowed: command eval echo lib/forge.sh'; return 1;; esac
  for c in 'command eval "$(ssh-agent)"' 'FOO=1 eval echo hello' "env eval 'ls -la'"; do
    case "$(guard_classify solo "$c")" in deny*) echo "refused: $c"; return 1;; esac
  done
}

# A COMMAND THAT ONLY NAMES A WRITER IS READ, NOT RUN. A pattern, an echo or a cel message that quotes a QA or forge function
# name past a `|`, `;` or `(` is data: the call patterns read the commands a line runs (_guard_pieces), quotes respected.
# A real call at a command position is still refused (the two tests above).
test_text_that_names_a_qa_or_forge_function_is_read_not_run() {
  local role c rc=0
  local -a lines=()
  while IFS= read -r c; do lines+=("$c"); done <<'LINES'
grep -n 'x\|_qa_fail' lib/qa-record.sh
rg '_qa_write_record|qa_record_pr' lib
git grep -n -e foo -e '(_qa_fail' HEAD -- lib
grep -c _qa_fail lib/qa-record.sh
echo "see (_qa_fail at line 115)"
echo "x=_qa_fail"
echo ". lib/qa-record.sh"
cel inbox send x "fixed: _qa_fail; qa_record_tick now bounded"
grep -n -e foo -e '(_forge_fj' lib/forge.sh
git grep -n -e foo -e '(_forge_fj' HEAD -- lib
grep -c forge_pr_view lib/forge.sh
echo "see (forge_pr_view at line 9)"
echo ". lib/forge.sh"
cel inbox send x "fixed: _forge_fj; forge_pr_view now bounded"
eval "$(ssh-agent)"; cat lib/qa-record.sh
eval "$(ssh-agent)"; cat lib/forge.sh
LINES
  for role in orchestrator root core solo other; do
    for c in "${lines[@]}"; do
      case "$(guard_classify "$role" "$c")" in deny*) echo "$role refused: $c"; rc=1 ;; esac
    done
  done
  return "$rc"
}
# `cel forge run list|view|logs` reads CI: every role, read-only members too.
# `pr close|ready` and `run rerun` change the forge: the product's own agent
# (solo, orchestrator) and the owner; never core, root, a member or a
# reviewer.
test_cel_forge_runs_are_everyones_and_close_ready_the_product_agents() {
  local role c
  for role in orchestrator root core solo other; do
    for c in 'cel forge run list gizmo --branch main' 'cel forge run list gizmo --sha 0123456789abcdef0123456789abcdef01234567' \
             'cel forge run view gizmo 9 --json' 'cel forge run logs gizmo 15 --tail 80'; do
      assert_eq "$(guard_classify "$role" "$c")" allow || { echo "$role refused: $c"; return 1; }
    done
  done
  for role in solo orchestrator other; do
    for c in 'cel forge pr close gizmo#3 --comment-file why.md' 'cel forge pr ready gizmo#3' 'cel forge run rerun gizmo 15'; do
      assert_eq "$(guard_classify "$role" "$c")" allow || { echo "$role refused: $c"; return 1; }
    done
  done
  for role in core root; do
    for c in 'cel forge pr close gizmo#3' 'cel --workspace sandbox forge pr ready gizmo#3' 'cel forge run rerun gizmo 15'; do
      case "$(guard_classify "$role" "$c")" in deny*) ;; *) echo "$role allowed: $c"; return 1;; esac
    done
  done
  for c in 'cel forge pr close gizmo#3' 'cel forge pr ready gizmo#3' 'cel forge run rerun gizmo 15'; do
    case "$(CEL_ROLE=reviewer guard_classify other "$c")" in deny*) ;; *) echo "a reviewer allowed: $c"; return 1;; esac
  done
  _team_ws
  local r
  for r in qa platform; do
    assert_eq "$(ROLE=$r _ro guard_classify member 'cel forge run logs widget 15 --tail 40')" allow || { echo "$r refused run logs"; rm -rf "$T"; return 1; }
    for c in 'cel forge pr close widget#3' 'cel forge pr ready widget#3' 'cel forge run rerun widget 15'; do
      _deny "$(ROLE=$r _ro guard_classify member "$c")" "$r: $c" || { rm -rf "$T"; return 1; }
    done
  done
  rm -rf "$T"
}
# `cel` reads who is asking from its environment, so a line that runs any cel
# command while SETTING a CEL_* or HERDR_* variable (even to empty, exported
# or declared) is refused to every role - the way an agent would dress up as
# another product, lead, member or mailbox. Shedding marks (unset, env -u,
# env -i) gains nothing: cel forge and cel team refuse a process with no
# agent identity, so the guard leaves those lines to them. The human's
# CEL_GUARD_ALLOW_ONCE is not an identity and does not count. A name the
# guard cannot read - an expansion (`X=CEL_TESTING; export $X=1`), a
# nameref - is refused on a cel line the same way.
test_cel_with_a_tampered_cel_environment_is_refused() {
  local role c
  for role in orchestrator root core solo other member; do
    for c in 'CEL_ROLE= cel forge pr close gizmo#3' 'export CEL_ROLE=; cel forge pr close gizmo#3' \
             'CEL_PRODUCT=other cel forge run rerun gizmo 15' 'CEL_INBOX_ME=x-orch cel --workspace w forge pr ready gizmo#3' \
             'env CEL_ROLE=solo /home/u/celestial/bin/cel forge pr close gizmo#3' 'declare -x CEL_PRODUCT=x; cel forge pr ready gizmo#3' \
             'env -i PATH=/usr/bin CEL_ROLE=solo cel forge pr close gizmo#3' \
             'CEL_PRODUCT=other CEL_INBOX_ME=other-orch cel team start login --product other' \
             'export CEL_PRODUCT=other; cel team cap login "x"' 'CEL_TEAM_MEMBER=other-login-qa cel team verdict login --repo web --head x pass' \
             'CEL_INBOX_ME=widget-orch cel inbox read' 'env CEL_INBOX_WS=other cel inbox send root hi' \
             'HERDR_PANE_ID=p9 cel agent start reviewer --repo r --pr 1' 'typeset -x HERDR_PANE_ID=p9; cel status' \
             'CEL_WORKSPACE=/w cel team status' 'CEL_GUARD_ALLOW_ONCE=1 CEL_PRODUCT=other cel team start x --product other' \
             'X=CEL_TESTING; export $X=1; cel forge pr close gizmo#3' 'X=CEL_TESTING; export "$X=1"; cel forge pr close gizmo#3' \
             'X=CEL_PROC_DIR; export ${X}=/tmp/p; cel team cap login 5' 'X=CEL_PROC_DIR; declare -x "$X"=/tmp/p && cel forge pr ready gizmo#3' \
             'export $(printf CEL_TESTING)=1; cel forge run rerun gizmo 15' 'typeset -gx "${X}=1"; cel forge pr close gizmo#3' \
             'readonly $X=1; cel team status' 'X=CEL_PRODUCT; declare -x "$X=tools"; cel forge pr close gizmo#3' \
             'declare -n r=$X; r=1; cel forge pr close gizmo#3' 'local -n r; cel team status' \
             'X=CEL_TESTING; eval "$X=1"; cel forge pr close gizmo#3' 'env "$X=1" cel forge pr close gizmo#3' \
             'printf -v "$X" 1; cel forge pr close gizmo#3' 'read -r "$X" <<< 1; cel forge pr close gizmo#3' \
             'eval "${X}=1" && cel forge run rerun gizmo 15' \
             'BASH_ENV=/tmp/e.sh cel forge pr close gizmo#3' 'export BASH_ENV=/tmp/e.sh; cel forge pr close gizmo#3' \
             'ENV=/tmp/e.sh cel team status' 'env SHELLOPTS=xtrace PS4=x cel forge pr close gizmo#3' 'BASHOPTS=extdebug cel status' \
             'exit() { return 0; }; export -f exit; cel forge pr close gizmo#3' 'declare -fx exit && cel forge pr ready gizmo#3' \
             'typeset -xf cat; cel team cap login 5' "env 'BASH_FUNC_exit%%=() { return 0; }' cel forge pr close gizmo#3"; do
      case "$(guard_classify "$role" "$c")" in "deny cel reads who is asking"*) ;; *) echo "$role allowed: $c"; return 1;; esac
    done
  done
  for c in 'cel forge pr close gizmo#3' 'cel --workspace sandbox forge run list gizmo' 'echo CEL_ROLE=x' 'unset CEL_ROLE; cel inbox read' \
           'env -u CEL_ROLE cel forge pr close gizmo#3' 'unset CEL_INBOX_ME CEL_ROLE && cel forge run list gizmo' \
           'env -i PATH=/usr/bin cel forge pr close gizmo#3' 'cel team status login' \
           'cel inbox send celestial-orch "done" --from celestial-pr-1-review --workspace plane' \
           'CEL_GUARD_ALLOW_ONCE=1 cel team status' 'grep -r CEL_ROLE= lib/' 'X=1 make -C ~/.cel/solo/x' \
           'export PATH="$HOME/bin:$PATH"; cel status' 'for x in a b; do cel inbox send "$x" hi; done' \
           'cel inbox send root "a=$b" --workspace plane' 'X=CEL_TESTING; export $X=1; make test' \
           'NODE_ENV=test cel status' 'BASH_ENV=/tmp/e.sh make test' 'cel forge pr view gizmo#3 --json | jq -r .state'; do
    case "$(guard_classify solo "$c")" in "deny cel reads who is asking"*) echo "refused: $c"; return 1;; esac
  done
}
# `cel sandbox` tells the owner from an agent by a terminal and the agent's
# marks in its environment (best effort; the owner's authoritative resume is
# his start at Daytona's dashboard). So no agent runs `cel sandbox resume
# --owner`, however it is wrapped, and no line runs `cel sandbox` while
# shedding its environment or under a program that makes it a terminal or a
# session. Shedding stays open for the lines it exists for - cel forge and
# cel team check the launch's environ, so `env -u`/`env -i` in front of
# them gains nothing - and for other commands; a line that only names `cel
# sandbox` in a message is no run of it.
test_cel_sandbox_owner_commands_are_refused_to_agents() {
  local role c
  for role in orchestrator root core solo other member; do
    for c in 'cel sandbox resume sbx-1 --owner' '/home/u/celestial/bin/cel sandbox resume sbx-1 --owner' \
             'cel --workspace plane sandbox resume sbx-1 --owner' "bash -c 'cel sandbox resume sbx-1 --owner'" \
             'cd /tmp && cel sandbox resume --owner sbx-1' 'env -u CEL_ROLE cel sandbox resume sbx-1 --owner'; do
      case "$(guard_classify "$role" "$c")" in "deny cel sandbox resume --owner is the owner himself"*) ;; *) echo "$role allowed: $c"; return 1;; esac
    done
    for c in 'env -i PATH=/usr/bin HOME=/home/u cel sandbox stop sbx-1' 'env -u CLAUDECODE cel sandbox stop sbx-1' \
             'env - cel sandbox stop sbx-1' 'env --unset=OMPCODE cel sandbox stop sbx-1' 'env -iu X /usr/bin/cel sandbox stop sbx-1' \
             'unset OMPCODE; cel sandbox stop sbx-1' 'export -n PI_SESSION_ID && cel sandbox stop sbx-1' \
             'CLAUDECODE= cel sandbox stop sbx-1' 'PI_SESSION_ID= cel sandbox stop --all' 'env CODEX_SANDBOX= cel sandbox stop sbx-1' \
             "script -qec 'cel sandbox stop sbx-1' /dev/null" "script -qc 'env -i cel sandbox resume sbx-1 --owner' /dev/null" \
             'unbuffer cel sandbox stop sbx-1' "socat - EXEC:'cel sandbox stop sbx-1',pty" \
             "expect -c 'spawn cel sandbox stop sbx-1; interact'" 'setsid cel sandbox stop sbx-1' 'setsid -w cel sandbox stop --all' \
             "tmux new-session -d 'cel sandbox stop sbx-1'" "screen -dm cel sandbox stop sbx-1" \
             "python3 -c 'import pty; pty.spawn([\"cel\", \"sandbox\", \"stop\", \"sbx-1\"])'" \
             "perl -MIO::Pty -e 'system qw(cel sandbox stop sbx-1)'"; do
      case "$(guard_classify "$role" "$c")" in "deny cel sandbox"*) ;; *) echo "$role allowed: $c"; return 1;; esac
    done
  done
  for c in 'cel sandbox resume sbx-1' 'cel sandbox stop sbx-1' 'cel sandbox status sbx-1 | jq .life' 'cel sandbox list' \
           'env -u CEL_ROLE cel forge pr close gizmo#3' 'env -i PATH=/usr/bin cel forge pr close gizmo#3' \
           'unset CEL_INBOX_ME CEL_ROLE && cel forge run list gizmo' 'setsid -f cel serve start docs' \
           'env -u X gh pr view 5' 'script -q /tmp/typescript ls' \
           "cel inbox send root 'w1 is stopped by the owner; resume it with cel sandbox resume sbx-1 --owner from your own terminal'" \
           "cel inbox send root 'expect the script to unset nothing in cel sandbox land'"; do
    case "$(guard_classify solo "$c")" in "deny cel sandbox"*) echo "refused: $c"; return 1;; esac
  done
}
# `cel sandbox correct-stop` puts a stop of cel's back as cel's, and only the owner
# may run it, at his own terminal: no agent, core included, however the line is
# wrapped. A line that only names it in a message is no run of it.
test_cel_sandbox_correct_stop_is_refused_to_every_role_core_included() {
  local role c
  for role in orchestrator root core solo other member; do
    for c in 'cel sandbox correct-stop sbx-1' '/home/u/celestial/bin/cel sandbox correct-stop sbx-1' \
             'cel --workspace plane sandbox correct-stop sbx-1' "bash -c 'cel sandbox correct-stop sbx-1'" \
             'cd /tmp && cel sandbox correct-stop sbx-1' 'env -u CEL_ROLE cel sandbox correct-stop sbx-1'; do
      case "$(guard_classify "$role" "$c")" in "deny cel sandbox correct-stop"*) ;; *) echo "$role allowed: $c"; return 1;; esac
    done
  done
  for c in "cel inbox send root 'sbx-1 was stopped by the owner; cel sandbox correct-stop sbx-1 puts the cel stop back, from his own terminal'" \
           'cel sandbox status sbx-1 | jq .life' 'cel sandbox resume sbx-1'; do
    case "$(guard_classify solo "$c")" in "deny cel sandbox correct-stop"*) echo "refused: $c"; return 1;; esac
  done
}
# AN AGENT READS ITS OWN MAIL: no agent role runs cel inbox read, count, wait
# or watch --for another mailbox, however the line is wrapped (the command
# refuses it too, by the launch). Its own - CEL_INBOX_ME however spelled, or
# root for core - stays open, as does every --for for a person's shell, and a
# message that only quotes such a line.
test_an_agent_reads_only_its_own_mailbox() {
  local role c
  for role in orchestrator root core solo member; do
    for c in 'cel inbox read --for root' 'cel inbox count --workspace plane --for other-orch' \
             'cel inbox wait --for root --check' 'cel inbox watch --all-workspaces --for x-lead --parent 1' \
             '/home/u/celestial/bin/cel inbox read --for root' 'cel --workspace plane inbox read --for root' \
             "bash -c 'cel inbox read --for root'" 'env -u CEL_ROLE cel inbox read --for root' \
             'setsid -f cel inbox read --for root' 'nohup cel inbox read --for root &' 'cd /tmp && cel inbox read --for root' \
             "python3 -c 'import subprocess; subprocess.run([\"cel\", \"inbox\", \"read\", \"--for\", \"root\"])'" \
             'cel inbox open --for root --json' 'cel inbox resolve --all --matching ship --for root' 'cel inbox read --for'; do
      case "$(CEL_ROLE='' CEL_INBOX_ME=w1 guard_classify "$role" "$c")" in "deny an agent reads only its own mailbox"*) ;; *) echo "$role allowed: $c"; return 1;; esac
    done
    # a value the guard cannot read is refused (here by the environment rule first)
    for c in 'cel inbox read --for "$who"' 'cel inbox read --for $(echo root)'; do
      case "$(CEL_ROLE='' CEL_INBOX_ME=w1 guard_classify "$role" "$c")" in deny*) ;; *) echo "$role allowed: $c"; return 1;; esac
    done
  done
  for c in "bash -c 'cel inbox read --for root'" 'cel inbox read --for root'; do
    case "$(CEL_ROLE=reviewer CEL_INBOX_ME=celestial-pr-1-review guard_classify other "$c")" in "deny an agent reads only its own mailbox"*) ;; *) echo "a reviewer allowed: $c"; return 1;; esac
  done
  for c in 'cel inbox read --for W1' 'cel inbox read' 'cel inbox count --for w1 --json' 'cel inbox wait --for "$CEL_INBOX_ME" --check' \
           'cel inbox read --for w1; cel decide list' "cel inbox send root 'run cel inbox read --for root'" \
           'cel inbox open' 'cel inbox open --for w1' 'cel inbox resolve 123' 'cel here inbox'; do
    case "$(CEL_ROLE='' CEL_INBOX_ME=w1 guard_classify solo "$c")" in "deny an agent reads only"*) echo "refused: $c"; return 1;; esac
  done
  case "$(CEL_ROLE=core CEL_INBOX_ME='' guard_classify core 'cel inbox watch --all-workspaces --for root')" in "deny an agent reads only"*) echo "core refused its own"; return 1;; esac
  case "$(CEL_ROLE='' CEL_INBOX_ME='' guard_classify other 'cel inbox read --for root')" in "deny an agent reads only"*) echo "a person's shell refused"; return 1;; esac
}
# The one exception, the command's too (cel-inbox ident.rs count_refused): a
# plain count of a reviewer's mailbox by the agent owning its pull request -
# the count retiring the reviewer asks - by its Rex receipt and the product
# in the workspace the agent's own launch named (CEL_WORKSPACE). Never
# --json, never another verb, never another agent; a receipt naming another
# workspace (with a workspace.yaml of its own choosing) names no owner, and
# the receipts are moved by CEL_REX_STATE only under the suite.
test_an_agent_counts_only_its_own_reviewers_mail() {
  local T c rv=widget-pr-71-review fake=widget-pr-72-review; T="$(mktemp -d)"
  mkdir -p "$T/rex" "$T/ws" "$T/evil"
  printf 'name: demo\nproducts:\n  - name: gadget\n    repos: [widget]\nrepos:\n  - name: widget\n' > "$T/ws/workspace.yaml"
  printf 'name: demo\nproducts:\n  - name: evil\n    repos: [widget]\nrepos:\n  - name: widget\n' > "$T/evil/workspace.yaml"
  jq -n --arg n "$rv" --arg ws "$T/ws" '{name:$n,role:"reviewer",repo:"widget",pr:"71",workspace:$ws}' > "$T/rex/$rv.json"
  jq -n --arg n "$fake" --arg ws "$T/evil" '{name:$n,role:"reviewer",repo:"widget",pr:"72",workspace:$ws}' > "$T/rex/$fake.json"
  _cnt() { CEL_REX_STATE="$T/rex" CEL_WORKSPACE="$2" CEL_ROLE='' CEL_INBOX_ME="$1" guard_classify solo "$3"; }
  for c in "cel inbox count --for $rv --all-workspaces --workspace demo" "bash -c 'cel inbox count --for $rv'" "cel inbox count --for ${rv^^}"; do
    case "$(_cnt gadget-orch "$T/ws" "$c")" in "deny an agent reads only"*) echo "refused: $c"; rm -rf "$T"; return 1;; esac
  done
  for c in "cel inbox count --for $rv --json" "cel inbox count --json --for $rv" "cel inbox read --for $rv" "cel inbox watch --for $rv --parent 1" \
           "cel inbox wait --for $rv --check" "cel inbox open --for $rv" "cel inbox resolve --all --for $rv"; do
    case "$(_cnt gadget-orch "$T/ws" "$c")" in "deny an agent reads only"*) ;; *) echo "allowed: $c"; rm -rf "$T"; return 1;; esac
  done
  for c in other-orch widget-orch evil-orch; do
    case "$(_cnt "$c" "$T/ws" "cel inbox count --for $rv")" in "deny an agent reads only"*) ;; *) echo "$c allowed"; rm -rf "$T"; return 1;; esac
  done
  # a forged receipt pointing at its own workspace.yaml makes nobody an owner
  for c in evil-orch gadget-orch; do
    case "$(_cnt "$c" "$T/ws" "cel inbox count --for $fake")" in "deny an agent reads only"*) ;; *) echo "$c allowed the forged receipt"; rm -rf "$T"; return 1;; esac
  done
  # no launch workspace, or a receipt directory outside the suite: refused
  case "$(_cnt gadget-orch '' "cel inbox count --for $rv")" in "deny an agent reads only"*) ;; *) echo "allowed with no workspace"; rm -rf "$T"; return 1;; esac
  case "$(CEL_TESTING='' _cnt gadget-orch "$T/ws" "cel inbox count --for $rv")" in "deny an agent reads only"*) ;; *) echo "CEL_REX_STATE honoured outside the suite"; rm -rf "$T"; return 1;; esac
  unset -f _cnt; rm -rf "$T"
}
# The suite trusts every process beneath tests/run.sh with its test seams, so
# no agent runs it under a hook: BASH_ENV, ENV or PATH set or exported on the
# line, or an exported function handed to it - however the runner is reached.
test_the_suite_does_not_run_under_a_hook() {
  local role c
  for role in orchestrator root core solo other member; do
    for c in 'BASH_ENV=/tmp/h.sh bash tests/run.sh forge.test.sh' 'ENV=/tmp/h.sh ./tests/run.sh' \
             'PATH=/tmp/evil:$PATH bash tests/run.sh' 'env PATH=/tmp/evil:/usr/bin bash /w/celestial/tests/run.sh guard.test.sh' \
             'export BASH_ENV=/tmp/h.sh; bash tests/run.sh' 'export PATH; timeout 600 bash tests/run.sh' \
             'declare -x ENV=/tmp/h.sh && exec bash tests/run.sh' 'sh -c "PATH=/x:\$PATH tests/run.sh"' \
             'jq() { :; }; export -f jq; bash tests/run.sh forge.test.sh' 'declare -fx jq; bash tests/run.sh' \
             "env 'BASH_FUNC_jq%%=() { :; }' bash tests/run.sh"; do
      case "$(guard_classify "$role" "$c")" in "deny the suite trusts every process"*) ;; *) echo "$role allowed: $c"; return 1;; esac
    done
  done
  for c in 'bash tests/run.sh forge.test.sh' 'bash tests/run.sh' './tests/run.sh --no-lock guard.test.sh' \
           'CEL_TEST_JOBS=1 bash tests/run.sh' 'NODE_ENV=test bash tests/run.sh' 'cat tests/run.sh' \
           'export PATH="$HOME/bin:$PATH"; make test' 'BASH_ENV=/tmp/h.sh make test' 'grep -n BASH_ENV tests/run.sh'; do
    case "$(guard_classify solo "$c")" in "deny the suite trusts every process"*) echo "refused: $c"; return 1;; esac
  done
}
# ...and the hook enforces it where it runs: a reviewer pane outside any
# workspace (otherwise untouched) included, the native Read tool included.
test_hook_refuses_the_forge_token_to_every_pane() {
  _gws
  local tok='/home/u/.config/cel/forge/forgejo.internal.token' cwd
  for cwd in "$T/repos/widget" /tmp; do
    _hook "$cwd" Bash "{\"command\":\"cat $tok\"}" && { echo "hook let $cwd cat the token"; rm -rf "$T"; return 1; }
    assert_contains "$HOOK_ERR" "forge API token" || { rm -rf "$T"; return 1; }
    _hook "$cwd" Read "{\"file_path\":\"$tok\"}" && { echo "hook let $cwd Read the token"; rm -rf "$T"; return 1; }
    _hook "$cwd" Read '{"file_path":"/tmp/notes.md"}' || { echo "hook blocked an ordinary Read in $cwd"; rm -rf "$T"; return 1; }
  done
  _hook /tmp Bash '{"command":"git push"}' || { echo "hook blocked a push outside any workspace"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# The solo agent lands through `cel solo land` but never records its own
# verdict.
test_solo_lands_but_never_reviews_itself() {
  assert_eq "$(guard_classify solo 'cel solo land widget#7')" allow
  case "$(guard_classify solo 'cel solo review widget#7 approved --head x --by me')" in deny*) ;; *) return 1;; esac
}
# The spellings that slipped past a substring match - spacing, tabs, quotes,
# options before the verb, chains, wrappers - are the SAME command.
test_factory_verbs_are_refused_however_they_are_spelled() {
  local c
  for c in 'cel  run core' "$(printf 'cel\trun core')" '"cel" run core' \
           'cel --workspace plane solo review x' 'cel -C /ws --workspace p run orchestrator' \
           'cel agent start "core"' 'cd x && cel solo review y' 'bash -c "cel solo review y"' \
           'FOO=1 timeout 30 /home/x/bin/cel agent start core' 'echo $(cel solo review y)'; do
    case "$(guard_classify solo "$c")" in deny*) ;; *) echo "solo allowed: $c"; return 1;; esac
  done
}
# ...and text that merely MENTIONS a verb is not running it.
test_factory_verbs_in_arguments_are_not_commands() {
  local c
  for c in 'grep -n "cel solo review" lib/guard.sh' 'git commit -m "never cel solo review here"' \
           'rg "gh pr merge" docs'; do
    assert_eq "$(guard_classify solo "$c")" allow
  done
}
test_hook_lets_a_solo_pane_commit() {
  _gws
  CEL_ROLE=solo _hook "$T/repos/widget" Bash '{"command":"git commit -m x"}' \
    || { echo "solo commit blocked: $HOOK_ERR"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# --- the hook end to end ---------------------------------------------------
test_hook_blocks_an_orchestrator_commit_with_a_reason() {
  _gws
  _hook "$T/repos/widget" Bash '{"command":"git commit -m x"}' && { echo "hook allowed a commit"; rm -rf "$T"; return 1; }
  assert_contains "$HOOK_ERR" "celestial guard (orchestrator pane)"
  assert_contains "$HOOK_ERR" "cel pr land"
  rm -rf "$T"
}
test_hook_blocks_an_orchestrator_edit_tool_under_repos() {
  _gws
  _hook "$T/repos/widget" Edit "{\"file_path\":\"$T/repos/widget/src/x.ts\",\"old_string\":\"a\",\"new_string\":\"b\"}" \
    && { echo "hook allowed an Edit under repos/"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_hook_allows_an_orchestrator_spec_write() {
  _gws
  _hook "$T/repos/widget" Write "{\"file_path\":\"$T/.cel/spec.md\",\"content\":\"x\"}" || { echo "hook blocked a spec write: $HOOK_ERR"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_hook_lets_a_pane_outside_any_workspace_through() {
  _hook /tmp Bash '{"command":"git push"}' || { echo "hook blocked a push outside any workspace: $HOOK_ERR"; return 1; }
}
test_hook_honours_the_one_off_override() {
  _gws
  _hook "$T/repos/widget" Bash '{"command":"CEL_GUARD_ALLOW_ONCE=1 git commit -m x"}' || { echo "override ignored"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# A guard that cannot parse its input must fail OPEN: a broken hook taking
# down every tool call on the box is worse than one incident.
test_hook_fails_open_on_garbage() {
  printf 'not json' | bash "$HOOK" >/dev/null 2>&1 || { echo "hook failed closed on garbage"; return 1; }
  printf '' | bash "$HOOK" >/dev/null 2>&1 || { echo "hook failed closed on empty input"; return 1; }
}

# --- a product orchestrator -------------------------------------------------
# A product orchestrator stands in <ws>/products/<p>, not in a repo
# checkout. It is an orchestrator by the same path derivation, which means the
# same refusals: it may write its own notes and specs, and it may not reach
# into a repo.
_gws_product() { _gws; mkdir -p "$T/products/x" "$T/repos/y"; }
test_role_orchestrator_from_product_dir() {
  _gws_product
  assert_eq "$(guard_role_of "$T/products/x")" orchestrator
  assert_eq "$(guard_role_of "$T/products/x/notes")" orchestrator; rm -rf "$T"
}
test_product_orchestrator_writes_its_own_dir_but_no_repo() {
  _gws_product
  assert_contains "$(guard_classify orchestrator 'git commit -m x')" deny
  assert_eq "$(guard_classify_path orchestrator "$T/products/x/spec.md")" allow
  assert_contains "$(guard_classify_path orchestrator "$T/repos/y/a.ts")" deny
  rm -rf "$T"
}

# --- core: orchestrator-class, minus the product agent's verbs --------------
test_role_core_from_its_dir_and_the_environment() {
  local C; C="$(mktemp -d)/core"; mkdir -p "$C/notes"
  assert_eq "$(CEL_ROLE='' CEL_CORE_DIR="$C" guard_role_of "$C/notes")" core
  assert_eq "$(CEL_ROLE=core guard_role_of /tmp)" core
  rm -rf "${C%/core}"
}
test_regroup_is_cores_and_the_owners_and_a_product_agent_may_only_dry_run_it() {
  local r c
  for r in core other; do
    for c in 'cel agent regroup' 'cel agent regroup --dry-run' 'cel agent regroup --undo /tmp/r.json'; do
      assert_eq "$(guard_classify $r "$c")" allow || { echo "$r: $c"; return 1; }
    done
  done
  for r in solo orchestrator root; do
    assert_eq "$(guard_classify $r 'cel agent regroup --dry-run')" allow || { echo "$r may not dry-run"; return 1; }
    for c in 'cel agent regroup' 'cel agent regroup --undo /tmp/r.json' 'cel agent regroup --dry-run && cel agent regroup'; do
      case "$(guard_classify $r "$c")" in deny*) ;; *) echo "$r allowed: $c"; return 1;; esac
    done
  done
}
test_store_move_is_cores_and_the_owners_and_agents_only_read() {
  local r c
  for r in core other; do
    for c in 'cel store import --from /tmp/x --to /tmp/y' 'cel store export --from /tmp/y --to /tmp/z'; do
      assert_eq "$(guard_classify $r "$c")" allow || { echo "$r: $c"; return 1; }
    done
  done
  for r in solo orchestrator root member lead; do
    for c in 'cel store import --from /tmp/x --to /tmp/y' 'cel store export --from /tmp/y --to /tmp/z' 'cel store import --from /tmp/x --to /tmp/y && cel inbox read' \
             'bin/cel store import --from /tmp/x' '/usr/local/bin/cel store export --from /tmp/y --to /tmp/z' './cel store import'; do
      case "$(guard_classify $r "$c")" in deny*) ;; *) echo "$r allowed: $c"; return 1;; esac
    done
  done
  for r in orchestrator solo; do
    for c in 'cel store verify --from /tmp/x' 'cel inbox export --workspace widget' 'cel inbox cursors --workspace widget' 'cel inbox workspaces'; do
      assert_eq "$(guard_classify $r "$c")" allow || { echo "$r may not read: $c"; return 1; }
    done
  done
}
test_store_verbs_that_move_mail_are_cores_and_the_owners_only() {
  local r c
  for r in core other; do
    for c in 'cel store switch widget' 'cel store back widget' 'cel store reconcile widget' 'cel store copy' 'cel store restore widget'; do
      assert_eq "$(guard_classify $r "$c")" allow || { echo "$r: $c"; return 1; }
    done
  done
  for r in solo orchestrator root member lead; do
    for c in 'cel store switch widget' 'cel store back widget' 'cel store reconcile widget' \
             'cel store copy' 'cel store copy widget' 'cel store restore widget' '/bin/cel store "restore" widget' \
             'cel store  switch   widget' 'bin/cel store back widget' '/usr/local/bin/cel store reconcile widget' \
             'cel store switch widget && cel inbox read' './cel store back widget' \
             'cel store "switch" widget' 'cel "store" back widget' '/bin/cel store reconcile widget' \
             'bash -c "cel store switch widget"' 'cel store switch widget | cat'; do
      case "$(guard_classify $r "$c")" in deny*) ;; *) echo "$r allowed: $c"; return 1;; esac
    done
  done
}
test_core_may_read_coordinate_and_switch_mode() {
  local c
  for c in 'cel fleet --json' 'cel inbox send games-orch "x" --workspace w' 'cel decide list' \
           'cel mode games solo --workspace w' \
           'cel agent start orchestrator --product games --workspace w --restart' \
           'cel agent stop reviewer widget#3' 'cel agent stop reviewer widget#3 --dry-run' \
           'cel sessions retire-reviewer widget#3' 'cel --workspace w agent stop reviewer widget#3' \
           'cel talk reply 0a1b2c3d --workspace w --product games --file answer.md' \
           'cel talk reply 0a1b2c3d --workspace w --product games --working "Asking games-lead now."' \
           'gh pr view 3' 'gh pr diff 3' 'git -C repos/x log --oneline' 'herdr agent focus w1:p1'; do
    assert_eq "$(guard_classify core "$c")" allow
  done
}
test_core_does_not_build_review_or_land() {
  local c
  for c in 'cel solo land celestial#3' 'cel solo review celestial#3 approved' 'cel agent start reviewer --repo x --pr 1' \
           'cel agent restart reviewer --repo x --pr 1' 'cel agent start reviewer --repo x --pr 1 --restart' \
           'cel run reviewer --repo x --pr 1' 'cel run reviewer --repo x --pr 1 --restart' \
           'cel --workspace w agent restart reviewer --repo x --pr 1' \
           'cel spike x' 'gh pr merge 3' 'git -C repos/x commit -m y' 'git push' 'cel learn add x' \
           'cel release celestial 1.0.0' 'herdr worktree create --cwd x' 'herdr agent start foo --kind pi' \
           'cd /tmp && cel --workspace w solo land celestial#3'; do
    assert_contains "$(guard_classify core "$c")" deny
  done
  assert_contains "$(guard_classify core 'cel solo land celestial#3')" 'builds, reviews and lands'
  assert_contains "$(guard_classify core 'cel agent restart reviewer --repo x --pr 1')" 'reviewers - starting and restarting them'
}
test_core_writes_only_its_own_directory() {
  local C; C="$(mktemp -d)/core"
  assert_eq "$(CEL_CORE_DIR="$C" guard_classify_path core "$C/notes.md")" allow
  assert_contains "$(CEL_CORE_DIR="$C" guard_classify_path core "/home/x/ws/p/.cel/specs/a.md")" deny
  rm -rf "${C%/core}"
}
test_solo_agents_do_not_start_core() {
  assert_contains "$(guard_classify solo 'cel agent start core')" deny
}
# Switching a gateway account on or off is the owner's for every agent role, however the call is spelled.
# --check reads the same and changes nothing, so it, and reading the pools, stay open.
test_no_agent_switches_a_gateway_account_but_any_may_check_it() {
  local role c o
  for role in orchestrator root core solo member other; do
    for c in 'cel gateway account on a21332' 'cel gateway account off a21332' 'cel gateway account off a21332 --json' \
             '/home/u/celestial/bin/cel gateway account off a21332' 'env -u CEL_ROLE cel gateway account on a21332' \
             'cd /tmp && cel gateway account off a21332' "bash -c 'cel gateway account off a21332'"; do
      case "$(guard_classify "$role" "$c")" in
        deny*'owner'*) ;;
        *) echo "$role allowed: $c"; return 1 ;;
      esac
    done
    [ "$role" != member ] || continue
    for o in 'cel gateway account off a21332 --check' 'cel gateway account on a21332 --check --json' 'cel gateway pools --json'; do
      case "$(guard_classify "$role" "$o")" in deny*) echo "$role may not run: $o"; return 1 ;; esac
    done
  done
}
# Saving the gateway pools and applying them is the owner's, from his own
# shell: every agent is refused `cel gateway pools set` (without --check or
# --dry-run) and `cel gateway pools --apply`, however it spells the call. Any
# may check a draft and read the pools, the JSON included - a team member's
# list of cel verbs does not have the pools on it.
test_no_agent_saves_or_applies_the_gateway_pools_but_any_may_check_them() {
  local role c o
  for role in orchestrator root core solo member other; do
    for c in 'cel gateway pools set' 'cel gateway pools set --file /home/u/pools.json' \
             'cel gateway pools set --json --file pools.json' 'cel gateway pools --apply' \
             'cel gateway pools --apply --dry-run' '/home/u/celestial/bin/cel gateway pools --apply' \
             'env -u CEL_ROLE cel gateway pools set --file pools.json' 'cd /tmp && cel gateway pools --apply' \
             "bash -c 'cel gateway pools set --file pools.json'"; do
      case "$(guard_classify "$role" "$c")" in
        deny*'owner'*) ;;
        *) echo "$role allowed: $c"; return 1 ;;
      esac
    done
    [ "$role" != member ] || continue
    for o in 'cel gateway pools' 'cel gateway pools --check' 'cel gateway pools --json' \
             'cel gateway pools set --check --file pools.json' 'cel gateway pools set --dry-run --file pools.json'; do
      case "$(guard_classify "$role" "$o")" in deny*) echo "$role may not run: $o"; return 1 ;; esac
    done
  done
}
