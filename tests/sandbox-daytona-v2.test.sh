# shellcheck shell=bash
# DAYTONA V2, FROM OUTSIDE (docs/sandboxes.md "Daytona"): a new sandbox is
# made through v2 once DAYTONA_V2_API_KEY is configured, at the size asked
# for (small by default) and recorded; each receipt's later calls go to the
# API that made it, so a v0 sandbox alive at the switch keeps working; v2's
# own limits back the reaper's; the owner's stop stays his; attach goes
# through the region's SSH gateway; the agent image is built per API.
# Daytona v2 is tests/lib/fake_daytona_v2.py on loopback (v0, where a test
# needs both, tests/lib/fake_daytona.py), answering with the documented
# example bodies: nothing here reaches api.daytona.com or spends anything.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

_cel() { "$CEL_ROOT/bin/cel" "$@"; }
_wait_file() { local i; for i in $(seq 1 100); do [ -s "$1" ] && return 0; sleep 0.1; done; return 1; }

# -> T, SB, D2 (the fake v2's state); the fake up, its key in the key file.
# [v0] starts the fake v0 too (D0) and puts only ITS key in the file; [one]
# starts it too and puts the owner's ONE key there, DAYTONA_API_KEY, which both
# stand-ins accept (v2 reads it for the new sandboxes, as the owner's does).
_d2() {
  rt_fixture_install || return 1
  T="$(mktemp -d)"; SB="$XDG_DATA_HOME/cel/sandbox"; D2="$T/v2"; D0="$T/v0"
  mkdir -p "$D2" "$D0" "$T/sbin"
  # Root's mail waits in the first registered workspace, so the box has one.
  printf 'workspaces:\n  ops:\n    path: %s\n' "$T/ops" >"$XDG_DATA_HOME/cel/registry.yaml"
  export DOCKER_HOST="unix://$T/no-docker.sock" CEL_INBOX_DIR="$T/inbox"
  export FAKE_DAYTONA_V2_KEY="dtn_v2_test_$RANDOM$RANDOM" FAKE_DAYTONA_KEY="dtn_v0_test_$RANDOM$RANDOM"
  export DAYTONA_API_KEY=""
  export DAYTONA_V2_API_KEY=""
  unset CEL_SANDBOX_FAKE_DIR CEL_SANDBOX_FAKE_FAIL CEL_SANDBOX_NOW CEL_SANDBOX_DEADLINE_SECS CEL_SANDBOX_BOOT_SECS \
    CEL_SANDBOX_DAYTONA_RETRIES CEL_SANDBOX_DAYTONA_SIZE CEL_SANDBOX_DAYTONA_IMAGE CEL_SANDBOX_DAYTONA_V2_IMAGE
  local b
  for b in claude pi cargo; do printf '#!/bin/sh\necho "%s 1.2.3"\n' "$b" >"$T/sbin/$b"; chmod +x "$T/sbin/$b"; done
  # The fake runs a sandbox's commands on this host: the stand-ins are on its PATH alone.
  PATH="$T/sbin:$PATH" python3 "$CEL_ROOT/tests/lib/fake_daytona_v2.py" "$D2" 2>"$T/fake2.err" &
  _wait_file "$D2/port" || { echo "the fake Daytona v2 did not start"; cat "$T/fake2.err"; return 1; }
  export DAYTONA_V2_API_URL="http://127.0.0.1:$(cat "$D2/port")"
  mkdir -p "$SB/keys" && chmod 700 "$SB/keys"
  # The owner's one key is accepted by both stand-ins: v0 takes it too.
  if [ "${1:-}" = one ]; then FAKE_DAYTONA_KEY="$FAKE_DAYTONA_V2_KEY"; fi
  if [ "${1:-}" = v0 ] || [ "${1:-}" = one ]; then
    python3 "$CEL_ROOT/tests/lib/fake_daytona.py" "$D0" 2>"$T/fake0.err" &
    _wait_file "$D0/port" || { echo "the fake Daytona v0 did not start"; cat "$T/fake0.err"; return 1; }
    export DAYTONA_API_URL="http://127.0.0.1:$(cat "$D0/port")"
  fi
  case "${1:-}" in
    v0) ( umask 077; printf 'DAYTONA_API_KEY=%s\n' "$FAKE_DAYTONA_KEY" >"$SB/keys/lifecycle.env" ) ;;
    one) ( umask 077; printf 'DAYTONA_API_KEY=%s\n' "$FAKE_DAYTONA_V2_KEY" >"$SB/keys/lifecycle.env" ) ;;
    *) ( umask 077; printf 'DAYTONA_V2_API_KEY=%s\n' "$FAKE_DAYTONA_V2_KEY" >"$SB/keys/lifecycle.env" ) ;;
  esac
}
_v2key() { ( umask 077; printf 'DAYTONA_V2_API_KEY=%s\n' "$FAKE_DAYTONA_V2_KEY" >>"$SB/keys/lifecycle.env" ); }
_c2() { jq -c "select($1)" "$D2/requests.log" 2>/dev/null | grep -c . || true; }
_c0() { jq -c "select($1)" "$D0/requests.log" 2>/dev/null | grep -c . || true; }
_field() { _cel sandbox status "$1" | jq -r ".$2"; }
_get2() { curl -s -H "Authorization: Bearer $FAKE_DAYTONA_V2_KEY" "$DAYTONA_V2_API_URL/sandboxes/$1"; }
_fake2() { curl -s -X POST -d "$2" "$DAYTONA_V2_API_URL/_fake/$1" >/dev/null; }
_human() { # <cel args...> - cel from a terminal with no agent's marks: the owner at his own shell
  env -u CEL_ROLE -u CEL_INBOX_ME -u CEL_SESSION_ID -u CEL_SANDBOX_ID -u CEL_AGENT_NAME -u CEL_AGENT_PID \
    -u CLAUDECODE -u OMPCODE -u PI_SESSION_ID -u CODEX_SANDBOX \
    script -qec "$(printf '%q ' "$CEL_ROOT/bin/cel" "$@")" /dev/null </dev/null
}
_receipt_set() { # <id> <jq filter> [jq args...]
  local f="$SB/receipts/$1.json" q="$2"; shift 2
  jq "$@" "$q" "$f" >"$f.t" && mv "$f.t" "$f"
}
_no_key_anywhere() {
  if grep -rqF -e "$FAKE_DAYTONA_V2_KEY" -e "$FAKE_DAYTONA_KEY" "$SB/receipts" "$SB"/*.jsonl "$T/out" "$T/err" 2>/dev/null; then
    echo "a Daytona key leaked"; return 1
  fi
}
_near() { [ "$(( $1 > $2 ? $1 - $2 : $2 - $1 ))" -le 120 ] || { echo "$1 is not within 2 minutes of $2"; return 1; }; }

test_v2_a_new_sandbox_is_made_at_the_size_asked_small_by_default_and_recorded() {
  _d2 || return 1
  local id pid rc n out
  _cel sandbox create --provider daytona --owner alice --workspace demo --purpose job --ttl 60 >"$T/out" 2>"$T/err" \
    || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id "$T/out")"; pid="$(jq -r .provider_id "$T/out")"
  assert_eq "$(jq -r .state "$T/out")" running || return 1
  # Recorded: made through v2, at the small size.
  jq -e '.api == "v2" and .size == {"cores": 2, "memory_mib": 2048, "memory_max_mib": 8192, "disk_mib": 20480}' \
    "$SB/receipts/$id.json" >/dev/null || { echo "receipt:"; cat "$SB/receipts/$id.json"; return 1; }
  # Asked of Daytona: that size, persistent, named and keyed by the receipt,
  # its own limits 10 minutes past the receipt's, nothing that wakes it.
  jq -e --arg id "$id" '.name == ("cel-" + $id) and .idempotency_key == .name and .persistent == true
      and .cores_max == 2 and .memory_mib == 2048 and .memory_max_mib == 8192 and .disk_mib == 20480
      and .labels == {"cel.sandbox": $id, "cel.owner": "alice", "cel.workspace": "demo", "cel.managed": "celestial"}
      and .lifecycle_policy == {"idle_expiry_seconds": 7800, "on_idle_timeout": "delete", "timeout_seconds": 4200,
                                "on_timeout": "delete", "wake_on_request": false}' "$D2/create-$pid.json" >/dev/null \
    || { echo "create body wrong:"; cat "$D2/create-$pid.json"; return 1; }
  # A job with no end of its own still goes at v2's cap, idle or not: a
  # stopped job never reaches a lifetime timeout and would bill its disk.
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job --ttl 0 2>"$T/err")" || { echo "ttl 0 create failed: $(cat "$T/err")"; return 1; }
  jq -e '.lifecycle_policy | .timeout_seconds == 86400 and .on_timeout == "delete" and .on_idle_timeout == "delete"' \
    "$D2/create-$(jq -r .provider_id <<<"$out").json" >/dev/null || { cat "$D2/create-$(jq -r .provider_id <<<"$out").json"; return 1; }
  # A size asked for: a named one, a part changed.
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job --size medium,disk=60 2>"$T/err")" \
    || { echo "sized create failed: $(cat "$T/err")"; return 1; }
  jq -e '.size == {"cores": 4, "memory_mib": 4096, "memory_max_mib": 16384, "disk_mib": 61440}' <<<"$out" >/dev/null || { echo "$out"; return 1; }
  jq -e '.cores_max == 4 and .memory_max_mib == 16384 and .disk_mib == 61440' "$D2/create-$(jq -r .provider_id <<<"$out").json" >/dev/null || return 1
  # The box's default, when none is asked for.
  out="$(CEL_SANDBOX_DAYTONA_SIZE=large _cel sandbox create --provider daytona --owner alice --purpose job 2>"$T/err")" || return 1
  jq -e ".size.cores == 8" <<<"$out" >/dev/null || { echo "$out"; return 1; }
  # Words that are not a size, or one Daytona refuses: refused, nothing made or recorded.
  n="$(_c2 '.method == "POST" and .path == "/sandboxes"')"
  for out in huge cores=0.3 disk=600; do
    rc=0; _cel sandbox create --provider daytona --owner alice --purpose job --size "$out" >/dev/null 2>"$T/e" || rc=$?
    assert_eq "$rc" 1 || return 1
    assert_contains "$(cat "$T/e")" "size \"$out\"" || return 1
  done
  assert_eq "$(_c2 '.method == "POST" and .path == "/sandboxes"')" "$n" || { echo "a refused size reached Daytona"; return 1; }
  assert_eq "$(ls "$SB/receipts" | grep -c '\.json$')" 4 || { echo "a refused size was recorded"; return 1; }
  # It runs: put, exec, get, stop, resume, cost, destroy - each on v2.
  printf 'payload\n' >"$T/in.txt"
  _cel sandbox put "$id" "$T/in.txt" /cel/data/in.txt --mode 0640 >>"$T/out" 2>>"$T/err" || { echo "put failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(stat -c %a "$D2/sb/$pid/root/cel/data/in.txt")" 640 || return 1
  out="$(_cel sandbox exec "$id" --workdir /cel/data -- sh -c 'cat in.txt; echo oops >&2; echo made >out.txt')" || { echo "exec failed: $out"; return 1; }
  assert_eq "$(jq -r .stdout <<<"$out")" payload || return 1
  assert_eq "$(jq -r .stderr <<<"$out")" oops || return 1
  rc=0; out="$(_cel sandbox exec "$id" -- sh -c 'exit 3')" || rc=$?
  assert_eq "$rc/$(jq -r .exit <<<"$out")" 1/3 || return 1
  # Each command a process of its own, deleted after it.
  assert_eq "$(_c2 '.method == "POST" and (.path | test("/processes$"))')" \
    "$(_c2 '.method == "DELETE" and (.path | test("/processes/[^/]+$"))')" || { echo "a process record was left behind"; return 1; }
  _cel sandbox get "$id" /cel/data/out.txt "$T/got.txt" >>"$T/out" 2>>"$T/err" || { echo "get failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(cat "$T/got.txt")" made || return 1
  _cel sandbox stop "$id" >>"$T/out" 2>>"$T/err" || { echo "stop failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(_field "$id" provider_state)" stopped || return 1
  _cel sandbox resume "$id" >>"$T/out" 2>>"$T/err" || { echo "resume failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(_field "$id" provider_state)" running || return 1
  assert_eq "$(_c2 ".method == \"POST\" and .path == \"/sandboxes/$pid/start\"")" 1 || return 1
  # Its cost: its running time at the size's limits and v2's published
  # prices (so its seconds come out whole, and no more than the test ran).
  out="$(_cel sandbox cost "$id" 2>>"$T/err")" || { echo "cost failed: $(cat "$T/err")"; return 1; }
  jq -e '(.compute_usd / ((2 * 0.101 + 8 * 0.0162 + 20 * 0.000108) / 3600)) as $s
      | $s >= 1 and $s <= 300 and (($s - ($s | round)) | fabs) < 1e-6' <<<"$out" >/dev/null || { echo "cost: $out"; return 1; }
  _cel sandbox destroy "$id" >>"$T/out" 2>>"$T/err" || { echo "destroy failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(_field "$id" state)" destroyed || return 1
  assert_eq "$(_c2 ".method == \"DELETE\" and .path == \"/sandboxes/$pid\"")" 1 || return 1
  assert_eq "$(_c2 '.auth == false and .path != "/"')" 0 || { echo "a request went without the key"; return 1; }
  _no_key_anywhere || return 1
  rm -rf "$T"
}

test_v2_an_exec_past_its_timeout_is_killed_with_all_it_started() {
  _d2 || return 1
  local id rc out t0 t1
  id="$(_cel sandbox create --provider daytona --owner alice --purpose job | jq -r .id)"
  [ -n "$id" ] && [ "$id" != null ] || { echo "create failed"; return 1; }
  t0="$(date +%s)"; rc=0
  out="$(_cel sandbox exec "$id" --timeout 2 -- sleep 30 2>&1)" || rc=$?
  t1="$(date +%s)"
  assert_eq "$rc" 1 || return 1
  [ $(( t1 - t0 )) -le 15 ] || { echo "a 2s exec took $(( t1 - t0 ))s"; return 1; }
  assert_contains "$out" "past its 2s timeout" || return 1
  # Daytona was told its timeout, and everything with its tag was killed.
  jq -e 'select(.timeoutMs == 2000)' "$D2/commands.log" >/dev/null || { cat "$D2/commands.log"; return 1; }
  [ "$(_c2 '.method == "POST" and (.path | endswith("/processes:kill"))')" -ge 1 ] || { echo "its processes were not killed by tag"; return 1; }
  rm -rf "$T"
}

# THE SWITCH: a v0 sandbox alive when the v2 key arrives keeps working on v0
# until it ends - even one recorded before receipts named an API - while a
# new one is made on v2. Each is reached, reaped and destroyed on its own API.
test_v2_a_v0_sandbox_alive_at_the_switch_keeps_working_on_v0_until_it_ends() {
  _d2 v0 || return 1
  local id0 pid0 id2 pid2 out
  # Made by the pin: the way back to v0 (docs/sandboxes.md), as the one key now reaches v2.
  out="$(env CEL_SANDBOX_DAYTONA_API=v0 "$CEL_ROOT/bin/cel" sandbox create --provider daytona --owner alice --purpose job --ttl 60 2>"$T/err")" || { echo "v0 create failed: $(cat "$T/err")"; return 1; }
  id0="$(jq -r .id <<<"$out")"; pid0="$(jq -r .provider_id <<<"$out")"
  assert_eq "$(jq -r .api <<<"$out")" v0 || return 1
  assert_eq "$(jq -r '.size // "none"' <<<"$out")" none || return 1
  # Recorded before there was a choice: no api at all.
  _receipt_set "$id0" 'del(.api)'
  _v2key
  assert_eq "$(_cel sandbox image status --provider daytona | jq -r .api)" v2 || return 1
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job --ttl 60 2>"$T/err")" || { echo "v2 create failed: $(cat "$T/err")"; return 1; }
  id2="$(jq -r .id <<<"$out")"; pid2="$(jq -r .provider_id <<<"$out")"
  assert_eq "$(jq -r .api <<<"$out")" v2 || return 1
  assert_eq "$(_c0 '.method == "POST" and .path == "/sandbox"')/$(_c2 '.method == "POST" and .path == "/sandboxes"')" 1/1 || return 1
  # Each reached on its own API, and never on the other.
  assert_eq "$(_cel sandbox exec "$id0" -- echo zero | jq -r .stdout)" zero || return 1
  assert_eq "$(_cel sandbox exec "$id2" -- echo two | jq -r .stdout)" two || return 1
  _cel sandbox stop "$id0" >/dev/null 2>>"$T/err" || { echo "v0 stop failed: $(cat "$T/err")"; return 1; }
  _cel sandbox resume "$id0" >/dev/null 2>>"$T/err" || { echo "v0 resume failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(_c0 ".method == \"POST\" and .path == \"/sandbox/$pid0/start\"")" 1 || return 1
  assert_eq "$(_c2 "(.path | contains(\"$pid0\"))")" 0 || { echo "the v0 sandbox was asked of v2"; return 1; }
  assert_eq "$(_c0 "(.path | contains(\"$pid2\"))")" 0 || { echo "the v2 sandbox was asked of v0"; return 1; }
  # The reaper lists each API apart: both known, nothing unknown, nothing wrong.
  out="$(_cel sandbox reap --once 2>"$T/err")" || { echo "reap failed: $out $(cat "$T/err")"; return 1; }
  jq -e '.errors == [] and .kept_unknown == [] and .destroyed == []' <<<"$out" >/dev/null || { echo "reap: $out"; return 1; }
  # Past their ends both go, each destroyed through its own API.
  out="$(CEL_SANDBOX_NOW=$(( $(date +%s) + 999999 )) _cel sandbox reap --once 2>"$T/err")" || { echo "reap failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(jq -r '.destroyed | sort | join(",")' <<<"$out")" "$(printf '%s\n' "$id0" "$id2" | sort | paste -sd,)" || { echo "reap: $out"; return 1; }
  assert_eq "$(_c0 ".method == \"DELETE\" and .path == \"/sandbox/$pid0\"")" 1 || return 1
  assert_eq "$(_c2 ".method == \"DELETE\" and .path == \"/sandboxes/$pid2\"")" 1 || return 1
  _no_key_anywhere || return 1
  rm -rf "$T"
}

# THE OWNER'S ONE KEY (docs/sandboxes.md "Daytona v2"): with only DAYTONA_API_KEY
# configured, a new sandbox is made on v2 with it (the v2 stand-in's POST
# /sandboxes), recorded as v2, and v0 is asked nothing. The pin
# CEL_SANDBOX_DAYTONA_API=v0 makes the next one on v0 with the same key, and a
# pin naming neither API is refused by name before anything is asked.
test_v2_the_one_daytona_key_makes_new_sandboxes_on_v2_and_the_pin_makes_v0() {
  _d2 one || return 1
  local out id pid id0 pid0 rc
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job --ttl 60 2>"$T/err")" \
    || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id <<<"$out")"; pid="$(jq -r .provider_id <<<"$out")"
  assert_eq "$(jq -r .api <<<"$out")" v2 || return 1
  jq -e '.api == "v2"' "$SB/receipts/$id.json" >/dev/null || { echo "receipt:"; cat "$SB/receipts/$id.json"; return 1; }
  assert_eq "$(_c2 '.method == "POST" and .path == "/sandboxes"')" 1 || { echo "the v2 stand-in was not asked"; return 1; }
  assert_eq "$(_c0 '.method == "POST"')" 0 || { echo "v0 was asked to make one"; return 1; }
  assert_eq "$(_cel sandbox exec "$id" -- echo two | jq -r .stdout)" two || return 1
  # The pin: the next one is made on v0, with the same key.
  out="$(env CEL_SANDBOX_DAYTONA_API=v0 "$CEL_ROOT/bin/cel" sandbox create --provider daytona --owner alice --purpose job --ttl 60 2>"$T/err")" \
    || { echo "pinned create failed: $(cat "$T/err")"; return 1; }
  id0="$(jq -r .id <<<"$out")"; pid0="$(jq -r .provider_id <<<"$out")"
  assert_eq "$(jq -r .api <<<"$out")" v0 || return 1
  assert_eq "$(_c0 '.method == "POST" and .path == "/sandbox"')" 1 || { echo "the pinned sandbox was not made on v0"; return 1; }
  assert_eq "$(_c2 '.method == "POST" and .path == "/sandboxes"')" 1 || { echo "the pinned sandbox went to v2"; return 1; }
  # Each receipt's later calls stay on its own API.
  assert_eq "$(_cel sandbox exec "$id0" -- echo zero | jq -r .stdout)" zero || return 1
  assert_eq "$(_c2 "(.path | contains(\"$pid0\"))")" 0 || { echo "the v0 sandbox was asked of v2"; return 1; }
  # A pin that names neither API is refused by name, and nothing is asked.
  rc=0; env CEL_SANDBOX_DAYTONA_API=v9 "$CEL_ROOT/bin/cel" sandbox create --provider daytona --owner alice --purpose job >/dev/null 2>"$T/e" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$(cat "$T/e")" "CEL_SANDBOX_DAYTONA_API" || return 1
  assert_eq "$(_c0 '.method == "POST" and .path == "/sandbox"')/$(_c2 '.method == "POST" and .path == "/sandboxes"')" 1/1 || { echo "a refused pin reached Daytona"; return 1; }
  _no_key_anywhere || return 1
  rm -rf "$T"
}

# LIFETIME ON V2: an agent sandbox in use has its idle timer reset each
# pass; v2's own lifetime timeout follows the receipt's end (moved by caps
# --ttl), deletes a job's sandbox at it but only STOPS an agent's - its disk
# kept, its end this host's to decide - and an update moves only the time.
test_v2_idle_reset_and_the_lifetime_timeout_follow_the_receipt() {
  _d2 || return 1
  local id pid jid jpid n
  _cel sandbox create --provider daytona --owner w1 --workspace demo --agent w1 --image cel-test-image --ttl 1440 \
    >"$T/out" 2>"$T/err" || { echo "agent create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id "$T/out")"; pid="$(jq -r .provider_id "$T/out")"
  # The plan's cap (24 h), and a stop at it: an agent's is never deleted for it.
  jq -e '.image == "cel-test-image" and .lifecycle_policy.timeout_seconds == 86400 and .lifecycle_policy.on_timeout == "stop"
      and .lifecycle_policy.on_idle_timeout == "stop"' "$D2/create-$pid.json" >/dev/null \
    || { echo "agent create body wrong:"; cat "$D2/create-$pid.json"; return 1; }
  n="$(date +%s)"
  _receipt_set "$id" '.last_active_at = ($n - 60)' --argjson n "$n"
  _cel sandbox reap --once --owner w1 >"$T/reap.json" 2>"$T/err" || { echo "reap failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(_c2 ".method == \"POST\" and .path == \"/sandboxes/$pid/reset-idle-timer\"")" 1 || { cat "$T/reap.json" "$T/err"; return 1; }
  # Its end was moved to the cap, and only the time: still a stop.
  [ "$(_c2 ".method == \"PATCH\" and .path == \"/sandboxes/$pid/lifecycle-policy\"")" -ge 1 ] || { echo "its end was not moved"; return 1; }
  assert_eq "$(_get2 "$pid" | jq -r .lifecycle_policy.on_timeout)" stop || return 1
  # A job's: deleted at its end, moved with it by caps --ttl.
  _cel sandbox create --provider daytona --owner w1 --workspace demo --purpose job --ttl 60 >"$T/out" 2>"$T/err" || return 1
  jid="$(jq -r .id "$T/out")"; jpid="$(jq -r .provider_id "$T/out")"
  assert_eq "$(jq -r .lifecycle_policy.on_timeout "$D2/create-$jpid.json")" delete || return 1
  _cel sandbox caps "$jid" --ttl 180 >/dev/null 2>"$T/err" || { echo "caps failed: $(cat "$T/err")"; return 1; }
  _near "$(date -d "$(_get2 "$jpid" | jq -r .lifecycle_policy.timeout_at)" +%s)" "$(( $(_field "$jid" expires_at) + 600 ))" || return 1
  assert_eq "$(_get2 "$jpid" | jq -r .lifecycle_policy.on_timeout)" delete || return 1
  # In step now: a pass leaves it alone.
  n="$(_c2 ".method == \"PATCH\" and .path == \"/sandboxes/$jpid/lifecycle-policy\"")"
  _cel sandbox reap --once --owner w1 >"$T/reap.json" 2>"$T/err" || return 1
  assert_eq "$(_c2 ".method == \"PATCH\" and .path == \"/sandboxes/$jpid/lifecycle-policy\"")" "$n" || { echo "an end in step was set again"; return 1; }
  rm -rf "$T"
}

# THE OWNER'S STOP STAYS HIS. An agent sandbox Daytona stopped on its own
# (its idle stop, its 24 h timeout) is the owner's stop: no agent resumes it,
# the owner does, from his shell. A start at the dashboard cannot be known
# for his: v2's audit log is not open to a project API key (an organization
# key, or a plan with the audit log, is needed), so it is recorded as a start
# cel cannot place, its agent not started, root told once that cel cannot tell
# who started it. Where the log can be read and shows his login, it is his resume.
_owner_box() { # -> id, pid: an agent sandbox for w1 in demo, with a tmux and a launch, stopped by Daytona
  _cel sandbox create --provider daytona --owner w1 --workspace demo --agent w1 --image cel-test-image \
    >"$T/out" 2>"$T/err" || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id "$T/out")"; pid="$(jq -r .provider_id "$T/out")"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"$CEL_ROOT/tmux.log"\n[ "$1" != has-session ]\n' >"$T/tmux"
  printf '#!/bin/sh\nexit 0\n' >"$T/launch.sh"
  _cel sandbox put "$id" "$T/tmux" /cel/bin/tmux --mode 0755 >/dev/null || return 1
  _cel sandbox put "$id" "$T/launch.sh" /cel/state/launch.sh --mode 0755 >/dev/null || return 1
  _fake2 stop "{\"id\":\"$pid\"}"
  _cel sandbox reap --once --owner w1 >"$T/reap.json" 2>"$T/err" || { echo "reap failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(_field "$id" life.stopped_by)" owner || { cat "$T/reap.json"; _cel sandbox status "$id"; return 1; }
}
_relaunched() { cat "$D2/sb/$pid/root/cel/tmux.log" 2>/dev/null | grep -c "^new-session" || true; }
_started_notes() { jq -c 'select(.to == "root")' "$T/inbox/demo.jsonl" 2>/dev/null | grep -c "was started at daytona" || true; }

test_v2_the_owners_stop_stays_his_and_he_resumes_it_from_his_shell() {
  _d2 || return 1
  local id pid rc
  _owner_box || return 1
  rc=0; _cel sandbox resume "$id" </dev/null >"$T/out" 2>"$T/e1" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$(cat "$T/e1")" "until the owner resumes it" || return 1
  assert_eq "$(_c2 ".method == \"POST\" and .path == \"/sandboxes/$pid/start\"")" 0 || return 1
  _human sandbox resume "$id" --owner >"$T/out" 2>&1 || { echo "the owner's resume failed: $(cat "$T/out")"; return 1; }
  assert_eq "$(_field "$id" state)" running || return 1
  assert_eq "$(_field "$id" life.stopped_by)" null || return 1
  assert_eq "$(_c2 ".method == \"POST\" and .path == \"/sandboxes/$pid/start\"")" 1 || return 1
  rm -rf "$T"
}

# v2's lifetime timeout is a limit this host set (24 hours at most on
# Starter), not the owner's stop: an agent sandbox it stopped is recorded as
# that limit's, and the launch line starts it again without him.
test_v2_a_stop_at_the_lifetime_timeout_is_not_the_owners() {
  _d2 || return 1
  local id pid st rc
  _cel sandbox create --provider daytona --owner w1 --workspace demo --agent w1 --image cel-test-image \
    >"$T/out" 2>"$T/err" || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id "$T/out")"; pid="$(jq -r .provider_id "$T/out")"
  _fake2 stop "{\"id\":\"$pid\",\"lifetime\":true}"
  st="$(_cel sandbox status "$id")" || return 1
  assert_eq "$(jq -r '.provider_state + " " + (.provider_lifetime_stop | tostring)' <<<"$st")" "stopped true" || { echo "$st"; return 1; }
  # The launch line's owner test lets it through, to its resume.
  rc=0; ( source "$CEL_ROOT/lib/run.sh"; jq -e "$RUN_SANDBOX_OWNERS_JQ" <<<"$st" >/dev/null ) || rc=$?
  assert_eq "$rc" 1 || { echo "a lifetime stop was taken for the owner's: $st"; return 1; }
  _cel sandbox reap --once --owner w1 >"$T/reap.json" 2>"$T/err" || { echo "reap failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(_field "$id" life.stopped_by)" lifetime || { cat "$T/reap.json"; return 1; }
  assert_eq "$(_field "$id" life.provider_stop)" null || return 1
  # No one's to act on: no one is told.
  assert_eq "$(cat "$T"/inbox/*.jsonl 2>/dev/null | grep -c 'was stopped by daytona' || true)" 0 || { echo "a lifetime stop was mailed"; return 1; }
  _cel sandbox resume "$id" </dev/null >"$T/out" 2>"$T/err" || { echo "resume refused: $(cat "$T/err")"; return 1; }
  assert_eq "$(_field "$id" state)" running || return 1
  assert_eq "$(_c2 ".method == \"POST\" and .path == \"/sandboxes/$pid/start\"")" 1 || return 1
  # A plain stop at the provider, before the timeout, is still the owner's.
  _fake2 stop "{\"id\":\"$pid\"}"
  st="$(_cel sandbox status "$id")" || return 1
  _cel sandbox reap --once --owner w1 >"$T/reap.json" 2>"$T/err" || { echo "reap failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(jq -c 'select(.to == "root")' "$T/inbox/demo.jsonl" 2>/dev/null | grep -c 'was stopped by daytona' || true)" 1 || { echo "the owner's stop was not told to root"; return 1; }
  ( source "$CEL_ROOT/lib/run.sh"; jq -e "$RUN_SANDBOX_OWNERS_JQ" <<<"$st" >/dev/null ) || { echo "a plain stop was not the owner's: $st"; return 1; }
  rm -rf "$T"
}

test_v2_a_dashboard_start_is_not_known_for_the_owners_without_the_audit_log() {
  _d2 || return 1
  local id pid
  _owner_box || return 1
  _fake2 start "{\"id\":\"$pid\"}"
  _cel sandbox reap --once --owner w1 >"$T/reap.json" 2>"$T/err" || { echo "reap failed: $(cat "$T/err")"; return 1; }
  jq -e --arg id "$id" '.provider_started == [$id] and (.owner_resumed // []) == []' "$T/reap.json" >/dev/null || { cat "$T/reap.json" "$T/err"; return 1; }
  assert_contains "$(_field "$id" life.provider_start.why)" "could not be read" || { _cel sandbox status "$id"; return 1; }
  assert_eq "$(_field "$id" life.stopped_by)" owner || return 1
  assert_eq "$(_relaunched)" 0 || { echo "an unknown start relaunched the agent"; return 1; }
  assert_eq "$(_started_notes)" 1 || return 1
  # The log was asked, read-only, of the key's own organization.
  [ "$(_c2 '.method == "GET" and (.path | test("^/orgs/[^/]+/audit-logs[?]target_type=sandbox&target_id="))')" -ge 1 ] || return 1
  _cel sandbox reap --once --owner w1 >"$T/reap.json" 2>"$T/err" || return 1
  assert_eq "$(_started_notes)" 1 || return 1
  # A plan with the audit log: his login at the dashboard is his resume. The
  # refusal stands for its life (reaper::AUDIT_REFUSAL_MAX, a day), so the log
  # is asked again only once that life is over: this ages the receipt's memory
  # past it, as a day would, and the next pass asks.
  : >"$D2/audit-entitled"
  jq '.life.audit_refused.at = 0' "$SB/receipts/$id.json" >"$T/rc.t" && mv "$T/rc.t" "$SB/receipts/$id.json"
  _cel sandbox reap --once --owner w1 >"$T/reap.json" 2>"$T/err" || return 1
  assert_eq "$(_field "$id" life.resumed_by)" "owner (dashboard)" || { cat "$T/reap.json"; _cel sandbox status "$id"; return 1; }
  assert_eq "$(_relaunched)" 1 || return 1
  _no_key_anywhere || return 1
  rm -rf "$T"
}

# The key is read first, for its organization: a refusal of that read is not the
# audit log's, so it is not remembered and the next pass asks again.
test_v2_a_refusal_before_the_audit_log_is_asked_again_on_the_next_pass() {
  _d2 || return 1
  local id pid
  _owner_box || return 1
  : >"$D2/audit-entitled"
  printf '{"GET /api-keys/current": {"status": 403}}' >"$D2/faults.json"
  _fake2 start "{\"id\":\"$pid\"}"
  _cel sandbox reap --once --owner w1 >"$T/reap.json" 2>"$T/err" || { echo "reap failed: $(cat "$T/err")"; return 1; }
  assert_contains "$(_field "$id" life.provider_start.why)" "could not be read" || { _cel sandbox status "$id"; return 1; }
  assert_eq "$(_field "$id" life.audit_refused)" null || return 1
  rm -f "$D2/faults.json"
  _cel sandbox reap --once --owner w1 >"$T/reap.json" 2>"$T/err" || return 1
  assert_eq "$(_field "$id" life.resumed_by)" "owner (dashboard)" || { cat "$T/reap.json"; _cel sandbox status "$id"; return 1; }
  rm -rf "$T"
}

# ATTACH goes through the sandbox region's SSH gateway as `<id>#<token>`,
# a fresh token for ssh alone each time, for one minute, never shown.
test_v2_attach_is_ssh_through_the_regions_gateway_with_a_fresh_token_each_time() {
  _d2 || return 1
  export TERM=dumb
  local out id pid tok rc
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job 2>"$T/err")" || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id <<<"$out")"; pid="$(jq -r .provider_id <<<"$out")"
  printf '#!/bin/sh\nprintf "%%s\\n" "$@" >"%s/ssh.argv"\nexit "${FAKE_SSH_EXIT:-0}"\n' "$T" >"$T/ssh"; chmod +x "$T/ssh"
  export CEL_SANDBOX_SSH="$T/ssh"
  _cel sandbox attach "$id" </dev/null >"$T/out" 2>"$T/err" || { echo "attach failed: $(cat "$T/err")"; return 1; }
  tok="$(jq -r .token "$D2/access-tokens.log" | tail -1)"
  [ -n "$tok" ] || { echo "no access token was minted"; return 1; }
  jq -e '.body == {"operations": ["ssh"], "ports": [], "ttl_seconds": 60}' <(tail -1 "$D2/access-tokens.log") >/dev/null \
    || { tail -1 "$D2/access-tokens.log"; return 1; }
  grep -qx -- "$pid#$tok@127.0.0.1" "$T/ssh.argv" || { echo "ssh was not given <id>#<token>@gateway:"; cat "$T/ssh.argv"; return 1; }
  grep -A1 -x -- -p "$T/ssh.argv" | grep -qx 2222 || { echo "not the gateway's port"; cat "$T/ssh.argv"; return 1; }
  _cel sandbox attach "$id" </dev/null >>"$T/out" 2>>"$T/err" || return 1
  assert_eq "$(jq -r .token "$D2/access-tokens.log" | sort -u | grep -c .)" 2 || return 1
  # Stopped: refused, no token.
  _cel sandbox stop "$id" >/dev/null 2>&1 || return 1
  rc=0; _cel sandbox attach "$id" </dev/null >/dev/null 2>"$T/e" || rc=$?
  [ "$rc" != 0 ] || { echo "a stopped sandbox was attached"; return 1; }
  assert_eq "$(jq -r .token "$D2/access-tokens.log" | grep -c .)" 2 || return 1
  jq -r .token "$D2/access-tokens.log" | while read -r tok; do
    ! grep -qF "$tok" "$T/out" "$T/err" "$T/e" || { echo "a token reached the output"; exit 1; }
  done || return 1
  rm -rf "$T"
}

# THE AGENT IMAGE ON V2: built at Daytona v2 from the Dockerfile's text (an
# inline build), found built the next time, and booted by agent sandboxes;
# v0's own default is untouched.
test_v2_image_push_builds_on_v2_and_agent_creates_boot_it() {
  _d2 || return 1
  local new out pid
  new="cel-agent-$(sha256sum "$CEL_ROOT/docker/sandbox-base/Dockerfile" | cut -d' ' -f1)"
  _cel sandbox image push --provider daytona >"$T/out" 2>"$T/err" || { echo "push failed: $(cat "$T/err")"; return 1; }
  jq -e --arg n "$new" '.api == "v2" and .name == $n and .status == "ready" and .default == true and .reused == false' "$T/out" >/dev/null \
    || { cat "$T/out"; return 1; }
  assert_eq "$(_c2 '.method == "POST" and .path == "/images"')" 1 || return 1
  assert_eq "$(jq -r .dockerfile "$D2"/image-*.json)" "$(cat "$CEL_ROOT/docker/sandbox-base/Dockerfile")" || { echo "not the Dockerfile's text"; return 1; }
  jq -e --arg n "$new" '.api == "v2" and .current == true and .default.name == $n' <(_cel sandbox image status --provider daytona) >/dev/null \
    || { _cel sandbox image status --provider daytona; return 1; }
  [ ! -e "$SB/daytona-agent-image.json" ] || { echo "v0's default was written"; return 1; }
  _cel sandbox image push --provider daytona >"$T/out" 2>"$T/err" || return 1
  assert_eq "$(jq -r .reused "$T/out")" true || return 1
  assert_eq "$(_c2 '.method == "POST" and .path == "/images"')" 1 || { echo "built twice"; return 1; }
  out="$(_cel sandbox create --provider daytona --owner w1 --workspace demo --agent w1 2>"$T/err")" || { echo "agent create failed: $(cat "$T/err")"; return 1; }
  pid="$(jq -r .provider_id <<<"$out")"
  assert_eq "$(jq -r .image "$D2/create-$pid.json")" "$new" || return 1
  rm -rf "$T"
}

# cel update's refresh on v2: the installed recipe's image built, one sandbox
# booted from it and tested, and only then made v2's default.
test_v2_image_refresh_builds_tests_and_only_then_makes_it_the_default() {
  _d2 || return 1
  local new old
  new="cel-agent-$(sha256sum "$CEL_ROOT/docker/sandbox-base/Dockerfile" | cut -d' ' -f1)"
  mkdir -p "$T/old/docker/sandbox-base"
  printf 'FROM scratch\nLABEL old=1\n' >"$T/old/docker/sandbox-base/Dockerfile"
  CEL_ROOT="$T/old" "$XDG_DATA_HOME/cel/bin/current/cel" sandbox image push --provider daytona >"$T/out" 2>"$T/err" \
    || { echo "the older default was not pushed: $(cat "$T/err")"; return 1; }
  old="$(jq -r .name "$T/out")"
  : >"$D2/requests.log"
  jq -e --arg n "$new" --arg o "$old" '.api == "v2" and .current == false and .default.name == $o' <(_cel sandbox image status --provider daytona) >/dev/null || return 1
  _cel sandbox image refresh --provider daytona >"$T/out" 2>"$T/err" || { echo "refresh failed: $(cat "$T/err")"; return 1; }
  jq -e --arg n "$new" --arg o "$old" '.name == $n and .default == true and .previous == $o
      and (.tested | .claude == "claude 1.2.3" and .pi == "pi 1.2.3" and .cargo == "cargo 1.2.3")' "$T/out" >/dev/null \
    || { echo "refresh printed:"; cat "$T/out"; return 1; }
  assert_eq "$(jq -r .name "$SB/daytona-v2-agent-image.json")" "$new" || return 1
  assert_eq "$(_c2 '.method == "POST" and .path == "/images"')" 1 || return 1
  assert_eq "$(jq -r .image "$D2/sandbox-posts.log")" "$new" || return 1
  grep -q cel-image-test "$D2/commands.log" || { echo "nothing was run in the test sandbox"; return 1; }
  assert_eq "$(_c2 '.method == "DELETE" and (.path | test("^/sandboxes/"))')" 1 || { echo "the test sandbox was not destroyed"; return 1; }
  jq -e '.current == true' <(_cel sandbox image status --provider daytona) >/dev/null || return 1
  [ ! -e "$SB/daytona-agent-image.json" ] || { echo "v0's default was written"; return 1; }
  rm -rf "$T"
}

# The live proof (tests/manual/daytona-v2-e2e.sh) refuses before anything is
# made: without a key for v2 (DAYTONA_V2_API_KEY, or the one DAYTONA_API_KEY,
# which reaches v2 too), with a v0 pin (a new sandbox would not go to v2), and
# without a model for its call through the relay.
test_v2_the_live_proof_refuses_without_a_key_for_v2_a_v0_pin_or_a_model() {
  _d2 || return 1
  local rc out
  : >"$SB/keys/lifecycle.env"
  rc=0; out="$(/bin/bash "$CEL_ROOT/tests/manual/daytona-v2-e2e.sh" --model m 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "no Daytona key for v2" || return 1
  _v2key
  rc=0; out="$(env CEL_SANDBOX_DAYTONA_API=v0 /bin/bash "$CEL_ROOT/tests/manual/daytona-v2-e2e.sh" --model m 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "a new sandbox would not go to v2" || return 1
  rc=0; out="$(E2E_MODEL='' /bin/bash "$CEL_ROOT/tests/manual/daytona-v2-e2e.sh" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "name the model" || return 1
  rc=0; out="$(/bin/bash "$CEL_ROOT/tests/manual/daytona-v2-e2e.sh" --model m --max-usd 0.01 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "over --max-usd 0.01" || return 1
  assert_eq "$(_c0 '.method == "POST"')/$(_c2 '.method == "POST"')" 0/0 || { echo "the refused proof made something"; return 1; }
  rm -rf "$T"
}

# THE LISTING IS A SEARCH: v2's GET /sandboxes is deprecated (410 where a
# deployment serves lists from search), so the reaper, resolve and
# provider-check use GET /sandboxes/search, filtered by Celestial's label.
# A sandbox nobody recorded is still kept and alerted on; one of ours that a
# search, briefly stale, leaves out is read on its own, never taken for lost.
test_v2_the_reaper_lists_by_search_and_a_stale_search_loses_nothing() {
  _d2 || return 1
  local id pid rogue out
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job 2>"$T/err")" || { echo "create failed: $(cat "$T/err")"; return 1; }
  id="$(jq -r .id <<<"$out")"; pid="$(jq -r .provider_id <<<"$out")"
  rogue="$(curl -s -X POST -d '{"labels":{"cel.sandbox":"sbx-rogue","cel.owner":"mallory","cel.managed":"celestial"}}' "$DAYTONA_V2_API_URL/_fake/seed" | jq -r .id)"
  curl -s -X POST -d '{"labels":{"team":"other"}}' "$DAYTONA_V2_API_URL/_fake/seed" >/dev/null
  out="$(_cel sandbox reap --once 2>"$T/err")" || { echo "reap failed: $out $(cat "$T/err")"; return 1; }
  jq -e --arg r "$rogue" '.errors == [] and .kept_unknown == [$r] and .lost == []' <<<"$out" >/dev/null || { echo "reap: $out"; return 1; }
  [ "$(_c2 '.method == "GET" and (.path | startswith("/sandboxes/search?") and contains("labels="))')" -ge 1 ] || { echo "no search by label"; return 1; }
  assert_eq "$(_c2 '.method == "GET" and (.path | test("^/sandboxes([?]|$)"))')" 0 || { echo "the deprecated list was asked"; return 1; }
  # Left out of a stale search: read on its own, still running, not lost.
  printf '%s\n' "$pid" >"$D2/search-hidden"
  out="$(_cel sandbox reap --once 2>"$T/err")" || { echo "reap failed: $out $(cat "$T/err")"; return 1; }
  jq -e '.errors == [] and .lost == []' <<<"$out" >/dev/null || { echo "reap: $out"; return 1; }
  assert_eq "$(_field "$id" state)" running || return 1
  # Left out, and its own read fails (5xx): an error this pass, never lost.
  printf '{"GET /sandboxes/%s": {"status": 503}}\n' "$pid" >"$D2/faults.json"
  out="$(_cel sandbox reap --once 2>"$T/err")" && { echo "a failed read was not an error: $out"; return 1; }
  rm -f "$D2/faults.json"
  jq -e --arg id "$id" '.lost == [] and (.errors | any(contains($id) and contains("left as it is")))' <<<"$out" >/dev/null || { echo "reap: $out"; return 1; }
  assert_eq "$(_field "$id" state)" running || return 1
  # provider-check reads by search too.
  out="$(_cel sandbox provider-check --provider daytona 2>"$T/err")" || { echo "provider-check failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(jq -r '.api_version' <<<"$out")" v2 || return 1
  # provider-check lists images by search too: the plain GET /images answers 410.
  assert_eq "$(_c2 '.method == "GET" and (.path | test("^/images/search[?]limit=200"))')" 1 || { echo "images were not listed by search"; return 1; }
  assert_eq "$(_c2 '.method == "GET" and (.path | test("^/images([?]|$)"))')" 0 || { echo "the deprecated image list was asked"; return 1; }
  jq -e '.images | has("count") and has("more") and has("fields") and has("statuses")' <<<"$out" >/dev/null || { echo "provider-check images: $out"; return 1; }
  assert_eq "$(_c2 '.method == "GET" and (.path | test("^/sandboxes([?]|$)"))')" 0 || { echo "the deprecated list was asked"; return 1; }
  # Where search is not enabled (501 SEARCH_NOT_CONFIGURED): the plain list,
  # page by page, its labels matched here - the same sandboxes, nothing lost.
  local id2 pid2
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job 2>"$T/err")" || { echo "second create failed: $(cat "$T/err")"; return 1; }
  id2="$(jq -r .id <<<"$out")"; pid2="$(jq -r .provider_id <<<"$out")"
  rm -f "$D2/search-hidden"; : >"$D2/search-off"; printf '1\n' >"$D2/page-size"
  out="$(_cel sandbox reap --once 2>"$T/err")" || { echo "reap without search failed: $out $(cat "$T/err")"; return 1; }
  jq -e --arg r "$rogue" '.errors == [] and .kept_unknown == [$r] and .lost == []' <<<"$out" >/dev/null || { echo "reap without search: $out"; return 1; }
  [ "$(_c2 '.method == "GET" and (.path | test("^/sandboxes[?].*cursor="))')" -ge 1 ] || { echo "the plain list was not paged"; return 1; }
  assert_eq "$(_field "$id" state)" running || return 1
  out="$(_cel sandbox resolve "$id2" 2>"$T/err")" || { echo "resolve without search failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(jq -r '.provider.provider_id' <<<"$out")" "$pid2" || { echo "resolve: $out"; return 1; }
  out="$(_cel sandbox provider-check --provider daytona 2>"$T/err")" || { echo "provider-check without search failed: $(cat "$T/err")"; return 1; }
  assert_eq "$(jq -r '.sandboxes.count' <<<"$out")" 4 || { echo "provider-check: $out"; return 1; }
  rm -rf "$T"
}

# The published price of this test's size, USD a second (the cost tests' figure).
_rate2() { awk 'BEGIN { printf "%.15f", (2 * 0.101 + 8 * 0.0162 + 20 * 0.000108) / 3600 }'; }
# The compute charges booked for one sandbox, in USD.
_ledger_usd() { jq -s --arg id "$1" '[.[] | select(.sandbox == $id and .kind == "compute") | .usd] | add // 0' "$SB/spend.jsonl"; }

# The incident of 20 December: the meter last read the sandbox stopped; Daytona
# then says it started at S, and the next reading sees it running. The run is
# counted from S, not from that last reading (which booked the whole gap).
test_v2_a_sandbox_found_running_is_counted_from_the_start_daytona_gives() {
  _d2 || return 1
  local id pid P0 P1 S P2 before after rate
  id="$(_cel sandbox create --provider daytona --owner alice --purpose job | jq -r .id)"
  [ -n "$id" ] && [ "$id" != null ] || { echo "create failed"; return 1; }
  pid="$(_cel sandbox status "$id" | jq -r .provider_id)"
  P0=$(( $(date +%s) + 100 )); P1=$(( P0 + 1000 )); S=$(( P1 + 900 )); P2=$(( P1 + 1000 ))
  CEL_SANDBOX_NOW=$P0 _cel sandbox reap --once >/dev/null 2>"$T/err" || { echo "reap: $(cat "$T/err")"; return 1; }
  _fake2 stop "{\"id\":\"$pid\",\"at\":$((P0 + 10))}"
  CEL_SANDBOX_NOW=$P1 _cel sandbox reap --once >/dev/null 2>"$T/err" || { echo "reap: $(cat "$T/err")"; return 1; }
  before="$(_ledger_usd "$id")"
  _fake2 start "{\"id\":\"$pid\",\"at\":$S}"
  CEL_SANDBOX_NOW=$P2 _cel sandbox reap --once >/dev/null 2>"$T/err" || { echo "reap: $(cat "$T/err")"; return 1; }
  CEL_SANDBOX_NOW=$((P2 + 1)) _cel sandbox reap --once >/dev/null 2>"$T/err" || { echo "reap: $(cat "$T/err")"; return 1; }
  after="$(_ledger_usd "$id")"
  rate="$(_rate2)"
  awk -v a="$after" -v b="$before" -v r="$rate" -v s="$((P2 + 1 - S))" \
    'BEGIN { d = (a - b) - s * r; if (d < 0) d = -d; exit !(d < 1e-9) }' \
    || { echo "the run after its start booked $(awk -v a="$after" -v b="$before" 'BEGIN { print a - b }') USD, not $((P2 + 1 - S)) seconds at $rate"; return 1; }
  rm -rf "$T"
}

# `cost` counts what ran since the last reading and books none of it: the
# ledger, the meter and the receipts stay byte for byte as they were.
test_v2_cost_shows_what_ran_since_the_last_reading_and_writes_nothing() {
  _d2 || return 1
  local id P booked before out
  _sandbox_files() { (cd "$SB" && find . -type f -print0 | sort -z | xargs -0 sha256sum); }
  id="$(_cel sandbox create --provider daytona --owner alice --purpose job | jq -r .id)"
  [ -n "$id" ] && [ "$id" != null ] || { echo "create failed"; return 1; }
  P=$(( $(date +%s) + 100 ))
  CEL_SANDBOX_NOW=$P _cel sandbox reap --once >/dev/null 2>"$T/err" || { echo "reap: $(cat "$T/err")"; return 1; }
  booked="$(_ledger_usd "$id")"
  before="$(_sandbox_files)"
  case "$before" in *" ./meters/"*) ;; *) echo "no meter file: $before"; return 1 ;; esac
  out="$(CEL_SANDBOX_NOW=$((P + 500)) _cel sandbox cost "$id" 2>"$T/err")" || { echo "cost: $(cat "$T/err")"; return 1; }
  jq -e --argjson b "$booked" '.compute_usd > $b' <<<"$out" >/dev/null || { echo "booked $booked, and cost says: $out"; return 1; }
  [ "$(_sandbox_files)" = "$before" ] || { echo "cost changed a file:"; diff <(echo "$before") <(_sandbox_files); return 1; }
  rm -rf "$T"
}

# Daytona gives no start for a sandbox it runs: the run is at most from the
# reading that first saw it, and the row and the month say so.
test_v2_a_run_the_provider_gives_no_start_for_is_marked_at_most() {
  _d2 || return 1
  local id pid P row out
  id="$(_cel sandbox create --provider daytona --owner alice --purpose job | jq -r .id)"
  [ -n "$id" ] && [ "$id" != null ] || { echo "create failed"; return 1; }
  pid="$(_cel sandbox status "$id" | jq -r .provider_id)"
  _fake2 start "{\"id\":\"$pid\",\"at\":null}"
  P=$(( $(date +%s) + 100 ))
  CEL_SANDBOX_NOW=$P _cel sandbox reap --once >/dev/null 2>"$T/err" || { echo "reap: $(cat "$T/err")"; return 1; }
  row="$(jq -s -c --arg id "$id" '[.[] | select(.sandbox == $id and .kind == "compute")] | last' "$SB/spend.jsonl")"
  jq -e '.usd > 0 and .measured_usd != null and .measured_usd < .usd' <<<"$row" >/dev/null || { echo "the row: $row"; return 1; }
  out="$(CEL_SANDBOX_NOW=$P _cel sandbox cost "$id" 2>"$T/err")" || { echo "cost: $(cat "$T/err")"; return 1; }
  jq -e '.month_measured_usd < .month_at_most_usd' <<<"$out" >/dev/null || { echo "cost: $out"; return 1; }
  rm -rf "$T"
}

# `cel sandbox status` shows the start Daytona gives, where it gives one.
test_v2_status_shows_the_start_daytona_gives() {
  _d2 || return 1
  local id pid S
  id="$(_cel sandbox create --provider daytona --owner alice --purpose job | jq -r .id)"
  [ -n "$id" ] && [ "$id" != null ] || { echo "create failed"; return 1; }
  pid="$(_cel sandbox status "$id" | jq -r .provider_id)"
  S=$(( $(date +%s) - 60 ))
  _fake2 start "{\"id\":\"$pid\",\"at\":$S}"
  assert_eq "$(_field "$id" provider_started_at)" "$S" || return 1
  rm -rf "$T"
}
