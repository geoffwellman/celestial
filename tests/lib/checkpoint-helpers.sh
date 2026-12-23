# shellcheck shell=bash
# The checkpoint tests' shared fixtures and rules: every helper the three checkpoint test files
# (tests/checkpoint-*.test.sh) call, moved here unchanged from the old single file. A test file
# sources this first. Its definitions and top-level setup run once per test process, as they did.
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2

# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/checkpoint.sh"
for _l in registry solo manifest orphans box run memory; do source "$CEL_ROOT/lib/$_l.sh"; done # the libraries cel gc's bridge loads
source "$CEL_ROOT/tests/lib/outside-suite.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
# A land retires its PR's reviewer through cel gc retire-target; these
# fixtures own no reviewer (the real proof runs in gc-rex-reviewer-retirement).
_solo_retire_target() { printf '%s\n' '{"status":"absent","reason":"no_reviewer_for_pull_request"}'; return 4; }

# ---------------------------------------------------------------- the rules
# A diff, written the way git writes one. _ck_new adds a file with the given
# lines; _ck_mod changes one, each line already carrying its ' ', '+' or '-';
# _ck_del deletes one.
_ck_new() { # <path> <line>...
  local p="$1"; shift
  printf 'diff --git a/%s b/%s\nnew file mode 100644\nindex 0000000..1111111\n--- /dev/null\n+++ b/%s\n@@ -0,0 +1,%s @@\n' "$p" "$p" "$p" "$#"
  printf '+%s\n' "$@"
}
_ck_mod() { # <path> <prefixed line>...
  local p="$1"; shift
  printf 'diff --git a/%s b/%s\nindex 1111111..2222222 100644\n--- a/%s\n+++ b/%s\n@@ -1,%s +1,%s @@\n' "$p" "$p" "$p" "$p" "$#" "$#"
  printf '%s\n' "$@"
}
_ck_del() { # <path> <line>...
  local p="$1"; shift
  printf 'diff --git a/%s b/%s\ndeleted file mode 100644\nindex 1111111..0000000\n--- a/%s\n+++ /dev/null\n@@ -1,%s +0,0 @@\n' "$p" "$p" "$p" "$#"
  printf -- '-%s\n' "$@"
}
_ck_ren() { # <from> <to> - a pure rename, as git -M writes one
  printf 'diff --git a/%s b/%s\nsimilarity index 100%%\nrename from %s\nrename to %s\n' "$1" "$2" "$1" "$2"
}
# The call on a diff. Facts default to a land's: own PR, green, approved.
_ck_eval() { # <diff> [facts] [overlay] [repo_rules] [base_files JSON] [test_symbols JSON] [max bytes: the cut]
  jq -n --arg d "$1" --argjson f "${2:-{\}}" --argjson o "${3:-null}" --argjson r "${4:-null}" --argjson b "${5:-[]}" \
    --argjson s "${6:-null}" --argjson m "${7:-null}" '
    {diff: $d, max: $m, base_files: $b, overlay: $o, repo_rules: $r,
     facts: ({author_kind: "own", checks: "green", approval: "approved", qa: "none", afk: false} + $f)}
    + (if $s == null then {} else {test_symbols: $s} end)' \
    | python3 "$CEL_ROOT/tools/checkpoint/checkpoint.py" evaluate
}
_floor_of() { jq -r --arg c "$2" '[.floors[] | select(.case == $c) | .floor] | first // "none"' <<<"$1"; }

# CONTENT FLOORS DO NOT READ A MACHINE-WRITTEN FILE BESIDE ITS OWN BUILD'S
# SOURCE. What a bundler writes below a dist/ directory, a minified file, a
# source map and a lockfile are not the change's own lines - when the same
# change also changes a source file of the same build: a code file of the
# folder that holds the dist/, the lockfile's manifest, a code file beside a
# minified file. The live case: a rebuilt bundle beside the source change
# that rebuilt it, one of whose very long lines held a library's
# console.error and, far along it, the word email. A machine-written file
# with no such source in the change is read in full, as r1 read it: a doc is
# not its source, and neither is another app's code.
_ck_bundle_line() { # a minified line: a logging call and a personal field's name, far apart
  local pad; pad="$(printf 'var a%d=Object.create;' {1..150})"
  printf '%sfunction r(e){console.error(e)}%svar t={email:"email",tel:"tel"};%s' "$pad" "$pad" "$pad"
}
_ck_touch() { _ck_mod "$1" ' one' '+two' ' three'; } # <path> - a change to a file, with nothing a line case reads
_CK_BUNDLE=web/app/dist/assets/index-AbC123.js
_CK_SDK_LOCK='    "resolved": "https://registry.npmjs.org/stripe/-/stripe-14.0.0.tgz",'

# UNTESTED-AREA KNOWS A CRATE'S INTEGRATION TESTS AND THE CHANGE'S OWN TESTS.
# The live case: a change to src/cli.rs and src/secret.rs of one Rust crate
# that added the crate's tests/check.rs and the repository's suite for it,
# tests/pipeline.test.sh, was told no test names either file.
_CK_CRATES='["rust/Cargo.toml","rust/crates/widget-pipeline/Cargo.toml","rust/crates/widget-pipeline/src/cli.rs","rust/crates/widget-pipeline/src/secret.rs","rust/crates/widget-queue/Cargo.toml","rust/crates/widget-queue/src/lib.rs"]'
_ck_crate_src() { # the live case's source change: two files of one crate
  _ck_mod rust/crates/widget-pipeline/src/cli.rs ' fn main() {' '+    check();' ' }'
  _ck_mod rust/crates/widget-pipeline/src/secret.rs ' fn key() {' '+    read();' ' }'
}
_ck_crate_it() { _ck_new rust/crates/widget-pipeline/tests/check.rs '#[test]' 'fn checks_a_pipeline() { assert!(run().is_ok()); }'; }
_ck_crate_suite() { _ck_new tests/pipeline.test.sh 'test_pipeline_check_refuses_a_bad_file() {' '  assert_eq "$(check bad.yaml)" refused' '}'; }
_ck_untested() { jq -r '[.process[] | select(.signal == "untested-area") | .detail] | first // "none"' <<<"$1"; }

