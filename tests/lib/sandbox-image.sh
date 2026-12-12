# shellcheck shell=bash
# THE SANDBOX IMAGE THE DOCKER TESTS USE, built once and reused. Its tag names
# the content of docker/sandbox-base/ (cel-sandbox-base:prebuilt-<hash>), so a
# changed Dockerfile is a new tag and an unchanged one is never rebuilt. CI
# builds it in a step of its own before the suite (.github/workflows/ci.yml),
# so tests/sandbox-docker.test.sh only reuses it within its time limit; on a
# box the first run builds it. Labelled cel.test=true; it is never pushed.
#
#   sandbox_image_tag            the tag for this checkout's image
#   sandbox_image_build [log]    builds it unless it exists; 0 when it does
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
sandbox_image_tag() {
  local h
  h="$(cd "$CEL_ROOT/docker/sandbox-base" && find . -type f -print0 | LC_ALL=C sort -z \
    | xargs -0 sha256sum | sha256sum | cut -c1-16)"
  printf 'cel-sandbox-base:prebuilt-%s' "$h"
}

sandbox_image_build() { # [log file]
  local tag; tag="$(sandbox_image_tag)"
  docker image inspect "$tag" >/dev/null 2>&1 && return 0
  docker build -q --label cel.test=true -t "$tag" "$CEL_ROOT/docker/sandbox-base" >"${1:-/dev/null}" 2>&1
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  CEL_ROOT="$(cd "${0%/*}/../.." && pwd)"
  sandbox_image_build /dev/stderr && sandbox_image_tag
fi
