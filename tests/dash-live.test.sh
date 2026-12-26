# shellcheck shell=bash
# A real CLI writing in the fixture HOME, and an open page following its SSE invalidations.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/dash-boot.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
rt_fixture_install # `cel decide` is the Rust runtime (lib/rt.sh)

_live_down() {
  if [ -n "${stream_pid:-}" ]; then kill "$stream_pid" 2>/dev/null || true; fi
  _dash_stop_group "${DASH_PID:-}"
  rm -rf -- "$T"
}
_live_boot() { # [the cel the dashboard runs]
  T=$(mktemp -d)
  trap _live_down EXIT
  mkdir -p "$T"/{bin,alpha,state,home,inbox,xdg/cel}
  export HOME="$T/home" CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" XDG_STATE_HOME="$T/xdg"
  export CEL_REX_STATE="$T/rex" CEL_SAMPLES_FILE="$T/state/samples.jsonl"
  export CEL_DASH_STATE_DIR="$T/state" CEL_DASH_CEL="${1:-$CEL_ROOT/bin/cel}" PRS_FILE="$T/state/prs.json"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\nrepos:\n  - name: widget\n    url: git@github.com:acme/widget.git\n' > "$T/alpha/workspace.yaml"
  printf '[{"number":9,"title":"clash","url":"https://example.invalid/pr/9","headRefName":"demo","headRefOid":"abc123","reviewDecision":"","updatedAt":"2026-12-17T00:00:00Z","isDraft":false,"statusCheckRollup":[],"author":{"login":"widget-bot"}}]' > "$PRS_FILE"
  cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in *--state\ open*) cat "$PRS_FILE" ;; *) printf '[]' ;; esac
STUB
  printf '#!/bin/sh\necho '\''{"result":{"agents":[],"workspaces":[],"panes":[]}}'\''\n' > "$T/bin/herdr"
  chmod +x "$T/bin/gh" "$T/bin/herdr"
  _live_launch
}
_live_launch() { # the dashboard on the state folder as it is: the first start, or one more after _dash_stop_group
  _dash_launch "$T/dash.log" "{\"name\":\"alpha\",\"wsdir\":\"$T/alpha\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\",\"slug\":\"acme/widget\"}],\"services\":[]}" "$T/bin:$PATH"
  base="http://127.0.0.1:$DASH_PORT/api/v2"
}
# A stand-in program swapped while the dashboard runs it: written beside and renamed over. Written in place, a start in that
# moment fails ("Text file busy") or reads half a script.
_live_stub() { # <name>, the script on stdin
  cat > "$T/bin/.$1.new" && chmod +x "$T/bin/.$1.new" && mv -f "$T/bin/.$1.new" "$T/bin/$1"
}
_live_wait() {
  local i
  for i in {1..50}; do grep -Fq "$1" "$T/events" && return 0; sleep 0.1; done
  printf 'Missing %s in live feed\n' "$1" >&2
  return 1
}
_live_open() {
  curl -fsSN -m 30 "$base/live?$1" > "$T/events" & stream_pid=$!
  _live_wait 'event: hello'
}
# Wait only for unfinished reads. A fully loaded old answer is a failure
# immediately, even if a later request would return the new skill.
# The budget (ms, default 5000) is the a1 speed criterion; a correctness-only
# check passes a wider one, since a fresh skills read runs cel and is slow on a loaded box.
_live_skills() {
  local want="${1:-}" start="${2:-$(date +%s%3N)}" budget="${3:-5000}" left body
  while (( (left = budget - $(date +%s%3N) + start) > 0 )); do
    body=$(curl -fsS -m "$(printf '%d.%03d' "$((left/1000))" "$((left%1000))")" "$base/skills") || { echo "Skills GET failed or exceeded the ${budget} ms budget" >&2; return 1; }
    if jq -e '.loading == []' <<<"$body" >/dev/null; then
      if [ -n "$want" ] && ! jq -e --arg name "$want" 'any(.skills[]; .name == $name)' <<<"$body" >/dev/null; then
        echo "Stale loaded skills: missing $want; got $(jq -c '[.skills[].name]' <<<"$body")" >&2
        return 1
      fi
      return 0
    fi
    sleep 0.1
  done
  echo "Skills still loading after ${budget} ms: $(jq -c '.loading' <<<"$body")" >&2
  return 1
}
_live_add() {
  printf -- '---\nname: gadget-notes\ndescription: Notes on a gadget.\n---\nfresh body\n' > "$T/fresh.md"
  CEL_DECIDE_TTY=1 "$CEL_ROOT/bin/cel" skills add --file "$T/fresh.md" --scope box
}

test_live_failed_probes_log_once_and_the_feed_recovers() {
  node --input-type=module <<'JS'
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { join } from 'node:path';
const { createLive } = await import(join(process.env.CEL_ROOT, 'tools/dash/live.mjs'));
let calls = 0, warnings = 0;
console.warn = () => warnings++;
const live = createLive({ interval: 10, snapshot() {
  calls++;
  if (calls === 2 || calls === 3) throw new Error('temporary read failure');
  return { skills: calls };
} });
const res = new EventEmitter();
res.writeHead = () => res;
await new Promise((resolve, reject) => {
  const timeout = setTimeout(() => reject(new Error('feed never resumed')), 2000);
  res.write = (data) => {
    if (data.includes('event: changed')) { clearTimeout(timeout); res.emit('close'); resolve(); }
  };
  live.attach({}, res, new URL('http://localhost/api/v2/live?w=/api/v2/skills'));
});
assert.equal(warnings, 1);
assert.equal(calls, 4);
JS
}

test_live_command_line_skill_reaches_an_open_page_within_five_seconds() {
  _live_boot
  _live_skills >/dev/null
  _live_open 'w=/api/v2/skills&w=/etc/passwd&w=/api/v2/../x'
  assert_contains "$(<"$T/events")" '"watching":1'
  _live_add
  local start; start=$(date +%s%3N)
  _live_wait '"url":"/api/v2/skills"'
  _live_skills gadget-notes "$start"
}

# No speed criterion here (a3 is about never answering with the old list), so
# the fresh read gets 30 s: on a loaded box a cold skills read alone can take over 5 s.
test_live_opening_skills_after_cli_write_never_returns_old_list() {
  _live_boot
  _live_skills "" "" 30000 >/dev/null
  _live_add
  _live_skills gadget-notes "" 30000
}

test_live_pushes_inbox_backlog_and_run_record_changes() {
  _live_boot
  local records="$T/alpha/.cel"
  mkdir -p "$records/products/widget" "$records/runs/widget/261208-090000-a1b2"
  curl -fsS "$base/home?ws=alpha" >/dev/null
  _live_open 'w=/api/v2/decisions&w=/api/v2/backlog&w=/api/v2/runs'
  printf '{"kind":"decision","title":"Pick a colour"}\n' >> "$T/inbox/alpha.jsonl"
  printf 'items: []\n' > "$records/products/widget/backlog.yaml"
  printf '{"step":"review"}\n' >> "$records/runs/widget/261208-090000-a1b2/events.jsonl"
  _live_wait '"url":"/api/v2/decisions"'
  _live_wait '"url":"/api/v2/backlog"'
  _live_wait '"url":"/api/v2/runs"'
}

test_live_agent_state_change_reaches_home() {
  _live_boot
  curl -fsS "$base/home?ws=alpha" >/dev/null
  _live_open 'w=/api/v2/home%3Fws%3Dalpha'
  local start; start=$(date +%s%3N)
  printf '#!/bin/sh\necho %s\n' "'{\"result\":{\"agents\":[{\"name\":\"widget-orch\",\"agent\":\"pi\",\"agent_status\":\"working\",\"cwd\":\"$T/alpha\",\"pane_id\":\"w0:p1\"}],\"workspaces\":[]}}'" | _live_stub herdr
  # Herdr has no per-agent receipt. The steward's pane sample signals the change.
  printf '{"panes":[{"cwd":"%s/alpha","status":"working"}]}\n' "$T" >> "$CEL_SAMPLES_FILE"
  # the first push may be a late part of the first answer, so this follows them as a page does
  _live_follow 'home?ws=alpha' 'any(.agents[]; .name=="widget-orch" and .status=="working")' 5000 "$start"
}