# ----------------------------------------------------- the record and land
# THE BASE REPOS, BUILT ONCE PER RUN. Every PR fixture starts from the same two repos - a bare origin and a work checkout on
# main with one base commit - and building them cost a test some seconds of git. The first test of the run builds them into
# $TMPDIR/ck-base, then renames the folder into place (a rename that loses a race is dropped: the winner's copy is the same);
# each test copies that folder read-only-in-spirit: it only ever copies from it, never writes to it.
_ck_base_into() { # <test folder> - origin.git and work, copied from the run's base
  local b="$TMPDIR/ck-base" tmp
  if [ ! -d "$b" ]; then
    tmp="$(mktemp -d "$TMPDIR/ck-base.XXXXXX")" || return 1
    git init -q --bare "$tmp/origin.git"
    git init -q -b main "$tmp/work"
    git -C "$tmp/work" config user.email t@example.com; git -C "$tmp/work" config user.name t
    mkdir -p "$tmp/work/src" "$tmp/work/tests" "$tmp/work/checks" "$tmp/work/.cel/checkpoint"
    printf 'export const app = 1;\n' > "$tmp/work/src/app.ts"
    printf 'it("app", () => { expect(app).toBe(1); });\n' > "$tmp/work/tests/app.test.ts"
    printf 'export function checkApp() { expect(app).toBe(1); }\n' > "$tmp/work/tests/helpers.ts"
    printf 'test_app() {\n  assert_eq 1 1\n}\n' > "$tmp/work/checks/app.sh"
    printf '{"tests": ["checks/**"]}\n' > "$tmp/work/.cel/checkpoint/rules.json"
    git -C "$tmp/work" add -A; git -C "$tmp/work" commit -qm base
    git -C "$tmp/work" push -q "$tmp/origin.git" main
    mv -T "$tmp" "$b" 2>/dev/null || rm -rf "$tmp"
  fi
  cp -a "$b/origin.git" "$1/origin.git" && cp -a "$b/work" "$1/work"
}
# A workspace whose widget repo is a real git checkout: origin is a bare repo
# serving main and refs/pull/7/head. GitHub is a stub (as in solo.test.sh).
_ck_git_ws() { # [file content for the PR's change: path=line ...]
  T="$(mktemp -d)"; cp "$CEL_ROOT/tests/fixtures/ws-products/workspace.yaml" "$T/"
  mkdir -p "$T/repos" "$T/.cel"
  sed -i 's/merge: humans-only/merge: self/' "$T/workspace.yaml"
  ( cd "$T" && cmd_mode bundle solo --no-restart ) >/dev/null
  local W="$T/work" kv
  _ck_base_into "$T"
  git -C "$W" checkout -qb feature
  for kv in "$@"; do
    case "$kv" in
      -*) git -C "$W" rm -q "${kv#-}" ;;
      *) mkdir -p "$W/$(dirname "${kv%%=*}")"; printf '%s\n' "${kv#*=}" > "$W/${kv%%=*}" ;;
    esac
  done
  git -C "$W" add -A; git -C "$W" commit -qm change
  git -C "$W" push -q "$T/origin.git" feature:refs/pull/7/head
  git clone -q "$T/origin.git" "$T/repos/widget"
  git clone -q "$T/origin.git" "$T/repos/gadget" 2>/dev/null
  _nd_explainer
  _ck_stub "$(git -C "$W" rev-parse feature)"
}
_ck_push() { # <path=line>... - a new commit on the PR; moves the stub's head
  local W="$T/work" kv
  for kv in "$@"; do printf '%s\n' "${kv#*=}" > "$W/${kv%%=*}"; done
  git -C "$W" add -A; git -C "$W" commit -qm more
  git -C "$W" push -qf "$T/origin.git" feature:refs/pull/7/head
  export STUB_HEAD; STUB_HEAD="$(git -C "$W" rev-parse feature)"
}
_ck_stub() { # <head>
  GH_LOG="$T/gh.log"; : > "$GH_LOG"
  export STUB_HEAD="$1"
  cat > "$T/gh" <<EOF
#!/usr/bin/env bash
echo "\$@" >> "$GH_LOG"
case "\$1 \$2" in
  "api user") echo fleetbot;;
  "pr view")  echo '{"number":7,"author":{"login":"fleetbot"},"reviewDecision":"","reviews":'"\${STUB_REVIEWS:-[]}"',"isDraft":false,"mergeable":"MERGEABLE","state":"'"\${STUB_STATE:-OPEN}"'","mergedAt":"'"\${STUB_MERGED_AT:-}"'","headRefOid":"'"\$STUB_HEAD"'","headRefName":"'"\${STUB_BRANCH:-feature}"'","baseRefName":"main","statusCheckRollup":[{"name":"suite","conclusion":"SUCCESS"}]}';;
  "pr merge") echo merged >> "$T/merged";;
  "pr comment") echo "https://github.com/someone/widget/pull/7#issuecomment-1";;
  "run list") echo '[]';;
  *) case "\$2" in
       */protection) echo '{"required_status_checks":{"contexts":["suite"]}}';;
       */rules/branches/*) printf '[[]]';;
       */pulls/*/files) printf '[[]]';;
       *) echo '{}';;
     esac;;
esac
EOF
  chmod +x "$T/gh"; export GH="$T/gh"
}
_ck_land() { ( cd "$T" && cmd_solo_land "$@" ); }
_ck_review() { ( cd "$T" && cmd_solo_review "$@" ); }
_ck_records() { jq -c . "$T/.cel/checkpoint/bundle.jsonl" 2>/dev/null; }
# THE MARKS SAY EVERY CALL WAS LAST TRIED A DAY AGO: a known outcome is read again once its last try is old enough, so a test that
# expects the next run to read a call again ages the marks first.
_ck_age_marks() { local f="$T/.cel/checkpoint/.labels-checked.json"; jq -c 'map_values(. - 86400)' "$f" > "$f.tmp" && mv "$f.tmp" "$f"; }

# ------------------------------------------------- the PR's run (pipelines)
# A run of widget#7 in product bundle, as the run engine writes one: the
# change made at <head>, then at review (not started), or further - review
# returned approved with scope_drift <drift> and its verdict at <head>, QA
# returned <outcome> with its verdict at <head>.
_ck_run() { # <head> review|qa [drift] [outcome]
  CK_RUN=261209-100000-a1b2
  mkdir -p "$T/.cel/runs/bundle/$CK_RUN" || return 1
  jq -cn --arg h "$1" --arg upto "$2" --arg d "${3:-none}" --arg o "${4:-pass}" '
    def at: "2026-12-09T10:00:00+00:00";
    {pipeline: "bundle", version: 1, start: ["owner"], limits: {budget_usd: 5, active_time: "2h", back_edges: 3},
     steps: [
       {id: "implement", kind: "agent", lifespan: "long-lived", owner: "product-agent",
        takes: {request: "text"}, returns: {pr: "pr", head: "sha"}},
       {id: "review", kind: "agent", lifespan: "long-lived", owner: "product-agent",
        takes: {pr: "pr", head: "sha"},
        returns: {verdict: "approved|changes", scope_drift: "none|scope|size|non_convergence"},
        next: [{if: "verdict=changes", to: "implement"}]},
       {id: "qa", kind: "agent", lifespan: "long-lived", owner: "product-agent",
        takes: {head: "sha"}, returns: {outcome: "pass|fail|untraceable"}},
       {id: "land", kind: "script", run: "cel pr land {pr}", takes: {pr: "pr"}}]} as $p
    | [{event: "run_created", by: "owner", pipeline: $p, start: "owner", input: {request: "Change 7"}},
       {event: "step_started", by: "steward", step: "implement"},
       {event: "step_returned", by: "steward", step: "implement", handover: {pr: "widget#7", head: $h}},
       {event: "moved", by: "steward", from: "implement", to: "review"}]
      + (if $upto == "qa" then
       [{event: "step_started", by: "steward", step: "review"},
        {event: "step_returned", by: "steward", step: "review", handover: {verdict: "approved", scope_drift: $d}},
        {event: "verdict", by: "widget-pr-7-review", step: "review", verdict: "approved", head: $h, scope_drift: $d},
        {event: "moved", by: "steward", from: "review", to: "qa"},
        {event: "step_started", by: "steward", step: "qa"},
        {event: "step_returned", by: "steward", step: "qa", handover: {outcome: $o}},
        {event: "verdict", by: "bundle-orch", step: "qa", verdict: $o, head: $h}] else [] end)
    | to_entries[] | {seq: (.key + 1), at: at} + .value' >"$T/.cel/runs/bundle/$CK_RUN/events.jsonl"
}
_ck_run_show() { ( cd "$T" && "$CEL_ROOT/bin/cel" pipeline run show bundle "$CK_RUN" --json ); }

# THE LAND STEP HAS A TIME BUDGET. A rules run that sleeps is ended at the
# budget; the land merges, the record says the step timed out, and nothing
# the step started outlives it.
_ck_slow_python() { # <seconds> - python3 that sleeps when it runs the checkpoint's rules
  mkdir -p "$T/slowbin"
  local real; real="$(command -v python3)"
  cat > "$T/slowbin/python3" <<EOF
#!/usr/bin/env bash
case " \$* " in *tools/checkpoint/checkpoint.py*) sleep $1; exit 0 ;; esac
exec "$real" "\$@"
EOF
  chmod +x "$T/slowbin/python3"
}

# THE LIVE SHAPE, ON THE RECORD AND ON THE LAND: a rebuilt dist bundle of about 9 KB, listed before the sources it was
# built from, past a small cap. The sources are read, the bundle is skipped, nothing is unscanned, and the counts are the whole
# change's: three files, one of them code.
_ck_shape_read() { # the call on the record, read in full and counted from the whole change
  assert_eq "$(_floor_of "$(_ck_records)" privacy-logs)" none || return 1
  assert_eq "$(_floor_of "$(_ck_records)" unscanned)" none || return 1
  assert_eq "$(_ck_records | jq -c '[.signals.files, .signals.code_files, .machine_written.skipped]')" '[3,1,1]' || return 1
}
# No python3 or no jq: no call, a warning, and the step still returns 0 - the
# land goes on. (A land needs both for its own checks, so the step is run here
# as `cel pr land` runs it.)
_ck_path_without() { # <tool>... -> a PATH with every command but these
  local d="$T/path-without" p f n
  mkdir -p "$d"
  local -a dirs; IFS=: read -r -a dirs <<<"$PATH"
  for p in "${dirs[@]}"; do
    [ -d "$p" ] || continue
    for f in "$p"/*; do
      n="${f##*/}"
      [ -x "$f" ] && [ ! -e "$d/$n" ] || continue
      case " $* " in *" $n "*) continue ;; esac
      ln -s "$f" "$d/$n"
    done
  done
  printf '%s' "$d"
}

