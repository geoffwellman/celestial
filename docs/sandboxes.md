# Sandboxes

A sandbox is a short-lived machine where a job or an agent runs: it is there for scaling, more compute than the host has. Celestial makes it, records it, puts code in, takes results out and destroys it. An agent in a sandbox is treated like one on the host - the same mail, the same files, the same terminal - with one difference: **keys stay on the host**, so a machine away from it holds none (no gateway key, no forge or SSH credentials, no provider keys; a capped model token of its own is all it gets). Everything here is the Rust runtime (`docs/runtime.md`); `cel sandbox …` is handed to it by `bin/cel`.

This release covers the free `local-docker` provider, jobs, and agents inside a sandbox: `cel run … --sandbox <provider>`, `cel sandbox attach`, `cel-agent` and the mail relays. The paid Daytona provider comes next.

## `cel sandbox`

Every operation prints one JSON object. A refusal is one line on stderr and exit 1; a usage error is exit 2.

| Operation | What it does |
|---|---|
| `create --provider P --owner O [--workspace W] [--ttl MIN] [--idle MIN] [--max-usd N] [--image I]` | Records a receipt, then asks the provider for a sandbox. `--ttl` (default 120 minutes) is when the reaper destroys it; `--idle` stops it after that long unused. `--max-usd` caps what the provider bills (compute). `--image` is taken as given, not checked: it is a host operator's choice. A create that fails, or runs out of time and may still finish, is handed straight to the reaper, which destroys whatever the provider made. |
| `create … --models a,b --max-requests N --max-tokens N [--token-ttl MIN]` | Also mints a model token for the proxy, and gives the sandbox its one way to the proxy (see "Model access"). The token is printed once; only its sha256 is kept. Model use is capped by requests and tokens: model requests have no USD price until the Daytona phase, so `--max-usd` and `--models` are refused together rather than the USD cap silently not counting them. |
| `create … --workspace W --agent NAME` | An agent sandbox: `NAME` is the agent's inbox name inside it. The host's `cel-agent` is put in as `/cel/bin/cel` at once and read back: its sha256 must be the host's current copy's (`agent_sha256` in the output), or the sandbox goes to the reaper. The lifecycle unit relays its mail (see "Mail" below), and its environment names it (`CEL_INBOX_ME`, `CEL_INBOX_WS`, `CEL_ROOT=/cel`, `/cel/bin` first on `PATH`). |
| `resolve <id>`, `status <id>`, `list [--owner O] [--all]` | The receipt, with what the provider says about it. |
| `exec <id> [--timeout S] [--workdir /cel] -- <argv…>` | Runs a command; prints its exit code, stdout and stderr. Exit 1 when the command failed. |
| `attach <id> [--workdir /cel] [-- <argv…>]` | A terminal in the sandbox, on this one: raw while it is a terminal, resized with it. By default it joins the agent's tmux session (`tmux attach-session -t agent`). It prints nothing of its own; exit 1 when the program failed. What the sandbox's program writes reaches this terminal byte for byte, as a local agent's pane would. `local-docker` runs it through the Engine API (an exec with a TTY, its stream attached). |
| `put <id> <local> <sandbox-path>`, `get <id> <sandbox-path> <local>` | Copies one file in or out. |
| `stop <id>`, `resume <id>` | Pauses and restarts it. A sandbox at its spend cap does not resume. |
| `destroy <id>` | Asks the reaper to destroy it now (see below). |
| `cost <id>` | Books what the provider says it has cost into the spend ledger; prints the sandbox's spend, its cap and the month to date. |
| `dispatch --provider P --repo PATH --to REQUESTER --cmd 'COMMAND' [--ref REF] [--result PATH]…` | Runs one job: a fresh sandbox, a `git bundle` of the commit checked out at `/cel/work`, the command run there, each `--result` file brought back to `~/.local/share/cel/sandbox/results/<id>/`, the result mailed to the requester (`cel inbox send`), and the sandbox destroyed, whatever happened. |
| `collect <id> --repo PATH --branch B --base REF --allow GLOB… [--allow-mode symlink\|gitlink\|exec]… [--max-bytes N]` | Takes the bundle at `/cel/out/branch.bundle` out of the sandbox and checks it (below). |
| `collect … --pr --forge-repo NAME --title T [--body-file F] [--workspace W] [--remote origin] [--pr-base B]` | After the checks, pushes the branch with the host's git and opens its PR with `cel forge pr create` (the host's credentials; the workspace's PR policy decides draft or ready). The forge's answer is in `pr`. The branch is the receipt's (`create --branch`, which `cel run --sandbox` sets); `--branch` must then agree. If the PR could not be opened after the push, run the same collect again: it is idempotent. |
| `reap --once [--owner O]` | One reaper pass, for when the lifecycle unit is down. |

