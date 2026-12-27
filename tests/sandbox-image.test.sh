# shellcheck shell=bash
# docker: two tests here run the real Docker engine (docker info gates them), so the fence keeps its socket for this file
# THE LOCAL-DOCKER IMAGE (lib/install.sh sandbox_image_ensure, docs/sandboxes.md):
# `cel setup` and `cel update`'s reconcile pass build cel-sandbox-base:local
# when it is missing or was built from a different Dockerfile, label it with
# the Dockerfile's sha256 and cel.keep=true, keep the previous image until the
# new one builds, and skip with one note when Docker is not usable. A stub
# docker (CEL_SANDBOX_DOCKER) stands in for the engine: it keeps one image in
# a state file and logs every call. The box's own docker is never called.
# The free space is a stub df too (FAKE_FREE_BYTES), so no floor depends on the box's disk.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/assert.sh"

_SI_GIB=1073741824   # one GiB in bytes: the floors and sizes below are whole GiB
_si_fixture() { # -> T, with T/root/docker/sandbox-base/Dockerfile, T/bin/docker and T/dfbin/df
  T="$(mktemp -d)"
  mkdir -p "$T/root/docker/sandbox-base" "$T/bin" "$T/dfbin"
  printf 'FROM scratch\n' >"$T/root/docker/sandbox-base/Dockerfile"
  : >"$T/docker.log"
  cat >"$T/bin/docker" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$SI_DIR/docker.log"
st="$SI_DIR/image"
case "$1" in
  info) [ ! -e "$SI_DIR/NODOCKER" ] ;;
  image)
    [ -f "$st" ] || { echo "Error: No such image: $5" >&2; exit 1; }
    case "$4" in
      *Id*) sed -n 's/^id=//p' "$st" ;;
      *sha256*) sed -n 's/^sha=//p' "$st" ;;
      *json*) printf '{"Size":%s}\n' "$(sed -n 's/^size=//p' "$st")" ;;
    esac ;;
  build)
    [ ! -e "$SI_DIR/FAILBUILD" ] || { echo "step 3/9 failed" >&2; exit 1; }
    sha=""; for a in "$@"; do case "$a" in cel.sandbox-base.sha256=*) sha="${a#*=}" ;; esac; done
    printf 'sha=%s\nid=sha256:%s\nsize=%s\n' "$sha" "$RANDOM$RANDOM" "${SI_IMAGE_BYTES:-3221225472}" >"$st" ;;
  rmi) ;;
esac
EOS
  cat >"$T/dfbin/df" <<'EOS'
#!/bin/sh
# The free space the suite reports (FAKE_FREE_BYTES), never the box's own disk.
case "$*" in
  "-P -B1 "*) printf 'Filesystem 1B-blocks Used Available Capacity Mounted on\nfake 1 1 %s 1%% /\n' "$FAKE_FREE_BYTES" ;;
  *) exec /usr/bin/df "$@" ;;
esac
EOS
  chmod +x "$T/bin/docker" "$T/dfbin/df"
  export PATH="$T/dfbin:$PATH" FAKE_FREE_BYTES=1000000000000
}

_si_run() { # <fn> -> output; rc in SI_RC. The free-space floor is SI_FLOOR (GiB), 0 (off) unless a test sets it; the free space FAKE_FREE_BYTES; a built image's size SI_IMAGE_BYTES.
  SI_RC=0
  SI_OUT="$(SI_DIR="$T" CEL_SANDBOX_DOCKER="$T/bin/docker" CEL_BOX_FREE_FLOOR_GB="${SI_FLOOR:-0}" \
    FAKE_FREE_BYTES="$FAKE_FREE_BYTES" SI_IMAGE_BYTES="${SI_IMAGE_BYTES:-}" CEL_BUILD_SLOT_DIR="$T/slot" bash -c '
      set -euo pipefail
      source "$1/lib/install.sh"
      CEL_ROOT="$2"
      '"$1" _ "$CEL_ROOT" "$T/root" 2>&1)" || SI_RC=$?
}

