#!/usr/bin/env bash
# THE LIVE DAYTONA V2 END-TO-END TEST (docs/sandboxes.md "Daytona v2").
# MANUAL, AND IT SPENDS MONEY: never run by the gate (tests/run.sh runs
# tests/*.test.sh only). Run it on the box whose lifecycle key file holds a key
# for v2 (DAYTONA_V2_API_KEY, or the one DAYTONA_API_KEY), only with the owner's go:
#
#   bash tests/manual/daytona-v2-e2e.sh --model <id> [--max-usd N] [--ttl MIN]
#
# It refuses, before anything is made, without a key for v2 (DAYTONA_V2_API_KEY,
# or DAYTONA_API_KEY), when a new sandbox would not go to v2 (a v0 pin), without
# --model (or E2E_MODEL: a model the box's gateway serves, which the sandbox's
# capped token may use), and when the
# run's worst case - the small size (2 cores, 8 GiB at most, 20 GiB disk) at
# v2's published prices for its whole --ttl (default 30 minutes), doubled -
# is over --max-usd (default 5). It needs the lifecycle unit running this
# build (it holds the sandbox's model link) and the model proxy up. Then it,
# printing each step and the cost so far:
#   1. creates one sandbox on v2 at the small size (owner daytona-v2-e2e, a
#      job, a token for 2 model requests), booting v2's agent image when one
#      is the default, and checks its receipt says v2 and small;
#   2. runs a command in it;
#   3. waits for its model link and makes one real model call from inside,
#      through the relay and the proxy (a 200 with a reply);
#   4. attaches (ssh through the region's gateway) and runs one command;
#   5. runs a job - a git bundle of a scratch repository in, a commit on a
#      branch, bundled out - and saves that branch to this host (collect);
#   6. stops it and checks its lifetime timeout (`timeout_at`) is still
#      set while stopped - what tells a stop at that timeout from the
#      owner's - and the stop is not taken for one at it;
#   7. books its cost and destroys it;
#   8. checks the reaper is clean for its owner.
# Whatever fails, the sandbox is handed to the reaper on the way out.
set -euo pipefail

max_usd=5 ttl=30 model="${E2E_MODEL:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --max-usd) max_usd="$2"; shift 2 ;;
    --ttl) ttl="$2"; shift 2 ;;
    --model) model="$2"; shift 2 ;;
    -h|--help) sed -n '2,31p' "$0"; exit 0 ;;
    *) echo "daytona-v2-e2e: unknown argument $1" >&2; exit 2 ;;
  esac
done
root="$(cd "$(dirname "$0")/../.." && pwd)"
cel() { "$root/bin/cel" "$@"; }
say() { printf 'daytona-v2-e2e: %s\n' "$*" >&2; }
die() { say "FAIL: $*"; exit 1; }

# --- refusals, before anything is made ------------------------------------
st="$(cel sandbox image status --provider daytona)" || die "cel sandbox image status failed"
[ "$(jq -r '.keys.v2.configured' <<<"$st")" = true ] \
  || die "no Daytona key for v2 (DAYTONA_V2_API_KEY, or DAYTONA_API_KEY, which reaches v2 too: the lifecycle unit's key file ~/.local/share/cel/sandbox/keys/lifecycle.env, or the environment): a sandbox would go to v0"
[ "$(jq -r .api <<<"$st")" = v2 ] || die "a new sandbox would not go to v2"
[ -n "$model" ] || die "name the model for the call through the relay: --model <id> (or E2E_MODEL)"
[[ "$ttl" =~ ^[1-9][0-9]*$ ]] || die "--ttl wants whole minutes"
# Published v2 prices (docs/sandboxes.md "Daytona v2"): core-hour, GiB-hour of memory, of disk.
rate="$(awk 'BEGIN { printf "%.6f", 2 * 0.101 + 8 * 0.0162 + 20 * 0.000108 }')"
worst="$(awk -v r="$rate" -v t="$ttl" 'BEGIN { printf "%.4f", 2 * r * t / 60 }')"
awk -v w="$worst" -v cap="$max_usd" 'BEGIN { exit !(cap > 0 && w <= cap) }' \
  || die "the run's worst case is USD $worst, over --max-usd $max_usd: lower --ttl or raise --max-usd"
