# shellcheck shell=bash
# THE SUITE'S FENCE, READ BACK FROM INSIDE A TEST. tests/run.sh runs every test
# process, and the file-level shell that sources it, with: no connection to a host
# but this machine (CEL_SUITE_NET=scope: a systemd scope of the test's own, whose
# cgroup drops those connections in the kernel; or proxy, the fallback, where each
# client that honours the proxy environment is sent to a dead port), a scratch HOME
# with no logins in it, every provider or forge credential removed from the
# environment, and every provider URL seam pointed at loopback. These tests check
# each of those from inside a suite, and prove that the fence refuses a real host.
# Without the fence (main before b102) they fail.
#
# Nothing here reads the contents of any credential file.

_ISO_HOST=93.184.216.34   # a literal public address: DNS cannot be what refuses it

_iso_fence_on() {
  case "${CEL_SUITE_NET:-}" in
    scope|proxy) return 0 ;;
  esac
  echo "no network fence under this runner: CEL_SUITE_NET is '${CEL_SUITE_NET:-}' (tests/run.sh sets it to scope or proxy)"
  return 1
}

# This process is in the scope the runner made for this test: its cgroup is the
# scope's, by the unit name the runner gave it.
_iso_in_own_scope() {
  [ -n "${CEL_SUITE_SCOPE:-}" ] && [[ "$(sed -n 's/^0:://p' /proc/self/cgroup)" == */"$CEL_SUITE_SCOPE" ]]
}