_si_builds() { grep -c '^build ' "$T/docker.log" || true; }

test_sandbox_image_only_cold_build_skips_the_suite_proxy() {
  source "$CEL_ROOT/tests/lib/sandbox-image.sh"
  local dead="$HTTPS_PROXY" log
  log="$(mktemp)"
  [[ "$dead" == http://127.0.0.1:* ]] || return 1
  docker() {
    case "$1" in
      image) echo "$HTTPS_PROXY" > "$log.inspect"; return 1 ;;
      build) printf '%s' "${HTTP_PROXY-}${HTTPS_PROXY-}${ALL_PROXY-}${http_proxy-}${https_proxy-}${all_proxy-}" ;;
      *) return 1 ;;
    esac
  }
  sandbox_image_build "$log" || return 1
  assert_eq "$(cat "$log.inspect")" "$dead" && assert_eq "$(cat "$log")" '' && assert_eq "$HTTPS_PROXY" "$dead"
}

test_sandbox_image_built_when_missing_with_keep_and_sha_labels() {
  _si_fixture
  local sum; sum="$(sha256sum "$T/root/docker/sandbox-base/Dockerfile" | cut -d' ' -f1)"
  _si_run sandbox_image_ensure
  assert_eq "$SI_RC" 0 || { printf '%s\n' "$SI_OUT"; return 1; }
  assert_contains "$SI_OUT" "cel-sandbox-base:local built" || return 1
  local b; b="$(grep '^build ' "$T/docker.log")"
  assert_contains "$b" "--label cel.keep=true" || return 1
  assert_contains "$b" "--label cel.sandbox-base.sha256=$sum" || return 1
  assert_contains "$b" "-t cel-sandbox-base:local $T/root/docker/sandbox-base" || return 1
  rm -rf "$T"
}

test_sandbox_image_unchanged_dockerfile_builds_nothing_the_second_time() {
  _si_fixture
  _si_run sandbox_image_ensure
  _si_run sandbox_image_ensure
  assert_eq "$SI_RC" 0 || return 1
  assert_eq "$SI_OUT" "" || return 1
  assert_eq "$(_si_builds)" 1 || return 1
  _si_run sandbox_image_state
  assert_eq "$SI_OUT" current || return 1
  rm -rf "$T"
}

test_sandbox_image_rebuilt_when_the_dockerfile_changes_and_old_removed_after() {
  _si_fixture
  _si_run sandbox_image_ensure
  local old; old="$(sed -n 's/^id=//p' "$T/image")"
  printf 'FROM scratch\nLABEL x=1\n' >"$T/root/docker/sandbox-base/Dockerfile"
  _si_run sandbox_image_state
  assert_eq "$SI_OUT" stale || return 1
  _si_run sandbox_image_ensure
  assert_eq "$SI_RC" 0 || { printf '%s\n' "$SI_OUT"; return 1; }
  assert_eq "$(_si_builds)" 2 || return 1
  # the old image goes only once the new one has its tag
  assert_eq "$(grep -E '^(build|rmi) ' "$T/docker.log" | tail -2 | cut -d' ' -f1 | tr '\n' ' ')" "build rmi " || return 1
  assert_eq "$(grep '^rmi ' "$T/docker.log")" "rmi $old" || return 1
  rm -rf "$T"
}

test_sandbox_image_a_failed_build_keeps_the_previous_image() {
  _si_fixture
  _si_run sandbox_image_ensure
  local before; before="$(cat "$T/image")"
  printf 'FROM scratch\nLABEL x=2\n' >"$T/root/docker/sandbox-base/Dockerfile"
  touch "$T/FAILBUILD"
  _si_run sandbox_image_ensure
  assert_eq "$SI_RC" 1 || return 1
  assert_contains "$SI_OUT" "the previous image stays in use" || return 1
  assert_contains "$SI_OUT" "step 3/9 failed" || return 1
  assert_eq "$(cat "$T/image")" "$before" || return 1
  if grep -q '^rmi ' "$T/docker.log"; then echo "removed an image after a failed build"; return 1; fi
  rm -rf "$T"
}

