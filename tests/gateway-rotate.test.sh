# shellcheck shell=bash
# `cel gateway rotate-key` - the client key replaced with no downtime.
#
# Nothing here touches the live gateway, its key files or a live agent: the
# gateway is an HTTP stub on a free loopback port that answers /v1/models
# 200 only for a bearer listed under `api-keys:` in the fixture config.yaml,
# re-read on every request (CLIProxyAPI reloads the file on change), and the
# processes holding a key are a fake /proc (CEL_PROC_DIR) of environ, stat,
# comm and cwd entries. Every output is checked for both key values.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/gateway-rotate.sh"

_rk_setup() {
  T="$(mktemp -d)"
  # An agent's marks would refuse the owner-only verbs: the runner drops
  # CEL_* and OMP_GATEWAY_TOKEN, the harness markers are dropped here.
  unset CLAUDECODE OMPCODE CEL_GATEWAY_STUB
  export CEL_CONFIG_FILE="$T/cel.yaml" CEL_GATEWAY_STATE="$T/state" CEL_PROC_DIR="$T/proc"
  export CEL_GATEWAY_ROTATE_WAIT=5
  mkdir -p "$CEL_PROC_DIR"
  _gateway_claude_cli_version() { return 1; }
  cat >"$T/stub.py" <<'PY'
import http.server, os, re, sys, threading
cfg, portfile = sys.argv[1], sys.argv[2]
def keys():
    try:
        text = open(cfg).read()
    except OSError:
        return []
    out, on = [], False
    for line in text.splitlines():
        if line.startswith('api-keys:'):
            on = True
            continue
        if on:
            m = re.match(r'^  - "?([^"]*)"?\s*$', line)
            if m:
                out.append(m.group(1))
                continue
            on = False
    return out
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == '/healthz':
            code = 200
        elif self.path == '/v1/models':
            a = self.headers.get('Authorization', '')
            code = 200 if a.startswith('Bearer ') and a[7:] in keys() else 401
        else:
            code = 404
        self.send_response(code)
        self.end_headers()
        self.wfile.write(b'{"data":[]}' if code == 200 else b'{}')
    def log_message(self, *a):
        pass
s = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
open(portfile + '.tmp', 'w').write(str(s.server_port))
os.rename(portfile + '.tmp', portfile)
# A dead man's switch: a stub a killed test leaves behind ends itself.
threading.Timer(60, lambda: os._exit(0)).start()
s.serve_forever()
PY
  python3 "$T/stub.py" "$CEL_GATEWAY_STATE/config.yaml" "$T/port" >/dev/null 2>&1 &
  STUB_PID=$!
  local i=0
  while [ ! -s "$T/port" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  printf 'gateway:\n  port: %s\n' "$(cat "$T/port")" >"$CEL_CONFIG_FILE"
  _gateway_config_write
  OLD="$(cat "$CEL_GATEWAY_STATE/api-key")"
  : >"$T/outs"
}
_rk_teardown() {
  kill "$STUB_PID" 2>/dev/null || true
  rm -rf "$T"
}

# Run the verb as `cel gateway rotate-key` would, its exit contained; every
# output is appended to $T/outs (callers run this in a $(...) subshell) for
# the no-key-printed check.
_rk() { # <args...> -> output; status of the verb
  local out rc=0
  out="$( (cmd_gateway rotate-key "$@") 2>&1)" || rc=$?
  printf '%s\n' "$out" >>"$T/outs"
  printf '%s' "$out"
  return "$rc"
}

# The HTTP status the stub answers one key with.
_rk_code() { # <key>
  printf 'Authorization: Bearer %s\n' "$1" \
    | curl -s -o /dev/null -w '%{http_code}' -m 5 "http://127.0.0.1:$(cat "$T/port")/v1/models" -H @-
}

# The keys config.yaml lists, in order, by sha256 (never compared as values
# in an assertion message).
_rk_config_fps() {
  local k
  while IFS= read -r k; do printf '%s\n' "$(_gwr_fp_of "$k")"; done < <(_gwr_config_keys)
}

# A fake process: <pid> <ppid> <comm> <cwd> [K=V ...] as its environ.
_rk_proc() {
  local pid="$1" ppid="$2" comm="$3" cwd="$4" d; shift 4
  d="$CEL_PROC_DIR/$pid"; mkdir -p "$d"
  printf '%s (%s) S %s 0 0 0\n' "$pid" "$comm" "$ppid" >"$d/stat"
  printf '%s\n' "$comm" >"$d/comm"
  ln -s "$cwd" "$d/cwd"
  if [ $# -gt 0 ]; then printf '%s\0' "$@" >"$d/environ"; else : >"$d/environ"; fi
}

# NO KEY VALUE IS EVER PRINTED, by any verb, on success or refusal.
_rk_no_key_printed() {
  local k outs; outs="$(cat "$T/outs")"
  [ -n "$outs" ] || { echo "no output was recorded"; return 1; }
  for k in "$OLD" "${NEW:-}"; do
    [ -n "$k" ] || continue
    case "$outs" in *"$k"*) echo "a key value reached the output"; return 1 ;; esac
  done
}

test_rotate_stage_accepts_both_keys_and_hands_new_launches_the_new_key() {
  _rk_setup
  local out; out="$(_rk --stage)" || { echo "$out"; _rk_teardown; return 1; }
  NEW="$(cat "$CEL_GATEWAY_STATE/api-key")"
  [ -n "$NEW" ] && [ "$NEW" != "$OLD" ] || { echo "api-key was not replaced"; _rk_teardown; return 1; }
  assert_eq "$(_gwr_fp_of "$(cat "$CEL_GATEWAY_STATE/api-key.previous")")" "$(_gwr_fp_of "$OLD")"
  [ ! -e "$CEL_GATEWAY_STATE/api-key.next" ] || { echo "api-key.next left behind"; _rk_teardown; return 1; }
  assert_eq "$(stat -c %a "$CEL_GATEWAY_STATE/api-key")" 600
  assert_eq "$(stat -c %a "$CEL_GATEWAY_STATE/api-key.previous")" 600
  # two valid keys, the old one listed first
  assert_eq "$(_rk_code "$OLD")" 200
  assert_eq "$(_rk_code "$NEW")" 200
  assert_eq "$(_rk_config_fps | tr '\n' ' ')" "$(_gwr_fp_of "$OLD") $(_gwr_fp_of "$NEW") "
  assert_contains "$out" "the gateway accepts both keys"
  assert_contains "$out" "rotation   staged"
  # a refresh mid-rotation (cel update) keeps both keys
  _gateway_config_write
  assert_eq "$(_rk_code "$OLD")" 200
  assert_eq "$(_rk_code "$NEW")" 200
  # a launch from here carries the NEW key: the launcher's own env words
  local got
  got="$( source "$CEL_ROOT/lib/run.sh"
          GATEWAY_ENV=()
          _run_gateway_env pi pi-agent
          bash -c "env ${GATEWAY_ENV[*]} printenv OMP_GATEWAY_TOKEN" | tr -d '\n' | _gwr_fp )"
  assert_eq "$got" "$(_gwr_fp_of "$NEW")"
  # a second stage over a staged rotation changes nothing
  out="$(_rk --stage)" && { echo "a second stage succeeded"; _rk_teardown; return 1; }
  assert_contains "$out" "already staged"
  assert_eq "$(_gwr_fp_of "$(cat "$CEL_GATEWAY_STATE/api-key")")" "$(_gwr_fp_of "$NEW")"
  _rk_no_key_printed || { _rk_teardown; return 1; }
  _rk_teardown
}

