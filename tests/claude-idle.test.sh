# shellcheck shell=bash
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
rt_fixture_install  # `cel inbox` is the Rust runtime (lib/rt.sh)
test_claude_native_idle_watcher_identity_retry_and_cursor_contract() {
  python3 "$CEL_ROOT/tests/claude-idle.test.py"
}