test_sandbox_image_skipped_with_one_note_without_docker() {
  _si_fixture
  touch "$T/NODOCKER"
  _si_run sandbox_image_ensure
  assert_eq "$SI_RC" 0 || return 1
  assert_contains "$SI_OUT" "no usable Docker here" || return 1
  assert_eq "$(printf '%s\n' "$SI_OUT" | grep -c .)" 1 || return 1
  assert_eq "$(_si_builds)" 0 || return 1
  rm -rf "$T"
}

# A BUILD NEEDS ROOM: when the build would leave the disk below the floor it
# is skipped with one warning and no failure (the update goes on), and a later
# update with room builds it. No box has a petabyte free, so that floor is
# always above it.
test_sandbox_image_not_built_below_the_free_space_floor_and_built_by_a_later_update() {
  _si_fixture
  SI_FLOOR=1000000 _si_run sandbox_image_ensure
  assert_eq "$SI_RC" 0 || { printf '%s\n' "$SI_OUT"; return 1; }
  assert_contains "$SI_OUT" "cel-sandbox-base:local not built - " || return 1
  assert_contains "$SI_OUT" "would leave less than the 1000000 GiB floor (CEL_BOX_FREE_FLOOR_GB); a later cel update builds it" || return 1
  assert_eq "$(grep -c 'not built' <<<"$SI_OUT")" 1 || { printf '%s\n' "$SI_OUT"; return 1; }
  assert_eq "$(_si_builds)" 0 || return 1
  SI_FLOOR=1 _si_run sandbox_image_ensure
  assert_eq "$SI_RC" 0 || return 1
  assert_eq "$(_si_builds)" 1 || return 1
  rm -rf "$T"
}

# THE FLOOR IS WHOLE GiB (2^30 bytes) AND HOLDS EXACTLY AT ITS EDGE: the first
# build's 3 GiB estimate goes ahead when it leaves exactly the 20 GiB floor, and
# is skipped one byte short of it (20 decimal GB would build at that byte).
test_sandbox_image_the_free_space_floor_is_whole_gib_and_holds_exactly() {
  _si_fixture
  FAKE_FREE_BYTES=$((23 * _SI_GIB - 1)) SI_FLOOR=20 _si_run sandbox_image_ensure
  assert_eq "$SI_RC" 0 || return 1
  assert_contains "$SI_OUT" "would leave less than the 20 GiB floor (CEL_BOX_FREE_FLOOR_GB)" || { printf '%s\n' "$SI_OUT"; return 1; }
  assert_eq "$(_si_builds)" 0 || return 1
  FAKE_FREE_BYTES=$((23 * _SI_GIB)) SI_FLOOR=20 _si_run sandbox_image_ensure
  assert_eq "$(_si_builds)" 1 || return 1
  rm -rf "$T"
}

# A BUILD THAT REPLACES AN IMAGE IS SIZED BY THAT IMAGE, not by the 3 GiB
# first-build estimate: a stale 10 GiB image needs 30 GiB free to leave 20.
test_sandbox_image_the_floor_counts_the_image_it_replaces() {
  _si_fixture
  SI_IMAGE_BYTES=$((10 * _SI_GIB)) _si_run sandbox_image_ensure
  assert_eq "$(_si_builds)" 1 || return 1
  printf 'FROM scratch\nLABEL x=3\n' >"$T/root/docker/sandbox-base/Dockerfile"
  FAKE_FREE_BYTES=$((29 * _SI_GIB)) SI_FLOOR=20 _si_run sandbox_image_ensure
  assert_contains "$SI_OUT" "building it (about 10.0 GiB) would leave less than the 20 GiB floor" || { printf '%s\n' "$SI_OUT"; return 1; }
  assert_contains "$SI_OUT" "the previous image stays in use, and a later cel update builds it" || return 1
  assert_eq "$(_si_builds)" 1 || return 1
  FAKE_FREE_BYTES=$((30 * _SI_GIB)) SI_FLOOR=20 _si_run sandbox_image_ensure
  assert_eq "$(_si_builds)" 2 || return 1
  rm -rf "$T"
}

