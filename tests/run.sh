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

# THE KERNEL FENCE'S ENTRY POINT. Every test process is started through this runner's own
# `--fence-ns` mode (a copy of this file in a fixture checkout carries it along).
# THE KERNEL FENCE (CONTRIBUTING.md, "Network and home"). tests/run.sh starts every test
# process, and the file-level shell that sources a test file, through this script:
#
#   tests/run.sh --fence-ns <net|keepnet> <allowed paths, colon-separated> <swept folders, colon-separated> -- <cmd> [args...]
#
# It needs no privilege: an unprivileged user namespace owns the others it makes.
#   - a new network namespace, `net` mode: its only interface is its own loopback, brought
#     up here. Nothing of the box answers on 127.0.0.1 (the model gateway, the dashboard),
#     no address outside loopback is routable, and a server a test starts for itself on
#     loopback works. `keepnet` (a test that named a host beyond loopback with `# network:`)
#     is a namespace of its own too, whose only way out is the runner's proxy: the fence
#     bridges the namespace's loopback to the proxy's socket (_CEL_FENCE_PROXY, _FENCE_CMD_WRAP).
#   - a new mount namespace in which the swept folders (the owner's real
#     home and the real XDG folders) is hidden - a directory is covered by an empty tmpfs,
#     the Docker daemon's socket by /dev/null - except the allowed paths (the checkout, the run's directory,
#     the toolchains, the tools on PATH) and the folders that lead to them. A test that
#     reads the real home by absolute path reads nothing.
#   - a new pid namespace with its own /proc, so /proc/<pid>/root of a process outside
#     (which still sees the real home) is not there to read.
# NOT FENCED: the Rust half of the gate (`cargo test --locked` and the dependency fence, `_suite_cargo`) is not a test
# file's process. It runs as the runner's own child in the box's build slot, with the real home, network and suite grant.
# Nor is the sandbox test image's build (_suite_image_prebuild): the runner's own child, before any test, with its
# caller's environment, so it can pull its base images; the docker tests that use the image only reuse it.
# The command then runs as the caller's own user (a nested user namespace maps the same
# uid back), not as the root a bare `unshare -r` makes: cel refuses to run as root.
# Fails closed: a step of the fence that does not work stops with status 98 and the command is not run.
# A command that does run exits with its own status; when bubblewrap itself cannot make the namespaces,
# bubblewrap's status (1) is the one the command exits with.
# THE COMMAND'S WRAPPER, RUN INSIDE THE NAMESPACES by both tools. A keepnet fence hands its command the
# runner's proxy: a bridge (tests/lib/fence-proxy.py) to the proxy's socket (_CEL_FENCE_PROXY) listens on this
# namespace's own loopback, the proxy variables point at it, and the bridge ends with the command. A fence with
# no _CEL_FENCE_PROXY runs the command as it is.
_FENCE_CMD_WRAP='
if [ -n "${_CEL_FENCE_PROXY:-}" ]; then
  _fb_port="$_CEL_FENCE_PROXY.port"; rm -f -- "$_fb_port"
  python3 "$_CEL_FENCE_BRIDGE" bridge "$_CEL_FENCE_PROXY" "$_fb_port" & _fb_pid=$!
  for _fb_i in $(seq 1 200); do [ -s "$_fb_port" ] && break; sleep 0.05; done
  [ -s "$_fb_port" ] || { echo "cel test fence: the proxy bridge did not start - the command was not run" >&2; kill "$_fb_pid" 2>/dev/null; exit 98; }
  _fb_url="http://127.0.0.1:$(cat "$_fb_port")"
  _fb_np="localhost,127.0.0.1,127.0.0.2,127.0.0.3,0.0.0.0,::1,127.0.0.0/8"
  [ -z "${NO_PROXY:-}" ] || _fb_np="$_fb_np,$NO_PROXY"
  export http_proxy="$_fb_url" HTTP_PROXY="$_fb_url" https_proxy="$_fb_url" HTTPS_PROXY="$_fb_url" \
    all_proxy="$_fb_url" ALL_PROXY="$_fb_url" no_proxy="$_fb_np" NO_PROXY="$_fb_np" NODE_USE_ENV_PROXY=1
  export CEL_SUITE_PROXY_LOG="$_CEL_FENCE_PROXY.log"
  unset _CEL_FENCE_PROXY _CEL_FENCE_BRIDGE
  "$@"; _fb_rc=$?; kill "$_fb_pid" 2>/dev/null; exit "$_fb_rc"
