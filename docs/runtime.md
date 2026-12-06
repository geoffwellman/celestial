# The Rust runtime

Celestial is moving its background work from bash to Rust, one command at a
time. This page is the one reference for how that runtime is built, installed
and reached. What is ported so far is listed under
[Ported commands](#ported-commands); everything else still runs in bash.

## Three programs

One Cargo workspace under [`rust/`](../rust) builds three binaries, each from
its own crate:

| Binary | What it is for | Where it lives |
|---|---|---|
| `cel` | Every user-side job; the job is its first argument | `~/.local/share/cel/bin/<commit>/cel` |
| `cel-watchdog` | Root's watchdog tick (later phase). The user-side copy is only compared with root's; root never runs it | `~/.local/share/cel/bin/<commit>/cel-watchdog` |
| `cel-agent` | The inbox and sessions subset of `cel`, run inside a sandbox (later phase) | `~/.local/share/cel/bin/<commit>/cel-agent` |

`~/.local/share/cel/bin/current` is a link to the folder of the commit the
checkout is at. Each binary answers `version [--json]` with the commit it was
built from, the mailbox protocol version (1) and the build profile:

```
$ ~/.local/share/cel/bin/current/cel version --json
{"program":"cel","commit":"<40-hex>","mailbox_protocol":1,"profile":"release"}
```

`cel-watchdog` and `cel-agent` may depend only on `cel-format`, `cel-proc` and
`serde_json` (plus the standard library). [`rust/deny-deps.toml`](../rust/deny-deps.toml)
lists that fence, and `tools/rust/deny-deps.py` fails CI and the gate when
either crate gains any other direct dependency (what an allowed crate pulls
in is not checked).

## How a command reaches Rust

`bin/cel` stays bash. Before its subcommand `case` it sources
[`lib/rt.sh`](../lib/rt.sh), which holds the table of ported subcommands
(`RT_PORTED`: `"<cmd>"` or `"<cmd> <verb>"`, for example `"inbox watch"`). For
a listed command, `bin/cel` `exec`s `current/cel` with the same arguments, so
the process keeps its argv and PID and no bash process stays behind.

Before the `exec` it checks the runtime:

* no runtime installed: it stops with `cel: runtime not built: run cel update`;
* a runtime built from another commit: it stops with
  `cel: runtime is <a>, checkout is <b>: run cel update` - except for the
  mail verbs of `cel inbox` (below).

A ported command has no bash left to fall back to, so there is no fallback.
Only the test suite may run a skewed runtime for any command, and only with
`CEL_RT_ALLOW_SKEW=1`.

**The update window.** Between a merge reaching the checkout and `cel update`
switching `current` to its build, the checkout is ahead of the runtime, and
that build can wait a long time behind the build slot. Mail does not stop for
it. The `cel inbox` verbs that only read the mailbox or append to it - `send`,
`read`, `count`, `wait`, `watch`, `open`, `resolve`, and `whoami` with no
arguments - are served by the installed runtime, with one line on stderr
naming both commits. With them goes every bash command that mails or reads
mail: `cel decide`, `cel here status`, `cel fleet`, `cel agent list`. They are
served only while that runtime speaks the checkout's mailbox protocol (its
`cel version` against `MAILBOX_PROTOCOL` in `rust/crates/cel-format`). A
different or unreadable protocol is refused: a format an older reader would
misread is a new protocol ([mailbox-contract.md](mailbox-contract.md)), and
`tests/mailbox-golden.test.sh` fails a format change made without one. A
newer caller's flag reaches the older runtime as an unknown argument, which
it refuses rather than ignores.

Refused in the window:

* `cel inbox prune`, `cel inbox migrate` and any other `inbox` verb: they
  rewrite mailbox files in place, which must be the checkout's own code;
* `cel gc`, `cel steward` and `cel sandbox`, as before;
* `cel pr land` (and `cel here land`) and `cel agent start` (any launch but
  `--dry-run`), before they do anything. **No reviewer can be launched and
  nothing can be landed until `cel update` has finished.**