# Whole GiB in base 10: a leading zero is not octal (08 is eight, 010 ten).
test_sandbox_image_a_floor_with_a_leading_zero_is_read_in_base_10() {
  _si_fixture
  SI_FLOOR=0999999 _si_run sandbox_image_room
  assert_eq "$SI_RC" 1 || return 1
  assert_contains "$SI_OUT" "less than the 999999 GiB floor" || { printf '%s\n' "$SI_OUT"; return 1; }
  # 12 GiB free and a 3 GiB image leave 9 GiB: under a floor of 10, not under one of 8
  FAKE_FREE_BYTES=$((12 * _SI_GIB)) SI_FLOOR=010 _si_run sandbox_image_room
  assert_eq "$SI_RC" 1 || { printf '%s\n' "$SI_OUT"; return 1; }
  assert_contains "$SI_OUT" "less than the 10 GiB floor" || { printf '%s\n' "$SI_OUT"; return 1; }
  SI_FLOOR=08 _si_run sandbox_image_room
  if [[ "$SI_OUT" == *"value too great"* ]]; then echo "$SI_OUT"; return 1; fi
  rm -rf "$T"
}

# THE SANDBOX IMAGE'S OWN FLOOR KNOB IS GONE: CEL_BOX_IMAGE_MIN_FREE_GB, set to a
# floor that would skip the build, changes nothing - the box's floor is the one.
test_sandbox_image_the_retired_image_floor_knob_is_not_read() {
  _si_fixture
  local out
  out="$(SI_DIR="$T" CEL_SANDBOX_DOCKER="$T/bin/docker" CEL_BOX_IMAGE_MIN_FREE_GB=1000000 CEL_BUILD_SLOT_DIR="$T/slot" bash -c '
    set -euo pipefail
    source "$1/lib/install.sh"
    CEL_ROOT="$2"
    sandbox_image_ensure' _ "$CEL_ROOT" "$T/root" 2>&1)" || { printf '%s\n' "$out"; return 1; }
  assert_eq "$(_si_builds)" 1 || { printf '%s\n' "$out"; return 1; }
  rm -rf "$T"
}

test_sandbox_image_a_stale_image_below_the_floor_stays_in_use() {
  _si_fixture
  _si_run sandbox_image_ensure
  local before; before="$(cat "$T/image")"
  printf 'FROM scratch\nLABEL x=3\n' >"$T/root/docker/sandbox-base/Dockerfile"
  SI_FLOOR=1000000 _si_run sandbox_image_ensure
  assert_eq "$SI_RC" 0 || return 1
  assert_contains "$SI_OUT" "the previous image stays in use, and a later cel update builds it" || return 1
  assert_eq "$(_si_builds)" 1 || return 1
  assert_eq "$(cat "$T/image")" "$before" || return 1
  if grep -q '^rmi ' "$T/docker.log"; then echo "removed the image it kept"; return 1; fi
  rm -rf "$T"
}

test_sandbox_image_under_the_suite_never_calls_the_box_docker() {
  _si_fixture
  local out
  out="$(bash -c 'source "$1/lib/install.sh"; CEL_ROOT="$2"; unset CEL_SANDBOX_DOCKER; sandbox_image_state' _ "$CEL_ROOT" "$T/root")"
  assert_eq "$out" no-docker || return 1
  rm -rf "$T"
}

test_sandbox_image_runs_in_the_update_reconcile_pass() {
  grep -q '^  sandbox_image_ensure || rc=1$' "$CEL_ROOT/lib/update.sh" || { echo "_update_reconcile does not build the image"; return 1; }
  grep -q '^  sandbox_image_ensure || c_warn' "$CEL_ROOT/lib/install.sh" || { echo "cel setup does not build the image"; return 1; }
}