test_rotate_status_finds_old_key_holders_by_hash_with_a_restart_plan() {
  _rk_setup
  _rk --stage >/dev/null || { _rk_teardown; return 1; }
  NEW="$(cat "$CEL_GATEWAY_STATE/api-key")"
  local ws=/w/plane
  # a product agent and the tool shell it spawned: one launch, two processes
  _rk_proc 100 1 omp "$ws/products/celestial" CEL_ROLE=solo CEL_INBOX_ME=celestial-orch CEL_INBOX_WS=plane \
    CEL_PRODUCT=celestial CEL_WORKSPACE=$ws "OMP_GATEWAY_TOKEN=$OLD"
  _rk_proc 101 100 bash "$ws/products/celestial" CEL_ROLE=solo CEL_INBOX_ME=celestial-orch CEL_INBOX_WS=plane \
    CEL_PRODUCT=celestial "OMP_GATEWAY_TOKEN=$OLD"
  # a solo lane, a reviewer, core and a workspace root
  _rk_proc 200 1 omp "$ws/.cel/solo/celestial/lane-disk-cleanup" CEL_ROLE=solo CEL_INBOX_ME=celestial-disk-cleanup \
    CEL_INBOX_WS=plane CEL_PRODUCT=celestial "OMP_GATEWAY_TOKEN=$OLD"
  _rk_proc 300 1 pi /w/reviews/celestial-pr-270 CEL_ROLE=reviewer CEL_INBOX_ME=celestial-pr-270-review \
    CEL_INBOX_WS=plane "OMP_GATEWAY_TOKEN=$OLD"
  _rk_proc 400 1 omp /home/u/.local/share/cel/core CEL_ROLE=core CEL_INBOX_ME=root "OMP_GATEWAY_TOKEN=$OLD"
  _rk_proc 450 1 omp "$ws" CEL_ROLE=root CEL_INBOX_ME=root CEL_INBOX_WS=plane "OMP_GATEWAY_TOKEN=$OLD"
  # launched after the stage: the new key - not a holder of the old one
  _rk_proc 500 1 omp /w/widget CEL_ROLE=solo CEL_INBOX_ME=widget-orch CEL_INBOX_WS=widgets CEL_PRODUCT=widget \
    "OMP_GATEWAY_TOKEN=$NEW"
  # no key at all, and a key that is neither
  _rk_proc 600 1 zsh /home/u
  _rk_proc 700 1 node /tmp CEL_INBOX_ME=stranger "OMP_GATEWAY_TOKEN=not-a-gateway-key"
  local out; out="$(_rk --status)" || { echo "$out"; _rk_teardown; return 1; }
  assert_contains "$out" "accepts 2 key(s): old (sha256 $(_gwr_fp_of "$OLD" | cut -c1-12)), new (sha256 $(_gwr_fp_of "$NEW" | cut -c1-12))"
  assert_contains "$out" "1 launch(es) already hold the new key"
  assert_contains "$out" "Still on the OLD key: 5 launch(es), 6 process(es)"
  local name
  for name in celestial-orch celestial-disk-cleanup celestial-pr-270-review root; do
    assert_contains "$out" "$name" || { _rk_teardown; return 1; }
  done
  case "$out" in *widget-orch*|*stranger*|*" 101 "*) echo "a non-holder or a child was listed: $out"; _rk_teardown; return 1 ;; esac
  assert_contains "$out" "cel run orchestrator --product celestial --workspace plane --restart"
  assert_contains "$out" "cel run solo --product celestial --lane disk-cleanup --workspace plane --restart"
  assert_contains "$out" "cel run reviewer --repo celestial --pr 270 --workspace plane"
  assert_contains "$out" "cel run root --workspace plane --restart"
  assert_contains "$out" "cel core --restart"
  # root and core last, core the very last step
  local plan; plan="$(printf '%s\n' "$out" | sed -n '/Restart plan/,$p')"
  assert_eq "$(printf '%s\n' "$plan" | grep -E '^    [0-9]+\. ' | tail -2 | sed -E 's/^ +[0-9]+\. //')" \
    "cel run root --workspace plane --restart
