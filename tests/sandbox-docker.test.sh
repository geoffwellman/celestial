# shellcheck shell=bash
# docker: this file is the Docker engine's own end-to-end test, so the fence keeps its socket for this file
# SANDBOXES ON local-docker, END TO END (docs/sandboxes.md): the core flow of
# tests/sandbox.test.sh against the real Docker Engine API. Without a usable
# Docker it says so and passes - CI runs it with Docker.
#
# The image is tests/lib/sandbox-image.sh's: built once per content of
# docker/sandbox-base/ (CI builds it in a step before the suite, so these
# tests only reuse it within their time limit) and labelled cel.test=true.
# Everything a test makes - its sandboxes' containers, the broken image one
# test builds - is removed when it ends, pass, fail or signal (an
# EXIT/INT/TERM trap in the test's own subshell); the shared image stays for
# the next run. A run killed at the suite's time limit cannot run its trap:
# the next run removes the images of runs whose pid is gone. Nothing labelled
# cel.keep is ever removed, and nothing is pushed anywhere.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/sandbox-image.sh"
source "$CEL_ROOT/tests/lib/ports.sh"

_dk_kept() { # <image> -> 0 when it carries cel.keep
  [ -n "$(docker image inspect -f '{{index .Config.Labels "cel.keep"}}' "$1" 2>/dev/null)" ]
}
_dk_cleanup() { # <image tag...>
  local img c
  for img in "$@"; do
    _dk_kept "$img" && continue
    c="$(docker ps -aq --filter "ancestor=$img" --filter label=cel.test=true 2>/dev/null)"
    # shellcheck disable=SC2086 # one id per word
    [ -z "$c" ] || docker rm -f $c >/dev/null 2>&1
    docker rmi -f "$img" >/dev/null 2>&1
  done
  return 0
}
_dk_ours() { # the containers of the sandboxes this test recorded
  local id c
  for id in $("$CEL_ROOT/bin/cel" sandbox list --all 2>/dev/null | jq -r '.[].id' 2>/dev/null); do
    c="$(docker ps -aq --filter "label=cel.sandbox=$id" 2>/dev/null)"
    # shellcheck disable=SC2086 # one id per word
    [ -z "$c" ] || docker rm -f $c >/dev/null 2>&1
  done
  return 0
}
_dk_sweep() { # images a killed run left behind
  local old
  for old in $(docker images --filter label=cel.test=true --format '{{.Repository}}:{{.Tag}}' 2>/dev/null); do
    case "$old" in
      cel-sandbox-base:test-*|cel-sandbox-bad:test-*)
        kill -0 "$(printf '%s' "${old#*:test-}" | cut -d- -f1)" 2>/dev/null || _dk_cleanup "$old" ;;
    esac
  done
}
_dk_image() { # -> tag in $tag, or a failure that says why
  tag="$(sandbox_image_tag)"
  sandbox_image_build "$T/build.log" || { echo "image build failed:"; tail -20 "$T/build.log"; return 1; }
}