say "Daytona v2 at $(jq -r '.keys.v2.url' <<<"$st"); small size USD $rate an hour; worst case USD $worst (cap USD $max_usd, ttl $ttl min)"

id="" tmp="$(mktemp -d)"
cleanup() {
  local rc=$?
  if [ -n "$id" ]; then
    cel sandbox destroy "$id" --discard >/dev/null 2>&1 || say "destroy of $id did not finish here: the lifecycle unit's reaper finishes it"
  fi
  rm -rf "$tmp"
  exit "$rc"
}
trap cleanup EXIT INT TERM
spent() { cel sandbox cost "$id" | jq -r '"USD \(.compute_usd) so far"'; }
step() { say "$1 - $(spent)"; }

# --- 1. one sandbox on v2, small ------------------------------------------
image="$(jq -r '.default.name // empty' <<<"$st")"
out="$(cel sandbox create --provider daytona --owner daytona-v2-e2e --purpose job --ttl "$ttl" --idle 10 --size small \
  ${image:+--image "$image"} --models "$model" --max-requests 2 --max-tokens 256)" || die "create failed"
id="$(jq -r .id <<<"$out")"
[ -n "$id" ] && [ "$id" != null ] || die "create gave no id: $out"
jq -e '.api == "v2" and .size == {"cores": 2, "memory_mib": 2048, "memory_max_mib": 8192, "disk_mib": 20480}' <<<"$out" >/dev/null \
  || die "the receipt is not v2 at the small size: $(jq -c '{api, size}' <<<"$out")"
step "1. created $id ($(jq -r .provider_id <<<"$out")) on v2, small, booting ${image:-the platform default image}"

# --- 2. a command ---------------------------------------------------------
out="$(cel sandbox exec "$id" -- sh -c 'uname -sm; nproc; free -m | sed -n 2p')" || die "exec failed: $out"
step "2. exec: $(jq -r .stdout <<<"$out" | tr '\n' ' ')"

# --- 3. a model call through the relay -----------------------------------
for _ in $(seq 1 90); do
  [ "$(cel sandbox status "$id" | jq -r '.model_link.state // empty')" = up ] && break
  sleep 1
done
[ "$(cel sandbox status "$id" | jq -r '.model_link.state // empty')" = up ] \
  || die "the model link did not come up: $(cel sandbox status "$id" | jq -c .model_link)"
call='. /cel/state/model.env && curl -s -m 120 -w "\n%{http_code}" -X POST "$ANTHROPIC_BASE_URL/v1/messages" \
  -H "Authorization: Bearer $ANTHROPIC_AUTH_TOKEN" -H "anthropic-version: 2023-06-01" -H "content-type: application/json" \
  -d "{\"model\":\"$1\",\"max_tokens\":32,\"messages\":[{\"role\":\"user\",\"content\":\"Reply with the word ok.\"}]}"'
out="$(cel sandbox exec "$id" --timeout 180 -- sh -c "$call" sh "$model")" || die "the model call failed inside: $out"
code="$(jq -r .stdout <<<"$out" | tail -1)"
[ "$code" = 200 ] || die "the model call through the relay answered $code: $(jq -r .stdout <<<"$out" | head -c 400)"
step "3. model call through the relay: 200, $(jq -r .stdout <<<"$out" | sed '$d' | jq -r '[.content[]?.text] | join("")' 2>/dev/null | head -c 80)"

# --- 4. attach ------------------------------------------------------------
out="$(TERM=dumb cel sandbox attach "$id" --workdir /cel -- sh -c 'echo attached-as-$(id -un)' </dev/null 2>&1)" || die "attach failed: $out"
grep -q '^attached-as-' <<<"$out" || die "attach ran nothing: $out"
step "4. attach through the gateway: $(grep '^attached-as-' <<<"$out")"

