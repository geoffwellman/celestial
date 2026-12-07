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
