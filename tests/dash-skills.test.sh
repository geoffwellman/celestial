# shellcheck shell=bash
# The Skills screen's routes (/api/v2/skills, /api/v2/skill and the POST
# /api/v2/skills/<verb> changes): each runs its cel verb with --json, passes
# cel's answer through, refuses a bad shape before cel runs, and needs the
# dashboard's control token on every POST. cel is a stub that logs its argv
# and answers from state files, so no skill on the box is read or written.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/dash-boot.sh"

assert_not_contains() {
  case "$1" in *"$2"*) printf 'assert_not_contains failed\n  haystack: [%s]\n  needle:   [%s]\n' "$1" "$2" >&2; return 1 ;; esac
  return 0
}

_sk_boot() {
  T="$(mktemp -d)"
  mkdir -p "$T/bin" "$T/alpha" "$T/state" "$T/home" "$T/inbox"
  export SKILLS_STATE="$T/state"
  [ -z "${SK_SLOW:-}" ] || printf '%s' "$SK_SLOW" > "$T/state/slow"
  export CEL_DASH_STATE_DIR="$T/dash-state"
  [ -z "${SK_SAVED:-}" ] || { mkdir -p "$T/dash-state"; printf '%s' "$SK_SAVED" > "$T/dash-state/dash-skills-feed.json"; }
  cat >"$T/bin/cel" <<'STUB'
#!/usr/bin/env bash
# a stub cel: logs each call, copies a --file, answers `skills` verbs from $SKILLS_STATE
printf '%s\n' "$*" >> "$SKILLS_STATE/calls.log"
[ "$1" = skills ] || { printf '[]'; exit 0; }
shift
# list and sets read their state when called, then answer after the slow delay, as a slow cel does
case "$1" in audit) [ -f "$SKILLS_STATE/audit.json" ] && [ "$2" != --tick ] && cat "$SKILLS_STATE/audit.json" && exit 0 ;; esac
case "$1" in list|sets) snap="$(cat "$SKILLS_STATE/$1.json")"; [ -f "$SKILLS_STATE/slow" ] && sleep "$(cat "$SKILLS_STATE/slow")"; printf '%s' "$snap"; exit 0 ;; esac
verb="$1"; file=""; prev=""
for a in "$@"; do [ "$prev" = --file ] && file="$a"; prev="$a"; done
[ -n "$file" ] && cp "$file" "$SKILLS_STATE/file.copy"
case "$verb" in
  list) cat "$SKILLS_STATE/list.json" ;;
  sets) cat "$SKILLS_STATE/sets.json" ;;
  show)
    if [ -f "$SKILLS_STATE/show-$2.json" ]; then cat "$SKILLS_STATE/show-$2.json"
    else echo "cel skills show: no skill named $2" >&2; exit 1; fi ;;
  *)
    # an answer for one name (a removal answers each name on its own call), else for the verb
    if [ -f "$SKILLS_STATE/answer-$verb-$2.json" ]; then
      cat "$SKILLS_STATE/answer-$verb-$2.json"
      exit "$(cat "$SKILLS_STATE/answer-$verb-$2.exit" 2>/dev/null || echo 0)"
    fi
    if [ -f "$SKILLS_STATE/answer-$verb.json" ]; then
      cat "$SKILLS_STATE/answer-$verb.json"
      exit "$(cat "$SKILLS_STATE/answer-$verb.exit" 2>/dev/null || echo 0)"
    fi
    printf '{"ok":true,"name":"x","message":"done"}' ;;
esac
STUB
  chmod +x "$T/bin/cel"
  # SK_YQ_SLOW: the registry read (yq) sleeps before it answers, as a cold or busy box's would
  [ -z "${SK_YQ_SLOW:-}" ] || { printf '#!/bin/bash\nsleep %s\nexec %s "$@"\n' "$SK_YQ_SLOW" "$(command -v yq)" > "$T/bin/yq"; chmod +x "$T/bin/yq"; }
  cat >"$T/state/list.json" <<'JSON'
