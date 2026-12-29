# shellcheck shell=bash
# The guard (lib/guard.sh), part 3: the backlog's verbs, a product's lead, the
# records only their own writers write, and team launches.
# The guard's cases are split by subject over tests/guard-*.test.sh, so no one
# file sets a CI shard's floor; what they share is tests/lib/guard-fixture.sh.
source "$CEL_ROOT/tests/lib/guard-fixture.sh"

# WHO MAY RUN A BACKLOG WRITE, BY VERB (_guard_backlog_verb): cel backlog
# takes a process with no agent role for a person, so an agent that sheds
# its role and ancestry is refused here by verb, whatever wraps the call.
# Every role, verb and wrapper is ~580 classifications, over 100 s in CI:
# one test per role, as the reviewer's cases are, so each stays well inside
# the per-test limit on a loaded box.
_backlog_refused_as() { # <role>
  local r="$1" v w
  local -a wraps=('' 'env -u CEL_ROLE setsid -f ' 'env -i ' 'setsid ' 'nohup ' 'command ' '/home/u/celestial/bin/')
  for v in 'add --title x' 'edit b1 --title x' 'rank b1 1' 'assign b1 --to x-orch' 'drop b1 --why x' 'ready b1' \
           'accept b1 --pr web#1 --head x' 'reject b1 --pr web#1 --head x --note n' 'archive --older-than 0d' 'restore b1'; do
    for w in "${wraps[@]}"; do
      _deny "$(guard_classify "$r" "${w}cel backlog $v")" "$r: ${w}cel backlog $v" || return 1
    done
    _deny "$(guard_classify "$r" "bash -c 'cel backlog $v'")" "$r: bash -c cel backlog $v" || return 1
    _deny "$(guard_classify "$r" "cd /tmp && cel --workspace alpha backlog $v")" "$r: cel --workspace backlog $v" || return 1
  done
  # the builder's verbs are refused to every role but the product agent's
  case "$r" in solo|orchestrator) return 0 ;; esac
  for v in 'take b1' 'link b1 --pr web#1' 'built b1' 'release b1 --why x'; do
    for w in "${wraps[@]}"; do
      _deny "$(guard_classify "$r" "${w}cel backlog $v")" "$r: ${w}cel backlog $v" || return 1
    done
  done
}
test_backlog_verbs_are_refused_by_role_whatever_wraps_them_as_solo() { _backlog_refused_as solo; }
test_backlog_verbs_are_refused_by_role_whatever_wraps_them_as_orchestrator() { _backlog_refused_as orchestrator; }
test_backlog_verbs_are_refused_by_role_whatever_wraps_them_as_root() { _backlog_refused_as root; }
test_backlog_verbs_are_refused_by_role_whatever_wraps_them_as_core() { _backlog_refused_as core; }
test_backlog_verbs_are_refused_by_role_whatever_wraps_them_as_other() { _backlog_refused_as other; }
test_backlog_verbs_are_refused_by_role_whatever_wraps_them_as_member() { _backlog_refused_as member; }
test_backlog_verbs_are_refused_by_role_whatever_wraps_them() {
  local r v
  # The builder's verbs are the product agent's and its lanes' (CEL_ROLE solo).
  for r in solo orchestrator; do
    for v in 'take b1' 'link b1 --pr web#1' 'built b1' 'release b1 --why x'; do
      assert_eq "$(guard_classify "$r" "cel backlog $v")" allow
    done
  done
  # A lead agent holds the seat's verbs, and not the builder's.
  for v in 'add --title x' 'ready b1' 'accept b1 --pr web#1 --head x' 'archive --older-than 7d' 'restore b1'; do
    assert_eq "$(CEL_ROLE=lead CEL_WORKSPACE=/w CEL_PRODUCT=widget guard_classify other "cel backlog $v")" allow
  done
  _deny "$(CEL_ROLE=lead CEL_WORKSPACE=/w CEL_PRODUCT=widget guard_classify other 'cel backlog take b1')" "lead: take" || return 1
  # Reads are everyone's.
  for r in solo orchestrator root core other; do
    for v in 'list --all --json' 'list --done --json' 'list --archived --json' 'show b1' 'search magic' 'next' 'sync' 'help'; do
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
           'cel talk reply 0a1b2c3d --working "Adding it now."' 'cel talk reply 0a1b2c3d --text "Added b12 at rank 2."' \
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
# THE HOLD ON UPDATES (b293): the lead of the product that owns the plane may place one, change it, see it and lift it, so its guard
# lets those two verbs through and no other form of cel update, a mere look included. A reason is free text: words in it that name
# another form change nothing.
test_lead_holds_and_lifts_updates_and_runs_no_other_form_of_update() {
  _team_ws
  mkdir -p "$T/.cel/products/widget/lead"
  local c
  for c in 'cel update hold' 'cel update hold --why "a quiet day for the evidence" --until 14:50' 'cel update hold --until +2h' \
           'cel update hold --why "nobody runs cel update --despite today" --until +2h' "cel update hold --why 'one more hour'" \
           'cel update lift' 'cel update lift --why "the evidence is in"'; do
    assert_eq "$(_lead guard_classify lead "$c")" allow || { echo "refused: $c"; rm -rf "$T"; return 1; }
  done
  for c in 'cel update' 'cel update --check' 'cel update --check --agents' 'cel update --rollback' 'cel update --despite 0a1b2c3d' \
           'cel update --skip-agents' 'cel update --restart-orchestrators' 'cel update --channel main' 'cel update --reconcile' \
           'cel update --components' 'cel update --check hold' 'cel update --despite hold' 'cel update holding' \
           'cel update hold; cel update' 'cel update lift && cel update' 'cel update hold | cel update --check' \
           "bash -c 'cel update'" 'env -u CEL_ROLE cel update --rollback' 'cel setup'; do
    _deny "$(_lead guard_classify lead "$c")" "lead: $c" || { rm -rf "$T"; return 1; }
  done
  # the refusal names the two that are its own
  assert_contains "$(_lead guard_classify lead 'cel update')" 'update hold|lift' || { rm -rf "$T"; return 1; }
  # the same two for the hold on the gateway pools' apply (b318), and nothing else of the gateway
  for c in 'cel gateway pools hold' 'cel gateway pools hold --why "set aside: cel gateway pools --apply cuts pi off"' 'cel gateway pools lift' \
           'cel gateway pools look' 'cel gateway pools look --json'; do
    assert_eq "$(_lead guard_classify lead "$c")" allow || { echo "refused: $c"; rm -rf "$T"; return 1; }
  done
  for c in 'cel gateway pools --apply' 'cel gateway pools --apply --despite-hold 0a1b2c3d' 'cel gateway pools --undo' 'cel gateway pools set --file x' \
           'cel gateway pools lift; cel gateway pools --apply' 'cel gateway pools holding' 'cel gateway refresh' \
           'cel gateway pools --apply --dry-run' 'cel gateway pools look; cel gateway pools --apply' 'cel gateway pools look --apply'; do
    _deny "$(_lead guard_classify lead "$c")" "lead: $c" || { rm -rf "$T"; return 1; }
  done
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
    _deny "$(_GUARD_CWD="$B" guard_classify "$r" 'rm -f backlog.arch*')" "$r: rm -f backlog.arch* in the product folder" || { rm -rf "$T"; return 1; }
    _deny "$(_GUARD_CWD="$T" guard_classify "$r" 'cd .cel/products/widget && truncate -s0 backlog.yaml')" "$r: cd, then truncate" || { rm -rf "$T"; return 1; }
    _deny "$(guard_classify_path "$r" "$B/backlog.yaml")" "$r edits the store" || { rm -rf "$T"; return 1; }
    _deny "$(guard_classify_path "$r" "$B/backlog.archive.yaml")" "$r edits the archive" || { rm -rf "$T"; return 1; }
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
# SAVING A PIPELINE IS THE OWNER'S (docs/pipelines.md "Saving"): no agent
# runs cel pipeline save, however it is wrapped, nor sends a request to the
# dashboard's save door; checking a draft and reading the code stay open,
# and a person's own shell is untouched.
test_pipeline_save_is_the_owners_alone() {
  _team_ws
  local c r v="CEL""_ROLE"
  for r in solo orchestrator root core; do
    for c in 'cel pipeline save widget --file /tmp/x' "env -u $v cel pipeline save widget < /tmp/x" \
             "bash -c 'cel pipeline save widget --file /tmp/x'" '/home/x/bin/cel pipeline save widget --file /tmp/x --json' \
             'cat /tmp/x | cel pipeline save widget' \
             "curl -s -X POST -H 'x-cel-csrf: t' -H 'content-type: application/json' -d @/tmp/d http://127.0.0.1:7770/api/v2/pipeline/save" \
             "python3 -c 'import urllib.request as u; u.urlopen(\"http://127.0.0.1:7770/api/v2/pipeline/save\", b\"{}\")'"; do
      case "$(guard_classify "$r" "$c")" in "deny saving a product's pipeline is the owner's"*) ;;
        *) echo "$r allowed: $c"; rm -rf "$T"; return 1;; esac
    done
    assert_eq "$(guard_classify "$r" 'cel pipeline save widget --file /tmp/x --check')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel pipeline save widget --check --json < /tmp/x')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'grep -n api/v2/pipeline/save tools/dash/v2.mjs')" allow || { rm -rf "$T"; return 1; }
  done
  assert_eq "$(guard_classify other 'cel pipeline save widget --file /tmp/x')" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# STARTING A RUN FROM AN ASK IS THE OWNER'S (docs/pipelines.md "Starting a
# run from an ask"): no agent runs cel pipeline run start, however it is
# wrapped or wherever its flags go, nor sends a request to the dashboard's
# start door; reading runs stays open, and a person's own shell is untouched.
test_pipeline_run_start_is_the_owners_alone() {
  _team_ws
  local c r v="CEL""_ROLE"
  for r in solo orchestrator root core; do
    for c in "cel pipeline run start widget --request 'Add a widget'" "env -u $v cel pipeline run start widget --request x" \
             "bash -c 'cel pipeline run start widget --request x'" '/home/x/bin/cel pipeline run start widget --request x --json' \
             "cel pipeline run --json start widget --request x" "cel pipeline run --request 'show it' start widget" \
             "cel -C /tmp/ws pipeline run --latest 3 start widget" \
             "curl -s -X POST -H 'x-cel-csrf: t' -H 'content-type: application/json' -d @/tmp/d http://127.0.0.1:7770/api/v2/pipeline/start" \
             "python3 -c 'import urllib.request as u; u.urlopen(\"http://127.0.0.1:7770/api/v2/pipeline/start\", b\"{}\")'"; do
      case "$(guard_classify "$r" "$c")" in "deny starting a run from an ask is the owner's"*) ;;
        *) echo "$r allowed: $c"; rm -rf "$T"; return 1;; esac
    done
    assert_eq "$(guard_classify "$r" 'cel pipeline run show widget 261207-100000-a1b2 --json')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel pipeline run list widget --latest 5')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel pipeline run show start 261207-100000-a1b2')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'grep -n api/v2/pipeline/start tools/dash/v2.mjs')" allow || { rm -rf "$T"; return 1; }
  done
  assert_eq "$(guard_classify other 'cel pipeline run start widget --request x')" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# ACKNOWLEDGING A HALTED RUN'S RECORD IS THE OWNER'S (docs/pipelines.md "Halted
