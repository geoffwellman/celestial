# THE KERNEL FENCE AND THE SUITE'S TOKEN, READ BACK FROM INSIDE A TEST.
#
# a1  A suite proves it runs under tests/run.sh by a token the runner hands it
#     (CEL_SUITE_GRANT), not by who its ancestors are.
# a2  The box's own loopback services cannot be reached from a test: the runner's canary, and each real port that
#     answers on this machine (CEL_SUITE_BOX_LIVE: the gateway, the dashboard, the pages, a2a). A server the test
#     starts for itself on loopback can be reached.
# a2b A connection to an address outside loopback is refused by the kernel, for a raw socket and for a client that
#     ignores the proxy variables. The address (1.1.1.1:443) must answer from outside the fence first.
# a2e A test that names a host beyond loopback reaches that host through the runner's proxy and nothing else: the box's
#     loopback services, a raw socket to the named host, and another host through the proxy are all refused.
# a2g The proxy serves only the names it was given, and refuses a name that resolves beyond the global internet.
# a1g An opted-in test reaches its own proxy socket from its own namespace: its folder is kept by that namespace alone.
# a2f A test not opted in sees no proxy socket or folder of this run, and its plan covers the folder whole.
# a2h A keepnet test's loopback name is kept in NO_PROXY and reached directly; its outside host goes through the proxy.
# a2k The box's tailnet address (tailscale's) and its answering ports, probed by the runner, are refused inside.
# a3  The owner's real home and its login folders cannot be read by any path.
# a16 The real repo's git folder is read-only inside a test, except this checkout's own record.
#
# Nothing here reads the contents of any credential file.

_kf_on() {
  grep -q -- '--fence-ns' "$CEL_ROOT/tests/run.sh" && [ -n "${CEL_SUITE_GRANT:-}" ] && return 0
  echo "this runner has no kernel fence or suite token (tests/run.sh)"
  return 1
}

# A fixture checkout whose own tests/run.sh is a script that runs its arguments as
# children and waits: a genuine `bash <checkout>/tests/run.sh` ancestor, which is all
# an ancestry check ever asked for.
_kf_forged_checkout() { # <dir>
  mkdir -p "$1/tests" "$1/lib" "$1/tools"
  cp "$CEL_ROOT/lib/common.sh" "$CEL_ROOT/lib/renames.sh" "$1/lib/"
  cp "$CEL_ROOT/tools/under-suite.mjs" "$1/tools/"
  printf '#!/usr/bin/env bash\n"$@"\n' > "$1/tests/run.sh"
}

# (a1) The real thing: this test holds the token, so it is under the suite.
test_a1_a_test_holding_the_runners_token_is_under_the_suite() {
  _kf_on || return 1
  source "$CEL_ROOT/lib/common.sh"
  cel_under_suite || { echo "the runner's own test is not under the suite"; return 1; }
  [ "$(node --input-type=module -e "import { underSuite } from '$CEL_ROOT/tools/under-suite.mjs'; console.log(underSuite())")" = true ] \
    || { echo "node's underSuite refused the runner's own test"; return 1; }
}

# (a1) A forged ancestry: a bash running the checkout's tests/run.sh sits above the
# probe, as it did for every test before the token. Without the token it is outside.
test_a1b_a_forged_ancestry_without_the_token_is_refused() {
  _kf_on || return 1
  local T out
  T="$(mktemp -d "$TMPDIR/kf-forge.XXXXXX")"
  _kf_forged_checkout "$T"
  cat > "$T/probe.sh" <<'PROBE'
source "$1/lib/common.sh"
if cel_under_suite; then echo "bash: under"; else echo "bash: outside"; fi
echo "node: $(node --input-type=module -e "import { underSuite } from '$1/tools/under-suite.mjs'; console.log(underSuite() ? 'under' : 'outside')")"
PROBE
  # the token stripped, as for a process the suite did not start
  out="$(env -u CEL_SUITE_GRANT /bin/bash "$T/tests/run.sh" /bin/bash "$T/probe.sh" "$T" 2>&1)" || true
  assert_contains "$out" "bash: outside" || { printf '%s\n' "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "node: outside" || { printf '%s\n' "$out"; rm -rf "$T"; return 1; }
  # the real token inherited by a forged runner of another checkout: the run's .runner
  # names the real tests/run.sh, not this fixture's
  out="$(/bin/bash "$T/tests/run.sh" /bin/bash "$T/probe.sh" "$T" 2>&1)" || true
  assert_contains "$out" "bash: outside" || { printf '%s\n' "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "node: outside" || { printf '%s\n' "$out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# (a1) A token that is not the run's, or a run directory that holds none, is refused.
test_a1c_a_wrong_or_unbacked_token_is_refused() {
  _kf_on || return 1
  source "$CEL_ROOT/lib/common.sh"
  local out T
  out="$(CEL_SUITE_GRANT="$(printf 'f%.0s' $(seq 1 48))" bash -c 'source "$CEL_ROOT/lib/common.sh"; cel_under_suite && echo under || echo outside')"
  assert_eq "$out" outside || return 1
  T="$(mktemp -d "$TMPDIR/kf-nofile.XXXXXX")"
  out="$(CEL_SUITE_FENCE="$T" bash -c 'source "$CEL_ROOT/lib/common.sh"; cel_under_suite && echo under || echo outside')"
  rm -rf "$T"
  assert_eq "$out" outside || return 1
  out="$(CEL_SUITE_GRANT=short bash -c 'source "$CEL_ROOT/lib/common.sh"; cel_under_suite && echo under || echo outside')"
  assert_eq "$out" outside
}

# (a2) The box's loopback services do not answer; the test's own server does.
_kf_try() { # <host> <port> -> prints reached | refused:<errno>
  python3 -c "
import socket, sys
try:
    socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=3).close()
    print('reached')
except OSError as e:
    print('refused:%s' % e.errno)
" "$1" "$2"
}
test_a2_the_box_loopback_services_are_out_of_reach_and_the_tests_own_server_is_not() {
  _kf_on || return 1
  [ -n "${CEL_SUITE_CANARY_PORT:-}" ] || { echo "the runner started no listener on the box's loopback"; return 1; }
  local own p pr live=0
  # the box's loopback listener, started by the runner outside every test's namespace
  case "$(_kf_try 127.0.0.1 "$CEL_SUITE_CANARY_PORT")" in refused:*) ;; *) echo "the box's loopback listener answered a test"; return 1 ;; esac
  # the box's own services that answer on this machine (named by the runner: none on a machine that has none)
  for p in ${CEL_SUITE_BOX_LIVE:-}; do
    live=$((live + 1))
    case "$(_kf_try 127.0.0.1 "$p")" in refused:*) ;; *) echo "the box's port $p answered a test"; return 1 ;; esac
  done
  for pr in ${CEL_SUITE_TAILNET_LIVE:-}; do
    live=$((live + 1))
    case "$(_kf_try "${pr%:*}" "${pr##*:}")" in refused:*) ;; *) echo "the box's tailnet port $pr answered a test"; return 1 ;; esac
  done
  if [ "$live" -gt 0 ]; then echo "note: refused inside the fence: the canary and the box's ports $CEL_SUITE_BOX_LIVE"
  else echo "note: refused inside the fence: the canary (no box port answers on this machine, so none to refuse)"; fi
  # a server this test starts for itself
  own="$(python3 -c "
import socket, threading
s = socket.socket(); s.bind(('127.0.0.1', 0)); s.listen(4)
threading.Thread(target=lambda: [s.accept()[0].close() for _ in range(2)], daemon=True).start()
port = s.getsockname()[1]
try:
    socket.create_connection(('127.0.0.1', port), timeout=3).close(); print('reached')
except OSError as e:
    print('refused:%s' % e.errno)
")"
  assert_eq "$own" reached
}

