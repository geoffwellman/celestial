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
  export DOCKER_HOST="unix://$T/no-docker.sock" CEL_INBOX_DIR="$T/inbox"
  export FAKE_DAYTONA_KEY="dtn_test_key_$RANDOM$RANDOM" DAYTONA_API_KEY=""
  # The egress probe's hosts: a port nothing listens on, so locked down.
  export CEL_SANDBOX_DAYTONA_EGRESS_PROBES="http://127.0.0.1:1/"
  unset CEL_SANDBOX_FAKE_DIR CEL_SANDBOX_FAKE_FAIL CEL_SANDBOX_NOW CEL_SANDBOX_DEADLINE_SECS CEL_SANDBOX_DAYTONA_RETRIES
  python3 "$CEL_ROOT/tests/lib/fake_daytona.py" "$D" 2>"$T/fake.err" &
  _wait_file "$D/port" || { echo "the fake Daytona did not start"; cat "$T/fake.err"; return 1; }
  export DAYTONA_API_URL="http://127.0.0.1:$(cat "$D/port")"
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
  # The lock-down was checked from inside, and the receipt says so.
  assert_eq "$(jq -r .egress_verified "$T/out")" true || return 1
  grep -qF "curl -s -o /dev/null -m 10 -w '%{http_code}'" "$D/commands.log" || { echo "no egress probe ran"; return 1; }
  # Labelled with its owner, workspace and receipt id; named by the receipt
  # id; Daytona's own lifetime and idle limits just past the reaper's (in
  # minutes); never deleted for being stopped; no egress at all; no snapshot
  # named for a job.
  jq -e --arg id "$id" '.labels == {"cel.sandbox": $id, "cel.owner": "alice", "cel.workspace": "demo", "cel.managed": "celestial"}
      and .name == ("cel-" + $id)
      and .ttlMinutes == 70 and .autoStopInterval == 130 and .autoDeleteInterval == -1
      and .networkBlockAll == true and (has("networkAllowList") | not) and (has("domainAllowList") | not)
      and (has("snapshot") | not)' "$D/create-$pid.json" >/dev/null \
    || { echo "create body wrong:"; cat "$D/create-$pid.json"; return 1; }
  # /cel made writable for the sandbox's own user, by a toolbox session command.
  grep -q 'mkdir -p /cel' "$D/commands.log" || { echo "/cel was not made"; return 1; }
  assert_eq "$(_calls '.auth == false')" 0 || { echo "a request went without the key"; return 1; }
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
  # cost: size times running time, booked in the ledger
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

_not_locked_down_but_kept() { # <probe URLs> - the owner's choice B: kept, and said so
  local out
  export CEL_SANDBOX_DAYTONA_EGRESS_PROBES="$1"
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job 2>"$T/err")" \
    || { echo "create failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(jq -r .egress_verified <<<"$out")" false || return 1
  assert_contains "$(jq -r .note <<<"$out")" "network lock-down not in force on this Daytona org (Tier 1/2): the sandbox can reach Daytona's essential-services list" || return 1
  assert_contains "$(jq -r .note <<<"$out")" "curl yes" || { echo "the probe's result is not on the receipt"; return 1; }
  assert_eq "$(_cel sandbox status "$(jq -r .id <<<"$out")" | jq -r .egress_verified)" false || return 1
  assert_eq "$(_destroys)" 0 || { echo "the sandbox was destroyed"; return 1; }
}

test_daytona_a_sandbox_that_reaches_the_probe_hosts_is_kept_and_marked() {
  _dt || return 1
  # Daytona's Tier 1 and 2: the organisation's own egress policy overrides a
  # sandbox's, so a probe host answers from inside.
  _not_locked_down_but_kept "http://127.0.0.1:1/,$DAYTONA_API_URL/_fake/ping" || return 1
  rm -rf "$T"
}

