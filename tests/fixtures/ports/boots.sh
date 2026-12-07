# shellcheck shell=bash
# A stand-in test file that starts servers the ways the suite does, round after
# round: a dashboard on port 0 (_dash_launch), a directory server on port 0
# (tests/lib/http-serve.py + port_wait), and a server on a reserved port
# (port_reserve). Every server answers with this run's own secret, so a reply
# carrying anything else is cross-talk with another run; it is written to
# <out>/crosstalk. tests/ports.test.sh runs two of these at once.
#
#   CEL_ROOT=... bash tests/fixtures/ports/boots.sh <out-dir> <rounds>
#     writes <out>/done (rounds completed) and <out>/reserved (ports held)
set -e
source "$CEL_ROOT/tests/lib/dash-boot.sh"
out="$1" rounds="$2"
secret="$(head -c 24 /dev/urandom | base64 | tr '+/' '-_')"
mkdir -p "$out/bin" "$out/home" "$out/ws" "$out/inbox" "$out/srv"
printf '#!/usr/bin/env bash\nprintf %s\n' "'{\"result\":{\"agents\":[],\"workspaces\":[],\"panes\":[]}}'" >"$out/bin/herdr"
printf '#!/usr/bin/env bash\nprintf "[]"\n' >"$out/bin/gh"
printf '#!/usr/bin/env bash\nprintf "[]"\n' >"$out/bin/cel"
chmod +x "$out/bin/herdr" "$out/bin/gh" "$out/bin/cel"
printf 'workspaces:\n  ws: {path: "%s/ws"}\n' "$out" >"$out/registry.yaml"
printf 'name: ws\n' >"$out/ws/workspace.yaml"
printf '%s' "$secret" >"$out/srv/$secret.txt"
export HOME="$out/home" CEL_REGISTRY="$out/registry.yaml" CEL_INBOX_DIR="$out/inbox" CEL_DASH_CEL="$out/bin/cel"

pids=()
trap 'for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done; [ -z "${DASH_PID:-}" ] || _dash_stop_group "$DASH_PID"' EXIT
check() { # <what> <got>
  [ "$2" = "$secret" ] || printf '%s answered %q\n' "$1" "$2" >>"$out/crosstalk"
}

: >"$out/reserved"
for round in $(seq 1 "$rounds"); do
  CEL_DASH_CSRF_TOKEN="$secret" _dash_launch "$out/dash.log" \
    "{\"name\":\"ws\",\"wsdir\":\"$out/ws\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[],\"services\":[]}" \
    "$out/bin:$PATH"
  check "dashboard :$DASH_PORT" "$(curl -s -m 10 "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  _dash_stop_group "$DASH_PID"; DASH_PID=""

  rm -f "$out/srv.port"
  python3 "$CEL_ROOT/tests/lib/http-serve.py" "$out/srv.port" "$out/srv" &
  pids+=($!)
  port="$(port_wait "$out/srv.port" "$!")"
  check "directory server :$port" "$(curl -s -m 10 "http://127.0.0.1:$port/$secret.txt")"
  kill "$!"

  port_reserve port
  printf '%s\n' "$port" >>"$out/reserved"
  python3 -m http.server "$port" --bind 127.0.0.1 --directory "$out/srv" >/dev/null 2>&1 &
  pids+=($!)
  for _ in $(seq 1 200); do curl -s -o /dev/null -m 1 "http://127.0.0.1:$port/" && break; sleep 0.05; done
  check "reserved server :$port" "$(curl -s -m 10 "http://127.0.0.1:$port/$secret.txt")"
  kill "$!"
  printf '%s\n' "$round" >"$out/done"
done
