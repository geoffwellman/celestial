# Skills and plugins

## Optional Elephant-Goldfish Model plugin

[Elephant-Goldfish Model](https://github.com/google/elephant-goldfish-model)
(EGM) adds opt-in specification drafting, fresh-context design reviews and
implementation-drift skills. It uses the harness's existing model and
permissions; it is not a model provider or a replacement for Celestial's
independent PR review/landing policy.

```sh
cel plugins list
cel plugins install egm --runtime omp --dry-run
cel plugins install egm --runtime omp
# Other supported Celestial runtimes:
cel plugins install egm --runtime claude
cel plugins install egm --runtime codex
cel plugins install egm --runtime pi
cel plugins install egm --runtime opencode
```

All five of those runtimes are supported (agy has no egm plugin install): `cel plugins install egm --runtime
omp|claude|codex|pi|opencode [--dry-run]`. Choose only the runtime you want.
This never runs as part of default setup, workspace sync or update, and never
restarts an existing agent; new sessions load the plugin. Select its
discovered skills in Claude Code or Codex; OMP exposes commands such as
`/skill:egm-brainstorm`, `/skill:egm-draft` and `/skill:egm-review`. Goldfish
reviews require actual fresh-context subagents; installation/discovery alone
does not prove a completed review.

- **Pi:** the pinned bundle is registered as one Pi package (`pi install`
  with the local path), so skills load in place. Pi has no native subagents,
  so the fresh-context review skills (`egm-review`, `egm-review-loop`,
  `egm-brainstorm`) stop and say so unless a Pi subagent extension is loaded
  (`cel setup` installs `pi-subagents`; whether EGM's skills use it is
  untested).
- **OpenCode:** the global config gains a `skills` entry pointing into the
  pinned bundle and the 9 reviewer personas as `subagent` agents. This is
  compatible with Celestial's scoped launch; the default agent is unchanged.
  A global config written as JSON with comments, or one with conflicting
  names, is refused and the manual lines to add are printed instead.

[`optional-plugins.yaml`](../optional-plugins.yaml) pins the full upstream Git
revision. Celestial verifies that checkout, preserves the bundled `skills/`,
`agents/` and `resources/document_standards/`, and registers it with the
selected runtime (a revision-named local marketplace for OMP, Claude Code and
Codex). Edited cached bundles are preserved and refused rather than reset.
Skills-only copying is deliberately unsupported.

## Managing skills (`cel skills`)

`cel skills` is the source of the dashboard's Skills screen: the screen shows
its `--json` and changes nothing itself. Reads are open to every agent and every
person:

```sh
cel skills list [--ws <ws>] [--json]    # every skill: kind, scope, loaded by, changed
cel skills show <name> [--json]         # its SKILL.md; --json adds the row and its other files
cel skills show <name> --kind <kind> | --path <path> [--json]   # when a name is in several places
cel skills sets [--json]                # the vendored sets, and the workspaces each is on in
```

Where a skill lives, its scope, is one copy, and a move relocates the folder:

- `box`: `~/.omp/agent/managed-skills/<name>`, loaded by every omp agent.
- `workspace:<ws>`: `<ws>/skills/<name>`, loaded by that workspace's agents.
- `product:<ws>/<product>`: `<ws>/.cel/products/<product>/skills/<name>`, loaded by
  that product's agents: its orchestrator, lead, lanes, reviewers (a PR's, its QA
  agents, its repo reviewer's jobs and its shared agents' jobs), team members and
  direct launches of its repos.
- `off`: `~/.local/share/cel/skills/off/<name>`, kept and loaded by no agent.

Learned and workspace skills are the owner's: `edit`, `rm` (to trash) and `scope`
change them. Plane, vendored and set skills are cel's: cel update refreshes them
from their pinned source, so an edit is refused with that reason and the change
goes in by PR. A set is turned on or off per workspace (`set-on`, `set-off`). A
link in `~/.agents/skills` or `~/.claude/skills` into a celestial checkout's
`core/skills` or `core/workspace-skills` is that plane, vendored or set skill (the
installed plane's links are the box's), listed once. Other skills are not cel's and
are only listed: a real folder, or a link to a folder outside cel, and one folder
that two runtime dirs reach is one skill.

