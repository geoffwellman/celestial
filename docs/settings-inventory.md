# Celestial settings inventory

Read-only inventory for the dashboard's settings screen. Nothing in the repo was changed.

**Values (revised for b104).** The screen's one jq program reads the files; a test runs cel's own reader for every row (`lib/settings-registry.json` `reader`) and fails when the two differ. Three meanings changed:
- A repo's `lead: true` (in a product that is the repo itself, undeclared) makes the product's lead row on. The row's source is the workspace file, the repo entry's `lead`.
- `worker_profiles:` counts as the workspace's profiles, so `profiles` reads set (source: workspace file), whichever spelling the file uses.
- `DAYTONA_API_KEY` is set when the environment or the lifecycle key file (`~/.local/share/cel/sandbox/keys/lifecycle.env`) holds a non-empty value, checked by `lib/daytona-keys.sh`. The value is never shown; the row's source is `env` when the environment holds it, `file` when only the key file does.

- **Source checkout:** `<plane checkout>`, HEAD `6c5360f`, read 2026-12-12.
- **Method:** each key is taken from the code that reads it (`cel_config_get`, the `_yqr` / `_wsy` / `ws_*` helpers, Rust `boxconfig::get` and the steward's `cel_config_get` asks, the pipeline checker's key lists). Docs were used only to cross-check.
- **Not inventoried:** the session cwd checkout `<another checkout>` is a different tree. It has readers this checkout lacks (`gc.reviewer_stop_minutes`, `gc.idle_stop_minutes`, `work.cache_secs`, `liveness.*`, `console.router.*` reads in `liveness.sh`). They are out of scope here. Plane-shipped manifests (`agents.yaml`, `externals.yaml`, `optional-plugins.yaml`, `vendored-skills.yaml`) are referenced only where a reader uses their defaults.
- **Secrets:** no value was printed. The Secret column says whether the key can hold a secret. Names only.
- **Reader column:** file:line in `<plane checkout>`, except Rust paths, which are under `rust/crates/`.

Legend.

