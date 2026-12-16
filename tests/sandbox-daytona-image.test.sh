# shellcheck shell=bash
# THE AGENT IMAGE ON DAYTONA, FROM OUTSIDE (docs/sandboxes.md "The agent
# image"): `cel sandbox image push --provider daytona` builds
# docker/sandbox-base/Dockerfile into a Daytona snapshot named with its
# sha256, reuses one already there, and remembers the name; an agent sandbox
# boots it, a job does not. Daytona (daytona.io) is tests/lib/fake_daytona.py
# on loopback, answering with the documented example bodies in
# tests/fixtures/daytona/; nothing here reaches the real Daytona or spends
# anything.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

_cel() { "$CEL_ROOT/bin/cel" "$@"; }
_wait_file() { local i; for i in $(seq 1 100); do [ -s "$1" ] && return 0; sleep 0.1; done; return 1; }

_di() { # -> T, SB, D (fake Daytona state), SUM (the Dockerfile's sha256); the fake Daytona up
  rt_fixture_install || return 1
  T="$(mktemp -d)"; SB="$XDG_DATA_HOME/cel/sandbox"; D="$T/daytona"
  mkdir -p "$D"
  export DOCKER_HOST="unix://$T/no-docker.sock" CEL_INBOX_DIR="$T/inbox"
  export FAKE_DAYTONA_KEY="dtn_test_key_$RANDOM$RANDOM" DAYTONA_API_KEY=""
  # The one key is the v0 key, which Daytona v2 takes too: this suite's snapshots are v0's, pinned there.
  export CEL_SANDBOX_DAYTONA_API=v0
  unset CEL_SANDBOX_FAKE_DIR CEL_SANDBOX_FAKE_FAIL CEL_SANDBOX_NOW CEL_SANDBOX_DEADLINE_SECS CEL_SANDBOX_DAYTONA_RETRIES CEL_SANDBOX_DAYTONA_IMAGE
  python3 "$CEL_ROOT/tests/lib/fake_daytona.py" "$D" 2>"$T/fake.err" &
  _wait_file "$D/port" || { echo "the fake Daytona did not start"; cat "$T/fake.err"; return 1; }
  export DAYTONA_API_URL="http://127.0.0.1:$(cat "$D/port")"
  mkdir -p "$SB/keys" && chmod 700 "$SB/keys"
  ( umask 077; printf '# provider keys\nDAYTONA_API_KEY=%s\n' "$FAKE_DAYTONA_KEY" >"$SB/keys/lifecycle.env" )
  SUM="$(sha256sum "$CEL_ROOT/docker/sandbox-base/Dockerfile" | cut -d' ' -f1)"
}
_calls() { # <jq select> -> how many requests matched
  jq -c "select($1)" "$D/requests.log" 2>/dev/null | grep -c . || true
}
_builds() { _calls '.method == "POST" and .path == "/snapshots"'; }
_no_key_anywhere() {
  if grep -rqF "$FAKE_DAYTONA_KEY" "$T/out" "$T/err" "$SB/daytona-agent-image.json" 2>/dev/null; then
    echo "the Daytona key leaked"; return 1
  fi
  [ -z "$(find "$SB/tmp" -type f 2>/dev/null)" ] || { echo "a request body was left in $SB/tmp"; return 1; }
}