### Code in and out

Code enters as a `git bundle` and leaves as one; a sandbox never holds forge credentials. `collect` accepts a bundle only when:

1. it is no larger than `--max-bytes` (50 MiB by default), checked before it is read out of the sandbox;
2. it carries exactly the branch asked for (a `HEAD` naming the same commit is allowed);
3. the host repository has every commit it builds on, and every object passes git's own checks as it is fetched;
4. the branch is a fast-forward of `--base`;
5. every path added, changed or deleted matches an `--allow` glob (`*` within a folder, `**` across folders). `--allow` is required: there is no allow-everything default. A rename counts as a deletion and an addition, so moving a file out of `.github/` needs `.github/` allowed;
6. symlinks, submodules (gitlinks) and new executable bits are refused unless `--allow-mode symlink|gitlink|exec` opts in, and `.gitmodules` and `.gitattributes` unless an `--allow` names them exactly.

Only then is the commit written to `refs/heads/<branch>` in the host repository, which never moves an existing branch anywhere but forward. With `--pr`, the branch is then pushed and its PR opened, by the host's own tools and credentials; a bundle that fails a check pushes nothing and opens nothing.

## Providers

| Provider | Cost | Notes |
|---|---|---|
| `local-docker` | free | The Docker Engine API over `/var/run/docker.sock` (or `DOCKER_HOST=unix://…`). A sandbox is a container of `cel-sandbox-base:local` (`CEL_SANDBOX_IMAGE` overrides it), built from `docker/sandbox-base/`, with no network (so it cannot open a connection into the host), every capability dropped, no new privileges, and memory (no swap beyond it) and process limits. A sandbox with a model token also gets the proxy's socket folder, read-only (see "Model access"). Files put in belong to the container's own user. |
| `fake` | test-set | Folders under `CEL_SANDBOX_FAKE_DIR`; for the test suite only. |

Every provider call has a deadline (`CEL_SANDBOX_DEADLINE_SECS`, 120 by default; an `exec` adds its own timeout, and a command past it is killed inside the sandbox). Every answer read from Docker has a size limit.

