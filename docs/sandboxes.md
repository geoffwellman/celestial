# Sandboxes

A sandbox is a short-lived machine, away from the host's files and credentials, where a job runs. Celestial makes it, records it, puts code in, takes results out and destroys it. Everything here is the Rust runtime (`docs/runtime.md`); `cel sandbox …` is handed to it by `bin/cel`.

This release covers the free `local-docker` provider and jobs. Agents inside a sandbox (`cel run … --sandbox <provider>`), mail relays and `cel sandbox attach` come in the next phase; the paid Daytona provider after that.

## `cel sandbox`

Every operation prints one JSON object. A refusal is one line on stderr and exit 1; a usage error is exit 2.

| Operation | What it does |
|---|---|
| `create --provider P --owner O [--workspace W] [--ttl MIN] [--idle MIN] [--max-usd N] [--image I]` | Records a receipt, then asks the provider for a sandbox. `--ttl` (default 120 minutes) is when the reaper destroys it; `--idle` stops it after that long unused. |
| `create … --models a,b --max-requests N --max-tokens N [--token-ttl MIN]` | Also mints a model token for the proxy. The token is printed once; only its sha256 is kept. |
| `resolve <id>`, `status <id>`, `list [--owner O] [--all]` | The receipt, with what the provider says about it. |
| `exec <id> [--timeout S] [--workdir /cel] -- <argv…>` | Runs a command; prints its exit code, stdout and stderr. Exit 1 when the command failed. |
| `put <id> <local> <sandbox-path>`, `get <id> <sandbox-path> <local>` | Copies one file in or out. |
| `stop <id>`, `resume <id>` | Pauses and restarts it. A sandbox at its spend cap does not resume. |
| `destroy <id>` | Asks the reaper to destroy it now (see below). |
| `cost <id>` | Books what the provider says it has cost into the spend ledger; prints the sandbox's spend, its cap and the month to date. |
| `dispatch --provider P --repo PATH --to REQUESTER --cmd 'COMMAND' [--ref REF] [--result PATH]…` | Runs one job: a fresh sandbox, a `git bundle` of the commit checked out at `/cel/work`, the command run there, each `--result` file brought back to `~/.local/share/cel/sandbox/results/<id>/`, the result mailed to the requester (`cel inbox send`), and the sandbox destroyed, whatever happened. |
| `collect <id> --repo PATH --branch B --base REF [--allow GLOB]… [--max-bytes N]` | Takes the bundle at `/cel/out/branch.bundle` out of the sandbox and checks it (below). |
| `reap --once [--owner O]` | One reaper pass, for when the lifecycle unit is down. |

### Code in and out

Code enters as a `git bundle` and leaves as one; a sandbox never holds forge credentials. `collect` accepts a bundle only when:

1. it is no larger than `--max-bytes` (50 MiB by default);
2. it carries exactly the branch asked for (a `HEAD` naming the same commit is allowed);
3. the host repository has every commit it builds on;
4. the branch is a fast-forward of `--base`;
5. every changed file matches an `--allow` glob (`*` within a folder, `**` across folders; everything by default).

Only then is the commit written to `refs/heads/<branch>` in the host repository, which never moves an existing branch anywhere but forward. Pushing and opening the PR stay with the host's own credentials and tools.

## Providers

| Provider | Cost | Notes |
|---|---|---|
| `local-docker` | free | The Docker Engine API over `/var/run/docker.sock` (or `DOCKER_HOST=unix://…`). A sandbox is a container of `cel-sandbox-base:local` (`CEL_SANDBOX_IMAGE` overrides it), built from `docker/sandbox-base/`, with no network, so it cannot open a connection into the host. |
| `fake` | test-set | Folders under `CEL_SANDBOX_FAKE_DIR`; for the test suite only. |

Every provider call has a deadline (`CEL_SANDBOX_DEADLINE_SECS`, 120 by default; an `exec` adds its own timeout).

The image is built only by the tests and CI and is never pushed anywhere. To use `local-docker` on a box, build it once: `docker build -t cel-sandbox-base:local docker/sandbox-base`.

## The two units

Both are installed unit files in `~/.config/systemd/user/`, written and started by `cel setup` and `cel update`, with `Restart=always`, a memory limit and a systemd watchdog. Each reads only its own key file under `~/.local/share/cel/sandbox/keys/`.

| Unit | Runs | Holds |
|---|---|---|
| `cel-sandbox-lifecycle` | the reaper, every 5 minutes (`CEL_SANDBOX_REAP_SECS`) | the provider keys (`lifecycle.env`; none are needed for `local-docker`). It accepts no inbound connections. |
| `cel-sandbox-proxy` | the model proxy on `127.0.0.1:8318` (`CEL_SANDBOX_PROXY_ADDR`; any non-loopback address is refused) | the gateway key alone (`proxy.env`, rewritten by every `cel update`). |

### The proxy

A request carries `Authorization: Bearer <sandbox token>`. The proxy finds the receipt by the token's hash and refuses unless the sandbox is running, the token has not expired, the requested `model` is on its allowlist, and its request, token and USD caps are not reached. It writes an audit row to `audit.jsonl` before each call to the gateway (`127.0.0.1:8317`) and one for each refusal, then streams the gateway's response back and adds the tokens it reports to the receipt and the spend ledger.

## Receipts, the ledger and the reaper

* **Receipts**: one JSON file per sandbox in `~/.local/share/cel/sandbox/receipts/`, schema version 1: owner, workspace, provider and its id, purpose, the token hash, caps, usage, state and timestamps. Each has its own lock; every write goes to a temporary file renamed into place. A receipt is written before the provider is asked for anything, so a sandbox that exists without one was made outside Celestial.
* **The spend ledger**: `spend.jsonl`, one charge per line, append-only under a file lock. A sandbox's `--max-usd` cap is hard: at the cap, work in it is refused and the reaper stops it.
* **The reaper** is the only code that destroys sandboxes. Each pass compares every provider's listing with the receipts: it destroys sandboxes asked to go or past their expiry, stops idle ones and ones at their cap, marks a recorded sandbox missing from its provider as `lost`, and adopts one whose create died midway. A sandbox it cannot account for is **kept and alerted on**, never deleted: the alert goes to `alerts.jsonl` and the unit's journal, and `cel doctor` counts it. A provider whose listing fails is left alone for that pass.

`cel doctor` shows both units (active, heartbeat age), live sandboxes, the month's spend and the number of alerts.

## What an agent can and cannot do

Agents use `cel sandbox …`. The guard refuses any agent command that names `~/.local/share/cel/sandbox/`, any edit under it and any read of its key files: receipts, the ledger, the audit rows and the keys are the host's alone. Inside a sandbox nothing is trusted: it gets no forge credentials, no provider keys and no gateway key, only, when asked for, its own capped model token.
