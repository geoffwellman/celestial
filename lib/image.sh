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
# ROOM: a build that would leave the disk below the box's free-space floor
# (FREE_FLOOR_GB, boxguard_build_room) is not started, before the build slot is
# taken: the current image stays in use, and a later run builds it.
#
# CURRENT AND PREVIOUS: a new dependencies image becomes the product's
# current one only after it passes the smoke test (_image_smoke), and the
# promotion is one rename of its record (_image_record): the old current
# becomes previous, and the old previous is no longer kept: its kept tag and
# dependencies tag go, and the image with them (_image_sweep), unless a
# container uses it. `cel image rollback` swaps the two. Both are listed in
# this producer's file of the Docker retention contract (_image_keep_write,
# docs/docker-retention.md), so the steward's sweep never removes them; an
# image being built and tested is listed too while its own build runs, however
# many builds run at once.
#
# STEPS START FROM THE CURRENT IMAGE AND THE STEWARD KEEPS IT CURRENT: a
# one-time step in host Docker starts from it (image_current, which the run
# engine reads through lib/pipeline.sh), and the steward's `images` step
# rebuilds an image whose lockfiles or recipe changed on the default branch
# (image_steward_tick).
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
# A PRODUCT IMAGE'S SIZE WHEN THERE IS NO CURRENT IMAGE TO MEASURE (a product's
# first image): the sandbox base is about 3 GB, and the tools layer, Chromium on
# platform and the warmed stores add the rest. A guess, named here; a build that
# replaces an image is sized by that image (its Size, docker image inspect).
IMAGE_BUILD_GB_DEFAULT=6
# cel image build's exit when the disk has no room for it (EX_TEMPFAIL: not built
# now; a later run may build it). The steward's rebuild reads it as no attempt.
IMAGE_NO_ROOM_EXIT=75

_image_usage() {
  cat <<'EOF'
cel image build <product> [--variant code|platform] [--workspace <ws>]
    build the product's tools and dependencies layers in host Docker, in the
    box's build slot, from <ws>/.cel/images/<product>.yaml (variant: code)
    - a layer already built from the same inputs is skipped, and says why;
    a new image becomes current only once it passes the smoke test, and the
    current one becomes previous; a build that would leave the disk below the
    free-space floor (FREE_FLOOR_GB, 20 GiB when unset) is not started: it says
    so, keeps the current image, and exits 75 (a later run builds it)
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
  _image_run_bounded "$d" --network none --user 0 --entrypoint /bin/sh "$tag" -c "$_IMAGE_PROBE"
}