test_daytona_image_push_registers_once_and_reuses_it() {
  _di || return 1
  local id
  _cel sandbox image push --provider daytona >"$T/out" 2>"$T/err" || { echo "push failed: $(cat "$T/err")"; return 1; }
  # One JSON object: the name carries the Dockerfile's sha256; built and active.
  jq -e --arg n "cel-agent-$SUM" --arg s "$SUM" \
    '.name == $n and .sha256 == $s and .reused == false and .status == "active" and (.id | type == "string" and length > 0)' "$T/out" >/dev/null \
    || { echo "push printed:"; cat "$T/out"; return 1; }
  assert_eq "$(grep -c . "$T/out")" 1 || return 1
  id="$(jq -r .id "$T/out")"
  # The build request: the Dockerfile itself, under that name, a container
  # snapshot of the configured size; no build context uploaded, no registry
  # named.
  assert_eq "$(_builds)" 1 || return 1
  jq -e --arg n "cel-agent-$SUM" --rawfile df "$CEL_ROOT/docker/sandbox-base/Dockerfile" \
    '.name == $n and .buildInfo == {"dockerfileContent": $df, "contextHashes": []} and .sandboxClass == "container"
     and .cpu == 2 and .memory == 4 and (keys - ["name", "buildInfo", "sandboxClass", "cpu", "memory"] == [])' "$D/snapshot-$id.json" >/dev/null \
    || { echo "build body wrong:"; cat "$D/snapshot-$id.json"; return 1; }
  assert_eq "$(_calls '.path | test("^/(object-storage|docker-registry)")')" 0 || return 1
  # It waited for active by reading the snapshot again.
  [ "$(_calls '.method == "GET" and (.path | test("^/snapshots/[^/?]+$"))')" -ge 2 ] || { echo "push did not wait for active"; return 1; }
  # The name is remembered for agent creates.
  jq -e --arg n "cel-agent-$SUM" --arg i "$id" --arg s "$SUM" '.name == $n and .id == $i and .sha256 == $s' \
    "$SB/daytona-agent-image.json" >/dev/null || { echo "state file wrong:"; cat "$SB/daytona-agent-image.json"; return 1; }
  # Again with the same Dockerfile: found by name, reused - no second build.
  : >"$D/requests.log"
  _cel sandbox image push --provider daytona >"$T/out" 2>"$T/err" || { echo "second push failed: $(cat "$T/err")"; return 1; }
  jq -e --arg i "$id" '.reused == true and .id == $i and .status == "active"' "$T/out" >/dev/null || { echo "second push printed:"; cat "$T/out"; return 1; }
  assert_eq "$(_builds)" 0 || { echo "the second push built again"; return 1; }
  assert_eq "$(_calls '.method != "GET"')" 0 || { echo "the second push changed something on Daytona"; return 1; }
  assert_eq "$(_calls '.auth == false')" 0 || { echo "a request went without the key"; return 1; }
  _no_key_anywhere || return 1
  rm -rf "$T"
}

test_daytona_image_a_changed_dockerfile_registers_anew() {
  _di || return 1
  local first second sum2
  _cel sandbox image push --provider daytona >"$T/out" 2>"$T/err" || { echo "push failed: $(cat "$T/err")"; return 1; }
  first="$(jq -r .name "$T/out")"
  # The same runtime, reading a changed Dockerfile from another root.
  mkdir -p "$T/root/docker/sandbox-base"
  { cat "$CEL_ROOT/docker/sandbox-base/Dockerfile"; printf 'LABEL changed=1\n'; } >"$T/root/docker/sandbox-base/Dockerfile"
  sum2="$(sha256sum "$T/root/docker/sandbox-base/Dockerfile" | cut -d' ' -f1)"
  CEL_ROOT="$T/root" "$XDG_DATA_HOME/cel/bin/current/cel" sandbox image push --provider daytona >"$T/out" 2>"$T/err" \
    || { echo "push of the changed Dockerfile failed: $(cat "$T/err")"; return 1; }
  second="$(jq -r .name "$T/out")"
  assert_eq "$second" "cel-agent-$sum2" || return 1
  [ "$first" != "$second" ] || { echo "a changed Dockerfile kept the old name"; return 1; }
  assert_eq "$(jq -r .reused "$T/out")" false || return 1
  assert_eq "$(_builds)" 2 || return 1
  # The newest push is the one agent creates use.
  assert_eq "$(jq -r .name "$SB/daytona-agent-image.json")" "cel-agent-$sum2" || return 1
  rm -rf "$T"
}

test_daytona_image_agent_and_offload_creates_boot_it_and_jobs_do_not() {
  _di || return 1
  local name pid out p
  _cel sandbox image push --provider daytona >"$T/out" 2>"$T/err" || { echo "push failed: $(cat "$T/err")"; return 1; }
  name="$(jq -r .name "$T/out")"
  # An agent, and a repo's `cel box offload` sandbox, boot it.
  for p in agent offload; do
    _cel sandbox create --provider daytona --owner alice --purpose "$p" >"$T/out" 2>"$T/err" || { echo "$p create failed: $(cat "$T/err")"; return 1; }
    pid="$(jq -r .provider_id "$T/out")"
    assert_eq "$(jq -r .snapshot "$D/create-$pid.json")" "$name" || { echo "the $p sandbox did not boot the registered snapshot"; return 1; }
  done
  # A job keeps the platform's default snapshot.
  _cel sandbox create --provider daytona --owner alice --purpose job >"$T/out" 2>"$T/err" || { echo "job create failed: $(cat "$T/err")"; return 1; }
  pid="$(jq -r .provider_id "$T/out")"
  assert_eq "$(jq -r 'has("snapshot")' "$D/create-$pid.json")" false || { echo "a job create named a snapshot"; return 1; }
  rm -rf "$T"
}

