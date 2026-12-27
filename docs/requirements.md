# Requirements

GNU/Linux with Bash, GNU coreutils, `/proc`, Git, jq **1.7 or newer**,
Python 3 and curl **7.55.0 or newer**. CI runs the tests and Node services on
Node **24.x**; YAML processing uses Python `yq` (the jq wrapper), not the Go
program of the same name. [herdr](https://herdr.dev) supplies panes (Rex is
optional, installed from its own apt source). A systemd user session is
required only for the optional steward timer and per-agent Rex memory
scopes. macOS and other kernels are rejected before CLI dispatch.

The Rust runtime ([runtime](runtime.md)) needs the toolchain
[`rust/rust-toolchain.toml`](../rust/rust-toolchain.toml) pins (Rust 1.98.1
with the `x86_64-unknown-linux-musl` target), installed by `cel setup` through
the pinned rustup, plus room for its build cache in `~/.cache/cel/target` and
its binaries in `~/.local/share/cel/bin/`.

jq 1.6, which Debian 12 has, gives some of cel's filters a wrong answer
without an error. `cel setup` leaves it in place and puts the pinned jq before
it, in `/usr/local/bin` (with `sudo`). `cel doctor` is red while an older one
comes first on PATH, or first in the system directories: `cel pr`, `ci`,
`repo` and `team` run the system's jq whatever PATH says.

`cel setup` installs missing prerequisites (git, jq, curl, tar, gzip, column,
a C compiler, and musl-tools - the musl C compiler the release build uses for C
code in its crates) through apt when available, and Python yq through pipx;
otherwise it tells you what to install manually. Fresh application versions
and native checksums live in [`agents.yaml`](../agents.yaml), external plugin
commits in [`externals.yaml`](../externals.yaml), and Pi extension versions in
[`tools/pi/extensions.txt`](../tools/pi/extensions.txt). External overlays must
declare `source` and a full 40-character Git `ref`; legacy version-only
declarations are rejected. Node is the one base tool recorded as an alias: mise's
`lts`, which is what `cel setup` writes when node is missing. An installed
node and its mise selection are kept, and `cel update` does not touch them.

