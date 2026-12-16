# shellcheck shell=bash
# THE LOCAL-DOCKER IMAGE (lib/install.sh sandbox_image_ensure, docs/sandboxes.md):
# `cel setup` and `cel update`'s reconcile pass build cel-sandbox-base:local
# when it is missing or was built from a different Dockerfile, label it with
# the Dockerfile's sha256 and cel.keep=true, keep the previous image until the
# new one builds, and skip with one note when Docker is not usable. A stub
# docker (CEL_SANDBOX_DOCKER) stands in for the engine: it keeps one image in
# a state file and logs every call. The box's own docker is never called.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/assert.sh"

_si_fixture() { # -> T, with T/root/docker/sandbox-base/Dockerfile and T/bin/docker
  T="$(mktemp -d)"
  mkdir -p "$T/root/docker/sandbox-base" "$T/bin"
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
    esac ;;
  build)
    [ ! -e "$SI_DIR/FAILBUILD" ] || { echo "step 3/9 failed" >&2; exit 1; }
    sha=""; for a in "$@"; do case "$a" in cel.sandbox-base.sha256=*) sha="${a#*=}" ;; esac; done
    printf 'sha=%s\nid=sha256:%s\n' "$sha" "$RANDOM$RANDOM" >"$st" ;;
  rmi) ;;
esac
EOS
  chmod +x "$T/bin/docker"
}

_si_run() { # <fn> -> output; rc in SI_RC. The free-space floor is SI_FLOOR (GB), 0 (off) unless a test sets it; the image's size SI_BUILD (GB, 3).
  SI_RC=0
  SI_OUT="$(SI_DIR="$T" CEL_SANDBOX_DOCKER="$T/bin/docker" CEL_BOX_IMAGE_MIN_FREE_GB="${SI_FLOOR:-0}" CEL_BOX_IMAGE_BUILD_GB="${SI_BUILD:-3}" \
    CEL_BUILD_SLOT_DIR="$T/slot" bash -c '
      set -euo pipefail
      source "$1/lib/install.sh"
      CEL_ROOT="$2"
      '"$1" _ "$CEL_ROOT" "$T/root" 2>&1)" || SI_RC=$?
}

_si_builds() { grep -c '^build ' "$T/docker.log" || true; }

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
# update with room builds it - that run with the check ON (a 1 GB floor and a
# 0 GB image, which any box and runner has), so the comparison itself is
# exercised. No box has a petabyte free, so that floor is always above it.
test_sandbox_image_not_built_below_the_free_space_floor_and_built_by_a_later_update() {
  _si_fixture
  SI_FLOOR=1000000 _si_run sandbox_image_ensure
  assert_eq "$SI_RC" 0 || { printf '%s\n' "$SI_OUT"; return 1; }
  assert_contains "$SI_OUT" "cel-sandbox-base:local not built - " || return 1
  assert_contains "$SI_OUT" "would leave less than the 1000000 GB floor (CEL_BOX_IMAGE_MIN_FREE_GB); a later cel update builds it" || return 1
  assert_eq "$(_si_builds)" 0 || return 1
  SI_FLOOR=1 SI_BUILD=0 _si_run sandbox_image_ensure
  assert_eq "$SI_RC" 0 || { printf '%s\n' "$SI_OUT"; return 1; }
  assert_eq "$(_si_builds)" 1 || return 1
  rm -rf "$T"
}

# The floor holds AFTER the build: free space that clears the floor but not the
# floor plus the image is not room.
test_sandbox_image_the_floor_counts_the_images_own_size() {
  _si_fixture
  SI_FLOOR=1 SI_BUILD=1000000 _si_run sandbox_image_ensure
  assert_eq "$SI_RC" 0 || return 1
  assert_contains "$SI_OUT" "building it (about 1000000 GB) would leave less than the 1 GB floor" || { printf '%s\n' "$SI_OUT"; return 1; }
  assert_eq "$(_si_builds)" 0 || return 1
  rm -rf "$T"
}

# Whole GB in base 10: a leading zero is not octal (08 would be an arithmetic
# error, 010 eight).
test_sandbox_image_a_floor_with_a_leading_zero_is_read_in_base_10() {
  _si_fixture
  SI_FLOOR=0999999 _si_run sandbox_image_room
  assert_eq "$SI_RC" 1 || return 1
  assert_contains "$SI_OUT" "less than the 999999 GB floor" || { printf '%s\n' "$SI_OUT"; return 1; }
  SI_FLOOR=08 _si_run sandbox_image_room
  if [[ "$SI_OUT" == *"value too great"* ]]; then echo "$SI_OUT"; return 1; fi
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
  out="$(SI_DIR="$T" CEL_SANDBOX_DOCKER="$T/bin/docker" XDG_DATA_HOME="$T/data" CEL_BOX_IMAGE_MIN_FREE_GB=0 bash -c '
    set -euo pipefail
    source "$1/lib/doctor.sh"; CEL_ROOT="$2"
    mkdir -p "$CEL_ROOT/systemd"; : >"$CEL_ROOT/systemd/cel-sandbox-proxy.service"
    systemctl() { echo inactive; }
    _doctor_sandbox_lines' _ "$CEL_ROOT" "$T/root" 2>&1)"
  assert_contains "$out" "cel-sandbox-base:local missing - run: cel update (builds cel-sandbox-base:local)" || return 1
  _si_run sandbox_image_ensure
  out="$(SI_DIR="$T" CEL_SANDBOX_DOCKER="$T/bin/docker" XDG_DATA_HOME="$T/data" CEL_BOX_IMAGE_MIN_FREE_GB=0 bash -c '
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
  out="$(SI_DIR="$T" CEL_SANDBOX_DOCKER="$T/bin/docker" XDG_DATA_HOME="$T/data" CEL_BOX_IMAGE_MIN_FREE_GB=1000000 bash -c '
    set -euo pipefail
    source "$1/lib/doctor.sh"; CEL_ROOT="$2"
    systemctl() { echo inactive; }
    _doctor_sandbox_lines' _ "$CEL_ROOT" "$T/root" 2>&1)"
  assert_contains "$out" "cel-sandbox-base:local missing - not built: " || { printf '%s\n' "$out"; return 1; }
  assert_contains "$out" "would leave less than the 1000000 GB floor (CEL_BOX_IMAGE_MIN_FREE_GB); free space, then run: cel update" || return 1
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
    echo "home $HOME path $PATH"' 2>&1)" || { echo "failed in the image: $out"; rm -rf "$d"; return 1; }
  rm -rf "$d"
  case "$out" in *missing*) echo "the image lacks a tool: $out"; return 1 ;; esac
  assert_contains "$out" "venv ok" || return 1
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
