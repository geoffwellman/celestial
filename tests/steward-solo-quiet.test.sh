# shellcheck shell=bash
# THE SOLO SWEEP'S LOOK, JUDGED BY WHAT THE STEP DOES (b281 part 5c). The tick's solo step is native
# (rust/crates/cel-steward/src/steps/solo.rs): its look says, for each solo repo, whether that repo's pass may send a nudge
# or write a state record, and the bash sweep runs only for the repos it says may owe. Each case is one state of a made-up
# box, as a tick finds it (the repo's listing, its verdict file, its state records), and each runs from the same box twice:
#   the step       `cel steward --step solo_sweep` through bin/cel and the built runtime: the look, then the bash sweep for
#                  what may owe;
#   the full pass  the bash sweep with nothing named quiet, in bash as the tick's bridge runs it: no look at all.
# Both must leave the same mails and state records (sp_snapshot's comparison: ids and clocks numbered). A repo the look says
# is quiet must reach the forge no further than the tick's one listing (`gh api graphql`): its sweep was not run.
# The look's own conditions have unit tests on these states in steps/solo.rs, one red for each condition left out.
# Retire a case when the rules change on purpose: this pins what the step does, not the wording of the rules.

source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/steward-parity.sh"
# MAIN'S CODE: the last commit of main with the bash look and the bash sweep (#939). Its tree is the parity fixture's
# $T/old, and its whole sweep is the reference the step must match on each state.
SP_BASE=c2447826f70d5831a05f977a845f3e6baad3830b

