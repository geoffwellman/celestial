# shellcheck shell=bash
# A PRODUCT'S AGENT IMAGE (lib/image.sh, docs/agent-images.md), from outside:
# `cel image build` and `cel image rollback` run through bin/cel as a user
# runs them, on a fixture workspace whose one product has a clone with
# lockfiles on origin/main. A stub docker (CEL_SANDBOX_DOCKER) keeps each
# image tag as a JSON file, logs every call, keeps the context of the last
# dependencies build, and can hold a build (or release one held build), fail
# one, report what a run of an image found, or fail or hang one named check
# of the smoke test; it answers the steward's Docker sweep too
# (CEL_BOX_DOCKER), lists each tag for `image ls --format`, and says which
# containers use an image (`ps --filter ancestor=`) from $IM_DIR/in-use. The
# box's own docker is never called.
# A stub df stands in for the free space (IM_FREE, or the first of free-seq's lines each call takes), so no floor depends on the box's disk.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/assert.sh"

_im_fixture() { # -> T: T/ws (workspace, product "fixture"), T/src (its origin), T/bin/docker
  T="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '$T'" EXIT
  mkdir -p "$T/bin" "$T/images" "$T/ws/.cel/images" "$T/src/crates/a/src" "$T/slot"
  : >"$T/docker.log"
  cat >"$T/bin/docker" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$IM_DIR/docker.log"
st() { printf '%s/images/%s.json' "$IM_DIR" "${1//[\/:]/_}"; }
by() { # <tag or id> -> its file
  [ -f "$(st "$1")" ] && { st "$1"; return; }
  local f; for f in "$IM_DIR"/images/*.json; do [ "$(jq -r .Id "$f")" = "$1" ] && { printf '%s' "$f"; return; }; done
  return 1
}
case "$1" in
  info) ;;
  system) # each image id the stub holds counts 1.5GB reclaimable (none is used by a container)
    n="$(for f in "$IM_DIR"/images/*.json; do jq -r .Id "$f"; done | sort -u | grep -c .)"
    printf '%s\n' "{\"Type\":\"Images\",\"Size\":\"9GB\",\"Reclaimable\":\"$((n * 1500000000))B\"}" '{"Type":"Build Cache","Size":"0B","Reclaimable":"0B"}' ;;
  container) ;;                      # no containers, running or stopped
  ps) # the containers using an image: one per id listed in $IM_DIR/in-use, by its ancestor filter
    [ -f "$IM_DIR/in-use" ] || exit 0
    while IFS= read -r x; do [ "ancestor=$x" = "${!#}" ] && printf 'c-%s\n' "${x:7:12}"; done <"$IM_DIR/in-use"
    exit 0 ;;
  builder) printf 'Total reclaimed space: 0B\n' ;;
  tag) f="$(by "$2")" || exit 1; jq -c --arg t "$3" '.Tag = $t' "$f" >"$(st "$3")" ;;
  image)
    case "$2" in
      ls) case "$*" in
            *Repository*) for f in "$IM_DIR"/images/*.json; do jq -r '"\(.Tag) \(.Id)"' "$f"; done ;;
            *) jq -sc 'map(.Id) | unique | .[] | {ID: .}' "$IM_DIR"/images/*.json ;;
          esac ;;
      rm) for f in "$IM_DIR"/images/*.json; do [ "$(jq -r .Id "$f")" != "$3" ] || rm -f "$f"; done ;;
      inspect)
        f="$(by "${!#}")" || { echo "Error: No such image: ${!#}" >&2; exit 1; }
        if [ "$3" != --format ]; then
          jq -sc --arg id "${!#}" '[map(select(.Id == $id)) | .[0] + {RepoTags: (map(.Tag // empty))}]' "$IM_DIR"/images/*.json
          exit 0
        fi
        case "${!#}" in cel/*) [ ! -e "$IM_DIR/badinspect" ] || { echo "garbage"; exit 0; } ;; esac
        cat "$f" ;;
    esac ;;
  build)
    tag="" labels='{}' df="" ctx="${!#}"
    shift
    while [ $# -gt 1 ]; do
      case "$1" in
        -t) tag="$2"; shift ;;
        -f) df="$2"; shift ;;
        --label) labels="$(jq -c --arg k "${2%%=*}" --arg v "${2#*=}" '. + {($k): $v}' <<<"$labels")"; shift ;;
        --build-arg) shift ;;
      esac
      shift
    done
    [ -z "$df" ] || { cp "$df" "$IM_DIR/last-Dockerfile"; (cd "$ctx" && find inputs -type f | sort) >"$IM_DIR/last-inputs"; }
    touch "$IM_DIR/building"
    # Held while "hold" is there, unless this tag has its own release file.
    while [ -e "$IM_DIR/hold" ] && [ ! -e "$IM_DIR/release-${tag//[\/:]/_}" ]; do sleep 0.1; done
    [ ! -e "$IM_DIR/failbuild" ] || { echo "step 4/9 failed" >&2; exit 1; }
    env='[]'; [ -f "$IM_DIR/env" ] && env="$(cat "$IM_DIR/env")"
    jq -nc --arg id "sha256:$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')" --arg t "$tag" --argjson l "$labels" --argjson e "$env" \
      '{Id: $id, Tag: $t, Size: 1500000000, Created: "2026-12-01T00:00:00Z", Config: {Labels: $l, Env: $e}}' >"$(st "$tag")" ;;
  run)
    check=""
    for a in "$@"; do case "$a" in cel.image.smoke=*) check="${a#cel.image.smoke=}" ;; esac; done
    if [ -z "$check" ]; then [ ! -f "$IM_DIR/found" ] || cat "$IM_DIR/found"; exit 0; fi
    if [ -f "$IM_DIR/smoke-fail" ] && [ "$(head -n 1 "$IM_DIR/smoke-fail")" = "$check" ]; then
      tail -n +2 "$IM_DIR/smoke-fail" >&2; exit 1
    fi
    # A check named in smoke-hang hangs, ignoring TERM as a container's
    # `sh -c` does, so timeout has to KILL it (for 15s at most, so a run with
    # no timeout ends too, and passes).
    if [ -f "$IM_DIR/smoke-hang" ] && [ "$(head -n 1 "$IM_DIR/smoke-hang")" = "$check" ]; then
      trap '' TERM
      for _ in $(seq 150); do sleep 0.1; done
    fi
    printf '%s: fine\n' "$check" ;;
  rmi) rm -f "$(st "${!#}")" ;;
esac
EOS
  chmod +x "$T/bin/docker"
  mkdir -p "$T/dfbin"
  cat >"$T/dfbin/df" <<'EOS'
#!/bin/sh
# The free space the suite reports: the first line of $IM_DIR/free-seq while
# there is one (each call takes its first), else IM_FREE. The box's disk is
# never read.
case "$*" in
  "-P -B1 "*)
    v="$IM_FREE"
    if [ -s "$IM_DIR/free-seq" ]; then
      v="$(head -n 1 "$IM_DIR/free-seq")"
      tail -n +2 "$IM_DIR/free-seq" >"$IM_DIR/free-seq.new" && mv -f "$IM_DIR/free-seq.new" "$IM_DIR/free-seq"
    fi
    printf 'Filesystem 1B-blocks Used Available Capacity Mounted on\nfake 1 1 %s 1%% /\n' "$v" ;;
  *) exec /usr/bin/df "$@" ;;
esac
EOS
  chmod +x "$T/dfbin/df"
  printf '{"Id":"sha256:%064d","Tag":"cel-sandbox-base:local","Size":1,"Config":{"Labels":{"cel.keep":"true"},"Env":[]}}\n' 1 >"$T/images/cel-sandbox-base_local.json"

  printf 'name: imgdemo\nrepos:\n  - name: fixture\n' >"$T/ws/workspace.yaml"
  printf '[workspace]\nmembers = ["crates/a"]\n' >"$T/src/Cargo.toml"
  printf '[package]\nname = "a"\nversion = "0.1.0"\n' >"$T/src/crates/a/Cargo.toml"
  printf 'version = 4\n' >"$T/src/Cargo.lock"
  printf 'fn main() { println!("source"); }\n' >"$T/src/crates/a/src/main.rs"
  git -C "$T/src" init -q -b main
  git -C "$T/src" add -A
  git -C "$T/src" -c user.name=t -c user.email=t@example.invalid commit -qm init
  git clone -q "$T/src" "$T/ws/repos/fixture"
  cat >"$T/ws/.cel/images/fixture.yaml" <<'EOF'
inputs:
  - Cargo.lock
  - Cargo.toml
  - crates/*/Cargo.toml
warm:
  - cargo: .
EOF
}

# The free space is IM_FREE bytes (see the df stub in _im_fixture) and the floor IM_FLOOR GiB, 0 (off) unless a test sets it.
_im_env() { env IM_DIR="$T" PATH="$T/dfbin:$PATH" IM_FREE="${IM_FREE:-1000000000000}" CEL_BOX_FREE_FLOOR_GB="${IM_FLOOR:-0}" \
  CEL_SANDBOX_DOCKER="$T/bin/docker" CEL_BUILD_SLOT_DIR="$T/slot" \
  CEL_BUILD_SLOTS=1 CEL_BUILD_SLOT_POLL=0.1 CEL_CONFIG_FILE="$T/none.yaml" "$@"; }
_im() { # <args...> -> IM_OUT (stdout and stderr), IM_RC
  IM_RC=0
  IM_OUT="$(cd "$T/ws" && _im_env "$CEL_ROOT/bin/cel" image build "$@" 2>&1)" || IM_RC=$?
}
_im_builds() { grep -c '^build ' "$T/docker.log" || true; }
_im_recipe8() { (source "$CEL_ROOT/lib/image.sh"; _image_recipe_sha "$T/ws/.cel/images/fixture.yaml") | cut -c1-8; }
_im_rollback() { # <args...> -> IM_OUT, IM_RC
  IM_RC=0
  IM_OUT="$(cd "$T/ws" && _im_env "$CEL_ROOT/bin/cel" image rollback "$@" 2>&1)" || IM_RC=$?
}
_im_rec() { cat "$XDG_DATA_HOME/cel/images/fixture/${1:-code}.json" 2>/dev/null; } # [variant] -> the record
_im_keep() { cat "$XDG_CONFIG_HOME/cel/docker-keep-patterns.d/cel-images.patterns" 2>/dev/null; }
_im_id() { jq -r .Id "$T/images/${1//[\/:]/_}.json"; } # <tag> -> the stub's image id
_im_file() { printf '%s/images/%s.json' "$T" "${1//[\/:]/_}"; } # <tag> -> the stub's file for it
_im_tags() { local f; for f in "$T"/images/*.json; do jq -r .Tag "$f"; done; return 0; } # -> every tag the stub holds
_im_tags_of() { local f; for f in "$T"/images/*.json; do [ "$(jq -r .Id "$f")" = "$1" ] && jq -r .Tag "$f"; done; return 0; } # <image id> -> its tags
_im_human() { (source "$CEL_ROOT/lib/image.sh"; _image_human_size "$1"); } # <bytes> -> the size cel says
_im_leftover() { jq -c --arg t "$1" '.Tag = $t' <<<"$2" >"$(_im_file "$1")"; } # <tag> <image JSON> -> that image under <tag> too
_im_sweep() { # -> IM_OUT, IM_RC: every record swept, as `cel update` does it
  IM_RC=0
  IM_OUT="$(_im_env /bin/bash -c '. "$CEL_ROOT/lib/image.sh" && image_sweep_all' 2>&1)" || IM_RC=$?
}
# A new commit on origin/main changing the lockfile, fetched: a new
# dependencies tag, so the next build makes a new image.
_im_bump() { # <text>
  printf 'version = 4\n# %s\n' "$1" >"$T/src/Cargo.lock"
  git -C "$T/src" -c user.name=t -c user.email=t@example.invalid commit -qam "lock: $1"
  git -C "$T/ws/repos/fixture" fetch -q origin
}
# Builds and promotes one image per word, each from its own lockfile.
_im_promoted() { # <word>...
  local w
  for w in "$@"; do
    _im_bump "$w"
    _im fixture
    assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
    assert_contains "$IM_OUT" "it is current now" || { printf '%s\n' "$IM_OUT"; return 1; }
  done
}

test_image_build_makes_the_tools_and_dependencies_layers_with_the_planned_tags() {
  _im_fixture
  _im fixture --variant code
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  local tools deps
  tools="$(grep -o 'cel/tools-code:[0-9a-f]*' <<<"$IM_OUT" | head -1)"
  deps="$(grep -o "cel/fixture-code:[0-9a-f]*-[0-9a-f]*" <<<"$IM_OUT" | head -1)"
  [[ "$tools" =~ ^cel/tools-code:[0-9a-f]{12}$ ]] || { echo "tools tag: $tools"; return 1; }
  [[ "$deps" =~ ^cel/fixture-code:$(_im_recipe8)-[0-9a-f]{8}$ ]] || { echo "dependencies tag: $deps"; return 1; }
  assert_eq "$(_im_builds)" 2 || return 1
  local tb db
  tb="$(grep '^build ' "$T/docker.log" | sed -n 1p)"; db="$(grep '^build ' "$T/docker.log" | sed -n 2p)"
  assert_contains "$tb" "-t $tools" || return 1
  assert_contains "$tb" "--build-arg VARIANT=code" || return 1
  assert_contains "$tb" "$CEL_ROOT/docker/image-tools" || return 1
  assert_contains "$db" "-t $deps" || return 1
  assert_contains "$db" "--label cel.image.tools=$tools" || return 1
  assert_contains "$db" "--label cel.image.product=fixture" || return 1
  # Built on the tools layer, warming cargo from the lockfiles alone: the
  # manifests and the lock go in, the source does not.
  assert_contains "$(cat "$T/last-Dockerfile")" "FROM $tools" || return 1
  assert_contains "$(cat "$T/last-Dockerfile")" "warm.sh /tmp/cel-inputs cargo:." || return 1
  assert_eq "$(cat "$T/last-inputs")" "$(printf 'inputs/Cargo.lock\ninputs/Cargo.toml\ninputs/crates/a/Cargo.toml')" || return 1
  # The platform variant is a tools layer of its own.
  _im fixture --variant platform
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "cel/fixture-platform:$(_im_recipe8)-" || return 1
  assert_contains "$(grep '^build ' "$T/docker.log" | sed -n 3p)" "--build-arg VARIANT=platform" || return 1
  assert_contains "$(grep '^build ' "$T/docker.log" | sed -n 3p)" "-t cel/tools-platform:" || return 1
}

test_image_rebuild_with_nothing_changed_is_skipped_and_says_why() {
  _im_fixture
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(_im_builds)" 2 || return 1
  assert_contains "$IM_OUT" "tools layer cel/tools-code:" || return 1
  assert_contains "$IM_OUT" ": current - base image, pins and docker/image-tools unchanged: skipped" || return 1
  assert_contains "$IM_OUT" "dependencies layer cel/fixture-code:" || return 1
  assert_contains "$IM_OUT" ": current - recipe, lockfiles (fixture main) and tools layer unchanged: skipped" || return 1
  # Nothing to build, so nothing waits for the build slot.
  case "$IM_OUT" in *"build slot"*) echo "a skipped build took the slot: $IM_OUT"; return 1 ;; esac
}

test_image_lockfile_change_rebuilds_only_the_dependencies_layer() {
  _im_fixture
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  local before; before="$(grep -o "cel/fixture-code:[0-9a-f-]*" <<<"$IM_OUT" | head -1)"
  printf 'version = 4\n# a new dependency\n' >"$T/src/Cargo.lock"
  git -C "$T/src" -c user.name=t -c user.email=t@example.invalid commit -qam "bump lock"
  git -C "$T/ws/repos/fixture" fetch -q origin
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(_im_builds)" 3 || return 1
  assert_contains "$IM_OUT" "tools layer cel/tools-code:" || return 1
  assert_contains "$IM_OUT" "unchanged: skipped" || return 1
  local after; after="$(grep -o "cel/fixture-code:[0-9a-f-]*" <<<"$IM_OUT" | head -1)"
  [ "$after" != "$before" ] || { echo "same tag after a lockfile change: $after"; return 1; }
  assert_contains "$IM_OUT" "dependencies layer $after: building - no image yet for recipe $(_im_recipe8) and lockfiles" || return 1
  assert_contains "$(grep '^build ' "$T/docker.log" | sed -n 3p)" "-t $after" || return 1
}

test_image_new_tools_layer_rebuilds_the_dependencies_layer_under_its_tag() {
  _im_fixture
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  # cel update rebuilt the sandbox base: a new base id is a new tools layer.
  printf '{"Id":"sha256:%064d","Size":1,"Config":{"Labels":{},"Env":[]}}\n' 2 >"$T/images/cel-sandbox-base_local.json"
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(_im_builds)" 4 || return 1
  assert_contains "$IM_OUT" "tools layer cel/tools-code:" || return 1
  assert_contains "$IM_OUT" ": building - no tools layer yet for this base image (cel-sandbox-base:local 000000000000)" || return 1
  assert_contains "$IM_OUT" ": building - the tools layer changed (it was built on cel/tools-code:" || return 1
}

# Each recipe asks for one thing no image may hold; each is refused before
# anything builds, naming the field and why.
test_image_recipe_asking_for_secrets_logins_or_agy_is_refused() {
  _im_fixture
  local r="$T/ws/.cel/images/fixture.yaml" base
  base="$(cat "$r")"
  _refused() { # <extra yaml> <needle>
    printf '%s\n%s\n' "$base" "$1" >"$r"
    _im fixture
    assert_eq "$IM_RC" 1 || { printf '%s\n' "$IM_OUT"; return 1; }
    assert_contains "$IM_OUT" "is refused - nothing was built" || return 1
    assert_contains "$IM_OUT" "$2" || return 1
    assert_eq "$(_im_builds)" 0
  }
  _refused 'env:
  GH_TOKEN: abc' "env: keys stay on the host - a recipe has no environment, build arguments or secrets" || return 1
  _refused 'secrets: [npm_token]' "secrets: keys stay on the host" || return 1
  _refused 'login: claude' "login: no agent login goes in an image" || return 1
  _refused 'Packages: [curl]' "Packages: not a recipe field" || return 1
  _refused 'Repo: fixture' "Repo: not a recipe field" || return 1
  _refused 'packages: [agy]' "agy: agy never goes in an image (owner rule)" || return 1
  printf '%s\n' "$base" | sed 's/^  - Cargo.lock$/&\n  - .claude\/.credentials.json/' >"$r"
  _im fixture
  assert_eq "$IM_RC" 1 || return 1
  assert_contains "$IM_OUT" "inputs: .claude/.credentials.json is an agent's login home (.claude)" || return 1
  printf '%s\n' "$base" | sed 's/^  - Cargo.lock$/&\n  - config\/.env/' >"$r"
  _im fixture
  assert_eq "$IM_RC" 1 || return 1
  assert_contains "$IM_OUT" "inputs: config/.env is an env file" || return 1
  local tok="gh""p_abcdefghijklmnopqrstuvwxyz0123456789"   # split, so no credential sits in the tree
  printf '%s\n' "$base" | sed "s/^  - cargo: \.\$/  - npm: $tok/" >"$r"
  _im fixture
  assert_eq "$IM_RC" 1 || return 1
  assert_contains "$IM_OUT" "it is a credential (by the shape of its value) - keys stay on the host" || return 1
  assert_eq "$(_im_builds)" 0
}

# The image is inspected after it is built: a key in its environment, or a
# run of it finding agy or a login, removes it and fails the build.
test_image_built_image_holding_agy_a_login_or_a_key_is_removed() {
  _im_fixture
  printf 'agy on the PATH: /usr/local/bin/agy\na key or login: /home/agent/.claude/.credentials.json\n' >"$T/found"
  _im fixture
  assert_eq "$IM_RC" 1 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "is refused and removed - no key, login or agy goes in an image" || return 1
  assert_contains "$IM_OUT" "agy on the PATH: /usr/local/bin/agy" || return 1
  assert_contains "$IM_OUT" "/home/agent/.claude/.credentials.json" || return 1
  assert_contains "$(grep '^run ' "$T/docker.log")" "--network none --user 0 --entrypoint /bin/sh cel/tools-code:" || return 1
  assert_contains "$(grep '^rmi ' "$T/docker.log")" "cel/tools-code:" || return 1
  [ -z "$(ls "$T/images" | grep tools-code)" ] || { echo "the refused image was kept"; return 1; }
  rm -f "$T/found"
  printf '["PATH=/usr/bin","NPM_TOKEN=x"]' >"$T/env"
  _im fixture
  assert_eq "$IM_RC" 1 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "its environment holds a secret (a token, key or password variable) (NPM_TOKEN)" || return 1
  # The probe looks for agy and the agent CLIs' logins.
  local p; p="$(source "$CEL_ROOT/lib/image.sh"; printf '%s' "$_IMAGE_PROBE")"
  for n in "agy antigravity" .claude/.credentials.json .pi/agent/auth.json .omp/agent/auth.json .config/gh .git-credentials; do
    assert_contains "$p" "$n" || return 1
  done
}

# No layer installs agy: the only mentions in the tools layer's files are
# comments saying it never goes in.
test_image_tools_layer_installs_no_agy_and_pins_bun_as_agents_yaml_does() {
  local hits
  hits="$(grep -rniE '(^|[^a-z])(agy|antigravity)([^a-z]|$)' "$CEL_ROOT/docker/image-tools" | grep -vE ':[0-9]+:[[:space:]]*#' || true)"
  assert_eq "$hits" "" || return 1
  local want have
  want="$(yq -r '.base_tools.bun.version' "$CEL_ROOT/agents.yaml")"
  have="$(sed -n 's/^ARG BUN_VERSION=//p' "$CEL_ROOT/docker/image-tools/Dockerfile")"
  assert_eq "$have" "$want"
}

# The build takes the box's one build slot, labelled with what it builds: it
# waits (saying so, recorded under that name) while another build holds the
# slot, and anything that waits on it while it builds sees it named.
test_image_build_takes_the_build_slot_and_names_it() {
  _im_fixture
  touch "$T/other"
  ( _im_env CEL_BUILD_SLOT_LABEL="other build" "$CEL_ROOT/bin/cel" box build-slot -- \
      bash -c 'touch "$1/holding"; while [ -e "$1/other" ]; do sleep 0.1; done' _ "$T" ) &
  local i
  for ((i = 0; i < 100; i++)); do [ -e "$T/holding" ] && break; sleep 0.1; done
  ( cd "$T/ws" && _im_env "$CEL_ROOT/bin/cel" image build fixture >"$T/out" 2>&1 ) &
  local bp=$!
  for ((i = 0; i < 100; i++)); do grep -q "waiting for a build slot" "$T/out" 2>/dev/null && break; sleep 0.1; done
  assert_contains "$(cat "$T/out")" "waiting for a build slot (1 in use box-wide, held by pid" || { kill $bp; return 1; }
  assert_contains "$(cat "$T/out")" ": other build)" || { kill $bp; return 1; }
  # the waiter says so before it writes its wait record: wait for the record
  for ((i = 0; i < 100; i++)); do compgen -G "$T/slot/wait-*" >/dev/null && break; sleep 0.1; done
  assert_eq "$(cut -f5 "$T"/slot/wait-* 2>/dev/null)" "image fixture code" || { kill $bp; return 1; }
  assert_eq "$(_im_builds)" 0 || { kill $bp; return 1; }
  # The other build ends: this one takes the slot, and while it builds a
  # second waiter is told who holds it.
  touch "$T/hold"
  rm -f "$T/other"
  for ((i = 0; i < 100; i++)); do [ -e "$T/building" ] && break; sleep 0.1; done
  local err
  ( _im_env "$CEL_ROOT/bin/cel" box build-slot -- true 2>"$T/err2" ) &
  local wp=$!
  for ((i = 0; i < 100; i++)); do grep -q "waiting" "$T/err2" 2>/dev/null && break; sleep 0.1; done
  err="$(cat "$T/err2")"
  rm -f "$T/hold"
  wait "$bp" || { cat "$T/out"; return 1; }
  wait "$wp"
  assert_contains "$err" ": image fixture code)" || return 1
  assert_eq "$(_im_builds)" 2
}

# A BUILD THAT WOULD LEAVE THE DISK BELOW THE FLOOR IS NOT STARTED: one line says
# so, the current image stays in use, nothing is built, and the build exits 75
# (not built now; a later run builds it). The skip is decided before the build
# slot is taken.
test_image_build_below_the_floor_is_skipped_in_one_line_and_the_current_image_stays() {
  _im_fixture
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  local cur; cur="$(_im_rec | jq -r .current.tag)"
  [ -n "$cur" ] && [ "$cur" != null ] || { echo "no current image after the first build"; return 1; }
  _im_bump serde
  IM_FLOOR=1000000 _im fixture
  assert_eq "$IM_RC" 75 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(grep -c 'not built' <<<"$IM_OUT")" 1 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "cel image: fixture code not built - " || return 1
  assert_contains "$IM_OUT" "would leave less than the 1000000 GiB floor (CEL_BOX_FREE_FLOOR_GB); current stays cel/fixture-code:" || return 1
  assert_contains "$IM_OUT" ", a later run builds it" || return 1
  case "$IM_OUT" in *"build slot"*) echo "the skipped build took the slot: $IM_OUT"; return 1 ;; esac
  assert_eq "$(_im_builds)" 2 || return 1
  assert_eq "$(_im_rec | jq -r .current.tag)" "$cur" || return 1
  assert_eq "$(_im_rec | jq -c '.candidates // []')" "[]" || return 1
  # with room, the next run builds it, and the image it replaces becomes previous
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "it is current now" || return 1
  assert_eq "$(_im_rec | jq -r .previous.tag)" "$cur" || return 1
}

# With no current image there is nothing to keep: the skip says none is current.
test_image_build_below_the_floor_with_no_current_image_says_so_and_builds_nothing() {
  _im_fixture
  IM_FLOOR=1000000 _im fixture
  assert_eq "$IM_RC" 75 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "cel image: fixture code not built - " || return 1
  assert_contains "$IM_OUT" "; no image is current yet, a later run builds it" || return 1
  assert_eq "$(_im_builds)" 0 || return 1
}

# A BASE THE FLOOR HELD BACK is a skip for room too: the product build cannot
# start without it, and "cel update builds it" would be false (it will not,
# until there is room). The room line and 75; with room, the old message.
test_image_build_whose_base_the_floor_held_back_says_the_room_line_and_exits_75() {
  _im_fixture
  rm -f "$T/images/cel-sandbox-base_local.json"
  IM_FLOOR=1000000 _im fixture
  assert_eq "$IM_RC" 75 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "cel image: fixture code not built - the sandbox base image cel-sandbox-base:local is not built either: " || return 1
  assert_contains "$IM_OUT" "would leave less than the 1000000 GiB floor" || return 1
  assert_contains "$IM_OUT" "; no image is current yet; once there is room, cel update builds the base and a later run builds this" || return 1
  if [[ "$IM_OUT" == *"cel update builds it"* ]]; then echo "sent to cel update: $IM_OUT"; return 1; fi
  assert_eq "$(_im_builds)" 0 || return 1
}

test_image_build_whose_base_is_missing_with_room_still_says_cel_update_builds_it() {
  _im_fixture
  rm -f "$T/images/cel-sandbox-base_local.json"
  IM_FLOOR=20 _im fixture
  assert_eq "$IM_RC" 1 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "the sandbox base image cel-sandbox-base:local is missing - cel update builds it" || return 1
}

# THE FLOOR IS WHOLE GiB AND HOLDS EXACTLY AT ITS EDGE. The build's size is the
# current image it replaces (1.5 GB, as the stub gives it): a build that leaves
# exactly 20 GiB goes ahead, and one byte less is skipped.
test_image_build_floor_is_whole_gib_and_holds_exactly_at_its_edge() {
  _im_fixture
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  _im_bump edge
  IM_FLOOR=20 IM_FREE=$((20 * 1073741824 + 1500000000 - 1)) _im fixture
  assert_eq "$IM_RC" 75 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "would leave less than the 20 GiB floor (CEL_BOX_FREE_FLOOR_GB)" || { printf '%s\n' "$IM_OUT"; return 1; }
  IM_FLOOR=20 IM_FREE=$((20 * 1073741824 + 1500000000)) _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "it is current now" || return 1
}

# BOTH LAYERS PRESENT, THE BUILD ONLY PROMOTES A CANDIDATE: that adds almost no
# disk, so no room is needed for it. A built candidate whose smoke test now passes
# is promoted even below the floor, and no layer is built again.
test_image_build_that_only_promotes_a_built_candidate_goes_ahead_below_the_floor() {
  _im_fixture
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  local cur; cur="$(_im_rec | jq -r .current.tag)"
  _im_bump candidate
  printf 'install\nerror: the candidate fails its smoke test\n' >"$T/smoke-fail"
  _im fixture
  assert_contains "$IM_OUT" "failed the smoke test" || { printf '%s\n' "$IM_OUT"; return 1; }
  rm -f "$T/smoke-fail"
  local builds; builds="$(_im_builds)"
  IM_FLOOR=1000000 _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "it is current now" || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(_im_builds)" "$builds" || { echo "the promotion built a layer again"; return 1; }
  assert_eq "$(_im_rec | jq -r .previous.tag)" "$cur" || return 1
}

# The deps Dockerfile template is part of the tag: editing it is a new tag.
test_image_dependencies_template_is_in_the_tag_hash() {
  _im_fixture
  local a b
  a="$(source "$CEL_ROOT/lib/image.sh"; _image_recipe_sha "$T/ws/.cel/images/fixture.yaml")"
  b="$(source "$CEL_ROOT/lib/image.sh"
    _image_deps_dockerfile() { printf 'FROM %s\nRUN true\n' "$IMG_TOOLS"; }
    _image_recipe_sha "$T/ws/.cel/images/fixture.yaml")"
  [ -n "$a" ] && [ "$a" != "$b" ] || { echo "template change kept the hash: $a"; return 1; }
}

# An image that can't be inspected is refused, never passed as clean.
test_image_unreadable_inspect_fails_closed() {
  _im_fixture
  touch "$T/badinspect"
  _im fixture
  assert_eq "$IM_RC" 1 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "cannot inspect cel/tools-code:" || return 1
  assert_contains "$(grep '^rmi ' "$T/docker.log")" "cel/tools-code:"
}

# An input git can't read on the default branch (here a gitlink) fails the
# build before anything is built, never hashes as empty.
test_image_unreadable_input_fails_closed() {
  _im_fixture
  git -C "$T/src" update-index --add --cacheinfo "160000,$(printf '1%.0s' {1..40}),crates/b/Cargo.toml"
  git -C "$T/src" -c user.name=t -c user.email=t@example.invalid commit -qm gitlink
  git -C "$T/ws/repos/fixture" fetch -q origin
  _im fixture
  assert_eq "$IM_RC" 1 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "cannot read every input on origin/main - nothing was built" || return 1
  assert_eq "$(_im_builds)" 0
}

# A NEW IMAGE PASSES THE SMOKE TEST, THEN IT IS CURRENT: each check runs
# against the image itself (its digest) with no network, every agent CLI's
# --version but agy's, and the record keeps its tag, digest, repo SHA, recipe
# and setup-script hashes, and each check. Its kept tag and tools layer go in
# the keep file of the Docker retention contract.
test_image_passing_smoke_test_makes_the_image_current_with_its_provenance() {
  _im_fixture
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  local rec deps id tools setup
  rec="$(_im_rec)"
  deps="$(grep -o "cel/fixture-code:[0-9a-f]*-[0-9a-f]*" <<<"$IM_OUT" | head -1)"
  tools="$(grep -o 'cel/tools-code:[0-9a-f]*' <<<"$IM_OUT" | head -1)"
  id="$(_im_id "$deps")"
  setup="$(cd "$CEL_ROOT/docker/image-tools" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -c1-64)"
  assert_contains "$IM_OUT" "cel image: $deps (${id:7:12}) passed the smoke test (8 checks) - it is current now; previous: none" || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(jq -r '"\(.current.tag) \(.current.digest) \(.current.tools) \(.current.repo) \(.current.commit)"' <<<"$rec")" \
    "$deps $id $tools fixture $(git -C "$T/src" rev-parse HEAD)" || return 1
  assert_eq "$(jq -r '"\(.current.recipe_sha256 | .[0:8]) \(.current.setup_sha256) \(.current.kept)"' <<<"$rec")" \
    "$(_im_recipe8) $setup cel/fixture-code:kept-${id:7:12}" || return 1
  assert_eq "$(jq -c '[.previous, .candidates]' <<<"$rec")" "[null,[]]" || return 1
  assert_eq "$(jq -r '[.current.smoke[] | "\(.check)=\(.ok)"] | join(",")' <<<"$rec")" \
    "start=true,no key, login or agy=true,checkout=true,install=true,quick test=true,claude --version=true,pi --version=true,omp --version=true" || return 1
  assert_eq "$(jq -r '.current.smoke[4].out' <<<"$rec")" "none: the recipe names no test" || return 1
  # Every check's container: the image by its digest, no network, labelled.
  local runs; runs="$(grep '^run .*cel.image.smoke=' "$T/docker.log")"
  assert_eq "$(grep -c . <<<"$runs")" 6 || { printf '%s\n' "$runs"; return 1; }
  assert_eq "$(grep -c -- "--network none .* --entrypoint /bin/sh $id -c" <<<"$runs")" 6 || { printf '%s\n' "$runs"; return 1; }
  case "$runs" in *agy*|*antigravity*) echo "the smoke test ran agy"; return 1 ;; esac
  # Kept: by its kept tag (on the same image), and its tools layer.
  assert_eq "$(_im_id "cel/fixture-code:kept-${id:7:12}")" "$id" || return 1
  assert_eq "$(_im_keep | grep -v '^#')" "$(printf '%s\n%s' "cel/fixture-code:kept-${id:7:12}" "$tools")" || return 1
  # Built again with nothing changed: current, nothing smoke-tested again.
  _im fixture
  assert_contains "$IM_OUT" "cel image: $deps (${id:7:12}) is current" || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(grep -c 'cel.image.smoke=' "$T/docker.log")" 6 || return 1
  # The platform variant launches Playwright too.
  _im fixture --variant platform
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(_im_rec platform | jq -r '.current.smoke[-1].check')" "playwright launch" || return 1
}

# The recipe's quick test runs after the offline install, in the checkout, with
# no network: the command is what the recipe says.
test_image_smoke_test_runs_the_recipes_quick_test() {
  _im_fixture
  printf 'test: cargo test --offline -p a\n' >>"$T/ws/.cel/images/fixture.yaml"
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  local run; run="$(grep 'cel.image.smoke=quick test' "$T/docker.log")"
  assert_contains "$run" "-e CEL_TEST=cargo test --offline -p a" || { printf '%s\n' "$run"; return 1; }
  assert_contains "$run" "--network none" || return 1
  assert_eq "$(_im_rec | jq -r '.current.smoke[4] | "\(.ok) \(.out)"')" "true quick test: fine" || return 1
}

# A FAILING SMOKE TEST CHANGES NOTHING: whichever check fails, the image is
# not promoted, current and previous stay exactly as they were, the keep
# file too, and one line says which check failed and why.
test_image_failing_smoke_test_leaves_current_and_previous_untouched() {
  _im_fixture
  printf 'test: cargo test --offline\n' >>"$T/ws/.cel/images/fixture.yaml"
  _im_promoted one two || return 1
  local rec keep check n=0 cur
  rec="$(_im_rec)"; keep="$(_im_keep)"
  cur="$(jq -r '"\(.current.tag) (\(.current.digest | .[7:19]))"' <<<"$rec")"
  for check in start checkout install "quick test" "claude --version" "omp --version"; do
    n=$((n + 1))
    printf '%s\nerror: it broke (%s)\n' "$check" "$n" >"$T/smoke-fail"
    _im_bump "bad $n"
    _im fixture
    assert_eq "$IM_RC" 1 || { printf '%s\n' "$IM_OUT"; return 1; }
    assert_contains "$IM_OUT" "failed the smoke test at $check: error: it broke ($n) - current stays $cur, previous " || { printf '%s\n' "$IM_OUT"; return 1; }
    assert_eq "$(_im_rec)" "$(jq . <<<"$rec")" || { echo "record changed after a failed $check"; return 1; }
    assert_eq "$(_im_keep)" "$keep" || { echo "keep file changed after a failed $check"; return 1; }
  done
  # An image that failed (left built, not current) is smoke-tested again by
  # the next build; holding a login now, it fails the key check.
  rm -f "$T/smoke-fail"
  printf 'a key or login: /home/agent/.pi/agent/auth.json\n' >"$T/found"
  _im fixture
  assert_eq "$IM_RC" 1 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "unchanged: skipped" || return 1
  assert_contains "$IM_OUT" "failed the smoke test at no key, login or agy: a key or login: /home/agent/.pi/agent/auth.json - current stays $cur" || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(_im_rec)" "$(jq . <<<"$rec")" || return 1
  # Clean again, the same built image passes and becomes current.
  rm -f "$T/found"
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "it is current now; previous: $cur" || { printf '%s\n' "$IM_OUT"; return 1; }
  # Playwright, on a platform image: none was current, none is.
  printf 'playwright launch\nbrowserType.launch: Executable does not exist\n' >"$T/smoke-fail"
  _im fixture --variant platform
  assert_eq "$IM_RC" 1 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "failed the smoke test at playwright launch: browserType.launch: Executable does not exist - current stays none, previous none" || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(_im_rec platform | jq -c '[.current, .previous, .candidates]')" "[null,null,[]]" || return 1
}

# A SECOND PROMOTION DROPS THE OLD PREVIOUS: only current and previous are
# kept, and the keep file names exactly those two (and their tools layer).
test_image_second_promotion_drops_the_old_previous() {
  _im_fixture
  _im_promoted one two three || return 1
  local rec ids
  rec="$(_im_rec)"
  [ "$(jq -r .current.digest <<<"$rec")" != "$(jq -r .previous.digest <<<"$rec")" ] || { echo "current and previous are one image"; return 1; }
  ids="$(jq -r '[.current.kept, .previous.kept] | join("\n")' <<<"$rec")"
  assert_eq "$(_im_keep | grep kept- | LC_ALL=C sort)" "$(LC_ALL=C sort <<<"$ids")" || { _im_keep; return 1; }
  assert_eq "$(_im_keep | grep -v '^#' | grep -c -v kept-)" 1 || { _im_keep; return 1; }
  assert_contains "$(_im_keep | grep -v '^#' | grep -v kept-)" "cel/tools-code:" || return 1
}

# A PROMOTION LEAVES NO IMAGE BEHIND THAT IT NO LONGER KEEPS: the third
# promotion drops the oldest image from the record, and that image goes whole -
# its kept tag, its dependencies tag and every file of it - while the current
# and previous images keep theirs.
test_image_promotion_removes_the_image_it_no_longer_keeps() {
  _im_fixture
  _im_promoted one two || return 1
  local rec old_id old_kept old_tag
  rec="$(_im_rec)"
  old_id="$(jq -r .previous.digest <<<"$rec")"
  old_kept="$(jq -r .previous.kept <<<"$rec")"
  old_tag="$(jq -r .previous.tag <<<"$rec")"
  _im_bump three
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  rec="$(_im_rec)"
  assert_contains "$IM_OUT" "cel image: cel/fixture-code: removed 1 image(s) no longer current or previous ($old_kept), freed $(_im_human 1500000000)" || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(_im_tags_of "$old_id")" "" || return 1
  assert_eq "$(_im_tags | grep -cxF -e "$old_kept" -e "$old_tag")" 0 || { _im_tags; return 1; }
  assert_eq "$(_im_tags | grep -cxF -e "$(jq -r .current.kept <<<"$rec")" -e "$(jq -r .current.tag <<<"$rec")" \
    -e "$(jq -r .previous.kept <<<"$rec")" -e "$(jq -r .previous.tag <<<"$rec")")" 4 || { _im_tags; return 1; }
}

# AN IMAGE A CONTAINER USES IS KEPT, NAMED AND SAID ONCE: the promotion that
# would drop it leaves it under its tags and says which tag it keeps, once; the
# next promotion, with no container left on it, removes it.
test_image_promotion_keeps_an_image_a_container_uses_and_says_so_once() {
  _im_fixture
  _im_promoted one two || return 1
  local rec old_id old_kept
  rec="$(_im_rec)"
  old_id="$(jq -r .previous.digest <<<"$rec")"
  old_kept="$(jq -r .previous.kept <<<"$rec")"
  printf '%s\n' "$old_id" >"$T/in-use"
  _im_bump three
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(grep -cF -- "$old_kept is kept, not removed" <<<"$IM_OUT")" 1 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(grep -c 'a container uses' <<<"$IM_OUT")" 1 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(_im_tags | grep -cxF "$old_kept")" 1 || return 1
  rm -f "$T/in-use"
  _im_bump four
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(_im_tags | grep -cxF "$old_kept")" 0 || { _im_tags; return 1; }
  assert_eq "$(_im_tags_of "$old_id")" "" || return 1
}

# ROLLBACK SWAPS CURRENT AND PREVIOUS, and a second rollback swaps back. A
# build whose image is the rolled-back one does not promote it again.
test_image_rollback_swaps_and_a_second_rollback_swaps_back() {
  _im_fixture
  _im_promoted one two || return 1
  local rec keep a b
  rec="$(_im_rec)"; keep="$(_im_keep)"
  a="$(jq -c .previous <<<"$rec")"; b="$(jq -c .current <<<"$rec")"
  _im_rollback fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "cel image: cel/fixture-code rolled back - current is $(jq -r '"\(.tag) (\(.digest | .[7:19]))"' <<<"$a")" || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(_im_rec | jq -c '[.current, .previous]')" "[$a,$b]" || return 1
  assert_eq "$(_im_keep)" "$keep" || return 1
  # The build of the inputs as they are now makes the rolled-back image: it stays previous.
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "is the previous image, rolled back from: a build does not make it current again (cel image rollback does)" || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(_im_rec | jq -c '[.current, .previous]')" "[$a,$b]" || return 1
  _im_rollback fixture --variant code
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(_im_rec | jq -c '[.current, .previous]')" "[$b,$a]" || return 1
}

# Rollback with nothing to roll back to is refused in one line, changing
# nothing: no image yet, and one current with no previous.
test_image_rollback_with_no_previous_is_refused() {
  _im_fixture
  _im_rollback fixture
  assert_eq "$IM_RC" 1 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$IM_OUT" "cel image: cel/fixture-code has no previous image to roll back to - current is none" || return 1
  _im_promoted one || return 1
  local rec; rec="$(_im_rec)"
  _im_rollback fixture
  assert_eq "$IM_RC" 1 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$IM_OUT" "cel image: cel/fixture-code has no previous image to roll back to - current is $(jq -r '"\(.current.tag) (\(.current.digest | .[7:19]))"' <<<"$rec")" || return 1
  assert_eq "$(_im_rec)" "$rec" || return 1
  _im_rollback nosuch
  assert_eq "$IM_RC" 1 || return 1
  assert_contains "$IM_OUT" "'nosuch' is not a product of workspace 'imgdemo'" || return 1
}

# THE STEWARD'S SWEEP KEEPS CURRENT AND PREVIOUS AND REMOVES THE REST: after
# three promotions the first image is already gone (its promotion removed it),
# and `cel box sweep-docker` removes an image no record names - here the
# dependencies image of a build that never promoted - and only it; an image
# being built is kept while it is.
test_image_sweep_keeps_current_and_previous_and_removes_the_rest() {
  _im_fixture
  _im_promoted one two three || return 1
  local rec first; rec="$(_im_rec)"
  first="sha256:$(printf '%064d' 7)"
  printf '{"Id":"%s","Tag":"cel/fixture-code:0000-1111","Size":1,"Config":{"Labels":{"cel.image":"dependencies"},"Env":[]}}\n' "$first" >"$(_im_file cel/fixture-code:0000-1111)"
  mkdir -p "$T/proc"
  local rc=0
  _im_env CEL_BOX_DOCKER="$T/bin/docker" CEL_PROC="$T/proc" "$CEL_ROOT/bin/cel" box sweep-docker >/dev/null || rc=$?
  assert_eq "$rc" 0 || return 1
  assert_eq "$(grep '^image rm' "$T/docker.log")" "image rm $first" || { grep '^image rm' "$T/docker.log"; return 1; }
  local t
  for t in "$(jq -r .current.kept <<<"$rec")" "$(jq -r .previous.kept <<<"$rec")" \
    "$(jq -r .current.tag <<<"$rec")" "$(jq -r .previous.tag <<<"$rec")" "$(jq -r .current.tools <<<"$rec")"; do
    [ -f "$T/images/${t//[\/:]/_}.json" ] || { echo "the sweep removed $t"; return 1; }
  done
  # A build held in flight: its dependencies tag is in the keep file meanwhile.
  _im_bump four
  touch "$T/hold"; rm -f "$T/building"
  ( cd "$T/ws" && _im_env "$CEL_ROOT/bin/cel" image build fixture >"$T/out" 2>&1 ) &
  local bp=$! i tag
  for ((i = 0; i < 100; i++)); do [ -e "$T/building" ] && break; sleep 0.1; done
  tag="$(grep -o "cel/fixture-code:[0-9a-f]*-[0-9a-f]*" "$T/out" | head -1)"
  assert_contains "$(_im_keep)" "$tag" || { rm -f "$T/hold"; wait "$bp"; return 1; }
  assert_eq "$(_im_rec | jq -r '.candidates[].tag')" "$tag" || { rm -f "$T/hold"; wait "$bp"; return 1; }
  rm -f "$T/hold"
  wait "$bp" || { cat "$T/out"; return 1; }
  assert_eq "$(_im_rec | jq -c .candidates)" "[]" || return 1
  assert_eq "$(_im_rec | jq -r .current.tag)" "$tag"
}

# THE KEPT IMAGES EARLIER PROMOTIONS LEFT BEHIND GO, ONCE (`cel update` sweeps
# every record): an image under a kept tag that its record no longer names goes
# with its dependencies tag, and cel says how much space that freed. A second
# sweep finds nothing and says nothing. Another product's kept image is not
# looked at.
test_image_sweep_removes_leftover_kept_images_once_and_says_the_space() {
  _im_fixture
  _im_promoted one two || return 1
  local rec old_id old_kept old_tag old_json rmis
  rec="$(_im_rec)"
  old_id="$(jq -r .previous.digest <<<"$rec")"
  old_kept="$(jq -r .previous.kept <<<"$rec")"
  old_tag="$(jq -r .previous.tag <<<"$rec")"
  old_json="$(cat "$(_im_file "$old_tag")")"
  _im_bump three
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  rec="$(_im_rec)"
  # The leftover as an earlier promotion left it: the image under both its tags again.
  _im_leftover "$old_kept" "$old_json"
  _im_leftover "$old_tag" "$old_json"
  printf '{"Id":"sha256:%064d","Tag":"cel/gadget-code:kept-zzzzzzzzzzzz","Size":1,"Config":{"Labels":{},"Env":[]}}\n' 9 >"$(_im_file cel/gadget-code:kept-zzzzzzzzzzzz)"
  assert_eq "$(_im_tags_of "$old_id" | grep -c .)" 2 || return 1
  _im_sweep
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$IM_OUT" "cel image: cel/fixture-code: removed 1 image(s) no longer current or previous ($old_kept), freed $(_im_human 1500000000)" || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(_im_tags_of "$old_id")" "" || return 1
  assert_eq "$(_im_tags | grep -cxF -e "$(jq -r .current.kept <<<"$rec")" -e "$(jq -r .current.tag <<<"$rec")" \
    -e "$(jq -r .previous.kept <<<"$rec")" -e "$(jq -r .previous.tag <<<"$rec")")" 4 || { _im_tags; return 1; }
  assert_eq "$(_im_tags | grep -cxF 'cel/gadget-code:kept-zzzzzzzzzzzz')" 1 || return 1
  rmis="$(grep -c '^rmi ' "$T/docker.log" || true)"
  _im_sweep
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$IM_OUT" "" || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(grep -c '^rmi ' "$T/docker.log")" "$rmis" || return 1
}

# THE RECORD'S OWN IMAGES ARE NEVER SWEPT: an extra kept tag on the previous
# image (one the record does not name) is not untagged, because the record
# names that image by its digest; its named kept tag is not either.
test_image_sweep_never_untags_the_record_current_or_previous() {
  _im_fixture
  _im_promoted one two three || return 1
  local rec prev_id prev_kept prev_tag prev_json rmis
  rec="$(_im_rec)"
  prev_id="$(jq -r .previous.digest <<<"$rec")"
  prev_kept="$(jq -r .previous.kept <<<"$rec")"
  prev_tag="$(jq -r .previous.tag <<<"$rec")"
  prev_json="$(cat "$(_im_file "$prev_kept")")"
  _im_leftover cel/fixture-code:kept-extra "$prev_json"
  rmis="$(grep -c '^rmi ' "$T/docker.log" || true)"
  _im_sweep
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$IM_OUT" "" || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(grep -c '^rmi ' "$T/docker.log")" "$rmis" || return 1
  assert_eq "$(_im_tags_of "$prev_id" | grep -cxF -e "$prev_kept" -e "$prev_tag" -e cel/fixture-code:kept-extra)" 3 || return 1
}

# CEL UPDATE SWEEPS ONCE: the reconcile pass `cel update` runs removes the kept
# images earlier promotions left behind, and says what it freed. The steps
# around it are stubbed; what this proves is the sweep in that pass.
test_cel_update_reconcile_sweeps_the_kept_images_earlier_promotions_left() {
  _im_fixture
  _im_promoted one two || return 1
  local rec old_id old_kept old_tag old_json
  rec="$(_im_rec)"
  old_id="$(jq -r .previous.digest <<<"$rec")"
  old_kept="$(jq -r .previous.kept <<<"$rec")"
  old_tag="$(jq -r .previous.tag <<<"$rec")"
  old_json="$(cat "$(_im_file "$old_tag")")"
  _im_bump three
  _im fixture
  _im_leftover "$old_kept" "$old_json"
  _im_leftover "$old_tag" "$old_json"
  IM_RC=0
  IM_OUT="$(_im_env /bin/bash -c '
    . "$CEL_ROOT/lib/update.sh"
    _update_config_sections() { :; }; rt_ensure() { return 0; }; rt_bin_dir() { printf "%s" "$XDG_DATA_HOME"; }
    rt_runtime_has_sandbox() { return 1; }; rt_runtime_commit() { :; }; sandbox_units_park() { :; }
    a2a_unit_park() { :; }; boxguard_wd_update_note() { :; }; _update_disk_units() { :; }
    install_decide_bridge_units() { :; }; sandbox_image_ensure() { :; }; sandbox_snapshot_follow() { :; }
    _update_archive_ledgers() { :; }
    _update_reconcile' 2>&1)" || IM_RC=$?
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "cel image: cel/fixture-code: removed 1 image(s) no longer current or previous ($old_kept), freed $(_im_human 1500000000)" || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(_im_tags_of "$old_id")" "" || return 1
}

# Agy is never among the agent CLIs the smoke test runs, by rule: even a
# list that names it leaves it out.
test_image_smoke_test_never_runs_agy() {
  local checks
  checks="$(source "$CEL_ROOT/lib/image.sh"; IMAGE_AGENT_CLIS="claude agy pi Antigravity omp"; _image_smoke_checks code)"
  assert_eq "$(grep -- '--version' <<<"$checks" | paste -sd,)" "claude --version,pi --version,omp --version"
}

# TWO BUILDS OF ONE PRODUCT AT ONCE (the box may run several builds): each
# image, and the tools layer it is built on, stays kept from the sweep until
# its own build ends, whichever ends first; after both, neither is listed as
# being built.
test_image_overlapping_builds_each_stay_kept_until_their_own_end() {
  _im_fixture
  _im_promoted one || return 1
  local tools ta tb pa pb i
  tools="$(_im_rec | jq -r .current.tools)"
  touch "$T/hold"
  _im_bump two; rm -f "$T/building"
  ( cd "$T/ws" && _im_env CEL_BUILD_SLOTS=2 "$CEL_ROOT/bin/cel" image build fixture >"$T/out-a" 2>&1 ) &
  pa=$!
  for ((i = 0; i < 100; i++)); do [ -e "$T/building" ] && break; sleep 0.1; done
  ta="$(grep -o "cel/fixture-code:[0-9a-f]*-[0-9a-f]*" "$T/out-a" | head -1)"
  _im_bump three; rm -f "$T/building"
  ( cd "$T/ws" && _im_env CEL_BUILD_SLOTS=2 "$CEL_ROOT/bin/cel" image build fixture >"$T/out-b" 2>&1 ) &
  pb=$!
  for ((i = 0; i < 100; i++)); do [ -e "$T/building" ] && break; sleep 0.1; done
  tb="$(grep -o "cel/fixture-code:[0-9a-f]*-[0-9a-f]*" "$T/out-b" | head -1)"
  _done() { rm -f "$T/hold"; wait "$pa"; wait "$pb"; }
  [ -n "$ta" ] && [ -n "$tb" ] && [ "$ta" != "$tb" ] || { echo "builds: '$ta' '$tb'"; _done; return 1; }
  assert_eq "$(_im_keep | grep -cxF -e "$ta" -e "$tb" -e "$tools")" 3 || { _im_keep; _done; return 1; }
  # The second ends first and is promoted: the first is still kept, with its tools layer.
  touch "$T/release-${tb//[\/:]/_}"
  wait "$pb" || { cat "$T/out-b"; _done; return 1; }
  assert_contains "$(cat "$T/out-b")" "it is current now" || { _done; return 1; }
  assert_eq "$(_im_keep | grep -cxF -e "$ta" -e "$tools")" 2 || { _im_keep; _done; return 1; }
  assert_eq "$(_im_rec | jq -r '.candidates[].tag')" "$ta" || { _done; return 1; }
  rm -f "$T/hold"
  wait "$pa" || { cat "$T/out-a"; return 1; }
  assert_eq "$(_im_rec | jq -c .candidates)" "[]" || return 1
  assert_eq "$(_im_keep | grep -cxF -e "$ta" -e "$tb")" 0 || { _im_keep; return 1; }
}

# A record from before the list (one `candidate`) still reads; a candidate
# whose build began longer ago than the bound is taken to have died: it is
# no longer kept, and that is said - on the product's own next build, which
# also drops it from its record, and for any other product's record whenever
# the keep file is written.
test_image_old_style_and_stale_candidates() {
  _im_fixture
  _im_promoted one || return 1
  local d="$XDG_DATA_HOME/cel/images" tools now
  tools="$(_im_rec | jq -r .current.tools)"
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  _im_rec | jq --arg t "$tools" '.candidate = {tag: "cel/fixture-code:dead-1", tools: $t, since: "2026-01-01T00:00:00Z"}
    | del(.candidates)' >"$d/fixture/code.json.new"
  mv "$d/fixture/code.json.new" "$d/fixture/code.json"
  mkdir -p "$d/gadget" "$d/widget"
  jq -n --arg n "$now" '{product: "gadget", variant: "code", current: null, previous: null,
    candidate: {tag: "cel/gadget-code:live-1", tools: "cel/tools-code:aaaa", since: $n}}' >"$d/gadget/code.json"
  jq -n --arg n "$now" '{product: "widget", variant: "code", current: null, previous: null, candidates: [
    {id: "x", tag: "cel/widget-code:dead-2", tools: "cel/tools-code:bbbb", since: "2026-01-02T00:00:00Z"},
    {id: "y", tag: "cel/widget-code:live-2", tools: "cel/tools-code:cccc", since: $n}]}' >"$d/widget/code.json"
  _im_bump two
  IM_RC=0
  IM_OUT="$(cd "$T/ws" && _im_env CEL_IMAGE_CANDIDATE_MAX_SECS=3600 "$CEL_ROOT/bin/cel" image build fixture 2>&1)" || IM_RC=$?
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "it is current now" || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "$d/fixture/code.json: cel/fixture-code:dead-1 began building at 2026-01-01T00:00:00Z, over 3600s ago - its build is taken to have died, and it is no longer kept" || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "$d/widget/code.json: cel/widget-code:dead-2 began building at 2026-01-02T00:00:00Z, over 3600s ago" || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(_im_rec | jq -c '[has("candidate"), .candidates]')" "[false,[]]" || return 1
  assert_eq "$(_im_keep | grep -c dead-)" 0 || { _im_keep; return 1; }
  assert_eq "$(_im_keep | grep -cxF -e cel/gadget-code:live-1 -e cel/tools-code:aaaa -e cel/widget-code:live-2 -e cel/tools-code:cccc)" 4 || { _im_keep; return 1; }
  # Another product's old-style record is read, and left as it was.
  assert_eq "$(jq -r .candidate.tag "$d/gadget/code.json")" "cel/gadget-code:live-1" || return 1
}

# THE KEEP FILE IS NEVER WRITTEN FROM A BAD RECORD: a pattern, another
# product's image or a record under another product's name leaves the old
# keep file, and the warning names the record. The record change that wrote
# it still stands, and says so.
test_image_keep_file_is_not_rewritten_from_a_bad_record() {
  _im_fixture
  _im_promoted one two || return 1
  local g="$XDG_DATA_HOME/cel/images/gadget" keep
  keep="$(_im_keep)"
  mkdir -p "$g"
  _bad() { # <record JSON> <why>
    printf '%s\n' "$1" >"$g/code.json"
    local before; before="$(_im_rec | jq -c .current)"
    _im_rollback fixture
    assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
    assert_contains "$IM_OUT" "cel image: cel/fixture-code rolled back" || { printf '%s\n' "$IM_OUT"; return 1; }
    assert_eq "$(_im_rec | jq -c .previous)" "$before" || return 1
    assert_contains "$IM_OUT" "cel image: the image record $g/code.json $2 - the keep file was not rewritten" || { printf '%s\n' "$IM_OUT"; return 1; }
    assert_contains "$IM_OUT" "the record changed, but the sweep's protection may be stale until the next record write" || { printf '%s\n' "$IM_OUT"; return 1; }
    assert_eq "$(_im_keep)" "$keep" || { _im_keep; return 1; }
  }
  _bad '{"product":"gadget","variant":"code","current":{"tag":"cel/gadget-code:a-b","kept":"*","digest":"sha256:1","tools":"cel/tools-code:abc"},"previous":null,"candidates":[]}' \
    "names *, which is not an image tag (cel/<name>:<tag>, no pattern)" || return 1
  _bad '{"product":"gadget","variant":"code","current":{"tag":"cel/gadget-code:a-b","kept":"cel/widget-code:kept-1","digest":"sha256:1","tools":"cel/tools-code:abc"},"previous":null,"candidates":[]}' \
    "names cel/widget-code:kept-1, which is not an image of cel/gadget-code" || return 1
  _bad '{"product":"gadget","variant":"code","current":null,"previous":null,"candidates":[{"id":"x","tag":"cel/gadget-code:a-b","tools":"cel/tools-platform:abc","since":"2099-01-01T00:00:00Z"}]}' \
    "names cel/tools-platform:abc, which is not a cel/tools-code layer" || return 1
  _bad '{"product":"widget","variant":"code","current":null,"previous":null,"candidates":[]}' \
    "is for widget code, not gadget code as its file name says" || return 1
}

# A promotion whose keep file cannot be rewritten still happened: the build
# says so, warns that the sweep's protection may be stale, and the image is
# no longer listed as being built.
test_image_promotion_stands_when_only_the_keep_file_cannot_be_rewritten() {
  _im_fixture
  _im_promoted one || return 1
  local g="$XDG_DATA_HOME/cel/images/gadget" keep
  keep="$(_im_keep)"
  mkdir -p "$g"
  printf '%s\n' '{"product":"gadget","variant":"code","current":{"tag":"cel/gadget-code:a-b","kept":"*","digest":"sha256:1","tools":"cel/tools-code:abc"},"previous":null,"candidates":[]}' >"$g/code.json"
  _im_bump two
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "passed the smoke test (8 checks) - it is current now; previous: " || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "the record changed, but the sweep's protection may be stale until the next record write" || return 1
  assert_eq "$(_im_rec | jq -r .current.commit)" "$(git -C "$T/src" rev-parse HEAD)" || return 1
  assert_eq "$(_im_rec | jq -c .candidates)" "[]" || return 1
  assert_eq "$(_im_keep)" "$keep" || return 1
}

# `tools` is no product's name for images: cel/tools-<variant> is the
# shared tools layer.
test_image_product_named_tools_is_refused() {
  _im_fixture
  printf '  - name: tools\n' >>"$T/ws/workspace.yaml"
  _im tools
  assert_eq "$IM_RC" 1 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$IM_OUT" "cel image: 'tools' cannot name a product's images: cel/tools-<variant> is the shared tools layer" || return 1
  _im_rollback tools
  assert_eq "$IM_RC" 1 || return 1
  assert_contains "$IM_OUT" "'tools' cannot name a product's images" || return 1
  assert_eq "$(_im_builds)" 0
}

# A CHECK THAT HANGS TIMES OUT: it fails, saying so in one line, its
# container is removed, nothing of it is left running, and current stays.
test_image_smoke_check_that_hangs_times_out_and_its_container_is_removed() {
  _im_fixture
  _im_promoted one || return 1
  local rec name; rec="$(_im_rec)"
  printf 'install\n' >"$T/smoke-hang"
  _im_bump two
  IM_RC=0
  IM_OUT="$(cd "$T/ws" && _im_env CEL_IMAGE_SMOKE_TIMEOUT=1 "$CEL_ROOT/bin/cel" image build fixture 2>&1)" || IM_RC=$?
  assert_eq "$IM_RC" 1 || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "failed the smoke test at install: timed out after 1s - current stays $(jq -r '"\(.current.tag) (\(.current.digest | .[7:19]))"' <<<"$rec")" || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(_im_rec)" "$(jq . <<<"$rec")" || return 1
  name="$(grep 'cel.image.smoke=install' "$T/docker.log" | tail -n 1 | grep -o -- '--name [^ ]*' | cut -d' ' -f2)"
  [ -n "$name" ] || { grep 'cel.image.smoke=install' "$T/docker.log"; return 1; }
  grep -qxF "rm -f $name" "$T/docker.log" || { echo "no rm -f $name"; return 1; }
  assert_eq "$(pgrep -f -- "$T/bin/docker run" || true)" "" || return 1
  # The check after it never ran (the one claude ran was the first build's).
  assert_eq "$(grep -c 'cel.image.smoke=claude --version' "$T/docker.log")" 1
}

# WHAT A ONE-TIME STEP STARTS FROM (docs/agent-images.md "Steps start from
# it"; lib/pipeline.sh pipeline_image, which the run engine asks): the
# current image's tag, digest, repo, commit and setup scripts' hash; nothing
# before one is promoted; a record that cannot be read fails.
_im_current() { _im_env /bin/bash -c '. "$CEL_ROOT/lib/pipeline.sh" && pipeline_image fixture code' 2>&1; }
test_image_a_step_reads_the_current_image_it_starts_from() {
  _im_fixture
  local out rc=0
  out="$(_im_current)" || { echo "$out"; return 1; }
  assert_eq "$out" "" || return 1
  _im_promoted one || return 1
  out="$(_im_current)" || { echo "$out"; return 1; }
  assert_eq "$out" "$(_im_rec | jq -c '.current | {tag, digest, repo, commit, setup_sha256}')" || return 1
  assert_eq "$(jq -r '.repo + " " + .commit' <<<"$out")" "fixture $(git -C "$T/src" rev-parse HEAD)" || return 1
  [[ "$(jq -r .setup_sha256 <<<"$out")" =~ ^[0-9a-f]{64}$ ]] || { echo "setup hash: $out"; return 1; }
  printf 'garbage\n' >"$XDG_DATA_HOME/cel/images/fixture/code.json"
  out="$(_im_current)" || rc=$?
  [ "$rc" != 0 ] || { echo "an unreadable record read as: $out"; return 1; }
  assert_contains "$out" "cannot be read" || return 1
}

# A LOCKFILE CHANGE REBUILDS AND PROMOTES WITHIN ONE STEWARD TICK PLUS THE
# BUILD (docs/agent-images.md "The steward rebuilds it"): the steward's
# images step fetches the default branch itself, sees the image's lockfiles
# changed, and starts one `cel image build`, detached; the build promotes
# it; the next tick says it is current and how long that took from the
# change landing - once. Nothing is built before a person built the first
# image, nor while nothing changed.
_im_registry() { mkdir -p "$XDG_DATA_HOME/cel" && printf 'workspaces:\n  imgdemo: { path: %s }\n' "$T/ws" >"$XDG_DATA_HOME/cel/registry.yaml"; }
_im_tick() { IM_OUT="$(_im_env /bin/bash -c '. "$CEL_ROOT/lib/image.sh" && image_steward_tick' 2>&1)"; }
_im_land() { # <text> - a lockfile change lands on origin main, not fetched here
  printf 'version = 4\n# %s\n' "$1" >"$T/src/Cargo.lock"
  git -C "$T/src" -c user.name=t -c user.email=t@example.invalid commit -qam "lock: $1"
}
_im_rebuilt() { # -> 0 once the rebuild started by the tick has ended
  local i
  for i in $(seq 1 300); do [ -f "$XDG_DATA_HOME/cel/images/fixture/code.build.exit" ] && return 0; sleep 0.1; done
  echo "the rebuild never ended:"; cat "$XDG_DATA_HOME/cel/images/fixture/code.build.log" 2>/dev/null; return 1
}
test_image_steward_rebuilds_and_promotes_an_image_whose_lockfile_changed() {
  _im_fixture
  _im_registry
  _im_tick
  assert_eq "$IM_OUT" "" || return 1
  assert_eq "$(_im_builds)" 0 || { echo "the steward built a product's first image"; return 1; }
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  local first want
  first="$(_im_rec | jq -r .current.tag)"
  _im_tick
  assert_eq "$IM_OUT" "" || return 1
  assert_eq "$(_im_builds)" 2 || return 1
  _im_land serde
  _im_tick
  want="$(grep -o "$first -> cel/fixture-code:[0-9a-f-]*" <<<"$IM_OUT" | sed 's/.* -> //')"
  [ -n "$want" ] && [ "$want" != "$first" ] || { printf 'no rebuild started:\n%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "image: fixture code: its lockfiles changed on fixture at $(git -C "$T/src" rev-parse --short=12 HEAD) ($first -> $want): rebuilding it - cel image build fixture --variant code, its log $XDG_DATA_HOME/cel/images/fixture/code.build.log" || return 1
  _im_rebuilt || return 1
  assert_eq "$(cat "$XDG_DATA_HOME/cel/images/fixture/code.build.exit")" 0 || { cat "$XDG_DATA_HOME/cel/images/fixture/code.build.log"; return 1; }
  # promoted: current is the new image, previous the old one
  assert_eq "$(_im_rec | jq -r '.current.tag + " " + .previous.tag')" "$want $first" || return 1
  assert_eq "$(_im_rec | jq -r .current.commit)" "$(git -C "$T/src" rev-parse HEAD)" || return 1
  # the next tick says so, with how long it took; once
  _im_tick
  [[ "$IM_OUT" =~ image:\ fixture\ code:\ ${want//./\\.}\ \([0-9a-f]{12}\)\ is\ current\ -\ promoted\ -?[0-9]+s\ after\ the\ change\ landed\ \(-?[0-9]+s\ to\ be\ seen,\ -?[0-9]+s\ to\ build,\ smoke-test\ and\ promote\) ]] \
    || { printf 'not said current:\n%s\n' "$IM_OUT"; return 1; }
  _im_tick
  assert_eq "$IM_OUT" "" || return 1
  assert_eq "$(_im_builds)" 3 || return 1
}

# A rebuild that fails its smoke test leaves current as it was, is said once
# with the build's last line, and is not started again each tick: the next
# change is.
test_image_steward_rebuild_that_fails_is_said_once_and_not_retried_until_the_next_change() {
  _im_fixture
  _im_registry
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  local first builds
  first="$(_im_rec | jq -r .current.tag)"
  printf 'install\nerror: no matching package named `serde` found\n' >"$T/smoke-fail"
  _im_land serde
  _im_tick
  assert_contains "$IM_OUT" "rebuilding it" || { printf '%s\n' "$IM_OUT"; return 1; }
  _im_rebuilt || return 1
  assert_eq "$(_im_rec | jq -r .current.tag)" "$first" || return 1
  _im_tick
  assert_contains "$IM_OUT" "image: fixture code: the rebuild as cel/fixture-code:" || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "ended (exit 1) and it is not current: cel image: cel/fixture-code:" || return 1
  assert_contains "$IM_OUT" "failed the smoke test at install: error: no matching package named \`serde\` found - current stays $first" || return 1
  builds="$(_im_builds)"
  _im_tick
  assert_eq "$IM_OUT" "" || return 1
  assert_eq "$(_im_builds)" "$builds" || { echo "a failed rebuild was started again"; return 1; }
  # the next change is rebuilt, and promoted
  rm -f "$T/smoke-fail"
  _im_land serde-fixed
  _im_tick
  assert_contains "$IM_OUT" "rebuilding it" || { printf '%s\n' "$IM_OUT"; return 1; }
  _im_rebuilt || return 1
  _im_tick
  assert_contains "$IM_OUT" "is current - promoted" || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(_im_rec | jq -r .previous.tag)" "$first" || return 1
}

# A ROLLBACK STANDS against the steward: the image rolled back from is never
# made current again by a tick, whether the steward built it (its mark keeps
# the tag, so it is not started again) or a person did (the one rebuild the
# tick starts is refused by the build as the rolled-back image, said once).
test_image_steward_never_undoes_a_rollback_of_its_own_rebuild() {
  _im_fixture
  _im_registry
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  local first builds
  first="$(_im_rec | jq -r .current.tag)"
  _im_land serde
  _im_tick
  assert_contains "$IM_OUT" "rebuilding it" || { printf '%s\n' "$IM_OUT"; return 1; }
  _im_rebuilt || return 1
  _im_tick
  assert_contains "$IM_OUT" "is current - promoted" || { printf '%s\n' "$IM_OUT"; return 1; }
  _im_rollback fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  builds="$(_im_builds)"
  _im_tick
  assert_eq "$IM_OUT" "" || return 1
  _im_tick
  assert_eq "$IM_OUT" "" || return 1
  assert_eq "$(_im_builds)" "$builds" || { echo "the steward rebuilt the image rolled back from"; return 1; }
  assert_eq "$(_im_rec | jq -r .current.tag)" "$first" || return 1
}

# A REBUILD THE DISK HAS NO ROOM FOR IS NOT STARTED AND NOT MARKED: the tick says
# so once and starts nothing, and the next tick with room starts it and promotes it.
test_image_steward_defers_a_rebuild_below_the_floor_until_there_is_room() {
  _im_fixture
  _im_registry
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  local first builds
  first="$(_im_rec | jq -r .current.tag)"
  _im_land serde
  IM_FLOOR=1000000 _im_tick
  assert_contains "$IM_OUT" "is not rebuilt now - " || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "; the next tick tries again" || { printf '%s\n' "$IM_OUT"; return 1; }
  builds="$(_im_builds)"
  IM_FLOOR=1000000 _im_tick
  assert_eq "$IM_OUT" "" || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(_im_builds)" "$builds" || { echo "a deferred rebuild was started"; return 1; }
  _im_tick
  assert_contains "$IM_OUT" "rebuilding it" || { printf '%s\n' "$IM_OUT"; return 1; }
  _im_rebuilt || return 1
  assert_eq "$(cat "$XDG_DATA_HOME/cel/images/fixture/code.build.exit")" 0 || return 1
  assert_eq "$(_im_rec | jq -r .previous.tag)" "$first" || return 1
}

# THE DISK CAN FILL BETWEEN A TICK'S CHECK AND THE BUILD IT STARTED (the build
# checks again when it starts). That build is not a failed rebuild: nothing is
# said as ended, the record keeps its current image, and the next tick plans it again.
test_image_steward_build_that_finds_no_room_when_it_starts_is_not_a_failed_rebuild() {
  _im_fixture
  _im_registry
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  local first; first="$(_im_rec | jq -r .current.tag)"
  _im_land serde
  # the tick's check is the first call to df and finds room; the build's, the second, does not
  printf '%s\n' 1000000000000 10000000000 >"$T/free-seq"
  IM_FLOOR=20 _im_tick
  assert_contains "$IM_OUT" "rebuilding it" || { printf '%s\n' "$IM_OUT"; return 1; }
  _im_rebuilt || return 1
  assert_eq "$(cat "$XDG_DATA_HOME/cel/images/fixture/code.build.exit")" 75 || { cat "$XDG_DATA_HOME/cel/images/fixture/code.build.log"; return 1; }
  assert_contains "$(cat "$XDG_DATA_HOME/cel/images/fixture/code.build.log")" "not built - " || return 1
  assert_eq "$(_im_rec | jq -r .current.tag)" "$first" || return 1
  # the next tick, still without room, says it is not rebuilt now and says no rebuild ended
  IM_FLOOR=20 IM_FREE=10000000000 _im_tick
  assert_contains "$IM_OUT" "is not rebuilt now - " || { printf '%s\n' "$IM_OUT"; return 1; }
  case "$IM_OUT" in *"ended (exit"*) echo "a build that found no room was recorded as a failed rebuild: $IM_OUT"; return 1 ;; esac
  # with room, it is rebuilt and promoted
  _im_tick
  assert_contains "$IM_OUT" "rebuilding it" || { printf '%s\n' "$IM_OUT"; return 1; }
  _im_rebuilt || return 1
  _im_tick
  assert_contains "$IM_OUT" "is current - promoted" || { printf '%s\n' "$IM_OUT"; return 1; }
}

# A NO-ROOM START IS NOT AN ATTEMPT, AND THE NOTES ITS MARK HOLDS ARE KEPT: a fetch
# that failed is said once, and a start that found no room does not say it again.
test_image_steward_no_room_start_keeps_the_said_once_fetch_note() {
  _im_fixture
  _im_registry
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  _im_land serde
  printf '%s\n' 1000000000000 10000000000 >"$T/free-seq"
  IM_FLOOR=20 _im_tick
  assert_contains "$IM_OUT" "rebuilding it" || { printf '%s\n' "$IM_OUT"; return 1; }
  _im_rebuilt || return 1
  assert_eq "$(cat "$XDG_DATA_HOME/cel/images/fixture/code.build.exit")" 75 || return 1
  local mark="$XDG_DATA_HOME/cel/images/fixture/code.rebuild"
  jq '.unfetched = true' "$mark" >"$mark.new" && mv -f "$mark.new" "$mark"
  git -C "$T/ws/repos/fixture" remote set-url origin "$T/nowhere"
  IM_FLOOR=20 IM_FREE=10000000000 _im_tick
  case "$IM_OUT" in *"could not be fetched"*) echo "the said-once fetch note was said again: $IM_OUT"; return 1 ;; esac
  assert_contains "$IM_OUT" "is not rebuilt now - " || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_eq "$(jq -r .unfetched "$mark")" true || return 1
}

test_image_steward_never_undoes_a_rollback_of_a_hand_build() {
  _im_fixture
  _im_registry
  _im_promoted one two || return 1
  local first second builds
  first="$(_im_rec | jq -r .previous.tag)"; second="$(_im_rec | jq -r .current.tag)"
  _im_rollback fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  _im_tick
  assert_contains "$IM_OUT" "($first -> $second): rebuilding it" || { printf '%s\n' "$IM_OUT"; return 1; }
  _im_rebuilt || return 1
  assert_eq "$(_im_rec | jq -r .current.tag)" "$first" || return 1
  _im_tick
  assert_contains "$IM_OUT" "the rebuild as $second ended (exit 0) and it is not current: cel image: $second" || { printf '%s\n' "$IM_OUT"; return 1; }
  assert_contains "$IM_OUT" "is the previous image, rolled back from" || return 1
  builds="$(_im_builds)"
  _im_tick
  assert_eq "$IM_OUT" "" || return 1
  assert_eq "$(_im_builds)" "$builds" || return 1
  assert_eq "$(_im_rec | jq -r .current.tag)" "$first" || return 1
}

# A build of the changed tag a person started is not started twice by the
# tick; when it ends without becoming current, that is said once.
_im_want() { _im_env /bin/bash -c 'export IMG_WS="$1" IMG_PRODUCT=fixture IMG_VARIANT=code; . "$CEL_ROOT/lib/image.sh" && _image_plan_recipe && _image_plan_inputs && printf "%s" "$IMG_DEPS"' _ "$T/ws"; }
_im_candidate() { # <tag> | "" - a build of it running now, or none
  local f="$XDG_DATA_HOME/cel/images/fixture/code.json"
  jq -c --arg t "$1" --arg s "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '.candidates = (if $t == "" then [] else [{id: "hand", tag: $t, tools: "", since: $s}] end)' "$f" >"$f.tmp" && mv "$f.tmp" "$f"
}
test_image_steward_says_once_that_a_hand_build_of_the_change_ended_not_current() {
  _im_fixture
  _im_registry
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  local first want builds
  first="$(_im_rec | jq -r .current.tag)"
  _im_bump serde
  want="$(_im_want)" && [ -n "$want" ] && [ "$want" != "$first" ] || { echo "want: $want"; return 1; }
  _im_candidate "$want"
  builds="$(_im_builds)"
  _im_tick
  assert_contains "$IM_OUT" "($first -> $want): a build of it is already running" || { printf '%s\n' "$IM_OUT"; return 1; }
  _im_tick
  assert_eq "$IM_OUT" "" || return 1
  _im_candidate ""
  _im_tick
  assert_eq "$IM_OUT" "image: fixture code: the build of $want started by hand has ended and it is not current - current stays $first (cel image build fixture --variant code says why)" || return 1
  _im_tick
  assert_eq "$IM_OUT" "" || return 1
  assert_eq "$(_im_builds)" "$builds" || { echo "the steward started a build of its own"; return 1; }
}

# An origin that cannot be fetched is said once, not every tick, until a
# fetch works again.
test_image_steward_says_an_unfetchable_origin_once_until_it_fetches_again() {
  _im_fixture
  _im_registry
  _im fixture
  assert_eq "$IM_RC" 0 || { printf '%s\n' "$IM_OUT"; return 1; }
  mv "$T/src" "$T/src.away"
  _im_tick
  assert_contains "$IM_OUT" "could not be fetched from its origin" || { printf '%s\n' "$IM_OUT"; return 1; }
  _im_tick
  assert_eq "$IM_OUT" "" || return 1
  mv "$T/src.away" "$T/src"
  _im_tick
  assert_eq "$IM_OUT" "" || return 1
  mv "$T/src" "$T/src.away"
  _im_tick
  assert_contains "$IM_OUT" "could not be fetched from its origin" || { printf '%s\n' "$IM_OUT"; return 1; }
}
