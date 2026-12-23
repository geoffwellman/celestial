# shellcheck shell=bash
# ADOPTING OPEN PRS, FROM OUTSIDE (docs/pipelines.md "Adopting open PRs"): the
# real `cel pipeline adopt`, through bin/cel, in a temp workspace whose forge
# is a stand-in gh that only reads (every call logged, any write refused) and
# whose review verdicts are a record as `cel pr review` leaves one. An open PR
# in each state becomes a run at the step the page's table says, written as
# the run engine's own events, each marked adopted, which `cel pipeline run
# show` reads without a problem; one that fits no step, a draft and one that
# has a run already are reported, none passed over; a second adopt changes no
# byte; a dry run writes nothing; nothing is started or mailed; another
# product's agent is refused. (The mapping rule by rule, and what the run
# engine does next to an adopted run, are rust/crates/cel-pipeline/tests/adopt.rs.)
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

_pa_head() { printf '%07x%033d' "$((0xabc0000 + $1))" 0; }

# A workspace with two products, widget (which has a pipeline) and gadget
# (which has none), a forge holding their open PRs, and the verdicts on
# record -> T (the workspace), FORGE_DIR (the forge: <repo>.json its PRs, as
# gh gives them, each with its `checks` and its forge's `decision`; log,
# every call made of it).
_pa_ws() {
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  trap 'rm -rf "$T" "$FORGE_DIR"' EXIT
  export CEL_INBOX_DIR="$T/inbox"
  mkdir -p "$T/.cel/pipelines" "$CEL_INBOX_DIR"
  cat >"$T/workspace.yaml" <<'YAML'
name: demo
repos:
  - name: widget
    url: git@github.com:acme/widget.git
  - name: gadget
    url: git@github.com:acme/gadget.git
YAML
  cat >"$T/.cel/pipelines/widget.yaml" <<'YAML'
pipeline: widget
version: 1
limits:
  budget_usd: 5
  active_time: 2h
  back_edges: 3
steps:
  - id: intake
    kind: agent
    lifespan: long-lived
    owner: product-agent
    takes:
      request: text
    returns:
      task: text
      acceptance_criteria: criterion[]
  - id: implement
    kind: agent
    lifespan: one-time
    max_rounds: 3
    takes:
      task: text
      acceptance_criteria: criterion[]
    returns:
      pr: pr
      head: sha
      summary: text
  - id: review
    kind: agent
    lifespan: long-lived
    owner: product-agent
    takes:
      pr: pr
      head: sha
    returns:
      verdict: approved|changes
      findings: finding[]
    next:
      - { if: verdict=changes, to: implement }
  - id: check
    kind: script
    run: make check PR={pr}
    takes:
      pr: pr
    returns:
      report: text
  - id: land
    kind: script
    run: cel pr land {pr}
    takes:
      pr: pr
YAML
  _pa_forge || return 1
  # widget's open PRs: 1 no verdict; 2 changes asked for at its head; 3
  # approved, checks green; 4 approved, a check still running; 5 approved, a
  # check failed; 6 a verdict for an older head; 7 a draft; 8 has a run
  # already; 9 approved by its forge's own review decision, no checks
  local ok='{"__typename":"CheckRun","name":"tests","status":"COMPLETED","conclusion":"SUCCESS"}'
  local red='{"__typename":"CheckRun","name":"tests","status":"COMPLETED","conclusion":"FAILURE"}'
  local going='{"__typename":"CheckRun","name":"tests","status":"IN_PROGRESS","conclusion":""}'
  local lint='{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"SUCCESS"}'
  {
    _pa_pr widget 1
    _pa_pr widget 2
    _pa_pr widget 3 "{\"checks\": [$ok, $lint]}"
    _pa_pr widget 4 "{\"checks\": [$going, $lint]}"
    _pa_pr widget 5 "{\"checks\": [$red, $lint]}"
    _pa_pr widget 6
    _pa_pr widget 7 '{"isDraft": true}'
    _pa_pr widget 8
    _pa_pr widget 9 '{"decision": "APPROVED"}'
  } | jq -sc . >"$FORGE_DIR/widget.json" || return 1
  _pa_pr gadget 1 | jq -sc . >"$FORGE_DIR/gadget.json" || return 1
  jq -n --arg h2 "$(_pa_head 2)" --arg h3 "$(_pa_head 3)" --arg h4 "$(_pa_head 4)" --arg h5 "$(_pa_head 5)" --arg old "$(_pa_head 60)" '
    def v($n; $verdict; $head): {verdict: $verdict, by: "widget-pr-\($n)-review", note: "note on \($n)", head: $head, at: "2026-12-09T01:00:00Z"};
    {"widget#2": v(2; "changes"; $h2), "widget#3": v(3; "approved"; $h3), "widget#4": v(4; "approved"; $h4),
     "widget#5": v(5; "approved"; $h5), "widget#6": v(6; "approved"; $old)}' >"$T/.cel/solo-reviews.json" || return 1
  # widget#8's run, started the usual way: implement has made the PR
  RUN8=261201-100000-a1b2
  mkdir -p "$T/.cel/runs/widget/$RUN8" || return 1
  jq -cn --argjson p "$(yq -c . "$T/.cel/pipelines/widget.yaml")" --arg h "$(_pa_head 8)" '
    def at: "2026-12-01T10:00:00+00:00";
    {seq: 1, at: at, by: "owner", event: "run_created", pipeline: $p, start: "owner", input: {request: "Change 8"}},
    {seq: 2, at: at, by: "steward", event: "step_started", step: "intake"},
    {seq: 3, at: at, by: "steward", event: "step_returned", step: "intake", handover: {task: "Change 8", acceptance_criteria: []}},
    {seq: 4, at: at, by: "steward", event: "moved", from: "intake", to: "implement"},
    {seq: 5, at: at, by: "steward", event: "step_started", step: "implement"},
    {seq: 6, at: at, by: "steward", event: "step_returned", step: "implement", handover: {pr: "widget#8", head: $h, summary: "Change 8"}}' \
    >"$T/.cel/runs/widget/$RUN8/events.jsonl"
}

