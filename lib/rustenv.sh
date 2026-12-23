# shellcheck shell=bash
# lib/rustenv.sh - THE RUST HOMES AND THE PINNED TOOLCHAIN, for every place cel
# starts cargo, rustc or rustup (lib/rt.sh, the reviewers' cargo shim,
# `cel box build-slot`, the suite, its test helpers).
#
# rustup and cargo take their homes from HOME: RUSTUP_HOME=$HOME/.rustup and
# CARGO_HOME=$HOME/.cargo. A cel build run with HOME set to a scratch folder
# therefore finds no toolchain there and downloads one, every time. So when
# RUSTUP_HOME or CARGO_HOME is unset and HOME is not this user's home, the
# homes are this user's real ones: the passwd entry of this uid (getent). An
# explicit variable always wins, and a real HOME exports nothing, so it behaves
# exactly as it did.
#
# CARGO_HOME also holds the registry cache and the credentials. The real home
# is taken only when the passwd entry is this uid's own folder: anything else
# is refused, never written to. A CI container whose HOME is its own, and holds
# the toolchain, uses that HOME's rustup when the caller set no RUSTUP_HOME.
#
# Under a scratch HOME rustup is told never to install (RUSTUP_AUTO_INSTALL=0,
# which rustup reads at ensure_active_toolchain in its src/config.rs), so a
# cargo reached through bash -c or make cannot download either. The rustup
# commands that would install are refused there outright.
#
# rust_toolchain_check <dir> <program> [args...]: under a scratch HOME a build
# runs only when the toolchain it needs is installed - the `+name` argument's
# when there is one, else the pinned one (the nearest rust-toolchain file above
# <dir>) with the components and targets that file names. It reads rustup's own
# files and never runs rustup, so nothing can be downloaded. With no rust-toolchain
# file above <dir>, the default toolchain settings.toml names is checked the same way.
# When the one checked is not there it refuses, says why and what to run. A real
# HOME is not checked, as before.
[ -n "${_CEL_RUSTENV:-}" ] && return 0
_CEL_RUSTENV=1

# This user's home as the passwd database names it; empty when there is no entry.
rust_real_home() {
  local h
  h="$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f6)" || h=""
  printf '%s' "${h%/}"
}

# Sets RUSTUP_HOME and CARGO_HOME for this process and its children, when they
# are unset or empty and HOME is not this user's home, and _RUST_SCRATCH=1 then
# (0 for a real HOME). _RUST_RUSTUP_DEFAULT and _RUST_CARGO_DEFAULT are 1 for
# each of them this set. 1 when the real home cannot be used: one this uid does
# not own; said on stderr.
rust_homes() {
  local real home="${HOME%/}"
  real="$(rust_real_home)"
  _RUST_SCRATCH=0
  if [ -n "$real" ] && [ "$home" = "$real" ]; then return 0; fi
  _RUST_SCRATCH=1
  if [ -n "$real" ] && [ "$(stat -c %u -- "$real" 2>/dev/null)" != "$(id -u)" ]; then
    printf 'cel: your home directory %s is not owned by this user - cargo and rustup homes are not taken from it; set RUSTUP_HOME and CARGO_HOME\n' "$real" >&2
    return 1
  fi
  export RUSTUP_AUTO_INSTALL=0
  if [ -n "$real" ]; then
    if [ -z "${RUSTUP_HOME:-}" ]; then export RUSTUP_HOME="$real/.rustup"; _RUST_RUSTUP_DEFAULT=1; fi
    if [ -z "${CARGO_HOME:-}" ]; then export CARGO_HOME="$real/.cargo"; _RUST_CARGO_DEFAULT=1; fi
  fi
  return 0
}

# The cargo home this process uses (CARGO_HOME, else ~/.cargo) as rust_homes resolves it.
rust_cargo_home() {
  rust_homes 2>/dev/null || true
  printf '%s' "${CARGO_HOME:-$HOME/.cargo}"
}

# The nearest rust-toolchain.toml (or the plain rust-toolchain) above <dir>.
_rust_pinned_file() { # <dir> -> its path, or nothing
  local d f
  d="$(cd "$1" 2>/dev/null && pwd -P)" || return 0
  while :; do
    for f in "$d/rust-toolchain.toml" "$d/rust-toolchain"; do
      if [ -f "$f" ]; then printf '%s' "$f"; return 0; fi
    done
    [ "$d" != / ] || return 0
    d="${d%/*}"; [ -n "$d" ] || d=/
  done
}
# The channel a toolchain file names: the toml's `channel`, or the file's first word.
_rust_channel() { # <file>
  case "$1" in
    *.toml) sed -n 's/^channel *= *"\([^"]*\)".*/\1/p' "$1" | head -n1 ;;
    *) sed -e 's/#.*//' -e 's/[[:space:]]//g' "$1" | sed -n '/./{p;q;}' ;;
  esac
}
# A toml array's words, one per line: `components = ["clippy", "rustfmt"]`.
_rust_array() { # <file> <key>
  sed -n "s/^$2 *= *\[\(.*\)\].*/\1/p" "$1" | head -n1 | tr -d '" ' | tr ',' '\n' | sed '/^$/d'
}

# Refused: say why, what the owner runs, and that nothing was downloaded.
_rust_refuse() { # <why>
  local real
  real="$(rust_real_home)"
  printf 'cel: cannot build with the pinned Rust toolchain here: %s.\n' "$1" >&2
  printf '  HOME=%s is not your home, so rustup and cargo would look under it and download the toolchain.\n' "$HOME" >&2
  printf '  A build under a scratch HOME never downloads one, and nothing was downloaded.\n' >&2
  if [ -n "$real" ]; then
    printf '  Run `cel setup` from your own shell (HOME=%s) to install the pinned toolchain, then retry.\n' "$real" >&2
  else
    printf '  Run `cel setup` from your own shell, or set RUSTUP_HOME and CARGO_HOME to an installed toolchain.\n' >&2
  fi
}