`npm_tools` in [`externals.yaml`](../externals.yaml) lists global npm tools that
register themselves with the runtimes. Only the base file is read; an
`npm_tools` block in a workspace overlay is ignored. The first is
[REA](https://github.com/morluto/rea) (`rea-agents`, MIT), a
reverse-engineering MCP server. `cel setup` downloads the exact registry
tarball and checks its sha512 integrity before npm installs it (npm runs the
package's own install scripts; REA's native binding needs one), and keeps any
release at or above the pin. A node outside the package's own `engines`
range is refused before npm runs. It then runs `rea doctor` and runs
`rea setup` only for agent roots that doctor does not report as healthy:
Claude Code, Codex, OpenCode, Antigravity and omp against omp's root, and pi
against its own - the roots cel launches them with (`CEL_OMP_AGENT_DIR`,
`CEL_PI_AGENT_DIR`). REA's `reverse-engineer-anything` skill comes from
`rea setup` and is not vendored. REA's tools can run commands, debuggers and
browsers, and write files, and **no runtime's celestial guard inspects MCP
tool calls** ([Runtimes](runtimes.md#runtimes)). `cel update` runs the
same step, so a tool missing from the active node's global root (after mise's
`lts` alias moved to a new node release) is installed there again.

**Pi versions sit side by side.** pi loads parts of itself lazily (chunks
named by content hash), so an upgrade that replaces its files in place kills
every running pi at its next load (`Cannot find module
…/dist/bundle/chunks/…`). `cel setup` and `cel update` therefore install each
pi version into its own directory, `~/.local/share/cel/tools/pi/<version>/`
(an `npm install -g --prefix` of the scoped package, renamed into place only
once complete; [`tools/pi/install.sh`](../tools/pi/install.sh)), point
`~/.local/share/cel/tools/pi/current` at it with one rename, and run pi
through the launcher `~/.local/bin/pi`. The launcher resolves `current` once,
exports `CEL_PI_TREE=<that version's directory>` and runs that version, so a
new launch gets the new version and a running pi keeps its own files. An old
version is removed by a later `cel update` only once no process uses it:
none runs from it, holds it open or maps it, and none carries its
`CEL_PI_TREE` (pi renames itself `pi`, so its command line cannot say which
version it runs). Paths are compared as real paths, so a data directory
reached through a symlink is the same directory. A version also stays for 60
seconds after launches stopped reaching it (`CEL_PI_RETIRE_GRACE`): a launch
that resolved it just before the switch carries no marker until it has
started. Nothing is restarted. The launcher refuses `pi update` of pi
itself (`--self`, `--all`, `self`, `pi`, `--force`, or no target), pointing at
`cel update`; updating extensions or model catalogs goes through. A box
whose pi npm installed under a mise node, as before, is moved to the launcher
by `cel setup` (at the version it runs) or `cel update` (at the latest): that
copy's bin link and mise shim go at once, so launches reach the launcher, and
its files stay while any process on a mise node without `CEL_PI_TREE` is a pi,
by its name or, before pi has renamed itself, by its command line (`node
…/pi`). `cel doctor` warns when `pi` on its own PATH, or on the PATH a cel
user unit sets, is not the launcher. A pi running from its own directory needs
only `node` on PATH, so a node switch no longer strands it.

**npm-global agents follow the active node.** An agent declared with
`npm_package` in [`agents.yaml`](../agents.yaml) is an npm global, installed
under the node that was active when it was installed (none of the runtimes
cel ships is, since pi moved to its own directories). A new node release
moving mise's `lts` alias leaves its mise shim on PATH with nothing behind
it, and running it prints `No version is set for shim: <bin>`. A dead shim is
not a working agent, so `cel setup` and `cel update` reinstall it under the
active node, at the newer of the pin and the release the previous node still
holds, before `cel update` runs its updater. A working agent is retained
whatever its release. `cel doctor` names every dead shim: an agent's or a
plane npm tool's is a failure with `cel setup` as the fix; any other tool's
(graphite's `gt`, for example) is a warning with the exact `npm install -g
<package>@<version>`. `cel agent start` (and `--restart`) refuses a runtime whose bin
is a dead shim before it stops the agent, claims its session or opens a
terminal. `cel setup`, `cel update` and `cel doctor` check in the global mise
context (`$HOME`); `cel agent start` checks from the launch's own directory, where a
workspace's mise config applies; when only that directory's node lacks the
agent, its refusal names the directory and node and gives the install that
works there (`cel setup` repairs only the global node). Each check is bounded
(5s, `CEL_SHIM_CHECK_SECS`): a mise that does not answer is a warning, never a
refused launch or a reinstall, and an agent `cel update` therefore skipped
makes it exit non-zero.

The current pins are Claude Code 2.1.345, omp 19.5.0, pi 1.9.1, codex
0.154.0, OpenCode 2.2.5 and agy 1.5.14 ([Runtimes](runtimes.md#runtimes)). `cel
setup` keeps installed runtime versions; `cel update` moves pi to the latest
release, beside the one running, and keeps OpenCode and agy at their pins on
purpose (`update.pinned` in `agents.yaml` says why). To put a box on a given pi release, run
`tools/pi/install.sh install <version>` from the plane checkout: running
panes keep theirs until they restart. Do not install the unrelated bare `pi`
npm package.
Gateway-backed Pi upgrades are a matched rollout: `gateway_pi_models_write`
must emit the provider key, protocol, URL, and model list consumed by the same
revision's `cel agent start`, whose shell launch line exports that key. Update them
together and keep the generated-config/launch regression green.

`cel gateway pi-models --list` shows every gateway-advertised Claude/Codex chat
model and the source of its capabilities; `--json` also lists the ids with no
capability data and the unsupported transports. Exact reasoning, vision,
context/output limits and thinking levels come from omp's model cache, with
Pi's own wire settings from the installed Pi catalog, never from sibling model
names. An advertised id with no data is not registered (no Pi defaults), and
the refresh fails naming it unless `gateway.models_without_capabilities` lists
it ([Gateway](gateway.md)). `cel gateway pi-models --refresh` updates only Pi
model metadata. It preserves provider URLs, authentication/header resolvers,
unrelated providers and existing legacy entries; it never restarts sessions,
changes their selected models, mints credentials or makes inference calls.
Discovery reads the existing private gateway key and fails if it is missing
rather than repairing credentials.

Pins govern **fresh setup**, not a hermetic machine image. Existing executables
are retained (GitHub CLI must be at least 2.90), distribution packages follow
your package sources, and npm transitive dependencies, plugin build
dependencies and later upstream self-updates are not locked by Celestial.
Previously installed plugins from unrelated marketplaces are not silently
removed. Installation/download failures are reported rather than called
success. Review manifests and upstream code before installing.
