# shellcheck shell=bash
# A dashboard PR's preview (tools/dash/preview.sh, tools/dash/app/README.md):
# a copy of this checkout serves its own dashboard on a port it is given,
# every screen and feed answering from the dashboard's fixtures, with nothing
# of the box it runs on read, written or run - and it stops when told. Then
# the same through `cel serve preview`, with exactly the preview: block the
# README gives a workspace.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/preview.sh"
source "$CEL_ROOT/tests/lib/ports.sh"

_DP_FX="$CEL_ROOT/tests/fixtures/dash-v2"

# this checkout as a PR's checkout would have it: every file git tracks or
# would add, as they are in the working tree
_dp_copy() { # <dest>
  mkdir -p "$1"
  git -C "$CEL_ROOT" ls-files -z -co --exclude-standard | tar -C "$CEL_ROOT" --null -T - -cf - | tar -C "$1" -xf -
}

# THE BOX THE PREVIEW MUST NOT TOUCH: a HOME with a registry naming another
# workspace and an inbox, and a cel, gh, herdr, rex, systemctl and
# systemd-run of the box's that write down any call and refuse it. Its
# stamp is older than everything in it.
_dp_live() {
  local b
  mkdir -p "$T/live/bin" "$T/live/home/.local/share/cel/inbox" "$T/live/ws"
  printf 'workspaces:\n  live: {path: "%s/live/ws"}\n' "$T" > "$T/live/home/.local/share/cel/registry.yaml"
  printf 'name: live\n' > "$T/live/ws/workspace.yaml"
  printf '{"id":"1","to":"root","from":"steward","kind":"status","message":"live"}\n' > "$T/live/home/.local/share/cel/inbox/live.jsonl"
  for b in cel gh herdr rex systemctl systemd-run; do
    printf '#!/bin/sh\necho "%s $*" >> "%s/live/trapped"\nexit 1\n' "$b" "$T" > "$T/live/bin/$b"
    chmod +x "$T/live/bin/$b"
  done
  _dp_stamp
}
_dp_stamp() { touch "$T/live/stamp"; find "$T/live" -exec touch -h -d '-2 minutes' {} +; touch -d '-1 minute' "$T/live/stamp"; }
# the server among the preview's processes (DP_PID leads their group)
_dp_server() { pgrep -g "$DP_PID" -f 'tools/dash/server.mjs' | head -1; }
# the caller's PATH: the box's tools behind its trapped ones, and the node
# this shell runs first, so a version manager's shim never reads the decoy
# HOME as a box with no node
_dp_path() { printf '%s:%s:%s' "$T/live/bin" "$(dirname "$(node -e 'process.stdout.write(process.execPath)')")" "$PATH"; }

# wait for the server's listening line on <port>; DP_PID is the preview
_dp_ready() { # <log> <port>
  local i
  for i in $(seq 1 300); do
    grep -q " on http://127.0.0.1:$2\$" "$1" 2>/dev/null && return 0
    kill -0 "$DP_PID" 2>/dev/null || { echo "the preview died: $(cat "$1")"; return 1; }
    sleep 0.2
  done
  echo "the preview never listened: $(cat "$1")"; return 1
}
_dp_get() { curl -s -m 20 -o "$T/body" -w '%{http_code}' "http://127.0.0.1:$DP_PORT$1"; }
# a feed once nothing in it is still loading
_dp_feed() { # <path>
  local i out
  for i in $(seq 1 60); do
    out="$(curl -sf -m 20 "http://127.0.0.1:$DP_PORT$1")" && [ "$(jq '(.loading // []) | length' <<<"$out")" = 0 ] && { printf '%s' "$out"; return 0; }
    sleep 0.5
  done
  printf '%s' "$out"
}
# Stop the preview as its unit is stopped: TERM to its process group. It must
# be gone, with nothing it started left, and its port closed, within 5 s.
_dp_stop() {
  local i
  [ -n "${DP_PID:-}" ] || return 0
  kill -TERM -- "-$DP_PID" 2>/dev/null
  for i in $(seq 1 50); do kill -0 -- "-$DP_PID" 2>/dev/null || break; sleep 0.1; done
  if kill -0 -- "-$DP_PID" 2>/dev/null; then
    kill -KILL -- "-$DP_PID" 2>/dev/null; DP_PID=""; echo "the preview outlived TERM"; return 1
  fi
  wait "$DP_PID" 2>/dev/null || true
  DP_PID=""
  local code; code="$(curl -s -m 3 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$DP_PORT/" || true)"
  [ "$code" = 000 ] || { echo "port $DP_PORT still answers ($code) after the preview stopped"; return 1; }
}
_dp_down() { _dp_stop >/dev/null 2>&1 || true; [ -n "${T:-}" ] && rm -rf "$T"; T=""; trap - EXIT; }