test_live_unchanged_roster_starts_no_children_then_rex_receipt_wakes_home() {
  export CEL_SPAWN_LOG="$(mktemp)" NODE_OPTIONS="--import=$CEL_ROOT/tests/lib/spawn-count.mjs"
  _live_boot
  mkdir -p "$CEL_REX_STATE"
  local start before
  start=$(source "$CEL_ROOT/lib/rex.sh"; _rex_pid_start "$$")
  jq -n --argjson pid "$$" --arg ps "$start" --arg cwd "$T/alpha" \
    '{name:"widget-orch",agent:"pi",agent_status:"idle",cwd:$cwd,workspace:$cwd,role:"orchestrator",backend:"rex",rex_session:"session:widget",rex_block:"block:1",pane_id:"rex/session:widget/block:1",pid:$pid,pid_start:$ps}' > "$CEL_REX_STATE/widget.json"
  curl -fsS "$base/home?ws=alpha" | jq -e 'any(.agents[]; .name=="widget-orch" and .status=="idle")'
  _live_open 'w=/api/v2/home%3Fws%3Dalpha'
  before=$(grep -c 'agent list' "$CEL_SPAWN_LOG")
  sleep 5
  assert_eq "$(grep -c 'agent list' "$CEL_SPAWN_LOG")" "$before"
  jq '.agent_status="working"' "$CEL_REX_STATE/widget.json" > "$T/next"
  mv "$T/next" "$CEL_REX_STATE/widget.json"
  _live_follow 'home?ws=alpha' 'any(.agents[]; .name=="widget-orch" and .status=="working")' 5000 "$(date +%s%3N)"
  assert_eq "$(grep -c 'agent list' "$CEL_SPAWN_LOG")" "$((before+1))"
}

# THE READS ARE AS SLOW AS THE BOX'S (b131): slower than the page waits. What a browser does, and nothing more: ask when
# the live feed names the url, never on a timer of its own.
_live_follow() { # <url path> <jq test> <budget ms> <start ms> [pushes already seen]: asks once per push, until the test holds
  local seen="${5:-0}" n body
  while [ $(( $(date +%s%3N) - $4 )) -lt "$3" ]; do
    n="$(grep -Fc "\"url\":\"/api/v2/$1\"" "$T/events" || true)"
    if [ "$n" -gt "$seen" ]; then
      seen="$n"; body="$(curl -fsS "$base/$1")"
      jq -e "$2" <<<"$body" >/dev/null && { echo "shown after $(( $(date +%s%3N) - $4 )) ms, $n pushes"; return 0; }
    fi
    sleep 0.05
  done
  echo "not shown within $3 ms after $seen pushes: $(jq -c '{loading, agents: [.agents[]?.name], items: [.items[]?.text]}' <<<"${body:-null}")" >&2
  return 1
}

test_live_an_agent_change_shows_when_its_slow_read_is_done() {
  _live_boot
  local ps; ps="$(source "$CEL_ROOT/lib/rex.sh"; _rex_pid_start "$$")"
  mkdir -p "$CEL_REX_STATE"
  jq -n --argjson pid "$$" --arg ps "$ps" --arg cwd "$T/alpha" \
    '{name:"widget-orch",agent:"pi",agent_status:"idle",cwd:$cwd,workspace:$cwd,role:"orchestrator",backend:"rex",rex_session:"session:widget",rex_block:"block:1",pane_id:"rex/session:widget/block:1",pid:$pid,pid_start:$ps}' > "$CEL_REX_STATE/widget.json"
  local i; for i in {1..30}; do curl -fsS "$base/home?ws=alpha" | jq -e 'any(.agents[]; .name=="widget-orch" and .status=="idle")' >/dev/null && break; sleep 0.2; done
  sleep 3.2 # past the re-read floor, as an agent that has been idle is
  cp -p "$T/bin/herdr" "$T/bin/herdr.base"
  printf '#!/bin/sh\nsleep 1.8\nexec "%s/bin/herdr.base" "$@"\n' "$T" | _live_stub herdr
  _live_open 'w=/api/v2/home%3Fws%3Dalpha'
  local start; start="$(date +%s%3N)"
  jq '.agent_status="working"' "$CEL_REX_STATE/widget.json" > "$T/next" && mv "$T/next" "$CEL_REX_STATE/widget.json"
  _live_follow 'home?ws=alpha' 'any(.agents[]; .name=="widget-orch" and .status=="working")' 5000 "$start"
}

# Home has an agent list from before; the new one takes 0.3 s. One ask after the change has the change, or says it is still
# reading the agents: an old list is never given as the whole answer (b108, the reviewer's finding on #852).
test_live_one_ask_after_an_agent_change_is_never_an_old_list_given_as_final() {
  _live_boot
  local i body; for i in {1..40}; do curl -fsS "$base/home?ws=alpha" | jq -e '.loading == []' >/dev/null && break; sleep 0.2; done
  sleep 3.2
  printf '#!/bin/sh\nsleep 0.3\necho %s\n' "'{\"result\":{\"agents\":[{\"name\":\"widget-orch\",\"agent\":\"pi\",\"agent_status\":\"working\",\"cwd\":\"$T/alpha\",\"pane_id\":\"w0:p1\"}],\"workspaces\":[]}}'" | _live_stub herdr
  printf '{"panes":[{"cwd":"%s/alpha","status":"working"}]}\n' "$T" >> "$CEL_SAMPLES_FILE"
  body="$(curl -fsS "$base/home?ws=alpha")"
  jq -e 'any(.agents[]; .name == "widget-orch" and .status == "working") or (.loading | index("agents") != null)' <<<"$body" >/dev/null ||
    { echo "an old agent list was given as final: $(jq -c '{loading, agents: [.agents[].name]}' <<<"$body")"; return 1; }
}

# After a restart the page shows its saved copy at once and the live read runs behind it. That read's answer goes to nobody,
# so the open page is told when it is in (b108): left to its own next look, it showed the live answer up to 2 s late. Every
# part is waited for here, so no part says it arrived late by itself.
test_live_a_page_on_its_saved_copy_is_told_when_the_live_answer_is_in() {
  export CEL_DASH_SNAPSHOT_FAST_MS=9000
  _live_boot
  local i body start
  for i in {1..60}; do curl -fsS "$base/home?ws=alpha" >/dev/null; compgen -G "$T/state/dash-saved/home.*" >/dev/null && break; sleep 0.2; done
  compgen -G "$T/state/dash-saved/home.*" >/dev/null || { echo "Home was never saved"; return 1; }
  printf '#!/bin/sh\nsleep 2\necho %s\n' "'{\"result\":{\"agents\":[{\"name\":\"widget-orch\",\"agent\":\"pi\",\"agent_status\":\"working\",\"cwd\":\"$T/alpha\",\"pane_id\":\"w0:p1\"}],\"workspaces\":[]}}'" | _live_stub herdr
  _dash_stop_group "$DASH_PID"; _live_launch
  _live_open 'w=/api/v2/home%3Fws%3Dalpha'
  start="$(date +%s%3N)"
  body="$(curl -fsS "$base/home?ws=alpha")"
  jq -e '.saved == true and (.loading | length > 0)' <<<"$body" >/dev/null || { echo "not the saved copy: $(jq -c '{saved, loading}' <<<"$body")"; return 1; }
  _live_follow 'home?ws=alpha' '(.saved | not) and .loading == [] and any(.agents[]; .name == "widget-orch")' 12000 "$start"
}

