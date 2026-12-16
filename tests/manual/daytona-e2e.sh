#!/usr/bin/env bash
# THE LIVE DAYTONA END-TO-END TEST. MANUAL, AND IT SPENDS MONEY: never run by
# the gate (tests/run.sh runs tests/*.test.sh only). Run it on the box whose
# lifecycle key file holds DAYTONA_API_KEY, only with the owner's go. Its sandbox is
# made on v0 (CEL_SANDBOX_DAYTONA_API=v0, below): that key reaches v2 too.
#
#   bash tests/manual/daytona-e2e.sh [--max-usd N] [--ttl MIN] [--snapshot NAME]
#
# --max-usd (default 20, the owner's test budget) is enforced BEFORE anything
# is made: the run's worst case - the snapshot's size (one of daytona.io's
# own, `--snapshot`, default daytona-small, read with the read-only
# `cel sandbox provider-check`) at the published prices for its whole --ttl
# (default 30 minutes), doubled for margin - must fit under it; the spend is
# checked against it again before the sandbox goes.
# It needs the lifecycle unit running this build (it holds the sandbox's
# model link) and the model proxy up. Then it:
#   1. creates one sandbox (daytona, owner daytona-e2e, a job, a one-request
#      model token);
#   1b. checks that its model link comes up and that, from inside, the proxy
#      answers through it (401 without a token), and that package managers work on the org's normal network:
#      `npm view left-pad version`, `pip download --no-deps six` and
#      `git ls-remote https://github.com/git/git HEAD`, each only when the
#      image has the tool (an absent one is said, not failed);
#   2. runs a job in it: a git bundle of a scratch repository goes in, is
#      cloned, a commit is made on a branch and bundled to /cel/out/branch.bundle;
#   3. collects that branch back through every bundle check;
#   4. books its cost and destroys it (the reaper does);
#   5. checks the reaper is clean for owner daytona-e2e: the receipt
#      destroyed, no live daytona sandbox of that owner recorded, no unknown
#      one labelled with that owner at Daytona, no reaper errors.
# Whatever fails, the sandbox is handed to the reaper on the way out.
set -euo pipefail
# The owner's one key reaches v2 too: this proof is of v0, so it pins new sandboxes there.
export CEL_SANDBOX_DAYTONA_API=v0

max_usd=20 ttl=30 snapshot=daytona-small
while [ $# -gt 0 ]; do
  case "$1" in
    --max-usd) max_usd="$2"; shift 2 ;;
    --ttl) ttl="$2"; shift 2 ;;
    --snapshot) snapshot="$2"; shift 2 ;;
    -h|--help) sed -n '2,28p' "$0"; exit 0 ;;
    *) echo "daytona-e2e: unknown argument $1" >&2; exit 2 ;;
  esac
done
root="$(cd "$(dirname "$0")/../.." && pwd)"
cel() { "$root/bin/cel" "$@"; }
say() { printf 'daytona-e2e: %s\n' "$*" >&2; }
die() { say "FAIL: $*"; exit 1; }

# --- the cap, before anything is made -------------------------------------
# The snapshot's size, from Daytona: vCPUs, GiB of memory and of disk.
size="$(cel sandbox provider-check --provider daytona | jq -c --arg s "$snapshot" '.snapshots.general[] | select(.name == $s)')" \
  || die "provider-check failed"
[ -n "$size" ] || die "daytona has no snapshot of its own named $snapshot"
cpu="$(jq -r .cpu <<<"$size")" mem="$(jq -r .mem <<<"$size")" disk="$(jq -r .disk <<<"$size")"
for n in "$cpu" "$mem" "$disk"; do
  [[ "$n" =~ ^[0-9]+(\.[0-9]+)?$ ]] && [ "$n" != 0 ] || die "daytona gave $snapshot no usable size: $size"
done
# Published prices (docs/sandboxes.md "Daytona"): vCPU-hour, GiB-hour of memory, of storage.
worst="$(awk -v c="$cpu" -v m="$mem" -v d="$disk" -v t="$ttl" 'BEGIN { printf "%.4f", 2 * (c * 0.0504 + m * 0.0162 + d * 0.000108) * t / 60 }')"
awk -v w="$worst" -v cap="$max_usd" 'BEGIN { exit !(cap > 0 && w <= cap) }' \
  || die "the run's worst case is USD $worst, over --max-usd $max_usd: lower --ttl, pick a smaller --snapshot, or raise --max-usd"
say "worst case USD $worst (cap USD $max_usd, ttl $ttl min, $snapshot: $cpu vCPU, $mem GiB, $disk GiB disk)"

id="" tmp="$(mktemp -d)"
cleanup() {
  local rc=$?
  if [ -n "$id" ]; then
    cel sandbox destroy "$id" >/dev/null 2>&1 || say "destroy of $id did not finish here: the lifecycle unit's reaper finishes it"
  fi
  rm -rf "$tmp"
  exit "$rc"
}
trap cleanup EXIT INT TERM

# --- 1. one sandbox -------------------------------------------------------
out="$(cel sandbox create --provider daytona --owner daytona-e2e --purpose job --ttl "$ttl" --idle 10 --image "$snapshot" \
  --models "${E2E_MODEL:-e2e-none}" --max-requests 1 --max-tokens 1)" \
  || die "create failed"
