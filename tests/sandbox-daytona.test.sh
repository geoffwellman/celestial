# shellcheck shell=bash
# THE DAYTONA PROVIDER, SPEND AND THE WORKSPACE SWITCH, FROM OUTSIDE
# (docs/sandboxes.md "Daytona", "Spend", "Workspaces"). `bin/cel sandbox …`
# reaches this checkout's Rust runtime (tests/lib/rt-fixture.sh). Daytona
# (daytona.io) is tests/lib/fake_daytona.py on loopback, answering with the
# documented example bodies in tests/fixtures/daytona/; nothing here reaches
# the real Daytona or spends anything. Spend and the ceiling use the `fake`
# provider (it bills whatever its meta.json says).
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

_cel() { "$CEL_ROOT/bin/cel" "$@"; }
_wait_file() { local i; for i in $(seq 1 100); do [ -s "$1" ] && return 0; sleep 0.1; done; return 1; }

_dt() { # -> T, SB, D (fake Daytona state); the fake Daytona up and the runtime installed
  rt_fixture_install || return 1
  T="$(mktemp -d)"; SB="$XDG_DATA_HOME/cel/sandbox"; D="$T/daytona"
  mkdir -p "$D"
  # Root's mail waits in the first registered workspace, so the box has one.
  printf 'workspaces:\n  ops:\n    path: %s\n' "$T/ops" >"$XDG_DATA_HOME/cel/registry.yaml"
  export DOCKER_HOST="unix://$T/no-docker.sock" CEL_INBOX_DIR="$T/inbox"
  export FAKE_DAYTONA_KEY="dtn_test_key_$RANDOM$RANDOM" DAYTONA_API_KEY=""
  # The one key is the v0 key, which Daytona v2 takes too: this suite's sandboxes are made on v0, pinned there.
  export CEL_SANDBOX_DAYTONA_API=v0
  unset CEL_SANDBOX_FAKE_DIR CEL_SANDBOX_FAKE_FAIL CEL_SANDBOX_NOW CEL_SANDBOX_DEADLINE_SECS CEL_SANDBOX_DAYTONA_RETRIES
  python3 "$CEL_ROOT/tests/lib/fake_daytona.py" "$D" 2>"$T/fake.err" &
  _wait_file "$D/port" || { echo "the fake Daytona did not start"; cat "$T/fake.err"; return 1; }
  export DAYTONA_API_URL="http://127.0.0.1:$(cat "$D/port")"
  # The same key reaches Daytona v2, where the reaper looks as well: its stand-in is up, with no sandboxes.
  D2="$T/daytona-v2"; mkdir -p "$D2"
  FAKE_DAYTONA_V2_KEY="$FAKE_DAYTONA_KEY" python3 "$CEL_ROOT/tests/lib/fake_daytona_v2.py" "$D2" 2>"$T/fake2.err" &
  _wait_file "$D2/port" || { echo "the fake Daytona v2 did not start"; cat "$T/fake2.err"; return 1; }
  export DAYTONA_V2_API_URL="http://127.0.0.1:$(cat "$D2/port")"
  # The key, where the owner puts it: the lifecycle unit's key file.
  mkdir -p "$SB/keys" && chmod 700 "$SB/keys"
  ( umask 077; printf '# provider keys\nDAYTONA_API_KEY=%s\n' "$FAKE_DAYTONA_KEY" >"$SB/keys/lifecycle.env" )
}
_calls() { # <jq select> -> how many requests matched
  jq -c "select($1)" "$D/requests.log" 2>/dev/null | grep -c . || true
}
_destroys() { _calls '.method == "DELETE" and (.path | test("^/sandbox/"))'; }
_field() { _cel sandbox status "$1" | jq -r ".$2"; }
_no_key_anywhere() { # the key is in no output, receipt, ledger, alert or log of ours
  if grep -rqF "$FAKE_DAYTONA_KEY" "$SB/receipts" "$SB"/*.jsonl "$T/out" "$T/err" 2>/dev/null; then
    echo "the Daytona key leaked"; return 1
  fi
  [ -z "$(find "$SB/tmp" -type f 2>/dev/null)" ] || { echo "a request body was left in $SB/tmp"; return 1; }
}

test_daytona_create_exec_put_get_stop_resume_and_destroy() {
  _dt || return 1
  local id pid out rc
  _cel sandbox create --provider daytona --owner alice --workspace demo --purpose job --ttl 60 >"$T/out" 2>"$T/err" \
    || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id "$T/out")"; pid="$(jq -r .provider_id "$T/out")"
  assert_eq "$(jq -r .state "$T/out")" running || return 1
  # Egress open: no network check ran inside, and the receipt carries none.
  ! grep -q curl "$D/commands.log" || { echo "a network probe ran inside the sandbox"; return 1; }
  jq -e '(has("egress_verified") or has("network_policy")) | not' "$T/out" >/dev/null || { echo "the receipt has network fields"; return 1; }
  jq -e '(has("egress_verified") or has("network_policy")) | not' "$SB/receipts/$id.json" >/dev/null || { echo "the stored receipt has network fields"; return 1; }
  # Labelled with its owner, workspace and receipt id; named by the receipt
  # id; Daytona's own lifetime and idle limits just past the reaper's (in
  # minutes); never deleted for being stopped; the org's normal network (no
  # network field at all, on every create); no snapshot
  # named for a job.
  jq -e --arg id "$id" '.labels == {"cel.sandbox": $id, "cel.owner": "alice", "cel.workspace": "demo", "cel.managed": "celestial"}
      and .name == ("cel-" + $id)
      and .ttlMinutes == 70 and .autoStopInterval == 130 and .autoDeleteInterval == -1
      and (has("networkBlockAll") or has("networkAllowList") or has("domainAllowList") | not)
      and (has("snapshot") | not)' "$D/create-$pid.json" >/dev/null \
    || { echo "create body wrong:"; cat "$D/create-$pid.json"; return 1; }
  jq -se 'map(has("networkBlockAll") or has("networkAllowList") or has("domainAllowList")) | any | not' "$D/sandbox-posts.log" >/dev/null \
    || { echo "a create carried a network field:"; cat "$D/sandbox-posts.log"; return 1; }
  # /cel made writable for the sandbox's own user, by a toolbox session command.
  grep -q 'mkdir -p /cel' "$D/commands.log" || { echo "/cel was not made"; return 1; }
  # Keyless requests to any path but the bare `/`: cel never asks for `/`,
  # and another process on the box probes the fake's random port with
  # `GET /`, which is no request of cel's.
  assert_eq "$(_calls '.auth == false and .path != "/"')" 0 || { echo "a request went without the key"; return 1; }
  # An API key is organisation-scoped: no X-Daytona-Organization-ID.
  assert_eq "$(_calls '.org_header == true')" 0 || { echo "an organisation header was sent"; return 1; }
  assert_eq "$(_field "$id" provider_state)" running || return 1
  printf 'payload\n' >"$T/in.txt"
  _cel sandbox put "$id" "$T/in.txt" /cel/data/in.txt --mode 0640 >>"$T/out" 2>>"$T/err" || { echo "put failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(stat -c %a "$D/sb/$pid/root/cel/data/in.txt")" 640 || return 1
  out="$(_cel sandbox exec "$id" --workdir /cel/data -- sh -c 'cat in.txt; echo oops >&2; echo made >out.txt')" \
    || { echo "exec failed: $out"; return 1; }
  assert_eq "$(jq -r .stdout <<<"$out")" payload || return 1
  assert_eq "$(jq -r .stderr <<<"$out")" oops || return 1
  rc=0; out="$(_cel sandbox exec "$id" -- sh -c 'exit 3')" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_eq "$(jq -r .exit <<<"$out")" 3 || return 1
  # Each command ran in a session of its own, started once and then deleted.
  assert_eq "$(_calls '.method == "POST" and (.path | test("/process/session/[^/]+/exec$"))')" \
    "$(_calls '.method == "DELETE" and (.path | test("/process/session/[^/]+$"))')" || { echo "a session was left behind"; return 1; }
  _cel sandbox get "$id" /cel/data/out.txt "$T/got.txt" >>"$T/out" 2>>"$T/err" || { echo "get failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(cat "$T/got.txt")" made || return 1
  rc=0; _cel sandbox get "$id" /cel/data/nothing "$T/x" >/dev/null 2>"$T/e2" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$(cat "$T/e2")" "no file /cel/data/nothing" || return 1
  _cel sandbox stop "$id" >>"$T/out" 2>>"$T/err" || { echo "stop failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(_field "$id" state)" stopped || return 1
  assert_eq "$(_field "$id" provider_state)" stopped || return 1
  _cel sandbox resume "$id" >>"$T/out" 2>>"$T/err" || { echo "resume failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(_field "$id" provider_state)" running || return 1
  assert_eq "$(_calls '.method == "POST" and (.path | test("^/sandbox/[^/]+/start$"))')" 1 || return 1
  # cost: size times running time, shown (booked by the reaper's passes)
  _cel sandbox cost "$id" >>"$T/out" 2>>"$T/err" || { echo "cost failed: $(cat "$T/err")"; return 1; }
  _cel sandbox destroy "$id" >>"$T/out" 2>>"$T/err" || { echo "destroy failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(_field "$id" state)" destroyed || return 1
  assert_eq "$(_destroys)" 1 || return 1
  _no_key_anywhere || return 1
  rm -rf "$T"
}

test_daytona_exec_past_its_timeout_is_killed() {
  _dt || return 1
  local id rc out t0 t1
  id="$(_cel sandbox create --provider daytona --owner alice --purpose job | jq -r .id)"
  [ -n "$id" ] && [ "$id" != null ] || { echo "create failed"; return 1; }
  t0="$(date +%s)"; rc=0
  out="$(_cel sandbox exec "$id" --timeout 2 -- sleep 30 2>&1)" || rc=$?
  t1="$(date +%s)"
  assert_eq "$rc" 1 || return 1
  [ $(( t1 - t0 )) -le 15 ] || { echo "a 2s exec took $(( t1 - t0 ))s"; return 1; }
  assert_contains "$out" "past its 2s timeout" || return 1
  # Killed by deleting its session (the whole process group goes with it).
  [ "$(_calls '.method == "DELETE" and (.path | test("/process/session/[^/]+$"))')" -ge 1 ] || { echo "the session was not deleted"; return 1; }
  rm -rf "$T"
}

test_daytona_reaper_keeps_and_alerts_on_unknown_daytona_sandboxes() {
  _dt || return 1
  local out id rogue
  rogue="$(curl -s -X POST -d '{"labels":{"cel.sandbox":"sbx-rogue","cel.owner":"mallory"}}' "$DAYTONA_API_URL/_fake/seed" | jq -r .id)"
  # Not ours at all: no Celestial label. Never listed, never touched.
  curl -s -X POST -d '{"labels":{"team":"other"}}' "$DAYTONA_API_URL/_fake/seed" >/dev/null
  id="$(_cel sandbox create --provider daytona --owner alice --purpose job | jq -r .id)"
  [ -n "$id" ] && [ "$id" != null ] || { echo "create failed"; return 1; }
  # No receipt names daytona for this pass: the key alone puts it in the pass.
  out="$(_cel sandbox reap --once --owner mallory)" || { echo "reap failed: $out"; return 1; }
  assert_eq "$(jq -r '.kept_unknown | join(",")' <<<"$out")" "$rogue" || return 1
  out="$(_cel sandbox reap --once 2>"$T/err")" || { echo "reap failed: $out $(cat "$T/err")"; return 1; }
  assert_eq "$(jq -r '.kept_unknown | join(",")' <<<"$out")" "$rogue" || return 1
  assert_eq "$(_destroys)" 0 || { echo "the reaper destroyed something"; return 1; }
  # The listing asks for errored sandboxes too, so none is missed.
  [ "$(_calls '.method == "GET" and (.path | test("^/sandbox\\?.*includeErroredDeleted=true"))')" -ge 1 ] || { echo "the listing left out errored sandboxes"; return 1; }
  jq -e --arg p "$rogue" 'select(.kind == "unknown_sandbox" and .provider == "daytona" and .provider_id == $p)' "$SB/alerts.jsonl" >/dev/null \
    || { echo "no alert for the unknown Daytona sandbox"; return 1; }
  assert_eq "$(jq -c 'select(.kind == "unknown_sandbox")' "$SB/alerts.jsonl" | grep -c .)" 1 || return 1
  assert_eq "$(_field "$id" state)" running || return 1
  # Past its expiry, ours goes; the unknown one stays.
  out="$(CEL_SANDBOX_NOW=$(( $(date +%s) + 999999 )) _cel sandbox reap --once)" || return 1
  assert_eq "$(jq -r '.destroyed | join(",")' <<<"$out")" "$id" || return 1
  assert_eq "$(_destroys)" 1 || return 1
  ! jq -e --arg p "$rogue" 'select(.method == "DELETE" and (.path | endswith($p)))' "$D/requests.log" >/dev/null \
    || { echo "the unknown sandbox was destroyed"; return 1; }
  rm -rf "$T"
}

test_daytona_every_call_has_a_deadline_and_retries_5xx() {
  _dt || return 1
  local id out rc t0 t1
  id="$(_cel sandbox create --provider daytona --owner alice --purpose job | jq -r .id)"
  [ -n "$id" ] && [ "$id" != null ] || { echo "create failed"; return 1; }
  # Two 503s, then an answer: retried within the budget.
  printf '{"GET /sandbox/": {"status": 503, "times": 2}}' >"$D/faults.json"
  : >"$D/requests.log"
  out="$(_cel sandbox status "$id" 2>&1)" || { echo "status failed after two 503s: $out"; return 1; }
  assert_eq "$(jq -r .provider_state <<<"$out")" running || return 1
  assert_eq "$(_calls '.method == "GET" and (.path | test("^/sandbox/"))')" 3 || return 1
  # A command start that fails with a 500 or a 503 may have run: never tried again.
  local st
  for st in 500 503; do
    printf '{"POST /process/session/": {"status": %s}}' "$st" >"$D/faults.json"
    : >"$D/requests.log"
    rc=0; out="$(_cel sandbox exec "$id" -- true 2>&1)" || rc=$?
    assert_eq "$rc" 1 || return 1
    assert_eq "$(_calls '.method == "POST" and (.path | test("/process/session/[^/]+/exec$"))')" 1 || { echo "a command start answered $st was tried again"; return 1; }
  done
  # An answer that never comes: the call ends at its deadline.
  printf '{"GET /sandbox/": {"hang": 30}}' >"$D/faults.json"
  t0="$(date +%s)"; rc=0
  out="$(CEL_SANDBOX_DEADLINE_SECS=3 _cel sandbox cost "$id" 2>&1)" || rc=$?
  t1="$(date +%s)"
  assert_eq "$rc" 1 || return 1
  [ $(( t1 - t0 )) -le 10 ] || { echo "a hung call took $(( t1 - t0 ))s with a 3s deadline"; return 1; }
  assert_contains "$out" "daytona cost" || return 1
  # 503 every time: the budget (2 retries) runs out.
  printf '{"GET /sandbox/": {"status": 503}}' >"$D/faults.json"
  : >"$D/requests.log"
  rc=0; out="$(CEL_SANDBOX_DAYTONA_RETRIES=2 _cel sandbox cost "$id" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "after 3 attempts" || return 1
  assert_contains "$out" "the fake is overloaded" || return 1
  assert_eq "$(_calls '.method == "GET"')" 3 || return 1
  rm -f "$D/faults.json"
  rm -rf "$T"
}

test_daytona_refuses_plain_http_and_a_missing_key() {
  _dt || return 1
  local rc=0 out
  out="$(DAYTONA_API_URL=http://api.example.com _cel sandbox create --provider daytona --owner alice --purpose job 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "must be https" || return 1
  rm "$SB/keys/lifecycle.env"
  rc=0; out="$(_cel sandbox create --provider daytona --owner alice --purpose job 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "no DAYTONA_API_KEY" || return 1
  rm -rf "$T"
}

test_daytona_a_model_token_goes_in_pointing_at_the_sandboxs_own_loopback() {
  _dt || return 1
  local out id pid tok
  # No public URL is needed or read: the model link (tests/sandbox-model-relay.test.sh)
  # carries the sandbox's 127.0.0.1:8318 to the proxy.
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job --models m1 --max-requests 2 --max-tokens 500 2>"$T/err")" \
    || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id <<<"$out")"; pid="$(jq -r .provider_id <<<"$out")"; tok="$(jq -r .token <<<"$out")"
  jq -e '.model_env == "/cel/state/model.env" and (has("model_base_url") | not)' <<<"$out" >/dev/null \
    || { echo "create printed: $out"; return 1; }
  # Nothing about the proxy in Daytona's environment, and no probe ran.
  jq -e '.env | has("CEL_MODEL_BASE_URL") | not' "$D/create-$pid.json" >/dev/null \
    || { echo "create body wrong:"; cat "$D/create-$pid.json"; return 1; }
  ! grep -q curl "$D/commands.log" || { echo "a probe ran inside the sandbox"; return 1; }
  # The token is in the sandbox, 0600; never in Daytona's env.
  assert_eq "$(stat -c %a "$D/sb/$pid/root/cel/state/model.env")" 600 || return 1
  assert_eq "$(cat "$D/sb/$pid/root/cel/state/model.env")" "$(printf 'ANTHROPIC_BASE_URL=http://127.0.0.1:8318\nANTHROPIC_AUTH_TOKEN=%s\nOPENAI_BASE_URL=http://127.0.0.1:8318/v1\nOPENAI_API_KEY=%s' "$tok" "$tok")" || return 1
  ! grep -qF "$tok" "$D/create-$pid.json" || { echo "the token went into the create body"; return 1; }
  # Nothing has linked it yet: no lifecycle unit runs here.
  assert_eq "$(_field "$id" model_link)" null || return 1
  rm -rf "$T"
}

# An agent sandbox's end is this host's to decide (docs/sandboxes.md "Idle,
# expiry and resume"): the reaper ends it at its --ttl, later when it was
# extended in use (never past its maximum lifetime), or keeps it while its
# work is not saved. Daytona is given no end of life (`ttlMinutes`) to
# destroy it by: it cannot be moved when the life is extended, and it would
# destroy a kept sandbox. Its idle backstop still stops it.
test_daytona_an_agent_sandboxs_end_is_this_hosts_to_decide() {
  _dt || return 1
  local id pid
  _cel sandbox create --provider daytona --owner w1 --workspace demo --agent w1 --image cel-test-snapshot --ttl 60 \
    >"$T/out" 2>"$T/err" || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id "$T/out")"; pid="$(jq -r .provider_id "$T/out")"
  jq -e '.ttlMinutes == 70 and .autoStopInterval == 130 and .autoDeleteInterval == -1' "$D/create-$pid.json" >/dev/null \
    || { echo "create body wrong:"; cat "$D/create-$pid.json"; return 1; }
  assert_eq "$(( $(_field "$id" expires_at) - $(_field "$id" created_at) ))" 3600 || return 1
  rm -rf "$T"
}

_reap_clean() { # [env...] -> the reap report, which must have no errors, destroys or unknowns
  local out
  out="$(env "$@" "$CEL_ROOT/bin/cel" sandbox reap --once --owner alice 2>"$T/err")" || { echo "reap failed: $(cat "$T/err")"; return 1; }
  jq -e '.destroyed == [] and .errors == [] and .kept_unknown == []' <<<"$out" >/dev/null || { echo "reap said: $out"; return 1; }
}
_no_leftover_alert() { ! grep -q leftover_sandbox "$SB/alerts.jsonl" "$T/err" 2>/dev/null || { echo "a leftover alert was raised"; return 1; }; }

test_daytona_a_sandbox_still_being_destroyed_is_gone_not_a_leftover() {
  _dt || return 1
  local out id
  # daytona.io's DELETE soft-deletes: the sandbox keeps its state for a
  # while, `desiredState` `destroyed` and a change pending, and a second
  # DELETE is 409 "Sandbox state change in progress".
  : >"$D/slow-delete"
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job 2>"$T/err")" || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id <<<"$out")"
  _cel sandbox destroy "$id" >/dev/null 2>"$T/err" || { echo "destroy failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(_destroys)" 1 || return 1
  assert_eq "$(_field "$id" state)" destroyed || return 1
  # The next pass sees it still listed: gone, not a leftover - no second
  # DELETE, no error, no alert.
  _reap_clean || return 1
  assert_eq "$(_destroys)" 1 || { echo "the sandbox was deleted again"; return 1; }
  _no_leftover_alert || return 1
  # Once Daytona has taken it down, the pass after is clean too.
  rm -f "$D/slow-delete"
  _reap_clean || return 1
  _no_leftover_alert || return 1
  rm -rf "$T"
}

test_daytona_a_sandbox_listed_as_destroying_is_not_a_leftover() {
  _dt || return 1
  local out id
  printf destroying >"$D/slow-delete"
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job 2>"$T/err")" || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id <<<"$out")"
  _cel sandbox destroy "$id" >/dev/null 2>"$T/err" || { echo "destroy failed: $(cat "$T/err")"; return 1; }
  _reap_clean || return 1
  assert_eq "$(_destroys)" 1 || { echo "the sandbox was deleted again"; return 1; }
  _no_leftover_alert || return 1
  rm -rf "$T"
}

test_daytona_a_409_on_delete_is_pending_and_retried_on_a_later_pass() {
  _dt || return 1
  local out id
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job 2>"$T/err")" || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id <<<"$out")"
  # Daytona refuses every DELETE with 409 while some other state change of
  # the sandbox is in progress.
  printf '{"DELETE /sandbox/": {"status": 409}}' >"$D/faults.json"
  out="$(CEL_SANDBOX_DEADLINE_SECS=4 "$CEL_ROOT/bin/cel" sandbox destroy "$id" 2>"$T/err")" || { echo "destroy failed: $(cat "$T/err") $out"; return 1; }
  assert_eq "$(_field "$id" state)" destroyed || return 1
  # Still there, the DELETE still refused: pending - no error, no alert.
  _reap_clean CEL_SANDBOX_DEADLINE_SECS=4 || return 1
  _no_leftover_alert || return 1
  # The change done, the next pass's DELETE is taken: gone, and still no
  # alert (it was never a surprise).
  rm -f "$D/faults.json"
  out="$(_cel sandbox reap --once --owner alice 2>"$T/err")" || { echo "reap failed: $(cat "$T/err")"; return 1; }
  jq -e '.errors == [] and .kept_unknown == []' <<<"$out" >/dev/null || { echo "reap said: $out"; return 1; }
  _reap_clean || return 1
  [ "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $FAKE_DAYTONA_KEY" "$DAYTONA_API_URL/sandbox/cel-$id")" = 404 ] || { echo "the sandbox is still at Daytona"; return 1; }
  _no_leftover_alert || return 1
  rm -rf "$T"
}

test_daytona_a_destroy_still_pending_past_its_bound_alerts() {
  _dt || return 1
  local out id
  : >"$D/slow-delete"
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job 2>"$T/err")" || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id <<<"$out")"
  _cel sandbox destroy "$id" >/dev/null 2>"$T/err" || { echo "destroy failed: $(cat "$T/err")"; return 1; }
  _reap_clean || return 1
  _no_leftover_alert || return 1
  # Still pending within 10 minutes: no alert.
  _reap_clean CEL_SANDBOX_NOW=$(($(date +%s) + 500)) || return 1
  _no_leftover_alert || return 1
  # Still listed past them: alerted, once.
  _reap_clean CEL_SANDBOX_NOW=$(($(date +%s) + 700)) || return 1
  grep -q '"kind":"leftover_sandbox".*still being destroyed' "$SB/alerts.jsonl" || { echo "no alert: $(cat "$SB/alerts.jsonl" 2>/dev/null)"; return 1; }
  _reap_clean CEL_SANDBOX_NOW=$(($(date +%s) + 800)) || return 1
  assert_eq "$(grep -c leftover_sandbox "$SB/alerts.jsonl")" 1 || return 1
  assert_eq "$(_destroys)" 1 || { echo "the sandbox was deleted again"; return 1; }
  rm -rf "$T"
}

test_daytona_stop_waits_out_a_state_change_in_progress() {
  _dt || return 1
  local out id
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job 2>"$T/err")" || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id <<<"$out")"
  printf '{"POST /sandbox/": {"status": 409, "times": 2}}' >"$D/faults.json"
  _cel sandbox stop "$id" >/dev/null 2>"$T/err" || { echo "stop failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(_field "$id" state)" stopped || return 1
  printf '{"POST /sandbox/": {"status": 409, "times": 2}}' >"$D/faults.json"
  _cel sandbox resume "$id" >/dev/null 2>"$T/err" || { echo "resume failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(_field "$id" state)" running || return 1
  rm -rf "$T"
}

test_daytona_provider_check_reads_and_shows_no_secret() {
  _dt || return 1
  local out
  curl -s -X POST -d '{"labels":{"cel.sandbox":"sbx-x","cel.owner":"secret-owner"}}' "$DAYTONA_API_URL/_fake/seed" >/dev/null
  out="$(_cel sandbox provider-check --provider daytona 2>"$T/err")" || { echo "provider-check failed: $(cat "$T/err")"; return 1; }
  jq -e '.auth == "ok" and .organization_header == "not sent" and .sandboxes.count == 1 and .sandboxes.celestial == 1
      and .sandboxes.states == ["started"] and (has("organization") | not)
      and (.api_key.permissions | index("write:sandboxes"))' <<<"$out" >/dev/null \
    || { echo "provider-check printed: $out"; return 1; }
  assert_eq "$(_calls '.path | test("^/organizations")')" 0 || { echo "provider-check read the organization"; return 1; }
  # Only reads; no key, no label value.
  assert_eq "$(_calls '.method != "GET"')" 1 || { echo "provider-check changed something"; return 1; }
  ! grep -qF "$FAKE_DAYTONA_KEY" <<<"$out" || { echo "the key reached the output"; return 1; }
  ! grep -qF secret-owner <<<"$out" || { echo "a label value reached the output"; return 1; }
  rm -rf "$T"
}

# A stand-in ssh: records its argv, one word a line, and exits $FAKE_SSH_EXIT.
_fake_ssh() { # -> CEL_SANDBOX_SSH; each run's argv in $T/ssh.argv
  printf '#!/bin/sh\nprintf "%%s\\n" "$@" >"%s/ssh.argv"\nexit "${FAKE_SSH_EXIT:-0}"\n' "$T" >"$T/ssh"
  chmod +x "$T/ssh"
  export CEL_SANDBOX_SSH="$T/ssh"
}
_tokens() { jq -r .token "$D/access-tokens.log" 2>/dev/null; }

test_daytona_attach_is_ssh_through_the_gateway_with_a_fresh_token_each_time() {
  _dt || return 1
  # No terminal of the caller's to give the sandbox: the argv is ssh's alone.
  export TERM=dumb
  local out id pid tok kh rc want
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job 2>"$T/err")" || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id <<<"$out")"; pid="$(jq -r .provider_id <<<"$out")"
  _fake_ssh
  # The default: the agent's tmux session, from /cel.
  _cel sandbox attach "$id" </dev/null >"$T/out" 2>"$T/err" || { echo "attach failed: $(cat "$T/err")"; return 1; }
  tok="$(_tokens | tail -1)"
  [ -n "$tok" ] || { echo "no SSH access token was minted"; return 1; }
  kh="$SB/ssh/known_hosts"
  # The token is the ssh user; the gateway and port are the ones sshCommand names.
  want="$(printf '%s\n' -F /dev/null -o "UserKnownHostsFile=$kh" -o StrictHostKeyChecking=accept-new -o IdentitiesOnly=yes \
    -o IdentityFile=/dev/null -o GlobalKnownHostsFile=/dev/null -o LogLevel=QUIET -p 2222 -t "$tok@127.0.0.1" -- \
    "cd '/cel' && exec 'tmux' 'attach-session' '-t' 'agent'")"
  assert_eq "$(cat "$T/ssh.argv")" "$want" || return 1
  # Our own known_hosts, in a folder of the host's alone.
  assert_eq "$(stat -c %a "$SB/ssh")" 700 || return 1
  # A program of the caller's, each word quoted; its exit status passed on.
  rc=0; FAKE_SSH_EXIT=7 _cel sandbox attach "$id" --workdir /cel/work -- sh -c "echo it's here" </dev/null >>"$T/out" 2>>"$T/err" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_eq "$(tail -1 "$T/ssh.argv")" "cd '/cel/work' && exec 'sh' '-c' 'echo it'\''s here'" || return 1
  # Two attaches, two tokens: each for the shortest expiry, one minute.
  assert_eq "$(_tokens | sort -u | grep -c .)" 2 || return 1
  assert_eq "$(jq -r 'select(.sandbox == "'"$pid"'") | .expiresInMinutes' "$D/access-tokens.log" | sort -u)" 1 || return 1
  grep -q "$(_tokens | tail -1)" "$T/ssh.argv" || { echo "the second attach did not use its own token"; return 1; }
  # ssh's own failure (255) is an error of its own, without the token.
  rc=0; FAKE_SSH_EXIT=255 _cel sandbox attach "$id" </dev/null >>"$T/out" 2>"$T/e255" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$(cat "$T/e255")" "ssh could not reach" || return 1
  assert_contains "$(cat "$T/e255")" "127.0.0.1:2222" || return 1
  cat "$T/e255" >>"$T/err"
  _tokens | while read -r tok; do
    ! grep -qF "$tok" "$T/out" "$T/err" || { echo "a token reached the output"; exit 1; }
  done || return 1
  _no_key_anywhere || return 1
  rm -rf "$T"
}

test_daytona_attach_refuses_a_provider_id_that_is_not_a_daytona_id() {
  _dt || return 1
  local out id rc bad
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job 2>"$T/err")" || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id <<<"$out")"
  _fake_ssh
  # The id goes into the API path and the remote session: an option or a stray character never gets there.
  for bad in '-oProxyCommand=sh' 'a b' 'x@evil' 'x#y'; do
    jq --arg p "$bad" '.provider_id = $p' "$SB/receipts/$id.json" >"$T/r" && cp "$T/r" "$SB/receipts/$id.json"
    rc=0; out="$(_cel sandbox attach "$id" </dev/null 2>&1)" || rc=$?
    assert_eq "$rc" 1 || return 1
    assert_contains "$out" "is not a Daytona sandbox id" || return 1
  done
  [ ! -e "$T/ssh.argv" ] || { echo "ssh ran for a bad id"; return 1; }
  assert_eq "$(_tokens | grep -c .)" 0 || { echo "a token was minted for a bad id"; return 1; }
  rm -rf "$T"
}

test_daytona_attach_refuses_a_stopped_sandbox() {
  _dt || return 1
  local out id pid rc
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job 2>"$T/err")" || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id <<<"$out")"; pid="$(jq -r .provider_id <<<"$out")"
  _fake_ssh
  # Stopped by Daytona itself (its auto-stop backstop): the receipt still says running.
  curl -s -X POST -H "Authorization: Bearer $FAKE_DAYTONA_KEY" "$DAYTONA_API_URL/sandbox/$pid/stop" >/dev/null
  rc=0; out="$(_cel sandbox attach "$id" </dev/null 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "is stopped" || return 1
  # Stopped through Celestial.
  _cel sandbox stop "$id" >/dev/null 2>&1 || { echo "stop failed"; return 1; }
  rc=0; out="$(_cel sandbox attach "$id" </dev/null 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "is stopped" || return 1
  [ ! -e "$T/ssh.argv" ] || { echo "ssh ran for a stopped sandbox"; return 1; }
  assert_eq "$(_tokens | grep -c .)" 0 || { echo "a token was minted for a stopped sandbox"; return 1; }
  rm -rf "$T"
}

_human() { # <cel args...> - cel from a terminal with no agent's marks: the owner at his own shell
  env -u CEL_ROLE -u CEL_INBOX_ME -u CEL_SESSION_ID -u CEL_SANDBOX_ID -u CEL_AGENT_NAME -u CEL_AGENT_PID \
    -u CLAUDECODE -u OMPCODE -u PI_SESSION_ID -u CODEX_SANDBOX \
    script -qec "$(printf '%q ' "$CEL_ROOT/bin/cel" "$@")" /dev/null </dev/null
}
_receipt_set() { # <id> <jq filter> [jq args...] - the receipt changed as the relay or the proxy would
  local f="$SB/receipts/$1.json" q="$2"; shift 2
  jq "$@" "$q" "$f" >"$f.t" && mv "$f.t" "$f"
}

# While the lifecycle judges an agent sandbox in use, each reaper pass tells
# Daytona so (POST /sandbox/<id>/last-activity), so its auto-stop never
# stops the agent mid-work; one not in use gets no refresh, and its finite
# auto-stop interval (made with it) stays the backstop if this host is gone.
test_daytona_an_agent_sandbox_in_use_has_its_activity_refreshed() {
  _dt || return 1
  local id pid n
  _cel sandbox create --provider daytona --owner w1 --workspace demo --agent w1 --image cel-test-snapshot \
    >"$T/out" 2>"$T/err" || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id "$T/out")"; pid="$(jq -r .provider_id "$T/out")"
  jq -e '.autoStopInterval == 130' "$D/create-$pid.json" >/dev/null || { echo "create body wrong:"; cat "$D/create-$pid.json"; return 1; }
  n="$(date +%s)"
  # A model request a minute ago: in use.
  _receipt_set "$id" '.last_active_at = ($n - 60)' --argjson n "$n"
  _cel sandbox reap --once --owner w1 >"$T/reap.json" 2>"$T/err" || { echo "reap failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(_calls ".method == \"POST\" and .path == \"/sandbox/$pid/last-activity\"")" 1 || { cat "$T/reap.json" "$T/err"; return 1; }
  _cel sandbox reap --once --owner w1 >"$T/reap.json" 2>"$T/err" || return 1
  assert_eq "$(_calls ".method == \"POST\" and .path == \"/sandbox/$pid/last-activity\"")" 2 || return 1
  # Nothing through it for 20 minutes and no heartbeat: not in use (nor
  # idle by every rule, so not stopped either) - no refresh.
  _receipt_set "$id" '.last_active_at = ($n - 1200)' --argjson n "$n"
  _cel sandbox reap --once --owner w1 >"$T/reap.json" 2>"$T/err" || return 1
  assert_eq "$(_calls ".method == \"POST\" and .path == \"/sandbox/$pid/last-activity\"")" 2 || return 1
  assert_eq "$(_field "$id" state)" running || return 1
  _no_key_anywhere || return 1
  rm -rf "$T"
}

# Daytona's own end of life (its TTL) is the backstop if this host is gone:
# 10 minutes past the receipt's, from the create on, and moved with it - by
# `caps --ttl` at once, by the reaper's extension, and for an older sandbox
# made without one. One in step is left alone.
_ends() { # <provider id> -> Daytona's autoDestroyAt, in unix seconds
  date -d "$(curl -s -H "Authorization: Bearer $FAKE_DAYTONA_KEY" "$DAYTONA_API_URL/sandbox/$1" | jq -r .autoDestroyAt)" +%s
}
_near() { # <a> <b> - within two minutes of each other
  [ "$(( $1 > $2 ? $1 - $2 : $2 - $1 ))" -le 120 ] || { echo "$1 is not within 2 minutes of $2"; return 1; }
}
_ttl_sets() { _calls ".method == \"POST\" and (.path | test(\"^/sandbox/$1/ttl/[1-9]\"))"; }
test_daytona_daytonas_end_of_life_follows_the_receipts() {
  _dt || return 1
  local id pid jpid n
  _cel sandbox create --provider daytona --owner w1 --workspace demo --agent w1 --image cel-test-snapshot --ttl 60 \
    >"$T/out" 2>"$T/err" || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id "$T/out")"; pid="$(jq -r .provider_id "$T/out")"
  jq -e '.ttlMinutes == 70' "$D/create-$pid.json" >/dev/null || { echo "create body wrong:"; cat "$D/create-$pid.json"; return 1; }
  jpid="$(_cel sandbox create --provider daytona --owner w1 --workspace demo --purpose job --ttl 60 | jq -r .provider_id)"
  _cel sandbox reap --once --owner w1 >"$T/reap.json" 2>"$T/err" || { echo "reap failed: $(cat "$T/err")"; return 1; }
  jq -e '.errors == []' "$T/reap.json" >/dev/null || { cat "$T/reap.json"; return 1; }
  assert_eq "$(_ttl_sets "$pid")" 0 || { echo "an end of life in step was set again"; return 1; }
  # An older agent sandbox made without one gets one.
  curl -s -X POST -H "Authorization: Bearer $FAKE_DAYTONA_KEY" "$DAYTONA_API_URL/sandbox/$pid/ttl/0" >/dev/null
  _cel sandbox reap --once --owner w1 >"$T/reap.json" 2>"$T/err" || return 1
  assert_eq "$(_ttl_sets "$pid")" 1 || { cat "$T/reap.json" "$T/err"; return 1; }
  _near "$(_ends "$pid")" "$(( $(_field "$id" expires_at) + 600 ))" || return 1
  # caps --ttl moves it at once.
  _cel sandbox caps "$id" --ttl 180 >/dev/null 2>"$T/err" || { echo "caps failed: $(cat "$T/err")"; return 1; }
  _near "$(_ends "$pid")" "$(( $(_field "$id" expires_at) + 600 ))" || return 1
  # The reaper's extension of one in use moves it too.
  n="$(date +%s)"
  _receipt_set "$id" '.expires_at = ($n + 600) | .last_active_at = ($n - 60)' --argjson n "$n"
  _cel sandbox reap --once --owner w1 >"$T/reap.json" 2>"$T/err" || return 1
  assert_eq "$(_field "$id" life.extended)" 1 || { cat "$T/reap.json"; return 1; }
  _near "$(_ends "$pid")" "$(( $(_field "$id" expires_at) + 600 ))" || return 1
  # The job's, in step all along, was never set again.
  assert_eq "$(_ttl_sets "$jpid")" 0 || return 1
  rm -rf "$T"
}

# Daytona, not the receipt, says whether a sandbox is stopped: a resume of
# one Daytona stopped while the receipt said running resumes it, and a stop
# of one already stopped there is a stop done; both record it. A stop
# refused for any other reason is still an error.
test_daytona_resume_and_stop_believe_daytona_over_the_receipt() {
  _dt || return 1
  local out id pid rc
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job 2>"$T/err")" || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id <<<"$out")"; pid="$(jq -r .provider_id <<<"$out")"
  curl -s -X POST -H "Authorization: Bearer $FAKE_DAYTONA_KEY" "$DAYTONA_API_URL/sandbox/$pid/stop" >/dev/null
  # The owner's stop: an agent's or a unit's resume records it and refuses.
  rc=0; _cel sandbox resume "$id" </dev/null >"$T/out" 2>"$T/e1" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$(cat "$T/e1")" "until the owner resumes it" || return 1
  assert_eq "$(_field "$id" state)" stopped || return 1
  assert_eq "$(_field "$id" life.provider_stop.by)" daytona || { _cel sandbox status "$id"; return 1; }
  assert_eq "$(_calls ".method == \"POST\" and .path == \"/sandbox/$pid/start\"")" 0 || return 1
  # The owner's own, from his shell, resumes it.
  _human sandbox resume "$id" --owner >"$T/out" 2>&1 || { echo "resume failed: $(cat "$T/out")"; return 1; }
  assert_eq "$(_field "$id" state)" running || return 1
  assert_eq "$(_field "$id" provider_state)" running || return 1
  assert_eq "$(_field "$id" life.provider_stop)" null || return 1
  assert_eq "$(_calls ".method == \"POST\" and .path == \"/sandbox/$pid/start\"")" 1 || return 1
  # Stopped there again; Daytona refuses a second stop (400): it is stopped.
  curl -s -X POST -H "Authorization: Bearer $FAKE_DAYTONA_KEY" "$DAYTONA_API_URL/sandbox/$pid/stop" >/dev/null
  curl -s -H "Authorization: Bearer $FAKE_DAYTONA_KEY" "$DAYTONA_API_URL/sandbox/$pid" >/dev/null
  _receipt_set "$id" 'del(.life.provider_stop)'
  _cel sandbox stop "$id" >"$T/out" 2>"$T/err" || { echo "stop failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(_field "$id" state)" stopped || return 1
  [ "$(_field "$id" life.provider_stop.at)" -gt 0 ] || { _cel sandbox status "$id"; return 1; }
  # And one of a sandbox stopped through Celestial already: the same.
  _receipt_set "$id" '.state = "running"'
  _cel sandbox stop "$id" >"$T/out" 2>"$T/err" || { echo "stop failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(_field "$id" state)" stopped || return 1
  _human sandbox resume "$id" --owner >"$T/out" 2>&1 || { echo "resume failed: $(cat "$T/out")"; return 1; }
  # A 400 for another reason, while it runs: an error, and it stays running.
  printf '{"POST /sandbox/%s/stop": {"status": 400}}' "$pid" >"$D/faults.json"
  rc=0; _cel sandbox stop "$id" >"$T/out" 2>"$T/e400" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_eq "$(_field "$id" state)" running || return 1
  rm -f "$D/faults.json"
  _no_key_anywhere || return 1
  rm -rf "$T"
}

# THE OWNER'S RESUME IS HIS START AT DAYTONA'S DASHBOARD. An agent sandbox
# the owner stopped (here: Daytona stopped it on its own, which the reaper
# records as his stop) that Daytona then says is running, with no resume of
# ours under way, was started by someone: Daytona's audit log says who. A
# user with no API key is the owner at the dashboard (agents hold the API
# key, never his login): his resume - his stop cleared, life.resumed_by
# "owner (dashboard)", the agent's runtime started again. A start with the
# API key, none in the log, or a log that cannot be read is not his: it is
# recorded running with life.provider_start, its agent NOT started, root
# told once; later passes look at the log again.
_owner_box() { # -> id, pid: an agent sandbox for w1 in demo, with a tmux and a launch, stopped by Daytona itself
  _cel sandbox create --provider daytona --owner w1 --workspace demo --agent w1 --image cel-test-snapshot \
    >"$T/out" 2>"$T/err" || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id "$T/out")"; pid="$(jq -r .provider_id "$T/out")"
  # tmux in the sandbox: no session, and each call kept in /cel/tmux.log.
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"$CEL_ROOT/tmux.log"\n[ "$1" != has-session ]\n' >"$T/tmux"
  printf '#!/bin/sh\nexit 0\n' >"$T/launch.sh"
  _cel sandbox put "$id" "$T/tmux" /cel/bin/tmux --mode 0755 >/dev/null || return 1
  _cel sandbox put "$id" "$T/launch.sh" /cel/state/launch.sh --mode 0755 >/dev/null || return 1
  curl -s -X POST -H "Authorization: Bearer $FAKE_DAYTONA_KEY" "$DAYTONA_API_URL/sandbox/$pid/stop" >/dev/null
  curl -s -H "Authorization: Bearer $FAKE_DAYTONA_KEY" "$DAYTONA_API_URL/sandbox/$pid" >/dev/null
  _cel sandbox reap --once --owner w1 >"$T/reap.json" 2>"$T/err" || { echo "reap failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(_field "$id" life.stopped_by)" owner || { cat "$T/reap.json"; _cel sandbox status "$id"; return 1; }
}
_relaunched() { cat "$D/sb/$pid/root/cel/tmux.log" 2>/dev/null | grep -c "^new-session" || true; }
_started_notes() { jq -c 'select(.to == "root")' "$T/inbox/demo.jsonl" 2>/dev/null | grep -c "was started at daytona" || true; }
_reap_w1() { _cel sandbox reap --once --owner w1 >"$T/reap.json" 2>"$T/err" || { echo "reap failed: $(cat "$T/err")"; return 1; }; }

test_daytona_a_dashboard_start_is_the_owners_resume_and_relaunches_the_agent() {
  _dt || return 1
  local id pid
  _owner_box || return 1
  curl -s -X POST -d "{\"id\":\"$pid\"}" "$DAYTONA_API_URL/_fake/start" >/dev/null
  _reap_w1 || return 1
  jq -e --arg id "$id" '.owner_resumed == [$id]' "$T/reap.json" >/dev/null || { cat "$T/reap.json" "$T/err"; return 1; }
  assert_eq "$(_field "$id" state)" running || return 1
  assert_eq "$(_field "$id" life.resumed_by)" "owner (dashboard)" || { _cel sandbox status "$id"; return 1; }
  [ "$(_field "$id" life.resumed_at)" -gt 0 ] || return 1
  assert_eq "$(_field "$id" life.stopped_by)" null || return 1
  assert_eq "$(_field "$id" life.provider_stop)" null || return 1
  assert_eq "$(_field "$id" life.provider_start)" null || return 1
  assert_contains "$(_field "$id" note)" "owner@example.com" || return 1
  assert_eq "$(_relaunched)" 1 || { echo "its runtime was not started again"; cat "$D/sb/$pid/root/cel/tmux.log"; return 1; }
  # The audit log was asked, read-only, of the sandbox's own organization.
  [ "$(_calls '.method == "GET" and (.path | test("^/audit/organizations/org-[^?]+[?]targetId%5Beq%5D="))')" -ge 1 ] || return 1
  # And it stays running: the next pass does nothing more.
  _reap_w1 || return 1
  assert_eq "$(_relaunched)" 1 || return 1
  assert_eq "$(_started_notes)" 0 || return 1
  _no_key_anywhere || return 1
  rm -rf "$T"
}

test_daytona_a_start_with_the_api_key_is_not_the_owners() {
  _dt || return 1
  local id pid rc out
  _owner_box || return 1
  # The key every agent can reach, at Daytona's API: the key's user, and the key.
  curl -s -X POST -H "Authorization: Bearer $FAKE_DAYTONA_KEY" "$DAYTONA_API_URL/sandbox/$pid/start" >/dev/null
  curl -s -H "Authorization: Bearer $FAKE_DAYTONA_KEY" "$DAYTONA_API_URL/sandbox/$pid" >/dev/null
  _reap_w1 || return 1
  jq -e --arg id "$id" '.provider_started == [$id] and (.owner_resumed // []) == []' "$T/reap.json" >/dev/null || { cat "$T/reap.json" "$T/err"; return 1; }
  assert_eq "$(_field "$id" state)" running || return 1
  assert_contains "$(_field "$id" life.provider_start.why)" "API key" || { _cel sandbox status "$id"; return 1; }
  assert_eq "$(_field "$id" life.stopped_by)" owner || return 1
  assert_eq "$(_field "$id" life.resumed_by)" null || return 1
  assert_eq "$(_relaunched)" 0 || { echo "an API-key start relaunched the agent"; return 1; }
  assert_eq "$(_started_notes)" 1 || return 1
  # No relay for it, no attach; told once, however many passes.
  rc=0; out="$(_cel sandbox attach "$id" </dev/null 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an attach reached it"; return 1; }
  assert_contains "$out" "its agent was not started" || return 1
  _reap_w1 || return 1
  assert_eq "$(_started_notes)" 1 || return 1
  assert_eq "$(_relaunched)" 0 || return 1
  _no_key_anywhere || return 1
  rm -rf "$T"
}

test_daytona_a_start_missing_from_the_audit_log_is_not_relaunched() {
  _dt || return 1
  local id pid
  _owner_box || return 1
  # Started, and no entry for it.
  curl -s -X POST -d "{\"id\":\"$pid\",\"by\":\"none\"}" "$DAYTONA_API_URL/_fake/start" >/dev/null
  _reap_w1 || return 1
  jq -e --arg id "$id" '.provider_started == [$id]' "$T/reap.json" >/dev/null || { cat "$T/reap.json" "$T/err"; return 1; }
  assert_contains "$(_field "$id" life.provider_start.why)" "no start of it" || { _cel sandbox status "$id"; return 1; }
  assert_eq "$(_relaunched)" 0 || return 1
  _reap_w1 || return 1
  assert_eq "$(_started_notes)" 1 || { jq -c 'select(.to == "root")' "$T/inbox/demo.jsonl"; return 1; }
  assert_eq "$(_field "$id" state)" running || return 1
  # Stopped again, it is the owner's stop again, the start forgotten.
  curl -s -X POST -H "Authorization: Bearer $FAKE_DAYTONA_KEY" "$DAYTONA_API_URL/sandbox/$pid/stop" >/dev/null
  curl -s -H "Authorization: Bearer $FAKE_DAYTONA_KEY" "$DAYTONA_API_URL/sandbox/$pid" >/dev/null
  _reap_w1 || return 1
  assert_eq "$(_field "$id" state)" stopped || return 1
  assert_eq "$(_field "$id" life.provider_start)" null || return 1
  # A log that cannot be read: the same, never the owner's.
  printf '{"GET /audit/": {"status": 503}}' >"$D/faults.json"
  curl -s -X POST -d "{\"id\":\"$pid\"}" "$DAYTONA_API_URL/_fake/start" >/dev/null
  _reap_w1 || return 1
  assert_contains "$(_field "$id" life.provider_start.why)" "could not be read" || { _cel sandbox status "$id"; return 1; }
  assert_eq "$(_relaunched)" 0 || return 1
  assert_eq "$(_started_notes)" 2 || return 1
  # Readable again, the log shows the owner's dashboard start: his resume.
  rm -f "$D/faults.json"
  _reap_w1 || return 1
  assert_eq "$(_field "$id" life.resumed_by)" "owner (dashboard)" || { cat "$T/reap.json"; _cel sandbox status "$id"; return 1; }
  assert_eq "$(_field "$id" life.provider_start)" null || return 1
  assert_eq "$(_relaunched)" 1 || return 1
  assert_eq "$(_started_notes)" 2 || return 1
  _no_key_anywhere || return 1
  rm -rf "$T"
}

# A REFUSED AUDIT READ IS NOT ASKED ON EVERY PASS. Daytona's audit log refuses
# a project key (and any plan but Enterprise) with 403. That answer says nothing
# of who started the sandbox, and it changes only with the key or the plan, so
# the reaper remembers it on the receipt and asks again once the key changes or
# the refusal is a day old. Three passes read the log once and root is told
# once. A failure that is not a refusal is asked again: see the unit tests.
test_daytona_a_refused_audit_log_is_asked_once_not_on_every_pass() {
  _dt || return 1
  local id pid
  _owner_box || return 1
  printf '{"GET /audit/": {"status": 403}}' >"$D/faults.json"
  curl -s -X POST -d "{\"id\":\"$pid\",\"by\":\"none\"}" "$DAYTONA_API_URL/_fake/start" >/dev/null
  _reap_w1 || return 1
  _reap_w1 || return 1
  _reap_w1 || return 1
  assert_eq "$(_calls '.method == "GET" and (.path | test("^/audit/organizations/"))')" 1 || { echo "the refused log was asked on every pass"; return 1; }
  assert_eq "$(_started_notes)" 1 || return 1
  _no_key_anywhere || return 1
  rm -rf "$T"
}

# ANOTHER READ'S 403 IS NOT THE AUDIT LOG'S. The sandbox itself is read first, for
# its organization: refused once (a proxy's 403), the log was never asked, so
# nothing is remembered and the next pass reads the owner's start.
test_daytona_a_refusal_before_the_audit_log_is_asked_again_on_the_next_pass() {
  _dt || return 1
  local id pid
  _owner_box || return 1
  printf '{"GET /sandbox/%s": {"status": 403}}' "$pid" >"$D/faults.json"
  curl -s -X POST -d "{\"id\":\"$pid\"}" "$DAYTONA_API_URL/_fake/start" >/dev/null
  _reap_w1 || return 1
  assert_contains "$(_field "$id" life.provider_start.why)" "could not be read" || { _cel sandbox status "$id"; return 1; }
  assert_eq "$(_field "$id" life.audit_refused)" null || return 1
  assert_eq "$(_calls '.method == "GET" and (.path | test("^/audit/"))')" 0 || return 1
  rm -f "$D/faults.json"
  _reap_w1 || return 1
  assert_eq "$(_field "$id" life.resumed_by)" "owner (dashboard)" || { cat "$T/reap.json"; _cel sandbox status "$id"; return 1; }
  rm -rf "$T"
}

# A program cannot be written over while it runs (Linux: ETXTBSY); a put of
# an executable goes in beside it under a temporary name and is renamed over
# it, so a running cel relay keeps the old file until it starts again.
# Leftovers of earlier tries (.prev-*, old temporary names) are removed.
test_daytona_an_executable_is_put_beside_a_busy_one_and_renamed_over_it() {
  _dt || return 1
  local out id pid bin
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job 2>"$T/err")" || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id <<<"$out")"; pid="$(jq -r .provider_id <<<"$out")"
  bin="$D/sb/$pid/root/cel/bin"
  printf 'one\n' >"$T/one"; printf 'two\n' >"$T/two"
  _cel sandbox put "$id" "$T/one" /cel/bin/cel --mode 0755 >/dev/null 2>"$T/err" || { echo "put failed: $(cat "$T/err")"; return 1; }
  printf '/cel/bin/cel\n' >"$D/busy"
  : >"$bin/cel.prev-261205"
  _cel sandbox put "$id" "$T/two" /cel/bin/cel --mode 0755 >/dev/null 2>"$T/err" || { echo "put over a busy program failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(cat "$bin/cel")" two || return 1
  assert_eq "$(stat -c %a "$bin/cel")" 755 || return 1
  [ ! -e "$bin/cel.prev-261205" ] || { echo "a .prev leftover was kept"; return 1; }
  assert_eq "$(find "$bin" -name '.cel.*' | grep -c .)" 0 || { echo "a temporary file was left:"; ls -la "$bin"; return 1; }
  rm -rf "$T"
}

# --- spend, the ceiling and the workspace switch (fake provider) ---

_fk() { # -> T, SB; the fake provider
  rt_fixture_install || return 1
  T="$(mktemp -d)"; SB="$XDG_DATA_HOME/cel/sandbox"
  printf 'workspaces:\n  ops:\n    path: %s\n' "$T/ops" >"$XDG_DATA_HOME/cel/registry.yaml"
  export CEL_SANDBOX_FAKE_DIR="$T/fake" DOCKER_HOST="unix://$T/no-docker.sock" CEL_INBOX_DIR="$T/inbox" DAYTONA_API_KEY=""
  unset CEL_SANDBOX_FAKE_FAIL CEL_SANDBOX_NOW DAYTONA_API_URL
}
_cost() { # <id> <usd> - the provider now says this sandbox has cost <usd>; booked by the reaper's pass
  jq --argjson u "$2" '.cost_usd = $u' "$T/fake/fake-$1/meta.json" >"$T/m" && mv "$T/m" "$T/fake/fake-$1/meta.json"
  _cel sandbox reap --once >/dev/null
}
_who() { # who was sent a spend notice, and as what kind: [to, kind] per notice, sorted (a status is the reaper's word on a sandbox it ended)
  cat "$T"/inbox/*.jsonl 2>/dev/null | jq -sc '[.[] | select(.from == "cel-sandbox" and .kind != "status") | [.to, .kind]] | sort'
}
_said() { # what the spend notices said, oldest first
  cat "$T"/inbox/*.jsonl | jq -r 'select(.from == "cel-sandbox") | .happened // .message'
}

test_sandbox_spend_notice_once_per_50_crossing_and_not_again() {
  _fk || return 1
  local a b m before
  a="$(_cel sandbox create --provider fake --owner alice --workspace ws-a --purpose job | jq -r .id)"
  b="$(_cel sandbox create --provider fake --owner bob --purpose job | jq -r .id)"
  _cost "$a" 30; assert_eq "$(_who)" "[]" || return 1
  # USD 55: the owner's notice of the USD 50 step, and the half-ceiling mark to root and to the top spender (alice, who has a mailbox).
  _cost "$b" 25
  assert_eq "$(_who)" '[["alice","escalation"],["owner","decision"],["root","escalation"]]' || { echo "at USD 55: $(_who)"; return 1; }
  m="$(_said)"
  assert_contains "$m" "passed USD 50" || return 1
  assert_contains "$m" "USD 55.00 so far" || return 1
  assert_contains "$m" "alice USD 30.00, bob USD 25.00" || return 1
  assert_contains "$m" "cel sandbox stop --all" || return 1
  assert_contains "$m" "reached half of the USD 100 ceiling (USD 50.00): USD 55.00 so far" || return 1
  # A routine notice for the owner: told, never asked; the month's share a key.
  assert_eq "$(cat "$T"/inbox/*.jsonl | jq -c 'select(.from == "cel-sandbox" and .to == "owner") | [.kind, .to, .routine, .notice, .options, .group_key[0:14]]' | head -1)" \
    '["decision","owner",true,"spend",[],"sandbox-spend-"]' || return 1
  # More spend in the same step, and booking again: nothing more.
  before="$(_who)"
  _cost "$a" 40; _cost "$a" 40; _cel sandbox reap --once >/dev/null
  assert_eq "$(_who)" "$before" || { echo "a notice without a new crossing: $(_who)"; return 1; }
  # A new month starts over: its first crossing is said again, to the owner and to root (bob has no mailbox, so the mark goes to root alone).
  CEL_SANDBOX_NOW=$(( $(date +%s) + 40 * 86400 )) _cost "$b" 90
  assert_eq "$(_who)" '[["alice","escalation"],["owner","decision"],["owner","decision"],["root","escalation"],["root","escalation"]]' || { echo "the next month's crossing: $(_who)"; return 1; }
  rm -rf "$T"
}

test_sandbox_spend_past_the_ceiling_in_one_booking_says_the_ceiling_alone() {
  _fk || return 1
  local a before
  a="$(_cel sandbox create --provider fake --owner alice --workspace ws-a --purpose job | jq -r .id)"
  # 0 to past the ceiling in one booking: the ceiling's notice to root and to the top spender, and no half or three-quarters mark.
  _cost "$a" 150
  assert_eq "$(_who)" '[["alice","escalation"],["root","escalation"]]' || { echo "one booking past the ceiling: $(_who)"; return 1; }
  assert_eq "$(_said | grep -c "reached the USD 100 ceiling")" 2 || return 1
  assert_eq "$(_said | grep -c "reached half\|three quarters")" 0 || { echo "a mark went with the ceiling"; return 1; }
  # The next booking, still past it: nothing more.
  before="$(_who)"
  _cost "$a" 160
  assert_eq "$(_who)" "$before" || { echo "said again: $(_who)"; return 1; }
  rm -rf "$T"
}

test_sandbox_ceiling_refuses_paid_creates_and_resumes_but_leaves_running_ones() {
  _fk || return 1
  local a b rc out
  a="$(_cel sandbox create --provider fake --owner alice --workspace ws-a --purpose job | jq -r .id)"
  b="$(_cel sandbox create --provider fake --owner bob --purpose job | jq -r .id)"
  _cel sandbox stop "$b" >/dev/null || return 1
  # USD 60: the owner's notice of the USD 50 step, and the half mark to root and the top spender.
  _cost "$a" 60
  assert_eq "$(_who)" '[["alice","escalation"],["owner","decision"],["root","escalation"]]' || { echo "at USD 60: $(_who)"; return 1; }
  # Past the default USD 100 ceiling: the ceiling's notice to root and to alice, and no mark with it.
  _cost "$a" 101
  assert_eq "$(_who)" '[["alice","escalation"],["alice","escalation"],["owner","decision"],["root","escalation"],["root","escalation"]]' || { echo "past the ceiling: $(_who)"; return 1; }
  assert_eq "$(_said | grep -c "reached the USD 100 ceiling")" 2 || return 1
  assert_eq "$(_said | grep -c "reached half\|three quarters")" 2 || { echo "a mark went with the ceiling"; return 1; }
  # The ceiling is an item of its own, not an update rolled into the USD 50
  # notice: an escalation to root and to the top spender, since new paid
  # sandboxes are now refused.
  assert_eq "$(cat "$T"/inbox/*.jsonl | jq -sc '[.[] | select(.from == "cel-sandbox") | [.kind, .to]] | sort')" '[["decision","owner"],["escalation","alice"],["escalation","alice"],["escalation","root"],["escalation","root"]]' || return 1
  assert_eq "$(cat "$T"/inbox/*.jsonl | jq -sr '[.[] | select(.from == "cel-sandbox") | .fp] | unique | length')" 3 || return 1
  rc=0; out="$(_cel sandbox create --provider fake --owner alice --purpose job 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "USD 100.00 monthly ceiling" || return 1
  assert_contains "$out" "sandbox.monthly_ceiling_usd" || return 1
  assert_eq "$(ls "$SB/receipts"/*.json | wc -l)" 2 || { echo "a refused create left a receipt"; return 1; }
  rc=0; out="$(_cel sandbox resume "$b" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "resume refused" || return 1
  # The running one is untouched, by the refusals and by the reaper.
  _cel sandbox reap --once >/dev/null
  assert_eq "$(_cel sandbox status "$a" | jq -r '.state + " " + .provider_state')" "running running" || return 1
  # One ceiling notice to each reader, however often it refuses.
  assert_eq "$(_said | grep -c "reached the USD 100 ceiling")" 2 || { echo "the ceiling was said more than once"; return 1; }
  # The one-step stop the notice names.
  out="$(_cel sandbox stop --all)" || { echo "stop --all failed: $out"; return 1; }
  assert_eq "$(jq -r '.stopped | join(",")' <<<"$out")" "$a" || return 1
  # The figure is the owner's: raised, creates go again; unreadable, they stop.
  mkdir -p "$XDG_DATA_HOME/cel"
  printf 'sandbox:\n  monthly_ceiling_usd: 500\n' >"$XDG_DATA_HOME/cel/config.yaml"
  _cel sandbox create --provider fake --owner alice --purpose job >/dev/null || { echo "a raised ceiling still refused"; return 1; }
  printf 'sandbox:\n  monthly_ceiling_usd: plenty\n' >"$XDG_DATA_HOME/cel/config.yaml"
  rc=0; out="$(_cel sandbox create --provider fake --owner alice --purpose job 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "cannot be read" || return 1
  rm -rf "$T"
}

test_sandbox_workspace_that_turned_sandboxes_off_is_refused() {
  _fk || return 1
  local w rc out
  for w in closed picky open; do mkdir -p "$T/ws/$w"; done
  printf 'name: closed\nsandbox:\n  allowed: false\n' >"$T/ws/closed/workspace.yaml"
  printf 'name: picky\nsandbox:\n  providers: [local-docker]\n' >"$T/ws/picky/workspace.yaml"
  printf 'name: open\nkind: client\n' >"$T/ws/open/workspace.yaml"
  mkdir -p "$XDG_DATA_HOME/cel"
  printf 'workspaces:\n  closed:\n    path: %s\n  picky:\n    path: %s\n  open:\n    path: %s\n' \
    "$T/ws/closed" "$T/ws/picky" "$T/ws/open" >"$XDG_DATA_HOME/cel/registry.yaml"
  rc=0; out="$(_cel sandbox create --provider fake --owner alice --workspace closed --purpose job 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "sandboxes are turned off for this workspace" || return 1
  rc=0; out="$(_cel sandbox create --provider fake --owner alice --workspace picky --purpose job 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "only on: local-docker" || return 1
  # A job too: nothing leaves for a workspace that said no.
  git init -q -b main "$T/repo" && printf 'x\n' >"$T/repo/f" && git -C "$T/repo" add f && git -C "$T/repo" commit -qm x
  rc=0; out="$(_cel sandbox dispatch --provider fake --repo "$T/repo" --to x --workspace closed --cmd true 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "sandboxes are turned off" || return 1
  [ ! -d "$SB/receipts" ] || [ -z "$(ls "$SB/receipts"/*.json 2>/dev/null)" ] || { echo "a refused create left a receipt"; return 1; }
  [ ! -f "$T/fake/calls.log" ] || { echo "the provider was asked anyway"; return 1; }
  # On by default, client workspaces included.
  _cel sandbox create --provider fake --owner alice --workspace open --purpose job >/dev/null || { echo "a default workspace was refused"; return 1; }
  # A switch it cannot read refuses.
  printf 'name: open\nsandbox:\n  allowed: maybe\n' >"$T/ws/open/workspace.yaml"
  rc=0; out="$(_cel sandbox create --provider fake --owner alice --workspace open --purpose job 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "sandbox.allowed must be true or false" || return 1
  rm -rf "$T"
}

# Everything under the sandbox folder, by name and content: what a read must not change.
_tree_sum() { (cd "$SB" && find . -type f -print0 | sort -z | xargs -0 sha256sum); }

# A refused create says the highest figure and, when it is more than the measured part, that part too.
test_sandbox_refusal_names_the_highest_and_the_measured_when_they_differ() {
  _fk || return 1
  local now m rc=0 out
  now="$(date +%s)"; m="$(date -u +%Y-%m)"
  mkdir -p "$SB"
  printf '{"ts":%s,"month":"%s","sandbox":"sbx-gap","owner":"alice","provider":"daytona","kind":"compute","usd":120,"secs":0,"measured_usd":30}\n' "$now" "$m" >>"$SB/spend.jsonl"
  out="$(_cel sandbox create --provider fake --owner bob --purpose job 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "USD 120.00 at most (USD 30.00 measured)" || { echo "$out"; return 1; }
  rm -rf "$T"
}

# `cost` only shows: two asks leave the ledger and the meters as they were, and say the same.
test_sandbox_cost_books_nothing_and_says_the_same_whoever_asks() {
  _fk || return 1
  local id snap0 snap1 out1 out2
  id="$(_cel sandbox create --provider fake --owner alice --purpose job | jq -r .id)"
  jq '.cost_usd = 5' "$T/fake/fake-$id/meta.json" >"$T/m" && mv "$T/m" "$T/fake/fake-$id/meta.json"
  snap0="$(_tree_sum)"
  out1="$(_cel sandbox cost "$id")" || return 1
  out2="$(_cel sandbox cost "$id")" || return 1
  snap1="$(_tree_sum)"
  assert_eq "$snap1" "$snap0" || { echo "cost changed the sandbox's files"; return 1; }
  assert_eq "$out1" "$out2" || return 1
  assert_eq "$(jq '[.compute_usd, .spent_usd] | map(. == 5)' -c <<<"$out1")" '[true,true]' || { echo "$out1"; return 1; }
  rm -rf "$T"
}