# The worst moment for a change: just after the roster was read, inside the 3 s before it may be read again. Every part of
# Home is late here, as on a busy box.
test_live_an_agent_change_just_after_a_read_still_shows_within_five_seconds() {
  export CEL_DASH_SNAPSHOT_FAST_MS=20
  _live_boot
  local i start
  _live_open 'w=/api/v2/home%3Fws%3Dalpha'
  for i in {1..40}; do curl -fsS "$base/home?ws=alpha" | jq -e '.loading | index("agents") | not' >/dev/null && break; sleep 0.1; done
  printf '#!/bin/sh\nsleep 0.8\necho %s\n' "'{\"result\":{\"agents\":[{\"name\":\"widget-orch\",\"agent\":\"pi\",\"agent_status\":\"working\",\"cwd\":\"$T/alpha\",\"pane_id\":\"w0:p1\"}],\"workspaces\":[]}}'" | _live_stub herdr
  start=$(date +%s%3N)
  printf '{"panes":[{"cwd":"%s/alpha","status":"working"}]}\n' "$T" >> "$CEL_SAMPLES_FILE"
  _live_follow 'home?ws=alpha' 'any(.agents[]; .name=="widget-orch" and .status=="working")' 5000 "$start"
}

_live_slow_merged() { # a merged list that takes as long as $T/state/slow says, and answers as it was when asked
  printf '[]' > "$T/state/merged.json"
  printf '#!/usr/bin/env bash\ncase "$*" in *--state\\ open*) cat "$PRS_FILE" ;; *--state\\ merged*|*merged:*) l="$(cat "%s/state/merged.json")"; echo x >> "%s/state/merged.asks"; [ ! -f "%s/state/slow" ] || sleep "$(cat "%s/state/slow")"; printf "%%s" "$l" ;; *) printf "[]" ;; esac\n' "$T" "$T" "$T" "$T" | _live_stub gh
  local i; for i in {1..30}; do curl -fsS "$base/news?ws=alpha" | jq -e '.loading == []' >/dev/null && break; sleep 0.2; done
}
_live_land_9() {
  jq -c --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" 'map(. + {mergedAt:$at, state:"MERGED"})' "$PRS_FILE" > "$T/state/next.json"
  mv "$T/state/next.json" "$T/state/merged.json"
  touch "$XDG_STATE_HOME/cel/pr-changed"
}

test_live_a_landed_pr_shows_in_the_news_when_its_slow_read_is_done() {
  _live_boot
  _live_slow_merged
  echo 1.8 > "$T/state/slow"
  _live_open 'w=/api/v2/news%3Fws%3Dalpha'
  local start; start="$(date +%s%3N)"
  _live_land_9
  _live_follow 'news?ws=alpha' 'any(.items[]; .kind=="landed" and .number==9)' 5000 "$start"
}

# It lands while the list from before it is still being read: that read's end is not the answer, and the page is told to
# ask for the one that is. The warm pass is off, so nothing else reads it.
test_live_a_pr_landing_during_a_slow_read_still_shows() {
  export CEL_DASH_FEED_WARM_MS=60000 CEL_DASH_REPO_TTL_MS=2 CEL_DASH_FEED_TTL_MS=500
  _live_boot
  _live_slow_merged
  echo 1.2 > "$T/state/slow"
  _live_open 'w=/api/v2/news%3Fws%3Dalpha'
  local n0 i; n0="$(wc -l < "$T/state/merged.asks")"
  for i in {1..30}; do
    curl -fsS "$base/news?ws=alpha" >/dev/null
    [ "$(wc -l < "$T/state/merged.asks")" -gt "$n0" ] && break
    sleep 0.1
  done
  [ "$(wc -l < "$T/state/merged.asks")" -gt "$n0" ] || { echo 'no read in flight'; return 1; }
  local start; start="$(date +%s%3N)"
  _live_land_9
  _live_follow 'news?ws=alpha' 'any(.items[]; .kind=="landed" and .number==9)' 5000 "$start"
}

# A SLOW READ THAT FAILS IS NOT SAID: said, the page would ask, the ask would run it again, and so on for as long as the
# page is open (b167 allows one page 20 spawns a minute).
test_live_slow_failing_reads_do_not_drive_the_page() {
  local W; W="$(mktemp -d)"
  printf '#!/usr/bin/env bash\ncase "$1" in fleet|quota) echo "$1" >> "%s/runs"; sleep 1.3; exit 1 ;; agent) exit 1 ;; esac\nexec "%s/bin/cel" "$@"\n' "$W" "$CEL_ROOT" > "$W/cel"; chmod +x "$W/cel"
  # decisions are read by the plane's own cel, which finds its bash on the PATH
  printf '#!/bin/bash\ncase "$*" in *"/bin/cel decide list "*) echo decide >> "%s/runs"; sleep 1.3; exit 1 ;; esac\nexec /bin/bash "$@"\n' "$W" > "$W/bash"; chmod +x "$W/bash"
  PATH="$W:$PATH" _live_boot "$W/cel"
  printf '#!/bin/sh\nsleep 1.3\nexit 1\n' | _live_stub herdr
  _live_open 'w=/api/v2/home%3Fws%3Dalpha'
  curl -fsS "$base/home?ws=alpha" >/dev/null
  local start seen=0 n asks=0; start="$(date +%s)"
  while [ $(( $(date +%s) - start )) -lt 12 ]; do
    n="$(grep -Fc '"url":"/api/v2/home?ws=alpha"' "$T/events" || true)"
    if [ "$n" -gt "$seen" ]; then seen="$n"; asks=$((asks + 1)); curl -fsS "$base/home?ws=alpha" >/dev/null; fi
    sleep 0.1
  done
  local fleet quota decide; fleet="$(grep -c fleet "$W/runs" || true)"; quota="$(grep -c quota "$W/runs" || true)"
  decide="$(grep -c decide "$W/runs" || true)" # two commands a read
  rm -rf "$W"
  echo "in 12 s: $asks pushed asks, $fleet fleet, $quota quota and $decide decide runs"
  [ "$fleet" -ge 1 ] && [ "$decide" -ge 1 ] || { echo 'a failing read never ran, so this proved nothing'; return 1; }
  # as it should be: 3 asks, 2 fleet, 2 quota, 4 decide, and one more ask now and then; driven by failures: 9, 7, 7, 14
  [ "$fleet" -le 4 ] && [ "$quota" -le 4 ] && [ "$decide" -le 8 ] && [ "$asks" -le 5 ]
}

test_live_landed_pr_invalidates_home_before_its_ttl() {
  _live_boot
  local i
  for i in {1..25}; do curl -fsS "$base/home?ws=alpha" | jq -e '.prs[0].number == 9' && break; sleep 0.2; done
  curl -fsS "$base/home?ws=alpha" | jq -e '.prs[0].number == 9'
  _live_open 'w=/api/v2/home%3Fws%3Dalpha'
  printf '[]' > "$PRS_FILE"
  touch "$XDG_STATE_HOME/cel/pr-changed"
  _live_follow 'home?ws=alpha' '.prs == [] and (.loading | index("prs") | not)' 5000 "$(date +%s%3N)"
}

