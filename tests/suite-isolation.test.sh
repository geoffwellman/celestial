# shellcheck shell=bash
# THE SUITE'S FENCE, READ BACK FROM INSIDE A TEST. tests/run.sh runs every test process,
# and the file-level shell that sources it, with: the proxy variables pointing every client
# that honours them at a dead port (node's fetch too, through NODE_USE_ENV_PROXY), a scratch
# HOME with no logins in it, every provider or forge credential removed from the environment,
# and every provider URL seam pointed at loopback. A test that names hosts (`# network:`,
# CONTRIBUTING.md) has exactly those hosts in NO_PROXY and nothing else. These tests prove
# that the clients that honour the variables go to the proxy the test owns (curl, node,
# python, bun, and a cel command), and that the fence refuses a real host and admits a named
# one. What the kernel fence adds (raw sockets, loopback, the real home) is proved by
# tests/suite-kernel-fence.test.sh.
#
# Nothing here reads the contents of any credential file.

_ISO_HOST=93.184.216.34   # a literal address: a request goes to a proxy this test owns, so it is never contacted

_iso_fence_on() {
  [ "${http_proxy:-}" = "http://127.0.0.1:9" ] && return 0
  echo "no proxy fence under this runner: http_proxy is '${http_proxy:-}' (tests/run.sh sets the dead proxy)"
  return 1
}

