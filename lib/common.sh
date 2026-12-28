# shellcheck shell=bash
# Output helpers and small predicates. Sourced by every other lib and by bin/cel.
[ -n "${_CEL_COMMON:-}" ] && return 0
_CEL_COMMON=1

# Honour an inherited CEL_ROOT (the test runner exports one); otherwise resolve
# from this file's location, following symlinks so `cel` works via ~/.local/bin.
CEL_ROOT="${CEL_ROOT:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)}"
export CEL_ROOT
# shellcheck source=lib/renames.sh
. "${BASH_SOURCE[0]%/*}/renames.sh"   # cel_box_env: CEL_BOX_*, else CEL_HOST_*

c_ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }
c_warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
c_err()  { printf '  \033[31m✗\033[0m %s\n' "$*"; }
c_hd()   { printf '\n\033[1m%s\033[0m\n' "$*"; }

have()   { command -v "$1" >/dev/null 2>&1; }
die()    { c_err "$*"; exit 1; }
# A REFUSAL ON STANDARD ERROR, the same look as die. die writes standard output,
# and a function whose caller takes its standard output as the answer - `x="$(f)"`,
# a pipe, a 2>/dev/null - carries the refusal off as that answer, and the caller goes
# on with an empty value. A refusal from such a function is die_err instead: it
# reaches the terminal, and the caller checks its value and never runs on with it empty.
die_err() { printf '  \033[31m✗\033[0m %s\n' "$*" >&2; exit 1; }
# THE READ NOTE (b302). A launch sets CEL_READ_NOTE to a file of its own (cmd_run in lib/run.sh). A reader that
# FAILS - a file that is there and cannot be read or parsed - appends one line, "file: why", to it
# (cel_read_failed). A file that is not there, a key that is absent or empty, and jq -e's status for null or
# false are not failures. Only cel_read_gate reads the note, and a launch calls it before it starts or ends
# anything, so a setting that could not be read stops the launch rather than standing in for an empty one.
# Outside a launch there is no note and a failure is not recorded: such a command reads as it always did.
cel_read_failed() { # <file> <why>
  [ -n "${CEL_READ_NOTE:-}" ] || return 0
  printf '%s: %s\n' "$1" "$2" >> "$CEL_READ_NOTE" 2>/dev/null || true
}
# Why, from the reader's status: jq's 5 is a key of another type than the one read (a number where a map belongs).
cel_read_why() { # <status>
  case "$1" in 5) printf 'a key in it has the wrong type' ;; *) printf 'could not be read (exit %s)' "$1" ;; esac
}
# The note as one line, after <words>, on standard error: each file and reason once, however many reads failed on it.
cel_read_said() { # <words>
  local line joined=""
  while IFS= read -r line; do
    case "; $joined; " in *"; $line; "*) ;; *) joined="${joined:+$joined; }$line" ;; esac
  done < "$CEL_READ_NOTE"
  printf 'cel: %scould not read %s\n' "$1" "$joined" >&2
}
# 75 and one line on standard error when a read failed in this launch, 0 when none did.
cel_read_gate() {
  [ -n "${CEL_READ_NOTE:-}" ] && [ -s "$CEL_READ_NOTE" ] || return 0
  cel_read_said 'nothing was started or ended - '
  return 75
}