# TWO CHANGES CLOSE TOGETHER. A source is read again at most once in three seconds, so the page's ask for the second
# change is answered with the list from before it: the page is told again when that change can be read.
_live_ask_row() { # <id> <title>
  printf '{"id":"%s","ts":"%s","kind":"decision","to":"owner","asker":"widget-orch","title":"%s","options":[{"label":"red","tradeoff":"loud"},{"label":"blue","tradeoff":"calm"}],"context":"The launch page needs a colour before the beta goes out and the beta waits on it."}\n' "$1" "$(date -Is)" "$2" >> "$T/inbox/alpha.jsonl"
}
_live_items() { # <title>...: the product's whole backlog
  jq -nc '{product:"widget", next:9, items:[$ARGS.positional | to_entries[] | {id:"b\(.key+1)", rank:(.key+1), title:.value, status:"ready", rev:1,
    acceptance:[], prs:[], created_at:"2026-12-01T00:00:00Z", updated_at:"2026-12-07T00:00:00Z"}]}' --args "$@" > "$T/next"
  mv "$T/next" "$T/alpha/.cel/products/widget/backlog.yaml"
}
# the whole backlog as the page reads it (b275): the first answer's open items, then the finished and the archived parts
_live_all() {
  { curl -fsS "$base/backlog?ws=alpha"; curl -fsS "$base/backlog/list?ws=alpha&part=done"; curl -fsS "$base/backlog/list?ws=alpha&part=archived"; } | jq -s '[.[0].items[], .[1].items[], .[2].items[]]'
}
_live_two_changes() { # <url path> <jq test of the first> <jq test of the second> <the second change...>
  local path="$1" one="$2" two="$3" start seen; shift 3
  _live_follow "$path" "$one" 8000 "$(date +%s%3N)" || { echo "the first change never showed: $(curl -fsS "$base/$path" | cut -c1-600)" >&2; return 1; }
  seen="$(grep -Fc "\"url\":\"/api/v2/$path\"" "$T/events" || true)"
  start="$(date +%s%3N)"; "$@"
  _live_follow "$path" "$two" 5000 "$start" "$seen"
}
test_live_a_second_ask_close_behind_the_first_shows() {
  _live_boot
  : > "$T/inbox/alpha.jsonl"
  curl -fsS "$base/decisions?ws=alpha" >/dev/null; sleep 3.2
  _live_open 'w=/api/v2/decisions%3Fws%3Dalpha'
  _live_ask_row 1000000000000000041 'Pick a colour'
  _live_two_changes 'decisions?ws=alpha' '[.items[].title] == ["Pick a colour"]' '.items | length == 2' _live_ask_row 1000000000000000042 'Pick a shape'
}
test_live_a_second_ask_close_behind_the_first_shows_on_home() {
  _live_boot
  : > "$T/inbox/alpha.jsonl"
  curl -fsS "$base/home?ws=alpha" >/dev/null; sleep 3.2
  _live_open 'w=/api/v2/home%3Fws%3Dalpha'
  _live_ask_row 1000000000000000041 'Pick a colour'
  _live_two_changes 'home?ws=alpha' '.needsYou.total == 1' '.needsYou.total == 2' _live_ask_row 1000000000000000042 'Pick a shape'
}
# On a busy box the read of the asks is slower than the page waits (1 s). The page is told when it is done, and the
# re-read window does not begin again at its end.
_live_slow_decide() { # <seconds>: boots with `cel decide list` that slow, answering as it was when asked
  local W; W="$(mktemp -d)"
  printf '#!/bin/bash\ncase "$*" in *"/bin/cel decide list "*) o="$(/bin/bash "$@")"; sleep %s; [ -z "$o" ] || printf "%%s\\n" "$o"; exit 0 ;; esac\nexec /bin/bash "$@"\n' "$1" > "$W/bash"; chmod +x "$W/bash"
  PATH="$W:$PATH" _live_boot
  : > "$T/inbox/alpha.jsonl"
  local i; for i in {1..40}; do curl -fsS "$base/decisions?ws=alpha" | jq -e '.loading == []' >/dev/null && break; sleep 0.2; done
  sleep 3.2
  _live_open 'w=/api/v2/decisions%3Fws%3Dalpha'
}
test_live_an_ask_shows_when_its_slow_read_is_done() {
  _live_slow_decide 1.6
  local start; start="$(date +%s%3N)"
  _live_ask_row 1000000000000000041 'Pick a colour'
  _live_follow 'decisions?ws=alpha' '.items | length == 1' 5000 "$start"
}
test_live_a_second_ask_shows_while_the_reads_are_slow() {
  _live_slow_decide 1.6
  _live_ask_row 1000000000000000041 'Pick a colour'
  _live_two_changes 'decisions?ws=alpha' '.items | length == 1' '.items | length == 2' _live_ask_row 1000000000000000042 'Pick a shape'
}
# Mail keeps arriving and each read outlasts the window: the page keeps the list it has, and the last ask still shows.
test_live_asks_stay_listed_while_a_long_read_runs() {
  _live_slow_decide 3.4
  _live_ask_row 1000000000000000041 'Pick a colour'
  _live_follow 'decisions?ws=alpha' '.items | length == 1' 12000 "$(date +%s%3N)"
  local start seen=0 n body k=1 blank=0 asked=0; start="$(date +%s%3N)"
  while [ $(( $(date +%s%3N) - start )) -lt 20000 ]; do
    if [ "$k" -lt 4 ] && [ $(( $(date +%s%3N) - start )) -gt $(( k * 1500 )) ]; then k=$((k + 1)); _live_ask_row "100000000000000005$k" "Pick a shape $k"; fi
    n="$(grep -Fc '"url":"/api/v2/decisions?ws=alpha"' "$T/events" || true)"
    if [ "$n" -gt "$seen" ]; then
      seen="$n"; asked=$((asked + 1)); body="$(curl -fsS "$base/decisions?ws=alpha")"
      jq -e '(.items | type) == "array" and (.items | length) >= 1' <<<"$body" >/dev/null || blank=$((blank + 1))
      jq -e '(.items | length) == 4 and .loading == []' <<<"$body" >/dev/null && break
    fi
    sleep 0.05
  done
  echo "$asked asks, $blank of them without the list; at the end $(jq -c '[(.items | length), .loading]' <<<"$body")"
  [ "$blank" = 0 ] && jq -e '(.items | length) == 4' <<<"$body" >/dev/null
}
# A risk card is open and its record is written all the time: the gate that counts it runs once in the window, however
# many pages ask, and the page still ends on the last record.
test_live_a_busy_risk_record_runs_its_gate_once_in_the_window() {
  _live_boot
  mkdir -p "$T/alpha/.cel/checkpoint"; : > "$T/alpha/.cel/checkpoint/widget.jsonl"
  printf '#!/bin/bash\ncase "$*" in *"gate.py page "*) echo x >> "%s/gates" ;; esac\nPATH="${PATH#*:}" exec python3 "$@"\n' "$T" > "$T/bin/python3"; chmod +x "$T/bin/python3"
  printf '{"id":"1000000000000000061","ts":"%s","kind":"decision","to":"owner","asker":"checkpoint","group_key":"checkpoint-labels:widget","prs":[{"ref":"widget#9"}],"title":"Risk check: widget#9","options":[{"label":"Land","tradeoff":"ship it"},{"label":"Block","tradeoff":"hold it"}],"context":"The checkpoint rated this change and asks which way it should go before it can land on main."}\n' "$(date -Is)" > "$T/inbox/alpha.jsonl"
  local i; for i in {1..40}; do curl -fsS "$base/decisions?ws=alpha" | jq -e '(.items | length) == 1' >/dev/null && break; sleep 0.2; done
  [ -s "$T/gates" ] || { echo 'the gate never ran, so this proves nothing'; return 1; }
  sleep 3.2; : > "$T/gates"
  local start end; start="$(date +%s)"
  while [ $(( $(date +%s) - start )) -lt 9 ]; do
    printf '\n' >> "$T/alpha/.cel/checkpoint/widget.jsonl"
    curl -fsS "$base/decisions?ws=alpha" >/dev/null & curl -fsS "$base/checkpoint?ws=alpha" >/dev/null & curl -fsS "$base/decisions?ws=alpha&filter=all" >/dev/null
    sleep 0.3
  done
  end="$(wc -l < "$T/gates")"; echo "$end gate runs in 9 s"
  [ "$end" -ge 2 ] && [ "$end" -le 4 ]
}
_live_event() { printf '%s\n' "$1" >> "$T/alpha/.cel/runs/widget/261207-100000-a1b2/events.jsonl"; }
_live_cost_1='{"seq":2,"at":"2026-12-07T10:01:00Z","by":"steward","event":"cost","note":"the first","step":"intake","usd":0.25}'
_live_run_record() {
  mkdir -p "$T/alpha/.cel/runs/widget/261207-100000-a1b2" "$T/alpha/.cel/pipelines"
  # the example names the box's reviewer and QA agent: the box declares them, as a box that runs it does
  mkdir -p "$XDG_DATA_HOME/cel/shared" && printf '%s\n' 'version: 1' 'agents:' '  - name: reviewer' '    kind: reviewer' '  - name: qa' '    kind: qa' '    focus: browser' > "$XDG_DATA_HOME/cel/shared/agents.yaml"
  awk '/^```yaml$/ && !seen {seen=on=1; next} on && /^```$/ {exit} on {sub(/^pipeline: celestial$/, "pipeline: widget"); print}' "$CEL_ROOT/docs/pipelines.md" > "$T/alpha/.cel/pipelines/widget.yaml"
  _live_event "$(yq -c '{seq:1,at:"2026-12-07T10:00:00Z",by:"owner",event:"run_created",pipeline:.,start:"owner",input:{}}' "$T/alpha/.cel/pipelines/widget.yaml")"
}
test_live_a_second_run_step_close_behind_the_first_shows() {
  _live_boot
  _live_run_record
  curl -fsS "$base/runs?ws=alpha" >/dev/null; sleep 3.2
  _live_open 'w=/api/v2/runs%3Fws%3Dalpha'
  _live_event "$_live_cost_1"
  _live_two_changes 'runs?ws=alpha' 'any(.runs[]; .cost_usd == 0.25)' 'any(.runs[]; .cost_usd == 0.75)' \
    _live_event '{"seq":3,"at":"2026-12-07T10:02:00Z","by":"steward","event":"cost","note":"the second","step":"intake","usd":0.5}'
}
_live_skill() { # <name>
  printf -- '---\nname: %s\ndescription: Notes on a gadget.\n---\nfresh body\n' "$1" > "$T/$1.md"
  CEL_DECIDE_TTY=1 "$CEL_ROOT/bin/cel" skills add --file "$T/$1.md" --scope box
}
test_live_a_second_skill_close_behind_the_first_shows() {
  _live_boot
  _live_skills "" "" 30000 >/dev/null; sleep 3.2
  _live_open 'w=/api/v2/skills'
  _live_skill gadget-notes
  _live_two_changes skills 'any(.skills[]; .name == "gadget-notes")' 'any(.skills[]; .name == "widget-notes")' _live_skill widget-notes
}
# an edit costs one list: the open and the done items together, and the archive only when its own file moved
test_live_a_backlog_edit_is_one_list() {
  local W i; W="$(mktemp -d)"
  printf '#!/usr/bin/env bash\n[ "$1 $2" != "backlog list" ] || echo "$*" >> "%s/runs"\nexec "%s/bin/cel" "$@"\n' "$W" "$CEL_ROOT" > "$W/cel"; chmod +x "$W/cel"
  _live_boot "$W/cel"
  mkdir -p "$T/alpha/.cel/products/widget"; _live_items 'A small widget'
  for i in {1..40}; do curl -fsS "$base/backlog?ws=alpha" | jq -e '.items | length == 1' >/dev/null && break; sleep 0.2; done
  sleep 4; : > "$W/runs"
  _live_items 'A small widget' 'A red widget'
  for i in {1..40}; do curl -fsS "$base/backlog?ws=alpha" | jq -e '.items | length == 2' >/dev/null && break; sleep 0.2; done
  assert_eq "$(wc -l < "$W/runs")" 1 || { cat "$W/runs"; return 1; }
  sleep 4; : > "$W/runs"
  printf 'version: 1\nproduct: widget\nnext: 90\nitems: []\n' > "$T/next"; mv "$T/next" "$T/alpha/.cel/products/widget/backlog.archive.yaml"
  curl -fsS "$base/backlog?ws=alpha" >/dev/null; sleep 2
  assert_eq "$(grep -c -- --archived "$W/runs")" 1 || { cat "$W/runs"; return 1; }
}
# an archive move writes the archive, then the working file: a page that asked between the two still has the item after
test_live_an_item_archived_while_the_page_asks_is_not_lost() {
  _live_boot
  local d="$T/alpha/.cel/products/widget" i; mkdir -p "$d"; _live_items 'A small widget' 'A red widget'
  jq -c '.items |= map(.status = "accepted")' "$d/backlog.yaml" > "$T/next"; mv "$T/next" "$d/backlog.yaml"
  for i in {1..40}; do _live_all | jq -e 'length == 2 and all(.status == "accepted")' >/dev/null && break; sleep 0.2; done
  sleep 3.2
  jq -c '.items |= map(select(.id == "b2") | .rank = null)' "$d/backlog.yaml" > "$T/next"; mv "$T/next" "$d/backlog.archive.yaml"
  for i in {1..12}; do curl -fsS "$base/backlog?ws=alpha" >/dev/null; sleep 0.3; done
  jq -c '.items |= map(select(.id == "b1"))' "$d/backlog.yaml" > "$T/next"; mv "$T/next" "$d/backlog.yaml"
  for i in {1..40}; do _live_all | jq -e '[.[] | [.id, .archived == true]] | sort == [["b1", false], ["b2", true]]' >/dev/null && return 0; sleep 0.2; done
  echo "after the move: $(_live_all | jq -c '[.[] | [.id, .archived]]')"; return 1
}
# the same move while one read runs: `--archived` is quick and `--status` slow here, and the working file is written
# between them, so lists made side by side would each miss the item
test_live_an_item_archived_between_the_two_lists_is_not_lost() {
  local W i; W="$(mktemp -d)"
  cat > "$W/cel" <<EOF
#!/usr/bin/env bash
if [ "\$1 \$2" = "backlog list" ] && [ -f "$W/slow" ]; then case " \$* " in *" --status "*) echo x >> "$W/started"; sleep 2 ;; esac; fi
exec "$CEL_ROOT/bin/cel" "\$@"
EOF
  chmod +x "$W/cel"
  _live_boot "$W/cel"
  local d="$T/alpha/.cel/products/widget"; mkdir -p "$d"; _live_items 'A small widget' 'A red widget'
  jq -c '.items |= map(.status = "accepted")' "$d/backlog.yaml" > "$T/next"; mv "$T/next" "$d/backlog.yaml"
  for i in {1..40}; do _live_all | jq -e 'length == 2 and all(.status == "accepted")' >/dev/null && break; sleep 0.2; done
  sleep 3.2
  touch "$W/slow"
  jq -c '.items |= map(select(.id == "b2") | .rank = null)' "$d/backlog.yaml" > "$T/next"; mv "$T/next" "$d/backlog.archive.yaml"
  curl -fsS "$base/backlog?ws=alpha" >/dev/null &
  for i in {1..50}; do [ -s "$W/started" ] && break; sleep 0.1; done
  sleep 1.2 # --archived, had it been started too, has read the old working file by now
  jq -c '.items |= map(select(.id == "b1"))' "$d/backlog.yaml" > "$T/next"; mv "$T/next" "$d/backlog.yaml"
  rm -f "$W/slow"
  for i in {1..50}; do _live_all | jq -e '[.[] | [.id, .archived == true]] | sort == [["b1", false], ["b2", true]]' >/dev/null && return 0; sleep 0.2; done
  echo "after the move: $(_live_all | jq -c '[.[] | [.id, .archived]]')"; return 1
}
# A PAGE KEEPS ITS LIST WHILE THE NEW ONE LOADS (b238). Each feed holds two rows; its read then takes 3 s, past the page's
# wait of 1 s, and one change is made. Every ask until the new list is in answers two rows or more and names what it is
# still reading, and the last one is the new list: an ask during the read is never given the old list as final. The list it
# holds is shown at once (b108): the quickest of those answers takes under 700 ms, where waiting out the page's wait takes 1 s.
# Skills waits for its own write, so it is not timed.
_live_slow_boot() { # the dashboard's cel and gh take 3 s while $T/state/slow is there; gh answers as it was when asked
  local W; W="$(mktemp -d)"
  printf '#!/usr/bin/env bash\necho "$*" >> "$CEL_DASH_STATE_DIR/cel.asks"\n[ ! -f "$CEL_DASH_STATE_DIR/slow" ] || sleep 3\nexec "%s/bin/cel" "$@"\n' "$CEL_ROOT" > "$W/cel"; chmod +x "$W/cel"
  _live_boot "$W/cel"
  printf '#!/usr/bin/env bash\ncase "$*" in *--state\\ open*) l="$(cat "$PRS_FILE")" ;; *--state\\ merged*|*merged:*) l="$(cat "%s/state/merged.json" 2>/dev/null || echo "[]")" ;; *) l="[]" ;; esac\n[ ! -f "%s/state/slow" ] || sleep 3\nprintf "%%s" "$l"\n' "$T" "$T" | _live_stub gh
}
_live_keeps() { # <url path> <jq: the rows' names, sorted> <the names before> <the names after> <the change...>
  local path="$1" names="$2" before="$3" after="$4" i body got asks=0 behind=0 t0 took quickest=99999; shift 4
  for i in {1..60}; do curl -fsS "$base/$path" | jq -e "(.loading == []) and ($names) == $before" >/dev/null && break; sleep 0.2; done
  [ "$i" -lt 60 ] || { echo "$path never held $before: $(curl -fsS "$base/$path" | cut -c1-600)"; return 1; }
  sleep 3.2; touch "$T/state/slow"
  "$@" || return 1
  local end=$((SECONDS + 15))
  while [ "$SECONDS" -lt "$end" ]; do
    t0="$(date +%s%3N)"; body="$(curl -fsS "$base/$path")"; took=$(( $(date +%s%3N) - t0 )); asks=$((asks + 1)); got="$(jq -c "$names" <<<"$body")"
    [ "$(jq length <<<"$got")" -ge 2 ] || { echo "$path, ask $asks: $got, loading $(jq -c .loading <<<"$body")"; return 1; }
    if jq -e '.loading != []' <<<"$body" >/dev/null; then behind=$((behind + 1)); [ "$took" -ge "$quickest" ] || quickest="$took"; elif [ "$got" = "$after" ]; then break
    else echo "$path, ask $asks: the list from before, given as final: $got"; return 1; fi
    sleep 0.2
  done
  assert_eq "$got" "$after" || return 1
  [ "$behind" -gt 0 ] || { echo "$path never said it was still reading"; return 1; }
  [ "$path" = skills ] || [ "$quickest" -lt 700 ] || { echo "$path held its list back: the quickest answer took $quickest ms"; return 1; }
}
test_live_the_backlog_keeps_its_items_during_a_slow_read() {
  _live_slow_boot; mkdir -p "$T/alpha/.cel/products/widget"; _live_items 'A small widget' 'A red widget'
  _live_keeps 'backlog?ws=alpha' '[.items[].title] | sort' '["A red widget","A small widget"]' '["A blue widget","A small widget"]' _live_items 'A small widget' 'A blue widget'
}
test_live_runs_keep_their_rows_during_a_slow_read() {
  _live_slow_boot; _live_run_record
  local d="$T/alpha/.cel/runs/widget"; mkdir -p "$d/261207-100001-a1b3"; cp "$d/261207-100000-a1b2/events.jsonl" "$d/261207-100001-a1b3/events.jsonl"
  _live_keeps 'runs?ws=alpha' '[.runs[].cost_usd // 0] | sort' '[0,0]' '[0,0.25]' _live_event "$_live_cost_1"
}
test_live_pipelines_keep_their_rows_during_a_slow_read() {
  _live_slow_boot; _live_run_record
  # gadget is no product of the workspace, so its file is not valid; widget's stops being so
  local p="$T/alpha/.cel/pipelines"; sed 's/^pipeline: widget$/pipeline: gadget/' "$p/widget.yaml" > "$p/gadget.yaml"
  _live_break() { printf 'pipeline: widget\n' > "$T/next"; mv "$T/next" "$p/widget.yaml"; }
  _live_keeps 'pipelines?ws=alpha' '[.products[] | "\(.name) \(.pipeline)" | select(endswith("valid"))] | sort' '["gadget invalid","widget valid"]' '["gadget invalid","widget invalid"]' _live_break
}
# A second change lands while the first one is being read (the reviewer's finding on #852). The page's wait is long here, so
# each ask waits for the read it joins: that read began before the second change and must not be given as the whole answer.
_live_two_pipelines() { # <asks before the changes: 1, the page's answer is not kept yet; 3, it is>
  export CEL_DASH_SNAPSHOT_FAST_MS=9000 CEL_DASH_HELD_WAIT_MS=9000
  _live_slow_boot; _live_run_record
  # this cel reads first and is slow to answer: the other one waits, then reads, and so would have the second change too
  printf '#!/usr/bin/env bash\nout="$("%s/bin/cel" "$@")"; rc=$?\n[ ! -f "$CEL_DASH_STATE_DIR/slow" ] || sleep 3\nprintf "%%s\\n" "$out"; exit $rc\n' "$CEL_ROOT" > "$T/cel.new"
  chmod +x "$T/cel.new"; mv "$T/cel.new" "$CEL_DASH_CEL"
  local p="$T/alpha/.cel/pipelines" names='[.products[] | select(.pipeline == "valid" or .pipeline == "invalid") | .name] | sort' i body first
  _live_add() { printf 'pipeline: %s\n' "$1" > "$T/next"; mv "$T/next" "$p/$1.yaml"; }
  for i in {1..40}; do curl -fsS "$base/pipelines?ws=alpha" | jq -e "(.loading == []) and ($names) == [\"widget\"]" >/dev/null && break; sleep 0.2; done
  [ "$i" -lt 40 ] || { echo "widget's pipeline was never read"; return 1; }
  for ((i = 1; i < $1; i++)); do curl -fsS "$base/pipelines?ws=alpha" >/dev/null; done
  sleep 3.2; touch "$T/state/slow"
  _live_add gadget; curl -fsS "$base/pipelines?ws=alpha" > /dev/null & first=$!   # the read of the first change
  sleep 1.5; _live_add plain
  for i in {1..6}; do body="$(curl -fsS "$base/pipelines?ws=alpha")"; jq -e '.loading == []' <<<"$body" >/dev/null && break; done
  wait "$first"
  assert_eq "$(jq -c "$names" <<<"$body")" '["gadget","plain","widget"]'
}
test_live_a_change_during_a_read_is_in_the_first_final_answer_with_none_kept() { _live_two_pipelines 1; }
test_live_a_change_during_a_read_is_in_the_first_final_answer_with_one_kept() { _live_two_pipelines 3; }
# The Inbox: the ask right after a card arrives starts the read, and one made while it runs is not given the list from before
# as the whole answer (b108; seen in CI on 24 December, dash-v2-approvals).
test_live_the_inbox_keeps_its_cards_during_a_slow_read() {
  _live_slow_decide 1.6; _live_ask_row 1000000000000000071 'Pick a colour'; _live_ask_row 1000000000000000072 'Pick a name'
  _live_keeps 'decisions?ws=alpha' '[.items[].title] | sort' '["Pick a colour","Pick a name"]' '["Pick a colour","Pick a day","Pick a name"]' _live_ask_row 1000000000000000073 'Pick a day'
}
test_live_skills_keep_their_rows_during_a_slow_read() {
  export CEL_DASH_SKILLS_WRITE_WAIT_MS=1000
  _live_slow_boot; _live_skill gadget-notes; _live_skill widget-notes
  _live_keeps skills '[.skills[].name | select(endswith("et-notes") or . == "gizmo-notes")] | sort' '["gadget-notes","widget-notes"]' '["gadget-notes","gizmo-notes","widget-notes"]' _live_skill gizmo-notes
}
_live_keeps_prs() { # <url path>: PRs 9 and 10 are open, then 11 is as well
  _live_slow_boot
  local _live_pr; _live_pr="$(<"$PRS_FILE")"; _live_landed 9 10
  _live_keeps "$1" '[.prs[].number] | sort' '[9,10]' '[9,10,11]' _live_landed 9 10 11
}
test_live_home_keeps_the_open_prs_during_a_slow_read() { _live_keeps_prs 'home?ws=alpha'; }
test_live_pulls_keep_the_open_prs_during_a_slow_read() { _live_keeps_prs 'pulls?ws=alpha'; }
# The read of a landing outlasts even the repo's budget, and another page asks for the same lists meanwhile: the held list
# is not kept as the answer, and the page ends on the new one with nothing still read.
_live_late_landing() { # <url path>
  export CEL_DASH_REPO_BUDGET_MS=1000
  _live_slow_boot
  local _live_pr; _live_pr="$(<"$PRS_FILE")"; _live_landed 9 10
  _live_land_and_ask() { _live_landed 10 11; ( for _ in {1..30}; do curl -fsS "$base/fleet?ws=alpha" >/dev/null; sleep 0.5; done ) & }
  _live_keeps "$1" '[.prs[].number] | sort' '[9,10]' '[10,11]' _live_land_and_ask
}
test_live_home_shows_a_landing_whose_read_outlasts_the_budget() { _live_late_landing 'home?ws=alpha'; }
test_live_pulls_show_a_landing_whose_read_outlasts_the_budget() { _live_late_landing 'pulls?ws=alpha'; }
# while the open PRs are held, no approvals run is started for them: the next one asks for the PRs that are open now
test_live_a_held_pr_list_starts_no_approvals_run() {
  export CEL_DASH_APPROVALS_TTL_MS=3000
  _live_slow_boot
  local _live_pr; _live_pr="$(<"$PRS_FILE")"; _live_landed 9 10
  _live_land() { : > "$T/state/cel.asks"; _live_landed 10 11; }
  _live_keeps 'home?ws=alpha' '[.prs[].number] | sort' '[9,10]' '[10,11]' _live_land || return 1
  local i; for i in {1..40}; do grep -q '^pr approvals ' "$T/state/cel.asks" && break; curl -fsS "$base/home?ws=alpha" >/dev/null; sleep 0.2; done
  assert_eq "$(grep '^pr approvals ' "$T/state/cel.asks" | head -1 | grep -oE 'widget#[0-9]+' | sort | tr '\n' ' ')" "widget#10 widget#11 "
}
_live_merged() { # <the numbers of the merged PRs>
  jq -c --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson ns "$1" '.[0] as $p | [$ns[] | . as $n | $p + {number: $n, mergedAt: $at, state: "MERGED"}]' "$PRS_FILE" > "$T/state/next.json"
  mv "$T/state/next.json" "$T/state/merged.json"; mkdir -p "$XDG_STATE_HOME/cel"; touch "$XDG_STATE_HOME/cel/pr-changed"
}
test_live_pulls_keep_the_merged_prs_during_a_slow_read() {
  export CEL_DASH_REPO_BUDGET_MS=1000
  _live_slow_boot; _live_merged '[7,8]'
  _live_keeps 'pulls?ws=alpha&state=merged' '[.prs[].number] | sort' '[7,8]' '[6,7,8]' _live_merged '[6,7,8]'
}
test_live_a_second_backlog_edit_close_behind_the_first_shows() {
  _live_boot
  mkdir -p "$T/alpha/.cel/products/widget"; _live_items 'A small widget'
  curl -fsS "$base/backlog?ws=alpha" >/dev/null; sleep 3.2
  _live_open 'w=/api/v2/backlog%3Fws%3Dalpha'
  _live_items 'A small widget' 'A red widget'
  _live_two_changes 'backlog?ws=alpha' '.items | length == 2' '.items | length == 3' _live_items 'A small widget' 'A red widget' 'A blue widget'
}