_iso_proxy_listener() { # <record file> <port file>: accepts requests, records each request line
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

# A listener this test owns, standing in for the proxy: _ISO_PX is its URL, _ISO_LP its pid,
# _ISO_REC the file of request lines it received. Stop it with _iso_stop_proxy, then count.
_iso_start_proxy() {
  local pf i
  _ISO_REC="$(mktemp "$TMPDIR/iso-proxy.XXXXXX")"; pf="$_ISO_REC.port"
  _iso_proxy_listener "$_ISO_REC" "$pf" & _ISO_LP=$!
  for i in $(seq 1 100); do [ -s "$pf" ] && break; sleep 0.1; done
  [ -s "$pf" ] || { kill "$_ISO_LP" 2>/dev/null || true; echo "the proxy listener did not start"; return 1; }
  _ISO_PX="http://127.0.0.1:$(cat "$pf")"
  rm -f "$pf"
}
_iso_stop_proxy() {
  kill "$_ISO_LP" 2>/dev/null || true; wait "$_ISO_LP" 2>/dev/null || true
}
# How many request lines the proxy received that contain this text (a fixed string).
_iso_received() { grep -cF -- "$1" "$_ISO_REC" 2>/dev/null || true; }

# (a) A test that tries a real host gets nothing back, and the reason is the fence's: the
# proxy this test owns receives the request, from curl and from node. That proves the client
# went to the proxy rather than reading the reason from an error message. NO_PROXY is listed
# by exact host because node matches exact hosts only: every loopback address the tests use
# is named, and curl gets the CIDR form as well.
test_a_a_test_cannot_reach_a_real_host() {
  _iso_fence_on || return 1
  local np="localhost,127.0.0.1,127.0.0.2,127.0.0.3,0.0.0.0,::1,127.0.0.0/8" out="" nout="" rc=0 nrc=0 seen
  _iso_start_proxy || return 1
  out="$( export http_proxy="$_ISO_PX" HTTP_PROXY="$_ISO_PX" no_proxy="$np" NO_PROXY="$np"; curl -sS --max-time 8 "http://$_ISO_HOST/" 2>&1 )" || rc=$?
  nout="$( export http_proxy="$_ISO_PX" HTTP_PROXY="$_ISO_PX" NODE_USE_ENV_PROXY=1 no_proxy="$np" NO_PROXY="$np"; node -e "fetch('http://$_ISO_HOST/', { signal: AbortSignal.timeout(8000) }).then(() => process.exit(0), (e) => { console.error(e.cause?.code || e.message); process.exit(3); })" 2>&1 )" || nrc=$?
  _iso_stop_proxy
  seen=$(( $(_iso_received "GET http://$_ISO_HOST/") + $(_iso_received "CONNECT $_ISO_HOST:") ))
  [ "$rc" -ne 0 ] && [ "$nrc" -ne 0 ] || { echo "a client reached $_ISO_HOST: curl rc $rc, node rc $nrc"; return 1; }
  [ "$seen" -ge 2 ] || { echo "the client requests did not reach the proxy (saw $seen, want curl's GET and node's CONNECT): curl: $out; node: $nout"; return 1; }
}

# (a, python) urllib honours the proxy variables: its request reaches the proxy this test owns.
test_a3_python_urllib_reaches_the_proxy() {
  _iso_fence_on || return 1
  local out="" rc=0 seen
  _iso_start_proxy || return 1
  out="$( export http_proxy="$_ISO_PX" HTTP_PROXY="$_ISO_PX"; python3 -c "import urllib.request; urllib.request.urlopen('http://$_ISO_HOST/', timeout=8)" 2>&1 )" || rc=$?
  _iso_stop_proxy
  seen="$(_iso_received "GET http://$_ISO_HOST/")"
  [ "$rc" -ne 0 ] || { echo "urllib reached $_ISO_HOST"; return 1; }
  [ "$seen" -ge 1 ] || { echo "urllib's request did not reach the proxy (saw $seen): $out"; return 1; }
}

# (a, bun) Bun's fetch honours the proxy variables too, where bun is installed on the box.
test_a4_bun_fetch_reaches_the_proxy() {
  _iso_fence_on || return 1
  command -v bun >/dev/null 2>&1 || { echo "note: stepped aside: bun is not installed here"; return 0; }
  local out="" rc=0 seen
  _iso_start_proxy || return 1
  out="$( export http_proxy="$_ISO_PX" HTTP_PROXY="$_ISO_PX"; bun -e "fetch('http://$_ISO_HOST/').then(() => process.exit(0), (e) => { console.error(e.code || e.message); process.exit(3); })" 2>&1 )" || rc=$?
  _iso_stop_proxy
  seen="$(_iso_received "GET http://$_ISO_HOST/")"
  [ "$rc" -ne 0 ] || { echo "bun's fetch reached $_ISO_HOST"; return 1; }
  [ "$seen" -ge 1 ] || { echo "bun's fetch did not reach the proxy (saw $seen): $out"; return 1; }
}

# (a, cel) A cel command that makes an outbound request, on its default address: `cel quota`
# reads the Claude login in this test's HOME and asks api.anthropic.com for its usage. The
# runner's seam is unset for that one process, so the request goes to the provider's own URL,
# and it must reach the proxy this test owns.
test_a5_a_cel_command_reaches_the_proxy() {
  _iso_fence_on || return 1
  mkdir -p "$HOME/.claude"
  printf '%s\n' '{"claudeAiOauth":{"accessToken":"fake-test-token"}}' > "$HOME/.claude/.credentials.json"
  local out="" seen
  _iso_start_proxy || return 1
  out="$( unset CEL_SUB_ANTHROPIC_URL; export http_proxy="$_ISO_PX" https_proxy="$_ISO_PX" HTTP_PROXY="$_ISO_PX" HTTPS_PROXY="$_ISO_PX"; /bin/bash "$CEL_ROOT/bin/cel" quota claude --refresh 2>&1 )" || true
  _iso_stop_proxy
  seen="$(_iso_received "CONNECT api.anthropic.com:443")"
  [ "$seen" -ge 1 ] || { echo "cel quota did not reach the proxy with its request for api.anthropic.com (saw $seen): $out"; return 1; }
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

# What the caller has every node and python load first (omp's helper shells set both) reaches no test: it lies in the
# caller's home, which the fence hides, so every node a test started died of it.
test_b_a_callers_node_and_python_preloads_reach_no_test() {
  local clear left
  clear="$(sed -n '/^_suite_clear_caller_env() {/,/^}/p' "$CEL_ROOT/tests/run.sh")"
  [ -n "$clear" ] || { echo "the runner has no _suite_clear_caller_env"; return 1; }
  left="$(NODE_OPTIONS='--require /gone/preload.cjs' NODE_PATH=/gone PYTHONPATH=/gone PYTHONSTARTUP=/gone/x.py PYTHONHOME=/gone CEL_TEST_JOBS=3 \
    /bin/bash -c "$clear"$'\n''_suite_clear_caller_env; env | grep -E "^(NODE_OPTIONS|NODE_PATH|PYTHONPATH|PYTHONSTARTUP|PYTHONHOME|CEL_TEST_JOBS)="')"
  assert_eq "$left" CEL_TEST_JOBS=3
}

# (c) No provider or forge credential is in the environment, by name, and no
# name shaped like one.
test_c_no_provider_key_reaches_a_test() {
  _iso_fence_on || return 1
  local v leaked=""
  for v in OPENROUTER_API_KEY ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN OPENAI_API_KEY GEMINI_API_KEY \
           GOOGLE_API_KEY DAYTONA_API_KEY DAYTONA_V2_API_KEY DEEPSEEK_API_KEY LINEAR_API_KEY CLOUDFLARE_API_TOKEN \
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
           CEL_EFFECTS_REGISTRY CEL_WATCHDOG_REPO_URL DAYTONA_API_URL DAYTONA_V2_API_URL ANTHROPIC_BASE_URL OPENAI_BASE_URL; do
    v="${!s:-}"
    [[ "$v" =~ ^https?://(127\.0\.0\.1|localhost|\[::1\])(:[0-9]+)?(/|$) ]] || bad+=" $s=${v:-unset}"
  done
  [ -z "$bad" ] || { echo "seams not on loopback:$bad"; return 1; }
}

# (e) The runner reports a test that reaches a real host as a failure, and an opted-in
# test is admitted to the host its marker names. A miniature suite, run by the same runner,
# shows both. The opt-in line is written with printf, so no line of this file starts with
# the marker the runner reads.
test_e_the_runner_fails_a_real_host_and_honours_the_opt_in() {
  _iso_fence_on || return 1
  local T out rc=0
  T="$(mktemp -d "$TMPDIR/iso-mini.XXXXXX")"
  mkdir -p "$T/tests/lib"
  cp "$CEL_ROOT/tests/run.sh" "$T/tests/run.sh"
  cp "$CEL_ROOT/tests/lib/assert.sh" "$T/tests/lib/assert.sh"
  cp "$CEL_ROOT/tests/lib/suite-only.sh" "$T/tests/lib/suite-only.sh"
  mkdir -p "$T/lib" && cp "$CEL_ROOT/lib/common.sh" "$CEL_ROOT/lib/renames.sh" "$CEL_ROOT/lib/rustenv.sh" "$T/lib/"
  cat > "$T/tests/probe.test.sh" <<PROBE
test_reaches_a_real_host() {
  curl -sS --max-time 8 "http://$_ISO_HOST/" >/dev/null
}
$(printf '# network: %s %s %s\n' test_opted_in_is_admitted_to_its_named_host 127.0.0.2 'the mechanism under test')
test_opted_in_is_admitted_to_its_named_host() {
  [ "\${CEL_SUITE_OPTIN_HOSTS:-}" = 127.0.0.2 ] && [[ ",\${NO_PROXY:-}," == *",127.0.0.2,"* ]]
}
PROBE
  out="$(/bin/bash "$T/tests/run.sh" --no-lock 2>&1)" || rc=$?
  rm -rf "$T"
  [ "$rc" -ne 0 ] || { printf '%s\n' "$out"; echo "the mini suite passed with a probe that reaches a real host"; return 1; }
  case "$out" in *"FAIL"*"test_reaches_a_real_host"*) ;; *) printf '%s\n' "$out"; echo "the probe's failure was not reported by name"; return 1 ;; esac
  case "$out" in *"ok"*"test_opted_in_is_admitted_to_its_named_host"*) ;; *) printf '%s\n' "$out"; echo "the opted-in test was not admitted to its named host"; return 1 ;; esac
}

