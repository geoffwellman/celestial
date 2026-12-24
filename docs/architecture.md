# Architecture

Celestial is an AI software factory implemented as a GNU/Linux command-line
control plane around Git worktrees, two terminal session backends
([herdr](https://herdr.dev) panes and managed Rex sessions), coding-agent CLIs
and a small pair of Node HTTP servers. It is not a scheduler with its own agent
runtime or an isolation boundary against the local user.

- [Code and state](#code-and-state)
- [Launch and lifecycle](#launch-and-lifecycle)
  ([launch environment by role](#launch-environment-by-role))
- [Preservation before cleanup](#preservation-before-cleanup)
- [Source-control forges](#source-control-forges)
- [Credentials](#credentials)
- [HTTP surfaces](#http-surfaces)
- [Installation and release](#installation-and-release)

## Code and state

- `bin/cel` performs the platform check, loads shell modules and dispatches
  commands. A subcommand listed in `lib/rt.sh` is handed to the Rust `cel`
  instead (none is yet); the Rust workspace under `rust/`, its build, install
  and rollback are in [runtime.md](runtime.md). `lib/` owns the mechanisms; `agents.yaml` describes the six
  runtimes (`claude`, `omp`, `pi`, `codex`, `opencode`, `agy`): their
  commands, injection, resume and skill strategies and fresh-install pins.
  `externals.yaml` pins, by commit, the third-party plugins setup installs;
  `optional-plugins.yaml` lists opt-in ones.
- `core/roles/` contains role prompts. `core/skills/` contains reusable workflows
  and their executables, including `cel-verify` and `cel-linear`, plus
  third-party skills pinned in `vendored-skills.yaml` and checked by
  `tools/skills/vendor.py`. `lib/link.sh` links every one into each runtime's
  `skills_dir` (for omp and pi, `<agent root>/skills`). A vendored skill with
  a `set:` (for example `cloudflare`, `expo`) lives in `core/workspace-skills/`
  instead and reaches only agents launched for a workspace whose
  `workspace.yaml` names that set in `skill_sets:`: `ws_link_vendored_skills`
  links it under the workspace's `.cel/skills/`, and each launch names that
  directory by the runtime's `workspace_skills` strategy (`--add-dir`,
  `--plugin-dir`, `--skill`, `OPENCODE_CONFIG`, an agent file; Codex gets
  them linked but disabled in its `config.toml`, enabled per launch with
  `-c`). Nothing is written into a product repo.
- A separately owned workspace contains `workspace.yaml`, optional layouts,
  skills and dependency overlays, plus product clones under `repos/`.
  Workspace content and credentials do not belong in this repository.
- `~/.local/share/cel/registry.yaml` locates workspaces. A workspace's `.cel/`
  holds its own machine state: solo review verdicts in `.cel/solo-reviews.json`,
  solo worktrees and lane directories under `.cel/solo/<product>/`, and each
  product's backlog under the file backend in
  `.cel/products/<product>/backlog.yaml` (`lib/backlog.sh`: one op set per
  backend behind the `cel backlog` verbs, [backlog.md](backlog.md)).
- `~/.local/share/cel/` also holds pages, logs and steward bookkeeping, and
  the Rust runtime's per-commit folders under `bin/` (`bin/current` is the
  checkout's own; [runtime.md](runtime.md)). `~/.cache/cel/target` is its
  cargo build cache.
  `~/.local/state/cel/gc-idle.json` holds observed-idle evidence. These paths
  are machine state, not publication inputs.

## Launch and lifecycle

Workspace resolution supplies policy, role, runtime, profile and environment.
`cel agent start` starts the selected role in a visible Herdr pane by default, or in a
managed Rex session when `--session-backend rex`, `CEL_SESSION_BACKEND` or the
workspace's `session_backend:` selects it. Solo agents and reviewers use the
same GitHub and ticket interfaces that an operator can invoke directly.

A product's build mode (`ws_build_mode`) is `solo` when the product declares
no `mode:`, and `mode: solo` is valid as written. Every launch path for a
product agent - `cel agent start orchestrator`, `cel agent start solo`, `cel ws up` and the
steward's `orchestrator: auto` - starts the solo role. A legacy explicit
`mode: fleet` is still read back as `fleet`, but `cel agent start orchestrator`
refuses to launch it and names `cel mode <p> solo`. A solo agent reuses the
orchestrator's launch plumbing - product directory, alias, mailbox, resume,
the one-agent-per-product refusal, and a role file still named
`role-orchestrator.md` so GC never reaps it - and differs in its role body
(`core/roles/solo.md`) and in `CEL_ROLE=solo`, which `lib/guard.sh` reads to
allow repository writes while refusing agent starts and manual merges.
`cel mode` (lib/mode.sh) edits the one `mode:` line in place, verifies the
result as data, and hands the restart to a transient user unit that waits
for the agent to leave its turn before `cel agent start orchestrator --restart`;
any other mode is refused at launch. The orchestrator is the
solo role (`core/roles/solo.md`), which also leads feature teams.

People are declared in the committed `workspace.yaml` (`people:`: id, forge
login, roles workspace-wide and per product), and a login names the person
it is with `me:` in its gitignored `workspace.local.yaml` - besides routing,
that file may set only `me:` and a product's one-way `orchestrator: manual`
(`_WS_LOCAL_KEYS`, `lib/yaml.sh`). The merge carries a local
`products[].orchestrator` only when it is `manual` and the committed answer
(product, layout or default) is not `none`; `ws_orchestrator_mode` applies it
only over a committed `auto` and reports source `workspace.local.yaml`. It is
the one resolver: `cel ws up`, the steward's "set to manual" clear, `cel fleet`
(`run_orchestrator_candidates` asks `ws_orchestrator_modes`, which answers
every product with one read and one jq; `ws_orchestrator_mode` is its
one-product form) and `cel doctor` all
agree; a local `auto` over a committed `manual` is dropped and
`doctor_ws_local_lines` warns. `ws_me` reads
`me` from `workspace.local.yaml` alone, never from the merged view: a local
file that fails the merge falls back to `workspace.yaml`, and a committed `me`
must not become this login's. `lib/workspace.sh` also reads
`ws_people_json`, `ws_person_holds` and `ws_role_holders`. A product
may name its `home:` (`products[].home`, or `repos[].home` for an implicit
product; `ws_product_home`), the person whose login runs its agents.
`ws_product_home_check` is the one test: true with no home or when `me` is
the home, false otherwise - including a login with no `me` (fail closed). `cel
agent start orchestrator|solo` and lanes die on false unless `--force`; `cel ws up`
(`wslife_orchestrators`), the steward (its `orchestrators` step) and the
missing-orchestrator rows (`run_orchestrator_rows`) skip the product without
raising anything. `me` is self-asserted and drives only who starts what;
`cel doctor` (`doctor_people_lines`) checks the schema and warns when
`people_forge_login` (`lib/people.sh`: GitHub's active account without the
workspace's `github.user` token, or the login's own Forgejo token) differs
from the person's `login`. `cel people` prints the same data.

Owner questions are routed by role (`lib/decide.sh`). `cel decide ask
--topic` maps a topic to a people role (`_decide_topic_role`), and
`_decide_route` fixes the route at ask time: the asker's product
(`CEL_PRODUCT`, else the longest declared product prefixing its mailbox), its
`ws_role_holders`, else the `owner`s; no `people:` or nobody holding either
gives no route. The record gains `topic` and `route`; `to` stays `owner`.
`_decide_annotate` is the one rule for what this login is to a decision
(`me`, `mine`, `answerable`): `cel decide list --json` emits it, the dashboard
reads it, and `_decide_by` enforces it for `answer|drop` - an agent is refused
(`cel_agent_role`, `lib/identity.sh`: `CEL_ROLE`, or the nearest launch above
carrying it; core passes on an unrouted question only), `--by` must equal
`me`, and an owner override is recorded as `<id> (owner)`. The guard denies
`cel decide answer|drop` to solo, orchestrator, root, lead and member.
`cel inbox watch` skips the desktop notice for a routed decision whose route
lacks this login's `me`.
The dashboard (`decideOne`, `tools/dash/server.mjs`) passes `--by <me>` (or
`dashboard` with no `me`, unrouted only).

Launch environment is scoped to the launched process: `_run_launch_env` is the
single construction (used by every `cel agent start` launch) and renders role
marks, gateway credentials, the per-agent `CEL_SESSION_ID` and the agent root as
one `env K=V ...` prefix - never an `export` into the pane shell, which outlives
the agent. Pi and OMP agent roots are resolved once (`gateway_pi_dir`,
`gateway_omp_dir`; custom roots via `CEL_PI_AGENT_DIR` / `CEL_OMP_AGENT_DIR`),
shared by the models writers, the child and `cel doctor`, and pinned into the
child; an inherited value is ignored. Pi gets `PI_CODING_AGENT_DIR`. OMP at
its own default root gets none, and an inherited one is removed (`env -u`
after the PATH step), because whatever OMP carries reaches every child it runs
(its bash tool's `pi`, `rea setup`); only a custom OMP root is pinned by value.
They must not
overlap (`agent_roots_check`): OMP's startup renames Pi-style session
directories under its root with no liveness check. This prevents new
collisions only; it does not repair already-relocated sessions or running
processes, which belong to the retained-runtime lifecycle.

The agent's PATH does not depend on who launched it. After its `K=V` words the
prefix runs one `/bin/bash -c` step (`_run_launch_path`) where the runtime
starts - the Herdr pane or the Rex launch script - that builds it as
`$CEL_ROOT/bin` and its Linear skill bin, then the PATH the runtime would
otherwise get in its own order, then mise shims (when present) and
`~/.local/bin` only if that PATH lacks them; each directory once. A caller's
directory ahead of `~/.local/bin` stays ahead. It then execs the rest of the
line. A `cel agent start` from a login
shell, a `--restart`, and the steward's resume after a Rex restart or managed
upgrade (which re-runs the receipt's recorded `cel agent start` line from a systemd
unit that never read the owner's rc) all build the same line.

One box-wide helper budget (`lib/budget.sh`) admits team members and new
reviewers: `budget_admit <kind>` counts the native inventory
(`cel_agent_list`) by role; the HELPERS (reviewers, team members, any other
agent) are held under `budget.max_live_agents` (default 8) and the members
under `budget.max_team_members` (default 4) in the box config, then
`boxguard_admit` answers for the memory floor; an unreadable inventory
refuses. Product agents (`*-orch`, solo lanes) and core are shown by
`cel box budget` but never counted - a box running ten products keeps the whole
helper budget for their reviewers - and a product launch is never blocked,
only warned by the memory floor. Team members start through one door,
`cel team add`, which reserves the member row and writes a one-time launch
token that `cel agent start member` spends before any check (the guard refuses every
agent both `cel agent start member` and the token directory). The launcher admits the
member under the same launch lock as every `cel agent start`, gives a builder its own
worktree on `team/<feature>/<name>` at the recorded base, marks the process
`CEL_ROLE=member` with `CEL_TEAM`, `CEL_TEAM_ROLE`, `CEL_TEAM_MEMBER` (and a
builder's `CEL_TEAM_BRANCH`), and reports success only when the inventory
shows that agent in that pane. `member_retire` closes a member's pane only
after the pane's process proves that launch identity - the same
`/proc/<pid>/environ` proof that attributes a reviewer to its workspace.
The member guard compares paths resolved (realpath against the pane's
directory and every `cd` in the line), runs git only from known verbs and
options, lets a builder push only `origin <its branch>`, confines writes to
the builder's worktree or a read-only role's `artifacts/<role>/` and
`notes/<alias>/`, gives a member no one-off override and fails closed. Like
every guard rule it is a tripwire: an interpreter or a script it does not
parse still runs.

Prompt policy guides agents; it is not a sandbox. Agent commands run with the
launching user's filesystem and account privileges. Several runtime launch
strategies pre-approve tool permissions. Only use trusted workspace content,
skills and dependencies, and understand the accounts available to each agent.

The steward performs a deterministic sweep: cleanup, review/ticket/mailbox
nudges, blocked-agent reporting, server maintenance and update checks. The
optional systemd user timer (`cel steward --install`) defaults to five
minutes. A sweep itself makes no model call, but a prompted agent may start
paid work. A PR linked to an open owner decision (`cel decide ask --pr
<repo>#<n>`, from any workspace, matched on the repo's `owner/name`) gets no
per-PR nudge while the question is open (`_steward_pr_held`), and a PR
labelled `hold` or `superseded` is left alone. The steward also watches the
box-wide suite lock `tests/run.sh` takes: a hold past
`CEL_SUITE_HOLD_WARN_SECS` (default 1800) is reported to root and to the
holder, named from `/proc/locks` rather than the lock file, and the lock is
never broken.

### omp agents: a heavy command runs as its own process

omp's bash tool is a shell built into the omp process, and that shell runs a
bare `bash` or `sh` itself - first on a line, under `time`, its built-in
`timeout`, `command` or `env`, in `( )`, `$( )`, a pipe, or with `&`. No child
starts, and the script's memory is the agent's own and is never given back: an
orchestrator went from 0.6 to 3.3 GiB in two minutes on `(time timeout 280
bash check.sh)`. A program named by its path always starts a real process, and
so does whatever a real process starts (`/usr/bin/timeout 60 bash x`). No omp
setting moves the built-in shell out, so three things keep a heavy command out
of the agent:

- **The launch.** Every omp runtime - core, a product's agent, a lane, a lead,
  a reviewer, a team member, and one in a sandbox - starts with
  `PI_DISABLE_TIMEOUT_BUILTIN=1` (`_run_launch_env`; a sandbox's `launch.sh`).
  omp reads it once, from the environment it starts with; `shell.env` in a
  `--config` overlay is not a setting and does nothing. With it, `timeout N
  bash x` starts the real `timeout` and a real `bash`. An agent gets it when
  it next starts.
- **The guard.** When the process that asks the classifier is omp itself
  (`_guard_caller_is_omp`), a bare `timeout`, `time`, `bash` or `sh` at a
  command position is refused first, whatever the role and with no one-off,
  and the reason names the path to type: `/usr/bin/timeout`, `/usr/bin/time`,
  `/bin/bash`, `/bin/sh` (`guard_omp_own_process`). It reads the shell's own
  top-level commands: the same words inside quotes, a `cel` message, a
  heredoc body or an array literal are not commands, and neither is what a
  real process is handed (`/bin/bash -c '...'`). The classifier is read on
  every call, so running agents get the rule with the install.
- **The role.** Every role file an omp runtime is handed ends with the rule
  (`_run_omp_shell_brief`, appended in `_run_agent_args`).

A tripwire like the rest of the guard: a command held in a variable, an
`eval` or `source`, and omp's built-in utilities that run a command line
(`xargs`, `find -exec`, `flock`) still reach the built-in shell.

### Launch environment by role

A runtime inherits its pane's shell: the environment Herdr or Rex was started
with, the workspace's `env:` and `env.local` (loaded by `cel shellenv` in a
Herdr pane's shell, exported by the private Rex launch script), and then the
launch line's own `K=V` words. Reviewers and team members are helpers and get
only what their role needs: their line ends in a scrub (`_run_launch_scrub`),
run after every `K=V` word and immediately before the runtime, that unsets
each inherited variable whose NAME looks like a credential - `*_TOKEN`,
`*_API_KEY`, `*_KEY`, `*_SECRET`, `*_PASSWORD`, `*_CREDENTIALS`, `*_PAT`,
`*_DSN`, `DATABASE_URL`, `AWS_*`, `CLOUDFLARE_*`, `CF_API_*`, `OPENROUTER_*`
and their plural/short forms (`_RUN_SECRET_NAMES`, case-insensitive). Kept:
every name the launch line itself sets, plus `LAUNCH_ENV_KEEP`. The scrub's
argv carries names, never values.

| Role | Secret-named variables it keeps | Why |
|---|---|---|
| reviewer | `OMP_GATEWAY_TOKEN`, `CEL_SESSION_ID` | always gateway-routed (Claude or Codex through `cel gateway`): the client key and the affinity key the provider block names |
| reviewer, member | `GH_TOKEN`, only for a workspace with `github.user` | the workspace's account, produced by `gh auth token --user` in the pane (`ws_github_env_word`); a caller's `GH_TOKEN`/`GITHUB_TOKEN` is dropped |
| member | `OMP_GATEWAY_TOKEN`, `CEL_SESSION_ID`, when `_run_profile_gateway_setup` sets them (a `via: gateway` profile, or omp on a box with a gateway key) | as for a reviewer |
| member | the provider `key_env` of a direct profile's model (e.g. `OPENROUTER_API_KEY` for `openrouter/...`), from `_run_provider_key_env` | the one key that profile authenticates with; none for a gateway route, a CLI-signed-in provider, or a model naming no provider |

Everything else secret-named - an owner's Cloudflare, AWS or deploy tokens,
other providers' keys, an inherited gateway key on a launch that is not
gateway-routed - is gone from the runtime. Non-secret names (`PATH`, `HOME`,
`HERDR_PANE_ID`, the `CEL_*` role marks) are untouched. This is environment
containment, not a sandbox: a helper runs as the same user and can still read
`env.local` or a key file from disk, and `cel-linear` loads the workspace env
itself when its key is absent.

A reviewer's git is pinned on top of that (`_run_reviewer_git_env`, after the
scrub): `GIT_EXTERNAL_DIFF`, `GIT_SSH`, `GIT_SSH_COMMAND`,
`GIT_PROXY_COMMAND`, `GIT_EXEC_PATH`, `GIT_DIR`, `GIT_WORK_TREE`,
`GIT_NAMESPACE`, `GIT_CONFIG_PARAMETERS` and `GIT_CONFIG` are unset (`env
-u`: git runs an empty `GIT_EXTERNAL_DIFF` as a program), `GIT_PAGER` and
`PAGER` are `cat`, and config from the environment (`GIT_CONFIG_COUNT`, the
command-line scope, above any repository's own) sets
`safe.bareRepository=explicit` - so a bare-repository-shaped directory a PR
commits is never found from the cwd and its config never read -
`core.fsmonitor=false` and `core.pager=cat`. `diff.external` is left alone:
an empty value is a program named "" and breaks every `git diff`. The launch
also names the reviewer's checkout (`CEL_REVIEW_CHECKOUT`), the one directory
its `git -C` may name. The guard refuses a reviewer setting, exporting or
unsetting any `GIT_*` or `PAGER` variable, so its persistent shell keeps them.

A reviewer's runtime also starts under `umask 077` (the scrub's `--private`),
so what it creates - Pi's native session and task metadata, a QA agent's
screenshots, anything else it writes - is 0600/0700 whatever the box's umask.
A consequence: a different user or a container running as one (a preview
server under another account, a bind mount read by another uid) can no longer
read files a reviewer wrote; the owner's own processes can. Its launch creates
`<ws>/.cel/reviews/pr-<n>` (and a QA agent's `qa-<focus>.shots`) 0700, and
`cel pr review --qa ... --evidence` copies into `.cel/qa-evidence/` 0700/0600.
Retirement (`tools/reviewers/retire.mjs`) refuses evidence a group or other
user can write (`unsafe_evidence_permissions`) and stays that strict; what an
earlier launch under umask 002 left group-writable is tightened by the next
launch (`.cel/reviews`) or just before a real retirement attempt (`.cel/reviews`,
the checkout's `.pi/tasks` and the reviewer's own native session) by
`tools/reviewers/private-evidence.mjs`. It opens each path one component at a
time with `O_NOFOLLOW`, checks the opened fd still names that path, and changes
only that fd - and only for a directory or a single-link regular file this
user owns, under the workspace's `.cel/reviews`, the checkout's `.pi/tasks` or
the launch's own Pi `sessions/`. Each change is logged on stderr; anything
else (a symlink, a hard link, another user's) is left for the check to refuse.

Product agents (`solo`, `orchestrator`, lanes, `root`, a role-less `direct`
agent) and core are NOT scrubbed. Today they inherit the whole pane
environment above - every owner credential the launching shell, the Herdr or
Rex server, `env:` and `env.local` carry - plus the gateway words and the
workspace `GH_TOKEN`. They may legitimately deploy, so narrowing them is the
owner's decision. Proposed: the same scrub, with a per-workspace declared
allowlist for product agents (the deploy credentials the owner grants them by
name) and, for core, the gateway words and provider keys only.

### Feature teams (`lib/team.sh`)

A team is one folder, `<ws>/.cel/teams/<feature>/`, and nothing else: no
ledger, no state inferred from branches. `team.json` is the roster (members
with role, focus, repo, branch, worktree, base commit, owned globs and state
`reserved|ready|working|done|retired`), `events.jsonl` an append-only log,
`verdicts.json` an array of head-bound verdicts, `members/<alias>.md` each
member's scope packet. Every write holds the folder's `.lock` (flock) and
calls nothing external while holding it - the budget, git, the launcher,
herdr and the inbox are all called outside it - and JSON is written temp +
rename. `cel team start` builds the folder aside and renames it into place,
so a half-made team is never visible and a second start of the id fails.
Authority is checked in `cel team` itself, and only positively: start, add,
retire, close and `cap` belong to `<product>-orch` (the lead: `CEL_ROLE` solo
or orchestrator, its product from `CEL_PRODUCT` and/or its mailbox, agreeing
and naming the team's product); a `decision` event and the spend cap
(`team.json` `spend_cap`) are the lead's only, so nothing a member writes -
brief.md included - can grant spend or authority. There is no owner path: a
process with no agent role (an agent can shed one with `env -u` or `setsid`)
is refused and the owner asks the lead by `cel inbox` or `cel decide`.
Members act by their member identity (ack, event, verdict). Every writing
verb also checks that identity against the agent's launch
(`cel_launch_identity`, lib/identity.sh): the nearest process above `cel` whose
`/proc/<pid>/environ` - fixed at exec, the marks `cel gc` proves agents by -
carries `CEL_ROLE` must agree on `CEL_ROLE`, `CEL_PRODUCT`, `CEL_INBOX_ME`,
`CEL_INBOX_WS` and the `CEL_TEAM*` variables, so a shell re-dressed with
`export` or a variable-held name is refused, and so is a role with no launch
above it (detached by `setsid` or a double fork). A process that execs a
fresh environment carrying `CEL_ROLE` is its own nearest launch; that
spelling is the guard's to refuse. `cel pr`'s writes run the same check.
Nothing in the environment skips or redirects it: its test seam, a fixture
proc root in `CEL_PROC_DIR` (also read by the Rust inbox and lib/run.sh), is
honoured only for a process under that checkout's own `tests/run.sh`
(`cel_under_suite`, lib/common.sh), decided by a token: the runner makes a
secret for its run, keeps it in a file in its run directory, and hands it to
every process it starts (`CEL_SUITE_GRANT`); a process is under the suite only
when its token is that file's and the run names this checkout's `run.sh`.
Ancestry proves nothing (each test runs in its own pid namespace), and a
token nobody was handed cannot be exported into existence. The forge's curl seam
(`CEL_FORGE_CURL`) is gated the same way. The check reads `/proc` with shell
builtins only, so a `PATH` with other binaries first cannot feed it a forged
environ, and it runs in a clean process: before loading anything, `bin/cel`
re-executes itself without `BASH_ENV`, `ENV`, `SHELLOPTS`, `BASHOPTS` and
every exported function (`BASH_FUNC_*`) unless the environ it started with
carries none of them, so smuggled shell code (an exported `exit` that
returns, a function that shadows the check) never reaches cel's checks.

The limit, plainly: the test seams - `CEL_PROC_DIR`, `CEL_FORGE_CURL` and the
gh stubs (`CEL_WS_GH_BIN`, fed from `CEL_FORGE_GH`, `GH` or `CEL_AFK_GH`) -
are trusted for every process beneath that checkout's `tests/run.sh`, not
only for its tests, and for nothing outside it. Agent code the suite runs - a
test file, or a tool a test calls that a `PATH` put first - can point them at
a tree that vouches for a forged identity, or at a binary that then receives
the forge token or a workspace's GitHub token. This is accepted: agents run as the owner's Unix user, so they can
read the token file and call the forge API directly; nothing in-process stops a
determined one. What the checks stop is the easy route. `tests/run.sh` refuses
to start with `BASH_ENV` or `ENV` set, and the guard refuses an agent line that
runs the suite with `BASH_ENV`, `ENV`, `PATH` or an exported function set.
Like the rest of the guard, these are tripwires, not a boundary.

`cel team add` validates first (role, focus, repo, builder `--owns`), then
asks `budget_admit team-member --pending N` (lib/budget.sh) BEFORE any write,
so a refusal leaves nothing behind; N counts team-member rows that are
reserved but not yet launched in every registered workspace, which the live
inventory cannot see. Under the lock it counts the team's non-retired rows
against `budget.max_team_members`, so two adds to one team cannot both pass
at the limit (two adds to different teams at once can still both pass the
box-wide check - the window is the admission call). It then re-checks
ownership, writes the reserved row, the packet and a one-time token
`launch/<alias>.token` (mode 600, random hex), and outside the lock runs `cel
agent start member --workspace <name> --team <f> --member <alias>`, which consumes
the token before it launches. Exit 0 marks the row `launched` (retried, and
reported as a running member to retire if it cannot be written); exit 1 is a
refusal that may still have left a worktree, branch or pane, so
`member_retire` clears what it can prove is ours before the row is retired;
anything else leaves it `reserved` and never relaunches. `ready` needs both
`launched` and the member's own `cel team ack`, whichever lands second.
Retirement goes through `member_retire` (lib/run.sh), which confirms the
pane's identity. Keeping a builder's worktree is decided here: `cel team
retire` checks it for uncommitted changes or commits on no origin ref and
passes `--keep` when it finds any; `cel team close` checks every live
builder first, refuses before retiring anyone, and with `--force-keep`
passes `--keep` for every builder.

Builder ownership: each glob is split into `/` segments with an implicit
trailing `**` (a path owns its subtree). Two globs overlap when some path
matches both: `**` matches zero or more segments, literal segments compare
exactly, a literal against a pattern is a bash pattern match, and two
`*`-only patterns overlap exactly when their fixed prefixes and suffixes are
compatible. Anything else (`?`, `[..]`, braces on both sides) cannot be
decided here and is refused as overlapping, with the reason.

### Preview server ownership

Long-running preview and development servers belong in `cel serve`'s per-user
ledger. `cel serve start <name> --owner <alias> --workspace <workspace>
[--ttl 8h] [--port N] -- <command>` launches a transient `cel-serve-<name>`
systemd user unit with memory accounting and records its worktree. `cel serve
list [--json]`, `stop <name>`, and read-only `adopt` expose tracked and
untracked processes; untracked processes are never stopped automatically.
Request activity is refreshed from established listener connections and can
also be marked by `cel serve request <name>`. Set `serve.idle_hours` (default
6) and `serve.pressure_idle_hours` (default 1) in the Cel config to tune idle
retention. The steward stops only ledgered servers after TTL, idle timeout, or
worktree removal, and mails their owner with the recorded restart command.

A server adopted with `cel serve adopt <unit|pid> --owner <alias> --workspace
<ws> --permanent [--port N] [--why "..."]` is permanent: an agent's standing
box service, such as a product's live app in a persistent user unit that its
own follow-main unit recreates. Its record has `permanent: true`, no TTL, and
the unit's `WorkingDirectory` (`working_directory`) and `ExecStart`
(`command`), wherever it runs. Registering it takes the same authority as
stopping it (`_serve_owner_or_person`): a person (no agent launch above,
`cel_agent_role`) for any owner, or an agent only for the alias its launch
fixed (`CEL_INBOX_ME`, checked by `cel_launch_identity`); an agent that shed
`CEL_ROLE` is refused. A server already registered (by unit, under any record
name, or by pid) is never re-registered to another owner.
`serve_sweep` never stops it (no TTL, idle, pressure or worktree reason),
`preview_sweep` skips it quietly and `_preview_teardown` refuses it (so gc's
QA-preview release cannot), the orphan reaper (`lib/orphans.sh`, through
`serve_permanent_ids`) never lists its pid while the pid's start time is the
recorded one, nor any process in its unit's cgroup, and the unledgered report
skips it as it skips every ledgered unit and the pids in its cgroup. A unit is
matched by name: a pid adopted permanently inside a user service registers that
unit, and the unit recreated under its name keeps its registration. A unit gone
(not loaded, or inactive/failed) for `CEL_SERVE_GONE_GRACE_SECONDS` (default
900; the record carries `gone_since` meanwhile) or a pid that exited is dropped
from the registry with one inbox note to its owner and never restarted; an
unanswerable user manager changes nothing. `cel serve list`, the dashboard's
server rows and `cel fleet` (`box.servers`, and a `server` line under its
workspace) show owner, port, memory and `permanent`; the list and dashboard
also show its directory and command. `serve_list_json` costs a constant number
of processes: one jq over every record, one batched `systemctl show -p Id -p
ControlGroup`, memory and pid start times read with builtins, one jq to
assemble - none when there are no records.

## Preservation before cleanup

Every GC deletion path checks registry/process evidence and Git state. Dirty
work, incomplete discovery and unknown comparisons are retained. An attached
clean HEAD must be proven contained in the verified default branch, or match
the exact head of a GitHub-merged PR; additional local commits invalidate
that proof.

A worktree is live while any process of this user stands in it. The cwd
table is read once per run (one `/proc` pass) and can only keep; its live
recheck (`has_process_live`, rust/crates/cel-gc) walks `/proc` again for that
one worktree immediately before any removal. A process whose cwd cannot be
read vetoes every removal,
except a fixed set of system processes matched by exact name (the user
systemd manager, `(sd-pam)`, `ssh-agent`, `sshd-session`, `sftp-server`) and
zombies, and Samba's `smbd`, which occupies only the shares it exports. A
`/proc` table that cannot be read at all is a veto too.

### Gateway credentials for an omp that starts native

An omp session can switch models in flight, and its launch environment is the
only place it reads the gateway client key (`OMP_GATEWAY_TOKEN`) and the
per-agent `CEL_SESSION_ID`. So `cel agent start` exports them for every omp launch on a
box with a configured gateway and a readable, non-empty key - even when the
starting model is Codex or another direct provider. Nothing is written to
models files, no gateway is required or started, and a box with no gateway (or
an unreadable key) launches exactly as before. A `via: gateway` profile still
refuses when the key is missing. Limitation: a session already running keeps
the environment it was launched with; it gains the credential only on its next
`cel agent start --restart`. pi is unchanged.

### Launch readiness (`cel agent start`)

The launch line (role environment and, for gateway profiles, the credential
substitution) is typed into a pane before `herdr agent start`, which itself
requires the pane's shell to own the foreground. A fresh pane's shell is still
reading its rc files, so `cel agent start` first waits, on herdr's structured state
only (`pane get`: terminal id and agent; `pane process-info`: shell pid and
foreground processes), for `CEL_PANE_READY_STABLE` (3) consecutive probes of
the same terminal and shell with no agent and the shell alone in the foreground,
within `CEL_PANE_READY_MS` (30000). Past the deadline, or when herdr cannot
describe the pane, or an agent occupies it, the launch dies before anything is
typed: no prefix, no agent start, no reviewer record. A terminal or shell that
changes while waiting, or after the text is typed, is refused as a change of
owner. The same gate covers every Herdr launch - core, root, orchestrator,
solo, reviewer, member - and `--restart`.
Limit: herdr exposes no structured "prompt drawn" field, so the 3-probe
stability is a mitigation, not proof the prompt is ready; a supported herdr
field is the upstream prerequisite. The foreground process group must equal the
shell pid, as herdr's own prompt predicate requires. `herdr agent start` is attempted once and never retried; if it is
refused after the line was typed, the error names the pane, says the line (never
printed) is pending and unsubmitted, and leaves clearing it to the owner - `cel`
sends no Enter and no keys.

Inventory consumers use `cel_agent_list` to merge Herdr and managed Rex
agents. Inbox discovery/pruning, status views and GC share that roster, but
control APIs remain backend-specific: `rex/<session>/<block>` is an identity,
never a Herdr pane argument. Rex presence protects its checkout; GC does not
infer retirement eligibility from a Rex idle status or missing screen output.
Failed discovery is unknown, not an empty fleet or permission to prune mail.

A product has one Rex session group, named for the product (`rex_host` and the
session's label; `<workspace>/<product>` only when another workspace's product
has that name). Its orchestrator, lead, lanes, PR reviewers and team members each
open as a window labelled with the agent's name, never focused (`rex window new
-s <session> <name> --focus=false`), and their receipts record `rex_scope:
"window"`, `rex_window`, `rex_host` and `product` beside the session and block.
Core and root keep a session of their own (`rex_scope: "session"`). The product's
session is found through its record, `product-sessions/<workspace>__<product>.json`,
under the record's lock: a launch joins the session the record names while Rex
still lists it; with no such record it joins the orchestrator's session - the one
the orchestrator's receipt names while Rex lists it (a receipt this workspace
wrote), or, only when the orchestrator has no receipt, the one labelled
`<product>-orch`; otherwise it opens a new one and records it. A joined
orchestrator session stays unrecorded until `cel agent regroup` adopts it. A
session no record names and that is not the orchestrator's is never joined. Two
first launches of one product therefore share one session. A relaunch in place
renames a product agent's window to the agent's name.
Retirement closes only the agent's own container: a window-scoped
reviewer's (`tools/reviewers/retire.mjs`) or member's (`rex_agent_close`) proof is
its window holding exactly its one block, queried window-scoped (`rex window
inspect`, `rex block call process -w`), before `rex window close` and a check that
the window is gone; the product session is settled after the close and goes with
its last agent window, and stays while an owner's window is in it. Session IDs,
window IDs and block IDs survive a Rex server restart (a restored terminal runs a
fresh shell, not the agent). Reviewers and members never resume from a receipt:
after a restart the product agent resumes through its recorded line, and a reviewer
relaunched by `cel agent start reviewer` (or a member re-added by `cel team add`)
opens as a window in the product's session, which the record names or re-creates.

Each Rex agent's runtime runs in a systemd user scope of its own under
`cel-agents.slice` (`_rex_agent_scope`, `lib/rex.sh`): `systemd-run --user
--scope` execs it in place, so the PID the receipt and Rex report is
unchanged. The scope carries `MemoryMax` (default 40% of RAM),
`MemorySwapMax` (25% of swap) and `OOMPolicy` (`continue` by default, so an
out-of-memory kill takes one process, not the agent's scope); the slice
carries `MemoryMax`/`MemoryHigh` across all agents (85%/75% of RAM), set on
the live slice at every launch. The box config's `agent_memory:` overrides
each. With no `systemd-run`, or no user manager answering within
`CEL_AGENT_MANAGER_TIMEOUT` (5 s), the agent runs in the server's cgroup with
a warning. The Rex server itself is started in its own transient scope with
`OOMPolicy=continue`, so one killed process no longer stops the server and
every session with it.

Known Rex API limits (revision 10): Rex has no compare-and-swap for these
calls, so two check-then-act gaps remain and are narrowed, not closed. (1)
Between the host-session proof and `rex window new` the product agent can
exit or its session can change; `session.new_window` takes no expected
revision or owner, so the guest may open in a session whose agent has just
gone. The guest's own identity is its own receipt either way, and nothing is
closed on the strength of the host proof. (2) Between the last container
proof (re-run immediately before the close) and `rex window close` / `rex
kill`, someone can add a terminal to that window or session;
`session.close_window` (session and window id only; extra fields are
rejected) and `session.destroy` (an unknown `if_revision` is ignored, not
enforced) take no revision guard, so that terminal would close with it. Both
gaps close once Rex offers a conditional create/close.
Members and reviewers are guarded to read-only `rex` commands (`ls`,
`inspect`, `capture`, `block call process`), so neither can type into or
close its product agent's window.

`cel ws down` (and therefore `reset`) explicitly stops managed Rex agents whose
receipt names that exact workspace, after the existing held-work check; the
box-wide core and other workspaces are excluded. A failed stop prevents reset
from launching replacements. This stops runtimes without deleting worktrees.

Rex verdict recording binds the calling process's live PID ancestry to its
reviewer receipt, including alias, workspace, repository and PR. Solo
verdicts validate that exact target before writing; a reviewer for one PR
cannot attribute a verdict on another PR to itself.

Reaping is separate from worktree deletion. It requires a named plane-owned
agent, proof of the role it was launched for, inherited pane identity,
herdr's foreground-process attestation, and the same `/proc` PID/start time.
That role proof is read from the launch environment (`CEL_ROLE`,
`CEL_ROLE_FILE`, `CEL_WORKSPACE`, set as a prefix on the launch line by `cel
agent start`), because a runtime may rewrite its own argv and leave nothing
recognisable in `/proc/<pid>/cmdline`; the older role-file argument scan
remains as a fallback for panes started by an earlier build. The idle clock
additionally binds boot, session, terminal and state-change sequence. First
observation never reaps; active or unverifiable state resets eligibility.
Root/orchestrators, manual launches and unsupported ownership stamps remain.
A runtime declaring `signal: int` in `agents.yaml` is asked to stop with
SIGINT, then SIGTERM after `CEL_GC_GRACE`, and is otherwise reported and kept;
GC never sends SIGKILL. The summary line splits `kept` by reason, and names
the directories it could not identify, so a blind sweep cannot read as an idle
one.

Locks serialize cooperating Celestial lifecycle writers. Registry and state
file updates use temporary files beside their destination followed by atomic
rename, so readers do not see a partial replacement. This is not fsync-based
power-loss durability, nor an atomic transaction with arbitrary external
Git/herdr writers. Keep independent backups of important work.

### Gateway transports, agent updates and runtime retirement

- **Codex over Responses.** The gateway serves Chat Completions, Anthropic Messages and OpenAI Responses (`/v1/responses`, `/v1/responses/compact`, and the Responses websocket upgrade on the same path) over one vault. Claude uses `anthropic-messages`; Codex-family ids use `openai-responses` (pi provider `ompgw-codex`, omp provider `celgw-codex`) so compaction and reasoning items are not dropped by a chat-completions substitution. Which transport a live turn actually negotiates (SSE or websocket) is a property of the runtime and is proven with an authenticated turn, not asserted by the writer.
- **Native start, gateway later.** An omp launched on a native model still receives the gateway client environment and the registered gateway providers; a running process's environment is fixed, so a session started earlier is recovered through its own native session resume (`cel agent start <role> --restart`, which passes `--resume` for omp and `--session` for pi), never by pretending new variables reach it.
- **`cel update`** runs the agent and gateway components on every update (agents.yaml `update:`), each through the agent's own installer, with an honest per-component report. A component that fails, or that is still behind the published latest after its updater ran, makes the update a non-success; an agent pinned on purpose (`update.pinned`) is judged against its pin instead, and a newer upstream release is reported, not failed. When the only misses are third-party CLIs, the last line names each with the version it stayed on, says Celestial itself completed, and the update exits 2 (1 for a Celestial failure); rerun is the recovery.
- **Runtime retirement is not worktree deletion.** `cel gc` closes the pane of an idle, clean, pushed agent proven to be this plane's own (exact pid, birth, pane, role; foreground group = the runtime plus its declared direct helper only). Worktree, branch and session file are untouched.

### Gateway client key rotation (`cel gateway rotate-key`, `lib/gateway-rotate.sh`)

The client key (`<gateway state>/api-key`, 0600) reaches an agent once, at
launch, as `OMP_GATEWAY_TOKEN`, and a running process's environment cannot be
changed. A key replaced in place would 401 every agent already running, so
rotation relies on CLIProxyAPI accepting a list of `api-keys` and reloading
`config.yaml` when it changes. `_gateway_config_write` lists every key file
present, oldest first: `api-key.previous`, `api-key`, `api-key.next`. A refresh
during a rotation (`cel update`) therefore keeps both keys.

1. `--stage` (owner) mints `api-key.next`, rewrites the config with old and
   new, and waits until `/v1/models` answers 200 to both. Then it writes the
   old key to `api-key.previous` and renames `api-key.next` over `api-key`.
   Both writes are atomic and 0600. From here every launch gets the new key.
   If either key is not accepted in time, `api-key.next` is removed and the
   config goes back to the old key alone.
2. `--status` (open to agents) shows the keys the config accepts, by sha256
   fingerprint. It lists every live process of this user whose environ
   carries the old key, matched by sha256, grouped into launches: the topmost
   holder stands for the children that inherited it. For each launch it names
   the restart: `cel agent start orchestrator|solo ... --restart` for product agents
   and lanes, a note for reviewers (they finish their round; a later round
   starts a fresh one), and `cel agent start core --restart` last.
3. `--finish` (owner) is refused while any launch still holds the old key.
   `--force` cuts those launches off. It then rewrites the config with the
   current key alone, waits for old 401 and new 200, and only then deletes
   `api-key.previous` (and a leftover `api-key.next`). If the gateway does
   not drop the old key in time, the two-key config is written again and the
   rotation stays staged.
4. `--abort` (owner, before `--finish`) restores the old key as the only key.
   Like `--finish`, it is refused while launches started since `--stage` hold
   the new key, unless `--force`. It also clears an interrupted `--stage`.
   It writes `api-key` back first, then the one-key config (proven), and
   deletes the rotation files last.

Crash safety: every verb changes the config before it deletes a key file, so
a kill at any point leaves files that say what is left to do. A `--stage`
killed before the rename leaves `api-key.next`, or `api-key.previous` equal to
`api-key`. `--status` reports that as INTERRUPTED, `--abort` clears it, and
`--finish` refuses it. A kill during `--finish` or `--abort` is completed by
running the verb again. `--status` also flags any mismatch between the keys
`config.yaml` accepts and the key files, and names the fix (`--finish` again,
or `cel gateway refresh`). The suite proves each step by killing the verb
after it (`CEL_GATEWAY_ROTATE_CRASH_AFTER`, honoured only under
`cel_under_suite`).

Owner only: `--stage`, `--finish` and `--abort` refuse a process that carries
an agent launch's marks (`CEL_ROLE`, `CEL_INBOX_ME`, `CEL_SESSION_ID`,
`OMP_GATEWAY_TOKEN`, `CLAUDECODE`, `OMPCODE` and similar). They also refuse a
process with such a launch among its ancestors, so shedding the variables does
not help. Separately, `lib/guard.sh` denies those three verbs to every agent
pane. No key value is printed or put in an argv. Keys move through 0600 files
and curl's stdin, and are named by the first 12 hex digits of their sha256.

## Source-control forges

A repo's forge is chosen per repo, never per workspace. `forge_repo`
(`lib/workspace.sh`) reads the repo's declared `url:` (else its clone's
`origin`) through the one remote-url grammar that `github_slug_from_url` also
uses, and returns `{provider, host, owner, repo, ssh_host, web_url, api_url}`.
github.com, or the workspace's `github.ssh_host` alias, is GitHub. Any other
host is Forgejo only when the repo declares `forge: forgejo` or a `host:` of
its own (the web/API host, for a url that dials an ssh alias); an undeclared
host, a lookalike, or a declaration the url contradicts is refused. Web and
API are https unless the repo's own `host:` is written `http://<host>` - a
forge that serves plain HTTP only (an internal box) is declared, never
guessed, and never beside an https clone url. A plain `http://` host sends
the API token unencrypted on every request - only for a trusted LAN. For
example:

```yaml
  - name: gizmo
    url: git@forgejo-ssh.example.net:acme/gizmo.git   # what git dials (ssh)
    forge: forgejo
    host: http://forgejo.example.net                  # web + /api/v1, plain HTTP
```

`lib/forge.sh` holds pull-request and CI operations in Celestial's own
vocabulary (`forge_pr_view`, `forge_pr_list`, `forge_pr_checks`,
`forge_pr_reviews`, `forge_pr_files`, `forge_pr_merge`, `forge_pr_create`, `forge_pr_close`,
`forge_pr_comment`, `forge_pr_ready`, `forge_whoami`, `forge_run_list`, `forge_run_view`,
`forge_run_rerun`, `forge_run_resolve`, `forge_runners`, `forge_queued_jobs`): each prints one normalised JSON value
or fails, with the same shape from either backend; `forge_run_logs` prints a
job's log as plain text. Run and job ids are the API's (the web UI's run
number is shown beside them as `web #N`, never taken as an id); `run list
--sha <head>` lists a commit's runs with their job ids, and a web page is
mapped to ids only through Forgejo's own `html_url` of the run and job, else
refused. `forge_runners` is read only - every runner that can take the
repo's jobs, by scope (repo, owner, and on Forgejo the site's, which the
repo's `visible=true` listing carries), a scope the token cannot read named
unreadable rather than left out; `forge_queued_jobs` is the jobs waiting
for a runner, which the steward's CI runners step reads. `cel pr`, `cel ci` and `cel repo` put them on the command line (`repo info`, `repo whoami`, `pr
view|checks|reviews|list|open|close|ready`, `ci list|view|logs|runners|rerun`,
`--json` for the normalised value). The guard leaves its reads - CI runs,
job logs and runners included - to every role; it refuses `pr open` to orchestrators
and core, as it refuses `gh pr create`, and a reviewer never opens a PR; `pr
close`, `pr ready` and `run rerun` belong to the product's own agent (solo or
orchestrator) alone, refused to core, root, members and reviewers.
`cel pr` itself decides who is asking (`_forge_cli_authorise`), and only
positively: `CEL_ROLE` solo or orchestrator AND a product - `CEL_PRODUCT`
and/or its `<product>-orch` mailbox, agreeing when both are set - that owns
the repo, and that identity must be its launch's (`cel_launch_identity`,
lib/identity.sh - the check `cel team` makes), so an agent that exports
another product's `CEL_PRODUCT` is refused; anything missing or
contradictory is refused. There is NO owner
path: the absence of an agent's marks proves nothing (an agent can shed them
with `env -u`, `setsid` or a fresh environment), so a process with no agent
identity is refused every write and told to use the forge's web UI (Forgejo
or GitHub) or `gh` directly - which is what the owner does. Its reads stay
open to everyone. A PR is changed only if the workspace's account authored
it or it is a migrated Forgejo PR (author `Ghost`). Every agent acts as that
one account, so authorship cannot tell one agent's PR from another's on the
same product - that is the limit. Closing never deletes the branch; a rerun
keeps the head, so an approval of it stands.
There is no merge verb: merging goes through `cel pr land`. When its merge
request fails or gets no answer, it reads the PR back: merged at the head it
checked is landed (exit 0), still open is not landed (exit 1), a PR that
cannot be read is not known (exit 3), and one merged at another head says so
(exit 4). It never sends the merge again. The same writes
by hand - curl at a forge API with a body or a non-GET method in any
spelling, `tea api` beyond a plain GET, tea's write verbs - are refused to
orchestrators, root, core and solo agents alike; no role may read, copy
or write `~/.config/cel/forge` (by
shell, or by the native read and edit tools where the guard hook runs); no
role may source `lib/forge.sh` or call its `_forge_*`/`forge_*` functions
(also in `bash -c`, `$(...)`, `eval`, a `for` loop, or through a variable
holding the name), which carry the token without `cel pr`'s checks; no role
may source `lib/qa-record.sh` or call its `_qa_*`/`qa_record_*` functions
either (they write the QA recording's status). No role may write or read a protected folder by naming it: its path in
the line, a variable the line sets, `~` or `$HOME`, or a `$(...)` or backquoted value - through eval too, which is read
as the command its arguments spell (a `cd` in them moves what follows). The protected folders are the QA
status (`~/.local/state/cel/qa-record/`), the sandbox keys, the decide bridge's, the A2A and step-key folders, the box's
shared agents and a shared agent's job, a workspace's checkpoint, pipelines, runs and products, `workspace.local.yaml`,
`~/.hermes` and the forge token. One check, `_guard_folder` in `lib/guard.sh`, judges every such rule: the line as
written, then with its variables spelt out, then with each substitution's absolute path. A substitution whose text
names a folder refuses the line; a read a folder's rule allows stays allowed. A line that only names one of those
functions (a grep pattern, an echo, a message) is read, not run; and no role may
run any `cel` command on a line that sets a `CEL_*` or `HERDR_*` variable,
even to empty (`VAR=`, `env VAR=`, `export`, `declare`), or any variable
whose name the guard cannot read - an expansion (`export $X=1`, `eval
"$X=1"`, `printf -v "$X"`) or a nameref (`declare -n`) - dressing up as
another product, lead, member or mailbox (`CEL_GUARD_ALLOW_ONCE`, the human's
approval, does not count; `cel inbox send --from` is a flag), or that hands
`cel`'s own bash shell code (`BASH_ENV=`, `ENV=`, `SHELLOPTS=`, `BASHOPTS=`,
a `BASH_FUNC_` spelling, `export -f`, `declare -fx`). Shedding one
(`unset`, `env -u`, `env -i`, `setsid`) is left to `cel pr` and `cel
team`, which change nothing for a process with no agent identity. Like the rest of
the guard these are tripwires matched as text, not a sandbox: a script file
that sources the library, or a name assembled at run time, still runs -
which is why `cel pr` checks who is asking itself.

A forge review verdict is a person's. No role - reviewers and panes outside
any workspace included - posts an approval or a request for changes: `gh pr
review` with `--approve`/`-a`/`--request-changes`/`-r` (flags after the PR,
`--approve=...`, short groups), a `gh api` write to `.../pulls/<n>/reviews`
or below it (events, dismissals), a graphql add/submit/dismiss of a
`PullRequestReview` or a graphql call whose query the guard cannot read
(`--input`, `query=@file`, an expansion), curl writing there on a forge
API, and tea's `approve|lgtm|reject|review` (and any prefix of them, such as
`tea pr r`) or `tea api` writing there. Paths are read percent-decoded,
case-folded and without a `#fragment`; wrappers are stripped with their
options (`env -u X`, `/usr/bin/env`, `xargs -n1`, `xargs -I{}`, `sudo -u`);
a path split by a newline inside a quoted string is read joined as well. No role
sets, imports or deletes a `gh alias` either, since an alias hides what a
later `gh` command runs. An agent's verdict is recorded with `cel pr
review` and reported by inbox - the reviewer role and the rendered policy
say so, and the retired `review.post: github` no longer posts anything
(`cel doctor` warns where it is still set). Comments (`gh pr review
--comment`, `gh pr comment`) stay where they were allowed.
The human's one-off `CEL_GUARD_ALLOW_ONCE=1 <command>` (spelled exactly)
is decided in one place, `guard_override_honoured` in lib/guard.sh, which
every adapter - claude, omp/pi, OpenCode and agy - asks: it never covers a
forge verdict, a `gh alias` write or a team member. An adapter whose
classifier cannot run fails open for everyone but a member, except for a
shell command that looks like a verdict (the same `VERDICT_SHAPED` text in
each adapter) and any call to a REA tool, which it refuses. agy's adapter
(`tools/hooks/agy-guard.sh`, a PreToolUse entry in the global
`~/.gemini/config/hooks.json`) is stricter: for any agent cel launched it
refuses whatever it cannot judge (no classifier, no jq, a tool call it
cannot parse, a file tool without its path, a tool it does not know), and it
never approves - a pass prints nothing, which leaves agy's own permission
policy in charge.
Coverage differs by runtime. omp and pi load the guard (`agents.yaml`
`guard_hook`) on launches of core, root, orchestrator (solo agents and lanes
included), member and reviewer; a role-less `direct` launch gets none.
Claude's adapter (`tools/hooks/orchestrator-guard.sh`) is registered by
`cel setup`/`cel update` (`link_claude_prefs`) as one PreToolUse entry in
`~/.claude/settings.json` for Bash, Read, Grep, Glob, Edit, Write,
MultiEdit, NotebookEdit and REA's tools (`mcp__rea__*`), naming the
installed plane. OpenCode's adapter classifies shell, write, edit, patch,
read, grep, glob and REA calls. Each runtime's own search and list tools
are judged by the read tool's rules (docs/runtimes.md, "A runtime's own
search and list tools"). Codex has no guard adapter at all.

**REA's tools that run a program are judged as a shell line.** REA
(`externals.yaml` `npm_tools`), the reverse-engineering MCP server every
runtime is registered with, has tools that start a process or hand a command
to a shell or debugger: `capture_process_scenario`,
`capture_electron_scenario`, `capture_browser_scenario` (in launch mode, its
`executable_path`; connect mode starts nothing), `start_frida_session` and
`instrument_with_frida` (spawning a program), `observe_native_calls`,
`start_gdb_session`, `start_rizin_debug_session`, `gdb_console`,
`rizin_debug_command`, `execute_rizin_command` and `cutter_command`
(`GUARD_REA_RUNS` in lib/guard.sh). Every adapter hands such a call to
`guard-classify.sh mcp`, which reads it as the shell line it amounts to (the
program and its arguments, in its working directory, with its environment;
a rizin debug session's path, which `rizin -d` splits at whitespace into a
program and its arguments, `dbg://` or not - a path with a quote, backslash
or expansion is refused, and any other URI names no program the guard can
read; a debugger command with its shell escape - gdb `shell`/`!`, rizin `!`,
`!!`, `#!pipe` - dropped, its pipes kept, and a rizin open of a `dbg://` URI
(`o`/`oo dbg://prog args`) read as that command line) and judges that line
as it would the shell tool's, so a refused command is refused through REA
too.
`execute_rizin_command`'s `path` is not judged, because it cannot start a
program (read in rea-agents 6.10.1, `dist/mcp/createServer-Brv7NMx6.js`, the
bundle `rea mcp` runs): `rizinCommand` passes it as rizin's last argument,
after `-c <command>`, never with `-d` (lines 132785-132800, the same as
`dist/rizin/RizinCommand.js` lines 3-20); it first goes through
`absoluteCallerPath`, so it always begins with `/` and can be neither an
option nor a `dbg://`, `|` or `!` URI (`dist/filesystem/callerPath.js` lines
36-55: `dbg://gh` becomes `<cwd>/dbg:/gh`); and before rizin starts, the
target preflight refuses anything but a regular file (line 132662,
`digestFile`'s `isFile()` check, reached from line 132187). A program
reaches rizin only through `command`, which is judged. A REA bump past
6.10.1 must re-read this: `tests/guard-messages.test.sh` fails when the pin moves.
The call is recognised however the runtime spells it (`mcp__rea__<tool>` in
claude and pi, `mcp__rea_<tool>` in omp, `mcp_rea_<tool>` in agy,
`rea_<tool>` in OpenCode) and through agy's by-name `call_mcp_tool`; pi's
codemode and tool search, and omp's tool commands, run a REA tool as that
tool's own call. Arguments the guard cannot read are refused in every pane.
In every pane the guard confines (every role but `other`, and any cel
launch) a debugger command is held to an ALLOWLIST, not a denylist: each
piece (split at newlines and `;`) must be a gdb command that inspects,
breaks or steps (`info`, `print`/`p`, `x`, `bt`, `break`, `continue`,
`step`, ... - exact words, since gdb takes any unique prefix), a bare
`run`/`start`/`starti` of the session's own program, a rizin print,
analysis, info, seek, flag, search, step, register or breakpoint command, or
a shell escape (judged as that shell line). Anything else is refused:
arguments for the program in any spelling (gdb `ru x`, `set ar x`,
`-gdb-set args`, rizin `e dbg.args=`), code (gdb python, source, define,
eval, MI commands, an inferior call such as `p system(...)` or `$_shell(...)`,
an assignment; rizin `.`, macros, backticks, `@@c:`, `@e:`), rizin's
`ood`/`doo`/`dor`, and any rizin `e` but a read or an `asm.*` setting.
`observe_native_calls`' arguments for the open target are refused there
too. No one-off covers a REA call: a human-approved command runs in the
shell tool. Every other REA tool - analysis, passive browser, device,
install, export - and every other MCP server passes untouched. Codex, with
no hook, gets these REA tools switched off instead: `cel setup` and `cel
update` add them to `disabled_tools` in `[mcp_servers.rea]` of
`~/.codex/config.toml` (keeping the user's own entries, and their comments
on lines of their own above the rewritten one-line list), which REA's own
setup keeps. A tripwire like the rest: a Frida script that builds a command
at run time still runs it.

The guard reads a command line as bash does (`_guard_lines` in
lib/guard.sh), whichever adapter hands it in - all of them pass the tool
call's text as it is, newlines included, to `guard-classify.sh`. A newline
ends a command, like `;`, `&&`, `||`, `|` and `&`, so a command on a later
line is held to every rule the first line is. What bash runs nothing from is
data: a newline inside a quoted string, a comment, and a heredoc body
(`<<EOF`, `<<-EOF`, `<<'EOF'`) whose reader is a data sink - the command
given it and all it pipes into (a `while read ... done` loop included) are
cat, tee, `cel`, read, jq, echo, grep and their like, `git commit -F -` or
`gh ... --body-file -`, and no file it writes is run later in the line (as a
command, or through chmod, a shell, source, an interpreter). Any other reader
- a shell, python, node, perl, `$SHELL`, a loop running `$l` - makes the body
commands, and so does a string that is code for a shell (`bash -c`, `sh -c`,
`$'...\n...'` given to either, eval, ssh). An `eval` is read as the command
its arguments spell, as bash runs it: `eval` comes off the front as
`bash -c` does, its arguments' quotes go, and its string's own `;`, `&`,
`|`, `(` and `)` end commands, so every rule judges `eval "cd x; git push"`
as `cd x` and `git push` - quoted or not, at the top level, in a `$(...)`
or in a `bash -c` string. A `$name` or `${name}` anywhere in eval's text
that the line sets to a literal, or copies one into (`d=$c`, one hop), is
read as that literal (`c="git -C x"; eval "$c push && true"`);
a wrapper before eval (`command`, `env`, `sudo`, `FOO=1`) hides it from no
rule. Arithmetic (`$((..))`, `((..))`,
`$[..]`, a `[..]` subscript) opens no heredoc. A line it cannot be sure of (an
open quote or heredoc, a delimiter with `$`, `[` or `]`, a `<<` inside a
subscript) is read the cautious way, every newline a separator. The
orchestrator-class roles (orchestrator, root, core) are judged one command
at a time and the line takes the strictest verdict, so a sanctioned command
(`cel ...`, `gh pr comment|review ...`) allows itself and never what is
chained or written after it. The name tripwires (the forge token, a `CEL_*`
variable, the suite's environment, a team launch token) still read every
character, heredoc bodies included; the lib-file rules (`lib/forge.sh`,
`lib/qa-record.sh`) read the commands a line runs, quotes respected, so text
that only names one of their functions is data (`source <(...)` is the one
spelling still read as text). A classifier
that does not finish in time (`CEL_GUARD_TIMEOUT`, 10 s for the claude and
omp/pi adapters; OpenCode's 15 s) refuses the call in every adapter.

The binaries that see a token or decide a write are not the caller's to
choose. Every forge operation (`cel pr`, and the library under `cel pr
land`, the reviewer's PR facts and the steward) and every `cel team` verb runs
on `cel_tool_path` (lib/common.sh): the system directories, then this user's
`~/.local/bin` (its home read from `/etc/passwd`, not `$HOME`), never the
caller's `PATH`. The Forgejo token goes only to the system's `curl`, and `jq`
must be the system's; both refuse to run otherwise. Every `gh` call - `ws_gh`
with a workspace's token, and the plain ones in lib/afk.sh, lib/release.sh
and `cel gc` (through its bash bridge) - runs `cel_gh_bin` (system, then
`~/.local/bin`) through
`cel_gh_run`, which runs it on the tool path with `GH_PAGER=cat`: gh starts
git and a pager through `PATH`, and they inherit `GH_TOKEN`, so a git
planted first on the caller's `PATH` is never handed the token.
`tools/reviewers/retire.mjs` runs the gh, and the tool path, the bash side
resolved and passes as arguments; it reads neither from its environment.
That is for a GitHub repo: the bash side also passes the repo's forge and
owner/name (`forge_repo`), and a Forgejo repo's PR state is read with `cel
pr view` as the workspace - never from GitHub, whose mirror numbers
other PRs the same - and must name exactly that owner/name and PR. `cel gc`
judges a Herdr reviewer of a Forgejo repo the same way (`forge_pr_view`,
same checks; anything else is UNKNOWN, kept), a GitHub repo's by the
owner/name its workspace declares, and a repo no workspace resolves is
asked of no forge at all: UNKNOWN, kept, never guessed at by its name. Its
reviewer-checkout retention asks the same way, for the PR's state and when it
closed (`closed_at`, which `forge_pr_view` gives on both forges), and removes
a checkout only when that PR closed more than `CEL_REVIEW_CHECKOUT_KEEP_DAYS`
days ago, nothing stands in it or holds a file open there, no retained Rex
retirement packet cites it and it holds no untracked or modified file - at
most `CEL_GC_REVIEW_CHECKOUT_CAP` forge lookups a pass, the answers
remembered in `gc-review-checkouts.json` only to skip asking again.
Other caller variables (`GH_CONFIG_DIR`, `GH_EDITOR`, `BROWSER`, ...) still
reach gh - the environment is not scrubbed. The system directories are where
root installs the distribution's packages and are normally root-owned, but
`/usr/local/bin` is user-writable on some boxes (Homebrew, a chown), and a
`gh` or `yq` installed only under the home directory cannot be told from one
planted over it; so this is the least-bad rule - a prepended `PATH` or a
moved `HOME` no longer chooses the binary, a write over the installed file
still would. A `gh` that lives only in a mise, Homebrew or cargo directory is
now refused (gc reads that as unknown: kept). Under the suite tests stub
tools on `PATH` or as functions; `CEL_TOOL_PATH_REAL=1` runs the production
rule.

- **GitHub** is served through `gh` as the workspace's account (`ws_gh`);
  `CEL_FORGE_GH` is its test seam, honoured (as `CEL_WS_GH_BIN`, `GH` and
  `CEL_AFK_GH` are) only under the suite.
- **Forgejo** is served over its REST API with curl, as the account whose
  token is in `${XDG_CONFIG_HOME:-~/.config}/cel/forge/<host>.token` (mode
  600, owned by the user; the host as the descriptor names it, e.g.
  `forgejo.internal.token`). A missing token, or one open to the group or
  others, is refused by name before any request. The token is read only for
  a request to that exact host and reaches curl as a config line on its
  stdin - never in argv, a file or a log - and curl follows no redirect.
  `CEL_FORGE_CURL` is its test seam, honoured only under `CEL_TESTING` inside
  the suite; on
  a plain-http repo every operation says on stderr that the token is sent
  unencrypted. List endpoints are read page by page
  until a page comes back empty (a short page proves nothing: the server
  caps `limit`). Where Forgejo cannot say what GitHub says, the answer is the
  conservative one: a draft is the `WIP:` title prefix (added by
  `forge_pr_create` only where `policy.pr_open` is not `ready`; a WIP title
  under a ready policy is refused, and `forge_pr_ready` removes it);
  `mergeable: false` reads as `unknown`, never `conflicting` - Forgejo also
  answers false for a PR it has not (re)computed, as recorded on a clean
  fast-forward, and its API has no field that proves a conflict; a
  status's site-relative `target_url` is made absolute; Actions runs and jobs
  say their state in `status` with `conclusion` null; review `decision` is `approved` only for a non-stale,
  undismissed approval whose `commit_id` is the current head, and no
  reviewer's latest verdict requesting changes. Checks are the head's
  combined status (latest status per context). The base's required checks
  come from its branch protection: the exact rule, else every glob rule
  matching the branch; `unprotected` only on Forgejo's own 404 for the exact
  rule AND no matching glob, `unknown` on any other error, a glob this cannot
  evaluate, a context that is a pattern, or status checks on with no context
  named. A merge re-reads the head first and refuses a moved one before
  sending anything, then posts `Do: squash`, `head_commit_id` and
  `delete_branch_after_merge`.

`cel pr land` and `cel pr review` (`lib/solo.sh`), the steward's list of
solo PRs ready to land (`solo_ready_prs`) and the reviewer's PR facts (`cel
agent start reviewer`, `lib/run.sh`) speak to the PR's forge through these
operations, so a Forgejo repo opens, reviews and lands like a GitHub one: the
review verdict is Celestial's own (`.cel/solo-reviews.json`), bound to the
exact head; the reviewer's checkout and the local gate fetch
`refs/pull/<n>/head`, which both forges serve, and the local gate refuses
unless that ref is the head it ran on. Whether CI may stand in for the gate
is `land_ci_gate` (`lib/land.sh`): it takes `{number, head_sha, base_ref}`
and one `forge_pr_checks` read, so the base's required checks (GitHub
classic protection and rulesets, or Forgejo's branch protection rules) and
their latest runs on the head come from the same provider-dispatched answer.
`cel release` still calls `gh` directly; `cel gc` asks a Forgejo repo's PR of
`forge_pr_view` and a GitHub one's of `gh` as the workspace.

### Review policy: extra reviewers and QA agents

`lib/review-policy.sh` answers which reviewers a PR needs. Every PR has its
plain reviewer; `review.extra` (workspace-wide, and under a `repos[]` entry,
joined per slot) adds one per entry - a focus reviewer (`kind: review`, packs
in `core/roles/focus/reviewer/`) or a QA agent (`kind: qa`, packs in
`core/roles/focus/qa/`, the feature team's qa packs) -
whose path globs match a file the PR touches - both sides of a rename, as
`forge_pr_files` lists them (GitHub refuses a list at its 3000-file cap,
Forgejo is read page by page). The policy is read with `_yqr` from
`workspace.yaml` alone, never through the `workspace.local.yaml` overlay,
and nothing malformed is skipped: a bad entry, a `review:` that is not a map
or carries a key Celestial does not know (workspace-wide `runtime`, `model`, `thinking`, the retired `post`,
`extra`; per repo `extra`), or two `repos:` entries of one name fail the
read, and `cel doctor` reports the same errors (`review_policy_problems`). A
repo with no entry asks the forge nothing. `review` and `qa` are the kinds;
any other is refused.

An extra agent is a reviewer row of its own, keyed by its SLOT `<kind>-<focus>`:
alias `<repo>-pr-<n>-<slot>`, checkout (`<reviews>/<repo>-pr-<n>-<slot>`),
registry row (`focus` and `kind` - absent for `review` - beside workspace,
repo and PR in the key), and verdict slot (`<repo>#<n>/<slot>`
in `.cel/solo-reviews.json`, written only by a caller whose launch says it is
that alias: `CEL_ROLE=reviewer` and `CEL_INBOX_ME`, which also binds `--by` on
the plain slot. On Herdr that is the launch environment, the same trust as
the author guard; a Rex reviewer is bound by its receipt through
`cel_assert_reviewer_identity`). A `review-` and a `qa-` slot never share a
name, and `review_alias_free` refuses any focus whose 32-character alias is
another agent's of either kind. `reviewers_discover` reads the kind and focus
from the checkout a pane stands in, so a name cut to 32 characters still says
which. `cel gc` closes it on the same facts as the plain reviewer - its PR
closed, or its own slot approving the current head - and
`tools/reviewers/retire.mjs` finds a Rex one's round - and, once its PR has
ended without its approval of the final head, its own last verdict - by its
alias in either key.

A QA agent (`cel agent start reviewer --qa <focus>`, role `core/roles/pr-qa.md`) runs
as a reviewer - guard class, budget class, registry and retirement are the
reviewer's - but uses the change instead of reading it: `cel serve preview
<repo>#<n> --qa <focus> --head <sha>` (`lib/preview.sh`) builds the head from
the repo's `preview:` block in a preview of its own
(`preview-<repo>-pr<n>-qa-<focus>`, its own checkout under `.cel/previews/`,
`env -i`, a `cel serve` unit), refusing any other head. Its verdict may also
be `blocked` (it could not run the change; `--note` says why), never counted
as an approval; `approved` and `changes` carry `--evidence` files named with
the head, copied to `.cel/qa-evidence/<repo>-pr-<n>/<slot>/` and listed in the
verdict. Its model resolves `role_profiles.qa`, then `role_profiles.reviewer`,
then `review.model`. Retiring it (`reviewer_checkout_release`, which `cel gc`
calls for a closed PR, a gone pane and a finished QA agent;
`cel gc retire-target` for Rex and `cel pr land`) stops that preview and
removes its checkout through `preview_qa_stop`, and releases the agent's own
checkout (a Rex one keeps it as native evidence); the steward's
`preview_sweep` still stops any preview of a closed PR.

One rule decides "approved": `solo_plain_approval` (the recorded verdict or
the forge's decision, at the head) and `solo_extra_approvals` (each required
extra agent's own verdict at the head, computed from the PR's files at
that moment, `blocked` never an approval; a hand-started one that is not
required counts only when its `changes` is at the head, and then blocks).
`cel pr land`, `solo_ready_prs` (the steward's land nudge) and `cel pr
approvals` (the dashboard's PR approval) all call them. The rule is written
once, as jq definitions (`_SOLO_RULE_JQ`, lib/solo.sh); `cel pr approvals`
decides every ref it is given in one jq program over one read of each repo, and
the dashboard asks it only for the PRs of solo products, since cel answers any
other product's PR `n/a`.

Every `CEL_ROLE=reviewer` - plain, focus and QA - is one guard class,
decided by that launch role before the cwd-derived role (`_guard_reviewer`):
git, cel and gh are allowlists for it (git read verbs after any global
option, `-c` refused, `fetch` only into remote-tracking refs; cel `solo
review|approvals`, `review sync` - the one door that moves its own checkout
to the PR's current head, `lib/review.sh`, refused to every other role -
`inbox`, `preview`, `serve list|start|stop`, forge and fleet reads, and
`cel box build-slot -- cargo test|clippy|fmt --check` from its own checkout
(`_guard_reviewer_slots`); gh reads and comments), herdr agent and pane
writes and forge writes by hand are refused, and
`guard_override_honoured` gives it no one-off
override. A QA preview's evidence binding, private `HOME` and stop retry live
in `lib/solo.sh` (`cel pr review --qa` needs the slot's preview record at
that head; evidence is copied with sha256 and size) and `lib/preview.sh` (a
failed stop keeps the record; `preview_sweep` stops a QA preview whose owner
is no longer live).

### Who owns a repo's PRs (`repos[].lane`)

`ws_repo_pr_owner` (`lib/workspace.sh`) is the one answer to "who owns repo
R's PRs": the lane `repos[].lane` declares (mailbox `<product>-<lane>`, the
name `cel agent start solo --lane` takes), else the product's agent. It reads the
committed `workspace.yaml` only (`ws_repo_lane`); the `workspace.local.yaml`
merge keeps only `role_profiles` inside a `repos[]` entry, so no overlay can
set or move it. A value no lane can have (not a string, not a valid lane name,
or a mailbox the 32-character cut would change) names no lane. Its callers:

- the steward's per-PR nudges, all through `_steward_pr_nudge`: the review
  sweep's approved, changes-requested, failing-checks and unticketed nudges
  and the solo sweep's ready-to-land and recorded-`changes` ones. A declared
  lane that is not running (`run_lane_running`, `lib/run.sh`: no roster agent
  with its name whose cwd is its own `.cel/solo/<product>/lane-<lane>`) hands
  the nudge to `<product>-orch`; the first such nudge per PR head carries a
  note naming the lane and its start command, and the note is recorded as
  said (`lane-down-<ws>-<repo>-<pr>-<head>`) only after that send succeeded.
  An unreadable roster proves nothing, so the lane's mailbox keeps the mail;
- the reviewer brief (`_run_reviewer_solo_brief`, `lib/run.sh`): a reviewer
  of a lane-owned repo's PR sends findings to that lane whoever started it;
  elsewhere to the solo agent that started it, else `<product>-orch`. When
  the lane is not running at reviewer start, the findings still go to the
  lane (its work; its mailbox keeps them, and the brief is written once while
  a lane comes back) and the brief also asks for the verdict line to be
  copied to `<product>-orch` saying the lane is down;
- the rendered policy, which names the lane on the repo's line and in the
  `pr review` line.

`cel pr land` addresses no agent (its refusals name reviewers and start
commands), so it needs no owner. `doctor_repo_lane_lines` (`lib/doctor.sh`)
warns about an invalid value and about a lane with no lane-state record
(`.cel/solo/<product>/lane-<lane>`, made at its first launch).

### Whose PRs are the product's own (`repos[].pr_authors`)

`solo_pr_author_ok` (`lib/workspace.sh`) is the one answer to "is this PR ours to
review and land": `own` when the workspace's account on the forge opened it,
`listed` when its author is a login `repos[].pr_authors` names for the repo
(`ws_repo_pr_authors`, `lib/workspace.sh`), else no. It reads the committed
`workspace.yaml` only, like `repos[].lane`, and matches exactly as the forge
reports the author (gh: `app/<name>` for a GitHub App, the plain login for an
account; Forgejo: the plain login) - never normalised, so a human `<name>`
cannot pass as `app/<name>`. An entry that is not login-shaped
(`_WS_LOGIN_RE`: login characters, an optional `app/` prefix) names nobody,
and `doctor_repo_pr_authors_lines` fails it. Its callers:

- `cel pr review` records an approval only on such a PR, and its refusal
  of any other names the `pr_authors` line to add (`solo_pr_author_hint`);
- `cel pr land` refuses any other PR the same way, and for a `listed` one
  adds `PR-author: <login> (allowed by repos[].pr_authors)` to the squash
  body above `Landed-by:`; every other check is unchanged;
- `cel serve preview` and `cel qa record` (`lib/preview.sh`, `lib/qa-record.sh`) refuse a stranger's PR the same way on Forgejo,
  before any of its code is fetched, and the steward's QA tick skips it; on GitHub they do not ask this (unchanged);
- the steward lists open PRs once per repo per tick (`solo_owned_prs_load`):
  one forge list per author - `@me` and each listed login
  (`solo_pr_list_authors`, read into an array, never word-split) - merged by
  number, newest first. For a GitHub repo the one gh call also carries the
  review sweep's fields, so the review sweep, `solo_ready_prs` and the
  recorded-`changes` sweep share it (the tick sets `_SOLO_OWNED_REUSE=1` and
  loads in its own shell; the two solo lists read it from their subshells).
  An author whose list cannot be read is skipped with a warning; the repo is
  dropped for the tick only when no list could be read. No land acts on a
  list: `cel pr land` re-reads the PR it is given.

`cel pr approvals` decides no ownership: it reports the reviews `cel pr
land` would count for any PR it is given, so a listed author's PR reads the
same as the account's own.

### Read-only repos (`repos[].read_only`)

A repo the workspace only reads is declared with `read_only: true` on its
`repos[]` entry (`ws_repo_read_only`, `lib/workspace.sh`). `ws sync` clones it
and the commands that read a repo's PRs still read it, so scouts and reviewers
see it as they see any repo. What it refuses is writing:

- `cel pr open`, `ready`, `close` and `land`, `cel ci rerun` (a job of the repo's forge) and `cel afk rebase-retry` (a worktree of
  it) refuse it by name, before any forge call or push, so nothing is written. A process with no agent mark (a person at their own
  shell) is not refused by these commands on this account; every other check a command makes still applies to it.
- The guard refuses, for every agent role, a write that reaches the repo. A write reaches it by the checkout it runs in (its own, a
  worktree's, one a `cd` before it named, or `git -C` / `--git-dir` / `--work-tree`); by a word or an environment value that names it
  (`owner/name` in a URL or an API path, `--repo`, `-R`, `-r`, `GH_REPO=`); or by where a `git push` really goes: the remote it
  names (by a word, after `-o`, or by `--repo`) - or, naming none, the one git pushes to (the branch's pushRemote,
  `remote.pushDefault`, the branch's remote, else origin) - is followed to the url git pushes to in the push's own checkout or
  clone: its pushurl over its url, `url.<base>.insteadOf` and `pushInsteadOf` applied, a url given in a remote's place rewritten the
  same way. A change to that earlier on the same line only adds to where the push goes, since the guard cannot tell whether it
  runs: a remote added (`git -C <checkout> remote add`), re-pointed (`set-url`), given a url, pushurl,
  `insteadOf` or `pushDefault` by `git config`, or made by a clone is judged as the push's own `-c` as well as the checkout's
  config as it is, refused if either reaches a read-only repo - so a change pointing a push away from one is refused too. When
  the change is to the push's own checkout's config (the checkout, a worktree of it, or `--global`), the refusal says to run the
  change and the push as two calls; when it is to another checkout, it says the push reaches the read-only repo whatever that
  change does (a change after a `cd` may still run where the line started, since the `cd` may fail, so it gets the first
  answer). A name no remote has is not refused: git fails that push itself. A git command whose verb is an alias is judged as
  the command the alias stands for: the alias is read from the checkout's config, the user's and the command's own `-c`, chain
  by chain, and never run (a shell alias `!git push ...` is read as that push; one that does more is a push from an unknown
  place). A chain longer than 16, an alias `--config-env` could give, or a verb that is no builtin on a line that can change
  git's config (below) is a push from an unknown place too: git has no chain limit, and the guard's own git cannot read an
  environment the line sets. Builtins have no alias and are not looked up; nor is anything in a workspace with no read-only repo.
  A remote is read with one git call (two for a push naming none), memoised per guard call. The guard reads the line as the shell will run
  it: a variable the line sets stands for its value (`r=owner/name; gh -R "$r" pr create`, `export GH_REPO="owner/name"`,
  `d=<checkout>; git -C "$d" push`); an `eval` is the command its arguments spell (`eval "git -C <checkout> push"`, its directory
  from a substitution or not, inside a substitution too, and past four deep a write through eval is still a write), and a
  `$name` or `${name}` anywhere in eval's text that the line sets to a literal - or copies one into, one hop (`d=$c`) - is read as
  that literal (`c="git -C <checkout>"; eval "$c push"`, every literal the line gives it, up to 64 texts; a value with a quote
  the text cannot hold, or a backquote or backslash outside double quotes in eval's arguments, stays as written); a `find -exec` command runs in the directory `find` runs in, and a `-execdir` one in a directory the
  guard cannot tell; and a `$(...)` or backquoted command whose text names the repo (owner and name, a URL, or the name as a path's last
  part) refuses the line, and a write inside a substitution is judged as the write it is, to four substitutions deep, its directory spelt out as a bare command's is; a line nested over four that writes (a command in it, at any depth, is one of the writes below, or the guard cannot read it) is refused where the workspace has a read-only repo, and a nested read is never refused, at any depth. The writes are a `git push`;
  `gh` writes, judged by their verb (any verb that is not a read, with gh's flags before the verb skipped); `gh api` writes (a request
  body, a method other than GET with fields, a graphql mutation, or a graphql query read from a file); `tea` writes (issues, pulls,
  releases, repos, branches, labels); and `curl` writes to a forge API. Owner and name compare in any case. Reads stay open: `gh pr
  view`, a `gh api` GET (its fields are the query), a graphql query with no mutation, `curl -G`, `git fetch`, `tea pr list`.
- Fail closed: in a workspace with a read-only repo, a write whose directory or remote the guard cannot work out is refused, since it
  cannot tell which repo the write reaches: a `git push` whose remote is a variable the line does not set, a command's output with
  no path in it, a `git push` in a checkout whose `workspace.yaml` cannot be read; a git command whose `-C` is one of those; a
  `find -execdir` command; an `xargs -I` path; and a `git push` on a line that can change git's config or where git reads it:
  any `GIT_*`, `HOME` or `XDG_CONFIG_HOME` the line sets, however (an assignment of its own or env's, `export`, `read`, `for`,
  `printf -v`, `declare`, ...), a `git config` write, or a write to a config file (`.git/config`, `config.worktree`,
  `~/.gitconfig`, `~/.config/git/config`, or a bare `config` written in a `.git` folder). Quoted prose is not read as such a
  change: a commit message or title naming `HOME` or `.gitconfig` beside a push is data, while a shell's `-c` string, eval's,
  a `$(...)` and a quoted path still count. Also a push from a checkout the line makes or moves (`git worktree add`, `git
  clone`, `cp`, `mv`) or one that does not exist; a change on the line to where a push goes that the guard cannot follow (a
  remote renamed, a url deleted, a key unset, a section renamed or removed, an include, an edit, a config file of its own); and a
  graphql mutation (its target is a node id the guard cannot read to a repo). Each refusal says why, and what works instead:
  the push in a call of its own (the variable refusal names the variables that count), or the change and the push as two calls.
- The dashboard lists none of its PRs, risk calls, cards, backlog links, verdict heads or evidence, or counts, and Land all refuses one
  (`lib/dash.sh`, `tools/dash/v2.mjs`). A card is withheld when its structured PR refs name such a repo; its free text is not read. The
  Risk checkpoint page's counts leave its records out (`gate.py page --exclude-repo`).
- Limits, which the guard does not cover: a `GH_REPO` or other variable set outside the line (exported in an earlier command, or in a
  file) - and so a `GIT_CONFIG_PARAMETERS`, `HOME` or other variable an earlier call exported, which the agent's next git reads
  while the guard's own git reads of aliases and remotes do not; a `gh` or `curl` write whose repo is such a variable, or a command's output that names no repo; a name built by parameter
  expansion the line does not resolve (`${r%-x}`); a remote that a script adds, or a checkout whose git config the guard cannot read; a
  `curl` or `gh` write whose URL or repo is built at run time; scripts, including one a `find -exec` runs (the guard reads the command
  line, not a script's body); an API write through a tool the guard does not parse (a script with its own HTTP client and a token); and
  a write from a process the guard never sees. The flag itself is `workspace.yaml`: whoever can change its `read_only` can clear it, so
  that file's changes are the review.

A value that is not `true` or `false` is read-only too (fail closed), and
`cel doctor` names it. A workspace.yaml that cannot be read is read-only as
well. Both are the same rule in every reader.

## Credentials

Workspace `env:` and gitignored `env.local` layer over the caller's environment.
Each steward workspace sweep has its own subshell: one workspace's override
cannot become another's fallback or mutate the parent. Provider quota caches
are keyed by provider and credential fingerprint rather than workspace order.
Linear and quota HTTP requests keep credential headers out of curl's argument
list. A signed-in subscription is identified by where the credential lives
(`claude/pi`, `claude/claude-code`, `codex/<account id>`,
`gateway/<provider>/<id>`), never by a hash of the token, so a token refresh
overwrites one cache entry instead of inventing an account. A vault sign-in's
entry is also named by its sign-in file, so two sign-ins that share an email
keep two readings; `cel quota`,
`cel fleet --json` and the dashboard all render that
one list, and no token is ever printed. Credentials still exist in process environments/memory; the local user
and root are trusted. Linear's private temporary header file is removed on
normal exit and handled signals, but cannot promise cleanup after SIGKILL.

## HTTP surfaces

`tools/pages/server.mjs` runs in two distinct modes. The private listener
provides a document shell, revisions, feedback and promotion/revocation.
Published HTML runs in a same-origin iframe and is trusted active content.
Feedback strings are rendered as text, not HTML. The public listener serves
only a live token/document pair; no directory listing, session or control API
is available there. Public links are bearer capabilities: anyone holding one
can read it until expiry/revocation, and revocation cannot retract saved copies.

`tools/dash/server.mjs` is one server for the box: it renders every
registered workspace (`/api/state?ws=<name>` reads one), serves the factory
app (`tools/dash/app`, built with Vite on UI SDK; the build in `app/dist` is
committed, so a box serves what it pulled with no npm at install) at `/`
and each screen's path, keeps the classic page at `/classic` for one
release, and invokes existing CLIs for
state and control. An absent inbox produces a complete empty state. Fallible
response construction finishes before headers; late failures are contained
without trying to send a second status line.

How often the dashboard reads a source depends on whether the source is files:

- **Files** (receipts, mail, backlogs, run records, sandbox receipts and
  spend): read again when a stat of them shows a change, and otherwise at most
  every five minutes. An ask with nothing changed starts no process. `cel
  fleet` and `cel agent list --resources`, which Home shows beside the roster,
  follow a change within 30 seconds.
- **Network sources** (nothing on disk to watch): one read in flight, on a
  timer. Providers' usage (`cel quota`) every 30 seconds, PR approvals every
  120 seconds, the forge's PR lists every ten minutes. When `cel pr open`,
  `close` or `land` changes a PR, cel's own PR-changed marker clears that
  repo's lists early.

Both private surfaces use `tools/http-security.mjs`: exact configured
Host/Origin checks and a per-process CSRF token. `GET /api/session` is the
trusted automation handshake, not a login. The public pages tier intentionally
accepts dynamic tunnel hostnames but never exposes those controls. See the
[private HTTP services](what-lives-where.md#private-http-services) for configuration and the
[security policy](../SECURITY.md) for the trust boundary.

## Installation and release

Fresh installs consume explicit versions/checksums and plugin Git commits.
Existing executables and unrelated plugin installs are retained. Distribution
packages, transitive/build dependencies and future upstream self-updates are
not a hermetic lock. Source/ref overlay conflicts and installation failures
are reported to the caller rather than silently skipped.

The public release gate combines behavioral tests, a generic source/history
scanner, an independent credential scanner, and an external private vocabulary
scan performed by the release owner. GitHub discussions, pull-request refs,
release assets and metadata need separate inspection: a clean current tree
cannot establish that old repository surfaces are safe to publish.

Only one test suite runs on a box at a time. `tests/run.sh` takes an exclusive
`flock` (`$CEL_SUITE_LOCK`, else `$XDG_RUNTIME_DIR/cel-suite.lock`, else a
per-user file under the temporary directory) before the first test file and
names the live holder while it waits; `cel-verify` queues on the same lock and
starts its `--gate-timeout` clock only after acquiring it, recording the wait
as `gate.waited_secs`. The lock is held by an open descriptor, so process exit
releases it and no stale state survives an interrupted run. `--no-lock` and
`CEL_SUITE_LOCK=none` opt out; a filtered run does not. The steward reports a
lock held past `CEL_SUITE_HOLD_WARN_SECS` and never breaks it. The waiting
runner, the steward and `cel doctor` all name the holder the kernel reports
(`suite_lock_live_holder`: a FLOCK in `/proc/locks` on the file's inode,
confirmed by a FLOCK `lock:` line in the fdinfo of a descriptor whose link is
the lock file's path, else `fuser`), never the pid written in the lock file
and never by `stat`'s device number. The steward dates the hold from that
process's start or from when it was first seen holding; the runner's holder
record names the agent only when its pid and start time match.
