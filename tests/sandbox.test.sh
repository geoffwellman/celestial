# shellcheck shell=bash
# SANDBOXES, FROM OUTSIDE (docs/sandboxes.md): `bin/cel sandbox …` reaches the
# Rust runtime of this checkout (tests/lib/rt-fixture.sh) and runs against the
# `fake` provider, whose sandboxes are folders under CEL_SANDBOX_FAKE_DIR.
# Docker is kept out of reach (DOCKER_HOST names no socket), so the reaper
# only ever sees the fake provider here; tests/sandbox-docker.test.sh covers
# local-docker.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

_sbx() { # -> T, SB (state folder); a fresh fake provider and runtime
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  SB="$XDG_DATA_HOME/cel/sandbox"
  export CEL_SANDBOX_FAKE_DIR="$T/fake" DOCKER_HOST="unix://$T/no-docker.sock" CEL_INBOX_DIR="$T/inbox"
  unset CEL_SANDBOX_FAKE_FAIL CEL_SANDBOX_NOW
}
_cel() { "$CEL_ROOT/bin/cel" "$@"; }
_new() { # [create flags...] -> the new sandbox's id on stdout
  _cel sandbox create --provider fake --owner alice --workspace demo "$@" | jq -r .id
}
_field() { _cel sandbox status "$1" | jq -r ".$2"; }
_repo() { # <dir> - a repository with one commit on main
  git init -q -b main "$1" && printf 'one\n' >"$1/README" && git -C "$1" add README \
    && git -C "$1" commit -qm one
}

test_sandbox_create_exec_put_get_and_destroy() {
  _sbx || return 1
  local id out
  id="$(_new)"
  [ -n "$id" ] && [ "$id" != null ] || { echo "create gave no id"; return 1; }
  assert_eq "$(_field "$id" state)" running || return 1
  assert_eq "$(_field "$id" provider_state)" running || return 1
  printf 'payload\n' >"$T/in.txt"
  _cel sandbox put "$id" "$T/in.txt" /cel/data/in.txt >/dev/null || return 1
  out="$(_cel sandbox exec "$id" --workdir /cel/data -- cat in.txt)" || { echo "exec failed: $out"; return 1; }
  assert_eq "$(jq -r .stdout <<<"$out")" "payload" || return 1
  assert_eq "$(jq -r .exit <<<"$out")" 0 || return 1
  _cel sandbox exec "$id" --workdir /cel/data -- sh -c 'echo made >out.txt' >/dev/null || return 1
  _cel sandbox get "$id" /cel/data/out.txt "$T/out.txt" >/dev/null || return 1
  assert_eq "$(cat "$T/out.txt")" made || return 1
  # A failing command is exit 1 with its own exit code in the JSON.
  local rc=0; out="$(_cel sandbox exec "$id" -- sh -c 'exit 3')" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_eq "$(jq -r .exit <<<"$out")" 3 || return 1
  assert_eq "$(_cel sandbox list --owner alice | jq length)" 1 || return 1
  _cel sandbox destroy "$id" >/dev/null || { echo "destroy failed"; return 1; }
  assert_eq "$(_field "$id" state)" destroyed || return 1
  [ ! -d "$T/fake/fake-$id" ] || { echo "the fake sandbox is still there"; return 1; }
  grep -q "^destroy fake-$id" "$T/fake/calls.log" || { echo "destroy never reached the provider"; return 1; }
  assert_eq "$(_cel sandbox list --owner alice | jq length)" 0 || return 1
  rm -rf "$T"
}