# A source that changed and then cannot be read: the page is not kept asking for it. A failure's hold is 4 s here, not a
# minute: longer than live.mjs's second look, 3 s after a change, so that look asks inside the hold.
test_live_a_changed_source_that_fails_to_read_does_not_drive_the_page() {
  local W; W="$(mktemp -d)"
  export CEL_DASH_KEYED_TTL_MS=4000 CEL_DASH_REREAD_FLOOR_MS=500
  printf '#!/usr/bin/env bash\nif [ -f "%s/fail" ]; then case "$1" in backlog|pipeline) echo "$1" >> "%s/runs"; exit 1 ;; esac; fi\nexec "%s/bin/cel" "$@"\n' "$W" "$W" "$CEL_ROOT" > "$W/cel"; chmod +x "$W/cel"
  printf '#!/bin/bash\nif [ -f "%s/fail" ]; then case "$*" in *"/bin/cel decide list "*) echo decide >> "%s/runs"; exit 1 ;; esac; fi\nexec /bin/bash "$@"\n' "$W" "$W" > "$W/bash"; chmod +x "$W/bash"
  PATH="$W:$PATH" _live_boot "$W/cel"
  mkdir -p "$T/alpha/.cel/products/widget"; _live_items 'A small widget'
  : > "$T/inbox/alpha.jsonl"
  _live_run_record
  local f; for f in decisions backlog runs; do curl -fsS "$base/$f?ws=alpha" >/dev/null; done; sleep 1.2
  _live_open 'w=/api/v2/decisions%3Fws%3Dalpha&w=/api/v2/backlog%3Fws%3Dalpha&w=/api/v2/runs%3Fws%3Dalpha'
  touch "$W/fail"
  _live_ask_row 1000000000000000041 'Pick a colour'; _live_items 'A small widget' 'A red widget'; _live_event "$_live_cost_1"
  local start n; declare -A seen=(); local asks=0; start="$(date +%s)"
  while [ $(( $(date +%s) - start )) -lt 24 ]; do
    for f in decisions backlog runs; do
      n="$(grep -Fc "\"url\":\"/api/v2/$f?ws=alpha\"" "$T/events" || true)"
      if [ "$n" -gt "${seen[$f]:-0}" ]; then seen[$f]="$n"; asks=$((asks + 1)); curl -fsS "$base/$f?ws=alpha" >/dev/null || true; fi
    done
    sleep 0.1
  done
  local decide backlog pipeline; decide="$(grep -c decide "$W/runs" || true)"; backlog="$(grep -c backlog "$W/runs" || true)"; pipeline="$(grep -c pipeline "$W/runs" || true)"
  rm -rf "$W"
  echo "in 24 s: $asks pushed asks, $decide decide, $backlog backlog and $pipeline pipeline runs"
  [ "$decide" -ge 1 ] && [ "$backlog" -ge 1 ] && [ "$pipeline" -ge 1 ] || { echo 'a failing read never ran, so this proved nothing'; return 1; }
  [ "$asks" -le 9 ] # two for each page; said after failures, it was 33
}