[{"name":"widget-review","description":"Reviews a widget pull request","kind":"learned","scope":"box","path":"/x/widget-review/SKILL.md","editable":true,"deletable":true,"scopable":true,"loaded_by":["every agent"],"workspaces":[],"changed_at":"2026-12-12T09:00:00Z","bytes":512,"learned":null,"set":null},
{"name":"tidy-tips","description":"A tip from the tidy set","kind":"set","scope":"workspace:alpha","path":"/x/tidy-tips/SKILL.md","editable":false,"deletable":false,"scopable":false,"loaded_by":["agents in alpha"],"workspaces":["alpha"],"changed_at":null,"bytes":10,"learned":null,"set":"tidy-set"}]
JSON
  cat >"$T/state/sets.json" <<'JSON'
[{"set":"tidy-set","skills":["tidy-tips"],"workspaces_on":["alpha"]}]
JSON
  cat >"$T/state/show-widget-review.json" <<'JSON'
{"name":"widget-review","description":"Reviews a widget pull request","kind":"learned","scope":"box","path":"/x/widget-review/SKILL.md","editable":true,"deletable":true,"scopable":true,"loaded_by":["every agent"],"workspaces":[],"changed_at":"2026-12-12T09:00:00Z","bytes":512,"learned":null,"set":null,"text":"---\nname: widget-review\ndescription: Reviews\n---\n\nSteps.\n","files":[{"path":"examples/pr.md","bytes":12}]}
JSON
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$T/registry.yaml"
  printf 'name: alpha\nproducts:\n  - name: widget\n    repos: []\n' > "$T/alpha/workspace.yaml"
  export HOME="$T/home" CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox"
  trap '_sk_down' EXIT
  CEL_DASH_CEL="$T/bin/cel" _dash_launch "$T/dash.log" \
    "{\"name\":\"alpha\",\"wsdir\":\"$T/alpha\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[],\"services\":[]}" \
    "$T/bin:$PATH" || return 1
  local i; for i in $(seq 1 30); do
    curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3
  done
  TOKEN="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
}
_sk_down() {
  _dash_stop_group "${DASH_PID:-}"
  if [ -n "${T:-}" ]; then rm -rf "$T"; fi
  DASH_PID=""; T=""; trap - EXIT
}
_sk_get() { curl -s -m 20 -o "$T/body" -w '%{http_code}' "http://127.0.0.1:$DASH_PORT$1"; }
# one change: _sk_post <verb> <json> [extra curl args...] -> the status; the answer is in $T/body
_sk_post() {
  local verb="$1" b="$2"; shift 2
  curl -s -m 20 -o "$T/body" -w '%{http_code}' -X POST -H 'content-type: application/json' "$@" \
    -d "$b" "http://127.0.0.1:$DASH_PORT/api/v2/skills/$verb"
}
_sk_calls() { cat "$T/state/calls.log" 2>/dev/null || true; }

# The list and the sets are cel's, with each workspace and its products from the registry.
test_skills_feed_reads_the_list_and_sets_through_cel_json() {
  _sk_boot
  local i feed
  for i in $(seq 1 20); do
    feed="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/skills")"
    [ "$(jq -r '.loading | length' <<<"$feed")" = 0 ] && break; sleep 0.2
  done
  assert_eq "$(jq -r '.skills | map(.name) | join(",")' <<<"$feed")" "widget-review,tidy-tips"
  assert_eq "$(jq -r '.sets[0].set + " " + (.sets[0].workspaces_on | join(","))' <<<"$feed")" "tidy-set alpha"
  assert_eq "$(jq -c '.workspaces' <<<"$feed")" '[{"name":"alpha","products":["widget"]}]'
  assert_eq "$(jq -r '.error' <<<"$feed")" "null"
  assert_contains "$(_sk_calls)" "skills list --json"
  assert_contains "$(_sk_calls)" "skills sets --json"
  _sk_down
}

