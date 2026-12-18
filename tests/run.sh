#!/usr/bin/env bash
# Zero-dependency test runner. Each test function runs in its own bash process,
# so a test that sets a global or exits cannot affect its neighbours.
#
#   tests/run.sh              run everything
#   tests/run.sh expand       run tests whose name contains "expand"
#   tests/run.sh gc.test.sh   run every test in tests/gc.test.sh
#   tests/run.sh --no-lock    run without queueing behind other suites
#   tests/run.sh --shard 2/4  run the second of four disjoint parts (CI's jobs)
#   tests/run.sh --list       print the files a run would take, run nothing
#   tests/run.sh --check-shards 4
#                             check that every test file is in exactly one of
#                             four parts, or says how else it runs; run nothing
#   tests/run.sh --using tests/lib/x.sh
#                             take only the files that use tests/lib/x.sh,
#                             directly or through a helper that does
#
# A file that fails to source is reported as a failure, never skipped: a suite
# that can silently run nothing is worse than no suite at all.

# NO SUITE RUNS UNDER A HOOK. Every process beneath this runner is trusted
# with the test seams (lib/common.sh cel_under_suite: CEL_PROC_DIR, whose
# /proc proves an identity, and CEL_FORGE_CURL, which receives the forge
# token), and a BASH_ENV or ENV file would run in every bash the suite
# starts, inside that trust. Such a file has already run once in this
# process by now; the runner stops here rather than go on to run tests under
# it. Run the suite from a plain environment. (The guard also refuses an
# agent line that runs the suite with BASH_ENV, ENV, PATH or exported
# functions set; both are tripwires - see cel_under_suite for the limit.)
if [ -n "${BASH_ENV+x}${ENV+x}" ]; then
  printf 'tests/run.sh: refusing to run with BASH_ENV or ENV set - every bash the suite starts would source it inside the trust the test seams get; unset it and run the suite from a plain environment. No test ran.\n' >&2
  exit 2
fi
# THE SUITE RUNS IN A REAL BASH PROCESS. An agent's shell tool can run
# `bash tests/run.sh` in an in-process interpreter whose `unset` does not
# reach the environment of the programs it starts, whose $$ is no process at
# all, and which reported a failing test as passed: the caller's
# CEL_SESSION_BACKEND=rex and REX_SERVER then reached every test,
# cel_under_suite found no runner above them, and a gate run from an agent
# living in Rex started real team members, a product agent and a lane on the
# live Rex server. So unless this process IS bash (not sh, not an
# interpreter), the runner starts itself again in one, by the absolute env
# (no interpreter's builtin), and stands nothing else up here. Written for
# sh too: `sh tests/run.sh` reaches this block before any bash syntax.
# A sourced runner would change and exit the shell that sourced it, and
# re-executing would replace that shell: refused.
_suite_self="$0"
if [ -n "${BASH_VERSION:-}" ]; then eval '_suite_self="${BASH_SOURCE[0]:-$0}"'; fi
if [ "$_suite_self" != "$0" ] || [ "${0##*/}" != run.sh ]; then
  printf 'tests/run.sh: run the suite, never source it (/bin/bash tests/run.sh ...) - it changes and exits the shell it runs in. No test ran.\n' >&2
  return 2 2>/dev/null || exit 2
fi
if [ -z "${BASH_VERSION:-}" ] || ! [ "/proc/$$/exe" -ef "${BASH:-/nonexistent}" ]; then
  if [ -n "${_SUITE_REAL_BASH:-}" ]; then
    printf 'tests/run.sh: still not a real bash process after starting one (/proc/%s/exe is not %s). No test ran.\n' "$$" "${BASH:-?}" >&2
    exit 2
  fi
  exec /usr/bin/env _SUITE_REAL_BASH=1 bash "$(readlink -f "$_suite_self")" "$@"
  exit $?   # an interpreter whose exec only runs the program returns here
fi
unset _SUITE_REAL_BASH _suite_self
set -uo pipefail

CEL_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
export CEL_ROOT
# THE SUITE MAY RUN AWAY FROM THIS BOX (opt-in): `--offload`, or
# CEL_TEST_OFFLOAD=1, hands the run to `cel box offload`, which runs it in
# the repo's sandbox or keeps it here, and says which and why
# (docs/sandboxes.md "Offloading heavy work"). A full run goes as --heavy:
# the sandbox, or not at all (exit 125, the reason said) - never the whole
# suite on this box because the sandbox could not take it. A filtered one is
# the offload's to judge (scoped: here); `--list` runs nothing, so it stays
# here. Kept here, it runs directly, never in the build slot - the suite's
# own cargo takes that slot. The run it starts has neither, so it never
# offloads again.
_suite_offload="${CEL_TEST_OFFLOAD:-}" _suite_list=0
_suite_args=()
for _suite_a in "$@"; do
  case "$_suite_a" in
    --offload) _suite_offload=1 ;;
    --list|--check-shards|--check-shards=*) _suite_list=1; _suite_args+=("$_suite_a") ;;
    *) _suite_args+=("$_suite_a") ;;
  esac
done
set -- "${_suite_args[@]}"
unset CEL_TEST_OFFLOAD
if [ "$_suite_offload" = 1 ] && [ "$_suite_list" = 0 ]; then
  _suite_heavy=(--heavy)
  for _suite_a in "${_suite_args[@]}"; do
    case "$_suite_a" in --no-lock) ;; *) _suite_heavy=() ;; esac
  done
  cd "$CEL_ROOT" || exit 2
  exec "$CEL_ROOT/bin/cel" box offload --no-slot "${_suite_heavy[@]}" --repo "$CEL_ROOT" -- bash tests/run.sh "${_suite_args[@]}"
fi
unset _suite_offload _suite_list _suite_args _suite_a
# test-only seams are honoured only when this is set
export CEL_TESTING=1
# `cel fleet` caches its document; a suite that mutates a fixture and
# re-reads must see the change, so the cache is off unless a test turns it on.
export CEL_FLEET_CACHE_SECS=0
# NO TEST INHERITS WHO IS RUNNING IT. Every worker pane exports its inbox
# identity (CEL_INBOX_ME, CEL_INBOX_WS), role, workspace and herdr pane; leaked
# into fixtures they make tests fail on agent boxes while CI stays green. So
# every CEL_* and HERDR_* variable is dropped here except the ones this runner
# (or the suite lock that a nested run inherits) sets on purpose; a test that
# needs one sets it itself.
_suite_clear_caller_env() {
  local v
  for v in $(compgen -e); do
    case "$v" in
      CEL_ROOT|CEL_TESTING|CEL_FLEET_CACHE_SECS|CEL_SUITE_LOCK|CEL_SUITE_LOCK_HELD|CEL_SUITE_WAIT_WARN|CEL_SUITE_HOLDER_LOOKUP) ;;
      # test knobs the caller sets on purpose: CEL_TEST_JOBS/TIMEOUT/TIMES for
      # the runner, CEL_TEST_CHROME(_WAIT_MS) and CEL_DASH_SHOTS for the dash
      # browser tests - they say how to test, not who is testing
      CEL_TEST_*|CEL_DASH_SHOTS) ;;
      CEL_*|HERDR_*|REX_*|OMP_GATEWAY_TOKEN|PI_CODING_AGENT_DIR) unset "$v" ;;
    esac
  done
}
# Who is running this suite is still read once, before it is dropped: the
# holder record beside the suite lock (below) names the caller's mailbox, so
# the steward can tell that agent its run is holding the box.
_suite_caller_me="${CEL_INBOX_ME:-}" _suite_caller_ws="${CEL_INBOX_WS:-}"
# THE CALLER'S ENVIRONMENT AND PATH, kept for the leak check after the run
# (_suite_leak_check): it asks the box's Rex and herdr what a suite left there with
# the caller's PATH and environment, not this runner's (its fence is first on its own
# PATH, and its XDG homes are its own). Taken before anything is dropped.
_suite_caller_path="$PATH"
_suite_caller_env=()
for _v in $(compgen -e); do _suite_caller_env+=("$_v=${!_v}"); done
unset _v
# A RUNNER INSIDE A SUITE: its caller is a test, whose PATH holds the fence's sentinels
# and the test's stand-ins for the box's programs. Taken before the clearing below, which
# drops CEL_SUITE_FENCE with the other CEL_* names.
_suite_caller_nested=0
[ -n "${CEL_SUITE_FENCE:-}" ] && _suite_caller_nested=1
_suite_clear_caller_env
# THE PROVIDER KEYS AND FORGE LOGINS NEVER REACH A TEST. Every credential a
# library, the Rust runtime or an agent CLI reads from the environment is dropped
# here, by name (the list below, in one place) and by shape: any name ending in
# _API_KEY, _API_TOKEN, _AUTH_TOKEN, _TOKEN, _SECRET or _PASSWORD, which also
# takes what an agent or a CI runner exports for itself (CLAUDE_CODE_OAUTH_TOKEN,
# ACTIONS_RUNTIME_TOKEN). A provider URL is not a credential, but ANTHROPIC_* and
# OPENAI_* and DAYTONA_* are dropped too, and the seams below put them back on
# loopback. A test that needs one sets it in its own process.
_SUITE_PROVIDER_NAMES=" OPENROUTER_API_KEY ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN OPENAI_API_KEY GEMINI_API_KEY GOOGLE_API_KEY GOOGLE_FONTS_API_KEY DEEPSEEK_API_KEY DAYTONA_API_KEY DAYTONA_V2_API_KEY LINEAR_API_KEY ELEVENLABS_API_KEY CLOUDFLARE_API_TOKEN FORGEJO_TOKEN GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN GH_HOST OMP_GATEWAY_TOKEN CEL_GATEWAY_KEY OPENCODE_PASSWORD OPENCODE_SERVER_PASSWORD SSH_AUTH_SOCK SSH_AGENT_PID AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY NETRC DOCKER_CONFIG "
# ONE TEST FOR A CREDENTIAL, shared by the clearing below and the leak check's read:
# a provider key, forge login or other credential, by name or by shape.
_suite_provider_name() { # <name> -> 0 for one
  case "$1" in
    *_API_KEY|*_API_TOKEN|*_AUTH_TOKEN|*_TOKEN|*_SECRET|*_PASSWORD|*_GATEWAY_KEY|ANTHROPIC_*|OPENAI_*|GEMINI_*|OPENROUTER_*|DAYTONA_*|AWS_*) return 0 ;;
  esac
  case "$_SUITE_PROVIDER_NAMES" in *" $1 "*) return 0 ;; esac
  return 1
}
_suite_clear_provider_env() {
  local v
  for v in $(compgen -e); do _suite_provider_name "$v" && unset "$v"; done
}
_suite_clear_provider_env
FILTER="" FILE_FILTER="" NO_LOCK=0 LIST_ONLY=0 SHARD_I=0 SHARD_N=0 CHECK_N=0 USING=""
_suite_shard_spec() { # <i/n>
  case "$1" in
    [1-9]*/[1-9]*) SHARD_I="${1%%/*}" SHARD_N="${1#*/}" ;;
    *) SHARD_I=0 SHARD_N=0 ;;
  esac
  case "$SHARD_I$SHARD_N" in *[!0-9]*) SHARD_N=0 ;; esac
  if [ "$SHARD_N" -eq 0 ] || [ "$SHARD_I" -gt "$SHARD_N" ]; then
    echo "--shard takes <i>/<n> with 1 <= i <= n, not '$1'" >&2; exit 2
  fi
}
_suite_check_spec() { # <n>
  case "$1" in ''|0*|*[!0-9]*) echo "--check-shards takes a number of shards, not '$1'" >&2; exit 2 ;; esac
  CHECK_N="$1"
}
while [ "$#" -gt 0 ]; do
  case "$1" in
    --no-lock) NO_LOCK=1 ;;
    --list) LIST_ONLY=1 ;;
    --shard) shift; _suite_shard_spec "${1:-}" ;;
    --shard=*) _suite_shard_spec "${1#--shard=}" ;;
    --check-shards) shift; _suite_check_spec "${1:-}" ;;
    --check-shards=*) _suite_check_spec "${1#--check-shards=}" ;;
    --using) shift; USING="${1:-}" ;;
    --using=*) USING="${1#--using=}" ;;
    *.test.sh) FILE_FILTER="$(basename "$1")" ;;
    *) FILTER="$1" ;;
  esac
  shift
