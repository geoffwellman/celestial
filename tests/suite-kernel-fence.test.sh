# shellcheck shell=bash
# THE KERNEL FENCE AND THE SUITE'S TOKEN (b106), READ BACK FROM INSIDE A TEST.
#
# a1  A suite proves it runs under tests/run.sh by a token the runner hands it
#     (CEL_SUITE_GRANT), not by who its ancestors are.
# a2  The box's own loopback services cannot be reached from a test; a server the
#     test starts for itself on loopback can. The runner starts a listener on the
#     box's loopback before any test (CEL_SUITE_CANARY_PORT) to stand in for the
#     real gateway and dashboard.
# a2b A connection to an address outside loopback is refused by the kernel, for a
#     raw socket and for a client that ignores the proxy variables.
# a3  The owner's real home and its login folders cannot be read by any path.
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
  local own
  # the box's loopback listener, started by the runner outside every test's namespace
  case "$(_kf_try 127.0.0.1 "$CEL_SUITE_CANARY_PORT")" in refused:*) ;; *) echo "the box's loopback listener answered a test"; return 1 ;; esac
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

# (a2b) A raw socket, and a client that ignores the proxy variables, are refused by the
# kernel: there is no route, so it is immediate, not a timeout.
test_a2b_a_connection_outside_loopback_is_refused_by_the_kernel() {
  _kf_on || return 1
  local out
  local t0 t1
  t0="$(date +%s%N)"
  out="$(_kf_try 93.184.216.34 80)" || true
  t1="$(date +%s%N)"
  # the kernel refuses at once; which errno depends on the tool that made the namespace
  case "$out" in refused:101|refused:113|refused:111) ;; *) echo "a raw socket to a public address: $out (wanted an immediate refusal)"; return 1 ;; esac
  [ $(( (t1 - t0) / 1000000 )) -lt 1500 ] || { echo "the refusal took $(( (t1 - t0) / 1000000 )) ms: a timeout, not the kernel"; return 1; }
  t0="$(date +%s%N)"
  if out="$(env -u http_proxy -u https_proxy -u all_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u NODE_USE_ENV_PROXY NO_PROXY='*' \
    curl -sS --noproxy '*' --max-time 5 -o /dev/null http://93.184.216.34/ 2>&1)"; then
    echo "a client that ignores the proxy variables reached a public address"; return 1
  fi
  t1="$(date +%s%N)"
  [ $(( (t1 - t0) / 1000000 )) -lt 1500 ] || { echo "curl failed after $(( (t1 - t0) / 1000000 )) ms (a timeout, not the kernel): $out"; return 1; }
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
  # keepnet leaves the network alone
  PATH="$T/bin:$PATH" _CEL_FENCE_TOOL=bwrap /bin/bash "$CEL_ROOT/tests/run.sh" --fence-ns keepnet "" "" -- /bin/true
  case "$(cat "$T/args")" in *--unshare-net*) echo "keepnet unshared the network"; rm -rf "$T"; return 1 ;; esac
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
  cp "$CEL_ROOT/lib/common.sh" "$CEL_ROOT/lib/renames.sh" "$1/lib/"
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

# THE REPO'S RECORDS ARE READ-ONLY INSIDE A TEST: the plan binds the checkout's common dir's worktrees/ read-only, and the
# checkout's own record writable again (cover_records in tests/run.sh). Asked of a scratch repo with a linked worktree, as
# the checkout under test, so it holds on any checkout (CI's is a plain clone, which has no records to keep); and a plain
# clone's plan, which has none, binds nothing for them. Read from the plan's own arguments: nothing is changed.
test_a14_the_repos_records_are_bound_read_only_and_this_checkouts_own_writable() {
  local T common own out
  T="$(mktemp -d)" || return 1
  T="$(realpath -- "$T")"
  mkdir -p "$T/home"
  git init -q -b main "$T/repo" && git -C "$T/repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m x \
    && git -C "$T/repo" worktree add -q "$T/wt" -b wt || { rm -rf "$T"; return 1; }
  common="$T/repo/.git" own="$T/repo/.git/worktrees/wt"
  [ -d "$own" ] || { echo "no record made for the scratch worktree"; rm -rf "$T"; return 1; }
  out="$(CEL_ROOT="$T/wt" /bin/bash "$CEL_ROOT/tests/run.sh" --fence-ns plan "" "$T/home" -- 2>&1)" || true
  awk -v w="$common/worktrees" 'p2 == "--ro-bind" && p1 == w && $0 == w { ro = 1 } { p2 = p1; p1 = $0 } END { exit !ro }' <<<"$out" \
    || { echo "the records directory is not bound read-only:"; printf '%s\n' "$out" | head -n 20; rm -rf "$T"; return 1; }
  awk -v o="$own" 'p2 == "--bind" && p1 == o && $0 == o { rw = 1 } { p2 = p1; p1 = $0 } END { exit !rw }' <<<"$out" \
    || { echo "the checkout's own record is not bound writable:"; printf '%s\n' "$out" | head -n 20; rm -rf "$T"; return 1; }
  # a repo with no linked worktree (a plain clone) has no records: its plan binds none, and the plan is still made
  git init -q -b main "$T/plain" || { rm -rf "$T"; return 1; }
  out="$(CEL_ROOT="$T/plain" /bin/bash "$CEL_ROOT/tests/run.sh" --fence-ns plan "" "$T/home" -- 2>&1)" || true
  case "$out" in *"$T/plain/.git/worktrees"*) echo "a plain clone's plan names records it does not have:"; printf '%s\n' "$out" | head -n 20; rm -rf "$T"; return 1 ;; esac
  assert_contains "$out" "--tmpfs" || { printf '%s\n' "$out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE REAL REPO'S RECORDS CANNOT BE CHANGED FROM INSIDE A TEST. Under the fence every other checkout's folder is hidden, so a
# `git worktree prune` here would deregister them all if the records directory were writable. This never runs a prune
# against the real repo (on a box whose protection broke, that would destroy the live records it means to keep): it shows
# that the directory and another checkout's record refuse a write, which is what makes such a prune harmless.
test_a15_the_real_repos_worktree_records_refuse_a_write_inside_a_test() {
  local common own d
  common="$(realpath -- "$(git -C "$CEL_ROOT" rev-parse --path-format=absolute --git-common-dir)")" || return 1
  own="$(realpath -- "$(git -C "$CEL_ROOT" rev-parse --path-format=absolute --git-dir)")" || return 1
  [ -d "$common/worktrees" ] || return 0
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
}