id="$(jq -r .id <<<"$out")"
[ -n "$id" ] && [ "$id" != null ] || die "create gave no id: $out"
say "created $id ($(jq -r .provider_id <<<"$out"))"

# --- 2. a job -------------------------------------------------------------
git init -q -b main "$tmp/repo"
printf 'hello\n' >"$tmp/repo/README"
git -C "$tmp/repo" add README
git -C "$tmp/repo" -c user.name=e2e -c user.email=e2e@example.invalid commit -qm one
git -C "$tmp/repo" bundle create -q "$tmp/in.bundle" main
cel sandbox put "$id" "$tmp/in.bundle" /cel/in/repo.bundle >/dev/null || die "put failed"
job='set -e
# -b main: the bundle carries no HEAD, and newer git checks nothing out
# without it (no local main for main..e2e below).
git clone -q -b main /cel/in/repo.bundle /cel/work
cd /cel/work
git checkout -q -b e2e
mkdir -p docs && printf "made in daytona\n" >docs/e2e.md
git add docs/e2e.md
git -c user.name=e2e -c user.email=e2e@example.invalid commit -qm "e2e: a file from the sandbox"
mkdir -p /cel/out
git bundle create -q /cel/out/branch.bundle main..e2e
echo job done'
out="$(cel sandbox exec "$id" --timeout 600 -- sh -c "$job")" || die "the job failed: $out"
# Whole lines: stdout ends in a newline.
jq -r .stdout <<<"$out" | grep -qx "job done" || die "the job said: $out"
say "job ran"

# --- 1b. the network: the proxy, and package managers ---------------------
for i in $(seq 1 60); do
  [ "$(cel sandbox status "$id" | jq -r '.model_link.state // empty')" = up ] && break
  sleep 1
done
[ "$(cel sandbox status "$id" | jq -r '.model_link.state // empty')" = up ] \
  || die "the model link did not come up: $(cel sandbox status "$id" | jq -c .model_link)"
code="$(cel sandbox exec "$id" -- sh -c '. /cel/state/model.env && curl -s -o /dev/null -m 20 -w "%{http_code}" -X POST "$ANTHROPIC_BASE_URL/v1/messages"' | jq -r .stdout)" || true
[ "$code" = 401 ] || die "the proxy did not answer 401 through the model link (got '$code')"
say "model link up; proxy answered 401 through it"
# Egress is open (docs/sandboxes.md "Network"): package managers and git work.
for check in 'npm|npm view left-pad version' 'pip|pip download --no-deps six -d /tmp/x' \
  'git|git ls-remote https://github.com/git/git HEAD'; do
  tool="${check%%|*}" cmd="${check#*|}"
  out="$(cel sandbox exec "$id" --timeout 300 -- sh -c "command -v $tool >/dev/null 2>&1 || { echo absent; exit 0; }; $cmd")" \
    || die "$cmd failed inside: $out"
  if jq -r .stdout <<<"$out" | grep -qx absent; then
    say "network: $tool is not in the image, so not checked"
  else
    say "network: $cmd works"
  fi
done

# --- 3. collect -----------------------------------------------------------
out="$(cel sandbox collect "$id" --repo "$tmp/repo" --branch e2e --base main --allow 'docs/**')" || die "collect refused: $out"
[ "$(git -C "$tmp/repo" show e2e:docs/e2e.md)" = "made in daytona" ] || die "the collected branch is not the sandbox's"
say "collected branch e2e: $(jq -r '.files | join(",")' <<<"$out")"

# --- 4. cost and destroy --------------------------------------------------
cost="$(cel sandbox cost "$id")" || die "cost failed"
say "cost: $(jq -c '{compute_usd, spent_usd, max_usd, month_to_date_usd}' <<<"$cost")"
awk -v s="$(jq -r .spent_usd <<<"$cost")" -v cap="$max_usd" 'BEGIN { exit !(s <= cap) }' || die "spent more than USD $max_usd"
out="$(cel sandbox destroy "$id")" || die "destroy failed: $out"
[ "$(jq -r .receipt.state <<<"$out")" = destroyed ] || die "not destroyed: $out"
gone="$id"; id=""
say "destroyed $gone"

# --- 5. the reaper is clean -----------------------------------------------
# Only this run's owner: other owners' sandboxes (real agents) may be live
# beside it. With --owner the reaper judges only receipts of that owner and
# only listed sandboxes labelled cel.owner=daytona-e2e, so kept_unknown holds
# only those (its entries are bare provider ids).
out="$(cel sandbox reap --once --owner daytona-e2e)" || die "the reaper reported errors: $out"
[ "$(jq '.errors | length' <<<"$out")" = 0 ] || die "reaper errors: $out"
[ "$(jq '.kept_unknown | length' <<<"$out")" = 0 ] || die "Daytona holds daytona-e2e sandboxes nobody recorded: $out"
[ "$(cel sandbox list --owner daytona-e2e | jq '[.[] | select(.provider == "daytona")] | length')" = 0 ] \
  || die "a daytona-e2e sandbox is still recorded live"
[ "$(cel sandbox status "$gone" | jq -r .state)" = destroyed ] || die "$gone is not destroyed"
say "PASS: reaper clean, nothing left at Daytona"