done

# THE SUITE SPLITS INTO SHARDS, for CI's parallel jobs: `--shard i/n` takes the
# i-th of n disjoint parts. Every file is in exactly one part, and which one
# depends only on the file list and tests/shard-times.txt - the seconds each
# file took in CI, as CEL_TEST_TIMES records them - never on the machine or
# the run: the longest file goes first, each to the part with the least time
# so far, names breaking ties. A file the list does not name yet weighs the
# mean of those it does. Parts are always computed over the whole suite, so a
# file filter narrows a part rather than moving a file into another one.
SHARD_TIMES="$CEL_ROOT/tests/shard-times.txt"
_suite_shard_of() { # <n> <file basename>... -> "<part>\t<file>" per file
  local n="$1"; shift
  printf '%s\n' "$@" | LC_ALL=C awk -v n="$n" -v times="$SHARD_TIMES" '
    BEGIN {
      while ((getline line < times) > 0) {
        if (line ~ /^[ \t]*(#|$)/) continue
        split(line, a, /[ \t]+/); w[a[2]] = a[1] + 0
      }
    }
    { f[NR] = $0 }
    END {
      known = 0; sum = 0
      for (i = 1; i <= NR; i++) if (f[i] in w) { known++; sum += w[f[i]] }
      def = known ? sum / known : 1
      for (i = 1; i <= NR; i++) { wt[i] = (f[i] in w) ? w[f[i]] : def; ord[i] = i }
      for (i = 2; i <= NR; i++) {
        k = ord[i]
        for (j = i - 1; j >= 1 && (wt[ord[j]] < wt[k] || (wt[ord[j]] == wt[k] && f[ord[j]] > f[k])); j--) ord[j + 1] = ord[j]
        ord[j + 1] = k
      }
      for (s = 1; s <= n; s++) load[s] = 0
      for (i = 1; i <= NR; i++) {
        best = 1
        for (s = 2; s <= n; s++) if (load[s] < load[best]) best = s
        load[best] += wt[ord[i]]
        print best "\t" f[ord[i]]
      }
    }'
}

# EVERY TEST FILE RUNS IN CI, OR SAYS HERE HOW IT RUNS. The parts are made of
# tests/*.test.sh; a test written any other way - another name, another
# folder, another language - would be in no part, never run, and nothing
# would say so. So `--check-shards <n>` (CI's first job) fails on any file
# under tests/ that is not a part's file, not a helper (in tests/lib/ or
# tests/fixtures/, and not named like a test), and not named below - a
# folder by its trailing slash - with how it does run.
_SUITE_NOT_SHARDED='
run.sh                 the runner
shard-times.txt        the seconds the parts are balanced by
claude-idle.test.py    run by claude-idle.test.sh
claude-idle-native.py  opt-in, by hand: a real installed Claude (see its header)
http-server.test.mjs   run by http-server.test.sh, and by the CI dashboard job
pulls-media.test.mjs   run by pulls-media.test.sh (the Pull requests visuals and checks)
bots.test.mjs          run by bots.test.sh
docker-keep.smoke.sh   opt-in, by hand: a real docker daemon (see its header)
live/                  opt-in, by hand: live providers
manual/                by hand (docs/sandboxes.md)
'
_suite_not_sharded() { # <path under tests/> -> 0 when _SUITE_NOT_SHARDED names it or a folder it is in
  local p rest
  while read -r p rest; do
    case "$p" in
      '') ;;
      */) [[ "$1" == "$p"* ]] && return 0 ;;
      *) [ "$1" = "$p" ] && return 0 ;;
    esac
  done <<<"$_SUITE_NOT_SHARDED"
  return 1
}
_suite_check_shards() { # <n> -> 0 when the n parts are the whole suite, each file once, and every other test file says how it runs
  local n="$1" i part parts="" rc=0 f rel found
  # each part exactly as a shard job takes it (`--shard i/n`), so the parts
  # checked are the parts run
  for i in $(seq 1 "$n"); do
    part="$(bash "$CEL_ROOT/tests/run.sh" --shard "$i/$n" --list)" || rc=1
    printf 'shard %s/%s:\n' "$i" "$n"
    [ -z "$part" ] || { sed 's/^/  /' <<<"$part"; parts+="$part"$'\n'; }
  done
  found="$(printf '%s' "$parts" | LC_ALL=C sort | uniq -d)"
  [ -z "$found" ] || { printf 'in more than one shard:\n%s\n' "$found"; rc=1; }
  if ! found="$(diff <(printf '%s\n' "${FILES[@]##*/}" | LC_ALL=C sort) <(printf '%s' "$parts" | LC_ALL=C sort))"; then
    printf 'the shards are not the whole suite (< in none, > not a test file):\n%s\n' "$found"; rc=1
  fi
  while IFS= read -r -d '' f; do
    rel="${f#"$CEL_ROOT/tests/"}"
    case "$rel" in */*) ;; *.test.sh) continue ;; esac
    case "$rel" in
      lib/*|fixtures/*)
        case "${rel##*/}" in *.test.*|*_test.*|test_*|*.spec.*|*.smoke.*) ;; *) continue ;; esac ;;
    esac
    _suite_not_sharded "$rel" && continue
    printf 'tests/%s is in no shard: name it tests/<name>.test.sh, or say how it runs in tests/run.sh (_SUITE_NOT_SHARDED)\n' "$rel"
    rc=1
  done < <(find "$CEL_ROOT/tests" -name __pycache__ -prune -o ! -type d -print0 | LC_ALL=C sort -z)
  [ "$rc" -ne 0 ] || printf '%s files, each in exactly one of %s shards; every other file under tests/ says how it runs\n' \
    "${#FILES[@]}" "$n"
  return "$rc"
}

# A TEST CAN NEED SOMETHING BUILT BEFORE IT RUNS: CI builds the sandbox image
# only in the shard that uses it (.github/workflows/ci.yml). A test reaches
# such a file directly or through a helper that does, at any depth, so
# `--using <file>` keeps the files that name it, or name any helper under
# tests/ (a file that is not tests/*.test.sh) that reaches it. By name: a
# file that merely mentions one is kept too, which costs a build, never a
# test without what it needs.
_suite_using() { # <path> - the basenames that reach it: its own, then every helper's that does, one per line
  local target="$1" f grown=1
  local -a helpers=() pats=(-e "${1##*/}")
  local -A held=([$target]=1)
  while IFS= read -r -d '' f; do
    [[ "$f" == "$CEL_ROOT/tests/"*.test.sh && "${f%/*}" == "$CEL_ROOT/tests" ]] || helpers+=("$f")
  done < <(find "$CEL_ROOT/tests" -name __pycache__ -prune -o ! -type d -print0)
  while [ "$grown" -eq 1 ]; do
    grown=0
    for f in "${helpers[@]}"; do
      [ -z "${held[$f]:-}" ] && grep -qF "${pats[@]}" "$f" 2>/dev/null || continue
      held[$f]=1; pats+=(-e "${f##*/}"); grown=1
    done
  done
  printf '%s\n' "${pats[@]}" | grep -vx -- -e
}