# One open PR, as gh lists it; $3 is merged over it (isDraft, checks, decision).
_pa_pr() { # <repo> <n> [json]
  local more="${3:-}"
  [ -n "$more" ] || more='{}'
  jq -cn --arg r "$1" --argjson n "$2" --arg h "$(_pa_head "$2")" --argjson more "$more" '
    {number: $n, title: "Change \($n)", state: "OPEN", headRefOid: $h, headRefName: "change-\($n)",
     baseRefName: "main", author: {login: "octo-bot"}, isDraft: false, mergeable: "MERGEABLE",
     mergeStateStatus: "CLEAN", url: "https://github.com/acme/\($r)/pull/\($n)", labels: []} + $more'
}

# THE FORGE, STANDING IN: a gh that answers the reads lib/forge.sh makes - a
# repo's open PRs, one PR, its checks, its review decision, its base branch's
# protection - from $FORGE_DIR/<repo>.json, logs every call, and refuses
# anything else: a write would fail the command, and show in the log.
_pa_forge() {
  FORGE_DIR="$(mktemp -d)"
  export FORGE_DIR
  cat >"$FORGE_DIR/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FORGE_DIR/log"
slug="" prev=""
for a in "$@"; do [ "$prev" != --repo ] || slug="$a"; prev="$a"; done
prs="$FORGE_DIR/${slug##*/}.json"
case "$1 $2" in
  "pr list") cat "$prs" ;;
  "pr view")
    one="$(jq -c --argjson n "$3" '.[] | select(.number == $n)' "$prs")"
    [ -n "$one" ] || { echo "no pull request $3 in $slug" >&2; exit 1; }
    case "$*" in
      *statusCheckRollup*) jq -c '{headRefOid, baseRefName, statusCheckRollup: (.checks // [])}' <<<"$one" ;;
      *reviewDecision*) jq -c '{reviewDecision: (.decision // ""), reviews: []}' <<<"$one" ;;
      *) printf '%s\n' "$one" ;;
    esac ;;
  "api repos/acme/"*"/branches/main/protection")
    echo '{"message":"Branch not protected","status":"404"}'
    echo 'gh: Branch not protected (HTTP 404)' >&2; exit 1 ;;
  "api repos/acme/"*"/rules/branches/main") echo '[[]]' ;;
  *) echo "the stand-in forge only reads: $*" >&2; exit 9 ;;
