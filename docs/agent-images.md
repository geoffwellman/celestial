# Agent images

A one-time agent step (implement, review, QA) should start from an image that
already has the product's tools and package stores, not from a bare checkout
that installs everything again. `cel image build` builds that image for one
product, in host Docker, from a recipe the product's agent owns.

    cel image build <product> [--variant code|platform] [--workspace <ws>]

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
fetches. Nothing is pushed anywhere: promotion, the smoke test and pushing to
a sandbox provider come later.

Both variants share one tools layer per variant. **code** is the light one
(implement, review, triage); **platform** adds a browser for QA.

## The build slot

The build runs in the box's build slot (`cel box build-slot`), one heavy
build at a time box-wide, labelled `image <product> <variant>`. While it waits
it says so and names whoever holds the slot; while it holds it, anything else
waiting sees it named the same way. When both layers are current nothing
waits: the skip is decided before the slot is taken.

## The recipe

`<ws>/.cel/images/<product>.yaml`, landed by PR like any other change. The
recipe for Celestial itself:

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

| Field | Meaning |
| --- | --- |
| `repo` | The repo whose lockfiles warm the image. Optional when the product has one repo |
| `variants` | Which of `code` and `platform` the recipe builds. Optional: both |
| `packages` | Extra Debian packages, in both variants. Optional |
| `inputs` | The files read from the default branch into the build: lockfiles and the manifests they need. A `*` may stand for any part of a path; a pattern that matches nothing is an error |
| `warm` | The stores to warm, in order, each one kind and its directory: `cargo` (`cargo fetch --locked`; every member's manifest must be an input, and a `rust-toolchain` file there names the toolchain), `bun` (`bun install --frozen-lockfile`), `npm` (`npm ci`), or `pip` with its requirements file (`pip download`). No package's install scripts run |

A recipe can't run commands of its own, and anything else is refused before
anything builds, each problem named with its field:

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

## Disk

Each image is several GB; the platform variant more, for its browser. These
images are not yet in the host's Docker retention contract
([docker-retention.md](docker-retention.md)), so the steward's Docker sweep
can remove them, and the next build makes them again.