test_sandbox_receipt_is_recorded_before_the_provider_is_called() {
  _sbx || return 1
  local id rc=0 f
  id="$(_new)"
  grep -qx "create $id receipt=present" "$T/fake/calls.log" \
    || { echo "the provider was called before the receipt existed:"; cat "$T/fake/calls.log"; return 1; }
  jq -e '.schema == 1 and .owner == "alice" and .workspace == "demo" and .provider == "fake"' \
    "$SB/receipts/$id.json" >/dev/null || { echo "receipt fields wrong"; return 1; }
  [ -f "$SB/receipts/$id.lock" ] || { echo "no per-receipt lock"; return 1; }
  # A provider that refuses leaves the receipt, handed to the reaper with its reason.
  CEL_SANDBOX_FAKE_FAIL=create _cel sandbox create --provider fake --owner alice >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1 || return 1
  f="$(grep -l 'injected' "$SB"/receipts/*.json | head -1)"
  [ -n "$f" ] || { echo "no receipt kept with the failure reason"; return 1; }
  jq -e '.state == "destroyed"' "$f" >/dev/null || { echo "the failed create's receipt was not reaped"; return 1; }
  rm -rf "$T"
}

test_sandbox_dispatch_runs_a_job_returns_files_mails_the_result_and_destroys() {
  _sbx || return 1
  _repo "$T/repo" || return 1
  local out id
  out="$(_cel sandbox dispatch --provider fake --repo "$T/repo" --to widget-orch \
    --cmd 'cat README >seen.txt && echo all good' --result seen.txt)" || { echo "dispatch failed: $out"; return 1; }
  id="$(jq -r .id <<<"$out")"
  assert_eq "$(jq -r .exit <<<"$out")" 0 || return 1
  assert_eq "$(jq -r .sent <<<"$out")" true || return 1
  assert_eq "$(jq -r .commit <<<"$out")" "$(git -C "$T/repo" rev-parse HEAD)" || return 1
  assert_eq "$(cat "$SB/results/$id/seen.txt")" one || return 1
  grep -rqF "sandbox job $id passed" "$T/inbox" || { echo "no result mail"; return 1; }
  grep -rqF "all good" "$T/inbox" || { echo "the mail lacks the job's last line"; return 1; }
  assert_eq "$(_field "$id" state)" destroyed || return 1
  # A failing job is reported as failed, and still destroyed.
  local rc=0
  out="$(_cel sandbox dispatch --provider fake --repo "$T/repo" --to widget-orch --cmd 'exit 4')" || rc=$?
  assert_eq "$rc" 1 || return 1
  id="$(jq -r .id <<<"$out")"
  grep -rqF "sandbox job $id failed: exit 4" "$T/inbox" || { echo "no failure mail"; return 1; }
  assert_eq "$(_field "$id" state)" destroyed || return 1
  rm -rf "$T"
}