# `cel box offload` on Daytona boots the agent snapshot, so its route line is
# honest about it: with none pushed and none named, a heavy class says here
# and why, --heavy (which asks for the sandbox) is not run at all unless
# --allow-local, and nothing is made at Daytona; with one named or pushed,
# the sandbox.
test_daytona_image_offload_with_no_snapshot_stays_here_and_says_so() {
  _di || return 1
  local l rc
  git init -q -b main "$T/repo" && printf 'one\n' >"$T/repo/README" && git -C "$T/repo" add README \
    && git -C "$T/repo" -c user.email=t@t -c user.name=t commit -qm one || return 1
  _offroute() { (cd "$T/repo" && "$CEL_ROOT/bin/cel" box offload --provider daytona "$@" -- cargo build 2>&1) | grep -m1 '^cel box offload: '; }
  l="$(_offroute --dry-run)"
  assert_contains "$l" "here (build slot)" || return 1
  assert_contains "$l" "no agent snapshot is registered with Daytona" || return 1
  l="$(_offroute --dry-run --heavy)"
  assert_contains "$l" "NOT RUN - --heavy asks for the sandbox, and no agent snapshot is registered with Daytona" || return 1
  # A --heavy run with none runs nothing, here or there.
  rc=0; (cd "$T/repo" && "$CEL_ROOT/bin/cel" box offload --provider daytona --heavy --no-slot -- sh -c 'echo ran >"$1"' _ "$T/ran") >"$T/out" 2>"$T/err" || rc=$?
  assert_eq "$rc" 125 || { cat "$T/err"; return 1; }
  [ ! -e "$T/ran" ] || { echo "a --heavy command ran here with no snapshot to boot"; return 1; }
  # Allowed to: it goes here from its first line, a line of its own says it
  # fell back, and nothing is made there.
  rc=0; (cd "$T/repo" && "$CEL_ROOT/bin/cel" box offload --provider daytona --heavy --allow-local --no-slot -- true) >"$T/out" 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  assert_contains "$(head -1 "$T/err")" "cel box offload: here (directly)" || { cat "$T/err"; return 1; }
  assert_contains "$(sed -n 2p "$T/err")" "cel box offload: FALLBACK - this runs on this box, not in the sandbox: no agent snapshot is registered with Daytona" || { cat "$T/err"; return 1; }
  assert_eq "$(_calls '.method == "POST" and .path == "/sandbox"')" 0 || { echo "a sandbox was made with no snapshot"; return 1; }
  # --image names one: the sandbox.
  l="$(_offroute --dry-run --image my-own)"
  assert_contains "$l" "sandbox (daytona)" || return 1
  # A pushed one: the sandbox.
  _cel sandbox image push --provider daytona >"$T/out" 2>"$T/err" || { echo "push failed: $(cat "$T/err")"; return 1; }
  l="$(_offroute --dry-run)"
  assert_contains "$l" "sandbox (daytona)" || return 1
  rm -rf "$T"
}