test_sandbox_image_doctor_line_says_missing_then_current() {
  _si_fixture
  mkdir -p "$T/data"
  local out
  out="$(SI_DIR="$T" CEL_SANDBOX_DOCKER="$T/bin/docker" XDG_DATA_HOME="$T/data" CEL_BOX_FREE_FLOOR_GB=0 bash -c '
    set -euo pipefail
    source "$1/lib/doctor.sh"; CEL_ROOT="$2"
    mkdir -p "$CEL_ROOT/systemd"; : >"$CEL_ROOT/systemd/cel-sandbox-proxy.service"
    systemctl() { echo inactive; }
    _doctor_sandbox_lines' _ "$CEL_ROOT" "$T/root" 2>&1)"
  assert_contains "$out" "cel-sandbox-base:local missing - run: cel update (builds cel-sandbox-base:local)" || return 1
  _si_run sandbox_image_ensure
  out="$(SI_DIR="$T" CEL_SANDBOX_DOCKER="$T/bin/docker" XDG_DATA_HOME="$T/data" CEL_BOX_FREE_FLOOR_GB=0 bash -c '
    set -euo pipefail
    source "$1/lib/doctor.sh"; CEL_ROOT="$2"
    systemctl() { echo inactive; }
    _doctor_sandbox_lines' _ "$CEL_ROOT" "$T/root" 2>&1)"
  assert_contains "$out" "cel-sandbox-base:local present and current" || return 1
  rm -rf "$T"
}

test_sandbox_image_doctor_says_a_missing_image_needs_room() {
  _si_fixture
  mkdir -p "$T/data" "$T/root/systemd"; : >"$T/root/systemd/cel-sandbox-proxy.service"
  local out
  out="$(SI_DIR="$T" CEL_SANDBOX_DOCKER="$T/bin/docker" XDG_DATA_HOME="$T/data" CEL_BOX_FREE_FLOOR_GB=1000000 bash -c '
    set -euo pipefail
    source "$1/lib/doctor.sh"; CEL_ROOT="$2"
    systemctl() { echo inactive; }
    _doctor_sandbox_lines' _ "$CEL_ROOT" "$T/root" 2>&1)"
  assert_contains "$out" "cel-sandbox-base:local missing - not built: " || { printf '%s\n' "$out"; return 1; }
  assert_contains "$out" "would leave less than the 1000000 GiB floor (CEL_BOX_FREE_FLOOR_GB); free space, then run: cel update" || return 1
  rm -rf "$T"
}