test_sandbox_collect_accepts_a_good_bundle_and_refuses_each_failed_check() {
  _sbx || return 1
  _repo "$T/repo" || return 1
  mkdir -p "$T/repo/.github/workflows" && printf 'ci\n' >"$T/repo/.github/workflows/ci.yml"
  git -C "$T/repo" add .github && git -C "$T/repo" commit -qm ci
  local id out rc
  # The sandbox's work: a clone that commits on a branch and bundles it.
  _work() { # <branch> <commands...> - a branch of main in $T/w-<branch>, bundled into the sandbox
    local b="$1"; shift
    rm -rf "$T/w-$b"; git clone -q "$T/repo" "$T/w-$b" && git -C "$T/w-$b" checkout -qb "$b" || return 1
    ( cd "$T/w-$b" && eval "$*" && git add -A && git commit -qm "$b" ) || return 1
    git -C "$T/w-$b" bundle create -q "$T/$b.bundle" "main..$b" || return 1
    _cel sandbox put "$id" "$T/$b.bundle" /cel/out/branch.bundle >/dev/null
  }
  _collect() { # <branch> [flags...] -> rc in rc, output in out
    local b="$1"; shift
    rc=0; out="$(_cel sandbox collect "$id" --repo "$T/repo" --branch "$b" --base main "$@" 2>&1)" || rc=$?
  }
  id="$(_new)"
  _work feature 'mkdir -p docs && printf "doc\n" >docs/a.md' || return 1
  _collect feature --allow 'docs/**'
  assert_eq "$rc" 0 || { echo "a good bundle was refused: $out"; return 1; }
  assert_eq "$(jq -r '.files | join(",")' <<<"$out")" "docs/a.md" || return 1
  assert_eq "$(git -C "$T/repo" rev-parse feature)" "$(git -C "$T/w-feature" rev-parse feature)" || return 1
  # --allow is required: there is no allow-everything default
  _collect feature
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "--allow is required" || return 1
  # paths outside the allowed set
  _collect feature --allow 'src/**'
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "paths outside the allowed set" || return 1
  # the wrong branch
  _collect other --allow 'docs/**'
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "does not carry branch other" || return 1
  # over the size limit: refused before it is even fetched from the sandbox
  _collect feature --allow 'docs/**' --max-bytes 10
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "byte limit" || return 1
  # a rename out of .github/ deletes a protected path: both ends are judged
  _work moved 'mkdir -p docs && git mv .github/workflows/ci.yml docs/ci.md' || return 1
  _collect moved --allow 'docs/**'
  assert_eq "$rc" 1 || { echo "a rename out of .github/ was accepted: $out"; return 1; }
  assert_contains "$out" ".github/workflows/ci.yml" || return 1
  # a symlink, even under an allowed path, needs its own opt-in
  _work linked 'mkdir -p docs && ln -s /etc/passwd docs/link' || return 1
  _collect linked --allow 'docs/**'
  assert_eq "$rc" 1 || { echo "a symlink was accepted: $out"; return 1; }
  assert_contains "$out" "symlink" || return 1
  _collect linked --allow 'docs/**' --allow-mode symlink
  assert_eq "$rc" 0 || { echo "an opted-in symlink was refused: $out"; return 1; }
  # .gitattributes needs an --allow naming it exactly
  _work attrs 'printf "* filter=x\n" >.gitattributes' || return 1
  _collect attrs --allow '*'
  assert_eq "$rc" 1 || { echo ".gitattributes passed a wildcard: $out"; return 1; }
  # not a fast-forward of the base: main moved on without it
  _work late 'printf "x\n" >docs-late.md' || return 1
  printf 'two\n' >>"$T/repo/README" && git -C "$T/repo" commit -qam two
  _collect late --allow '*'
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "not a fast-forward" || return 1
  [ -z "$(git -C "$T/repo" for-each-ref refs/cel-sandbox)" ] || { echo "a quarantine ref was left behind"; return 1; }
  rm -rf "$T"
}

test_sandbox_reaper_keeps_and_alerts_on_an_unknown_sandbox() {
  _sbx || return 1
  local out id
  id="$(_new)"
  # Something with a Celestial label that no receipt accounts for.
  mkdir -p "$T/fake/fake-rogue/root"
  printf '{"labels":{"cel.sandbox":"sbx-rogue","cel.owner":"mallory"},"state":"running"}' >"$T/fake/fake-rogue/meta.json"
  out="$(_cel sandbox reap --once)" || { echo "reap failed: $out"; return 1; }
  assert_eq "$(jq -r '.kept_unknown | join(",")' <<<"$out")" fake-rogue || return 1
  [ -d "$T/fake/fake-rogue" ] || { echo "the reaper deleted an unknown sandbox"; return 1; }
  ! grep -q '^destroy fake-rogue' "$T/fake/calls.log" || { echo "the reaper tried to destroy it"; return 1; }
  jq -e 'select(.kind == "unknown_sandbox" and .provider_id == "fake-rogue")' "$SB/alerts.jsonl" >/dev/null \
    || { echo "no alert recorded"; return 1; }
  assert_eq "$(_field "$id" state)" running || return 1
  # A recorded sandbox past its expiry is destroyed by the same pass.
  out="$(CEL_SANDBOX_NOW=$(( $(date +%s) + 999999 )) _cel sandbox reap --once)" || return 1
  assert_eq "$(jq -r '.destroyed | join(",")' <<<"$out")" "$id" || return 1
  [ -d "$T/fake/fake-rogue" ] || { echo "the unknown sandbox went on the second pass"; return 1; }
  rm -rf "$T"
}