# A candidate (an unmerged Dockerfile, say) is built and named, and boots only
# where --image names it: the snapshot sandboxes boot by default is untouched
# until a plain push of that Dockerfile, which finds it built.
test_daytona_image_a_candidate_push_leaves_the_default_alone() {
  _di || return 1
  local before sum2 cand pid
  _cel sandbox image push --provider daytona >"$T/out" 2>"$T/err" || { echo "push failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(jq -r .default "$T/out")" true || return 1
  before="$(sha256sum "$SB/daytona-agent-image.json")"
  mkdir -p "$T/root/docker/sandbox-base"
  { cat "$CEL_ROOT/docker/sandbox-base/Dockerfile"; printf 'LABEL candidate=1\n'; } >"$T/root/docker/sandbox-base/Dockerfile"
  sum2="$(sha256sum "$T/root/docker/sandbox-base/Dockerfile" | cut -d' ' -f1)"
  CEL_ROOT="$T/root" "$XDG_DATA_HOME/cel/bin/current/cel" sandbox image push --provider daytona --candidate >"$T/out" 2>"$T/err" \
    || { echo "candidate push failed: $(cat "$T/err")"; return 1; }
  jq -e --arg n "cel-agent-$sum2" '.name == $n and .status == "active" and .reused == false and .default == false' "$T/out" >/dev/null \
    || { echo "candidate push printed:"; cat "$T/out"; return 1; }
  cand="$(jq -r .name "$T/out")"
  assert_eq "$(sha256sum "$SB/daytona-agent-image.json")" "$before" || { echo "a candidate push changed the default"; return 1; }
  # Agent creates still boot the default; --image boots the candidate.
  _cel sandbox create --provider daytona --owner alice --purpose agent >"$T/out" 2>"$T/err" || { echo "agent create failed: $(cat "$T/err")"; return 1; }
  pid="$(jq -r .provider_id "$T/out")"
  assert_eq "$(jq -r .snapshot "$D/create-$pid.json")" "cel-agent-$SUM" || return 1
  _cel sandbox create --provider daytona --owner alice --purpose offload --image "$cand" >"$T/out" 2>"$T/err" || { echo "offload create failed: $(cat "$T/err")"; return 1; }
  pid="$(jq -r .provider_id "$T/out")"
  assert_eq "$(jq -r .snapshot "$D/create-$pid.json")" "$cand" || return 1
  # A plain push of the same Dockerfile promotes it, building nothing.
  : >"$D/requests.log"
  CEL_ROOT="$T/root" "$XDG_DATA_HOME/cel/bin/current/cel" sandbox image push --provider daytona >"$T/out" 2>"$T/err" \
    || { echo "promoting push failed: $(cat "$T/err")"; return 1; }
  jq -e '.reused == true and .default == true' "$T/out" >/dev/null || { echo "promoting push printed:"; cat "$T/out"; return 1; }
  assert_eq "$(_builds)" 0 || { echo "promotion built again"; return 1; }
  assert_eq "$(jq -r .name "$SB/daytona-agent-image.json")" "$cand" || return 1
  # With nothing promoted, a candidate push writes no default at all.
  rm -f "$SB/daytona-agent-image.json"
  CEL_ROOT="$T/root" "$XDG_DATA_HOME/cel/bin/current/cel" sandbox image push --provider daytona --candidate >"$T/out" 2>"$T/err" \
    || { echo "second candidate push failed: $(cat "$T/err")"; return 1; }
  [ ! -e "$SB/daytona-agent-image.json" ] || { echo "a candidate push wrote the default file"; return 1; }
  rm -rf "$T"
}

test_daytona_image_order_is_flag_then_env_then_pushed() {
  _di || return 1
  local name out
  _cel sandbox image push --provider daytona >"$T/out" 2>"$T/err" || { echo "push failed: $(cat "$T/err")"; return 1; }
  name="$(jq -r .name "$T/out")"
  [ -n "$name" ] && [ "$name" != null ] || { echo "push named no image"; return 1; }
  # CEL_SANDBOX_DAYTONA_IMAGE beats the pushed snapshot (the state file).
  out="$(CEL_SANDBOX_DAYTONA_IMAGE=from-env "$CEL_ROOT/bin/cel" sandbox create --provider daytona --owner alice --purpose agent 2>&1)" \
    || { echo "create with CEL_SANDBOX_DAYTONA_IMAGE failed: $out"; return 1; }
  assert_eq "$(jq -r .snapshot "$D/create-$(jq -r .provider_id <<<"$out").json")" from-env || return 1
  # --image beats CEL_SANDBOX_DAYTONA_IMAGE.
  out="$(CEL_SANDBOX_DAYTONA_IMAGE=from-env "$CEL_ROOT/bin/cel" sandbox create --provider daytona --owner alice --purpose agent --image my-own 2>&1)" \
    || { echo "create with --image and CEL_SANDBOX_DAYTONA_IMAGE failed: $out"; return 1; }
  assert_eq "$(jq -r .snapshot "$D/create-$(jq -r .provider_id <<<"$out").json")" my-own || return 1
  # --image beats the pushed snapshot.
  out="$(_cel sandbox create --provider daytona --owner alice --purpose agent --image my-own 2>&1)" || { echo "create --image failed: $out"; return 1; }
  assert_eq "$(jq -r .snapshot "$D/create-$(jq -r .provider_id <<<"$out").json")" my-own || return 1
  # A job names whatever env names, as before.
  out="$(CEL_SANDBOX_DAYTONA_IMAGE=from-env "$CEL_ROOT/bin/cel" sandbox create --provider daytona --owner alice --purpose job 2>&1)" \
    || { echo "job create with CEL_SANDBOX_DAYTONA_IMAGE failed: $out"; return 1; }
  assert_eq "$(jq -r .snapshot "$D/create-$(jq -r .provider_id <<<"$out").json")" from-env || return 1
  rm -rf "$T"
}

test_daytona_image_agent_create_with_nothing_registered_is_refused() {
  _di || return 1
  local rc=0 out
  out="$(_cel sandbox create --provider daytona --owner alice --purpose agent 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "no agent snapshot is registered with Daytona" || return 1
  assert_contains "$out" "cel sandbox image push --provider daytona" || return 1
  assert_eq "$(_calls '.method == "POST" and .path == "/sandbox"')" 0 || { echo "a sandbox was made anyway"; return 1; }
  [ -z "$(ls "$SB/receipts"/*.json 2>/dev/null)" ] || { echo "a refused create left a receipt"; return 1; }
  # A job needs no agent image.
  _cel sandbox create --provider daytona --owner alice --purpose job >/dev/null 2>"$T/err" || { echo "job create failed: $(cat "$T/err")"; return 1; }
  rm -rf "$T"
}

test_daytona_image_build_failure_is_reported_clearly() {
  _di || return 1
  local rc=0 out
  printf 'npm ERR! 404 Not Found\n' >"$D/build-fail"
  out="$(_cel sandbox image push --provider daytona 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "cel-agent-$SUM failed to build: npm ERR! 404 Not Found" || return 1
  assert_contains "$out" "daytona-v0 snapshot delete cel-agent-$SUM" || return 1
  [ ! -e "$SB/daytona-agent-image.json" ] || { echo "a failed push was remembered"; return 1; }
  # Pushed again: the failed snapshot is reported, not built again.
  rm "$D/build-fail"
  rc=0; out="$(_cel sandbox image push --provider daytona 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "failed to build" || return 1
  assert_eq "$(_builds)" 1 || { echo "a failed image was built again"; return 1; }
  # Only daytona has an image to push.
  rc=0; out="$(_cel sandbox image push --provider local-docker 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "cel update builds cel-sandbox-base:local" || return 1
  rm -rf "$T"
}

_push_root() { # <Dockerfile text> [push args...] - push a Dockerfile from a root of its own; output in $T/out, rc in RC
  local text="$1"; shift
  mkdir -p "$T/root/docker/sandbox-base"
  printf '%s' "$text" >"$T/root/docker/sandbox-base/Dockerfile"
  RC=0
  CEL_ROOT="$T/root" "$XDG_DATA_HOME/cel/bin/current/cel" sandbox image push --provider daytona "$@" >"$T/out" 2>&1 || RC=$?
}

test_daytona_image_an_error_or_unknown_status_is_refused_at_once() {
  _di || return 1
  local st t0 t1 name
  for st in error quarantined; do
    printf '%s\n' "$st" >"$D/build-end"
    : >"$D/requests.log"
    t0="$(date +%s)"
    _push_root "FROM scratch
LABEL status=$st
" --timeout 20
    t1="$(date +%s)"
    name="cel-agent-$(sha256sum "$T/root/docker/sandbox-base/Dockerfile" | cut -d' ' -f1)"
    assert_eq "$RC" 1 || { echo "status $st was not refused: $(cat "$T/out")"; return 1; }
    [ $(( t1 - t0 )) -le 8 ] || { echo "status $st was waited on for $(( t1 - t0 ))s"; return 1; }
    assert_contains "$(cat "$T/out")" "daytona snapshot $name is $st" || return 1
    assert_contains "$(cat "$T/out")" "daytona-v0 snapshot delete $name" || return 1
    assert_contains "$(cat "$T/out")" "push again" || return 1
    [ ! -e "$SB/daytona-agent-image.json" ] || { echo "status $st was remembered"; return 1; }
    # Found that way on a later push: refused at once too, nothing built.
    : >"$D/requests.log"
    _push_root "FROM scratch
LABEL status=$st
" --timeout 20
    assert_eq "$RC" 1 || return 1
    assert_eq "$(_builds)" 0 || return 1
  done
  rm -rf "$T"
}

test_daytona_image_a_dockerfile_needing_host_files_is_refused() {
  _di || return 1
  local df
  for df in 'FROM debian:bookworm-slim
COPY tools/thing /usr/local/bin/thing
' 'FROM debian:bookworm-slim
add https://example.com/x.tgz /tmp/
' 'FROM debian:bookworm-slim AS base
RUN true \
 && true
copy \
  --chown=1000 ./x /x
' 'FROM debian:bookworm-slim
COPY --from=builder /x /x
'; do
    : >"$D/requests.log"
    _push_root "$df"
    assert_eq "$RC" 1 || { echo "pushed a Dockerfile needing host files:"; printf '%s\n' "$df"; return 1; }
    assert_contains "$(cat "$T/out")" "copies files from this host" || return 1
    assert_eq "$(_calls 'true')" 0 || { echo "Daytona was asked anyway"; return 1; }
  done
  # A COPY from an earlier stage, or from an image an earlier FROM names, is fine.
  _push_root 'FROM node:22 AS node
FROM busybox:1
FROM debian:bookworm-slim
COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=busybox:1 /bin/busybox /bin/busybox
'
  assert_eq "$RC" 0 || { echo "a stage COPY was refused: $(cat "$T/out")"; return 1; }
  rm -rf "$T"
}

test_daytona_image_a_key_without_snapshot_permission_is_named() {
  _di || return 1
  local out rc=0
  : >"$D/no-snapshot-scope"
  out="$(_cel sandbox image push --provider daytona 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "the Daytona API key lacks the snapshot permission (write:snapshots)" || return 1
  case "$out" in *403*) echo "a bare 403 reached the owner: $out"; return 1 ;; esac
  rm -rf "$T"
}

