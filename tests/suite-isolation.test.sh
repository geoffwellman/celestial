# shellcheck shell=bash
# THE SUITE'S FENCE, READ BACK FROM INSIDE A TEST. tests/run.sh runs every test
# process, and the file-level shell that sources it, with: no non-loopback
# network (CEL_SUITE_NET=bwrap: a network namespace of its own; or proxy, the
# fallback, where every client that honours the proxy environment is sent to a
# dead port), a scratch HOME with the owner's logins hidden, every provider or
# forge credential removed from the environment, and every provider URL seam
# pointed at loopback. These tests check each of those from inside a suite, and
# prove that the fence refuses a real host. Without the fence (main before
# b102) they fail.
#
# Nothing here reads the contents of any credential file: a hidden path is
# checked for absence or emptiness only.

_ISO_HOST=93.184.216.34   # a literal public address: DNS cannot be what refuses it

_iso_fence_on() {
  case "${CEL_SUITE_NET:-}" in
    bwrap|proxy) return 0 ;;
  esac
  echo "no network fence under this runner: CEL_SUITE_NET is '${CEL_SUITE_NET:-}' (tests/run.sh sets it to bwrap or proxy)"
  return 1
}

# (a) A test that tries a real host is refused quickly, and the refusal is the
# fence's: with bwrap this test is in a network namespace of its own that has
# no route out; with the proxy fallback curl and node are sent to the dead proxy.
test_a_test_cannot_reach_a_real_host() {
  _iso_fence_on || return 1
  local out rc=0 t0=$SECONDS dev
  out="$(curl -sS --max-time 8 "http://$_ISO_HOST/" 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "curl reached $_ISO_HOST: $out"; return 1; }
  [ $((SECONDS - t0)) -le 15 ] || { echo "curl took $((SECONDS - t0))s to be refused"; return 1; }
  rc=0
  out="$(node -e "fetch('http://$_ISO_HOST/', { signal: AbortSignal.timeout(8000) }).then(() => process.exit(0), (e) => { console.error(e.cause?.code || e.message); process.exit(3); })" 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "node fetch reached $_ISO_HOST"; return 1; }
  if [ "$CEL_SUITE_NET" = bwrap ]; then
    [ "$(readlink /proc/self/ns/net)" != "${CEL_SUITE_NETNS:-}" ] \
      || { echo "this test shares the runner's network namespace"; return 1; }
    dev="$(tail -n +3 /proc/net/dev | awk -F: '{ gsub(/ /, "", $1); print $1 }' | grep -vx lo || true)"
    [ -z "$dev" ] || { echo "interfaces besides loopback are visible: $dev"; return 1; }
  else
    case "$out" in *"port 9"*) ;; *) echo "proxy mode: the request did not go to the dead proxy: $out"; return 1 ;; esac
  fi
}

# (a, raw sockets) Below the proxy environment nothing gets out with bwrap. The
# proxy fallback cannot stop a client that ignores the environment, so the check
# is made only where the fence is the namespace; the fallback's escapes are
# named in CONTRIBUTING.md.
test_a2_a_raw_socket_cannot_reach_a_real_host() {
  _iso_fence_on || return 1
  [ "$CEL_SUITE_NET" = bwrap ] || return 0
  [ "$(readlink /proc/self/ns/net)" != "${CEL_SUITE_NETNS:-}" ] \
    || { echo "this test shares the runner's network namespace"; return 1; }
  local out rc=0
  out="$(python3 -c "import socket; socket.create_connection(('$_ISO_HOST', 80), timeout=8)" 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "a raw TCP connection reached $_ISO_HOST"; return 1; }
}

# (b) HOME is the run's scratch directory, holds none of the owner's logins, and
# under bwrap the real home's login paths are hidden (absent, or empty).
test_b_home_is_a_scratch_directory_with_no_logins() {
  _iso_fence_on || return 1
  case "$HOME" in "$TMPDIR"/*) ;; *) echo "HOME is $HOME, not a scratch directory under $TMPDIR"; return 1 ;; esac
  [ "$HOME" != "${CEL_TEST_TOOLS_HOME:-}" ] || { echo "HOME is the real home"; return 1; }
  local p
  for p in .claude .claude.json .codex .pi .ssh .config/gh .local/share/opencode .config/opencode .omp/agent .gitconfig .npmrc .netrc .docker; do
    [ ! -e "$HOME/$p" ] || { echo "$HOME/$p exists in the scratch HOME"; return 1; }
  done
  if [ "$CEL_SUITE_NET" = bwrap ]; then
    local h bad=""
    for h in ${CEL_SUITE_HIDDEN:-}; do
      if [ -d "$h" ]; then
        [ -z "$(ls -A "$h" 2>/dev/null)" ] || bad+=" $h"
      elif [ -e "$h" ]; then
        [ ! -s "$h" ] || bad+=" $h"
      fi
    done
    [ -z "$bad" ] || { echo "login paths of the real home are readable:$bad"; return 1; }
  fi
}

# (c) No provider or forge credential is in the environment, by name, and no
# name shaped like one.
test_c_no_provider_key_reaches_a_test() {
  _iso_fence_on || return 1
  local v leaked=""
  for v in OPENROUTER_API_KEY ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN OPENAI_API_KEY GEMINI_API_KEY \
           GOOGLE_API_KEY DAYTONA_API_KEY DEEPSEEK_API_KEY LINEAR_API_KEY CLOUDFLARE_API_TOKEN \
           GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN FORGEJO_TOKEN OMP_GATEWAY_TOKEN \
           SSH_AUTH_SOCK AWS_SECRET_ACCESS_KEY; do
    [ -z "${!v+x}" ] || leaked+=" $v"
  done
  while IFS= read -r v; do
    case "$v" in *_API_KEY|*_API_TOKEN|*_AUTH_TOKEN|*_TOKEN|*_SECRET|*_PASSWORD) leaked+=" $v" ;; esac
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
# opted-in test keeps the runner's own network. A miniature suite, run by the
# same runner, shows both. The opt-in line is written with printf, so no line of
# this file starts with the marker the runner reads.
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
  if [ "\$CEL_SUITE_NET" = bwrap ]; then
    [ "\$(readlink /proc/self/ns/net)" = "\$CEL_SUITE_NETNS" ]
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
