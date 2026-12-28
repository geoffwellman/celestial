# shellcheck shell=bash
# THE DAYTONA SNAPSHOT FOLLOWS THE INSTALLED IMAGE RECIPE (docs/sandboxes.md
# "The agent image"): `cel sandbox image refresh --provider daytona` - which
# `cel update` starts detached when the Dockerfile it installed is not the
# default snapshot's - builds the recipe's snapshot, boots one sandbox from
# it, runs the agent CLIs and cargo there, and only then makes it the default;
# a failure leaves the default as it was and root is told, once. Until then a
# sandbox booting the older snapshot says so. And a first boot is waited on
# past the provider deadline; when it still does not start, `cel box offload
# --heavy` runs nothing on this box. Daytona (daytona.io) is
# tests/lib/fake_daytona.py on loopback: nothing here reaches the real
# Daytona or spends anything.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

_cel() { "$CEL_ROOT/bin/cel" "$@"; }
_wait_file() { local i; for i in $(seq 1 100); do [ -s "$1" ] && return 0; sleep 0.1; done; return 1; }
_until() { # <seconds> <command...> - polls until the command succeeds
  local i n=$(( $1 * 10 )); shift
  for i in $(seq 1 "$n"); do "$@" >/dev/null 2>&1 && return 0; sleep 0.1; done
  return 1
}
_tool() { # <name> ok|broken - what `<name> --version` does in a sandbox of the fake Daytona
  case "$2" in
    ok) printf '#!/bin/sh\necho "%s 1.2.3"\n' "$1" ;;
    *) printf '#!/bin/sh\necho "%s: its runtime is missing" >&2\nexit 127\n' "$1" ;;
  esac >"$T/sbin/$1"
  chmod +x "$T/sbin/$1"
}