# One skill's text is cel's show, at the folder the row names when a path is given;
# a name that is not a folder name is refused before cel runs.
test_skill_text_is_read_with_cel_show_and_bad_names_are_refused() {
  _sk_boot
  assert_eq "$(_sk_get '/api/v2/skill?name=widget-review')" "200"
  assert_eq "$(jq -r '.text | split("\n")[0]' "$T/body")" "---"
  assert_eq "$(jq -c '.files' "$T/body")" '[{"path":"examples/pr.md","bytes":12}]'
  assert_contains "$(_sk_calls)" "skills show widget-review --json"
  assert_eq "$(_sk_get '/api/v2/skill?name=widget-review&path=/x/widget-review/SKILL.md')" "200"
  assert_contains "$(_sk_calls)" "skills show widget-review --path /x/widget-review/SKILL.md --json"
  assert_eq "$(_sk_get '/api/v2/skill?name=widget-review&path=relative/SKILL.md')" "400"
  assert_eq "$(_sk_get '/api/v2/skill?name=../etc')" "400"
  assert_eq "$(_sk_get '/api/v2/skill?name=Widget')" "400"
  assert_eq "$(_sk_get '/api/v2/skill?name=nope')" "404"
  assert_contains "$(cat "$T/body")" "no skill named nope"
  assert_not_contains "$(_sk_calls)" "skills show ../etc"
  _sk_down
}

# Each change runs its own cel verb with --json, and cel's answer comes back as it is.
test_each_change_runs_its_own_cel_verb_with_json() {
  _sk_boot
  local text='---\nname: widget-review\ndescription: Reviews\n---\n\nNew steps.\n'
  assert_eq "$(_sk_post edit "{\"name\":\"widget-review\",\"path\":\"/x/widget-review/SKILL.md\",\"text\":\"$text\"}" -H "x-cel-csrf: $TOKEN")" "200"
  assert_contains "$(_sk_calls)" "skills edit widget-review --path /x/widget-review/SKILL.md --file "
  assert_contains "$(_sk_calls)" " --json"
  assert_contains "$(cat "$T/state/file.copy")" "New steps."
  assert_eq "$(jq -r .ok "$T/body")" "true"
  assert_eq "$(_sk_post rm '{"rows":[{"name":"widget-review","path":"/x/widget-review/SKILL.md"},{"name":"tidy-tips","path":"/x/tidy-tips/SKILL.md"}]}' -H "x-cel-csrf: $TOKEN")" "200"
  assert_contains "$(_sk_calls)" "skills rm widget-review --path /x/widget-review/SKILL.md --json"
  assert_contains "$(_sk_calls)" "skills rm tidy-tips --path /x/tidy-tips/SKILL.md --json"
  assert_eq "$(jq -c '[.results[] | [.name, .ok]]' "$T/body")" '[["widget-review",true],["tidy-tips",true]]'
  assert_eq "$(_sk_post restore '{"name":"widget-review"}' -H "x-cel-csrf: $TOKEN")" "200"
  assert_contains "$(_sk_calls)" "skills restore widget-review --json"
  assert_eq "$(_sk_post scope '{"name":"widget-review","path":"/x/widget-review/SKILL.md","scope":"workspace:alpha"}' -H "x-cel-csrf: $TOKEN")" "200"
  assert_contains "$(_sk_calls)" "skills scope widget-review workspace:alpha --path /x/widget-review/SKILL.md --json"
  assert_eq "$(_sk_post add "{\"text\":\"$text\",\"scope\":\"product:alpha/widget\"}" -H "x-cel-csrf: $TOKEN")" "200"
  assert_contains "$(_sk_calls)" "skills add --file "
  assert_contains "$(_sk_calls)" "--scope product:alpha/widget --json"
  assert_eq "$(_sk_post add '{"url":"https://github.com/alpha/skills/blob/main/SKILL.md","scope":"box"}' -H "x-cel-csrf: $TOKEN")" "200"
  assert_contains "$(_sk_calls)" "skills add --url https://github.com/alpha/skills/blob/main/SKILL.md --scope box --json"
  assert_eq "$(_sk_post add-check '{"url":"https://github.com/alpha/skills/blob/main/SKILL.md"}' -H "x-cel-csrf: $TOKEN")" "200"
  assert_contains "$(_sk_calls)" "skills add --url https://github.com/alpha/skills/blob/main/SKILL.md --check --json"
  assert_eq "$(_sk_post set-on '{"set":"tidy-set","ws":"beta"}' -H "x-cel-csrf: $TOKEN")" "200"
  assert_contains "$(_sk_calls)" "skills set-on tidy-set --ws beta --json"
  assert_eq "$(_sk_post set-off '{"set":"tidy-set","ws":"alpha"}' -H "x-cel-csrf: $TOKEN")" "200"
  assert_contains "$(_sk_calls)" "skills set-off tidy-set --ws alpha --json"
  assert_eq "$(_sk_post off '{"name":"box-one","ws":"alpha"}' -H "x-cel-csrf: $TOKEN")" "200"
  assert_contains "$(_sk_calls)" "skills off box-one --ws alpha --json"
  assert_eq "$(_sk_post on '{"name":"box-one","ws":"alpha","product":"widget"}' -H "x-cel-csrf: $TOKEN")" "200"
  assert_contains "$(_sk_calls)" "skills on box-one --ws alpha --product widget --json"
  # a switch names one skill and one workspace, and a product only with its workspace's name shape
  assert_eq "$(_sk_post off '{"ws":"alpha"}' -H "x-cel-csrf: $TOKEN")" "400" || return 1
  assert_eq "$(_sk_post off '{"name":"box-one"}' -H "x-cel-csrf: $TOKEN")" "400" || return 1
  assert_eq "$(_sk_post on '{"name":"box-one","ws":"alpha","product":"a b"}' -H "x-cel-csrf: $TOKEN")" "400" || return 1
  _sk_down
}

