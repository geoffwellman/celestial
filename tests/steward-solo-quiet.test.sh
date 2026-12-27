# shellcheck shell=bash
# THE SOLO SWEEP'S LOOK (b281 part 5b). _steward_solo_owes says whether a repo's solo pass may do anything this tick - send a
# nudge, or write a state record (a due key, an idle set-aside). Each case below is run through the look and through the full
# pass (the sweep with the look overridden to say "may owe"), on the same starting state. Two things must hold:
#   - the look gives the answer the case expects: a `quiet` case is one the full pass would not act on, so the look must not
#   - the look must not say `quiet` when the full pass acts: whenever the full pass sends or writes state, the look said `owe`.
# Each "look" line in lib/steward-legacy.sh is a condition of that answer; take one out and some case goes red.

source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/solo.sh"
source "$CEL_ROOT/tests/lib/mail-record.sh"

_sq_setup() { # a made-up workspace: one solo product over widget and gadget, merge: self, a stub gh answering from files
  T="$(mktemp -d)"
  cp "$CEL_ROOT/tests/fixtures/ws-products/workspace.yaml" "$T/"
  sed -i 's/merge: humans-only/merge: self/' "$T/workspace.yaml"
  mkdir -p "$T/repos/widget" "$T/repos/gadget" "$T/repos/lone" "$T/.cel"
  # shellcheck source=lib/steward.sh
  source "$CEL_ROOT/lib/steward.sh"
  export CEL_REGISTRY="$T/registry.yaml"
  registry_add sq "$T" ""
  _STEWARD_STATE="$T/state"; : > "$T/state"
  _SOLO_OWNED_REUSE=1
  unset SQ_FAIL
  mail_record_to "$T/mail"
  SQ_DIR="$T"; export SQ_DIR
  cat > "$T/gh" <<'SH'
#!/usr/bin/env bash
repo=""; prev=""
for a in "$@"; do [ "$prev" = --repo ] && repo="${a##*/}"; prev="$a"; done
f="$SQ_DIR/list-${repo}.json"
echo "$1 $2" >> "$SQ_DIR/gh.log"
case "$1 $2" in
  "pr list") [ -z "${SQ_FAIL:-}" ] || exit 1; if [ -f "$f" ]; then cat "$f"; else echo '[]'; fi ;;
  "pr view") jq -c --argjson n "$3" '.[] | select(.number == $n)' "$f" ;;
  *) case "$2" in
       */protection) echo '{"required_status_checks":{"contexts":["suite"]}}' ;;
       */rules/branches/*) echo '[[]]' ;;
       *) echo '{}' ;;
     esac ;;
esac
SH
  chmod +x "$T/gh"
  export GH="$T/gh"
}

_sq_h() { printf '%040d' "$1"; }                   # a head: forty hex digits
_sq_h12() { local h; h="$(_sq_h "$1")"; printf '%s' "${h:0:12}"; }

_sq_pr() { # <number> <review> <check-conclusion>: an open PR as gh lists it, its head _sq_h <number>
  jq -nc --argjson n "$1" --arg r "$2" --arg c "$3" --arg h "$(_sq_h "$1")" \
    '{number:$n, state:"OPEN", headRefOid:$h, headRefName:"b\($n)", baseRefName:"main", isDraft:false,
      mergeable:"MERGEABLE", reviewDecision:$r, statusCheckRollup:[{name:"suite", conclusion:$c}], labels:[]}'
}
_sq_pr_nodecision() { _sq_pr "$1" "" "$2" | jq -c 'del(.reviewDecision)'; }

_sq_list() { printf '%s\n' "$@" | jq -s '.' > "$T/list-widget.json"; }
_sq_state_line() { printf '%s\n' "$*" >> "$T/state"; }          # a record of the state file, as the tick left it
_sq_changes_verdict() { # <number>: a `changes` verdict at that PR's head, on the repo's verdict file
  printf '{"widget#%s":{"verdict":"changes","head":"%s","by":"reviewer","note":"x"}}\n' "$1" "$(_sq_h "$1")" > "$T/.cel/solo-reviews.json"
}

_sq_pass() { # one solo sweep, as a tick runs it: the tick's listing is read afresh
  solo_owned_prs_reset
  _steward_solo_sweep >/dev/null 2>&1
}
_sq_pass_full() { # the same sweep with the look saying "may owe" for every repo: the full pass
  local saved
  saved="$(declare -f _steward_solo_owes)"
  _steward_solo_owes() { return 0; }
  _sq_pass
  eval "$saved"
}
_sq_mails() { local n=0; [ -f "$T/mail" ] && n="$(grep -c . "$T/mail")"; printf '%s' "$n"; }
_sq_gh_calls() { grep -c "^pr view" "$T/gh.log" 2>/dev/null || true; }
_sq_teardown() { rm -rf "$T"; }

# THE CASES. Each sets the workspace's listing, verdicts and state records, as a tick finds them.
case_empty() { :; }
case_approved_unrecorded() { _sq_list "$(_sq_pr 7 APPROVED SUCCESS)"; }
case_approved_recorded() { _sq_list "$(_sq_pr 7 APPROVED SUCCESS)"; _sq_state_line "solo-ready-sq-widget-7-$(_sq_h12 7) $(date +%s)"; }
case_changes_listed_unrecorded() { _sq_list "$(_sq_pr 7 "" SUCCESS)"; _sq_changes_verdict 7; }
case_changes_listed_recorded() {
  _sq_list "$(_sq_pr 7 "" SUCCESS)"; _sq_changes_verdict 7
  _sq_state_line "solo-changes-sq-widget-7-$(_sq_h12 7) 1"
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
case_listing_unreadable() { export SQ_FAIL=1; _sq_list "$(_sq_pr 7 APPROVED SUCCESS)"; _sq_state_line "solo-ready-sq-widget-7-$(_sq_h12 7) $(date +%s)"; }
case_no_decision_key() { _sq_list "$(_sq_pr_nodecision 7 SUCCESS)"; _sq_state_line "solo-ready-sq-widget-7-$(_sq_h12 7) $(date +%s)"; }
case_worktree_checkout() {
  _sq_list "$(_sq_pr 7 APPROVED SUCCESS)"; _sq_state_line "solo-ready-sq-widget-7-$(_sq_h12 7) $(date +%s)"
  printf 'gitdir: /elsewhere\n' > "$T/repos/widget/.git"
}
case_extras_approved() {
  _sq_list "$(_sq_pr 7 APPROVED SUCCESS)"; _sq_state_line "solo-ready-sq-widget-7-$(_sq_h12 7) $(date +%s)"
  printf 'review:\n  extra:\n    - kind: review\n      focus: security\n      paths: ["src/**"]\n' >> "$T/workspace.yaml"
}
case_verdict_unparsable() { _sq_list "$(_sq_pr 7 APPROVED SUCCESS)"; _sq_state_line "solo-ready-sq-widget-7-$(_sq_h12 7) $(date +%s)"; echo 'not json' > "$T/.cel/solo-reviews.json"; }
case_red_check_unrecorded() { _sq_list "$(_sq_pr 7 APPROVED FAILURE)"; }
case_open_unapproved() { _sq_list "$(_sq_pr 7 "" SUCCESS)"; }
case_mixed() {
  _sq_list "$(_sq_pr 7 APPROVED SUCCESS)"; _sq_state_line "solo-ready-sq-widget-7-$(_sq_h12 7) $(date +%s)"; _sq_changes_verdict 7
}

# One case through the look and the full pass. $1 its name, $2 what the look must say: owe or quiet.
_sq_run_case() {
  local name="$1" expect="$2" look acted=no ok=1 m0 m1
  _sq_setup
  "case_$name" || { echo "$name: the case could not be set up" >&2; _sq_teardown; return 1; }
  cp "$T/state" "$T/state.before"
  solo_owned_prs_reset
  if _steward_solo_owes sq "$T" widget; then look=owe; else look=quiet; fi
  m0="$(_sq_mails)"
  _sq_pass_full
  m1="$(_sq_mails)"
  { cmp -s "$T/state" "$T/state.before" && [ "$m1" = "$m0" ]; } || acted=yes
  printf 'row %-28s expect %-6s look %-6s full pass %s\n' "$name" "$expect" "$look" "$acted" >&2
  [ "$look" = "$expect" ] || { echo "  $name: the look says $look, expected $expect" >&2; ok=0; }
  [ "$acted" = no ] || [ "$look" = owe ] || { echo "  $name: the full pass acted and the look said quiet" >&2; ok=0; }
  _sq_teardown
  [ "$ok" = 1 ]
}

test_solo_look_agrees_with_the_full_pass_on_every_case() {
  local -a rows=(
    "empty quiet" "approved_unrecorded owe" "approved_recorded quiet"
    "changes_listed_unrecorded owe" "changes_listed_recorded quiet"
    "changes_unlisted_unrecorded owe" "changes_unlisted_idle_fresh quiet" "changes_unlisted_idle_expired owe"
    "listing_unreadable owe" "no_decision_key owe" "worktree_checkout owe" "extras_approved owe"
    "verdict_unparsable owe" "red_check_unrecorded owe" "open_unapproved quiet" "mixed owe"
  )
  local row name expect ok=1
  for row in "${rows[@]}"; do
    read -r name expect <<<"$row"
    _sq_run_case "$name" "$expect" || ok=0
  done
  [ "$ok" = 1 ]
}

test_solo_quiet_repo_is_not_asked_again_once_its_nudges_are_sent() {
  _sq_setup
  _sq_list "$(_sq_pr 7 APPROVED SUCCESS)"
  _sq_pass
  _sq_pass
  local ok=1 mails
  mails="$(_sq_mails)"
  [ "$mails" = 1 ] || { echo "the approved PR is nudged once: $mails mails" >&2; ok=0; }
  : > "$T/gh.log"
  _sq_pass
  [ "$(_sq_gh_calls)" = 0 ] || { echo "a quiet repo's pass asked the forge about its PR" >&2; ok=0; }
  [ "$(_sq_mails)" = "$mails" ] || { echo "a quiet pass sent mail" >&2; ok=0; }
  _sq_teardown
  [ "$ok" = 1 ]
}
