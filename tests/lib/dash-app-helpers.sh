# shellcheck shell=bash
# The dashboard app (tools/dash/app): the factory screens on UI SDK, served by
# the real dash server from its committed build at /, each screen's path and
# the classic page at /classic. The browser test answers every /api/ call
# from tests/fixtures/dash-v2 (tests/lib/dash-app-browser.mjs), so nothing
# here reads a real inbox, decision or agent.
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/dash-boot.sh"
source "$CEL_ROOT/tests/lib/needs.sh"
source "$CEL_ROOT/tests/lib/checkpoint-card.sh"

_da_boot() {
  DA_CHROME="${CEL_TEST_CHROME:-$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome())")}"
  DA_NODE="$(node -p process.execPath)"
  T="$(mktemp -d)"
  mkdir -p "$T/bin" "$T/alpha" "$T/inbox" "$T/home" "$T/shots" "$T/update"
  printf '#!/usr/bin/env bash\nprintf "{\\"result\\":{\\"agents\\":[]}}"\n' > "$T/bin/herdr"
  printf '#!/usr/bin/env bash\nprintf "[]"\n' > "$T/bin/gh"
  printf '#!/usr/bin/env bash\ncase "$1 $2" in "inbox export"|"inbox cursors") exec "%s" "$@" ;; esac\nprintf "[]"\n' "$CEL_ROOT/bin/cel" > "$T/bin/cel"
  chmod +x "$T/bin/herdr" "$T/bin/gh" "$T/bin/cel"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$T/registry.yaml"
  printf 'name: alpha\n' > "$T/alpha/workspace.yaml"
  printf 'main+3 abc1234\n' > "$T/update/available"
  export HOME="$T/home" CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_UPDATE_DIR="$T/update"
  trap '_da_down' EXIT
  CEL_DASH_CEL="$T/bin/cel" _dash_launch "$T/dash.log" \
    "{\"name\":\"alpha\",\"wsdir\":\"$T/alpha\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[],\"services\":[],\"build\":\"v9.9.9 abc1234\"}" \
    "$T/bin:$PATH" || return 1
  local i; for i in $(seq 1 30); do
    curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3
  done
}
_da_down() {
  _dash_stop_group "${DASH_PID:-}"
  DASH_PID=""; if [ -n "${T:-}" ]; then rm -rf "$T"; fi; T=""; trap - EXIT
}
_da_get() { curl -s -m 20 -o "$T/body" -D "$T/head" -w '%{http_code}' "http://127.0.0.1:$DASH_PORT$1"; }


# THE FULL VIEW PASS (dash-app-contrast.mjs over all 30 views, both schemes), in two halves: one node run each, merged into
# one output. A whole pass runs past the suite's per-test wall limit under load, and every view is still measured.
_da_contrast_pass() { # <out> [VAR=value ...] - the extra variables go to both runs
  local out="$1" a b; shift
  a="home,settings,decisions,decisions-notices,decisions-defer,backlog,pulls,pulls-merged,pr,backlog-detail,risk,risk-detail,runs,run,palette,product,give-open,land-all,pipeline,pipeline-yaml,pipeline-canvas"
  b="product-backlog,product-runs,product-pulls,product-settings,accounts,accounts-apply,hosts,settings-screen,settings-edited,settings-all,skills,skills-open,skills-open-1365,skills-open-1512,skills-open-1920,skills-add,talk,talk-open"
  env "$@" CONTRAST_ONLY="$a" CEL_TEST_CHROME="$DA_CHROME" node "$CEL_ROOT/tests/lib/dash-app-contrast.mjs" "http://127.0.0.1:$DASH_PORT" "$CEL_ROOT/tests/fixtures/dash-v2" > "$out.1" || return 1
  env "$@" CONTRAST_ONLY="$b" CEL_TEST_CHROME="$DA_CHROME" node "$CEL_ROOT/tests/lib/dash-app-contrast.mjs" "http://127.0.0.1:$DASH_PORT" "$CEL_ROOT/tests/fixtures/dash-v2" > "$out.2" || return 1
  jq -s '{views: (map(.views) | add), errors: (map(.errors) | add)}' "$out.1" "$out.2" > "$out"
}












