# shellcheck shell=bash
# A REAL, TINY CARGO WORKSPACE, for the tests that need the real cargo's
# freshness rules (lib/rt.sh rt_cargo). It has the shape behind cel update's
# E0599 at 9f925aa: cel-proc is a leaf crate that nothing commit-stamped is
# upstream of, so only mtimes tell cargo whether it is fresh. The binaries
# (cel, cel-watchdog, cel-agent) embed CEL_BUILD_COMMIT, print what cel-proc
# says, and answer the reconcile pass's probes as a runtime with `cel disk`
# and the sandbox jobs does. Its states:
#   comm        Proc::comm only, and the binaries print it
#   start_time  adds Proc::start_time; the binaries print that
#   wip         start_time answers "wip" (a worker's change)

# The toolchain is found through the HOME the test started with (a fixture may
# move HOME), and the pinned compiler through the toolchain file of the
# checkout this file is in (a fixture may move CEL_ROOT, and a reviewer's
# CEL_ROOT names the plane).
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
_CARGO_WS_RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}" _CARGO_WS_CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}"
_CARGO_WS_TOOLCHAIN="$(cd "${BASH_SOURCE[0]%/*}/../.." && pwd)/rust/rust-toolchain.toml"
cargo_ws_env() { # -> the real cargo on PATH, its homes exported; 1 when there is none
  unset CARGO_LOG # a fake cargo's log elsewhere; the real cargo reads it as a log filter
  export RUSTUP_HOME="$_CARGO_WS_RUSTUP_HOME" CARGO_HOME="$_CARGO_WS_CARGO_HOME" PATH="$_CARGO_WS_CARGO_HOME/bin:$PATH"
  command -v cargo >/dev/null || { echo "no cargo: this test needs the real one"; return 1; }
}

_cargo_ws_file() { mkdir -p "$(dirname "$1")" && cat >"$1"; } # <path> < content

cargo_ws_write() { # <rust dir> <comm|start_time|wip> - the workspace in that state (Cargo.lock included)
  local d="$1"
  mkdir -p "$d" && cp "$_CARGO_WS_TOOLCHAIN" "$d/rust-toolchain.toml" || return 1
  _cargo_ws_file "$d/Cargo.toml" <<'EOF'
[workspace]
resolver = "2"
members = ["crates/cel", "crates/cel-proc"]
EOF
  _cargo_ws_file "$d/crates/cel-proc/Cargo.toml" <<'EOF'
[package]
name = "cel-proc"
version = "0.0.0"
edition = "2021"
EOF
  _cargo_ws_file "$d/crates/cel/Cargo.toml" <<'EOF'
[package]
name = "cel"
version = "0.0.0"
edition = "2021"
[dependencies]
cel-proc = { path = "../cel-proc" }
[[bin]]
name = "cel"
path = "src/main.rs"
[[bin]]
name = "cel-watchdog"
path = "src/watchdog.rs"
[[bin]]
name = "cel-agent"
path = "src/agent.rs"
EOF
  printf 'include!("main.rs");\n' | _cargo_ws_file "$d/crates/cel/src/watchdog.rs"
  printf 'include!("main.rs");\n' | _cargo_ws_file "$d/crates/cel/src/agent.rs"
  local method=start_time answer=start_time
  case "$2" in
    comm) method=comm ;;
    start_time) ;;
    wip) answer=wip ;;
    *) echo "cargo_ws_write: no state $2" >&2; return 1 ;;
  esac
  {
    printf 'pub struct Proc;\nimpl Proc {\n'
    printf '    pub fn comm(&self) -> &%sstatic str { "comm" }\n' "'"
    [ "$2" = comm ] || printf '    pub fn start_time(&self) -> &%sstatic str { "%s" }\n' "'" "$answer"
    printf '}\n'
  } | _cargo_ws_file "$d/crates/cel-proc/src/lib.rs"
  sed "s/@METHOD@/$method/" <<'EOF' | _cargo_ws_file "$d/crates/cel/src/main.rs"
fn main() {
    let arg = std::env::args().nth(1).unwrap_or_default();
    if arg == "disk" || arg.starts_with("sandbox-") {
        eprintln!("usage: cel {arg}");
        std::process::exit(2);
    }
    println!("{} {} {}", env!("CARGO_BIN_NAME"), env!("CEL_BUILD_COMMIT"), cel_proc::Proc.@METHOD@());
}
EOF
  [ -f "$d/Cargo.lock" ] || ( cd "$d" && cargo generate-lockfile --offline --quiet )
}
