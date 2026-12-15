# shellcheck shell=bash
# The guard (lib/guard.sh), part 4: forge review verdicts, the omp adapter, a
# newline as a command separator, owner questions, and a forced Rex upgrade.
# The guard's cases are split by subject over tests/guard-*.test.sh, so no one
# file sets a CI shard's floor; what they share is tests/lib/guard-fixture.sh.
source "$CEL_ROOT/tests/lib/guard-fixture.sh"

# --- a forge review verdict is a person's -----------------------------------
# No agent posts an approval or a request for changes to a forge, in any role
# and in any spelling the guard parses (gh pr review, gh api at a PR's
# reviews, curl at a forge API, tea): an agent's verdict is recorded with
# `cel solo review`. A comment stays wherever it was allowed.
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
             $'true\ncel decide answer 1 1' 'cel decide defer 1791100000000000001 --until 2h' \
             'cel decide defer 1 2 --until landed:widget#7' 'cel decide return 1791100000000000001'; do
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
  # core relays the owner's defer as it relays his answer, on a plain line only
  assert_eq "$(guard_classify core 'cel decide defer 1 --until 2h')" allow || { rm -rf "$T"; return 1; }
  case "$(guard_classify core 'nohup cel decide defer 1 --until 2h &')" in deny*) ;; *) echo "core deferred wrapped"; rm -rf "$T"; return 1;; esac
  assert_eq "$(guard_classify core 'cel decide return 1')" allow || { rm -rf "$T"; return 1; }
  # the steward's pass is not a person's return
  case "$(guard_classify solo 'cel decide return-due')" in "deny an agent does not answer"*) echo "return-due read as a return"; rm -rf "$T"; return 1;; esac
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

# THE BRIDGE'S TEST FILE IS NOT ITS STATE. tests/decide-bridge.test.sh keeps
# its own bridge folder under a temporary XDG_DATA_HOME, so a reviewer and
# every other agent runs it (bash, tests/run.sh) and reads it (a viewer) even
# on a line that names the data folder. Only that allow-list: a loop over the
# bridge's name (the #440 review's `for t in decide decide-bridge guard; do
# ... bash tests/$t.test.sh; done`), its output run, a lone &, an indirect
# expansion, cd or ln stay refused, and the host's folder to every agent.
test_agents_run_the_bridge_test_but_not_the_host_bridge_state() {
  local b=decide-bridge d=/home/u/.local/state/cel/reviews/celestial-pr-440 s='~/.local/share/cel' role c v
  local -a runs=(
    "bash tests/$b.test.sh" "bash $d/tests/$b.test.sh" "XDG_DATA_HOME=/tmp/x bash tests/$b.test.sh"
    "grep -n XDG_DATA_HOME tests/$b.test.sh" "bash tests/run.sh $b.test.sh 2>&1 | grep -n XDG_DATA_HOME"
    "bash tests/run.sh --no-lock tests/$b.test.sh 2>&1 | tail -20" "sed -n 1,40p tests/$b.test.sh | grep XDG_DATA_HOME"
    "git diff origin/main...HEAD -- tests/$b.test.sh | head -80")
  local -a state=(
    "cat $s/$b/token" "cd $s && cat $b/token" "cat \"\$XDG_DATA_HOME/cel/$b\"/url" "cat $s/$b.test.sh/../$b/token"
    "cd $d && for t in decide $b guard; do echo \"== \$t\"; bash tests/\$t.test.sh 2>&1 | tail -6; done"
    "for t in $b; do bash tests/\$t.test.sh; cat ~/x/\$t/token; done"
    # its output run
    "for t in $b; do echo cat $s/\$t/token; done | sh" "for t in $b; do echo $s/\$t/token; done | xargs cat"
    "for t in $b; do echo cat $s/\$t/token; done > /tmp/s; sh /tmp/s" "for t in $b; do echo cat \$t/token; done | (cd $s; sh)"
    "grep XDG_DATA_HOME tests/$b.test.sh | sh"
    # a lone &, an indirect or positional expansion
    "for t in $b; do echo \$t&cat $s/\$t/token; done" "bash tests/$b.test.sh & cat \"\$XDG_DATA_HOME/cel/de\"cide-bridge/token"
    "for t in $b; do n=t; cat $s/\${!n}/token; done" "cat tests/$b.test.sh; f=\$_; cat \$XDG_DATA_HOME/cel/\${f:6:13}/token"
    "t=tests/$b.test.sh; cat \$XDG_DATA_HOME/cel/\${t:6:13}/token"
    # a link named for the test file
    "ln -s \"\$XDG_DATA_HOME/cel/de\"\"cide-bridge\" tests/$b.test.sh; cd tests/$b.test.sh; cat token"
    "cd tests/$b.test.sh && cat token" "cat tests/$b.test.sh/token")
  for role in reviewer core solo orchestrator; do
    for c in "${runs[@]}"; do
      if [ "$role" = reviewer ]; then v="$(CEL_ROLE=reviewer _GUARD_CWD="$d" guard_classify other "$c")"
      else v="$(guard_classify "$role" "$c")"; fi
      assert_eq "$v" allow || { echo "$role refused: $c"; return 1; }
    done
    for c in "${state[@]}"; do
      if [ "$role" = reviewer ]; then v="$(CEL_ROLE=reviewer _GUARD_CWD="$d" guard_classify other "$c")"
      else v="$(guard_classify "$role" "$c")"; fi
      case "$v" in "deny the decide bridge's token"*) ;; *) echo "$role allowed: $c ($v)"; return 1;; esac
    done
  done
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
