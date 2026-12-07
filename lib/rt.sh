# shellcheck shell=bash
# THE SEAM TO THE RUST RUNTIME (docs/runtime.md). `bin/cel` stays bash; a
# subcommand listed in RT_PORTED below is handed to the Rust `cel` by `exec`,
# so the process keeps its argv and PID and the bash process is gone. A ported
# command has no bash left to fall back to, so a missing or stale binary is a
# refusal naming the repair, never a silent fallback.
#
# The binaries are built from rust/ by `cel update` and `cel setup` (rt_build:
# plain cargo, in the box-wide build slot, output outside the checkout) and
# installed per commit under ~/.local/share/cel/bin/<commit>/, with `current`
# switched by an atomic rename (rt_install). `cel setup`, `cel update`,
# `cel version`, `cel doctor` and `cel shellenv` never go through the table:
# they are what repairs the binary.
[ -n "${_CEL_RT:-}" ] && return 0
_CEL_RT=1
_RT_LIB="${BASH_SOURCE[0]%/*}"
# shellcheck source=lib/common.sh
. "$_RT_LIB/common.sh"

# The ported subcommands: "<cmd>" or "<cmd> <verb>" (for example
# "inbox watch"), one per line. A phase adds entries; nothing removes one.
RT_PORTED=(
  sandbox
  inbox # R2: docs/mailbox-contract.md
  steward # R1: the tick runner, rust/crates/cel-steward
  gc # R1: rust/crates/cel-gc
  a2a # core's A2A service and verbs: rust/crates/cel-a2a, docs/a2a.md
  pipeline # P5: a product's pipeline file, rust/crates/cel-pipeline, docs/pipelines.md
)
# The suite's seam (tests/rt-seam.test.sh): extra comma-separated entries,
# honoured only under tests/run.sh, so the seam is proven with nothing ported.
if [ -n "${CEL_RT_TEST_PORTED:-}" ] && cel_under_suite; then
  IFS=, read -r -a _rt_extra <<<"$CEL_RT_TEST_PORTED"
  RT_PORTED+=("${_rt_extra[@]}")
  unset _rt_extra
fi
# The persistent Rust user units `cel update` restarts after a switch
# (templates in systemd/, installed by setup_sandbox_units and
# setup_a2a_unit in lib/install.sh). A unit that is not running is left so.
RT_UNITS=(cel-sandbox-proxy.service cel-sandbox-lifecycle.service cel-a2a.service)
# Commands that are never handed over, whatever the table says.
RT_NEVER=" setup update version --version -v doctor shellenv "
# ...nor these verbs of a ported command. `cel steward guard` is root's
# (bin/cel runs it as root, and root never runs the owner's runtime binary),
# and `cel steward failed` is a unit's two-line counter: both stay in bash.
# `cel inbox receipt` (was `cel inbox receipt`) reads the session files with
# tools/drive/cli.mjs, as it always did.
RT_NEVER_VERBS=("steward guard" "steward failed" "inbox receipt")

RT_TARGET=x86_64-unknown-linux-musl
RT_BINARIES=(cel cel-watchdog cel-agent)
RT_KEEP=5

rt_bin_base() { printf '%s' "${XDG_DATA_HOME:-$HOME/.local/share}/cel/bin"; }
rt_bin_dir() { printf '%s/current' "$(rt_bin_base)"; }
# Our own cache folder, never an ambient CARGO_TARGET_DIR: `cel gc` prunes it.
rt_target_dir() { printf '%s' "${XDG_CACHE_HOME:-$HOME/.cache}/cel/target"; }