esac
SH
  chmod +x "$FORGE_DIR/gh"
  export CEL_FORGE_GH="$FORGE_DIR/gh"
}

# cel pipeline adopt in the workspace, as a person; `_pa_as <VAR=value>... --
# <args>` as the agent those variables make.
_pa() { (cd "$T" && env -u CEL_ROLE -u CEL_ROLE_FILE -u CEL_INBOX_ME "$CEL_ROOT/bin/cel" pipeline adopt "$@"); }
_pa_as() {
  local -a who=()
  while [ "$1" != -- ]; do who+=("$1"); shift; done
  shift
  (cd "$T" && env -u CEL_ROLE -u CEL_ROLE_FILE -u CEL_INBOX_ME "${who[@]}" "$CEL_ROOT/bin/cel" pipeline adopt "$@")
}
_pa_show() { (cd "$T" && "$CEL_ROOT/bin/cel" pipeline run show widget "$@"); }
# Every file of the workspace, by name and content.
_pa_tree() { (cd "$T" && find . -mindepth 1 | LC_ALL=C sort && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum); }
# The run a line of adopt's report names for <pr>.
_pa_run_of() { sed -n "s/^$2: adopted as run \([0-9a-f-]*\), .*/\1/p" <<<"$1"; }
# What a run's record says: its status, where it is, how it began, and each
# event with whether it is marked adopted.
_pa_events() { jq -c '[.by, .event, (.step // .to // null), (.adopted != null)]' "$T/.cel/runs/widget/$1/events.jsonl"; }

