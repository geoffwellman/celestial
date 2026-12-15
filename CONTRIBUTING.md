# Contributing

Use issues for reproducible bugs and scoped proposals. For security issues,
follow [SECURITY.md](SECURITY.md) instead of opening a public report.

## Development

Work on GNU/Linux with Bash, Git, GNU coreutils, Python 3, jq, Python yq and
Node 24.x. You do not need provider credentials or a running agent fleet for
the test suite. Do not run `cel setup` merely to test a patch: it installs
third-party tools into your real user environment.

```sh
bash tests/run.sh
node --test tests/http-server.test.mjs
python3 tools/release/hygiene.py
```

The shell runner accepts a test-name substring filter, a single test file, or
both, for example:

```sh
bash tests/run.sh gc_
bash tests/run.sh disk.test.sh
bash tests/run.sh release.test.sh
```

A filtered run still waits for the box-wide suite lock, so only one suite runs
at a time.

CI runs the suite as six parallel shards, `bash tests/run.sh --shard i/6`
(`--list` prints the files a run would take without running them). Every test
file is in exactly one shard, chosen from the file list and
`tests/shard-times.txt` alone (the seconds each file took in CI; any run
also starts its longest files first), and a `Shard plan and coverage` job
runs `bash tests/run.sh --check-shards 6` before any of them starts: the
shards together are the whole suite, each file once, and every other file
under `tests/` is a helper (`tests/lib/`, `tests/fixtures/`) or is named in
`tests/run.sh` (`_SUITE_NOT_SHARDED`) with how it runs - so a test file that
no shard would run fails the check. Write a test as `tests/<name>.test.sh`;
one file that grows past a few minutes in CI sets the floor for its shard, so
split it by subject (the guard's cases are `tests/guard-*.test.sh`, sharing
`tests/lib/guard-fixture.sh`). The sandbox image is built only for a shard
holding a test that uses `tests/lib/sandbox-image.sh`, directly or through
another helper (`--list --using tests/lib/sandbox-image.sh`). The Rust runtime
is built once for all shards, the dashboard build check and HTTP regressions
run once beside them, and the `Regression suite` check passes only when every
one of those jobs passed. A shard leaves `cargo test` and the dependency fence
to the `Rust (plain cargo)` job; an unsharded local run still does both. When
shards drift apart in length, refresh `tests/shard-times.txt` from the
shards' "Seconds per file" step output.

Tests use temporary Git repositories, isolated state roots and executable
fixtures for external CLIs. Preserve that isolation. Never point a regression
fixture at a real workspace, provider account, private page store or live fleet.

The runner fences the box's agent hosts off. Under it, `rex`, `herdr` and the
Herdr workspace manager run only as a test's fake - a shell function, or a
file under the test's own temporary directory or `tests/`; anything else is
refused before it runs, and the refusal fails the test and the run, naming the
program. Give the test a fake. The agent runtimes (`claude`, `pi`, `omp`,
`opencode`, `codex`, `agy`) are as absent as on a box without them unless a
test fakes them. The runner also gives the run its own `XDG_RUNTIME_DIR`, so no
client finds a live Rex server or user bus, and it always runs in a real bash
process: started by `sh` or an in-process interpreter, it starts itself again
in one; sourced, it refuses.

