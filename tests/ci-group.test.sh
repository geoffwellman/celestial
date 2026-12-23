# shellcheck shell=bash
# .github/workflows/ci.yml: a PR head runs once, under pull_request; main runs on push; and only a PR head's older run
# is cancelled by a newer one. A run on main is never cancelled or queued behind another (each has its own group).
test_ci_runs_a_pr_head_on_pull_request_and_main_on_push_only() {
  python3 - "$CEL_ROOT/.github/workflows/ci.yml" <<'PY'
import sys, yaml
spec = yaml.safe_load(open(sys.argv[1]))
on = spec.get('on', spec.get(True))
assert on['push'] == {'branches': ['main']}, on['push']
# only PRs into main, on the default events: a run against another base would stay green on the head after the PR is
# retargeted to main, and an `edited` run whose jobs skip would report the required check as passed
assert on['pull_request'] == {'branches': ['main']}, on['pull_request']
PY
}

test_ci_cancels_a_superseded_pr_run_and_never_a_run_on_main() {
  python3 - "$CEL_ROOT/.github/workflows/ci.yml" <<'PY'
import re, sys, yaml
concurrency = yaml.safe_load(open(sys.argv[1]))['concurrency']
assert concurrency['group'] == "ci-${{ github.ref == 'refs/heads/main' && format('main-{0}', github.run_id) || github.ref }}", concurrency['group']
assert concurrency['cancel-in-progress'] == "${{ github.ref != 'refs/heads/main' }}", concurrency['cancel-in-progress']
PY
}
