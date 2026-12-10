#!/usr/bin/env bash
# A PREVIEW OF THIS CHECKOUT'S DASHBOARD, ON FIXTURE DATA - what a repo's
# `preview:` block runs (`cel serve preview`, docs/background-services.md), so
# a dashboard PR can be used in a browser before it lands:
#
#   tools/dash/preview.sh --host <host> --port <port> --data <dir>
#
# Serves this checkout's tools/dash/server.mjs and its committed app/dist on
# <host>:<port>, against a world of its own under <dir>/world, made afresh at
# every start from the dashboard's test fixtures (tools/dash/preview/world.mjs):
# its own registry, workspaces, inbox, review checkouts, checkpoint records
# and HOME, and stand-ins for cel, gh, herdr and rex that answer from them
# (tools/dash/preview/standin.mjs). The server runs with that environment
# alone (env -i): no key, token or path of the box reaches it, nothing it runs
# is the box's cel, and no forge is asked - so it reads nothing live, writes
# only under <dir>, and spends nothing.
#
# It never goes through `cel dash`, which stops every other dashboard it
# finds: the box's own dashboard is never touched. Node runs it, as it runs
# `cel dash` (with yq and python3, as the dashboard needs); a host that is
# not loopback also trusts the localhost forward cel serve preview adds.
set -euo pipefail

die() { printf 'tools/dash/preview.sh: %s\n' "$*" >&2; exit 2; }
host="" port="" data=""
while [ $# -gt 0 ]; do
  case "$1" in
    --host) host="${2:-}"; shift 2 ;;
    --port) port="${2:-}"; shift 2 ;;
    --data) data="${2:-}"; shift 2 ;;
    *) die "unknown argument '$1' - usage: tools/dash/preview.sh --host <host> --port <port> --data <dir>" ;;
  esac
done
[ -n "$host" ] || die "--host is required"
[[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$port" -le 65535 ] || die "--port wants a port number (got '$port')"
[ -n "$data" ] || die "--data is required"
for t in node yq python3; do command -v "$t" >/dev/null || die "$t is not on PATH - the dashboard needs it"; done

root="$(cd "${BASH_SOURCE[0]%/*}/../.." && pwd -P)"
mkdir -p "$data"
world="$(cd "$data" && pwd -P)/world"
rm -rf -- "$world"
mkdir -p "$world"

build="v$(tr -d '[:space:]' < "$root/VERSION" 2>/dev/null || printf '?') $(git -C "$root" rev-parse --short HEAD 2>/dev/null || printf 'nogit')"
commit="$(git -C "$root" rev-parse HEAD 2>/dev/null || true)"
# The node that runs it, found once with the caller's HOME: a version
# manager's shim on PATH would read the world's empty HOME as "no node
# installed" and fetch one. world.mjs writes the stand-ins with this one too.
node_bin="$(node -e 'process.stdout.write(process.execPath)')" || die "node on PATH did not run"
config="$("$node_bin" "$root/tools/dash/preview/world.mjs" "$world" "$host" "$port" "$build" "$commit")" \
  || die "could not make the fixture world under $world"

trusted=""
case "$host" in 127.*|localhost) ;; *) trusted="http://localhost:$port,http://127.0.0.1:$port" ;; esac

printf 'dashboard preview: %s on fixture data, its world %s\n' "$build" "$world"
exec env -i PATH="$world/bin:$PATH" HOME="$world/home" LANG="${LANG:-C.UTF-8}" TERM="${TERM:-dumb}" \
  CEL_ROOT="$world/root" CEL_DASH_CEL="$world/bin/cel" CEL_DASH_CONFIG="$config" \
  CEL_REGISTRY="$world/registry.yaml" CEL_INBOX_DIR="$world/inbox" CEL_REVIEW_DIR="$world/reviews" \
  CEL_DASH_STATE_DIR="$world/state" CEL_SAMPLES_FILE="$world/state/samples.jsonl" CEL_UPDATE_DIR="$world/update" \
  CEL_EFFECTS_DIR="$world/effects" CEL_CONFIG_FILE="$world/config.yaml" \
  ${trusted:+CEL_DASH_TRUSTED_ORIGINS="$trusted"} \
  "$node_bin" "$root/tools/dash/server.mjs"