# The made-up box: the parity fixture, with one solo workspace `sq` of the workspace fixture's products (bundle over widget
# and gadget, and the undeclared lone). Its forge is a gh stub: each repo's listing is $SP_FX/gh/someone__<repo>.json, a
# `pr view` answers from it, the protection and rules name the one check `suite`, and `api graphql` is the parity
# fixture's answer from the same files (the tick's one listing per account). $SP_FX/gh.fail fails every call.
_sq_fx() {
  sp_setup || return 1
  SQ_WS="$SP_FX/sq"
  mkdir -p "$SQ_WS/repos/widget" "$SQ_WS/repos/gadget" "$SQ_WS/repos/lone" "$SQ_WS/.cel" "$SP_FX/gh"
  sed 's/merge: humans-only/merge: self/' "$CEL_ROOT/tests/fixtures/ws-products/workspace.yaml" > "$SQ_WS/workspace.yaml"
  ( . "$CEL_ROOT/lib/common.sh"; . "$CEL_ROOT/lib/steward.sh"; registry_add sq "$SQ_WS" "" ) || return 1
  cat > "$T/bin/gh" <<SH
#!/usr/bin/env bash
fx="$SP_FX"
printf '%s\n' "\$1 \$2" >> "\$fx/gh.log"
[ ! -f "\$fx/gh.fail" ] || exit 1
repo=""; prev=""
for a in "\$@"; do [ "\$prev" = --repo ] && repo="\$a"; prev="\$a"; done
f="\$fx/gh/\${repo%%/*}__\${repo#*/}.json"
case "\$1 \$2" in
  "pr list") if [ -f "\$f" ]; then cat "\$f"; else echo '[]'; fi ;;
  "pr view") jq -c --argjson n "\$3" '.[] | select(.number == \$n)' "\$f" ;;
  "api graphql") exec "$T/gh-fixture" "\$@" ;;
  *) case "\$2" in
       */protection) echo '{"required_status_checks":{"contexts":["suite"]}}' ;;
       */rules/branches/*) echo '[[]]' ;;
       *) echo '{}' ;;
     esac ;;
esac
SH
  chmod +x "$T/bin/gh"
  export GH="$T/bin/gh"
}

_sq_h() { printf '%040d' "$1"; }                   # a head: forty hex digits
_sq_h12() { local h; h="$(_sq_h "$1")"; printf '%s' "${h:0:12}"; }

_sq_pr() { # <number> <review> <check-conclusion>: an open PR as gh lists it, its head _sq_h <number>, by the workspace's account
  jq -nc --argjson n "$1" --arg r "$2" --arg c "$3" --arg h "$(_sq_h "$1")" \
    '{number:$n, state:"OPEN", headRefOid:$h, headRefName:"b\($n)", baseRefName:"main", isDraft:false,
      mergeable:"MERGEABLE", reviewDecision:$r, statusCheckRollup:[{name:"suite", conclusion:$c}], labels:[],
      author:{login:"me"}}'
}
_sq_pr_nodecision() { _sq_pr "$1" "" "$2" | jq -c 'del(.reviewDecision)'; }

_sq_list() { printf '%s\n' "$@" | jq -s '.' > "$SP_FX/gh/someone__widget.json"; } # widget's open PRs, as gh lists them
_sq_state_line() { printf '%s\n' "$*" >> "$CEL_STEWARD_STATE"; }                # a record of the state file, as the tick left it
_sq_changes_verdict() { # <number>: a `changes` verdict at that PR's head, on the workspace's verdict file
  printf '{"widget#%s":{"verdict":"changes","head":"%s","by":"reviewer","note":"x"}}\n' "$1" "$(_sq_h "$1")" > "$SQ_WS/.cel/solo-reviews.json"
}

# The full pass: the bash sweep as the tick's bridge runs it, with nothing named quiet, from the box as it is. The
# bridge's roster is the agents' JSON the herdr stub answers; the listing is read per repo, as a pass without a tick's
# prefetch reads it.
_sq_shell() { # <out dir> [<tree>]: the sweep in bash, from the tree (this one by default)
  local o="$1" rc=0 root="${2:-$CEL_ROOT}"
  mkdir -p "$o"
  CEL_ROOT="$root" SP_STUBS="$SP_STUBS" /bin/bash -c '
    set -euo pipefail
    . "$CEL_ROOT/lib/common.sh"
    for l in steward solo decide quota profiles version preview afk; do . "$CEL_ROOT/lib/$l.sh"; done
    . "$SP_STUBS"
    agents="$(cel_agent_list 2>/dev/null)" || agents=""
    solo_owned_prs_reset
    _steward_held_prs_load
    _SOLO_OWNED_REUSE=1 _STEWARD_HELD_REUSE=1 _steward_solo_sweep "$agents"
  ' >"$o/out" 2>"$o/err" || rc=$?
  printf '%s\n' "$rc" > "$o/rc"
  sp_snapshot "$o"
}

_sq_same_dirs() { # <step's snapshot> <full pass's snapshot>: the same mails and state records
  local f
  for f in mail state; do
    if ! diff -u "$2/$f" "$1/$f" > "$T/diff"; then
      echo "the step and the full pass differ in $f:"; cat "$T/diff"; return 1
    fi
  done
}
_sq_same() { _sq_same_dirs "$T/new.r/$1" "$T/old.r/$1" || { echo "$1" >&2; return 1; }; }

_sq_mails() { grep -vc '^== ' "$1/mail" || true; } # a snapshot's messages, its file headers left out

# THE CASES. Each sets the box's listing, verdicts and state records, as a tick finds them.
case_empty() { :; }
case_approved_unrecorded() { _sq_list "$(_sq_pr 7 APPROVED SUCCESS)"; }
case_approved_recorded() { _sq_list "$(_sq_pr 7 APPROVED SUCCESS)"; _sq_state_line "solo-ready-sq-widget-7-$(_sq_h12 7) $(date +%s)"; }
case_changes_listed_unrecorded() { _sq_list "$(_sq_pr 7 "" SUCCESS)"; _sq_changes_verdict 7; }
case_changes_listed_recorded() {
  _sq_list "$(_sq_pr 7 "" SUCCESS)"; _sq_changes_verdict 7
  _sq_state_line "solo-changes-sq-widget-7-$(_sq_h12 7) $(date +%s)"
}
case_changes_unlisted_unrecorded() { _sq_list "$(_sq_pr 7 "" SUCCESS)"; _sq_changes_verdict 8; }
case_changes_unlisted_idle_fresh() {
  _sq_list "$(_sq_pr 7 "" SUCCESS)"; _sq_changes_verdict 8
  _sq_state_line "solo-changes-idle-sq-widget-8-$(_sq_h12 8) $(date +%s)"
}
case_changes_unlisted_idle_expired() {
  _sq_list "$(_sq_pr 7 "" SUCCESS)"; _sq_changes_verdict 8
  _sq_state_line "solo-changes-idle-sq-widget-8-$(_sq_h12 8) $(( $(date +%s) - 200000 ))"
}
case_listing_unreadable() { : > "$SP_FX/gh.fail"; _sq_list "$(_sq_pr 7 APPROVED SUCCESS)"; _sq_state_line "solo-ready-sq-widget-7-$(_sq_h12 7) $(date +%s)"; }
case_no_decision_key() { _sq_list "$(_sq_pr_nodecision 7 SUCCESS)"; _sq_state_line "solo-ready-sq-widget-7-$(_sq_h12 7) $(date +%s)"; }
case_worktree_checkout() {
  _sq_list "$(_sq_pr 7 APPROVED SUCCESS)"; _sq_state_line "solo-ready-sq-widget-7-$(_sq_h12 7) $(date +%s)"
  printf 'gitdir: /elsewhere\n' > "$SQ_WS/repos/widget/.git"
}
case_extras_approved() {
  _sq_list "$(_sq_pr 7 APPROVED SUCCESS)"; _sq_state_line "solo-ready-sq-widget-7-$(_sq_h12 7) $(date +%s)"
  printf 'review:\n  extra:\n    - kind: review\n      focus: security\n      paths: ["src/**"]\n' >> "$SQ_WS/workspace.yaml"
}
case_verdict_unparsable() {
  _sq_list "$(_sq_pr 7 APPROVED SUCCESS)"; _sq_state_line "solo-ready-sq-widget-7-$(_sq_h12 7) $(date +%s)"
  echo 'not json' > "$SQ_WS/.cel/solo-reviews.json"
}
case_red_check_unrecorded() { _sq_list "$(_sq_pr 7 APPROVED FAILURE)"; }
case_open_unapproved() { _sq_list "$(_sq_pr 7 "" SUCCESS)"; }
case_mixed() {
  _sq_list "$(_sq_pr 7 APPROVED SUCCESS)"; _sq_state_line "solo-ready-sq-widget-7-$(_sq_h12 7) $(date +%s)"; _sq_changes_verdict 7
}

# One case through the step and the full pass, from the same box. $1 the case, $2 the look's answer on it: owe or quiet.
_sq_case() {
  local name="$1" look="$2" ok=1 calls
  _sq_fx || return 1
  "case_$name" || { echo "$name: the case could not be set up" >&2; sp_teardown; return 1; }
  sp_save
  sp_restore; sp_new "$T/new.r/$name" solo_sweep
  cp "$SP_FX/gh.log" "$T/new.r/$name/gh.log" 2>/dev/null || : > "$T/new.r/$name/gh.log"
  sp_restore; _sq_shell "$T/old.r/$name"
  _sq_same "$name" || ok=0
  sp_restore; _sq_shell "$T/main.r/$name" "$T/old"
  _sq_same_dirs "$T/new.r/$name" "$T/main.r/$name" || { echo "$name: main's code differs" >&2; ok=0; }
  # both sides ran to their end: a step that failed before its look would read as quiet
  [ "$(cat "$T/new.r/$name/rc")" = 0 ] || { echo "$name: the step did not exit 0" >&2; ok=0; }
  [ "$(cat "$T/old.r/$name/rc")" = 0 ] || { echo "$name: the full pass did not exit 0" >&2; ok=0; }
  [ "$(cat "$T/main.r/$name/rc")" = 0 ] || { echo "$name: main's code did not exit 0" >&2; ok=0; }
  # quiet: the step's sweep did not run, so nothing asked the forge past the listing
  calls="$(grep -v '^api graphql$' "$T/new.r/$name/gh.log" || true)"
  if [ "$look" = quiet ] && [ -n "$calls" ]; then
    echo "$name: the step asked the forge for a quiet repo:" >&2; printf '%s\n' "$calls" >&2; ok=0
  fi
  printf 'row %-28s expect %-6s mails %s\n' "$name" "$look" "$(_sq_mails "$T/new.r/$name")" >&2
  sp_teardown
  [ "$ok" = 1 ]
}

# The base's repeat-pass check, on the step: a nudged PR is mailed once, and the later passes of a repo whose nudges are
# all recorded ask the forge about its PR no further and send nothing.
test_a_nudged_pr_is_not_asked_again_on_later_passes() {
  local ok=1 mails
  _sq_fx || return 1
  _sq_list "$(_sq_pr 7 APPROVED SUCCESS)"
  sp_new "$T/p1" solo_sweep
  mails="$(_sq_mails "$T/p1")"
  [ "$mails" = 1 ] || { echo "the approved PR is nudged once: $mails mails" >&2; ok=0; }
  : > "$SP_FX/gh.log"
  sp_new "$T/p2" solo_sweep
  sp_new "$T/p3" solo_sweep
  [ "$(grep -c '^pr view$' "$SP_FX/gh.log" || true)" = 0 ] || { echo "a quiet pass asked the forge about its PR" >&2; ok=0; }
  [ "$(_sq_mails "$T/p3")" = "$mails" ] || { echo "a quiet pass sent mail" >&2; ok=0; }
  sp_teardown
  [ "$ok" = 1 ]
}

test_the_step_says_and_writes_what_the_full_pass_does_on_every_state() {
  local -a rows=(
    "empty quiet" "approved_unrecorded owe" "approved_recorded quiet"
    "changes_listed_unrecorded owe" "changes_listed_recorded quiet"
    "changes_unlisted_unrecorded owe" "changes_unlisted_idle_fresh quiet" "changes_unlisted_idle_expired owe"
    "listing_unreadable owe" "no_decision_key owe" "worktree_checkout owe" "extras_approved owe"
    "verdict_unparsable owe" "red_check_unrecorded owe" "open_unapproved quiet" "mixed owe"
  )
  local row name look ok=1
  for row in "${rows[@]}"; do
    read -r name look <<<"$row"
    _sq_case "$name" "$look" || ok=0
  done
  [ "$ok" = 1 ]
}

# A failed read is read again on the next pass: the listing fails, nothing is sent and nothing is recorded; the next
# pass reads it, and the approved PR's ready nudge goes out once - the step and the full pass alike.
test_a_failed_read_is_read_again_on_the_next_pass() {
  local ok=1
  _sq_fx || return 1
  _sq_list "$(_sq_pr 7 APPROVED SUCCESS)"
  : > "$SP_FX/gh.fail"
  sp_save
  sp_restore; sp_new "$T/new.1" solo_sweep
  rm -f "$SP_FX/gh.fail"; sp_new "$T/new.2" solo_sweep
  sp_restore; _sq_shell "$T/old.1"
  rm -f "$SP_FX/gh.fail"; _sq_shell "$T/old.2"
  _sq_same_dirs "$T/new.1" "$T/old.1" || ok=0
  _sq_same_dirs "$T/new.2" "$T/old.2" || ok=0
  for d in new.1 new.2 old.1 old.2; do
    [ "$(cat "$T/$d/rc")" = 0 ] || { echo "$d did not exit 0" >&2; ok=0; }
  done
  [ "$(_sq_mails "$T/new.1")" = 0 ] || { echo "a failed listing sent mail: $(_sq_mails "$T/new.1")" >&2; ok=0; }
  [ "$(_sq_mails "$T/new.2")" = 1 ] || { echo "the next pass sent $(_sq_mails "$T/new.2") mails, not 1" >&2; ok=0; }
  sp_teardown
  [ "$ok" = 1 ]
}