# runs"): the command refuses an agent itself, and this is the tripwire in front of it.
test_pipeline_run_acknowledge_is_the_owners_alone() {
  _team_ws
  local c r v="CEL""_ROLE"
  for r in solo orchestrator root core; do
    for c in "cel pipeline run acknowledge widget 261207-100000-a1b2 --from 5" "env -u $v cel pipeline run acknowledge widget x --from 5" \
             "bash -c 'cel pipeline run acknowledge widget x --from 5'" '/home/x/bin/cel pipeline run acknowledge widget x --from 5 --json' \
             "cel pipeline run --json acknowledge widget x --from 5" "cel pipeline run --note 'seen it' acknowledge widget x --from 5" \
             "cel pipeline run --from 5 acknowledge widget x" "cel -C /tmp/ws pipeline run --latest 3 acknowledge widget x --from 2"; do
      case "$(guard_classify "$r" "$c")" in "deny acknowledging a halted run's record is the owner's"*) ;;
        *) echo "$r allowed: $c"; rm -rf "$T"; return 1;; esac
    done
    assert_eq "$(guard_classify "$r" 'cel pipeline run show widget 261207-100000-a1b2 --json')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel pipeline run show acknowledge 261207-100000-a1b2')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel pipeline run list widget --latest 5')" allow || { rm -rf "$T"; return 1; }
  done
  assert_eq "$(guard_classify other 'cel pipeline run acknowledge widget x --from 5')" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# SAVING OR APPLYING THE GATEWAY POOLS FROM THE ACCOUNTS SCREEN IS THE OWNER'S,