# THE SANDBOX PROXY'S KEY FILE (docs/sandboxes.md): cel-sandbox-proxy.service
# reads the gateway key, and nothing else, from it. Written whole by one
# rename, 0600 in a 0700 folder; `cel setup`/`cel update` write it, and
# `cel gateway rotate-key --finish` rewrites it when the old key stops working.
# A file that already holds exactly that, 0600 in its 0700 folder, is left as
# it is.
rt_sandbox_keys_dir() { printf '%s/cel/sandbox/keys' "${XDG_DATA_HOME:-$HOME/.local/share}"; }
rt_sandbox_proxy_env_write() { # <gateway key, or empty for none>
  local d f t want
  d="$(rt_sandbox_keys_dir)"; f="$d/proxy.env"; t="$f.tmp.$$"
  want="# cel-sandbox-proxy.service: the gateway key, and nothing else."
  [ -z "$1" ] || want+=$'\n'"CEL_GATEWAY_KEY=$1"
  if [ "$(stat -c %a "$d" "$f" 2>/dev/null | tr '\n' ' ')" = "700 600 " ] \
    && [ "$(cat "$f" 2>/dev/null)" = "$want" ]; then
    return 0
  fi
  ( umask 077
    mkdir -p "$d" && chmod 700 "$d" || exit 1
    printf '%s\n' "$want" >"$t" && chmod 600 "$t" && mv -f "$t" "$f"
  ) || { rm -f "$t"; return 1; }
}
# Is there a user manager to act on? Under the suite only a fixture unit dir
# (CEL_SYSTEMD_DIR, with a stub systemctl) counts - never the live manager.
rt_have_user_manager() {
  if [ -n "${CEL_TESTING:-}" ] && [ -z "${CEL_SYSTEMD_DIR:-}" ]; then return 1; fi
  have systemctl
}
# Restarts the proxy so it reads its key file again - only when it is running.
rt_sandbox_proxy_restart_if_active() {
  rt_have_user_manager || return 0
  [ "$(systemctl --user is-active cel-sandbox-proxy.service 2>/dev/null)" = active ] || return 0
  systemctl --user restart cel-sandbox-proxy.service >/dev/null 2>&1
}

rt_units() { [ "${#RT_UNITS[@]}" -eq 0 ] || printf '%s\n' "${RT_UNITS[@]}"; }

# Does the runtime at <bin> run the sandbox units' jobs? Each is asked with an
# extra argument, which it refuses with its own usage before starting
# anything; a runtime from before them answers with `cel version`'s usage.
# The output is read whole: both exit 2, and under bin/cel's pipefail a
# pipeline would take that status as the answer.
rt_runtime_has_sandbox() { # <bin>
  local j out
  [ -x "$1" ] || return 1
  for j in sandbox-proxy sandbox-lifecycle; do
    out="$("$1" "$j" --probe 2>&1)" || true
    grep -qx "usage: cel $j" <<<"$out" || return 1
  done
}

# ... and core's A2A service (`cel a2a-serve`, cel-a2a.service)?
rt_runtime_has_a2a() { # <bin>
  local out
  [ -x "$1" ] || return 1
  out="$("$1" a2a-serve --probe 2>&1)" || true
  grep -qx "usage: cel a2a-serve" <<<"$out"
}

# Is `cel <args>` handed to Rust? Matches "<cmd>" or "<cmd> <verb>".
rt_ported() { # <args...>
  local one="${1:-}" two="${1:-} ${2:-}" e
  [ -n "$one" ] || return 1
  case "$RT_NEVER" in *" $one "*) return 1 ;; esac
  for e in "${RT_NEVER_VERBS[@]}"; do [ "$e" != "$two" ] || return 1; done
  for e in "${RT_PORTED[@]}"; do
    [ "$e" = "$one" ] || [ "$e" = "$two" ] && return 0
  done
  return 1
}

rt_checkout_commit() { git -C "$CEL_ROOT" rev-parse HEAD 2>/dev/null; }

# The commit `current` was built from: its folder's name (rt_install only ever
# puts a commit's own build in that commit's folder). Fails when nothing is
# installed.
rt_runtime_commit() {
  local link
  link="$(readlink "$(rt_bin_dir)" 2>/dev/null)" || return 1
  [ -x "$(rt_bin_base)/$link/cel" ] || return 1
  printf '%s' "${link##*/}"
}

_rt_refuse() { printf '%s\n' "$*" >&2; exit 1; }