# The risk checkpoint's feed, the record page: each workspace's
# .cel/checkpoint/<product>.jsonl as tools/checkpoint/gate.py's page gives it -
# one call per head, the latest label per call, a timeout only while its head
# was never called, the gate counted from the labelled calls of the last 90
# days since the last reset, the resets log, the replays and each call's
# evidence - in the shape docs/checkpoint-feed.schema.json documents. A record
# that cannot be read is named, never drawn as no calls.
_da_schema() { python3 "$CEL_ROOT/tests/lib/json_schema.py" "$CEL_ROOT/docs/checkpoint-feed.schema.json" "$@"; }
_da_schema_of() { # <one of its $defs> [file]
  python3 "$CEL_ROOT/tests/lib/json_schema.py" <(jq --arg d "$1" '{"$defs": ."$defs", "$ref": "#/$defs/\($d)"}' "$CEL_ROOT/docs/checkpoint-feed.schema.json") "${@:2}"
}
# what the Risk page asks for after its first answer, in its documented shape
_da_ck() { # <calls|call|cards|record> <key=value>...
  local part="$1" out kv q=(); shift
  for kv in "$@"; do q+=(--data-urlencode "$kv"); done
  out="$(curl -sf -m 20 -G "http://127.0.0.1:$DASH_PORT/api/v2/checkpoint/$part" "${q[@]}")" || { echo "no $part for $*" >&2; return 1; }
  _da_schema_of "${part}Part" <<<"$out" >&2 || return 1
  printf '%s\n' "$out"
}
_da_same() { # <what> <got json> <want json>
  [ "$2" = "$3" ] || { echo "$1 is not cel checkpoint gate's:"; diff <(jq -S . <<<"$3") <(jq -S . <<<"$2") | head -40; return 1; }
}
# THE SAME NUMBERS AS `cel checkpoint gate --json` on the same record: every
# field the product shares with the command's object, in the first answer and
# in its record; every row of the last 90 days (the only ones a page can ask
# for) as the list draws it, and the newest ten whole.
_da_same_as_gate() { # <first answer> <product>
  local gate rec list id key="alpha/$2"
  gate="$("$CEL_ROOT/bin/cel" checkpoint gate --workspace alpha --product "$2" --json)" || { echo "cel checkpoint gate failed"; return 1; }
  gate="$(jq -cS '.[0] | del(.file, .at) | .rows |= map(select(.window))' <<<"$gate")"
  rec="$(_da_ck record ws=alpha "product=$key")" || return 1
  _da_same "$2's record" "$(jq -cS '.record | del(.ws, .at, .last_call, .mode, .older_calls)' <<<"$rec")" \
    "$(jq -cS 'del(.rows) | .replays |= map(.calls |= (if . then map(select(.was != .now)) else . end))' <<<"$gate")" || return 1
  _da_same "$2 in the first answer" "$(jq -cS --arg p "$2" '.products[] | select(.product == $p) | del(.counts, .log, .at)' <<<"$1")" \
    "$(jq -cS '.record | del(.resets, .replays, .replay_due, .floors, .at)' <<<"$rec")" || return 1
  list="$(_da_ck calls ws=alpha "product=$key" n=100000)" || return 1
  _da_same "$2's list" "$(jq -cS '[.calls[] | select(.kind == "call") | del(.ws, .product, .kind)] | sort_by(.at, .id)' <<<"$list")" \
    "$(jq -cS '[.rows[] | {id, repo, pr, head, at, call, score, result}] | sort_by(.at, .id)' <<<"$gate")" || return 1
  for id in $(jq -r '[.calls[] | select(.kind == "call")][:10][].id' <<<"$list"); do
    _da_same "$id" "$(_da_ck call ws=alpha "product=$key" "id=$id" | jq -cS '.call | del(.ws, .product, .kind, .made, .evidence)')" \
      "$(jq -cS --arg id "$id" '.rows[] | select(.id == $id)' <<<"$gate")" || return 1
  done
}
# a record of <in window> calls in the last 90 days and <older> before them, every call carrying floors with evidence, points,
# signals and gates as a real one does, two in three labelled, and one replay that remade every call
_da_many_calls() { # <file> <in window> <older>
  python3 - "$@" <<'PY'
import json, sys
from datetime import datetime, timedelta, timezone
now = datetime.now(timezone.utc).replace(microsecond=0)
calls = ["land", "ask", "block"]
n, older = int(sys.argv[2]), int(sys.argv[3])
made = []
with open(sys.argv[1], "w") as fh:
    for i in range(older + n):
        j = i - older  # the older ones first, then those in the window
        h = "%040x" % (i + 1)
        cid = "widget#%d@%s" % (i + 1, h)
        c = calls[j % 3]
        at = now - timedelta(days=100, minutes=-j) if j < 0 else now - timedelta(minutes=120000 // n * (n - j))
        floors = [{"case": "ship-infra", "group": "Shipping", "title": "CI, deploy, infrastructure", "tier": "T1", "floor": "ask",
                   "decide_first": False, "evidence": [{"file": ".github/workflows/ci-%d.yml" % k, "what": "a CI workflow"} for k in range(3)]}] if i % 5 == 0 else []
        fh.write(json.dumps({
            "kind": "call", "id": cid, "at": at.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "workspace": "alpha", "product": "widget", "repo": "widget", "pr": i + 1, "head": h, "base": "main", "base_sha": "b" * 40,
            "merge_base": "b" * 40, "author": "widget-bot", "mode": "record", "via": "land", "by": "widget-orch", "role": "solo", "rules": "r1",
            "call": c, "score": [8, 25, 64][j % 3], "band": c, "floors": floors,
            "points": [{"signal": "changed-lines", "points": 8, "detail": "over 150 changed lines (212)"},
                       {"signal": "coverage", "points": 10, "detail": "unknown on code files (no coverage report is read yet)"}],
            "process": [{"signal": "untested-area", "detail": "src/area-%d.ts is named by no test file" % i}] if c == "ask" else [],
            "t0": {"mode": "ask", "cases": []}, "overlay": True, "gates": {"checks": "green", "approval": "approved", "qa": "none"},
            "signals": {"files": 12, "changed_lines": 212, "code_files": 7, "ui_files": 1, "t2_cases": [], "suppressions_added": [],
                        "author_kind": "own", "review_rounds": 1, "changes_rounds": 0, "gate_failures": 0,
                        "reverted_files": [], "coverage": None, "owned_files": None, "scope_drift": None,
                        "files_list": ["src/area-%d/file-%d.ts" % (i, k) for k in range(12)]},
            "reasons": ["+8 changed-lines (over 150 changed lines (212))", "+10 coverage (unknown on code files)"]}) + "\n")
        if j % 3:
            label = calls[(j * 7) % 3]
            fh.write(json.dumps({"kind": "label", "id": cid, "label": label, "by": "geoff", "via": "dashboard",
                                 "at": now.strftime("%Y-%m-%dT%H:%M:%SZ"), "note": "confirmed"}) + "\n")
            if j >= 0:
                made.append({"id": cid, "was": c, "now": c if j % 6 == 1 else "ask", "score": 25, "label": label, "result": "match", "new": False})
    at = (now - timedelta(days=89)).strftime("%Y-%m-%dT%H:%M:%SZ")
    fh.write(json.dumps({"kind": "replay", "id": "replay:r1@" + at, "at": at, "rules": "r1", "from": ["r0"], "replayed": len(made),
                         "changed": sum(m["was"] != m["now"] for m in made), "unsafe": [], "new_unsafe": [],
                         "unreplayable": [m["id"] for m in made[:len(made) // 4]], "reset": False, "result": "carry over", "calls": made}) + "\n")
PY
}















# THE PIPELINES SCREEN'S FEEDS AND ITS SAVE, through the real `cel pipeline`
# and the real server, on the sample workspace (widget has a file, gadget
# none): the file as cel reads it, a draft's problems in validate's very
# words, a save refused without the page's token, while invalid, and when
# the dashboard is an agent's - and a valid one written.
_da_pl_post() { # <path> <json body> [token] -> status; the body in $T/body
  curl -s -m 30 -o "$T/body" -w '%{http_code}' -X POST -H 'content-type: application/json' \
    ${3:+-H "x-cel-csrf: $3"} --data-binary "$2" "http://127.0.0.1:$DASH_PORT$1"
}



# LAND ALL APPROVED, through the real server and a stand-in cel (CEL_DASH_CEL): the page's token is needed, the owner's
# dashboard lands each PR once, in turn, through `cel pr land <repo>#<n> --workspace <ws>` and reports cel's words; a
# dashboard an agent started lands nothing, and a PR naming an unknown workspace is refused before anything runs. The
# POST starts the landing and answers at once; the run is read with a GET.
_da_land_post() { # <json body> [token] -> status; the body in $T/body
  curl -s -m 30 -o "$T/body" -w '%{http_code}' -X POST -H 'content-type: application/json' \
    ${2:+-H "x-cel-csrf: $2"} --data-binary "$1" "http://127.0.0.1:$DASH_PORT/api/actions/land-all"
}
_da_land_get() { curl -s -m 10 -o "$T/body" -w '%{http_code}' "http://127.0.0.1:$DASH_PORT/api/actions/land-all"; }
_da_land_until() { # <jq test on the run's GET answer> - read until it holds (30 s); the answer in $T/body
  local i; for i in $(seq 1 150); do
    _da_land_get >/dev/null; jq -e "$1" "$T/body" >/dev/null 2>&1 && return 0; sleep 0.2
  done
  echo "the run never came to $1: $(cat "$T/body")"; return 1
}

# AN AGENT'S DASHBOARD IS KNOWN BY ITS LAUNCH, by the rule `cel decide` and cel_agent_marked apply (lib/identity.sh):
# CEL_ROLE or CEL_ROLE_FILE in the dashboard's own environment, else any of CEL_ROLE, CEL_ROLE_FILE, CEL_INBOX_ME in a
# process above it. So an agent that sheds its own marks before starting one is still refused, and the owner who names
# his reader with CEL_INBOX_ME is not. Under the suite the ancestry is a launch fixture (CEL_PROC_DIR), entered at the
# dashboard's real parent.
_da_proc_entry() { # <proc dir> <pid> <its parent's pid> <environ entry>...
  local dir="$1/$2" ppid="$3"; shift 3
  mkdir -p "$dir"
  printf '%s\0' "$@" >"$dir/environ"
  printf '%s (bash) S %s %s %s 0 -1\n' "$(basename "$dir")" "$ppid" "$ppid" "$ppid" >"$dir/stat"
}
_da_parent_of() { # <pid> -> its parent's pid
  local st; read -r st <"/proc/$1/stat"; st="${st##*) }"; st="${st#* }"; printf '%s' "${st%% *}"
}
_da_land_dash() { # <log>: the sample dashboard with the stand-in cel; DASH_PORT, DASH_PID, and its token in $tok
  CEL_DASH_CEL="$T/cel-standin" _dash_launch "$1" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || return 1
  local i; for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
}


# THE ACCOUNTS SCREEN'S FEED, SAVE AND APPLY, through the real server and a
# stand-in cel (tests/lib/accounts-cel-standin.mjs) that answers the gateway
# verbs from one state file under the test's HOME. The feed passes on only the
# fields the screen names (the stand-in's token, key, vault path and secret
# never arrive), its pools' usage is cel quota's own .pools, a save or apply cel
# refuses is shown in its words and changes nothing, and an agent's session
# saves and applies nothing.
_da_acc_standin() { # the dashboard's cel (the $T/bin/cel stub _da_boot made) answers the gateway verbs
  printf '#!/usr/bin/env bash\nexec "%s" "%s" "$@"\n' "$DA_NODE" "$CEL_ROOT/tests/lib/accounts-cel-standin.mjs" | _dash_stub cel
}






# A PAGE LEFT OPEN ACROSS A RESTART. Every install restarts the dashboard, and
# the server makes a new control token at each start. A page opened before the
# restart holds the old one, and its actions were refused ("invalid CSRF token")
# until someone reloaded it. Here the page is opened on the real server, the
# server is restarted on the same port (the page's origin), and the page acts
# through its own code: the app's Validate on the Pipelines screen, and the
# classic page's own post(). Both must go through, with no reload.
# _dtr_case <app|classic>: its report is the last line of $T/out.<mode>.
# Returns 3 when no headless Chrome is on the box.
_dtr_case() {
  local mode="$1" go="$T/go.$1" before after i bp
  rm -f "$go"
  _dash_stop_group "${DASH_PID:-}"; DASH_PID=""
  _dash_launch "$T/dash.$mode.log" "$DTR_CFG" "$T/bin:$PATH" || return 1
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  before="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  CEL_TEST_CHROME="$DA_CHROME" node "$CEL_ROOT/tests/lib/dash-token-browser.mjs" "$mode" "http://127.0.0.1:$DASH_PORT" "$go" \
    >"$T/out.$mode" 2>"$T/err.$mode" &
  bp=$!
  for i in $(seq 1 300); do grep -qE '^(OPENED|\{)' "$T/out.$mode" 2>/dev/null && break; kill -0 "$bp" 2>/dev/null || break; sleep 0.2; done
  if grep -q '"skip"' "$T/out.$mode" 2>/dev/null; then wait "$bp" 2>/dev/null; return 3; fi
  grep -q '^OPENED$' "$T/out.$mode" || { wait "$bp" 2>/dev/null; echo "the $mode page never opened: $(cat "$T/out.$mode") $(cat "$T/err.$mode")"; return 1; }
  _dash_stop_group "$DASH_PID"; DASH_PID=""
  _dash_launch "$T/dash.$mode.restarted.log" "$DTR_CFG" "$T/bin:$PATH" || { wait "$bp" 2>/dev/null; return 1; }
  [ "$DASH_PORT" = "$PORT" ] || { echo "the restarted dashboard is on $DASH_PORT, not $PORT"; wait "$bp" 2>/dev/null; return 1; }
  after="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  [ "$before" != "$after" ] || { echo "the restart kept the same control token: the page would not be stale"; wait "$bp" 2>/dev/null; return 1; }
  : >"$go"
  wait "$bp" || { echo "the $mode browser run failed: $(cat "$T/err.$mode")"; return 1; }
}
