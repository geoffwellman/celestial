# shellcheck shell=bash
# A PRODUCT'S AGENT IMAGE (lib/image.sh, docs/agent-images.md), from outside:
# `cel image build` run through bin/cel as a user runs it, on a fixture
# workspace whose one product has a clone with lockfiles on origin/main. A
# stub docker (CEL_SANDBOX_DOCKER) keeps each image as a JSON file, logs every
# call, keeps the context of the last dependencies build, and can hold a
# build, fail one, or report what a run of an image found. The box's own
# docker is never called.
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
case "$1" in
  info) ;;
  image)
    f="$(st "${!#}")"
    [ -f "$f" ] || { echo "Error: No such image: ${!#}" >&2; exit 1; }
    case "${!#}" in cel/*) [ ! -e "$IM_DIR/badinspect" ] || { echo "garbage"; exit 0; } ;; esac
    cat "$f" ;;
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
    while [ -e "$IM_DIR/hold" ]; do sleep 0.1; done
    [ ! -e "$IM_DIR/failbuild" ] || { echo "step 4/9 failed" >&2; exit 1; }
    env='[]'; [ -f "$IM_DIR/env" ] && env="$(cat "$IM_DIR/env")"
    jq -nc --arg id "sha256:$RANDOM$RANDOM$RANDOM" --argjson l "$labels" --argjson e "$env" \
      '{Id: $id, Size: 1500000000, Config: {Labels: $l, Env: $e}}' >"$(st "$tag")" ;;
  run) [ ! -f "$IM_DIR/found" ] || cat "$IM_DIR/found" ;;
  rmi) rm -f "$(st "${!#}")" ;;
esac
EOS
  chmod +x "$T/bin/docker"
  printf '{"Id":"sha256:%064d","Size":1,"Config":{"Labels":{},"Env":[]}}\n' 1 >"$T/images/cel-sandbox-base_local.json"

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

_im_env() { env IM_DIR="$T" CEL_SANDBOX_DOCKER="$T/bin/docker" CEL_BUILD_SLOT_DIR="$T/slot" \
  CEL_BUILD_SLOTS=1 CEL_BUILD_SLOT_POLL=0.1 CEL_CONFIG_FILE="$T/none.yaml" "$@"; }
_im() { # <args...> -> IM_OUT (stdout and stderr), IM_RC
  IM_RC=0
  IM_OUT="$(cd "$T/ws" && _im_env "$CEL_ROOT/bin/cel" image build "$@" 2>&1)" || IM_RC=$?
}
_im_builds() { grep -c '^build ' "$T/docker.log" || true; }
_im_recipe8() { (source "$CEL_ROOT/lib/image.sh"; _image_recipe_sha "$T/ws/.cel/images/fixture.yaml") | cut -c1-8; }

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
