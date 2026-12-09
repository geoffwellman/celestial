# Runtimes

Celestial launches six coding-agent CLIs. `agents.yaml` describes each one -
install, pin, skills directory, role injection, launch flags, resume - and
`cel agent start` reads it; the runtime-specific glue lives in `lib/run.sh`,
`lib/opencode.sh` and `lib/agy.sh`. `cel agent runtimes` lists them with install
status and injection strategy.

| | Claude Code (`claude`) | oh-my-pi (`omp`) | pi (`pi`) | codex (`codex`) | OpenCode (`opencode`) | Antigravity CLI (`agy`) |
|---|---|---|---|---|---|---|
| **Install and pin** | native binary 2.1.300, SHA-256 per architecture, then `claude install <version>`; updater `claude update` | release binary 18.14.0, SHA-256 per architecture; updater `omp update` | `@earendil-works/pi-coding-agent@1.4.0`, each version in its own directory beside the last, run through the launcher `~/.local/bin/pi` (`tools/pi/install.sh`; an old version goes once nothing runs it); extensions pinned in `tools/pi/extensions.txt`; updater `tools/pi/install.sh install latest` (the launcher refuses `pi update --self`) | official `install.sh` for 0.154.0, checked against its SHA-256; updater `codex update` | release tarball 2.2.5 (x64 or arm64), SHA-256, installed where `opencode` already is, else `~/.local/bin`; `cel update` reinstalls the pin | release tarball 1.5.14, SHA-256, installed like OpenCode; `cel update` reinstalls the pin, and every launch sets `AGY_CLI_DISABLE_AUTO_UPDATE=true` |
| **Launch** | `--dangerously-skip-permissions`, `--model`, `--effort` | `--auto-approve`, `--model`, `--thinking`; core, root and product agents also get `--config=core/omp-orchestrator.yml`; every launch starts with `PI_DISABLE_TIMEOUT_BUILTIN=1` (see architecture.md, "omp agents: a heavy command runs as its own process") | `--model`, `--thinking`; agent root pinned (`PI_CODING_AGENT_DIR`) | `--ask-for-approval never --sandbox workspace-write`, `--model`, `-c model_reasoning_effort=` | `tools/opencode/launch.mjs`: a private `opencode serve` that must load the celestial plugin, then the TUI attached to it; model and effort come from the scoped config, never flags; needs a `via: gateway` profile | `--dangerously-skip-permissions`, `--model`, `--effort low\|medium\|high`, `--agent cel-<agent>`; `via: gateway` profiles are refused |
| **Role prompt** | `--append-system-prompt-file` | `--append-system-prompt` | `--append-system-prompt` | the first prompt (does not survive compaction) | `.cel/opencode/<agent>/role-<role>.md`, agent `cel-<role>` in the scoped config | `~/.gemini/config/agents/cel-<agent>.md`, rewritten every launch |
| **Skills** (core / workspace sets) | `~/.claude/skills` / `--add-dir` | `~/.omp/agent/skills` / `--plugin-dir` | `~/.pi/agent/skills` / `--skill` | `~/.codex/skills` / linked there disabled, enabled per launch with `-c skills.config=[…]` | `~/.config/opencode/skills` / `OPENCODE_CONFIG` | `~/.gemini/antigravity-cli/skills` / the agent file's `skills:` list |
| **Restart (`--restart`)** | `--resume <session id>` | `--resume <session file>` | `--session <session file>` | cannot resume: starts fresh and says so | `--session ses_…` (an existing native v2 root with the same directory and agent); another runtime's history moves over only with `--fresh --handoff <file>` | `--conversation <id>`, refused unless that conversation exists |
| **Woken by idle mail** | Rex only: a watcher notifies over Claude's native peer socket. In Herdr, mail is read when a turn is submitted and continues an active turn, but an idle agent is **not** woken | inbox extension (`inbox.omp.ts`): when idle with an empty composer it starts a turn with the mail | same extension | **no**: mail waits until the agent runs `cel inbox read` | the celestial plugin hands mail to the idle session as native input | its hooks keep a `cel inbox wait` running as an agy background task; its exit on new mail is the wake |
| **Guard** | `tools/hooks/orchestrator-guard.sh` as a `PreToolUse` hook (Bash, Read, Grep, Glob, Edit, Write, MultiEdit, NotebookEdit and REA's `mcp__rea__*` tools), registered in `~/.claude/settings.json` by `cel setup`/`cel update` against the installed plane | `orchestrator-guard.omp.ts` on core, root, product-agent, member and reviewer launches (not a Direct pane): bash, edit, write, read, its search tools (grep, glob, find, ast_grep, ast_edit) and REA's `mcp__rea_*` tools | same, via `--extension`: also pi's grep, find and ls (REA's tools are `mcp__rea__*`) | **none**: cel registers no hook (its own workspace-write sandbox limits writes only); REA's tools that run a program are switched off in its config instead | plugin hooks: shell, write, edit, patch, read, grep, glob and REA's `rea_*` tools | `agy-guard.sh` (`PreToolUse` in `~/.gemini/config/hooks.json`, every agy session): its run, write, edit and read tools, grep_search, find_by_name and list_dir, and REA's tools direct or through `call_mcp_tool`; fails closed for an agent cel launched |
| **Roles** | any but reviewer; the default `runtime:` for root and product agents | any but reviewer; core's default (`defaults.core`) | every role; the only reviewer runtime; core when the box config's `core:` says so | any but reviewer | product agent (solo or lane) only | root, product agent, lane, member |