test_daytona_a_probe_host_answering_an_http_error_counts_as_reached() {
  _dt || return 1
  # A 403 (or any HTTP answer) came from the host: the network let the
  # sandbox out, so the lock-down is not in force.
  _not_locked_down_but_kept "$DAYTONA_API_URL/_fake/forbidden" || return 1
  rm -rf "$T"
}

test_daytona_a_model_proxy_the_sandbox_cannot_reach_is_refused() {
  _dt || return 1
  local rc=0 out
  # The org's network keeps the sandbox from the model proxy: said loudly,
  # and what Daytona made goes to the reaper.
  mkdir -p "$XDG_DATA_HOME/cel"
  printf 'sandbox:\n  proxy_public_url: http://127.0.0.1:1/cel-proxy\n' >"$XDG_DATA_HOME/cel/config.yaml"
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job --models m1 --max-requests 1 --max-tokens 10 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "a token sandbox that cannot reach the proxy was kept: $out"; return 1; }
  assert_contains "$out" "this Daytona org's network policy does not let sandboxes reach the model proxy at 127.0.0.1; options: Tier 3, or a per-sandbox OpenRouter key" || return 1
  _cel sandbox reap --once >/dev/null 2>&1 || true
  assert_eq "$(_destroys)" 1 || { echo "the sandbox was not destroyed"; return 1; }
  rm -rf "$T"
}

_org_network_kept() { # <create output> <first-try field> - a Tier 1/2 org: two creates, the second bare
  assert_eq "$(jq -r .network_policy <<<"$1")" org || return 1
  assert_eq "$(jq -r .egress_verified <<<"$1")" false || return 1
  assert_contains "$(jq -r .note <<<"$1")" "network lock-down not in force on this Daytona org (Tier 1/2)" || return 1
  assert_eq "$(grep -c . "$D/sandbox-posts.log")" 2 || { echo "not exactly two creates:"; cat "$D/sandbox-posts.log"; return 1; }
  sed -n 1p "$D/sandbox-posts.log" | jq -e --arg f "$2" 'has($f)' >/dev/null || { echo "the first create did not ask for $2"; return 1; }
  sed -n 2p "$D/sandbox-posts.log" | jq -e 'has("networkBlockAll") or has("networkAllowList") or has("domainAllowList") | not' >/dev/null \
    || { echo "the second create still carried a network field"; return 1; }
  # The same receipt id, so the same name: one sandbox, not two.
  assert_eq "$(jq -r .name "$D/sandbox-posts.log" | sort -u | grep -c .)" 1 || return 1
  assert_eq "$(_destroys)" 0 || { echo "the sandbox was destroyed"; return 1; }
}

test_daytona_a_tier_locked_org_takes_a_job_without_its_network_fields() {
  _dt || return 1
  local out
  # daytona.io Tier 1/2 refuses any sandbox-level network field with a 400:
  # the owner's choice B makes the sandbox anyway, under the org's policy.
  : >"$D/tier-locked"
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job 2>"$T/err")" || { echo "create failed: $(cat "$T/err")"; return 1; }
  _org_network_kept "$out" networkBlockAll || return 1
  assert_eq "$(_cel sandbox status "$(jq -r .id <<<"$out")" | jq -r .network_policy)" org || return 1
  rm -rf "$T"
}

test_daytona_a_tier_locked_org_takes_a_token_sandbox_that_reaches_the_proxy() {
  _dt || return 1
  local out
  : >"$D/tier-locked"
  # The proxy's public URL: here the fake itself, which answers (401) - reached.
  mkdir -p "$XDG_DATA_HOME/cel"
  printf 'sandbox:\n  proxy_public_url: %s/cel-proxy\n' "$DAYTONA_API_URL" >"$XDG_DATA_HOME/cel/config.yaml"
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job --models m1 --max-requests 1 --max-tokens 10 2>"$T/err")" \
    || { echo "create failed: $(cat "$T/err")"; return 1; }
  _org_network_kept "$out" networkAllowList || return 1
  # The proxy was probed from inside.
  grep -qF "$DAYTONA_API_URL/cel-proxy" "$D/commands.log" || { echo "the proxy was not probed"; return 1; }
  rm -rf "$T"
}