# A refusal cel gives comes back in cel's words; a removal answers each row on its own
# call, so a refused one is said by name while the others still say they went.
test_cels_refusals_come_back_in_its_words_and_a_removal_says_each_name() {
  _sk_boot
  printf '{"ok":false,"message":"the name must stay widget-review: the folder is named for it"}' > "$T/state/answer-edit.json"
  printf '1' > "$T/state/answer-edit.exit"
  assert_eq "$(_sk_post edit '{"name":"widget-review","path":"/x/widget-review/SKILL.md","text":"x"}' -H "x-cel-csrf: $TOKEN")" "409"
  assert_eq "$(jq -r .message "$T/body")" "the name must stay widget-review: the folder is named for it"
  printf '{"refused":"agents may not change skills"}' > "$T/state/answer-scope.json"
  assert_eq "$(_sk_post scope '{"name":"widget-review","path":"/x/widget-review/SKILL.md","scope":"box"}' -H "x-cel-csrf: $TOKEN")" "403"
  assert_eq "$(jq -r .message "$T/body")" "agents may not change skills"
  printf '{"ok":false,"name":"tidy-tips","message":"in use by a running agent"}' > "$T/state/answer-rm-tidy-tips.json"
  printf '1' > "$T/state/answer-rm-tidy-tips.exit"
  assert_eq "$(_sk_post rm '{"rows":[{"name":"widget-review","path":"/x/widget-review/SKILL.md"},{"name":"tidy-tips","path":"/x/tidy-tips/SKILL.md"}]}' -H "x-cel-csrf: $TOKEN")" "409"
  assert_eq "$(jq -c '[.results[] | [.name, .ok]]' "$T/body")" '[["widget-review",true],["tidy-tips",false]]'
  assert_eq "$(jq -r .message "$T/body")" "tidy-tips: in use by a running agent"
  _sk_down
}