# The installed toolchain directory for <channel> under <rustup home>: printed; nothing and 1 when none.
_rust_installed() { # <rustup home> <channel>
  local d
  for d in "$1/toolchains/$2"-*; do
    [ -f "$d/lib/rustlib/components" ] && { printf '%s' "$d"; return 0; }
  done
  return 1
}

# The rustup home that holds <channel>, printed: RUSTUP_HOME (else HOME's) first; then, when the caller set no
# RUSTUP_HOME and HOME is this uid's, HOME's own rustup (a CI container whose HOME is not the passwd home). When
# neither holds it, the home first looked in is printed and 1 returned.
_rust_home_for() { # <channel>
  local rh="${RUSTUP_HOME:-$HOME/.rustup}"
  if _rust_installed "$rh" "$1" >/dev/null; then printf '%s' "$rh"; return 0; fi
  if [ "${_RUST_RUSTUP_DEFAULT:-0}" = 1 ] && [ "$(stat -c %u -- "$HOME" 2>/dev/null)" = "$(id -u)" ] \
    && _rust_installed "$HOME/.rustup" "$1" >/dev/null; then
    printf '%s' "$HOME/.rustup"; return 0
  fi
  printf '%s' "$rh"; return 1
}

# Makes <rustup home> the one this process and its children use, when it is not already, and CARGO_HOME with it
# when the caller left CARGO_HOME to the default.
_rust_use_home() { # <rustup home>
  [ "$1" = "${RUSTUP_HOME:-$HOME/.rustup}" ] && return 0
  export RUSTUP_HOME="$1"
  [ "${_RUST_CARGO_DEFAULT:-0}" != 1 ] || export CARGO_HOME="$HOME/.cargo"
}

# No rust-toolchain file above <dir>: the box's default toolchain runs, as it does on the real home. It must be
# installed under the rustup home (settings.toml names it); nothing is downloaded, since RUSTUP_AUTO_INSTALL=0.
_rust_default_check() { # <dir> -> 0 when the default toolchain is installed; 1 refused, said on stderr
  local rh="${RUSTUP_HOME:-$HOME/.rustup}" def
  def="$(sed -n 's/^default_toolchain = "\(.*\)"$/\1/p' "$rh/settings.toml" 2>/dev/null)"
  [ -n "$def" ] || { _rust_refuse "no rust-toolchain file names the compiler above $1, and $rh names no default toolchain - run cel setup in your real home"; return 1; }
  [ -x "$rh/toolchains/$def/bin/cargo" ] && [ -x "$rh/toolchains/$def/bin/rustc" ] \
    || { _rust_refuse "the default toolchain $def is not installed in $rh - run cel setup in your real home"; return 1; }
  return 0
}

rust_toolchain_check() { # <dir> <program> [args...] -> 0 when it may run; 1 refused, said on stderr
  local dir="$1" prog="${2##*/}" file ch="" d="" base="" host="" c t miss="" rh
  local -a comps=() targets=() rest=("${@:3}")
  rust_homes || return 1
  [ "$_RUST_SCRATCH" = 1 ] || return 0
  # rustup commands that would install a toolchain or a component are not run here at all
  if [ "$prog" = rustup ]; then
    case "${rest[0]:-} ${rest[1]:-}" in
      "update "*|"self "*|"toolchain install"|"toolchain add"|"target add"|"component add"|"default "*)
        _rust_refuse "rustup ${rest[*]} would install a toolchain or a component" ; return 1 ;;
    esac
  fi
  # `cargo +name`: that toolchain must be installed; the pinned one is not what runs
  case "${rest[0]:-}" in
    +*)
      ch="${rest[0]#+}"
      rh="$(_rust_home_for "$ch")" || { _rust_refuse "toolchain $ch is not installed in $rh"; return 1; }
      _rust_use_home "$rh"
      return 0 ;;
  esac
  if [ -n "${RUSTUP_TOOLCHAIN:-}" ]; then
    ch="${RUSTUP_TOOLCHAIN%% *}"
  else
    file="$(_rust_pinned_file "$dir")"
    if [ -z "$file" ]; then _rust_default_check "$dir"; return; fi
    ch="$(_rust_channel "$file")"
    [ -n "$ch" ] || { _rust_refuse "$file names no channel"; return 1; }
    case "$file" in *.toml)
      mapfile -t comps < <(_rust_array "$file" components)
      mapfile -t targets < <(_rust_array "$file" targets) ;;
    esac
  fi
  rh="$(_rust_home_for "$ch")" || { _rust_refuse "toolchain $ch is not installed in $rh"; return 1; }
  _rust_use_home "$rh"
  d="$(_rust_installed "$rh" "$ch")"
  base="${d##*/}"; host="${base#"$ch"-}"
  # the minimal profile's cargo and rustc, then the components and targets the file names
  for c in cargo rustc "${comps[@]}"; do
    grep -Fxq -e "$c-$host" -e "$c-preview-$host" "$d/lib/rustlib/components" || miss="$miss $c"
  done
  for t in "${targets[@]}"; do
    grep -Fxq "rust-std-$t" "$d/lib/rustlib/components" || miss="$miss rust-std-$t"
  done
  if [ -n "$miss" ]; then _rust_refuse "toolchain $ch in $rh lacks${miss}"; return 1; fi
  return 0
}