test_daytona_image_push_retries_and_ends_at_its_timeout() {
  _di || return 1
  local rc=0 out t0 t1
  # Two 503s on the lookup, then an answer: retried within the budget.
  printf '{"GET /snapshots/": {"status": 503, "times": 2}}' >"$D/faults.json"
  _cel sandbox image push --provider daytona >"$T/out" 2>"$T/err" || { echo "push failed after two 503s: $(cat "$T/err")"; return 1; }
  assert_eq "$(_builds)" 1 || return 1
  rm -f "$D/faults.json"
  # A build that never finishes: the push ends at --timeout, saying so.
  mkdir -p "$T/root/docker/sandbox-base"
  printf 'FROM scratch\nLABEL slow=1\n' >"$T/root/docker/sandbox-base/Dockerfile"
  : >"$D/build-hang"
  t0="$(date +%s)"
  out="$(CEL_ROOT="$T/root" "$XDG_DATA_HOME/cel/bin/current/cel" sandbox image push --provider daytona --timeout 3 2>&1)" || rc=$?
  t1="$(date +%s)"
  assert_eq "$rc" 1 || return 1
  [ $(( t1 - t0 )) -le 15 ] || { echo "a 3s push took $(( t1 - t0 ))s"; return 1; }
  assert_contains "$out" "still building" || return 1
  assert_contains "$out" "push again" || return 1
  # The build finishes later: the next push waits for it, builds nothing, and
  # says reused.
  rm "$D/build-hang"
  CEL_ROOT="$T/root" "$XDG_DATA_HOME/cel/bin/current/cel" sandbox image push --provider daytona >"$T/out" 2>"$T/err" \
    || { echo "the push after the build finished failed: $(cat "$T/err")"; return 1; }
  jq -e '.reused == true and .status == "active"' "$T/out" >/dev/null || { echo "push printed:"; cat "$T/out"; return 1; }
  assert_eq "$(_builds)" 2 || { echo "an image in progress was built again"; return 1; }
  rm -rf "$T"
}

