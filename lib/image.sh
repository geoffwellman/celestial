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
# CURRENT AND PREVIOUS: a new dependencies image becomes the product's
# current one only after it passes the smoke test (_image_smoke), and the
# promotion is one rename of its record (_image_record): the old current
# becomes previous, the old previous is no longer kept. `cel image rollback`
# swaps the two. Both are listed in this producer's file of the Docker
# retention contract (_image_keep_write, docs/docker-retention.md), so the
# steward's sweep never removes them; an image being built and tested is
# listed too while it is.
#
# NO KEY, LOGIN OR AGY IN ANY IMAGE (owner rules): a recipe that asks for an
# environment, build arguments, secrets, a login, a key file or agy is
# refused before anything builds, and every built image is inspected - its
# environment, and a run of it with no network looking for agy and for the
# places keys and agent logins live - and removed if any is there. The smoke
# test runs that inspection again, and never runs agy.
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
# shellcheck source=lib/box.sh
. "${BASH_SOURCE[0]%/*}/box.sh"        # the Docker image lock and keep folder

IMAGE_VARIANTS="code platform"
IMAGE_WARM_KINDS="cargo bun npm pip"

_image_usage() {
  cat <<'EOF'
cel image build <product> [--variant code|platform] [--workspace <ws>]
    build the product's tools and dependencies layers in host Docker, in the
    box's build slot, from <ws>/.cel/images/<product>.yaml (variant: code)
    - a layer already built from the same inputs is skipped, and says why;
    a new image becomes current only once it passes the smoke test, and the
    current one becomes previous
cel image rollback <product> [--variant code|platform] [--workspace <ws>]
    swap the product's current and previous images (variant: code)
(docs/agent-images.md)
EOF
}

cmd_image() {
  local verb="${1:-help}"
  [ $# -eq 0 ] || shift
  case "$verb" in
    build) _image_build "$@" ;;
    rollback) _image_rollback "$@" ;;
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
    printf 'recipe: a recipe is a map (repo, variants, packages, inputs, warm, test)\n'; return 0
  fi
  while IFS= read -r k; do
    case "$k" in
      repo|variants|packages|inputs|warm|test) ;;
      env|environment|secret|secrets|args|arg|build_args|build-args|buildargs|credentials|tokens|token|keys)
        printf '%s: keys stay on the host - a recipe has no environment, build arguments or secrets (a sandbox gets its own capped token when it starts)\n' "$k" ;;
      login|logins|auth|accounts)
        printf '%s: no agent login goes in an image - a sandbox gets its own capped token when it starts\n' "$k" ;;
      *) printf '%s: not a recipe field (repo, variants, packages, inputs, warm, test)\n' "$k" ;;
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
  if jq -e 'has("test")' "$j" >/dev/null && ! jq -e '.test | type == "string" and test("\\S")' "$j" >/dev/null; then
    printf 'test: one command line, the quick test the smoke test runs in a checkout of the default branch\n'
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

# ── the record: current and previous ─────────────────────────────────────────
# ONE RECORD PER PRODUCT AND VARIANT, <data>/cel/images/<product>/<variant>.json:
#   current    the image one-time steps start from, its facts recorded once
#              here when it was promoted (_image_facts): tag (the
#              dependencies tag it was built as), kept (the tag that keeps
#              it, named by its digest, so a rebuild under the same
#              dependencies tag never takes it away), digest (its image id),
#              tools, repo, commit (the repo SHA its inputs were read at),
#              recipe_sha256, setup_sha256 (docker/image-tools: the setup
#              scripts every image is built with), built_at, promoted_at and
#              smoke (each check, in order)
#   previous   the current before it, the same fields, or null
#   candidate  an image being built and smoke-tested now (tag, tools,
#              since), kept from the sweep while it is, or null
# Read and written only under the Docker image lock (_image_locked), whole,
# renamed into place: a crash leaves the old record or the new one, so there
# is never no current once there was one.
_image_record() { printf '%s/cel/images/%s/%s.json' "${XDG_DATA_HOME:-$HOME/.local/share}" "$1" "$2"; } # <product> <variant>
_image_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# Runs <fn> holding the lock every producer of Docker images shares with the
# steward's sweep (docs/docker-retention.md), in a subshell. Waits for it: the
# sweep holds it only while it removes.
_image_locked() { # <fn> [args...]
  local lock; lock="$(_box_docker_lock_file)"
  mkdir -p -- "${lock%/*}" && [ ! -L "$lock" ] \
    || { printf 'cel image: cannot use the Docker image lock %s\n' "$lock" >&2; return 1; }
  ( exec 9>>"$lock" || exit 1
    flock -x -w 600 9 || { printf 'cel image: the Docker image lock %s stayed held for 10 minutes\n' "$lock" >&2; exit 1; }
    "$@" )
}