# ------------------------------------------------- labels (factory plan 3.5)
source "$CEL_ROOT/lib/decide.sh"
_lb() { python3 "$CEL_ROOT/tools/checkpoint/labels.py" "$@"; }
source "$CEL_ROOT/tests/lib/checkpoint-card.sh"
# The outcome of a call at head h1, called at 10:00, for a PR in <state>.
_lb_outcome() { # <pr JSON> [reviews] [verdict] [revert] [now]
  jq -n --argjson pr "$1" --argjson rv "${2:-[]}" --argjson v "${3:-null}" --argjson r "${4:-null}" \
    --arg now "${5:-2026-12-01T00:00:00Z}" \
    '{call: {head: "h1", at: "2026-11-01T10:00:00Z"}, pr: $pr, reviews: $rv, verdict: $v, revert: $r, now: $now}' | _lb outcome
}

# A workspace whose record already holds calls and final outcomes (written as
# the labelling step writes them), its mailbox in $T/inbox, and a forge that
# answers nothing.
_lb_at() { TZ=UTC date -d "@$(date -d "$(date -d "-$1 days" +%F) 12:00" +%s)" +%Y-%m-%dT%H:%M:%SZ; } # <days ago> -> local noon, UTC
_lb_ws() {
  T="$(mktemp -d)"; cp "$CEL_ROOT/tests/fixtures/ws-products/workspace.yaml" "$T/"
  mkdir -p "$T/.cel/checkpoint" "$T/inbox" "$T/repos"
  export CEL_INBOX_DIR="$T/inbox"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$T/gh"; chmod +x "$T/gh"; export GH="$T/gh"
  _nd_explainer
}
_lb_call() { # <product> <repo> <pr> <head> <days ago> <call> <outcome|outcome~ (landed, not final yet)|-> [floor case]
  local f="$T/.cel/checkpoint/$1.jsonl" at; at="$(_lb_at "$5")"
  jq -nc --arg r "$2" --argjson n "$3" --arg h "$4" --arg at "$at" --arg c "$6" --arg fl "${8:-}" --arg base "$(_nd_base)" '
    {kind: "call", id: "\($r)#\($n)@\($h)", at: $at, repo: $r, pr: $n, head: $h, base: "main", base_sha: $base, call: $c,
     score: 30, floors: (if $fl == "" then [] else [{case: $fl, floor: "ask"}] end), mode: "record", rules: "r5"}' >> "$f"
  [ "$7" = - ] || jq -nc --arg r "$2" --argjson n "$3" --arg h "$4" --arg o "${7%\~}" --argjson final "$([ "${7%\~}" = "$7" ] && echo true || echo false)" \
    --arg at "$at" '
    {kind: "outcome", id: "\($r)#\($n)@\($h)", repo: $r, pr: $n, head: $h, at: "2026-12-01T00:00:00Z",
     outcome: $o, happened: ({land: "landed unchanged", ask: "landed after changes", block: "closed"}[$o]),
     final: $final, evidence: [], merged_at: (if $final then null else $at end), merged_head: (if $final then null else $h end)}' >> "$f"
}
_lb_decisions() { [ -f "$T/inbox/bundled.jsonl" ] || { echo '[]'; return 0; }; jq -sc '[.[] | select(.kind == "decision")]' "$T/inbox/bundled.jsonl"; }