# A change with a bad shape is refused before cel runs: nothing is written.
test_a_change_with_a_bad_shape_is_refused_before_cel_writes() {
  _sk_boot
  assert_eq "$(_sk_post scope '{"name":"widget-review","path":"/x/widget-review/SKILL.md","scope":"product:/x"}' -H "x-cel-csrf: $TOKEN")" "400"
  assert_eq "$(_sk_post scope '{"name":"widget-review","scope":"box"}' -H "x-cel-csrf: $TOKEN")" "400"
  assert_eq "$(_sk_post rm '{"rows":[{"name":"../../etc","path":"/x/y/SKILL.md"}]}' -H "x-cel-csrf: $TOKEN")" "400"
  assert_eq "$(_sk_post rm '{"rows":[{"name":"widget-review"}]}' -H "x-cel-csrf: $TOKEN")" "400"
  assert_eq "$(_sk_post rm '{"names":["widget-review"]}' -H "x-cel-csrf: $TOKEN")" "400"
  assert_eq "$(_sk_post edit '{"name":"widget-review","path":"relative/SKILL.md","text":"x"}' -H "x-cel-csrf: $TOKEN")" "400"
  assert_eq "$(_sk_post add '{"url":"http://example.invalid/SKILL.md"}' -H "x-cel-csrf: $TOKEN")" "400"
  assert_eq "$(_sk_post set-on '{"set":"tidy-set"}' -H "x-cel-csrf: $TOKEN")" "400"
  assert_eq "$(_sk_post nosuch '{}' -H "x-cel-csrf: $TOKEN")" "404"
  assert_not_contains "$(_sk_calls)" "skills scope"
  assert_not_contains "$(_sk_calls)" "skills rm"
  assert_not_contains "$(_sk_calls)" "skills edit"
  assert_not_contains "$(_sk_calls)" "skills add"
  assert_not_contains "$(_sk_calls)" "skills set-on"
  _sk_down
}

# Every change needs the dashboard's control token; without it cel is never asked.
test_every_skills_post_needs_the_csrf_token() {
  _sk_boot
  local verb
  for verb in edit rm restore scope add add-check set-on set-off off on; do
    assert_eq "$(_sk_post "$verb" '{"name":"widget-review","path":"/x/widget-review/SKILL.md","rows":[{"name":"widget-review","path":"/x/widget-review/SKILL.md"}],"set":"tidy-set","ws":"alpha","scope":"box","url":"https://github.com/a/b/SKILL.md","text":"x"}')" "403"
    assert_eq "$(_sk_post "$verb" '{"name":"widget-review","path":"/x/widget-review/SKILL.md","rows":[{"name":"widget-review","path":"/x/widget-review/SKILL.md"}],"set":"tidy-set","ws":"alpha","scope":"box","url":"https://github.com/a/b/SKILL.md","text":"x"}' -H 'x-cel-csrf: wrong-token-wrong-token-wrong-token')" "403"
  done
  assert_eq "$(_sk_post rm '{"rows":[{"name":"widget-review","path":"/x/widget-review/SKILL.md"}]}' -H "x-cel-csrf: $TOKEN" -H 'Host: evil.example')" "403"
  assert_not_contains "$(_sk_calls | grep -v -e '^skills list --json$' -e '^skills sets --json$' -e '^skills audit --json$')" "skills " || return 1
  _sk_down
}

# A saved copy of the skills feed as the dashboard writes it: the build it came from (_sk_ver),
# when it was read, and the feed. One skill named $2 stands in for the list.
_sk_ver() { printf '%s+%s#2' "$(tr -d '[:space:]' < "$CEL_ROOT/VERSION")" "$(git -C "$CEL_ROOT" rev-parse HEAD)"; }
_sk_saved_copy() { # <cel version> <skill name>
  jq -nc --arg v "$1" --arg n "$2" --arg at "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" \
    '{cel_version: $v, read_at: $at, feed: {skills: [{name: $n, description: "A saved skill.", kind: "learned", scope: "box", path: ("/x/" + $n), editable: true, deletable: true, scopable: true, loaded_by: ["every omp agent"], workspaces: [], changed_at: null, learned: null, set: null}], sets: [], error: null}}'
}

# A start with a saved copy listens at once and serves that copy at once, with its read
# time, while a slow cel reads the list in the background.
test_a_start_with_a_saved_copy_listens_and_answers_at_once_with_a_slow_cel() {
  local ver saved t0 ms tt
  ver="$(_sk_ver)"
  saved="$(_sk_saved_copy "$ver" saved-one)"
  t0="$(date +%s%N)"
  SK_SAVED="$saved" SK_SLOW=3 _sk_boot
  ms=$(( ($(date +%s%N) - t0) / 1000000 ))
  [ "$ms" -lt 1000 ] || { echo "the start took ${ms} ms with a saved copy (it waits on cel)"; return 1; }
  tt="$(curl -s -m 20 -o "$T/body" -w '%{time_total}' "http://127.0.0.1:$DASH_PORT/api/v2/skills")"
  awk -v t="$tt" 'BEGIN { exit !(t < 1) }' || { echo "the first open took ${tt}s"; return 1; }
  assert_eq "$(jq -r '.skills | map(.name) | join(",")' "$T/body")" "saved-one" || return 1
  _sk_down
}