_image_record_read() { # <product> <variant> -> its JSON (an empty record when there is none); fails on one it cannot read
  local f; f="$(_image_record "$1" "$2")"
  if [ ! -e "$f" ]; then
    jq -nc --arg p "$1" --arg v "$2" '{product: $p, variant: $v, current: null, previous: null, candidate: null}'
    return 0
  fi
  jq -ce --arg p "$1" --arg v "$2" 'select(type == "object" and .product == $p and .variant == $v
    and all(.current, .previous; . == null or (type == "object" and all(.tag, .kept, .digest; type == "string"))))' "$f" 2>/dev/null \
    || { printf 'cel image: the image record %s cannot be read - nothing changed\n' "$f" >&2; return 1; }
}

# The record written whole and renamed into place, then the keep file from
# every record: the new set is kept before anything the old one kept is
# let go, so a crash between the two keeps more, never less.
_image_record_put() { # <product> <variant> <json>
  local f tmp; f="$(_image_record "$1" "$2")"
  mkdir -p -- "${f%/*}" && tmp="$(mktemp "${f%/*}/.record.XXXXXX")" || return 1
  if ! jq . <<<"$3" >"$tmp" || ! mv -fT -- "$tmp" "$f"; then rm -f -- "$tmp"; return 1; fi
  _image_keep_write
}

# THIS PRODUCER'S FILE OF THE DOCKER RETENTION CONTRACT,
# <keep_dir>/cel-images.patterns, written whole from every record under the
# lock: each current and previous image (by its kept tag) and the tools
# layer it was built on, and each candidate (by its dependencies tag) with
# its tools layer. Everything else of cel/ is the steward's sweep's to remove.
_image_keep_write() {
  local dir f tmp list
  dir="$(_box_docker_keep_dir)"
  list="$(set -o pipefail
    for f in "${XDG_DATA_HOME:-$HOME/.local/share}"/cel/images/*/*.json; do
      [ -e "$f" ] || continue
      jq -r '(.current, .previous | select(. != null) | .kept, .tools), (.candidate | select(. != null) | .tag, .tools)
        | select(type == "string" and . != "")' "$f" || exit 1
    done | LC_ALL=C sort -u)" || { printf 'cel image: an image record cannot be read - the keep file was not rewritten\n' >&2; return 1; }
  mkdir -p -- "$dir" && tmp="$(mktemp "$dir/.cel-images.XXXXXX")" || return 1
  if ! { printf '# cel image (docs/agent-images.md): every product'"'"'s current and previous image, and any being built\n'
         [ -z "$list" ] || printf '%s\n' "$list"; } >"$tmp" \
     || ! mv -fT -- "$tmp" "$dir/cel-images.patterns"; then
    rm -f -- "$tmp"; return 1
  fi
}

# An image about to be built and tested is kept from the sweep (its tags are
# known before it exists); it is let go when it fails, or becomes current.
_image_admit() { # <product> <variant> <tag> <tools>   (under the lock)
  local j
  j="$(_image_record_read "$1" "$2")" || return 1
  _image_record_put "$1" "$2" "$(jq -c --arg t "$3" --arg tools "$4" --arg now "$(_image_now)" \
    '.candidate = {tag: $t, tools: $tools, since: $now}' <<<"$j")"
}
_image_unadmit() { # <product> <variant>   (under the lock)
  local j
  j="$(_image_record_read "$1" "$2")" || return 1
  _image_record_put "$1" "$2" "$(jq -c '.candidate = null' <<<"$j")"
}