# as the pipeline's save is: no agent sends a request to the dashboard's save
# or apply door, however it is wrapped. Reading the feed and the code stay open,
# and a person's own shell is untouched.
test_accounts_save_and_apply_are_the_owners_alone() {
  _team_ws
  local c r v="CEL""_ROLE"
  for r in solo orchestrator root core; do
    for c in "curl -s -X POST -H 'x-cel-csrf: t' -H 'content-type: application/json' -d @/tmp/d http://127.0.0.1:7770/api/v2/accounts/save" \
             "curl -s -X POST -H 'x-cel-csrf: t' http://127.0.0.1:7770/api/v2/accounts/apply" \
             "env -u $v curl -s -X POST http://127.0.0.1:7770/api/v2/accounts/apply" \
             "bash -c 'curl -s -X POST -d @/tmp/d http://127.0.0.1:7770/api/v2/accounts/save'" \
             "python3 -c 'import urllib.request as u; u.urlopen(\"http://127.0.0.1:7770/api/v2/accounts/apply\", b\"{}\")'"; do
      case "$(guard_classify "$r" "$c")" in "deny saving or applying the gateway pools is the owner"*) ;;
        *) echo "$r allowed: $c"; rm -rf "$T"; return 1;; esac
    done
    assert_eq "$(guard_classify "$r" 'curl -s http://127.0.0.1:7770/api/v2/accounts')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'grep -n api/v2/accounts/save tools/dash/v2.mjs')" allow || { rm -rf "$T"; return 1; }
  done
  # the account switch door is the owner's too, under its own refusal
  for r in solo orchestrator root core; do
    case "$(guard_classify "$r" "curl -s -X POST -H 'x-cel-csrf: t' -H 'content-type: application/json' -d '{\"id\":\"a21332\",\"on\":false}' http://127.0.0.1:7770/api/v2/accounts/switch")" in
      "deny switching a gateway account on or off is the owner"*) ;;
      *) echo "$r may switch an account from a dashboard request"; rm -rf "$T"; return 1 ;;
    esac
  done
  assert_eq "$(guard_classify other "curl -s -X POST -d @/tmp/d http://127.0.0.1:7770/api/v2/accounts/save")" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# STOPPING AND STARTING A SHARED AGENT IS THE OWNER'S (docs/shared-agents.md