# (a2b) A raw socket, and a client that ignores the proxy variables, are refused by the kernel: there is no route, so it is
# immediate, not a timeout. The address answers from outside the fence first: the runner probes 1.1.1.1:443 before any test
# (CEL_SUITE_PUBLIC_LIVE). An address that does not answer outside fails the test, saying so, rather than passing.
test_a2b_a_connection_outside_loopback_is_refused_by_the_kernel() {
  _kf_on || return 1
  [ "${CEL_SUITE_PUBLIC_LIVE+set}" = set ] || { echo "the runner did not probe 1.1.1.1:443 from outside the fence (CEL_SUITE_PUBLIC_LIVE is unset)"; return 1; }
  [ -n "$CEL_SUITE_PUBLIC_LIVE" ] || { echo "1.1.1.1:443 is unreachable outside the fence too (the runner's probe): nothing shows it refused"; return 1; }
  local out t0 t1
  t0="$(date +%s%N)"
  out="$(_kf_try 1.1.1.1 443)" || true
  t1="$(date +%s%N)"
  # the kernel refuses at once; which errno depends on the tool that made the namespace
  case "$out" in refused:101|refused:113|refused:111) ;; *) echo "a raw socket to 1.1.1.1:443: $out (wanted an immediate refusal)"; return 1 ;; esac
  [ $(( (t1 - t0) / 1000000 )) -lt 1500 ] || { echo "the refusal took $(( (t1 - t0) / 1000000 )) ms: a timeout, not the kernel"; return 1; }
  t0="$(date +%s%N)"
  if out="$(env -u http_proxy -u https_proxy -u all_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u NODE_USE_ENV_PROXY NO_PROXY='*' \
    curl -sS --noproxy '*' --max-time 5 -o /dev/null https://1.1.1.1/ 2>&1)"; then
    echo "a client that ignores the proxy variables reached 1.1.1.1"; return 1
  fi
  t1="$(date +%s%N)"
  [ $(( (t1 - t0) / 1000000 )) -lt 1500 ] || { echo "curl failed after $(( (t1 - t0) / 1000000 )) ms (a timeout, not the kernel): $out"; return 1; }
  echo "note: 1.1.1.1:443 answers from outside the fence (the runner's probe) and is refused inside: a raw socket and a client that ignores the proxy"
}