**Of MCP tool calls, only REA's that run a program are guarded.** REA's
`capture_process_scenario`, `capture_electron_scenario`,
`capture_browser_scenario` (launch mode), `start_frida_session`,
`instrument_with_frida`, `observe_native_calls`, `start_gdb_session`,
`start_rizin_debug_session`, `gdb_console`, `rizin_debug_command`,
`execute_rizin_command` and `cutter_command` are judged as the shell line
they amount to, and debugger commands in a confined pane are held to an
allowlist, in every runtime with a guard (docs/architecture.md has the
rules); codex, which has none, has them in
`disabled_tools` of its REA entry. Every other REA tool and every other MCP
server's tools pass unguarded: an MCP server that runs commands or writes
files is otherwise outside every guard.

- **Roles.** Root and product agents take `runtime:` from `workspace.yaml`
  (default `claude`) unless a bound profile says otherwise; team members
  default to the orchestrator runtime. Reviewers and QA agents always run on
  pi, whatever `review.runtime` or a profile says - pi's inbox extension is
  what wakes an idle reviewer. Core comes from `defaults.core`, or the box
  config's `core:` block over it ([How it works](how-it-works.md)).
- **Effort.** A level a runtime does not accept is clamped down its own
  ladder (agy: `xhigh` and `max` become `high`). A runtime with no model flag
  refuses a profile that names a model rather than ignoring it.