# The background read replaces the saved copy: the first ask answers the saved list,
# and a later ask shows the list cel reads.
test_the_background_read_replaces_a_saved_copy_and_a_later_ask_shows_it() {
  local ver saved i feed
  ver="$(_sk_ver)"
  saved="$(_sk_saved_copy "$ver" saved-one)"
  SK_SAVED="$saved" SK_SLOW=2 _sk_boot
  feed="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/skills")"
  assert_eq "$(jq -r '.skills | map(.name) | join(",")' <<<"$feed")" "saved-one" || return 1
  for i in $(seq 1 40); do
    feed="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/skills")"
    [ "$(jq -r '.skills | map(.name) | join(",")' <<<"$feed")" = "widget-review,tidy-tips" ] && break
    sleep 0.25
  done
  assert_eq "$(jq -r '.skills | map(.name) | join(",")' <<<"$feed")" "widget-review,tidy-tips" || return 1
  _sk_down
}

# A saved copy that does not read is not served: the start still listens at once, and
# the first ask waits for the read, as a start with no copy does.
test_a_corrupt_saved_copy_is_not_served_and_the_start_still_listens_at_once() {
  local t0 ms
  t0="$(date +%s%N)"
  SK_SAVED='{"cel_version":' SK_SLOW=3 _sk_boot
  ms=$(( ($(date +%s%N) - t0) / 1000000 ))
  [ "$ms" -lt 1000 ] || { echo "the start took ${ms} ms with a corrupt copy (it waits on cel)"; return 1; }
  curl -s -m 20 -o "$T/body" "http://127.0.0.1:$DASH_PORT/api/v2/skills"
  assert_eq "$(jq -r '.skills | length' "$T/body")" "0" || return 1
  jq -e '.loading | index("skills") != null' "$T/body" >/dev/null || { echo "the first ask did not wait for the read"; return 1; }
  _sk_down
}

# A saved copy keeps the workspace list it was read with: while the registry is still
# answering, the first ask shows that list and names no loading workspace.
test_a_saved_copy_serves_its_workspace_list_while_the_registry_is_slow() {
  local ver saved feed tt
  ver="$(_sk_ver)"
  saved="$(_sk_saved_copy "$ver" saved-one | jq -c '.feed.workspaces = [{name: "alpha", products: ["widget"]}]')"
  SK_SAVED="$saved" SK_YQ_SLOW=4 _sk_boot
  tt="$(curl -s -m 20 -o "$T/body" -w '%{time_total}' "http://127.0.0.1:$DASH_PORT/api/v2/skills")"
  awk -v t="$tt" 'BEGIN { exit !(t < 0.5) }' || { echo "the first ask took ${tt}s with a saved copy (it waits on the registry)"; return 1; }
  feed="$(cat "$T/body")"
  assert_eq "$(jq -c '.workspaces' <<<"$feed")" '[{"name":"alpha","products":["widget"]}]' || return 1
  assert_eq "$(jq -c '.loading' <<<"$feed")" "[]" || return 1
  _sk_down
}

# A copy another build wrote is not served: a copy keyed by the release tag alone (the same
# for every build on main) waits for the read, as a start with no copy does.
test_a_saved_copy_from_another_build_is_not_served() {
  local saved
  saved="$(_sk_saved_copy "$(tr -d '[:space:]' < "$CEL_ROOT/VERSION")" saved-one)"
  SK_SAVED="$saved" SK_SLOW=3 _sk_boot
  curl -s -m 20 -o "$T/body" "http://127.0.0.1:$DASH_PORT/api/v2/skills"
  assert_eq "$(jq -r '.skills | map(.name) | join(",")' "$T/body")" "" || { echo "a copy from another build was served"; return 1; }
  _sk_down
}

