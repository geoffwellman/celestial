# Settings

Where a setting lives, what reads it and what happens when it is wrong. Most
keys are documented on the page for their feature (the links in each section);
this page holds the ones that had no home, the names that do nothing, and the
old names still read. `cel doctor` names every key on the dead and legacy lists
below, with the line to delete or the rename to make.

Files: the box config is `~/.local/share/cel/config.yaml` (its keys are
written `box.key` here); a workspace's committed contract is `workspace.yaml`
and its per-login overlay is `workspace.local.yaml`. An env var named in a row
overrides the file for one process; the file is read when the value is read.

## Keys with no other home

| Key | Default | Read by | What it does |
|---|---|---|---|
| `box.min_available_mb` | 3072 | `boxguard_min_avail_mb` (`lib/boxguard.sh`) | Free memory, in MB, below which admissions refuse. Env `CEL_BOX_MIN_AVAIL_MB`. |
| `box.warn_available_mb` | 5120 | `boxguard_warn_avail_mb` (`lib/boxguard.sh`) | Free memory, in MB, at which the memory line warns. Env `CEL_BOX_WARN_AVAIL_MB`. |
| `box.max_swap_pct` | 80 | `boxguard_max_swap_pct` (`lib/boxguard.sh`) | Swap use, in percent, above which admissions refuse. Env `CEL_BOX_MAX_SWAP_PCT`. |
| `box.psi_some_pct` | 10 | `boxguard_psi_some_pct` (`lib/boxguard.sh`) | Memory pressure-stall "some" share, in percent, that counts as pressure. Env `CEL_BOX_PSI_SOME_PCT`. |
| `box.psi_full_pct` | 10 | `boxguard_psi_full_pct` (`lib/boxguard.sh`) | Memory pressure-stall "full" share, in percent, that counts as pressure. Env `CEL_BOX_PSI_FULL_PCT`. |
| `fleet.cache_secs` | 30 | `_fleet_cache_secs` (`lib/fleet.sh`); the steward's warm step (`rust/crates/cel-steward`) | Seconds a fleet listing stays fresh before a refill starts in the background. Env `CEL_FLEET_CACHE_SECS` wins. |
| `gateway.omp_exclude` | none (omp's pool is refused without it) | `_gateway_omp_exclusions` (`lib/gateway.sh`) | Comma or space separated account addresses that omp must never be served by. Lower-cased, never printed. Required before `cel gateway omp-scope` will plan an omp pool. |
| `gateway.omp_include_all` | off | `_gateway_omp_include_all` (`lib/gateway.sh`) | The literal `true` lets an empty `gateway.omp_exclude` through, so every claude account joins omp's pool. Configured exclusions always win; any other value keeps the refusal. |
| `repos[].prefix_aliases` | none | `ws_repo_prefixes` (`lib/workspace.sh`) | Old ticket prefixes a repo still answers to after its tracker re-keyed. Branches cut under an old prefix keep their ticket instead of reading as unticketed. |
| workspace `tools:` (top level) | `[]` | `_ws_sync_one` (`lib/ws.sh`) | Commands the workspace expects on PATH. `cel ws sync` warns for each one that is missing; nothing is installed. |

## Seeing and changing settings (`cel settings`)

The dashboard's Settings screen (`⌘,`) is the one place that lists every key
cel reads, at the box, workspace, product, repo and pipeline level. It is a
view of `cel settings`; the screen reads and writes no file itself.

```
cel settings list [--json]                       # every key: value, default, source, reader, effect
cel settings set <key> <value> [--check] [--json]  # owner only: change a box setting that has a setter
cel settings unused [--json]                     # keys in live files that nothing reads
```

The list of keys is `lib/settings-registry.json`: one row per key, with its
scope, default, range, reader and how it is changed. A row says where its value
comes from: the committed `workspace.yaml`, this box's `workspace.local.yaml`,
the box config, a pipeline file, the environment, or the default. A key is
changed one of three ways: by `cel settings set` (a box config value with a
range or a list of choices, checked before anything is written), on its own
screen (the gateway pools on Accounts, the steps of a pipeline on Pipelines),
or by hand in the file it names. `cel settings set` refuses an agent, and
`--check` (which writes nothing) is open to everyone. A value is checked against what the key's reader takes (its range and
characters), and a rule that spans keys (a floor and its warning) against the box as it would be with the change;
`--assume key=number` lets a save judge several changes together, in either order. Secrets (provider keys,
`env.local`, a service's `health_auth` and `env`) are shown as set or not set,
never as a value, and cannot be set here. Each save appends a line to
`settings-audit.jsonl` beside the box config.

## Names that do nothing

`cel doctor` names each of these when it finds one, with the line to delete.
Nothing acts on the value, so setting one changes nothing.

| Where | Key | What to do |
|---|---|---|
| workspace | `review.runtime` | Remove it. Reviewers always run on pi, the runtime that delivers mail to an idle reviewer; `review.model` still applies. |
| workspace | `review.post` | Remove it. Retired: no agent posts a verdict to the forge. It is tolerated, so a leftover does not refuse a land. |
| workspace | `dash.port` | Remove it. The dashboard has one port: the box config's `dash.port`. |
| box | `classifier.provider`, `classifier.model` | Remove them. The ranker reads `classifier.router.provider` and `classifier.router.model`. |
| box | `classifier.router.min_confidence`, `console.router.min_confidence` | Remove them. The only threshold read is `triage.min_confidence` (default 0.6). |
| box | `gateway.broker_port` | Remove it. No reader. |
| box | `decide.bridge` | Remove it. The decide bridge's URL and token are the two files in its folder; a `decide.bridge` entry is ignored. |

Keys that look similar and are live: `classifier.router.provider`,
`classifier.router.model`, `classifier.router.key_env`, `classifier.key_env`,
`classifier.key` (the provider key), `triage.min_confidence`, and the
`services[].restart` hint, which the steward reads (`restart: auto` restarts a
service once before it is escalated; see [background services](background-services.md)).

The box key `checkpoint.explain_model` is live too: the chat model that writes
each risk check card's explanation (default `deepseek/deepseek-v4.1-flash`). It
is reached through the classifier's provider and key, not a key of its own. The
ranker's `classifier.router.model` stays a decision model and is not used for it.

## Legacy names still read, and when they stop

A legacy name is read for one release after its rename, with a warning from
`cel doctor` while it is in use. The release is `CEL_RENAMES_UNTIL`
(`lib/renames.sh`): **v0.7**. After v0.7 these names are no longer read.

| Legacy name | Current name | Read until | Notes |
|---|---|---|---|
| box `host:` section | box `box:` | v0.7 | `box:` wins where both set a key. |
| box `gateway.gateway_port` | box `gateway.port` | v0.7 | `gateway.port` wins where both set it. |
| workspace and local `worker_profiles:` | `profiles:` | v0.7 | `profiles:` wins a name both declare ([profiles](profiles.md)). |
| box `console:` section | box `classifier:` | the copy is removed at v0.7 | `cel update` copies the section to `classifier:` once and moves the provider key there, so the key is in one place. `console:` keeps its other keys for a rollback to code from before the rename; a rollback also needs the provider key set again under `console:`, because the key has moved. |

`cel doctor` warns on each legacy name it finds, and says the release.