test_daytona_a_tier_locked_org_that_cannot_reach_the_proxy_is_refused() {
  _dt || return 1
  local rc=0 out
  : >"$D/tier-locked"
  mkdir -p "$XDG_DATA_HOME/cel"
  printf 'sandbox:\n  proxy_public_url: http://127.0.0.1:1/cel-proxy\n' >"$XDG_DATA_HOME/cel/config.yaml"
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job --models m1 --max-requests 1 --max-tokens 10 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "kept: $out"; return 1; }
  assert_contains "$out" "does not let sandboxes reach the model proxy at 127.0.0.1" || return 1
  _cel sandbox reap --once >/dev/null 2>&1 || true
  assert_eq "$(_destroys)" 1 || { echo "the sandbox was not destroyed"; return 1; }
  rm -rf "$T"
}

test_daytona_a_proxy_refusing_the_connect_counts_as_blocked() {
  _dt || return 1
  local out
  # An egress proxy that refuses the CONNECT (403): no answer from the host
  # itself, so blocked.
  : >"$D/connect-refused"
  export CEL_SANDBOX_DAYTONA_EGRESS_PROBES="https://registry.example.invalid/"
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job 2>"$T/err")" || { echo "create failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(jq -r .egress_verified <<<"$out")" true || return 1
  [ "$(_calls '.method == "CONNECT"')" -ge 1 ] || { echo "the probe did not go through the refusing proxy"; return 1; }
  rm -rf "$T"
}

test_daytona_provider_check_reads_and_shows_no_secret() {
  _dt || return 1
  local out
  curl -s -X POST -d '{"labels":{"cel.sandbox":"sbx-x","cel.owner":"secret-owner"}}' "$DAYTONA_API_URL/_fake/seed" >/dev/null
  out="$(_cel sandbox provider-check --provider daytona 2>"$T/err")" || { echo "provider-check failed: $(cat "$T/err")"; return 1; }
  jq -e '.auth == "ok" and .organization_header == "not sent" and .sandboxes.count == 1 and .sandboxes.celestial == 1
      and .sandboxes.states == ["started"] and (.organization.error | test("HTTP 401"))
      and (.api_key.permissions | index("write:sandboxes"))' <<<"$out" >/dev/null \
    || { echo "provider-check printed: $out"; return 1; }
  # Only reads; no key, no label value.
  assert_eq "$(_calls '.method != "GET"')" 1 || { echo "provider-check changed something"; return 1; }
  ! grep -qF "$FAKE_DAYTONA_KEY" <<<"$out" || { echo "the key reached the output"; return 1; }
  ! grep -qF secret-owner <<<"$out" || { echo "a label value reached the output"; return 1; }
  rm -rf "$T"
}