# TWO PRS LAND A SECOND APART, as a queue of approved ones does. The list is read from the forge, slower than the page waits.
_live_open_pr() { jq -c --argjson n "$1" '.[0] + {number:$n, title:"widget \($n)", url:"https://example.invalid/pr/\($n)", headRefName:"demo-\($n)"}' <<<"$_live_pr"; }
_live_landed() { # <the PRs still open...>: what cel pr land leaves (forge_pr_mark_changed)
  local n; { for n in "$@"; do _live_open_pr "$n"; done; } | jq -sc . > "$T/state/next.json"; mv "$T/state/next.json" "$PRS_FILE"
  mkdir -p "$XDG_STATE_HOME/cel/pr-changed.d"; touch "$XDG_STATE_HOME/cel/pr-changed.d/alpha__widget" "$XDG_STATE_HOME/cel/pr-changed"
}
_live_two_landings() { # <url path> <jq: the numbers of the open PRs it shows>
  _live_boot
  local _live_pr start i; _live_pr="$(<"$PRS_FILE")"
  _live_landed 9 10 11
  for i in {1..50}; do curl -fsS "$base/$1" | jq -e "$2 == [9,10,11]" >/dev/null && break; sleep 0.2; done
  [ "$i" -lt 50 ] || { echo "the open PRs never showed: $(curl -fsS "$base/$1" | cut -c1-600)" >&2; return 1; }
  printf '#!/usr/bin/env bash\ncase "$*" in *--state\\ open*) l="$(cat "$PRS_FILE")"; sleep 1.2; printf "%%s" "$l" ;; *) printf "[]" ;; esac\n' | _live_stub gh
  sleep 3.2
  _live_open "w=/api/v2/$(jq -rn --arg p "$1" '$p | @uri')"
  # the page is asking for the first landing when the second comes, a second on: five seconds from that one
  start="$(date +%s%3N)"; _live_landed 10 11
  ( sleep 1; _live_landed 11 ) &
  _live_follow "$1" "$2 == [11]" 6000 "$start"
}
test_live_a_second_landing_close_behind_the_first_shows_on_home() { _live_two_landings 'home?ws=alpha' '([.prs[].number] | sort)'; }
test_live_a_second_landing_close_behind_the_first_shows_on_pulls() { _live_two_landings 'pulls?ws=alpha' '([.. | objects | select(has("number") and has("repo")) | .number] | unique)'; }

