# shellcheck shell=bash
# THE PARITY BASE'S RUNTIME, built once and reused. tests/gc-parity.test.sh
# compares this checkout's gc with GC_PASSES_PARITY_BASE's, whose `cel` it
# needs built. A cold build (the base's crates and dependencies) can take
# longer than a test's 120 s limit, so CI builds it in a step of its own
# before the suite, on the shard that holds that file
# (.github/workflows/ci.yml); on a box the first test to need it builds it.
# Kept in rust/target/gc-passes-parity, from a checkout of the base kept
# beside it (one path, so a warm target builds nothing).
#
#   GC_PASSES_PARITY_BASE         the base commit - named here alone
#   gc_parity_base_cel            the path of its `cel`
#   gc_parity_base_build [log]    builds it unless it is built; 0 when it is
#   bash tests/lib/gc-parity-base.sh   the same, for the checkout it is in (CI)
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
GC_PASSES_PARITY_BASE=0fc590d19a66a0dfdcd20b4a495895bdc0801fc6

gc_parity_base_cel() {
  printf '%s/rust/target/gc-passes-parity/debug/cel' "$CEL_ROOT"
}

gc_parity_base_build() { # [log file]
  local tgt="$CEL_ROOT/rust/target/gc-passes-parity" src h
  src="$tgt/base-checkout"
  "$(gc_parity_base_cel)" version --json 2>/dev/null \
    | grep -qF "\"commit\":\"$GC_PASSES_PARITY_BASE\"" && return 0
  git -C "$CEL_ROOT" cat-file -e "$GC_PASSES_PARITY_BASE^{commit}" 2>/dev/null \
    || git -C "$CEL_ROOT" fetch -q origin "$GC_PASSES_PARITY_BASE" 2>/dev/null || true
  # the owner's toolchain, wherever a test fixture points HOME; rustup
  # installs without putting ~/.cargo/bin on PATH (as tests/run.sh says)
  h="$(getent passwd "$(id -un)" 2>/dev/null | cut -d: -f6)"; h="${h:-$HOME}"
  rm -rf "$src"
  { git clone -q --shared --no-checkout "$CEL_ROOT" "$src" \
      && git -C "$src" checkout -q --detach "$GC_PASSES_PARITY_BASE" \
      && ( cd "$src/rust" && { [ ! -d "$h/.cargo/bin" ] || PATH="$h/.cargo/bin:$PATH"; } \
             && HOME="$h" CEL_BUILD_COMMIT="$GC_PASSES_PARITY_BASE" CARGO_TARGET_DIR="$tgt" \
             "$CEL_ROOT/bin/cel" box build-slot -- cargo build -q --locked --manifest-path Cargo.toml -p cel --bin cel ); } \
    >"${1:-/dev/null}" 2>&1
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  CEL_ROOT="$(cd "${0%/*}/../.." && pwd)"
  gc_parity_base_build /dev/stderr && "$(gc_parity_base_cel)" version --json
fi