test_pipeline_adopt_every_open_pr_becomes_a_run_at_the_step_its_state_implies() {
  _pa_ws || return 1
  local out rc=0 id st n
  out="$(_pa widget 2>&1)" || rc=$?
  # some were not adopted, and the exit status says so
  assert_eq "$rc" 1 || { printf '%s\n' "$out" >&2; return 1; }

  # every open PR is listed with what became of it: none is passed over
  assert_eq "$(grep -c '^widget#[1-9]: ' <<<"$out")" 9 || { printf '%s\n' "$out" >&2; return 1; }
  assert_contains "$out" "widget: 6 adopted, 1 already a run, 2 not adopted" || return 1
  assert_contains "$out" "widget#8: already a run ($RUN8)" || return 1
  assert_contains "$out" "widget#7: not adopted: it is a draft: its author has not said it is ready for review" || return 1
  assert_contains "$out" "widget#5: not adopted: it is approved at its head $(_pa_head 5 | cut -c1-7), but a check failed there (tests): the fix makes a new head, which is reviewed again, and no step of widget's pipeline takes an approved change back for that, so it fits no step. Adopt it once it is fixed: it then enters at review" || return 1

  # no verdict for its head (none at all, or one for an older head): at
  # review, which has not started
  for n in 1 6; do
    id="$(_pa_run_of "$out" "widget#$n")"
    [ -n "$id" ] || { echo "widget#$n was not adopted"; printf '%s\n' "$out"; return 1; }
    assert_contains "$out" "widget#$n: adopted as run $id, at review: " || return 1
    st="$(_pa_show "$id" --json)" || return 1
    assert_eq "$(jq -c '[.status, .at, .start, .problems, .halted, (.steps | map(.state)), (.steps[2].rounds)]' <<<"$st")" \
      '["running","review","adopt",[],null,["returned","returned","pending","pending","pending"],0]' || return 1
  done
  assert_contains "$out" "widget#1: adopted as run $(_pa_run_of "$out" 'widget#1'), at review: no review verdict is on record for its head" || return 1
  assert_contains "$out" "at review: the verdict on record is for an older head ($(_pa_head 60 | cut -c1-7)), which counts as none" || return 1

  # changes asked for at its head: back at implement by review's own rule,
  # the round the PR was built in counted. Its record is the run engine's
  # own events, from the run's start to there, each marked adopted
  id="$(_pa_run_of "$out" 'widget#2')"
  assert_contains "$out" "widget#2: adopted as run $id, at implement: widget-pr-2-review asked for changes at its head $(_pa_head 2 | cut -c1-7), and review's rule next[0] (verdict=changes) sends it back for round 2" || return 1
  assert_eq "$(_pa_events "$id")" '["owner","run_created",null,true]
["owner","step_started","intake",true]
["owner","step_returned","intake",true]
["owner","moved","implement",true]
["owner","step_started","implement",true]
["owner","step_returned","implement",true]
["owner","moved","review",true]
["owner","step_started","review",true]
["owner","step_returned","review",true]
["widget-pr-2-review","verdict","review",true]
["owner","moved","implement",true]' || return 1
  st="$(_pa_show "$id" --json)" || return 1
  assert_eq "$(jq -c '[.status, .at, .problems, .steps[1].rounds, .steps[2].handover.verdict, (.moves | last | [.from, .to, .rule, .if])]' <<<"$st")" \
    '["running","implement",[],1,"changes",["review","implement",0,"verdict=changes"]]' || return 1
  # no step ran for it: it has cost nothing and been active no time
  assert_contains "$(_pa_show "$id")" "cost USD 0.00 of its USD 5.00 budget; active 0s of its 2h" || return 1
  assert_eq "$(jq -cS '.adopted' <<<"$st")" "{\"checks\":null,\"events\":11,\"head\":\"$(_pa_head 2)\",\"pr\":\"widget#2\",\"review\":\"changes\"}" || return 1
  assert_eq "$(jq -cS '[.steps[1].handover, .steps[2].verdicts[0].by, .steps[2].verdicts[0].note]' <<<"$st")" \
    "[{\"head\":\"$(_pa_head 2)\",\"pr\":\"widget#2\",\"summary\":\"Change 2\"},\"widget-pr-2-review\",\"note on 2\"]" || return 1
  assert_contains "$(_pa_show "$id")" "adopted from widget#2 at its head $(_pa_head 2 | cut -c1-7) (review: changes; checks: not read): its first 11 events were written by cel pipeline adopt, and no step ran for them" || return 1

  # approved at its head with no check failed - green, still running, or
  # none and approved on the forge: at the step after review, not started
  local said
  for n in 3 4 9; do
    case "$n" in
      3) said="widget-pr-3-review approved it at its head $(_pa_head 3 | cut -c1-7); its checks: green" ;;
      4) said="widget-pr-4-review approved it at its head $(_pa_head 4 | cut -c1-7); its checks: still running (tests)" ;;
      9) said="forge approved it at its head $(_pa_head 9 | cut -c1-7); its checks: none" ;;
    esac
    id="$(_pa_run_of "$out" "widget#$n")"
    assert_contains "$out" "widget#$n: adopted as run $id, at check: $said" || return 1
    st="$(_pa_show "$id" --json)" || return 1
    assert_eq "$(jq -c '[.status, .at, .problems, (.steps | map(.state)), .steps[2].handover.verdict, .adopted.events]' <<<"$st")" \
      '["running","check",[],["returned","returned","returned","pending","pending"],"approved",11]' || return 1
    assert_eq "$(jq -s 'map(select(.adopted == null)) | length' "$T/.cel/runs/widget/$id/events.jsonl")" 0 || return 1
  done

  # seven runs now: the six adopted and the one that was there
  assert_eq "$(cd "$T" && "$CEL_ROOT/bin/cel" pipeline run list widget --json | jq 'length')" 7 || return 1

  # ADOPT STARTED NOTHING: it read the forge and wrote run records. Nothing
  # was asked of the forge but reads, nothing was mailed, no step has a
  # folder, a handover or a key, and nothing but the records is new
  assert_eq "$(grep -cvE '^(pr list |pr view |api repos/acme/widget/(branches/main/protection|rules/branches/main)( |$))' "$FORGE_DIR/log")" 0 \
    || { cat "$FORGE_DIR/log"; return 1; }
  assert_eq "$(find "$CEL_INBOX_DIR" -type f | wc -l)" 0 || return 1
  assert_eq "$(cd "$T/.cel/runs" && find . -type f ! -name events.jsonl | LC_ALL=C sort)" "./widget/.create.lock" || return 1
  [ ! -e "$XDG_DATA_HOME/cel/step-keys" ] || { echo "a step key was made"; return 1; }
  [ ! -e "$T/.cel/solo" ] || { echo "an agent's folder was made"; return 1; }
}