test_sandbox_per_sandbox_cap_is_hard() {
  _sbx || return 1
  local id rc=0 out
  id="$(_new --max-usd 1)"
  _cel sandbox exec "$id" -- true >/dev/null || { echo "exec under the cap was refused"; return 1; }
  # The provider now reports USD 2 spent.
  jq '.cost_usd = 2' "$T/fake/fake-$id/meta.json" >"$T/m" && mv "$T/m" "$T/fake/fake-$id/meta.json"
  assert_eq "$(_cel sandbox cost "$id" | jq ".spent_usd == 2")" true || return 1
  out="$(_cel sandbox exec "$id" -- true 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "at its cap" || return 1
  out="$(_cel sandbox reap --once)" || return 1
  assert_eq "$(jq -r '.stopped | join(",")' <<<"$out")" "$id" || return 1
  assert_eq "$(_field "$id" state)" stopped || return 1
  rc=0; _cel sandbox resume "$id" >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1 || { echo "a sandbox at its cap resumed"; return 1; }
  grep -q '"kind":"compute"' "$SB/spend.jsonl" || { echo "no ledger row"; return 1; }
  rm -rf "$T"
}

# A gateway stand-in: answers every request with usage figures and records
# the Authorization header it was given.
_fake_gateway() { # <port file> <seen file>
  python3 - "$1" "$2" <<'PY' &
import http.server, json, os, sys, time
port_file, seen = sys.argv[1], sys.argv[2]
delay = float(os.environ.get("CEL_FAKE_GW_DELAY", "0"))
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        self.rfile.read(int(self.headers.get("content-length", 0)))
        time.sleep(delay)
        with open(seen, "a") as f:
            f.write(self.headers.get("authorization", "") + "\n")
        body = json.dumps({"ok": True, "usage": {"prompt_tokens": 3, "completion_tokens": 4, "total_tokens": 7}}).encode()
        self.send_response(200); self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(port_file, "w").write(str(s.server_address[1]))
s.serve_forever()
PY
}
_wait_file() { local i; for i in $(seq 1 100); do [ -s "$1" ] && return 0; sleep 0.1; done; return 1; }

test_sandbox_proxy_enforces_caps_and_audits_before_forwarding() {
  _sbx || return 1
  local tok id gport pport out code
  _fake_gateway "$T/gport" "$T/seen"; _wait_file "$T/gport" || { echo "gateway stand-in did not start"; return 1; }
  gport="$(cat "$T/gport")"
  pport="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
  CEL_GATEWAY_KEY=gw-secret CEL_SANDBOX_GATEWAY="http://127.0.0.1:$gport" CEL_SANDBOX_PROXY_ADDR="127.0.0.1:$pport" \
    "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-proxy 2>"$T/proxy.log" &
  out="$(_cel sandbox create --provider fake --owner alice --models m1 --max-requests 1 --max-tokens 100)" || return 1
  tok="$(jq -r .token <<<"$out")"; id="$(jq -r .id <<<"$out")"
  [ -n "$tok" ] && [ "$tok" != null ] || { echo "no token minted"; return 1; }
  ! grep -qF "$tok" "$SB/receipts/$id.json" || { echo "the token itself is in the receipt"; return 1; }
  local i; for i in $(seq 1 50); do grep -q listening "$T/proxy.log" && break; sleep 0.1; done
  _post() { curl -s -o "$T/body" -w '%{http_code}' -H "Authorization: Bearer $1" \
    -H 'content-type: application/json' -d "{\"model\":\"$2\",\"max_tokens\":10}" "http://127.0.0.1:$pport/v1/chat/completions"; }
  code="$(_post "$tok" m2)"; assert_eq "$code" 403 || return 1   # model not allowed
  code="$(_post nope m1)"; assert_eq "$code" 401 || return 1     # unknown token
  code="$(_post "$tok" m1)"; assert_eq "$code" 200 || return 1
  assert_eq "$(jq -r .ok "$T/body")" true || return 1
  assert_eq "$(cat "$T/seen")" "Bearer gw-secret" || { echo "the gateway did not get the gateway key"; return 1; }
  code="$(_post "$tok" m1)"; assert_eq "$code" 403 || return 1   # over the request cap
  assert_contains "$(cat "$T/body")" "request cap" || return 1
  assert_eq "$(grep -c . "$T/seen")" 1 || { echo "a refused request reached the gateway"; return 1; }
  # Audit: forward written before the call, and a row for each refusal.
  assert_eq "$(jq -r 'select(.sandbox == "'"$id"'") | .decision' "$SB/audit.jsonl" | tr '\n' ' ')" \
    "refused forward refused " || return 1
  for i in $(seq 1 50); do [ "$(_field "$id" usage.tokens)" = 7 ] && break; sleep 0.1; done
  assert_eq "$(_field "$id" usage.tokens)" 7 || return 1
  rm -rf "$T"
}