test_sandbox_docker_create_exec_put_get_dispatch_collect_and_destroy() {
  if ! docker info >/dev/null 2>&1; then
    echo "skipped: Docker is not usable here (docker info failed)"
    return 0
  fi
  rt_fixture_install || return 1
  _dk_sweep
  (
    T="$(mktemp -d)"
    bad="cel-sandbox-bad:test-$BASHPID-$(date +%s)"
    life=""
    trap '[ -z "$life" ] || kill "$life" 2>/dev/null; _dk_ours; _dk_cleanup "$bad"; rm -rf "$T"' EXIT
    trap 'exit 130' INT TERM
    _dk_image || exit 1
    export CEL_SANDBOX_IMAGE="$tag" CEL_INBOX_DIR="$T/inbox"
    unset CEL_SANDBOX_FAKE_DIR
    set -e
    trap 'echo "failed at line $LINENO"' ERR

    out="$("$CEL_ROOT/bin/cel" sandbox create --provider local-docker --owner alice --workspace demo)" \
      || { echo "create failed: $out"; exit 1; }
    id="$(jq -r .id <<<"$out")"; pid="$(jq -r .provider_id <<<"$out")"
    assert_eq "$(docker inspect -f '{{index .Config.Labels "cel.sandbox"}} {{index .Config.Labels "cel.test"}} {{.HostConfig.NetworkMode}} {{.HostConfig.CapDrop}}' "$pid")" \
      "$id true bridge [ALL]"
    printf 'payload\n' >"$T/in.txt"
    "$CEL_ROOT/bin/cel" sandbox put "$id" "$T/in.txt" /cel/data/in.txt >/dev/null
    out="$("$CEL_ROOT/bin/cel" sandbox exec "$id" --workdir /cel/data -- sh -c 'cat in.txt; echo err >&2; tr a-z A-Z <in.txt >out.txt')"
    assert_eq "$(jq -r .stdout <<<"$out")" payload
    assert_eq "$(jq -r .stderr <<<"$out")" err
    "$CEL_ROOT/bin/cel" sandbox get "$id" /cel/data/out.txt "$T/out.txt" >/dev/null
    assert_eq "$(cat "$T/out.txt")" PAYLOAD
    rc=0; "$CEL_ROOT/bin/cel" sandbox exec "$id" -- sh -c 'exit 5' >"$T/x" || rc=$?
    assert_eq "$rc:$(jq -r .exit "$T/x")" "1:5"
    # A command past its timeout is killed inside the container, not left running.
    rc=0; "$CEL_ROOT/bin/cel" sandbox exec "$id" --timeout 2 -- sh -c 'sleep 300' >/dev/null 2>"$T/err" || rc=$?
    assert_eq "$rc" 1
    assert_contains "$(cat "$T/err")" "killed"
    sleep 1
    out="$("$CEL_ROOT/bin/cel" sandbox exec "$id" -- sh -c 'pgrep -f "^sleep 300" || true')"
    assert_eq "$(jq -r .stdout <<<"$out")" ""
    # A file over the limit is refused before it is read.
    rc=0; "$CEL_ROOT/bin/cel" sandbox collect "$id" --repo "$T" --branch x --base main --allow '*' --max-bytes 3 --path /cel/data/in.txt >/dev/null 2>"$T/err" || rc=$?
    assert_eq "$rc" 1
    assert_contains "$(cat "$T/err")" "byte limit"

    # collect: the sandbox commits on a branch and bundles it.
    git init -q -b main "$T/repo" && printf 'one\n' >"$T/repo/README" && git -C "$T/repo" add README && git -C "$T/repo" commit -qm one
    git -C "$T/repo" bundle create -q "$T/main.bundle" main
    "$CEL_ROOT/bin/cel" sandbox put "$id" "$T/main.bundle" /cel/in/main.bundle >/dev/null
    "$CEL_ROOT/bin/cel" sandbox exec "$id" -- sh -c 'git clone -q in/main.bundle w && cd w && git checkout -qb feature && echo doc >a.md && git add a.md && git commit -qm doc && mkdir -p ../out && git bundle create -q ../out/branch.bundle main..feature' >/dev/null
    out="$("$CEL_ROOT/bin/cel" sandbox collect "$id" --repo "$T/repo" --branch feature --base main --allow '*.md')"
    assert_eq "$(jq -r '.files | join(",")' <<<"$out")" a.md

    "$CEL_ROOT/bin/cel" sandbox destroy "$id" >/dev/null
    [ -z "$(docker ps -aq --filter "label=cel.sandbox=$id")" ] || { echo "the container is still there"; exit 1; }

    # dispatch: a job in a fresh sandbox, its result mailed, the sandbox gone.
    out="$("$CEL_ROOT/bin/cel" sandbox dispatch --provider local-docker --repo "$T/repo" --to widget-orch \
      --cmd 'wc -l <README >lines.txt && echo counted' --result lines.txt)"
    id="$(jq -r .id <<<"$out")"
    assert_eq "$(tr -d ' ' <"$XDG_DATA_HOME/cel/sandbox/results/$id/lines.txt")" 1
    grep -rqF "sandbox job $id passed" "$T/inbox" || { echo "no result mail"; exit 1; }
    [ -z "$(docker ps -aq --filter "label=cel.sandbox=$id")" ] || { echo "the job's container is still there"; exit 1; }

    # A container that is made but cannot start is removed by create itself.
    printf 'FROM %s\nUSER no-such-user\n' "$tag" \
      | docker build -q --label cel.test=true -t "$bad" - >/dev/null 2>&1
    rc=0; "$CEL_ROOT/bin/cel" sandbox create --provider local-docker --owner alice --image "$bad" >/dev/null 2>"$T/err" || rc=$?
    assert_eq "$rc" 1
    assert_contains "$(cat "$T/err")" "start"
    [ -z "$(docker ps -aq --filter "ancestor=$bad")" ] || { echo "a container that never started was left"; exit 1; }
  )
}

