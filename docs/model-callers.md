# Every program that asks a model, and the way it goes

What can send a model request on a box or in a sandbox, and what becomes of it once the
[gateway's account pools](gateway.md) are applied. Then the gateway refuses a Claude name
without a pool, and what Celestial launches goes through the gateway door. The list was made
from the code in December 2026, after pi had been missed: the door did not know the header it
sends its key in, and nobody had tried each kind.

**A new kind of program, or a new place where Celestial asks a model, gets a row here, and one
real request through the door before it ships.**

"Tried" says what was seen: **real** is the real program through the door to the gateway's own
program on made-up accounts, with the account that paid; **names** is the real program through
the door to a stand-in for the gateway that logs which model was asked for; **read** is the
code only.

## Agents on the box

| # | What | Way after the apply | Name it asks for | Tried | Result |
|---|---|---|---|---|---|
| 1 | Core on omp | door | `<pool>/<id>`, from `core.pool`, else the default pool | read | as row 2 |
| 2 | omp agent on Claude (orchestrator, solo, lane, lead, team member) | door | `<pool>/<id>` | real, work and personal | works |
| 3 | omp agent on Codex through the gateway, started after the apply | door | the plain id: Codex is not pooled | names | works |
| 4 | omp agent on its own login or another provider | that provider | the provider's id | read | works, outside the pools |
| 5 | omp's helpers (subagents) | door | the box's roles, put on the agent's pool at its launch | names, work and personal | works |
| 6 | omp's titles and small-model calls | door | role `tiny`, put on the pool as row 5. With no such role in the box's omp settings: `omp/<id>` | names, both ways | works with the role; refused without it, and the agent goes on |
| 7 | pi agent on Claude | door, key in `x-api-key` | `<pool>/<id>` | real, work and personal | works since b317 |
| 8 | Core on pi | door, as row 7 | `<pool>/<id>` | real, personal | works since b317 |
| 9 | pi agent on Codex through the gateway, started after the apply | door | the plain id | names | works |
| 10 | pi agent on another provider | that provider | the provider's id | read | works, outside the pools |
| 11 | pi's helpers (subagents) | door | the agent's own model | names, work and personal | works |
| 47 | pi's compaction | as its session | the session's model | real, work | works |
| 48 | pi-memory's summary when a session ends | as its session | the session's model, or the one in `PI_MEMORY_EXIT_SUMMARY_MODEL` (Celestial does not set it) | read | as the session; a plain Claude id in that variable is refused |
| 49 | pi-background-tasks' delegates and fusion runs | as the model they are given | the one chosen for the run; it can be another than the agent's own | read | **not known**: works on a name with the agent's pool, refused on a plain Claude id |
| 12 | PR reviewer on Claude (always pi) | door, as row 7 | `<pool>/<id>`: the pool its workspace is mapped to; for a workspace with no pool of its own, `review.pool`, else the default pool | real, work and personal: the launch line as Celestial makes it, run without its pane | works since b317. **A `review.pool` that differs from the workspace's own pool is refused at launch**, and no reviewer starts |
| 51 | QA agent, shared agent on Claude (always pi) | door, as row 7 | `<pool>/<id>`, from its workspace's pool | read; the same launch as row 7 | works since b317 |
| 13 | PR reviewer on Codex | door | the plain id | read; as row 9 | works |
| 14 | Claude Code started by Celestial on a gateway profile | door | `<pool>/<id>` | real, personal | works |
| 15 | Claude Code's subagents and background calls | door | the pool is put on the models behind `opus`, `sonnet`, `haiku` and `fable`, on the small fast model, and on the subagents' model when `cel subagents` names a routine one; with none named the subagents take the agent's own model, whatever the owner's settings file says | names, work: a subagent; the small fast model did not occur | works |
| 16 | Claude Code on the box's own login | none | - | read | refused at launch, on purpose |
| 17 | OpenCode on Claude | none | - | read | **cannot be started: b319** |
| 18 | OpenCode on Codex | none | - | read | **cannot be started from a config of before the apply: b319** |
| 19 | OpenCode's titles and compaction | as its session | as its session | read | as rows 17 and 18 |
| 20 | Codex CLI | OpenAI, on its own login | its own id | read | works, not touched |
| 21 | agy | Google, on its own login | its own id | read | works, not touched |
| 22 | Any gateway agent that runs at the moment of the apply | Claude: the gateway, under its old name. Codex: the door, with the key of before | the old name | real for Claude; names for Codex | refused until it is restarted. The list before the apply names it with its restart line. After an undo a Codex one stays refused until it is restarted, and the undo names it |

## Agents in a sandbox

They go through the sandbox's proxy to the gateway with the gateway's own key, not through
the door. The proxy holds an agent to the model names it was made with.

| # | What | Name it asks for | Tried | Result |
|---|---|---|---|---|
| 23 | New pi sandbox on Claude | `<pool>/<id>` | read | works |
| 24 | New pi sandbox on Codex | the plain id | read | works |
| 25 | Pipeline step or recurring job in a sandbox, on pi | its workspace's pool, when its model is a Claude id of the gateway's. A model of another provider is not changed, and one that ends in a Claude id (`openrouter/anthropic/<id>`) reaches the gateway under the plain name | read, and the launch line in a test | works; the last kind is refused |
| 26 | Sandbox made before the apply | the old name | read | refused on Claude; the list before the apply names it |
| 27 | The same sandbox, started again on a pool's name | its old allowed names | read | refused by the proxy: it needs a new sandbox |
| 28 | Claude Code in a sandbox | - | read | refused at launch, on purpose |
| 29 | omp in a sandbox | - | read | refused at launch, on purpose |
| 30 | Codex, agy or OpenCode in a sandbox with no model named | the program's default | read | **not known** |
| 31 | Sandbox made by hand (`cel sandbox create --models`) | as typed | read | works with `<pool>/<id>`; refused with a plain Claude id |

## Where Celestial itself asks a model

| # | What | Way | Tried | Result |
|---|---|---|---|---|
| 32 | The risk checkpoint's explanation (a steward step) | its provider directly | read | not touched by the apply |
| 33 | Inbox ranking | its provider directly | read | not touched |
| 34 | Bots | door, `<pool>/<id>` | read | works; a bot runs only once pools are applied |
| 35 | Talk on Gemini | Google | read | not touched |
| 36 | Talk on OpenAI | OpenAI | read | not touched |
| 37 | Talk on Qwen | Alibaba | read | not touched |
| 38 | Talk's check of its connection | as rows 35 to 37 | read | not touched |

Nothing else in Celestial asks a model: not the steward's other steps, the backlog, decisions,
quota reads, doctor or any health check. Those read lists and usage only.

## Other programs

| # | What | Way | Tried | Result |
|---|---|---|---|---|
| 39 | The skill-creator skill's scripts (`claude -p`) | as the shell they run in | read | **not known** from a gateway agent's shell |
| 40 | The MCP-builder skill's evaluation | Anthropic, or the address it inherits | read | works directly; a plain name is refused at the door |
| 41 | The owner's own Claude Code on the gateway | as his settings say | real, personal | his old line is refused; the lines that the apply's list gives him work |
| 42 | Another program that holds the gateway's key | the gateway | read | refused with a plain Claude name; the apply's list names the ones that run |
| 43 | Agents of an optional plugin | as the program they run in | read | **not known**: a `model:` line in the plugin's files decides |
| 44 | A pipeline's script step | whatever its command calls | read | **not known** in general |
| 45 | `cel hermes send` | another machine | read | not touched |
| 46 | The live test `tests/live/omp-gateway.sh` | a gateway of its own | read | not touched |
| 50 | The Hindsight memory server | its own providers, set on the server. The helper that agents run beside them only talks to that server | its request log: no Claude name and not the gateway | not touched. Look again when the server's model is changed |

The numbers are names, not an order: a new row takes the next free one, wherever it stands.