# (a) A test that tries a real host gets nothing back, and the reason is the fence's.
# With the scope, this process is in the scope the runner made for it, and the kernel
# drops the connection. With the proxy fallback, a listener this test owns stands in for
# the proxy: the request must arrive there, from curl and from node. That proves the
# client went to the proxy, rather than reading the reason from an error message.
# NO_PROXY is listed by exact host because node matches exact hosts only (not CIDR): every
# loopback address the tests use (127.0.0.2 is the fake tailnet address boot-settle uses,
# 127.0.0.3 the dash-v2 test's second bind) is named, and curl gets the CIDR form as well.
_iso_proxy_listener() { # <record file> <port file>: accepts two connections, records each request line
  exec python3 - "$1" "$2" <<'PY'
import socket, sys
rec, portf = sys.argv[1], sys.argv[2]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(4)
s.settimeout(20)
with open(portf, "w") as f:
    f.write(str(s.getsockname()[1]))
for _ in range(12):
    try:
        c, _ = s.accept()
    except socket.timeout:
        break
    c.settimeout(5)
    try:
        head = c.recv(4096).split(b"\r\n")[0]
    except socket.timeout:
        head = b""
    with open(rec, "ab") as f:
        f.write(head + b"\n")
    c.close()
PY
}
test_a_test_cannot_reach_a_real_host() {
  _iso_fence_on || return 1
  local out nout rc=0 nrc=0 t0=$SECONDS px="" lp="" rec="" pf="" seen="" i
  local np="localhost,127.0.0.1,127.0.0.2,127.0.0.3,0.0.0.0,::1,127.0.0.0/8"
  if [ "$CEL_SUITE_NET" = proxy ]; then
    rec="$(mktemp "$TMPDIR/iso-proxy.XXXXXX")"; pf="$rec.port"
    _iso_proxy_listener "$rec" "$pf" & lp=$!
    for i in $(seq 1 100); do [ -s "$pf" ] && break; sleep 0.1; done
    [ -s "$pf" ] || { kill "$lp" 2>/dev/null || true; echo "the proxy listener did not start"; return 1; }
    px="http://127.0.0.1:$(cat "$pf")"
  fi
  out="$( [ -z "$px" ] || export http_proxy="$px" HTTP_PROXY="$px" no_proxy="$np" NO_PROXY="$np"; curl -sS --max-time 8 "http://$_ISO_HOST/" 2>&1 )" || rc=$?
  nout="$( [ -z "$px" ] || export http_proxy="$px" HTTP_PROXY="$px" NODE_USE_ENV_PROXY=1 no_proxy="$np" NO_PROXY="$np"; node -e "fetch('http://$_ISO_HOST/', { signal: AbortSignal.timeout(8000) }).then(() => process.exit(0), (e) => { console.error(e.cause?.code || e.message); process.exit(3); })" 2>&1 )" || nrc=$?
  if [ -n "$px" ]; then
    kill "$lp" 2>/dev/null || true; wait "$lp" 2>/dev/null || true
    seen="$(grep -cE "^(GET http://$_ISO_HOST/|CONNECT $_ISO_HOST:)" "$rec" 2>/dev/null)" || seen=0
    rm -f "$rec" "$pf"
    [ "$rc" -ne 0 ] && [ "$nrc" -ne 0 ] || { echo "a client reached $_ISO_HOST: curl rc $rc, node rc $nrc"; return 1; }
    [ "${seen:-0}" -ge 2 ] || { echo "the client requests did not reach the proxy (saw ${seen:-0}, want curl's GET and node's CONNECT): curl: $out; node: $nout"; return 1; }
    return 0
  fi
  [ "$rc" -ne 0 ] || { echo "curl reached $_ISO_HOST: $out"; return 1; }
  [ "$nrc" -ne 0 ] || { echo "node fetch reached $_ISO_HOST"; return 1; }
  [ $((SECONDS - t0)) -le 15 ] || { echo "the requests took $((SECONDS - t0))s to give up"; return 1; }
  _iso_in_own_scope || { echo "this test is not in its own scope (cgroup: $(sed -n 's/^0:://p' /proc/self/cgroup))"; return 1; }
}

# (a, raw sockets) A raw TCP connection is dropped as well, with the scope. The
# proxy fallback cannot stop a client that ignores the environment, so the check
# is made only where the kernel filter is: the fallback's escapes are named in
# CONTRIBUTING.md.
test_a2_a_raw_socket_cannot_reach_a_real_host() {
  _iso_fence_on || return 1
  [ "$CEL_SUITE_NET" = scope ] || return 0
  _iso_in_own_scope || { echo "this test is not in its own scope"; return 1; }
  local out rc=0
  out="$(python3 -c "import socket; socket.create_connection(('$_ISO_HOST', 80), timeout=8)" 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "a raw TCP connection reached $_ISO_HOST"; return 1; }
}

# (f) The fence's positive control, from inside a test: a loopback connection is open. The
# scope filters hosts that are not this machine, not the box's own loopback (the dash and
# the suites' own servers depend on it). Passes in both modes.
test_f_loopback_is_open_inside_the_fence() {
  _iso_fence_on || return 1
  local out rc=0
  out="$(python3 -c "import socket
s = socket.socket(); s.bind(('127.0.0.1', 0)); s.listen(1)
socket.create_connection(s.getsockname(), timeout=5).close()
print('loopback ok')" 2>&1)" || rc=$?
  [ "$rc" -eq 0 ] && [ "$out" = "loopback ok" ] || { echo "a loopback connection failed inside the fence: $out"; return 1; }
}

# (b) HOME is the run's scratch directory, and holds none of the owner's logins.
test_b_home_is_a_scratch_directory_with_no_logins() {
  _iso_fence_on || return 1
  case "$HOME" in "$TMPDIR"/*) ;; *) echo "HOME is $HOME, not a scratch directory under $TMPDIR"; return 1 ;; esac
  [ "$HOME" != "${CEL_TEST_TOOLS_HOME:-}" ] || { echo "HOME is the real home"; return 1; }
  local p
  for p in .claude .claude.json .codex .pi .ssh .config/gh .local/share/opencode .config/opencode .omp/agent .gitconfig .npmrc .netrc .docker; do
    [ ! -e "$HOME/$p" ] || { echo "$HOME/$p exists in the scratch HOME"; return 1; }
  done
}

# (c) No provider or forge credential is in the environment, by name, and no
# name shaped like one.
test_c_no_provider_key_reaches_a_test() {
  _iso_fence_on || return 1
  local v leaked=""
  for v in OPENROUTER_API_KEY ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN OPENAI_API_KEY GEMINI_API_KEY \
           GOOGLE_API_KEY DAYTONA_API_KEY DEEPSEEK_API_KEY LINEAR_API_KEY CLOUDFLARE_API_TOKEN \
           GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN FORGEJO_TOKEN OMP_GATEWAY_TOKEN CEL_GATEWAY_KEY \
           SSH_AUTH_SOCK AWS_SECRET_ACCESS_KEY; do
    [ -z "${!v+x}" ] || leaked+=" $v"
  done
  while IFS= read -r v; do
    case "$v" in *_API_KEY|*_API_TOKEN|*_AUTH_TOKEN|*_TOKEN|*_SECRET|*_PASSWORD|*_GATEWAY_KEY) leaked+=" $v" ;; esac
  done < <(compgen -e)
  [ -z "$leaked" ] || { echo "credential names reached a test:$leaked"; return 1; }
}

# (d) Every provider URL seam is set, and points at loopback.
test_d_every_provider_seam_points_at_loopback() {
  _iso_fence_on || return 1
  local s v bad=""
  for s in CEL_SUB_ANTHROPIC_URL CEL_SUB_CODEX_URL CEL_SUB_OPENCODE_URL CEL_CPA_GATEWAY_URL \
           CEL_EFFECTS_REGISTRY CEL_WATCHDOG_REPO_URL DAYTONA_API_URL ANTHROPIC_BASE_URL OPENAI_BASE_URL; do
    v="${!s:-}"
    [[ "$v" =~ ^https?://(127\.0\.0\.1|localhost|\[::1\])(:[0-9]+)?(/|$) ]] || bad+=" $s=${v:-unset}"
  done
  [ -z "$bad" ] || { echo "seams not on loopback:$bad"; return 1; }
}

# (e) The runner reports a test that reaches a real host as a failure, and an
# opted-in test runs without the scope. A miniature suite, run by the same runner,
# shows both. The opt-in line is written with printf, so no line of this file starts
# with the marker the runner reads.
test_e_the_runner_fails_a_real_host_and_honours_the_opt_in() {
  _iso_fence_on || return 1
  local T out rc=0
  T="$(mktemp -d "$TMPDIR/iso-mini.XXXXXX")"
  mkdir -p "$T/tests/lib"
  cp "$CEL_ROOT/tests/run.sh" "$T/tests/run.sh"
  cp "$CEL_ROOT/tests/lib/assert.sh" "$T/tests/lib/assert.sh"
  cat > "$T/tests/probe.test.sh" <<PROBE
test_reaches_a_real_host() {
  curl -sS --max-time 8 "http://$_ISO_HOST/" >/dev/null
}
$(printf '# network: %s %s\n' test_opted_in_is_not_fenced 'the mechanism under test')
test_opted_in_is_not_fenced() {
  if [ "\$CEL_SUITE_NET" = scope ]; then
    [ -z "\${CEL_SUITE_SCOPE:-}" ] && [[ "\$(sed -n 's/^0:://p' /proc/self/cgroup)" != *cel-suite-* ]]
  else
    [ -z "\${http_proxy:-}" ]
  fi
}
PROBE
  out="$(/bin/bash "$T/tests/run.sh" --no-lock 2>&1)" || rc=$?
  rm -rf "$T"
  [ "$rc" -ne 0 ] || { printf '%s\n' "$out"; echo "the mini suite passed with a probe that reaches a real host"; return 1; }
  case "$out" in *"FAIL"*"test_reaches_a_real_host"*) ;; *) printf '%s\n' "$out"; echo "the probe's failure was not reported by name"; return 1 ;; esac
  case "$out" in *"ok"*"test_opted_in_is_not_fenced"*) ;; *) printf '%s\n' "$out"; echo "the opted-in test was fenced"; return 1 ;; esac
}