# A docker run of an image for a check, bounded: a run still going after
# IMG_CHECK_SECS (CEL_IMAGE_SMOKE_TIMEOUT) is ended, its container, named for
# this, removed so nothing of it stays running, and it returns 124. A
# container's own exit 124 is returned as 1, so 124 always means it timed out.
# timeout says 124 when TERM ended the run and 137 when it had to KILL it 10s
# later - the usual case, since `docker run` waits on a container whose PID 1
# (`sh -c` here) ignores TERM - so either, once the time is up, is a timeout.
_image_run_bounded() { # <docker> <docker run args...>
  local d="$1" name="cel-image-check-$$-$RANDOM$RANDOM" t0=$SECONDS rc=0
  shift
  /usr/bin/timeout -k 10 "$IMG_CHECK_SECS" "$d" run --rm --name "$name" "$@" || rc=$?
  case "$rc" in
    124) [ $((SECONDS - t0)) -ge "$IMG_CHECK_SECS" ] || return 1 ;;
    137) [ $((SECONDS - t0)) -ge "$IMG_CHECK_SECS" ] || return 137 ;;
    *) return "$rc" ;;
  esac
  "$d" rm -f "$name" >/dev/null 2>&1 || true
  return 124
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
  local dirty rc=0
  dirty="$(_image_dirty "$1" "$2")" || rc=$?
  if [ "$rc" -ne 0 ]; then
    if [ "$rc" -eq 124 ]; then c_err "inspecting $2 timed out after ${IMG_CHECK_SECS}s - removing it" >&2
    else c_err "cannot inspect $2 - removing it" >&2; fi
    "$1" rmi -f "$2" >/dev/null 2>&1
    return 1
  fi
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
#   candidates every image being built and smoke-tested now, one entry per
#              build (id, tag, tools, since), each kept from the sweep until
#              its own build ends, or [] - a record from before the list,
#              with one `candidate`, is read as a list of that one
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
    jq -nc --arg p "$1" --arg v "$2" '{product: $p, variant: $v, current: null, previous: null, candidates: []}'
    return 0
  fi
  jq -ce --arg p "$1" --arg v "$2" 'select(type == "object" and .product == $p and .variant == $v
    and all(.current, .previous; . == null or (type == "object" and all(.tag, .kept, .digest; type == "string")))
    and (.candidates // [] | type == "array") and (.candidate == null or (.candidate | type == "object")))
    | .candidates = (.candidates // []) + (if .candidate == null then [] else [.candidate] end) | del(.candidate)' "$f" 2>/dev/null \
    || { printf 'cel image: the image record %s cannot be read - nothing changed\n' "$f" >&2; return 1; }
}

# The record written whole and renamed into place, then the keep file from
# every record: the new set is kept before anything the old one kept is
# let go, so a crash between the two keeps more, never less. Once the
# rename is done the change stands: a keep file that cannot be rewritten is
# said as a warning of its own, never as the change failing.
_image_record_put() { # <product> <variant> <json>
  local f tmp; f="$(_image_record "$1" "$2")"
  mkdir -p -- "${f%/*}" && tmp="$(mktemp "${f%/*}/.record.XXXXXX")" || return 1
  if ! jq . <<<"$3" >"$tmp" || ! mv -fT -- "$tmp" "$f"; then rm -f -- "$tmp"; return 1; fi
  _image_keep_write \
    || printf 'cel image: the record changed, but the sweep'"'"'s protection may be stale until the next record write (%s)\n' "$f" >&2
}

# THIS PRODUCER'S FILE OF THE DOCKER RETENTION CONTRACT,
# <keep_dir>/cel-images.patterns, written whole from every record under the
# lock: each current and previous image (by its kept tag) and the tools
# layer it was built on, and each candidate (by its dependencies tag) with
# its tools layer. Everything else of cel/ is the steward's sweep's to remove.
# Every line is a plain tag of the record's own product and variant (or of
# its variant's tools layer), never a pattern; one bad record and the old
# keep file stays, naming it. A candidate older than the bound is let go.
_image_keep_write() {
  local dir f tmp list="" rows p v
  dir="$(_box_docker_keep_dir)"
  for f in "${XDG_DATA_HOME:-$HOME/.local/share}"/cel/images/*/*.json; do
    [ -e "$f" ] || continue
    p="${f%/*}" v="${f##*/}"
    rows="$(_image_keep_lines "$f" "${p##*/}" "${v%.json}")" || return 1
    list+="$rows"$'\n'
  done
  list="$(grep -v '^$' <<<"$list" | LC_ALL=C sort -u)"
  mkdir -p -- "$dir" && tmp="$(mktemp "$dir/.cel-images.XXXXXX")" || return 1
  if ! { printf '# cel image (docs/agent-images.md): every product'"'"'s current and previous image, and any being built\n'
         [ -z "$list" ] || printf '%s\n' "$list"; } >"$tmp" \
     || ! mv -fT -- "$tmp" "$dir/cel-images.patterns"; then
    rm -f -- "$tmp"; return 1
  fi
}

# A candidate whose build began longer ago than IMG_CANDIDATE_SECS
# (CEL_IMAGE_CANDIDATE_MAX_SECS), or at no time its record says, is taken to
# have died: a killed build never lets go of its own.
_IMAGE_JQ_STALE='def stale($max): ((.since | strings | fromdateiso8601?) // 0) as $s | now - $s > $max;'
_image_say_stale() { # <record file> <tag> <since>
  printf 'cel image: %s: %s began building at %s, over %ss ago - its build is taken to have died, and it is no longer kept\n' \
    "$1" "$2" "$3" "$IMG_CANDIDATE_SECS" >&2
}

# The tags record <file> keeps, one per line, checked; fails naming the
# record and what is wrong with it.
_image_keep_lines() { # <record file> <product from its path> <variant from its path>
  local f="$1" p="$2" v="$3" rows="" why="" kind val since re='^cel/[a-z0-9._-]+:[A-Za-z0-9._-]+$'
  if [[ ! "$p" =~ ^[a-z0-9][a-z0-9._-]*$ ]] || [ "$p" = tools ]; then
    why="is under $p, which names no product's images"
  elif [[ " $IMAGE_VARIANTS " != *" $v "* ]]; then
    why="is for $v, which is not a variant (code, platform)"
  elif ! rows="$(jq -r --arg p "$p" --arg v "$v" --argjson max "$IMG_CANDIDATE_SECS" "$_IMAGE_JQ_STALE"'
      def s: if type == "string" then . else tojson end;
      def kept: "image\t\(.kept | s)", (.tools | select(. != null and . != "") | "tools\t\(s)");
      if type != "object" then "bad\tis not an image record"
      elif .product != $p or .variant != $v then "bad\tis for \(.product | s) \(.variant | s), not \($p) \($v) as its file name says"
      else (.current, .previous | select(. != null) | kept),
        ((.candidates // []) + (if .candidate == null then [] else [.candidate] end) | .[]
         | if stale($max) then "stale\t\(.tag | s)\t\(.since | s)" else (.kept = .tag | kept) end)
      end' "$f" 2>/dev/null)"; then
    why="cannot be read"
  fi
  [ -n "$why" ] || while IFS=$'\t' read -r kind val since; do
    [ -n "$kind" ] || continue
    case "$kind" in
      bad) why="$val"; break ;;
      stale) _image_say_stale "$f" "$val" "$since"; continue ;;
    esac
    if [[ ! "$val" =~ $re ]]; then why="names $val, which is not an image tag (cel/<name>:<tag>, no pattern)"; break; fi
    if [ "$kind" = image ] && [[ "$val" != "cel/$p-$v:"* ]]; then why="names $val, which is not an image of cel/$p-$v"; break; fi
    if [ "$kind" = tools ] && [[ "$val" != "cel/tools-$v:"* ]]; then why="names $val, which is not a cel/tools-$v layer"; break; fi
    printf '%s\n' "$val"
  done <<<"$rows"
  [ -z "$why" ] && return 0
  printf 'cel image: the image record %s %s - the keep file was not rewritten\n' "$f" "$why" >&2
  return 1
}

# An image about to be built and tested is kept from the sweep (its tags are
# known before it exists), as one entry of this build's own <id> among any
# other builds' of the product; it is let go when it fails, or becomes
# current, by that id alone. Entries of builds that died go here too.
_image_admit() { # <product> <variant> <id> <tag> <tools>   (under the lock)
  local j f tag since
  j="$(_image_record_read "$1" "$2")" || return 1
  f="$(_image_record "$1" "$2")"
  while IFS=$'\t' read -r tag since; do
    [ -z "$tag" ] || _image_say_stale "$f" "$tag" "$since"
  done < <(jq -r --argjson max "$IMG_CANDIDATE_SECS" "$_IMAGE_JQ_STALE"'
    .candidates[] | select(stale($max)) | [(.tag | tostring), (.since | tostring)] | @tsv' <<<"$j")
  _image_record_put "$1" "$2" "$(jq -c --argjson max "$IMG_CANDIDATE_SECS" --arg id "$3" --arg t "$4" --arg tools "$5" \
    --arg now "$(_image_now)" "$_IMAGE_JQ_STALE"'
    .candidates = [.candidates[] | select(stale($max) | not)] + [{id: $id, tag: $t, tools: $tools, since: $now}]' <<<"$j")"
}
_image_unadmit() { # <product> <variant> <id>   (under the lock)
  local j
  j="$(_image_record_read "$1" "$2")" || return 1
  _image_record_put "$1" "$2" "$(jq -c --arg id "$3" '.candidates |= map(select(.id != $id))' <<<"$j")"
}

# THE PROMOTION, one rename: the old current is previous, <facts> current,
# the old previous no longer kept, and build <id> no longer a candidate. The
# kept tag goes on the image first, and the sweep then lets the old previous go.
_image_promote() { # <product> <variant> <id> <facts JSON>   (under the lock)
  local j
  j="$(_image_record_read "$1" "$2")" || return 1
  "$IMG_D" tag "$(jq -r .digest <<<"$4")" "$(jq -r .kept <<<"$4")" >/dev/null \
    || { printf 'cel image: cannot tag %s - nothing changed\n' "$(jq -r .kept <<<"$4")" >&2; return 1; }
  _image_record_put "$1" "$2" "$(jq -c --arg id "$3" --argjson c "$4" \
    '.previous = .current | .current = $c | .candidates |= map(select(.id != $id))' <<<"$j")" || return 1
  _image_sweep "$1" "$2"
}

# THE SWEEP OF ONE PRODUCT'S AND VARIANT'S KEPT IMAGES (under the lock, after
# the record is written). A kept tag the record names, and an image the record
# names by digest, are never touched. Any other kept tag of this product and
# variant is an image no longer kept: it is untagged, and so is its
# dependencies tag when the record names no entry with that tag and the tag
# still points at the image; the image goes with its last tag. Untagging is
# never forced: a container (running or stopped) that uses the image keeps it,
# said once, and the next sweep tries again. Says what it removed and the space
# docker reports freed. Never fails its caller: a sweep that cannot finish says
# why, and removes nothing it cannot prove unused.
_image_sweep() { # <product> <variant>   (under the lock; IMG_D set)
  local p="$1" v="$2" repo="cel/$1-$2" j protected ids rows mine leftovers tag id t tid cs err
  local n=0 names="" before="" after="" measured=0 freed
  j="$(_image_record_read "$p" "$v")" || return 0
  protected="$(jq -r '[.current.tag, .current.kept, .previous.tag, .previous.kept, ((.candidates // [])[].tag)]
    | .[] | select(type == "string")' <<<"$j")" || return 0
  ids="$(jq -r '[.current.digest, .previous.digest] | .[] | select(type == "string")' <<<"$j")" || return 0
  rows="$("$IMG_D" image ls --no-trunc --format '{{.Repository}}:{{.Tag}} {{.ID}}')" \
    || { printf 'cel image: cannot list the Docker images - %s is not swept\n' "$repo" >&2; return 0; }
  mine="$(awk -v r="$repo:" 'index($1, r) == 1' <<<"$rows")"
  leftovers="$(awk -v r="$repo:" 'index($1, r) == 1 && substr($1, length(r) + 1) ~ /^kept-/' <<<"$rows")"
  while IFS=' ' read -r tag id; do
    [ -n "$tag" ] || continue
    case $'\n'"$protected"$'\n' in *$'\n'"$tag"$'\n'*) continue ;; esac
    case $'\n'"$ids"$'\n' in *$'\n'"$id"$'\n'*) continue ;; esac
    if ! cs="$("$IMG_D" ps -a -q --filter "ancestor=$id")"; then
      printf 'cel image: cannot tell whether a container uses %s - it is kept\n' "$tag" >&2; continue
    fi
    if [ -n "$cs" ]; then
      printf 'cel image: %s is kept, not removed - a container uses its image; the next promotion tries again\n' "$tag"; continue
    fi
    [ "$measured" = 1 ] || { before="$(_image_reclaimable)"; measured=1; }
    if ! err="$("$IMG_D" rmi "$tag" 2>&1 >/dev/null)"; then
      printf 'cel image: cannot remove %s: %s - it is kept\n' "$tag" "$(head -n 1 <<<"$err")" >&2; continue
    fi
    n=$((n + 1)); names+="${names:+ }$tag"
    while IFS=' ' read -r t tid; do
      [ "$tid" = "$id" ] && [ "$t" != "$tag" ] || continue
      case $'\n'"$protected"$'\n' in *$'\n'"$t"$'\n'*) continue ;; esac
      [ "$(_image_inspect "$IMG_D" "$t" | jq -r '.Id // empty')" = "$id" ] || continue
      "$IMG_D" rmi "$t" >/dev/null 2>&1 || printf 'cel image: cannot remove %s - it is kept\n' "$t" >&2
    done <<<"$mine"
  done <<<"$leftovers"
  [ "$n" -gt 0 ] || return 0
  after="$(_image_reclaimable)"
  if [ -n "$before" ] && [ -n "$after" ]; then
    freed="$(_image_human_size "$(( before > after ? before - after : 0 ))")"
  else
    freed="space not measured"
  fi
  printf 'cel image: %s: removed %d image(s) no longer current or previous (%s), freed %s\n' "$repo" "$n" "$names" "$freed"
}

