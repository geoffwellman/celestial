#!/bin/sh
# WARMS A PRODUCT'S PACKAGE STORES in its dependencies layer
# (docs/agent-images.md). `cel image build` runs it as the agent user, with
# the recipe's inputs - lockfiles and the manifests they need, read from the
# repo's default branch - bind-mounted read-only at <inputs>, and one
# <kind>:<path> per `warm:` entry:
#
#   cargo:<dir>    cargo fetch --locked in <dir> (the toolchain its
#                  rust-toolchain file names is installed on the way)
#   bun:<dir>      bun install --frozen-lockfile --ignore-scripts
#   npm:<dir>      npm ci --ignore-scripts
#   pip:<file>     pip download -r <file> into ~/.cache/cel-wheels
#
# The stores stay (cargo's registry, bun's and npm's caches, the wheels);
# the copied inputs and whatever an install wrote beside them do not. No
# package's install scripts run.
set -eu
[ $# -ge 2 ] || { echo "usage: warm.sh <inputs> <kind>:<path>..." >&2; exit 2; }
src="$1"
shift
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cp -a "$src/." "$work/"

# cargo reads every member's manifest, and a manifest names targets that are
# source: each gets an empty stand-in, so the registry warms with no source.
cargo_stubs() { # <dir>
  find "$1" -name Cargo.toml | while IFS= read -r m; do
    grep -q '^\[package\]' "$m" || continue
    d="${m%/Cargo.toml}"
    mkdir -p "$d/src"
    [ -e "$d/src/lib.rs" ] || : >"$d/src/lib.rs"
    sed -nE 's/^[[:space:]]*(path|build)[[:space:]]*=[[:space:]]*"([^"]+\.rs)".*/\2/p' "$m" | while IFS= read -r p; do
      [ -e "$d/$p" ] && continue
      mkdir -p "$(dirname "$d/$p")"
      echo 'fn main() {}' >"$d/$p"
    done
  done
}

for step in "$@"; do
  kind="${step%%:*}" path="${step#*:}"
  echo "warm: $kind $path"
  case "$kind" in
    cargo)
      cargo_stubs "$work/$path"
      (cd "$work/$path" && cargo fetch --locked)
      # The toolchain that fetch installed is the default, so cargo works
      # anywhere in the image, not only below the rust-toolchain file.
      (cd / && rustup default >/dev/null 2>&1) \
        || rustup default "$(cd "$work/$path" && rustup show active-toolchain | cut -d' ' -f1)" ;;
    bun) (cd "$work/$path" && bun install --frozen-lockfile --ignore-scripts) ;;
    npm) (cd "$work/$path" && npm ci --ignore-scripts --no-audit --no-fund) ;;
    pip) pip download --quiet -r "$work/$path" -d "$HOME/.cache/cel-wheels" ;;
    *) echo "warm.sh: unknown kind '$kind' (cargo, bun, npm or pip)" >&2; exit 2 ;;
  esac
done