test_daytona_image_an_inactive_snapshot_is_activated() {
  _di || return 1
  local name
  # Daytona deactivates a snapshot unused for two weeks: a push finds it
  # inactive, activates it and waits for it, building nothing.
  printf 'inactive\n' >"$D/build-end"
  _cel sandbox image push --provider daytona >"$T/out" 2>"$T/err" || { echo "push failed: $(cat "$T/err")"; return 1; }
  name="$(jq -r .name "$T/out")"
  assert_eq "$(_builds)" 1 || return 1
  assert_eq "$(_calls '.method == "POST" and (.path | test("^/snapshots/[^/]+/activate$"))')" 1 || { echo "the inactive snapshot was not activated"; return 1; }
  jq -e '.status == "active"' "$T/out" >/dev/null || { echo "push printed:"; cat "$T/out"; return 1; }
  assert_eq "$(jq -r .name "$SB/daytona-agent-image.json")" "$name" || return 1
  rm -rf "$T"
}

# A STEP ON DAYTONA RECORDS ITS AGENT SNAPSHOT (docs/agent-images.md "Steps
# start from it"): the engine reads the one a plain agent sandbox boots -
# its name, the recipe's sha256 the name carries, the cel commit the recipe is
# read at and the hash of the files it is built from - and nothing before one
# is pushed.
test_daytona_image_pipeline_reads_the_agent_snapshot_a_step_starts_from() {
  _di || return 1
  local out
  out="$(. "$CEL_ROOT/lib/pipeline.sh" && pipeline_daytona_image 2>"$T/err")" || { echo "read failed: $(cat "$T/err")"; return 1; }
  assert_eq "$out" "" || { echo "a snapshot was named before one was pushed: $out"; return 1; }
  _cel sandbox image push --provider daytona >"$T/out" 2>"$T/err" || { echo "push failed: $(cat "$T/err")"; return 1; }
  out="$(. "$CEL_ROOT/lib/pipeline.sh" && pipeline_daytona_image 2>"$T/err")" || { echo "read failed: $(cat "$T/err")"; return 1; }
  jq -e --arg n "cel-agent-$SUM" --arg d "sha256:$SUM" --arg c "$(git -C "$CEL_ROOT" rev-parse HEAD)" --arg s "$(_setup_sum)" \
    '.tag == $n and .digest == $d and .repo == "celestial" and .commit == $c and .setup_sha256 == $s and .api == "v0"
     and (keys | sort) == ["api", "commit", "digest", "repo", "setup_sha256", "tag"]' <<<"$out" >/dev/null \
    || { echo "it read: $out"; return 1; }
  rm -rf "$T"
}