# The images' reclaimable bytes docker reports, as `cel box` reads them; nothing
# when docker cannot say.
_image_reclaimable() {
  local rows
  rows="$("$IMG_D" system df --format json 2>/dev/null)" || return 0
  [ -n "$rows" ] || return 0
  _box_docker_row "$rows" Images | cut -f2
}

# THE SWEEP OF EVERY RECORD, as `cel update` runs it (lib/update.sh): each
# product's and variant's record is swept under the lock, so the kept images
# earlier promotions left behind go once. Quiet without a usable Docker; a file
# under the records folder that is not a product's image record is said and
# skipped.
image_sweep_all() {
  local f p v
  IMG_D="$(_sandbox_docker)" || return 0
  for f in "${XDG_DATA_HOME:-$HOME/.local/share}"/cel/images/*/*.json; do
    [ -e "$f" ] || continue
    p="${f%/*}"; p="${p##*/}"
    v="${f##*/}"; v="${v%.json}"
    if [[ ! "$p" =~ ^[a-z0-9][a-z0-9._-]*$ ]] || [ "$p" = tools ] || [[ " $IMAGE_VARIANTS " != *" $v "* ]]; then
      printf 'cel image: %s is not a product image record - not swept\n' "$f" >&2; continue
    fi
    _image_locked _image_sweep "$p" "$v" || true
  done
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