# A VERDICT RECORDED ON THIS BOX (b233): two workspaces, each with PR 9; `cel pr approvals` answers from the workspace's
# review file, as it was when asked, 0.6 s later, and each run is logged with its workspace.
_live_verdict() { # <workspace> <approved|changes>
  jq -nc --arg v "$2" --arg h "$(cat "$T/state/head" 2>/dev/null || echo abc123)" '{"widget#9": {verdict:$v, head:$h, at:(now | todate)}}' > "$T/state/next.json"
  mv "$T/state/next.json" "$T/$1/.cel/solo-reviews.json"
}
_live_reviews_boot() {
  local W i; W="$(mktemp -d)"
  cat > "$W/cel" <<EOF
#!/usr/bin/env bash
if [ "\$1 \$2" = "pr approvals" ]; then
  ws=""; refs=(); shift 2
  while [ \$# -gt 0 ]; do case "\$1" in --workspace) ws="\$2"; shift 2 ;; --json) shift ;; *) refs+=("\$1"); shift ;; esac; done
  echo "\$ws" >> "$W/approvals"
  v="\$(jq -r '."widget#9".verdict // "pending"' "\$T/\$ws/.cel/solo-reviews.json" 2>/dev/null || echo pending)"; sleep 0.6
  jq -nc --arg v "\$v" --arg h "\$(cat "\$T/state/head" 2>/dev/null || echo abc123)" '[\$ARGS.positional[] | {ref:., head:\$h, reason:null, reviewers:[], state:\$v}]' --args "\${refs[@]}"; exit 0
fi
exec "$CEL_ROOT/bin/cel" "\$@"
EOF
  chmod +x "$W/cel"; REVIEW_LOG="$W/approvals"; : > "$REVIEW_LOG"
  export T; _live_boot "$W/cel"
  mkdir -p "$T/alpha/.cel" "$T/beta/.cel"
  sed 's/^name: alpha/name: beta/' "$T/alpha/workspace.yaml" > "$T/beta/workspace.yaml"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  beta: {path: "%s/beta"}\n' "$T" "$T" > "$CEL_REGISTRY"
  _live_verdict alpha pending; _live_verdict beta pending
  for i in {1..60}; do curl -fsS "$base/home?ws=all" | jq -e '([.prs[].ws] | sort) == ["alpha","beta"] and .loading == [] and .approvals_as_of != null' >/dev/null && break; sleep 0.3; done
  [ "$i" -lt 60 ] || { echo "Home never settled: $(curl -fsS "$base/home?ws=all" | jq -c '{loading, unavailable, prs}')"; return 1; }
  sleep 4 # past the re-read floor, and past any second look at the first files
}
_live_reviewed() { printf '([.. | objects | select(.ws == "alpha" and .number == 9) | .review // empty] | length > 0 and all(. == "%s"))' "$1"; }
_live_verdict_shows() { # <url path>
  _live_reviews_boot || return 1
  _live_open "w=/api/v2/$(jq -rn --arg p "$1" '$p | @uri')"
  local start; start="$(date +%s%3N)"; _live_verdict alpha approved
  _live_follow "$1" "$(_live_reviewed APPROVED)" 5000 "$start" || return 1
  # and one that replaces it, close behind
  local seen; seen="$(grep -Fc "\"url\":\"/api/v2/$1\"" "$T/events" || true)"
  start="$(date +%s%3N)"; _live_verdict alpha changes
  _live_follow "$1" "$(_live_reviewed CHANGES_REQUESTED)" 5000 "$start" "$seen"
}
test_live_a_verdict_shows_on_home() { _live_verdict_shows 'home?ws=all'; }
test_live_a_verdict_shows_on_a_products_overview() { _live_verdict_shows 'home?ws=alpha'; }
test_live_a_verdict_shows_on_pulls() { _live_verdict_shows 'pulls?ws=all'; }
# the review after a push: the PR list the dashboard keeps still holds the old head, and cel answers for the new one
_live_verdict_after_a_push_shows() { # <url path>
  _live_reviews_boot || return 1
  _live_open "w=/api/v2/$(jq -rn --arg p "$1" '$p | @uri')"
  printf 'def456' > "$T/state/head"
  jq '.[0].headRefOid = "def456"' "$PRS_FILE" > "$T/next" && mv "$T/next" "$PRS_FILE"
  local start; start="$(date +%s%3N)"; _live_verdict alpha approved
  _live_follow "$1" "$(_live_reviewed APPROVED)" 5000 "$start"
}
test_live_a_verdict_on_a_new_head_shows_on_home() { _live_verdict_after_a_push_shows 'home?ws=all'; }
test_live_a_verdict_on_a_new_head_shows_on_pulls() { _live_verdict_after_a_push_shows 'pulls?ws=all'; }
test_live_a_verdict_reads_only_its_own_workspace_once() {
  _live_reviews_boot || return 1
  _live_open 'w=/api/v2/home%3Fws%3Dall&w=/api/v2/pulls%3Fws%3Dall'
  : > "$REVIEW_LOG"
  local i
  for i in 1 2 3 4 5; do curl -fsS "$base/home?ws=all" >/dev/null; curl -fsS "$base/pulls?ws=all" >/dev/null; sleep 0.5; done
  assert_eq "$(wc -l < "$REVIEW_LOG")" 0 || { echo "unchanged files were read again: $(sort "$REVIEW_LOG" | uniq -c)"; return 1; }
  _live_verdict alpha approved
  for i in {1..12}; do curl -fsS "$base/home?ws=all" >/dev/null & curl -fsS "$base/pulls?ws=all" >/dev/null; sleep 0.2; done
  assert_eq "$(sort "$REVIEW_LOG" | uniq -c | tr -s ' ')" " 1 alpha"
}