test_sandbox_image_has_python_pip_venv_and_a_compiler() {
  if ! docker info >/dev/null 2>&1; then
    echo "skipped: Docker is not usable here (docker info failed)"; return 0
  fi
  source "$CEL_ROOT/tests/lib/sandbox-image.sh"
  local tag d out; tag="$(sandbox_image_tag)"; d="$(mktemp -d)"
  sandbox_image_build "$d/build.log" || { echo "image build failed:"; tail -20 "$d/build.log"; return 1; }
  # A tiny wheel made here, so pip installs it with no network at all; it
  # needs python3 on the host.
  local wheel=1
  if ! command -v python3 >/dev/null 2>&1; then
    wheel=0; echo "skipped: no python3 on the host to build the test wheel"
  else
  python3 - "$d" <<'PY'
import sys, zipfile
w = zipfile.ZipFile(sys.argv[1] + "/celtiny-1.0-py3-none-any.whl", "w")
w.writestr("celtiny/__init__.py", "X = 42\n")
w.writestr("celtiny-1.0.dist-info/METADATA", "Metadata-Version: 2.1\nName: celtiny\nVersion: 1.0\n")
w.writestr("celtiny-1.0.dist-info/WHEEL", "Wheel-Version: 1.0\nGenerator: test\nRoot-Is-Purelib: true\nTag: py3-none-any\n")
w.writestr("celtiny-1.0.dist-info/RECORD", "")
w.close()
PY
  fi
  chmod -R a+rX "$d"
  # As the sandbox runs it: its own user, no network, no new privileges.
  out="$(docker run --rm --network none --security-opt no-new-privileges --cap-drop ALL -v "$d:/w:ro" "$tag" sh -c '
    for c in python3 pip gcc make jq yq ss unzip ssh; do command -v "$c" >/dev/null || echo "missing $c"; done
    python3 -m venv /tmp/v && /tmp/v/bin/python -c "print(\"venv ok\")"
    if [ -e /w/celtiny-1.0-py3-none-any.whl ]; then
      pip install --user --no-index /w/celtiny-1.0-py3-none-any.whl >/dev/null && python3 -c "import celtiny; print(\"user install\", celtiny.X)"
    fi
    # with /usr/bin alone on PATH too, and by the two filters an old jq gets wrong
    for p in "$PATH" /usr/bin:/bin; do
      printf "{\"a\":1}\n{\"a\":2}\n" | PATH="$p" jq -e "select(.a == 1)" >/dev/null &&
        PATH="$p" jq -ne "{label: 1} | {label}" >/dev/null && echo "jq ok $(PATH="$p" jq --version)"
    done
    echo "home $HOME path $PATH"' 2>&1)" || { echo "failed in the image: $out"; rm -rf "$d"; return 1; }
  rm -rf "$d"
  case "$out" in *missing*) echo "the image lacks a tool: $out"; return 1 ;; esac
  assert_contains "$out" "venv ok" || return 1
  assert_eq "$(grep -c "^jq ok jq-$(yq -r '.base_tools.jq.version' "$CEL_ROOT/agents.yaml")\$" <<<"$out")" 2 || { echo "$out"; return 1; }
  [ "$wheel" = 0 ] || assert_contains "$out" "user install 42" || return 1
  assert_contains "$out" "/home/agent/.local/bin" || return 1
}

# THE IMAGE'S RUST IS rust/rust-toolchain.toml'S. Daytona builds the
# Dockerfile's text alone, so it cannot read the toolchain file: the
# Dockerfile carries a copy of its pins, held to the file here.
_tc_value() { sed -n "s/^$1 *= *\"\\([^\"]*\\)\".*/\\1/p" "$CEL_ROOT/rust/rust-toolchain.toml"; }
_tc_list() { # <key> -> the toolchain file's array, one item per line
  sed -n "s/^$1 *= *\\[\\(.*\\)\\]/\\1/p" "$CEL_ROOT/rust/rust-toolchain.toml" | tr ',' '\n' | tr -d ' "' | grep . || true
}

test_sandbox_image_rust_pins_are_the_toolchain_files() {
  local df="$CEL_ROOT/docker/sandbox-base/Dockerfile" want inst x n
  want="$(_tc_value channel)"
  [ -n "$want" ] || { echo "rust/rust-toolchain.toml names no channel"; return 1; }
  assert_eq "$(sed -n 's/^ARG RUST_VERSION=//p' "$df")" "$want" || return 1
  # The RUN that installs it, its continuations joined (its `sha256sum -c -`
  # is no rustup flag).
  inst=" $(sed -e ':a' -e '/\\$/N; s/\\\n//; ta' "$df" | grep 'rustup-init -y') "
  [[ "$inst" == *' --default-toolchain "${RUST_VERSION}" '* ]] || { echo "rustup-init installs another toolchain: $inst"; return 1; }
  [[ "$inst" == *" --profile $(_tc_value profile) "* ]] || { echo "rustup-init's profile is not the toolchain file's: $inst"; return 1; }
  n=0
  for x in $(_tc_list components); do
    [[ "$inst" == *" -c $x "* ]] || { echo "the image lacks component $x"; return 1; }
    n=$((n + 1))
  done
  for x in $(_tc_list targets); do
    [[ "$inst" == *" -t $x "* ]] || { echo "the image lacks target $x"; return 1; }
    n=$((n + 1))
  done
  # Nothing the file does not list.
  assert_eq "$(grep -oE ' -[ct] [A-Za-z0-9_][^ ]*' <<<"$inst" | grep -c .)" "$n" || return 1
}