# THE UPDATE WINDOW. Between a merge reaching the checkout and `cel update`
# switching `current` to that commit's build, the installed runtime is the
# previous commit's. That build can wait a long time behind the build slot,
# and mail must not stop box-wide meanwhile: the commands below are served by
# the installed runtime while the checkout is ahead, with one line on stderr
# saying so. They are the ones whose effect is fixed by a protocol, not by the
# checkout's code: the `cel inbox` verbs that only read the mailbox or append
# to it, by the mailbox contract (docs/mailbox-contract.md), and only while
# the installed runtime speaks the checkout's mailbox protocol (a real format
# change is a new protocol, tests/mailbox-golden.test.sh). A verb that
# rewrites mailbox files in place (prune, migrate) - or one this list does not
# know - is refused: it is the checkout's code that must do that. An older
# runtime refuses an argument it does not know (`unknown argument`), so a
# newer caller's flag is never silently dropped; `whoami` takes none and
# would ignore one, so it is served bare only. Everything else ported keeps
# the refusal: gc retires reviewers and removes worktrees, steward runs the
# tick's repairs and sandbox launches and stops sandboxes. bash commands that
# only read or mail (decide, here status, fleet, sessions) reach the runtime
# through `cel inbox`, so they are served with it; `cel pr land` and `cel
# agent start` refuse the window outright (rt_require_current): in it no reviewer is
# launched and nothing is landed.
RT_SKEW_INBOX=" send notice read count wait watch open resolve "