test_sandbox_proxy_listens_on_loopback_only() {
  _sbx || return 1
  local rc=0 out
  out="$(CEL_GATEWAY_KEY=k CEL_SANDBOX_PROXY_ADDR=0.0.0.0:0 "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-proxy 2>&1)" || rc=$?
  assert_eq "$rc" 2 || return 1
  assert_contains "$out" "127.0.0.1 only" || return 1
  rm -rf "$T"
}

test_sandbox_guard_refuses_agent_writes_to_sandbox_state() {
  local out
  out="$(source "$CEL_ROOT/lib/guard.sh"; guard_classify solo "rm $XDG_DATA_HOME/cel/sandbox/receipts/x.json")"
  assert_contains "$out" "deny sandbox receipts" || return 1
  out="$(source "$CEL_ROOT/lib/guard.sh"; guard_classify_path solo "$XDG_DATA_HOME/cel/sandbox/spend.jsonl")"
  assert_contains "$out" "deny" || return 1
  out="$(source "$CEL_ROOT/lib/guard.sh"; guard_classify_read solo "$XDG_DATA_HOME/cel/sandbox/keys/proxy.env")"
  assert_contains "$out" "deny" || return 1
  out="$(source "$CEL_ROOT/lib/guard.sh"; guard_classify solo "cd $XDG_DATA_HOME/cel && cat s*/keys/*")"
  assert_contains "$out" "deny sandbox receipts" || { echo "a glob reached the key files"; return 1; }
  out="$(source "$CEL_ROOT/lib/guard.sh"; guard_classify solo "cd $XDG_DATA_HOME/cel && ls inbox/*")"
  assert_eq "$out" allow || return 1
  out="$(source "$CEL_ROOT/lib/guard.sh"; guard_classify solo "cel sandbox list --owner alice")"
  assert_eq "$out" allow || return 1
}

test_sandbox_a_create_that_fails_late_leaves_no_unaccounted_sandbox() {
  _sbx || return 1
  local rc=0 f
  # The provider made the sandbox, then the create failed (a start that
  # failed, a deadline hit): the receipt goes straight to the reaper.
  CEL_SANDBOX_FAKE_FAIL=create-late _cel sandbox create --provider fake --owner alice >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1 || return 1
  f="$(ls "$SB"/receipts/*.json)"
  jq -e '.state == "destroyed" and (.note | test("create failed"))' "$f" >/dev/null \
    || { echo "receipt not destroyed:"; cat "$f"; return 1; }
  [ -z "$(ls -d "$T"/fake/fake-* 2>/dev/null)" ] || { echo "the half-made sandbox is still there"; return 1; }
  # One that shows up after its receipt says destroyed is a leftover: destroyed and alerted.
  local id; id="$(jq -r .id "$f")"
  mkdir -p "$T/fake/fake-$id/root"
  printf '{"labels":{"cel.sandbox":"%s","cel.owner":"alice"},"state":"running"}' "$id" >"$T/fake/fake-$id/meta.json"
  out="$(_cel sandbox reap --once)" || { echo "reap failed: $out"; return 1; }
  [ ! -d "$T/fake/fake-$id" ] || { echo "a leftover was kept"; return 1; }
  jq -e 'select(.kind == "leftover_sandbox")' "$SB/alerts.jsonl" >/dev/null || { echo "no leftover alert"; return 1; }
  rm -rf "$T"
}

test_sandbox_reaper_alerts_once_per_unknown_sandbox() {
  _sbx || return 1
  mkdir -p "$T/fake/fake-rogue/root"
  printf '{"labels":{"cel.sandbox":"sbx-rogue"},"state":"running"}' >"$T/fake/fake-rogue/meta.json"
  _cel sandbox reap --once >/dev/null || return 1
  _cel sandbox reap --once >/dev/null || return 1
  assert_eq "$(grep -c '"unknown_sandbox"' "$SB/alerts.jsonl")" 1 || return 1
  rm -rf "$T"
}

test_sandbox_max_usd_and_a_model_token_are_not_offered_together() {
  _sbx || return 1
  local rc=0 out
  out="$(_cel sandbox create --provider fake --owner alice --max-usd 5 --models m1 --max-requests 1 --max-tokens 10 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "--max-usd caps compute spend only" || return 1
  [ -z "$(ls "$SB"/receipts/*.json 2>/dev/null)" ] || { echo "a receipt was written anyway"; return 1; }
  rm -rf "$T"
}

test_sandbox_proxy_reserves_tokens_so_concurrent_requests_cannot_pass_the_cap() {
  _sbx || return 1
  local tok id gport pport out i n
  CEL_FAKE_GW_DELAY=1 _fake_gateway "$T/gport" "$T/seen"; _wait_file "$T/gport" || { echo "gateway stand-in did not start"; return 1; }
  gport="$(cat "$T/gport")"
  pport="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
  CEL_GATEWAY_KEY=gw-secret CEL_SANDBOX_GATEWAY="http://127.0.0.1:$gport" CEL_SANDBOX_PROXY_ADDR="127.0.0.1:$pport" \
    "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-proxy 2>"$T/proxy.log" &
  out="$(_cel sandbox create --provider fake --owner alice --models m1 --max-requests 10 --max-tokens 100)" || return 1
  tok="$(jq -r .token <<<"$out")"; id="$(jq -r .id <<<"$out")"
  for i in $(seq 1 50); do grep -q listening "$T/proxy.log" && break; sleep 0.1; done
  # Each asks for up to 60 output tokens: only one reservation fits in 100.
  local -a pids=()
  for i in 1 2 3 4; do
    curl -s -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $tok" -H 'content-type: application/json' \
      -d '{"model":"m1","max_tokens":60}' "http://127.0.0.1:$pport/v1/messages" >>"$T/codes" &
    pids+=("$!")
  done
  wait "${pids[@]}"
  n="$(grep -c '^200$' "$T/codes")"
  assert_eq "$n" 1 || { echo "codes:"; cat "$T/codes"; return 1; }
  assert_eq "$(grep -c . "$T/seen")" 1 || return 1
  for i in $(seq 1 50); do [ "$(_field "$id" usage.reserved)" = 0 ] && break; sleep 0.1; done
  assert_eq "$(_field "$id" usage.reserved)" 0 || { echo "a reservation was never settled"; return 1; }
  assert_eq "$(_field "$id" usage.tokens)" 7 || return 1
  rm -rf "$T"
}

test_sandbox_proxy_refuses_paths_that_are_not_model_endpoints() {
  _sbx || return 1
  local tok gport pport out code
  _fake_gateway "$T/gport" "$T/seen"; _wait_file "$T/gport" || return 1
  gport="$(cat "$T/gport")"
  pport="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
  CEL_GATEWAY_KEY=gw-secret CEL_SANDBOX_GATEWAY="http://127.0.0.1:$gport" CEL_SANDBOX_PROXY_ADDR="127.0.0.1:$pport" \
    "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-proxy 2>"$T/proxy.log" &
  out="$(_cel sandbox create --provider fake --owner alice --models m1 --max-requests 5 --max-tokens 100000)" || return 1
  tok="$(jq -r .token <<<"$out")"
  local i; for i in $(seq 1 50); do grep -q listening "$T/proxy.log" && break; sleep 0.1; done
  code="$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $tok" -d '{"model":"m1"}' "http://127.0.0.1:$pport/v0/management/config")"
  assert_eq "$code" 404 || return 1
  code="$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $tok" "http://127.0.0.1:$pport/v1/models")"
  assert_eq "$code" 404 || return 1
  [ ! -s "$T/seen" ] || { echo "a refused path reached the gateway"; return 1; }
  # an unknown token is audited too
  code="$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer nope" -d '{"model":"m1"}' "http://127.0.0.1:$pport/v1/messages")"
  assert_eq "$code" 401 || return 1
  jq -e 'select(.reason == "unknown token")' "$SB/audit.jsonl" >/dev/null || { echo "unknown token not audited"; return 1; }
  rm -rf "$T"
}

test_sandbox_setup_restarts_a_running_proxy_when_its_key_file_changes() {
  _sbx || return 1
  export CEL_SYSTEMD_DIR="$T/units" CEL_GATEWAY_STATE="$T/gw"
  mkdir -p "$T/bin" "$CEL_GATEWAY_STATE"
  cat >"$T/bin/systemctl" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$T/systemctl.log"
case "\$*" in *is-active*) echo active ;; esac
EOS
  chmod +x "$T/bin/systemctl"
  local keep="$PATH"; PATH="$T/bin:$PATH"
  ( umask 077; printf 'key-one\n' >"$CEL_GATEWAY_STATE/api-key" )
  ( source "$CEL_ROOT/lib/install.sh"; setup_sandbox_units ) >/dev/null 2>&1
  : >"$T/systemctl.log"
  # Nothing changed: a running proxy is left alone.
  ( source "$CEL_ROOT/lib/install.sh"; setup_sandbox_units ) >/dev/null 2>&1
  ! grep -q 'restart cel-sandbox-proxy' "$T/systemctl.log" || { PATH="$keep"; echo "restarted with nothing changed"; return 1; }
  # A new gateway key: the key file is rewritten and the running proxy restarted.
  ( umask 077; printf 'key-two\n' >"$CEL_GATEWAY_STATE/api-key" )
  ( source "$CEL_ROOT/lib/install.sh"; setup_sandbox_units ) >/dev/null 2>&1
  PATH="$keep"
  grep -qx 'CEL_GATEWAY_KEY=key-two' "$SB/keys/proxy.env" || { echo "proxy.env not rewritten"; return 1; }
  assert_eq "$(stat -c %a "$SB/keys/proxy.env")" 600 || return 1
  grep -qx -- '--user restart cel-sandbox-proxy.service' "$T/systemctl.log" \
    || { echo "a running proxy was not restarted:"; cat "$T/systemctl.log"; return 1; }
  rm -rf "$T"
}

# First install: proxy.env does not exist yet, and checking it must not print
# the shell's "No such file or directory" for the missing redirect target.
test_sandbox_setup_first_install_prints_no_error_line() {
  _sbx || return 1
  export CEL_SYSTEMD_DIR="$T/units" CEL_GATEWAY_STATE="$T/gw"
  mkdir -p "$T/bin" "$CEL_GATEWAY_STATE"
  printf '#!/usr/bin/env bash\ncase "$*" in *is-active*) echo inactive ;; esac\n' >"$T/bin/systemctl"
  chmod +x "$T/bin/systemctl"
  rm -f "$SB/keys/proxy.env"
  local keep="$PATH" err; PATH="$T/bin:$PATH"
  err="$( ( source "$CEL_ROOT/lib/install.sh"; setup_sandbox_units ) 2>&1 >/dev/null)"
  PATH="$keep"
  [ -f "$SB/keys/proxy.env" ] || { echo "proxy.env not written"; return 1; }
  case "$err" in *"No such file"*) echo "first install printed: $err"; return 1 ;; esac
  rm -rf "$T"
}