# THE PROMOTION, one rename: the old current is previous, <facts> current,
# the old previous no longer kept. The kept tag goes on the image first.
_image_promote() { # <product> <variant> <facts JSON>   (under the lock)
  local j
  j="$(_image_record_read "$1" "$2")" || return 1
  "$IMG_D" tag "$(jq -r .digest <<<"$3")" "$(jq -r .kept <<<"$3")" >/dev/null \
    || { printf 'cel image: cannot tag %s - nothing changed\n' "$(jq -r .kept <<<"$3")" >&2; return 1; }
  _image_record_put "$1" "$2" "$(jq -c --argjson c "$3" '.previous = .current | .current = $c | .candidate = null' <<<"$j")"
}

# The facts of image <digest> as the record keeps them: from its own labels,
# so an image built at an earlier commit says that commit.
_image_facts() { # <digest> <smoke JSON> -> JSON
  local j
  j="$(_image_inspect "$IMG_D" "$1")" || return 1
  jq -c --arg tag "$IMG_DEPS" --arg setup "$IMG_SETUP_SHA" --arg now "$(_image_now)" --argjson smoke "$2" \
    --arg kept "cel/$IMG_PRODUCT-$IMG_VARIANT:kept-$(cut -c8-19 <<<"$1")" '
    (.Config.Labels // {}) as $l
    | {tag: $tag, kept: $kept, digest: .Id, tools: ($l["cel.image.tools"] // ""),
       repo: ($l["cel.image.repo"] // ""), commit: ($l["cel.image.commit"] // ""),
       recipe_sha256: ($l["cel.image.recipe"] // ""), setup_sha256: ($l["cel.image.setup"] // $setup),
       built_at: (.Created // null), promoted_at: $now, smoke: $smoke}' <<<"$j"
}

_image_short() { # <record entry JSON or null> -> "<tag> (<digest12>)" or "none"
  jq -r 'if . == null then "none" else "\(.tag) (\(.digest | ltrimstr("sha256:") | .[0:12]))" end' <<<"$1"
}

# ── the smoke test ───────────────────────────────────────────────────────────
# THE ONE DEFINITION OF THE CHECKS A NEW IMAGE PASSES BEFORE IT IS CURRENT,
# in order. Each but the key check runs in a container of its own of the new
# image (by its digest), with no network, as the image's own user, and the
# first that fails ends the test: what a one-time step needs must already be
# in the image.
#   start                  a container of it starts and runs a shell
#   no key, login or agy   the build's own inspection, again (_image_dirty)
#   checkout               the default branch's commit, from a git bundle
#   install                each warm: store installed offline in the checkout
#   quick test             the recipe's test, after the install
#   <cli> --version        every agent CLI the image ships (IMAGE_AGENT_CLIS);
#                          agy never, by rule (_image_smoke_clis)
#   playwright launch      platform only: Chromium launched by Playwright
# The agent CLIs the layers install: claude and pi (docker/sandbox-base), omp
# (docker/image-tools).
IMAGE_AGENT_CLIS="claude pi omp"
_image_smoke_clis() {
  local c
  for c in $IMAGE_AGENT_CLIS; do
    [[ "${c,,}" =~ (^|[^a-z0-9])(agy|antigravity)([^a-z0-9]|$) ]] || printf '%s\n' "$c"
  done
}
_image_smoke_checks() { # <variant>
  printf '%s\n' start "no key, login or agy" checkout install "quick test"
  _image_smoke_clis | sed 's/$/ --version/'
  [ "$1" != platform ] || printf 'playwright launch\n'
}

# What each check runs in its container (sh), with the smoke folder at
# /tmp/cel-smoke and CEL_REF, CEL_COMMIT, CEL_WARM and CEL_TEST set.
# shellcheck disable=SC2016 # expanded in the container
_IMAGE_SMOKE_CHECKOUT='git init -q /tmp/cel-work && git -C /tmp/cel-work fetch -q /tmp/cel-smoke/repo.bundle "$CEL_REF" && git -C /tmp/cel-work checkout -q --detach "$CEL_COMMIT" && cd /tmp/cel-work'
# shellcheck disable=SC2016
_IMAGE_SMOKE_INSTALL='for w in $CEL_WARM; do k="${w%%:*}" p="${w#*:}"; echo "install: $k $p"
  case "$k" in
    cargo) (cd "$p" && cargo fetch --locked --offline) ;;
    bun) (cd "$p" && bun install --frozen-lockfile --ignore-scripts) ;;
    npm) (cd "$p" && npm ci --offline --ignore-scripts --no-audit --no-fund) ;;
    pip) pip install --user --quiet --no-index --find-links "$HOME/.cache/cel-wheels" -r "$p" ;;
  esac || exit 1
done'
_image_smoke_script() { # <check>
  case "$1" in
    start) printf 'exit 0' ;;
    checkout) printf '%s' "$_IMAGE_SMOKE_CHECKOUT" ;;
    install) printf '%s && %s' "$_IMAGE_SMOKE_CHECKOUT" "$_IMAGE_SMOKE_INSTALL" ;;
    "quick test") printf '%s && { %s\n} && sh -c "$CEL_TEST"' "$_IMAGE_SMOKE_CHECKOUT" "$_IMAGE_SMOKE_INSTALL" ;;
    "playwright launch")
      # shellcheck disable=SC2016
      printf '%s' 'NODE_PATH="$(npm root -g)" node -e '"'"'require("playwright").chromium.launch().then((b) => b.close())'"'" ;;
    *" --version") printf 'h="$(mktemp -d)" && HOME="$h" %s --version' "${1% --version}" ;;
  esac
}