# A STEP'S RECORD SAYS WHAT ITS DEFAULT WAS BUILT FROM (docs/agent-images.md
# "Steps start from it"): a default recorded with its commit and setup hash
# keeps them whatever the checkout is now; one recorded before they were has
# them from the checkout only while it is the installed recipe's, and says
# they are unknown (null) otherwise. A state file that cannot be read refuses
# the step, naming it.
_setup_sum() { (cd "$CEL_ROOT/docker/sandbox-base" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -c1-64); }
_state_default() { # <file> <name> <sha256> [<commit> <setup_sha256>]: a state file as push or refresh wrote it
  mkdir -p "${1%/*}"
  if [ $# -ge 5 ]; then
    jq -nc --arg n "$2" --arg s "$3" --arg c "$4" --arg u "$5" '{name: $n, id: "img_1", sha256: $s, commit: $c, setup_sha256: $u, pushed_at: 1}' >"$1"
  else
    jq -nc --arg n "$2" --arg s "$3" '{name: $n, id: "img_1", sha256: $s, pushed_at: 1}' >"$1"
  fi
}

test_daytona_image_step_keeps_the_commit_and_setup_its_default_was_built_from() {
  _di || return 1
  local old c s out
  old="$(printf 'e%.0s' $(seq 64))"; c="$(printf '1%.0s' $(seq 40))"; s="$(printf '2%.0s' $(seq 64))"
  _state_default "$SB/daytona-agent-image.json" "cel-agent-$old" "$old" "$c" "$s"
  out="$(. "$CEL_ROOT/lib/pipeline.sh" && pipeline_daytona_image 2>"$T/err")" || { echo "read failed: $(cat "$T/err")"; return 1; }
  jq -e --arg n "cel-agent-$old" --arg d "sha256:$old" --arg c "$c" --arg s "$s" \
    '.tag == $n and .digest == $d and .commit == $c and .setup_sha256 == $s and .api == "v0"' <<<"$out" >/dev/null \
    || { echo "a default that is not the installed recipe was recorded with the checkout's commit: $out"; return 1; }
  rm -rf "$T"
}

test_daytona_image_step_says_unknown_for_an_old_default_that_is_not_the_installed_recipe() {
  _di || return 1
  local old out
  old="$(printf 'e%.0s' $(seq 64))"
  _state_default "$SB/daytona-agent-image.json" "cel-agent-$old" "$old"
  out="$(. "$CEL_ROOT/lib/pipeline.sh" && pipeline_daytona_image 2>"$T/err")" || { echo "read failed: $(cat "$T/err")"; return 1; }
  jq -e --arg n "cel-agent-$old" '.tag == $n and .commit == null and .setup_sha256 == null' <<<"$out" >/dev/null \
    || { echo "an old default that is not the installed recipe was recorded from the checkout: $out"; return 1; }
  rm -rf "$T"
}

test_daytona_image_step_takes_the_checkout_for_an_old_default_that_is_the_installed_recipe() {
  _di || return 1
  local out
  _state_default "$SB/daytona-agent-image.json" "cel-agent-$SUM" "$SUM"
  out="$(. "$CEL_ROOT/lib/pipeline.sh" && pipeline_daytona_image 2>"$T/err")" || { echo "read failed: $(cat "$T/err")"; return 1; }
  jq -e --arg c "$(git -C "$CEL_ROOT" rev-parse HEAD)" --arg s "$(_setup_sum)" '.commit == $c and .setup_sha256 == $s' <<<"$out" >/dev/null \
    || { echo "the installed recipe's default was not recorded from the checkout: $out"; return 1; }
  rm -rf "$T"
}

test_daytona_image_step_is_refused_by_a_state_file_it_cannot_read_naming_it() {
  _di || return 1
  local out
  mkdir -p "$SB"; printf '{"name": \n' >"$SB/daytona-agent-image.json"
  if out="$(. "$CEL_ROOT/lib/pipeline.sh" && pipeline_daytona_image 2>"$T/err")"; then
    echo "a step ran on a default it could not read, as none: $out"; return 1
  fi
  assert_contains "$(cat "$T/err")" "$SB/daytona-agent-image.json" || return 1
  rm -rf "$T"
}

test_daytona_image_push_records_the_commit_and_setup_it_was_built_from() {
  _di || return 1
  _cel sandbox image push --provider daytona >"$T/out" 2>"$T/err" || { echo "push failed: $(cat "$T/err")"; return 1; }
  jq -e --arg c "$(git -C "$CEL_ROOT" rev-parse HEAD)" --arg s "$(_setup_sum)" '.commit == $c and .setup_sha256 == $s' "$SB/daytona-agent-image.json" >/dev/null \
    || { echo "the state file says: $(cat "$SB/daytona-agent-image.json")"; return 1; }
  rm -rf "$T"
}

test_daytona_image_step_on_v2_names_an_image_and_its_record() {
  _di || return 1
  local c s out
  # The pin above is the v0 fixture's: this test is v2's own key, so v2 is what a new one is made on.
  unset CEL_SANDBOX_DAYTONA_API
  c="$(printf '3%.0s' $(seq 40))"; s="$(printf '4%.0s' $(seq 64))"
  printf '# provider keys\nDAYTONA_V2_API_KEY=%s\n' "$FAKE_DAYTONA_KEY" >"$SB/keys/lifecycle.env"
  _state_default "$SB/daytona-v2-agent-image.json" "cel-agent-$SUM" "$SUM" "$c" "$s"
  out="$(. "$CEL_ROOT/lib/pipeline.sh" && pipeline_daytona_image 2>"$T/err")" || { echo "read failed: $(cat "$T/err")"; return 1; }
  jq -e --arg n "cel-agent-$SUM" --arg c "$c" --arg s "$s" '.tag == $n and .commit == $c and .setup_sha256 == $s and .api == "v2"' <<<"$out" >/dev/null \
    || { echo "a v2 default read: $out"; return 1; }
  rm -rf "$T"
}
