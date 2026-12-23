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

# THE REQUIRED CHECK NAMES EVERY JOB THAT RUNS ON A PR OR A PUSH, AND A JOB ADDED LATER CANNOT BE LEFT OUT. verify ("Tests
# and publication hygiene", the only required check) needs every job gated off the schedule, and its step requires each
# one's result to be success; a job it does not need, or whose result it does not read, would let a red job pass the
# gate unseen. It runs always(), so a failed or cancelled need turns it red rather than skipping it.
test_verify_needs_every_non_schedule_job_and_requires_each_to_succeed() {
  python3 - "$CEL_ROOT/.github/workflows/ci.yml" <<'PY'
import os, re, subprocess, sys, yaml
jobs = yaml.safe_load(open(sys.argv[1]))['jobs']
gated = {n for n, j in jobs.items() if n != 'verify' and "github.event_name == 'schedule'" not in str(j.get('if', ''))}
verify = jobs['verify']
needs = verify.get('needs', [])
needs = {needs} if isinstance(needs, str) else set(needs)
assert needs == gated, ('verify needs', sorted(needs), 'the jobs gated off the schedule', sorted(gated))
assert 'always()' in str(verify.get('if', '')), verify.get('if')
# The gate is RUN, as GitHub runs it (bash -e), once with every job green and once for each job and each other result:
# reading its text would miss a job whose result is taken into env and never tested.
def gate(results):
    for step in verify['steps']:
        env = {'PATH': os.environ['PATH']}
        for k, v in step.get('env', {}).items():
            m = re.fullmatch(r'\$\{\{ needs\.([\w-]+)\.result \}\}', str(v))
            assert m, f'verify env {k} is not the result of one job: {v}'
            env[k] = results[m[1]]
        if subprocess.run(['bash', '-e', '-c', step['run']], env=env, stdout=subprocess.DEVNULL).returncode:
            return False
    return True
green = dict.fromkeys(gated, 'success')
assert gate(green), 'verify is red though every job succeeded'
for n in sorted(gated):
    for result in ('failure', 'cancelled', 'skipped', ''):
        assert not gate({**green, n: result}), f'verify passes though {n} is {result or "missing"}'
PY
}