# THE SUITE NEVER REACHES A LIVE AGENT HOST. tests/run.sh sets CEL_SUITE_FENCE
# to its run's own directory. Under it, the programs that start agents or talk
# to the box's agent hosts - rex, herdr, its workspace manager, an agent
# runtime - run only as a test's fake: a file under the run's directory or this
# checkout's tests/, judged where it really is (a symlink is followed: a link
# to the box's own rex IS the box's rex). Anything else is refused before it
# runs, said on stderr and recorded in the run's .fence-hits, which fails the
# run. A shell function is a fake and never reaches this check. Outside the
# suite it costs one test of a variable and always answers 0.
cel_suite_fence() { # <program name or path> -> 0 may run; 1 refused
  local fence="${CEL_SUITE_FENCE:-}" p real
  [ -n "$fence" ] || return 0
  case "$1" in */*) p="$1" ;; *) p="$(type -P -- "$1")" || return 0 ;; esac
  real="$(readlink -f -- "$p" 2>/dev/null)" || real="$p"
  case "$real" in "$fence"/*) return 0 ;; esac
  [ -n "${_CEL_SUITE_FAKES:-}" ] || _CEL_SUITE_FAKES="$(cd "$CEL_ROOT/tests" 2>/dev/null && pwd -P)" || _CEL_SUITE_FAKES=/nonexistent
  case "$real" in "$_CEL_SUITE_FAKES"/*) return 0 ;; esac
  printf 'cel test fence: refused to run %s (%s) under the test suite - this test reached a real agent host, runtime or sudo; give it a fake (a shell function, or a file under its own temporary directory)\n' "$1" "$real" >&2
  printf '%s\t%s\t%s\n' "${CEL_SUITE_TEST:-?}" "$1" "$real" >> "$fence/.fence-hits" 2>/dev/null
  return 1
}
# Every bare `herdr` call in the libraries goes through the fence under the
# suite. Only when nothing has defined herdr yet: a fake function a test
# exported to a child cel stays the fake.
if [ -n "${CEL_SUITE_FENCE:-}" ] && ! declare -F herdr >/dev/null; then
  herdr() { cel_suite_fence herdr || return 97; command herdr "$@"; }
fi
# sudo likewise. Tests of the old watchdog install, run against a copy of that
# code, once reached a box's passwordless sudo and removed its live system
# units: under the suite a bare `sudo`, wherever PATH finds it, runs only as a
# test's fake.
if [ -n "${CEL_SUITE_FENCE:-}" ] && ! declare -F sudo >/dev/null; then
  sudo() { cel_suite_fence sudo || return 97; command sudo "$@"; }
fi

# A DEAD MISE SHIM IS NOT AN INSTALLED TOOL. An npm global lives under the
# node that installed it (mise: installs/node/<release>/lib/node_modules); a
# new release moving the `lts` alias leaves the tool's shim on PATH with
# nothing behind it, so `command -v` succeeds and running it prints "No
# version is set for shim: <bin>". 0 when <bin> resolves to such a shim
# (asked of mise as it would resolve from <dir>, default the caller's cwd);
# SHIM_ERR is then the shim's own first error line. 1 for an absent tool, a
# plain executable and a shim that resolves. `mise which` answers without
# starting the tool; only a shim it refuses is run, to read the error the
# owner would see (a dead shim exits inside mise).
# BOUNDED: each of the two calls gets CEL_SHIM_CHECK_SECS (5) under
# `timeout -k 1`, which signals its whole process group. A call that runs
# out of time (124), or is killed (137: past the grace, or out of memory),
# is "cannot tell": 2, with SHIM_ERR saying which. A caller warns and
# carries on as if the tool runs - a hung mise never refuses a launch, never
# triggers a reinstall and never hangs doctor, setup, update or cel agent start.
# MISE HUNG IN A DIRECTORY: once `mise which` itself has timed out there,
# every later check from that directory in the same command answers 2 at
# once, so a doctor over many shims waits for one bound, not one per shim.
# Another directory is still asked, and a hung `<shim> --version` is that
# one shim's "cannot tell" only.
# THE RECORD IS PRIVATE. It lives in a directory of this command's own,
# made by `mktemp -d` (mode 0700, an unguessable name) under XDG_RUNTIME_DIR
# when that is a directory this user owns, else under TMPDIR - never a fixed
# name in a shared /tmp, which another user could create first to fake a
# hang or turn the append into a write elsewhere. Before every read and
# append the directory must still be this user's and not a symlink, and the
# record file not a symlink; when that fails nothing is read or written and
# the check answers 2 (cannot tell). Only a command's own top-level shell
# opens one (shim_record_open: doctor, setup, update open it up front, and
# the first check in that shell does too), so the $(...) subshells it runs
# share it. A subshell never opens one: it could not remove it at exit
# without clobbering an EXIT trap it inherits, so its checks run unrecorded.
# The directory goes when the shell that opened it exits (an EXIT trap
# chained ahead of the one it had) or at shim_record_close; one left by a
# shell that died, or whose EXIT trap was later replaced, is removed by the
# next open.
SHIM_ERR=""
_SHIM_HUNG_DIR="" _SHIM_HUNG_OWNER=""
_shim_pid_start() { # <pid> -> its start time (/proc stat field 22)
  local s; s="$(cat "/proc/$1/stat" 2>/dev/null)" || return 1
  s="${s##*) }"; set -- $s
  printf '%s' "${20:-}"
}
_shim_private_dir() { [ -d "$1" ] && [ ! -L "$1" ] && [ -O "$1" ]; }
_shim_record_ok() { # the open record directory is still this user's, its file no symlink
  [ -n "$_SHIM_HUNG_DIR" ] && _shim_private_dir "$_SHIM_HUNG_DIR" && [ ! -L "$_SHIM_HUNG_DIR/hung" ]
}
shim_record_open() { # 0 with a private record open; 1 when none could be made (checks run unrecorded)
  [ -z "$_SHIM_HUNG_DIR" ] || return 0
  [ "$BASHPID" = "$$" ] || return 1
  local base d g rest pid start
  base="${TMPDIR:-/tmp}"
  ! _shim_private_dir "${XDG_RUNTIME_DIR:-/nonexistent}" || base="$XDG_RUNTIME_DIR"
  # what shells that died left behind, and the old fixed-name records: ours only
  for g in "$base"/cel-shim.*.*.* "${TMPDIR:-/tmp}"/cel-shim-hung.*; do
    [ -O "$g" ] && [ ! -L "$g" ] || continue
    case "${g##*/}" in
      cel-shim-hung.*) [ -f "$g" ] && rm -f -- "$g" ;;
      *) rest="${g##*/cel-shim.}"; pid="${rest%%.*}"; rest="${rest#*.}"; start="${rest%%.*}"
         [ "$(_shim_pid_start "$pid")" = "$start" ] || { [ -d "$g" ] && rm -rf -- "$g"; } ;;
    esac
  done 2>/dev/null
  # $$, never $BASHPID inside $(...): that would name the substitution's subshell
  start="$(_shim_pid_start "$$")" || start=0
  d="$(umask 077; mktemp -d "$base/cel-shim.$$.$start.XXXXXX" 2>/dev/null)" || return 1
  chmod 700 -- "$d" 2>/dev/null || true
  _shim_private_dir "$d" || return 1
  _SHIM_HUNG_DIR="$d" _SHIM_HUNG_OWNER="$BASHPID"
  # removed when this shell exits, ahead of any EXIT trap it already had
  local -a prev=()
  eval "prev=($(trap -p EXIT))"
  trap "shim_record_close; ${prev[2]:-}" EXIT
}
shim_record_close() { # only the shell that opened it removes it
  [ -n "$_SHIM_HUNG_DIR" ] && [ "$BASHPID" = "$_SHIM_HUNG_OWNER" ] || return 0
  ! _shim_private_dir "$_SHIM_HUNG_DIR" || rm -rf -- "$_SHIM_HUNG_DIR"
  _SHIM_HUNG_DIR="" _SHIM_HUNG_OWNER=""
}
_shim_hung_get() { # <dir> -> 0 hung there (SHIM_ERR set), 1 not recorded
  local d m
  [ -f "$_SHIM_HUNG_DIR/hung" ] || return 1
  while IFS=$'\t' read -r d m; do
    [ "$d" = "$1" ] && { SHIM_ERR="$m"; return 0; }
  done < "$_SHIM_HUNG_DIR/hung"
  return 1
}
_shim_hung_set() { # <dir> <reason>; nothing is written unless the record is private
  _shim_record_ok || return 0
  printf '%s\t%s\n' "$1" "$2" >> "$_SHIM_HUNG_DIR/hung"
}
_shim_bound_reason() { # <what> <rc> <secs>
  case "$2" in
    124) printf '%s did not answer within %ss' "$1" "$3" ;;
    *) printf '%s was killed (timed out after %ss, or out of memory)' "$1" "$3" ;;
  esac
}
shim_dead() { # <bin> [dir] -> 0 dead, 1 not dead, 2 cannot tell (timed out or killed)
  local path real mise dir="${2:-.}" secs="${CEL_SHIM_CHECK_SECS:-5}" rc=0 out key
  SHIM_ERR=""
  case "$secs" in ''|*[!0-9]*|0) secs=5 ;; esac
  path="$(command -v "$1" 2>/dev/null)" || return 1
  case "$path" in /*) ;; *) return 1 ;; esac
  real="$(readlink -f "$path" 2>/dev/null)" || return 1
  if [ "${real##*/}" = mise ]; then mise="$real"
  elif [[ "$path" = */mise/shims/* ]] && have mise; then mise=mise
  else return 1; fi
  key="$(cd "$dir" 2>/dev/null && pwd -P)" || key="$dir"
  shim_record_open || true
  if [ -n "$_SHIM_HUNG_DIR" ]; then
    _shim_record_ok || { SHIM_ERR="the shim-check record $_SHIM_HUNG_DIR is not a private directory of this user - nothing read or written"; return 2; }
    _shim_hung_get "$key" && return 2
  fi
  local -a bound=()
  ! have timeout || bound=(timeout -k 1 "$secs")
  ( cd "$dir" 2>/dev/null; exec ${bound[@]+"${bound[@]}"} "$mise" which "${path##*/}" ) >/dev/null 2>&1 </dev/null || rc=$?
  case "$rc" in
    0) return 1 ;;
    124|137) SHIM_ERR="$(_shim_bound_reason mise "$rc" "$secs")"; _shim_hung_set "$key" "$SHIM_ERR"; return 2 ;;
  esac
  rc=0
  out="$(cd "$dir" 2>/dev/null; exec ${bound[@]+"${bound[@]}"} "$path" --version 2>&1 >/dev/null </dev/null)" || rc=$?
  case "$rc" in
    0) return 1 ;;
    124|137) SHIM_ERR="$(_shim_bound_reason "the ${path##*/} shim" "$rc" "$secs")"; return 2 ;;
  esac
  SHIM_ERR="$(printf '%s\n' "$out" | sed -n '1{s/^mise ERROR //;p}')"
  [ -n "$SHIM_ERR" ] || SHIM_ERR="mise resolves no version for ${path##*/}"
  return 0
}

