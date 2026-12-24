# shellcheck shell=bash
# A Forgejo for tests: a curl stub that answers the REST paths lib/forge.sh
# uses, for the repo geoff/gizmo on http://forgejo.internal, from
# tests/fixtures/forge/forgejo (recorded from Forgejo 17.0.1, anonymised -
# see PROVENANCE there), and the token file the backend reads. Per call it
# records:
#   $FJ_ARGV_LOG   curl's argv, one line per call (the token must never be here)
#   $FJ_STDIN_LOG  the config curl read from its stdin (where the token is)
#   $FJ_LOG        "<METHOD> <url>"
#   $FJ_BODY_LOG   each request body, one line
#
# Knobs, read on every call:
#   STUB_FJ_PULL       the PR fixture file (default pull.json; pull-migrated.json
#                      is a recorded migrated PR: author Ghost, merged)
#   STUB_FJ_HEAD       the PR's head sha (default: the fixture's, $FJ_FIXTURE_HEAD)
#   STUB_FJ_LOGIN      the PR author (default the fixture's - geoff, who is also GET /user)
#   STUB_FJ_STATE      open (default) | closed | merged
#   STUB_FJ_MERGEABLE  true | false (default the fixture's, true)
#   STUB_FJ_TITLE      the PR title; a WIP: / [WIP] prefix makes it a draft
#   STUB_FJ_STATUSES   a JSON array of CommitStatus replacing the fixture's
#   STUB_FJ_PROT       main (an exact rule requiring `ci / test (pull_request)`,
#                      the default) | none (genuine 404, no rule at all) |
#                      glob | unreadable-glob | unnamed | denied | broken-404 |
#                      error | list-denied (genuine 404, rule list refused)
#   STUB_FJ_FILES      a JSON array of ChangedFile for /pulls/<n>/files
#                      (default: a rename out of migrations/ and a README edit)
#   STUB_FJ_MERGE      ok (default) | conflict | lost (it merges and the
#                      answer never comes: curl times out, and the PR reads
#                      merged from then on) | gone (no answer, and no read of
#                      the PR is answered after it)
#   STUB_FJ_WRITE      ok (default) | denied: a PATCH or comment POST answers 403
#   STUB_FJ_RUNNERS    the repo's runners with visible=true: a JSON array of
#                      ActionRunner (default actions-runners.json), or 403 | 404 | 500
#   STUB_FJ_OWNER_RUNNERS, STUB_FJ_SITE_RUNNERS
#                      /user (or /orgs/<o>) and /admin runners, the same way
#                      (default: [] for the owner, 403 for the site - recorded:
#                      a token without read:admin)
#   STUB_FJ_RUNS       a JSON array of ActionRun replacing the fixture's runs
#   STUB_FJ_JOBS       a JSON object, run id -> its jobs (ActionRunJob array)
# The token is minted per harness from /dev/urandom - a synthetic value, never
# a committed literal. CEL_FORGE_CURL is honoured only under CEL_TESTING and
# for a process under this checkout's tests/run.sh (cel_under_suite).
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
FJ_FIXTURE_HEAD=3c1f0e9a8b7d6c5e4f3a2b1c0d9e8f7a6b5c4d3e
_forgejo_stub() { # <dir>
  local d="$1"
  mkdir -p "$d/bin" "$d/config/cel/forge"
  FJ_TOKEN="synthetic-$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
  printf '%s\n' "$FJ_TOKEN" > "$d/config/cel/forge/forgejo.internal.token"
  chmod 600 "$d/config/cel/forge/forgejo.internal.token"
  export CEL_TESTING=1 XDG_CONFIG_HOME="$d/config" FJX="$CEL_ROOT/tests/fixtures/forge/forgejo" FJ_TOKEN FJ_FIXTURE_HEAD
  export FJ_LOG="$d/fj.log" FJ_ARGV_LOG="$d/fj-argv.log" FJ_STDIN_LOG="$d/fj-stdin.log" FJ_BODY_LOG="$d/fj-body.log"
  : > "$FJ_LOG"; : > "$FJ_ARGV_LOG"; : > "$FJ_STDIN_LOG"; : > "$FJ_BODY_LOG"
  cat > "$d/bin/curl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FJ_ARGV_LOG"
cat >> "$FJ_STDIN_LOG"
method=GET url="" body=""
while [ $# -gt 0 ]; do
  case "$1" in
    --request) method="$2"; shift 2 ;;
    --data-binary) body="$(cat "${2#@}")"; shift 2 ;;
    --config|--proto|--max-time|--header|--write-out) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
