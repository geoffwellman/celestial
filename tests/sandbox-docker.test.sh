# shellcheck shell=bash
# SANDBOXES ON local-docker, END TO END (docs/sandboxes.md): the core flow of
# tests/sandbox.test.sh against the real Docker Engine API. Without a usable
# Docker it says so and passes - CI runs it with Docker.
#
# The image is built here only (docker/sandbox-base/), tagged once per run and
# labelled cel.test=true (its containers inherit the label); everything this
# test makes - containers and images - is removed when it ends, pass, fail or
# signal (an EXIT/INT/TERM trap in the test's own subshell). A run killed at
# the suite's time limit cannot run its trap: the next run removes the images
# of runs whose pid is gone. Nothing labelled cel.keep is ever removed, and
# nothing is pushed anywhere.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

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
_dk_sweep() { # images a killed run left behind
  local old
  for old in $(docker images --filter label=cel.test=true --format '{{.Repository}}:{{.Tag}}' 2>/dev/null); do
    case "$old" in
      cel-sandbox-base:test-*|cel-sandbox-bad:test-*)
        kill -0 "$(printf '%s' "${old#*:test-}" | cut -d- -f1)" 2>/dev/null || _dk_cleanup "$old" ;;
    esac
  done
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
    tag="cel-sandbox-base:test-$BASHPID-$(date +%s)"
    bad="cel-sandbox-bad:test-$BASHPID-$(date +%s)"
    life=""
    trap '[ -z "$life" ] || kill "$life" 2>/dev/null; _dk_cleanup "$tag" "$bad"; rm -rf "$T"' EXIT
    trap 'exit 130' INT TERM
    docker build -q --label cel.test=true -t "$tag" "$CEL_ROOT/docker/sandbox-base" >"$T/build.log" 2>&1 \
      || { echo "image build failed:"; tail -20 "$T/build.log"; exit 1; }
    export CEL_SANDBOX_IMAGE="$tag" CEL_INBOX_DIR="$T/inbox"
    unset CEL_SANDBOX_FAKE_DIR
    set -e
    trap 'echo "failed at line $LINENO"' ERR

    out="$("$CEL_ROOT/bin/cel" sandbox create --provider local-docker --owner alice --workspace demo)" \
      || { echo "create failed: $out"; exit 1; }
    id="$(jq -r .id <<<"$out")"; pid="$(jq -r .provider_id <<<"$out")"
    assert_eq "$(docker inspect -f '{{index .Config.Labels "cel.sandbox"}} {{index .Config.Labels "cel.test"}} {{.HostConfig.NetworkMode}} {{.HostConfig.CapDrop}}' "$pid")" \
      "$id true none [ALL]"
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

    # An agent sandbox: the lifecycle unit puts cel-agent in and relays its
    # mail both ways, stamping what it sends with its own name.
    out="$("$CEL_ROOT/bin/cel" sandbox create --provider local-docker --owner alice --workspace demo --agent w1 --mail-to boss)"
    id="$(jq -r .id <<<"$out")"
    CEL_SANDBOX_RELAY_SECS=0.3 CEL_SANDBOX_REAP_SECS=3600 "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-lifecycle 2>"$T/life.log" &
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
    kill "$life"; life=""
    "$CEL_ROOT/bin/cel" sandbox destroy "$id" >/dev/null

    # A container that is made but cannot start is removed by create itself.
    printf 'FROM %s\nUSER no-such-user\n' "$tag" \
      | docker build -q --label cel.test=true -t "$bad" - >/dev/null 2>&1
    rc=0; "$CEL_ROOT/bin/cel" sandbox create --provider local-docker --owner alice --image "$bad" >/dev/null 2>"$T/err" || rc=$?
    assert_eq "$rc" 1
    assert_contains "$(cat "$T/err")" "start"
    [ -z "$(docker ps -aq --filter "ancestor=$bad")" ] || { echo "a container that never started was left"; exit 1; }
  )
}