# Every screen and feed of the dashboard, as served, against its fixture.
_dp_check_feeds() { # <world>
  local w="$1" p out
  for p in / /runs /pipelines /inbox /decisions /backlog /risk /talk /agents; do
    assert_eq "$(_dp_get "$p")" 200 || return 1
    assert_contains "$(cat "$T/body")" 'id="root"' || return 1
  done
  out="$(_dp_feed /api/v2/shared)"
  assert_eq "$(jq -c '[.agents[].name]' <<<"$out")" "$(jq -c '[.agents[].name]' "$_DP_FX/shared.json")" || return 1
  assert_eq "$(jq -c '[.error, (.file | startswith($w))]' --arg w "$w/" <<<"$out")" '[null,true]' || return 1
  out="$(_dp_feed '/api/v2/home?ws=alpha')"
  assert_eq "$(jq -c '[.registry, ([.agents[].name] | sort), [.prs[].number], .unavailable]' <<<"$out")" \
    "$(jq -c '[.registry, ([.agents[] | select(.ws == "alpha") | .name] | sort), [.prs[] | select(.ws == "alpha") | .number], []]' "$_DP_FX/home.json")" || return 1
  assert_eq "$(jq -c '.products[] | select(.name == "widget") | [.agent.name, .agent.status, .prs.open, .prs.conflicting]' <<<"$out")" '["widget-orch","working",2,1]' || return 1
  # Inbox and Hosts must finish in the fixture world even on a recorder
  # with no swap, sandbox provider, or disk-monitor receipts of its own.
  jq -e '.away.on == false and (.products | length > 0)' <<<"$out" >/dev/null || return 1
  out="$(_dp_feed '/api/v2/shell?ws=all')"
  jq -e '(.counts | all(. != null)) and .box.sandboxes == 2 and .box.spend_usd == 4.1' <<<"$out" >/dev/null || return 1
  out="$(_dp_feed '/api/v2/hosts')"
  jq -e '.box.swap.total > 0 and .box.monitor.last_pass.age_s != null and .box.monitor.fall.gib_per_h != null and .box.monitor.writers != null and .sandboxes.kept == 2 and .sandboxes.month_usd == 4.1' <<<"$out" >/dev/null || return 1
  out="$(_dp_feed '/api/v2/services?ws=all')"
  jq -e '.incomplete == false' <<<"$out" >/dev/null || return 1
  out="$(_dp_feed '/api/v2/runs?ws=alpha')"
  assert_eq "$(jq -c '[.runs[].id] | sort' <<<"$out")" "$(jq -c '[.runs[].id] | sort' "$_DP_FX/runs.json")" || return 1
  out="$(curl -sf -m 20 "http://127.0.0.1:$DP_PORT/api/v2/run?ws=alpha&product=widget&id=$(jq -r .id "$_DP_FX/run.json")")"
  assert_eq "$(jq -c '[.status, .at, [.steps[].id]]' <<<"$out")" "$(jq -c '[.status, .at, [.steps[].id]]' "$_DP_FX/run.json")" || return 1
  out="$(_dp_feed '/api/v2/decisions?ws=all')"
  assert_eq "$(jq -c '[.items[].id] | sort' <<<"$out")" "$(jq -c '[.items[].id] | sort' "$_DP_FX/decisions.json")" || return 1
  # the first answer holds the open items (the finished ones are a part of their own, b275)
  out="$(_dp_feed '/api/v2/backlog?ws=all')"
  assert_eq "$(jq -c '[.items[] | "\(.product)/\(.id)"] | sort' <<<"$out")" "$(jq -c '[.items[] | select(.archived != true and (.status as $s | ["accepted", "landed", "dropped"] | index($s) | not)) | "\(.product)/\(.id)"] | sort' "$_DP_FX/backlog.json")" || return 1
  out="$(_dp_feed '/api/v2/checkpoint?ws=alpha')"
  assert_eq "$(jq -c '[.calls[].id]' <<<"$out")" "$(jq -c '[.calls[].id]' "$_DP_FX/checkpoint.json")" || return 1
  out="$(_dp_feed '/api/talk/status?ws=all')"
  assert_eq "$(jq -c '[.configured, [.products[].name]]' <<<"$out")" '[false,["widget","gadget"]]' || return 1
}