While `cel update` waits for the build slot it says so on stderr, naming the
slot's holder: its pid, since when, its directory and what it runs (a label
or the command's name - never its arguments).

`cel setup`, `cel update`, `cel version`, `cel doctor` and `cel shellenv` never
go through the table: they are what repairs the runtime.

## Build, update and rollback

* **Toolchain.** [`rust/rust-toolchain.toml`](../rust/rust-toolchain.toml)
  pins the compiler and the `x86_64-unknown-linux-musl` target. `cel setup`
  installs it with the rustup that `agents.yaml` pins (entry `cargo`).
* **Build.** `cel update` and `cel setup` run, from `rust/`:
  `cel box build-slot -- cargo build --release --locked --target x86_64-unknown-linux-musl --manifest-path Cargo.toml`,
  with `CARGO_TARGET_DIR=~/.cache/cel/target` (outside the checkout, so the
  update's clean-tree check still passes) and `CEL_BUILD_COMMIT` set to the
  commit being built.
* **One checkout's crates in the cache.** The suite builds whichever checkout
  runs it into the same cache, and cargo takes a workspace crate's last
  compile as fresh while the crate's files are older than it - mtimes alone,
  with the same artifact names from every checkout. So `cel update`,
  `cel setup`, the suite and every reviewer's `cargo` (see
  [what-lives-where](what-lives-where.md#reviewers-cargo-builds)) run cargo
  through `rt_cargo` (`lib/rt.sh`), which records the workspace and the commit
  that built into the cache last (`.cel-checkout` in it). When that is another
  workspace or commit, the workspace is not a git checkout, or anything was
  compiled there since, it first runs `cargo clean --workspace` for every
  profile and target the cache holds, so cargo compiles the workspace's crates
  from what is checked out; dependencies stay. The commit catches a checkout
  put back at the same path with old mtimes (`cp -p`, `rsync -a`, an archive).
  Without this, an update after another checkout's build linked that
  checkout's crates: another commit's code in the runtime, or `E0599` on a
  method the commit has.
* **The cache's lock.** `rt_cargo` holds `.cel-checkout.lock` in the cache for
  the whole build. A cargo run under a caller that already holds it - this
  version's (`CEL_RT_CARGO_HELD`), or any process above it with that file
  open, matched by device and inode - is plain cargo, never a second waiter.
  A lock another build holds is waited for at most `CEL_RT_CARGO_LOCK_WAIT`
  seconds (default 1800); then the build fails, naming the holder's pid and
  command, so a hung build cannot hold the build slot - and `cel update` and
  every ported command behind it - forever.
* **Install.** The three binaries are copied into
  `~/.local/share/cel/bin/<commit>/`, then `current` is switched by one
  rename. The newest 5 folders are kept.
* **A failed build** puts the checkout back at the commit it came from and
  leaves `current` alone; `cel update` stops with the last lines of cargo's
  output. The box never runs a checkout without its own runtime.
* **No cargo yet.** While nothing is ported, a box without cargo still
  updates: `cel update` warns `runtime not built: cargo not found, run cel
  setup` and goes on. Once a command is ported, a missing cargo is a failed
  build.
* **Already current.** A `cel update` with nothing to pull still builds the
  runtime when it is missing or stale.
* **Rollback.** `cel update --rollback` resets the checkout and switches
  `current` to that commit's kept folder: no network, no rebuild. It builds
  only when that folder has been pruned.
* **Units.** The persistent Rust user units listed in `RT_UNITS` run the
  runtime they were last started on; `~/.local/share/cel/bin/.units-runtime`
  records which. When it is not `current`, `cel update` restarts the running
  ones, once each (see the reconcile pass).
* **Cleanup.** `cel gc` removes build-cache entries under
  `~/.cache/cel/target` older than the oldest of the 5 kept installs
  (`--dry-run` shows the count).
* **`cel doctor`** shows `runtime: <commit> (checkout <commit>)`,
  `runtime folders: N kept` and `toolchain: <version>`.

**The reconcile pass.** Every `cel update` ends its runtime work with one
pass that brings the box to what the checkout wants, judged from the box's
state rather than from what this run did: the runtime (`rt_ensure`: built
only when `current` is not the checkout's), the sandbox units, one restart of
each running `RT_UNITS` unit whose recorded runtime is not `current` or whose
unit or key file changed (units the pass itself started are already on
`current`), the watchdog note, the disk timers' drop-ins, the box config's
renamed sections (a `console:` section from before the rename is copied to
`classifier:`, the section the triage classifier reads, and kept, so a
rollback to code that reads `console:` still finds its keys; a box already
holding `classifier:` is left alone, warned only when the two differ), and
the retired fan-out ledger: in every registered workspace,
`.cel/delegations.json`, its `.bak*` backups, `delegations.json.lock` and
`delegations.lock` move under their own names into `.cel/archive/` - never
deleted or written over; a name the archive already holds, even one taken
mid-move, leaves its source in place with a warning; two updates at once
take turns on `.cel/archive.lock`; and this step never fails the pass. A runtime
whose binary has no sandbox proxy or lifecycle job (a rollback past them)
gets the two sandbox units stopped and disabled, with a warning that
sandboxes are unavailable on that version; moving forward starts them
again. It runs after a pull, with nothing to pull, and after a rollback.
After a pull it is run by the code just pulled - the update re-executes the
new `bin/cel` as the internal `cel update --reconcile` - so a setup step a
commit adds runs in the update that brings it, not one update later; if that
`bin/cel` cannot run the pass, the update says so and runs its own. A
rollback runs it in-process, because the code it returns to may predate the
pass. Each step is a no-op when the box already matches: nothing is
rewritten, reloaded or restarted, so running it again changes nothing, and a
box that missed a step (an update that died after the switch, say) catches
up on its next `cel update`. A step that fails - a refused disk-timer switch
among them - fails the pass, and the update reports itself incomplete.

Blaze is never used by any of these paths, or by CI. A developer may use it by
hand; a plain `cargo build` without `CARGO_TARGET_DIR` writes `rust/target/`,
which is gitignored.

## Testing

`/bin/bash tests/run.sh` (unfiltered) builds the runtime for the checkout
through `cel box build-slot` unless the box's `current` already is that commit,
runs `cargo test --locked` and the dependency fence, and counts all of it as
one test. It installs nothing: the box's runtime folders are never written by
the suite. Without cargo it fails with `cargo not found: run cel setup`.

Every run, filtered too, resolves the runtime itself (building into the
caller's `CARGO_TARGET_DIR` when set, else `~/.cache/cel/target`, through
`rt_cargo` as `cel update` does), copies the
verified binaries into its own directory and exports `CEL_SUITE_RT_BIN` (the
`cel`; its siblings sit beside it). A test
that drives a ported command from outside sources `tests/lib/rt-fixture.sh`
and calls `rt_fixture_install`, which installs that set in the test's own
`XDG_DATA_HOME/cel/bin/<HEAD>/` with `current` pointing at it, then runs
`bin/cel <command>` as a user would.

CI installs the pinned toolchain before the suite (whose Rust step makes the
one release build), and a separate `Rust (plain cargo)` job runs
`cargo test --locked`,
`cargo clippy -- -D warnings`, `cargo fmt --check` and the fence; the required
check passes only when it does.

## Adding a ported subcommand

1. Implement it in the `cel` crate (a module the binary's dispatch calls),
   with its cargo tests.
2. Add `"<cmd>"` or `"<cmd> <verb>"` to `RT_PORTED` in `lib/rt.sh`. Entries are
   only ever added.
3. Delete the bash it replaces, and the internal tests that only covered that
   bash; list each one in the PR with the test that now covers it. Outside-in
   tests that drive `bin/cel` stay unchanged.
4. Re-run `tools/baseline/measure.sh` and put its numbers in the PR.

## Root's watchdog copy

Root never runs the user-side `cel-watchdog`. `sudo <CEL_ROOT>/bin/cel steward
guard install` builds its own copy, `-p cel-watchdog` only, from root's clone of a
commit on `origin/main` with root's toolchain in `/opt/cel-rust`, and installs
it as `/usr/local/libexec/cel/cel-watchdog`
([The steward guard](background-services.md#the-steward-guard)).

Unlike `cel` and `cel-agent`, **`cel-watchdog` embeds no commit**: its
`version` prints only the profile. The same watchdog code then builds the same
bytes at any commit and in any folder, so `cel update` compares the sha256 of
the user-side copy with the one root recorded in
`/usr/local/libexec/cel/COMMIT`, and asks for a reinstall only when the
watchdog itself changed. `tests/boxguard.test.sh` builds it twice - separate
target folders, separate checkouts, different commits - and fails when the
two differ. The fence also follows `cel-format` and `cel-proc` (and any other
workspace crate) so a dependency added there cannot reach root unchecked.

## Ported commands

* **`cel inbox`** (R2), crate `cel-inbox` with the formats in `cel-format`:
  every subcommand, output and exit status unchanged. The on-disk contract is
  [mailbox-contract.md](mailbox-contract.md); the user-facing page is
  [inbox.md](inbox.md#the-command-is-rust). `cel inbox open --ranked` still
  asks `lib/triage.sh` through a bash bridge, and the workspace, registry
  and roster lookups go through `lib/` helpers the same way. Bash libraries
  that send or resolve call `cmd_inbox`, which now runs the Rust command.
* **`cel steward`** and **`cel gc`** (R1), crates `cel-steward` and `cel-gc`,
  with `/proc` reading and the bash bridge in `cel-proc`. Their unit, flags,
  output lines, tick claim, keep cache and state files are unchanged
  ([background-services.md](background-services.md#the-steward--the-only-scheduled-process)).
  Steps and gc passes not yet ported are bash functions run through the
  bridge: **one bash per job**, with `lib/common.sh`, the job's library and
  `lib/bridge.sh` sourced once under `set -euo pipefail`, which runs the
  functions in the job's order and keeps the shell state they shared in the
  bash job (`rust/crates/cel-proc/src/bridge.rs` has the request format).
  Native steps (`rust/crates/cel-steward/src/steps/`) still ask that shell for
  rules other bash holds (registry, workspace YAML, roster, quota, the forge's
  gh account), mail through the Rust inbox in-process, and edit the steward's
  state file under the bash edits' own lock. Under `tests/run.sh` only, a test
  can stub those bash helpers: `lib/bridge.sh` sources the file named by
  `CEL_BRIDGE_TEST_STUBS` after every library. Each later R1 PR ports steps
  by measured cost and deletes their bash; `tests/lib/steward-parity.sh` runs
  a ported step beside the bash it replaced.
* **`cel pipeline`** (P5), crate `cel-pipeline`: born in Rust, as the run
  engine that will follow a pipeline is to read the file through the same
  crate. It reads the YAML through `lib/yaml.sh`'s cache and the workspace's
  products through `lib/workspace.sh`, by a bash call each, never a second
  YAML reader ([pipelines.md](pipelines.md)).

## Baseline measures

`tools/baseline/measure.sh` records, per component (steward, gc, inbox
watchers, idle-mail checker, disk controller, sandbox units), memory (PSS),
processes started, CPU-seconds and fix commits per 30 days, over a 30-minute
window (`--window` changes it). It writes one JSON file to
`~/.local/share/cel/baseline/<date>-<commit>.json`. Commit tags come from
subject keywords; `tools/baseline/fix-tags.txt` holds hand-checked overrides.

## Jobs called by path

`~/.local/share/cel/bin/current/cel disk <monitor|release-drain|drain|retire>` (crate `cel-disk`) is not a `bin/cel` subcommand and is not in `RT_PORTED`: the four `cel-disk-*` timers run `%h/.local/share/cel/bin/current/cel disk <mode>` directly, through drop-ins `cel setup` writes. See [disk-headroom.md](disk-headroom.md).
