# Sandboxes

A sandbox is a short-lived machine where a job or an agent runs: it is there for scaling, more compute than the host has. Celestial makes it, records it, puts code in, takes results out and destroys it. An agent in a sandbox is treated like one on the host - the same mail, the same files, the same terminal - with one difference: **keys stay on the host**, so a machine away from it holds none (no gateway key, no forge or SSH credentials, no provider keys; a capped model token of its own is all it gets). Everything here is the Rust runtime (`docs/runtime.md`); `cel sandbox …` is handed to it by `bin/cel`.

This release covers the free `local-docker` provider, the paid `daytona` provider, jobs, the month's spend notices and ceiling, and agents inside a sandbox: `cel run … --sandbox <provider>`, `cel sandbox attach`, `cel-agent` and the mail relays.

## `cel sandbox`

Every operation prints one JSON object. A refusal is one line on stderr and exit 1; a usage error is exit 2.

| Operation | What it does |
|---|---|
| `create --provider P --owner O [--workspace W] [--ttl MIN] [--idle MIN] [--max-usd N] [--image I]` | Records a receipt, then asks the provider for a sandbox. `--ttl` (default 120 minutes) is when the reaper destroys it; `--idle` stops it after that long unused. `--max-usd` caps what the provider bills (compute). `--image` is taken as given, not checked: it is a host operator's choice. A create that fails, or runs out of time and may still finish, is handed straight to the reaper, which destroys whatever the provider made. |
| `create … --models a,b --max-requests N --max-tokens N [--token-ttl MIN]` | Also mints a model token for the proxy, and gives the sandbox its one way to the proxy (see "Model access"). The token is printed once; only its sha256 is kept. Model use is capped by requests and tokens: model requests have no USD price until the Daytona phase, so `--max-usd` and `--models` are refused together rather than the USD cap silently not counting them. |
| `create … --workspace W --agent NAME` | An agent sandbox: `NAME` is the agent's inbox name inside it. The host's `cel-agent` is put in as `/cel/bin/cel` at once and read back: its sha256 must be the host's current copy's (`agent_sha256` in the output), or the sandbox goes to the reaper. The lifecycle unit relays its mail (see "Mail" below), and its environment names it (`CEL_INBOX_ME`, `CEL_INBOX_WS`, `CEL_ROOT=/cel`, `/cel/bin` first on `PATH`). |
| `resolve <id>`, `status <id>`, `list [--owner O] [--all]` | The receipt, with what the provider says about it. |
| `exec <id> [--timeout S] [--workdir /cel] -- <argv…>` | Runs a command; prints its exit code, stdout and stderr. Exit 1 when the command failed. |
| `attach <id> [--workdir /cel] [-- <argv…>]` | A terminal in the sandbox, on this one: raw while it is a terminal, resized with it. By default it joins the agent's tmux session (`tmux attach-session -t agent`). It prints nothing of its own; exit 1 when the program failed. What the sandbox's program writes reaches this terminal byte for byte, as a local agent's pane would. `local-docker` runs it through the Engine API (an exec with a TTY, its stream attached); `daytona` runs the system `ssh` through Daytona's SSH gateway (see "Daytona"). |
| `put <id> <local> <sandbox-path>`, `get <id> <sandbox-path> <local>` | Copies one file in or out. |
| `stop <id>`, `resume <id>` | Pauses and restarts it. A sandbox at its spend cap does not resume, nor does a paid one while the month is at its ceiling (see "Spend"). |
| `stop --all` | Stops every running sandbox of a paid provider: the one-step stop the spend notices name. |
| `destroy <id>` | Asks the reaper to destroy it now (see below). |
| `cost <id>` | Books what the provider says it has cost into the spend ledger; prints the sandbox's spend, its cap and the month to date. |
| `dispatch --provider P --repo PATH --to REQUESTER --cmd 'COMMAND' [--ref REF] [--result PATH]…` | Runs one job: a fresh sandbox, a `git bundle` of the commit checked out at `/cel/work`, the command run there, each `--result` file brought back to `~/.local/share/cel/sandbox/results/<id>/`, the result mailed to the requester (`cel inbox send`), and the sandbox destroyed, whatever happened. |
| `collect <id> --repo PATH --branch B --base REF --allow GLOB… [--allow-mode symlink\|gitlink\|exec]… [--max-bytes N]` | Takes the bundle at `/cel/out/branch.bundle` out of the sandbox and checks it (below). |
| `collect … --pr --forge-repo NAME --title T [--body-file F] [--workspace W] [--remote origin] [--pr-base B]` | After the checks, pushes the branch with the host's git and opens its PR with `cel forge pr create` (the host's credentials; the workspace's PR policy decides draft or ready). The forge's answer is in `pr`. The branch is the receipt's (`create --branch`, which `cel run --sandbox` sets); `--branch` must then agree. If the PR could not be opened after the push, run the same collect again: it is idempotent. |
| `reap --once [--owner O]` | One reaper pass, for when the lifecycle unit is down. |
| `image push --provider daytona [--timeout S]` | Has Daytona build the agent image into a snapshot, or finds it built, and remembers its name; agent sandboxes on Daytona boot it (see "The agent image"). |
| `provider-check --provider daytona` | Read-only calls that show what the Daytona account answers: the key's permissions, how many sandboxes and snapshots, their field names and states, the toolbox proxy URL. It makes, changes and spends nothing, and prints no key, label value or environment (see "Setting up Daytona"). |
| `expose status\|print` | How the model proxy is published for remote sandboxes (see "Model access on Daytona"). It changes nothing. |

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
| `daytona` | paid | daytona.io's HTTPS API; see "Daytona" below. A sandbox with a model token reaches the proxy at its public path instead (see "Model access on Daytona"). Its terminal is ssh through Daytona's gateway, so it can hold an agent too: an agent sandbox boots the agent snapshot `cel sandbox image push --provider daytona` builds (see "The agent image"). |
| `fake` | test-set | Folders under `CEL_SANDBOX_FAKE_DIR`; for the test suite only. |