- **Scope:** `box` (box config or host file), `workspace`, `local` (one login's `workspace.local.yaml`), `product`, `repo`.
- **Who:** `owner` means hand edit. `owner: cel X` means the owner runs that command. `agent: cel X` means an agent may run it. `refused` means `lib/guard.sh` blocks agents from writing it.
- **Restart / takes effect:** `read` means each call re-reads the file, no restart. `launch` means read when an agent or pane starts, so relaunch it. `tick` means the steward's next pass. `restart <svc>` means a long-running process reads it once at start. These are inferred from where each reader runs. No value was changed live to test them.

---

## 1. `<ws>/workspace.yaml` (committed; team contract)

Live example for names only: `~/ws/plane/workspace.yaml`.

### 1a. Identity, policy, tickets

| Key path | What it does | Type / allowed | Default | Scope | Who changes it, how | Restart / takes effect | Secret | Reader |
|---|---|---|---|---|---|---|---|---|
| `name` | Workspace name: registry key, mailbox prefix, policy text | word | none (`cel ws new` takes it) | workspace | owner commits; `cel ws new` writes it | read; policy text at launch | no | `lib/workspace.sh:27` |
| `kind` | Free label printed in the policy block | text | `personal` (prompt in `cel ws new`), else "unset" | workspace | owner commits; `cel ws new --kind` | read; launch | no | `lib/workspace.sh:28`; `lib/ws.sh:157` |
| `org` | Org or owner name that `cel ws push` creates the remote under | text | none (push refuses without it) | workspace | owner; `cel ws new --org` | per call | no | `lib/workspace.sh:29`; `lib/ws.sh:327-328` |
| `github.user` | gh account this workspace acts as, per process (GH_TOKEN), never a global switch | gh login | none = box default gh account | workspace | owner commits | per gh call | no | `lib/workspace.sh:249`, `281-293` |
| `github.ssh_host` | `~/.ssh/config` alias used for git on GitHub repos | ssh Host alias | none | workspace | owner commits | per git call | no | `lib/workspace.sh:250`, `319-325` |
| `policy.merge` | Who lands PRs: `self` means the product agent lands via `cel pr land`; anything else means humans only | `self` / `humans-only` | `humans-only` (any value but `self` renders as humans-only) | workspace | owner commits; `cel ws new` prompt | read at land; policy text at launch | no | `lib/workspace.sh:64`, `826-830`; `lib/run.sh:1270`; `lib/solo.sh:307` |
| `policy.pr` | Whether work goes through a PR. A repo's own `pr:` wins | `required` / `none` | `required` | workspace | owner commits | per PR; launch | no | `lib/workspace.sh:160-167`, `832-836` |
| `policy.pr_open` | Whether PRs open as drafts | `ready` / `draft` (anything but `ready` is draft) | `draft` | workspace | owner commits | per PR open | no | `lib/workspace.sh:831-836`; `lib/forge.sh:188` |
| `tickets.system` | Ticket system the policy block describes. `linear` adds the Linear rules | `none` / `linear` / other word | unset (`cel ws new` writes `none`) | workspace | owner commits; `cel ws new` | launch | no | `lib/workspace.sh:63`, `809`, `819-825`; `lib/ws.sh:175`, `285` |
| `tickets.adhoc` | Ref shape for throwaway work | text | `AH-<yymmdd>` in the policy block | workspace | owner commits | launch | no | `lib/workspace.sh:820`; `lib/ws.sh:175` |
| `tickets.trigger_state` | Linear state that means "build this" on the dashboard board | a Linear state name | none in this checkout | workspace | owner commits | per dashboard read | no | `lib/dash.sh:63` (only reader here) |

### 1b. Layout, runtime, env, sandbox, skills, people

| Key path | What it does | Type / allowed | Default | Scope | Who changes it, how | Restart / takes effect | Secret | Reader |
|---|---|---|---|---|---|---|---|---|
| `layout.orchestrators` | Default orchestrator mode for products that set none | `auto` / `manual` / `none` | `manual` | workspace | owner commits | `cel ws up` / steward tick | no | `lib/workspace.sh:45`, `50-53`, `637-657` |
| `layout.panes[]` | Panes `cel ws up` opens, in file order | list of `{label, cwd, cmd}`; `cwd` defaults to `.` | none | workspace | owner commits | next `cel ws up` | no | `lib/workspace.sh:58-62` |
| `runtime.orchestrator` | Agent CLI for product orchestrators (doctor checks this role) | runtime name from agents.yaml: `claude`, `omp`, `pi`, `codex`, `opencode`, `agy` | `claude` | workspace | owner commits | launch | no | `lib/workspace.sh:67-71`; `lib/run.sh:3906`, `5298`; `lib/doctor.sh:685` |
| `thinking` | Default reasoning level for every launch in the workspace | `off` … `max` (each runtime clamps to its ladder) | `high` (agents.yaml `defaults.thinking`) | workspace | owner commits | launch | no | `lib/profiles.sh:99-103`; `lib/manifest.sh:130-131` |
| `session_backend` | Where agents run: herdr panes or Rex sessions | `herdr` / `rex`; env `CEL_SESSION_BACKEND` overrides | `herdr` | workspace | owner commits | next agent start | no | `lib/run.sh:3840-3842` |
| `skill_sets` | Vendored skill sets linked into this workspace's agents | list of set names from vendored-skills.yaml | none (no skills linked) | workspace | owner commits | `cel ws sync` or launch | no | `lib/workspace.sh:933-987` (read at `957`) |
| `sandbox.allowed` | Turns sandboxes off for this workspace when false | bool | true (sandboxes on) | workspace | owner commits | next `cel sandbox create` | no | `lib/workspace.sh:117-136` |
| `sandbox.providers` | Limits sandboxes to these providers | list of `local-docker` / `daytona` | all providers | workspace | owner commits | next sandbox create | no | `lib/workspace.sh:117-136`; `rust/crates/cel-pipeline/src/check.rs:21` |
| `env` | Env vars exported into every shell and agent launched in this workspace. `cel ws env` prints them | map `NAME: text`; names must be shell identifiers | `{}` | workspace | owner commits; per-box overrides in local `env:` | next shell or launch | no by design. Values are printed by `cel ws env`, so secrets go in `env.local` | `lib/workspace.sh:74-104`; `lib/yaml.sh:153`; `lib/ws.sh:302-310` |
| `people[]` | Team members: `id`, `login`, `roles`, `products` | list of `{id, login, roles[], products: {<product>: [roles]}}`. Roles: `owner`, `product-lead`, `qa`, `design`, `release`, `approver` | none | workspace | owner commits | per call | no (personal identifiers) | `lib/workspace.sh:683-718`, role list `696` |

### 1c. Review (workspace-wide)

| Key path | What it does | Type / allowed | Default | Scope | Who changes it, how | Restart / takes effect | Secret | Reader |
|---|---|---|---|---|---|---|---|---|
| `review.model` | Model for reviewer panes (pi) | model id | runtime default | workspace | owner commits | next reviewer start | no | `lib/workspace.sh:840`; `lib/run.sh:4357` |
| `review.thinking` | Thinking level for reviewer panes | level | workspace `thinking` | workspace | owner commits | next reviewer start | no | `lib/run.sh:4358` |
| `review.pool` | Gateway pool reviewers bill to, once pools are applied. For a workspace with no pool of its own; on one that `gateway.workspace_pools` maps, another pool than the mapped one is refused and no reviewer starts | pool name | the workspace's mapped pool, else `gateway.default_pool` | workspace | owner commits | next launch after `cel gateway pools --apply` | no | `lib/run.sh:4495`; `lib/gateway.sh:1382` |
| `review.overflow` | Overflow pool for reviewers | pool name | none | workspace | owner commits | next launch after pools applied | no | `lib/run.sh:4495`; `lib/gateway.sh:1383` |
| `review.extra[]` | Extra reviewers or QA agents a PR must have when its files match `paths` | list of `{kind: review / qa, focus: word, paths: [glob]}` | none | workspace | owner commits (policy: never from the local file) | per PR (`review_extra_required`) | no | `lib/review-policy.sh:150-151`, `157-195`, `224-231` |
| `review.runtime` | **Ignored.** Reviewers always run on pi; a value only produces a warning | (any) | n/a | workspace | n/a | n/a | no | `lib/run.sh:4156-4176` (warns) |
| `review.post` | **Retired.** Tolerated so a leftover does not refuse every land; doctor warns | (any) | n/a | workspace | n/a | n/a | no | `lib/review-policy.sh:147-149` |

### 1d. Backlog and checkpoint (workspace-level defaults)

| Key path | What it does | Type / allowed | Default | Scope | Who changes it, how | Restart / takes effect | Secret | Reader |
|---|---|---|---|---|---|---|---|---|
| `backlog.backend` | Workspace default backlog backend. A product's own `backlog.backend` wins | `file` (the only backend this cel has) | `file` | workspace | owner commits | per backlog call | no | `lib/backlog.sh:102-121`; list `lib/backlog.sh:85` |
| `backlog.archive_after_days` | Default age before a done item moves to `backlog.archive.yaml` | whole number 1-3650 | 7 | workspace | owner commits | per archive, accept or drop | no | `lib/backlog.sh:136-154` |

### 1e. Repos (scope: repo; one entry per repo under `repos:`)

| Key path | What it does | Type / allowed | Default | Scope | Who changes it, how | Restart / takes effect | Secret | Reader |
|---|---|---|---|---|---|---|---|---|
| `repos[].name` | Repo folder name, and the key every per-repo setting matches | word, unique in `repos` | required | repo | owner commits | per call | no | `lib/workspace.sh:149-154` |
| `repos[].url` | Remote: the repo's identity. Falls back to the checkout's origin | `git@host:owner/name`, `ssh://…` or `https://…` | origin of the checkout | repo | owner commits | per call | no | `lib/workspace.sh:228-236`, `351-420` |
| `repos[].forge` | Which forge serves the repo when the url does not say | `github` / `forgejo` | inferred from url | repo | owner commits | per call | no | `lib/workspace.sh:361-375` |
| `repos[].host` | Web and API host for a Forgejo repo whose url host is an ssh alias. `http://` only when declared | hostname, `https://…` or `http://…` | url host | repo | owner commits | per call | no | `lib/workspace.sh:362`, `392-415` |
| `repos[].prefix` | Branch ticket prefix, as `<PREFIX>-<n>-slug` | word | none | repo | owner commits | per call; launch | no | `lib/workspace.sh:144-147`, `878` |
| `repos[].prefix_aliases[]` | Old prefixes still honoured after a Linear re-key | list of words | none | repo | owner commits | per call | no | `lib/workspace.sh:138-147` |
| `repos[].pr` | Overrides `policy.pr` for this repo | `required` / `none` | `policy.pr` | repo | owner commits | per PR | no | `lib/workspace.sh:160-167`, `870-871` |
| `repos[].linear_team` | Linear team the repo's tickets live in | team key | none | repo | owner commits | per call | no | `lib/workspace.sh:868`; `lib/dash.sh:60` |
| `repos[].gate` | The repo's gate command, run by solo land | shell command text | none | repo | owner commits | per land | no | `lib/solo.sh:793`; `lib/doctor.sh:630`; `lib/workspace.sh:878` |
| `repos[].release` | How the repo releases: `workflow`, `input`, `accepts`, `tag`, `version_file`, `changelog` | map. `accepts` is `[major, minor, patch]` or `semver`; `tag` like `v{version}`; `changelog` a fragment dir | none (repo not releasable) | repo | owner commits | per `cel release` | no | `lib/workspace.sh:450-462`; `lib/release.sh:58-152` |
| `repos[].seed[]` | Gitignored files a new worktree needs: a string links, `{path, copy: true}` copies | list of path strings or `{path, copy}` | none | repo | owner commits | per worktree create | no | `lib/workspace.sh:476-482` |
| `repos[].preview` | How to run the repo from a worktree: `cmd`, `env` (may use `{port}`), `url`, `setup`, `seed`, `pages`; any other key is refused by name | map `{cmd, env: {K: V}, url}` | none | repo | owner commits | per `cel serve preview` | no | `lib/workspace.sh:494-503` |
| `repos[].lane` | Solo lane that owns this repo's PRs instead of the product agent | lane word (`cel agent start solo --lane`) | none (product agent owns PRs) | repo | owner commits | per call; steward tick | no | `lib/workspace.sh:550-568` |
| `repos[].pr_authors[]` | Extra forge logins whose PRs the solo product treats as its own. GitHub Apps are `app/<name>` | list of logins | none | repo | owner commits | per call | no | `lib/workspace.sh:584-588` |
| `repos[].read_only` | The workspace only reads this repo: cel clones, fetches and reads it, but no agent writes to it (no push, PR, comment, ready, close, land or forge API write) and the dashboard lists none of its PRs, calls or cards. Anything but `true` or `false` counts as read-only, and `cel doctor` says so | `true` / `false` | `false` | repo | owner commits | per call | no | `lib/workspace.sh:162-182`; `lib/doctor.sh` (`doctor_repo_read_only_lines`); `lib/guard.sh` (`_guard_read_only_write`); `lib/dash.sh:57`; `tools/dash/v2.mjs` |
| `repos[].owns_paths[]` | Folder globs the repo's owner runs; serve reports them | glob list; `~` and relative allowed | none | repo | owner commits | per serve scan | no | `lib/workspace.sh:599-603`; `lib/doctor.sh:394` |
| `repos[].mode` | Build mode of an implicit product (one with no `products:` entry) | `solo` (the only accepted value) | `solo` | repo | `cel mode` (agent or owner); owner hand edit | launch | no | `lib/workspace.sh:673-681`; `lib/mode.sh:69` |
| `repos[].home` | People id whose login runs this implicit product | people id | none (any login) | repo | owner commits | launch | no | `lib/workspace.sh:724-748` |
| `repos[].lead` | Opt in to a product lead agent (implicit product). The product's own `products[].lead` row reads on from this entry when the product is not declared | `true` / `false` | `false` | repo | owner commits | next `cel ws up` or launch | no | `lib/workspace.sh:757-762` |
| `repos[].role_profiles` | Role to profile binding for an implicit product | map `role: profile` | workspace `role_profiles` | repo | owner commits; local overlay may set | launch | no | `lib/profiles.sh:78-80`; `lib/yaml.sh:168-170` |
| `repos[].review.extra[]` | Repo-level extra reviewers; same shape as `review.extra` | list of `{kind, focus, paths}` | none | repo | owner commits | per PR | no | `lib/review-policy.sh:151`, `157-195` |

### 1f. Products (scope: product; one entry per product under `products:`)

| Key path | What it does | Type / allowed | Default | Scope | Who changes it, how | Restart / takes effect | Secret | Reader |
|---|---|---|---|---|---|---|---|---|
| `products[].name` | Product name. Its orchestrator is `<name>-orch` | word | none (implicit products need none) | product | owner commits | launch | no | `lib/workspace.sh:514-518`, `605-614` |
| `products[].repos[]` | Repos the product covers. A repo in two products: first wins | list of repo names | none | product | owner commits | per call | no | `lib/workspace.sh:521-533` |
| `products[].orchestrator` | Whether the product agent runs: `auto` starts it, `manual` and `none` keep it off. `none` cannot be overruled | `auto` / `manual` / `none` | `layout.orchestrators`, else `manual` | product | owner commits; local file may set `manual` only | `cel ws up` or steward tick | no | `lib/workspace.sh:637-663`; `lib/yaml.sh:162-167` |
| `products[].mode` | Build mode | `solo` (only accepted value; others refused at launch) | `solo` | product | `cel mode <product> solo` (agent or owner) | launch | no | `lib/workspace.sh:673-681`; `lib/mode.sh:69` |
| `products[].home` | People id whose login runs this product | people id | none (any login) | product | owner commits | launch | no | `lib/workspace.sh:724-748` |
| `products[].lead` | Opt in to the product's lead agent (`<product>-lead`) | `true` / `false` | `false` | product | owner commits | next `cel ws up` or launch | no | `lib/workspace.sh:757-762` |
| `products[].role_profiles` | Role to profile binding for this product. Beats the workspace's `role_profiles` | map `role: profile` | workspace `role_profiles` | product | owner commits; local overlay may set | launch | no | `lib/profiles.sh:75-86`; `lib/yaml.sh:154-160` |
| `products[].backlog.backend` | Where this product's backlog lives | `file` | workspace `backlog.backend`, else `file` | product | owner commits | per backlog call | no | `lib/backlog.sh:102-121` |
| `products[].backlog.archive_after_days` | Done items older than N days move to `backlog.archive.yaml` | whole number 1-3650 | workspace value, else 7 | product | owner commits | per archive, accept or drop | no | `lib/backlog.sh:136-154` |
| `products[].checkpoint` | Overlay for the risk checkpoint: extra sensitive, test, UI, partner and personal-field paths, plus per-case globs. No overlay means the product cannot leave record-only | map of `sensitive[]`, `tests[]`, `ui[]`, `partners[]`, `personal_fields[]` (globs), `cases: {<case id>: [globs]}`. Case ids are in `tools/checkpoint/checkpoint.py:378-466` | none | product | owner commits | per land checkpoint call | no | `lib/checkpoint.sh:148-162`; `tools/checkpoint/checkpoint.py:772-787` |

### 1g. Profiles (workspace-level; `worker_profiles` is the old name)

| Key path | What it does | Type / allowed | Default | Scope | Who changes it, how | Restart / takes effect | Secret | Reader |
|---|---|---|---|---|---|---|---|---|
| `profiles.<name>` | A named launch profile: a (runtime, model, thinking) triple, used by role binding or `--profile` | map of profile keys (below) | none | workspace (local overlay can add or replace whole) | owner commits | launch | no | `lib/profiles.sh:44`, `88-93`, `167-226`; `lib/yaml.sh:95-98`, `149` |
| `worker_profiles.<name>` | **Legacy** name, read for one release. `profiles:` wins a name both declare | as `profiles` | none | workspace | owner commits | launch | no | `lib/yaml.sh:95-98` |
| `profiles.<name>.runtime` | Which agent CLI the profile runs | agent name from agents.yaml | the calling role's runtime | workspace | owner commits | launch | no | `lib/profiles.sh:182-183` |
| `profiles.<name>.model` | Model id, bare or `provider/model` | text | runtime default | workspace | owner commits | launch | no | `lib/profiles.sh:191` |
| `profiles.<name>.via` | Route through the box gateway | `gateway` (the only value) | direct, via the runtime's own sign-in | workspace | owner commits | launch | no | `lib/profiles.sh:192-194`, `270-333` |
| `profiles.<name>.fallback` | Same model reached another way, used only when the primary provider has no key on this box | `provider/model` | none | workspace | owner commits | launch | no | `lib/profiles.sh:197-209` |
| `profiles.<name>.thinking` | Thinking level for this profile | level | workspace `thinking` | workspace | owner commits | launch | no | `lib/profiles.sh:211-212`, `273` |
| `profiles.<name>.pool` | Gateway pool this profile bills, once pools are applied | pool name | `gateway.workspace_pools` or box default | workspace | owner commits | launch | no | `lib/profiles.sh:175-177`; `lib/gateway.sh:1378` |
| `profiles.<name>.overflow` | Overflow pool, once pools are applied | pool name | none | workspace | owner commits | launch | no | `lib/profiles.sh:176-177` |
| `profiles.<name>.isolated` | Use this workspace's own credential cache | `true` | off | workspace | owner commits | launch | no | `lib/profiles.sh:217-218` |
| `profiles.<name>.tools` | Pi tool changes: `+name` adds, `-name` removes. Bare names refused | list or comma string of `+x` / `-x` | runtime defaults | workspace | owner commits | launch | no | `lib/profiles.sh:238-257` |
| `profiles.<name>.for` | Free-text note, shown by `cel profiles` only | text | none | workspace | owner commits | `cel profiles` | no | `lib/profiles.sh:658-659` |
| `role_profiles.<role>` | Profile a role launches on without `--profile`. Roles: `orchestrator`, `solo`, `lead`, `reviewer`, `qa`, `direct` | role to profile name | none (runtime plus default thinking) | workspace (local overlay may override) | owner commits | launch | no | `lib/profiles.sh:53-55`, `668`; `lib/yaml.sh:143` |

### 1h. Services (scope: workspace; `services:` list)

| Key path | What it does | Type / allowed | Default | Scope | Who changes it, how | Restart / takes effect | Secret | Reader |
|---|---|---|---|---|---|---|---|---|
| `services[].name` | Service name for `cel services` | word | none | workspace | owner commits | per call | no | `lib/services.sh:232-236` |
| `services[].url` | Where it listens. A service with a url and no `cmd` is observe-only | URL | none | workspace | owner commits | per call | no | `lib/services.sh:232-236` |
| `services[].cmd` | Command `cel services start` runs | shell command text | none (observe-only) | workspace | owner commits | per start | no by design. Keep tokens out | `lib/services.sh:449-463`, `521-522` |
| `services[].cwd` | Directory it runs in | path | `$HOME` | workspace | owner commits | per start | no | `lib/services.sh:232-236`, `462-463` |
| `services[].health` | Path or URL probed for health | path or URL | none | workspace | owner commits | per call | no | `lib/services.sh:267-275` |
| `services[].health_auth` | Auth for the health probe: `bearer <value>` or `bearer $(cmd)` | text, may be a command substitution | none | workspace | owner commits | per call | **yes-capable**: may hold a token or a `$(cmd)` that yields one | `lib/services.sh:156`, `270` |
| `services[].restart` | Restart hint, read into the declaration but never used | text | none | workspace | owner commits | n/a | no | read at `lib/services.sh:64`, `235`; no consumer, see section 9 |
| `services[].env` | Env for the service process | map `NAME: text` | `{}` | workspace | owner commits | per start | **yes-capable**: secrets belong in `env.local` | `lib/services.sh:232-236`, `521-522` |

---

## 2. `<ws>/workspace.local.yaml` (one login's overlay; gitignored)

The template is `lib/ws.sh:110-133`. The allowed top-level keys are `_WS_LOCAL_KEYS` (`lib/yaml.sh:94`): `role_profiles profiles worker_profiles env products repos me`. Anything else is ignored, and doctor names it (`lib/doctor.sh:339`). Agents are refused writes to this file (`lib/guard.sh:1657`, "ask the owner").

| Key path | What it does | Type / allowed | Default | Scope | Who changes it, how | Restart / takes effect | Secret | Reader |
|---|---|---|---|---|---|---|---|---|
| `me` | Which person this login is. Only this file's `me:` counts. A committed `me:` is ignored | people id | none | local | owner, hand edit | launch; `cel doctor` | no | `lib/workspace.sh:700-708`; `lib/yaml.sh:173` |
| `role_profiles` | Workspace-level role binding override, role by role | map `role: profile` | none | local | owner, hand edit | launch | no | `lib/yaml.sh:143`; `lib/profiles.sh:675` |
| `profiles` (or `worker_profiles`) | Adds a profile, or replaces a same-named one whole | map | none | local | owner, hand edit | launch | no | `lib/yaml.sh:149` |
| `env` | Per-box env keys, overriding workspace `env:` by name | map `NAME: text` | none | local | owner, hand edit | next launch or shell | no | `lib/yaml.sh:153`; `lib/workspace.sh:74-75` |
| `products[].role_profiles` | Per-product role binding | map | none | local | owner, hand edit | launch | no | `lib/yaml.sh:154-160` |
| `products[].orchestrator` | Turns this box's product agent off. Only `manual` is honoured; a local `auto` is dropped | `manual` | none | local | owner, hand edit | `cel ws up` or steward tick | no | `lib/yaml.sh:162-167`; `lib/workspace.sh:637-657` (`655`) |
| `repos[].role_profiles` | Per-repo role binding. Only this key is read inside a repo entry | map | none | local | owner, hand edit | launch | no | `lib/yaml.sh:168-170` |

---

## 3. Box config: `~/.local/share/cel/config.yaml`

Path is `cel_config_file` (`lib/config.sh:12`): `$CEL_CONFIG_FILE`, else `$XDG_DATA_HOME/cel/config.yaml`. The file is 0600 because it can hold a provider key. Core is refused box-configuration writes: box configuration is the owner's, or the celestial product agent's (`lib/guard.sh:2716`). Env-first keys check the matching env var before the file; that is noted per row.

### 3a. Box thresholds, build, budget, dash, update, fleet

| Key path | What it does | Type / allowed | Default | Scope | Who changes it, how | Restart / takes effect | Secret | Reader |
|---|---|---|---|---|---|---|---|---|
| `box.min_available_mb` | Free-memory floor below which admissions refuse | whole MB | 3072 | box | owner, hand edit. Env `CEL_BOX_MIN_AVAIL_MB` first | read per check | no | `lib/boxguard.sh:33-39`, `42` |
| `box.max_swap_pct` | Swap percent above which admissions refuse | 0-100 | 80 | box | owner, hand edit. Env `CEL_BOX_MAX_SWAP_PCT` | read per check | no | `lib/boxguard.sh:43` |
| `box.warn_available_mb` | Free-memory level that warns | whole MB | 5120 | box | owner, hand edit. Env `CEL_BOX_WARN_AVAIL_MB` | read per check | no | `lib/boxguard.sh:44` |
| `box.psi_some_pct` | Pressure-stall "some" threshold | percent | 10 | box | owner, hand edit. Env `CEL_BOX_PSI_SOME_PCT` | read per check | no | `lib/boxguard.sh:81` |
| `box.psi_full_pct` | Pressure-stall "full" threshold | percent | 10 | box | owner, hand edit. Env `CEL_BOX_PSI_FULL_PCT` | read per check | no | `lib/boxguard.sh:82` |
| `box.offload_available_mb` | Free-memory floor the offload check requires | whole MB | 4096 | box | owner, hand edit. Env `CEL_BOX_OFFLOAD_AVAIL_MB` | read per call | no | `lib/offload.sh:35` |
| `host.*` | **Legacy** name for the `box:` section. Still read until `CEL_RENAMES_UNTIL`; `box:` wins where both set a key | as `box:` | as `box:` | box | owner renames it to `box:` | read per check | no | `lib/boxguard.sh:37`; `lib/doctor.sh:306-313` |
| `build.slots` | How many build slots run at once | whole number | 1 | box | owner, hand edit. Env `CEL_BUILD_SLOTS` | read per call | no | `lib/boxguard.sh:45` |
| `budget.max_live_agents` | Cap on live agents, box-wide | whole number | 8 | box | owner, hand edit. Env `CEL_BUDGET_MAX_LIVE_AGENTS` | read per admission | no | `lib/budget.sh:33` |
| `budget.max_team_members` | Cap on team members, box-wide | whole number | 4 | box | owner, hand edit. Env `CEL_BUDGET_MAX_TEAM_MEMBERS` | read per admission | no | `lib/budget.sh:34`; `lib/team.sh:603` |
| `dash.port` | Dashboard port. The one port; a workspace's `dash.port` is ignored | whole number | 7770 | box | owner, hand edit; `cel dash --port N` for one start only (not saved) | restart the dashboard (`cel dash --restart`) | no | `lib/dash.sh:20-25`; `lib/dash.sh:17` |
| `dash.host` | Address the dashboard binds. Empty means the tailnet address, else loopback | IP or hostname | tailnet address, else `127.0.0.1` | box | owner, hand edit; `cel dash --host H` for one start | restart the dashboard; the steward reads it each tick | no | `lib/dash.sh:45-50`; `lib/steward.sh:486` (in this checkout) |
| `update.channel` | Stream the box follows: `main` (commits) or `release` (newest tag) | `main` / `release` (any other value is `release`) | `release` | box | `cel update --channel main` or `release`; owner, hand edit | next `cel update` | no | `lib/update.sh:248-252` (reader), `254-262` (setter); `lib/doctor.sh:1272`; `rust/crates/cel-steward/src/steps/small.rs:278` |
| `update.hold` | Agents pinned so `cel update` leaves them alone. Comma or space separated. Env `CEL_UPDATE_HOLD` adds to it | agent names | none | box | owner, hand edit (no setter command) | next `cel update` | no | `lib/update.sh:427-432` |
| `fleet.cache_secs` | How long the fleet listing's cache is fresh. Env `CEL_FLEET_CACHE_SECS` first | whole seconds | 30 | box | owner, hand edit | per `cel fleet` call | no | `lib/fleet.sh:336-346` (reader at `341`); `rust/crates/cel-steward/src/steps/small.rs:426` |

### 3b. Gateway (CLIProxyAPI) and pools

| Key path | What it does | Type / allowed | Default | Scope | Who changes it, how | Restart / takes effect | Secret | Reader |
|---|---|---|---|---|---|---|---|---|
| `gateway.port` | Port the model gateway listens on | whole number | 8317 | box | `cel gateway install` writes it; owner | restart the gateway | no | `lib/gateway.sh:31`, `51-55`; written at `lib/gateway.sh:2165` (in `_gateway_install`, `2153`) |
| `gateway.gateway_port` | **Legacy** port key, still read so an old box keeps its port | whole number | n/a | box | owner | restart the gateway | no | `lib/gateway.sh:52-53`, `64` |
| `gateway.door_port` | Port of the pool door in front of the gateway, once pools are applied | whole number | 8319 | box | owner, hand edit | next gateway or door start | no | `lib/gateway.sh:1467-1468`; `rust/crates/cel-gateway-door/src/lib.rs` (`--port`) |
| `gateway.pools` | Named pools: each a list of account ids (`accounts`). Account ids are identifiers, not credentials | map `name: {accounts: [id]}`; `cel gateway pools set` takes a bare list | none (every claude account serves every request) | box | owner: `cel gateway pools set` (saves are owner-only; agents may check or dry-run, `lib/gateway.sh:1851-1853`); dashboard Accounts screen | next launch after `cel gateway pools --apply` | no (identifiers) | `lib/gateway.sh:1265`; also `lib/gateway.sh:318`, `1584`, `2203`; `lib/quota.sh:1332` |
| `gateway.default_pool` | Pool a launch takes when its workspace is not on the map and its profile names no pool | pool name | none | box | `cel gateway pools set` or Accounts screen | next launch after apply | no | `lib/gateway.sh:1266`, `1607-1608` |
| `gateway.default_overflow` | Overflow pool when no profile names one | pool name | none | box | `cel gateway pools set` or Accounts screen | next launch after apply | no | `lib/gateway.sh:1267`, `1607` |
| `gateway.workspace_pools` | Map of workspace name to pool; that workspace never overflows | map `workspace: pool` | none | box | `cel gateway pools set` or Accounts screen | next launch after apply | no | `lib/gateway.sh:1268`, `1598-1604` |
| `gateway.omp_exclude` | Identities omp must never be served by. Fails closed with no exclusion | comma or space separated address list | none (refused without it) | box | owner, hand edit (no setter) | next `cel gateway` omp-scope plan | no by value; personal addresses are never printed by design | `lib/gateway.sh:1000-1004`, `1021-1023` |
| `gateway.omp_include_all` | Owner opt-in to an empty exclusion list (every claude account joins omp's pool) | the literal `true` | off | box | owner, hand edit | next omp-scope plan | no | `lib/gateway.sh:1014-1019` |
| `gateway.models_without_capabilities` | Published model ids no source on the box describes, left out of Pi and omp on purpose: the refresh passes for them and doctor reports them once as the owner's choice | list of bare model ids (YAML list, or comma or space separated) | none (every published id without data fails the refresh) | box | owner, hand edit (no setter) | next `cel gateway refresh` / doctor | no | `gateway_models_without_caps_json` (`lib/gateway.sh`) |
| `gateway.broker_port` | **Dead here.** No reader in this checkout (the live box holds it) | (any) | n/a | box | n/a | n/a | no | none found (searched lib, bin, rust/crates, tools/dash); see section 9 |

### 3c. Sandboxes, serve, agent memory, Rex, core

| Key path | What it does | Type / allowed | Default | Scope | Who changes it, how | Restart / takes effect | Secret | Reader |
|---|---|---|---|---|---|---|---|---|
| `sandbox.offload_provider` | Provider `cel box offload` uses. `--provider` overrides per run | `daytona` / `local-docker` | `daytona` | box | owner, hand edit | next offload | no | `lib/offload.sh:280-281` |
| `sandbox.idle_stop_min` | Minutes an idle sandbox agent runs before it is stopped. `0` never stops | whole minutes | 5 | box | owner, hand edit | next steward sandbox pass | no | `rust/crates/cel-sandbox/src/agentlife.rs:79-96` (reader `82`) |
| `sandbox.max_lifetime_days` | Maximum lifetime, in days, of a sandbox | whole days above 0 | 7 | box | owner, hand edit | next sandbox pass | no | `rust/crates/cel-sandbox/src/agentlife.rs:217-229` (reader `218`) |
| `sandbox.monthly_ceiling_usd` | Monthly dollar ceiling on paid sandbox spend | dollars, non-negative number | 100 | box | owner, hand edit | next sandbox create or spend check | no | `rust/crates/cel-sandbox/src/spend.rs:29-47` (reader `37`) |
| `sandbox.offload_daily_usd` | Dollars of offloaded sandbox spend in a UTC day that tells root and the agents who ran them | dollars, non-negative number | 5 | box | owner, hand edit | next booking | no | `rust/crates/cel-sandbox/src/spend.rs` (reader `offload_daily_usd`) |
| `serve.ignore` | Command substrings the serve scan ignores (operator's own standing tools) | comma separated substrings | none | box | owner, hand edit | next serve scan | no | `lib/serve.sh:506-516`, reader `509` |
| `serve.idle_hours` | Hours a serve preview may sit without a request before the steward stops it. Env `CEL_SERVE_IDLE_HOURS` first | whole hours | 6 | box | owner, hand edit | next steward tick | no | `rust/crates/cel-steward/src/steps/servers.rs:346-357`, reader `409` |
| `serve.pressure_idle_hours` | Shorter idle window under memory pressure. Env `CEL_SERVE_PRESSURE_IDLE_HOURS` first | whole hours | 1 | box | owner, hand edit | next steward tick | no | `rust/crates/cel-steward/src/steps/servers.rs:346-357`, reader `414` |
| `agent_memory.slice_max_mb` | Ceiling for the shared Rex agent slice (MemoryMax) | whole MB, at least 1 | 85% of MemTotal | box | owner, hand edit | next Rex agent launch | no | `lib/rex.sh:503-512`, `531` |
| `agent_memory.slice_high_mb` | Throttle for the shared Rex agent slice (MemoryHigh). Must not exceed the ceiling | whole MB, at least 1 | 75% of MemTotal | box | owner, hand edit | next Rex agent launch | no | `lib/rex.sh:532-536` |
| `agent_memory.max_mb` | Memory cap per Rex agent scope (MemoryMax) | whole MB, at least 1 | 40% of MemTotal | box | owner, hand edit | next Rex agent launch | no | `lib/rex.sh:554` |
| `agent_memory.swap_max_mb` | Swap cap per Rex agent scope (MemorySwapMax) | whole MB, at least 0 | 25% of SwapTotal | box | owner, hand edit | next Rex agent launch | no | `lib/rex.sh:555` |
| `agent_memory.oom_policy` | What an out-of-memory kill of one agent does to its scope | `continue` / `kill` / `stop` (any other value is `continue`) | `continue` | box | owner, hand edit | next Rex agent launch | no | `lib/rex.sh:552-553` |
| `rex.extra_listen` | Extra Rex endpoints the server listens on, each one word (`scheme://…`) | list of endpoint strings | none | box | owner, hand edit | restart the Rex server | no | `lib/rex.sh:2391-2412` |
| `rex.log_level` | Rex's log level: `warn` writes `--log-level warn` into the Rex unit and starts servers with it; `keep` leaves the owner's own level alone | `warn` / `keep` (any other value, or an unreadable config, leaves the unit alone and is named) | `warn` | box | owner, hand edit | Rex's next restart | no | `lib/rex.sh` (`_rex_log_level_wanted`) |

### 3d. Core (box-level coordinator agent)

Keys: `runtime`, `model`, `thinking`, `via`, `pool`, `overflow`. Anything else under `core:` is refused by name (`lib/run.sh:1712`, `1728-1741`). Defaults come from agents.yaml `defaults.core` (section 7).

| Key path | What it does | Type / allowed | Default | Scope | Who changes it, how | Restart / takes effect | Secret | Reader |
|---|---|---|---|---|---|---|---|---|
| `core.runtime` | Agent CLI core runs on | agent name | `omp` (agents.yaml) | box | owner, hand edit (core cannot: `lib/guard.sh:2716`) | next core launch (restart core) | no | `lib/run.sh:1712-1720`, `1714` |
| `core.model` | Model core runs on | provider/model text | `anthropic/claude-opus-5-6` | box | owner, hand edit | next core launch | no | `lib/run.sh:1714` |
| `core.thinking` | Thinking level for core | level | `medium` | box | owner, hand edit | next core launch | no | `lib/run.sh:1714` |
| `core.via` | Route core through the gateway | `gateway` (omp and pi only) | `gateway` | box | owner, hand edit | next core launch | no | `lib/run.sh:1749-1762` |
| `core.pool` | Gateway pool core bills, once pools are applied | pool name | none | box | owner, hand edit | next core launch | no | `lib/run.sh:1714`; `lib/gateway.sh:1264-1268` |
| `core.overflow` | Overflow pool for core | pool name | none | box | owner, hand edit | next core launch | no | `lib/run.sh:1714` |

### 3e. Triage, classifier, talk, memory

| Key path | What it does | Type / allowed | Default | Scope | Who changes it, how | Restart / takes effect | Secret | Reader |
|---|---|---|---|---|---|---|---|---|
| `triage.min_confidence` | Below this, the ranker's guess is ignored and the kind's default order stands | number 0-1 | 0.6 | box | owner, hand edit | next inbox rank | no | `lib/triage.sh:46-49` |
| `inbox.top_n` | How many inbox items are ranked at the top | whole number (non-digits fall back to 3) | 3 | box | owner, hand edit | next inbox rank | no | `lib/triage.sh:52-56` |
| `classifier.router.provider` | Provider for the decisions endpoint that ranks messages | provider name in the provider table | `openrouter` | box | owner, hand edit | next ranking call | no | `lib/triage.sh:103-104` |
| `classifier.router.model` | Model id the ranker calls | model id | none | box | owner, hand edit | next ranking call | no | `lib/triage.sh:105`, `140` |
| `classifier.router.key_env` | Name of the env var holding the provider key | env var name | provider's `key_env`, else `classifier.key_env` | box | owner, hand edit | next ranking call | no (the name, not the key) | `lib/triage.sh:106-108` |
| `classifier.key_env` | Fallback env var name for the key | env var name | provider's `key_env` | box | owner, hand edit | next ranking call | no | `lib/triage.sh:107-108` |
| `classifier.key` | Provider API key, used only when the env var is unset | secret text | none | box | owner, hand edit. `cel update` copies a legacy `console:` one here once | next ranking call | **yes** | `lib/triage.sh:110`; copy at `lib/update.sh:141` |
| `talk.provider` | Voice talk provider | `gemini` (must be in the provider table) | `gemini` | box | owner, hand edit | next talk ask (read per ask) | no | `tools/dash/talk.mjs:518-525`, `92` |
| `talk.monthly_cap_usd` | Monthly spend cap for talk | number 0-100000 | 20 | box | owner, hand edit | next talk ask | no | `tools/dash/talk.mjs:526`, `92` |
| `talk.session_minutes` | Length of one talk session | whole minutes 1-60 | 10 | box | owner, hand edit | next talk ask | no | `tools/dash/talk.mjs:527`, `92` |
| `talk.model` | Talk model id | `[A-Za-z0-9._-]`, up to 80 | `gemini-4-live` | box | owner, hand edit | next talk ask | no | `tools/dash/talk.mjs:528`, `92` |
| `talk.voice` | Talk voice name | `[A-Za-z0-9._-]`, up to 80 | `Kore` | box | owner, hand edit | next talk ask | no | `tools/dash/talk.mjs:529`, `92` |
| `talk.usd_per_minute` | Rate a granted minute is counted at | number 0-100 | the provider's rate (gemini 0.023) | box | owner, hand edit | next talk ask | no | `tools/dash/talk.mjs:532-533`; `tools/dash/talk-gemini.mjs:22` |
| `memory.restart` | Whether the steward restarts a bloated process at the threshold. `false`, `no`, `off` or `0` switch it off | bool-ish | on | box | owner, hand edit | next steward tick | no | `rust/crates/cel-steward/src/steps/mem_restart.rs:180-190` (yq read `185`) |
| `memory.restart_mb` | Resident-memory threshold for the restart | whole MB, above 0 | 2560 | box | owner, hand edit | next steward tick | no | `rust/crates/cel-steward/src/steps/mem_restart.rs:171-176`, `260`; default `99` |
| `memory.restart_every_hours` | Restart on a schedule, every N hours | whole hours, above 0 | 12 | box | owner, hand edit | next steward tick | no | `rust/crates/cel-steward/src/steps/mem_restart.rs:264`; default `100` |
| `memory.ceiling_mb` | Hard ceiling. Must be above `restart_mb`; otherwise ignored, and the ceiling is twice the limit | whole MB above `restart_mb` | twice `restart_mb` | box | owner, hand edit | next steward tick | no | `rust/crates/cel-steward/src/steps/mem_restart.rs:210-232` (reader `213`) |
| `decide.bridge` | **Ignored.** The decide-bridge URL and token live in their own folder; an entry here is ignored and doctor says so | (any) | n/a | box | n/a | n/a | no | `lib/decide_bridge.sh:13-17`, `87`, `479-483` |
| `console.*` | **Legacy** section for the classifier. `cel update` copies it to `classifier:` once; `console:` itself is kept for rollback | as `classifier:` | n/a | box | owner | next `cel update` | **yes** for `console.key` | `lib/update.sh:141-146` (copy) |
| `classifier.provider`, `classifier.model` | **Dead here.** No reader; the ranker reads `classifier.router.*` | (any) | n/a | box | n/a | n/a | no | none found (searched lib, bin, rust/crates, tools/dash); see section 9 |
| `classifier.router.min_confidence`, `console.router.min_confidence` | **Dead.** Only `triage.min_confidence` is read | (any) | n/a | box | n/a | n/a | no | none found (searched lib, bin, rust/crates, tools/dash); see section 9 |


---

## 4. `<ws>/.cel/pipelines/<product>.yaml` (scope: product)

Path and name: `rust/crates/cel-pipeline/src/load.rs:88-90`. The file must be named `<product>.yaml` (`check.rs:1542`, `cli.rs:299-300`). The checker is `rust/crates/cel-pipeline/src/check.rs`. Limits, kinds and key lists are in the lines given. Agents are refused `cel pipeline save` (`cli.rs:428`) and hand edits (`lib/guard.sh:1739`). The owner edits by hand, or through the dashboard's Pipelines screen (section 6). Restart: the run engine reads the file each pass (`tick`) [INFERENCE].

| Key path | What it does | Type / allowed | Default | Scope | Who changes it, how | Restart / takes effect | Secret | Reader |
|---|---|---|---|---|---|---|---|---|
| `version` | File format version | `1` only | required (`VERSION` = 1) | product | owner, hand edit / save | next pass | no | `check.rs:18`, `1546-1565` |
| `pipeline` | Top-level key the checker accepts | per `TOP` list | n/a | product | owner | next pass | no | `check.rs:27-37`, `28` |
| `about` | Description | text | none | product | owner | next pass | no | `check.rs:1566` |
| `start` | How a run may start: owner's ask, triage of a new issue, a2a task | list of `owner` / `triage` / `a2a`, no duplicates | `[owner]` | product | owner | next run | no | `check.rs:24`, `1624-1650` |
| `input` | Fields a run takes when it starts | list of fields `{name, type}` | `[request: text]` | product | owner | next run | no | `check.rs:1620-1623`; fields `check.rs:356` |
| `output` | Fields a run returns | fields | none | product | owner | next run | no | carried in `rust/crates/cel-pipeline/src/model.rs:147` |
| `limits.budget_usd` | Dollar cap for a run. Reaching it parks the run as a decision card | USD number | required | product | owner | next run | no | `check.rs:1595-1604` |
| `limits.active_time` | Cap on the run's active time, e.g. `3h`. Agents on a subscription spend no dollars, so this is the loop stop | duration | required | product | owner | next run | no | `check.rs:1605-1614` (key is `active_time`; the JSON output names it `active_time_secs`, `model.rs:150`) |
| `limits.back_edges` | Most back-edge rounds a run may take | whole number | none | product | owner | next run | no | `check.rs:1615-1617` |
| `steps[].id` | Step id. Rules name it | word | required | product | owner | next pass | no | `check.rs:1728-1743` |
| `steps[].name`, `steps[].about` | Label and description | text | none | product | owner | next pass | no | `check.rs:38-48` (common keys) |
| `steps[].kind` | `agent` (judgement), `script` (a command's certainty), or `decision` (control: the checkpoint or the owner) | `agent` / `script` / `decision` | required | product | owner | next pass | no | `check.rs:834-866` |
| `steps[].when.paths` | Paths that route a change to this step | list of globs | none | product | owner | next pass | no | `check.rs:887-893` |
| `steps[].takes` | Fields the step receives | fields | none | product | owner | next pass | no | `check.rs:884-886` |
| `steps[].returns` | Fields the step must return. Fixed by a decision's own answer | fields | none | product | owner | next pass | no | `check.rs:1031` |
| `steps[].next[]` | Routing rules: `if` (field condition), `to` (step id, `ask`, `park` or `done`), `limit` | list of rules | none | product | owner | next pass | no | `check.rs:742-783`; targets `check.rs:23` |
| `steps[].unmatched` | What a result that no rule matches does | `park` / `ask` | `park` | product | owner | next pass | no | `check.rs:926-942` |
| `steps[].card` | Owner-facing card text for an ask or decision | text | none | product | owner | next pass | no | `check.rs:1040` |
| `steps[].lifespan` (agent) | `one-time` (an agent made for this step) or `long-lived` (product agent or recurring agent) | `one-time` / `long-lived` | required for agent steps | product | owner | next pass | no | `check.rs:966-993` |
| `steps[].owner` (agent, long-lived) | Long-lived agent that owns the step: `shared:<name>` or the product agent | text | none | product | owner | next pass | no | `check.rs:1054-1078`; `rust/crates/cel-pipeline/src/shared.rs:26-27` |
| `steps[].profile` (agent) | Profile the step's agent launches on | profile name | role default | product | owner | next pass | no | `check.rs:1085` |
| `steps[].runs_on` (agent, script) | Where it runs: `host`, or a sandbox map `{sandbox, image, size}` | `host`, or `sandbox`: `local-docker` / `daytona`; `image`: `code` (default) or `platform`; `size`: `small` / `medium` / `large` | `host`; long-lived steps set none | product | owner | next pass | no | `check.rs:399-470`, `995-1011`; `model.rs:271-279` |
| `steps[].env` (agent, script) | Env for the step's process. A sandbox step may not reach a host key; a literal secret is refused | map of `NAME: text` | none | product | owner | next pass | no value (checker refuses literal secrets) | `check.rs:474-520` |
| `steps[].budget_usd` (agent, script) | Dollar cap for this step. Cannot exceed `limits.budget_usd` | USD number | none | product | owner | next pass | no | `check.rs:949-959` |
| `steps[].max_rounds` (agent, script) | Round cap for this step | whole number | none [INFERENCE: the run's `limits.back_edges` applies] | product | owner | next pass | no | `check.rs:945-948` |
| `steps[].timeout` (agent, script) | Per-round time limit, in minutes | minutes, or a duration | 60, capped at `limits.active_time` | product | owner | next pass | no | `check.rs:960-963`; `model.rs:73-87` |
| `steps[].run` (script) | The shell command that is the step | command text | required for script | product | owner | next pass | no | `check.rs:1102-1103`; `model.rs:120` |
| `steps[].decision` (decision) | `owner` (a person answers) or `checkpoint` (the risk checkpoint decides) | `owner` / `checkpoint` | required for decision | product | owner | next pass | no | `check.rs:1133-1146`, `1039` |
| `steps[].rules` (decision, checkpoint) | Checkpoint rules for the decision | list | none | product | owner | next pass | no | `check.rs:1153-1158` |
| `steps[].mode` (decision, checkpoint) | Checkpoint mode | checkpoint mode word | none | product | owner | next pass | no | `check.rs:1168` |
| `recurring[].id` | Recurring job id: a word, unique, not `product-agent` | word | required | product | owner | next pass | no | `check.rs:1676-1690` |
| `recurring[].trigger` | When the job runs | `pr_head` (each PR head), `issue_opened`, or `cron <m> <h> <dom> <mon> <dow>` | required | product | owner | next pass | no | `check.rs:1375-1405`; `model.rs:134-137` |
| `recurring[].role` | `solo` (a lane of the product's own agent) or `reviewer` (the repo reviewer; one per pipeline) | `solo` / `reviewer` | `solo` | product | owner | next pass | no | `check.rs:1414-1426` |
| `recurring[].runs_on` | Where the job runs | `host` or sandbox map (as `steps[].runs_on`) | `host` | product | owner | next pass | no | `check.rs:1407-1410` |
| `recurring[].profile`, `recurring[].env`, `recurring[].budget_usd`, `recurring[].about` | Job profile, env, dollar cap, description | as steps | role default; none; none; none | product | owner | next pass | no | `check.rs:70-79` (allowed keys), `1371` |

---

## 5. Other files under `<ws>/.cel/` and `~/.local/share/cel/` that hold settings

### 5a. Host files holding settings

| File and key path | What it does | Type / allowed | Default | Scope | Who changes it, how | Restart / takes effect | Secret | Reader |
|---|---|---|---|---|---|---|---|---|
| `~/.local/share/cel/registry.yaml` (`CEL_REGISTRY`): `workspaces.<name>.path` | Where each workspace lives. Required | absolute path string | none | box | `cel ws new` and `cel ws add` write it; owner may edit | per call | no | `lib/registry.sh:17`, `39`, `63`, `69`; `lib/ws.sh:199`, `226` |
| `~/.local/share/cel/registry.yaml`: `workspaces.<name>.remote` | Git remote url for the workspace | url | none | box | `cel ws push` writes it (`lib/ws.sh:330`) | per call | no | `lib/registry.sh:76` |
| `~/.local/share/cel/shared/agents.yaml`: `version` | Shared-agents file version | `1` | required | box | owner, by hand (guard refuses agents: `lib/guard.sh:1778`) | `cel shared validate` | no | `rust/crates/cel-pipeline/src/shared.rs:24-25`, `34` |
| `…/shared/agents.yaml`: `agents[].name` | Shared agent name (at most 20 chars) | word | none | box | owner, by hand | `cel shared validate`; per tick | no | `shared.rs:30`, `35` |
| `…/shared/agents.yaml`: `agents[].kind` | What it does: review a PR head, or QA it | `reviewer` / `qa` | none | box | owner, by hand | per tick | no | `shared.rs:40-45`, `35` |
| `…/shared/agents.yaml`: `agents[].focus`, `agents[].about` | Focus and description text | text | none | box | owner, by hand | per tick | no | `shared.rs:35` |
| `…/shared/agents.yaml`: `agents[].concurrency` | Most jobs at once, box-wide | whole number 1-4 | 1 | box | owner, by hand | per tick | no | `shared.rs:32`, `294-316` |
| `~/.local/share/cel/decide-bridge/url` | Focus Flow gateway URL. Must be https | one line, https | none (bridge off) | box | owner writes the file (no setter in this checkout) | per minute timer pass | no | `lib/decide_bridge.sh:8-12`, `17`; `lib/guard.sh:1292` |
| `~/.local/share/cel/decide-bridge/token` | Bearer token for that gateway | one line | none | box | owner writes the file | per pass | **yes** | `lib/decide_bridge.sh:11` |
| `~/.local/share/cel/a2a/config.json`: `on` | Whether core accepts A2A tasks. Host-only file; agents refused (`lib/guard.sh:4392`) | bool | off | box | `cel a2a on` / `cel a2a off` (owner) | at `cel a2a on` | no | `rust/crates/cel-a2a/src/cli.rs:64-65`, `221`, `248`; store layout `store.rs:1-14` |
| `…/a2a/config.json`: `port` | Listen port | port | 7790 | box | `cel a2a on --port N` | at `cel a2a on` | no | `rust/crates/cel-a2a/src/store.rs:23`; `cli.rs:170-172` |
| `…/a2a/config.json`: `listen`, `workspace` | Extra listen address; the workspace whose root mailbox gets core's tasks | address; workspace name | none | box | `cel a2a on --listen` / `--workspace` | at `cel a2a on` | no | `cli.rs:170`, `178`; `store.rs:6-7` |
| `~/.local/share/cel/afk/state.json`: `on`, `until`, `allow`, `reason`, `scope` | Unattended-mode switch. Past `until` means off | bool; hour; list of `release:<product>@<version>`; text; workspace | off | box | `cel afk on [--until] [--reason] [--scope] [--allow]` and `cel afk off`; dashboard afk action | read per gate | no | `lib/afk.sh:22-23`, `89-104`, `416-420`; `tools/dash/v2.mjs:1960-1967` |
| `~/.config/cel/disk-headroom.json` | Owner-reviewed pins for the disk controller: `version` (1), `cel` (path), `cel_sha256`, `docker_runtime_sha256`, `release_queue_issuer` (required), `follow_main_issuer` (optional), `handler_sha256` (`release-drain`, `ordinary-drain`, `preservation-retire`), `retire_notification_version` (1), `docker_opt_in` (false) | JSON as listed; issuers are private identities | none (missing config is a failure) | box | owner, by hand | per disk pass | no (identities, not credentials) | `rust/crates/cel-disk/src/lib.rs:75`; `controller.rs:375-379`, `407-412`, `443`, `453`, `572`; `docs/disk-headroom.md:19-40` |
| `~/.config/cel/docker-keep-patterns` (a file) and `~/.config/cel/docker-keep-patterns.d/*.patterns` (each file) | Docker image reference globs the sweep keeps. Env `CEL_BOX_DOCKER_KEEP_FILE` / `CEL_BOX_DOCKER_KEEP_DIR` override the paths | reference globs, one set per file; brackets must balance; unknown bytes refused | none | box | owner, by hand | per Docker sweep | no | `lib/box.sh:38-39`, `51-73`; `lib/renames.sh:88` |
| `~/.local/share/cel/gateway/` (`config.yaml`, `api-key`, `api-key.next`, `api-key.previous`, `management-key`, `pools-applied.json`, `door/policy.json`) | Generated gateway config and key files. Owner's rotation and pools tools write them; not hand-edited | JSON or YAML, generated | n/a | box | `cel gateway rotate-key`, `cel gateway pools --apply`, `cel gateway install` | restart the gateway | **yes** for the key files and `config.yaml`'s api-keys | `lib/gateway.sh:37-45`, `1473`; `lib/gateway-rotate.sh` |
| `~/.local/share/cel/sandbox/` (key files, receipts, spend ledger) | Sandbox key files and state. Host-only | files | n/a | box | `cel sandbox` commands; not hand-edited | n/a | **yes** (key files) | `lib/guard.sh:1185` (names the folder) |
| `<ws>/env.local` (gitignored) | Secret env, sourced into every workspace launch. Values never printed; names only | `NAME=value` lines | none | workspace | owner, by hand | next launch or shell | **yes** | `lib/workspace.sh:93-103` |

### 5b. Plane-shipped defaults that readers use (agents.yaml, repo)

| Key path | What it does | Default | Scope | Who changes it, how | Restart / takes effect | Secret | Reader |
|---|---|---|---|---|---|---|---|
| `defaults.thinking` (agents.yaml:484) | Default reasoning level for profiles with none | `high` | plane | a plane PR; a workspace or profile `thinking:` overrides | launch | no | `lib/profiles.sh:101`; `lib/manifest.sh:130-131` |
| `defaults.core` (agents.yaml:494) | Core's launch settings: `runtime` `omp`, `model` `anthropic/claude-opus-5-6`, `thinking` `medium`, `via` `gateway` | as listed | plane | a plane PR; a box `core:` block overrides each key | next core launch | no | `lib/run.sh:1712-1720` |

### 5c. Checked: these `<ws>/.cel/` and host folders hold state, not settings

Not settings: `.cel/products/<p>/backlog.yaml` and its archive, cache and lock (backlog state); `.cel/solo/<p>/lane-<l>/` (lane record and its role file); `.cel/checkpoint/` (call records and labels); `.cel/runs/`, `.cel/recurring/`, `.cel/shared/<name>/<product>/` (run and job records); `.cel/teams/`; `.cel/skills/` (links generated from `skill_sets`, not a setting); `.cel/archive/`, `.cel/grants/`, `.cel/handoff/`, `.cel/images/`, `.cel/briefs/`; `~/.local/share/cel/step-keys/`, `…/steward-state`, `…/update/`, `…/serve/servers`, `…/inbox/`, `…/liveness-state`, `…/pages/`. The shared-agent job memory under `.cel/shared/` is content, not config. The `learn` output (`learnings`) is workspace content and is written by `cel learn`.

---

## 6. Settings the dashboard already edits

The React app is `tools/dash/app`. The write routes are in `tools/dash/v2.mjs`.

- **Pipelines** (`tools/dash/app/src/screens/Pipelines`, `pipelines.ts`). Covers every key in section 4. Check and save run `cel pipeline save --check` and `cel pipeline save` through `/api/v2/pipeline/check` and `/api/v2/pipeline/save` (`tools/dash/v2.mjs:1223-1241`, routes `2197-2201`). Start runs through `/api/v2/pipeline/start` (`v2.mjs:2206`). The write goes to `<ws>/.cel/pipelines/<product>.yaml`, and the owner's save is the only one allowed (the CLI refuses agents, `cli.rs:428`).
- **Accounts** (`tools/dash/app/src/screens/Accounts`, `accounts.ts`). Covers `gateway.pools`, `gateway.default_pool`, `gateway.default_overflow` and `gateway.workspace_pools`. Save goes through `/api/v2/accounts/save` (`v2.mjs:2214-2218`), which runs `cel gateway pools set` (`lib/gateway.sh:1836`). Apply goes through `/api/v2/accounts/apply` (`v2.mjs:2222`), which runs `cel gateway pools --apply`. The owner's save is refused for agents (`gateway.sh:1851-1853`).
- **AFK toggle** (`/api/v2/act`, actions `afk.on` / `afk.off`, `v2.mjs:1960-1967`). Edits the AFK state, not a config key.
- **Not editable from the dashboard.** Backlog is GET only (`tools/dash/app/src/backlog.ts:88`, `139`). Talk shows the cap and rate read-only (`tools/dash/talk.mjs:541-550`). The Shared-agents panel reads `cel shared list --json` (`v2.mjs:1076-1095`). Runs and decisions send actions, not settings.

## 7. Settings with a cel command but no screen

- `products[].mode` and `repos[].mode`: `cel mode <product> solo` (`lib/mode.sh:69-...`). An agent may run it, and it restarts the product's live agent on the same session.
- `update.channel`: `cel update --channel main|release` (`lib/update.sh:1115-1130`, setter `259`).
- `gateway.port`: `cel gateway install` writes it (`lib/gateway.sh:2153`, `2165`).
- A2A (`~/.local/share/cel/a2a/config.json`): `cel a2a on [--workspace W] [--port N] [--listen A]` and `cel a2a off`. Owner only.
- AFK state: `cel afk on|off`. The dashboard has an action too (section 6).
- Workspace identity, policy and tickets at creation: `cel ws new --kind --org --merge` (`lib/ws.sh:137-204`). `cel ws add`, and `cel ws push` (writes `registry.yaml`'s remote). `cel ws sync` renders the policy block and skill links from these keys (`lib/workspace.sh:805-931`).
- Release: `cel release <product> <value>` reads `repos[].release` (no setter).
- Dashboard port and host for one start: `cel dash --port N --host H` (`lib/dash.sh:378-400`). Not saved.
- Offload provider for one run: `cel box offload --provider P` (`lib/offload.sh:260`).
- Shared agents: `cel shared stop|start|validate|list`. The declarations file is hand-written.
- Validation and reads: `cel pipeline validate`, `cel doctor`, `cel profiles`, `cel people`, `cel services`, `cel ws env` (prints the workspace env values), `cel sandbox create` (checks `sandbox.allowed`/`providers`).

## 8. Settings only hand-editable

- **Box config:** `box.*`, `host.*` (legacy), `build.slots`, `budget.*`, `dash.port`, `dash.host`, `fleet.cache_secs`, `update.hold`, `gateway.omp_exclude`, `gateway.omp_include_all`, `gateway.models_without_capabilities`, `gateway.door_port`, `sandbox.offload_provider`, `sandbox.idle_stop_min`, `sandbox.max_lifetime_days`, `sandbox.monthly_ceiling_usd`, `serve.*`, `agent_memory.*`, `rex.extra_listen`, `core.*`, `triage.min_confidence`, `inbox.top_n`, `classifier.*`, `talk.*`, `memory.*`.
- **Workspace:** `layout.*`, `runtime.*`, `thinking`, `session_backend`, `sandbox.*`, `skill_sets`, `review.*` (except pool and overflow, which show in the Accounts screen's pool data), `tickets.*`, `policy.*`, `env`, `github.*`, `repos[].*` (except `mode`, which `cel mode` writes), `products[].*` (except `mode`), `people`, `services`, `profiles`, `role_profiles`, `backlog.*`.
- **Local overlay, env.local, shared agents file, decide-bridge `url` and `token`, `disk-headroom.json`, `docker-keep-patterns`, and the `registry.yaml` path and remote for a hand edit.**

## 9. Dead, undocumented, and suspicious

**Dead: no reader in this checkout.**

- `dash.port` in `workspace.yaml`: ignored since CEL-123, and doctor warns (`lib/dash.sh:29-40`).
- `tools:` at top level of `workspace.yaml`: no reader. `cel ws new` writes `tools: []` (`lib/ws.sh:178`), and the live plane workspace has the key.
- `review.runtime`: read only to warn (`lib/run.sh:4156-4176`). Reviewers run on pi.
- `review.post`: retired and tolerated (`lib/review-policy.sh:147-149`).
- `me:` committed in `workspace.yaml`: ignored by design (`lib/workspace.sh:700-708`).
- Scalar `layout: <id>`: reads as no layout (`lib/workspace.sh:37-38`).
- `services[].restart`: read into the declaration (`lib/services.sh:64`, `235`), but no consumer of the value was found. [INFERENCE: dead]
- `decide.bridge` in the box config: ignored, and doctor names it (`lib/decide_bridge.sh:479-483`).
- `classifier.provider` and `classifier.model`: no reader. The ranker reads `classifier.router.*` (`lib/triage.sh:103-108`).
- `classifier.router.min_confidence` and `console.router.min_confidence`: no reader. The only reader is `triage.min_confidence` (`lib/triage.sh:46-49`).
- `gateway.broker_port`: no reader in this checkout.
- The live box config (`~/.local/share/cel/config.yaml`) holds `gateway.broker_port`, `classifier.provider`, `classifier.model`, `classifier.router.min_confidence` and `console.router.min_confidence`. The live plane `workspace.yaml` holds a top-level `tools:` key. Names only were checked, not values.

**Legacy, still read.**

- `host:` section (box) for `box:` (`lib/boxguard.sh:37`; doctor warns, `lib/doctor.sh:306-313`).
- `gateway.gateway_port` (box) for `gateway.port` (`lib/gateway.sh:52-53`).
- `worker_profiles:` (workspace and local) for `profiles:` (`lib/yaml.sh:95-98`).
- `console:` (box) copied once into `classifier:` at `cel update` (`lib/update.sh:141-146`). The copy also duplicates a secret, `console.key`, into `classifier.key`.

**Undocumented in `docs/`, present in code only.** Searched docs for each key name; zero hits for:

- `box.min_available_mb`, `box.max_swap_pct`, `box.warn_available_mb`, `box.psi_some_pct`, `box.psi_full_pct` (`lib/boxguard.sh:42-44`, `81-82`).
- `fleet.cache_secs` (`lib/fleet.sh:341`).
- `gateway.omp_exclude`, `gateway.omp_include_all` (`lib/gateway.sh:1000-1019`).
- `repos[].prefix_aliases` (`lib/workspace.sh:138-147`).

**Suspicious.**

- `cel ws env` prints workspace `env:` values as exports. Keep secrets in `env.local`, and treat `services[].env` and `services[].health_auth` as secret-capable (sections 1b and 1h).
- `services[].health_auth` may be a `$(cmd)` that is run (`lib/services.sh:156`, `270`).
- The box config currently holds a provider key under `classifier.key`, plus the legacy `console.key` copy. Both are copies of one secret, and the file is 0600 (`lib/config.sh:4-8`).
- `tickets.trigger_state` has no default in this checkout. The steward reader is not in this tree.
- `review.thinking` has no workspace default. The reviewer launches with the runtime's own default [INFERENCE].

## 10. Files read for context, not inventoried

- `externals.yaml`, `optional-plugins.yaml`, `vendored-skills.yaml`, `core/omp-orchestrator.yml`: plane-shipped manifests. Only `skill_sets` (section 1b) refers to one of them.
- Env-only knobs that override file keys: `CEL_CONFIG_FILE` (`lib/config.sh:12`), `CEL_REGISTRY` (`lib/registry.sh:39`), `CEL_BOX_*` and `CEL_HOST_*` (`lib/renames.sh:88`), `CEL_BUILD_SLOTS` (`lib/boxguard.sh:45`), `CEL_BUDGET_MAX_*` (`lib/budget.sh:33-34`), `CEL_FLEET_CACHE_SECS` (`lib/fleet.sh`), `CEL_UPDATE_HOLD` (`lib/update.sh:429`), `CEL_SERVE_IDLE_HOURS` and `CEL_SERVE_PRESSURE_IDLE_HOURS` (`servers.rs:347`), `CEL_SESSION_BACKEND` (`lib/run.sh:3709`), `CEL_AFK_STATE` (`lib/afk.sh:22`), `CEL_PAGES_PORT`, `CEL_PAGES_PUBLIC_PORT`, `CEL_PAGES_HOST` (`lib/pages.sh:82-87`), `CEL_STEWARD_*` (`lib/steward.sh:35-41`; `rust/crates/cel-steward/src/lib.rs`).
