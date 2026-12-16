# Agent images

A one-time agent step (implement, review, QA) in this host's Docker starts
from an image that already has the product's tools and package stores, not
from a bare checkout that installs everything again ("Steps start from it"
below). `cel image build` builds that image for one product, in host
Docker, from a recipe the product's agent owns, and the steward rebuilds it
when its lockfiles change.

    cel image build <product> [--variant code|platform] [--workspace <ws>]
    cel image rollback <product> [--variant code|platform] [--workspace <ws>]

## Layers and tags

| Layer | What is in it | Tag | Rebuilt when |
| --- | --- | --- | --- |
| Tools | The sandbox base image (`docker/sandbox-base`, built by `cel update` as `cel-sandbox-base:local`) plus `docker/image-tools`: gh and omp at the releases `agents.yaml` pins, bun, rustup with no toolchain of its own, and the warm script. The **platform** variant adds Playwright with Chromium | `cel/tools-<variant>:<hash12>` | The base image's id, a pin passed in, or a file in `docker/image-tools` changes |
| Dependencies | The tools layer with the product's package stores warmed from its lockfiles on the default branch: cargo's registry (and the toolchain its `rust-toolchain` file names), bun's and npm's caches, pip wheels. No source, no secrets | `cel/<product>-<variant>:<recipe8>-<lock8>` | The recipe file, an input file on the default branch, or the tools layer changes |

`<hash12>` is the first 12 hex digits of a sha256 over the base image's id,
the build arguments and `docker/image-tools`' files. `<recipe8>` is the
sha256 over the recipe file and the dependencies Dockerfile template (so a
change to either rebuilds), and `<lock8>` the sha256 over the inputs' paths and
contents, 8 digits each. The dependencies image is labelled with the tools tag
it was built on, so a new tools layer rebuilds it under the same tag.