# --- 5. a job, saved to this host ----------------------------------------
git init -q -b main "$tmp/repo"
printf 'hello\n' >"$tmp/repo/README"
git -C "$tmp/repo" add README
git -C "$tmp/repo" -c user.name=e2e -c user.email=e2e@example.invalid commit -qm one
git -C "$tmp/repo" bundle create -q "$tmp/in.bundle" main
cel sandbox put "$id" "$tmp/in.bundle" /cel/in/repo.bundle >/dev/null || die "put failed"
job='set -e
git clone -q -b main /cel/in/repo.bundle /cel/work
cd /cel/work
git checkout -q -b e2e
mkdir -p docs && printf "made in daytona v2\n" >docs/e2e.md
git add docs/e2e.md
git -c user.name=e2e -c user.email=e2e@example.invalid commit -qm "e2e: a file from the v2 sandbox"
mkdir -p /cel/out
git bundle create -q /cel/out/branch.bundle main..e2e
echo job done'
out="$(cel sandbox exec "$id" --timeout 600 -- sh -c "$job")" || die "the job failed: $out"
jq -r .stdout <<<"$out" | grep -qx "job done" || die "the job said: $out"
out="$(cel sandbox collect "$id" --repo "$tmp/repo" --branch e2e --base main --allow 'docs/**')" || die "collect refused: $out"
[ "$(git -C "$tmp/repo" show e2e:docs/e2e.md)" = "made in daytona v2" ] || die "the saved branch is not the sandbox's"
step "5. job ran, branch e2e saved here: $(jq -r '.files | join(",")' <<<"$out")"

# --- 6. the lifetime timeout survives a stop -------------------------------
# This is a job sandbox (on_timeout delete), so it shows v2 keeps timeout_at on
# a stop, not yet that it does so for an agent sandbox (on_timeout stop), the
# one the lifetime-stop rule reads, and its lifetime_stop check cannot fail here.
before="$(cel sandbox resolve "$id" | jq -r '.provider.ends_at // empty')"
[ -n "$before" ] || die "v2 gave the running sandbox no lifetime timeout (timeout_at)"
cel sandbox stop "$id" >/dev/null || die "stop failed"
out="$(cel sandbox resolve "$id")" || die "resolve after the stop failed"
[ "$(jq -r .provider.state <<<"$out")" = stopped ] || die "not stopped at v2: $out"
[ -n "$(jq -r '.provider.ends_at // empty' <<<"$out")" ] \
  || die "v2 dropped timeout_at on the stop: a stop at the lifetime timeout cannot be told from the owner's ($out)"
[ "$(jq -r '.provider.lifetime_stop // false' <<<"$out")" = false ] || die "a stop long before the timeout was taken for one at it: $out"
step "6. stopped; timeout_at kept ($(date -u -d "@$(jq -r .provider.ends_at <<<"$out")" +%FT%TZ), was $(date -u -d "@$before" +%FT%TZ))"

# --- 7. cost and destroy --------------------------------------------------
cost="$(cel sandbox cost "$id")" || die "cost failed"
awk -v s="$(jq -r .spent_usd <<<"$cost")" -v cap="$max_usd" 'BEGIN { exit !(s <= cap) }' || die "spent more than USD $max_usd"
out="$(cel sandbox destroy "$id")" || die "destroy failed: $out"
[ "$(jq -r .receipt.state <<<"$out")" = destroyed ] || die "not destroyed: $out"
gone="$id"; id=""
say "7. destroyed $gone - cost $(jq -c '{compute_usd, spent_usd, month_to_date_usd}' <<<"$cost")"

# --- 8. the reaper is clean -----------------------------------------------
out="$(cel sandbox reap --once --owner daytona-v2-e2e)" || die "the reaper reported errors: $out"
[ "$(jq '.errors | length' <<<"$out")" = 0 ] || die "reaper errors: $out"
[ "$(jq '.kept_unknown | length' <<<"$out")" = 0 ] || die "Daytona v2 holds daytona-v2-e2e sandboxes nobody recorded: $out"
[ "$(cel sandbox status "$gone" | jq -r .state)" = destroyed ] || die "$gone is not destroyed"
say "8. PASS: reaper clean, nothing left at Daytona v2"