test_pipeline_adopt_a_second_adopt_changes_no_byte() {
  _pa_ws || return 1
  local first out rc=0 before
  first="$(_pa widget 2>&1)" || true
  before="$(_pa_tree)"
  : >"$FORGE_DIR/log"
  out="$(_pa widget 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { printf '%s\n' "$out" >&2; return 1; }
  # each PR that became a run is found by its repo and number, and says so
  local n id
  for n in 1 2 3 4 6 9; do
    id="$(_pa_run_of "$first" "widget#$n")"
    [ -n "$id" ] || { echo "widget#$n was not adopted the first time"; printf '%s\n' "$first"; return 1; }
    assert_contains "$out" "widget#$n: already a run ($id)" || return 1
  done
  assert_contains "$out" "widget#8: already a run ($RUN8)" || return 1
  assert_contains "$out" "widget: 0 adopted, 7 already a run, 2 not adopted" || return 1
  # no new run, no new event, every file as it was
  assert_eq "$(_pa_tree)" "$before" || return 1
  # a PR that has a run is not read again, beyond the list it is in
  assert_eq "$(grep -c '^pr view [1234689] ' "$FORGE_DIR/log")" 0 || { cat "$FORGE_DIR/log"; return 1; }

  # one PR, by its repo and number: the same
  rc=0; out="$(_pa 'widget#2' 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { printf '%s\n' "$out" >&2; return 1; }
  assert_contains "$out" "widget#2: already a run ($(_pa_run_of "$first" 'widget#2'))" || return 1
  rc=0; out="$(_pa 'widget#5' 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "widget#5: not adopted: it is approved at its head" || return 1
  assert_eq "$(_pa_tree)" "$before"
}

test_pipeline_adopt_a_dry_run_says_what_would_be_adopted_and_writes_nothing() {
  _pa_ws || return 1
  local out rc=0 before j
  before="$(_pa_tree)"
  out="$(_pa widget --dry-run 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { printf '%s\n' "$out" >&2; return 1; }
  assert_eq "$(sed -n 's/^\(widget#[0-9]\): would be adopted at \([a-z]*\): .*/\1 \2/p' <<<"$out" | tr '\n' ' ')" \
    "widget#1 review widget#2 implement widget#3 check widget#4 check widget#6 review widget#9 check " || { printf '%s\n' "$out" >&2; return 1; }
  assert_contains "$out" "widget#8: already a run ($RUN8)" || return 1
  assert_contains "$out" "widget#5: not adopted: " || return 1
  assert_contains "$out" "widget#7: not adopted: " || return 1
  assert_contains "$out" "widget: 6 would be adopted, 1 already a run, 2 not adopted (a dry run: nothing was written)" || return 1
  assert_eq "$(_pa_tree)" "$before" || return 1
  # one PR, as JSON
  j="$(_pa 'widget#2' --dry-run --json)" || return 1
  assert_eq "$(jq -c '[.product, .dry_run, .errors, (.prs[0] | [.pr, .outcome, .run, .at])]' <<<"$j")" \
    '["widget",true,[],["widget#2","adopted",null,"implement"]]' || return 1
  assert_eq "$(_pa_tree)" "$before"
}