# A real page asks for several feeds at once, and whichever comes first starts the roster's read. Home, asking while it
# runs, is answered with the roster from before: when the read is done the page is told, whoever started it.
test_live_an_agent_change_read_for_another_feed_still_reaches_home() {
  _live_boot
  local ps i body n seen=0 start; ps="$(source "$CEL_ROOT/lib/rex.sh"; _rex_pid_start "$$")"
  mkdir -p "$CEL_REX_STATE"
  jq -n --argjson pid "$$" --arg ps "$ps" --arg cwd "$T/alpha" \
    '{name:"widget-orch",agent:"pi",agent_status:"working",cwd:$cwd,workspace:$cwd,role:"orchestrator",backend:"rex",rex_session:"session:widget",rex_block:"block:1",pane_id:"rex/session:widget/block:1",pid:$pid,pid_start:$ps}' > "$CEL_REX_STATE/widget.json"
  for i in {1..30}; do curl -fsS "$base/home?ws=alpha" | jq -e 'any(.agents[]; .name=="widget-orch" and .status=="working")' >/dev/null && break; sleep 0.2; done
  sleep 3.2
  cp -p "$T/bin/herdr" "$T/bin/herdr.base"
  printf '#!/bin/sh\nsleep 0.9\nexec "%s/bin/herdr.base" "$@"\n' "$T" | _live_stub herdr
  _live_open 'w=/api/v2/home%3Fws%3Dalpha'
  start="$(date +%s%3N)"
  jq '.agent_status="idle"' "$CEL_REX_STATE/widget.json" > "$T/next" && mv "$T/next" "$CEL_REX_STATE/widget.json"
  while [ $(( $(date +%s%3N) - start )) -lt 5000 ]; do
    n="$(grep -Fc '"url":"/api/v2/home?ws=alpha"' "$T/events" || true)"
    if [ "$n" -gt "$seen" ]; then
      seen="$n"
      curl -fsS "$base/fleet?ws=alpha" >/dev/null & # another feed of the page, first
      sleep 0.2
      body="$(curl -fsS "$base/home?ws=alpha")"
      jq -e 'any(.agents[]; .name=="widget-orch" and .status=="idle")' <<<"$body" >/dev/null && { echo "shown after $(( $(date +%s%3N) - start )) ms, $n pushes"; return 0; }
    fi
    sleep 0.05
  done
  echo "still $(jq -c '[.agents[] | .status]' <<<"$body") after 5 s and $seen pushes" >&2
  return 1
}