rt_skew_serves() { # <args...>
  [ "${1:-}" = inbox ] || return 1
  [ "${2:-}" != whoami ] || { [ $# -eq 2 ]; return; }
  case "$RT_SKEW_INBOX" in *" ${2:-} "*) return 0 ;; esac
  return 1
}

# The mailbox protocol the checkout's code speaks (rust/crates/cel-format
# build.rs) and the one the installed runtime reports (`cel version`:
# `cel <commit> mailbox-protocol <n> profile <p>`). Fails when either cannot
# be read.
rt_checkout_mailbox_protocol() {
  local n
  n="$(sed -n 's/^pub const MAILBOX_PROTOCOL: u32 = \([0-9][0-9]*\);$/\1/p' "$CEL_ROOT/rust/crates/cel-format/src/build.rs" 2>/dev/null)"
  [[ "$n" =~ ^[0-9]+$ ]] && printf '%s' "$n"
}
rt_runtime_mailbox_protocol() {
  local out
  out="$("$(rt_bin_dir)/cel" version 2>/dev/null)" || return 1
  [[ "$out" =~ \ mailbox-protocol\ ([0-9]+)( |$) ]] && printf '%s' "${BASH_REMATCH[1]}"
}

# The binary must be the checkout's own build, except for a command the
# installed runtime serves through the update window (RT_SKEW_SERVES). A skew
# is allowed otherwise only to the test suite, and only when it asks
# (CEL_RT_ALLOW_SKEW=1).
rt_check_version() { # [the command's argv...]
  local have want short skew rp cp
  have="$(rt_runtime_commit)" || _rt_refuse "cel: runtime not built: run cel update"
  want="$(rt_checkout_commit)" || _rt_refuse "cel: cannot read the checkout's commit in $CEL_ROOT"
  [ "$have" = "$want" ] && return 0
  if [ "${CEL_RT_ALLOW_SKEW:-}" = 1 ] && cel_under_suite; then return 0; fi
  short="$(git -C "$CEL_ROOT" rev-parse --short HEAD 2>/dev/null || printf '%s' "${want:0:7}")"
  skew="cel: runtime is ${have:0:${#short}}, checkout is $short"
  if rt_skew_serves "$@"; then
    rp="$(rt_runtime_mailbox_protocol)" || rp="unknown"
    cp="$(rt_checkout_mailbox_protocol)" || cp="unknown"
    if [ "$rp" = "$cp" ] && [ "$rp" != unknown ]; then
      printf '%s (cel update not finished): cel %s %s served by the installed runtime, mailbox protocol %s\n' "$skew" "$1" "$2" "$rp" >&2
      return 0
    fi
    _rt_refuse "$skew, and the runtime's mailbox protocol is $rp where the checkout's is $cp: run cel update"
  fi
  _rt_refuse "$skew: run cel update"
}

# For a command whose behaviour must be the checkout's own (landing, launching
# an agent): refused while an installed runtime is another commit's build -
# the update window. With no runtime installed the command meets the
# runtime's absence where it uses it, as before.
rt_require_current() { # <what>
  local have want short
  have="$(rt_runtime_commit)" || return 0
  want="$(rt_checkout_commit)" || return 0
  [ "$have" = "$want" ] && return 0
  if [ "${CEL_RT_ALLOW_SKEW:-}" = 1 ] && cel_under_suite; then return 0; fi
  short="$(git -C "$CEL_ROOT" rev-parse --short HEAD 2>/dev/null || printf '%s' "${want:0:7}")"
  _rt_refuse "$1: runtime is ${have:0:${#short}}, checkout is $short - cel update has not finished; retry once it has (cel update)"
}

rt_exec() { # <original argv...>
  rt_check_version "$@"
  exec "$(rt_bin_dir)/cel" "$@"
}

# THE BUILD CACHE HOLDS ONE CHECKOUT'S CRATES AT A TIME. Cargo takes a
# workspace crate's last compile as fresh while the crate's files are older
# than that compile - mtimes alone - and names its artifacts the same from
# every checkout of the workspace (it hashes paths relative to the workspace).
# So a compile from another checkout into the same cache (the suite in a
# worktree or in a reviewer's checkout, a hand build of a `git archive`) passes
# for this checkout's own wherever this checkout's files are older: the runtime
# gets the other commit's code, or a crate that changed here is compiled
# against one that did not and fails with E0599 on a method this commit has.
# The same goes for one checkout put back at another commit with old mtimes
# (cp -p, rsync -a, an archive). So the cache names the workspace and the
# commit that built into it last (.cel-checkout). When that is another
# workspace or commit, the workspace is not a git checkout (nothing says which
# code it holds), or anything was compiled after the record was written, the
# workspace's own crates are cleaned first, in every profile and target the
# cache holds, and cargo compiles them from what is checked out. Dependencies
# are keyed by their version and stay. Outside a workspace it is plain cargo.
# Runs `cargo <args>` (the workspace is the one cargo finds, from $PWD or
# --manifest-path) into $CARGO_TARGET_DIR, holding the cache's lock
# throughout. `cel update`, `cel setup` and the suite run it inside the build
# slot; a reviewer's `cargo` is tools/reviewers/bin/cargo, which runs it.
# The lock is this subshell's alone: cargo runs with its descriptor closed, so
# a child the build leaves behind (a test's server or sleep) cannot hold the
# folder after cargo is done.
# RE-ENTRANT: a cargo run under it that reaches rt_cargo again for the same
# folder - the reviewer's shim, found on PATH by the suite's own rt_cargo, or
# a build script running cargo - is plain cargo; its caller holds the lock and
# has already fenced, and waiting for that lock would deadlock. The marker
# says so for a caller of this version; a caller of any other version (an old
# checkout's suite, whose rt_cargo set no marker and left the descriptor open
# for cargo) is known by the lock file itself: this process or one above it
# has that FILE open - matched by device and inode (find -samefile), so a
# caller that took it under another name for the same file counts too
# (_rt_lock_open_above). On 2026-12-05 that case waited forever inside cel
# box build-slot, and every build on the box queued behind it.
# BOUNDED: a lock another build holds is waited for at most
# CEL_RT_CARGO_LOCK_WAIT seconds (30 minutes by default), then rt_cargo fails
# naming the holder - a hung build must not hold the folder, and with it the
# build slot, `cel update` and every ported command, forever.
_rt_lock_open_above() { # <lock file> -> 0 when this process or an ancestor has it open
  local p=$BASHPID n=0 stat
  [ -e "$1" ] || return 1
  while [ "$p" -gt 1 ] 2>/dev/null && [ "$n" -lt 64 ]; do
    [ -z "$(find -L "/proc/$p/fd" -mindepth 1 -maxdepth 1 -samefile "$1" -print -quit 2>/dev/null)" ] || return 0
    stat="$(cat "/proc/$p/stat" 2>/dev/null)" || return 1
    stat="${stat##*) }"; read -r _ p _ <<<"$stat"
    n=$((n + 1))
  done
  return 1
}
_rt_lock_wait() { # -> the seconds rt_cargo waits for the folder's lock
  local w="${CEL_RT_CARGO_LOCK_WAIT:-}"
  [[ "$w" =~ ^[1-9][0-9]*$ ]] || w=1800
  printf '%s' "$w"
}
# Who holds it: every process with the lock FILE open (find -samefile) whose
# descriptor carries the flock (its fdinfo `lock:` line) - read from the
# processes themselves, since /proc/locks names pids in the namespace /proc
# was mounted in.
_rt_lock_holder() { # <lock file> -> "pid <pid>: <command line>[; ...]", or a fallback
  local f pid cmd out="" n=0
  while IFS= read -r f; do
    pid="${f#/proc/}"; pid="${pid%%/*}"
    [ "$pid" != "$BASHPID" ] && grep -qs '^lock:.*FLOCK' "/proc/$pid/fdinfo/${f##*/}" || continue
    cmd="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null | tr -cd '[:print:]')"
    out="${out:+$out; }pid $pid: ${cmd% }"
    n=$((n + 1)); [ "$n" -lt 3 ] || break
  done < <(find -L /proc/[0-9]*/fd -mindepth 1 -maxdepth 1 -samefile "$1" 2>/dev/null)
  printf '%s' "${out:-a process this user cannot see}"
}
rt_cargo() ( # <cargo args...>
  local t="${CARGO_TARGET_DIR:?rt_cargo needs CARGO_TARGET_DIR}" a prev="" mp="" ws commit rec fd d p why="" rc=0
  local -a opt=() fps=() at=()
  [ "${CEL_RT_CARGO_HELD:-}" != "$t" ] || exec cargo "$@"
  ! _rt_lock_open_above "$t/.cel-checkout.lock" || exec cargo "$@"
  export CEL_RT_CARGO_HELD="$t"
  for a in "$@"; do # what the build was told about its manifest and the network
    [ "$a" != -- ] || break
    [ "$prev" != --manifest-path ] || mp="$a"
    case "$a" in --manifest-path=*) mp="${a#*=}" ;; --locked|--offline|--frozen) opt+=("$a") ;; esac
    prev="$a"
  done
  ws="$(cargo locate-project --workspace --message-format plain ${mp:+--manifest-path "$mp"} 2>/dev/null)" \
    && ws="$(cd "${ws%/*}" && pwd -P)" || exec cargo "$@"
  commit="$(git -C "$ws" rev-parse -q --verify HEAD 2>/dev/null)" || commit=""
  rec="$t/.cel-checkout"
  mkdir -p "$t" && exec {fd}>>"$t/.cel-checkout.lock" || exit 1
  if ! flock -w "$(_rt_lock_wait)" "$fd"; then
    printf "build cache %s: its lock is still held after %ss by %s - not building; stop that build, or raise CEL_RT_CARGO_LOCK_WAIT\n" \
      "$t" "$(_rt_lock_wait)" "$(_rt_lock_holder "$t/.cel-checkout.lock")" >&2
    exit 1
  fi
  shopt -s nullglob
  fps=("$t"/*/.fingerprint "$t"/*/*/.fingerprint)
  if [ "${#fps[@]}" -gt 0 ]; then
    if [ -z "$commit" ]; then
      why="$ws is not a git checkout, so nothing says which code was built"
    elif [ "$(cat "$rec" 2>/dev/null)" != "$ws"$'\n'"$commit" ]; then
      why="last built from $(paste -sd@ "$rec" 2>/dev/null || printf 'an unrecorded checkout')"
    elif [ -n "$(find "${fps[@]}" -newer "$rec" -print -quit 2>/dev/null || echo x)" ]; then
      why="written by another build since this checkout's last"
    fi
  fi
  if [ -n "$why" ]; then
    printf "build cache %s: %s - compiling %s@%s's crates afresh\n" "$t" "$why" "$ws" "${commit:0:12}" >&2
    for d in "${fps[@]}"; do # <profile> or <triple>/<profile>
      d="${d%/.fingerprint}"; d="${d#"$t"/}"
      p="${d##*/}"; [ "$p" != debug ] || p=dev
      at=(--profile "$p"); [ "$d" = "${d#*/}" ] || at+=(--target "${d%%/*}")
      cargo clean --workspace --quiet --manifest-path "$ws/Cargo.toml" ${opt[@]+"${opt[@]}"} "${at[@]}" {fd}>&- && continue
      # a custom profile this workspace does not define is one it cannot build
      case "$p" in dev|release) exit 1 ;; esac
    done
  fi
  cargo "$@" {fd}>&- || rc=$?
  { printf '%s\n%s\n' "$ws" "$commit" >"$rec.new" && mv -f "$rec.new" "$rec"; } 2>/dev/null || rm -f "$rec.new"
  exit "$rc"
)