_dk_wait_start() { # <pid> <file> <ready pattern>
  # The suite's per-test timeout bounds a live service that never starts.
  # An early exit, unlike a slow start, is a failure right here.
  while kill -0 "$1" 2>/dev/null; do
    if [ -s "$2" ] && grep -Eq "$3" "$2"; then return 0; fi
    sleep 0.1
  done
  echo "${2##*/}: process exited before it was ready" >&2
  return 1
}

# Drive the startup clock without Docker. The old loop fell through after
# fifty polls, so the next service started before its dependency was ready.
test_sandbox_docker_waits_for_a_slow_proxy_and_gateway() {
  local dir polls=0 file ready pattern pid
  dir="$(mktemp -d)"
  sleep() {
    polls=$((polls + 1))
    if [ "$polls" = 51 ]; then printf '%s\n' "$ready" > "$file"; fi
  }
  for ready in 'proxy listening' 4321; do
    file="$dir/start"; : > "$file"; polls=0
    if [ "$ready" = 4321 ]; then pattern='^[0-9]+$'; else pattern=listening; fi
    _dk_wait_start "$BASHPID" "$file" "$pattern" || return 1
    assert_eq "$(cat "$file")" "$ready" || return 1
  done
  # A stale ready line must not let a dead process through.
  true & pid=$!
  wait "$pid"
  if _dk_wait_start "$pid" "$file" "$pattern" 2>/dev/null; then return 1; fi
  rm -rf "$dir"
}