_lb_cards() { jq -c 'select(.kind == "card")' "$T/.cel/checkpoint/$1.jsonl"; }

# A CARD FILED BEFORE THIS RELEASE, with the calls <pr>... on it, as the daily
# card filed them: its decision (open, with its old options) and its card line.
# Prints the card's id. Each call's outcome is the one it has so far.
_lb_legacy() { # <product> <pr>...
  local product="$1"; shift
  local f="$T/.cel/checkpoint/$product.jsonl" title id calls
  title="Risk check review, 8 Dec: $# $product PRs"
  calls="$(jq -sc --argjson prs "$(printf '%s\n' "$@" | jq -sc .)" '
    (map(select(.kind == "outcome")) | INDEX(.id)) as $o
    | [.[] | select(.kind == "call" and ((.pr as $p | $prs | index($p)) != null))
       | {id, repo, pr, head, outcome: ($o[.id].outcome // null), happened: ($o[.id].happened // null)}]' "$f")"
  id="$(_decide_locked bundled _decide_ask_write bundled checkpoint "$title" "$(jq -nc --arg t "$title" '
    {title: $t, recommended: 1, context: "the old context", blocks: "", asker: "checkpoint", message: $t, prs: [], topic: "owner",
     options: [{label: "Yes, all fine", tradeoff: "", effect: "each call takes its outcome"},
               {label: "Skip this card", tradeoff: "", effect: "nothing is learned"}],
     happened: "old happened", choice: "old choice", if_ignored: "old", group_key: "checkpoint-labels:bundle"}')" 2>/dev/null)"
  jq -nc --arg id "$id" --arg t "$title" --argjson calls "$calls" \
    '{kind: "card", id: $id, day: "2026-12-08", at: "2026-12-08T08:00:00Z", workspace: "bundled", product: "bundle", title: $t, calls: $calls}' >> "$f"
  printf '%s' "$id"
}

# AN ANSWER LABELS ONLY WHAT IT SAYS. The first option ("Yes, all fine", and
# "Confirm all" on a card from before) labels every
# call with its prefilled outcome; typed text labels only the calls it names,
# with the label it clearly gives each - unless it confirms the rest:
# "confirm" alone or followed by "all", a comma or "except", with no negation
# in that clause ("confirm nothing, they are all wrong" confirms nothing). A
# negated label ("should not be land", "isn't land", "not land or ask") is
# never that label; a named call left without a clear one is unclear.
_lb_answer() { # <answer text> -> "<id>=<label> ..." | unclear: <ids>
  jq -n --arg a "$1" '{answer: $a, calls: [
      {id: "w#1@a", repo: "w", pr: 1, head: "a", outcome: "land"},
      {id: "w#2@b", repo: "w", pr: 2, head: "b", outcome: "land"},
      {id: "w#3@c", repo: "w", pr: 3, head: "c", outcome: "block"}]}' | _lb answer \
    | jq -r '([.labels[] | "\(.id | split("@")[0])=\(.label)"] | join(" ")) + " | unclear: " + (.unclear | join(","))'
}

# ------------------------------------------- next-day cards and relabels
# A fixed clock: the labelling step's now is CEL_CHECKPOINT_NOW (honoured
# only under the suite), in UTC, so "today" is the same day wherever this
# runs. Calls and outcomes are written as the record step and the outcome
# step write them.
_nd_ws() { _lb_ws; export TZ=UTC; _nd_clock 2026-12-08T09:00:00Z; }
_nd_clock() { export CEL_CHECKPOINT_NOW; CEL_CHECKPOINT_NOW="$(date -u -d "$1" +%s)"; } # <date -d time>
_nd_id() { printf 'widget#%s@%s' "$1" "$(_nd_head "$1")"; }
# THE WIDGET CHECKOUT THE CARDS' EXPLANATIONS READ THEIR DIFFS FROM: a base commit on main,
# and one commit on it per PR number (_nd_head), each with a file of its own. A call names
# its PR's real commit, so the diff an explanation reads is the one the call judged.
_nd_repo() {
  local r="$T/repos/widget"
  [ -d "$r/.git" ] && return 0
  git init -q -b main "$r" && git -C "$r" config user.email t@example.com && git -C "$r" config user.name t \
    && printf 'export const app = 1;\n' > "$r/app.ts" && git -C "$r" add -A \
    && GIT_AUTHOR_DATE=1970-01-01T00:00:00Z GIT_COMMITTER_DATE=1970-01-01T00:00:00Z git -C "$r" commit -qm base
}
_nd_base() { _nd_repo; git -C "$T/repos/widget" rev-parse main; }
_nd_head() { # <pr> -> the commit that is that PR's head: the base plus one file (and the _nd_add_file files), the same id each time
  # The id is a pure function of the base and the PR's files, so it is kept per PR under a key of those files: a call that
  # finds the same files reads it back instead of rebuilding the commit (six git processes a call, hundreds a test).
  local r="$T/repos/widget" blob tree idx="$T/index-pr-$1" f key cf sha
  _nd_repo
  key="$({ ls -1 "$T/extra/$1" 2>/dev/null; cat "$T"/extra/"$1"/* 2>/dev/null; } | cksum | tr ' ' _)"
  cf="$T/heads/$1.$key"
  if [ -s "$cf" ]; then cat "$cf"; return 0; fi
  sha="$(_nd_head_build "$1")" || return 1
  mkdir -p "$T/heads" && printf '%s\n' "$sha" > "$cf"
  printf '%s\n' "$sha"
}
_nd_head_build() { # <pr> -> the commit id _nd_head keeps
  local r="$T/repos/widget" blob tree idx="$T/index-pr-$1" f
  GIT_INDEX_FILE="$idx" git -C "$r" read-tree "$(_nd_base)" \
    && blob="$(printf 'pr %s\n' "$1" | git -C "$r" hash-object -w --stdin)" \
    && GIT_INDEX_FILE="$idx" git -C "$r" update-index --add --cacheinfo "100644,$blob,pr-$1.txt" || return 1
  for f in "$T"/extra/"$1"/*; do
    [ -f "$f" ] || continue
    blob="$(git -C "$r" hash-object -w "$f")" || return 1
    GIT_INDEX_FILE="$idx" git -C "$r" update-index --add --cacheinfo "100644,$blob,$(basename "$f" | sed 's#__#/#g')" || return 1
  done
  tree="$(GIT_INDEX_FILE="$idx" git -C "$r" write-tree)" && rm -f "$idx" \
    && GIT_AUTHOR_DATE=1970-01-01T00:00:00Z GIT_COMMITTER_DATE=1970-01-01T00:00:00Z git -C "$r" commit-tree "$tree" -p "$(_nd_base)" -m "pr $1"
}
# A file the PR adds at its head (_nd_head): <pr> <path> <content>; a "/" in the path is kept as "__" in the file's name.
_nd_add_file() { mkdir -p "$T/extra/$1" && printf '%s' "$3" > "$T/extra/$1/$(printf '%s' "$2" | sed 's#/#__#g')"; }
# THE EXPLANATION MODEL, STUBBED (CEL_CHECKPOINT_EXPLAIN_POST): each request is logged after a
# "--request--" line and answered with $T/explain.answer; <down> makes every request fail.
_nd_explainer() { # [down]
  printf '#!/usr/bin/env bash\necho "--request--" >> "%s"\ncat >> "%s"\necho >> "%s"\n%s\ncat "%s"\n' \
    "$T/explain.log" "$T/explain.log" "$T/explain.log" "${1:+exit 1}" "$T/explain.answer" > "$T/explain"
  chmod +x "$T/explain"; export CEL_CHECKPOINT_EXPLAIN_POST="$T/explain"
  [ -f "$T/explain.answer" ] || _nd_explain_answer '{"explanation": "The change adds a dark colour scheme to the settings page.", "touches": []}'
}
# THE ANSWER THE EXPLANATION MODEL GIVES: <the explanation JSON the model writes>, in the completions shape
_nd_explain_answer() { jq -nc --arg c "$1" '{choices: [{message: {content: $c}}]}' > "$T/explain.answer"; }
_nd_call() { # <pr> <called at> <call>
  jq -nc --argjson pr "$1" --arg id "$(_nd_id "$1")" --arg at "$2" --arg c "$3" --arg base "$(_nd_base)" '
    {kind: "call", id: $id, at: $at, repo: "widget", pr: $pr, head: ($id | split("@")[1]), base: "main", base_sha: $base, call: $c,
     score: 20, floors: [], mode: "record", rules: "r5"}' >> "$T/.cel/checkpoint/bundle.jsonl"
}
# THE CALLS' EXPLANATIONS AS AN EARLIER RUN KEPT THEM: one explanation line per call in the record, so a run
# with no time left for the model still files the cards whose explanations it already has.
_nd_seed_explanations() {
  jq -c 'select(.kind == "call") | {kind: "explanation", v: 2, id, repo, pr, head, at: "2026-12-07T00:00:00Z",
    explanation: "Adds a dark colour scheme.", touches: [], model: "deepseek/deepseek-v4.1-flash"}' \
    "$T/.cel/checkpoint/bundle.jsonl" > "$T/seed.tmp" && cat "$T/seed.tmp" >> "$T/.cel/checkpoint/bundle.jsonl"
}
_nd_outcome() { # <pr> <outcome> <happened> <final> [merged at]
  jq -nc --argjson pr "$1" --arg id "$(_nd_id "$1")" --arg o "$2" --arg h "$3" --argjson f "$4" --arg m "${5:-}" '
    {kind: "outcome", id: $id, repo: "widget", pr: $pr, head: ($id | split("@")[1]), at: "2026-12-08T00:00:00Z",
     outcome: $o, happened: $h, final: $f, evidence: [], merged_at: (if $m == "" then null else $m end),
     merged_head: (if $m == "" then null else ($id | split("@")[1]) end)}' >> "$T/.cel/checkpoint/bundle.jsonl"
}
_nd_answer() { # <option number | text> - the owner answers the newest card, from the dashboard
  local free=1; case "$1" in *[!0-9]*) ;; *) free=0 ;; esac
  _decide_answer_record "$(_decide_find "$(_lb_cards bundle | tail -n 1 | jq -r .id)")" geoff "$free" "$1" "" '{"via":"dashboard"}' >/dev/null 2>&1
}
_nd_labels() { jq -r 'select(.kind == "label") | "\(.pr) \(.label)"' "$T/.cel/checkpoint/bundle.jsonl" | paste -sd,; }

# ------------------------------------------- the gate (factory plan 3.6)
# A product's record, written call by call, each <hours> before $GT_NOW; and
# gate.py's answer on it - the one computation the CLI and the dashboard read.
_gt_ws() { _lb_ws; GT_F="$T/.cel/checkpoint/bundle.jsonl"; GT_NOW="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; }
_gt_at() { date -u -d "@$(( $(date -u -d "$GT_NOW" +%s) - $1 * 3600 ))" +%Y-%m-%dT%H:%M:%SZ; } # <hours ago>
_gt_id() { printf 'widget#%s@%040d' "$1" "$1"; }
_gt_call() { # <pr> <call> <hours ago> [floor case] [JSON merged over the call]
  jq -nc --argjson pr "$1" --arg id "$(_gt_id "$1")" --arg c "$2" --arg at "$(_gt_at "$3")" --arg fl "${4:-}" --argjson x "${5:-{\}}" '
    {kind: "call", id: $id, at: $at, repo: "widget", pr: $pr, head: ($id | split("@")[1]), call: $c, score: 10,
     floors: (if $fl == "" then [] else [{case: $fl, floor: "ask"}] end), rules: "r5", mode: "record", overlay: true} + $x' >> "$GT_F"
}
_gt_label() { jq -nc --arg id "$(_gt_id "$1")" --arg l "$2" '{kind: "label", id: $id, label: $l, by: "owner", via: "shell"}' >> "$GT_F"; }
_gt() { python3 "$CEL_ROOT/tools/checkpoint/gate.py" gate --now "$GT_NOW" "$GT_F" | jq -c '.[0]'; }
# matches, score-decided caught, correct blocks, unsafe misses, cautious
# misses in the last 50, floor-caught, labelled - all since the last reset
_gt_nums() { _gt | jq -r '.gate | "\(.matches) \(.score_decided_caught) \(.correct_blocks) \(.unsafe_misses) \(.cautious_misses_last_50) \(.floor_caught) \(.labelled)"'; }

# A call as evaluate() records it, with the signals a replay remakes it
# from: <lines> changed lines, <code> code files, nothing else. Under r5,
# 500 lines and a code file score 25 (ask); 10 lines and none score 0 (land).
_gt_signed() { # <pr> <call> <hours ago> <changed lines> <code files> [rules]
  _gt_call "$1" "$2" "$3" "" "$(jq -nc --argjson l "$4" --argjson c "$5" --arg r "${6:-r5}" '{rules: $r, points: [], process: [],
    signals: {files: 1, changed_lines: $l, code_files: $c, ui_files: 0, t2_cases: [], reverted_files: []},
    gates: {checks: "green", approval: "approved", qa: "none"}, t0: {mode: "ask", cases: []}}')"
}
_gt_replay() { # <rules JSON over the installed ones> [now]
  printf '%s' "$1" > "$T/rules.json"
  python3 "$CEL_ROOT/tools/checkpoint/gate.py" replay --now "${2:-$GT_NOW}" --rules "$T/rules.json" "$GT_F"
}

# A REPLAY READS A RECORDED CALL AGAIN AS FAR AS ITS RECORD CAN SAY (r2). A
# record keeps each floor's evidence, the file and what was seen there, so a
# floor no piece of whose evidence the installed rules would take is dropped
# before the call is remade: r1's money-invoices on a sandbox's receipt, and
# r1's privacy-logs read from a built bundle when the record itself names a
# source file of the same build: a code file of the bundle's app that it
# lists as untested, or in a floor's evidence. A count of code files proves
# nothing, and neither does another app's file, a doc, or (the product's
# overlay may call it a test) a file named only in evidence when the product
# has an overlay: such a record keeps its floor, since r2 would have read
# the bundle. A floor with any evidence these rules still take stays; so do
# a path the overlay named, a literal secret wherever it was written, and a
# floor whose evidence list is full (20, so there may have been more). An r1
# call you labelled ask that r2 would have landed is an unsafe miss, and the
# replay finds it.
_gt_floored() { # <pr> <call> <hours ago> <case> <floor> <evidence JSON> [JSON over the call] - a call as r1 recorded it, with one floor
  _gt_call "$1" "$2" "$3" "" "$(jq -nc --arg c "$4" --arg f "$5" --argjson e "$6" --argjson x "${7:-{\}}" '{rules: "r1",
    floors: [{case: $c, floor: $f, decide_first: false, evidence: $e}], points: [], process: [],
    signals: {files: 2, changed_lines: 10, code_files: 1, ui_files: 0, t2_cases: [], reverted_files: []},
    gates: {checks: "green", approval: "approved", qa: "none"}, t0: {mode: "ask", cases: []}} + $x')"
}

# AN R2 CALL KEEPS WHAT UNTESTED-AREA READ, AND A REPLAY DECIDES IT AGAIN.
# The record's `tested` holds each changed file some test clears, with every
# ground that holds (name, crate, module), and the change's own test files
# that were counted. So a call that was land because the change added a test
# to its module's suite says so in its record; replayed under rules that no
# longer count that ground it fires untested-area and is ask; and labelled
# ask it is an unsafe miss, which a replay under rules that keep the ground
# finds. A call made under r1 has no `tested`: its untested files replay as
# recorded. And where a call cleared more files than its record lists, a
# replay under rules that count fewer grounds keeps the signal.
_gt_stored() { # <pr> <hours ago> <evaluate's call> - the call as the record keeps it
  jq -c --argjson pr "$1" --arg id "$(_gt_id "$1")" --arg at "$(_gt_at "$2")" \
    '{kind: "call", id: $id, at: $at, repo: "widget", pr: $pr, head: ($id | split("@")[1]), mode: "record"} + .' <<<"$3" >> "$GT_F"
}

# ---------------------------------------------- risk cards: outcomes and asks
# A call as the record step writes it, with its floors and the PR's own title
# and first line given: <pr> <called at> <call> [floors] [t2 cases] [title]
# [first line].
_rk_call() { # <pr> <called at> <call> [floors] [t2 cases] [title] [first line] [ui files]
  local id; id="$(_nd_id "$1")"
  jq -nc --argjson pr "$1" --arg id "$id" --arg at "$2" --arg c "$3" --argjson f "${4:-[]}" --argjson t "${5:-[]}" \
    --arg title "${6:-}" --arg summary "${7:-}" --argjson ui "${8:-0}" --arg base "$(_nd_base)" '
    {kind: "call", id: $id, at: $at, repo: "widget", pr: $pr, head: ($id | split("@")[1]), base: "main", base_sha: $base, call: $c,
     title: $title, summary: $summary, score: 65, floors: $f, points: [], process: [],
     signals: {files: 2, changed_lines: 40, code_files: 1, ui_files: $ui, t2_cases: $t, case_evidence: {}},
     mode: "record", rules: "r5", overlay: true}' >> "$T/.cel/checkpoint/bundle.jsonl"
}
# One floor with one line of evidence: <case> <ask|block> <file> <line> <matched text>
_rk_floor() {
  jq -nc --arg c "$1" --arg f "$2" --arg file "$3" --argjson line "$4" --arg m "$5" '
    {case: $c, group: "x", title: $c, tier: "T1", floor: $f, decide_first: false,
     evidence: [{file: $file, what: ("adds " + $m + ": a line"), line: $line, match: $m}]}'
}

# ------------------------------------- risk cards filled in on a later run
# A git checkout of the PR's change (as _ck_git_ws), with the inbox and the clock
# the labelling step reads.
_bk_git_ws() { # [path=line...]
  _ck_git_ws "$@"
  export CEL_INBOX_DIR="$T/inbox" TZ=UTC; mkdir -p "$CEL_INBOX_DIR"; _nd_clock 2026-12-08T09:00:00Z
}
# A gh stub whose `pr list` answers <JSON> and which fails every other read; every
# call is logged in gh.log. The forge as a card's titles see it.
_bk_gh_list() { # <pr list JSON>
  printf '%s' "$1" > "$T/pr-list.json"
  printf '#!/usr/bin/env bash\necho "$@" >> "%s"\n[ "$1 $2" = "pr list" ] && { cat "%s"; exit 0; }\nexit 1\n' \
    "$T/gh.log" "$T/pr-list.json" > "$T/gh"
  chmod +x "$T/gh"
}
# A gh stub whose `pr list` answers <list JSON> and whose `pr view` answers <view JSON> for any
# number; every other read fails. Every call is logged in gh.log.
_bk_gh_view() { # <pr list JSON> <pr view JSON>
  printf '%s' "$1" > "$T/pr-list.json"
  printf '%s' "$2" > "$T/pr-view.json"
  printf '#!/usr/bin/env bash\necho "$@" >> "%s"\n[ "$1 $2" = "pr list" ] && { cat "%s"; exit 0; }\n[ "$1 $2" = "pr view" ] && { cat "%s"; exit 0; }\nexit 1\n' \
    "$T/gh.log" "$T/pr-list.json" "$T/pr-view.json" > "$T/gh"
  chmod +x "$T/gh"
}
# The open questions of the checkpoint as they read now (decide's latest version).
_bk_open() { decide_all_json | jq -sc '[.[] | select(.asker == "checkpoint")]'; }
# The open question about one PR, from its text: <"widget#N "> -> the question or null.
_bk_card() { _bk_open | jq -c --arg p "$1" '[.[] | select(.happened | contains($p))] | .[0] // null'; }
# How many open questions say <text>.
_bk_count() { _bk_open | jq -r --arg s "$1" '[.[] | select(.happened | contains($s))] | length'; }
# The first line a PR's latest title record keeps, from the bundle: <pr> -> its text, "" for an empty
# description, or null when no read has kept the PR.
_bk_title_summary() { jq -rs --argjson pr "$1" '[.[] | select(.kind == "title" and .pr == $pr)] | last | .summary // null' "$T/.cel/checkpoint/bundle.jsonl"; }
# A call recorded before lines were kept, from one made now: its floors' evidence
# loses its line and matched text, and - when <head> is given - the call is moved to
# that head (the one it was made on, now gone from the forge). Its PR is then landed
# unchanged and final, as the outcome step would have written it.
_bk_old_record() { # <record file> [head]
  local f="$1" h="${2:-}" c
  jq -c --arg h "$h" 'if .kind != "call" then . else
      (if $h == "" then . else .head = $h | .id = "\(.repo)#\(.pr)@\($h)" end)
      | .floors |= map(.evidence |= map(del(.line, .match))) end' "$f" > "$f.tmp" && mv -f "$f.tmp" "$f" || return 1
  c="$(jq -c 'select(.kind == "call")' "$f" | head -n 1)"
  jq -nc --argjson c "$c" '{kind: "outcome", id: $c.id, repo: $c.repo, pr: $c.pr, head: $c.head,
    at: "2026-12-08T00:00:00Z", outcome: "land", happened: "landed unchanged", final: true, evidence: [],
    merged_at: "2026-12-07T12:00:00Z", merged_head: $c.head}' >> "$f"
  [ -z "$h" ] || jq -nc --argjson c "$c" '{kind: "explanation", v: 2, id: $c.id, at: "2026-12-07T00:00:00Z", explanation: "Adds a dark colour scheme.", touches: []}' >> "$f"
}

# A MODEL'S TOUCH IS ONE SHORT LINE, "file - why": the file whole, and the why cut at a clause or a word that fits, never
# ending on a joining word. "file: why" is read as "file - why". A touch with no file, and one already short, is kept as it is.
_pt_parse() { # <touch text> -> the touches an answer gives, as JSON
  local answer
  answer="$(jq -nc --arg w "$1" '{explanation: "The change adds a rate lookup.", touches: [{kind: "data", what: $w}]}')"
  jq -nc --arg a "$answer" '{answer: $a, row: {floors: [], signals: {}}}' \
    | python3 "$CEL_ROOT/tools/checkpoint/explain.py" parse | jq -c .touches
}
_pt_check() { # <touch text> -> status 0 when it is one line of at most 101 characters, ending at a word, not on a joining word
  local t="$1" last
  [ "${#t}" -le 101 ] || { echo "longer than 101: $t"; return 1; }
  case "$t" in *…) ;; *) return 0 ;; esac
  last="${t%…}"; last="${last##* }"
  case "$last" in and|or|the|of|to|with|each|a|an|in|on|at|by|for|from|that|which|its|is|are) echo "ends on a joining word: $t"; return 1 ;; esac
  return 0
}

# THE CARD RENDERS OF A RUN, LOGGED: each render of an open card appends its PR to $T/renders.log and holds for _PA_DELAY
# seconds first (0 unless a test sets it, to hold the fill-in's window). Installed once per test.
_pa_watch_renders() {
  local real
  real="$(declare -f _checkpoint_card)"
  eval "${real/_checkpoint_card/_checkpoint_card_plain}"
  _checkpoint_card() { jq -r .pr <<<"$3" >> "$T/renders.log"; [ -z "${_PA_HOLD:-}" ] || sleep "$(( _CK_DEADLINE - EPOCHSECONDS + 1 ))"; _checkpoint_card_plain "$@"; }
}
# THE EXPLANATION A CARD IS MADE FROM CHANGES, so its fingerprint moves: <pr> <explanation>.
_pa_reexplain() {
  jq -c --argjson pr "$1" --arg t "$2" 'if .kind == "explanation" and .pr == $pr then .explanation = $t else . end' \
    "$T/.cel/checkpoint/bundle.jsonl" > "$T/b.tmp" && mv -f -- "$T/b.tmp" "$T/.cel/checkpoint/bundle.jsonl"
}
# THE OWNER'S DECISION UPDATES WRITTEN SO FAR (one per card text that changed).
_pa_updates() { jq -cR 'fromjson? | select(.kind == "update")' "$(cmd_inbox path --workspace bundled)" 2>/dev/null | wc -l; }

# A post signalled the moment its header file appears, in a TMPDIR of its own: prints "seen left", the file seen (1 or 0)
# and the files left after the signal. With "pause", mktemp holds the caller just after making its file (the window a
# loaded box gives). The files left are counted once the whole process group is gone: the post runs in a subshell whose
# TERM and EXIT traps run only after its curl has died, after the outer shell that `wait` waits for. A curl forked just
# after the signal missed it and would hold the traps for its whole run, so the group is signalled again while it lives.
# A post whose file never appears is not a pass: the callers assert it was seen.
_tr_signal_post() { # [pause]
  local T P pid i seen=0 left
  T="$(mktemp -d)"; P="$T/tmp"
  mkdir -p "$P" "$T/bin"
  printf '#!/usr/bin/env bash\nsleep 30\n' > "$T/bin/curl"; chmod +x "$T/bin/curl"
  if [ "${1:-}" = pause ]; then
    printf '#!/usr/bin/env bash\nf="$(%s "$@")" || exit 1\nprintf "%%s\\n" "$f"\nsleep 3\n' "$(command -v mktemp)" > "$T/bin/mktemp"
    chmod +x "$T/bin/mktemp"
  fi
  CEL_ROOT="$CEL_ROOT" TMPDIR="$P" PATH="$T/bin:$PATH" setsid /bin/bash -c 'source "$CEL_ROOT/lib/checkpoint.sh" >/dev/null 2>&1; _triage_bearer_post 10 https://example.invalid/x sk-test-key <<<"{}"' >/dev/null 2>&1 &
  pid=$!
  for _ in $(seq 1 200); do [ -n "$(ls -A "$P")" ] && { seen=1; break; }; sleep 0.05; done
  kill -TERM -- "-$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true
  for i in $(seq 1 200); do kill -0 -- "-$pid" 2>/dev/null || break; (( i % 20 )) || kill -TERM -- "-$pid" 2>/dev/null; sleep 0.05; done
  left="$(ls -A "$P" | wc -l)"; rm -rf "$T"
  echo "$seen $left"
}

# ------------------------------------------ fair time across products and workspaces
# A product or workspace that asks for more of a step's time than its share cannot take the others' share, and the
# explanations a run makes are counted once for the whole run, across its subshells. A card here is a land call whose
# block carries a money floor (so it asks), landed unchanged; _fi_call writes that call and its outcome to one file.
_fi_money() { printf '[%s]' "$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)"; }
_fi_call() { # <product file> <pr> <title> <summary> <floors JSON>
  local id; id="$(_nd_id "$2")"
  jq -nc --argjson pr "$2" --arg id "$id" --arg title "$3" --arg summary "$4" --argjson f "$5" --arg base "$(_nd_base)" '
    {kind: "call", id: $id, at: "2026-12-06T10:00:00Z", repo: "widget", pr: $pr, head: ($id | split("@")[1]), base: "main",
     base_sha: $base, call: "block", title: $title, summary: $summary, score: 65, floors: $f, points: [], process: [],
     signals: {files: 2, changed_lines: 40, code_files: 1, ui_files: 0, t2_cases: [], case_evidence: {}},
     mode: "record", rules: "r5", overlay: true}' >> "$1"
  jq -nc --argjson pr "$2" --arg id "$id" '
    {kind: "outcome", id: $id, repo: "widget", pr: $pr, head: ($id | split("@")[1]), at: "2026-12-08T00:00:00Z",
     outcome: "land", happened: "landed unchanged", final: true, evidence: [], merged_at: null, merged_head: null}' >> "$1"
}
# THE EXPLANATION MODEL, SLOW: each request takes <seconds> before its answer comes back (the stub _nd_explainer makes).
_fi_slow_explainer() { # <seconds>
  _nd_explainer
  printf '#!/usr/bin/env bash\necho "--request--" >> "%s"\ncat >> "%s"\necho >> "%s"\nsleep %s\ncat "%s"\n' \
    "$T/explain.log" "$T/explain.log" "$T/explain.log" "$1" "$T/explain.answer" > "$T/explain"
  chmod +x "$T/explain"
}
# THE PR EACH EXPLANATION REQUEST WAS MADE FOR, in the order the requests were made (its diff names pr-<n>.txt).
_fi_requests() {
  awk '/^--request--$/ { n++; next } match($0, /pr-[0-9]+\.txt/) { if (!(n in seen)) seen[n] = substr($0, RSTART + 3, RLENGTH - 7) }
    END { for (i = 1; i <= n; i++) print seen[i] }' "$T/explain.log" 2>/dev/null
}
# AN EXPLANATION A PRODUCT ALREADY HAS, dated: it marks when that product last had one (its wait). <product file> <pr> <at>
_fi_seed_explanation() {
  jq -nc --argjson pr "$2" --arg id "$(_nd_id "$2")" --arg at "$3" '
    {kind: "explanation", v: 2, id: $id, repo: "widget", pr: $pr, head: ($id | split("@")[1]), at: $at,
     explanation: "Seeded.", touches: [], model: "test"}' >> "$1"
}
# A SECOND WORKSPACE: the fixture under the name second, its repo the first workspace's (the diffs its explanations read).
_fi_second_ws() { # -> the second workspace's folder
  local t2; t2="$(mktemp -d)"; cp "$CEL_ROOT/tests/fixtures/ws-products/workspace.yaml" "$t2/"
  sed -i 's/^name: bundled$/name: second/' "$t2/workspace.yaml"
  mkdir -p "$t2/.cel/checkpoint" "$t2/repos"; ln -s "$T/repos/widget" "$t2/repos/widget"
  printf '%s' "$t2"
}
# THE RECORD'S EXPLANATIONS REMOVED: every card of the folder's products is open and unexplained, as a card filed before explanations is.
_fi_unexplain() { # <product file>...
  local f
  for f in "$@"; do
    jq -c 'select(.kind != "explanation")' "$f" > "$f.tmp" && mv -f -- "$f.tmp" "$f"
  done
}

# ----------------------------------------------- the explanation's wording
# An explanation's answer as explain.py parse reads it: <answer text> <row JSON> -> the explanation and touches.
_ex_parse() {
  jq -nc --arg a "$1" --argjson row "$2" '{answer: $a, row: $row}' | python3 "$CEL_ROOT/tools/checkpoint/explain.py" parse
}
# The card's text for a call that merged unchanged under one money signal, given an explanation JSON (or null).
_ex_card() {
  jq -nc --argjson e "$1" '
    {call: {id: "widget#7@abc1234567890abc", repo: "widget", pr: 7, head: "abc1234567890abc", call: "block",
            happened: "landed unchanged", outcome: "land", final: true, t2_cases: ["money-per-call"], floors: []},
     product: "bundle", url: "", title: "Voice change", summary: "", why: null, title_state: "read",
     locations: null, explanation: $e, ui: false, media: null}' \
    | python3 "$CEL_ROOT/tools/checkpoint/labels.py" ask | jq -r .happened
}