# Runs every check against image <digest>, saying each. Sets IMAGE_SMOKE (a
# JSON list: check, ok, and its first line of output or why) and, when one
# failed, IMAGE_SMOKE_FAILED ("<check>: <its last line>").
_image_smoke() { # <digest>
  local digest="$1" dir check out rc line ref
  IMAGE_SMOKE='[]' IMAGE_SMOKE_FAILED=""
  dir="$(mktemp -d)" && chmod 755 "$dir" || return 1
  ref="$(git -C "$IMG_REPO_DIR" rev-parse --symbolic-full-name "$IMG_REF")" \
    && git -C "$IMG_REPO_DIR" bundle create -q "$dir/repo.bundle" "$ref" 2>/dev/null && chmod 644 "$dir/repo.bundle" \
    || { rm -rf "$dir"; IMAGE_SMOKE_FAILED="checkout: no git bundle of $IMG_REPO's $IMG_REF could be made"; return 1; }
  while IFS= read -r check; do
    rc=0
    case "$check" in
      "no key, login or agy") out="$(_image_dirty "$IMG_D" "$digest" 2>/dev/null)" || { rc=1; out="it cannot be inspected"; }
                              [ -z "$out" ] || rc=1 ;;
      "quick test") if [ -z "$IMG_TEST" ]; then
                      IMAGE_SMOKE="$(jq -c '. + [{check: "quick test", ok: true, out: "none: the recipe names no test"}]' <<<"$IMAGE_SMOKE")"
                      printf 'smoke: quick test - none: the recipe names no test\n'
                      continue
                    fi ;&
      *) out="$("$IMG_D" run --rm --network none --label "cel.image.smoke=$check" \
               --mount "type=bind,source=$dir,target=/tmp/cel-smoke,readonly" \
               -e "CEL_REF=$ref" -e "CEL_COMMIT=$IMG_COMMIT" -e "CEL_WARM=$IMG_WARM" -e "CEL_TEST=$IMG_TEST" \
               --entrypoint /bin/sh "$digest" -c "$(_image_smoke_script "$check")" 2>&1)" || rc=$? ;;
    esac
    if [ "$rc" -ne 0 ]; then
      line="$(grep -v '^[[:space:]]*$' <<<"$out" | tail -n 1 | cut -c1-200)"
      IMAGE_SMOKE_FAILED="$check: ${line:-exit $rc}"
      IMAGE_SMOKE="$(jq -c --arg c "$check" --arg o "${line:-exit $rc}" '. + [{check: $c, ok: false, out: $o}]' <<<"$IMAGE_SMOKE")"
      printf 'smoke: %s - FAILED\n' "$check"
      rm -rf "$dir"
      return 1
    fi
    line="$(grep -v '^[[:space:]]*$' <<<"$out" | head -n 1 | cut -c1-200)"
    IMAGE_SMOKE="$(jq -c --arg c "$check" --arg o "$line" '. + [{check: $c, ok: true} + (if $o == "" then {} else {out: $o} end)]' <<<"$IMAGE_SMOKE")"
    printf 'smoke: %s - ok\n' "$check"
  done < <(_image_smoke_checks "$IMG_VARIANT")
  rm -rf "$dir"
}