fi
"$@"; exit $?'
_suite_fence_main() { # --fence-ns was shifted off: <net|keepnet> <allowed> <swept> -- <cmd...>
  stash_dir=""
  _stash_drop() { # <stash dir>: unmount what the unshare cover moved in there, then remove it. A placeholder
    # with a mount still on it is never removed: removing it would delete the file that is mounted over it.
    local e
    command -v mountpoint >/dev/null 2>&1 || return 0
    for e in "$1"/*; do
      [ -e "$e" ] || continue
      umount -R -n "$e" 2>/dev/null
      mountpoint -q "$e" && continue
      rmdir "$e" 2>/dev/null || rm -f -- "$e"
    done
    rmdir "$1" 2>/dev/null
  }
  fail() { [ -z "$stash_dir" ] || _stash_drop "$stash_dir"; printf 'cel test fence: %s - the command was not run (CONTRIBUTING.md, "Network and home")\n' "$*" >&2; exit 98; }
  [ "$#" -ge 4 ] && [ "$4" = -- ] || fail "bad arguments"
  mode="$1" allow="$2" sweep="$3"; shift 4
  # The tool installs the runner keeps READ ONLY (_CEL_FENCE_RO, colon-separated): allowed like any path, and bound
  # with --ro-bind (remounted read-only on the unshare path). ro_paths is ":path:" for each one.
  ro_paths=":"
  is_ro() { [[ "$ro_paths" == *":$1:"* ]]; }
  case "$mode" in net|keepnet) [ "$#" -ge 1 ] || fail "no command" ;; plan|static) ;; *) fail "unknown mode $mode" ;; esac

  # Which tool makes the namespaces: bubblewrap where it is installed and works (this box's
  # AppArmor allows it while it restricts a bare `unshare`), else unshare. The runner's
  # preflight picks the first that works and passes its name in _CEL_FENCE_TOOL.
  tool="${_CEL_FENCE_TOOL:-}"
  if [ -z "$tool" ]; then
    if command -v bwrap >/dev/null 2>&1; then tool=bwrap; else tool=unshare; fi
  fi
  case "$mode" in plan|static) tool=bwrap ;; esac
  case "$tool" in bwrap|unshare) ;; *) fail "unknown tool $tool" ;; esac

  # A swept folder is covered WHOLE by an empty tmpfs and what is allowed inside it is bound
  # back: a handful of mounts or arguments whatever the folder holds (a real home holds
  # thousands of entries; bwrap takes at most 9000 arguments).
  declare -a allowed=() bargs=() roots=() links=()
  # THE STATIC ANSWERS, ASKED ONCE PER RUN. Every test's fence used to ask realpath about each allowed and swept folder
  # (about eighty processes a test) for answers that cannot change within a run: the folders are the box's, the checkout's
  # and the run's, fixed when it starts. The runner records them once (`--fence-ns static`, with _CEL_FENCE_RECORD) and
  # each test's fence reads them back (_CEL_FENCE_STATIC). Only those static inputs are read from the record; the links
  # in the swept folders are still looked at fresh for every test, as before. With no record, every answer is asked.
  declare -A _fs_m=() _fs_p=() _fs_g=()
  if [ -n "${_CEL_FENCE_STATIC:-}" ] && [ -z "${_CEL_FENCE_RECORD:-}" ] && [ -r "$_CEL_FENCE_STATIC" ]; then
    local _fk _fa _fb
    while IFS=$'\t' read -r _fk _fa _fb; do
      [ -n "$_fa" ] || continue
      case "$_fk" in m) _fs_m["$_fa"]="$_fb" ;; p) _fs_p["$_fa"]="$_fb" ;; g) _fs_g["$_fa"]="$_fb" ;; esac
    done < "$_CEL_FENCE_STATIC"
  fi
  _fence_record() { [ -z "${_CEL_FENCE_RECORD:-}" ] || printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$_CEL_FENCE_RECORD"; }
  _RP=""
  rp_m() { # <path> -> _RP: realpath -m -- <path>, a static answer
    if [ -n "${_fs_m[$1]+x}" ]; then _RP="${_fs_m[$1]}"; return 0; fi
    _RP="$(realpath -m -- "$1")"; _fence_record m "$1" "$_RP"
  }
  rp_p() { # <path> -> _RP: realpath -- <path>, a static answer
    if [ -n "${_fs_p[$1]+x}" ]; then _RP="${_fs_p[$1]}"; return 0; fi
    _RP="$(realpath -- "$1")"; _fence_record p "$1" "$_RP"
  }
  is_allowed() { local a; for a in "${allowed[@]}"; do [ "$1" = "$a" ] && return 0; done; return 1; }
  leads_to_allowed() { local a; for a in "${allowed[@]}"; do case "$a" in "$1"/*) return 0 ;; esac; done; return 1; }
  cover_dir() { # <dir>: an empty read-only folder over it
    if [ "$tool" = bwrap ]; then bargs+=(--perms 0555 --tmpfs "$1")
    else mount -n -t tmpfs -o mode=0555,size=4k tmpfs "$1" 2>/dev/null || fail "cannot hide $1"; fi
  }
  cover_file() { # <file>: an empty file over it, which nothing can connect to (the docker socket)
    if [ "$tool" = bwrap ]; then bargs+=(--ro-bind /dev/null "$1")
    else mount -n --bind /dev/null "$1" 2>/dev/null || fail "cannot hide $1"; fi
  }
  keeps_under() { # <root> -> the allowed paths inside it that exist and sit inside no other kept one
    local a b skip ra
    for a in "${allowed[@]}"; do
      case "$a" in "$1"/*) ;; *) continue ;; esac
      [ -e "$a" ] || continue
      skip=0
      for b in "${allowed[@]}"; do
        [ "$b" != "$a" ] || continue
        case "$b" in "$1"/*) case "$a" in "$b"/*) rp_p "$a"; ra="$_RP"; rp_p "$b"; [ "$ra" != "$_RP${a#"$b"}" ] || skip=1 ;; esac ;; esac
      done
      [ "$skip" = 1 ] || printf '%s\0' "$a"
    done
  }
  cover_root() { # <root>
    local root="$1" a i=0 stash
    local -a keep=()
    while IFS= read -r -d '' a; do keep+=("$a"); done < <(keeps_under "$root")
    if [ "$tool" = bwrap ]; then
      bargs+=(--perms 0555 --tmpfs "$root")
      for a in "${keep[@]}"; do
        rp_p "$a"
        if is_ro "$a"; then bargs+=(--ro-bind "$_RP" "$a"); else bargs+=(--bind "$_RP" "$a"); fi
      done
      return 0
    fi
    # unshare: stash what is kept, cover, then move it back
    stash="$(mktemp -d /tmp/.cel-fence.XXXXXX)" || fail "cannot make a place to stash $root"
    stash_dir="$stash"
    for a in "${keep[@]}"; do
      i=$((i + 1))
      if [ -d "$a" ]; then mkdir "$stash/$i"; else : > "$stash/$i"; fi
      mount -n --rbind "$(realpath -- "$a")" "$stash/$i" 2>/dev/null || fail "cannot keep $a"
    done
    mount -n -t tmpfs -o mode=0755,size=1m tmpfs "$root" 2>/dev/null || fail "cannot hide $root"
    i=0
    for a in "${keep[@]}"; do
      i=$((i + 1))
      mkdir -p "$(dirname "$a")"
      # never over a path that exists: `: >` on a file a first copy already mounts truncates the owner's file
      if [ -d "$stash/$i" ]; then mkdir -p "$a"; else [ -e "$a" ] || : > "$a"; fi
      mount -n --move "$stash/$i" "$a" 2>/dev/null || fail "cannot keep $a"
      if is_ro "$a"; then mount -n -o remount,bind,ro "$a" 2>/dev/null || fail "cannot keep $a read only"; fi
      rmdir "$stash/$i" 2>/dev/null || rm -f "$stash/$i"
    done
    rmdir "$stash" 2>/dev/null
    stash_dir=""
    chmod 0555 "$root" 2>/dev/null
    return 0
  }
  # THE REPO'S GIT FOLDER IS READ-ONLY, EXCEPT THIS CHECKOUT'S OWN RECORD. A linked checkout's git folder (the common dir:
  # refs, objects, config, hooks, packed-refs, worktrees) is the repo every other checkout works from: a test that deleted
  # a branch, wrote a config or added an object there would change it, and `git worktree prune` would deregister the
  # records of the checkouts the fence hides. So the common dir is bound READ ONLY, and this checkout's own record (its
  # --git-dir, where git keeps its index and HEAD) is bound writable again: under bubblewrap and under unshare alike.
  # A main checkout's git folder IS its own record (no other checkout keeps records in it), so nothing is covered there.
  cover_records() {
    local common own
    # the checkout's git folders do not move within a run: their answers are the run's record (_fs_g), asked once
    if [ -n "${_fs_g[common]+x}" ]; then common="${_fs_g[common]}"
    else
      common="$(git -C "$CEL_ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || return 0
      rp_p "$common"; common="$_RP"; _fence_record g common "$common"
    fi
    if [ -n "${_fs_g[own]+x}" ]; then own="${_fs_g[own]}"
    else
      own="$(git -C "$CEL_ROOT" rev-parse --path-format=absolute --git-dir 2>/dev/null)" && rp_p "$own" && own="$_RP" || own=""
      [ -z "$own" ] || _fence_record g own "$own"
    fi
    [ -n "$own" ] && [ "$own" != "$common" ] || return 0
    if [ "$tool" = bwrap ]; then
      bargs+=(--ro-bind "$common" "$common" --bind "$own" "$own")
      return 0
    fi
    # unshare: the same, made here. The own record sits inside the read-only mount, so it is bound again and made
    # writable on its own.
    mount -n --bind "$common" "$common" 2>/dev/null && mount -n -o remount,bind,ro "$common" 2>/dev/null \
      || fail "cannot keep the repo's git folder read only"
    mount -n --bind "$own" "$own" 2>/dev/null && mount -n -o remount,bind,rw "$own" 2>/dev/null \
      || fail "cannot keep this checkout's own record writable"
  }
  plan_covers() {
    local p d r a e t skip
    local -a cand=()
    allowed=(); roots=(); links=()
    IFS=: read -r -a _a <<< "$allow"
    for p in "${_a[@]}"; do
      [ -n "$p" ] && [[ "$p" == /* ]] || continue
      allowed+=("${p%/}")
      rp_m "$p"; r="$_RP"
      [ "$r" = "${p%/}" ] || allowed+=("$r")
    done
    # The tool installs the runner keeps read only: allowed as a path, and recorded as read only.
    IFS=: read -r -a _ro <<< "${_CEL_FENCE_RO:-}"
    for p in "${_ro[@]}"; do
      [ -n "$p" ] && [[ "$p" == /* ]] || continue
      allowed+=("${p%/}"); ro_paths+="${p%/}:"
      rp_m "$p"; r="$_RP"
      [ "$r" = "${p%/}" ] || { allowed+=("$r"); ro_paths+="$r:"; }
    done
    # a path named twice (a tool linked from several PATH folders is named once per link) is one
    # path, kept once: two mounts on one file is how the unshare cover emptied the owner's file
    local -A kept=()
    local -a once=()
    local q
    for q in "${allowed[@]}"; do [ -n "${kept[$q]:-}" ] || { kept[$q]=1; once+=("$q"); }; done
    allowed=("${once[@]}")
    IFS=: read -r -a _s <<< "$sweep"
    for d in "${_s[@]}"; do
      [ -n "$d" ] && [[ "$d" == /* ]] && [ -d "$d" ] || continue
      rp_p "$d"; cand+=("$_RP")
    done
    for d in "${cand[@]}"; do
      skip=0
      for a in "${allowed[@]}"; do case "$d" in "$a"|"$a"/*) skip=1 ;; esac; done
      for r in "${cand[@]}"; do case "$d" in "$r"/*) skip=1 ;; esac; done
      for r in "${roots[@]}"; do [ "$d" != "$r" ] || skip=1; done
      [ "$skip" = 1 ] || roots+=("$d")
    done
    # THE HIDDEN FOLDERS (_CEL_FENCE_HIDE, colon-separated): a folder no test may see, whatever its parent. It is covered
    # whole in every namespace, even inside an allowed path (the run's own directory), and only what an allowed path names
    # under it is kept: a proxy socket's folder, for the one test that owns the socket (_suite_ns).
    IFS=: read -r -a _hd <<< "${_CEL_FENCE_HIDE:-}"
    for d in "${_hd[@]}"; do
      [ -n "$d" ] && [[ "$d" == /* ]] && [ -d "$d" ] || continue
      rp_p "$d"; r="$_RP"
      skip=0
      for a in "${roots[@]}"; do [ "$r" != "$a" ] || skip=1; done
      [ "$skip" = 1 ] || roots+=("$r")
    done
    # a link in a swept folder to a folder outside every swept one: the target is covered as well
    for d in "${roots[@]}"; do
      while IFS= read -r -d '' e; do
        t="$(realpath -- "$e" 2>/dev/null)" || continue
        [ -d "$t" ] || continue
        skip=0
        for r in "${roots[@]}"; do case "$t" in "$r"|"$r"/*) skip=1 ;; esac; done
        for a in "${allowed[@]}"; do case "$t" in "$a"|"$a"/*) skip=1 ;; esac; done
        ! leads_to_allowed "$t" || skip=1
        [ "$skip" = 1 ] || links+=("$t")
      done < <(find "$d" -maxdepth 1 -type l -print0 2>/dev/null)
    done
    # A home can hold thousands of links to folders (a farm of worktrees, say): past 200 they
    # are covered by their parent folder where it is no shallower than three levels and holds
    # nothing allowed, and past 500 covers the rest stay as they are, said on stderr. The
    # arguments bwrap takes are bounded (9000), and so is what is mounted for unshare.
    if [ "${#links[@]}" -gt 200 ]; then
      local -A seen=()
      local -a grouped=()
      for t in "${links[@]}"; do
        d="$(dirname "$t")"
        if [ "$(awk -F/ '{print NF - 1}' <<< "$d")" -ge 3 ] && ! leads_to_allowed "$d" && ! is_allowed "$d"; then t="$d"; fi
        [ -z "${seen[$t]:-}" ] || continue
        seen[$t]=1; grouped+=("$t")
      done
      links=("${grouped[@]}")
    fi
    if [ "${#links[@]}" -gt 500 ]; then
      printf 'cel test fence: %s links in the swept folders lead to folders of their own; %s of them stay uncovered\n' "${#links[@]}" "$(( ${#links[@]} - 500 ))" >&2
      links=("${links[@]:0:500}")
    fi
    # THE DOCKER DAEMON'S SOCKET IS COVERED: a connection to it runs containers as root (the docker group is
    # root on this box), so a test that reached it would reach the network and the real home. The cover is an
    # empty file, which a connect is refused by. A file that opts in with a `# docker:` line keeps the socket:
    # the runner says so with _CEL_FENCE_DOCKER=1, for its own tests of the Docker engine.
    local s rs
    local -a docks=()
    if [ "${_CEL_FENCE_DOCKER:-}" != 1 ]; then
      for s in /var/run/docker.sock /run/docker.sock; do
        [ -S "$s" ] || continue
        rp_p "$s"; rs="$_RP"
        [[ " ${docks[*]} " == *" $rs "* ]] || docks+=("$rs")
      done
    fi
    for s in "${docks[@]}"; do cover_file "$s"; done
    for d in "${roots[@]}"; do cover_root "$d"; done
    for t in "${links[@]}"; do cover_dir "$t"; done
  }

  if [ "$mode" = plan ] || [ "$mode" = static ]; then
    # `plan`: what the covers would be, as bubblewrap's arguments, one per line. Nothing is
    # made or run: it is how a fence is checked from inside another (none can be nested).
    # `static`: the same asked once, so that their answers are recorded (_CEL_FENCE_RECORD); nothing printed.
    plan_covers
    cover_records
    if [ "$mode" = plan ]; then [ "${#bargs[@]}" -eq 0 ] || printf '%s\n' "${bargs[@]}"; fi
    exit 0
  fi
  # The marker that says the command is fenced is the suite grant: it goes in the ENVIRONMENT
  # of what is run, never in an argument (bwrap and unshare live as long as the test, and a
  # process's arguments are readable by every user).
  export _CEL_IN_FENCE="${CEL_SUITE_GRANT:-}"
  if [ "$tool" = bwrap ]; then
    plan_covers
    cover_records
    local -a net=()
    net=(--unshare-net)
    # the preflight asks for the whole argument list to be kept, to say what a refusal was about
    [ -z "${_CEL_FENCE_ARGS_FILE:-}" ] || printf '%s\n' "${bargs[@]}" > "$_CEL_FENCE_ARGS_FILE" 2>/dev/null
    [ "${#bargs[@]}" -le 4000 ] || fail "the covers need ${#bargs[@]} bubblewrap arguments (at most 4000)"
    # bwrap's own init is pid 1; the command is not its direct child (a test's $PPID is a real
    # process above 1, as under the runner's `timeout`: tests build proc fixtures around it).
    # The uid stays the caller's; --unshare-net brings the namespace's own loopback up.
    unset _CEL_FENCE_DOCKER _CEL_FENCE_RO _CEL_FENCE_HIDE _CEL_FENCE_STATIC _CEL_FENCE_RECORD
    exec bwrap --unshare-user --unshare-pid "${net[@]}" --die-with-parent \
      --bind / / --dev-bind /dev /dev --proc /proc "${bargs[@]}" \
      -- /bin/bash -c "$_FENCE_CMD_WRAP" _ "$@"
  fi

  if [ -z "${_CEL_FENCE_INNER:-}" ]; then
    uid="$(id -u)" gid="$(id -g)"
    flags=(-Urmpf --mount-proc --kill-child)
    flags+=(-n)
    exec unshare "${flags[@]}" /usr/bin/env _CEL_FENCE_INNER=1 _CEL_FENCE_UID="$uid" _CEL_FENCE_GID="$gid" \
      /bin/bash "${BASH_SOURCE[0]}" --fence-ns "$mode" "$allow" "$sweep" -- "$@"
  fi

  uid="$_CEL_FENCE_UID" gid="$_CEL_FENCE_GID"
  unset _CEL_FENCE_INNER _CEL_FENCE_UID _CEL_FENCE_GID

  if [ "$mode" = net ] || [ "$mode" = keepnet ]; then
    if command -v ip >/dev/null 2>&1; then
      ip link set lo up 2>/dev/null || fail "cannot bring the namespace's loopback up"
    else
      python3 -c 'import fcntl, socket, struct
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
flags = struct.unpack("16sh", fcntl.ioctl(s, 0x8913, struct.pack("16sh", b"lo", 0)))[1]
fcntl.ioctl(s, 0x8914, struct.pack("16sh", b"lo", flags | 1))' || fail "cannot bring the namespace's loopback up"
    fi
  fi
  plan_covers
  cover_records
  unset _CEL_FENCE_DOCKER _CEL_FENCE_RO _CEL_FENCE_HIDE _CEL_FENCE_STATIC _CEL_FENCE_RECORD

  # This process is the namespace's init (pid 1, whose parent is nothing). The command is
  # not it, nor its direct child: a test's $PPID is a real process above 1, as it was under
  # the runner's `timeout`, because tests build proc fixtures around it.
  ( unshare -U "--map-user=$uid" "--map-group=$gid" -- /bin/bash -c "$_FENCE_CMD_WRAP" _ "$@"; exit $? ) &
  wait "$!"
  exit $?
}
if [ "${1:-}" = --fence-ns ]; then shift; _suite_fence_main "$@"; exit 98; fi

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
      # code the caller has every node and python load first (omp's helper shells
      # do): it lies in the real home, which the fence hides, so each would fail
      NODE_OPTIONS|NODE_PATH|PYTHONPATH|PYTHONSTARTUP|PYTHONHOME) unset "$v" ;;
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
# the box's real runtime folder (rex, dbus and agent sockets live there), before the run's own replaces it
_suite_real_runtime="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
_suite_caller_env=()
for _v in $(compgen -e); do _suite_caller_env+=("$_v=${!_v}"); done
unset _v
# A RUNNER INSIDE A SUITE: its caller is a test, whose PATH holds the fence's sentinels
# and the test's stand-ins for the box's programs. Taken before the clearing below, which
# drops CEL_SUITE_FENCE with the other CEL_* names.
_suite_caller_nested=0
[ -n "${CEL_SUITE_FENCE:-}" ] && _suite_caller_nested=1
# ALREADY INSIDE A FENCE? A runner a test starts (a suite in a suite) stands in the namespaces
# of the test that started it: where AppArmor lets only bubblewrap itself make a user namespace
# (Ubuntu 24.04), nothing inside a fence can make another. It reuses the one it is in, and says
# so - but only when everything that can be checked is true, because reuse leaves the run with
# no namespaces of its own. (1) The marker the fence puts on every process it runs
# (_CEL_IN_FENCE) is the suite grant this process holds. (2) That grant is the one the outer
# run's file holds, that file is beside the path of a tests/run.sh, and a runner HOLDS AN EXCLUSIVE LOCK ON IT NOW (a
# flock it keeps for its whole life; a file somebody wrote has no holder). (3) The
# loopback listener the outer runner started on the box's loopback - its port read from the
# outer run's own .canary-port file, never from the environment - REFUSES this process, and
# this process's network namespace is not the one the outer runner wrote to .netns: it really
# is in a network namespace of its own. A same-user process that writes those files, holds the
# lock itself and sits in such a namespace is accepted: nothing here stops a same-user forger
# who does all that on purpose, and it would then have nothing the user did not already have.
# (4) This process's network namespace lists the loopback alone (/proc/self/net/dev): a run on the host, whose
# namespace has the box's own interfaces, never reuses a fence, whatever files it finds. Inside a fence the
# namespace is loopback alone, so a run inside a fence is not affected.
_suite_flock() { local f=/usr/bin/flock rc=0; [ -x "$f" ] || f=flock; "$f" "$@" || rc=$?; return "$rc"; }
_suite_lock_held() { # <file>: 0 when an exclusive lock is held on it (a shared probe: see the runner's lock below)
  local rc=0
  _suite_flock -s -n -E 200 "$1" /bin/true 2>/dev/null || rc=$?
  [ "$rc" -eq 200 ]
}
_suite_already_fenced=0
_suite_reused_fence=""
if [ -n "${_CEL_IN_FENCE:-}" ] && [ "${_CEL_IN_FENCE}" = "${CEL_SUITE_GRANT:-}" ] && [ "${#_CEL_IN_FENCE}" -ge 32 ] \
   && [[ "${CEL_SUITE_FENCE:-}" == /* ]] && [ -f "$CEL_SUITE_FENCE/.token" ] && [ ! -L "$CEL_SUITE_FENCE/.token" ] && [ -O "$CEL_SUITE_FENCE/.token" ] \
   && [ "$(cat "$CEL_SUITE_FENCE/.token" 2>/dev/null)" = "$_CEL_IN_FENCE" ] \
   && [ -f "$CEL_SUITE_FENCE/.runner" ] && [ ! -L "$CEL_SUITE_FENCE/.runner" ] && [[ "$(cat "$CEL_SUITE_FENCE/.runner" 2>/dev/null)" == */tests/run.sh ]] \
   && _suite_lock_held "$CEL_SUITE_FENCE/.token" \
   && [ "$(awk 'NR > 2 { sub(/:.*/, "", $1); if ($1 != "lo") n++ } END { print n + 0 }' /proc/self/net/dev 2>/dev/null)" = 0 ] \
   && _sf_port="$(cat "$CEL_SUITE_FENCE/.canary-port" 2>/dev/null)" && [[ "$_sf_port" =~ ^[0-9]+$ ]] \
   && ! (exec 3<>"/dev/tcp/127.0.0.1/$_sf_port") 2>/dev/null \
   && _sf_host="$(cat "$CEL_SUITE_FENCE/.netns" 2>/dev/null)" && _sf_me="$(readlink /proc/self/ns/net 2>/dev/null)" \
   && [ -n "$_sf_host" ] && [ -n "$_sf_me" ] && [ "$_sf_me" != "$_sf_host" ]; then
  _suite_already_fenced=1
  _suite_reused_fence="$CEL_SUITE_FENCE"