# The ask after a change shows the change: the page reloads the list as soon as a change
# answers, and a list from before the change is never its answer.
test_the_ask_after_a_change_shows_the_change() {
  _sk_boot
  local i
  for i in $(seq 1 20); do
    curl -s -m 20 -o "$T/body" "http://127.0.0.1:$DASH_PORT/api/v2/skills"
    [ "$(jq -r '.loading | length' "$T/body")" = 0 ] && break; sleep 0.2
  done
  assert_eq "$(jq -r '.sets[0].workspaces_on | join(",")' "$T/body")" "alpha" || return 1
  echo 1 > "$T/state/slow"
  # cel writes the change before it answers
  printf '%s\n' '[{"set":"tidy-set","skills":["tidy-tips"],"workspaces_on":[]}]' > "$T/state/sets.json"
  assert_eq "$(_sk_post set-off '{"set":"tidy-set","ws":"alpha"}' -H "x-cel-csrf: $TOKEN")" "200" || return 1
  curl -s -m 20 -o "$T/body" "http://127.0.0.1:$DASH_PORT/api/v2/skills"
  assert_eq "$(jq -r '.sets[0].workspaces_on | length' "$T/body")" "0" || { echo "the ask after the change showed the list from before it"; return 1; }
  _sk_down
}

# A read that was already running when a change landed is not kept: the ask after the
# change shows the change, and the saved copy holds it too.
test_a_read_running_when_a_change_lands_is_not_kept_or_saved() {
  SK_SLOW=2 _sk_boot
  curl -s -m 20 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/v2/skills"
  # the start's read took its snapshot before this change and is still sleeping
  printf '%s\n' '[{"set":"tidy-set","skills":["tidy-tips"],"workspaces_on":[]}]' > "$T/state/sets.json"
  assert_eq "$(_sk_post set-off '{"set":"tidy-set","ws":"alpha"}' -H "x-cel-csrf: $TOKEN")" "200" || return 1
  curl -s -m 30 -o "$T/body" "http://127.0.0.1:$DASH_PORT/api/v2/skills"
  assert_eq "$(jq -r '.sets[0].workspaces_on | length' "$T/body")" "0" || { echo "the ask after the change showed the read from before it"; return 1; }
  assert_eq "$(jq -r '.feed.sets[0].workspaces_on | length' "$T/dash-state/dash-skills-feed.json")" "0" || { echo "the saved copy holds the list from before the change"; return 1; }
  _sk_down
}

