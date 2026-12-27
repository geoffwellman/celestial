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

CI runs the suite as sixteen parallel shards, `bash tests/run.sh --shard i/16`
(`--list` prints the files a run would take without running them). Every test
file is in exactly one shard, chosen from the file list and
`tests/shard-times.txt` alone (the seconds each file took in CI; the planner
charges a pool file half its time, since two run side by side, and a file that
runs alone after the pool its whole time; longest files are placed first), and
a `Shard plan and coverage` job
runs `bash tests/run.sh --check-shards 16` before any of them starts: the
shards together are the whole suite, each file once, and every other file
under `tests/` is a helper (`tests/lib/`, `tests/fixtures/`) or is named in
`tests/run.sh` (`_SUITE_NOT_SHARDED`) with how it runs - so a test file that
no shard would run fails the check. Write a test as `tests/<name>.test.sh`;
one file that grows past a few minutes in CI sets the floor for its shard, so
split it by subject (the guard's cases are `tests/guard-*.test.sh`, sharing
`tests/lib/guard-fixture.sh`). The sandbox image is built only for a shard
holding a test that uses `tests/lib/sandbox-image.sh`, directly or through
another helper (`--list --using tests/lib/sandbox-image.sh`), and any run whose
files use it builds it before its first test (see "What is not fenced"). The Rust runtime
is built once for all shards, the dashboard build check and HTTP regressions
run once beside them, and the `Tests and publication hygiene` check passes only when every
one of those jobs passed. A shard leaves `cargo test` and the dependency fence
to the `Rust (plain cargo)` job; an unsharded local run still does both. When
shards drift apart in length, refresh `tests/shard-times.txt` from the
shards' "Seconds per file" step output. A pull request's head is tested once,
by its `pull_request` run; a push runs the suite only on `main`.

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

The proxy is the first layer. Under it, the kernel holds the line for a client that
ignores the proxy variables, a raw socket and any path that never reads them. Every
test process, and the file-level shell that sources a test file, runs in its own user,
network, mount and pid namespaces, made without privilege (`tests/run.sh --fence-ns`,
which the runner calls; the command inside runs as your own user, not as root):

- Network. The namespace has only its own loopback. The box's real loopback services (the model gateway, the dashboard,
  the pages and a2a: each port that answers on the machine, named by the runner as `CEL_SUITE_BOX_LIVE`) do not answer,
  no address outside loopback is routable, and a server a test starts for itself on loopback works. The runner starts a
  listener on the box's loopback before any test (`CEL_SUITE_CANARY_PORT`) to stand in for the real services, and probes
  1.1.1.1:443 from outside (`CEL_SUITE_PUBLIC_LIVE`), the address the fence tests refuse from inside:
  `tests/suite-kernel-fence.test.sh` shows a test is refused them.
  Every run pays these probes once, before its first test, however small the run. The box's loopback ports
  (`CEL_SUITE_BOX_LIVE`) and, where tailscale reports a tailnet address, the same ports on that address
  (`CEL_SUITE_TAILNET_LIVE`) are each refused at once where nothing listens; a port that drops its connection
  instead costs its 2 s timeout. 1.1.1.1:443 has a 5 s timeout: the wait a run pays where the route to it
  blackholes rather than refuses.