# Builds the three binaries for the checkout's commit. 0 built; 1 failed, with
# the tail of cargo's output on stderr; 2 when there is nothing to build: this
# checkout has no rust/ (a commit from before the runtime existed), or cargo
# is missing while nothing is ported - a box without the toolchain must still
# be able to update to the code whose `cel setup` installs it. Once a command
# is ported, a missing cargo is a failure.
rt_build() {
  [ -f "$CEL_ROOT/rust/Cargo.toml" ] || return 2
  # rustup installs with --no-modify-path, so its bin may not be on PATH yet
  if [ -d "$HOME/.cargo/bin" ]; then case ":$PATH:" in *":$HOME/.cargo/bin:"*) ;; *) PATH="$HOME/.cargo/bin:$PATH" ;; esac; fi
  if ! have cargo; then
    if [ "${#RT_PORTED[@]}" -eq 0 ]; then c_warn "runtime not built: cargo not found, run cel setup"; return 2; fi
    c_err "cargo not found: run cel setup"; return 1
  fi
  local log rc=0 commit
  commit="$(rt_checkout_commit)" || { c_err "cannot read the checkout's commit"; return 1; }
  log="$(mktemp)"
  # From rust/, so rustup reads rust/rust-toolchain.toml. Only cargo's output
  # goes to the log: the build slot's own line - waiting, and behind whom -
  # reaches the caller's stderr while `cel update` waits.
  ( cd "$CEL_ROOT/rust" \
      && . "$_RT_LIB/boxguard.sh" \
      && CEL_BUILD_SLOT_LABEL="cel runtime build" CEL_BUILD_COMMIT="$commit" CARGO_TARGET_DIR="$(rt_target_dir)" \
        cmd_build_slot -- _rt_logged "$log" rt_cargo build --release --locked --target "$RT_TARGET" --manifest-path Cargo.toml
  ) >>"$log" || rc=$?
  if [ "$rc" -ne 0 ]; then
    c_err "runtime build failed at ${commit:0:12} (cargo exit $rc); the last lines:"
    tail -n 30 "$log" | sed 's/^/    /' >&2
    rm -f "$log"
    return 1
  fi
  rm -f "$log"
  return 0
}
_rt_logged() { local log="$1"; shift; "$@" >>"$log" 2>&1; }