# "Stop and start"): no agent - a shared agent's own job, a reviewer by its
# launch, included - runs cel shared stop or start, however it is wrapped;
# listing and checking them stay open, and a person's own shell is
# untouched.
test_shared_stop_and_start_are_the_owners_alone() {
  _team_ws
  local c r v="CEL""_ROLE"
  for r in solo orchestrator root core; do
    for c in 'cel shared stop reviewer' "cel shared stop reviewer --note 'box work'" 'cel shared start reviewer' \
             "env -u $v cel shared stop reviewer" "bash -c 'cel shared start reviewer'" \
             '/home/x/bin/cel shared stop qa' 'cel shared list && cel shared stop reviewer' \
             'cd /tmp; cel shared start qa'; do
      case "$(guard_classify "$r" "$c")" in "deny stopping or starting a shared agent is the owner's"*) ;;
        *) echo "$r allowed: $c"; rm -rf "$T"; return 1;; esac
    done
    assert_eq "$(guard_classify "$r" 'cel shared list --json')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel shared list')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel shared validate')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'grep -n "cel shared stop" docs/shared-agents.md')" allow || { rm -rf "$T"; return 1; }
  done
  case "$(CEL_ROLE=reviewer guard_classify other 'cel shared stop reviewer')" in "deny stopping or starting a shared agent is the owner's"*) ;;
    *) echo "a reviewer's launch stopped a shared agent"; rm -rf "$T"; return 1;; esac
  assert_eq "$(guard_classify other 'cel shared stop reviewer --note x')" allow || { rm -rf "$T"; return 1; }
  assert_eq "$(guard_classify other 'cel shared start reviewer')" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# A RUN'S RECORD IS WRITTEN ONLY THROUGH CEL (docs/pipelines.md "Runs"): no