# A PRODUCT'S PRS ARE ADOPTED BY ITS OWN AGENT OR BY A PERSON: another
# product's agent, a lane of the product's own and a reviewer are refused
# before any PR is read.
test_pipeline_adopt_another_products_agent_is_refused() {
  _pa_ws || return 1
  local out rc before who
  before="$(_pa_tree)"
  for who in "CEL_ROLE=solo CEL_INBOX_ME=gadget-orch" "CEL_ROLE=solo CEL_INBOX_ME=widget-a1b2-implement-r1" \
             "CEL_ROLE=reviewer CEL_INBOX_ME=widget-pr-2-review"; do
    rc=0
    # shellcheck disable=SC2086
    out="$(_pa_as $who -- widget 2>&1)" || rc=$?
    assert_eq "$rc" 1 || { echo "$who was not refused: $out"; return 1; }
    assert_contains "$out" "cel pipeline adopt: widget's open PRs are adopted by widget's own agent (widget-orch) or by a person, not by ${who##*=} - no PR was read and nothing was written" || return 1
  done
  rc=0; out="$(_pa_as CEL_ROLE=solo CEL_INBOX_ME=gadget-orch -- 'widget#2' 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "not by gadget-orch" || return 1
  assert_eq "$(_pa_tree)" "$before" || return 1
  [ ! -s "$FORGE_DIR/log" ] || { echo "the forge was read for a refused agent:"; cat "$FORGE_DIR/log"; return 1; }

  # the product's own agent adopts, and its record says who wrote it
  rc=0; out="$(_pa_as CEL_ROLE=solo CEL_INBOX_ME=widget-orch -- 'widget#2' 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { printf '%s\n' "$out" >&2; return 1; }
  assert_eq "$(_pa_events "$(_pa_run_of "$out" 'widget#2')" | head -n 2)" '["widget-orch","run_created",null,true]
["widget-orch","step_started","intake",true]'
}

test_pipeline_adopt_a_product_without_a_pipeline_and_a_name_that_is_none_adopt_nothing() {
  _pa_ws || return 1
  local out rc=0 before
  before="$(_pa_tree)"
  # gadget has an open PR and no pipeline file: it is reported, not adopted
  out="$(_pa gadget 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { printf '%s\n' "$out" >&2; return 1; }
  assert_contains "$out" "gadget#1: not adopted: gadget has no pipeline file ($T/.cel/pipelines/gadget.yaml), so there is no step to adopt it at" || return 1
  assert_contains "$out" "gadget: 0 adopted, 0 already a run, 1 not adopted" || return 1
  # a pipeline file that does not validate adopts nothing either
  sed 's/^pipeline: widget$/pipeline: gadget/; /^  budget_usd: 5$/d' "$T/.cel/pipelines/widget.yaml" >"$T/.cel/pipelines/gadget.yaml"
  rc=0; out="$(_pa 'gadget#1' 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "gadget#1: not adopted: gadget's pipeline file is not valid (1 problem, the first: limits.budget_usd: missing" || return 1
  rm -f "$T/.cel/pipelines/gadget.yaml"
  # a PR that is not there, a repo and a product the workspace does not have
  rc=0; out="$(_pa 'widget#77' 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "cel pipeline adopt: widget#77 cannot be read from its forge" || return 1
  rc=0; out="$(_pa 'sprocket#1' 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "'sprocket' is not a repo of this workspace (its repos: gadget, widget)" || return 1
  rc=0; out="$(_pa sprocket 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" '"sprocket" is not a product of this workspace (its products: gadget, widget)' || return 1
  # and what is not a PR or one product is a usage error
  rc=0; out="$(_pa 2>&1)" || rc=$?
  assert_eq "$rc" 2 || return 1
  rc=0; out="$(_pa 'widget#x' 2>&1)" || rc=$?
  assert_eq "$rc" 2 || return 1
  assert_eq "$(_pa_tree)" "$before"
}