# THE IMAGE A ONE-TIME STEP STARTS FROM (docs/agent-images.md "Steps start
# from it"; lib/pipeline.sh pipeline_image): <product>'s current image of
# <variant>, as its record keeps it - its tag, digest, repo, commit and
# setup_sha256 - as one JSON object; nothing when it has none. Read without
# the lock: a promotion is one rename, so this reads the old record or the
# new one, never half of either.
image_current() { # <product> <variant>
  local j
  j="$(_image_record_read "$1" "$2")" || return 1
  jq -c '.current // empty | {tag, digest, repo, commit, setup_sha256}' <<<"$j"
}

# ── the smoke test ───────────────────────────────────────────────────────────
# THE ONE DEFINITION OF THE CHECKS A NEW IMAGE PASSES BEFORE IT IS CURRENT,
# in order. Each but the key check runs in a container of its own of the new
# image (by its digest), with no network, as the image's own user, and the
# first that fails ends the test: what a one-time step needs must already be
# in the image. A check's container still running after
# CEL_IMAGE_SMOKE_TIMEOUT seconds (600) fails it as timed out, and is removed.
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
      "no key, login or agy") out="$(_image_dirty "$IMG_D" "$digest" 2>/dev/null)" || rc=$?
                              if [ "$rc" -eq 124 ]; then out="timed out after ${IMG_CHECK_SECS}s"
                              elif [ "$rc" -ne 0 ]; then out="it cannot be inspected"
                              elif [ -n "$out" ]; then rc=1; fi ;;
      "quick test") if [ -z "$IMG_TEST" ]; then
                      IMAGE_SMOKE="$(jq -c '. + [{check: "quick test", ok: true, out: "none: the recipe names no test"}]' <<<"$IMAGE_SMOKE")"
                      printf 'smoke: quick test - none: the recipe names no test\n'
                      continue
                    fi ;&
      *) out="$(_image_run_bounded "$IMG_D" --network none --label "cel.image.smoke=$check" \
               --mount "type=bind,source=$dir,target=/tmp/cel-smoke,readonly" \
               -e "CEL_REF=$ref" -e "CEL_COMMIT=$IMG_COMMIT" -e "CEL_WARM=$IMG_WARM" -e "CEL_TEST=$IMG_TEST" \
               --entrypoint /bin/sh "$digest" -c "$(_image_smoke_script "$check")" 2>&1)" || rc=$?
         [ "$rc" -ne 124 ] || out="timed out after ${IMG_CHECK_SECS}s" ;;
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
# built and tested, as this build's own candidate (IMG_BUILD_ID); a failure
# leaves current and previous exactly as they were, and says which check
# failed in one line.
_image_build_layers() {
  local log ctx rc=0 digest facts j
  IMG_BUILD_ID="$(date -u +%s)-$$-$RANDOM$RANDOM"
  _image_locked _image_admit "$IMG_PRODUCT" "$IMG_VARIANT" "$IMG_BUILD_ID" "$IMG_DEPS" "$IMG_TOOLS" || return 1
  log="$(mktemp)"; ctx="$(mktemp -d)"
  _image_layers "$log" "$ctx" || rc=$?
  rm -rf "$log" "$ctx"
  if [ "$rc" -eq 0 ]; then
    digest="$(_image_inspect "$IMG_D" "$IMG_DEPS" | jq -r '.Id // empty')"
    [ -n "$digest" ] || { c_err "cannot read the id of $IMG_DEPS" >&2; rc=1; }
    # Only its tools layer was missing: the image itself is current already.
    if [ "$rc" -eq 0 ] && j="$(_image_record_read "$IMG_PRODUCT" "$IMG_VARIANT")" \
      && [ "$(jq -r '.current.digest // empty' <<<"$j")" = "$digest" ]; then
      _image_locked _image_unadmit "$IMG_PRODUCT" "$IMG_VARIANT" "$IMG_BUILD_ID"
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
    _image_locked _image_unadmit "$IMG_PRODUCT" "$IMG_VARIANT" "$IMG_BUILD_ID" || true
    return "$rc"
  fi
  facts="$(_image_facts "$digest" "$IMAGE_SMOKE")" \
    && _image_locked _image_promote "$IMG_PRODUCT" "$IMG_VARIANT" "$IMG_BUILD_ID" "$facts" \
    || { _image_locked _image_unadmit "$IMG_PRODUCT" "$IMG_VARIANT" "$IMG_BUILD_ID"; return 1; }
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
  # cel/tools-<variant> is both a product `tools`'s image and the shared tools layer.
  [ "$product" != tools ] || _image_fail "'tools' cannot name a product's images: cel/tools-<variant> is the shared tools layer"
  IMG_PRODUCT="$product" IMG_VARIANT="$variant"
  IMG_CHECK_SECS="$(_image_secs CEL_IMAGE_SMOKE_TIMEOUT 600)" || exit 1
  IMG_CANDIDATE_SECS="$(_image_secs CEL_IMAGE_CANDIDATE_MAX_SECS 86400)" || exit 1
}