- Home and sockets. In the mount namespace the owner's real home, the real XDG folders and
  the box's real runtime folder (`/run/user/<uid>`, where rex, dbus and agent sockets are
  reached by path, which a network namespace does not confine) are covered whole by an empty
  folder, except what the
  suite needs and the folders that lead to it: the checkout (and its git folder), this
  run's directory, the Rust toolchain's homes, mise's, the Chrome lookup and the
  folders on `PATH`. A test that reads the real home by absolute path reads nothing, but for the tool installs.
  A link on `PATH` to a regular executable file keeps that file, the `bin/` folder it sits in and a Python venv's
  root, bound READ ONLY: a test can run them and cannot change them. A link to a folder (`~/.config/gh`, say) or to
  a file that is not executable keeps nothing. On this box the kept installs are the pipx venvs (yq, git-filter-repo,
  yt-dlp), uv's tools and Python, `~/.cargo/bin`, the tools in `~/.local/bin` (mise, herdr-core, moshi-hook), the Codex
  and Claude binaries, cua-driver, fresh, and obsidian-headless's `cli.js`.
  The Docker daemon's socket (`/var/run/docker.sock`, `/run/docker.sock`) is covered by an empty file, so a
  test cannot reach the daemon, whose group is root on this box. A file that tests the Docker engine itself
  says so in a `# docker: <reason>` line and keeps the socket for its own tests (`tests/sandbox-docker.test.sh`
  and `tests/sandbox-image.test.sh`). Their image pulls base images, which nothing inside the fence can reach (the
  build's client fetches the registry's token itself), so the runner builds it outside the fence before the first
  test (see "What is not fenced") and the tests only reuse it. No test reaches a registry.