cel core --restart"
  _rk_no_key_printed || { _rk_teardown; return 1; }
  _rk_teardown
}

test_rotate_status_is_open_to_agents_and_says_when_nothing_is_staged() {
  _rk_setup
  _rk_proc 100 1 omp /w CEL_ROLE=solo CEL_INBOX_ME=celestial-orch "OMP_GATEWAY_TOKEN=$OLD"
  local out; out="$(CEL_ROLE=solo CEL_INBOX_ME=celestial-orch _rk)" || { echo "$out"; _rk_teardown; return 1; }
  assert_contains "$out" "rotation   none"
  assert_contains "$out" "accepts 1 key(s): current (sha256 $(_gwr_fp_of "$OLD" | cut -c1-12))"
  assert_contains "$out" "1 launch(es) hold the current key"
  _rk_no_key_printed || { _rk_teardown; return 1; }
  _rk_teardown
}

test_rotate_finish_refuses_while_old_key_holders_remain_then_drops_the_old_key() {
  _rk_setup
  _rk --stage >/dev/null || { _rk_teardown; return 1; }
  NEW="$(cat "$CEL_GATEWAY_STATE/api-key")"
  _rk_proc 100 1 omp /w CEL_ROLE=solo CEL_INBOX_ME=celestial-orch CEL_INBOX_WS=plane "OMP_GATEWAY_TOKEN=$OLD"
  local out
  out="$(_rk --finish)" && { echo "finish ran over a holder: $out"; _rk_teardown; return 1; }
  assert_contains "$out" "1 launch(es) still hold the old key"
  assert_contains "$out" "celestial-orch"
  # nothing changed: both keys accepted, the previous key kept
  [ -s "$CEL_GATEWAY_STATE/api-key.previous" ] || { echo "previous dropped"; _rk_teardown; return 1; }
  assert_eq "$(_rk_code "$OLD")" 200
  assert_eq "$(_rk_code "$NEW")" 200
  # the holder restarted (gone from /proc): finish drops the old key
  rm -rf "${CEL_PROC_DIR:?}/100"
  out="$(_rk --finish)" || { echo "$out"; _rk_teardown; return 1; }
  assert_contains "$out" "rotation finished"
  [ ! -e "$CEL_GATEWAY_STATE/api-key.previous" ] || { echo "api-key.previous kept"; _rk_teardown; return 1; }
  assert_eq "$(_rk_config_fps | tr '\n' ' ')" "$(_gwr_fp_of "$NEW") "
  assert_eq "$(_rk_code "$OLD")" 401
  assert_eq "$(_rk_code "$NEW")" 200
  out="$(_rk --status)"
  assert_contains "$out" "rotation   none"
  _rk_no_key_printed || { _rk_teardown; return 1; }
  _rk_teardown
}

test_rotate_finish_force_cuts_off_remaining_holders() {
  _rk_setup
  _rk --stage >/dev/null || { _rk_teardown; return 1; }
  NEW="$(cat "$CEL_GATEWAY_STATE/api-key")"
  _rk_proc 100 1 omp /w CEL_ROLE=solo CEL_INBOX_ME=celestial-orch "OMP_GATEWAY_TOKEN=$OLD"
  local out; out="$(_rk --finish --force)" || { echo "$out"; _rk_teardown; return 1; }
  assert_contains "$out" "cut off"
  assert_eq "$(_rk_code "$OLD")" 401
  assert_eq "$(_rk_code "$NEW")" 200
  _rk_no_key_printed || { _rk_teardown; return 1; }
  _rk_teardown
}