# A whole number of seconds from env <name>, or <default> when it is unset.
_image_secs() { # <name> <default>
  local s="${!1:-$2}"
  [[ "$s" =~ ^[1-9][0-9]*$ ]] || { printf 'cel image: %s is a whole number of seconds (got: %s)\n' "$1" "$s" >&2; return 1; }
  printf '%s' "$s"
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

# ── the steward's rebuild ────────────────────────────────────────────────────
# A LOCKFILE CHANGE REBUILDS THE IMAGE (docs/agent-images.md "The steward
# rebuilds it"; the steward's `images` step, each tick). For every product
# image that is current (its record has one) and whose recipe is in its
# workspace, the default branch of the recipe's repo is fetched into its
# clone, and when the dependencies tag that branch makes is no longer the
# current image's - a lockfile, a manifest the recipe names, or the recipe
# itself changed - `cel image build` is started for it, detached from the
# tick: the build slot, the smoke test and the promotion are the build's own,
# and a failure leaves current as it was. ONCE PER TAG: what was started is
# kept in <variant>.rebuild beside the record (the tag, the commit and when
# it landed, when the change was seen, the build's log and exit file), so a
# build that failed is not started again each tick - the next change, a new
# tag, is; `cel image build` by hand always builds. A product's first image
# is a person's to build. Each start is said, and later, once, how it ended:
# current, with how long the change took to be seen and the build to promote
# it (the timing a real host's steward cycle and build give), or not, with
# the build's last line.
# A rebuild the disk has no room for is not started and not marked: the next tick
# checks again (said once per tag), so it is built once there is room.
image_steward_tick() {
  local ws wsdir recipe product variant rec
  IMG_CANDIDATE_SECS="$(_image_secs CEL_IMAGE_CANDIDATE_MAX_SECS 86400)" || return 0
  for ws in $(registry_names 2>/dev/null); do
    wsdir="$(registry_path "$ws" 2>/dev/null)" && [ -n "$wsdir" ] || continue
    for recipe in "$wsdir"/.cel/images/*.yaml; do
      [ -f "$recipe" ] || continue
      product="${recipe##*/}"
      product="${product%.yaml}"
      for variant in $IMAGE_VARIANTS; do
        rec="$(_image_record_read "$product" "$variant")" || continue
        [ -n "$(jq -r '.current.tag // empty' <<<"$rec")" ] || continue
        _image_rebuild "$ws" "$wsdir" "$product" "$variant" "$rec"
      done
    done
  done
  return 0
}