printf '%s %s\n' "$method" "$url" >> "$FJ_LOG"
[ -z "$body" ] || printf '%s\n' "$body" >> "$FJ_BODY_LOG"
API=http://forgejo.internal/api/v1
R="$API/repos/geoff/gizmo"
path="${url%%\?*}" query=""
[ "$path" = "$url" ] || query="${url#*\?}"
page=1 state=open
[[ "$query" =~ (^|&)page=([0-9]+) ]] && page="${BASH_REMATCH[2]}"
[[ "$query" =~ (^|&)state=([a-z]+) ]] && state="${BASH_REMATCH[2]}"
say() { printf '%s\n%s' "$2" "$1"; exit 0; }   # <code> <body>, as --write-out '\n%{http_code}' would
pr() {
  jq -c --arg n "$1" --arg h "${STUB_FJ_HEAD:-}" --arg u "${STUB_FJ_LOGIN:-}" --arg s "${STUB_FJ_STATE:-open}" --arg m "${STUB_FJ_MERGEABLE:-}" \
    --arg t "${STUB_FJ_TITLE:-}" '
    .number = ($n | tonumber) | .html_url = "http://forgejo.internal/geoff/gizmo/pulls/\($n)"
    | if $h != "" then .head.sha = $h else . end
    | if $u != "" then .user.login = $u else . end
    | if $s == "merged" then .state = "closed" | .merged = true elif $s == "closed" then .state = "closed" else . end
    | if $m != "" then .mergeable = ($m == "true") else . end
    | if $t != "" then .title = $t | .draft = ($t | test("^(wip:|\\[wip\\])"; "i")) else . end' "$FJX/${STUB_FJ_PULL:-pull.json}"
}
prot="${STUB_FJ_PROT:-main}"
case "$method $path" in
  "GET $API/user") say 200 "$(cat "$FJX/user.json")" ;;
  "GET $R/pulls")
    # three a page whatever `limit` asks, as a server with a lower
    # MAX_RESPONSE_ITEMS answers: a short page is not the last one
    say 200 "$(jq -cs --arg s "$state" --argjson p "$page" 'add | map(select($s == "all" or .state == $s)) | .[($p - 1) * 3:$p * 3]' \
      "$FJX/pulls-page1.json" "$FJX/pulls-page2.json")" ;;
  "POST $R/pulls")
    say 201 "$(jq -c --argjson b "$body" '.number = 32 | .title = $b.title | .head.ref = $b.head | .base.ref = $b.base
      | .draft = ($b.title | test("^(wip:|\\[wip\\])"; "i")) | .html_url = "http://forgejo.internal/geoff/gizmo/pulls/32"' "$FJX/pull.json")" ;;
  "GET $R/pulls/"*/reviews) [ "$page" = 1 ] && say 200 "$(cat "$FJX/reviews.json")"; say 200 '[]' ;;
  # a PR's changed files (ChangedFile: filename, previous_filename, status),
  # one per page so a reader that stops after page one is caught; the shape
  # is the API's, the list is STUB_FJ_FILES (a JSON array) or a rename
  "GET $R/pulls/"*/files)
    files='[{"filename":"db/migrate/002.sql","previous_filename":"migrations/002.sql","status":"renamed"},{"filename":"README.md","previous_filename":"","status":"modified"}]'
    [ -z "${STUB_FJ_FILES:-}" ] || files="$STUB_FJ_FILES"
    say 200 "$(jq -c --argjson p "$page" '.[$p - 1:$p]' <<<"$files")" ;;
  "POST $R/pulls/"*/merge)
    case "${STUB_FJ_MERGE:-ok}" in
      ok) say 200 '' ;;
      lost|gone) : > "$FJ_LOG.$STUB_FJ_MERGE"; echo 'curl: (28) Operation timed out' >&2; exit 28 ;;
    esac
    say 409 "$(cat "$FJX/merge-conflict.json")" ;;
  "GET $R/pulls/"*)
    [ ! -f "$FJ_LOG.gone" ] || { echo 'curl: (7) Failed to connect' >&2; exit 7; }
    [ ! -f "$FJ_LOG.lost" ] || STUB_FJ_STATE=merged
    say 200 "$(pr "${path##*/}")" ;;
  # Forgejo answers an edit with the edited PR (201): a state, or a title -
  # whose WIP prefix is the draft.
  "PATCH $R/pulls/"*)
    [ "${STUB_FJ_WRITE:-ok}" = ok ] || say 403 "$(cat "$FJX/forbidden.json")"
    say 201 "$(pr "${path##*/}" | jq -c --argjson b "$body" '
      if $b.state then .state = $b.state | .closed_at = "2026-11-08T12:00:00Z" else . end
      | if $b.title then .title = $b.title | .draft = ($b.title | test("^(wip:|\\[wip\\])"; "i")) else . end')" ;;
  "POST $R/issues/"*/comments)
    [ "${STUB_FJ_WRITE:-ok}" = ok ] || say 403 "$(cat "$FJX/forbidden.json")"
    say 201 "$(jq -nc --argjson b "$body" '{id: 901, body: $b.body}')" ;;
  # open issues, two a page whatever `limit` asks: STUB_FJ_ISSUES, a JSON
  # array of the API's issues (a PR among them, as the endpoint lists PRs too)
  "GET $R/issues")
    say 200 "$(jq -c --argjson p "$page" '.[($p - 1) * 2:$p * 2]' <<<"${STUB_FJ_ISSUES:-[]}")" ;;
  # Actions: runs page by page (head_sha filters, as the server does); run 9
  # and its jobs; job 15's plain-text log; a job rerun answers 204.
  "GET $R/actions/runs")
    sha=""; [[ "$query" =~ (^|&)head_sha=([0-9a-f]+) ]] && sha="${BASH_REMATCH[2]}"
    [ "$page" = 1 ] || say 200 '{"workflow_runs":[],"total_count":6}'
    [ -z "${STUB_FJ_RUNS:-}" ] || say 200 "$(jq -nc --argjson r "$STUB_FJ_RUNS" '{workflow_runs: $r, total_count: ($r | length)}')"
    say 200 "$(jq -c --arg s "$sha" 'if $s == "" then . else .workflow_runs |= map(select(.commit_sha == $s)) end' "$FJX/actions-runs.json")" ;;
  # Runners: a list page by page (page 2 empty), or the knob's 403 / 404.
  "GET $R/actions/runners"|"GET $API/user/actions/runners"|"GET $API/orgs/"*/actions/runners|"GET $API/admin/actions/runners")
    case "$path" in
      "$R/actions/runners") v="${STUB_FJ_RUNNERS:-$(cat "$FJX/actions-runners.json")}" ;;
      "$API/admin/actions/runners") v="${STUB_FJ_SITE_RUNNERS:-403}" ;;
      *) v="${STUB_FJ_OWNER_RUNNERS:-[]}" ;;
    esac
    case "$v" in
      403) say 403 "$(cat "$FJX/forbidden.json")" ;;
      404) say 404 "$(cat "$FJX/not-found.json")" ;;
      500) say 500 '{"message":"database is locked"}' ;;
    esac
    [ "$page" = 1 ] && say 200 "$v"
    say 200 '[]' ;;
  "GET $R/actions/runs/"*/jobs)
    id="${path%/jobs}"; id="${id##*/}"
    if [ -n "${STUB_FJ_JOBS:-}" ] && jq -e --arg i "$id" 'has($i)' <<<"$STUB_FJ_JOBS" >/dev/null; then
      say 200 "$(jq -c --arg i "$id" '.[$i]' <<<"$STUB_FJ_JOBS")"
    fi
    [ "$id" = 9 ] && say 200 "$(cat "$FJX/actions-jobs.json")" ;;
  "POST $R/actions/jobs/"*/rerun)
    [ "${STUB_FJ_WRITE:-ok}" = ok ] || say 403 "$(cat "$FJX/forbidden.json")"
    say 204 '' ;;
  "GET $R/actions/runs/9") say 200 "$(cat "$FJX/actions-run.json")" ;;
  "GET $R/actions/jobs/15/logs") say 200 "$(cat "$FJX/actions-job.log")" ;;
  "GET $R/commits/"*/status)
    [ "$page" = 1 ] || say 200 '{"statuses":[]}'
    [ -z "${STUB_FJ_STATUSES:-}" ] || say 200 "$(jq -c --argjson s "$STUB_FJ_STATUSES" '.statuses = $s' "$FJX/status.json")"
    say 200 "$(cat "$FJX/status.json")" ;;
  "GET $R/branch_protections/main")
    case "$prot" in
      main)       say 200 "$(cat "$FJX/protection-main.json")" ;;
      unnamed)    say 200 "$(cat "$FJX/protection-unnamed.json")" ;;
      denied)     say 403 "$(cat "$FJX/forbidden.json")" ;;
      broken-404) say 404 '<html><body>404 page not found</body></html>' ;;
      error)      say 500 '{"message":"database is locked"}' ;;
      *)          say 404 "$(cat "$FJX/not-found.json")" ;;
    esac ;;
  "GET $R/branch_protections")
    case "$prot" in
      none)            say 200 "$(cat "$FJX/protections-empty.json")" ;;
      broken-404)      say 200 "$(cat "$FJX/protections-other.json")" ;;
      glob)            say 200 "$(cat "$FJX/protections-glob.json")" ;;
      unreadable-glob) say 200 "$(cat "$FJX/protections-unreadable-glob.json")" ;;
      unnamed)         say 200 "$(cat "$FJX/protections-unnamed.json")" ;;
      denied|list-denied) say 403 "$(cat "$FJX/forbidden.json")" ;;
      *)               say 200 "$(cat "$FJX/protections-main.json")" ;;
    esac ;;
esac
say 404 "$(cat "$FJX/not-found.json")"
SH
  chmod +x "$d/bin/curl"
  export CEL_FORGE_CURL="$d/bin/curl"
}