# (f) The fence's positive control, from inside a test: a loopback connection is open. The
# proxy fence sends clients to a dead port; it does not close the box's own loopback.
test_f_loopback_is_open_inside_the_fence() {
  _iso_fence_on || return 1
  local out rc=0
  out="$(python3 -c "import socket
s = socket.socket(); s.bind(('127.0.0.1', 0)); s.listen(1)
socket.create_connection(s.getsockname(), timeout=5).close()
print('loopback ok')" 2>&1)" || rc=$?
  [ "$rc" -eq 0 ] && [ "$out" = "loopback ok" ] || { echo "a loopback connection failed inside the fence: $out"; return 1; }
}

# (g) An opted-in test reaches the host its marker names, and no other. The marker names
# 127.0.0.2, a listener this test starts. 104.16.3.34 is named nowhere, and it answers from a
# box with egress, so a client that reaches it is seen to. The runner's own proxy variables
# apply: the named host is in NO_PROXY, so it is reached directly, and the unnamed address goes
# to the dead proxy, so it is not reached. Then, with a proxy this test owns, the unnamed request
# arrives there and the named host's request does not. Red on a runner that gives an opted-in
# test no proxy at all.
# network: test_g_an_opted_in_test_reaches_its_named_host_and_no_other 127.0.0.2 the named host's listener; the unnamed address must stay out of reach
test_g_an_opted_in_test_reaches_its_named_host_and_no_other() {
  _iso_fence_on || return 1
  local named=127.0.0.2 unnamed=104.16.3.34 nf nl=0 nport="" out="" nrc=0 uout="" urc=0 \
    nout="" nurc=0 i unnamed_seen named_seen
  nf="$(mktemp "$TMPDIR/iso-named.XXXXXX")"
  _iso_named_listener "$nf" & nl=$!
  for i in $(seq 1 100); do [ -s "$nf" ] && break; sleep 0.1; done
  nport="$(cat "$nf" 2>/dev/null)"; rm -f "$nf"
  [ -n "$nport" ] || { kill "$nl" 2>/dev/null || true; echo "the named listener did not start"; return 1; }
  out="$(curl -sS --max-time 8 "http://$named:$nport/" 2>&1)" || nrc=$?
  uout="$(curl -sS --max-time 8 "http://$unnamed/" 2>&1)" || urc=$?
  nout="$(node -e "fetch('http://$unnamed/', { signal: AbortSignal.timeout(8000) }).then(() => process.exit(0), (e) => { console.error(e.cause?.code || e.message); process.exit(3); })" 2>&1)" || nurc=$?
  _iso_start_proxy || { kill "$nl" 2>/dev/null || true; return 1; }
  ( export http_proxy="$_ISO_PX" HTTP_PROXY="$_ISO_PX"; curl -sS --max-time 8 "http://$unnamed/" >/dev/null 2>&1 ) || true
  ( export http_proxy="$_ISO_PX" HTTP_PROXY="$_ISO_PX"; curl -sS --max-time 8 "http://$named:$nport/" >/dev/null 2>&1 ) || true
  _iso_stop_proxy
  kill "$nl" 2>/dev/null || true; wait "$nl" 2>/dev/null || true
  unnamed_seen="$(_iso_received "GET http://$unnamed/")"
  named_seen="$(_iso_received "GET http://$named:$nport/")"
  [ "$nrc" -eq 0 ] && [ "$out" = ok ] || { echo "the named host $named was not reached: $out"; return 1; }
  [ "$urc" -ne 0 ] || { echo "curl reached $unnamed, which the test does not name: $uout"; return 1; }
  [ "$nurc" -ne 0 ] || { echo "node fetch reached $unnamed, which the test does not name: $nout"; return 1; }
  [ "$unnamed_seen" -ge 1 ] || { echo "the request for $unnamed did not reach the proxy the test owns (saw $unnamed_seen)"; return 1; }
  [ "$named_seen" -eq 0 ] || { echo "the request for the named host went to the proxy, not direct (saw $named_seen)"; return 1; }
  [ "${CEL_SUITE_OPTIN_HOSTS:-}" = "$named" ] || { echo "the runner did not hand the test its named hosts (CEL_SUITE_OPTIN_HOSTS='${CEL_SUITE_OPTIN_HOSTS:-}')"; return 1; }
}