# Points `current` at <commit>'s folder by one rename, then keeps the newest
# RT_KEEP folders (and always the one `current` names).
rt_switch() { # <commit>
  local base tmp
  base="$(rt_bin_base)"
  [ -x "$base/$1/cel" ] || return 1
  tmp="$base/.current.$$"
  ln -sfn "$1" "$tmp" && mv -T "$tmp" "$base/current" || { rm -f "$tmp"; return 1; }
  touch "$base/$1"
  rt_prune
}

rt_folders() { # newest first; never `current` or a half-written install
  local base; base="$(rt_bin_base)"
  [ -d "$base" ] || return 0
  ( cd "$base" && ls -1t ) | while IFS= read -r d; do
    case "$d" in current|.*) continue ;; esac
    [ -d "$base/$d" ] && [ ! -L "$base/$d" ] && printf '%s\n' "$d"
  done
}

rt_prune() {
  local base cur d n=0
  base="$(rt_bin_base)"
  cur="$(readlink "$base/current" 2>/dev/null || true)"
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    n=$((n + 1))
    [ "$n" -le "$RT_KEEP" ] || [ "$d" = "$cur" ] || rm -rf "${base:?}/$d"
  done < <(rt_folders)
}

# Copies the three binaries rt_build left in the target folder into
# <commit>'s folder, whole or not at all, then switches to it. A folder that
# already holds that commit's build is kept: the same commit builds the same
# binaries, and replacing it under a running `current` would leave a moment
# with none.
rt_install() { # <commit>
  local commit="$1" base src tmp b
  base="$(rt_bin_base)"
  src="$(rt_target_dir)/$RT_TARGET/release"
  mkdir -p "$base" || return 1
  if [ ! -x "$base/$commit/cel" ]; then
    tmp="$(mktemp -d "$base/.install.XXXXXX")" || return 1
    for b in "${RT_BINARIES[@]}"; do
      install -m 0755 "$src/$b" "$tmp/$b" || { rm -rf "$tmp"; c_err "runtime install: $src/$b missing"; return 1; }
    done
    rm -rf "${base:?}/$commit"
    mv -T "$tmp" "$base/$commit" || { rm -rf "$tmp"; return 1; }
  fi
  rt_switch "$commit"
}