# THE IMAGE'S AGENT CLIS ARE agents.yaml'S. Daytona builds the Dockerfile's
# text alone, so it carries its own copy of each runtime's pin; held to
# agents.yaml here so the two cannot drift (the image sat at pi 1.4.0 and
# claude 2.1.334 while agents.yaml pinned 1.9.1 and 2.1.345).
test_sandbox_image_agent_cli_pins_are_agents_yamls() {
  local df="$CEL_ROOT/docker/sandbox-base/Dockerfile" rt arg want got
  for rt in pi:PI_VERSION claude:CLAUDE_CODE_VERSION; do
    arg="${rt#*:}"; rt="${rt%%:*}"
    want="$(yq -r ".agents.$rt.version" "$CEL_ROOT/agents.yaml")"
    [ -n "$want" ] && [ "$want" != null ] || { echo "agents.yaml pins no $rt version"; return 1; }
    got="$(sed -n "s/^ARG $arg=//p" "$df")"
    [ "$got" = "$want" ] || { echo "the image's $rt is $got, agents.yaml pins $want"; return 1; }
  done
}

test_sandbox_image_jq_and_gh_pins_are_agents_yamls() {
  local df="$CEL_ROOT/docker/sandbox-base/Dockerfile" t want
  for t in jq gh; do
    want="$(yq -r --arg t "$t" '.base_tools[$t] | "\(.version) \(.assets.x64.sha256)"' "$CEL_ROOT/agents.yaml")"
    assert_eq "$(sed -n "s/^ARG ${t^^}_VERSION=//p" "$df") $(sed -n "s/^ARG ${t^^}_SHA256=//p" "$df")" "$want" || return 1
  done
}

# THE IMAGE HAS WHAT THE SUITE AND CEL'S COMMANDS NEED: a suite run in a sandbox gives CI's results, and a cel command there prints what
# it prints on the box. The least jq is cel's own floor, the least Node the one CI tests on.
test_sandbox_image_has_what_the_suite_and_cel_need() {
  if ! docker info >/dev/null 2>&1; then
    echo "skipped: Docker is not usable here (docker info failed)"; return 0
  fi
  source "$CEL_ROOT/tests/lib/sandbox-image.sh"
  local tag d node out rc; tag="$(sandbox_image_tag)"; d="$(mktemp -d)"
  sandbox_image_build "$d/build.log" || { echo "image build failed:"; tail -20 "$d/build.log"; return 1; }
  node="$(sed -n 's/^ *node-version: *\([0-9]*\)\..*/\1/p' "$CEL_ROOT/.github/workflows/ci.yml" | sort -u)"
  [[ "$node" =~ ^[0-9]+$ ]] || { echo "CI's Node major could not be read: '$node'"; return 1; }
  cp "$CEL_ROOT/tests/fixtures/sandbox-image-needs.sh" "$d/needs.sh"; chmod -R a+rX "$d"
  local -a run=(docker run --rm --network none --security-opt no-new-privileges --cap-drop ALL -v "$d:/w:ro")
  rc=0; out="$("${run[@]}" "$tag" sh /w/needs.sh "$JQ_MIN" "$node" 2>&1)" || rc=$?
  assert_eq "$rc:$out" "0:" || { rm -rf "$d"; return 1; }
  # and with a program taken out, or an older one wanted, it is red and names it
  rc=0; out="$("${run[@]}" --user 0 "$tag" sh -c 'rm -f "$(command -v column)" && sh /w/needs.sh "$1" 99' _ "$JQ_MIN" 2>&1)" || rc=$?
  rm -rf "$d"
  assert_eq "$rc" 1 && assert_contains "$out" "the sandbox image: no column" \
    && assert_contains "$out" "the sandbox image: node $node." && assert_contains "$out" "is older than 99" || { echo "$out"; return 1; }
}

