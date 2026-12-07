# shellcheck shell=bash
# A PRODUCT'S AGENT IMAGES (factory plan 5.2, P6 PR 4; docs/agent-images.md).
# `cel image build <product> --variant code|platform` builds two layers in
# host Docker, in the box's build slot:
#
#   tools         cel/tools-<variant>:<hash12>   the sandbox base image plus
#                 docker/image-tools (gh, omp, bun, rustup, the warm script;
#                 Playwright and Chromium on platform). <hash12> names that
#                 folder's files, the base image's id and every pin passed in.
#   dependencies  cel/<product>-<variant>:<recipe8>-<lock8>   the tools layer
#                 with the product's package stores warmed from its lockfiles
#                 on the default branch. <recipe8> names the recipe file
#                 (<ws>/.cel/images/<product>.yaml), <lock8> the inputs it
#                 reads (lockfiles and the manifests they need); the image is
#                 labelled with the tools tag it was built on.
#
# A layer whose tag already exists (and, for dependencies, was built on the
# current tools layer) is skipped, and says why; a changed lockfile is a new
# <lock8>, so only the dependencies layer builds. Nothing is pushed anywhere.
#
# NO KEY, LOGIN OR AGY IN ANY IMAGE (owner rules): a recipe that asks for an
# environment, build arguments, secrets, a login, a key file or agy is
# refused before anything builds, and every built image is inspected - its
# environment, and a run of it with no network looking for agy and for the
# places keys and agent logins live - and removed if any is there.
[ -n "${_CEL_IMAGE:-}" ] && return 0
_CEL_IMAGE=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/workspace.sh
. "${BASH_SOURCE[0]%/*}/workspace.sh"
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/install.sh
. "${BASH_SOURCE[0]%/*}/install.sh"    # SANDBOX_BASE_IMAGE, _sandbox_docker
# shellcheck source=lib/offload.sh
. "${BASH_SOURCE[0]%/*}/offload.sh"    # _offload_secret; boxguard's cmd_build_slot

IMAGE_VARIANTS="code platform"
IMAGE_WARM_KINDS="cargo bun npm pip"

_image_usage() {
  cat <<'EOF'
cel image build <product> [--variant code|platform] [--workspace <ws>]
    build the product's tools and dependencies layers in host Docker, in the
    box's build slot, from <ws>/.cel/images/<product>.yaml (variant: code)
    - a layer already built from the same inputs is skipped, and says why
(docs/agent-images.md)
EOF
}

cmd_image() {
  local verb="${1:-help}"
  [ $# -eq 0 ] || shift
  case "$verb" in
    build) _image_build "$@" ;;
    help|-h|--help) _image_usage ;;
    *) c_err "cel image: unknown verb '$verb' (cel image help)" >&2; return 2 ;;
  esac
}

_image_fail() { printf 'cel image: %s\n' "$*" >&2; exit 1; }

_image_wsdir() { # <workspace-or-empty>
  local d
  if [ -z "$1" ]; then
    if d="$(ws_current)"; then printf '%s' "$d"; return 0; fi
    if [ -n "${CEL_WORKSPACE:-}" ] && [ -f "$CEL_WORKSPACE/workspace.yaml" ]; then printf '%s' "$CEL_WORKSPACE"; return 0; fi
    [ -n "${CEL_INBOX_WS:-}" ] || _image_fail "not inside a workspace (cd into one, or pass --workspace <name>)"
    set -- "$CEL_INBOX_WS"
  fi
  registry_require "$1"
}