FILES=()
for f in "$CEL_ROOT"/tests/*.test.sh; do [ -f "$f" ] && FILES+=("$f"); done
if [ "$SHARD_N" -gt 0 ]; then
  _suite_part=" $(_suite_shard_of "$SHARD_N" "${FILES[@]##*/}" | awk -F'\t' -v i="$SHARD_I" '$1 == i { printf "%s ", $2 }')"
  _suite_kept=()
  for f in "${FILES[@]}"; do
    case "$_suite_part" in *" ${f##*/} "*) _suite_kept+=("$f") ;; esac
  done
  FILES=("${_suite_kept[@]}")
  unset _suite_part _suite_kept
  # a part that runs nothing would pass while testing nothing
  if [ "${#FILES[@]}" -eq 0 ]; then
    echo "shard $SHARD_I/$SHARD_N holds no test file" >&2; exit 1
  fi
fi
if [ -n "$FILE_FILTER" ]; then
  _suite_kept=()
  for f in "${FILES[@]}"; do [ "${f##*/}" = "$FILE_FILTER" ] && _suite_kept+=("$f"); done
  FILES=("${_suite_kept[@]}")
  unset _suite_kept
  if [ "${#FILES[@]}" -eq 0 ]; then
    if [ "$SHARD_N" -gt 0 ]; then
      echo "no test file named $FILE_FILTER in shard $SHARD_I/$SHARD_N" >&2
    else
      echo "no test file named $FILE_FILTER in tests/" >&2
    fi
    exit 1
  fi
fi
if [ -n "$USING" ]; then
  case "$USING" in /*) ;; *) USING="$CEL_ROOT/$USING" ;; esac
  [ -f "$USING" ] || { echo "--using takes a file in this checkout, not '$USING'" >&2; exit 2; }
  _suite_pats=()
  while IFS= read -r _suite_n; do _suite_pats+=(-e "$_suite_n"); done < <(_suite_using "$USING")
  _suite_kept=()
  for f in "${FILES[@]}"; do grep -qF "${_suite_pats[@]}" "$f" && _suite_kept+=("$f"); done
  FILES=("${_suite_kept[@]}")
  unset _suite_pats _suite_n _suite_kept
  # a run that runs nothing would pass while testing nothing; a list says so by being empty
  if [ "${#FILES[@]}" -eq 0 ] && [ "$LIST_ONLY" -eq 0 ]; then
    echo "no test file in this run uses ${USING#"$CEL_ROOT/"}" >&2; exit 1
  fi
fi
if [ "$CHECK_N" -gt 0 ]; then
  if [ "$SHARD_N" -gt 0 ] || [ -n "$FILE_FILTER$FILTER$USING" ]; then
    echo "--check-shards checks the whole suite: it takes no --shard, --using or filter" >&2; exit 2
  fi
  _suite_check_shards "$CHECK_N"; exit
fi
# --list answers before the lock: it starts nothing for the box to queue on
if [ "$LIST_ONLY" -eq 1 ]; then
  [ "${#FILES[@]}" -eq 0 ] || printf '%s\n' "${FILES[@]##*/}"
  exit 0