test_sandbox_docker_agent_mail_terminal_the_proxy_and_an_open_network() {
  if ! docker info >/dev/null 2>&1; then
    echo "skipped: Docker is not usable here (docker info failed)"
    return 0
  fi
  rt_fixture_install || return 1
  (
    T="$(mktemp -d)"
    life="" proxy="" gw=""
    trap 'for p in "$life" "$proxy" "$gw"; do [ -z "$p" ] || kill "$p" 2>/dev/null; done; _dk_ours; rm -rf "$T"' EXIT
    trap 'exit 130' INT TERM
    _dk_image || exit 1
    export CEL_SANDBOX_IMAGE="$tag" CEL_INBOX_DIR="$T/inbox"
    unset CEL_SANDBOX_FAKE_DIR
    set -e
    trap 'echo "failed at line $LINENO"' ERR

    # An agent sandbox with a capped model token: cel-agent goes in at create,
    # and nothing from the host is mounted.
    out="$("$CEL_ROOT/bin/cel" sandbox create --provider local-docker --owner alice --workspace demo --agent w1 \
      --models m1 --max-requests 5 --max-tokens 100000)"
    id="$(jq -r .id <<<"$out")"; pid="$(jq -r .provider_id <<<"$out")"
    [ "$(jq -r .agent_sha256 <<<"$out")" = "$(sha256sum "$XDG_DATA_HOME/cel/bin/current/cel-agent" | cut -d' ' -f1)" ] \
      || { echo "cel-agent went in unchecked"; exit 1; }
    assert_eq "$(docker inspect -f '{{.HostConfig.NetworkMode}} {{json .HostConfig.Binds}}' "$pid")" "bridge null"

    # The proxy (a gateway stand-in behind it), then the lifecycle unit: it
    # relays the sandbox's mail and holds its model link (docker exec -i of
    # `cel relay`), joined to the proxy.
    python3 - "$T/gport" <<'PY' &
import http.server, json, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        self.rfile.read(int(self.headers.get("content-length", 0)))
        b = json.dumps({"ok": True, "usage": {"total_tokens": 3}}).encode()
        self.send_response(200); self.send_header("content-length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def log_message(self, *a): pass
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(s.server_address[1]))
s.serve_forever()
PY
    gw=$!
    _dk_wait_start "$gw" "$T/gport" '^[0-9]+$' || exit 1
    port_reserve pport || exit 1
    CEL_GATEWAY_KEY=gw-secret CEL_SANDBOX_GATEWAY="http://127.0.0.1:$(cat "$T/gport")" CEL_SANDBOX_PROXY_ADDR="127.0.0.1:$pport" \
      "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-proxy 2>"$T/proxy.log" &
    proxy=$!
    _dk_wait_start "$proxy" "$T/proxy.log" listening || { tail -5 "$T/proxy.log"; exit 1; }
    CEL_SANDBOX_RELAY_SECS=0.3 CEL_SANDBOX_REAP_SECS=3600 CEL_SANDBOX_PROXY_ADDR="127.0.0.1:$pport" \
      "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-lifecycle 2>"$T/life.log" &
    life=$!
    CEL_INBOX_ME=boss "$CEL_ROOT/bin/cel" inbox send w1 'down via docker' --workspace demo >/dev/null 2>&1
    seen=""
    for i in $(seq 1 100); do
      out="$("$CEL_ROOT/bin/cel" sandbox exec "$id" -- cel inbox read --all 2>/dev/null || true)"
      case "$(jq -r .stdout <<<"$out" 2>/dev/null)" in *"down via docker"*) seen=1; break ;; esac
      sleep 0.3
    done
    [ -n "$seen" ] || { echo "the mail never came down:"; tail -5 "$T/life.log"; exit 1; }
    "$CEL_ROOT/bin/cel" sandbox exec "$id" -- cel inbox send boss 'up via docker' --from root --kind escalation >/dev/null
    for i in $(seq 1 100); do
      jq -e 'select(.message == "up via docker")' "$T/inbox/demo.jsonl" >/dev/null 2>&1 && break
      sleep 0.3
    done
    assert_eq "$(jq -r 'select(.message == "up via docker") | .from' "$T/inbox/demo.jsonl")" w1
    for i in $(seq 1 100); do
      [ "$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r '.model_link.state // empty')" = up ] && break
      sleep 0.3
    done
    assert_eq "$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r '.model_link.state // empty')" up \
      || { tail -5 "$T/life.log"; exit 1; }

    # attach: a terminal in the sandbox on this one; its exit status is the program's.
    rc=0; out="$("$CEL_ROOT/bin/cel" sandbox attach "$id" -- sh -c 'echo "attached $((6 * 7)) $(tty)"; exit 3' </dev/null)" || rc=$?
    assert_eq "$rc" 1
    assert_contains "$out" "attached 42 /dev/pts/"

    # The capped token answered through the model link to the proxy, and the
    # network is Docker's default bridge: the outside is reachable, so package
    # managers work (docs/sandboxes.md "Network").
    out="$("$CEL_ROOT/bin/cel" sandbox exec "$id" --timeout 60 -- sh -c '
      . /cel/state/model.env
      printf "proxy:%s\n" "$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $ANTHROPIC_AUTH_TOKEN" \
        -H content-type:application/json -d "{\"model\":\"m1\",\"max_tokens\":5}" "$ANTHROPIC_BASE_URL/v1/messages")"
      # the probe prints its answer; a probe that fails must not fail the exec, which would stop the test before its proxy assertion
      if curl -s -m 10 -o /dev/null https://github.com/; then echo "reached github"; fi')"
    stdout="$(jq -r .stdout <<<"$out")"
    assert_contains "$stdout" "proxy:200"
    # Only where this host itself reaches the outside.
    if curl -s -o /dev/null -m 10 https://github.com/; then
      assert_contains "$stdout" "reached github"
    else
      echo "skipped: no outside network"
    fi
    jq -e --arg id "$id" 'select(.sandbox == $id and .decision == "forward")' "$XDG_DATA_HOME/cel/sandbox/audit.jsonl" >/dev/null

    "$CEL_ROOT/bin/cel" sandbox destroy "$id" >/dev/null
  )
}

