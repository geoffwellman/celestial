# shellcheck shell=bash
# tests/checkpoint.test.sh, split by topic (b246): the risk cards: explanations, the fill-in, rendering, images and the labelling feed.
# The shared fixtures and rules are in tests/lib/checkpoint-helpers.sh.
source "$CEL_ROOT/tests/lib/checkpoint-helpers.sh"
rt_fixture_install  # `cel inbox` is the Rust runtime (lib/rt.sh)