# (a3) The real home and its login folders hold nothing a test can read.
test_a3_the_real_home_and_its_logins_cannot_be_read_by_path() {
  _kf_on || return 1
  local real="${CEL_TEST_TOOLS_HOME:-}" n f found="" a under
  local -a allowed=()
  [ -n "$real" ] && [ "$real" != "$HOME" ] || { echo "no real home to look at ($real)"; return 1; }
  IFS=: read -r -a allowed <<< "${CEL_SUITE_FENCE_ALLOWED:-}"
  for n in .ssh .gnupg .aws .claude .codex .pi .config .netrc .npmrc .git-credentials .gitconfig .local/share/cel .local/state/cel .cache/cel; do
    [ -e "$real/$n" ] || continue
    while IFS= read -r f; do
      # what the suite is allowed to see inside a login folder (mise's config, say) is not a leak
      under=""
      for a in "${allowed[@]}"; do case "$f" in "$a"|"$a"/*) under="$a" ;; esac; done
      [ -n "$under" ] || found="$found $f"
    done < <(if [ -d "$real/$n" ]; then find "$real/$n" -type f -size +0 2>/dev/null | head -20; elif [ -s "$real/$n" ]; then echo "$real/$n"; fi)
  done
  [ -z "$found" ] || { echo "readable under the real home, outside every allowed path:$found"; return 1; }
  # (The same logins were also read through /proc/1/root here. That check could never fail for a user who is not root,
  # and inside a fence /proc/1 is the fence's own init in this mount namespace, so the check above is the one that does
  # the work: without the fence it reads the real logins.)
  # what the suite needs is still there
  [ -f "$CEL_ROOT/tests/run.sh" ] || { echo "the checkout vanished"; return 1; }
}

# (a3) The same, against a home this test makes. No fence can be made inside a fence (where
# AppArmor lets only bubblewrap itself make a user namespace, nothing it runs can), so this
# asks the fence for its PLAN - the covers it would make - and checks the plan: the whole home
# is covered once, the allowed paths are bound back, and no secret has a cover of its own
# that could be left out. What the covers do is shown by a3 above, from inside the real fence.
test_a3b_the_fence_plans_to_hide_a_planted_home_except_what_is_allowed() {
  _kf_on || return 1
  local T out
  T="$(mktemp -d "$TMPDIR/kf-home.XXXXXX")"
  mkdir -p "$T/home/.ssh" "$T/home/.cargo/bin" "$T/home/ws/repo" "$T/home/ws/other" "$T/home/.config/claude"
  printf 'widget-secret\n' > "$T/home/.ssh/id"; printf 'gadget\n' > "$T/home/.gitconfig"
  printf 'tool\n' > "$T/home/.cargo/bin/c"; printf 'repo\n' > "$T/home/ws/repo/f"
  out="$(/bin/bash "$CEL_ROOT/tests/run.sh" --fence-ns plan "$T/home/.cargo:$T/home/ws/repo" "$T/home" -- 2>&1)" || true
  rm -rf "$T.keep"; mkdir -p "$T.keep"; printf '%s\n' "$out" > "$T.keep/plan"
  assert_contains "$out" "--tmpfs" || { printf '%s\n' "$out"; rm -rf "$T" "$T.keep"; return 1; }
  assert_contains "$out" "$T/home" || { printf '%s\n' "$out"; rm -rf "$T" "$T.keep"; return 1; }
  # the home is covered whole, then the two allowed paths come back
  [ "$(grep -c -- '^--tmpfs$' "$T.keep/plan")" = 1 ] || { echo "more than the one cover:"; cat "$T.keep/plan"; rm -rf "$T" "$T.keep"; return 1; }
  # (binds under this test's home only: in a checkout that is a worktree, the plan also binds its own git record back, a14)
  [ "$(awk -v t="$T/" 'p == "--bind" && index($0, t) == 1 { n++ } { p = $0 } END { print n + 0 }' "$T.keep/plan")" = 2 ] || { echo "not two binds:"; cat "$T.keep/plan"; rm -rf "$T" "$T.keep"; return 1; }
  grep -qx "$T/home/.cargo" "$T.keep/plan" && grep -qx "$T/home/ws/repo" "$T.keep/plan" || { echo "an allowed path is not kept:"; cat "$T.keep/plan"; rm -rf "$T" "$T.keep"; return 1; }
  # no secret is named: nothing a later edit could forget to hide
  ! grep -q "\.ssh\|\.gitconfig\|claude" "$T.keep/plan" || { echo "the plan names a secret:"; cat "$T.keep/plan"; rm -rf "$T" "$T.keep"; return 1; }
  rm -rf "$T" "$T.keep"
}

# The fence fails closed: a command it cannot fence is not run.
test_a4_a_bad_fence_request_runs_nothing() {
  _kf_on || return 1
  local out rc=0
  out="$(/bin/bash "$CEL_ROOT/tests/run.sh" --fence-ns sideways "" "" -- /bin/echo ran 2>&1)" || rc=$?
  [ "$rc" -eq 98 ] || { echo "rc=$rc: $out"; return 1; }
  case "$out" in *ran*) echo "the command ran"; return 1 ;; esac
}

# The tool that makes the namespaces: bubblewrap when it is installed (a box whose AppArmor
# restricts a bare `unshare` allows it), asked for the same covers. A stand-in bwrap first
# on PATH records what it is given and runs the command as it is.
test_a5_bubblewrap_is_asked_for_the_network_and_the_home_covers() {
  _kf_on || return 1
  local T out
  T="$(mktemp -d "$TMPDIR/kf-bwrap.XXXXXX")"
  mkdir -p "$T/bin" "$T/home/.ssh" "$T/home/ws/repo" "$T/home/ws/other"
  printf 'k\n' > "$T/home/.gitconfig"
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" > "%s/args"\nwhile [ "$1" != -- ]; do shift; done; shift; exec "$@"\n' "$T" > "$T/bin/bwrap"
  chmod +x "$T/bin/bwrap"
  out="$(PATH="$T/bin:$PATH" _CEL_FENCE_TOOL=bwrap /bin/bash "$CEL_ROOT/tests/run.sh" --fence-ns net "$T/home/ws/repo" "$T/home" -- /bin/echo ran 2>&1)" || true
  assert_contains "$out" ran || { printf '%s\n' "$out"; rm -rf "$T"; return 1; }
  out="$(cat "$T/args")"
  assert_contains "$out" "--unshare-net" && assert_contains "$out" "--unshare-pid" || { rm -rf "$T"; return 1; }
  # the whole home is covered once and the allowed path is bound back: not one argument per entry
  assert_contains "$out" "--tmpfs $T/home" && assert_contains "$out" "--bind $T/home/ws/repo $T/home/ws/repo" \
    || { printf '%s\n' "$out"; rm -rf "$T"; return 1; }
  case "$out" in *"--tmpfs $T/home/.ssh"*|*"--ro-bind /dev/null $T/home"*) echo "the home was covered entry by entry: $out"; rm -rf "$T"; return 1 ;; esac
  # keepnet has a namespace of its own too: its way out is the runner's proxy (_FENCE_CMD_WRAP), never the box's network
  PATH="$T/bin:$PATH" _CEL_FENCE_TOOL=bwrap /bin/bash "$CEL_ROOT/tests/run.sh" --fence-ns keepnet "" "" -- /bin/true
  assert_contains "$(cat "$T/args")" "--unshare-net" || { echo "keepnet shares the box's network: $(cat "$T/args")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A real home holds thousands of entries (bwrap takes at most 9000 arguments): the plan for a
# big home is a handful of words, however many entries it holds, and is made at once.
test_a6_a_home_of_thousands_of_entries_has_a_plan_of_a_handful_of_words() {
  _kf_on || return 1
  local T out n
  T="$(mktemp -d "$TMPDIR/kf-big.XXXXXX")"
  mkdir -p "$T/home/ws/repo" "$T/home/.ssh" "$T/home/data"
  python3 -c "
import os, sys
d = sys.argv[1]
for i in range(2500): open(os.path.join(d, 'data', 'f%d' % i), 'w').close()
for i in range(2500): open(os.path.join(d, '.dot%d' % i), 'w').close()
" "$T/home"
  out="$(/bin/bash "$CEL_ROOT/tests/run.sh" --fence-ns plan "$T/home/ws/repo" "$T/home" -- 2>&1)" || true
  rm -rf "$T"
  n="$(printf '%s\n' "$out" | wc -l)"
  [ "$n" -lt 20 ] && [ "$n" -gt 3 ] || { echo "a plan of $n words:"; printf '%s\n' "$out" | head -20; return 1; }
}

# A run a test starts stands in the fence it is in and reuses it: none can be made inside one.
# Only when both halves are real: the marker the fence puts on its processes is the grant this
# process holds, and that grant is the outer run's own. A forged marker fences afresh.
_kf_mini() { # <dir> <probe body> -> $1/out
  mkdir -p "$1/tests/lib" "$1/lib"
  cp "$CEL_ROOT/tests/run.sh" "$1/tests/run.sh"
  cp "$CEL_ROOT/tests/lib/assert.sh" "$CEL_ROOT/tests/lib/suite-only.sh" "$1/tests/lib/"
  cp "$CEL_ROOT/lib/common.sh" "$CEL_ROOT/lib/renames.sh" "$CEL_ROOT/lib/rustenv.sh" "$1/lib/"
  printf '%s\n' "$2" > "$1/tests/probe.test.sh"
}
# The run took the FRESH-fence path: it does not say it reuses a fence, and it goes on to make its own. (Inside a fence
# the preflight's refusal is what it prints - no fence can be made there; outside one, its test runs inside its own.)
_kf_fresh() { # <output> -> 0 when the output is a fresh run's
  case "$1" in *"reuses it"*) return 1 ;; esac
  case "$1" in *"cannot be made on this machine"*|*"1 passed, 0 failed"*) return 0 ;; esac
  return 1
}
test_a8_a_run_inside_a_fence_reuses_it_and_a_forged_marker_does_not() {
  _kf_on || return 1
  local T out
  T="$(mktemp -d "$TMPDIR/kf-nest.XXXXXX")"
  [ -n "${_CEL_IN_FENCE:-}" ] || { echo "this test carries no fence marker"; rm -rf "$T"; return 1; }
  _kf_mini "$T/in" 'test_probe() { [ "${_CEL_IN_FENCE:-}" = "${CEL_SUITE_GRANT:-x}" ] && [ -n "${CEL_SUITE_CANARY_PORT:-}" ]; }'
  out="$(/bin/bash "$T/in/tests/run.sh" --no-lock 2>&1)" || true
  assert_contains "$out" "reuses it" || { printf '%s\n' "$out" | tail -8; rm -rf "$T"; return 1; }
  assert_contains "$out" "1 passed, 0 failed" || { printf '%s\n' "$out" | tail -8; rm -rf "$T"; return 1; }
  # a marker that is not the grant this process holds: the run fences afresh, it is not taken for this fence
  _kf_mini "$T/forged" 'test_probe() { :; }'
  out="$(_CEL_IN_FENCE=forged-marker-not-a-real-grant-0000000000 /bin/bash "$T/forged/tests/run.sh" --no-lock 2>&1)" || true
  _kf_fresh "$out" || { printf '%s\n' "$out" | tail -5; echo "a forged marker was not refused as a fence"; rm -rf "$T"; return 1; }
  # the grant stripped (a process the suite did not start): no marker counts
  out="$(env -u CEL_SUITE_GRANT /bin/bash "$T/forged/tests/run.sh" --no-lock 2>&1)" || true
  _kf_fresh "$out" || { printf '%s\n' "$out" | tail -5; echo "a marker without the grant was not refused as a fence"; rm -rf "$T"; return 1; }
  # the marker IS a grant (the same forged value on both), and only the outer run's token file refuses it
  local g; g="$(printf 'g%.0s' $(seq 1 48))"
  out="$(env CEL_SUITE_GRANT="$g" _CEL_IN_FENCE="$g" /bin/bash "$T/forged/tests/run.sh" --no-lock 2>&1)" || true
  _kf_fresh "$out" || { printf '%s\n' "$out" | tail -5; echo "a forged grant was taken for the outer run's fence"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# What a real box has: a PATH folder of thousands of files, a runtime folder of thousands of
# sockets and a home of thousands of links to folders of their own. bwrap takes at most 9000
# arguments, so none of that may reach it entry by entry (the runner refuses at more than 4000).
# 2000 links are 6000 arguments one by one, past what the fence accepts, and fast to plant.
test_a7_big_folders_of_every_kind_still_take_a_handful_of_bubblewrap_arguments() {
  _kf_on || return 1
  local T out n
  T="$(mktemp -d "$TMPDIR/kf-farm.XXXXXX")"
  mkdir -p "$T/bin" "$T/home/ws/repo" "$T/run" "$T/farm" "$T/pathdir" "$T/rundir"
  python3 -c "
import os, sys
t = sys.argv[1]
for i in range(2000):
    open(os.path.join(t, 'pathdir', 'tool%d' % i), 'w').close()
    open(os.path.join(t, 'rundir', 'sock%d' % i), 'w').close()
    os.mkdir(os.path.join(t, 'farm', 'wt%d' % i))
    os.symlink(os.path.join(t, 'farm', 'wt%d' % i), os.path.join(t, 'home', 'link%d' % i))
" "$T"
  printf '#!/bin/bash\necho "$#" > "%s/n"\nprintf "%%s\\n" "$@" > "%s/args"\nwhile [ "$1" != -- ]; do shift; done; shift; exec "$@"\n' "$T" "$T" > "$T/bin/bwrap"
  chmod +x "$T/bin/bwrap"
  # the PATH folder is allowed (bound as one folder); the runtime folder is swept like an XDG one
  out="$(PATH="$T/bin:$PATH" _CEL_FENCE_TOOL=bwrap /bin/bash "$CEL_ROOT/tests/run.sh" --fence-ns net "$T/pathdir:$T/home/ws/repo" "$T/home:$T/rundir" -- /bin/echo ran 2>&1)" || true
  assert_contains "$out" ran || { printf '%s\n' "$out" | tail -5; rm -rf "$T"; return 1; }
  n="$(cat "$T/n")"
  [ "$n" -lt 4000 ] || { echo "bubblewrap was given $n arguments"; rm -rf "$T"; return 1; }
  [ "$n" -gt 10 ] || { echo "bubblewrap was given too little: $n"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/args")" "$T/rundir" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# (a1) FILES AND VARIABLES ARE NOT A SUITE. A run folder with a token file and a runner file,
# and the two variables that name them, are what a process outside any suite can write. Without a
# live runner holding the lock on the token file they are refused, by bash and by node. What is
# accepted, and said so in lib/common.sh: a same-user process that holds the lock as well.
test_a1d_a_forged_token_and_runner_file_is_refused_without_a_live_holder() {
  _kf_on || return 1
  local T out holder
  T="$(mktemp -d "$TMPDIR/kf-trio.XXXXXX")"
  printf 't%.0s' $(seq 1 48) > "$T/.token"; echo >> "$T/.token"
  printf '%s\n' "$CEL_ROOT/tests/run.sh" > "$T/.runner"
  cat > "$T/probe.sh" <<'PROBE'
source "$CEL_ROOT/lib/common.sh"
if cel_under_suite; then echo "bash: under"; else echo "bash: outside"; fi
echo "node: $(node --input-type=module -e "import { underSuite } from '$CEL_ROOT/tools/under-suite.mjs'; console.log(underSuite() ? 'under' : 'outside')" 2>/dev/null)"
PROBE
  out="$(CEL_SUITE_FENCE="$T" CEL_SUITE_GRANT="$(cat "$T/.token")" bash "$T/probe.sh" 2>&1)" || true
  assert_contains "$out" "bash: outside" && assert_contains "$out" "node: outside" || { printf '%s\n' "$out"; rm -rf "$T"; return 1; }
  # the accepted limit: the same user holding an exclusive lock on those files, as the runner does
  flock -x "$T/.token" sleep 20 & holder=$!
  sleep 0.5
  out="$(CEL_SUITE_FENCE="$T" CEL_SUITE_GRANT="$(cat "$T/.token")" bash "$T/probe.sh" 2>&1)" || true
  kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null || true
  assert_contains "$out" "bash: under" && assert_contains "$out" "node: under" || { printf '%s\n' "$out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# (a1) A forged trio does not make a run reuse a fence it is not in: reuse leaves a run with no
# namespaces, so it needs the outer run's lock, the outer run's own canary port refused, and a
# network namespace other than the one the outer run recorded. Each forgery below holds the
# lock itself, so only the canary and namespace checks stand between it and an unfenced run.
_kf_reuse_try() { # <dir> <tok> [env...]: the output of a forged mini run asked to reuse <dir>/run
  local T="$1" tok="$2"; shift 2
  env CEL_SUITE_FENCE="$T/run" CEL_SUITE_GRANT="$tok" _CEL_IN_FENCE="$tok" "$@" /bin/bash "$T/forged/tests/run.sh" --no-lock 2>&1 || true
}
test_a1e_a_forged_trio_and_marker_do_not_make_a_run_reuse_a_fence() {
  _kf_on || return 1
  local T out holder tok
  tok="$(printf 'f%.0s' $(seq 1 48))"
  T="$(mktemp -d "$TMPDIR/kf-reuse.XXXXXX")"
  mkdir -p "$T/run"
  printf '%s\n' "$tok" > "$T/run/.token"; printf '%s\n' "$CEL_ROOT/tests/run.sh" > "$T/run/.runner"
  _kf_mini "$T/forged" 'test_probe() { :; }'
  # nobody holds the lock
  out="$(_kf_reuse_try "$T" "$tok" CEL_SUITE_CANARY_PORT=9)"
  case "$out" in *"reuses it"*) printf '%s\n' "$out" | tail -5; echo "a forged trio with no lock holder was taken for a fence"; rm -rf "$T"; return 1 ;; esac
  flock -x "$T/run/.token" sleep 60 & holder=$!
  sleep 0.5
  # the lock held, a made-up port in the environment and no canary file: the port is read from the file only
  out="$(_kf_reuse_try "$T" "$tok" CEL_SUITE_CANARY_PORT=9)"
  case "$out" in *"reuses it"*) printf '%s\n' "$out" | tail -5; echo "a made-up canary port in the environment was taken for a fence"; kill "$holder"; rm -rf "$T"; return 1 ;; esac
  # the lock held and a closed port in the canary file, but the recorded namespace is this one
  printf '9' > "$T/run/.canary-port"
  readlink /proc/self/ns/net > "$T/run/.netns"
  out="$(_kf_reuse_try "$T" "$tok")"
  kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null || true
  case "$out" in *"reuses it"*) printf '%s\n' "$out" | tail -5; echo "a run in the recorded namespace was taken for one inside a fence"; rm -rf "$T"; return 1 ;; esac
  # a LIVE canary on the loopback (the port the outer run would refuse) and a namespace that is not this one: the canary
  # clause is what refuses this run, so deleting it turns this test red. The listener is a loopback server the test starts.
  local lh lp i
  flock -x "$T/run/.token" sleep 60 & lh=$!
  sleep 0.5
  python3 -c 'import socket, sys, time
s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen(5)
open(sys.argv[1], "w").write(str(s.getsockname()[1]))
time.sleep(60)' "$T/listen.port" & lp=$!
  i=0; while [ ! -s "$T/listen.port" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
  printf '%s' "$(cat "$T/listen.port")" > "$T/run/.canary-port"
  printf 'net:[4026999999]\n' > "$T/run/.netns"
  out="$(_kf_reuse_try "$T" "$tok")"
  kill "$lh" "$lp" 2>/dev/null; wait "$lh" "$lp" 2>/dev/null || true
  case "$out" in *"reuses it"*) printf '%s\n' "$out" | tail -5; echo "a live canary and a foreign namespace were taken for a fence"; rm -rf "$T"; return 1 ;; esac
  _kf_fresh "$out" || { printf '%s\n' "$out" | tail -5; echo "the run did not take the fresh-fence path"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# (b106 review) The grant is a secret: it is in the environment of what the fence runs and in no
# process's arguments (bwrap and unshare live as long as the test, and arguments are public).
test_a9_the_grant_is_in_no_processs_arguments() {
  _kf_on || return 1
  local out
  out="$(python3 -c "
import os, sys
grant = os.environ['CEL_SUITE_GRANT'].encode()
found = []
for pid in os.listdir('/proc'):
    if not pid.isdigit() or int(pid) == os.getpid():
        continue
    try:
        argv = open('/proc/%s/cmdline' % pid, 'rb').read()
    except OSError:
        continue
    if grant in argv:
        found.append('%s: %s' % (pid, argv.replace(b'\0', b' ')[:120].decode('latin1')))
print('\n'.join(found))
")"
  [ -z "$out" ] || { printf 'the grant is in the arguments of:\n%s\n' "$out" | sed 's/[0-9a-f]\{40,\}/<grant>/g'; return 1; }
}

# (b106 review) The box's real runtime folder (rex, dbus and agent sockets live there by path, which
# a network namespace does not confine) is a swept folder, like the real home: hidden from a test.
test_a10_the_real_runtime_folder_is_covered() {
  _kf_on || return 1
  local T out rt="${CEL_SUITE_REAL_RUNTIME:-}"
  [ -n "$rt" ] && [ "$rt" != "$XDG_RUNTIME_DIR" ] || { echo "no real runtime folder named ($rt) or it is the run's own"; return 1; }
  case ":${CEL_SUITE_FENCE_SWEEP:-}:" in *":$rt:"*) ;; *) echo "the real runtime folder $rt is not swept (${CEL_SUITE_FENCE_SWEEP:-})"; return 1 ;; esac
  # from inside the fence: no socket of it is there to connect to
  [ -z "$(find "$rt" -maxdepth 3 -type s 2>/dev/null | head -1)" ] || { echo "a socket under $rt is visible"; return 1; }
  # and the plan for a runtime folder with sockets in it covers it whole
  T="$(mktemp -d "$TMPDIR/kf-rt.XXXXXX")"
  mkdir -p "$T/rt/rex" "$T/keep"
  python3 -c "
import socket, sys
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1] + '/rex/server.sock')" "$T/rt"
  out="$(/bin/bash "$CEL_ROOT/tests/run.sh" --fence-ns plan "$T/keep" "$T/rt" -- 2>&1)" || true
  rm -rf "$T"
  assert_contains "$out" "--tmpfs" || { printf '%s\n' "$out"; return 1; }
}

# A path on the allowed list more than once (a tool linked from several PATH folders
# names its install once per link) is ONE path and is covered once. An unshare fence stashed each
# kept path and moved it back, and a second copy of a file truncated the owner's file through the
# first copy's mount. The plan is where the covers are decided, for both tools.
test_a11_a_path_allowed_more_than_once_is_covered_once() {
  _kf_on || return 1
  local T out f
  T="$(mktemp -d "$TMPDIR/kf-twice.XXXXXX")"
  mkdir -p "$T/home/.local/share/tool/versions"
  f="$T/home/.local/share/tool/versions/1.0"
  printf 'owner-bytes\n' > "$f"; chmod +x "$f"
  out="$(/bin/bash "$CEL_ROOT/tests/run.sh" --fence-ns plan "$f:$f:$f" "$T/home" -- 2>&1)" || true
  rm -rf "$T"
  assert_eq "$(awk -v t="$T/" 'p == "--bind" && index($0, t) == 1 { n++ } { p = $0 } END { print n + 0 }' <<<"$out")" 1 || { printf '%s\n' "$out"; return 1; }
}

# (a1) CONCURRENT CHECKS OF AN UNHELD FENCE ARE NOT UNDER THE SUITE. A check of a fence's lock is a
# SHARED probe, and two shared probes never collide. Were it an exclusive probe, two at once would
# collide and the loser would read "held". With 300 pairs of checks run at once against a token file
# nobody holds, no pair may read "under the suite".
test_a1f_concurrent_checks_of_an_unheld_fence_are_not_under_the_suite() {
  _kf_on || return 1
  local T tok i held=0 check
  T="$(mktemp -d "$TMPDIR/kf-race.XXXXXX")"
  tok="$(printf 't%.0s' $(seq 1 48))"
  printf '%s\n' "$tok" > "$T/.token"; printf '%s\n' "$CEL_ROOT/tests/run.sh" > "$T/.runner"
  check='source "$CEL_ROOT/lib/common.sh"; cel_under_suite && echo under || echo outside'
  for i in $(seq 1 300); do
    CEL_SUITE_FENCE="$T" CEL_SUITE_GRANT="$tok" bash -c "$check" > "$T/a" 2>&1 &
    CEL_SUITE_FENCE="$T" CEL_SUITE_GRANT="$tok" bash -c "$check" > "$T/b" 2>&1 &
    wait
    grep -qx under "$T/a" "$T/b" && held=$((held + 1))
  done
  rm -rf "$T"
  assert_eq "$held" 0
}

# (a2c) THE DOCKER DAEMON IS OUT OF REACH OF A TEST. Its socket is root's door on this box (the docker
# group is root): a connection to it runs containers with the real home and network. The fence covers
# the socket with /dev/null, so a connect from inside is refused - unless the file opts in with a
# `# docker:` line (the Docker engine's own tests do, since they need the daemon).
test_a2c_the_docker_socket_is_out_of_reach_of_a_test() {
  _kf_on || return 1
  local s out found=0
  for s in /var/run/docker.sock /run/docker.sock; do
    [ -e "$s" ] || continue
    found=1
    out="$(python3 -c "
import socket, sys
s = socket.socket(socket.AF_UNIX)
try:
    s.connect(sys.argv[1]); print('reached')
except OSError as e:
    print('refused:%s' % e.errno)
" "$s")"
    assert_contains "$out" refused || { echo "$s: $out"; return 1; }
  done
  [ "$found" = 1 ] || echo "no docker socket on this machine: nothing to refuse"
}

# (a2d) The same as the fence's plan: the socket the box has is covered by an empty file (one
# --ro-bind of /dev/null onto it), and a file that opts in is planned without that cover.
test_a2d_the_fence_plans_to_cover_the_docker_socket() {
  _kf_on || return 1
  local s="" c out
  for c in /var/run/docker.sock /run/docker.sock; do [ -S "$c" ] && { s="$(realpath -- "$c")"; break; }; done
  [ -n "$s" ] || { echo "no docker socket on this machine: nothing to plan"; return 0; }
  out="$(/bin/bash "$CEL_ROOT/tests/run.sh" --fence-ns plan "" "" -- 2>&1)" || true
  awk -v s="$s" 'p2 == "--ro-bind" && p1 == "/dev/null" && $0 == s { ok = 1 } { p2 = p1; p1 = $0 } END { exit !ok }' <<<"$out" \
    || { echo "the plan does not cover $s with /dev/null:"; printf '%s\n' "$out"; return 1; }
  out="$(_CEL_FENCE_DOCKER=1 /bin/bash "$CEL_ROOT/tests/run.sh" --fence-ns plan "" "" -- 2>&1)" || true
  case "$out" in *"$s"*) echo "a file that opts in is still planned without the socket: $out"; return 1 ;; esac
}

# (a12) A PATH TOOL KEEPS ONLY ITS EXECUTABLE INSTALL. A link on PATH into a folder of the real home (a
# config folder, say) or to a file that is not executable must not make that folder or file visible to the
# fence: only a regular executable file, its bin/ folder and a Python venv's root are kept. Asked of the
# function the runner uses (extracted from tests/run.sh), with the real home set to a fixture.
test_a12_a_path_tool_keeps_only_its_executable_install() {
  _kf_on || return 1
  local T H out want
  T="$(cd "$(mktemp -d "$TMPDIR/kf-tools.XXXXXX")" && pwd -P)"
  H="$T/home"
  mkdir -p "$T/path" "$H/.config/gh" "$H/.local/share/pipx/venvs/yq/bin" "$H/.local/state"
  : > "$H/.local/share/pipx/venvs/yq/pyvenv.cfg"
  printf '#!/bin/sh\n' > "$H/.local/share/pipx/venvs/yq/bin/yq"; chmod +x "$H/.local/share/pipx/venvs/yq/bin/yq"
  printf 'notes\n' > "$H/.local/share/notes"
  ln -s "$H/.config/gh" "$T/path/gh"
  ln -s "$H/.local/share/notes" "$T/path/notes"
  ln -s "$H/.local/share/pipx/venvs/yq/bin/yq" "$T/path/yq"
  out="$(
    _suite_real_home="$H" _suite_real_config="$H/.config" _suite_real_data="$H/.local/share" \
    _suite_real_cache="$H/.cache" _suite_real_runtime="$T/run" XDG_STATE_HOME="$H/.local/state"
    eval "$(sed -n '/^_suite_tool_installs() {/,/^}/p' "$CEL_ROOT/tests/run.sh")"
    _suite_tool_installs "$T/path" | tr '\0' '\n' | sort
  )"
  want="$(printf '%s\n' "$H/.local/share/pipx/venvs/yq" "$H/.local/share/pipx/venvs/yq/bin" \
    "$H/.local/share/pipx/venvs/yq/bin/yq" | sort)"
  rm -rf "$T"
  assert_eq "$out" "$want"
}

# (a13) A KEPT TOOL INSTALL IS BOUND READ ONLY. The runner hands the fence its tool installs as read-only
# paths (_CEL_FENCE_RO): the plan binds each one with --ro-bind, and never with --bind. (A write from inside
# a fence cannot be tried from inside one, since no fence nests; the refused write is checked by hand.)
test_a13_a_kept_tool_install_is_bound_read_only_in_the_plan() {
  _kf_on || return 1
  local T out tool
  T="$(cd "$(mktemp -d "$TMPDIR/kf-ro.XXXXXX")" && pwd -P)"
  mkdir -p "$T/home/tools"
  tool="$T/home/tools/yq"; printf '#!/bin/sh\n' > "$tool"; chmod +x "$tool"
  out="$(_CEL_FENCE_RO="$tool" /bin/bash "$CEL_ROOT/tests/run.sh" --fence-ns plan "" "$T/home" -- 2>&1)" || true
  rm -rf "$T"
  awk -v t="$tool" 'p2 == "--ro-bind" && p1 == t && $0 == t { ro = 1 } p2 == "--bind" && p1 == t && $0 == t { rw = 1 } { p2 = p1; p1 = $0 } END { exit !(ro && !rw) }' <<<"$out" \
    || { echo "the tool install is not bound read-only alone:"; printf '%s\n' "$out"; return 1; }
}

# (a14) THE REPO'S GIT FOLDER IS PLANNED READ-ONLY, AND THIS CHECKOUT'S OWN RECORD WRITABLE (cover_records in tests/run.sh).
# Asked of a scratch repo with a linked worktree as the checkout under test, so it holds on any machine, CI's included
# (a plain clone has no other record, and its plan binds none). Read from the plan's own arguments: nothing is changed.
test_a14_the_repos_git_folder_is_bound_read_only_and_this_checkouts_own_record_writable() {
  local T common own out
  T="$(mktemp -d)" || return 1
  T="$(realpath -- "$T")"
  mkdir -p "$T/home"
  git init -q -b main "$T/repo" && git -C "$T/repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m x \
    && git -C "$T/repo" worktree add -q "$T/wt" -b wt || { rm -rf "$T"; return 1; }
  common="$T/repo/.git" own="$T/repo/.git/worktrees/wt"
  [ -d "$own" ] || { echo "no record made for the scratch worktree"; rm -rf "$T"; return 1; }
  out="$(CEL_ROOT="$T/wt" /bin/bash "$CEL_ROOT/tests/run.sh" --fence-ns plan "" "$T/home" -- 2>&1)" || true
  awk -v c="$common" 'p2 == "--ro-bind" && p1 == c && $0 == c { ro = 1 } { p2 = p1; p1 = $0 } END { exit !ro }' <<<"$out" \
    || { echo "the git folder is not bound read-only:"; printf '%s\n' "$out" | head -n 20; rm -rf "$T"; return 1; }
  awk -v o="$own" 'p2 == "--bind" && p1 == o && $0 == o { rw = 1 } { p2 = p1; p1 = $0 } END { exit !rw }' <<<"$out" \
    || { echo "the checkout's own record is not bound writable:"; printf '%s\n' "$out" | head -n 20; rm -rf "$T"; return 1; }
  awk -v c="$common" 'p2 == "--bind" && p1 == c && $0 == c { rw = 1 } { p2 = p1; p1 = $0 } END { exit !rw }' <<<"$out" \
    && { echo "the git folder is bound writable too:"; printf '%s\n' "$out" | head -n 20; rm -rf "$T"; return 1; }
  echo "note: planned for a scratch linked checkout of $common: the git folder read only, its own record $own writable"
  # a plain clone: its git folder is its own record, and its plan names no record of another checkout
  git init -q -b main "$T/plain" || { rm -rf "$T"; return 1; }
  out="$(CEL_ROOT="$T/plain" /bin/bash "$CEL_ROOT/tests/run.sh" --fence-ns plan "" "$T/home" -- 2>&1)" || true
  case "$out" in *"$T/plain/.git"*) echo "a plain clone's plan names its git folder:"; printf '%s\n' "$out" | head -n 20; rm -rf "$T"; return 1 ;; esac
  assert_contains "$out" "--tmpfs" || { printf '%s\n' "$out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# (a15) THE REAL REPO'S WORKTREE RECORDS REFUSE A WRITE INSIDE A TEST, AND THIS CHECKOUT'S OWN RECORD DOES NOT. Under the
# fence every other checkout's folder is hidden, so a `git worktree prune` here would deregister them all if the records directory
# were writable. This never runs a prune (on a box whose protection broke, that would destroy the live records): it shows that the
# directory and another checkout's record refuse a write. It runs on a linked checkout (the box's, and CI's, since ci.yml runs the
# shards from one); a plain clone has no records to probe, and says so.
test_a15_the_real_repos_worktree_records_refuse_a_write_inside_a_test() {
  local common own d
  common="$(realpath -- "$(git -C "$CEL_ROOT" rev-parse --path-format=absolute --git-common-dir)")" || return 1
  own="$(realpath -- "$(git -C "$CEL_ROOT" rev-parse --path-format=absolute --git-dir)")" || return 1
  [ -d "$common/worktrees" ] || { echo "note: plain clone: no worktree records to probe here (CI runs the shards from a linked checkout)"; return 0; }
  if touch "$common/worktrees/fence-probe" 2>/dev/null; then
    rm -f "$common/worktrees/fence-probe"; echo "the real repo's records directory is writable inside a test"; return 1
  fi
  for d in "$common/worktrees"/*/; do
    d="${d%/}"; [ "$d" = "$own" ] && continue
    if touch "$d/fence-probe" 2>/dev/null; then
      rm -f "$d/fence-probe"; echo "another checkout's record ($d) is writable inside a test"; return 1
    fi
    break
  done
  # this checkout's own record stays writable: git writes its index and HEAD there
  case "$own" in "$common/worktrees"/*)
    touch "$own/fence-probe" && rm -f "$own/fence-probe" || { echo "this checkout's own record is not writable"; return 1; } ;;
  esac
  echo "note: layout checked: linked checkout $CEL_ROOT of the real repo $common (records read only, own record $own writable)"
}

# (a16) THE REAL REPO'S GIT FOLDER CANNOT BE CHANGED FROM INSIDE A TEST. A branch delete (a write in refs/heads), an object write
# (objects/), a hook write and a config write against the real repo are refused, and this checkout's own record stays writable.
# The probes write nothing git reads (a dot-named file, or an append of nothing to config), and remove what they made, so a run
# whose protection broke changes the repo by nothing. Red on a runner that binds only the records directory read only (main).
# On a plain clone the git folder is the checkout's own record, so there is nothing of the real repo to probe there: test_a14
# checks the layout on any machine, and CI runs the shards from a linked checkout (ci.yml), where this test checks the real one.
test_a16_the_real_repos_git_folder_refuses_a_branch_delete_an_object_write_and_a_config_write() {
  _kf_on || return 1
  local common own d
  common="$(realpath -- "$(git -C "$CEL_ROOT" rev-parse --path-format=absolute --git-common-dir)")" || return 1
  own="$(realpath -- "$(git -C "$CEL_ROOT" rev-parse --path-format=absolute --git-dir)")" || return 1
  if [ "$own" = "$common" ]; then
    echo "note: plain clone: its git folder is its own record, so nothing of another checkout to probe here (CI runs the shards from a linked checkout)"
    return 0
  fi
  for d in "$common" "$common/refs/heads" "$common/objects" "$common/hooks"; do
    [ -d "$d" ] || { echo "$d is missing: nothing to probe there"; return 1; }
    if ( : > "$d/.fence-probe" ) 2>/dev/null; then
      rm -f -- "$d/.fence-probe"; echo "the real repo accepted a write in $d inside a test"; return 1
    fi
  done
  [ -f "$common/config" ] || { echo "the real repo has no config to probe"; return 1; }
  if ( : >> "$common/config" ) 2>/dev/null; then echo "the real repo's config accepted a write inside a test"; return 1; fi
  ( : > "$own/.fence-probe" && rm -f -- "$own/.fence-probe" ) 2>/dev/null || { echo "this checkout's own record is not writable"; return 1; }
  echo "note: layout checked: linked checkout $CEL_ROOT of the real repo's git folder $common (read only, except its own record $own)"
}

# (a2e) AN OPTED-IN TEST REACHES ITS NAMED HOST AND NOTHING ELSE. Its named host is registry.npmjs.org, the host
# tools/skills/vendor.py fetches from. Through the runner's proxy the host answers (a TLS handshake completes), and
# the proxy's log names the address it reached outside this namespace. From here a raw socket to that address, to
# another public address, to the box's loopback services and to the runner's canary is refused by the kernel; a client
# that ignores the proxy variables is refused; and another host, or a loopback name, through the proxy is refused (403).
# Red on a runner that gives an opted-in test the box's own network (main).
_kf_via_proxy() { # <host> <port> -> "tls ok <version>" when the proxy tunnels to the host and TLS completes; else "tunnel refused: ..."
  python3 -c '
import http.client, os, ssl, sys
px = os.environ["HTTPS_PROXY"].split("//", 1)[1]
phost, pport = px.rsplit(":", 1)
c = http.client.HTTPConnection(phost, int(pport), timeout=20)
c.set_tunnel(sys.argv[1], int(sys.argv[2]))
try:
    c.connect()
except OSError as e:
    print("tunnel refused: %s" % e); sys.exit(0)
s = ssl.create_default_context().wrap_socket(c.sock, server_hostname=sys.argv[1])
print("tls ok %s" % s.version()); s.close()
' "$1" "$2"
}
# network: test_a2e_an_opted_in_test_reaches_its_named_host_and_nothing_else registry.npmjs.org the named host, reached through the proxy only
test_a2e_an_opted_in_test_reaches_its_named_host_and_nothing_else() {
  _kf_on || return 1
  local out ip p pr
  [ -n "${HTTPS_PROXY:-}" ] && [ -n "${CEL_SUITE_PROXY_LOG:-}" ] || { echo "the runner gave this test no proxy (HTTPS_PROXY, CEL_SUITE_PROXY_LOG)"; return 1; }
  # 1. the named host answers through the proxy: the tunnel is made and a TLS handshake with the host completes
  out="$(_kf_via_proxy registry.npmjs.org 443 2>&1)"
  case "$out" in "tls ok"*) ;; *) echo "registry.npmjs.org is unreachable outside the fence too (the proxy could not connect): $out"; return 1 ;; esac
  # 2. the proxy's log names the address it reached, from outside this namespace
  ip="$(awk '$1 == "ok" && $2 == "registry.npmjs.org:443" { print $3; exit }' "$CEL_SUITE_PROXY_LOG" 2>/dev/null)"
  [ -n "$ip" ] || { echo "the proxy's log names no address for registry.npmjs.org:"; cat "$CEL_SUITE_PROXY_LOG" 2>/dev/null; return 1; }
  # 3. raw sockets are refused: to that address, to another public address, and to the box's loopback services
  case "$(_kf_try "$ip" 443)" in refused:*) ;; *) echo "a raw socket to the named host's address $ip was not refused"; return 1 ;; esac
  case "$(_kf_try 1.1.1.1 443)" in refused:*) ;; *) echo "a raw socket to 1.1.1.1 was not refused"; return 1 ;; esac
  case "$(_kf_try 127.0.0.1 "$CEL_SUITE_CANARY_PORT")" in refused:*) ;; *) echo "the box's loopback listener answered an opted-in test"; return 1 ;; esac
  for p in ${CEL_SUITE_BOX_LIVE:-}; do
    case "$(_kf_try 127.0.0.1 "$p")" in refused:*) ;; *) echo "the box's port $p answered an opted-in test"; return 1 ;; esac
  done
  for pr in ${CEL_SUITE_TAILNET_LIVE:-}; do
    case "$(_kf_try "${pr%:*}" "${pr##*:}")" in refused:*) ;; *) echo "the box's tailnet port $pr answered an opted-in test"; return 1 ;; esac
  done
  # 4. a client that ignores the proxy variables, asked for the named host at its own address, is refused
  if curl -sS --noproxy '*' --max-time 5 --resolve "registry.npmjs.org:443:$ip" -o /dev/null https://registry.npmjs.org/ 2>/dev/null; then
    echo "a client that ignores the proxy variables reached the named host directly"; return 1
  fi
  # 5. another host through the proxy is refused, and so is a loopback name
  out="$(_kf_via_proxy example.org 443)"
  case "$out" in *"tunnel refused"*403*) ;; *) echo "the proxy did not refuse example.org: $out"; return 1 ;; esac
  out="$(_kf_via_proxy 127.0.0.1 "$CEL_SUITE_CANARY_PORT")"
  case "$out" in *"tunnel refused"*403*) ;; *) echo "the proxy did not refuse the loopback listener: $out"; return 1 ;; esac
  if [ -n "${CEL_SUITE_BOX_LIVE:-}" ]; then echo "note: named host reached through the proxy at $ip; refused inside: the canary and the box's ports $CEL_SUITE_BOX_LIVE, 1.1.1.1, the named host's address"
  else echo "note: named host reached through the proxy at $ip; refused inside: the canary, 1.1.1.1 and the named host's address (no box port answers on this machine)"; fi
}

# (a1g) AN OPTED-IN TEST REACHES ITS OWN PROXY SOCKET FROM ITS OWN NAMESPACE. The socket, its port file and its log sit in a
# folder that only this test's namespace keeps (CONTRIBUTING.md, "Network and home"). Positive control for a2f: the hiding
# does not hide the owner's own socket. The proxy answers over that socket: a CONNECT to a name it was not given gets 403.
# network: test_a1g_an_opted_in_tests_proxy_socket_answers_its_own_namespace registry.npmjs.org the proxy socket of this test, reached from its own namespace
test_a1g_an_opted_in_tests_proxy_socket_answers_its_own_namespace() {
  _kf_on || return 1
  [ -n "${CEL_SUITE_PROXY_LOG:-}" ] || { echo "the runner gave this test no proxy log (CEL_SUITE_PROXY_LOG)"; return 1; }
  local sock="${CEL_SUITE_PROXY_LOG%.log}" out
  [ -S "$sock" ] || { echo "this test's proxy socket is not visible from its own namespace: $sock"; return 1; }
  out="$(_kf_px_ask "$sock" "CONNECT localhost:9 HTTP/1.1")"
  [ "$out" = "HTTP/1.1 403 Forbidden" ] || { echo "the proxy did not answer this test over its socket: $out"; return 1; }
  echo "note: the proxy socket $sock answers this test's namespace (403 for a name it was not given)"
}

# (a2f) A TEST THAT IS NOT OPTED IN SEES NO PROXY SOCKET OF THIS RUN. It runs after test_a2e, which named a host beyond
# loopback: that test's proxy socket is in a folder of its own under this run's .px folder, and the socket file is left
# behind when the test ends. Seen from here, neither the sockets nor their folders are visible, and the fence's plan for
# this namespace covers the .px folder whole. Red on a runner that leaves the sockets in the run's directory, where every
# test sees them.
test_a2f_a_test_not_opted_in_sees_no_proxy_socket_of_this_run() {
  _kf_on || return 1
  local p seen="" plan
  for p in "$CEL_SUITE_FENCE"/.px-*.sock "$CEL_SUITE_FENCE"/.px/* "$CEL_SUITE_FENCE"/.px/*/sock; do
    [ -e "$p" ] && seen="$seen $p"
  done
  [ -z "$seen" ] || { echo "a proxy socket or folder of another test is visible from a test not opted in:$seen"; return 1; }
  plan="$(_CEL_FENCE_HIDE="$CEL_SUITE_FENCE/.px" /bin/bash "$CEL_ROOT/tests/run.sh" --fence-ns plan "$CEL_SUITE_FENCE_ALLOWED" "$CEL_SUITE_FENCE_SWEEP" --)" \
    || { echo "the fence could not plan the covers for a test not opted in"; return 1; }
  printf '%s\n' "$plan" | awk -v p="$CEL_SUITE_FENCE/.px" 'prev == "--tmpfs" && $0 == p { found = 1 } { prev = $0 } END { exit !found }' \
    || { echo "the plan for a test not opted in does not cover the proxy folder: $plan"; return 1; }
  echo "note: no proxy socket or folder of an opted-in test is visible here; the plan covers $CEL_SUITE_FENCE/.px"
}