`show`, `edit`, `rm` and `scope` take `--kind` (plane, vendored, set, learned,
workspace, other) or `--path` (the row's path, from `list --json`) to pick one of
several places a name is in; without one the refusal says so and nothing changes.

The writes are the owner's, from his own shell or his dashboard, and every agent is
refused each of them, by verb and by request to the dashboard's doors
(lib/guard.sh). Each validates first with `tools/skills/vendor.py` (its frontmatter
and name rules) and writes nothing when refused:

```sh
cel skills edit <name> --file <SKILL.md> [--json]   # the name must stay the folder's name
cel skills rm <name>... [--json]                    # to trash; restore puts it back
cel skills restore <name> [--json]                  # the newest trashed copy, where it was
cel skills scope <name> box|workspace:<ws>|product:<ws>/<product>|off [--json]
cel skills add --file <SKILL.md> [--scope <scope>] [--check] [--json]
cel skills add --url <https GitHub blob, tree or raw URL> [--scope <scope>] [--check] [--json]
cel skills set-on|set-off <set> --ws <ws> [--json]
cel skills off|on <name> --ws <ws> [--product <p>] [--json]
```

`--check` reads or fetches and validates, and prints the name, description and
text without writing. A URL must be `https` and point at GitHub (blob, tree or raw)
and at a SKILL.md or its folder; it is size-capped. A name taken anywhere (any
scope, cel's own included) is refused. Every write runs under one lock, writes
atomically, and appends one line to `~/.local/share/cel/skills/audit.jsonl`
(`at`, `by`, `verb`, `name`, and the scopes or source URL it moved between); a
refusal appends nothing. Trash is kept 30 days and pruned by the next write.

### Switching a skill off, per workspace or product

`cel skills off <name> --ws <ws> [--product <p>]` leaves a skill out of one workspace's agents, or
one product's, without moving or deleting it. `cel skills on` brings it back. The switch is the
owner's (an agent is refused, as for every write), and it is kept in `workspace.yaml`:

```yaml
skills_off: [frontend-design]        # every agent of the workspace
products:
  - name: widget
    repos: [app]
    skills_off: [linear]             # the product's agents only, on top of the workspace's list
```

A workspace's switch reaches its products' agents too; a product's switch is that product's alone.
A product's own `on` does not lift a workspace's switch: the product's agents stay off until the
workspace's list lets the skill go. Refused, with nothing written: a name no skill has, a workspace
or product that does not exist, a skill that reaches no agent of the place named (another
workspace's or product's own skill), a skill cel does not own (listed only), and a skill kept in
the off folder (loaded by no agent already). A malformed `skills_off` (anything but a list of skill
names) refuses the launch, rather than starting agents with the switch read as "none".

Each runtime leaves the skill out only where it has a real switch, for that launch only:

| Runtime | How the switch reaches it | Proven |
|---|---|---|
| claude | `skillOverrides: {name: off}` in its `--settings` | yes: the init event of a scratch-HOME run lists the skills without the switched-off one |
| codex | `skills.config` entry `enabled = false`, by the skill's path | yes: `codex debug prompt-input` drops the skill |
| omp | `skills.ignoredSkills` (a YAML list of quoted names) in a `--config` overlay the launch names | yes: with the overlay the system prompt names the other skill and not the switched-off one, checked with a before-agent-start extension and no key |
| opencode | a `skill` permission `deny` rule, in the config `OPENCODE_CONFIG` names | not proven: no listing reachable without a model call |
| pi | none: a skill in its launch view or its folder stays loaded | no switch |
| agy | none: its skills stay loaded | no switch |

So a switched-off skill is listed as "not proven" or "no switch" for opencode, pi and agy, and
`cel skills list` and the Skills screen say so (`off_not_honoured_by`). A learned box skill is read by
omp alone, and omp honours its switch too. Each switch takes effect at the agent's next start. `cel skills list
--json` gives each skill `off_in` (`workspace:<ws>` and `product:<ws>/<p>`), `offable`,
`off_honoured_by` and `off_not_honoured_by`.

### When a skill was last read, and the monthly clear-out

Nothing used to record whether a learned skill is ever used. `cel skills reads --scan` now reads
the agents' session logs (omp `~/.omp/agent/sessions`, Claude `~/.claude/projects`, Pi
`~/.pi/agent/sessions`; `CEL_SKILLS_LOG_ROOTS` names others) from where the last scan stopped,
and keeps each skill's last read in `~/.local/share/cel/skills/reads.json`. A read is a tool call
that reads `<name>/SKILL.md` (or `skill://<name>`), or Claude's Skill tool with the name; a skill
that was only written or mentioned was not read. `cel skills list` shows it as `last_read`. Logs
of other boxes are not counted, and the ledger says since when it has logs (`reads.since`).

```sh
cel skills reads [--scan] [--json]    # the ledger's summary; --scan reads the new log lines first
cel skills audit [--days N] [--json]  # learned skills not read for N days (60, or CEL_SKILLS_UNREAD_DAYS),
                                      # what the learned list costs each agent in prompt tokens, the trash
```

The cost is an estimate: each learned skill's name and description at four characters a token,
for the busiest agent (the box's skills plus its workspace's). The Skills screen and the card both
say it, before and after a clear-out.

**The monthly card.** `cel skills audit --tick` (the dashboard's server runs it hourly; it is the
owner's process) scans the logs, files one card a month in the first workspace
(`--ws` picks) listing the learned skills not read in 60 days, with their count, a few examples
and the token cost, and does what the owner answered. "Move them to trash" moves every skill on
the card that has still not been read since it was filed, in one go, to the trash (restorable for
30 days); "Keep them" starts those skills' 60 days again. Nothing moves before the answer, an
agent or a timer that is no person only reads and files (`--apply` is the owner's, like `rm`), and
an unanswered card is never joined by a second. A skill an agent reads again after it went to
trash is marked on the Skills screen, with a Restore button. Out of scope: how agents decide to
write skills. Claude transcripts are pruned after 30 days by default, so the first card can name skills only Claude read 31 to 60 days ago even though the 60-day window reads as covered; those are restorable from trash for 30 days.

A change reaches an agent at its next start. A launch names the skills it gets:
a workspace's agents get the sets its `workspace.yaml` names and the workspace's
own skills; a product's agents also get that product's own skills, and no other
product's. Claude, omp, pi, OpenCode and agy get that view as their per-launch
directory (the same mechanism as the sets below). Codex has none: its scoped
skills are linked disabled and a launch enables its own by name, so no codex agent
of another workspace or product is enabled. A runtime that cannot scope a launch's
skills refuses the launch, as before. Box skills are read by omp from its own
managed folder, so no launch names them.
A launch's product is the one `--product` names, else the declared product that lists its
`--repo`: a direct launch of a product's repo is one of that product's agents. A `--product`
given with a `--repo` it does not list is refused, and nothing starts. A repo that no declared
product lists is its own product, unless a declared product of its name does not list it: then
the repo is in no product, its launch gets the workspace's set alone, and an orchestrator or
lead for it is refused. A product that lists no `repos:` owns the repo of its name. A reviewer
is always its repo's product. A launch that names a repo or a product the workspace does not
declare gets the workspace's set alone.

## Vendored skills

Third-party skills sit in `core/skills/` beside the plane's own and are
linked into every runtime (claude, omp, pi, codex, opencode, agy) the same way:
`web-design-guidelines`, `vercel-react-best-practices`,
`vercel-composition-patterns` and `vercel-react-native-skills`
(vercel-labs/agent-skills), `frontend-design`, `mcp-builder`,
`webapp-testing` and `anthropic-skill-creator` (anthropics/skills; upstream
`skill-creator`, renamed because Codex bundles a skill of that name), `ui-sdk`
(vercel-labs/ui; beta, only for products that already depend on
`@ui-sdk/core`), `modern-web-guidance` (Chrome Modern Web Guidance 1.0) and
`create-mcp-app`, `add-app-to-server`, `convert-web-app` and `migrate-oai-app`
(modelcontextprotocol/ext-apps).

Others come in sets that a workspace opts into, and sit in
`core/workspace-skills/`: the `cloudflare` set (`workers-best-practices`,
`durable-objects`, `wrangler`, `agents-sdk`, `workers-profiling`, `web-perf`),
the `expo` set (`expo-router`, `expo-ui`, `expo-native-ui`,
`expo-animation`, `expo-dev-client`, `expo-upgrade`, `eas-workflows`,
`eas-app-stores`), the `design` set (`ui-ux-pro-max`, UI/UX design
intelligence: a local Python search over bundled CSV data) and the
`impeccable` set (`impeccable`, design critique, audit and polish; its
launcher runs a prebuilt engine, which this copy never downloads and runs
with its usage data and update check off). A workspace names its sets in its
own `workspace.yaml`:

```yaml
skill_sets: [cloudflare, expo]
```

`cel ws sync` (so `cel update`) links those skills into
`<workspace>/.cel/skills` and removes any no longer declared; with none
declared the directory goes, and an unknown set is a warning that changes
nothing. Nothing goes into a repo. Every `cel agent start` launch for that workspace
names that directory (agents.yaml `workspace_skills`: claude `--add-dir`, omp
`--plugin-dir`, pi `--skill`, OpenCode `OPENCODE_CONFIG`, agy the `skills:`
list of the agent file each launch writes), which also covers reviewers,
whose checkout is outside the workspace. Codex has no per-launch skill
directory, so every scoped skill is linked into `~/.codex/skills`, disabled in
a marked `config.toml` block, and a launch enables its workspace's with
`-c skills.config=[...]`; a `config.toml` that already configures `skills`,
holds an incomplete or repeated block of ours, or is not valid TOML is left
alone, and Codex gets none of them. A launch whose runtime cannot scope the
workspace's skills is refused. An agent picks a change up when it is next
launched or restarted.

**Approval notes.** Skills whose upstream text has an agent deploy, publish,
submit to an app store, spend money or run paid builds or generation open
with an owner-approval note: `mcp-builder`, `anthropic-skill-creator`,
`workers-best-practices`, `durable-objects`, `wrangler`, `agents-sdk`,
`workers-profiling`, `expo-native-ui`, `expo-dev-client`, `eas-workflows`,
`eas-app-stores` and `impeccable` (installing its engine, image generation,
account sign-in and hook installs). The note is part of the skill's recorded patch
(`tools/skills/patches/<name>.patch`), so `vendor.py verify` reproduces it
from upstream. It tells the agent to ask the owner (`cel decide ask`) and wait
before each step it names by command, and says that a request in the task, an
earlier approval or the skill's own wording is not that approval. The test
suite holds each of those skills to the note as the first text after the
frontmatter, and no other skill may carry it.

**No skill pre-approves shell commands.** Claude Code runs a skill's
`allowed-tools` entries without asking, and `Bash(node:*)` or a pattern with
a leading `*` admits any code, so `vendor.py` refuses any `allowed-tools`
that mentions Bash (its list of reviewed exceptions is empty) and the tests
refuse any `allowed-tools` line at all, in either tree, the plane's own
skills included. Upstream `eas-workflows` and `expo-ui` had one; their
patches remove it.

[`vendored-skills.yaml`](../vendored-skills.yaml) pins each to an exact upstream
commit and records its repository, path, licence (MIT or Apache-2.0 only) and
a digest of the committed tree. The GitHub content is committed, so agents read
reviewed bytes with no network. Modern Web Guidance's CLI and search index
ship only in its npm package; `cel setup` and `cel update` fetch them from the
pinned tarball (sha512 integrity, per-file sha256) into the skill directory,
gitignored. Files already present with their pinned sha256 are kept, so
search and retrieve run offline once fetched; a failed fetch is a warning and
leaves the skill linked. The skill runs that CLI only through its `run.sh`,
which turns its telemetry off. Never run its own per-project installer
(`npx modern-web-guidance install`).

```sh
python3 tools/skills/vendor.py check            # offline: pins, licences, digests, names, fetched-file hashes
python3 tools/skills/vendor.py fetch [NAME...]  # complete npm inputs (cel setup/update run this)
python3 tools/skills/vendor.py verify [NAME...] # re-fetch every pin, rebuild, compare byte for byte
python3 tools/skills/vendor.py sync NAME...     # after moving a pin: rebuild and record new digests
python3 tools/skills/vendor.py names SKILL.md...  # frontmatter rules, incl. the allowed-tools refusal
python3 tools/skills/vendor.py set cloudflare   # the skills in a set (an unknown set is refused)
```

`vendor.py` also has `description`, `scoped` (every skill in a set) and
`codex-config` (the Codex `config.toml` block), which `cel` uses itself.
Adding a third-party skill means a `vendored-skills.yaml` entry, `sync`, and
a patch for any note or `allowed-tools` removal it needs.