fi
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
# THE CALLER'S OWN ENVIRONMENT, WITHOUT A CREDENTIAL: what the runner's children that are not tests run with (the
# leak check's reads, the sandbox image build), as NAME=value words in _suite_envw.
_suite_caller_env_kept() {
  local kv
  _suite_envw=()
  for kv in "${_suite_caller_env[@]}"; do _suite_provider_name "${kv%%=*}" || _suite_envw+=("$kv"); done
}
# The fence's per-file docker opt-in is set below, per test, from the file's own `# docker:` line; one
# inherited from the caller would uncover the socket for the whole run.
unset _CEL_FENCE_DOCKER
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
# depends only on the file list, tests/shard-times.txt (the seconds each file
# took in CI, as CEL_TEST_TIMES records them) and the two tables below - never on
# the machine or the run. A file the list does not name yet weighs the mean of
# those it does. Parts are always computed over the whole suite, so a file filter
# narrows a part rather than moving a file into another one.
#
# THE TIME OF A PART, as the planner models it (CI's suite step runs it that way):
# the pool's files run two at a time, longest first, each starting on the lane
# that frees first (CI's runners have two CPUs, so two files at a time); the
# serial files run alone after the pool has drained; and each setup below is
# built once, in the part's own job, however many of its files need it. A part's
# modelled seconds are the pool's two-lane makespan, plus its serial files, plus
# its setups.
#
# THE PLANNER places the files that need a setup first, then the rest, each
# group longest first (names break ties), each on the part whose modelled
# seconds that file raises least (the lower part number breaks a tie). So a
# file longer than an even share sets its part's time, and shorter files fill
# the other lane beside it. A setup is charged to a part only when the part has
# a file that needs it; placing those files first keeps them off the parts that
# the rest have already filled.
SHARD_TIMES="$CEL_ROOT/tests/shard-times.txt"
# THE FILES THAT RUN ALONE. Independent files run side by side in the pool, a
# few do not: they share something - a wall clock they measure, a box-wide
# process table they sweep - and run alone after the pool has drained. Each is
# listed here with the reason (SERIAL_FILES).
#   suite-lock.test.sh - asserts wall-clock overlap of two suites; load from
#                        neighbours turns "did they queue" into noise
#   orphans.test.sh    - sweeps and counts processes box-wide
#   memory.test.sh     - measures process memory and trees box-wide
SERIAL_FILES=" suite-lock.test.sh orphans.test.sh memory.test.sh "
# THE SETUPS A PART PAYS FOR ONCE. Some files need something built or installed
# before their first test runs. CI does it in the part's own job, once, before
# the suite step (.github/workflows/ci.yml: the sandbox image, the gc parity
# base's runtime, the QA recorder's tools), so the planner charges a setup's
# seconds to each part that holds one of its users, once however many do.
# One line each: <setup> <seconds> <users>. A <users> under lib/ is a helper:
# its users are the files that reach it, as `--using` finds them, which is how
# CI decides to build it. Any other <users> is a test file, held by exact name
# (CI installs the QA tools when that file is in the part, and a file that only
# mentions its name, like guard-roles, does not need them). The seconds are the
# CI steps' own times (23 December 2026).
#   sandbox-image  56  lib/sandbox-image.sh   sandbox-docker and sandbox-image
#   gc-parity-base 33  lib/gc-parity-base.sh  gc-parity
#   qa-tools       20  qa-record.test.sh      qa-record
#   qa-tools       20  dash-speed.test.sh     dash-speed (the same Chrome, from CEL_TEST_CHROME)
#   qa-tools       20  dash-speed-buttons.test.sh  dash-speed-buttons
_SUITE_SETUPS='
sandbox-image  56  lib/sandbox-image.sh
gc-parity-base 33  lib/gc-parity-base.sh
qa-tools       20  qa-record.test.sh
qa-tools       20  dash-speed.test.sh
qa-tools       20  dash-speed-buttons.test.sh
'
_suite_shard_of() { # <n> <file basename>... -> "<part>\t<file>" per file, in the order the planner placed them (longest first)
  local n="$1"; shift
  local name secs user f line setsec="" needs=""
  local -a paths=()
  for f in "$@"; do paths+=("$CEL_ROOT/tests/$f"); done
  while read -r name secs user; do
    case "$name" in ''|\#*) continue ;; esac
    setsec+="$name=$secs "
    case "$user" in
      lib/*) for line in $(_suite_users "$CEL_ROOT/tests/$user" "${paths[@]}"); do needs+="${line##*/}=$name "; done ;;
      *) needs+="$user=$name " ;;
    esac
  done <<<"$_SUITE_SETUPS"
  printf '%s\n' "$@" | LC_ALL=C awk -v n="$n" -v times="$SHARD_TIMES" -v serial="$SERIAL_FILES" \
      -v setsec="$setsec" -v needs="$needs" '
    function before(a, b) { return wt[a] > wt[b] || (wt[a] == wt[b] && a < b) }
    # the order files are placed in: those that need a setup first (while every part is still light enough to take
    # one), then the rest; each group longest first
    function order_before(a, b) { if ((a in setof) != (b in setof)) return (a in setof); return before(a, b) }
    # the modelled seconds of a part: the two-lane makespan of its pool files, its serial files, and each setup once
    function part_seconds(arr, k,    i, j, t, np, l1, l2, sum, m, sl, pool, seen) {
      np = 0
      for (i = 1; i <= k; i++) if (!(arr[i] in ser)) pool[++np] = arr[i]
      for (i = 2; i <= np; i++) { t = pool[i]; for (j = i - 1; j >= 1 && before(t, pool[j]); j--) pool[j + 1] = pool[j]; pool[j + 1] = t }
      l1 = 0; l2 = 0
      for (i = 1; i <= np; i++) { if (l1 <= l2) l1 += wt[pool[i]]; else l2 += wt[pool[i]] }
      sum = (l1 > l2) ? l1 : l2
      for (i = 1; i <= k; i++) if (arr[i] in ser) sum += wt[arr[i]]
      for (i = 1; i <= k; i++) if (arr[i] in setof) {
        m = split(setof[arr[i]], sl, " ")
        for (j = 1; j <= m; j++) if (!(sl[j] in seen)) { seen[sl[j]] = 1; sum += sec[sl[j]] }
      }
      return sum
    }
    BEGIN {
      m = split(setsec, ss, " "); for (i = 1; i <= m; i++) { split(ss[i], kv, "="); sec[kv[1]] = kv[2] + 0 }
      m = split(needs, ns, " "); for (i = 1; i <= m; i++) { split(ns[i], kv, "="); setof[kv[1]] = setof[kv[1]] " " kv[2] }
      m = split(serial, sx, " "); for (i = 1; i <= m; i++) ser[sx[i]] = 1
      while ((getline line < times) > 0) {
        if (line ~ /^[ \t]*(#|$)/) continue
        split(line, a, /[ \t]+/); w[a[2]] = a[1] + 0; known++; listed += a[1]
      }
    }
    { f[NR] = $0 }
    END {
      def = known ? listed / known : 1
      for (i = 1; i <= NR; i++) wt[f[i]] = (f[i] in w) ? w[f[i]] : def
      for (i = 1; i <= NR; i++) ord[i] = i
      for (i = 2; i <= NR; i++) {
        k = ord[i]
        for (j = i - 1; j >= 1 && order_before(f[k], f[ord[j]]); j--) ord[j + 1] = ord[j]
        ord[j + 1] = k
      }
      for (s = 1; s <= n; s++) cnt[s] = 0
      for (r = 1; r <= NR; r++) {
        x = f[ord[r]]
        best = 0
        for (s = 1; s <= n; s++) {
          k = 0
          for (i = 1; i <= cnt[s]; i++) tmp[++k] = mem[s, i]
          tmp[++k] = x
          v = part_seconds(tmp, k)
          if (best == 0 || v < bestv) { best = s; bestv = v }
        }
        cnt[best]++; mem[best, cnt[best]] = x
        print best "\t" x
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
turn-errors.test.py    run by turn-errors.test.sh
claude-idle-native.py  opt-in, by hand: a real installed Claude (see its header)
http-server.test.mjs   run by http-server.test.sh, and by the CI dashboard job
pulls-media.test.mjs   run by pulls-media.test.sh (the Pull requests visuals and checks)
bots-run.test.mjs      run by bots-run.test.sh
bots.test.mjs          run by bots.test.sh
qa-record-loaded.test.mjs  run by qa-record.test.sh (the QA recorder waiting for a loaded dashboard page)
qa-record-pixels.test.mjs  run by qa-record.test.sh (comparing two pictures and two texts)
qa-record-clock.test.mjs   run by qa-record.test.sh (the clock a recorded page starts with)
qa-record-chrome.test.mjs  run by qa-record.test.sh (a real Chrome ends with the recorder; SKIP where there is none)
qa-owed.test.mjs           run by qa-record.test.sh (when a builder is asked, as the dashboard reads it)
qa-owed-cases.json         the table both sides of that rule are held to
bots-session.test.mjs  run by bots-session.test.sh
bots-readers.test.mjs  run by bots-readers.test.sh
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
# THE POOL'S START ORDER: longest first, names breaking ties, a file the list does not name weighing the mean of those it
# does (as the planner weighs it). Not the planner's placement order, which puts files that need a setup first.
_suite_longest_first() { # <file basename>... -> the same names, longest first, one per line
  printf '%s\n' "$@" | LC_ALL=C awk -v times="$SHARD_TIMES" '
    BEGIN { while ((getline line < times) > 0) { if (line ~ /^[ \t]*(#|$)/) continue; split(line, a, /[ \t]+/); w[a[2]] = a[1] + 0; known++; listed += a[1] } }
    { f[NR] = $0 }
    END {
      def = known ? listed / known : 1
      for (i = 1; i <= NR; i++) wt[f[i]] = (f[i] in w) ? w[f[i]] : def
      for (i = 1; i <= NR; i++) ord[i] = i
      for (i = 2; i <= NR; i++) {
        k = ord[i]
        for (j = i - 1; j >= 1 && (wt[f[ord[j]]] < wt[f[k]] || (wt[f[ord[j]]] == wt[f[k]] && f[ord[j]] > f[k])); j--) ord[j + 1] = ord[j]
        ord[j + 1] = k
      }
      for (i = 1; i <= NR; i++) print f[ord[i]]
    }'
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
# only in the shard that uses it (.github/workflows/ci.yml), and a run builds
# it before its first test when one of its files does (_suite_image_prebuild). A test reaches
# such a file directly or through a helper that does, at any depth, so
# `--using <file>` keeps the files that name it, or name any helper under
# tests/ (a file that is not tests/*.test.sh) that reaches it. By name: a
# file that merely mentions one is kept too, which costs a build, never a
# test without what it needs. The runner is no helper: it names the image
# helper to build it, and every test names the runner.
_suite_using() { # <path> - the basenames that reach it: its own, then every helper's that does, one per line
  local target="$1" f grown=1
  local -a helpers=() pats=(-e "${1##*/}")
  local -A held=([$target]=1)
  while IFS= read -r -d '' f; do
    [[ "$f" == "$CEL_ROOT/tests/"*.test.sh && "${f%/*}" == "$CEL_ROOT/tests" ]] || [ "$f" = "$CEL_ROOT/tests/run.sh" ] || helpers+=("$f")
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
_suite_users() { # <path> <file>... -> each file that uses <path> (_suite_using), one per line
  local f
  local -a pats=()
  while IFS= read -r f; do pats+=(-e "$f"); done < <(_suite_using "$1")
  shift
  for f in "$@"; do grep -qF "${pats[@]}" "$f" && printf '%s\n' "$f"; done
  return 0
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
  mapfile -t FILES < <(_suite_users "$USING" "${FILES[@]}")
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
# times the order is the files' own. Read here, before the lock is taken. This
# is the pool's start order only: the planner places files in another order (a
# file that needs a setup first), which is not the order they run in.
_SUITE_BY_TIME="$(_suite_longest_first "${FILES[@]##*/}")"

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
  [ -z "${_SUITE_GRANT_FD:-}" ] || exec {_SUITE_GRANT_FD}<&-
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
# A FILE THAT TESTS THE DOCKER ENGINE says so in a `# docker: <reason>` line: its tests keep the
# daemon's socket, which the fence covers for every other test (the daemon's group is root). Its
# tests run no less fenced otherwise; the reason is what a reader needs to judge the opt-in.
_suite_docker_ok() { # <file> -> 0 when the file opts in to the Docker daemon
  grep -qE '^# docker: [^[:space:]]' "$1" 2>/dev/null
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

# A MAIN CHECKOUT'S GIT FOLDER IS ITS OWN RECORD, so the fence cannot keep it read only (cover_records): a test run from here
# could change the repo every linked worktree of it works from. Never silently: one line, when the repo has linked worktrees.
_suite_main_checkout_note() {
  local g c
  g="$(git -C "$CEL_ROOT" rev-parse --path-format=absolute --git-dir 2>/dev/null)" || return 0
  c="$(git -C "$CEL_ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || return 0
  [ "$(realpath -- "$g")" = "$(realpath -- "$c")" ] || return 0
  [ -n "$(ls -A "$c/worktrees" 2>/dev/null)" ] || return 0
  printf "tests/run.sh: this checkout's git folder is not protected; run from a worktree (%s is the main checkout of a repo with linked worktrees)\n" "$CEL_ROOT" >&2
}
[ "$LIST_ONLY" = 1 ] || _suite_main_checkout_note

_suite_lock_take

# Put every fixture under one per-run directory and remove it on exit or
# interruption. Individual tests can fail before their own cleanup; retaining
# whole temporary Git repositories across runs would exhaust temporary storage.
# THE RUN'S FOLDER: it goes when the run ends by any route, from the moment it exists, so a TERM or exit during
# the setup below leaves nothing. The full trap set further down replaces these traps. The helper lives in this
# file, not in tests/lib: a copy of the runner (the suites that run one in a scratch tree) carries only this file.
# BEGIN SUITE TMP
# THE SCRATCH FOLDER OF A TEST RUN. suite_tmp_make makes it under TMPDIR (~/.cache/cel-tmp on the box) and exports
# it as TMPDIR; from that moment the folder goes when the process ends by any route - its exit, a TERM (143) or an
# INT (130). Only a folder named cel-tests.* is ever removed here. A SIGKILL cannot run the trap: cel gc sweeps what
# that leaves a day later (rust/crates/cel-gc/src/scratch.rs).
#   suite_tmp_make <name> [<exit command>]   the folder is <TMPDIR>/<name>.XXXXXX; the command runs before each removal
suite_tmp_remove() {
  case "${TMPDIR##*/}" in cel-tests.*) rm -rf -- "$TMPDIR" ;; esac
}
suite_tmp_make() {
  local d extra="${2:-:}"
  d="$(mktemp -d "${TMPDIR:-/tmp}/$1.XXXXXX")" || return 1
  export TMPDIR="$d"
  trap "$extra; suite_tmp_remove" EXIT
  trap "$extra; suite_tmp_remove; exit 143" TERM
  trap "$extra; suite_tmp_remove; exit 130" INT
}
# END SUITE TMP
suite_tmp_make cel-tests _suite_holder_drop || exit 2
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
# THE PROXY SOCKETS' FOLDER, made before any test: hidden from every test's namespace (_CEL_FENCE_HIDE). An opted-in test's own
# folder under it is kept by that test's namespace alone (_suite_ns, _run_file).
mkdir -p -m 0700 "$CEL_SUITE_FENCE/.px"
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

# A SUITE PROVES IT RUNS UNDER THIS RUNNER BY A TOKEN, NOT BY ITS ANCESTRY. The runner makes
# a secret for this run, writes it to a file only its user can read in this run's directory
# (.token) beside the path of this runner (.runner), and hands it to every process it starts
# in CEL_SUITE_GRANT. cel_under_suite (lib/common.sh) and its twins in tools/under-suite.mjs
# and the Rust crates answer yes only for a process that holds the token this run's file
# holds, for this checkout's own tests/run.sh. A process that merely descends from a runner,
# or is made to look as if it does, has no token; one a test starts outside the suite
# (tests/lib/outside-suite.sh) leaves it out.
# A RUN THAT REUSES A FENCE CARRIES THE FENCE'S RECORDS FORWARD: the grant, listener and netns the runner
# that made the fence wrote. It writes none of its own. A run nested inside it reads the records it finds,
# and a grant, listener or netns recorded here would be a fence that is not the true one: the nested run
# would refuse to reuse it and try to make namespaces of its own (refused inside a fence). Anything under
# CEL_* is cleared from the environment above, so the reused grant comes from _CEL_IN_FENCE.
if [ "$_suite_already_fenced" = 1 ]; then
  CEL_SUITE_GRANT="$_CEL_IN_FENCE"
else
  CEL_SUITE_GRANT="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"
  [ "${#CEL_SUITE_GRANT}" -eq 48 ] || { echo "tests/run.sh: cannot make a suite token" >&2; exit 2; }
fi
( umask 077; printf '%s\n' "$CEL_SUITE_GRANT" > "$CEL_SUITE_FENCE/.token"; printf '%s\n' "$CEL_ROOT/tests/run.sh" > "$CEL_SUITE_FENCE/.runner" )
export CEL_SUITE_GRANT
# what this run's own children carry when this run stands inside a fence already
[ "$_suite_already_fenced" != 1 ] || export _CEL_IN_FENCE="$CEL_SUITE_GRANT"

# A LISTENER ON THE BOX'S LOOPBACK, STARTED HERE, OUTSIDE EVERY TEST'S NAMESPACE. It stands in
# for the box's real gateway and dashboard: tests/suite-kernel-fence.test.sh connects to
# CEL_SUITE_CANARY_PORT from inside a test and must be refused.
_SUITE_CANARY_PID=""
if [ "$_suite_already_fenced" = 1 ]; then
  # the reused fence's listener and netns records (see the grant above): this run starts no listener of its own
  cp "$_suite_reused_fence/.canary-port" "$_suite_reused_fence/.netns" "$CEL_SUITE_FENCE/" \
    && export CEL_SUITE_CANARY_PORT="$(cat "$CEL_SUITE_FENCE/.canary-port")" \
    || { echo "tests/run.sh: cannot carry the fence's records forward" >&2; exit 2; }
elif command -v python3 >/dev/null 2>&1; then
  # THE LISTENER HOLDS NO LOCK. It starts without the suite lock's descriptor, in one fork (so its parent
  # is this runner), and it ends with this runner however this runner ends (PR_SET_PDEATHSIG): a runner
  # killed before its traps are set would otherwise leave it running, and the suite lock held, behind it.
  ( [ -n "$SUITE_LOCK_FD" ] && exec {SUITE_LOCK_FD}>&-; exec python3 - "$CEL_SUITE_FENCE/.canary-port" "$$" ) <<'PY' &
import ctypes, os, signal, socket, sys
ctypes.CDLL(None).prctl(1, signal.SIGTERM)
if os.getppid() != int(sys.argv[2]): sys.exit(0)
s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen(16)
tmp = sys.argv[1] + ".tmp"
open(tmp, "w").write(str(s.getsockname()[1]))
os.rename(tmp, sys.argv[1])
while True:
    c, _ = s.accept()
    c.close()
PY
  _SUITE_CANARY_PID=$!
  for _i in $(seq 1 100); do [ -s "$CEL_SUITE_FENCE/.canary-port" ] && break; sleep 0.05; done
  [ ! -s "$CEL_SUITE_FENCE/.canary-port" ] || export CEL_SUITE_CANARY_PORT="$(cat "$CEL_SUITE_FENCE/.canary-port")"
  # the network namespace the runner (and the listener) sit in: a run that reuses this fence
  # must be in another one
  readlink /proc/self/ns/net > "$CEL_SUITE_FENCE/.netns" 2>/dev/null || true
  unset _i
fi
# THE BOX'S OWN LOOPBACK SERVICES, PROBED HERE, OUTSIDE EVERY FENCE. The model gateway's relay (8318), the dashboard (the
# box config's `dash: port:`, else 7770), the pages (7780 on the tailnet, 7781 public) and a2a (7790): each that answers now
# is named in CEL_SUITE_BOX_LIVE, and a test checks each is refused inside a fence. The public address the fence tests
# refuse from inside, 1.1.1.1:443, is probed the same way (CEL_SUITE_PUBLIC_LIVE): a test that refuses it must find it
# answering from outside first, or it says so and fails.
_suite_dash="$(bash -c 'source "$1/lib/dash.sh" && dash_port' _ "$CEL_ROOT" 2>/dev/null)" || _suite_dash=""
_SUITE_BOX_LIVE=""; _SUITE_TAILNET_LIVE=""; _SUITE_PUBLIC_LIVE=""
# THE BOX'S TAILNET ADDRESS, from tailscale where it is installed (none elsewhere, CI included): the dashboard and the pages
# listen there as well as on loopback, so the same ports are probed on it. CEL_SUITE_TAILNET_LIVE names each that answers
# (address:port); CEL_SUITE_TAILNET_ADDR is the address, empty where there is none.
_suite_ts=""
command -v tailscale >/dev/null 2>&1 && _suite_ts="$(/usr/bin/timeout 5 tailscale ip -4 2>/dev/null | head -n 1)"
[[ "$_suite_ts" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || _suite_ts=""
if command -v python3 >/dev/null 2>&1; then
  for _p in 8318 "${_suite_dash:-7770}" 7780 7781 7790; do
    python3 -c 'import socket, sys
socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=2).close()' "$_p" 2>/dev/null \
      && _SUITE_BOX_LIVE="$_SUITE_BOX_LIVE $_p"
    if [ -n "$_suite_ts" ] && python3 -c 'import socket, sys
socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=2).close()' "$_suite_ts" "$_p" 2>/dev/null; then
      _SUITE_TAILNET_LIVE="$_SUITE_TAILNET_LIVE $_suite_ts:$_p"
    fi
  done
  python3 -c 'import socket
socket.create_connection(("1.1.1.1", 443), timeout=5).close()' 2>/dev/null && _SUITE_PUBLIC_LIVE="1.1.1.1:443"
fi
export CEL_SUITE_BOX_LIVE="${_SUITE_BOX_LIVE# }" CEL_SUITE_TAILNET_ADDR="$_suite_ts" CEL_SUITE_TAILNET_LIVE="${_SUITE_TAILNET_LIVE# }" \
  CEL_SUITE_PUBLIC_LIVE="$_SUITE_PUBLIC_LIVE"
unset _p _suite_dash _suite_ts _SUITE_BOX_LIVE _SUITE_TAILNET_LIVE _SUITE_PUBLIC_LIVE
# The run HOLDS AN EXCLUSIVE LOCK on its token file for as long as it lives: that is what makes the file
# more than something a process wrote. cel_under_suite probes it with a SHARED lock, which never collides.
# Opened after the listener above is started, so that no child but this shell's own keeps it,
# and closed on the way into every test (_suite_spawn, the test's subshell).
exec {_SUITE_GRANT_FD}<"$CEL_SUITE_FENCE/.token" && _suite_flock -x -n "$_SUITE_GRANT_FD" \
  || { echo "tests/run.sh: cannot lock the suite token file" >&2; exit 2; }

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
# THE RUST HOMES OF THIS USER (lib/rustenv.sh), read before the children's HOME is replaced below: an
# explicit CARGO_HOME or RUSTUP_HOME wins, else the passwd home's, never a scratch HOME's.
# shellcheck source=lib/rustenv.sh
. "$CEL_ROOT/lib/rustenv.sh" && rust_homes || exit 2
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
# The git identity every test's HOME starts from (_suite_home): written once here, as the five settings it always had.
_SUITE_GIT_TMPL="$TMPDIR/.git-identity.tmpl"
: > "$_SUITE_GIT_TMPL"
[ -z "$_suite_name" ] || git config --file "$_SUITE_GIT_TMPL" user.name "$_suite_name"
[ -z "$_suite_mail" ] || git config --file "$_SUITE_GIT_TMPL" user.email "$_suite_mail"
[ -z "$_suite_branch" ] || git config --file "$_SUITE_GIT_TMPL" init.defaultBranch "$_suite_branch"
# no fixture repo runs background maintenance: git 2.56 detaches a repack after a commit or a fetch, and it
# deletes packs under a `git clone <path>` of the same repo (b175, b181)
git config --file "$_SUITE_GIT_TMPL" maintenance.auto false; git config --file "$_SUITE_GIT_TMPL" gc.auto 0
# THE GIT IDENTITY IS WRITTEN ONCE PER RUN. Every test's global git config is the same five settings, and writing
# it with git config cost five git processes per test; the run writes the file once (_SUITE_GIT_TMPL, above) and each test's HOME gets a copy of it. The copy is byte for byte what git config wrote.
_suite_home() { # <dir> - this process's HOME is <dir>, a scratch directory of this run's
  mkdir -p "$1"
  local g="$1/git-identity.config"
  cp -- "$_SUITE_GIT_TMPL" "$g"
  # no fixture repo runs background maintenance: git 2.56 detaches a repack after a commit or a fetch, and it
  # deletes packs under a `git clone <path>` of the same repo (b175, b181)
  export HOME="$1" GIT_CONFIG_GLOBAL="$g" CARGO_HOME="$_suite_cargo_home" RUSTUP_HOME="$_suite_rustup_home"
}

# THE NETWORK FENCE: THE PROXY. A test reaches no host through a client that honours the
# proxy variables. Every test, and the file-level shell that sources it, runs with those
# variables pointing at a dead port (127.0.0.1:9): curl, python's urllib, bun's fetch, node's
# fetch (NODE_USE_ENV_PROXY is set) and the cel commands that use them send their requests
# there, and the connection fails at once. tests/suite-isolation.test.sh proves each client
# goes to the proxy, with a listener the test owns standing in for it.
#
# The proxy is the first layer; the kernel fence below it (_suite_ns) is the one that holds for a
# client that ignores the variables.
#
# A TEST THAT REALLY NEEDS THE NETWORK opts in by name and names its hosts: one line of its own file,
# `# network: <test> <host>[,<host>...] <reason>`, read at run start (above). A host that resolves to loopback
# only goes into NO_PROXY, exactly by name, so those clients reach it directly and no other host (the proxy stays
# dead for everything else). A host beyond loopback is reached through the runner's own proxy, from a namespace
# of its own (_suite_proxy_start, below). Its named hosts must resolve, or the test fails and does not run.
_suite_proxy_env() { # <named hosts, comma-separated; empty for a test that did not opt in>
  local v h np="localhost,127.0.0.1,127.0.0.2,127.0.0.3,0.0.0.0,::1,127.0.0.0/8"
  local -a names=()
  for v in http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY no_proxy NO_PROXY NODE_USE_ENV_PROXY; do unset "$v"; done
  # THE NAMED LOOPBACK HOSTS (only those: a host beyond loopback must reach the proxy) are kept in NO_PROXY too
  IFS=, read -r -a names <<< "$1"
  for h in "${names[@]}"; do [ -n "$h" ] && _suite_loopback_only "$h" && np="$np,$h"; done
  export http_proxy="$_SUITE_DEAD_URL" https_proxy="$_SUITE_DEAD_URL" all_proxy="$_SUITE_DEAD_URL" \
    HTTP_PROXY="$_SUITE_DEAD_URL" HTTPS_PROXY="$_SUITE_DEAD_URL" ALL_PROXY="$_SUITE_DEAD_URL" \
    no_proxy="$np" NO_PROXY="$np" NODE_USE_ENV_PROXY=1
}
# A NAME THAT RESOLVES ONLY TO LOOPBACK: every address it resolves to is 127/8 or ::1, and it resolves at all
_suite_loopback_only() { # <host> -> 0 when it resolves, and every address it resolves to is loopback
  local a seen=0
  while read -r a _; do
    seen=1
    case "$a" in 127.*|::1) ;; *) return 1 ;; esac
  done < <(getent ahosts "$1" 2>/dev/null)
  [ "$seen" = 1 ]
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
# THE NETWORK FENCE: THE KERNEL (tests/run.sh --fence-ns). Every test process, and the file-level
# shell that sources a test file, runs in its own user, network, mount and pid namespaces,
# made without privilege: the box's real loopback services (the model gateway, the dashboard)
# do not answer, no address outside loopback is routable (a raw socket or a client that
# ignores the proxy variables is refused by the kernel), a server the test starts for itself
# on loopback works, and the owner's real home and the real XDG folders are hidden except what
# the suite needs (the checkout, this run's directory, the toolchains, the tools on PATH).
# A test that opted in to named hosts (`# network:`) beyond loopback gets a namespace of its own, with the runner's proxy
# as its only way out (_suite_proxy_start, tests/lib/fence-proxy.py). One whose names all resolve to loopback is in a
# namespace with no route out, as any other test (mount and pid namespaces still apply to every test).
# Fails closed: a box that cannot make the namespaces (a CI image that restricts unprivileged
# user namespaces: kernel.apparmor_restrict_unprivileged_userns=0, or a container whose
# seccomp profile forbids unshare) stops the run before any test, saying so.
# THE TOOLS ON PATH ARE ALLOWED WHERE THEY ARE INSTALLED, READ ONLY. A link on PATH to a regular executable file (a
# pipx venv's bin/yq under ~/.local/share, say) keeps that file, the bin/ it sits in and - for a Python venv (its
# pyvenv.cfg) - the venv, where its lib/ is: a tool would otherwise be missing from every test. Nothing else is kept.
# A link to a folder (~/.config/gh, say) or to a file that is not executable is not a tool's install, and what it
# names stays covered. Every kept install is bound READ ONLY (_CEL_FENCE_RO): a test cannot change what the box runs.
# Never a folder that is, or holds, a swept one: the home itself is not a tool's install.
_suite_tool_installs() { # <PATH folders...> -> NUL-separated paths the fence keeps
  local p e t d x
  local -a roots=("$_suite_real_home" "$_suite_real_config" "$_suite_real_data" "$_suite_real_cache" \
    "${XDG_STATE_HOME:-$_suite_real_home/.local/state}" "$_suite_real_runtime") want=()
  _suite_under_root() { for x in "${roots[@]}"; do [ -n "$x" ] && case "$1" in "$x"/*) return 0 ;; esac; done; return 1; }
  _suite_holds_root() { for x in "${roots[@]}"; do [ -n "$x" ] && case "$x" in "$1"|"$1"/*) return 0 ;; esac; done; return 1; }
  for p in "$@"; do
    [ -d "$p" ] || continue
    while IFS= read -r -d '' e; do
      t="$(realpath -- "$e" 2>/dev/null)" && [ -e "$t" ] || continue
      _suite_under_root "$t" || continue
      [ -f "$t" ] && [ -x "$t" ] || continue
      want+=("$t")
      d="${t%/*}"
      [ "${d##*/}" = bin ] || continue
      want+=("$d")
      [ -f "${d%/*}/pyvenv.cfg" ] && want+=("${d%/*}")
    done < <(find "$p" -maxdepth 1 -type l -print0 2>/dev/null)
  done
  for t in "${want[@]}"; do _suite_holds_root "$t" || printf '%s\0' "$t"; done
}
_suite_allow_list() {
  local d v out=""
  local -a dirs=()
  dirs+=("$_suite_cargo_home" "$_suite_rustup_home" "$MISE_DATA_DIR" "$MISE_CONFIG_DIR" "$MISE_CACHE_DIR" "$MISE_STATE_DIR" \
         "$CEL_ROOT" "$CEL_SUITE_FENCE" "$_suite_real_home/.omp/puppeteer" "$_suite_real_home/.cache/ms-playwright")
  [ -z "${CEL_TEST_CHROME:-}" ] || dirs+=("$(dirname "$CEL_TEST_CHROME")")
  # a linked worktree's git folder lives beside the main clone
  v="$(git -C "$CEL_ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" && dirs+=("$v")
  IFS=: read -r -a _paths <<< "$_suite_caller_path"
  dirs+=("${_paths[@]}")
  local -a installs=()
  mapfile -d '' -t installs < <(_suite_tool_installs "${_paths[@]}")
  dirs+=("${installs[@]}")
  for d in "${dirs[@]}"; do [ -n "$d" ] && out="$out:$d"; done
  printf '%s' "${out#:}"
}
_SUITE_NS_ALLOW="$(_suite_allow_list)"
# The tool installs the fence keeps READ ONLY: the same list the allow list keeps, handed to the fence in _CEL_FENCE_RO.
IFS=: read -r -a _suite_pp <<< "$_suite_caller_path"
mapfile -d '' -t _suite_tool_ro < <(_suite_tool_installs "${_suite_pp[@]}")
_SUITE_NS_RO="$(IFS=:; printf '%s' "${_suite_tool_ro[*]}")"
export CEL_SUITE_FENCE_ALLOWED="$_SUITE_NS_ALLOW"   # for tests/suite-kernel-fence.test.sh: what a test may see of the real home
_SUITE_NS_SWEEP="$_suite_real_home:$_suite_real_config:$_suite_real_data:$_suite_real_cache:${XDG_STATE_HOME:-$_suite_real_home/.local/state}:$_suite_real_runtime"
export CEL_SUITE_FENCE_SWEEP="$_SUITE_NS_SWEEP" CEL_SUITE_REAL_RUNTIME="$_suite_real_runtime"
_suite_hosts_need_net() { # <named hosts, comma-separated> -> 0 when any resolves beyond loopback
  local h a
  local -a names=()
  IFS=, read -r -a names <<< "$1"
  for h in "${names[@]}"; do
    while read -r a _; do
      case "$a" in 127.*|::1) ;; *) return 0 ;; esac
    done < <(getent ahosts "$h" 2>/dev/null)
  done
  return 1
}
_suite_ns() { # <net|keepnet> [<proxy socket>] -> NSCMD, the words that run a command inside the fence
  if [ "$_suite_already_fenced" = 1 ]; then NSCMD=(); return 0; fi
  # THE PROXY SOCKET'S FOLDER IS ITS TEST'S ALONE: the namespace of a test with a proxy keeps that folder (allowed here), and
  # every namespace hides the whole .px folder it sits in (_CEL_FENCE_HIDE). A test with no proxy keeps none of it.
  local allow="$_SUITE_NS_ALLOW"
  [ -z "${2:-}" ] || allow="$allow:${2%/*}"
  NSCMD=(/usr/bin/env _CEL_FENCE_RO="$_SUITE_NS_RO" _CEL_FENCE_HIDE="$CEL_SUITE_FENCE/.px" _CEL_FENCE_BRIDGE="$CEL_ROOT/tests/lib/fence-proxy.py" ${2:+_CEL_FENCE_PROXY="$2"} ${_SUITE_FENCE_STATIC:+_CEL_FENCE_STATIC="$_SUITE_FENCE_STATIC"} /bin/bash "$CEL_ROOT/tests/run.sh" --fence-ns "$1" "$allow" "$_SUITE_NS_SWEEP" --)
}
_suite_ns_preflight() { # the first tool that makes both fences works and is used for the whole run
  local m t out="" errs=""
  if [ "$_suite_already_fenced" = 1 ]; then
    printf 'test fence: this run stands inside the fence of the test that started it and reuses it (no second set of namespaces is made)\n' >&2
    return 0
  fi
  for t in bwrap unshare; do
    [ "$t" = bwrap ] && ! command -v bwrap >/dev/null 2>&1 && { errs="${errs}bwrap: not installed"$'\n'; continue; }
    export _CEL_FENCE_TOOL="$t" _CEL_FENCE_ARGS_FILE="$CEL_SUITE_FENCE/fence-args.txt"
    out=""
    for m in net keepnet; do
      _suite_ns "$m"
      out="$("${NSCMD[@]}" /bin/true 2>&1)" || { errs="${errs}$t ($m): $out"$'\n'; break; }
      out=""
    done
    [ -z "$out" ] && [ "$m" = keepnet ] && { unset _CEL_FENCE_ARGS_FILE; return 0; }
  done
  unset _CEL_FENCE_TOOL
  if [ -s "$CEL_SUITE_FENCE/fence-args.txt" ]; then
    errs="${errs}the last bwrap argument list is in /tmp/cel-fence-args.$$.txt ($(wc -l < "$CEL_SUITE_FENCE/fence-args.txt") words); the 10 most common path prefixes:"$'\n'"$(awk -F/ 'NF > 3 { print "/" $2 "/" $3 "/" $4 }' "$CEL_SUITE_FENCE/fence-args.txt" | sort | uniq -c | sort -rn | head -10)"$'\n'
  fi
  unset _CEL_FENCE_ARGS_FILE
  [ ! -s "$CEL_SUITE_FENCE/fence-args.txt" ] || cp "$CEL_SUITE_FENCE/fence-args.txt" "/tmp/cel-fence-args.$$.txt" 2>/dev/null
  printf 'tests/run.sh: the kernel fence cannot be made on this machine, so no test ran:\n%sIt needs bubblewrap (bwrap) or unprivileged user, network, mount and pid namespaces (unshare -Urmpf). On Ubuntu 24.04 install bubblewrap (apt-get install bubblewrap), or: sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0\n' "$errs" >&2
  exit 2
}
printf 'test fence: KERNEL + PROXY. Each test runs in its own user, network, mount and pid namespaces: the box loopback services, every non-loopback address and the real home are out of reach (a loopback server the test starts works). The proxy variables go to a dead port; a test that names a host beyond loopback reaches it through the runner'"'"'s proxy, from a namespace of its own. Provider keys removed; provider seams on loopback; a scratch HOME per test. The Rust tests (cargo test) are not fenced: they run as the runner'"'"'s own child, with the real home, network and suite grant\n' >&2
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

RESULTS="$TMPDIR/.results"; mkdir -p "$RESULTS"

# A KEEPNET TEST'S WAY OUT. The proxy for its named hosts (tests/lib/fence-proxy.py, egress) runs OUTSIDE every namespace,
# for this one test, on a socket in a folder of its own under this run's .px folder (hidden from every other test), and serves those names and nothing else (see the proxy). It is
# a member of the test's own process group, so the test's end ends it, and PR_SET_PDEATHSIG ends it if the runner dies.
_suite_proxy_start() { # <named hosts, comma-separated> <socket> -> 0 once the socket listens; else 1 and a message
  local sock="$2" i
  rm -f -- "$sock" "$sock.tmp" "$sock.log"
  python3 "$CEL_ROOT/tests/lib/fence-proxy.py" egress "$sock" "$1" > "$sock.err" 2>&1 &
  for i in $(seq 1 100); do [ -S "$sock" ] && return 0; sleep 0.05; done
  printf 'the proxy for the named hosts did not start (%s; see %s)\n' "$1" "$sock.err" >&2
  return 1
}
# One file, its tests one after another, its report written to
# $RESULTS/<n>.out and its counts to <n>.count. The report is printed by the
# main shell, in file order, so a parallel run reads exactly like a serial one.
_run_file() { # <n> <file>
  local n="$1" f="$2" base t tout out rc limit_hit p=0 fl=0 k=0 optin=0 hosts="" dock=0
  _suite_docker_ok "$f" && dock=1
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
  if ! ( _suite_child_env "$TMPDIR/home/$n.src" ""; _suite_ns net; _suite_spawn "$SUITE_LOCK_FD" timeout -k 1 "$TEST_TIMEOUT" "${NSCMD[@]}" bash -c "$PRELUDE; source '$f'" ) > "$src" 2>&1; then
    printf '  \033[31mFAIL\033[0m %s (could not be sourced)\n%s\n' \
      "$base" "$(sed 's/^/       /' "$src")" >> "$rep"
    printf '0 1\n' > "$RESULTS/$n.count"; return 0
  fi
  local names
  ( _suite_child_env "$TMPDIR/home/$n.src" ""
    _suite_ns net
    _suite_spawn "$SUITE_LOCK_FD" timeout -k 1 "$TEST_TIMEOUT" "${NSCMD[@]}" \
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
      [ -z "${_SUITE_GRANT_FD:-}" ] || exec {_SUITE_GRANT_FD}<&-
      # numbered, not named: a test's name in the path pushes a unix socket
      # address under it past the 108 bytes it can hold
      _suite_xdg "$TMPDIR/xdg/$n.$k"
      # THE NAMED HOSTS RESOLVE BEFORE THE TEST STARTS. One that does not resolve fails the
      # test here, with its name in the output, and the test does not run.
      if [ "$optin" = 1 ]; then _suite_resolve_hosts "$t" "$hosts" || exit 1; fi
      _suite_child_env "$TMPDIR/home/$n.$k" "$hosts"
      [ "$dock" = 1 ] && export _CEL_FENCE_DOCKER=1
      if [ "$optin" = 1 ] && _suite_hosts_need_net "$hosts"; then
        pxd="$CEL_SUITE_FENCE/.px/$n.$k"
        mkdir -p -m 0700 "$pxd" && _suite_proxy_start "$hosts" "$pxd/sock" || exit 1
        _suite_ns keepnet "$pxd/sock"
      else _suite_ns net; fi
      export CEL_SUITE_TEST="$base:$t" CEL_SUITE_TEST_ID="$CEL_SUITE_FENCE:$n.$k"
      # the times are this run's: a miniature suite a test starts would
      # append its fixture files to them, and to tests/shard-times.txt after
      unset CEL_TEST_TIMES
      exec setsid timeout -k 1 "$TEST_TIMEOUT" "${NSCMD[@]}" bash -c "$PRELUDE; source '$f'; $t" ) > "$tout" 2>&1 &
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
      # what a passing test says it checked: its `note: ` lines, shown under its name (CONTRIBUTING.md, "Tests"). A line that
      # begins SKIP is one that stepped aside, however it says so: it is shown and counted as such, never dropped.
      printf '%s\n' "$out" | sed -n -e 's/^note: /       note: /p' -e 's/^SKIP\([^[:alnum:]_].*\)*$/       note: stepped aside\1/p' >> "$rep"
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
trap '_kill_runners; _kill_current_group; [ -z "$_SUITE_CANARY_PID" ] || kill "$_SUITE_CANARY_PID" 2>/dev/null; _kill_tmpdir_strays; rm -rf "$TMPDIR"; _suite_holder_drop' EXIT
trap '_kill_runners; _kill_current_group; [ -z "$_SUITE_CANARY_PID" ] || kill "$_SUITE_CANARY_PID" 2>/dev/null; _kill_tmpdir_strays; rm -rf "$TMPDIR"; _suite_holder_drop; exit 130' INT TERM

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

_suite_ns_preflight
# THE FENCE'S STATIC ANSWERS, asked once for the run (the fence's rp_m and rp_p, in its own header): the same
# command as a test's fence in `static` mode, which records each answer it asks as it asks it. A run that cannot make
# the record goes on without one, and every test's fence asks as it did before.
_SUITE_FENCE_STATIC=""
if [ "$_suite_already_fenced" != 1 ]; then
  _suite_ns static
  if [ "${#NSCMD[@]}" -gt 0 ] && _CEL_FENCE_RECORD="$CEL_SUITE_FENCE/.px/fence-static.rec" "${NSCMD[@]}" >/dev/null 2>&1 \
     && [ -s "$CEL_SUITE_FENCE/.px/fence-static.rec" ]; then
    mv -f -- "$CEL_SUITE_FENCE/.px/fence-static.rec" "$CEL_SUITE_FENCE/.px/fence-static" && _SUITE_FENCE_STATIC="$CEL_SUITE_FENCE/.px/fence-static"
  fi
  rm -f -- "$CEL_SUITE_FENCE/.px/fence-static.rec"
fi
pass=0; fail=0

# THE SANDBOX TEST IMAGE IS BUILT HERE, OUTSIDE THE FENCE, before any test (CONTRIBUTING.md, "Network and home"). The
# docker tests (`# docker:` files) keep the daemon's socket, but their network namespace has no route out, and the
# build's client fetches the registry's token itself: a cold build from inside a test cannot pull its base images.
# So when a file this run takes uses tests/lib/sandbox-image.sh (_suite_users, as --using and CI's prebuild step
# choose) and Docker answers, the runner runs that script as a program, as its own child, with its caller's own
# environment (_suite_caller_env_kept: the real home, network and proxy; no credential). The script returns at once
# when the image is there (CI's prebuild step, an earlier run), and leaves the suite's dead loopback proxy out of the
# build (a runner inside a test has it from that test). Bounded by CEL_TEST_IMAGE_TIMEOUT seconds (900), in a process
# group of its own that a killed run takes with it (CURRENT_GROUP). One line says what happened; a build that fails
# does not stop the run, and the docker tests then fail with their own message.
_suite_image_prebuild() { # <user file names...>
  local out="$TMPDIR/.image.out" log="$TMPDIR/.image.log" rc=0 lim="${CEL_TEST_IMAGE_TIMEOUT:-900}" last
  case "$lim" in ''|*[!0-9]*|0) lim=900 ;; esac
  _suite_caller_env_kept
  if ! _suite_spawn "$SUITE_LOCK_FD" timeout -k 1 10 env -i "${_suite_envw[@]}" docker info >/dev/null 2>&1; then
    printf 'sandbox test image: not built - Docker is not usable here (docker info failed); its tests say so\n' >&2
    return 0
  fi
  ( [ -n "$SUITE_LOCK_FD" ] && exec {SUITE_LOCK_FD}>&-
    [ -z "${_SUITE_GRANT_FD:-}" ] || exec {_SUITE_GRANT_FD}<&-
    exec setsid timeout -k 5 "$lim" env -i "${_suite_envw[@]}" bash "$CEL_ROOT/tests/lib/sandbox-image.sh" ) >"$out" 2>"$log" &
  CURRENT_GROUP=$!
  wait "$CURRENT_GROUP" || rc=$?
  _kill_current_group
  case "$rc" in
    0) # the script prints the tag; it writes to its log only when it built
      if [ -s "$log" ]; then
        printf 'sandbox test image: built (%s), outside the fence, for %s\n' "$(cat "$out")" "$*" >&2
      else
        printf 'sandbox test image: present (%s), for %s\n' "$(cat "$out")" "$*" >&2
      fi ;;
    124|137) printf 'sandbox test image: could not build - timed out after %ss (CEL_TEST_IMAGE_TIMEOUT)\n' "$lim" >&2 ;;
    *) last="$(grep -v '^[[:space:]]*$' "$log" | tail -n 1)"
      printf 'sandbox test image: could not build - %s\n' "${last:-exit $rc}" >&2 ;;
  esac
  rm -f -- "$out" "$log"
}
if [ -f "$CEL_ROOT/tests/lib/sandbox-image.sh" ]; then
  mapfile -t _suite_image_users < <(_suite_users "$CEL_ROOT/tests/lib/sandbox-image.sh" "${FILES[@]}")
  [ "${#_suite_image_users[@]}" -eq 0 ] || _suite_image_prebuild "${_suite_image_users[@]##*/}"
  unset _suite_image_users
fi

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
  local cbin="${CARGO_HOME:-$HOME/.cargo}/bin"
  if [ -d "$cbin" ]; then case ":$PATH:" in *":$cbin:"*) ;; *) PATH="$cbin:$PATH" ;; esac; fi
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
  local rex herdr j name pane cwd p comm argv0 root
  # /proc gives a process's folder resolved, so the root is matched resolved too
  root="$(cd "$TMPDIR" 2>/dev/null && pwd -P)" || root="$TMPDIR"
  _suite_caller_env_kept
  rex="$(_suite_leak_program rex)"; herdr="$(_suite_leak_program herdr)"
  if [ -n "$rex" ]; then
    j="$(env -i "${_suite_envw[@]}" timeout -k 1 10 "$rex" --autostart=false ls --json 2>/dev/null)" || j=""
    while IFS= read -r name; do
      printf '\033[31mLEAK\033[0m rex session "%s" is registered in the box'\''s Rex, named for this run'\''s folder\n' "$name"
    done < <(jq -r --arg r "$root" '(.sessions? // .)[]? | (.label // "") | select(. == $r or startswith($r + "/"))' <<<"$j" 2>/dev/null)
  fi
  if [ -n "$herdr" ]; then
    j="$(env -i "${_suite_envw[@]}" timeout -k 1 10 "$herdr" agent list 2>/dev/null)" || j=""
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
# A test that stepped aside (its `note: stepped aside` line) passed without checking what it is for: the summary says how many.
# A test that failed is counted as failed alone.
_suite_aside="$(cat "$RESULTS"/*.out 2>/dev/null | awk '/32mok/{ok = 1} /31mFAIL/{ok = 0} ok && /^ *note: stepped aside/{n++; ok = 0} END{print n + 0}')"
[ "${_suite_aside:-0}" -eq 0 ] || _suite_aside=" - $_suite_aside of the passed stepped aside and checked nothing"
printf '\n%d passed, %d failed%s\n' "$pass" "$fail" "${_suite_aside#0}"
[ "$fail" -eq 0 ]