# (a2h) A KEEPNET TEST REACHES ITS LOOPBACK NAME DIRECTLY AND ITS OUTSIDE HOST THROUGH THE PROXY. The test names 127.0.0.4, a
# loopback address the fixed NO_PROXY list does not carry (127.0.0.2 and 127.0.0.3 are in it, so they would prove nothing), and
# registry.npmjs.org. node's fetch matches NO_PROXY by exact name; curl would also take the 127.0.0.0/8 entry, so it cannot show
# the bug. The test's own listener on 127.0.0.4 answers only a request that goes direct: through the proxy the request gets a
# 405 with no body. The outside host completes a TLS handshake through the proxy. Red on a runner whose namespace replaces the
# test's NO_PROXY with the fixed list.
# network: test_a2h_a_keepnet_test_reaches_its_loopback_name_directly_and_its_outside_host_through_the_proxy 127.0.0.4,registry.npmjs.org a loopback name kept in NO_PROXY, and the outside host through the proxy
test_a2h_a_keepnet_test_reaches_its_loopback_name_directly_and_its_outside_host_through_the_proxy() {
  _kf_on || return 1
  local T pid port out out2 i
  [ -n "${HTTPS_PROXY:-}" ] || { echo "the runner gave this test no proxy (HTTPS_PROXY)"; return 1; }
  case ",${NO_PROXY:-}," in *,127.0.0.4,*) ;; *) echo "NO_PROXY does not keep the test's loopback name: '${NO_PROXY:-}'"; return 1 ;; esac
  T="$(mktemp -d "$TMPDIR/kf-np.XXXXXX")" || return 1
  python3 -c '
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.send_header("Content-Length", "9"); self.end_headers(); self.wfile.write(b"direct-ok")
    def log_message(self, *a):
        pass