# THE PERSISTENT RUST UNITS RUN THE RUNTIME THEY WERE STARTED ON. This stamp
# records the runtime commit they were last (re)started for; it is written
# only once every running one was. So a switch whose restart never happened
# (an update that died after it) is still seen as stale on the next run.
rt_units_stamp() { printf '%s/.units-runtime' "$(rt_bin_base)"; }

# Units the sandbox step of this pass started (they already run `current`)
# and running units whose unit file or key file it changed: space-padded
# names, filled by setup_sandbox_units --defer-restart.
RT_UNITS_STARTED=" " RT_UNITS_STALE=" "

# Restarts, once each, the running units that are not on `current`, or whose
# files changed; then stamps `current`. 1 when one did not restart (the stamp
# is left, so the next pass tries again).
rt_units_follow_current() {
  local cur stamp u ok=1 stale=0
  rt_have_user_manager || return 0
  cur="$(rt_runtime_commit 2>/dev/null)" || return 0
  stamp="$(rt_units_stamp)"
  [ "$(cat "$stamp" 2>/dev/null)" = "$cur" ] || stale=1
  while IFS= read -r u; do
    [ -n "$u" ] || continue
    case "$RT_UNITS_STARTED" in *" $u "*) continue ;; esac
    if [ "$stale" = 1 ] || [[ $RT_UNITS_STALE == *" $u "* ]]; then
      systemctl --user try-restart "$u" >/dev/null 2>&1 \
        || { c_warn "$u did not restart onto runtime ${cur:0:12} - the next cel update tries again"; ok=0; }
    fi
  done < <(rt_units)
  [ "$ok" = 1 ] || return 1
  [ "$stale" = 0 ] && return 0
  printf '%s\n' "$cur" >"$stamp.tmp.$$" && mv -f "$stamp.tmp.$$" "$stamp" \
    || { rm -f "$stamp.tmp.$$"; c_warn "could not record the units' runtime in $stamp"; return 1; }
}