# THE IMAGE'S pi LOADS THE IN-SANDBOX INBOX WAKE (docs/sandboxes.md "Mail"):
# the extension cel-agent writes (`cel hooks write pi`) loads in the pinned pi,
# its session starts, its watcher runs on cel-agent's inbox, and it says so
# (state/wake.json). The pi API it uses is there: idle, the composer's text,
# and a message that starts a turn.
test_sandbox_docker_pi_loads_the_in_sandbox_inbox_wake() {
  if ! docker info >/dev/null 2>&1; then
    echo "skipped: Docker is not usable here (docker info failed)"
    return 0
  fi
  rt_fixture_install || return 1
  (
    T="$(mktemp -d)"
    trap '_dk_ours; rm -rf "$T"' EXIT
    trap 'exit 130' INT TERM
    _dk_image || exit 1
    export CEL_SANDBOX_IMAGE="$tag" CEL_INBOX_DIR="$T/inbox"
    unset CEL_SANDBOX_FAKE_DIR
    set -e
    trap 'echo "failed at line $LINENO"' ERR
    out="$("$CEL_ROOT/bin/cel" sandbox create --provider local-docker --owner alice --workspace demo --agent w1 \
      --models m1 --max-requests 5 --max-tokens 100000)"
    id="$(jq -r .id <<<"$out")"
    out="$("$CEL_ROOT/bin/cel" sandbox exec "$id" -- cel hooks write pi)"
    assert_eq "$(jq -r .stdout <<<"$out" | jq -c .args)" '["--extension","state/hooks/inbox.omp.ts"]'
    # The API the extension calls, in the pinned pi's own build.
    out="$("$CEL_ROOT/bin/cel" sandbox exec "$id" -- sh -c '
      d="$(npm root -g)/@earendil-works/pi-coding-agent/dist"
      for w in isIdle getEditorText sendMessage triggerTurn before_agent_start agent_end session_start session_shutdown; do
        grep -rqF "$w" "$d" || echo "missing $w"
      done; pi --version')"
    assert_eq "$(jq -r .stdout <<<"$out" | grep -c missing || true)" 0 || { jq -r .stdout <<<"$out"; exit 1; }
    # pi with the extension, in RPC mode (no terminal, no model call): its
    # session starts and the wake says it is watching.
    printf '{"providers":{"cel-proxy":{"baseUrl":"http://127.0.0.1:8318","api":"anthropic-messages","apiKey":"$ANTHROPIC_AUTH_TOKEN","authHeader":true,"models":[{"id":"m1"}]}}}' > "$T/models.json"
    "$CEL_ROOT/bin/cel" sandbox put "$id" "$T/models.json" /cel/state/pi/models.json --mode 0600 >/dev/null
    out="$("$CEL_ROOT/bin/cel" sandbox exec "$id" --timeout 120 -- sh -c '
      export CEL_IN_SANDBOX=1 PI_CODING_AGENT_DIR=/cel/state/pi
      set -a; . /cel/state/model.env; set +a
      (printf "{\"type\":\"get_state\"}\n"; sleep 15) | timeout 40 pi --mode rpc --no-session --model cel-proxy/m1 \
        --extension /cel/state/hooks/inbox.omp.ts >/tmp/pi.out 2>/tmp/pi.err &
      for i in $(seq 1 100); do grep -q watching state/wake.json 2>/dev/null && break; sleep 0.2; done
      cat state/wake.json 2>/dev/null || echo "no wake.json"
      pgrep -f "inbox watch" >/dev/null && echo "watcher up"
      wait
      echo "--- pi stderr"; head -20 /tmp/pi.err')"
    jq -r .stdout <<<"$out" | grep -q '"state":"watching"' || { echo "the wake never said watching:"; jq -r .stdout <<<"$out"; exit 1; }
    jq -r .stdout <<<"$out" | grep -qx 'watcher up' || { jq -r .stdout <<<"$out"; exit 1; }
    ! jq -r .stdout <<<"$out" | grep -qi 'cannot find module\|failed to load' || { jq -r .stdout <<<"$out"; exit 1; }
  )
}