# THE SANDBOX PROXY FOLLOWS THE ROTATION: --finish rewrites its key file
# (0600, whole) with the new key and restarts it only if it is running. The
# user manager is a stub systemctl over a fixture unit dir: `is-active` answers
# from $T/proxy-state and every call is logged.
_rk_proxy_fixture() { # <active|inactive>
  export CEL_SYSTEMD_DIR="$T/units"
  mkdir -p "$CEL_SYSTEMD_DIR" "$T/bin"
  printf '%s\n' "$1" >"$T/proxy-state"
  cat >"$T/bin/systemctl" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$T/systemctl.log"
case "\$*" in
  *is-active*) cat "$T/proxy-state"; [ "\$(cat "$T/proxy-state")" = active ] ;;
esac
EOS
  chmod +x "$T/bin/systemctl"
  PATH="$T/bin:$PATH"
  source "$CEL_ROOT/lib/rt.sh"
  rt_sandbox_proxy_env_write "$OLD" || return 1
}

test_rotate_finish_refreshes_the_proxy_key_file_and_restarts_an_active_proxy() {
  _rk_setup
  _rk_proxy_fixture active || { _rk_teardown; return 1; }
  _rk --stage >/dev/null || { _rk_teardown; return 1; }
  NEW="$(cat "$CEL_GATEWAY_STATE/api-key")"
  local f out
  f="$XDG_DATA_HOME/cel/sandbox/keys/proxy.env"
  grep -qxF "CEL_GATEWAY_KEY=$OLD" "$f" || { echo "the stage changed the proxy's key early"; _rk_teardown; return 1; }
  out="$(_rk --finish)" || { echo "$out"; _rk_teardown; return 1; }
  grep -qxF "CEL_GATEWAY_KEY=$NEW" "$f" || { echo "proxy.env does not hold the new key"; _rk_teardown; return 1; }
  assert_eq "$(grep -c '^CEL_GATEWAY_KEY=' "$f")" 1 || { _rk_teardown; return 1; }
  assert_eq "$(stat -c %a "$f")" 600 || { _rk_teardown; return 1; }
  [ -z "$(find "${f%/*}" -name '*.tmp.*')" ] || { echo "a temporary key file was left"; _rk_teardown; return 1; }
  grep -qx -- '--user restart cel-sandbox-proxy.service' "$T/systemctl.log" \
    || { echo "an active proxy was not restarted:"; cat "$T/systemctl.log"; _rk_teardown; return 1; }
  _rk_no_key_printed || { _rk_teardown; return 1; }
  _rk_teardown
}

test_rotate_finish_refreshes_the_proxy_key_file_and_leaves_a_stopped_proxy_stopped() {
  _rk_setup
  _rk_proxy_fixture inactive || { _rk_teardown; return 1; }
  _rk --stage >/dev/null || { _rk_teardown; return 1; }
  NEW="$(cat "$CEL_GATEWAY_STATE/api-key")"
  local out
  out="$(_rk --finish)" || { echo "$out"; _rk_teardown; return 1; }
  grep -qxF "CEL_GATEWAY_KEY=$NEW" "$XDG_DATA_HOME/cel/sandbox/keys/proxy.env" \
    || { echo "proxy.env does not hold the new key"; _rk_teardown; return 1; }
  ! grep -qE 'restart|start' "$T/systemctl.log" \
    || { echo "a stopped proxy was started:"; cat "$T/systemctl.log"; _rk_teardown; return 1; }
  _rk_teardown
}

test_rotate_abort_restores_the_old_key_as_the_only_key() {
  _rk_setup
  _rk --stage >/dev/null || { _rk_teardown; return 1; }
  NEW="$(cat "$CEL_GATEWAY_STATE/api-key")"
  # a launch since the stage holds the new key: abort would 401 it
  _rk_proc 500 1 omp /w/widget CEL_ROLE=solo CEL_INBOX_ME=widget-orch "OMP_GATEWAY_TOKEN=$NEW"
  local out
  out="$(_rk --abort)" && { echo "abort ran over a new-key holder: $out"; _rk_teardown; return 1; }
  assert_contains "$out" "widget-orch"
  assert_eq "$(_gwr_fp_of "$(cat "$CEL_GATEWAY_STATE/api-key")")" "$(_gwr_fp_of "$NEW")"
  rm -rf "${CEL_PROC_DIR:?}/500"
  out="$(_rk --abort)" || { echo "$out"; _rk_teardown; return 1; }
  assert_contains "$out" "rotation aborted"
  assert_eq "$(_gwr_fp_of "$(cat "$CEL_GATEWAY_STATE/api-key")")" "$(_gwr_fp_of "$OLD")"
  assert_eq "$(stat -c %a "$CEL_GATEWAY_STATE/api-key")" 600
  [ ! -e "$CEL_GATEWAY_STATE/api-key.previous" ] && [ ! -e "$CEL_GATEWAY_STATE/api-key.next" ] \
    || { echo "a rotation file was left behind"; _rk_teardown; return 1; }
  assert_eq "$(_rk_config_fps | tr '\n' ' ')" "$(_gwr_fp_of "$OLD") "
  assert_eq "$(_rk_code "$OLD")" 200
  assert_eq "$(_rk_code "$NEW")" 401
  _rk_no_key_printed || { _rk_teardown; return 1; }
  _rk_teardown
}

test_rotate_abort_clears_an_interrupted_stage() {
  _rk_setup
  _gateway_mint_secret "$CEL_GATEWAY_STATE/api-key.next"
  NEW="$(cat "$CEL_GATEWAY_STATE/api-key.next")"
  _gateway_config_write
  assert_eq "$(_rk_code "$NEW")" 200
  local out
  out="$(_rk --stage)" && { echo "staged over an interrupted stage"; _rk_teardown; return 1; }
  assert_contains "$out" "--abort clears it"
  out="$(_rk --abort)" || { echo "$out"; _rk_teardown; return 1; }
  [ ! -e "$CEL_GATEWAY_STATE/api-key.next" ] || { echo "api-key.next kept"; _rk_teardown; return 1; }
  assert_eq "$(_rk_code "$OLD")" 200
  assert_eq "$(_rk_code "$NEW")" 401
  _rk_no_key_printed || { _rk_teardown; return 1; }
  _rk_teardown
}

test_rotate_refuses_every_agent_mark_and_an_agent_launch_above_it() {
  _rk_setup
  local v out
  for v in CEL_ROLE CEL_INBOX_ME CEL_SESSION_ID CEL_TEAM_MEMBER OMP_GATEWAY_TOKEN CLAUDECODE OMPCODE; do
    out="$(export "$v=x"; _rk --stage)" && { echo "$v: stage ran for an agent"; _rk_teardown; return 1; }
    assert_contains "$out" "the owner's action" || { _rk_teardown; return 1; }
    out="$(export "$v=x"; _rk --finish --force)" && { echo "$v: finish ran for an agent"; _rk_teardown; return 1; }
    out="$(export "$v=x"; _rk --abort --force)" && { echo "$v: abort ran for an agent"; _rk_teardown; return 1; }
  done
  # the marks shed (env -u), but the launch above still carries them
  _rk_proc "$PPID" 1 omp /w CEL_ROLE=solo CEL_INBOX_ME=celestial-orch
  out="$(_rk --stage)" && { echo "stage ran under an agent launch"; _rk_teardown; return 1; }
  assert_contains "$out" "runs under an agent launch (pid $PPID carries CEL_ROLE)"
  rm -rf "${CEL_PROC_DIR:?}/$PPID"
  # nothing changed by any refusal
  [ ! -e "$CEL_GATEWAY_STATE/api-key.next" ] && [ ! -e "$CEL_GATEWAY_STATE/api-key.previous" ] \
    || { echo "a refused verb left a rotation file"; _rk_teardown; return 1; }
  assert_eq "$(_gwr_fp_of "$(cat "$CEL_GATEWAY_STATE/api-key")")" "$(_gwr_fp_of "$OLD")"
  assert_eq "$(_rk_config_fps | tr '\n' ' ')" "$(_gwr_fp_of "$OLD") "
  _rk_no_key_printed || { _rk_teardown; return 1; }
  _rk_teardown
}

test_rotate_stage_refuses_a_gateway_that_is_down() {
  _rk_setup
  kill "$STUB_PID" 2>/dev/null; wait "$STUB_PID" 2>/dev/null || true
  local out
  out="$(_rk --stage)" && { echo "staged with no gateway answering"; _rk_teardown; return 1; }
  assert_contains "$out" "not answering"
  [ ! -e "$CEL_GATEWAY_STATE/api-key.next" ] || { echo "minted against a dead gateway"; _rk_teardown; return 1; }
  _rk_no_key_printed || { _rk_teardown; return 1; }
  _rk_teardown
}

# --- a kill at every step stays recoverable -------------------------------
#
# CEL_GATEWAY_ROTATE_CRASH_AFTER=<step> (lib/gateway-rotate.sh _gwr_step)
# SIGKILLs the verb right after that file operation; it is honoured only under
# this suite. Each body returns 1 at its first failed check; the wrapper tears
# the fixture down either way.
_rk_case() { # <body> [args...]
  local rc=0
  _rk_setup
  "$@" || rc=1
  _rk_teardown
  return "$rc"
}

# The verb, killed after <step>: it must die by SIGKILL, not finish or refuse.
_rk_crash() { # <step> <args...>
  local step="$1" out rc=0; shift
  out="$(CEL_GATEWAY_ROTATE_CRASH_AFTER="$step" _rk "$@")" || rc=$?
  [ "$rc" = 137 ] || { echo "--${1#--} was not killed after $step (rc $rc): $out"; return 1; }
}

_rk_key_is() { # <file> <key> - by sha256
  assert_eq "$(_gwr_fp_of "$(cat "$CEL_GATEWAY_STATE/$1")")" "$(_gwr_fp_of "$2")"
}

# The old key the only key again, no rotation file left, a fresh --stage works.
_rk_back_to_old_alone() {
  _rk_key_is api-key "$OLD" || return 1
  [ ! -e "$CEL_GATEWAY_STATE/api-key.previous" ] && [ ! -e "$CEL_GATEWAY_STATE/api-key.next" ] \
    || { echo "a rotation file was left behind"; return 1; }
  assert_eq "$(_rk_config_fps | tr '\n' ' ')" "$(_gwr_fp_of "$OLD") " || return 1
  assert_eq "$(_rk_code "$OLD")" 200 || return 1
  [ -z "${NEW:-}" ] || assert_eq "$(_rk_code "$NEW")" 401 || return 1
  local out; out="$(_rk --status)"
  assert_contains "$out" "rotation   none" || return 1
  case "$out" in *MISMATCH*) echo "a mismatch after recovery: $out"; return 1 ;; esac
  out="$(_rk --stage)" || { echo "a fresh stage failed: $out"; return 1; }
}

_rk_stage_killed_body() { # <step>
  local out
  _rk_crash "$1" --stage || return 1
  NEW="$(cat "$CEL_GATEWAY_STATE/api-key.next")"
  # launches still get the old key, and the gateway still takes it
  _rk_key_is api-key "$OLD" || return 1
  assert_eq "$(_rk_code "$OLD")" 200 || return 1
  out="$(_rk --status)" || { echo "$out"; return 1; }
  assert_contains "$out" "rotation   INTERRUPTED" || return 1
  assert_contains "$out" "cel gateway rotate-key --abort clears it" || return 1
  # minted: the config lists only the current key (an --abort of an
  # interrupted stage killed after its rewrite looks the same); after it, the
  # config also accepts api-key.next, which only a --stage leaves
  if [ "$1" = minted ]; then
    assert_contains "$out" "INTERRUPTED - a rotation step was cut short: config.yaml accepts the current key; api-key.next is left over and not accepted" || return 1
  else
    assert_contains "$out" "INTERRUPTED - a --stage was cut short: config.yaml accepts the current key and api-key.next" || return 1
  fi
  # --finish has nothing to finish: it says so and changes nothing
  out="$(_rk --finish)" && { echo "finish ran over an interrupted stage: $out"; return 1; }
  assert_contains "$out" "nothing to finish" || return 1
  assert_contains "$out" "--abort clears it" || return 1
  _rk_key_is api-key "$OLD" || return 1
  assert_eq "$(_rk_code "$OLD")" 200 || return 1
  out="$(_rk --stage)" && { echo "staged over an interrupted stage: $out"; return 1; }
  out="$(_rk --abort)" || { echo "$out"; return 1; }
  assert_contains "$out" "interrupted stage is cleared" || return 1
  _rk_back_to_old_alone || return 1
  _rk_no_key_printed
}
test_rotate_stage_killed_after_minting_reads_interrupted_and_abort_recovers() {
  _rk_case _rk_stage_killed_body minted
}
test_rotate_stage_killed_after_listing_both_keys_reads_interrupted_and_abort_recovers() {
  _rk_case _rk_stage_killed_body config-listed
}
test_rotate_stage_killed_after_keeping_previous_reads_interrupted_and_abort_recovers() {
  _rk_case _rk_stage_killed_body previous-written
}

# --finish killed after <step>: the old key never comes back on its own, the
# new key keeps working, and --finish again completes the rotation.
_rk_finish_killed_body() { # <step> [leftover]
  local out
  _rk --stage >/dev/null || return 1
  NEW="$(cat "$CEL_GATEWAY_STATE/api-key")"
  if [ "${2:-}" = leftover ]; then
    _gateway_mint_secret "$CEL_GATEWAY_STATE/api-key.next"
    chmod 600 "$CEL_GATEWAY_STATE/api-key.next"
    _gateway_config_write
    out="$(_rk --status)" || { echo "$out"; return 1; }
    assert_contains "$out" "rotation   staged" || return 1
    assert_contains "$out" "leftover   api-key.next" || return 1
  fi
  _rk_crash "$1" --finish || return 1
  _rk_key_is api-key "$NEW" || return 1
  assert_eq "$(_rk_code "$NEW")" 200 || return 1
  assert_eq "$(_rk_code "$OLD")" 401 || return 1
  out="$(_rk --status)" || { echo "$out"; return 1; }
  if [ -e "$CEL_GATEWAY_STATE/api-key.previous" ]; then
    # the config dropped the old key, the files still name it: a cut-short
    # --finish, and status names both ways out
    assert_contains "$out" "rotation   staged" || return 1
    assert_contains "$out" "MISMATCH" || return 1
    assert_contains "$out" "cel gateway rotate-key --finish again" || return 1
    assert_contains "$out" "cel gateway refresh" || return 1
    out="$(_rk --finish)" || { echo "finish again failed: $out"; return 1; }
    assert_contains "$out" "rotation finished" || return 1
  fi
  [ ! -e "$CEL_GATEWAY_STATE/api-key.previous" ] && [ ! -e "$CEL_GATEWAY_STATE/api-key.next" ] \
    || { echo "a rotation file was left behind"; return 1; }
  assert_eq "$(_rk_config_fps | tr '\n' ' ')" "$(_gwr_fp_of "$NEW") " || return 1
  assert_eq "$(_rk_code "$OLD")" 401 || return 1
  assert_eq "$(_rk_code "$NEW")" 200 || return 1
  out="$(_rk --status)"
  assert_contains "$out" "rotation   none" || return 1
  case "$out" in *MISMATCH*) echo "a mismatch after finishing: $out"; return 1 ;; esac
  _rk_no_key_printed
}
test_rotate_finish_killed_after_rewriting_the_config_finishes_when_run_again() {
  _rk_case _rk_finish_killed_body config-rewritten
}
test_rotate_finish_killed_after_removing_previous_is_finished() {
  _rk_case _rk_finish_killed_body previous-removed
}
test_rotate_finish_removes_a_leftover_next_and_survives_a_kill_after_it() {
  _rk_case _rk_finish_killed_body config-rewritten leftover || return 1
  _rk_case _rk_finish_killed_body next-removed leftover
}

# --abort killed after <step>: --abort again restores the old key alone.
_rk_abort_killed_body() { # <step>
  local out
  _rk --stage >/dev/null || return 1
  NEW="$(cat "$CEL_GATEWAY_STATE/api-key")"
  _rk_crash "$1" --abort || return 1
  assert_eq "$(_rk_code "$OLD")" 200 || return 1
  out="$(_rk --status)" || { echo "$out"; return 1; }
  if [ -e "$CEL_GATEWAY_STATE/api-key.previous" ] || [ -e "$CEL_GATEWAY_STATE/api-key.next" ]; then
    assert_contains "$out" "INTERRUPTED" || return 1
    out="$(_rk --abort)" || { echo "abort again failed: $out"; return 1; }
  fi
  _rk_back_to_old_alone || return 1
  _rk_no_key_printed
}
test_rotate_abort_killed_after_restoring_api_key_aborts_when_run_again() {
  _rk_case _rk_abort_killed_body api-key-restored
}
test_rotate_abort_killed_after_rewriting_the_config_aborts_when_run_again() {
  _rk_case _rk_abort_killed_body config-rewritten
}
test_rotate_abort_killed_after_removing_next_aborts_when_run_again() {
  _rk_case _rk_abort_killed_body next-removed
}

# An --abort killed after <step>: --status reads what config.yaml accepts,
# not which files exist - the keys it accepts (the new key in no key file
# once api-key holds the old one again), the files left over, the verb cut
# short, and the fix. With "leftover", a stray api-key.next is staged too:
# the --abort removes it only after it rewrote the config.
_rk_abort_killed_status_body() { # <step> [leftover]
  local out left=""
  _rk --stage >/dev/null || return 1
  NEW="$(cat "$CEL_GATEWAY_STATE/api-key")"
  if [ "${2:-}" = leftover ]; then
    _gateway_mint_secret "$CEL_GATEWAY_STATE/api-key.next"
    chmod 600 "$CEL_GATEWAY_STATE/api-key.next"
    _gateway_config_write
    left="$(cat "$CEL_GATEWAY_STATE/api-key.next")"
  fi
  _rk_crash "$1" --abort || return 1
  out="$(_rk --status)" || { echo "$out"; return 1; }
  assert_contains "$out" "rotation   INTERRUPTED - an --abort was cut short: " || return 1
  assert_contains "$out" "api-key.previous is left over, holding the key api-key holds" || return 1
  case "$out" in *"--stage was cut short"*|*"still accepted"*) echo "status blames a --stage: $out"; return 1 ;; esac
  case "$1:${2:-}" in
    api-key-restored:)
      [ ! -e "$CEL_GATEWAY_STATE/api-key.next" ] || { echo "an api-key.next appeared"; return 1; }
      assert_eq "$(_rk_code "$NEW")" 200 || return 1
      assert_contains "$out" "config.yaml accepts the current key and a key that is in no key file;" || return 1
      case "$out" in *"api-key.next"*) echo "status names an api-key.next that is not there: $out"; return 1 ;; esac ;;
    api-key-restored:leftover)
      assert_eq "$(_rk_code "$NEW")" 200 || return 1
      assert_eq "$(_rk_code "$left")" 200 || return 1
      assert_contains "$out" "config.yaml accepts the current key, api-key.next and a key that is in no key file;" || return 1 ;;
    config-rewritten:leftover)
      assert_eq "$(_rk_code "$NEW")" 401 || return 1
      assert_eq "$(_rk_code "$left")" 401 || return 1
      assert_contains "$out" "config.yaml accepts the current key; api-key.next is left over and not accepted;" || return 1
      assert_contains "$out" "Fix: cel gateway rotate-key --abort again clears it"$'\n' || return 1 ;;
    *) echo "no expectation for $1 ${2:-}"; return 1 ;;
  esac
  if [ "$1" = api-key-restored ]; then
    assert_contains "$out" "Fix: cel gateway rotate-key --abort again clears it and stops accepting the key in no key file (cel gateway refresh also stops accepting it)" || return 1
    assert_contains "$out" "UNKNOWN (in no key file) (sha256 $(_gwr_fp_of "$NEW" | cut -c1-12))" || return 1
  fi
  out="$(_rk --abort)" || { echo "abort again failed: $out"; return 1; }
  _rk_back_to_old_alone || return 1
  [ -z "$left" ] || assert_eq "$(_rk_code "$left")" 401 || return 1
  [ -z "$left" ] || case "$(cat "$T/outs")" in *"$left"*) echo "the leftover key value reached the output"; return 1 ;; esac
  _rk_no_key_printed
}
test_rotate_abort_killed_after_restoring_api_key_status_names_the_key_in_no_file() {
  _rk_case _rk_abort_killed_status_body api-key-restored
}
test_rotate_abort_with_a_leftover_next_killed_after_restoring_api_key_status_names_every_accepted_key() {
  _rk_case _rk_abort_killed_status_body api-key-restored leftover
}
test_rotate_abort_with_a_leftover_next_killed_after_rewriting_the_config_status_says_next_is_not_accepted() {
  _rk_case _rk_abort_killed_status_body config-rewritten leftover
}

# THE CRASH SEAM IS INERT OUTSIDE THE SUITE: a process the runner did not
# start (detached, then reparented away from it), with
# CEL_GATEWAY_ROTATE_CRASH_AFTER set, runs --stage to the end - not killed.
_rk_crash_seam_outside_body() {
  local o="$T/outside" out i=0
  cel_under_suite || { echo "this test is not under the suite"; return 1; }
  # shellcheck disable=SC2016  # expanded by the detached shell
  setsid -f bash -c '
    while p="$(cut -d" " -f4 /proc/$$/stat)"; [ "$(cat "/proc/$p/comm" 2>/dev/null)" = setsid ]; do sleep 0.05; done
    . "$CEL_ROOT/lib/common.sh"
    if cel_under_suite; then echo under; else echo outside; fi
    CEL_GATEWAY_ROTATE_CRASH_AFTER=minted bash -c "
      . \"\$CEL_ROOT/lib/common.sh\"; . \"\$CEL_ROOT/lib/gateway-rotate.sh\"
      _gateway_claude_cli_version() { return 1; }
      cmd_gateway rotate-key --stage" 2>&1
    echo "rc $?"
    echo finished
  ' > "$o" 2>&1 < /dev/null
  until grep -q '^finished' "$o" 2>/dev/null || [ "$i" -ge 400 ]; do sleep 0.05; i=$((i + 1)); done
  out="$(cat "$o")"
  printf '%s\n' "$out" >>"$T/outs"
  assert_contains "$out" outside || { echo "$out"; return 1; }
  case "$out" in *under*) echo "the detached shell was under the suite: $out"; return 1 ;; esac
  assert_contains "$out" "rc 0" || { echo "--stage did not complete outside the suite: $out"; return 1; }
  NEW="$(cat "$CEL_GATEWAY_STATE/api-key")"
  _rk_key_is api-key.previous "$OLD" || return 1
  [ ! -e "$CEL_GATEWAY_STATE/api-key.next" ] || { echo "the stage stopped at api-key.next"; return 1; }
  assert_eq "$(_rk_code "$NEW")" 200 || return 1
  out="$(_rk --status)" || { echo "$out"; return 1; }
  assert_contains "$out" "rotation   staged" || return 1
  _rk_no_key_printed
}
test_rotate_crash_seam_is_inert_outside_the_suite() {
  _rk_case _rk_crash_seam_outside_body
}

# Any config the key files do not match is named, with the fix: here the
# state a --finish killed between deleting api-key.previous and rewriting the
# config used to leave - the old key still accepted, no rotation on record.
_rk_mismatch_body() {
  local out
  _rk --stage >/dev/null || return 1
  NEW="$(cat "$CEL_GATEWAY_STATE/api-key")"
  rm -f "$CEL_GATEWAY_STATE/api-key.previous"
  out="$(_rk --status)" || { echo "$out"; return 1; }
  assert_contains "$out" "rotation   none" || return 1
  assert_contains "$out" "UNKNOWN (in no key file)" || return 1
  assert_contains "$out" "MISMATCH" || return 1
  assert_contains "$out" "cel gateway refresh rewrites config.yaml from the key files" || return 1
  _gateway_config_write
  out="$(_rk --status)"
  case "$out" in *MISMATCH*) echo "a mismatch after a refresh: $out"; return 1 ;; esac
  assert_eq "$(_rk_code "$OLD")" 401 || return 1
  _rk_no_key_printed
}
test_rotate_status_names_the_fix_for_a_config_the_key_files_do_not_match() {
  _rk_case _rk_mismatch_body
}

# A stage whose first wait fails reports what both keys get NOW: the old
# key's answer is probed again, not the 200 it got before anything changed.
_rk_stage_codes_body() {
  local out real
  export CEL_GATEWAY_ROTATE_WAIT=1
  real="$(declare -f _gwr_http_code)"; eval "_rk_real_${real#_}"
  _gwr_http_code() {
    if [ "$(_gwr_fp_of "$1")" != "$(_gwr_fp_of "$OLD")" ]; then printf 401
    elif [ -e "$CEL_GATEWAY_STATE/api-key.next" ]; then printf 418
    else _rk_real_gwr_http_code "$1"; fi
  }
  out="$(_rk --stage)" && { echo "staged with the new key refused: $out"; return 1; }
  assert_contains "$out" "(old: HTTP 418, new: HTTP 401)" || return 1
  [ ! -e "$CEL_GATEWAY_STATE/api-key.next" ] || { echo "api-key.next left behind"; return 1; }
  _rk_key_is api-key "$OLD" || return 1
  _rk_no_key_printed
}
test_rotate_stage_failure_reports_the_codes_the_keys_get_now() {
  _rk_case _rk_stage_codes_body
}