# role writes <ws>/.cel/runs/ by shell or edit tool, however it is spelled,
# so no agent rewrites the record of its own work; everyone reads it and runs
# cel pipeline run show|list. A product repo's own .cel/runs/ is a repo file.
test_run_record_is_written_only_through_cel() {
  _team_ws
  local R="$T/.cel/runs/widget/261207-100000-a1b2" c r
  mkdir -p "$R" "$T/repos/widget/.cel/runs"; printf '{"seq":1}\n' > "$R/events.jsonl"
  for r in solo orchestrator root core other; do
    for c in "echo '{}' >> $R/events.jsonl" "printf x >$R/events.jsonl" "sed -i s/seq/q/ $R/events.jsonl" \
             "cp /tmp/x $R/events.jsonl" "rm -rf $T/.cel/runs" "mv $R /tmp/y" "truncate -s0 $R/events.jsonl" \
             "jq -c . /tmp/x | tee -a $R/events.jsonl" "cd $T && rm -r .cel/runs/widget" "rm -rf $T/.cel/ru*"; do
      _deny "$(guard_classify "$r" "$c")" "$r: $c" || { rm -rf "$T"; return 1; }
    done
    _deny "$(_GUARD_CWD="$R" guard_classify "$r" 'rm -f *')" "$r: rm -f * in a run's folder" || { rm -rf "$T"; return 1; }
    _deny "$(guard_classify_path "$r" "$R/events.jsonl")" "$r edits a run's log" || { rm -rf "$T"; return 1; }
    _deny "$(guard_classify_path "$r" "$T/.cel/runs/widget/261207-110000-c3d4/events.jsonl")" "$r writes a new run" || { rm -rf "$T"; return 1; }
    _deny "$(_GUARD_CWD="$T/.cel" guard_classify_path "$r" runs/widget/261207-100000-a1b2/events.jsonl)" "$r edits a run's log, relative" || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" "cat $R/events.jsonl")" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" "jq -c . $R/events.jsonl")" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel pipeline run list --json')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel pipeline run show widget 261207-100000-a1b2')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify_read "$r" "$R/events.jsonl")" allow || { rm -rf "$T"; return 1; }
  done
  assert_eq "$(guard_classify solo "echo x > $T/repos/widget/.cel/runs/notes.md")" allow || { rm -rf "$T"; return 1; }
  assert_eq "$(guard_classify_path solo "$T/repos/widget/.cel/runs/notes.md")" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# THE BOX'S SHARED AGENTS ARE THE OWNER'S (docs/shared-agents.md): no role