fi
# LONGEST FIRST: the slowest file tests/shard-times.txt names starts at once,
# not last with nothing left to run beside it. Names break ties, so with no
# times the order is the files' own. Read here, before the lock is taken.
_SUITE_BY_TIME="$(_suite_shard_of 1 "${FILES[@]##*/}" | cut -f2)"

# ONE SUITE AT A TIME ON THIS BOX. Concurrent suites (each forking yq, node and
# bun hundreds of times) overload a shared box until every one of them crawls
# past its timeout. The worker cap bounds how many workers EXIST, not how many
# gates RUN, so a suite queues here instead, and says so rather than looking hung.
#
# The path is one function so a test can point it at a fixture. It is resolved
# before TMPDIR is replaced below, so the fallback names the real temporary
# directory rather than this run's private one - a lock nobody else can find
# is not a lock.
suite_lock_path() {
  if [ -n "${CEL_SUITE_LOCK:-}" ]; then printf '%s' "$CEL_SUITE_LOCK"; return 0; fi
  if [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -d "${XDG_RUNTIME_DIR}" ]; then
    printf '%s/cel-suite.lock' "$XDG_RUNTIME_DIR"; return 0
  fi
  printf '%s/cel-suite-%s.lock' "${TMPDIR:-/tmp}" "${UID:-0}"
}

# The lock is held by an open descriptor, so it is released by process exit:
# a killed suite frees it, with no stale-lock handling and no PID file for
# somebody to clean up afterwards. A FILTERED RUN STILL QUEUES - a filter can
# still be most of the suite, and "it's only a few tests" is what everyone says
# while the load climbs.
#
# AND IT IS HELD BY EVERY CHILD THAT INHERITS THE DESCRIPTOR. flock lives on the
# open file description, not on the process, so a background process started
# under this runner would hold the lock long after the runner is gone. bash
# cannot mark a descriptor close-on-exec (`exec {fd}>` sets it only for the exec
# that never comes when the child is a fork), so - like lock_spawn in
# lib/registry.sh - the descriptor is closed in the forked child before exec.
# This runner is zero-dependency by design and does not source the libraries it
# tests, so it carries the same helper rather than importing it. Every child goes
# through it - including the two shells that run before any test, which source
# each file to check it and to list its test functions.
SUITE_LOCK_FD=""
_suite_spawn() ( # <fd> <cmd> [args...] - lock_spawn, inlined
  local _fd="$1"; shift
  [ -n "$_fd" ] && exec {_fd}>&-
  exec "$@"
)
# WHO IS IN FRONT IS THE KERNEL'S ANSWER (lib/common.sh suite_lock_live_holder),
# not the lock file's first line: that is only what the last runner wrote, and
# a tool that takes the lock with `flock <lockfile> <cmd>` writes nothing, so
# the file can name a pid long gone. Asked in a child that sources
# lib/common.sh - this runner's own shell still sources nothing it tests - with
# the lock descriptor closed. -> "<pid>\t<comm>\t<start HH:MM>\t<cwd>", or
# nothing when the kernel names nobody this user can see.
#
# AND IT IS BOUNDED. fuser, a walk of /proc/*/fd and readlink of a cwd can each
# block on a wedged NFS or FUSE mount, and a waiter stuck in the lookup never
# calls flock again - it could not take a lock that had been freed. So the
# child gets CEL_SUITE_HOLDER_LOOKUP seconds (default 3) in a session of its
# own, and on expiry its whole group is killed (`setsid timeout`, as each test
# is) and the waiting line falls back to the file. Without setsid or timeout
# there is no bound to give it, and no lookup.
_suite_live_holder() { # <lock-path>
  [ -r "$CEL_ROOT/lib/common.sh" ] || return 0
  command -v setsid >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1 || return 0
  local bound="${CEL_SUITE_HOLDER_LOOKUP:-3}"
  case "$bound" in ''|*[!0-9]*|0) bound=3 ;; esac
  _suite_spawn "$SUITE_LOCK_FD" setsid -w timeout -k 1 "$bound" bash -c '
    . "$1" >/dev/null 2>&1 || exit 0
    h="$(suite_lock_live_holder "$2")" || exit 0
    pid="${h%% *}"; start="${h#* }"; comm=""; btime=""; at="?"
    { IFS= read -r comm < "/proc/$pid/comm"; } 2>/dev/null
    { while read -r k v; do [ "$k" = btime ] && { btime="$v"; break; }; done < /proc/stat; } 2>/dev/null
    clk="$(getconf CLK_TCK 2>/dev/null)"; [[ "$clk" =~ ^[1-9][0-9]*$ ]] || clk=100
    [[ "$btime" =~ ^[0-9]+$ ]] && at="$(date -d "@$(( btime + start / clk ))" +%H:%M 2>/dev/null)"
    printf "%s\t%s\t%s\t%s\n" "$pid" "${comm:-?}" "${at:-?}" "$(readlink "/proc/$pid/cwd" 2>/dev/null)"
  ' _ "$CEL_ROOT/lib/common.sh" "$1" 2>/dev/null || true
}
# "pid <pid> (<comm>) since <time>\t<cwd>" for the waiting lines: the live
# holder; when it is the runner the file names, the file's own time and
# directory (when it took the lock, not when it began queueing). Fails when the
# kernel names nobody.
_suite_holder_says() { # <lock-path> <file-pid> <file-since> <file-cwd>
  local live lpid comm at lcwd
  live="$(_suite_live_holder "$1")"
  [ -n "$live" ] || return 1
  IFS=$'\t' read -r lpid comm at lcwd <<<"$live"
  if [ "$lpid" = "$2" ]; then at="$3"; lcwd="$4"; fi
  printf 'pid %s (%s) since %s\t%s' "$lpid" "$comm" "$at" "$lcwd"
}
_suite_lock_take() {
  local path; path="$(suite_lock_path)"
  # --no-lock means the whole run stays out of the queue, nested gates
  # included: a test that runs cel-verify runs a gate, which would otherwise
  # queue on the box lock from inside a run that chose not to.
  if [ "$NO_LOCK" -eq 1 ]; then export CEL_SUITE_LOCK_HELD=1; return 0; fi
  [ "$path" = none ] && return 0
  # RE-ENTRANT BY INHERITANCE. A test that runs cel-verify runs a gate - a
  # whole second suite, started
  # from inside a suite that is already holding this lock. Where both resolve
  # the same path (CI: no XDG_RUNTIME_DIR) queueing would deadlock. A process
  # started under a held lock is ALREADY INSIDE IT and must not queue; the
  # holder says so in the environment, which children inherit for free.
  [ -n "${CEL_SUITE_LOCK_HELD:-}" ] && return 0
  command -v flock >/dev/null 2>&1 || return 0
  mkdir -p "$(dirname "$path")" 2>/dev/null || true
  exec {SUITE_LOCK_FD}>>"$path" || { SUITE_LOCK_FD=""; return 0; }
  if ! flock -n "$SUITE_LOCK_FD"; then
    # Who is in front, so the waiting line can name what to go and look at
    # instead of leaving an operator to guess which of sixteen sessions it is.
    # The file's first line (what a runner writes after it acquires) is only
    # the fallback when the kernel names nobody.
    local held pid since cwd says
    held="$(sed -n 1p "$path" 2>/dev/null || true)"
    pid="${held%% *}"
    since="$(printf '%s\n' "$held" | awk '{print $2}')"
    cwd="$(printf '%s\n' "$held" | cut -s -d' ' -f3-)"
    if says="$(_suite_holder_says "$path" "$pid" "$since" "$cwd")"; then
      printf 'waiting for the suite lock (held by %s) \xe2\x80\xa6\n' "${says%%$'\t'*}"
    else
      printf 'waiting for the suite lock (held by pid %s since %s) \xe2\x80\xa6\n' "$pid" "$since"
    fi
    # A WAIT THAT HAS BECOME A PROBLEM SAYS SO, ONCE. The notice above scrolls
    # away and a long queue then looks like a hung gate, so a wait past
    # CEL_SUITE_WAIT_WARN repeats itself with the holder's directory, asked
    # again (the holder may have changed). If the kernel names nobody and the
    # recorded pid is gone, the lock is held by something that merely inherited
    # the descriptor, which is a different problem with a different fix and
    # must not read as "somebody is running tests".
    local t0 warned=0 warn="${CEL_SUITE_WAIT_WARN:-120}"
    t0="$(date +%s)"
    until flock -w 1 "$SUITE_LOCK_FD"; do
      [ "$warned" -eq 0 ] || continue
      [ "$(( $(date +%s) - t0 ))" -ge "$warn" ] || continue
      warned=1
      if says="$(_suite_holder_says "$path" "$pid" "$since" "$cwd")"; then
        printf 'still waiting for the suite lock - held by %s (%s)\n' "${says%%$'\t'*}" "${says#*$'\t'}"
      elif [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        printf 'still waiting for the suite lock - held by pid %s since %s (%s)\n' "$pid" "$since" "$cwd"
      else
        printf 'still waiting for the suite lock - held by a dead pid %s - the lock leaked; see cel doctor\n' "$pid"
      fi
    done
    printf 'suite lock acquired after %ss\n' "$(( $(date +%s) - t0 ))"
  fi
  # pid, start time and CWD: with many agent sessions on the box a pid alone
  # does not say which of them is in front of you.
  printf '%s %s %s\n' "$$" "$(date +%H:%M)" "$PWD" > "$path"
  _suite_holder_write "$path.holder"
  # The path as well as the fact: a child that resolved it differently (a
  # different TMPDIR, say) would otherwise queue on a second lock nobody holds.
  export CEL_SUITE_LOCK="$path" CEL_SUITE_LOCK_HELD=1
}

# THE HOLDER RECORD: who holds the lock, in a private file beside it - pid and
# its kernel start time (so a later process given the same pid is not taken
# for this run), the caller's mailbox and workspace, the checkout's top level,
# the files asked for and when. The steward reads it to name the holder and
# tell it; it is written whole (temporary file, then rename) so a reader never
# sees half of one, and removed on exit. One a killed run leaves behind names a
# pid/start that the lock's current holder does not have, and is ignored.
SUITE_HOLDER=""
_suite_holder_write() { # <record-path>
  local rec="$1" stat top files="${FILE_FILTER:-all}" v
  local -a f
  { IFS= read -r stat < "/proc/$$/stat"; } 2>/dev/null || stat=""
  read -r -a f <<< "${stat##*) }"
  top="$(_suite_spawn "$SUITE_LOCK_FD" git -C "$PWD" rev-parse --show-toplevel 2>/dev/null)" || top=""
  [ -n "$top" ] || top="$PWD"
  [ -z "$FILTER" ] || files="$files matching $FILTER"
  v="pid=$$
start=${f[19]:-}
agent=${_suite_caller_me//$'\n'/ }
workspace=${_suite_caller_ws//$'\n'/ }
worktree=${top//$'\n'/ }
files=${files//$'\n'/ }
since=$(date +%s)"
  ( umask 077 && printf '%s\n' "$v" > "$rec.$$" ) 2>/dev/null && mv -f -- "$rec.$$" "$rec" 2>/dev/null \
    || { rm -f -- "$rec.$$" 2>/dev/null; return 0; }
  SUITE_HOLDER="$rec"
  trap '_suite_holder_drop' EXIT
}
_suite_holder_drop() { # removes the record only while it is still this run's
  [ -n "$SUITE_HOLDER" ] || return 0
  local first=""
  { IFS= read -r first < "$SUITE_HOLDER"; } 2>/dev/null || return 0
  [ "$first" = "pid=$$" ] && rm -f -- "$SUITE_HOLDER"
  return 0
}
# THE NETWORK MARKER, READ AT RUN START. A test that really needs the network opts in by
# name and names the hosts it may reach, in its own file (CONTRIBUTING.md):
#   # network: <test> <host>[,<host>...] <reason>
# A host is a DNS name with a dot in it, or a dotted IPv4 address. A marker that names no
# host is refused here, before the suite lock is taken and before any test runs, and the
# refusal names the file and the test.
_SUITE_HOSTS_RE='^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+(,[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+)*$'
_suite_optin() { # <file> <test> -> prints the hosts the file names for the test, comma-separated; 1 when it does not opt the test in
  local line
  line="$(grep -m1 -E "^# network: $2 " "$1" 2>/dev/null)" || return 1
  line="${line#"# network: $2 "}"
  printf '%s\n' "${line%%[[:space:]]*}"
}
_suite_check_markers() { # -> 0 when every marker under tests/ names its hosts; else says which, and returns 1
  local f hit ln text test rest host bad=0
  for f in "$CEL_ROOT"/tests/*.sh; do
    while IFS= read -r hit; do
      ln="${hit%%:*}"; text="${hit#*:}"
      test="${text#"# network: "}"; test="${test%%[[:space:]]*}"
      rest="${text#"# network: $test"}"; rest="${rest# }"; host="${rest%%[[:space:]]*}"
      [[ "$host" =~ $_SUITE_HOSTS_RE ]] && continue
      printf 'tests/run.sh: tests/%s line %s: the # network: marker for %s names no host (write # network: %s <host>[,<host>...] <reason>). No test ran.\n' "${f##*/}" "$ln" "$test" "$test" >&2
      bad=1
    done < <(grep -nE '^# network:' "$f" 2>/dev/null)
  done
  return "$bad"
}
_suite_check_markers || exit 2

_suite_lock_take

# Put every fixture under one per-run directory and remove it on exit or
# interruption. Individual tests can fail before their own cleanup; retaining
# whole temporary Git repositories across runs would exhaust temporary storage.
export TMPDIR="$(mktemp -d "${TMPDIR:-/tmp}/cel-tests.XXXXXX")"
# NO FIXTURE WRITES THE OPERATOR'S CLAUDE CODE CONFIG. A Claude lane launch
# records folder trust in ${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json (lib/run.sh);
# a test launch must land in this run's directory, never the real file.
export CLAUDE_CONFIG_DIR="$TMPDIR/claude-config"

# NO TEST REACHES A LIVE AGENT HOST. A fixture that missed one fake once ran
# the box's own rex: a gate started eight real agents (team members, with
# their cwd in this run's directory) on the live Rex server. Three nets, each
# enough on its own for an ordinary call:
#   - CEL_SUITE_FENCE names this run's directory. lib/common.sh
#     cel_suite_fence, called by the shared Rex, Herdr and agent-start helpers,
#     refuses any rex, herdr or workspace manager that is not a test's fake (a
#     file under this directory or tests/; a link to the box's binary is the
#     box's binary).
#   - First on PATH, a sentinel for each of those programs, for sudo and for
#     each agent runtime, so a bare call that bypasses the helpers is refused
#     too. A host (rex, herdr, its workspace manager) or sudo refuses, says so
#     and records the call (sudo: a test once reached the box's passwordless
#     sudo and removed its live watchdog units). A runtime (claude, pi, omp,
#     opencode, codex, agy) is as absent as
#     on a box without it - CI's case: it says so and exits 127, and nothing
#     real runs (a test that needs one gives it a fake).
#   - No client finds a live server: XDG_RUNTIME_DIR (where rex finds
#     rex/server.sock and systemctl --user the user manager's bus) and
#     REX_RUNTIME_DIR are this run's own and DBUS_SESSION_BUS_ADDRESS is gone,
#     and herdr's socket is no longer linked into a test's config home.
# Every refused host call lands in .fence-hits and fails its test and the run.
export CEL_SUITE_FENCE="$(cd "$TMPDIR" && pwd -P)"
_SUITE_FENCE_HITS="$CEL_SUITE_FENCE/.fence-hits"
mkdir -p "$CEL_SUITE_FENCE/.fence-bin/.run"
chmod 700 "$CEL_SUITE_FENCE/.fence-bin/.run"
for _b in rex herdr herdr-workspace-manager sudo; do
  cat > "$CEL_SUITE_FENCE/.fence-bin/$_b" <<EOF
#!/bin/sh
# tests/run.sh: the suite fence's sentinel for $_b, a live agent host or sudo
printf 'cel test fence: refused $_b %s - this test reached the real program; give it a fake (a shell function, or a file under its own temporary directory)\n' "\$*" >&2
printf '%s\t$_b\t%s\n' "\${CEL_SUITE_TEST:-?}" "\$*" >> '$_SUITE_FENCE_HITS'
exit 97
EOF
done
for _b in claude pi omp opencode codex agy; do
  cat > "$CEL_SUITE_FENCE/.fence-bin/$_b" <<EOF
#!/bin/sh
# tests/run.sh: the suite fence's sentinel for $_b, an agent runtime
printf 'cel test fence: $_b is not run under the test suite (as if not installed)\n' >&2
exit 127
EOF
done
chmod 755 "$CEL_SUITE_FENCE"/.fence-bin/*
unset _b
export PATH="$CEL_SUITE_FENCE/.fence-bin:$PATH"
export XDG_RUNTIME_DIR="$CEL_SUITE_FENCE/.fence-bin/.run" REX_RUNTIME_DIR="$CEL_SUITE_FENCE/.fence-bin/.run/rex"
unset DBUS_SESSION_BUS_ADDRESS

# NO TEST READS OR WRITES THE BOX'S OWN STATE. The libraries keep AFK, inbox,
# registry, gc and reviewer records, caches and config under the XDG base
# directories (${XDG_DATA_HOME:-~/.local/share}/cel and its siblings); read
# from the real ones, a box with AFK on failed release tests that CI passed.
# So every test gets its own four XDG homes, fresh per test; a test that sets
# one itself still wins. HOME is the test's own scratch directory as well
# (_suite_home below): the real one holds the owner's logins, so only the git
# identity, the Rust toolchain's homes and the Chrome lookup come from it.
#
# The tools the tests run also find things through XDG, and stay where they
# were: mise (behind the node and bun shims) keeps its installs and config
# there, so its directories are pinned to the real ones. herdr's socket is
# not among them (see the fence above).
_suite_real_config="${XDG_CONFIG_HOME:-$HOME/.config}"
# The Rust step (below) builds into the box's real build cache and takes the
# box's real build slot, so both are read before the XDG homes are replaced.
_suite_real_data="${XDG_DATA_HOME:-$HOME/.local/share}"
_suite_real_cache="${XDG_CACHE_HOME:-$HOME/.cache}"
# The real home, and what of it the children get. The git identity is read here,
# before XDG is replaced below: git reads its global config through XDG too.
_suite_real_home="${HOME:-}"
_suite_name="$(git config --global --get user.name 2>/dev/null || true)"
_suite_mail="$(git config --global --get user.email 2>/dev/null || true)"
_suite_branch="$(git config --global --get init.defaultBranch 2>/dev/null || true)"
_suite_cargo_home="${CARGO_HOME:-$_suite_real_home/.cargo}"
_suite_rustup_home="${RUSTUP_HOME:-$_suite_real_home/.rustup}"
export MISE_DATA_DIR="${MISE_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/mise}"
export MISE_CONFIG_DIR="${MISE_CONFIG_DIR:-$_suite_real_config/mise}"
export MISE_CACHE_DIR="${MISE_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/mise}"
export MISE_STATE_DIR="${MISE_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/mise}"
_suite_xdg() { # <dir> - this process's four XDG homes, under <dir>
  export XDG_DATA_HOME="$1/data" XDG_CONFIG_HOME="$1/config" \
         XDG_CACHE_HOME="$1/cache" XDG_STATE_HOME="$1/state"
}
# The run's own set, for the shells that source each file before any test.
_suite_xdg "$TMPDIR/xdg/run"

# THE PROVIDER URL SEAMS POINT AT A DEAD LOOPBACK PORT. A library reads each of these
# from the environment and would otherwise call the real provider. Each is set here
# to port 9 on this machine: a call fails at once, and a test that wants a stub sets
# its own value. tests/suite-isolation.test.sh checks the list.
_SUITE_DEAD_URL=http://127.0.0.1:9
export CEL_SUB_ANTHROPIC_URL="$_SUITE_DEAD_URL/api/oauth/usage" \
  CEL_SUB_CODEX_URL="$_SUITE_DEAD_URL/backend-api/wham/usage" \
  CEL_SUB_OPENCODE_URL="$_SUITE_DEAD_URL/zen/go/v1/usage" \
  CEL_CPA_GATEWAY_URL="$_SUITE_DEAD_URL" CEL_EFFECTS_REGISTRY="$_SUITE_DEAD_URL/r" \
  CEL_WATCHDOG_REPO_URL="$_SUITE_DEAD_URL/celestial.git" DAYTONA_API_URL="$_SUITE_DEAD_URL/api" \
  DAYTONA_V2_API_URL="$_SUITE_DEAD_URL" \
  ANTHROPIC_BASE_URL="$_SUITE_DEAD_URL" OPENAI_BASE_URL="$_SUITE_DEAD_URL/v1"

# THE SCRATCH HOME. Every test has a HOME of its own, under this run's directory, so
# a tool that writes under ~ (a config, a cache, a dotfile) leaves nothing for the
# next test and touches nothing of the owner's. Three things come from the real
# home, and no more: the git identity (user.name and user.email, and the default
# branch name, copied into a git config of the test's own that GIT_CONFIG_GLOBAL
# names - nothing else of the real global config reaches a test); the Rust
# toolchain (CARGO_HOME and RUSTUP_HOME stay the real ones: a rustup proxy reads
# them from HOME); and the headless Chrome that tests/lib/dash-browser.mjs finds
# under CEL_TEST_TOOLS_HOME, the real home. mise is pinned above.
export CEL_TEST_TOOLS_HOME="$_suite_real_home"
_suite_home() { # <dir> - this process's HOME is <dir>, a scratch directory of this run's
  mkdir -p "$1"
  local g="$1/git-identity.config"
  : > "$g"
  [ -z "$_suite_name" ] || git config --file "$g" user.name "$_suite_name"
  [ -z "$_suite_mail" ] || git config --file "$g" user.email "$_suite_mail"
  [ -z "$_suite_branch" ] || git config --file "$g" init.defaultBranch "$_suite_branch"
  # no fixture repo runs background maintenance: git 2.56 detaches a repack after a commit or a fetch, and it
  # deletes packs under a `git clone <path>` of the same repo (b175, b181)
  git config --file "$g" maintenance.auto false; git config --file "$g" gc.auto 0
  export HOME="$1" GIT_CONFIG_GLOBAL="$g" CARGO_HOME="$_suite_cargo_home" RUSTUP_HOME="$_suite_rustup_home"
}

# THE NETWORK FENCE: THE PROXY. A test reaches no host through a client that honours the
# proxy variables. Every test, and the file-level shell that sources it, runs with those
# variables pointing at a dead port (127.0.0.1:9): curl, python's urllib, bun's fetch, node's
# fetch (NODE_USE_ENV_PROXY is set) and the cel commands that use them send their requests
# there, and the connection fails at once. tests/suite-isolation.test.sh proves each client
# goes to the proxy, with a listener the test owns standing in for it.
#
# WHAT THIS DOES NOT FENCE (CONTRIBUTING.md): a client that ignores the proxy variables, a
# raw socket, and any path that never reads them. Loopback stays open: a box service on
# 127.0.0.1 (the model gateway, the dashboard) is reachable from a test. The real home is not
# hidden: a test that reads an absolute path into it reads it. A kernel-enforced fence was
# tried and is not used. A systemd scope with an IP filter (IPAddressDeny) is not enforced by
# a user manager without the BPF capability, which this box's is not, so it claimed a fence
# it did not give. A bubblewrap namespace is AppArmor-confined on this box and cannot read
# the runner's /proc, so the suite's ancestry checks fail closed.
#
# A TEST THAT REALLY NEEDS THE NETWORK opts in by name and names its hosts: one line of its
# own file, `# network: <test> <host>[,<host>...] <reason>`, read at run start (above). Its
# named hosts go into NO_PROXY, exactly by name, so those clients reach them directly and no
# other host; it keeps the dead proxy for everything else. Its named hosts must resolve, or
# the test fails and does not run.
_suite_proxy_env() { # <named hosts, comma-separated; empty for a test that did not opt in>
  local v np="localhost,127.0.0.1,127.0.0.2,127.0.0.3,0.0.0.0,::1,127.0.0.0/8"
  for v in http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY no_proxy NO_PROXY NODE_USE_ENV_PROXY; do unset "$v"; done
  [ -z "$1" ] || np="$np,$1"
  export http_proxy="$_SUITE_DEAD_URL" https_proxy="$_SUITE_DEAD_URL" all_proxy="$_SUITE_DEAD_URL" \
    HTTP_PROXY="$_SUITE_DEAD_URL" HTTPS_PROXY="$_SUITE_DEAD_URL" ALL_PROXY="$_SUITE_DEAD_URL" \
    no_proxy="$np" NO_PROXY="$np" NODE_USE_ENV_PROXY=1
}
# WHAT A TEST'S PROCESS GETS: its own scratch HOME, the proxy variables, and, when it opted
# in, its named hosts in CEL_SUITE_OPTIN_HOSTS (unset otherwise).
_suite_child_env() { # <home dir> <named hosts, comma-separated; empty for a test that did not opt in>
  _suite_home "$1"
  if [ -n "$2" ]; then export CEL_SUITE_OPTIN_HOSTS="$2"; else unset CEL_SUITE_OPTIN_HOSTS; fi
  _suite_proxy_env "$2"
}
# THE NAMED HOSTS MUST RESOLVE: a name that does not cannot be reached, so the test fails
# with the name in its output and does not run.
_suite_resolve_hosts() { # <test> <named hosts, comma-separated> -> 1 and a message when one does not resolve
  local test="$1" h
  local -a names=()
  IFS=, read -r -a names <<< "$2"
  for h in "${names[@]}"; do
    getent ahosts "$h" >/dev/null 2>&1 || { printf '%s: the named host %s does not resolve (its # network: marker; CONTRIBUTING.md); the test did not run\n' "$test" "$h"; return 1; }
  done
}
printf 'test fence: PROXY. Clients that honour the proxy variables (curl, python, bun, node with NODE_USE_ENV_PROXY, the cel commands) go to a dead port; a test that names hosts reaches those hosts directly. NOT fenced: a client that ignores the variables, raw sockets, the box loopback, and the real home read by absolute path (CONTRIBUTING.md). Provider keys removed; provider seams on loopback; a scratch HOME per test\n' >&2
# AND EVERY PROCESS A TEST STARTED GOES WITH IT. A killed suite otherwise leaks
# test servers that keep the descriptors they inherited (a delegation ledger
# lock, for one) and block the fleet. So each test runs in its own process group
# and the group is killed when the test ends, whether it ended by passing,
# failing, or this runner being killed.
CURRENT_GROUP=""
_kill_current_group() {
  [ -n "$CURRENT_GROUP" ] || return 0
  kill -TERM -- "-$CURRENT_GROUP" 2>/dev/null
  CURRENT_GROUP=""
  return 0
}

# AND EVERY PROCESS THAT ESCAPED ITS GROUP. Some tests (`last-words`, the
# dashboard's) start long-lived processes with setsid, which the group kill
# above cannot reach. Two handles find them. The environment: each test runs
# with its own CEL_SUITE_TEST_ID - this run's directory plus the test's
# number, so no other suite on the box (a --no-lock run, a gate a test starts)
# ever holds the same one - and every process started in this run carries
# CEL_SUITE_FENCE, so what outlives its test is killed when the test ends,
# and what outlives the run when the run ends, wherever its cwd is. The
# CWD (lib/memory.sh makes the same argument for measuring a worker): anything
# still sitting in this run's private TMPDIR was started by this run and has
# nothing left to do, because its directory is about to go.
_kill_env_strays() { # <NAME=value> - every process whose environment holds it exactly
  local f pid
  local -a found=()
  # Listed whole before any kill: grep itself carries the run's environment.
  mapfile -d '' -t found < <(grep -lZzxF -- "$1" /proc/[0-9]*/environ 2>/dev/null)
  for f in "${found[@]}"; do
    pid="${f#/proc/}"; pid="${pid%/environ}"
    [ "$pid" = "$$" ] || [ "$pid" = "${BASHPID:-}" ] || kill -KILL "$pid" 2>/dev/null
  done
  return 0
}
_kill_tmpdir_strays() {
  case "${TMPDIR:-}" in */cel-tests.*) ;; *) return 0;; esac
  _kill_env_strays "CEL_SUITE_FENCE=$CEL_SUITE_FENCE"
  local link pid target
  for link in /proc/[0-9]*/cwd; do
    pid="${link#/proc/}"; pid="${pid%/cwd}"
    [ "$pid" = "$$" ] && continue
    target="$(readlink "$link" 2>/dev/null)" || continue
    case "$target" in "$TMPDIR"|"$TMPDIR"/*) kill -KILL "$pid" 2>/dev/null ;; esac
  done
  return 0
}
PRELUDE="set -e; source '$CEL_ROOT/tests/lib/assert.sh'"

# A TEST CANNOT HOLD THE BOX. One stuck test would otherwise hold the suite lock
# indefinitely. Each test has a wall limit (CEL_TEST_TIMEOUT seconds, generous by
# default - the slowest honest test is well under a minute) and on expiry its
# whole process group goes, servers included, and it is reported as a timeout
# naming the test.
TEST_TIMEOUT="${CEL_TEST_TIMEOUT:-120}"
case "$TEST_TIMEOUT" in ''|*[!0-9]*|0) TEST_TIMEOUT=120 ;; esac

# INDEPENDENT FILES RUN SIDE BY SIDE, to keep CI inside its job time limit.
# Every test already lives in its own process and its own mktemp fixture, so
# most files share nothing and can run at once; the few that do share something
# - a wall clock they measure, a box-wide process table they sweep - are listed
# in SERIAL_FILES with the reason, and run alone after the parallel pool has
# drained. CEL_TEST_JOBS=1 runs every file serially.
if [ -z "${CEL_TEST_JOBS:-}" ]; then
  CEL_TEST_JOBS="$(nproc 2>/dev/null || echo 2)"
  [ "$CEL_TEST_JOBS" -le 6 ] || CEL_TEST_JOBS=6
fi
case "$CEL_TEST_JOBS" in ''|*[!0-9]*|0) CEL_TEST_JOBS=1 ;; esac
#   suite-lock.test.sh - asserts wall-clock overlap of two suites; load from
#                        neighbours turns "did they queue" into noise
#   orphans.test.sh    - sweeps and counts processes box-wide
#   memory.test.sh     - measures process memory and trees box-wide
SERIAL_FILES=" suite-lock.test.sh orphans.test.sh memory.test.sh "

RESULTS="$TMPDIR/.results"; mkdir -p "$RESULTS"

# One file, its tests one after another, its report written to
# $RESULTS/<n>.out and its counts to <n>.count. The report is printed by the
# main shell, in file order, so a parallel run reads exactly like a serial one.
_run_file() { # <n> <file>
  local n="$1" f="$2" base t tout out rc limit_hit p=0 fl=0 k=0 optin=0 hosts=""
  local rep="$RESULTS/$n.out" src="$RESULTS/$n.src"
  base="$(basename "$f")"
  CURRENT_GROUP=""
  trap '_kill_current_group; exit 143' TERM INT
  : > "$rep"
  # NOTHING BEFORE THE TESTS IS WAITED ON WITHOUT END. The file is sourced
  # twice before any test runs - to check it, then to list its tests - in a
  # child whose output goes to a file, not a pipe: a process the file's top
  # level leaves running would hold a pipe open, and the runner with it, long
  # after that child is gone. A top level that never returns meets the same
  # wall limit as a test.
  if ! ( _suite_child_env "$TMPDIR/home/$n.src" ""; _suite_spawn "$SUITE_LOCK_FD" timeout -k 1 "$TEST_TIMEOUT" bash -c "$PRELUDE; source '$f'" ) > "$src" 2>&1; then
    printf '  \033[31mFAIL\033[0m %s (could not be sourced)\n%s\n' \
      "$base" "$(sed 's/^/       /' "$src")" >> "$rep"
    printf '0 1\n' > "$RESULTS/$n.count"; return 0
  fi
  local names
  ( _suite_child_env "$TMPDIR/home/$n.src" ""
    _suite_spawn "$SUITE_LOCK_FD" timeout -k 1 "$TEST_TIMEOUT" \
      bash -c "$PRELUDE; source '$f'; declare -F | awk '{print \$3}' | grep '^test_'" ) > "$src" 2>/dev/null
  names="$(cat "$src")"; rm -f "$src"
  if [ -z "$names" ]; then
    printf '  \033[31mFAIL\033[0m %s (defines no test_ functions)\n' "$base" >> "$rep"
    printf '0 1\n' > "$RESULTS/$n.count"; return 0
  fi
  for t in $names; do
    if [ -n "$FILTER" ]; then case "$t" in *"$FILTER"*) ;; *) continue;; esac; fi
    tout="$RESULTS/$n.test-output"
    limit_hit="$RESULTS/$n.limit"; rm -f "$limit_hit"
    k=$((k + 1))
    optin=0; hosts=""; hosts="$(_suite_optin "$f" "$t")" && optin=1
    local t0; t0="$(date +%s%N)"
    # THE LOCK DESCRIPTOR IS NOT THE TEST'S TO HOLD. Every child inherits it,
    # and this runner deliberately tolerates tests that leak a process (the
    # setsid servers the group-kill above exists for). A leaked process holding
    # the suite lock is worse than a leaked process: it blocks every gate on
    # the box until it dies, long after the run that produced it finished. So
    # the descriptor is closed on the way into each test.
    #
    # THE WALL LIMIT IS `timeout`, INSIDE THE TEST'S OWN SESSION. A separate
    # watchdog process would leave its `sleep` on PID 1 whenever the test
    # finished first. GNU timeout puts itself in its own process group (here:
    # the setsid group, already its own) and on expiry signals that whole group,
    # servers included, then KILLs it a second later. When the test ends first,
    # timeout exits with it: nothing is left behind because nothing else was
    # started.
    ( [ -n "$SUITE_LOCK_FD" ] && exec {SUITE_LOCK_FD}>&-
      # numbered, not named: a test's name in the path pushes a unix socket
      # address under it past the 108 bytes it can hold
      _suite_xdg "$TMPDIR/xdg/$n.$k"
      # THE NAMED HOSTS RESOLVE BEFORE THE TEST STARTS. One that does not resolve fails the
      # test here, with its name in the output, and the test does not run.
      if [ "$optin" = 1 ]; then _suite_resolve_hosts "$t" "$hosts" || exit 1; fi
      _suite_child_env "$TMPDIR/home/$n.$k" "$hosts"
      export CEL_SUITE_TEST="$base:$t" CEL_SUITE_TEST_ID="$CEL_SUITE_FENCE:$n.$k"
      # the times are this run's: a miniature suite a test starts would
      # append its fixture files to them, and to tests/shard-times.txt after
      unset CEL_TEST_TIMES
      exec setsid timeout -k 1 "$TEST_TIMEOUT" bash -c "$PRELUDE; source '$f'; $t" ) > "$tout" 2>&1 &
    CURRENT_GROUP=$!
    rc=0; wait "$CURRENT_GROUP" || rc=$?
    # 124: timed out on TERM; 137 from timeout itself: needed the KILL.
    case "$rc" in 124|137) : > "$limit_hit" ;; esac
    _kill_current_group
    _kill_env_strays "CEL_SUITE_TEST_ID=$CEL_SUITE_FENCE:$n.$k"
    if [ -n "${CEL_TEST_TIMES:-}" ]; then
      printf '%s %s %s\n' "$(( ($(date +%s%N) - t0) / 1000000 ))" "$base" "$t" >> "$CEL_TEST_TIMES"
    fi
    out="$(cat "$tout")"; rm -f "$tout"
    # A test the fence refused fails, whatever it asserted after.
    local hits=""
    hits="$(awk -F'\t' -v k="$base:$t" '$1 == k' "$_SUITE_FENCE_HITS" 2>/dev/null)" || hits=""
    if [ -n "$hits" ] && [ ! -e "$limit_hit" ]; then
      rc=97; out="${out:+$out$'\n'}the suite fence refused a real agent host or runtime:"$'\n'"$hits"
    fi
    if [ -e "$limit_hit" ]; then
      rm -f "$limit_hit"
      fl=$((fl+1))
      printf '  \033[31mFAIL\033[0m %s (timed out after %ss - its process group was killed; CEL_TEST_TIMEOUT)\n%s\n' \
        "$t" "$TEST_TIMEOUT" "$(printf '%s' "$out" | sed 's/^/       /')" >> "$rep"
    elif [ "$rc" -eq 0 ]; then
      p=$((p+1)); printf '  \033[32mok\033[0m   %s\n' "$t" >> "$rep"
    else
      fl=$((fl+1))
      printf '  \033[31mFAIL\033[0m %s\n%s\n' "$t" "$(printf '%s' "$out" | sed 's/^/       /')" >> "$rep"
    fi
  done
  printf '%s %s\n' "$p" "$fl" > "$RESULTS/$n.count"
}

RUNNERS=()
_kill_runners() {
  local r; for r in "${RUNNERS[@]:-}"; do [ -n "$r" ] && kill -TERM "$r" 2>/dev/null; done
  return 0
}
trap '_kill_runners; _kill_current_group; _kill_tmpdir_strays; rm -rf "$TMPDIR"; _suite_holder_drop' EXIT
trap '_kill_runners; _kill_current_group; _kill_tmpdir_strays; rm -rf "$TMPDIR"; _suite_holder_drop; exit 130' INT TERM

ORDER=()
# Parallel-safe files first (their pool starts at once), longest first; serial
# files after.
declare -A _suite_idx=()
for i in "${!FILES[@]}"; do _suite_idx[${FILES[$i]##*/}]="$i"; done
for b in $_SUITE_BY_TIME; do
  case "$SERIAL_FILES" in *" $b "*) ;; *) ORDER+=("${_suite_idx[$b]}") ;; esac
