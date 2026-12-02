# shellcheck shell=bash
# SANDBOXES ON local-docker, END TO END (docs/sandboxes.md): the core flow of
# tests/sandbox.test.sh against the real Docker Engine API. Without a usable
# Docker it says so and passes - CI runs it with Docker.
#
# The image is built here only (docker/sandbox-base/), tagged once per run and
# labelled cel.test=true (its containers inherit the label); everything this
# test makes - containers and the image - is removed when it ends, pass or
# fail. Nothing is pushed anywhere.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

_dk_cleanup() { # <image tag>
  local c
  c="$(docker ps -aq --filter "ancestor=$1" 2>/dev/null)"
  [ -z "$c" ] || docker rm -f $c >/dev/null 2>&1
  docker rmi -f "$1" >/dev/null 2>&1
  return 0
}

test_sandbox_docker_create_exec_put_get_dispatch_collect_and_destroy() {
  if ! docker info >/dev/null 2>&1; then
    echo "skipped: Docker is not usable here (docker info failed)"
    return 0
  fi
  rt_fixture_install || return 1
  local T tag id out pid rc old
  # A run killed at its time limit cannot run its trap: its image is removed
  # here by the next run, once the pid in its tag is gone.
  for old in $(docker images --filter label=cel.test=true --format '{{.Repository}}:{{.Tag}}' 2>/dev/null); do
    case "$old" in
      cel-sandbox-base:test-*) kill -0 "$(printf '%s' "${old#*:test-}" | cut -d- -f1)" 2>/dev/null || _dk_cleanup "$old" ;;
    esac
  done
  T="$(mktemp -d)"
  tag="cel-sandbox-base:test-$$-$(date +%s)"
  trap "_dk_cleanup '$tag'; rm -rf '$T'" RETURN
  docker build -q --label cel.test=true -t "$tag" "$CEL_ROOT/docker/sandbox-base" >"$T/build.log" 2>&1 \
    || { echo "image build failed:"; tail -20 "$T/build.log"; return 1; }
  export CEL_SANDBOX_IMAGE="$tag" CEL_INBOX_DIR="$T/inbox"
  unset CEL_SANDBOX_FAKE_DIR

  out="$("$CEL_ROOT/bin/cel" sandbox create --provider local-docker --owner alice --workspace demo)" \
    || { echo "create failed: $out"; return 1; }
  id="$(jq -r .id <<<"$out")"; pid="$(jq -r .provider_id <<<"$out")"
  assert_eq "$(docker inspect -f '{{index .Config.Labels "cel.sandbox"}} {{index .Config.Labels "cel.test"}} {{.HostConfig.NetworkMode}}' "$pid")" \
    "$id true none" || return 1
  printf 'payload\n' >"$T/in.txt"
  "$CEL_ROOT/bin/cel" sandbox put "$id" "$T/in.txt" /cel/data/in.txt >/dev/null || { echo "put failed"; return 1; }
  out="$("$CEL_ROOT/bin/cel" sandbox exec "$id" --workdir /cel/data -- sh -c 'cat in.txt; echo err >&2; tr a-z A-Z <in.txt >out.txt')" \
    || { echo "exec failed: $out"; return 1; }
  assert_eq "$(jq -r .stdout <<<"$out")" payload || return 1
  assert_eq "$(jq -r .stderr <<<"$out")" err || return 1
  "$CEL_ROOT/bin/cel" sandbox get "$id" /cel/data/out.txt "$T/out.txt" >/dev/null || { echo "get failed"; return 1; }
  assert_eq "$(cat "$T/out.txt")" PAYLOAD || return 1
  rc=0; "$CEL_ROOT/bin/cel" sandbox exec "$id" -- sh -c 'exit 5' >"$T/x" || rc=$?
  assert_eq "$rc:$(jq -r .exit "$T/x")" "1:5" || return 1

  # collect: the sandbox commits on a branch and bundles it.
  git init -q -b main "$T/repo" && printf 'one\n' >"$T/repo/README" && git -C "$T/repo" add README && git -C "$T/repo" commit -qm one
  git -C "$T/repo" bundle create -q "$T/main.bundle" main
  "$CEL_ROOT/bin/cel" sandbox put "$id" "$T/main.bundle" /cel/in/main.bundle >/dev/null || return 1
  out="$("$CEL_ROOT/bin/cel" sandbox exec "$id" -- sh -c 'git clone -q in/main.bundle w && cd w && git checkout -qb feature && echo doc >a.md && git add a.md && git commit -qm doc && mkdir -p ../out && git bundle create -q ../out/branch.bundle main..feature')" \
    || { echo "in-sandbox commit failed: $out"; return 1; }
  out="$("$CEL_ROOT/bin/cel" sandbox collect "$id" --repo "$T/repo" --branch feature --base main --allow '*.md')" \
    || { echo "collect failed: $out"; return 1; }
  assert_eq "$(jq -r '.files | join(",")' <<<"$out")" a.md || return 1

  "$CEL_ROOT/bin/cel" sandbox destroy "$id" >/dev/null || { echo "destroy failed"; return 1; }
  [ -z "$(docker ps -aq --filter "label=cel.sandbox=$id")" ] || { echo "the container is still there"; return 1; }

  # dispatch: a job in a fresh sandbox, its result mailed, the sandbox gone.
  out="$("$CEL_ROOT/bin/cel" sandbox dispatch --provider local-docker --repo "$T/repo" --to widget-orch \
    --cmd 'wc -l <README >lines.txt && echo counted' --result lines.txt)" || { echo "dispatch failed: $out"; return 1; }
  id="$(jq -r .id <<<"$out")"
  assert_eq "$(tr -d ' ' <"$XDG_DATA_HOME/cel/sandbox/results/$id/lines.txt")" 1 || return 1
  grep -rqF "sandbox job $id passed" "$T/inbox" || { echo "no result mail"; return 1; }
  [ -z "$(docker ps -aq --filter "label=cel.sandbox=$id")" ] || { echo "the job's container is still there"; return 1; }
}