test_daytona_a_network_policy_daytona_did_not_apply_is_refused() {
  _dt || return 1
  local rc=0 out
  : >"$D/policy-error"
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "network policy" || return 1
  # What Daytona made goes to the reaper.
  _cel sandbox reap --once >/dev/null 2>&1 || true
  assert_eq "$(_destroys)" 1 || { echo "the sandbox with no lock-down was not destroyed"; return 1; }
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

# A gateway stand-in that records the path it was asked for.
_fake_gateway() { # <port file> <seen file>
  python3 - "$1" "$2" <<'PY' &
import http.server, json, sys
port_file, seen = sys.argv[1], sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        self.rfile.read(int(self.headers.get("content-length", 0)))
        with open(seen, "a") as f:
            f.write(self.path + "\n")
        body = json.dumps({"ok": True, "usage": {"input_tokens": 3, "output_tokens": 4}}).encode()
        self.send_response(200); self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(port_file, "w").write(str(s.server_address[1]))
s.serve_forever()
PY
}

test_daytona_model_access_goes_through_the_public_proxy_path_alone() {
  _dt || return 1
  local out id pid tok pport i
  _fake_gateway "$T/gport" "$T/seen"; _wait_file "$T/gport" || { echo "gateway stand-in did not start"; return 1; }
  pport="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
  CEL_GATEWAY_KEY=gw-secret CEL_SANDBOX_GATEWAY="http://127.0.0.1:$(cat "$T/gport")" CEL_SANDBOX_PROXY_ADDR="127.0.0.1:$pport" \
    "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-proxy 2>"$T/proxy.log" &
  for i in $(seq 1 50); do grep -q listening "$T/proxy.log" && break; sleep 0.1; done
  # The public URL a remote sandbox is given (here the proxy itself, on
  # loopback, under the public prefix: what the funnel forwards to).
  mkdir -p "$XDG_DATA_HOME/cel"
  printf 'sandbox:\n  proxy_public_url: http://127.0.0.1:%s/cel-proxy\n' "$pport" >"$XDG_DATA_HOME/cel/config.yaml"
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job --models m1 --max-requests 2 --max-tokens 500 2>"$T/err")" \
    || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id <<<"$out")"; pid="$(jq -r .provider_id <<<"$out")"; tok="$(jq -r .token <<<"$out")"
  assert_eq "$(jq -r .model_base_url <<<"$out")" "http://127.0.0.1:$pport/cel-proxy" || return 1
  # The firewall lets it reach the proxy's host and nothing else: an IPv4
  # host is a /32 CIDR allow list (a name would be a domain allow list).
  jq -e '.networkAllowList == "127.0.0.1/32" and (has("domainAllowList") | not) and (.networkBlockAll // false) == false
      and .env.CEL_MODEL_BASE_URL == "'"http://127.0.0.1:$pport/cel-proxy"'"' "$D/create-$pid.json" >/dev/null \
    || { echo "create body wrong:"; cat "$D/create-$pid.json"; return 1; }
  # The token is in the sandbox, 0600, beside the endpoint; never in Daytona's env.
  assert_eq "$(stat -c %a "$D/sb/$pid/root/cel/state/model.env")" 600 || return 1
  grep -qx "ANTHROPIC_AUTH_TOKEN=$tok" "$D/sb/$pid/root/cel/state/model.env" || { echo "no token in model.env"; return 1; }
  ! grep -qF "$tok" "$D/create-$pid.json" || { echo "the token went into the create body"; return 1; }
  # From inside: a model request through the public path reaches the gateway.
  out="$(_cel sandbox exec "$id" --workdir /cel/work -- sh -c '. ../state/model.env && curl -s -o /dev/null -w "%{http_code}" \
      -H "Authorization: Bearer $ANTHROPIC_AUTH_TOKEN" -H content-type:application/json \
      -d "{\"model\":\"m1\",\"max_tokens\":5}" "$ANTHROPIC_BASE_URL/v1/messages"')" || { echo "exec failed: $out"; return 1; }
  assert_eq "$(jq -r .stdout <<<"$out")" 200 || { echo "the model request was refused: $out"; cat "$T/proxy.log"; return 1; }
  assert_eq "$(cat "$T/seen")" /v1/messages || return 1
  rm -rf "$T"
}

test_daytona_model_token_without_a_public_url_is_refused() {
  _dt || return 1
  local rc=0 out
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job --models m1 --max-requests 1 --max-tokens 10 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "sandbox.proxy_public_url is not set" || return 1
  assert_eq "$(_calls '.method == "POST" and .path == "/sandbox"')" 0 || { echo "a sandbox was made anyway"; return 1; }
  rm -rf "$T"
}

# --- spend, the ceiling and the workspace switch (fake provider) ---

_fk() { # -> T, SB; the fake provider
  rt_fixture_install || return 1
  T="$(mktemp -d)"; SB="$XDG_DATA_HOME/cel/sandbox"
  export CEL_SANDBOX_FAKE_DIR="$T/fake" DOCKER_HOST="unix://$T/no-docker.sock" CEL_INBOX_DIR="$T/inbox" DAYTONA_API_KEY=""
  unset CEL_SANDBOX_FAKE_FAIL CEL_SANDBOX_NOW DAYTONA_API_URL
}
_cost() { # <id> <usd> - the provider now says this sandbox has cost <usd>; booked
  jq --argjson u "$2" '.cost_usd = $u' "$T/fake/fake-$1/meta.json" >"$T/m" && mv "$T/m" "$T/fake/fake-$1/meta.json"
  _cel sandbox cost "$1" >/dev/null
}
_notices() { # how many spend notices the owner's mailbox holds (new items and updates)
  cat "$T"/inbox/*.jsonl 2>/dev/null | jq -c 'select(.from == "cel-sandbox" and .to == "root")' | grep -c . || true
}

test_sandbox_spend_notice_once_per_50_crossing_and_not_again() {
  _fk || return 1
  local a b
  a="$(_cel sandbox create --provider fake --owner alice --purpose job | jq -r .id)"
  b="$(_cel sandbox create --provider fake --owner bob --purpose job | jq -r .id)"
  _cost "$a" 30; assert_eq "$(_notices)" 0 || return 1
  _cost "$b" 25; assert_eq "$(_notices)" 1 || { echo "no notice at USD 55"; return 1; }
  local m; m="$(cat "$T"/inbox/*.jsonl | jq -r 'select(.from == "cel-sandbox") | .message' | tail -1)"
  assert_contains "$m" "passed USD 50" || return 1
  assert_contains "$m" "USD 55.00 so far" || return 1
  assert_contains "$m" "alice USD 30.00, bob USD 25.00" || return 1
  assert_contains "$m" "cel sandbox stop --all" || return 1
  # Escalation: mail to root is read as one, never as status.
  assert_eq "$(cat "$T"/inbox/*.jsonl | jq -r 'select(.from == "cel-sandbox") | .kind' | head -1)" escalation || return 1
  # More spend in the same step, and booking again: nothing more.
  _cost "$a" 40; _cost "$a" 40; _cel sandbox reap --once >/dev/null
  assert_eq "$(_notices)" 1 || { echo "a notice without a new crossing"; return 1; }
  # A new month starts over: its first crossing is said again.
  CEL_SANDBOX_NOW=$(( $(date +%s) + 40 * 86400 )) _cost "$b" 90
  assert_eq "$(_notices)" 2 || { echo "the next month's crossing was not said"; return 1; }
  rm -rf "$T"
}

test_sandbox_ceiling_refuses_paid_creates_and_resumes_but_leaves_running_ones() {
  _fk || return 1
  local a b rc out
  a="$(_cel sandbox create --provider fake --owner alice --purpose job | jq -r .id)"
  b="$(_cel sandbox create --provider fake --owner bob --purpose job | jq -r .id)"
  _cel sandbox stop "$b" >/dev/null || return 1
  _cost "$a" 60; assert_eq "$(_notices)" 1 || return 1          # USD 50
  _cost "$a" 101                                                  # past the default USD 100 ceiling
  assert_eq "$(_notices)" 2 || return 1
  assert_contains "$(cat "$T"/inbox/*.jsonl | jq -r 'select(.from == "cel-sandbox") | .message' | tail -1)" "reached the USD 100 ceiling" || return 1
  # The USD 50 notice was never read: the ceiling notice is an item of its
  # own, not an update rolled into it, and both are escalations.
  assert_eq "$(cat "$T"/inbox/*.jsonl | jq -sc '[.[] | select(.from == "cel-sandbox") | .kind]')" '["escalation","escalation"]' || return 1
  assert_eq "$(cat "$T"/inbox/*.jsonl | jq -sr '[.[] | select(.from == "cel-sandbox") | .fp] | unique | length')" 2 || return 1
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
  # One ceiling notice, however often it refuses.
  assert_eq "$(_notices)" 2 || { echo "the ceiling was said more than once"; return 1; }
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