# Nothing of the box: the trapped tools never ran, the decoy HOME is as it
# was, the server's environment is the world's alone (no caller key), and
# the roster and decisions the server reads through `<root>/bin/cel` came
# from the stand-in.
_dp_check_isolated() { # <world>
  local w="$1" env
  [ ! -e "$T/live/trapped" ] || { echo "a box tool ran: $(cat "$T/live/trapped")"; return 1; }
  assert_eq "$(find "$T/live" -newer "$T/live/stamp")" "" || return 1
  env="$(tr '\0' '\n' < "/proc/$(_dp_server)/environ")"
  assert_contains "$env" "HOME=$w/home" || return 1
  assert_contains "$env" "CEL_REGISTRY=$w/registry.yaml" || return 1
  assert_contains "$env" "CEL_INBOX_DIR=$w/inbox" || return 1
  assert_contains "$env" "CEL_ROOT=$w/root" || return 1
  assert_contains "$env" "PATH=$w/bin:" || return 1
  if grep -qE '^(GH_TOKEN|GEMINI_API_KEY|OPENROUTER_API_KEY)=' <<<"$env"; then echo "a caller key reached the server"; return 1; fi
  assert_contains "$(cat "$w/calls.log")" 'cel ["agent","list","--json"]' || return 1
  assert_contains "$(cat "$w/calls.log")" 'cel ["decide","list","--json"]' || return 1
}

test_dash_preview_serves_this_checkouts_dashboard_on_fixtures_touching_nothing_live() {
  T="$(mktemp -d)"; trap '_dp_down' EXIT
  _dp_copy "$T/pr"
  _dp_live
  port_reserve DP_PORT || { _dp_down; return 1; }
  setsid env -i PATH="$(_dp_path)" HOME="$T/live/home" LANG=C.UTF-8 TERM=dumb CEL_PREVIEW=1 PORT="$DP_PORT" \
    GH_TOKEN=ghp-live GEMINI_API_KEY=live-key OPENROUTER_API_KEY=sk-live \
    "$T/pr/tools/dash/preview.sh" --host 127.0.0.1 --port "$DP_PORT" --data "$T/data" > "$T/log" 2>&1 &
  DP_PID=$!
  _dp_ready "$T/log" "$DP_PORT" || { _dp_down; return 1; }
  # this copy's server, not the checkout it was copied from
  assert_contains "$(tr '\0' ' ' < "/proc/$(_dp_server)/cmdline")" "$T/pr/tools/dash/server.mjs" || { _dp_down; return 1; }
  _dp_check_feeds "$T/data/world" || { _dp_down; return 1; }
  _dp_check_isolated "$T/data/world" || { _dp_down; return 1; }
  _dp_stop || { _dp_down; return 1; }
  _dp_down
}