# (h) A marker that names no host is refused before any test runs, and the refusal names the
# file and the test. The probe would leave a file behind if it ran.
test_h_a_marker_that_names_no_host_is_refused_before_any_test_runs() {
  _iso_fence_on || return 1
  local T out rc=0 ran=no
  T="$(mktemp -d "$TMPDIR/iso-nohost.XXXXXX")"
  mkdir -p "$T/tests/lib"
  cp "$CEL_ROOT/tests/run.sh" "$T/tests/run.sh"
  cp "$CEL_ROOT/tests/lib/assert.sh" "$T/tests/lib/assert.sh"
  mkdir -p "$T/lib" && cp "$CEL_ROOT/lib/rustenv.sh" "$T/lib/"
  cat > "$T/tests/nohost.test.sh" <<PROBE
test_runs_anyway() {
  touch "$T/ran"
}
$(printf '# network: %s %s\n' test_runs_anyway 'a reason, and no host')
PROBE
  out="$(/bin/bash "$T/tests/run.sh" --no-lock 2>&1)" || rc=$?
  [ -e "$T/ran" ] && ran=yes
  rm -rf "$T"
  [ "$rc" -ne 0 ] || { printf '%s\n' "$out"; echo "the run passed with a marker that names no host"; return 1; }
  [ "$ran" = no ] || { echo "a test ran under a marker that names no host"; return 1; }
  case "$out" in *"nohost.test.sh"*"test_runs_anyway"*) ;; *) printf '%s\n' "$out"; echo "the refusal does not name the file and the test"; return 1 ;; esac
}