# writes ~/.local/share/cel/shared/ by shell or edit tool, however it is
# spelled, so no agent declares a shared agent or changes one; everyone
# reads the file and runs cel shared validate. A repo's own file named so -
# shared/agents.yaml, or a path through a folder cel/shared/ - is a repo file.
test_shared_agents_file_is_the_owners_to_edit() {
  _team_ws
  local S="$XDG_DATA_HOME/cel/shared" c r
  mkdir -p "$S" "$T/repos/widget/shared" "$T/repos/widget/cel/shared"; printf 'version: 1\nagents: []\n' > "$S/agents.yaml"
  for r in solo orchestrator root core other; do
    for c in "echo x > $S/agents.yaml" "printf x >>$S/agents.yaml" "sed -i s/qa/x/ $S/agents.yaml" \
             "cp /tmp/x $S/agents.yaml" "rm -rf $S" "mv $S/agents.yaml /tmp/y" "truncate -s0 $S/agents.yaml" \
             "yq . /tmp/x | tee $S/agents.yaml" 'echo x > "$XDG_DATA_HOME/cel/shared/agents.yaml"' \
             'cp /tmp/x ~/.local/share/cel/shared/agents.yaml' "cd $S && rm agents.yaml" "rm -f $XDG_DATA_HOME/cel/sha*"; do
      _deny "$(guard_classify "$r" "$c")" "$r: $c" || { rm -rf "$T"; return 1; }
    done
    _deny "$(_GUARD_CWD="$S" guard_classify "$r" 'rm -f *')" "$r: rm -f * in the shared agents folder" || { rm -rf "$T"; return 1; }
    _deny "$(guard_classify_path "$r" "$S/agents.yaml")" "$r edits the shared agents file" || { rm -rf "$T"; return 1; }
    _deny "$(guard_classify_path "$r" "$S/reviewer/events.jsonl")" "$r writes a shared agent's record" || { rm -rf "$T"; return 1; }
    _deny "$(_GUARD_CWD="$XDG_DATA_HOME/cel" guard_classify_path "$r" shared/agents.yaml)" "$r edits it, relative" || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" "cat $S/agents.yaml")" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" "yq . $S/agents.yaml")" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel shared validate --json')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify_read "$r" "$S/agents.yaml")" allow || { rm -rf "$T"; return 1; }
  done
  assert_eq "$(guard_classify solo "echo x > $T/repos/widget/shared/agents.yaml")" allow || { rm -rf "$T"; return 1; }
  assert_eq "$(guard_classify_path solo "$T/repos/widget/shared/agents.yaml")" allow || { rm -rf "$T"; return 1; }
  for c in "echo x > $T/repos/widget/cel/shared/y.txt" "rm $T/repos/widget/cel/shared/y.txt" 'cp /tmp/x repos/widget/cel/shared/y.txt' \
           'sed -i s/a/b/ cel/shared/y.txt'; do
    assert_eq "$(_GUARD_CWD="$T/repos/widget" guard_classify solo "$c")" allow || { echo "a repo's cel/shared file was refused: $c"; rm -rf "$T"; return 1; }
  done
  assert_eq "$(guard_classify_path solo "$T/repos/widget/cel/shared/y.txt")" allow || { rm -rf "$T"; return 1; }
  # ...while the data folder stays refused in each spelling the line can give,
  # however its value reaches the word: a line naming the data home refuses
  # any word through cel/shared
  for r in solo orchestrator root core other; do
    for c in 'echo x > ${XDG_DATA_HOME}/cel/shared/agents.yaml' 'echo x > ${XDG_DATA_HOME:-$HOME/.local/share}/cel/shared/agents.yaml' \
             'echo x > $HOME/.local/share/cel/shared/agents.yaml' 'echo x > "${HOME}/.local/share/cel/shared/agents.yaml"' \
             'D=$HOME/.local/share; echo x > $D/cel/shared/agents.yaml' 'echo x > ${XDG_DATA_HOME:-/anything}/cel/shared/a' \
             'echo x > "${XDG_DATA_HOME:-$HOME/.local/share/}/cel/shared/a"'; do
      _deny "$(guard_classify "$r" "$c")" "$r: $c" || { rm -rf "$T"; return 1; }
    done
  done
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