s = http.server.HTTPServer(("127.0.0.4", 0), H)
open(sys.argv[1], "w").write(str(s.server_address[1]))
s.serve_forever()
' "$T/port" & pid=$!
  for i in $(seq 1 100); do [ -s "$T/port" ] && break; sleep 0.05; done
  port="$(cat "$T/port" 2>/dev/null)"
  [ -n "$port" ] || { kill "$pid" 2>/dev/null; rm -rf "$T"; echo "the test's listener on 127.0.0.4 did not start"; return 1; }
  out="$(node -e "fetch('http://127.0.0.4:$port/', { signal: AbortSignal.timeout(8000) }).then((r) => r.text()).then((t) => console.log(t), (e) => { console.error(e.cause?.code || e.message); process.exit(3); })" 2>&1)"
  out2="$(_kf_via_proxy registry.npmjs.org 443 2>&1)"
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true
  rm -rf "$T"
  [ "$out" = direct-ok ] || { echo "the loopback name was not reached directly: $out"; return 1; }
  case "$out2" in "tls ok"*) ;; *) echo "the outside host was not reached through the proxy: $out2"; return 1 ;; esac
}

# (a2k) THE BOX'S TAILNET PORTS THAT ANSWER OUTSIDE ARE REFUSED INSIDE. The runner reads the box's tailnet address from
# tailscale (CEL_SUITE_TAILNET_ADDR, empty where there is none) and probes the box's ports there (CEL_SUITE_TAILNET_LIVE,
# address:port), the dashboard and the pages among them. Each one that answers outside is refused inside, as the loopback
# ports are (a2). Red on a runner that reads no tailnet address at all.
test_a2k_the_box_tailnet_ports_that_answer_outside_are_refused_inside() {
  _kf_on || return 1
  [ "${CEL_SUITE_TAILNET_ADDR+set}" = set ] || { echo "the runner did not read the box's tailnet address (CEL_SUITE_TAILNET_ADDR is unset)"; return 1; }
  local pr n=0
  for pr in ${CEL_SUITE_TAILNET_LIVE:-}; do
    n=$((n + 1))
    case "$(_kf_try "${pr%:*}" "${pr##*:}")" in refused:*) ;; *) echo "the box's tailnet port $pr answered a test"; return 1 ;; esac
  done
  echo "note: tailnet address ${CEL_SUITE_TAILNET_ADDR:-none on this machine}; $n answering tailnet port(s) refused inside"
}

# (a2g) THE PROXY SERVES ONLY THE NAMES IT WAS GIVEN. Run here (as the runner runs it, outside any test's namespace), it refuses a
# CONNECT to a name it was not given (403), to a name it was given that resolves to loopback (403), refuses a request that is not a
# CONNECT (405), and answers a name it was given that does not resolve (502). Every refusal is decided before a connection is made.
_kf_px_ask() { # <socket> <request line> -> the status line the proxy answers
  python3 -c '
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.settimeout(20); s.connect(sys.argv[1])
s.sendall((sys.argv[2] + "\r\n\r\n").encode())
print(s.recv(200).decode("latin-1").split("\r\n", 1)[0])
' "$1" "$2"
}
test_a2g_the_egress_proxy_serves_only_the_names_it_was_given() {
  _kf_on || return 1
  local T s pid out
  T="$(mktemp -d "$TMPDIR/kf-px.XXXXXX")" || return 1
  s="$T/px.sock"
  python3 "$CEL_ROOT/tests/lib/fence-proxy.py" egress "$s" "localhost,nothing.invalid" > "$T/err" 2>&1 & pid=$!
  for _ in $(seq 1 100); do [ -S "$s" ] && break; sleep 0.05; done
  [ -S "$s" ] || { echo "the proxy did not start: $(cat "$T/err")"; kill "$pid" 2>/dev/null; rm -rf "$T"; return 1; }
  out="$(_kf_px_ask "$s" "CONNECT example.org:443 HTTP/1.1")"
  [ "$out" = "HTTP/1.1 403 Forbidden" ] || { echo "a name it was not given: $out"; kill "$pid"; rm -rf "$T"; return 1; }
  out="$(_kf_px_ask "$s" "CONNECT localhost:9 HTTP/1.1")"
  [ "$out" = "HTTP/1.1 403 Forbidden" ] || { echo "a named name that resolves to loopback: $out"; kill "$pid"; rm -rf "$T"; return 1; }
  out="$(_kf_px_ask "$s" "CONNECT nothing.invalid:443 HTTP/1.1")"
  [ "$out" = "HTTP/1.1 502 Bad Gateway" ] || { echo "a named name that does not resolve: $out"; kill "$pid"; rm -rf "$T"; return 1; }
  out="$(_kf_px_ask "$s" "GET http://localhost:9/ HTTP/1.1")"
  [ "$out" = "HTTP/1.1 405 Method Not Allowed" ] || { echo "a request that is not a CONNECT: $out"; kill "$pid"; rm -rf "$T"; return 1; }
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true
  rm -rf "$T"
}

# A RUN FROM A MAIN CHECKOUT IS NEVER SILENT ABOUT ITS GIT FOLDER. A main checkout's git folder is its own record, so the
# fence cannot keep it read only; when the repo has linked worktrees the runner says so in one line. From a linked worktree,
# or from a repo with none, it says nothing. Asked of scratch repos holding this runner: nothing of the real repo is touched.
test_a17_a_run_from_a_main_checkout_with_worktrees_says_its_git_folder_is_not_protected() {
  local T r out
  T="$(mktemp -d)" || return 1
  for r in plain main; do
    mkdir -p "$T/$r/tests" "$T/$r/lib" && cp -r "$CEL_ROOT/tests/run.sh" "$CEL_ROOT/tests/lib" "$T/$r/tests/" \
      && cp "$CEL_ROOT/lib/rustenv.sh" "$T/$r/lib/" \
      && printf 'test_nothing() { :; }\n' > "$T/$r/tests/a.test.sh" \
      && git -C "$T/$r" init -q -b main && git -C "$T/$r" add -A \
      && git -C "$T/$r" -c user.email=t@t -c user.name=t commit -q -m x || { rm -rf "$T"; return 1; }
  done
  git -C "$T/main" worktree add -q "$T/wt" -b wt || { rm -rf "$T"; return 1; }
  for r in main wt plain; do
    out="$(/bin/bash "$T/$r/tests/run.sh" --no-lock a.test.sh 2>&1 | head -n 5)"
    case "$r:$out" in
      main:*"this checkout's git folder is not protected; run from a worktree"*) ;;
      main:*) echo "a run from a main checkout with worktrees said nothing: $out"; rm -rf "$T"; return 1 ;;
      *:*"git folder is not protected"*) echo "a run from $r named a git folder it has not: $out"; rm -rf "$T"; return 1 ;;
    esac
  done
  rm -rf "$T"
}