A helper in `tests/lib/` runs only under the suite. Each one a test sources begins
with a line that loads `tests/lib/suite-only.sh`: under the runner that proof
(`cel_under_suite`, the process's ancestry) passes and the helper loads as before;
sourced by hand, or by a process a test detached with `setsid`, it returns 2 and
defines nothing, and its refusal names `/bin/bash tests/run.sh`. A helper run as a
program (CI's sandbox-image and gc-parity builds) is its own tool and is not
guarded. Pane probes and the launch's typing reach herdr through the same fence as
every other agent host.

After the run, the runner reads the box's own agent hosts back, read only: `rex ls`
(with `--autostart=false`, which starts no server), `herdr agent list`, and the
`/proc` working folders of `omp`, `claude`, `pi`, `opencode`, `codex` and `agy`. A
session in the box's Rex whose label is under a `cel-tests.*` root (the run's own
temporary root, and any suite's), an herdr agent whose folder is, or a runtime
working in one, is named with a LEAK line and fails the run. The sweep at the end of
each test already kills what is still in the run's own folder, so a LEAK is something
that outlived its test. A runner started inside a test (a suite nested in a suite)
reads only a fake there: its PATH holds the fence's sentinels and the test's
stand-ins, which it never runs. A test that needs an agent host gives it a fake, so
nothing real is started or left.

The runner also keeps the network, the owner's logins and the provider keys away
from tests. Every test process, and the file-level shell that sources it, runs with
the proxy variables (`http_proxy`, `https_proxy`, `all_proxy` and their upper-case
forms, `NODE_USE_ENV_PROXY=1` for node's fetch) pointing at a dead port. curl,
python's urllib, bun's fetch, node's fetch and the cel commands that use them send
their requests there, and the connection fails at once. `tests/suite-isolation.test.sh`
proves that each of those clients goes to the proxy, using a listener the test owns
as the proxy.

What this does not fence, and the run does not claim to: a client that ignores the
proxy variables, a raw socket, and any path that never reads them. Loopback stays
open, so a box service on 127.0.0.1 (the model gateway, the dashboard) is reachable
from a test. The real home is not hidden: a test that reads an absolute path into it
reads it. A kernel-enforced fence (a systemd scope with an IP filter) was built and
removed: a user manager that cannot load BPF filters does not enforce one, and the
box's does not, so it claimed a fence it did not give. A bubblewrap namespace is
AppArmor-confined on this box and cannot read the runner's `/proc`, so the suite's
own checks that the runner is the ancestor (cel_under_suite, under_suite) fail closed.
A kernel-enforced fence needs either a user manager that can load BPF filters
(privileged), or a network namespace, which needs the runner-membership token: filed
as a follow-up.

Each test also has a scratch HOME under the run's own directory. Nothing of the
real home comes in except the git identity (`user.name`, `user.email`,
`init.defaultBranch`), the Rust toolchain's homes (CARGO_HOME, RUSTUP_HOME) and the
Chrome lookup (`CEL_TEST_TOOLS_HOME`, which `tests/lib/dash-browser.mjs` reads).

The provider and forge credentials (`_SUITE_PROVIDER_NAMES`, and any name ending
in `_API_KEY`, `_API_TOKEN`, `_AUTH_TOKEN`, `_TOKEN`, `_SECRET`, `_PASSWORD`) are
removed from the environment before any test starts. Each provider URL seam a
library reads from the environment (`CEL_SUB_*_URL`, `CEL_CPA_GATEWAY_URL`,
`CEL_EFFECTS_REGISTRY`, `CEL_WATCHDOG_REPO_URL`, `DAYTONA_API_URL`, `DAYTONA_V2_API_URL`,
`ANTHROPIC_BASE_URL`, `OPENAI_BASE_URL`) is set to `http://127.0.0.1:9`. A test
that wants a stub sets its own value.

A test that really needs the network opts in by name and by host, with one line of its
own file: `# network: <test> <host>[,<host>...] <reason>`, for example
`# network: test_live_thing api.example.com why it needs the real forge`. A host is a
DNS name with a dot in it, or a dotted IPv4 address. The runner reads every such line
when it starts and refuses the whole run, naming the file and the test, when a line
names no host; `grep -rn '^# network:' tests/` lists them. The named hosts must resolve
before the test starts: a name that does not fails that test, with the name in its
output, and the test does not run.

The test keeps the proxy fence, with its named hosts added to NO_PROXY, exactly by name
(node matches exact hosts only). Clients that honour the proxy variables reach those
hosts directly and no others: every other host still goes to the dead proxy. The test
reads its named hosts from `CEL_SUITE_OPTIN_HOSTS`. A client that ignores the variables
is unfenced for an opted-in test, as for every test. A named host's address can change
between the resolve and the connect, which is a limit of a name, not of the fence.

One test opts in: vendored-skills.test.sh's
test_modern_web_guidance_answers_from_the_installed_cli, which names registry.npmjs.org,
the only host `tools/skills/vendor.py fetch` downloads from (npm tarballs).
tests/suite-isolation.test.sh proves the opt-in (test_g): the named host is reached
directly, and an unnamed one goes to the proxy and is not reached.

## Changes

- Keep mechanisms in `lib/` or the existing tool; keep workspace-specific
  policy and content in the workspace, not in the plane.
- For a bug, show the original observable failure and that the same scenario
  succeeds after the fix. Retain a regression test when it catches a plausible
  recurrence. Do not replace unknown or failed safety checks with success.
- For UI changes, exercise the real browser surface as well as affected HTTP
  behavior. Do not claim browser verification from string inspection alone.
- Review every caller of a changed shell/API contract, including failure paths
  and commands invoked inside `if`/`||` contexts where Bash errexit differs.
- Dependency changes must identify an exact release/commit, verify published
  checksums where used, and exercise failure propagation without installing
  into another contributor's machine state.
- Update affected usage documentation and add one changelog fragment,
  `changelog.d/<branch>.md`, under `### Added`, `### Changed`, `### Fixed` or
  `### Removed` headings. Never edit `CHANGELOG.md` directly: the release cut
  moves fragments into it. Describe verification and any remaining limits in
  the pull request. Keep unrelated cleanup out.

Use fictional names and domains such as `example.invalid`. Do not submit real
workspace names, organisation identifiers, ticket keys, machine paths, session
logs, credentials or a private release denylist, even as test fixtures. Do not
paste an unredacted failing request or environment dump into an issue.

Public CI scans Git history as well as current source. Run the local checks
before committing. If sensitive content was committed or posted, stop and
report privately; deleting the current line or force-pushing is not proof that
all hosted copies disappeared. See the [release checklist](docs/release-checklist.md).

By contributing, you confirm you have permission to submit the change under
this repository's MIT licence. Preserve existing copyright and third-party
attribution.