# The layers, then the smoke test and the promotion, in the build slot (IMG_*
# set by _image_build). The new image is kept from the sweep while it is
# built and tested; a failure leaves current and previous exactly as they
# were, and says which check failed in one line.
_image_build_layers() {
  local log ctx rc=0 digest facts j
  _image_locked _image_admit "$IMG_PRODUCT" "$IMG_VARIANT" "$IMG_DEPS" "$IMG_TOOLS" || return 1
  log="$(mktemp)"; ctx="$(mktemp -d)"
  _image_layers "$log" "$ctx" || rc=$?
  rm -rf "$log" "$ctx"
  if [ "$rc" -eq 0 ]; then
    digest="$(_image_inspect "$IMG_D" "$IMG_DEPS" | jq -r '.Id // empty')"
    [ -n "$digest" ] || { c_err "cannot read the id of $IMG_DEPS" >&2; rc=1; }
    # Only its tools layer was missing: the image itself is current already.
    if [ "$rc" -eq 0 ] && j="$(_image_record_read "$IMG_PRODUCT" "$IMG_VARIANT")" \
      && [ "$(jq -r '.current.digest // empty' <<<"$j")" = "$digest" ]; then
      _image_locked _image_unadmit "$IMG_PRODUCT" "$IMG_VARIANT"
      return
    fi
  fi
  if [ "$rc" -eq 0 ] && ! _image_smoke "$digest"; then
    j="$(_image_record_read "$IMG_PRODUCT" "$IMG_VARIANT")" || j='{}'
    printf 'cel image: %s failed the smoke test at %s - current stays %s, previous %s\n' "$IMG_DEPS" \
      "$IMAGE_SMOKE_FAILED" "$(_image_short "$(jq -c '.current // null' <<<"$j")")" \
      "$(_image_short "$(jq -c '.previous // null' <<<"$j")")" >&2
    rc=1
  fi
  if [ "$rc" -ne 0 ]; then
    _image_locked _image_unadmit "$IMG_PRODUCT" "$IMG_VARIANT" || true
    return "$rc"
  fi
  facts="$(_image_facts "$digest" "$IMAGE_SMOKE")" || { _image_locked _image_unadmit "$IMG_PRODUCT" "$IMG_VARIANT"; return 1; }
  _image_locked _image_promote "$IMG_PRODUCT" "$IMG_VARIANT" "$facts" || return 1
  j="$(_image_record_read "$IMG_PRODUCT" "$IMG_VARIANT")" || return 1
  printf 'cel image: %s passed the smoke test (%s checks) - it is current now; previous: %s\n' \
    "$(_image_short "$(jq -c .current <<<"$j")")" "$(jq 'length' <<<"$IMAGE_SMOKE")" \
    "$(_image_short "$(jq -c .previous <<<"$j")")"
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
    --label "cel.image.repo=$IMG_REPO" --label "cel.image.commit=$IMG_COMMIT" --label "cel.image.setup=$IMG_SETUP_SHA" \
    -f "$ctx/Dockerfile" "$ctx" || return 1
  _image_check_built "$IMG_D" "$IMG_DEPS" || return 1
  j="$(_image_inspect "$IMG_D" "$IMG_DEPS")" || return 1
  printf 'dependencies layer %s: built in %ss (%s)\n' "$IMG_DEPS" "$((SECONDS - t0))" "$(_image_human_size "$(jq -r '.Size' <<<"$j")")"
}

# The product and variant a verb names, checked as `build` checks them; sets
# IMG_WS, IMG_PRODUCT and IMG_VARIANT.
_image_target() { # <verb> <args...>
  local verb="$1" wsname="" product="" variant=code
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --variant|--workspace)
        [ $# -ge 2 ] || _image_fail "$1 needs a value"
        [ "$1" = --variant ] && variant="$2" || wsname="$2"
        shift 2 ;;
      -h|--help) _image_usage; exit 0 ;;
      -*) _image_fail "unknown option '$1' (cel image help)" ;;
      *) [ -z "$product" ] || _image_fail "one product at a time (cel image help)"; product="$1"; shift ;;
    esac
  done
  [ -n "$product" ] || _image_fail "usage: cel image $verb <product> [--variant code|platform]"
  case " $IMAGE_VARIANTS " in *" $variant "*) ;; *) _image_fail "--variant is code or platform (got: $variant)" ;; esac
  IMG_WS="$(_image_wsdir "$wsname")" || exit 1
  grep -qxF -- "$product" < <(ws_product_names "$IMG_WS") \
    || _image_fail "'$product' is not a product of workspace '$(ws_name "$IMG_WS")'"
  [[ "$product" =~ ^[a-z0-9][a-z0-9._-]*$ ]] || _image_fail "'$product' cannot name a Docker image (lowercase letters, digits, . _ -)"
  IMG_PRODUCT="$product" IMG_VARIANT="$variant"
}