_image_rebuild_mark() { local f; f="$(_image_record "$1" "$2")"; printf '%s.rebuild' "${f%.json}"; } # <product> <variant>
_image_mark_put() { # <mark file> <jq filter> [jq args...] - the mark rewritten whole
  local f="$1" m tmp; shift
  m="$(jq -c 'if type == "object" then . else {} end' "$f" 2>/dev/null)" || m='{}'
  [ -n "$m" ] || m='{}'
  mkdir -p -- "${f%/*}" && tmp="$(mktemp "${f%/*}/.rebuild.XXXXXX")" || return 1
  jq -c "$@" <<<"$m" >"$tmp" && mv -fT -- "$tmp" "$f" || { rm -f -- "$tmp"; return 1; }
}

# One product image's rebuild, for the tick: how the last one it started
# ended (said once), then the default branch fetched and compared.
_image_rebuild() { # <ws> <wsdir> <product> <variant> <record JSON>
  local ws="$1" wsdir="$2" p="$3" v="$4" rec="$5" mark cur m tag code out dir ref want repo commit landed now log exitf what room
  mark="$(_image_rebuild_mark "$p" "$v")"
  cur="$(jq -r .current.tag <<<"$rec")"
  now="$(date +%s)"
  if m="$(jq -ce 'select(type == "object" and (.tag | type == "string") and .said != true)' "$mark" 2>/dev/null)"; then
    tag="$(jq -r .tag <<<"$m")"
    code="$(cat -- "$(jq -r '.exit // ""' <<<"$m")" 2>/dev/null)" || code=""
    if [ "$tag" = "$cur" ]; then
      local seen promoted
      seen="$(jq -r '.seen' <<<"$m")"
      promoted="$(jq -r '.current.promoted_at | fromdateiso8601? // empty' <<<"$rec")"
      printf 'image: %s %s: %s is current - promoted %ss after the change landed (%ss to be seen, %ss to build, smoke-test and promote)\n' \
        "$p" "$v" "$(_image_short "$(jq -c .current <<<"$rec")")" "$(( ${promoted:-$now} - $(jq -r .landed <<<"$m") ))" \
        "$(( seen - $(jq -r .landed <<<"$m") ))" "$(( ${promoted:-$now} - seen ))"
      _image_mark_put "$mark" '.said = true' || true
    elif [ "$code" = "$IMAGE_NO_ROOM_EXIT" ]; then
      # It found no room when it started (the disk filled after this tick checked
      # it): not an attempt, so the next tick plans it again. Only what made it a
      # started rebuild goes; the notes the mark holds (said once) stay.
      _image_mark_put "$mark" 'del(.tag, .commit, .landed, .seen, .log, .exit, .said)' || true
    elif [ -n "$code" ]; then
      printf 'image: %s %s: the rebuild as %s ended (exit %s) and it is not current: %s - current stays %s (its log: %s)\n' \
        "$p" "$v" "$tag" "$code" "$(grep -v '^$' "$(jq -r '.log // ""' <<<"$m")" 2>/dev/null | tail -n 1)" "$cur" "$(jq -r '.log // ""' <<<"$m")"
      _image_mark_put "$mark" '.said = true' || true
    elif [ -z "$(jq -r '.exit // empty' <<<"$m")" ] && ! jq -e --arg t "$tag" --argjson max "$IMG_CANDIDATE_SECS" "$_IMAGE_JQ_STALE"'
        any(.candidates[]; .tag == $t and (stale($max) | not))' <<<"$rec" >/dev/null; then
      printf 'image: %s %s: the build of %s started by hand has ended and it is not current - current stays %s (cel image build %s --variant %s says why)\n' \
        "$p" "$v" "$tag" "$cur" "$p" "$v"
      _image_mark_put "$mark" '.said = true' || true
    fi
  fi
  if ! out="$( (IMG_WS="$wsdir"; IMG_PRODUCT="$p"; IMG_VARIANT="$v"
               _image_plan_recipe && printf '%s\t%s' "$IMG_REPO_DIR" "$IMG_REF") 2>&1)"; then
    _image_rebuild_cannot "$mark" "$p" "$v" "$out"; return 0
  fi
  IFS=$'\t' read -r dir ref <<<"$out"
  if timeout 60 git -C "$dir" fetch -q origin "+refs/heads/${ref#origin/}:refs/remotes/$ref" </dev/null >/dev/null 2>&1; then
    [ "$(jq -r '.unfetched // empty' "$mark" 2>/dev/null)" != true ] || _image_mark_put "$mark" 'del(.unfetched)' || true
  elif [ "$(jq -r '.unfetched // empty' "$mark" 2>/dev/null)" != true ]; then
    printf 'image: %s %s: %s could not be fetched from its origin - its default branch is read as last fetched (said once until a fetch works)\n' "$p" "$v" "$dir"
    _image_mark_put "$mark" '.unfetched = true' || true
  fi
  if ! out="$( (IMG_WS="$wsdir"; IMG_PRODUCT="$p"; IMG_VARIANT="$v"
               _image_plan_recipe && _image_plan_inputs \
                 && printf '%s\t%s\t%s\t%s' "$IMG_DEPS" "$IMG_REPO" "$IMG_COMMIT" "$(git -C "$IMG_REPO_DIR" log -1 --format=%ct "$IMG_COMMIT")") 2>&1)"; then
    _image_rebuild_cannot "$mark" "$p" "$v" "$out"; return 0
  fi
  IFS=$'\t' read -r want repo commit landed <<<"$out"
  [ -z "$(jq -r '.cannot // empty' "$mark" 2>/dev/null)" ] || _image_mark_put "$mark" 'del(.cannot)' || true
  [ "$want" != "$cur" ] || return 0
  [ "$(jq -r '.tag // empty' "$mark" 2>/dev/null)" != "$want" ] || return 0
  # <recipe8>-<lock8>: which half moved
  local had="${cur##*:}" has="${want##*:}"
  if [ "${had%-*}" = "${has%-*}" ]; then what="its lockfiles changed"
  elif [ "${had#*-}" = "${has#*-}" ]; then what="its recipe changed"
  else what="its recipe and lockfiles changed"; fi
  log="${mark%.rebuild}.build.log" exitf="${mark%.rebuild}.build.exit"
  # A build of that tag already running (by hand) is not started twice: its
  # end is said as this one's would be.
  if jq -e --arg t "$want" --argjson max "$IMG_CANDIDATE_SECS" "$_IMAGE_JQ_STALE"'
      any(.candidates[]; .tag == $t and (stale($max) | not))' <<<"$rec" >/dev/null; then
    _image_mark_put "$mark" --arg t "$want" --arg c "$commit" --argjson l "${landed:-$now}" --argjson s "$now" \
      '{tag: $t, commit: $c, landed: $l, seen: $s}' || true
    printf 'image: %s %s: %s on %s at %s (%s -> %s): a build of it is already running\n' "$p" "$v" "$what" "$repo" "${commit:0:12}" "$cur" "$want"
    return 0
  fi
  # NO ROOM FOR IT: not started and not marked, so the next tick checks again; the
  # build checks the same way when it starts (_image_room). Said once per tag.
  if ! room="$(_image_room "$rec")"; then
    [ "$(jq -r '.deferred // empty' "$mark" 2>/dev/null)" = "$want" ] || {
      printf 'image: %s %s: %s on %s at %s (%s -> %s) is not rebuilt now - %s; the next tick tries again\n' \
        "$p" "$v" "$what" "$repo" "${commit:0:12}" "$cur" "$want" "$room"
      _image_mark_put "$mark" --arg t "$want" '.deferred = $t' || true
    }
    return 0
  fi
  rm -f -- "$exitf"
  if ! _image_rebuild_start "$ws" "$p" "$v" "$log" "$exitf" "$want"; then
    printf 'image: %s %s: %s on %s at %s (%s -> %s), but its rebuild could not be started - the next tick tries again (cel image build %s --variant %s)\n' \
      "$p" "$v" "$what" "$repo" "${commit:0:12}" "$cur" "$want" "$p" "$v"
    return 0
  fi
  _image_mark_put "$mark" --arg t "$want" --arg c "$commit" --argjson l "${landed:-$now}" --argjson s "$now" --arg log "$log" --arg e "$exitf" \
    '{tag: $t, commit: $c, landed: $l, seen: $s, log: $log, exit: $e}' || true
  printf 'image: %s %s: %s on %s at %s (%s -> %s): rebuilding it - cel image build %s --variant %s, its log %s\n' \
    "$p" "$v" "$what" "$repo" "${commit:0:12}" "$cur" "$want" "$p" "$v" "$log"
}

# Why a rebuild cannot even be planned (its recipe refused, its clone gone),
# said once per reason.
_image_rebuild_cannot() { # <mark> <product> <variant> <why>
  local why; why="$(tr '\n' ' ' <<<"$4" | sed 's/  */ /g; s/ $//')"
  [ "$(jq -r '.cannot // empty' "$1" 2>/dev/null)" != "$why" ] || return 0
  printf 'image: %s %s: not rebuilt - %s\n' "$2" "$3" "$why"
  _image_mark_put "$1" --arg w "$why" '.cannot = $w' || true
}

# `cel image build` started for the rebuild, detached from the tick (a
# oneshot unit, whose end would end it): a transient user unit of its own
# where there is a user manager, else a session of its own; under the suite
# always the latter. Its output goes to <log>, its exit code to <exit> once
# it ends. A unit of this image still running (an earlier rebuild) is left
# to end: this one is not started, and the next tick tries again.
_image_rebuild_start() { # <ws> <product> <variant> <log> <exit> <tag>
  local ws="$1" p="$2" v="$3" log="$4" exitf="$5" bash_bin unit="cel-image-build-$2-$3" k
  bash_bin="$(command -v bash)" || return 1
  printf '\n== %s steward: %s changed - rebuilding ==\n' "$(_image_now)" "$6" >>"$log" || return 1
  # shellcheck disable=SC2016 # expanded by the bash it starts
  local -a run=("$bash_bin" -c 'r=0; "$0" image build "$1" --variant "$2" --workspace "$3" || r=$?
    printf "%s\n" "$r" >"$4.tmp" && mv -f "$4.tmp" "$4"' "$CEL_ROOT/bin/cel" "$p" "$v" "$ws" "$exitf")
  if ! cel_under_suite && have systemd-run && systemctl --user show-environment >/dev/null 2>&1; then
    systemctl --user is-active --quiet "$unit.service" 2>/dev/null && return 1
    local -a envs=()
    for k in PATH HOME CEL_ROOT CEL_REGISTRY XDG_DATA_HOME XDG_STATE_HOME XDG_CONFIG_HOME XDG_CACHE_HOME XDG_RUNTIME_DIR; do
      [ -z "${!k:-}" ] || envs+=(--setenv="$k=${!k}")
    done
    systemd-run --user --quiet --collect --unit "$unit" "${envs[@]}" \
      -p StandardOutput="append:$log" -p StandardError="append:$log" "${run[@]}" >/dev/null 2>&1
    return
  fi
  setsid "${run[@]}" >>"$log" 2>&1 </dev/null &
}

# ── build ────────────────────────────────────────────────────────────────────
# THE PLAN, in two parts the steward's rebuild runs with a fetch between
# (image_steward_tick): the recipe of IMG_PRODUCT in IMG_WS, checked, and
# the clone and default branch its inputs are read from; then those inputs
# on that branch and the dependencies tag they make. No Docker is asked.
_image_plan_recipe() {
  local j repos problems s
  IMG_RECIPE_NAME=".cel/images/$IMG_PRODUCT.yaml"
  IMG_RECIPE="$IMG_WS/$IMG_RECIPE_NAME"
  [ -f "$IMG_RECIPE" ] || _image_fail "$IMG_PRODUCT has no image recipe: write $IMG_RECIPE (docs/agent-images.md)"
  # THE RECIPE IS READ THROUGH ITS DESCRIPTOR (_yaml_pin), and every later read of it in this process takes
  # /dev/fd/N: the text stays whole however often gc runs in the meantime. The descriptor is closed when the
  # next recipe is planned, and at exit.
  _yaml_pin _yaml_json "$IMG_RECIPE" || _image_fail "$IMG_RECIPE is not YAML yq can read"
  [ -z "${IMG_RECIPE_FD:-}" ] || exec {IMG_RECIPE_FD}<&-
  IMG_RECIPE_FD="$_YAML_PIN_FD"
  j="/dev/fd/$IMG_RECIPE_FD"
  repos="$(ws_product_repos "$IMG_WS" "$IMG_PRODUCT")"
  problems="$(_image_recipe_problems "$j" "$repos")"
  if [ -n "$problems" ]; then
    printf 'cel image: %s is refused - nothing was built:\n' "$IMG_RECIPE" >&2
    sed 's/^/  - /' <<<"$problems" >&2
    exit 1
  fi
  if jq -e 'has("variants")' "$j" >/dev/null && ! jq -e --arg v "$IMG_VARIANT" '.variants | index($v)' "$j" >/dev/null; then
    _image_fail "$IMG_RECIPE_NAME builds only $(jq -r '.variants | join(" and ")' "$j"), not $IMG_VARIANT"
  fi
  IMG_RECIPE_JSON="$j"
  IMG_TEST="$(jq -r '.test // empty' "$j")"
  IMG_REPO="$(jq -r '.repo // empty' "$j")"; [ -n "$IMG_REPO" ] || IMG_REPO="$repos"
  IMG_REPO_DIR="$IMG_WS/repos/$IMG_REPO"
  git -C "$IMG_REPO_DIR" rev-parse --git-dir >/dev/null 2>&1 || _image_fail "no clone of $IMG_REPO at $IMG_REPO_DIR"
  IMG_REF="$(repo_default_ref "$IMG_REPO_DIR")" || _image_fail "cannot tell $IMG_REPO's default branch (origin/HEAD)"
  IMG_PACKAGES="$(jq -r '.packages // [] | join(" ")' "$j")"
  IMG_WARM="$(jq -r '[.warm[] | to_entries[0] | "\(.key):\(.value)"] | join(" ")' "$j")"
}
_image_plan_inputs() {
  local s k
  IMG_COMMIT="$(git -C "$IMG_REPO_DIR" rev-parse "$IMG_REF^{commit}")"
  IMG_FILES="$(_image_inputs "$IMG_REPO_DIR" "$IMG_REF" "$IMG_RECIPE_JSON" 2>&1)" || _image_fail "$IMG_RECIPE_NAME: $IMG_FILES"
  while IFS= read -r s; do
    k="$(_image_key_place "$s")" && _image_fail "$IMG_RECIPE_NAME is refused - nothing was built: inputs: $s is $k - keys and logins stay on the host"
  done <<<"$IMG_FILES"
  # The dependencies tag: the recipe file and the inputs' paths and
  # contents on the default branch.
  IMG_RECIPE_SHA="$(_image_recipe_sha "$IMG_RECIPE")"
  # The setup scripts every image is built with: docker/image-tools' files
  # (its Dockerfile and warm.sh), by name and content.
  IMG_SETUP_SHA="$(cd "$CEL_ROOT/docker/image-tools" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -c1-64)"
  IMG_LOCK_SHA="$(set -o pipefail
    while IFS= read -r s; do
      printf '%s\0' "$s"; git -C "$IMG_REPO_DIR" show "$IMG_REF:$s" | sha256sum || exit 1
    done <<<"$IMG_FILES" | sha256sum | cut -c1-64)" \
    || _image_fail "$IMG_RECIPE_NAME: cannot read every input on $IMG_REF - nothing was built"
  IMG_DEPS="cel/$IMG_PRODUCT-$IMG_VARIANT:${IMG_RECIPE_SHA:0:8}-${IMG_LOCK_SHA:0:8}"
}

# THE ROOM CHECK FOR A PRODUCT'S BUILD (boxguard_build_room): the size it takes is
# the current image's, the image it replaces, else IMAGE_BUILD_GB_DEFAULT.
# <record JSON> -> as boxguard_build_room says it.
_image_room() {
  local d
  d="$(_sandbox_docker)" || d=""
  boxguard_build_room "$(image_build_bytes "$d" "$(jq -r '.current.digest // empty' <<<"$1")" "$IMAGE_BUILD_GB_DEFAULT")"
}

_image_build() {
  local j2 omp gh n k v have product variant rec room kept
  _image_target build "$@"
  product="$IMG_PRODUCT" variant="$IMG_VARIANT"
  _image_plan_recipe
  _image_plan_inputs

  IMG_D="$(_sandbox_docker)" || _image_fail "no usable Docker here"
  # A base the floor held back (sandbox_image_room) is a skip for room, as this
  # build's own: the room line and IMAGE_NO_ROOM_EXIT, never "run cel update",
  # which will not build it either until there is room.
  if ! j2="$(_image_inspect "$IMG_D" "$SANDBOX_BASE_IMAGE")"; then
    room="$(sandbox_image_room)" && _image_fail "the sandbox base image $SANDBOX_BASE_IMAGE is missing - cel update builds it"
    rec="$(_image_record_read "$product" "$variant")" || exit 1
    kept="no image is current yet"
    [ -z "$(jq -r '.current.digest // empty' <<<"$rec")" ] || kept="current stays $(_image_short "$(jq -c .current <<<"$rec")")"
    printf 'cel image: %s %s not built - the sandbox base image %s is not built either: %s; %s; once there is room, cel update builds the base and a later run builds this\n' \
      "$product" "$variant" "$SANDBOX_BASE_IMAGE" "$room" "$kept"
    return "$IMAGE_NO_ROOM_EXIT"
  fi
  IMG_BASE_ID="$(jq -r '.Id' <<<"$j2")"
  omp="$(_image_pin agents omp)" || _image_fail "agents.yaml has no omp release for $(uname -m)"
  gh="$(_image_pin base_tools gh)" || _image_fail "agents.yaml has no gh release for $(uname -m)"
  IFS=$'\t' read -r k v _ <<<"$omp"
  IMG_TOOLS_ARGS=(--build-arg "BASE=$SANDBOX_BASE_IMAGE" --build-arg "VARIANT=$variant"
    --build-arg "OMP_URL=$k" --build-arg "OMP_SHA256=$v")
  IFS=$'\t' read -r k v n <<<"$gh"
  IMG_TOOLS_ARGS+=(--build-arg "GH_URL=$k" --build-arg "GH_SHA256=$v" --build-arg "GH_MEMBER=$n")

  # The tools hash: the base image's id, every build argument and this
  # folder's files.
  IMG_TOOLS_HASH="$( {
    printf 'base %s\n' "$IMG_BASE_ID"
    printf '%s\n' "${IMG_TOOLS_ARGS[@]}"
    (cd "$CEL_ROOT/docker/image-tools" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum)
  } | sha256sum | cut -c1-64)"
  IMG_TOOLS="cel/tools-$variant:${IMG_TOOLS_HASH:0:12}"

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
  rec="$(_image_record_read "$product" "$variant")" || exit 1
  if [ "$deps_ok" = 1 ]; then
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

  # THE ROOM CHECK, before the build slot is taken: a build that would leave the
  # disk below the floor is not started, and the current image stays in use (a
  # later run builds it). With both layers present nothing is built, only the
  # candidate's smoke test and promotion, which add almost no disk: no check then.
  if [ "$tools_ok" = 0 ] || [ "$deps_ok" = 0 ]; then
    if ! room="$(_image_room "$rec")"; then
      kept="no image is current yet"
      [ -z "$(jq -r '.current.digest // empty' <<<"$rec")" ] || kept="current stays $(_image_short "$(jq -c .current <<<"$rec")")"
      printf 'cel image: %s %s not built - %s; %s, a later run builds it\n' "$product" "$variant" "$room" "$kept"
      return "$IMAGE_NO_ROOM_EXIT"
    fi
  fi
  printf 'cel image: %s %s - taking the box build slot\n' "$product" "$variant"
  CEL_BUILD_SLOT_LABEL="image $product $variant" cmd_build_slot -- _image_build_layers
}
