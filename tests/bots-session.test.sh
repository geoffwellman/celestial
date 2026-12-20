# shellcheck shell=bash
# A bot's session (b163, host slice 1): the pool and model it bills, its spend and cap, stop(), and the broker.
test_bots_session_pool_spend_stop_and_broker() {
  node --test "$CEL_ROOT/tests/bots-session.test.mjs"
}