# THE PAGE'S OWN EXAMPLE PIPELINE TAKES OPEN PRS: its steps return more than
# a PR gives (criteria, owned files, a size, findings, scope drift), each is
# handed over as the page's table says, and the record the page shows for
# its PR 462 is, line for line, the record adopt writes for it.
test_pipeline_adopt_the_documented_example_pipeline_takes_open_prs_as_the_page_shows() {
  _pa_ws || return 1
  printf 'name: demo\nrepos:\n  - name: celestial\n    url: git@github.com:acme/celestial.git\n' >"$T/workspace.yaml"
  awk '/^```yaml$/ && !seen { seen = 1; on = 1; next } on && /^```$/ { exit } on' \
    "$CEL_ROOT/docs/pipelines.md" >"$T/.cel/pipelines/celestial.yaml"
  grep -qx 'pipeline: celestial' "$T/.cel/pipelines/celestial.yaml" || { echo "the example was not found in docs/pipelines.md"; return 1; }
  mkdir -p "$XDG_DATA_HOME/cel/shared" && printf '%s\n' 'version: 1' 'agents:' '  - name: reviewer' '    kind: reviewer' '  - name: qa' '    kind: qa' '    focus: browser' > "$XDG_DATA_HOME/cel/shared/agents.yaml"
  local h=4f2a9c1e0b7d3a5f6c8e9d0a1b2c3d4e5f607182
  {
    _pa_pr celestial 461
    _pa_pr celestial 462 "{\"headRefOid\": \"$h\", \"headRefName\": \"step-times\", \"title\": \"Say how long each step took\"}"
  } | jq -sc . >"$FORGE_DIR/celestial.json" || return 1
  jq -n --arg h "$h" '{"celestial#462": {verdict: "changes", by: "celestial-pr-462-review", note: "a running step is not tested", head: $h, at: "2026-12-09T01:00:00Z"}}' \
    >"$T/.cel/solo-reviews.json"
  local out rc=0 id st page
  out="$(_pa celestial 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { printf '%s\n' "$out" >&2; return 1; }
  assert_contains "$out" "celestial: 2 adopted, 0 already a run, 0 not adopted" || return 1
  id="$(_pa_run_of "$out" 'celestial#461')"
  assert_contains "$out" "celestial#461: adopted as run $id, at review: no review verdict is on record for its head" || return 1
  id="$(_pa_run_of "$out" 'celestial#462')"
  assert_contains "$out" "celestial#462: adopted as run $id, at implement: celestial-pr-462-review asked for changes at its head 4f2a9c1, and review's rule next[0] (verdict=changes) sends it back for round 2" || return 1
  st="$(cd "$T" && "$CEL_ROOT/bin/cel" pipeline run show celestial "$id" --json)" || return 1
  assert_eq "$(jq -c '[.problems, .at, .steps[1].rounds]' <<<"$st")" '[[],"implement",1]' || return 1
  # the page's record of it: its second jsonl block, with the pipeline cut
  # short as the page cuts it and the page's time
  page="$(awk '$0 == "```jsonl" { n++; if (n == 2) { on = 1; next } } on && /^```$/ { exit } on' "$CEL_ROOT/docs/pipelines.md")"
  [ -n "$page" ] || { echo "the adopted record was not found in docs/pipelines.md"; return 1; }
  assert_eq "$(sed -E 's/"at":"[^"]*"/"at":"2026-12-09T10:15:00+11:00"/; s/"pipeline":\{.*\},"start"/"pipeline":{...},"start"/' "$T/.cel/runs/celestial/$id/events.jsonl")" "$page" || return 1
  assert_contains "$(cd "$T" && "$CEL_ROOT/bin/cel" pipeline run show celestial "$id")" \
    "adopted from celestial#462 at its head 4f2a9c1 (review: changes; checks: not read): its first 11 events were written by cel pipeline adopt, and no step ran for them"
}