- The repo's git folder. Every checkout works from the real repo's git folder, which no test may change. So inside a test
  the checkout's whole git common folder (refs, objects, config, hooks, packed-refs, worktrees) is READ ONLY, and only this
  checkout's own record stays writable (the folder git keeps its index and HEAD in, under the common folder's `worktrees/`).
  A test cannot delete a branch, write a config or add an object to the real repo, nor run `git worktree prune` against it.
  Tests make their own fixture repos, which nothing covers. A main checkout (a plain clone) is its own record, so nothing is
  covered there: run from a main checkout whose repo has linked worktrees, the runner says so in one line ("this checkout's
  git folder is not protected; run from a worktree"). cel runs the suite from linked worktrees only - CI's shards, reviewer,
  lane and builder checkouts - so the fence tests check that layout live there.
- Processes. A new pid namespace with its own `/proc`, so `/proc/<pid>/root` of a
  process outside, which still sees the real home, is not there. A process a test
  leaves running ends with the test.

A test that opts in to a host that resolves beyond loopback (below) gets a network namespace of its own, whose only way out
is the runner's proxy; its mount and pid namespaces still apply. Every other test, including one that opts in to a loopback
address, has no route out. A passing test's `note: ` lines are shown under its name, so a run's log says what it checked.
One that cannot check its subject in this run says `note: stepped aside: <why>`, and the last line counts them. A passing
test's line that begins `SKIP` is shown and counted the same way. What a machine may lack, and how a test asks for it, is in
`tests/lib/needs.sh`: a missing browser steps aside in the sandbox image alone, and fails anywhere else.

What is not fenced: `cargo test --locked` and the dependency fence (the Rust half of the gate) are not test files. An
unsharded run starts them as its own child in the box's build slot, with the real home, network and suite grant. A
shard leaves them to the `Rust (plain cargo)` job. Nor is the sandbox test image's build: when a file a run takes uses
`tests/lib/sandbox-image.sh` (as `--using` chooses) and `docker info` answers, the runner runs that script as a program,
its own child, with its caller's environment (the real home, network and proxy; no provider key or login), before any
test, and says what came of it in one line - `sandbox test image: present`, `built`, `not built - Docker is not usable
here` or `could not build - <its last line>`. The script returns at once when the image exists (CI's prebuild step, an
earlier run) and leaves the suite's own dead loopback proxy out of the build; it has `CEL_TEST_IMAGE_TIMEOUT` seconds
(900). A build that fails does not stop the run: the docker tests then fail with their own message. `--list` and
`--check-shards` build nothing. Only the test files, and every process they start, are fenced.

The namespaces are made by bubblewrap (`bwrap`) where it is installed and works, which a
box whose AppArmor restricts unprivileged user namespaces usually still allows, and by
`unshare -Urmpf` otherwise. The runner picks the first that works before any test and
stops, saying so, when neither does (on Ubuntu 24.04: `apt-get install bubblewrap`, or
`sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0`; CI installs bubblewrap
and tries the sysctl). It never runs a test file unfenced (the Rust half of the gate is not a test file, see above). A runner a test starts (a suite in a suite) stands in the
fence of that test and reuses it, saying so: where AppArmor lets only bubblewrap itself make
a user namespace, nothing inside a fence can make another. It does so only when the marker
the fence puts on its processes (`_CEL_IN_FENCE`) is the suite grant the process holds and
that grant is the outer run's own, a runner holds the lock on its file now, the loopback
listener the outer runner started refuses it, and its network namespace is loopback alone
(`/proc/self/net/dev` lists no other interface, as a fence's does); anything else fences afresh. `tests/run.sh --fence-ns
plan <allowed> <swept> --` prints the covers a fence would make, for tests that check them.

"Under the suite" is proved by a token, not by ancestry. The runner makes a secret for
its run, keeps it in a file only its user can read in the run's directory (beside the path
of its own `tests/run.sh`), HOLDS AN EXCLUSIVE LOCK on that file for as long as it lives, and
hands the secret to every process it starts in `CEL_SUITE_GRANT` (in the environment, never
in an argument). `cel_under_suite` (`lib/common.sh`), `tools/under-suite.mjs` and the Rust
`under_suite`s (cel-inbox's; cel-watchdog has a copy, cel-a2a calls cel-inbox's) answer yes
only for a process whose token is that file's, whose file names this checkout's own
`tests/run.sh`, and while somebody holds the lock. A process that merely descends from a
runner, or looks as if it does, is outside, and so are two files and two variables written by
a process outside any suite: nobody holds their lock.

The limit, plainly: a process of the same user that writes the files, holds a lock on one and
exports the variables is accepted. Anything of that user can already read the forge token and
call the forge, so it gains nothing it did not have; the token stops the easy route (an
exported variable, or files left behind), not a determined same-user process.

A test that needs a process outside the suite starts it with `run_outside_suite`
(`tests/lib/outside-suite.sh`) or with `env -u CEL_SUITE_GRANT`; one that starts a
server with its own environment passes `CEL_SUITE_GRANT` and `CEL_SUITE_FENCE` on.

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

A test that names a host beyond loopback is fenced in a namespace of its own. The runner starts a proxy for that one test,
outside every namespace (`tests/lib/fence-proxy.py egress`), on a socket in a folder of its own under the run's `.px` folder. Every other test's namespace hides that `.px` folder, and only this test's namespace keeps its own folder, so no other test can reach the socket, its port file or its log (under bubblewrap and unshare alike); the fence bridges the test's
loopback to that socket (`_FENCE_CMD_WRAP`), and the proxy variables point at the bridge. The proxy serves CONNECT to the
named hosts and nothing else: it resolves a named host itself and refuses one that resolves beyond the global internet
(loopback, the tailnet, private addresses) with 403, refuses every other name with 403 and a request that is not a CONNECT
with 405. So a test reaches its named hosts through the proxy and nothing else: a raw socket is refused by the kernel, to
the named host's address too, and a client that ignores the proxy variables is refused. A named host that does not answer
from outside the namespace fails the test ("unreachable outside too"); a name that does not resolve fails it before it
starts. The test reads its named hosts from `CEL_SUITE_OPTIN_HOSTS` and the proxy's decisions from `CEL_SUITE_PROXY_LOG`. A
named host's address can change between the proxy's connect and the test's, which is a limit of a name, not of the fence.
A loopback name the test names (one that resolves only to loopback) is kept in NO_PROXY as well as the fixed list, so it is reached directly; a name beyond loopback is left to the proxy.

One test opts in: vendored-skills.test.sh's test_modern_web_guidance_answers_from_the_installed_cli, which names
registry.npmjs.org, the only host `tools/skills/vendor.py fetch` downloads from (npm tarballs).
tests/suite-kernel-fence.test.sh's test_a2e names the same host and proves the fence around it: the named host is reached
through the proxy, and the box's loopback services, a raw socket to the named host and another host through the proxy are
refused. tests/suite-isolation.test.sh proves the loopback opt-in (test_g): the named host is reached directly, and an
unnamed one goes to the proxy and is not reached.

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
