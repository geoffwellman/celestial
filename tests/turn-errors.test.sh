# shellcheck shell=bash
# The one table for a turn that ends in an error (tools/hooks/turn_errors.py):
# pacing, sorting, the reason patterns, and the reset time.
test_turn_errors_table_pacing_sorting_and_reasons_are_the_one_policy() {
  python3 "$CEL_ROOT/tests/turn-errors.test.py"
}