# (i) A named host that does not resolve fails its test, and the failure names the host.
# The probe would leave a file behind if it ran.
test_i_a_named_host_that_does_not_resolve_fails_its_test() {
  _iso_fence_on || return 1
  local T out rc=0 ran=no
  T="$(mktemp -d "$TMPDIR/iso-unresolved.XXXXXX")"
  mkdir -p "$T/tests/lib"
  cp "$CEL_ROOT/tests/run.sh" "$T/tests/run.sh"
  cp "$CEL_ROOT/tests/lib/assert.sh" "$T/tests/lib/assert.sh"
  cp "$CEL_ROOT/tests/lib/suite-only.sh" "$T/tests/lib/suite-only.sh"
  mkdir -p "$T/lib" && cp "$CEL_ROOT/lib/common.sh" "$CEL_ROOT/lib/renames.sh" "$CEL_ROOT/lib/rustenv.sh" "$T/lib/"
  cat > "$T/tests/unresolved.test.sh" <<PROBE
test_names_a_host_that_is_not_there() {
  touch "$T/ran"
}
$(printf '# network: %s %s %s\n' test_names_a_host_that_is_not_there no-such-host.invalid 'a host that does not exist')
PROBE
  out="$(/bin/bash "$T/tests/run.sh" --no-lock 2>&1)" || rc=$?
  [ -e "$T/ran" ] && ran=yes
  rm -rf "$T"
  [ "$rc" -ne 0 ] || { printf '%s\n' "$out"; echo "the run passed with a named host that does not resolve"; return 1; }
  [ "$ran" = no ] || { echo "the test ran although its named host does not resolve"; return 1; }
  case "$out" in *"FAIL"*"test_names_a_host_that_is_not_there"*"no-such-host.invalid"*"does not resolve"*) ;; *) printf '%s\n' "$out"; echo "the failure does not name the test and the host"; return 1 ;; esac
}

# The listener that the named host answers, for test g. Serves 200 "ok" until killed.
_iso_named_listener() { # <port file>: writes its port, then serves 127.0.0.2
  exec python3 - "$1" <<'PY'
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"ok")
    def log_message(self, *a):
        pass
srv = http.server.HTTPServer(("127.0.0.2", 0), H)
with open(sys.argv[1], "w") as f:
    f.write(str(srv.server_address[1]))
srv.serve_forever()
PY
}

# NO FIXTURE REPO RUNS BACKGROUND MAINTENANCE. Since git 2.4x every commit, fetch and merge ends with
# `git maintenance run --auto --detach`, which detaches a repack (`repack -d -l --cruft --write-midx`) even for
# a repository of a few objects; on CI's git 2.56 it deleted the packs of a fixture repo under the
# `git clone <path>` another step was making of it ("failed to copy file to .../objects/pack/pack-<id>.pack: No
# such file or directory", tests/sandbox.test.sh, b175). tests/run.sh's _suite_home gives each test a global git
# config with maintenance.auto=false and gc.auto=0, so no fixture repo whose git inherits the test's environment
# needs to say so itself (git run under `env -i` or another HOME reads another global config).
# This proves it from outside the sandbox test: a commit and a fetch in a plain `git init` repo are traced, and
# nothing of maintenance, repack or gc may run.
test_j_a_fixture_repo_runs_no_background_maintenance_after_a_commit_and_a_fetch() {
  local d trace
  d="$(mktemp -d)"; trace="$d/git.trace"
  git init -q -b main "$d/origin" && git -C "$d/origin" commit -q --allow-empty -m one || { rm -rf "$d"; return 1; }
  git init -q -b main "$d/repo" || { rm -rf "$d"; return 1; }
  GIT_TRACE="$trace" git -C "$d/repo" commit -q --allow-empty -m two || { rm -rf "$d"; return 1; }
  GIT_TRACE="$trace" git -C "$d/repo" fetch -q "$d/origin" main:refs/heads/fetched || { rm -rf "$d"; return 1; }
  # the commit and the fetch really ran (so an empty trace is not a trace that was never written)
  grep -q 'built-in: git commit' "$trace" && grep -q 'built-in: git fetch' "$trace" || { echo "the trace shows no commit or fetch"; rm -rf "$d"; return 1; }
  if grep -Eq 'maintenance run|repack|gc --auto' "$trace"; then
    echo "git started background maintenance in a fixture repo (it deletes packs under a clone):"
    grep -E 'maintenance run|repack|gc --auto' "$trace" | head -3
    rm -rf "$d"; return 1
  fi
  assert_eq "$(git config --global --type=bool --get maintenance.auto)" false || { rm -rf "$d"; return 1; }
  assert_eq "$(git config --global --get gc.auto)" 0 || { rm -rf "$d"; return 1; }
  rm -rf "$d"
}