# The node mise selects from <dir> (`mise current node`, bounded as above),
# or nothing when it cannot say.
shim_mise_node() { # <dir>
  local secs="${CEL_SHIM_CHECK_SECS:-5}" v
  case "$secs" in ''|*[!0-9]*|0) secs=5 ;; esac
  have mise || return 0
  local -a bound=(); ! have timeout || bound=(timeout -k 1 "$secs")
  v="$(cd "$1" 2>/dev/null && ${bound[@]+"${bound[@]}"} mise current node 2>/dev/null </dev/null)" || return 0
  printf '%s' "${v%%[[:space:]]*}"
}

# The global mise context: the node agents get unless a workspace's own mise
# config selects another, and the one `npm install -g` reinstalls into from
# there. setup, update and doctor ask from here, so the answer does not
# depend on which directory they were run from; cel agent start asks from the
# launch's own cwd (where the runtime really starts).
shim_global_dir() { printf '%s' "${HOME:-/}"; }

# A REQUEST CARRYING A LOOPBACK-ONLY SECRET NEVER GOES THROUGH A PROXY. curl
# honours http_proxy / HTTPS_PROXY / ALL_PROXY even for 127.0.0.1 and
# localhost unless told otherwise, and the proxy would be handed the bearer -
# the gateway api-key spends every subscription and the management key opens
# every credential in the vault. So the proxy variables are dropped for this
# one curl, it is told --noproxy '*', and --disable (which curl honours only
# as the FIRST argument) keeps a ~/.curlrc from adding a proxy or a header.
# Every curl that carries the gateway's api-key or management key goes here.
curl_direct() { # <curl args...>
  env -u http_proxy -u HTTP_PROXY -u https_proxy -u HTTPS_PROXY -u all_proxy -u ALL_PROXY \
    curl --disable --noproxy '*' "$@"
}

# Is <url> an http(s) URL whose host is this machine's loopback - 127.0.0.1,
# ::1 or localhost, nothing that merely resolves there - with no user info?
url_is_loopback() { # <url>
  local rest host
  case "$1" in http://*|https://*) ;; *) return 1 ;; esac
  rest="${1#*://}"; rest="${rest%%/*}"; rest="${rest%%\?*}"; rest="${rest%%#*}"
  case "$rest" in *@*) return 1 ;; esac
  case "$rest" in
    \[*\]|\[*\]:*) host="${rest#\[}"; host="${host%%\]*}" ;;
    *) host="${rest%%:*}" ;;
  esac
  case "${host,,}" in 127.0.0.1|::1|localhost) return 0 ;; *) return 1 ;; esac
}