# The checkout's own build is `current`: switch to a kept folder, or build and
# install. 0 when it is (or this checkout has no runtime), 1 when it could not
# be made so.
rt_ensure() {
  local c rc=0
  c="$(rt_checkout_commit)" || return 1
  [ "$(rt_runtime_commit 2>/dev/null || true)" = "$c" ] && return 0
  if [ -x "$(rt_bin_base)/$c/cel" ]; then rt_switch "$c"; return; fi
  rt_build || rc=$?
  case "$rc" in
    0) rt_install "$c" ;;
    2) return 0 ;;
    *) return 1 ;;
  esac
}

# The pinned compiler, from rust/rust-toolchain.toml.
rt_toolchain_channel() {
  sed -n 's/^channel *= *"\([^"]*\)".*/\1/p' "$CEL_ROOT/rust/rust-toolchain.toml" 2>/dev/null | head -1
}

# Installs the pinned toolchain and the musl target through rustup (itself
# pinned in agents.yaml, entry `cargo`).
rt_toolchain_install() {
  local ch
  ch="$(rt_toolchain_channel)"
  [ -n "$ch" ] || return 0
  if ! have rustup; then c_err "rustup not found - the cargo entry in agents.yaml installs it: cel setup"; return 1; fi
  rustup toolchain install "$ch" --profile minimal -c clippy -c rustfmt -t "$RT_TARGET" >/dev/null \
    || { c_err "rustup could not install toolchain $ch with $RT_TARGET"; return 1; }
  c_ok "rust toolchain $ch ($RT_TARGET)"
}

# cel doctor's lines. Warnings only: nothing is ported yet, so a missing
# runtime breaks no command; it says what `cel update` will do.
rt_doctor_lines() {
  local have want ch n
  want="$(rt_checkout_commit 2>/dev/null || true)"
  if [ ! -f "$CEL_ROOT/rust/Cargo.toml" ]; then return 0; fi
  if have="$(rt_runtime_commit)"; then
    if [ "$have" = "$want" ]; then c_ok "runtime: ${have:0:12} (checkout ${want:0:12})"
    else c_warn "runtime: ${have:0:12} (checkout ${want:0:12}) - run: cel update"; fi
  else
    c_warn "runtime: not built (checkout ${want:0:12}) - run: cel update"
  fi
  n="$(rt_folders | grep -c . || true)"
  c_ok "runtime folders: $n kept (at most $RT_KEEP, $(rt_bin_base))"
  ch="$(rt_toolchain_channel)"
  if have rustup && rustup toolchain list 2>/dev/null | grep -q "^$ch"; then
    c_ok "toolchain: $ch"
  else
    c_warn "toolchain: $ch not installed - run: cel setup"
  fi
  return 0
}

# `cel gc`: the build cache keeps every intermediate a build ever made. What
# no kept runtime folder can have used - entries older than the oldest of the
# last RT_KEEP installs - is removed; cargo rebuilds anything it needs again.
# Nothing is pruned until RT_KEEP folders exist, so a fresh box keeps its
# cache. Prints one summary line when anything is (or would be) removed.
rt_gc_target() { # <dry 0|1>
  local dry="$1" target oldest n=0 e
  target="$(rt_target_dir)"
  [ -d "$target" ] || return 0
  oldest="$(rt_folders | sed -n "${RT_KEEP}p")"
  [ -n "$oldest" ] || return 0
  oldest="$(rt_bin_base)/$oldest"
  while IFS= read -r -d '' e; do
    n=$((n + 1))
    [ "$dry" -eq 1 ] || rm -rf "$e"
  done < <(find "$target" -mindepth 3 -maxdepth 4 \
    \( -path '*/deps/*' -o -path '*/build/*' -o -path '*/incremental/*' -o -path '*/.fingerprint/*' \) \
    -not -path '*/deps/*/*' -not -path '*/build/*/*' -not -path '*/incremental/*/*' -not -path '*/.fingerprint/*/*' \
    ! -newer "$oldest" -print0 2>/dev/null)
  [ "$n" -eq 0 ] || printf 'gc: rust build cache: %d entries older than the last %d runtime installs %s\n' \
    "$n" "$RT_KEEP" "$([ "$dry" -eq 1 ] && printf 'would be removed' || printf removed)"
  return 0
}