# ── the recipe ───────────────────────────────────────────────────────────────
# Why a path the recipe reads would carry a key or an agent's login, or
# nothing: the places keys live (lib/run.sh _run_sandbox_secret_roots, the
# pipeline's secret rules) and the agent CLIs' login homes.
_image_key_place() { # <path>
  local p="/${1,,}/" b="${1##*/}" k
  b="${b,,}"
  for k in .ssh .gnupg .git-credentials .netrc .aws .kube .docker .npmrc .pypirc \
    .config/gh .config/gcloud .config/op .config/cel .local/share/cel .local/state/cel \
    .cargo/credentials .cargo/credentials.toml; do
    case "$p" in *"/$k/"*) printf 'a place where keys live (%s)' "$k"; return 0 ;; esac
  done
  for k in .claude .claude.json .pi .omp .codex .gemini .antigravity; do
    case "$p" in *"/$k/"*) printf "an agent's login home (%s)" "$k"; return 0 ;; esac
  done
  case "$b" in
    .env|.env.*|*.env) printf 'an env file'; return 0 ;;
    id_rsa|id_ed25519|id_ecdsa|id_dsa|*.pem|*.key|*.p12|*.pfx|credentials|credentials.json|credentials.toml|auth.json)
      printf 'a key or credentials file'; return 0 ;;
  esac
  return 1
}