# THE TAILNET ADDRESS, AND WHETHER ONE IS COMING. cel pages and cel dash bind
# the box's tailnet address. After a boot tailscaled can take minutes to get
# one, and a server that chose its address before then settled on loopback
# and stayed there, unreachable from every other device. tailnet_ip is the
# address now (IPv4, empty when there is none). tailnet_expected says one is
# on its way: tailscale is installed, its daemon is neither logged out nor
# stopped, and it is up or starts at boot - so a box with no tailnet, or one
# the owner took off it, never waits. tailnet_wait waits for the address,
# bounded by CEL_TAILNET_WAIT_S (default 600 s), and tailnet_bind_host is
# where a server that binds it starts: the address once it is there, else
# 127.0.0.1 - said - which `--ensure` (the steward, every tick) moves onto
# the address when it appears. While a server waits it is up but answers
# nowhere, so it says so in a waiting file (its pid) for as long as it waits:
# tailnet_waiter prints that pid while the server is alive and still a cel
# process, and `--ensure` then starts no second server beside it (the two
# would race for the port once the address comes). tailnet_addr_p: is
# <address> in Tailscale's ranges (100.64.0.0/10, fd7a:115c:a1e0::/48)?
tailnet_ip() {
  local ip
  ip="$(tailscale ip -4 2>/dev/null | head -1)" || ip=""
  [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && printf '%s' "$ip"
  return 0
}
tailnet_expected() {
  have tailscale || return 1
  local st
  st="$(tailscale status --json 2>/dev/null | jq -r '.BackendState // empty' 2>/dev/null)" || st=""
  case "$st" in
    NeedsLogin|NeedsMachineAuth|Stopped) return 1 ;;
    ?*) return 0 ;;
  esac
  # its daemon does not answer yet: an address comes when it starts at boot
  have systemctl && systemctl is-enabled --quiet tailscaled.service 2>/dev/null
}
tailnet_wait() { # [seconds] [waiting file] -> the address on stdout; 1 when none came within the bound
  local bound="${1:-${CEL_TAILNET_WAIT_S:-600}}" mark="${2:-}" t0=$SECONDS ip said=0 rc=1
  while :; do
    ip="$(tailnet_ip)"
    [ -z "$ip" ] || { printf '%s' "$ip"; rc=0; break; }
    tailnet_expected && [ $((SECONDS - t0)) -lt "$bound" ] || break
    if [ "$said" = 0 ]; then
      printf 'waiting up to %ss for the tailnet address (tailscaled has none yet)\n' "$bound" >&2; said=1
      [ -z "$mark" ] || { mkdir -p "${mark%/*}" && printf '%s\n' "$$" > "$mark"; } 2>/dev/null || true
    fi
    # $(...) runs this in a subshell: a server stopped while it waits leaves
    # no loop behind
    kill -0 "$$" 2>/dev/null || break
    sleep 1
  done
  # its own record only: a later server may be waiting under the same name
  [ -z "$mark" ] || [ "$(cat "$mark" 2>/dev/null)" != "$$" ] || rm -f "$mark"
  return "$rc"
}
tailnet_bind_host() { # <server name> [waiting file] -> the address to bind
  local ip
  if ip="$(tailnet_wait "" "${2:-}")"; then printf '%s' "$ip"; return 0; fi
  if tailnet_expected; then
    printf '%s: no tailnet address after %ss - serving on 127.0.0.1 only until one appears; the steward moves it there\n' \
      "$1" "${CEL_TAILNET_WAIT_S:-600}" >&2
  fi
  printf '127.0.0.1'
}
tailnet_waiter() { # <waiting file> -> the waiting server's pid; 1 when none is waiting
  local pid
  pid="$(cat "$1" 2>/dev/null)" || return 1
  [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null || return 1
  tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q 'bin/cel ' || return 1
  printf '%s' "$pid"
}
tailnet_addr_p() { # <address>
  local a="${1#[}" o1 o2
  a="${a%]}"
  case "${a,,}" in fd7a:115c:a1e0:*) return 0 ;; esac
  [[ "$a" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
  o1="${BASH_REMATCH[1]}"; o2="${BASH_REMATCH[2]}"
  [ "$o1" -eq 100 ] && [ "$o2" -ge 64 ] && [ "$o2" -le 127 ]
}

# IS THIS PROCESS UNDER ITS OWN CHECKOUT'S TEST SUITE? The test seams that
# redirect what cel trusts - CEL_PROC_DIR (whose /proc an identity is proven
# from), CEL_FORGE_CURL (which binary the forge token goes to) and the gh
# stubs (CEL_WS_GH_BIN, fed from CEL_FORGE_GH, GH or CEL_AFK_GH: cel_gh_run) -
# are honoured only then. The answer is a TOKEN, not ancestry: tests/run.sh
# makes a secret for its run, writes it to <run dir>/.token (with the path of
# its own run.sh in <run dir>/.runner, both owned by this user, in the run
# directory CEL_SUITE_FENCE names), HOLDS AN EXCLUSIVE LOCK on .token for as long
# as the run lives, and hands the secret to every process it starts in
# CEL_SUITE_GRANT. A process is under the suite when its token is that file's,
# the runner it names is this file's own tests/run.sh (located from where this
# function was defined, never from CEL_ROOT, which common.sh inherits), and
# somebody holds the lock now. Ancestry proves nothing (each test runs in its
# own pid namespace): a process that descends from a runner without the token
# (one a test starts with `env -u CEL_SUITE_GRANT`, as run_outside_suite does)
# is outside, and so are files someone wrote after the run ended, or without one.
# THE LIMIT, PLAINLY: a process of the same user that writes the two files,
# holds a lock on one and exports the two variables IS accepted - as any
# process of that user can read the forge token and call the forge directly,
# it gains nothing it did not have. What the token stops is the easy route: an
# exported variable, or files left behind, outside a live suite.
cel_under_suite() {
  local runner="${BASH_SOURCE[0]%/*}/../tests/run.sh" fence="${CEL_SUITE_FENCE:-}" token="${CEL_SUITE_GRANT:-}" want named
  [ -f "$runner" ] && [ "${#token}" -ge 32 ] && [[ "$fence" == /* ]] || return 1
  [ -d "$fence" ] && [ -O "$fence" ] && [ ! -L "$fence" ] || return 1
  [ -f "$fence/.token" ] && [ ! -L "$fence/.token" ] && [ -O "$fence/.token" ] || return 1
  [ -f "$fence/.runner" ] && [ ! -L "$fence/.runner" ] && [ -O "$fence/.runner" ] || return 1
  { want="$(<"$fence/.token")"; named="$(<"$fence/.runner")"; } 2>/dev/null || return 1
  [ "$want" = "$token" ] && [ -f "$named" ] && [ "$named" -ef "$runner" ] || return 1
  suite_token_locked "$fence/.token"
}

# IS A LOCK HELD ON THIS FILE EXCLUSIVELY? The probe takes a SHARED lock: two probes at once share it and
# never collide, so a check is never read as held because another check ran at the same moment (an exclusive
# probe did collide). A shared probe fails with 200 only while an exclusive lock is held. It asks the kernel's
# own lock table through flock, so it answers the same inside a pid namespace (/proc/locks does not: it omits a
# lock whose owner the namespace cannot see). A file that cannot be probed is not held: the caller fails closed.
suite_token_locked() { # <file> -> 0 when an exclusive lock is held on it
  local fl=/usr/bin/flock rc=0
  [ -x "$fl" ] || fl=flock
  "$fl" -s -n -E 200 "$1" /bin/true 2>/dev/null || rc=$?
  [ "$rc" -eq 200 ]
}

# THE BINARIES A TRUST DECISION RUNS ARE NOT THE CALLER'S TO CHOOSE. PATH is
# the caller's: an agent that puts a directory of its own first hands cel a
# `curl` that is piped the Forgejo token, a `gh` run with GH_TOKEN, a `jq`
# or `yq` whose answer decides who may write. So cel pr, ci, repo and cel team run
# on cel_tool_path instead, and the token's own binaries are resolved by
# cel_tool_bin:
#   - the system directories ($_CEL_SYSTEM_PATH) - where root installs the
#     distribution's packages; normally root-owned, though /usr/local/bin
#     is user-writable on some boxes (Homebrew, a chown), and then a binary
#     there is no better than one in the home directory;
#   - then this user's ~/.local/bin, where `cel setup` installs what the
#     distribution does not ship (yq, herdr, sometimes gh) - its home taken
#     from /etc/passwd, not $HOME, which the caller sets. A binary there is
#     the user's own file and cannot be told from one an agent planted by
#     overwriting it; that is the least-bad rule left: a prepended PATH or a
#     moved HOME no longer chooses, a write over the installed file still
#     would (and the guard is the tripwire for that).
# `--system` takes the system directories only: curl and jq, which every
# supported box has there, are never taken from a home directory.
# Under this checkout's own suite (cel_under_suite) tests stub tools on PATH
# or as shell functions, so the caller's PATH stands and cel_tool_bin answers
# the bare name (found as it always was) - unless the test sets
# CEL_TOOL_PATH_REAL to prove the production rule.
_CEL_SYSTEM_PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
cel_passwd_home() { # this user's home, from /etc/passwd by EUID
  local name pw uid gid gecos home shell
  { while IFS=: read -r name pw uid gid gecos home shell; do
      if [ "$uid" = "$EUID" ] && [[ "$home" == /?* ]]; then printf '%s' "$home"; return 0; fi
    done < /etc/passwd; } 2>/dev/null
  return 1
}
_cel_tools_from_caller() { [ -z "${CEL_TOOL_PATH_REAL:-}" ] && cel_under_suite; }
cel_tool_path() { # -> the PATH a trust decision runs on
  local home
  if _cel_tools_from_caller; then printf '%s' "$PATH"; return 0; fi
  if home="$(cel_passwd_home)"; then printf '%s:%s/.local/bin' "$_CEL_SYSTEM_PATH" "$home"
  else printf '%s' "$_CEL_SYSTEM_PATH"; fi
}
cel_tool_bin() { # <name> [--system] -> its absolute path on cel_tool_path, else fails
  local d dirs
  if _cel_tools_from_caller; then printf '%s' "$1"; return 0; fi
  dirs="$_CEL_SYSTEM_PATH"
  [ "${2:-}" = --system ] || dirs="$(cel_tool_path)"
  local IFS=:
  for d in $dirs; do
    if [ -f "$d/$1" ] && [ -x "$d/$1" ]; then printf '%s' "$d/$1"; return 0; fi
  done
  return 1
}
# THE gh THIS PROCESS RUNS. Every gh call - with a workspace's token
# (ws_gh) or with the box's own login (afk, release, gc) - runs this binary:
# cel_tool_bin gh, never the caller's PATH. A stub a caller names (the
# tests' CEL_WS_GH_BIN, CEL_FORGE_GH, GH, CEL_AFK_GH, passed in here) is
# honoured only under this checkout's own suite (cel_under_suite); anywhere
# else it names nothing. Fails, saying so, when the box has no gh there.
cel_gh_bin() { # [stub] -> the gh to run
  if [ -n "${1:-}" ] && [ "$1" != gh ] && cel_under_suite; then printf '%s' "$1"; return 0; fi
  cel_tool_bin gh && return 0
  printf 'cel: no gh in the system directories or ~/.local/bin - cel runs no gh found elsewhere on PATH\n' >&2
  return 1
}
# AND IT RUNS ON THE TOOL PATH. gh starts git (remote and branch resolution,
# pr create and merge) and a pager through PATH, and they inherit its
# environment - GH_TOKEN included - so a git planted first on the caller's
# PATH would be handed the token. Every gh call goes through here: PATH is
# cel_tool_path, and the pager is cat (never one the caller names). Other
# caller variables (GH_CONFIG_DIR, GH_EDITOR, BROWSER, ...) still reach gh;
# the environment is not scrubbed.
cel_gh_run() { # <gh> <args...>
  local bin="$1" tp; shift
  tp="$(cel_tool_path)"
  PATH="$tp" GH_PAGER=cat PAGER=cat "$bin" "$@"
}

# The owner's Hermes desktop starts per-profile SSH servers, not previews or
# abandoned fixtures. Match executable ownership plus an actual argv option;
# code/prompt text mentioning the option is not evidence. Never open its token.
_cel_hermes_desktop_server() { # <resolved-exe> <NUL-cmdline-file>
  case "$1" in "${HOME%/}/.hermes/"*) ;; *) return 1 ;; esac
  local arg value expected=0
  while IFS= read -r -d '' arg || [ -n "$arg" ]; do
    if [ "$expected" -eq 1 ]; then
      [[ -n "$arg" && "$arg" != --* ]] && return 0
      expected=0
    fi
    case "$arg" in
      --) return 1 ;;
      --ssh-session-token-file) expected=1 ;;
      --ssh-session-token-file=*)
        value="${arg#--ssh-session-token-file=}"
        [[ -n "$value" && "$value" != --* ]] && return 0 ;;
    esac
  done 2>/dev/null < "$2"
  return 1
}


# THE LATEST RESULT OF EACH CHECK. gh's statusCheckRollup lists every run a
# commit ever had, so a check that failed and then passed on a re-run (a new
# event, a corrected base) still showed as FAILURE beside its SUCCESS and
# blocked landing a green PR. Keep one entry per workflow+check name (or
# status context): the run that started last. Prefix a jq program with this
# and call `latest_checks` on .statusCheckRollup.
# A run is ordered by when it STARTED: a re-run in progress has no real
# completedAt (gh reports 0001-01-01 for it), and it must win over the older
# finished run, so the check counts as pending rather than green.
CEL_JQ_LATEST_CHECKS='def _cel_t: if . == null or startswith("0001-") then "" else . end;
def latest_checks: group_by([(.workflowName // ""), (.name // .context // "")])
  | map(sort_by([(.startedAt | _cel_t), (.completedAt | _cel_t)]) | last);'

# THE ALIAS RULE. A herdr agent name, a mailbox name and a worker's
# cwd-derived identity are the same string, so they must be made by one
# idempotent rule - otherwise one worker can end up with two mailboxes.
#
# Lowercase, squeeze anything outside [a-z0-9_-] to one dash, start at the
# first letter, cut to 32. A dash is stripped only when the result is SHORTER
# than 32 - the dash at position 32 is the truncation boundary of an alias that
# already exists and is kept, so no established alias is renamed. Bash
# callers (_run_agent_name) just call this, tools/dash/v2.mjs asks it rather
# than keep a copy, and the Rust inbox's alias_norm is its port.
cel_alias_norm() { # <string> -> alias
  local n="$1"
  # An already-clean name (the common case: an alias being re-normalised) is
  # handled with builtins - `cel fleet` counts the processes it starts. tr -s
  # also squeezes a literal `--`, so a name containing one takes the full path.
  if [[ "$n" =~ ^[a-z][a-z0-9_-]*$ ]] && [[ "$n" != *--* ]]; then :
  else
    # The same rule as the tr pipeline it replaces (C locale, bytes), in
    # builtins: a name with a slash - every PR's alias - starts no process.
    local LC_ALL=C
    n="${n,,}"
    n="${n//[^a-z0-9_-]/-}"
    while [[ "$n" == *--* ]]; do n="${n//--/-}"; done
    n="${n#"${n%%[a-z]*}"}"
  fi
  if [ "${#n}" -gt 32 ]; then
    n="${n:0:32}"
  else
    while [ "${#n}" -lt 32 ] && [ "${n%-}" != "$n" ]; do n="${n%-}"; done
  fi
  printf '%s' "$n"
}

# A PANE'S CWD, AS A PATH. When the directory a pane stands in is removed,
# herdr reports its cwd with the kernel's literal ` (deleted)` suffix; left on,
# it leaks into derived names (a repo slug GitHub does not know). Shell code
# deriving a path or name from a pane cwd strips it here (a few jq filters
# test the suffix inline). The stripped path still does not exist, so "is the
# directory gone" reads the same.
pane_cwd() { # <cwd> -> the path without a trailing " (deleted)"
  printf '%s' "${1% (deleted)}"
}

# WHO HOLDS THE SUITE LOCK, ASKED OF THE KERNEL. The lock file's first line is
# only what the last tests/run.sh or cel-verify wrote: anything else can hold
# the lock (`flock <lockfile> bun test` writes nothing), and then the file names
# a pid that may be long gone. And /proc/locks lists a flock under the pid that
# TOOK it, which for a runner is the short-lived `flock` child it ran on its
# own descriptor - gone a moment later, its pid free for reuse. So a pid counts
# only when one of its descriptors - one whose link resolves to the lock
# file's path - shows the lock itself in its fdinfo: a `lock:` line of type
# FLOCK on this inode. A waiter has the file open too, and shows none; a POSIX
# or OFD lock on the same inode is not what blocks `flock -n`, and counts for
# nothing. The file is the inode plus that path, never stat's st_dev: on btrfs
# subvolumes and overlayfs st_dev is not the s_dev the kernel prints, so the
# device is whatever the kernel's own lines say.
# First the pids /proc/locks lists with a FLOCK on the inode; else every
# process with the file open (fuser, or a walk of <proc>/*/fd when the proc
# root is a fixture or there is no fuser), the oldest that holds it. Prints
# "<pid> <start-ticks>"; fails when nobody can be named.
suite_lock_live_holder() { # <lock-path> [proc-root]
  local proc="${2:-/proc}" path ino pat t pid di s best="" bs="" f
  local -a cands=()
  path="$(readlink -f -- "$1" 2>/dev/null)" && [ -n "$path" ] || path="$1"
  ino="$(stat -L -c '%i' -- "$path" 2>/dev/null)" && [ -n "$ino" ] || return 1
  pat="${path//\\/\\\\}"; pat="${pat//\*/\\*}"; pat="${pat//\?/\\?}"; pat="${pat//\[/\\[}"
  if [ -r "$proc/locks" ]; then
    # "<id>: FLOCK ADVISORY WRITE <pid> <maj:min:ino> ..."; a waiter's line
    # has "->" after the id, so its type is not in this field
    while read -r _ t _ _ pid di _; do
      [ "$t" = FLOCK ] && [ "${di##*:}" = "$ino" ] || continue
      # the device is the kernel's: this line's, matched in the holder's fdinfo
      s="$(_suite_lock_held_by "$proc" "$pid" "$di" "$pat")" && { printf '%s %s\n' "$pid" "$s"; return 0; }
    done < "$proc/locks"
  fi
  if [ "$proc" = /proc ] && have fuser; then
    # an absolute path: fuser takes no `--`
    read -r -a cands <<<"$(fuser "$path" 2>/dev/null)"
  else
    while IFS= read -r f; do
      f="${f#"$proc"/}"; cands+=("${f%%/*}")
    done < <(find "$proc"/[0-9]*/fd -mindepth 1 -maxdepth 1 -lname "$pat" 2>/dev/null)
  fi
  for pid in "${cands[@]}"; do
    s="$(_suite_lock_held_by "$proc" "$pid" "$ino" "$pat")" || continue
    if [ -z "$best" ] || [ "$s" -lt "$bs" ]; then best="$pid"; bs="$s"; fi
  done
  [ -n "$best" ] || return 1
  printf '%s %s\n' "$best" "$bs"
}
_suite_lock_held_by() { # <proc> <pid> <maj:min:ino | ino> <fd-link-pattern> -> its start ticks, when it holds the lock
  local fd l t di line
  local -a f=()
  [[ "$2" =~ ^[1-9][0-9]*$ ]] || return 1
  while IFS= read -r fd; do
    { while IFS= read -r l; do
        # "lock: <id>: FLOCK ADVISORY WRITE <pid> <maj:min:ino> ..."
        case "$l" in lock:*) ;; *) continue ;; esac
        read -r _ _ t _ _ _ di _ <<<"$l"
        [ "$t" = FLOCK ] && { [ "$di" = "$3" ] || [ "${di##*:}" = "$3" ]; } || continue
        { IFS= read -r line < "$1/$2/stat"; } 2>/dev/null || return 1
        read -r -a f <<<"${line##*)}"
        [[ "${f[19]:-}" =~ ^[0-9]+$ ]] || return 1
        printf '%s' "${f[19]}"; return 0
      done < "$1/$2/fdinfo/${fd##*/}"; } 2>/dev/null
  done < <(find "$1/$2/fd" -mindepth 1 -maxdepth 1 -lname "$4" 2>/dev/null)
  return 1
}

# Expand a leading ~ only. Deliberately NOT `eval echo`: manifest paths are data
# edited by humans, and eval would make them a command-injection surface and
# mangle any path containing spaces or glob characters.
expand() {
  local p="$1"
  case "$p" in
    "~") p="$HOME" ;;
    "~/"*) p="$HOME/${p#\~/}" ;;
  esac
  printf '%s' "$p"
}

# yq must be the PYTHON build (kislyuk, jq syntax). The Go build (mikefarah)
# parses the same file differently and returns different results silently.
# Capture, do not pipe: under `set -o pipefail` a `grep -q` short-circuit
# SIGPIPEs yq and the non-zero exit made every build look like the wrong one.
yq_ok() {
  local v
  have yq || return 1
  v="$(yq --version 2>&1)" || return 1
  case "$v" in *[Mm]ikefarah*) return 1;; esac
  return 0
}