`docker/sandbox-base/Dockerfile` is also the recipe of the agent snapshot
sandboxes boot on Daytona, which is named with its sha256. A change to it
that `cel update` installs is built there, tested in a sandbox and made the
default by the refresh the update starts (docs/sandboxes.md "The agent
image"); `docker/image-tools` is these host layers' alone and changes no
snapshot.

A layer whose image already exists is skipped, and the build says so and why:

    tools layer cel/tools-code:3f2a9c0d1e4b: current - base image, pins and docker/image-tools unchanged: skipped
    dependencies layer cel/celestial-code:9b1c0e2a-77d0f3a1: current - recipe, lockfiles (celestial main) and tools layer unchanged: skipped

A lockfile change on the default branch is a new `<lock8>`: the tools layer is
skipped and only the dependencies layer builds. Inputs are read from the
clone's `origin` default branch as it was last fetched; the build never
fetches. Nothing is pushed anywhere: pushing an image to a sandbox provider
comes later.

Both variants share one tools layer per variant. **code** is the light one
(implement, review, triage); **platform** adds a browser for QA.

## The build slot

The build runs in the box's build slot (`cel box build-slot`), one heavy
build at a time box-wide, labelled `image <product> <variant>`. While it waits
it says so and names whoever holds the slot; while it holds it, anything else
waiting sees it named the same way. When both layers are current nothing
waits: the skip is decided before the slot is taken.

## Room for a build

A build must leave the filesystem holding `$HOME` at or above the box's free-space floor (`FREE_FLOOR_GB`, read as `CEL_BOX_FREE_FLOOR_GB`: 20 GiB when unset, whole GiB of 2^30 bytes, 0 turns the check off), or it is not started. The check is made before the build slot is taken, for the size the build takes: the size of the current image it replaces, or 6 GiB for a product's first image (`IMAGE_BUILD_GB_DEFAULT` in lib/image.sh, a guess; the image a build makes is measured from then on). The size charged is an upper bound: the replaced image's whole size, including the base and the layers a rebuild shares. Below the floor `cel image build` prints one line, `cel image: <product> <variant> not built - ...; current stays <tag> (<digest>), a later run builds it` (or says no image is current yet), keeps the current image, and exits 75. The steward starts no rebuild the disk has no room for: the next tick checks again and says so once per tag. A build that finds no room when it starts, because the disk filled after the steward checked, is not an attempt and is not recorded as a failed rebuild; the next tick plans it again.

A product image builds on the sandbox base image (`cel-sandbox-base:local`), which only `cel update` builds, under the same floor. When the base is missing because the floor held it back, the product build is skipped the same way: `cel image: <product> <variant> not built - the sandbox base image cel-sandbox-base:local is not built either: ...; ...; once there is room, cel update builds the base and a later run builds this`, exit 75. A base missing with room to build it is still `is missing - cel update builds it`.

## The recipe

`<ws>/.cel/images/<product>.yaml`, landed by PR like any other change. The
recipe for Celestial itself (a product may not be named `tools`:
`cel/tools-<variant>` is the shared tools layer, so its images are refused):

```yaml
variants: [code, platform]
inputs:
  - rust/Cargo.lock
  - rust/Cargo.toml
  - rust/rust-toolchain.toml
  - rust/crates/*/Cargo.toml
  - tools/dash/app/package.json
  - tools/dash/app/package-lock.json
warm:
  - cargo: rust
  - npm: tools/dash/app
```

An optional `test:` names the product's quick test, one command line the
smoke test runs (below):

```yaml
test: cargo test --offline -p cel-format
```

| Field | Meaning |
| --- | --- |
| `repo` | The repo whose lockfiles warm the image. Optional when the product has one repo |
| `variants` | Which of `code` and `platform` the recipe builds. Optional: both |
| `packages` | Extra Debian packages, in both variants. Optional |
| `inputs` | The files read from the default branch into the build: lockfiles and the manifests they need. A `*` may stand for any part of a path; a pattern that matches nothing is an error |
| `warm` | The stores to warm, in order, each one kind and its directory: `cargo` (`cargo fetch --locked`; every member's manifest must be an input, and a `rust-toolchain` file there names the toolchain), `bun` (`bun install --frozen-lockfile`), `npm` (`npm ci`), or `pip` with its requirements file (`pip download`). No package's install scripts run |
| `test` | The product's quick test: one command line, run only by the smoke test, in a checkout of the default branch, with no network. Optional |

A recipe can't run commands of its own beyond its quick test, and anything
else is refused before anything builds, each problem named with its field:

- an environment, build arguments or secrets (`env:`, `args:`, `secrets:` and
  the like), or a value shaped like a credential: keys stay on the host, and a
  sandbox gets its own capped model token when it starts;
- an agent login (`login:`, `auth:`), or an input in a place keys or agent
  logins live (`.ssh`, `.netrc`, `.npmrc`, `.claude`, `.pi`, `.omp`,
  `.codex`, `.config/gh`, an env file, a key file);
- agy, anywhere: agy never goes in an image.

## What is checked in the built image

Every image the build makes is inspected before it is kept: its environment
for credential-shaped variables, and a run of it as root with no network for
agy on the `PATH` and for the places keys and agent logins live in any home
(`.claude/.credentials.json`, `.pi/agent/auth.json`, `.omp/agent/auth.json`,
`.config/gh`, `.git-credentials`, `.netrc`, `.ssh` and the rest). An image
with any of them is removed and the build fails.

What the run looks at is a fixed list: those paths under `/root` and each
`/home/*`, a few system paths (`/usr/local/cargo/credentials`,
`/run/secrets`), and the environment by variable name and value shape. A key
anywhere else (under `/opt` or `/tmp`, say), one in an image label, or an
agy binary that is not on the `PATH` is not found by it; the recipe checks
above are what keep such things from being asked for.

## The smoke test and promotion

A new dependencies image becomes the product's **current** image only after
it passes the smoke test; the image that was current becomes **previous**,
and the one that was previous is no longer kept: its kept tag and its
dependencies tag are removed, and with them the image, unless a container
(running or stopped) still uses it. Then it is kept and says so, and the next
promotion tries again. The checks, in order, each
in a container of its own of the new image (by its digest) with no network,
as its own user; the first that fails ends the test. A check whose container
is still running after `CEL_IMAGE_SMOKE_TIMEOUT` seconds (600 unless set)
fails as timed out, saying so (`failed the smoke test at install: timed out
after 600s`), and its container is removed so nothing of it stays running;
the same bound holds for the build's own inspection run:

| Check | What it runs |
| --- | --- |
| `start` | a container of it starts and runs a shell |
| `no key, login or agy` | the inspection above, again |
| `checkout` | the commit of the default branch the build read, fetched from a git bundle |
| `install` | each `warm:` store installed in the checkout from the warm store, offline (`cargo fetch --locked --offline`, `bun install --frozen-lockfile`, `npm ci --offline`, `pip install --no-index` from the warmed wheels) |
| `quick test` | the recipe's `test:`, after the install; passed as "none" when the recipe names none |
| `claude --version`, `pi --version`, `omp --version` | every agent CLI the image ships, each with a throwaway home. Never agy: it is left out of the list by rule, even if the list names it |
| `playwright launch` | the **platform** variant only: Chromium launched by Playwright |

    smoke: start - ok
    ...
    cel image: cel/celestial-code:9b1c0e2a-77d0f3a1 (3c4d5e6f7a8b) passed the smoke test (8 checks) - it is current now; previous: cel/celestial-code:9b1c0e2a-1a2b3c4d (0f1e2d3c4b5a)

A failure promotes nothing: current and previous stay exactly as they were,
and one line says which check failed and its last line of output:

    cel image: cel/celestial-code:9b1c0e2a-5e6f7a8b failed the smoke test at install: error: no matching package named `serde` found - current stays cel/celestial-code:9b1c0e2a-77d0f3a1 (3c4d5e6f7a8b), previous cel/celestial-code:9b1c0e2a-1a2b3c4d (0f1e2d3c4b5a)

The image that failed stays built but is not kept: the steward's sweep
removes it, or the next build, finding it built, runs the smoke test on it
again. A build whose image is already current says so and does nothing; one
whose image is the previous one (after a rollback) does not make it current
again - `cel image rollback` does.

The checkout fetches the default branch as the clone has it when the smoke
test starts and checks out the commit the build read. If that branch was
force-pushed (and fetched) between the two, so the commit is no longer on it,
the checkout check fails and nothing is promoted.

The smoke test runs inside the build slot with the build. The suite runs it
with a stand-in Docker only: whether `install` really finds the warm store,
whether the CLIs answer and Chromium launches is shown by a real build alone.

## The record

One record per product and variant, `~/.local/share/cel/images/<product>/<variant>.json`:

| Field | What it holds |
| --- | --- |
| `current` | The image one-time steps start from: `tag` (the dependencies tag it was built as), `kept` (`cel/<product>-<variant>:kept-<12 hex of its id>`, the tag that keeps it even when a later build reuses its dependencies tag), `digest` (its image id), `tools`, `repo`, `commit` (the repo SHA its inputs were read at, from the image's own label), `recipe_sha256`, `setup_sha256` (the setup scripts every image is built with: `docker/image-tools`' files, by name and content), `built_at`, `promoted_at` and `smoke` (each check, whether it passed and its first line) |
| `previous` | The current before it, the same fields, or null |
| `candidates` | Every image being built and smoke-tested now, one entry per build (`id`, `tag`, `tools`, `since`), each listed until its own build ends; `[]` when none. A record written before the list, with one `candidate`, still reads |

It is changed only under the Docker image lock (below), written whole and
renamed into place. A promotion is that one rename, so a crash leaves the
old record or the new one, never no current.

## Rollback

`cel image rollback <product> [--variant code|platform]` swaps current and
previous; a second rollback swaps them back. With no previous it is refused
in one line, and so is a previous image no longer in Docker; either way
nothing changes.

    cel image: cel/celestial-code rolled back - current is cel/celestial-code:9b1c0e2a-1a2b3c4d (0f1e2d3c4b5a) (built from celestial 1f2e3d4c5b6a), previous is cel/celestial-code:9b1c0e2a-77d0f3a1 (3c4d5e6f7a8b)

## Steps start from it

A one-time agent step that runs in this host's Docker -
`runs_on: { sandbox: local-docker, image: code }`, or `image: platform` for
QA ([pipelines.md](pipelines.md#where-a-step-runs)) - starts from its
product's **current** image of that variant. That image is the step's warm
store: its dependencies layer already holds the package stores the
product's lockfiles name (cargo's registry and toolchain, bun's and npm's
caches, pip's wheels), and its smoke test proved they install offline in a
checkout of the default branch. So the agent's checkout installs from what
is in the image, and fetches only what its branch added since.

When the step starts, the run engine reads the image's record and writes
what it starts from on the round's `step_started`, as `image`:

| Field | What it holds |
| --- | --- |
| `tag` | The dependencies tag it was built as (`cel/<product>-<variant>:<recipe8>-<lock8>`) |
| `digest` | Its image id, `sha256:…` |
| `repo`, `commit` | The repo and the SHA its lockfiles were read at |
| `setup_sha256` | The setup scripts every image is built with (`docker/image-tools`), by name and content |

    started implement (round 1): its agent widget-a1b2-implement-r1 is starting in a local-docker sandbox from its code image cel/widget-code:9b1c0e2a-77d0f3a1 (3c4d5e6f7a8b), built from widget 1f2e3d4c5b6a

Its sandbox is made from that digest (`cel agent start --sandbox
local-docker --sandbox-image <digest>`: [sandboxes.md](sandboxes.md)
"Agents"), and the image its provider says the
sandbox runs must be that digest before anything goes in; a sandbox found
again for the same agent is checked the same way. A sandbox that runs
another is refused in one line, and the step fails to its `unmatched` with
that reason:

    implement failed: its agent widget-a1b2-implement-r1 could not be started: cel agent start exited 1: cel agent start --sandbox: refused - its provider says sandbox sbx-1765270000-0a1b2c3d runs image 0f1e2d3c4b5a, not 3c4d5e6f7a8b (sandbox sbx-1765270000-0a1b2c3d destroyed)

The image is read when the round starts: a promotion or a rollback changes
nothing of a round already running, and the next round starts from what is
current then. A product with no current image of the variant starts the
step from the general sandbox image (`cel-sandbox-base:local`), records
none, and says so (`from the general image: widget has no current code
image (cel image build widget --variant code)`). A record that cannot be
read fails the step, naming it.

A step on Daytona starts from cel's agent snapshot, the default one `cel
sandbox image push --provider daytona` or `cel sandbox image refresh
--provider daytona` made (product images are not pushed to providers yet).
Its step_started records the snapshot's name as `tag`, the sha256 of its
recipe as `digest` (Daytona reports a snapshot by its name, which carries
it), the cel commit the recipe was read at as `commit` (`repo: celestial`),
the hash of the files it is built from as `setup_sha256`, and the Daytona API
it is on as `api`. Those are what that default was built from, as its state
file kept them. A default recorded before cel kept them says `commit` and
`setup_sha256` are unknown (`null`), unless it is the installed recipe, whose
checkout gives them. On Daytona v2 the agent image is an image, not a
snapshot, and the step says so. The step's sandbox is given the default's
name as `--image`, which beats `CEL_SANDBOX_DAYTONA_IMAGE`. The sandbox is
checked against that name, and one Daytona says was made from another is
refused, naming both. A sandbox kept on another snapshot is refused with the
default named as the reason: the default is the one a step starts from now,
and a refresh or a push moves it.
A host with no snapshot registered says so and records none; a state file that
cannot be read fails the step, naming it. A step on the host itself
(`runs_on: host`) uses the host's own stores.

### How long a step takes to start

Once a one-time step's launch has ended and its agent is up, the line that
says so says how long the launch took, by its own files: from its wrapper
starting to `cel agent start` having made the sandbox from the image, put
the checkout in and started the runtime.

    implement: its agent widget-a1b2-implement-r1 is up in a local-docker sandbox, given its step key and mailed its task (it started in 14.2s)

The steward's journal (`journalctl --user -u cel-steward`) keeps these
lines.

## The steward rebuilds it

Every steward tick, its `images` step looks at each product image that is
current (its record has one) and whose recipe is in its workspace. It
fetches the default branch of the recipe's repo into the clone, works out
the dependencies tag that branch makes, and when that is not the current
image's - a lockfile, a manifest the recipe names, or the recipe itself
changed - starts `cel image build` for it, detached from the tick. The build
takes the build slot, smoke-tests the image and promotes it, or leaves
current as it was.

    image: widget code: its lockfiles changed on widget at 4d5e6f7a8b9c (cel/widget-code:9b1c0e2a-77d0f3a1 -> cel/widget-code:9b1c0e2a-1a2b3c4d): rebuilding it - cel image build widget --variant code, its log ~/.local/share/cel/images/widget/code.build.log

A later tick says how it ended, once:

    image: widget code: cel/widget-code:9b1c0e2a-1a2b3c4d (5e6f7a8b9c0d) is current - promoted 412s after the change landed (95s to be seen, 317s to build, smoke-test and promote)
    image: widget code: the rebuild as cel/widget-code:9b1c0e2a-1a2b3c4d ended (exit 1) and it is not current: cel image: cel/widget-code:9b1c0e2a-1a2b3c4d failed the smoke test at install: … - current stays … (its log: …)

"Landed" is the commit time of the default branch's commit, "seen" when the
tick started the rebuild, "promoted" the record's `promoted_at`: the first
span is at most one steward cycle (five minutes) and the fetch, the second
the build.

Each new tag is started once. What the steward started is kept beside the
record, in `<product>/<variant>.rebuild` (its tag, the commit and when it
landed, when it was seen, the build's log and exit file), so a rebuild that
failed is not started again each tick: the next change is, and `cel image
build` by hand always builds. A build of that tag already running (started
by hand) is not started twice; when it ends and its image is not current,
that is said once. While an earlier rebuild of the image still runs, a newer
change waits for a later tick. A rollback stands: the steward does not make
the image rolled back from current again (a rebuild of it is refused by the
build, and said once). A recipe that can no longer be planned (refused, its
clone gone) is said once per reason, and a fetch that fails is said once,
the branch read as last fetched, until a fetch works again. A
product's first image is a person's to build (`cel image build`): the
steward rebuilds only an image that is current. Only the recipe and its
inputs are watched; a new tools layer (a new base image from `cel update`,
a new pin) is taken by the next build.

## Disk and the steward's sweep

Each image is several GB; the platform variant more, for its browser. Only
current and previous are kept, per product and variant: both, by their kept
tags, and the tools layers they were built on, are listed in this producer's
file of the host's Docker retention contract
([docker-retention.md](docker-retention.md)),
`~/.config/cel/docker-keep-patterns.d/cel-images.patterns`, which `cel image`
rewrites whole from every record under the shared Docker image lock. Every
image being built and tested is listed by its dependencies tag (with its
tools layer) until its own build ends, so two builds of one product at once
each keep theirs. A build that was killed never ends: an entry whose build
began more than `CEL_IMAGE_CANDIDATE_MAX_SECS` seconds ago (86400, a day,
unless set) is taken to have died - it is no longer listed, that is said on
stderr, and the product's next build drops it from the record. The
steward's Docker sweep removes everything else of `cel/`. A promotion removes
the image it no longer keeps, as above, and `cel update` runs the same sweep
once for every product's and variant's record, removing the kept images that
earlier promotions left behind. Each says how much space it freed. Neither
removes an image a container uses: that one is kept and said, and the next
sweep tries again. Celestial deletes no Daytona snapshot.

Each line of the keep file is a plain tag - `cel/<name>:<tag>`, letters,
digits, `.`, `_` and `-`, never a pattern - of the record's own product and
variant, or of its variant's tools layer, and a record's file name must
match the product and variant it names. One record that breaks this and the
keep file is not rewritten: the old one stays, and a warning names the
record. The record change that asked for the rewrite still stands, and says
so: "the record changed, but the sweep's protection may be stale until the
next record write".