done
for i in "${!FILES[@]}"; do
  case "$SERIAL_FILES" in *" $(basename "${FILES[$i]}") "*) ORDER+=("$i") ;; esac
done

pass=0; fail=0

# THE GATE COVERS RUST (docs/runtime.md). The runtime is built for this
# checkout through `cel box build-slot` unless the box's `current` already is this
# commit - into the box's build cache, never into the box's runtime folders:
# the suite installs nothing. The verified binaries are copied into this run's
# directory and named by CEL_SUITE_RT_BIN (the `cel`; its siblings beside it),
# so a test can install them in its own XDG_DATA_HOME
# (tests/lib/rt-fixture.sh) and call a ported command through bin/cel as a
# user does. On an unfiltered, unsharded run cargo's own tests and the
# dependency fence follow, all of it counted as one more file. A shard leaves
# them to CI's Rust job, which runs both once, but still needs the runtime:
# without it a shard fails rather than notes it, because it is part of a gate.
_SUITE_RT_DIR="$TMPDIR/.rt-bin"
# The caller's own CARGO_TARGET_DIR when it set one (made absolute: cargo runs
# from rust/), else the cache `cel update` builds into. Nothing is read from a
# CEL_* variable: the caller cannot set one on a line that runs the suite.
# Every cargo run goes through lib/rt.sh's rt_cargo, in a child: that cache
# is shared with other checkouts, and only rt_cargo keeps another checkout's
# crates out of this one's build (and this one's out of `cel update`'s).
_SUITE_RT_TARGET="${CARGO_TARGET_DIR:-$_suite_real_cache/cel/target}"
case "$_SUITE_RT_TARGET" in /*) ;; *) _SUITE_RT_TARGET="$PWD/$_SUITE_RT_TARGET" ;; esac
# cargo's output is kept for the report, but a wait for the build slot is not
# held back with it: the slot's waiting lines (who holds it, at once and again
# within every minute) go to this run's own stderr through descriptor 3.
_suite_cargo() { # <head> <cargo args...> - from rust/, in the box's build slot
  local head="$1"; shift
  ( cd "$CEL_ROOT/rust" && XDG_DATA_HOME="$_suite_real_data" CEL_BUILD_SLOT_LABEL="test suite cargo" CEL_BUILD_COMMIT="$head" \
      CARGO_TARGET_DIR="$_SUITE_RT_TARGET" CEL_BUILD_SLOT_SAY_FD=3 \
      _suite_spawn "$SUITE_LOCK_FD" "$CEL_ROOT/bin/cel" box build-slot -- \
        bash -c '. "$1" && shift && rt_cargo "$@"' _ "$CEL_ROOT/lib/rt.sh" "$@" --locked --manifest-path Cargo.toml ) 3>&2 2>&1
}
_suite_rt_resolve() { # -> 0 with the binaries in $_SUITE_RT_DIR; the report on stdout
  local head src b
  # rustup installs with --no-modify-path, and an agent the steward restarted
  # starts without ~/.cargo/bin on its PATH (lib/rt.sh's rt_cargo looks there
  # too). The guard refuses a line that sets PATH for this script, so a run
  # that did not look here could not be given cargo at all.
  if [ -d "$HOME/.cargo/bin" ]; then case ":$PATH:" in *":$HOME/.cargo/bin:"*) ;; *) PATH="$HOME/.cargo/bin:$PATH" ;; esac; fi
  if ! command -v cargo >/dev/null 2>&1; then printf 'cargo not found: run cel setup\n'; return 1; fi
  head="$(git -C "$CEL_ROOT" rev-parse HEAD)" || return 1
  if [ "$(readlink "$_suite_real_data/cel/bin/current" 2>/dev/null)" = "$head" ] \
    && [ -x "$_suite_real_data/cel/bin/current/cel" ]; then
    src="$_suite_real_data/cel/bin/current"
  else
    _suite_cargo "$head" build --release --target x86_64-unknown-linux-musl || { printf 'cargo build failed\n'; return 1; }
    src="$_SUITE_RT_TARGET/x86_64-unknown-linux-musl/release"
  fi
  mkdir -p "$_SUITE_RT_DIR"
  for b in cel cel-watchdog cel-agent; do
    install -m 0755 "$src/$b" "$_SUITE_RT_DIR/$b" || { printf 'cannot copy %s/%s\n' "$src" "$b"; return 1; }
  done
  "$_SUITE_RT_DIR/cel" version --json | grep -qF "\"commit\":\"$head\"" || {
    printf '%s reports %s, not %s\n' "$src/cel" "$("$_SUITE_RT_DIR/cel" version --json)" "$head"
    rm -rf "$_SUITE_RT_DIR"; return 1
  }
}
_suite_rust() { # -> 0 when it passed; the report on stdout
  local head
  _suite_rt_resolve || return 1
  head="$(git -C "$CEL_ROOT" rev-parse HEAD)" || return 1
  _suite_cargo "$head" test || { printf 'cargo test failed\n'; return 1; }
  python3 "$CEL_ROOT/tools/rust/deny-deps.py" --manifest-path "$CEL_ROOT/rust/Cargo.toml" 2>&1
}
if [ -f "$CEL_ROOT/rust/Cargo.toml" ]; then
  if [ -z "$FILTER" ] && [ -z "$FILE_FILTER" ] && [ "$SHARD_N" -eq 0 ]; then
    if _suite_rust_out="$(_suite_rust)"; then
      pass=$((pass + 1)); printf '  \033[32mok\033[0m   rust: runtime build, cargo test --locked, dependency fence\n'
    else
      fail=$((fail + 1))
      printf '  \033[31mFAIL\033[0m rust: runtime build, cargo test --locked, dependency fence\n%s\n' \
        "$(printf '%s' "$_suite_rust_out" | tail -n 40 | sed 's/^/       /')"
    fi
  elif ! _suite_rust_out="$(_suite_rt_resolve)"; then
    if [ "$SHARD_N" -gt 0 ]; then
      fail=$((fail + 1))
      printf '  \033[31mFAIL\033[0m rust: runtime for shard %s/%s\n%s\n' "$SHARD_I" "$SHARD_N" \
        "$(printf '%s' "$_suite_rust_out" | tail -n 40 | sed 's/^/       /')"
    else
      # a filtered run says why a test that needs the runtime cannot have it
      printf '  note: no runtime for tests/lib/rt-fixture.sh: %s\n' "$(printf '%s' "$_suite_rust_out" | tail -n 1)"
    fi
  fi
  [ ! -x "$_SUITE_RT_DIR/cel" ] || export CEL_SUITE_RT_BIN="$_SUITE_RT_DIR/cel"
fi
_report() { # <n> - print a finished file's report and add up its counts
  cat "$RESULTS/$1.out"
  local c; c="$(cat "$RESULTS/$1.count" 2>/dev/null || echo "0 1")"
  pass=$((pass + ${c%% *})); fail=$((fail + ${c##* }))
}

# THE PROGRAM A LEAK CHECK READS, found on the caller's PATH. Outside a suite that is
# the box's own program. Inside one the caller is a test, and the programs on its PATH
# are the fence's sentinels and the test's stand-ins: the check must not run those (a
# stand-in records that a real program ran), so only a fake - a program under a tests/
# folder, as the fence judges a fake - is read there. Empty when nothing qualifies.
_suite_leak_program() { # <name> -> the path to read, or nothing
  local p
  p="$(PATH="$_suite_caller_path" type -P "$1")" || return 0
  if [ "$_suite_caller_nested" = 1 ]; then
    case "$(readlink -f -- "$p")" in */tests/*) ;; *) return 0 ;; esac
  fi
  printf '%s' "$p"
}

# THE BOX'S OWN AGENT HOSTS, READ BACK AFTER THE RUN. A test the fence did not stop
# from a real host, or a fake that outlived its test, can leave a session in the
# box's Rex, an agent in its herdr, or a runtime process (omp, claude, pi, opencode,
# codex, agy) working in THIS run's folder ($TMPDIR, the root it made). Only its own:
# another run's root - a sibling test's nested runner, a run beside this one, a
# crashed run's leftovers - is that run's to report, so a nested runner is never
# failed for its neighbours. The per-test kill takes a test's process group and its
# marked environment; what is named here escaped both. Read only and bounded: rex
# with --autostart=false (it starts no server), herdr agent list, /proc. It prints one
# LEAK line per leftover, nothing when there is none; the exit trap then sweeps the
# root's processes.
_suite_leak_check() {
  local -a envw=()
  local kv n rex herdr j name pane cwd p comm argv0 root
  # /proc gives a process's folder resolved, so the root is matched resolved too
  root="$(cd "$TMPDIR" 2>/dev/null && pwd -P)" || root="$TMPDIR"
  for kv in "${_suite_caller_env[@]}"; do
    n="${kv%%=*}"
    _suite_provider_name "$n" || envw+=("$kv")
  done
  rex="$(_suite_leak_program rex)"; herdr="$(_suite_leak_program herdr)"
  if [ -n "$rex" ]; then
    j="$(env -i "${envw[@]}" timeout -k 1 10 "$rex" --autostart=false ls --json 2>/dev/null)" || j=""
    while IFS= read -r name; do
      printf '\033[31mLEAK\033[0m rex session "%s" is registered in the box'\''s Rex, named for this run'\''s folder\n' "$name"
    done < <(jq -r --arg r "$root" '(.sessions? // .)[]? | (.label // "") | select(. == $r or startswith($r + "/"))' <<<"$j" 2>/dev/null)
  fi
  if [ -n "$herdr" ]; then
    j="$(env -i "${envw[@]}" timeout -k 1 10 "$herdr" agent list 2>/dev/null)" || j=""
    while IFS=$'\t' read -r name pane cwd; do
      printf '\033[31mLEAK\033[0m herdr agent "%s" (pane %s) works in this run'\''s folder: %s\n' "$name" "$pane" "$cwd"
    done < <(jq -r --arg r "$root" '.result.agents[]? | select((.cwd // "") as $c | $c == $r or ($c | startswith($r + "/"))) | [(.name // "-"), (.pane_id // "-"), .cwd] | @tsv' <<<"$j" 2>/dev/null)
  fi
  for p in /proc/[0-9]*; do
    read -r comm 2>/dev/null < "$p/comm" || continue
    case "$comm" in
      omp|claude|pi|opencode|codex|agy) name="$comm" ;;
      *)
        IFS= read -r -d '' argv0 2>/dev/null < "$p/cmdline" || continue
        argv0="${argv0##*/}"
        case "$argv0" in omp|claude|pi|opencode|codex|agy) name="$argv0" ;; *) continue ;; esac ;;
    esac
    cwd="$(readlink "$p/cwd" 2>/dev/null)" || continue
    case "$cwd" in
      "$root"|"$root"/*) printf '\033[31mLEAK\033[0m process %s (%s) runs in this run'\''s folder: %s\n' "${p#/proc/}" "$name" "$cwd" ;;
    esac
  done
  return 0
}

if [ "$CEL_TEST_JOBS" -le 1 ]; then
  for i in "${ORDER[@]}"; do _run_file "$i" "${FILES[$i]}"; _report "$i"; done
else
  # Launch up to CEL_TEST_JOBS runners; report each file in launch order as
  # soon as it and everything before it are done, so the log still streams.
  next=0 printed=0
  declare -A PID_OF=()
  _in_flight() { # launched and not yet finished
    local k c=0
    for ((k=printed; k<next; k++)); do [ -e "$RESULTS/${ORDER[$k]}.count" ] || c=$((c+1)); done
    printf '%s' "$c"
  }
  while [ "$printed" -lt "${#ORDER[@]}" ]; do
    while [ "$next" -lt "${#ORDER[@]}" ] && [ "$(_in_flight)" -lt "$CEL_TEST_JOBS" ]; do
      i="${ORDER[$next]}"
      # a serial file starts only when nothing else is running, and nothing
      # starts beside it
      case "$SERIAL_FILES" in *" $(basename "${FILES[$i]}") "*)
        [ "$(_in_flight)" -eq 0 ] || break
        _run_file "$i" "${FILES[$i]}" &
        PID_OF[$i]=$!; RUNNERS+=("$!"); next=$((next+1))
        break ;;
      esac
      _run_file "$i" "${FILES[$i]}" &
      PID_OF[$i]=$!; RUNNERS+=("$!"); next=$((next+1))
    done
    progressed=0
    # A RUNNER THAT DIES WITHOUT A RESULT IS A FAILED FILE, not one to wait
    # for. On 2026-12-08 a suite held the box-wide lock 4h51m on a runner gone
    # without its <n>.count (killed from outside), sleeping below forever. Its
    # result is checked again once it is known dead: it may have written it on
    # the way out.
    for ((k=printed; k<next; k++)); do
      i="${ORDER[$k]}"
      [ ! -e "$RESULTS/$i.count" ] || continue
      ! kill -0 "${PID_OF[$i]}" 2>/dev/null || continue
      [ ! -e "$RESULTS/$i.count" ] || continue
      rc=0; wait "${PID_OF[$i]}" 2>/dev/null || rc=$?
      printf '  \033[31mFAIL\033[0m runner for %s exited without a result (exit %s)\n' \
        "$(basename "${FILES[$i]}")" "$rc" 2>/dev/null >> "$RESULTS/$i.out"
      # the tests it finished before it died still count as they ended.
      # A RESULT THAT CANNOT BE WRITTEN ENDS THE RUN: without <n>.count this
      # loop never finishes. On 2026-12-08 a suite whose agent host had been
      # killed got an error from every file it opened (the scratch folder,
      # even /dev/null), so it found its runner dead 20,365 times in 68 min,
      # recorded nothing, and held the box-wide lock throughout. The same
      # happens when the scratch folder is removed under a run. The redirect
      # of the error is part of the check: where nothing can be opened, it
      # fails too.
      { printf '%s %s\n' "$(grep -c '32mok' "$RESULTS/$i.out")" "$(grep -c '31mFAIL' "$RESULTS/$i.out")" > "$RESULTS/$i.count"; } 2>/dev/null || {
        printf '\n  \033[31mFAIL\033[0m the suite cannot write its results under %s: that folder is gone, or the process that started this run died and took its file access with it. Stopping with %d of %d file(s) unreported; the suite lock is freed.\n' \
          "$RESULTS" "$(( ${#ORDER[@]} - printed ))" "${#ORDER[@]}"
        exit 1
      }
    done
    while [ "$printed" -lt "$next" ] && [ -e "$RESULTS/${ORDER[$printed]}.count" ]; do
      i="${ORDER[$printed]}"
      wait "${PID_OF[$i]}" 2>/dev/null
      _report "$i"; printed=$((printed+1)); progressed=1
    done
    [ "$progressed" -eq 1 ] || sleep 0.2
  done
fi

# THE BOX'S OWN AGENT HOSTS, ONCE MORE: a leftover _suite_leak_check names fails the
# run, whichever test left it.
_suite_leaks="$(_suite_leak_check)"
if [ -n "$_suite_leaks" ]; then
  printf '\n  \033[31mLEAK\033[0m the run left work in the box'\''s own agent hosts or runtimes, each in this run'\''s folder (%s) and still there after its test ended:\n%s\n' "$TMPDIR" "$(sed 's/^/       /' <<<"$_suite_leaks")"
  fail=$((fail + 1))
fi

# The fence's refusals once more, whole: one made outside any test (a file's
# own top level) fails the run too.
if [ -s "$_SUITE_FENCE_HITS" ]; then
  printf '\n  \033[31mFENCE\033[0m the suite refused %d call(s) to a real agent host or runtime (test, program, argv or path):\n%s\n' \
    "$(wc -l < "$_SUITE_FENCE_HITS")" "$(sed 's/^/       /' "$_SUITE_FENCE_HITS")"
  fail=$((fail + 1))
fi
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