# The oldest jq cel's filters run on. jq 1.6 answers `jq -e` over several
# records for the last one alone, and reads the word `label` as a keyword: a
# question still open is "already answered" to cel decide withdraw, a risk
# label is not filed, and neither says why.
JQ_MIN=1.7
jq_version() { # <jq> -> 1.8.1, or 1 when it names no version
  local v
  v="$("$1" --version 2>/dev/null)" || return 1
  [[ "$v" =~ ^jq-([0-9]+\.[0-9]+(\.[0-9]+)*) ]] || return 1
  printf '%s\n' "${BASH_REMATCH[1]}"
}
jq_new_enough() { # <jq>
  local v major minor
  v="$(jq_version "$1")" || return 1
  IFS=. read -r major minor _ <<<"$v"
  (( 10#$major > ${JQ_MIN%.*} || (10#$major == ${JQ_MIN%.*} && 10#$minor >= ${JQ_MIN#*.}) ))
}
# cel runs two: the first on PATH, and the system's, which cel pr, ci, repo
# and team take whatever PATH says (cel_tool_bin). Either can be the old one.
jq_trouble() { # -> what is wrong with the first of them cel cannot run on, in one line; 1 when both are good
  local at v
  for at in "$(type -P jq)" "$(cel_tool_bin jq --system)"; do
    [ -n "$at" ] || continue
    ! jq_new_enough "$at" || continue
    if v="$(jq_version "$at")"; then
      printf 'jq %s (%s) is too old: cel needs %s or newer' "$v" "$at" "$JQ_MIN"
    else
      printf 'jq (%s) names no version cel can read: cel needs jq %s or newer' "$at" "$JQ_MIN"
    fi
    return 0
  done
  return 1
}

# Resolve the locally known origin default; never guess past a broken
# authoritative origin/HEAD. Reuse main/master only when that symbolic ref
# is absent, and require a real commit before returning any answer.
repo_default_ref() { # <repository-dir> -> verified origin ref, or failure
  local ref rc
  if ref="$(git -C "$1" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null)"; then
    case "$ref" in origin/*) ;; *) return 1;; esac
    git -C "$1" rev-parse --verify --quiet "$ref^{commit}" >/dev/null 2>&1 || return 1
    printf '%s' "$ref"
    return 0
  else
    rc=$?
    [ "$rc" -eq 1 ] || return 1
  fi
  # A direct ref called origin/HEAD is malformed, not an absent symbolic ref.
  if git -C "$1" show-ref --verify --quiet refs/remotes/origin/HEAD; then
    return 1
  else
    rc=$?
    [ "$rc" -eq 1 ] || return 1
  fi
  for ref in origin/main origin/master; do
    if git -C "$1" rev-parse --verify --quiet "$ref^{commit}" >/dev/null 2>&1; then
      printf '%s' "$ref"
      return 0
    fi
  done
  return 1
}

# THE INSTALLED PLANE, never the checkout this code runs from, for anything
# box-wide that outlives a worktree or a review checkout: the agy and Claude
# hooks, the user units. It is the root of the `cel` on PATH (cel shellenv
# puts the installed one there).
_cel_path_root() { # -> the root of the `cel` on PATH; fails when there is none
  local c
  c="$(type -P cel 2>/dev/null)" && c="$(readlink -f -- "$c")" && [ "${c%/bin/cel}" != "$c" ] \
    && { printf '%s' "${c%/bin/cel}"; return 0; }
  return 1
}
_cel_linked_worktree() { # <dir> -> 0 when it is a linked git worktree (a solo or review checkout)
  local g c
  g="$(git -C "$1" rev-parse --absolute-git-dir 2>/dev/null)" \
    && c="$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" \
    && [ "$g" != "$c" ]
}
# THE GIT RECORD OF A LINKED WORKTREE. git keeps one administrative directory per linked worktree under the repo's common
# .git/worktrees, and `git worktree prune` deregisters every record whose folder the pruning process cannot see: a checkout
# out of view loses its record while its files stay. So cel never runs a plain prune. A fixed path's record is cleared by
# its exact path, once its folder is gone (_worktree_record_drop); every other record waits for cel gc's seven-day prune.
_worktree_record_drop() { # <repodir> <folder>: clears the record of the linked worktree at <folder>, once its folder is gone, and nothing else
  [ -n "${1:-}" ] && [ -n "${2:-}" ] || return 0
  # A folder, or a link, still there keeps its record; so does one whose parent is gone - an unmounted disk or share comes
  # back with its checkout, and that record is the checkout's own (cel gc's rule for parent-missing records).
  [ ! -e "$2" ] && [ ! -L "$2" ] && [ -d "$(dirname -- "$2")" ] || return 0
  # git resolves the path itself: a symlinked spelling and a relative gitdir both name the record it holds, and no other.
  # no record at the path is the usual case (a first add): git's refusal is not a failure here, and under errexit it must not abort the caller
  git -C "$1" worktree remove --force "$2" >/dev/null 2>&1 || true
  return 0
}
# A checkout whose .git names a record git no longer has: its folder is there and its entry is lost. A relative gitdir
# (worktree.useRelativePaths) is relative to the folder its .git file is in, never to the caller's directory. Only the
# .git file is read - no git, no other program, no subshell - so a sweep can ask it of every folder it looks at.
_worktree_entry_lost() { # <folder> [<variable>] -> 0 when its entry is lost, setting <variable> to the record its .git names
  local line gd=""
  [ -n "${1:-}" ] && [ -f "$1/.git" ] || return 1
  { while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in 'gitdir: '*) gd="${line#gitdir: }"; break ;; esac
    done < "$1/.git"; } 2>/dev/null
  case "$gd" in ''|/*) ;; *) gd="$1/$gd" ;; esac
  [ -n "$gd" ] && [ ! -d "$gd" ] || return 1
  [ -z "${2:-}" ] || printf -v "$2" '%s' "$gd"
}
# STRICT, for Claude's guard (lib/link.sh): the `cel` on PATH, and only when
# it is not a linked git worktree (a solo or review checkout put first on
# PATH). No fallback to CEL_ROOT: fails when there is no installed plane.
installed_plane_root() {
  local r
  r="$(_cel_path_root)" || return 1
  _cel_linked_worktree "$r" && return 1
  printf '%s' "$r"
}

# THE BOX'S USER UNITS RUN THE INSTALLED CEL. A unit under
# ~/.config/systemd/user runs the cel it names until someone notices: one
# written from a worktree (its own bin/cel doctor, a test that reached the
# live unit directory) kept the box's steward on that checkout's code for two
# days, with nothing merged since running. So only the installed plane writes
# one. It is installed_plane_root; where no `cel` is on PATH - under systemd,
# whose units run cel by path, without cel shellenv - CEL_ROOT stands for it,
# unless CEL_ROOT is a linked worktree. Under this checkout's own suite
# (cel_under_suite - never CEL_TESTING alone, which a unit's environment could
# carry) it is CEL_INSTALLED_ROOT, else the checkout under test, and only a
# fixture unit directory (CEL_SYSTEMD_DIR) is ever written.
cel_installed_root() { # -> the installed plane's root; fails when it cannot be told
  if cel_under_suite; then printf '%s' "${CEL_INSTALLED_ROOT:-$CEL_ROOT}"; return 0; fi
  installed_plane_root && return 0
  _cel_linked_worktree "$CEL_ROOT" && return 1
  printf '%s' "$CEL_ROOT"
}
_cel_same_root() { [ "$(readlink -m -- "$1")" = "$(readlink -m -- "$2")" ]; }
cel_box_units_writable() { # -> 0 when this process may write the box's user units
  if [ -z "${CEL_SYSTEMD_DIR:-}" ] && { [ -n "${CEL_TESTING:-}" ] || cel_under_suite; }; then return 1; fi
  local r
  r="$(cel_installed_root)" && _cel_same_root "$r" "$CEL_ROOT"
}
cel_box_units_refusal() { # <what> -> the line a refused writer says
  printf 'not rewriting %s from a non-installed checkout (%s)' "$1" "$CEL_ROOT"
}

# Enable a unit whose file was just written, or that is not enabled yet. ASKED FIRST, since the steward's every tick
# comes here: `systemctl enable` reloads the whole manager even when it changes nothing, and a reload starts each
# waiting timer's OnActiveSec again - gc's own timer ran it once more 3 minutes later, and the hourly labels ran every
# 10 to 15 minutes.
cel_unit_enable() { # <unit> <1 when its file was just written>
  [ "$2" = 1 ] || ! systemctl --user is-enabled --quiet "$1" >/dev/null 2>&1 || return 0
  systemctl --user enable "$1" >/dev/null 2>&1 || true
}

# What a unit points at a cel checkout with, its drop-ins included, one
# "<kind><TAB><path>" per line: exec - each `<root>/bin/cel` its ExecStart*
# lines run; root - an Environment CEL_ROOT=; path - an Environment PATH
# directory whose `cel` is some checkout's bin/cel. %h is read as $HOME, and
# systemd's %%, $$ and \\ unescaped.
cel_unit_refs() { # <unit file>
  local x line p k v dir c pct='%%' dol='$$' bsl='\\' dirs
  local re_q='"([^"]*/bin/cel)"' re_u="(^|[[:space:]'=])([^[:space:]\"']*/bin/cel)([[:space:]\"']|$)"
  local re_e="(^|[[:space:]\"])(CEL_ROOT|PATH)=([^\"[:space:]]*)"
  for x in "$1" "$1.d"/*.conf; do
    [ -f "$x" ] || continue
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line#"${line%%[![:space:]]*}"}"
      case "$line" in
        ExecStart*=*)
          line="${line#*=}"
          while [[ $line =~ $re_q ]]; do
            p="${BASH_REMATCH[1]}"; line="${line/"${BASH_REMATCH[0]}"/ }"
            [[ $p == %h/* ]] && p="$HOME/${p#%h/}"
            printf 'exec\t%s\n' "$p"
          done
          while [[ $line =~ $re_u ]]; do
            p="${BASH_REMATCH[2]}"; line="${line/"${BASH_REMATCH[2]}"/ }"
            [[ $p == %h/* ]] && p="$HOME/${p#%h/}"
            printf 'exec\t%s\n' "$p"
          done ;;
        Environment=*)
          line="${line#Environment=}"
          while [[ $line =~ $re_e ]]; do
            k="${BASH_REMATCH[2]}" v="${BASH_REMATCH[3]}"; line="${line/"${BASH_REMATCH[0]}"/ }"
            v="${v//"$pct"/%}"; v="${v//"$dol"/\$}"; v="${v//"$bsl"/\\}"
            if [ "$k" = CEL_ROOT ]; then
              [[ $v == %h/* ]] && v="$HOME/${v#%h/}"
              printf 'root\t%s\n' "$v"
              continue
            fi
            IFS=: read -r -a dirs <<<"$v"
            for dir in "${dirs[@]}"; do
              [[ $dir == %h/* ]] && dir="$HOME/${dir#%h/}"
              [ -x "$dir/cel" ] || continue
              c="$(readlink -f -- "$dir/cel")"
              if [ "${c%/bin/cel}" != "$c" ]; then printf 'path\t%s\n' "$dir"; fi
            done
          done ;;
      esac
    done < "$x"
  done
}
# The ones outside the installed plane: what a unit runs, or runs under, that
# no `cel update` moves. Nothing when the installed plane cannot be told.
cel_unit_foreign_refs() { # <unit file> -> "<kind><TAB><path>" lines
  local inst kind p r
  [ -e "$1" ] || [ -d "$1.d" ] || return 0
  inst="$(cel_installed_root)" || return 0
  while IFS=$'\t' read -r kind p; do
    case "$kind" in
      exec) r="${p%/bin/cel}" ;;
      root) r="$p" ;;
      *) r="$(readlink -f -- "$p/cel")"; r="${r%/bin/cel}" ;;
    esac
    _cel_same_root "$r" "$inst" || printf '%s\t%s\n' "$kind" "$p"
  done < <(cel_unit_refs "$1")
}
cel_unit_foreign_cels() { # <unit file> -> the foreign cels its ExecStart runs
  cel_unit_foreign_refs "$1" | awk -F'\t' '$1 == "exec" { print $2 }'
}