The image carries git, tmux, socat, Node and npm, and the agent CLI (`claude`, from `@anthropic-ai/claude-code`, pinned in the Dockerfile), each its own layer; no Celestial code. `cel setup` and every `cel update` build `cel-sandbox-base:local` when Docker is usable and the image is missing or was built from a different Dockerfile (it carries the Dockerfile's sha256 as `cel.sandbox-base.sha256`), through `cel build-slot`; the previous image stays until the new build succeeds, and `cel.keep=true` keeps the steward's Docker sweep off it. Without Docker this is one note, never a failure. `cel doctor` says whether it is present and current, and a create without it says `run: cel update`. The tests and CI build their own (`tests/lib/sandbox-image.sh`, labelled `cel.test=true`); nothing is ever pushed.

## Agents: `cel run … --sandbox <provider>`

`cel run solo|orchestrator|root … --sandbox local-docker --sandbox-models a,b [--sandbox-max-tokens N] [--sandbox-max-requests N] [--sandbox-ttl MIN]` runs the agent's runtime in a sandbox and opens a Rex window on the host attached to it (`cel sandbox attach <id>`): it is watched, typed into, restarted and stopped like any Rex agent. `--sandbox-models` names the models its capped token may use (required: the proxy refuses every other); the caps default to 2,000,000 tokens, 1,000 requests and a 24-hour life.

* **New**: `cel sandbox create --agent` (cel-agent in, sha256-checked); a `git bundle` of the checkout cloned at `/cel/work` on its branch; the token in `/cel/state/model.env` (0600, for the runtime alone); `/cel/state/launch.sh`, which opens the tunnel to the proxy and runs the runtime with the agent's arguments; the runtime started in tmux session `agent`. A runtime the image does not have is refused, and that sandbox destroyed.
* **Files go in as a host launch uses them.** Each argument naming a host file or folder - the role file, Celestial's own `core/` configs, the workspace's skills folder (its links followed), a runtime's settings or MCP config - is copied to `/cel/state/args/`, each copy logged, and the argument names the copy. Only what would carry the host's keys is refused, before anything is made: the gateway key and Celestial's state folders (`~/.local/share/cel`, `~/.local/state/cel`, `~/.config/cel`, where the forge tokens are); SSH and git credentials (`~/.ssh`, `~/.git-credentials`, `~/.netrc`, `~/.config/gh`); the agent runtimes' logins (`~/.claude/.credentials.json`, `~/.pi/agent`, `~/.codex/auth.json`); cloud and registry logins (`~/.aws`, `~/.config/gcloud`, `~/.docker/config.json`, `~/.config/op`, `~/.kube/config`); package registry tokens (`~/.npmrc`, `~/.pypirc`); a workspace's `env.local`; and any folder that holds or links to one of them.
* **Reconnecting** - a dropped client, a Rex restart (its relaunch line keeps `--sandbox`), the same line run again once its window is gone - finds the live sandbox of that agent (owner = the agent's name, workspace, inbox name), resumes it if it was stopped, starts the agent again only if its tmux session is gone, and opens a new window. It never makes a second sandbox (lookup and create happen under the launch lock, so two starts at once make one), and a `cel-agent` that is not the host's current one is put in again and checked. While the window is up, a second start is refused.
* The agent's runtime hooks are host code and do not run inside; its mail goes through `cel-agent` (below).

### Model access

A sandbox with a model token gets the proxy's socket folder (`~/.local/share/cel/sandbox/proxy/`, holding only `proxy.sock`) mounted read-only at `/cel/run`, and nothing else from the host: on `local-docker` it keeps `NetworkMode: none`. Inside, `launch.sh` runs `socat` from `127.0.0.1:8318` to the socket, and the runtime is pointed at it (`ANTHROPIC_BASE_URL`, `OPENAI_BASE_URL`) with the capped token. So the only thing a sandbox can reach is the proxy, which checks the token as for any caller. An internal Docker network was not used: its containers can still reach the host's bridge address, and with it every service on the host listening on all addresses.

## The two units

Both are installed unit files in `~/.config/systemd/user/`, written and started by `cel setup` and `cel update`, with `Restart=always`, a memory limit and a systemd watchdog. Each reads only its own key file under `~/.local/share/cel/sandbox/keys/`.

| Unit | Runs | Holds |
|---|---|---|
| `cel-sandbox-lifecycle` | the reaper, every 5 minutes (`CEL_SANDBOX_REAP_SECS`), and the mail relays, one per running agent sandbox (`CEL_SANDBOX_RELAY_SECS`, 5 seconds) | the provider keys (`lifecycle.env`; none are needed for `local-docker`). It accepts no inbound connections. |
| `cel-sandbox-proxy` | the model proxy on `127.0.0.1:8318` (`CEL_SANDBOX_PROXY_ADDR`; any non-loopback address is refused) and on the socket sandboxes reach it by, `~/.local/share/cel/sandbox/proxy/proxy.sock` (`CEL_SANDBOX_PROXY_SOCKET`) | the gateway key alone (`proxy.env`, 0600, rewritten by every `cel update` and by `cel gateway rotate-key --finish`; a running proxy is restarted when it changes). |

### The proxy

A request carries `Authorization: Bearer <sandbox token>`. The proxy finds the receipt by the token's hash (compared in constant time) before it reads any body, and forwards only POSTs to the model endpoints (`/v1/chat/completions`, `/v1/completions`, `/v1/messages`, `/v1/messages/count_tokens`, `/v1/responses`, `/v1/embeddings`). It then reads the body (at most 6 MiB, within 30 s) and refuses unless the sandbox is running, the token has not expired, the requested `model` is on its allowlist, the request cap is not reached, and the token cap holds this request's reservation - its maximum output tokens (4096 when it names none) plus an estimate of its input - on top of the tokens used and held by requests in flight. It serves 8 connections at once, at most 4 for any one sandbox (a fifth is refused with 429), and parses two bodies at a time; with its response buffers bounded too, the worst case is 188 MiB, under three quarters of the unit's 256 MiB limit (the sum is in `cel-proxy`'s source, checked when it is built).

It writes an audit row to `audit.jsonl` before each call to the gateway (`127.0.0.1:8317`), and one for each refusal. Refusals are audited at most 20 a minute - those without a known token together, each sandbox's on its own - and the first row of the next minute says how many were not. The body is re-encoded before it is sent, so the gateway sees exactly the request that was judged; the caller's credentials, hop-by-hop and forwarding headers are dropped, and of the query string only `beta` and `api-version` with plain values are passed on. The response streams back; its usage is read event by event as it passes (Anthropic's prompt-cache reads and writes count as input), the stream is read to its end even if the caller disconnects, and the reservation is then settled with the tokens the gateway reported - or, when it reported none, the whole reservation. A reservation left by a proxy that stopped mid-request is settled the same way, whole, when the next one starts, before it listens.

## Mail: an agent inside a sandbox

An agent sandbox gets `cel-agent` as `/cel/bin/cel`: the `cel` inside a sandbox. It offers only `cel inbox read|watch|wait|count|send`, `cel sessions note` and `cel version --json`. Its inbox commands are the host's own code, so they print what `cel inbox` prints on the host, byte for byte; the others say they are not available inside a sandbox. It works on files in the sandbox alone: it opens no listener and never connects to the host. Mail moves only when the host's relay moves it:

* **Down.** The relay reads the host's mailbox for the sandbox's workspace with its own cursor (by message id, kept in `~/.local/share/cel/sandbox/relay/<id>.json`), puts the agent's new mail (to its name, or to `all`; at most 200 a pass) into the sandbox as one file, and has `cel-agent` add each message its inbox (`/cel/inbox`) does not hold yet. Each message goes in as the host holds it, as an agent on the host would read it. Ids are taken before the mailbox lock and clocks can step back, so an older id can land after a newer one: the cursor never passes a message younger than 5 seconds, and each pass looks again a minute behind it (what it carried there is remembered, so nothing comes down twice). A sandbox gets only the mail sent after it was created: the look back never reaches before that second.
* **Up.** `cel inbox send` inside writes to the sandbox's outbox (`/cel/outbox`), only in its own workspace. The relay reads it in pieces of at most 1 MiB, takes at most 200 messages a pass and 300 an hour (`CEL_SANDBOX_RELAY_UP_PER_HOUR`; past it the rest wait and the owner gets one alert), and appends each to the host's mailbox **as the agent**: the sender is the receipt's agent name, whatever the message says; a condition key (`--fp`) rolls up as it does on the host, and the message is cut at 64 KiB. Each carries `via: <sandbox>/<id>`. What the host has taken is then cut from the outbox, with any line too long ever to carry (over 256 KiB; one alert): an oversized outbox never blocks the relay.
* **The host's rules.** A sandbox agent sends what an agent on the host may send - any kind, to anyone - and always as itself. The relay's limits (a pass's batch, the hourly budget, the outbox cut, the lagged cursor, the sent vias) keep a looping agent from flooding the host; they refuse nothing a host agent may send.
* **Exactly once.** A relay that stops at any point - the unit restarted, the box rebooted - carries nothing twice: down, the sandbox's inbox skips ids it already holds; up, the host's mailbox already holds the `via`, and the cursor file keeps the last 2,000 vias sent, so a message the host has since pruned is not sent again either.
* **Version check.** Before its first pass, and after any failure, the relay runs `cel version --json` in the sandbox. A `cel-agent` whose mailbox protocol this host does not speak, or none at all, is replaced with the host's current one (its sha256 checked after the copy); if that fails, that sandbox's relay stops with the reason in its receipt's `note` and tries again later.
* **One sandbox at a time.** Each sandbox has its own relay task, cursor and back-off (doubling to a minute): one that fails, or holds garbage, delays no other.
* **Turn state.** `cel sessions note <pid> <state> <session>` (the runtime hooks' report) is kept in the sandbox and brought into the receipt's `session` by the relay.

## Receipts, the ledger and the reaper

* **Receipts**: one JSON file per sandbox in `~/.local/share/cel/sandbox/receipts/`, schema version 1: owner, workspace, provider and its id, purpose, the token hash, caps, usage, state and timestamps. Each has its own lock; every write goes to a temporary file renamed into place. A receipt is written before the provider is asked for anything, so a sandbox that exists without one was made outside Celestial.
* **The spend ledger**: `spend.jsonl`, one charge per line, append-only under a file lock. A sandbox's `--max-usd` cap is hard and covers compute: at the cap, work in it is refused and the reaper stops it. Model requests are booked as tokens.
* **The reaper** is the only code that destroys sandboxes. Each pass compares every provider's listing with the receipts: it destroys sandboxes asked to go or past their expiry, stops idle ones and ones at their cap, marks a recorded sandbox missing from its provider as `lost`, and adopts one whose create died midway. A listed sandbox whose receipt says it is gone (`failed` or `destroyed`) is a leftover of Celestial's own: it is destroyed, with an alert. A sandbox it cannot account for at all is **kept and alerted on**, never deleted: the alert goes to `alerts.jsonl` (once per sandbox) and the unit's journal, and `cel doctor` counts it. A provider whose listing fails is left alone for that pass.

`cel doctor` shows both units (active, heartbeat age), live sandboxes, the month's spend and the number of alerts.

## What an agent can and cannot do

Agents use `cel sandbox …`. The guard refuses any agent command that names `~/.local/share/cel/sandbox/` (by path, from another folder, or by a wildcard that matches it), any edit under it and any read of its key files: receipts, the ledger, the audit rows and the keys are the host's alone. Keys stay on the host: a sandbox gets no forge credentials, no provider keys and no gateway key, only, when asked for, its own capped model token; code leaves it as a bundle that the host checks, pushes and opens the PR for. An agent inside sends mail as itself, through the relay.