# -> T, SB, D (fake Daytona state), NEW (the installed recipe's snapshot name)
# and OLD (the default so far: the snapshot of an older Dockerfile); the fake
# Daytona up, with stand-ins for what the snapshot's test runs in a sandbox.
_dr() {
  rt_fixture_install || return 1
  T="$(mktemp -d)"; SB="$XDG_DATA_HOME/cel/sandbox"; D="$T/daytona"
  mkdir -p "$D" "$T/sbin"
  # Root's mail waits in the first registered workspace, so the box has one.
  printf 'workspaces:\n  ops:\n    path: %s\n' "$T/ops" >"$XDG_DATA_HOME/cel/registry.yaml"
  export DOCKER_HOST="unix://$T/no-docker.sock" CEL_INBOX_DIR="$T/inbox" CEL_OFFLOAD_POLL_MS=100
  export FAKE_DAYTONA_KEY="dtn_test_key_$RANDOM$RANDOM" DAYTONA_API_KEY=""
  # The one key is the v0 key, which Daytona v2 takes too: this suite's snapshots and sandboxes are v0's, pinned there.
  export CEL_SANDBOX_DAYTONA_API=v0
  unset CEL_SANDBOX_FAKE_DIR CEL_SANDBOX_FAKE_FAIL CEL_SANDBOX_NOW CEL_SANDBOX_DEADLINE_SECS CEL_SANDBOX_BOOT_SECS \
    CEL_SANDBOX_DAYTONA_RETRIES CEL_SANDBOX_DAYTONA_IMAGE
  local b; for b in claude pi cargo; do _tool "$b" ok; done
  # The fake runs a sandbox's commands on this host: the stand-ins are on its PATH alone.
  PATH="$T/sbin:$PATH" python3 "$CEL_ROOT/tests/lib/fake_daytona.py" "$D" 2>"$T/fake.err" &
  _wait_file "$D/port" || { echo "the fake Daytona did not start"; cat "$T/fake.err"; return 1; }
  export DAYTONA_API_URL="http://127.0.0.1:$(cat "$D/port")"
  mkdir -p "$SB/keys" && chmod 700 "$SB/keys"
  ( umask 077; printf 'DAYTONA_API_KEY=%s\n' "$FAKE_DAYTONA_KEY" >"$SB/keys/lifecycle.env" )
  NEW="cel-agent-$(sha256sum "$CEL_ROOT/docker/sandbox-base/Dockerfile" | cut -d' ' -f1)"
  mkdir -p "$T/old/docker/sandbox-base"
  printf 'FROM scratch\nLABEL old=1\n' >"$T/old/docker/sandbox-base/Dockerfile"
  CEL_ROOT="$T/old" "$XDG_DATA_HOME/cel/bin/current/cel" sandbox image push --provider daytona >"$T/out" 2>"$T/err" \
    || { echo "the older default was not pushed: $(cat "$T/err")"; return 1; }
  OLD="$(jq -r .name "$T/out")"
  : >"$D/requests.log"
}
_calls() { jq -c "select($1)" "$D/requests.log" 2>/dev/null | grep -c . || true; }
_builds() { _calls '.method == "POST" and .path == "/snapshots"'; }
_boots() { _calls '.method == "POST" and .path == "/sandbox"'; }
_default() { jq -r .name "$SB/daytona-agent-image.json" 2>/dev/null; }
_told() { # how many messages root has from the runtime
  cat "$T"/inbox/*.jsonl 2>/dev/null | jq -c 'select(.from == "cel-sandbox" and .to == "root")' | grep -c . || true
}
_follow() { # the step `cel update` runs -> FOLLOW (what it said)
  FOLLOW="$(bash -c 'set -euo pipefail; source "$1/lib/install.sh"; sandbox_snapshot_follow' _ "$CEL_ROOT" 2>&1)"
}
_repo() { # a checkout with one commit at $T/repo
  git init -q -b main "$T/repo" && printf 'one\n' >"$T/repo/README" && git -C "$T/repo" add README \
    && git -C "$T/repo" -c user.email=t@t -c user.name=t commit -qm one
}
_off() { (cd "$T/repo" && "$CEL_ROOT/bin/cel" box offload --provider daytona --no-slot "$@"); }

test_refresh_builds_tests_and_only_then_makes_the_recipes_snapshot_the_default() {
  _dr || return 1
  local rc pid
  jq -e --arg n "$NEW" --arg o "$OLD" '.configured == true and .current == false and .recipe.name == $n
      and .default.name == $o and .failed == null' <(_cel sandbox image status --provider daytona) >/dev/null \
    || { echo "status before:"; _cel sandbox image status --provider daytona; return 1; }
  assert_eq "$(_calls 'true')" 0 || { echo "status asked Daytona"; return 1; }
  # The month's spend at its ceiling: refused before anything is built or
  # booted, and not held against the recipe.
  mkdir -p "$XDG_DATA_HOME/cel"
  printf 'sandbox:\n  monthly_ceiling_usd: 0\n' >"$XDG_DATA_HOME/cel/config.yaml"
  rc=0; _cel sandbox image refresh --provider daytona >"$T/out" 2>"$T/err" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$(cat "$T/err")" "the image refresh refused" || return 1
  assert_contains "$(cat "$T/err")" "ceiling" || return 1
  assert_eq "$(_builds)/$(_boots)" 0/0 || { echo "something was built or booted at the ceiling"; return 1; }
  [ ! -e "$SB/daytona-agent-image-failed.json" ] || { echo "a refusal was recorded as a failed recipe"; return 1; }
  rm -f "$XDG_DATA_HOME/cel/config.yaml"

  _cel sandbox image refresh --provider daytona >"$T/out" 2>"$T/err" || { echo "refresh failed: $(cat "$T/err")"; return 1; }
  jq -e --arg n "$NEW" --arg o "$OLD" '.name == $n and .default == true and .status == "active" and .reused == false
      and .previous == $o and (.usd | type == "number") and (.sandbox | length > 0)
      and (.tested | (.claude == "claude 1.2.3") and (.pi == "pi 1.2.3") and (.cargo == "cargo 1.2.3"))' "$T/out" >/dev/null \
    || { echo "refresh printed:"; cat "$T/out"; return 1; }
  assert_eq "$(_default)" "$NEW" || return 1
  assert_eq "$(_builds)" 1 || return 1
  # One sandbox booted from that snapshot, tested and destroyed; its cost is said.
  assert_eq "$(_boots)" 1 || return 1
  assert_eq "$(jq -r .snapshot "$D/sandbox-posts.log")" "$NEW" || return 1
  grep -q 'cel-image-test' "$D/commands.log" || { echo "nothing was run in the test sandbox"; return 1; }
  assert_eq "$(_calls '.method == "DELETE" and (.path | test("^/sandbox/"))')" 1 || { echo "the test sandbox was not destroyed"; return 1; }
  assert_eq "$(jq -r .state "$SB/receipts/$(jq -r .sandbox "$T/out").json")" destroyed || return 1
  assert_contains "$(cat "$T/err")" "USD 0.17 an hour" || return 1
  assert_contains "$(cat "$T/err")" "is now the default" || return 1
  assert_contains "$(cat "$T/err")" "the test cost USD" || return 1
  # Again: it is the default already - Daytona is not even asked.
  : >"$D/requests.log"
  _cel sandbox image refresh --provider daytona >"$T/out" 2>"$T/err" || { echo "second refresh failed: $(cat "$T/err")"; return 1; }
  jq -e '.status == "current" and .default == true' "$T/out" >/dev/null || { cat "$T/out"; return 1; }
  assert_eq "$(_calls 'true')" 0 || return 1
  jq -e '.current == true' <(_cel sandbox image status --provider daytona) >/dev/null || return 1
  if grep -rqF "$FAKE_DAYTONA_KEY" "$T/out" "$T/err" "$SB/receipts" 2>/dev/null; then echo "the Daytona key leaked"; return 1; fi
  rm -rf "$T"
}

test_refresh_a_failed_test_or_build_leaves_the_default_and_root_is_told_once() {
  _dr || return 1
  local rc before sum2
  before="$(sha256sum "$SB/daytona-agent-image.json")"
  # cargo does not run in the new image: the run cel update starts (--auto;
  # here in the foreground - a detached process is not under the suite, so
  # its mail would not reach the tests' inbox) fails.
  _tool cargo broken
  rc=0; _cel sandbox image refresh --provider daytona --auto >"$T/out" 2>"$T/err" || rc=$?
  assert_eq "$rc" 1 || { echo "a snapshot whose cargo does not run passed: $(cat "$T/out")"; return 1; }
  assert_contains "$(cat "$T/err")" "failed its test" || return 1
  assert_contains "$(cat "$T/err")" "cargo --version failed: cargo: its runtime is missing" || return 1
  assert_contains "$(cat "$T/err")" "New agent and offload sandboxes keep booting $OLD" || return 1
  assert_contains "$(cat "$T/err")" "it cost USD 0.0" || { cat "$T/err"; return 1; }
  assert_eq "$(sha256sum "$SB/daytona-agent-image.json")" "$before" || { echo "a failed test changed the default"; return 1; }
  assert_eq "$(_calls '.method == "DELETE" and (.path | test("^/sandbox/"))')" 1 || { echo "the failed test's sandbox was left"; return 1; }
  # Root is told: both names, why, and the one command.
  assert_eq "$(_told)" 1 || { echo "root was told $(_told) times:"; cat "$T/err" "$T"/inbox/*.jsonl 2>&1; return 1; }
  local said; said="$(cat "$T"/inbox/*.jsonl | jq -r 'select(.to == "root") | .message')"
  assert_contains "$said" "$NEW" || return 1
  assert_contains "$said" "$OLD" || return 1
  assert_contains "$said" "cargo --version failed" || return 1
  assert_contains "$said" "cel sandbox image refresh --provider daytona" || return 1
  jq -e --arg n "$NEW" '.failed.name == $n and (.failed.why | contains("cargo"))' <(_cel sandbox image status --provider daytona) >/dev/null || return 1
  # The next cel update says so and starts nothing; root is not told again.
  : >"$D/requests.log"
  _follow
  assert_contains "$FOLLOW" "did not become the default at Daytona" || { echo "$FOLLOW"; return 1; }
  assert_contains "$FOLLOW" "cel sandbox image refresh --provider daytona" || return 1
  rc=0; _cel sandbox image refresh --provider daytona --auto >"$T/out" 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || return 1
  jq -e '.status == "failed-before" and .default == false' "$T/out" >/dev/null || { cat "$T/out"; return 1; }
  assert_eq "$(_calls 'true')" 0 || { echo "a failed recipe was tried again by itself"; return 1; }
  [ ! -e "$SB/image-refresh.log" ] || { echo "a second refresh was started"; return 1; }
  assert_eq "$(_told)" 1 || return 1
  # By hand, once the cause is fixed: it becomes the default, and the failure is history.
  _tool cargo ok
  _cel sandbox image refresh --provider daytona >"$T/out" 2>"$T/err" || { echo "the refresh by hand failed: $(cat "$T/err")"; return 1; }
  jq -e '.default == true and .reused == true' "$T/out" >/dev/null || { cat "$T/out"; return 1; }
  assert_eq "$(_default)" "$NEW" || return 1
  [ ! -e "$SB/daytona-agent-image-failed.json" ] || { echo "the failure outlived the default"; return 1; }
  # A recipe whose build fails at Daytona: no sandbox is booted, the default
  # stays, and the failure is held against that recipe. (Run from another
  # root, the runtime is not under this suite, so its mail to root is not
  # looked for here.)
  mkdir -p "$T/root/docker/sandbox-base"
  { cat "$CEL_ROOT/docker/sandbox-base/Dockerfile"; printf 'LABEL broken=1\n'; } >"$T/root/docker/sandbox-base/Dockerfile"
  sum2="$(sha256sum "$T/root/docker/sandbox-base/Dockerfile" | cut -d' ' -f1)"
  printf 'npm ERR! 404 Not Found\n' >"$D/build-fail"
  : >"$D/requests.log"
  rc=0; CEL_ROOT="$T/root" "$XDG_DATA_HOME/cel/bin/current/cel" sandbox image refresh --provider daytona --auto >"$T/out" 2>"$T/err" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$(cat "$T/err")" "cel-agent-$sum2 failed to build: npm ERR! 404 Not Found" || return 1
  assert_contains "$(cat "$T/err")" "keep booting $NEW" || return 1
  assert_eq "$(_boots)" 0 || { echo "a sandbox was booted from a snapshot that did not build"; return 1; }
  assert_eq "$(_default)" "$NEW" || return 1
  jq -e --arg n "cel-agent-$sum2" '.name == $n and (.why | contains("failed to build"))' "$SB/daytona-agent-image-failed.json" >/dev/null \
    || { echo "the failed build was not recorded:"; cat "$SB/daytona-agent-image-failed.json"; return 1; }
  rm -rf "$T"
}

test_refresh_cel_update_starts_it_detached_only_where_daytona_sandboxes_are_allowed() {
  _dr || return 1
  local t0 t1
  # Every registered workspace turned Daytona sandboxes off: nothing is built.
  mkdir -p "$T/ws/closed" "$T/ws/open" "$XDG_DATA_HOME/cel"
  printf 'name: closed\nsandbox:\n  providers: [local-docker]\n' >"$T/ws/closed/workspace.yaml"
  printf 'name: open\n' >"$T/ws/open/workspace.yaml"
  printf 'workspaces:\n  closed:\n    path: %s\n' "$T/ws/closed" >"$XDG_DATA_HOME/cel/registry.yaml"
  _follow
  assert_contains "$FOLLOW" "no workspace allows Daytona sandboxes" || { echo "$FOLLOW"; return 1; }
  # Under the suite, a Daytona that is not the tests' own is never asked.
  printf 'workspaces:\n  closed:\n    path: %s\n  open:\n    path: %s\n' "$T/ws/closed" "$T/ws/open" >"$XDG_DATA_HOME/cel/registry.yaml"
  ( unset DAYTONA_API_URL; _follow; [ -z "$FOLLOW" ] ) || { echo "the step ran against a Daytona that is not the tests'"; return 1; }
  # Daytona not configured: nothing, and nothing said.
  mv "$SB/keys/lifecycle.env" "$T/key"
  _follow
  assert_eq "$FOLLOW" "" || return 1
  mv "$T/key" "$SB/keys/lifecycle.env"
  assert_eq "$(_calls 'true')" 0 || { echo "Daytona was asked"; return 1; }
  [ ! -e "$SB/image-refresh.log" ] || { echo "a refresh was started"; return 1; }
  # A workspace allows it: the refresh starts, and the step does not wait for
  # it. It says what it costs and where its log is.
  printf 8 >"$D/slow-create"
  t0="$(date +%s)"; _follow; t1="$(date +%s)"
  [ $(( t1 - t0 )) -le 5 ] || { echo "the update waited $(( t1 - t0 ))s for the refresh"; return 1; }
  assert_contains "$FOLLOW" "building $NEW" || { echo "$FOLLOW"; return 1; }
  assert_contains "$FOLLOW" "in the background" || return 1
  assert_contains "$FOLLOW" "about USD 0.01" || return 1
  assert_contains "$FOLLOW" "$SB/image-refresh.log" || return 1
  assert_eq "$(_default)" "$OLD" || { echo "the default moved before the snapshot was tested"; return 1; }
  _until 40 grep -q 'is now the default' "$SB/image-refresh.log" || { echo "the refresh did not finish:"; cat "$SB/image-refresh.log"; return 1; }
  assert_eq "$(_default)" "$NEW" || return 1
  assert_contains "$(cat "$SB/image-refresh.log")" "cel update: $NEW ==" || return 1
  assert_eq "$(jq -r '.labels["cel.workspace"]' "$D/sandbox-posts.log")" open || return 1
  assert_eq "$(_told)" 0 || { echo "root was told of a refresh that worked"; return 1; }
  # The next update: the default is the installed recipe's - nothing to do or say.
  rm -f "$D/slow-create"; : >"$D/requests.log"
  _follow
  assert_eq "$FOLLOW" "" || { echo "$FOLLOW"; return 1; }
  assert_eq "$(_calls 'true')" 0 || return 1
  rm -rf "$T"
}

test_refresh_a_sandbox_of_a_snapshot_behind_the_recipe_says_so_in_one_line() {
  _dr || return 1
  local rc id line
  _repo || return 1
  # An agent sandbox boots the default, which is behind: one line, both
  # names, and how to push.
  _cel sandbox create --provider daytona --owner alice --purpose agent >"$T/out" 2>"$T/err" || { echo "create failed: $(cat "$T/err")"; return 1; }
  line="$(grep 'installed image recipe' "$T/err")"
  assert_eq "$(grep -c . <<<"$line")" 1 || { echo "said: $(cat "$T/err")"; return 1; }
  assert_contains "$line" "cel sandbox: snapshot $OLD" || return 1
  assert_contains "$line" "$NEW" || return 1
  assert_contains "$line" "cel sandbox image refresh --provider daytona" || return 1
  # So does an offload run that makes the repo's sandbox; a job, which boots
  # the platform's own snapshot, says nothing.
  rc=0; _off --heavy -- sh -c 'echo in-the-sandbox' >"$T/out" 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  assert_eq "$(cat "$T/out")" in-the-sandbox || return 1
  assert_eq "$(grep -c "snapshot $OLD was not built from the installed image recipe" "$T/err")" 1 || { cat "$T/err"; return 1; }
  _cel sandbox create --provider daytona --owner alice --purpose job >/dev/null 2>"$T/err" || return 1
  ! grep -q 'installed image recipe' "$T/err" || { echo "a job said: $(cat "$T/err")"; return 1; }
  # The repo's sandbox of the older snapshot, resumed, says so each run.
  rc=0; _off --heavy -- true >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  assert_contains "$(cat "$T/err")" "resuming the repo's sandbox" || return 1
  assert_eq "$(grep -c "snapshot $OLD was not built from the installed image recipe" "$T/err")" 1 || { cat "$T/err"; return 1; }
  # Once the recipe's snapshot is the default, a new sandbox says nothing -
  # and the repo's sandbox, still the older one, says how to move to it.
  _cel sandbox image refresh --provider daytona >/dev/null 2>"$T/err" || { echo "refresh failed: $(cat "$T/err")"; return 1; }
  _cel sandbox create --provider daytona --owner alice --purpose agent >/dev/null 2>"$T/err" || return 1
  ! grep -q 'installed image recipe' "$T/err" || { echo "a current sandbox said: $(cat "$T/err")"; return 1; }
  id="$(jq -r 'select(.purpose == "offload") | .id' "$SB"/receipts/*.json)"
  rc=0; _off --heavy -- true >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  line="$(grep 'installed image recipe' "$T/err")"
  assert_eq "$(grep -c . <<<"$line")" 1 || { cat "$T/err"; return 1; }
  assert_contains "$line" "the repo's sandbox $id was made from snapshot $OLD" || return 1
  assert_contains "$line" "$NEW, which new sandboxes boot" || return 1
  assert_contains "$line" "cel sandbox destroy $id --discard" || return 1
  rm -rf "$T"
}

test_refresh_a_first_boot_is_waited_on_and_heavy_never_runs_here_instead() {
  _dr || return 1
  local rc t0 t1
  _repo || return 1
  # Daytona is still making the sandbox at the provider deadline (2 s here,
  # 120 s by default): it is waited on, said once, and starts.
  printf 5 >"$D/slow-create"
  t0="$(date +%s)"
  CEL_SANDBOX_DEADLINE_SECS=2 CEL_SANDBOX_BOOT_SECS=40 "$CEL_ROOT/bin/cel" sandbox create --provider daytona --owner alice --purpose agent \
    >"$T/out" 2>"$T/err" || { echo "a slow first boot was given up: $(cat "$T/err")"; return 1; }
  t1="$(date +%s)"
  [ $(( t1 - t0 )) -ge 4 ] || { echo "the create took $(( t1 - t0 ))s of a 5 s boot"; return 1; }
  assert_eq "$(jq -r .state "$T/out")" running || return 1
  assert_eq "$(grep -c 'is still creating after' "$T/err")" 1 || { cat "$T/err"; return 1; }
  assert_contains "$(cat "$T/err")" "waiting for it, up to 40s" || return 1
  # One that never starts ends at the boot deadline, saying so, and is handed
  # to the reaper.
  printf 600 >"$D/slow-create"
  rc=0; t0="$(date +%s)"
  CEL_SANDBOX_DEADLINE_SECS=1 CEL_SANDBOX_BOOT_SECS=3 "$CEL_ROOT/bin/cel" sandbox create --provider daytona --owner alice --purpose agent \
    >"$T/out" 2>"$T/err" || rc=$?
  t1="$(date +%s)"
  assert_eq "$rc" 1 || return 1
  [ $(( t1 - t0 )) -le 12 ] || { echo "a 3 s boot deadline took $(( t1 - t0 ))s"; return 1; }
  assert_contains "$(cat "$T/err")" "is still creating, not started, at the boot deadline" || return 1
  assert_contains "$(cat "$T/err")" "handed to the reaper" || return 1
  # `cel box offload --heavy`: the caller insists on the sandbox. When it does
  # not start, nothing runs on this box, and that is said.
  rc=0; CEL_SANDBOX_DEADLINE_SECS=1 CEL_SANDBOX_BOOT_SECS=3 _off --heavy -- sh -c 'echo ran >"$1"' _ "$T/ran" >"$T/out" 2>"$T/err" || rc=$?
  assert_eq "$rc" 125 || { cat "$T/err"; return 1; }
  [ ! -e "$T/ran" ] || { echo "the heavy command ran on this box"; return 1; }
  assert_contains "$(tail -1 "$T/err")" "cel box offload: NOT RUN - --heavy asks for the sandbox" || { cat "$T/err"; return 1; }
  assert_contains "$(tail -1 "$T/err")" "is still creating, not started, at the boot deadline" || return 1
  assert_contains "$(tail -1 "$T/err")" "--allow-local" || return 1
  ! grep -q '^cel box offload: here' "$T/err" || { cat "$T/err"; return 1; }
  # --allow-local: it runs here, and a line of its own says so with the
  # reason - before the command's output and after it.
  rc=0; CEL_SANDBOX_DEADLINE_SECS=1 CEL_SANDBOX_BOOT_SECS=3 _off --heavy --allow-local -- sh -c 'echo ran >"$1"' _ "$T/ran" >"$T/out" 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  [ -s "$T/ran" ] || { echo "--allow-local did not run it here"; return 1; }
  assert_eq "$(grep -c '^cel box offload: FALLBACK - this runs on this box, not in the sandbox: it could not run it: .*still creating' "$T/err")" 1 || { cat "$T/err"; return 1; }
  assert_contains "$(tail -1 "$T/err")" "cel box offload: FALLBACK - exit 0 after" || { cat "$T/err"; return 1; }
  rm -rf "$T"
}
