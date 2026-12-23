# shellcheck shell=bash
# The publication scan of a pushed branch (.github/workflows/publication-scan.yml) against the suite's workflow
# (ci.yml): every pushed branch is scanned by exactly one of them, the two run the same script, and the required check's
# name is on one job only, so no head can have two jobs reporting it.

_PS_REQUIRED="Tests and publication hygiene"

test_every_pushed_branch_is_scanned_by_exactly_one_workflow() {
  python3 - "$CEL_ROOT/.github/workflows" <<'PY'
import sys, yaml
d = sys.argv[1]
ci = yaml.safe_load(open(d + '/ci.yml'))
scan = yaml.safe_load(open(d + '/publication-scan.yml'))
ci_on = (ci.get('on') or ci.get(True))['push']
scan_on = (scan.get('on') or scan.get(True))['push']
assert ci_on == {'branches': ['main']}, ci_on
# tags too: ci.yml's branch filter leaves a pushed tag to this workflow
assert scan_on == {'branches-ignore': ['main'], 'tags': ['**']}, scan_on
for branch in ['main', 'feature/x', 'CEL-b246-ci-shards', 'release-1.2.3', 'x']:
    by_ci = branch in ci_on['branches']
    by_scan = branch not in scan_on['branches-ignore']
    assert by_ci != by_scan, (branch, 'scanned by', by_ci, by_scan)
job = scan['jobs']['scan']
assert 'if' not in job, 'the scan job is conditional, so a push can skip it'
PY
}

test_the_pushed_branch_scan_and_the_hygiene_job_run_one_script() {
  python3 - "$CEL_ROOT" <<'PY'
import sys, yaml
root = sys.argv[1]
ci = yaml.safe_load(open(root + '/.github/workflows/ci.yml'))
scan = yaml.safe_load(open(root + '/.github/workflows/publication-scan.yml'))
def runs(job):
    return [s.get('run', '') for s in job['steps']]
assert any('tools/ci/publication-scan.sh' in r for r in runs(ci['jobs']['hygiene'])), 'hygiene job does not run the shared script'
assert any('tools/ci/publication-scan.sh' in r for r in runs(scan['jobs']['scan'])), 'pushed-branch scan does not run the shared script'
for r in runs(ci['jobs']['hygiene']) + runs(scan['jobs']['scan']):
    assert 'gitleaks git' not in r and 'hygiene.py' not in r, 'a scan step is copied inline, not shared'
PY
}

test_the_required_check_name_is_on_exactly_one_job_in_the_repo() {
  python3 - "$CEL_ROOT/.github/workflows" "$_PS_REQUIRED" <<'PY'
import glob, sys, yaml
required = sys.argv[2]
names = []
for path in sorted(glob.glob(sys.argv[1] + '/*.yml')):
    spec = yaml.safe_load(open(path))
    for key, job in spec['jobs'].items():
        names.append((path.rsplit('/', 1)[1], key, job.get('name', key)))
hits = [n for n in names if n[2] == required]
assert len(hits) == 1, hits
PY
}

test_the_pushed_branch_scan_has_its_own_job_name_and_the_list_names_it() {
  local scan_name listed
  scan_name="$(python3 -c 'import sys,yaml; print(yaml.safe_load(open(sys.argv[1]))["jobs"]["scan"]["name"])' "$CEL_ROOT/.github/workflows/publication-scan.yml")"
  listed="$(sed -n 's/^_SOLO_PUSH_SCAN_CHECK="\(.*\)"$/\1/p' "$CEL_ROOT/lib/solo.sh")"
  assert_eq "$scan_name" "$listed" || return 1
  [ "$scan_name" != "$_PS_REQUIRED" ] || { echo "the scan reports the required check's name"; return 1; }
}