# ── rollback ─────────────────────────────────────────────────────────────────
# Current and previous swap, under the lock: the previous image must still be
# in Docker (it is kept from the sweep, so only a hand can have removed it),
# its kept tag put back on it if that went. A second rollback swaps back.
_image_rollback() {
  _image_target rollback "$@"
  IMG_D="$(_sandbox_docker)" || _image_fail "no usable Docker here"
  _image_locked _image_swap "$IMG_PRODUCT" "$IMG_VARIANT" || exit 1
}
_image_swap() { # <product> <variant>   (under the lock)
  local j prev name="cel/$1-$2"
  j="$(_image_record_read "$1" "$2")" || return 1
  prev="$(jq -c .previous <<<"$j")"
  if [ "$prev" = null ]; then
    printf 'cel image: %s has no previous image to roll back to - current is %s\n' "$name" "$(_image_short "$(jq -c .current <<<"$j")")" >&2
    return 1
  fi
  _image_inspect "$IMG_D" "$(jq -r .digest <<<"$prev")" >/dev/null \
    || { printf 'cel image: %s'"'"'s previous image %s is no longer in Docker - nothing changed\n' "$name" "$(_image_short "$prev")" >&2; return 1; }
  "$IMG_D" tag "$(jq -r .digest <<<"$prev")" "$(jq -r .kept <<<"$prev")" >/dev/null \
    || { printf 'cel image: cannot tag %s - nothing changed\n' "$(jq -r .kept <<<"$prev")" >&2; return 1; }
  _image_record_put "$1" "$2" "$(jq -c '.current as $c | .current = .previous | .previous = $c' <<<"$j")" || return 1
  printf 'cel image: %s rolled back - current is %s (built from %s), previous is %s\n' "$name" "$(_image_short "$prev")" \
    "$(jq -r '"\(.repo) \(.commit | .[0:12])"' <<<"$prev")" "$(_image_short "$(jq -c .current <<<"$j")")"
}

# ── build ────────────────────────────────────────────────────────────────────
_image_build() {
  local ws j repos problems s omp gh n k v j2 have product variant rec
  _image_target build "$@"
  ws="$IMG_WS" product="$IMG_PRODUCT" variant="$IMG_VARIANT"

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

  IMG_TEST="$(jq -r '.test // empty' "$j")"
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
  # The setup scripts every image is built with: docker/image-tools' files
  # (its Dockerfile and warm.sh), by name and content.
  IMG_SETUP_SHA="$(cd "$CEL_ROOT/docker/image-tools" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -c1-64)"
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
  if [ "$deps_ok" = 1 ]; then
    rec="$(_image_record_read "$product" "$variant")" || exit 1
    case "$(jq -r '.Id' <<<"$j2")" in
      "$(jq -r '.current.digest // empty' <<<"$rec")")
        printf 'cel image: %s is current\n' "$(_image_short "$(jq -c .current <<<"$rec")")"
        [ "$tools_ok" = 1 ] && return 0 ;;
      "$(jq -r '.previous.digest // empty' <<<"$rec")")
        printf 'cel image: %s is the previous image, rolled back from: a build does not make it current again (cel image rollback does) - current stays %s\n' \
          "$(_image_short "$(jq -c .previous <<<"$rec")")" "$(_image_short "$(jq -c .current <<<"$rec")")"
        return 0 ;;
    esac
  fi

  printf 'cel image: %s %s - taking the box build slot\n' "$product" "$variant"
  CEL_BUILD_SLOT_LABEL="image $product $variant" cmd_build_slot -- _image_build_layers
}