test_sandbox_image_builds_rust_offline_at_the_toolchain_files_version() {
  if ! docker info >/dev/null 2>&1; then
    echo "skipped: Docker is not usable here (docker info failed)"; return 0
  fi
  source "$CEL_ROOT/tests/lib/sandbox-image.sh"
  local tag d out want; tag="$(sandbox_image_tag)"; d="$(mktemp -d)"
  want="$(_tc_value channel)"
  sandbox_image_build "$d/build.log" || { echo "image build failed:"; tail -20 "$d/build.log"; rm -rf "$d"; return 1; }
  # A crate with no dependencies, beside a copy of the toolchain file: with no
  # network, rustup can fetch nothing, so a build passes only when the image
  # has every piece the file asks for.
  mkdir -p "$d/hi/src"
  cp "$CEL_ROOT/rust/rust-toolchain.toml" "$d/hi/"
  printf '[package]\nname = "hi"\nversion = "0.1.0"\nedition = "2021"\n' >"$d/hi/Cargo.toml"
  printf 'fn main() {\n    println!("hello from musl");\n}\n' >"$d/hi/src/main.rs"
  chmod -R a+rX "$d"
  out="$(docker run --rm --network none --security-opt no-new-privileges --cap-drop ALL -v "$d/hi:/w:ro" "$tag" sh -c '
    cp -r /w /tmp/hi && cd /tmp/hi || exit 1
    rustc --version
    cargo clippy --version >/dev/null && echo "clippy ok"
    cargo fmt --version >/dev/null && echo "rustfmt ok"
    cargo build -q --offline --target x86_64-unknown-linux-musl && ./target/x86_64-unknown-linux-musl/debug/hi' 2>&1)" \
    || { echo "failed in the image: $out"; rm -rf "$d"; return 1; }
  rm -rf "$d"
  assert_contains "$out" "rustc $want (" || return 1
  assert_contains "$out" "clippy ok" || return 1
  assert_contains "$out" "rustfmt ok" || return 1
  assert_contains "$out" "hello from musl" || return 1
}

# A LANE'S SHELL FINDS CARGO WITH NO EXPORT (b161). Daytona starts the agent with the environment
# the launch names (rust/crates/cel-sandbox/src/relay.rs sandbox_env), not the image's ENV, so the
# launch must carry what the Dockerfile's ENV does: its PATH directories and the Rust homes.
test_sandbox_launch_env_carries_the_images_path_and_rust_homes() {
  local df="$CEL_ROOT/docker/sandbox-base/Dockerfile" rs="$CEL_ROOT/rust/crates/cel-sandbox/src/relay.rs"
  local imgpath launchpath d
  imgpath="$(sed -n 's/^ *PATH=\(.*\)$/\1/p' "$df" | head -1)"
  launchpath="$(grep -A1 '^ *"PATH",' "$rs" | sed -n 's/^ *"\(\/cel\/bin:[^"]*\)",$/\1/p' | head -1)"
  [ -n "$imgpath" ] && [ -n "$launchpath" ] || { echo "could not read the PATH of the Dockerfile ($imgpath) or of relay.rs ($launchpath)"; return 1; }
  IFS=: read -ra dirs <<<"$imgpath"
  for d in "${dirs[@]}"; do
    case ":$launchpath:" in *":$d:"*) ;; *) echo "the launch PATH lacks $d, which the image has"; return 1 ;; esac
  done
  case ":$launchpath:" in *":/usr/local/cargo/bin:"*) ;; *) echo "no cargo on the launch PATH"; return 1 ;; esac
  grep -q '"RUSTUP_HOME", "/usr/local/rustup"' "$rs" || { echo "the launch does not set RUSTUP_HOME"; return 1; }
  grep -q '"CARGO_HOME", "/usr/local/cargo"' "$rs" || { echo "the launch does not set CARGO_HOME"; return 1; }
  grep -q '"LANG", "C.UTF-8"' "$rs" && grep -q 'LANG=C.UTF-8' "$df" || { echo "the launch and the image do not set the same locale"; return 1; }
  grep -q 'RUSTUP_HOME=/usr/local/rustup' "$df" && grep -q 'CARGO_HOME=/usr/local/cargo' "$df" || { echo "the image's Rust homes moved"; return 1; }
}