- **Setup and update.** `cel setup` installs every runtime (`--agents a,b`:
  only those). `cel update` updates what is installed with each updater above
  and never installs a missing optional runtime. Pins govern fresh installs;
  see [Requirements](requirements.md#requirements). OpenCode and agy are
  pinned on purpose (`update.pinned` in `agents.yaml` says why): `cel update`
  reinstalls the pin and counts them current at it, fails one it leaves off
  the pin, and names a newer published release under Pinned exceptions -
  never as a failure.
- **agy's hooks.** Every agy launch merges one `celestial` entry into
  `~/.gemini/config/hooks.json` (guard, session, inbox), keeping the entries
  already there; if it cannot, nothing is launched.
- **Missing workspace skills.** A launch that cannot carry its workspace's
  [skill sets](skills.md#vendored-skills) is refused.

## A runtime's own search and list tools

A runtime's own tools that search or list a folder read what the read tool
may not: pointed at the cel data folder, they reach the decide bridge's
token, core's A2A state and the sandbox key files. Every adapter hands such a
call to one decision, `guard_classify_search` in `lib/guard.sh`, which judges
it by the read tool's rules and refuses it with the read tool's own reason:

| Runtime | Tools judged | What each is given |
|---|---|---|
| Claude Code | `Grep` (reads files), `Glob` (lists names); `Read` | `path`, the session's folder when absent; Grep's `glob`, Glob's `pattern` |
| omp | `grep`, `find`, `ast_grep`, `ast_edit` (read files); `glob` (lists names); `read` | `path`, a `;`-list of files, folders and globs, the session's folder when absent; `ast_edit`'s `paths`; `grep`'s `glob` and `glob`'s `pattern` |
| pi | `grep` (reads files); `find` (lists names, judged as reading); `ls` (one folder); `read` | `path`, the session's folder when absent; `grep`'s `glob`, `find`'s `pattern` |
| OpenCode | `grep` (reads files), `glob` (lists names), `read` | `path`, the session's folder when absent; `grep`'s `include`, `glob`'s `pattern` |
| agy | `grep_search` (reads files), `find_by_name` (lists names), `list_dir` (one folder), `read_file` | `SearchPath`, `SearchDirectory`, `DirectoryPath`; `Includes`, `Pattern` (not with `FullPath`), `MaxDepth`. A cel agent is not granted the three search tools; the guard judges them for every agy session |
| codex | **none** | codex has no search or list tool of its own: it searches with its shell, which has no guard either |

Claude Code's `path`, `glob`, `pattern`, `file_path` and `notebook_path` must
each be a string when given: a list, a number, an object or null is refused
with a one-line reason rather than read as left out (for a search, the
session's folder). omp's argument shapes - `find` `{query, grep_keywords,
path?}`, `ast_grep` `{pat, path?}`, `ast_edit` `{pat, out, paths}` - are read
from the strings of the omp 19.4.9 binary (its bundled tool sources), not
confirmed by a live call; the adapter reads both `path` and `paths` for
either tool.

omp's and pi's path-bearing fields must each be a string when given - each
tool's `path`, `grep`'s `glob`, `glob`'s and `find`'s `pattern`, and the
read, edit and write tools' `path`, `file_path` and `filePath` - and
`ast_grep`'s and `ast_edit`'s `paths` a list of strings; so must the bash and
powershell tools' `command`. A list where a string is expected, a number, an
object or null, a call whose input is not an object, or a read, edit or
write giving more than one of `path`, `file_path` and `filePath` (only one
is judged) is refused with a one-line reason rather than read as left out
(for a search, the session's folder). A path left out still means the
session's folder.

Refused, in every role the read rule judges:

- a root that is a store, or in one: the bridge's folder, core's A2A folder,
  the sandbox key files' folder, the pipeline's step keys, the forge token's
  folder, a team's launch folder, a process's `environ` or `cmdline`;
- a root ABOVE such a folder, so the walk would enter it: the cel data
  folder, `~/.local/share`, `~/.local`, the home folder and `/`;
  `~/.local/share/cel/sandbox`; `~/.config/cel` and `~/.config`; `/proc`
  and `/proc/<pid>` (a search of contents only: a listing of names never
  reads a single file). It stays open only where the call keeps out of
  every store for certain: it lists one folder (`ls`, `list_dir`, and a
  `find_by_name` `MaxDepth` that stops above the store - the folder above
  is listed, as the read tool lists it), or every pattern is anchored at
  the root with a part the store's path does not match (`logs/**`,
  `inbox/*.jsonl` from the cel data folder). A pattern with no `/` matches
  a name at any depth and keeps nothing out, and neither does `**`, a `!`
  exclusion or no pattern at all;
- a pattern that reaches a store from any root: an absolute one
  (`<data>/*/token`), or one whose `..` climbs out of its root.

Paths are taken as the tools take them: relative and missing ones against
the session's folder, `~`, pi's `@path` and a `file://` URL (the read and
edit tools are judged on those spellings too), omp's `:raw` and line-range
selectors dropped, `{a,b}` spread out, `..` folded, and a symlink at the
root followed. A search of the repo, its worktrees, the notes, `/tmp`,
`~/ws` and the cel data folder's open parts (`logs/`, `inbox/`,
`sandbox/receipts/`) works as before.

**What a runtime's own tools can still reach.** These are tripwires, like
the rest of the guard, not a wall:

- **codex** reaches everything the user can: it has no search or list tool
  of its own (none in codex 0.174), and its shell runs past no guard,
  because cel registers no codex hook. codex 0.174 has a `PreToolUse` hook
  (its `hooks` feature, on by default); a codex adapter on it would guard
  its shell as a whole, a follow-up worth doing rather than part of this.
- **omp's `eval`** runs Python or JavaScript in the agent's process: what
  that code opens is not judged, so one call can read the token. omp's
  `--tools` at launch could leave `eval` out of an agent's set; a follow-up
  to weigh against what agents use it for.
- **A symlink below a root** is not followed by the guard: Claude's, pi's
  and OpenCode's walks do not follow one either, but omp's does under
  `skill://`, so a link made inside a skills folder and searched as
  `skill://...` reaches what it points to.
- **A symlink inside a pattern** is not followed either: with `ln` a link
  to a store, `ln/**` or `ln/*` from the folder holding it passes, where a
  root of `ln` itself, or a pattern naming a file outright (`ln/token`), is
  followed and refused.
- **A team's launch folder** is judged as a root, not when a search of its
  workspace walks into it (its tokens are one-time and spent at launch).
- **An internal URL** (omp's `local://`, `skill://`, `ssh://`) is judged as
  the read tool judges it, as a name the guard cannot place.
- **Any tool with no adapter**: an MCP server's own file tools, and these
  of omp's (checked in omp 19.4.9's `--help` tool list and its binary's
  strings):
  - `lsp` takes paths: `file` (a file, a glob, or `*` for the workspace),
    and for `rename_file` also `new_name`, the path it moves the file to.
  - `debug` takes paths: `program`, `cwd` and `file`.
  - `security_scan` (off by default, and it needs `security.enabled`) takes paths:
    `include_paths` and `exclude_paths` (what a scan reads),
    `knowledge_base_paths`, and `output_root` (where it writes).
  - `memory_edit` takes no path: `{op, id, content?, importance?,
    replacement_id?}` edits a memory by its id.
  - The PDF, DOCX, PPTX and EPUB readers are not tools of their own: they
    are how omp's `read` opens those files, and `read` is judged by its
    path like any other.
  - `delete` is not a tool in omp 19.4.9: `/delete` is a slash command that
    deletes the current session (no path), and `manage_skill`'s `delete`
    action removes a managed skill by name.
  - `github`, `gitlab`, `task` and `web_search` take no local path: they
    reach the network or start subagents, which are guarded as themselves.

## OpenCode: the scoped gateway launch

OpenCode is pinned to the verified **2.2.5 CLI release** (`agents.yaml`), not
the legacy npm package or GitHub's stale latest-release pointer:
`tools/opencode/launch.mjs` refuses a server of any other version. `cel setup`
and `cel update` install the digest-checked official asset next to the
existing executable (fresh installs use `~/.local/bin`); they never restart an
agent or change accounts. A newer OpenCode release is named by `cel update`
under Pinned exceptions; moving to it means bumping the pin and its assets in
`agents.yaml`. OpenCode runs only as a product agent (solo or lane), on a
`via: gateway` profile.

The gateway path starts with a prepared per-agent native-v2 configuration:
`ompgw-codex/gpt-6.1-sol`, medium effort, evidenced 500K context/128K output
limits, and the existing credential reference. Nothing imports credentials or
edits global OpenCode settings. Roles live under
`.cel/opencode/<agent>/role-<role>.md`. The plugin is a directory package with
an explicit server export, not a standalone v1 hook file.

`cel gateway opencode-models` prints the read-only gateway chat inventory as
JSON. Advertised supported Codex/GPT and Anthropic chat IDs remain available
when exact cached capabilities are absent; those entries use native defaults,
not invented limits or sibling metadata. Exact capabilities enrich entries
where available. OMP-only aliases and unsupported image APIs stay excluded.
It uses only the existing private key and model-list/cache reads: no mint,
refresh, account inspection, inference, or native account integration.

```sh
cel gateway opencode-models --sync --workspace <registered-name> --agent <existing-alias> --dry-run
cel gateway opencode-models --sync --workspace <registered-name> --agent <existing-alias>
```

Sync accepts only the existing private, UID-owned, non-symlinked
`.cel/opencode/<alias>/role-orchestrator.opencode.json` and role file under the
registered workspace; arbitrary global paths are not accepted. Namespace
directories must be UID-owned and not group/world-writable; mode 0755 is
allowed while role/config files remain private. It refuses noncanonical/custom
configuration rather than discarding it. Dry-run writes
nothing and prints only inventory/eligibility and activation status. Publication
holds the sibling config lock, retains a private backup, and atomically replaces
the config with mode 0600. Root/agent Sol-medium defaults, role/plugin, gateway
route, URL and environment-key reference remain unchanged; unrelated scopes and
native sessions/PIDs/settings are not modified. **File publication is not live
availability:** an existing process captured inline configuration at launch.
The result reports `activationRequired`; coordinated activation at the same
native SID boundary belongs to its owner. This command never reloads/restarts.

```sh
cel agent start solo --product <product> --profile <scoped-profile> --session-backend rex --fresh --handoff /absolute/checkpoint.md
```

The native `--prompt` kickoff instructs a fresh session to read the handoff;
an archived OMP log is consultation material, never a native resume. Subsequent
continuation accepts only an existing migrated OpenCode `ses_...` root with
the exact directory and scoped agent. Without a catalog the exact Sol-medium
selection remains required; a canonical catalog additionally admits an
owner-selected eligible provider/model and its native variant, without an
automatic fallback or changing the launch default. Storage errors, pending
migrations and missing IDs refuse before stopping/relaunching a runtime:
v2's bare `--session` can otherwise create a missing session.

The launcher owns a private, authenticated `serve --stdio` server. Before
attaching the TUI it verifies the server, the native plugin, migration
readiness, the saved session and the selected model, and holds inbox mail
until those checks pass; a missing or failed plugin never admits an unguarded
TUI. The server's copy of the config sets
`experimental.location_idle_timeout: false`: OpenCode otherwise unloads a
location's services, the plugin's idle inbox observer among them, after 60
minutes without session activity, and an agent idle that long stopped waking
for mail. The plugin delivers idle mail as native synthetic input, never
terminal typing, and binds a fresh root created before its first observer
tick, so a `--handoff` kickoff always runs. Medium is persisted in the native
model selection and sent as Responses reasoning effort. The shared guard
covers shell, write, edit, patch and REA's tools that run a program (not
reads, not other MCP tools); `--auto`
never waives an explicit denial.

A completed v1 migration marker does not prove a later v1 session reached
v2: back up the database first and investigate on a disposable copy; never
reset a live marker or replace shared native storage. Installation is not
authorisation to quit or reload a held runtime.