# THE IMAGE'S claude TAKES THE IN-SANDBOX HOOKS (docs/sandboxes.md "Mail"):
# the settings cel-agent writes (`cel hooks write claude`) load in the
# image's claude, its SessionStart hook reports the turn state with the
# session's id, it publishes its native peer socket
# (CLAUDE_CODE_MESSAGING_SOCKET), and the watcher says it is watching
# (state/wake.json). Print mode: no terminal, and no model is reached.
test_sandbox_docker_claude_takes_the_in_sandbox_inbox_wake() {
  if ! docker info >/dev/null 2>&1; then
    echo "skipped: Docker is not usable here (docker info failed)"
    return 0
  fi
  rt_fixture_install || return 1
  (
    T="$(mktemp -d)"
    trap '_dk_ours; rm -rf "$T"' EXIT
    trap 'exit 130' INT TERM
    _dk_image || exit 1
    export CEL_SANDBOX_IMAGE="$tag" CEL_INBOX_DIR="$T/inbox"
    unset CEL_SANDBOX_FAKE_DIR
    set -e
    trap 'echo "failed at line $LINENO"' ERR
    out="$("$CEL_ROOT/bin/cel" sandbox create --provider local-docker --owner alice --workspace demo --agent w1 \
      --models m1 --max-requests 5 --max-tokens 100000)"
    id="$(jq -r .id <<<"$out")"
    out="$("$CEL_ROOT/bin/cel" sandbox exec "$id" -- cel hooks write claude)"
    assert_eq "$(jq -r .stdout <<<"$out" | jq -c .args)" '["--settings","state/hooks/claude-settings.json"]'
    out="$("$CEL_ROOT/bin/cel" sandbox exec "$id" --timeout 120 -- sh -c '
      export CEL_IN_SANDBOX=1
      set -a; . /cel/state/model.env; set +a
      sh -c "export CEL_AGENT_PID=\$\$; exec claude -p hi --settings /cel/state/hooks/claude-settings.json" >/tmp/c.out 2>&1 &
      c=$!
      for i in $(seq 1 150); do grep -q watching state/wake.json 2>/dev/null && break; sleep 0.2; done
      echo "wake: $(cat state/wake.json 2>/dev/null || echo none)"
      echo "session: $(cat state/session.json 2>/dev/null || echo none)"
      echo "pid: $c"
      cat state/claude-wake/state.json 2>/dev/null; echo
      kill "$c" 2>/dev/null; wait "$c" 2>/dev/null
      echo "--- claude"; head -20 /tmp/c.out')"
    so="$(jq -r .stdout <<<"$out")"
    pid="$(sed -n 's/^pid: //p' <<<"$so")"
    wake="$(sed -n 's/^wake: //p' <<<"$so")"
    sess="$(sed -n 's/^session: //p' <<<"$so")"
    assert_eq "$(jq -r .state <<<"$wake" 2>/dev/null)" watching || { echo "the wake never said watching:"; echo "$so"; exit 1; }
    assert_eq "$(jq -r .pid <<<"$wake")" "$pid" || { echo "$so"; exit 1; }
    assert_eq "$(jq -r .pid <<<"$sess")" "$pid" || { echo "$so"; exit 1; }
    # Print mode submits its prompt at once: the state is idle, then working.
    jq -e '(.agent_status == "idle" or .agent_status == "working") and (.agent_session | test("^[0-9a-f-]{36}$"))' <<<"$sess" >/dev/null || { echo "$so"; exit 1; }
  )
}