# b138: the feed carries cel's audit (what was read when, the unread, the cost, the card, the trash) without a
# skill's path or text, and the server runs the monthly pass (`cel skills audit --tick`) as the owner's process.
test_the_feed_carries_the_audit_and_the_server_runs_the_monthly_pass() {
  CEL_DASH_SKILLS_TTL_MS=300 CEL_DASH_SKILLS_AUDIT_FIRST_MS=300 _sk_boot || return 1
  cat >"$T/state/audit.json" <<'JSON'
{"days":60,"at":"2026-12-17T09:00:00Z","reads":{"since":"2026-10-01T00:00:00Z","scanned_at":null,"covered_days":77,"logs":4},"count":2,"learned":4,
 "cost":{"per_token_chars":4,"box":{"now":{"count":2,"tokens":5000},"after":{"count":1,"tokens":2000}},"agent":{"now":5200,"after":2100}},
 "unread":[{"name":"old-draft","scope":"off","path":"/x/old-draft","last_read":null,"created":"2026-01-01T00:00:00Z","description":"d","tokens":1000},
           {"name":"gadget-notes","scope":"workspace:beta","path":"/x/gadget-notes","last_read":null,"created":"2026-01-01T00:00:00Z","description":"d","tokens":2000}],
 "trash":[{"name":"widget-steps","scope":"box","deleted_at":"2026-12-09T09:00:00Z","last_read":"2026-12-15T09:00:00Z","read_since":true}],
 "card":{"id":"42","state":"answered","count":2,"filed_at":"2026-12-01T00:00:00Z","answer":"Move them to trash","answered_at":"2026-12-16T09:00:00Z","reason":"waiting for the dashboard or his shell to do it","names":["old-draft"]}}
JSON
  local i feed
  for i in $(seq 1 40); do
    feed="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/skills")"
    [ "$(jq -r '.loading | length' <<<"$feed")" = 0 ] && [ "$(jq -r '.audit.count // 0' <<<"$feed")" != 0 ] && break; sleep 0.2
  done
  assert_eq "$(jq -r '.audit.count' <<<"$feed")" "2" || return 1
  assert_eq "$(jq -r '[.audit.unread[].name] | join(",")' <<<"$feed")" "old-draft,gadget-notes" || return 1
  assert_eq "$(jq -r '.audit.cost.agent | [.now, .after] | @csv' <<<"$feed")" "5200,2100" || return 1
  assert_eq "$(jq -r '.audit.trash[0].name + " " + (.audit.trash[0].read_since | tostring)' <<<"$feed")" "widget-steps true" || return 1
  assert_eq "$(jq -r '.audit.card.state + " " + .audit.card.answer + " " + .audit.card.reason' <<<"$feed")" "answered Move them to trash waiting for the dashboard or his shell to do it" || return 1
  assert_not_contains "$(jq -c .audit <<<"$feed")" "/x/old" || { echo "a skill path went to the page"; return 1; }
  for i in $(seq 1 30); do grep -q 'skills audit --tick --json' "$T/state/calls.log" 2>/dev/null && break; sleep 0.2; done
  assert_contains "$(_sk_calls)" "skills audit --tick --json" || { echo "the monthly pass never ran"; return 1; }
  _sk_down
}

# An unchanged list is the same answer, byte for byte, however often it is read again, so its compressed copy is made
# once: the page asks every 8 s and each ask starts a new read of cel. cel stamps its audit with the time of each read;
# that alone is not a change. A real change is a new answer.
test_the_answer_stays_the_same_bytes_across_reads_until_something_changes() {
  CEL_DASH_SKILLS_TTL_MS=200 _sk_boot || return 1
  local i n a b
  _sk_audit_at() { printf '{"days":60,"at":"%s","reads":null,"count":2,"learned":4,"cost":null,"unread":[],"trash":[],"card":null}\n' "$1" > "$T/state/audit.json"; }
  _sk_feed() { curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/skills"; }
  # asks, a little apart, until cel has been read twice more from start to end
  _sk_reread() {
    n="$(grep -c '^skills audit --json' "$T/state/calls.log")"
    for i in $(seq 1 80); do
      _sk_feed > /dev/null
      [ "$(grep -c '^skills audit --json' "$T/state/calls.log")" -ge $((n + 3)) ] && return 0
      sleep 0.25
    done
    echo "the list was not read again"; return 1
  }
  _sk_audit_at "2026-12-17T09:00:00Z"
  for i in $(seq 1 60); do
    a="$(_sk_feed)"
    [ "$(jq -r '"\(.loading | length) \(.audit.count // 0)"' <<<"$a")" = "0 2" ] && break; sleep 0.2
  done
  assert_eq "$(jq -r '.audit.count' <<<"$a")" "2" || return 1
  _sk_audit_at "2026-12-17T09:00:08Z"
  _sk_reread || return 1
  b="$(_sk_feed)"
  assert_eq "$b" "$a" || { echo "an unchanged list was a new answer after a re-read"; return 1; }
  printf '%s\n' '[{"set":"tidy-set","skills":["tidy-tips"],"workspaces_on":[]}]' > "$T/state/sets.json"
  _sk_reread || return 1
  b="$(_sk_feed)"
  assert_eq "$(jq -r '.sets[0].workspaces_on | length' <<<"$b")" "0" || { echo "a real change did not reach the page"; return 1; }
  [ "$(jq -r .at <<<"$b")" != "$(jq -r .at <<<"$a")" ] || { echo "the changed answer kept the old time"; return 1; }
  _sk_down
}