Every provider call has a deadline (`CEL_SANDBOX_DEADLINE_SECS`, 120 by default; an `exec` adds its own timeout, and a command past it is killed inside the sandbox). Every answer read from Docker has a size limit.

The image carries git, tmux, socat, Node and npm, and the agent CLIs (`claude`, from `@anthropic-ai/claude-code`, and `pi`, from `@earendil-works/pi-coding-agent`, each pinned in the Dockerfile), each its own layer; no Celestial code. `cel setup` and every `cel update` build `cel-sandbox-base:local` when Docker is usable and the image is missing or was built from a different Dockerfile (it carries the Dockerfile's sha256 as `cel.sandbox-base.sha256`), through `cel build-slot`; the previous image stays until the new build succeeds, and `cel.keep=true` keeps the steward's Docker sweep off it. Without Docker this is one note, never a failure. `cel doctor` says whether it is present and current, and a create without it says `run: cel update`. The tests and CI build their own (`tests/lib/sandbox-image.sh`, labelled `cel.test=true`). No image is ever pushed to a registry; Daytona builds a snapshot of its own from the Dockerfile's text (see "The agent image").

## Agents: `cel run … --sandbox <provider>`

`cel run solo|orchestrator|root … --sandbox local-docker --sandbox-models a,b [--sandbox-max-tokens N] [--sandbox-max-requests N] [--sandbox-ttl MIN]` runs the agent's runtime in a sandbox and opens a Rex window on the host attached to it (`cel sandbox attach <id>`): it is watched, typed into, restarted and stopped like any Rex agent. `--sandbox-models` names the models its capped token may use (required: the proxy refuses every other); the caps default to 2,000,000 tokens, 1,000 requests and a 24-hour life.

* **New**: `cel sandbox create --agent` (cel-agent in, sha256-checked); a `git bundle` of the checkout cloned at `/cel/work` on its branch; the token in `/cel/state/model.env` (0600, for the runtime alone); `/cel/state/launch.sh`, which opens the tunnel to the proxy and runs the runtime with the agent's arguments; the runtime started in tmux session `agent`. A runtime the image does not have is refused, and that sandbox destroyed.
* **Files go in as a host launch uses them.** Each argument naming a host file or folder - the role file, Celestial's own `core/` configs, the workspace's skills folder (its links followed), a runtime's settings or MCP config - is copied to `/cel/state/args/`, each copy logged, and the argument names the copy. Only what would carry the host's keys is refused, before anything is made: the gateway key and Celestial's state folders (`~/.local/share/cel`, `~/.local/state/cel`, `~/.config/cel`, where the forge tokens are); SSH and git credentials (`~/.ssh`, `~/.git-credentials`, `~/.netrc`, `~/.config/gh`); the agent runtimes' logins (`~/.claude/.credentials.json`, `~/.pi/agent`, `~/.codex/auth.json`); cloud and registry logins (`~/.aws`, `~/.config/gcloud`, `~/.docker/config.json`, `~/.config/op`, `~/.kube/config`); package registry tokens (`~/.npmrc`, `~/.pypirc`); a workspace's `env.local`; and any folder that holds or links to one of them.
* **Reconnecting** - a dropped client, a Rex restart (its relaunch line keeps `--sandbox`), the same line run again once its window is gone - finds the live sandbox of that agent (owner = the agent's name, workspace, inbox name), resumes it if it was stopped, starts the agent again only if its tmux session is gone, and opens a new window. It never makes a second sandbox (lookup and create happen under the launch lock, so two starts at once make one), and a `cel-agent` that is not the host's current one is put in again and checked. While the window is up, a second start is refused.
* The agent's runtime hooks are host code and do not run inside; its mail goes through `cel-agent` (below).

### Model access

A sandbox with a model token gets the proxy's socket folder (`~/.local/share/cel/sandbox/proxy/`, holding only `proxy.sock`) mounted read-only at `/cel/run`, and nothing else from the host: on `local-docker` it keeps `NetworkMode: none`. Inside, `launch.sh` runs `socat` from `127.0.0.1:8318` to the socket, and the runtime is pointed at it (`ANTHROPIC_BASE_URL`, `OPENAI_BASE_URL`) with the capped token. So the only thing a sandbox can reach is the proxy, which checks the token as for any caller. An internal Docker network was not used: its containers can still reach the host's bridge address, and with it every service on the host listening on all addresses.

## Daytona

The `daytona` provider talks to **daytona.io**: the platform API at `https://app.daytona.io/api` (`DAYTONA_API_URL` overrides it; anything but https is refused, apart from a test server on loopback) and each sandbox's toolbox API at `{toolboxProxyUrl}/{sandbox id}` (`https://proxy.app.daytona.io/toolbox/{id}` on daytona.io). It was built from daytona.io's published documents, read on 2026-12-03, and checked against the account with read-only calls (`cel sandbox provider-check`):

* the OpenAPI documents https://www.daytona.io/docs/openapi.json (sha256 `8091a444…d5c235eced`, `info.version` `1.0`) and https://www.daytona.io/docs/toolbox-openapi.json (sha256 `f0ea3913…da784c061c4`, `info.version` `v0.0.0-dev`);
* the guides listed in https://www.daytona.io/docs/llms.txt: sandboxes.md, snapshots.md, declarative-builder.md, ssh-access.md, network-limits.md, process-code-execution.md, file-system-operations.md, limits.md, billing.md, api-keys.md, and https://www.daytona.io/pricing;
* daytona.io's own SDK, the last public source (github.com/daytonaio/daytona at v0.190.0: libs/sdk-python, apps/api, apps/daemon, apps/ssh-gateway), where the documents leave a question open: the toolbox URL, the session log format, the SSH token and gateway.

The calls it makes, and nothing else:

| Operation | Daytona call |
|---|---|
| `create` | `POST /sandbox`, then `GET /sandbox/{id}` until it is `started`; `/cel` is made writable for the sandbox's user, and the egress probe run, by toolbox session commands |
| `status` | `GET /sandbox/{id}` |
| `resolve` | `GET /sandbox/cel-{receipt id}`, the name it was made with |
| `list` | `GET /sandbox?limit=200&includeErroredDeleted=true&cursor=…` |
| `exec` | toolbox `POST /files/folder` (the working folder), `POST /process/session`, `POST /process/session/{s}/exec` (`runAsync`), `GET /process/session/{s}/command/{c}` until it has an exit code, `GET /process/session/{s}/command/{c}/logs`, `DELETE /process/session/{s}` |
| `put` | toolbox `POST /files/upload-v2` (multipart, part `file`; it makes the folders), `POST /files/permissions` |
| `get` | toolbox `GET /files/info` (the size, checked against the limit before reading), `GET /files/download` |
| `stop`, `resume` | `POST /sandbox/{id}/stop`, `POST /sandbox/{id}/start`, each followed by reading it until it is `stopped` (or `archived`) or `started` |
| `destroy` | `DELETE /sandbox/{id}` (only the reaper calls it) |
| `cost` | `GET /sandbox/{id}`, priced as below |
| `attach` | `GET /sandbox/{id}` (its state), `POST /sandbox/{id}/ssh-access?expiresInMinutes=1`, then the system `ssh` to the gateway its `sshCommand` names |
| `image push` | `GET /snapshots/{name}`, `POST /snapshots`, `POST /snapshots/{id}/activate`, `GET /snapshots/{id}` (see "The agent image") |
| `provider-check` | `GET /api-keys/current`, `GET /organizations/{id}`, `GET /sandbox`, `GET /snapshots` |

* **The key** is `DAYTONA_API_KEY` in the lifecycle unit's key file, `~/.local/share/cel/sandbox/keys/lifecycle.env`: the unit has it in its environment, and `cel sandbox` reads it from that file. It goes to `curl` on its standard input as a header line, never on a command line, and is never printed, logged or written anywhere else. HTTP goes through the system `curl`, because the static musl build carries no TLS library. An API key belongs to one organization, so no `X-Daytona-Organization-ID` is sent; the API wants that header with a dashboard login only. The key reaches the toolbox too: any key of the organization can run commands in its running sandboxes, whatever its permissions (api-keys.md).
* **Deadlines and retries.** Every call ends by the provider deadline (`CEL_SANDBOX_DEADLINE_SECS`, 120 by default; an `exec` adds its own timeout). Within it, a 429, 500, 502, 503 or 504, or a connection that never opened, is tried again with back-off (half a second, doubling), at most `CEL_SANDBOX_DAYTONA_RETRIES` (3) more times. Starting a command is the exception: it is tried again only when curl never connected. Daytona does not document that a 429 or 503 there means the command did not run, so a command never runs twice. A create is safe to retry: the sandbox's name is unique in the organization, so a second create answers 409 and the first is read by its name. Every answer has a size limit, and the curl child gets none of this process's environment but its path, locale, certificates and outbound proxy: no credential.
* **Commands.** Each `exec` runs in a toolbox session of its own: `(cd <workdir> && exec <argv…>)`, each word quoted, started without waiting, then read until it has an exit code. Past its timeout the session is deleted, and with it the command and every process it started (its process group). The session is deleted after every command. Its log is read once it ends, at most 64 MiB, and each of stdout and stderr is kept to its first 4 MiB. The toolbox splits the log into stdout and stderr only for a client that names SDK version 0.167.0 or later, so `cel` sends `X-Daytona-SDK-Version: 0.167.0` on that one call; a raw log, each line tagged, is split the same way.
* **Terminal.** `cel sandbox attach` mints a fresh SSH token for each attach, for one minute: the shortest whole expiry the API takes. Minting one revokes the sandbox's earlier tokens; the gateway checks a token only when ssh connects, so an open session goes on (apps/ssh-gateway). A sandbox that is not running is refused, as is an `sshCommand` that is not `ssh [-p PORT] <token>@<host>`. The token is the ssh user name (`<token>@ssh.app.daytona.io`), so it is in the host's process list while that ssh runs. That is accepted: it stays on the host, it opens ssh to one sandbox only, and it expires in a minute. It must be letters and digits alone, and is never printed or logged. ssh runs with `-F /dev/null`, no key and no agent (`IdentitiesOnly=yes`, `IdentityFile=/dev/null`), and Celestial's own known_hosts (`~/.local/share/cel/sandbox/ssh/known_hosts`, folder 0700) with `StrictHostKeyChecking=accept-new`: the first attach records the gateway's key, and a changed key is refused. Your own ssh config and keys are never read. The program runs as `cd <workdir> && exec <argv…>`, each word quoted, as on `local-docker`. The sandbox id must be letters, digits and `-`, or the attach is refused before a token is minted. ssh runs with `LogLevel=QUIET`, so a refused or expired token is not echoed; a failure is Celestial's own message, naming the gateway alone. Its exit status is the program's; ssh's own failure (255) is an error. A remote program that itself exits 255 cannot be told apart from an ssh failure: that is how ssh reports. `CEL_SANDBOX_SSH` names the ssh binary (for tests).
* **Labels.** Each sandbox is named `cel-<receipt id>` and labelled `cel.sandbox` (the receipt id), `cel.owner`, `cel.workspace` and `cel.managed=celestial`. The reaper lists every Daytona sandbox carrying `cel.sandbox`, errored ones included, whenever the key is configured, so one nobody recorded is still seen, kept and alerted on.
* **Size.** A sandbox made from a snapshot has the snapshot's size; the create cannot change it. A job gets the organization's default snapshot, at its size, unless `--image` or `CEL_SANDBOX_DAYTONA_IMAGE` names another snapshot. The agent snapshot is built at `CEL_SANDBOX_DAYTONA_CORES` vCPUs (2) and `CEL_SANDBOX_DAYTONA_MEMORY_MIB` rounded up to whole GiB (4096, so 4 GiB); a later change of either takes effect with the next new snapshot, not the one already built. `CEL_SANDBOX_DAYTONA_REGION` names the region (the create's `target`, the snapshot's `regionId`); the organization's default otherwise. Sandboxes are never deleted for being stopped, so they can stop and resume.
* **Daytona's own limits are the backstop** if this host is gone: each sandbox is destroyed at its `--ttl` plus 10 minutes (`ttlMinutes`, wall-clock time from creation, in any state) and stopped after its `--idle` time, or 2 hours when it has none, plus 10 minutes (`autoStopInterval`); `autoDeleteInterval` is `-1`. daytona.io counts only outside interactions as activity (toolbox calls, ssh sessions, previews), not processes running inside; the relay's and an attach's calls count. An organization may cap a sandbox's lifetime below the ttl asked for. Prepaid credit is the last limit.
* **Cost.** Daytona's per-sandbox usage is in its separate analytics API, so the cost is computed: the sandbox's size (`cpu`, `memory`, `disk`) times its running time at the published prices of 2026-12-03 (https://www.daytona.io/pricing: USD 0.0504 a vCPU-hour, 0.0162 a GiB-hour of memory, 0.000108 a GiB-hour of storage; billed per second). The free first 5 GiB of storage are not taken off, so the figure errs high. daytona.io reports a sandbox's state but not when its runs began or ended, so a meter per sandbox (`~/.local/share/cel/sandbox/meters/`) times each run from what it sees: a run starts when the sandbox is first seen running (at its creation, or at the last reading that saw it stopped) and ends at the reading that sees it stopped (at its `updatedAt`, when that falls inside the run). The gaps between readings count as running, so this errs high too. Creating, starting, stopping and every state but stopped, paused, archived, destroyed and error bill as running (billing.md). A stop or destroy through Celestial books the run first. Not counted: the disk of a stopped sandbox (USD 0.000108 a GiB-hour) and snapshot storage.

### Network

A Daytona sandbox gets a firewall that blocks all egress (`networkBlockAll`). One with a model token may reach the public proxy's host and nothing else: `domainAllowList` with that host, or, for an IPv4 address, `networkAllowList` with that address as a `/32`. daytona.io takes one of the three, never two (network-limits.md). So inside a Daytona sandbox, **package installs (apt, pip, npm and the like) and fetching other repositories fail**. Code goes in as a bundle the host puts in; what a job needs beyond it has to be in its snapshot: build one and name it with `--image` or `CEL_SANDBOX_DAYTONA_IMAGE`. An allow list of package hosts is a later option.

* **Read back.** Once the sandbox is started, its stored policy must be exactly the one asked for, and `networkPolicyError` empty; otherwise the create fails and the sandbox goes to the reaper.
* **Tier 1 and 2: no sandbox-level policy at all.** Such an org refuses a create carrying any of the three fields with a 400 that makes nothing: `Network access is restricted and cannot be overridden at the sandbox level. Remove domainAllowList from the request.` (seen live, 2026-12-03). The body carries no code of its own (`error` is just `Bad Request`), so `cel` knows it by that message alone, without case, and only on a 400 from `POST /sandbox`. Under the owner's choice B (below) the create is made once more with no network field, under the same name, so a lost answer still ends in the 409 rule; the read-back then expects no policy of the sandbox's own. The receipt says `network_policy: org` and `egress_verified: false`, and `create` prints the `network lock-down not in force` note. A job and a sandbox with a model token are treated alike; the latter must still reach the proxy (below), or it is refused and goes to the reaper. Under A, or C for a sandbox with a model token, the 400 is refused, quoting Daytona. Elsewhere the receipt says `network_policy: sandbox`.
* **Checked from inside.** On daytona.io's Tier 1 and 2 the organization's own egress policy overrides a sandbox's, and its "essential services" (package registries, git hosts, model providers) stay reachable (network-limits.md, limits.md "Tiers"; Tier 3 needs a USD 500 top-up). The organization's `sandboxLimitedNetworkEgress` would say so, but the API answers 401 to an API key for the organization (`cel sandbox provider-check` asks and shows the answer), so a create does not use it. Instead every create runs an egress probe in the new sandbox, before anything else goes in: `curl -s -o /dev/null -m 10 -w '%{http_code}'` to https://registry.npmjs.org/ and https://pypi.org/simple/, two hosts on that list. Any HTTP answer from a host, a 403 or 5xx too, counts as reached; `000` (a timeout, a refused connection, or a proxy that refused the CONNECT) counts as blocked. Without curl it opens a TCP connection to each with bash (`/dev/tcp`, 10 seconds each), which errs towards reached. When neither host is reached, the lock-down is verified; the receipt says so in `egress_verified` (true or false). Not yet seen live: whether daytona.io's egress proxy refuses a blocked host's CONNECT, as assumed, or serves a 403 page of its own. A served 403 would read as reached: under B the sandbox would be kept and marked not verified even when the lock-down holds. The live end-to-end test must confirm which it is.
* **Not verified: kept, and said (the owner's choice B, 2026-12-03).** A sandbox the probe could reach out of, or could not look from, is kept: the receipt says `egress_verified: false`, and its `note`, printed by `create`, says `network lock-down not in force on this Daytona org (Tier 1/2): the sandbox can reach Daytona's essential-services list`, with the probe's result. The reasons: Tier 3 needs a USD 500 top-up; a sandbox holds no host key, only its capped model token; and model access fails loudly, not silently (next point). The choice is one constant in `daytona.rs` (`LIMITED_EGRESS`): A would refuse every such sandbox and hand it to the reaper, B keeps it, C would refuse only one with a model token. `CEL_SANDBOX_DAYTONA_EGRESS_PROBES` (comma-separated URLs) replaces the probe's hosts, for tests.
* **The model proxy, checked too.** A sandbox with a model token then probes the proxy's public URL the same way (any HTTP answer is reached). One that cannot reach it is refused and goes to the reaper, saying `this Daytona org's network policy does not let sandboxes reach the model proxy at <host>; options: Tier 3, or a per-sandbox OpenRouter key`. A job without a token is not affected.
* **HTTPS through the allow list.** With a domain allow list, daytona.io's egress proxy ends TLS for an allowed host and connects again with a certificate of its own CA, which it adds to the sandbox's trust (`SSL_CERT_FILE`, `NODE_EXTRA_CA_CERTS`, `CURL_CA_BUNDLE` and the like). It therefore sees a sandbox's model requests and capped token in the clear. A client that pins certificates or ships its own CA bundle cannot reach the proxy until it trusts `/etc/daytona/netleash/ca.crt`.

### Setting up Daytona

1. A daytona.io account and an organization for Celestial. Prepaid credit, with **automatic top-up off**, so the credit is a hard limit. Keep the balance above the spend notices (see "Spend"), or the credit silently becomes the cap. The network lock-down, and a model-token sandbox's way to the proxy, need Tier 3 or 4 (see "Network").
2. An API key with `write:sandboxes` and `delete:sandboxes`, and `write:snapshots` for `cel sandbox image push` (see "The agent image"). Reading sandboxes and snapshots needs no permission (api-keys.md).
3. Put it in the lifecycle unit's key file, `DAYTONA_API_KEY=…` on its own line, and restart the unit: `systemctl --user restart cel-sandbox-lifecycle`.
4. Check it: `cel sandbox provider-check --provider daytona` reads the account and shows the key's permissions, the sandboxes and snapshots it sees and the toolbox proxy URL. It makes and spends nothing.
5. For agents with models: publish the model proxy (`cel sandbox expose print`) and set `sandbox.proxy_public_url` in `~/.local/share/cel/config.yaml`.

The live end-to-end test, `tests/manual/daytona-e2e.sh [--max-usd N]` (USD 20 by default, checked before anything is made), makes one sandbox, runs a job, collects its branch, destroys it and checks the reaper is clean. The gate never runs it.

### The agent image

An agent sandbox on Daytona boots the image a `local-docker` sandbox does, built from `docker/sandbox-base/Dockerfile`: git, tmux, socat, Node and npm, `claude` (`@anthropic-ai/claude-code`) and `pi` (`@earendil-works/pi-coding-agent`, the version `agents.yaml` pins), each at an exact version checked against the integrity the npm registry published for it. On daytona.io a sandbox boots a snapshot, so Daytona builds that Dockerfile into one. `cel-agent` and the checkout go in when the sandbox is made, as on `local-docker`. The firewall blocks package installs inside, so tools an agent needs belong in this image.

* **Push.** `cel sandbox image push --provider daytona [--timeout S]` builds it. It prints one JSON object: `name`, `id`, `sha256`, `reused` and `status`. Run it once after setting up Daytona, and again after a `cel update` that changed the Dockerfile. The key needs `write:snapshots` for it, besides the sandbox permissions; a key without it gets that said in so many words (`the Daytona API key lacks the snapshot permission (write:snapshots)`), never a bare 403.
* **Host files are refused first.** Before anything is sent, the Dockerfile is read with its line continuations joined and its instructions matched in any case. Any `ADD` (a URL too), and any `COPY` whose `--from=` names neither a stage declared before it (`FROM … AS name`) nor an image an earlier `FROM` names, would need files from this host; the push refuses it, naming the instruction. A unit test holds `docker/sandbox-base/Dockerfile` to the same rule.
* **The route.** `GET /snapshots/{name}`; when Daytona has none of that name, `POST /snapshots` with `name`, `buildInfo.dockerfileContent` (the Dockerfile's text) and no `contextHashes`, `sandboxClass: container` (Daytona builds no Dockerfile for its VM sandboxes), `cpu` and `memory`; then `GET /snapshots/{id}` every 2 seconds while it is `pending`, `building` or `pulling`. This is the API form of the SDK's `Image.from_dockerfile` and of the declarative builder (snapshots.md, declarative-builder.md). It needs nothing on this host but the API key: no registry and no registry credentials, and no build context, because the Dockerfile copies no file from this host (its one `COPY` is from a build stage), so nothing goes to Daytona's object storage. The build runs on Daytona, so this host needs no Docker for it either.
* **Idempotent.** The name is `cel-agent-` and the Dockerfile's sha256, the sha256 `cel update` labels the local image with (`cel.sandbox-base.sha256`). A push whose name exists reuses that snapshot (`reused: true`): it only reads and starts no build. `reused: true` can also mean the push waited for a build already in progress, one an earlier push started and stopped waiting for. A changed Dockerfile is a new name and a new build. A name is unique in the organization: a repeat create answers 409, and the push then reads the snapshot by its name, so the build request is safe to retry.
* **States.** Daytona's snapshot states are `pending`, `building`, `pulling`, `snapshotting`, `active`, `inactive`, `error`, `build_failed` and `removing` (`SnapshotState` in the OpenAPI document). `active` is used; `pending`, `building` and `pulling` are waited on. `inactive` is activated (`POST /snapshots/{id}/activate`) and then waited on: Daytona deactivates a snapshot unused for two weeks. Anything else - `build_failed`, `error`, `removing`, or a state not in that list - is refused at once, with the way to try again: delete it (`daytona-v0 snapshot delete <name>`, or in the dashboard), then push again.
* **Deadlines and retries** are the adapter's (above): each call ends by the provider deadline, and a 429 or 5xx is tried again. The wait for the build is bounded by `--timeout` (1800 seconds by default). Past it, the push exits 1 saying the snapshot is still building; Daytona goes on building it, and the next push waits for it.
* **A failed build** (`build_failed`) exits 1 with Daytona's `errorReason` and the way to try again: Daytona keeps a failed snapshot under its name, so delete it, then push again. Its build log is in the Daytona dashboard. A failed push changes nothing here.
* **Where the name is kept.** A push that ends `active` writes `~/.local/share/cel/sandbox/daytona-agent-image.json` (`name`, `id`, `sha256`, `pushed_at`). An agent create on Daytona (`--purpose agent`, the default) boots `--image` when given, else `CEL_SANDBOX_DAYTONA_IMAGE` when set, else that snapshot (the create's `snapshot`). With none of the three it is refused before anything is recorded, saying to run `cel sandbox image push --provider daytona`. A job (`--purpose job`, `dispatch`) keeps the platform's default snapshot unless `--image` or `CEL_SANDBOX_DAYTONA_IMAGE` names one. Until the next push, agents boot the snapshot pushed last, even when the Dockerfile has changed since.
* **Old snapshots stay.** Celestial deletes no Daytona snapshot. Each Dockerfile change leaves the previous one, counted against the organization's snapshot quota, until the owner deletes it.

How long a push takes and what it costs, from daytona.io's documents (read 2026-12-03):

* **Time.** daytona.io gives no figure for how long a build runs. Builds are shared by their Dockerfile and context: a snapshot whose Dockerfile was built before in the organization's region is active at once (apps/api, snapshot service). A reused push is a few reads.
* **Cost.** Billing lists no rate for building a snapshot, and billing.md names storage billing only for snapshots made from a sandbox. Storage, where it is billed, is USD 0.000108 a GiB-hour after the first 5 GiB (https://www.daytona.io/pricing): about USD 0.0001 an hour for this image, of about 1.1 GB.

### Model access on Daytona

A Daytona sandbox cannot be given a tunnel the host opens into it: daytona.io's SSH gateway answers no global request, so remote forwarding (`-R`) is refused (apps/ssh-gateway in github.com/daytonaio/daytona v0.190.0); preview URLs and `-L` only carry traffic from the host into the sandbox; and a VPN or the create's `outboundProxyUrl` would have the sandbox dial a host address. So the owner chose (2026-12-03) to publish the proxy on the box's Tailscale funnel, under a path, and give each sandbox that URL and its own capped token.

The funnel path is `https://<host>.<tailnet>.ts.net/cel-proxy`, going to `http://127.0.0.1:8318/cel-proxy`. Each sandbox gets that URL and its own capped token (`Authorization: Bearer celsbx_…`). Nothing else on the host is published by this.

#### The funnel path

The path is `sandbox.proxy_public_prefix` in the box config (default `/cel-proxy`; letters, digits, `/`, `-`, `_`, `.`). The public URL is `sandbox.proxy_public_url` (https, or plain http to loopback for a local test).

The funnel strips its mount before it forwards, then joins the rest to the target's own path. So the target keeps the prefix: `/cel-proxy/v1/messages` reaches the proxy as `/cel-proxy/v1/messages`. The proxy takes the prefix off before it checks the endpoint and before it forwards, so the gateway sees `/v1/messages`. `/cel-proxy` alone, or a lookalike such as `/cel-proxyX/v1/messages`, is not taken off, and is refused as any unknown path is. Local callers keep the plain paths. A prefix that cannot be read or is invalid stops the proxy from starting, with one line on stderr.

What the funnel sends on (read from Tailscale v1.104's source, `ipn/ipnlocal/serve.go`, https://github.com/tailscale/tailscale/blob/v1.104.5/ipn/ipnlocal/serve.go, and the docs at https://tailscale.com/docs/reference/tailscale-cli/funnel and https://tailscale.com/docs/features/tailscale-serve):

- It connects from this host, so the proxy's TCP peer is loopback, as it is for local callers.
- It sets `X-Forwarded-For` to the client's address, replacing any the client sent. It also sets `X-Forwarded-Host` (the funnel host), `X-Forwarded-Proto: https` and `Tailscale-Funnel-Request: ?1`.
- It removes any `Tailscale-User-*` identity headers the client sent and adds none: funnel traffic carries no Tailscale identity.
- The proxy never passes `X-Forwarded-*` or `Forwarded` on to the gateway.

#### Hardening

The path is on the internet, and the sandbox token is the only gate.

- A request with no token, an unknown or expired token, or the token of a sandbox that is not running gets `401` with one fixed body, `{"error":{"type":"cel_sandbox_proxy","message":"unauthorized"}}`. It does not say which check failed. The reason is written to `audit.jsonl` with the source address.
- Rate limits, counted per source address before any token is hashed or looked up:
  - 60 `401`s a minute for one source (`SOURCE_FAILS_PER_MIN`). After that the source gets `429` for the rest of the minute, a good token included.
  - 600 `401`s a minute for all sources together (`ALL_FAILS_PER_MIN`). After that only a source that showed a good token in the last 10 minutes (`AUTHED_KEEP_MIN`) is looked at; every other request gets `429`. During a flood, then, a sandbox that has not yet used its token is turned away for up to a minute; that is accepted, since the sandboxes already working keep going.
  - At most 4096 sources are tracked in each table (`SOURCES_MAX`), so memory stays bounded. An IPv6 source is counted by its /64.
- The source is the TCP peer. `X-Forwarded-For` is trusted only when the peer is loopback AND the request came by the public prefix. Only the funnel uses that path, and the funnel always sets the header. Then the header's last address is the source. Anywhere else the header is ignored, so a forged one buys no fresh budget.
- Other refusals speak only of the caller's own request and sandbox: a model not allowed, a cap reached, too many requests in flight. Gateway addresses and errors, and the proxy's own failures, go to stderr, not to the caller.
- A gateway error answer passes on as its status with a fixed body. A `400` (the request's own fault, such as a prompt too long, which an agent acts on) passes through whole. A gateway `401` or `403` refuses the proxy's key, not the caller's, so the caller sees `502`.
- The body, connection and time caps (see "The proxy") are unchanged.

#### Threat notes

- The proxy is reachable from the internet on that one path. Only a valid token gets past it.
- Anyone on this host can send a request with the prefix and a made-up `X-Forwarded-For`, and so spend a fresh per-source budget each time. The 600-a-minute cap for all sources still holds. Processes on this host are trusted no less than that.
- A leaked token is limited by its receipt: its models, request and token caps, and its expiry. Destroying the sandbox ends it at once.
- Remote sandboxes reach models only while this host and its funnel are up.
- Funnel is per port. Once it is on for port 443 of the host, every path served on that port is public. If that port serves something meant for the tailnet only, publish on `--https=8443` or `--https=10000` instead and put the port in the URL.

#### `cel sandbox expose print|status`

Neither changes anything.

`cel sandbox expose print` prints the commands to publish the path, the config lines, and how to undo it. The host comes from `sandbox.proxy_public_url`, else from `tailscale status --json`, else a placeholder:

```
tailscale funnel --bg --https=443 --set-path=/cel-proxy http://127.0.0.1:8318/cel-proxy
```

```yaml
sandbox:
  proxy_public_url: https://<host>.<tailnet>.ts.net/cel-proxy
```

To undo it, run `tailscale funnel --https=443 --set-path=/cel-proxy off` (that mount only) and remove `proxy_public_url`. If tailscale says access denied, run the command with `sudo`, or once `sudo tailscale set --operator=$USER`.

`cel sandbox expose status` reads `tailscale funnel status --json`. It reports whether the prefix is published, with funnel on, to `http://<proxy address><prefix>`. A mount to the proxy's root is reported as wrong: the proxy would get paths without the prefix and would not trust their `X-Forwarded-For`. It then sends an unauthenticated `POST <proxy_public_url>/v1/messages` (10 s, no redirects) and expects the proxy's `401`. It exits 0 only when both hold; otherwise it exits 1 with the reason. No tailscale is an answer, not a crash. Run from this host, the probe may reach the mount over the tailnet rather than the internet: it proves the mount and the proxy, not the funnel's public edge.

`CEL_TAILSCALE` names the tailscale binary (default: on `PATH`), `CEL_SANDBOX_CURL` the curl, and `CEL_SANDBOX_PROXY_ADDR` the proxy's address (default `127.0.0.1:8318`).

#### What a Daytona sandbox gets

With a model token, `cel sandbox create --provider daytona` needs `sandbox.proxy_public_url` and refuses without it. The sandbox's environment has `CEL_MODEL_BASE_URL`, its firewall allows that host alone (see "Network"), and `/cel/state/model.env` (0600) holds `ANTHROPIC_BASE_URL`, `ANTHROPIC_AUTH_TOKEN`, `OPENAI_BASE_URL` and `OPENAI_API_KEY` pointing at it. The token is put in as a file, never in Daytona's own environment settings. The host must be up, with the proxy running and the funnel published, for a remote agent to reach any model. An agent (`cel run … --sandbox daytona`) gets its terminal through `cel sandbox attach`, as on `local-docker`. It boots the agent snapshot, with its runtime, tmux and socat in it: the one `cel sandbox image push --provider daytona` built, unless `--image` or `CEL_SANDBOX_DAYTONA_IMAGE` names another (see "The agent image").

#### Planned replacement: a host-opened relay (not built yet)

The host opens the connection: an SSH session through Daytona's gateway (with a short-lived SSH token minted per sandbox) or a toolbox process stream runs `cel-agent` as a broker listening on the sandbox's `127.0.0.1:8318`, and every connection made to it there is carried back over host-opened links to the proxy. The proxy then never faces the internet, and the sandbox needs no address of the host at all. It waits because it makes `cel-agent` open a listener and carry model traffic, a protocol of its own between the host and `cel-agent` that has to be versioned, kept alive across drops and tested against Daytona's live gateway; the funnel path works with what exists today.

## Spend

* **Notices.** Each time month-to-date sandbox spend (the ledger, every provider) crosses another USD 50, the owner gets one notice in the inbox: `cel inbox send root … --kind escalation --from cel-sandbox`, in the box's first registered workspace (mail to root is read as an escalation, decision or blocker, never as status). Each notice is its own item, with a condition key of its own (`sandbox-spend-<month>-<USD>`, and `sandbox-spend-<month>-ceiling`), so a later one never rolls into an earlier one left unread. It says the total, the three largest spenders by owner and the one-step stop, `cel sandbox stop --all`. A jump across several steps is one notice. What was said is kept in `spend-notices.json` under a lock, so each crossing is said once however many processes book spend, and a notice that could not be sent is tried again at the next booking. Nothing else routine goes to the inbox.
* **The ceiling.** `sandbox.monthly_ceiling_usd` in `~/.local/share/cel/config.yaml`, USD 100 when unset. At or above it, a new sandbox of a paid provider (`create`, `dispatch`) and the resume of one are refused, saying the ceiling and where to change it; running sandboxes keep running, and the reaper treats them as always. Reaching it sends one notice of its own, in place of that step's (at the default: one notice at USD 50, then the ceiling notice at 100). A ceiling that cannot be read (an unreadable file, a value that is not a number) refuses every paid create.

## Workspaces

Sandboxes, paid ones included, are on for every workspace, client and assessment workspaces too (owner, 2026-12-03). A workspace turns them off in its `workspace.yaml`:

```yaml
sandbox:
  allowed: false            # no sandbox of any provider
```

or keeps only some providers, `sandbox: {providers: [local-docker]}`. `cel sandbox create` and `dispatch` refuse, before anything is recorded, a workspace that turned off the provider asked for, and one whose `sandbox:` block cannot be read (`lib/workspace.sh` `ws_sandbox_allows`). A sandbox with no workspace, or a workspace not in the registry, has no switch to turn.

## The two units

Both are installed unit files in `~/.config/systemd/user/`, written and started by `cel setup` and `cel update`, with `Restart=always`, a memory limit and a systemd watchdog. Each reads only its own key file under `~/.local/share/cel/sandbox/keys/`.

| Unit | Runs | Holds |
|---|---|---|
| `cel-sandbox-lifecycle` | the reaper, every 5 minutes (`CEL_SANDBOX_REAP_SECS`), and the mail relays, one per running agent sandbox (`CEL_SANDBOX_RELAY_SECS`, 5 seconds) | the provider keys (`lifecycle.env`; none are needed for `local-docker`). It accepts no inbound connections. |
| `cel-sandbox-proxy` | the model proxy on `127.0.0.1:8318` (`CEL_SANDBOX_PROXY_ADDR`; any non-loopback address is refused) and on the socket sandboxes reach it by, `~/.local/share/cel/sandbox/proxy/proxy.sock` (`CEL_SANDBOX_PROXY_SOCKET`) | the gateway key alone (`proxy.env`, 0600, rewritten by every `cel update` and by `cel gateway rotate-key --finish`; a running proxy is restarted when it changes). |

### The proxy

A request carries `Authorization: Bearer <sandbox token>`. The proxy finds the receipt by the token's hash (compared in constant time) before it reads any body, and forwards only POSTs to the model endpoints (`/v1/chat/completions`, `/v1/completions`, `/v1/messages`, `/v1/messages/count_tokens`, `/v1/responses`, `/v1/embeddings`), under the public prefix too (see "Model access on Daytona"). No token, an unknown or expired one, or one whose sandbox is not running gets the same `401`, with per-source and global rate limits. It then reads the body (at most 6 MiB, within 30 s) and refuses unless the requested `model` is on its allowlist, the request cap is not reached, and the token cap holds this request's reservation - its maximum output tokens (4096 when it names none) plus an estimate of its input - on top of the tokens used and held by requests in flight. It serves 8 connections at once, at most 4 for any one sandbox (a fifth is refused with 429), and parses two bodies at a time; with its response buffers bounded too, the worst case is 188 MiB, under three quarters of the unit's 256 MiB limit (the sum is in `cel-proxy`'s source, checked when it is built).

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