test_dash_preview_runs_through_cel_serve_preview_with_the_documented_block() {
  T="$(mktemp -d)"; trap '_dp_down' EXIT
  local o="$T/origin.git" seed="$T/seed" block out wt
  _dp_live
  # the documented block, as the README gives it
  block="$(awk '/^## A preview of a dashboard PR/{s=1} s && /^```yaml$/{b=1; next} b && /^```$/{exit} b' "$CEL_ROOT/tools/dash/app/README.md")"
  assert_contains "$block" 'tools/dash/preview.sh --host {host} --port {port} --data {data}' || { _dp_down; return 1; }
  # a forge whose pull request 7 is this checkout
  _dp_copy "$seed"
  git init -q --bare "$o"; git --git-dir="$o" symbolic-ref HEAD refs/heads/main
  git -C "$seed" init -q
  git -C "$seed" add -A
  git -C "$seed" -c user.email=t@t -c user.name=t commit -q -m pr
  git -C "$seed" push -q "$o" HEAD:refs/heads/main HEAD:refs/pull/7/head
  mkdir -p "$T/ws/repos"
  git clone -q "$o" "$T/ws/repos/celestial"
  { printf 'name: alpha\n'; awk '{print} /^  - name: celestial$/{print "    url: git@github.com:acme/celestial.git"}' <<<"$block"; } > "$T/ws/workspace.yaml"
  head7="$(git -C "$seed" rev-parse HEAD)"
  cat > "$T/gh" <<SH
#!/bin/sh
case "\$*" in "api user --jq .login") echo geoff ;; *) printf '%s' '{"number":7,"state":"OPEN","headRefOid":"$head7","author":{"login":"geoff"}}' ;; esac
SH
  printf '#!/bin/sh\nexit 0\n' > "$T/systemd-run"
  printf '#!/bin/sh\ncase "$*" in *is-active*) exit 3 ;; esac\nexit 0\n' > "$T/systemctl"
  chmod +x "$T/gh" "$T/systemd-run" "$T/systemctl"
  port_reserve DP_PORT || { _dp_down; return 1; }
  out="$(cd "$T/ws" && PATH="$(_dp_path)" HOME="$T/live/home" CEL_SERVE_STATE="$T/state" CEL_FORGE_GH="$T/gh" \
    CEL_SERVE_SYSTEMD_RUN="$T/systemd-run" CEL_SERVE_SYSTEMCTL="$T/systemctl" CEL_PREVIEW_HOST=127.0.0.1 \
    cmd_preview "celestial#7" --port "$DP_PORT" --no-wait 2>&1)" || { echo "$out"; _dp_down; return 1; }
  assert_eq "$(printf '%s' "$out" | tail -1)" "http://127.0.0.1:$DP_PORT" || { _dp_down; return 1; }
  [ ! -e "$T/live/trapped" ] || { echo "cel serve preview ran a box tool: $(cat "$T/live/trapped")"; _dp_down; return 1; }
  # the unit's script, run as the unit runs it, by a caller full of keys; the
  # HOME it hands on must stay as it was from here
  _dp_stamp
  wt="$T/ws/.cel/previews/preview-celestial-pr7"
  GH_TOKEN=ghp-live GEMINI_API_KEY=live-key setsid /bin/bash "$wt.state/run.sh" > "$T/log" 2>&1 &
  DP_PID=$!
  _dp_ready "$T/log" "$DP_PORT" || { _dp_down; return 1; }
  assert_contains "$(tr '\0' ' ' < "/proc/$(_dp_server)/cmdline")" "$wt/tools/dash/server.mjs" || { _dp_down; return 1; }
  _dp_check_feeds "$wt.state/data/world" || { _dp_down; return 1; }
  _dp_check_isolated "$wt.state/data/world" || { _dp_down; return 1; }
  _dp_stop || { _dp_down; return 1; }
  ( cd "$T/ws" && CEL_SERVE_STATE="$T/state" CEL_SERVE_SYSTEMCTL="$T/systemctl" cmd_preview "celestial#7" --stop ) >/dev/null 2>&1
  [ ! -e "$wt" ] && [ ! -e "$wt.state" ] || { echo "the preview's checkout or data was left"; _dp_down; return 1; }
  _dp_down
}