# Every problem with the recipe, one "<field>: <why>" line each; nothing
# when it is good. <json> is the file's JSON form; <repos> the product's.
_image_recipe_problems() { # <json-file> <repos newline-separated>
  local j="$1" repos="$2" k s why kind path i n
  if [ "$(jq -r 'type' "$j")" != object ]; then
    printf 'recipe: a recipe is a map (repo, variants, packages, inputs, warm)\n'; return 0
  fi
  while IFS= read -r k; do
    case "$k" in
      repo|variants|packages|inputs|warm) ;;
      env|environment|secret|secrets|args|arg|build_args|build-args|buildargs|credentials|tokens|token|keys)
        printf '%s: keys stay on the host - a recipe has no environment, build arguments or secrets (a sandbox gets its own capped token when it starts)\n' "$k" ;;
      login|logins|auth|accounts)
        printf '%s: no agent login goes in an image - a sandbox gets its own capped token when it starts\n' "$k" ;;
      *) printf '%s: not a recipe field (repo, variants, packages, inputs, warm)\n' "$k" ;;
    esac
  done < <(jq -r 'keys_unsorted[]' "$j")
  # Anything anywhere: agy, a login, a credential.
  while IFS= read -r s; do
    if [[ "${s,,}" =~ (^|[^a-z0-9])(agy|antigravity)([^a-z0-9]|$) ]]; then
      printf '%s: agy never goes in an image (owner rule)\n' "$s"
    elif [[ "${s,,}" =~ (^|[^a-z])(setup-token)([^a-z]|$) ]]; then
      printf '%s: no agent login goes in an image - a sandbox gets its own capped token when it starts\n' "$s"
    elif why="$(_offload_secret "$s")"; then
      printf '%s: it is %s - keys stay on the host\n' "$s" "$why"
    fi
  done < <(jq -r '[.. | strings] + [.. | objects | keys[]] | unique[]' "$j")

  if jq -e 'has("repo")' "$j" >/dev/null; then
    s="$(jq -r '.repo | if type == "string" then . else "" end' "$j")"
    if [ -z "$s" ]; then printf 'repo: a repo name\n'
    elif ! grep -qxF -- "$s" <<<"$repos"; then printf 'repo: %s is not one of the product'"'"'s repos (%s)\n' "$s" "$(paste -sd' ' <<<"$repos")"; fi
  elif [ "$(grep -c . <<<"$repos")" -gt 1 ]; then
    printf 'repo: the product has several repos (%s) - name the one whose lockfiles warm the image\n' "$(paste -sd' ' <<<"$repos")"
  fi
  if jq -e 'has("variants")' "$j" >/dev/null; then
    if jq -e '.variants | type != "array" or length == 0 or any(.[]; type != "string")' "$j" >/dev/null; then
      printf 'variants: a list of code and/or platform\n'
    else
      while IFS= read -r s; do
        case " $IMAGE_VARIANTS " in *" $s "*) ;; *) printf 'variants: %s is not a variant (code, platform)\n' "$s" ;; esac
      done < <(jq -r '.variants[]' "$j")
    fi
  fi
  if jq -e 'has("packages")' "$j" >/dev/null; then
    if jq -e '.packages | type != "array" or any(.[]; type != "string")' "$j" >/dev/null; then
      printf 'packages: a list of Debian package names\n'
    else
      while IFS= read -r s; do
        [[ "$s" =~ ^[a-z0-9][a-z0-9+.-]+$ ]] || printf 'packages: %s is not a Debian package name\n' "$s"
      done < <(jq -r '.packages[]' "$j")
    fi
  fi
  if ! jq -e '.inputs | type == "array" and length > 0 and all(.[]; type == "string")' "$j" >/dev/null; then
    printf 'inputs: a list of the lockfiles and manifests to read from the default branch\n'
  else
    while IFS= read -r s; do
      if [[ "$s" == /* || "/$s/" == */../* || -z "$s" ]]; then
        printf 'inputs: %s is not a path inside the repo\n' "$s"
      elif why="$(_image_key_place "$s")"; then
        printf 'inputs: %s is %s - keys and logins stay on the host\n' "$s" "$why"
      fi
    done < <(jq -r '.inputs[]' "$j")
  fi
  if ! jq -e '.warm | type == "array" and length > 0' "$j" >/dev/null; then
    printf 'warm: a list of stores to warm, each one of cargo, bun, npm or pip with its directory (pip: its requirements file)\n'
  else
    n="$(jq '.warm | length' "$j")"
    for ((i = 0; i < n; i++)); do
      if ! jq -e --argjson i "$i" '.warm[$i] | type == "object" and length == 1 and (.[] | type == "string")' "$j" >/dev/null; then
        printf 'warm[%s]: one kind and its directory, as - cargo: rust\n' "$i"; continue
      fi
      kind="$(jq -r --argjson i "$i" '.warm[$i] | keys[0]' "$j")"
      path="$(jq -r --argjson i "$i" '.warm[$i][]' "$j")"
      case " $IMAGE_WARM_KINDS " in *" $kind "*) ;; *) printf 'warm[%s]: %s is not a kind this builds (cargo, bun, npm, pip)\n' "$i" "$kind"; continue ;; esac
      [[ "$path" =~ ^[A-Za-z0-9._/+-]+$ && "$path" != /* && "/$path/" != */../* ]] || printf 'warm[%s]: %s is not a path inside the repo\n' "$i" "$path"
    done
  fi
}

# The repo files the recipe's inputs name on <ref> (a pattern may glob),
# one per line, sorted; fails naming a pattern that matches nothing.
_image_inputs() { # <repo dir> <ref> <json-file>
  local all pat f hit out=()
  all="$(git -C "$1" ls-tree -r --name-only "$2")" || return 1
  while IFS= read -r pat; do
    hit=0
    while IFS= read -r f; do
      # shellcheck disable=SC2053
      [[ "$f" == $pat ]] && { out+=("$f"); hit=1; }
    done <<<"$all"
    [ "$hit" = 1 ] || { printf 'inputs: %s matches no file on %s\n' "$pat" "$2" >&2; return 1; }
  done < <(jq -r '.inputs[]' "$3")
  printf '%s\n' "${out[@]}" | LC_ALL=C sort -u
}

# ── the image checks ─────────────────────────────────────────────────────────
# Run inside a built image as root with no network: agy on the PATH, and the
# places keys and agent logins live in any home.
_IMAGE_PROBE='
for b in agy antigravity; do p="$(command -v "$b" 2>/dev/null)" && echo "agy on the PATH: $p"; done
for h in /root /home/*; do
  for p in .ssh .gnupg .git-credentials .netrc .aws .kube/config .docker/config.json .npmrc .pypirc \
    .config/gh .config/gcloud .config/op .config/cel .local/share/cel .local/state/cel \
    .cargo/credentials .cargo/credentials.toml .claude/.credentials.json .claude/credentials.json \
    .pi/agent/auth.json .pi/agent/agent.db .omp/agent/auth.json .omp/agent/agent.db .codex/auth.json \
    .gemini .antigravity; do
    [ -e "$h/$p" ] && echo "a key or login: $h/$p"
  done
done
for p in /usr/local/cargo/credentials /usr/local/cargo/credentials.toml /run/secrets; do
  [ -e "$p" ] && echo "a key or login: $p"
done
exit 0'

# Why a built image carries a key, a login or agy, one line each; nothing
# when it is clean.
_image_dirty() { # <docker> <tag>
  local d="$1" tag="$2" e why envs
  # Read whole first, so an image that can't be inspected is an error, not a clean pass.
  envs="$(set -o pipefail; "$d" image inspect --format '{{json .}}' "$tag" | jq -r '.Config.Env // [] | .[]')" || return 1
  while IFS= read -r e; do
    [ -n "$e" ] || continue
    why="$(_offload_secret "$e")" && printf 'its environment holds %s (%s)\n' "$why" "${e%%=*}"
  done <<<"$envs"
  "$d" run --rm --network none --user 0 --entrypoint /bin/sh "$tag" -c "$_IMAGE_PROBE"
}

# The dependencies layer's Dockerfile, from IMG_*. Its own text is part of
# the recipe hash (_image_recipe_sha), so editing it rebuilds every image.
_image_deps_dockerfile() {
  printf '# %s, generated by cel image build from %s\n' "$IMG_DEPS" "$IMG_RECIPE_NAME"
  printf 'FROM %s\n' "$IMG_TOOLS"
  if [ -n "$IMG_PACKAGES" ]; then
    printf 'USER root\n'
    printf 'RUN apt-get update && apt-get install -y --no-install-recommends %s && rm -rf /var/lib/apt/lists/*\n' "$IMG_PACKAGES"
    printf 'USER agent\n'
  fi
  printf 'RUN --mount=type=bind,source=inputs,target=/tmp/cel-inputs sh /usr/local/lib/cel/warm.sh /tmp/cel-inputs %s\n' "$IMG_WARM"
}
_image_recipe_sha() { # <recipe file> -> sha256 of it and of the deps Dockerfile template
  { cat "$1"; declare -f _image_deps_dockerfile; } | sha256sum | cut -c1-64
}

# ── building ─────────────────────────────────────────────────────────────────
_image_inspect() { "$1" image inspect --format '{{json .}}' "$2" 2>/dev/null; } # <docker> <tag> -> its JSON, or fail

# The pinned asset of agents.yaml's <section>.<name> for this host: url,
# sha256 and member, tab-separated.
_image_pin() { # <section> <name>
  local arch
  case "$(uname -m)" in x86_64|amd64) arch=x64 ;; aarch64|arm64) arch=arm64 ;; *) return 1 ;; esac
  _yqr -er --arg s "$1" --arg n "$2" --arg a "$arch" \
    '.[$s][$n].assets[$a] | [.url, .sha256, (.member // "")] | @tsv' "$CEL_ROOT/agents.yaml"
}

# docker build, its log kept; on failure the last lines are said.
_image_docker_build() { # <docker> <tag> <log> <docker build args...>
  local d="$1" tag="$2" log="$3" rc=0
  shift 3
  DOCKER_BUILDKIT=1 "$d" build --progress=plain -t "$tag" "$@" >"$log" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    c_err "building $tag failed (exit $rc) - any image built before it stays as it was:" >&2
    tail -n 20 "$log" | sed 's/^/      /' >&2
    return 1
  fi
}

# A built image with a key, login or agy in it is removed, never kept.
_image_check_built() { # <docker> <tag>
  local dirty
  dirty="$(_image_dirty "$1" "$2")" || { c_err "cannot inspect $2 - removing it" >&2; "$1" rmi -f "$2" >/dev/null 2>&1; return 1; }
  [ -z "$dirty" ] && return 0
  c_err "$2 is refused and removed - no key, login or agy goes in an image:" >&2
  sed 's/^/      /' <<<"$dirty" >&2
  "$1" rmi -f "$2" >/dev/null 2>&1 || true
  return 1
}

_image_human_size() { numfmt --to=iec --suffix=B "${1:-0}" 2>/dev/null || printf '%sB' "${1:-0}"; }

# The two layers, in the build slot (IMG_* set by _image_build).
_image_build_layers() {
  local log ctx rc=0
  log="$(mktemp)"; ctx="$(mktemp -d)"
  _image_layers "$log" "$ctx" || rc=$?
  rm -rf "$log" "$ctx"
  return "$rc"
}
_image_layers() { # <log> <context dir>
  local log="$1" ctx="$2" t0 j f
  if j="$(_image_inspect "$IMG_D" "$IMG_TOOLS")"; then
    printf 'tools layer %s: built meanwhile - skipped\n' "$IMG_TOOLS"
  else
    printf 'tools layer %s: building - %s\n' "$IMG_TOOLS" "$IMG_TOOLS_WHY"
    t0=$SECONDS
    _image_docker_build "$IMG_D" "$IMG_TOOLS" "$log" \
      --label "cel.image=tools" --label "cel.image.variant=$IMG_VARIANT" \
      --label "cel.image.base=$IMG_BASE_ID" --label "cel.image.hash=$IMG_TOOLS_HASH" \
      "${IMG_TOOLS_ARGS[@]}" "$CEL_ROOT/docker/image-tools" || return 1
    _image_check_built "$IMG_D" "$IMG_TOOLS" || return 1
    j="$(_image_inspect "$IMG_D" "$IMG_TOOLS")" || return 1
    printf 'tools layer %s: built in %ss (%s)\n' "$IMG_TOOLS" "$((SECONDS - t0))" "$(_image_human_size "$(jq -r '.Size' <<<"$j")")"
  fi

  if j="$(_image_inspect "$IMG_D" "$IMG_DEPS")" \
    && [ "$(jq -r '.Config.Labels["cel.image.tools"] // ""' <<<"$j")" = "$IMG_TOOLS" ]; then
    printf 'dependencies layer %s: built meanwhile - skipped\n' "$IMG_DEPS"
    return 0
  fi
  printf 'dependencies layer %s: building - %s\n' "$IMG_DEPS" "$IMG_DEPS_WHY"
  mkdir -p "$ctx/inputs"
  while IFS= read -r f; do
    mkdir -p "$ctx/inputs/$(dirname "$f")"
    git -C "$IMG_REPO_DIR" show "$IMG_REF:$f" >"$ctx/inputs/$f" || return 1
  done <<<"$IMG_FILES"
  _image_deps_dockerfile >"$ctx/Dockerfile"
  t0=$SECONDS
  _image_docker_build "$IMG_D" "$IMG_DEPS" "$log" \
    --label "cel.image=dependencies" --label "cel.image.product=$IMG_PRODUCT" --label "cel.image.variant=$IMG_VARIANT" \
    --label "cel.image.tools=$IMG_TOOLS" --label "cel.image.recipe=$IMG_RECIPE_SHA" --label "cel.image.lock=$IMG_LOCK_SHA" \
    --label "cel.image.repo=$IMG_REPO" --label "cel.image.commit=$IMG_COMMIT" \
    -f "$ctx/Dockerfile" "$ctx" || return 1
  _image_check_built "$IMG_D" "$IMG_DEPS" || return 1
  j="$(_image_inspect "$IMG_D" "$IMG_DEPS")" || return 1
  printf 'dependencies layer %s: built in %ss (%s)\n' "$IMG_DEPS" "$((SECONDS - t0))" "$(_image_human_size "$(jq -r '.Size' <<<"$j")")"
}

_image_build() {
  local wsname="" product="" variant=code ws j repos problems s omp gh n k v j2 have
  while [ $# -gt 0 ]; do
    case "$1" in
      --variant|--workspace)
        [ $# -ge 2 ] || _image_fail "$1 needs a value"
        [ "$1" = --variant ] && variant="$2" || wsname="$2"
        shift 2 ;;
      -h|--help) _image_usage; return 0 ;;
      -*) _image_fail "unknown option '$1' (cel image help)" ;;
      *) [ -z "$product" ] || _image_fail "one product at a time (cel image help)"; product="$1"; shift ;;
    esac
  done
  [ -n "$product" ] || _image_fail "usage: cel image build <product> [--variant code|platform]"
  case " $IMAGE_VARIANTS " in *" $variant "*) ;; *) _image_fail "--variant is code or platform (got: $variant)" ;; esac
  ws="$(_image_wsdir "$wsname")" || exit 1
  grep -qxF -- "$product" < <(ws_product_names "$ws") \
    || _image_fail "'$product' is not a product of workspace '$(ws_name "$ws")'"
  [[ "$product" =~ ^[a-z0-9][a-z0-9._-]*$ ]] || _image_fail "'$product' cannot name a Docker image (lowercase letters, digits, . _ -)"

  IMG_RECIPE_NAME=".cel/images/$product.yaml"
  local recipe="$ws/$IMG_RECIPE_NAME"
  [ -f "$recipe" ] || _image_fail "$product has no image recipe: write $recipe (docs/agent-images.md)"
  j="$(_yaml_json "$recipe")" || _image_fail "$recipe is not YAML yq can read"
  repos="$(ws_product_repos "$ws" "$product")"
  problems="$(_image_recipe_problems "$j" "$repos")"
  if [ -n "$problems" ]; then
    printf 'cel image: %s is refused - nothing was built:\n' "$recipe" >&2
    sed 's/^/  - /' <<<"$problems" >&2
    exit 1
  fi
  if jq -e 'has("variants")' "$j" >/dev/null && ! jq -e --arg v "$variant" '.variants | index($v)' "$j" >/dev/null; then
    _image_fail "$IMG_RECIPE_NAME builds only $(jq -r '.variants | join(" and ")' "$j"), not $variant"
  fi

  IMG_PRODUCT="$product" IMG_VARIANT="$variant"
  IMG_REPO="$(jq -r '.repo // empty' "$j")"; [ -n "$IMG_REPO" ] || IMG_REPO="$repos"
  IMG_REPO_DIR="$ws/repos/$IMG_REPO"
  git -C "$IMG_REPO_DIR" rev-parse --git-dir >/dev/null 2>&1 || _image_fail "no clone of $IMG_REPO at $IMG_REPO_DIR"
  IMG_REF="$(repo_default_ref "$IMG_REPO_DIR")" || _image_fail "cannot tell $IMG_REPO's default branch (origin/HEAD)"
  IMG_COMMIT="$(git -C "$IMG_REPO_DIR" rev-parse "$IMG_REF^{commit}")"
  IMG_FILES="$(_image_inputs "$IMG_REPO_DIR" "$IMG_REF" "$j" 2>&1)" || _image_fail "$IMG_RECIPE_NAME: $IMG_FILES"
  while IFS= read -r s; do
    k="$(_image_key_place "$s")" && _image_fail "$IMG_RECIPE_NAME is refused - nothing was built: inputs: $s is $k - keys and logins stay on the host"
  done <<<"$IMG_FILES"
  IMG_PACKAGES="$(jq -r '.packages // [] | join(" ")' "$j")"
  IMG_WARM="$(jq -r '[.warm[] | to_entries[0] | "\(.key):\(.value)"] | join(" ")' "$j")"

  IMG_D="$(_sandbox_docker)" || _image_fail "no usable Docker here"
  j2="$(_image_inspect "$IMG_D" "$SANDBOX_BASE_IMAGE")" \
    || _image_fail "the sandbox base image $SANDBOX_BASE_IMAGE is missing - cel update builds it"
  IMG_BASE_ID="$(jq -r '.Id' <<<"$j2")"
  omp="$(_image_pin agents omp)" || _image_fail "agents.yaml has no omp release for $(uname -m)"
  gh="$(_image_pin base_tools gh)" || _image_fail "agents.yaml has no gh release for $(uname -m)"
  IFS=$'\t' read -r k v _ <<<"$omp"
  IMG_TOOLS_ARGS=(--build-arg "BASE=$SANDBOX_BASE_IMAGE" --build-arg "VARIANT=$variant"
    --build-arg "OMP_URL=$k" --build-arg "OMP_SHA256=$v")
  IFS=$'\t' read -r k v n <<<"$gh"
  IMG_TOOLS_ARGS+=(--build-arg "GH_URL=$k" --build-arg "GH_SHA256=$v" --build-arg "GH_MEMBER=$n")

  # The tools hash: the base image's id, every build argument and this
  # folder's files. The dependencies tag: the recipe file and the inputs'
  # paths and contents on the default branch.
  IMG_TOOLS_HASH="$( {
    printf 'base %s\n' "$IMG_BASE_ID"
    printf '%s\n' "${IMG_TOOLS_ARGS[@]}"
    (cd "$CEL_ROOT/docker/image-tools" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum)
  } | sha256sum | cut -c1-64)"
  IMG_TOOLS="cel/tools-$variant:${IMG_TOOLS_HASH:0:12}"
  IMG_RECIPE_SHA="$(_image_recipe_sha "$recipe")"
  IMG_LOCK_SHA="$(set -o pipefail
    while IFS= read -r s; do
      printf '%s\0' "$s"; git -C "$IMG_REPO_DIR" show "$IMG_REF:$s" | sha256sum || exit 1
    done <<<"$IMG_FILES" | sha256sum | cut -c1-64)" \
    || _image_fail "$IMG_RECIPE_NAME: cannot read every input on $IMG_REF - nothing was built"
  IMG_DEPS="cel/$product-$variant:${IMG_RECIPE_SHA:0:8}-${IMG_LOCK_SHA:0:8}"

  local tools_ok=0 deps_ok=0
  if _image_inspect "$IMG_D" "$IMG_TOOLS" >/dev/null; then
    tools_ok=1
    printf 'tools layer %s: current - base image, pins and docker/image-tools unchanged: skipped\n' "$IMG_TOOLS"
  else
    IMG_TOOLS_WHY="no tools layer yet for this base image ($SANDBOX_BASE_IMAGE ${IMG_BASE_ID:7:12}), these pins and docker/image-tools"
  fi
  if j2="$(_image_inspect "$IMG_D" "$IMG_DEPS")"; then
    have="$(jq -r '.Config.Labels["cel.image.tools"] // ""' <<<"$j2")"
    if [ "$have" = "$IMG_TOOLS" ]; then
      deps_ok=1
      printf 'dependencies layer %s: current - recipe, lockfiles (%s %s) and tools layer unchanged: skipped\n' "$IMG_DEPS" "$IMG_REPO" "${IMG_REF#origin/}"
    else
      IMG_DEPS_WHY="the tools layer changed (it was built on ${have:-an unlabelled image}, now $IMG_TOOLS)"
    fi
  else
    IMG_DEPS_WHY="no image yet for recipe ${IMG_RECIPE_SHA:0:8} and lockfiles ${IMG_LOCK_SHA:0:8} ($IMG_REPO ${IMG_REF#origin/} at ${IMG_COMMIT:0:12})"
  fi
  [ "$tools_ok$deps_ok" != 11 ] || return 0

  printf 'cel image: %s %s - taking the box build slot\n' "$product" "$variant"
  CEL_BUILD_SLOT_LABEL="image $product $variant" cmd_build_slot -- _image_build_layers
}
