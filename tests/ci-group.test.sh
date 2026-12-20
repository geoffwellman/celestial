# shellcheck shell=bash
# A reusable workflow sees the caller's event (release.yml is dispatched).
test_ci_groups_separate_releases_and_the_nightly_scan_from_landings() {
  python3 - "$CEL_ROOT/.github/workflows/ci.yml" <<'PY'
import re, sys, yaml
expression = yaml.safe_load(open(sys.argv[1]))['concurrency']['group']
# Evaluate the workflow's event == literal && group || ... || ref chain.
choices = re.fullmatch(r'ci-\$\{\{ (.*) \}\}', expression)[1].split(' || ')
assert choices.pop() == 'github.ref'
groups = [re.fullmatch(r"github.event_name == '(\w+)' && '(\w+)'", c).groups() for c in choices]
def group(event, ref='refs/heads/main'):
    return next((name for key, name in groups if key == event), ref)
assert group('push') == 'refs/heads/main'
assert group('pull_request', 'refs/pull/10/merge') == 'refs/pull/10/merge'
assert group('schedule') == 'nightly'
for event in ('workflow_call', 'workflow_dispatch'):
    assert group(event) == 'release', (event, group(event))
PY
}
