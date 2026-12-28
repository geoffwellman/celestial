# Sessions: Herdr and Rex

An agent is a terminal session, not a service: it stops when its terminal
does. The terminal host is independent of the agent runtime and model. Herdr
stays the default; select Rex for a new session with:

```sh
cel agent start solo --product celestial --lane ui --session-backend rex
cel agent start reviewer --repo celestial --pr 123 --session-backend rex
cel agent start core --session-backend rex
cel agent list --json
```

Or set `session_backend: rex` in a workspace's `workspace.yaml` for its new
`cel agent start` sessions. The order is `--session-backend`, then
`CEL_SESSION_BACKEND`, then the workspace's `session_backend`, then Herdr.
Existing live agents are never moved: a restart retains their current
terminal host. After a process has exited, normal new-launch defaults apply;
keep `--session-backend rex` in recovery commands unless the workspace default
is Rex. Rex must already be installed; Celestial does not adopt unrelated Rex
sessions. Each product has one Rex session, named for the product (`celestial`,
or `<workspace>/<product>` when another workspace's product has that name). Its
orchestrator, lead, lanes, PR reviewers and team members each open as a window
named for the agent in that session, so a product's whole team is one session
group. Core, and root, keep a session of their own. Celestial records each
product session it opens and joins the one its record names. With no record, a
product agent joins its orchestrator's session and opens its window there: the
session the orchestrator's own receipt names, while Rex lists it, or - when the
orchestrator has no receipt - the one named `<product>-orch`. A receipt another
workspace wrote is never followed, nor a label read past it. That session is
recorded when `cel agent regroup` adopts it. A same-named session that nothing
recorded and that is not the orchestrator's is never joined. When Rex cannot be
asked at all (it is not installed, or a test fence refuses it), the refusal says
so in Rex's own words, and a dry run still prints the launch line it would run,
with that reason after it. The command prints
its session (and window) and terminal IDs. Use `rex ls`, `rex window ls -s
<session>`, `rex capture -s <session> -b <block>` and Rex's native controls,
not Herdr commands, for those terminals. Retiring an agent closes only its own
window: the product's session goes with its last agent window, and stays while
an owner's window is in it.

Role prompts, model and profile, environment, inbox identity and review gates
are the same on both hosts. Pi/OMP (inbox extension), Claude
(session/submit/Stop hooks), OpenCode (its plugin) and agy (its hooks) report
their real turn state and native conversation; a report counts only when it
comes from the receipt's live runtime process tree, and a runtime without
native observation stays conservatively busy. These hooks never type into
the terminal or a pending owner draft. A restart refuses to discard an
unreported native conversation unless `--fresh` is given. Rex sessions appear
alongside Herdr agents in Celestial's inventory (`cel agent list`, `cel fleet`,
the dashboard), and Herdr's pane cleanup never closes a Rex terminal.

A process is matched to its agent by its terminal's block, never by the session it was
started in: Rex keeps a window's block when it moves the window to another session, so a
runtime started before the move still names its old session in its environment, while
its receipt holds the current pane. A shell in a Rex session that holds an agent's window
(or a product's recorded session) is an agent's pane too, so `cel decide` does not take
an answer from it as a person's.

## Agent classes

Every agent on `cel agent list` has a class - how long it lives - shown
beside its name (and as `class` in `cel agent list --json`). It is read from
what the agent is, so a Herdr pane has one as well as a Rex session:

| Class | Who | How long it lives |
|---|---|---|
| `core` | core | Its resumable session, across every workspace. |
| `product` | a product's own agent (`<product>-orch`), its lead, and a lane the owner started | Its conversation is its job: it keeps its resumable session. |
| `long-lived` | a recurring job's agent, lane `job-<id>` of the product's agent ([pipelines.md](pipelines.md#recurring-jobs)) | Its role, its folder (a warm checkout) and its memory file outlive its jobs; **each job starts a fresh session**, never the last job's conversation. |
| `one-time` | an agent made for one piece of work: a pipeline step's (lane `<run's 4 hex>-<step>-r<round>`), a PR's reviewer or QA agent, a team member, a direct pane | It goes when its work ends. A step's agent leaves nothing behind ([pipelines.md](pipelines.md#when-a-step-ends)). |

A lane's class comes from its name alone: a step's lane and a job's lane
have the shapes above, and any other lane is one the owner started. An agent
standing in no lane folder is core by name or role, a product's own by role
(or a name ending `-orch` or `-lead`), and otherwise one-time.

## Moving running agents into their product's session

`cel agent regroup [--dry-run] | --undo <record>` gathers each product's live Rex
agents into that product's one session. A window moves with its blocks (`rex window
move --to`), so nothing restarts: the process keeps its PID and start time, its
saved session and its model. The product's own session is the one its record names
while Rex lists it; otherwise the orchestrator's session is adopted and renamed to the
product's label (else the lead's, else the oldest lane's). Each moved agent's window is
renamed to the agent's name, its receipt is rewritten to window scope under the
receipt's locks, and a reviewer's registry row follows its pane. When both a recorded
product session and the orchestrator's `<product>-orch` session are there, every agent
window in `<product>-orch` moves into the recorded one. Each session the moves leave is
closed by the regroup once no window is left in it, so each product ends with one session,
named for it. A session still holding a window that is not a moved agent's is kept and
named: an owner's window, or an agent whose own window also holds an owner's pane - that
agent is skipped with a warning naming the session that stays, because a window move
would carry the owner's pane with it.

A product session an agent left is also closed by the steward's next tick once no agent's
terminal is in it, and the owner gets one routine notice per tick that closed any, naming
each session (`cel decide notice` kind `session`). A tick that closes nothing tells him
nothing. A connected Rex client does not keep a session open: the owner's Rex app is a
client of every session, and Rex keeps no per-session focus, so a client says nothing
about any one session. The steward
closes nothing else: a session no product record names is left alone whatever its windows. It
takes no session at all while a restart or a launch is in progress, and closes one only while
holding its product record's lock, which a launch takes to open its window. A session holding
an owner's window, or a launch in progress, is kept; so is one whose windows Rex does not
show in full.
Each steward tick also makes every agent's receipt follow its block: a window Rex moved
by hand keeps its block, and the receipt names the session and pane that hold it now.
A block in no session is left as recorded and named once in the steward's log, and it is not
searched for again while the session its receipt names is gone from Rex.

The plan is recorded first (`regroup/<time>.json` in the Rex state folder). A dry run
prints the plan and writes nothing: each move, and for each session the moves leave,
whether it would close (every window in it moves) or be kept (and how many windows stay).
An agent whose launch is still running is skipped and named. The first surprise stops the
run and prints the undo line. `--undo <record>` puts each moved agent's window back into the
session it left while Rex still lists it. A session the regroup closed cannot come back
under its old id, so the undo reopens it once, under its old label, puts every agent that
left it back there, and says the id is new. Each receipt goes back to the scope and host
it had. An undo that skips an agent (its launch is still running) or stops part-way keeps
the record open, to be run again: the record names the session each agent was put back
in, so the rerun puts the rest beside them in that same reopened session while Rex lists
it, and opens one new one only if that session is gone too. A step that fails after it
reopened a session closes that session again while only its placeholder window is in it;
one that stops for good (its process dies, or Rex's answer to opening the session is lost)
leaves the record naming the session - by id, or by that placeholder, labelled for the
record and move before the session is asked for - and the rerun puts the agents there, so
an undo never leaves two sessions under one label. Core and the owner run it; a
product agent may only dry-run it.

## Restarting a Rex agent

A product's Rex session holds all of its agents' windows, so `cel agent start ...
--restart` brings the agent back **in that same session**, in its own window: the new runtime opens as a block beside its
old terminal (`rex split`), and the old terminal closes only once the new one
has started and before the new runtime runs, so the window is never empty and
two runtimes never share one native session. The session keeps its id and
label, the window keeps its id, and every other window is left alone, so an
attached Rex client sees the agent come back where it was. A product agent's
window is named for the agent: one opened before windows were (`widget solo`)
takes the agent's name as it comes back. The
receipt records the same session and window and the new terminal. A relaunch
of an agent whose runtime has exited comes back into its session the same way;
if its old terminal is gone, it opens a new window in its product's session. An
agent still in a session of its own from before product sessions restarts in
that session. Its old terminal
closes when Rex shows there only the finished program, or only the idle
login shell a Rex server restart leaves in every terminal it restores (see
[below](#rex-server-restarts-and-rex-upgrades)) - and only when the receipt
it replaces is not live. Anything else there - a program in front of that
shell, a background job under it, something Rex did not say - is left open,
and the relaunch says what runs there.

Every product agent comes back the same way, reviewers and team members included:
in its own window, beside its old terminal, and its receipt keeps the window and
the product session it was opened in. Restarting it does not open a second session.

If the new terminal never starts its runtime, it closes and the agent keeps
running, and the command says so. If the new runtime dies right after, only
its own terminal is closed - never the session or the other windows - and the
command prints how to bring the agent back. A relaunch whose old terminal is
gone opens in its product's session: a window in the session its record names,
or, when no record names a listed one, in the orchestrator's `<product>-orch`
session (for an orchestrator, the session it had), and otherwise in a new one
(`rex new`), and it says so. Nothing is closed by its label, a second product
session is never opened while a session the product can join exists, and when
Rex does not answer whether one does, the relaunch refuses.
`--dry-run` prints which of these it would do.

## Rex server restarts and rex upgrades

A Rex server restart ends every program in its sessions. Each core, root,
orchestrator and solo-lane receipt records the `cel agent start` line that brings it
back (its role, product, lane, workspace and the profile/model/thinking you
named; a lane's line names the profile it runs on, named or remembered, and
leaves its model to the lane's memory). Every steward tick records the
running server instance and the live managed agents; when the instance changes,
each agent that was live under the old server and was not stopped, retired or
relaunched since is resumed ONCE through that line, into its saved session, and
root gets one summary. Each resumed agent is also told that its background
shells, subagents and servers ended with the old server. Reviewers and team
members never resume (a reviewer is started again instead, below). Nor does
an agent launched before relaunch lines were recorded, one whose runtime
never reported a native session, or one whose saved session no longer
matches its receipt. Each is listed in the summary with the command to run.

A reviewer never resumes: its review starts again instead. Once the product
agents are back, the restore takes each reviewer that died with the server:

1. **Reconcile it.** The dead terminal its own receipt names - its window
   in the product agent's session, or a session of its own - is closed when
   Rex proves nothing runs there (only the finished program, or only the
   idle shell the restart restored in it; never a session found by its
   label), and it goes through the targeted retirement (`cel agent stop
   reviewer`, [below](#retire-a-completed-rex-reviewer-keep-its-evidence)).
   With its PID generation exited and its run in Rex ended (its terminal
   gone, or still shown holding only the finished program or that restored
   shell), only its registry row is dropped; its receipt, checkout, native
   session and verdicts stay, and the reconcile is recorded. One that cannot
   be proven ended is listed under "Not resumed" with the two lines to run
   by hand.
2. **Ask its forge** (`cel pr view`). A merged or closed PR's review is over:
   that reviewer is listed under "Left alone", saying why. A PR that cannot
   be read is listed under "Not resumed" with the line that relaunches it.
3. **Relaunch it for an open PR**, through `cel agent start reviewer ...
   --session-backend rex` (on Rex, said outright: the steward runs outside any
   agent's terminal), every refusal of that door standing. The new reviewer
   gets a resume brief by inbox from the PR's product agent
   (`<product>-orch`): re-read the PR, its diff and the reviews already on
   it, then continue at the current head. The summary lists it under
   "Reviewers of open PRs started fresh and briefed"; a launch or brief that
   fails is listed under "FAILED", with the line to run by hand.

Team members still never resume: their lead adds them again.

A resume that only ran out of time - an OpenCode launcher refusing on one of
its own timeouts (`server_not_ready`, `guard_not_loaded`, `admission_timeout`,
`models_not_admitted`, a `*_request_timeout`), as a cold box after an upgrade
can make it - is run once more after `CEL_REX_RESUME_RETRY_SECS` (60), unless
the agent is live again by then or its retirement has begun. If the retry
also fails, the summary reports it once and says it was retried. A refusal
for any other reason (guard, auth, scope, session, a veto or a duplicate) is
reported without a retry. Nor is it retried when the first attempt's dead
terminal could not be closed, when the agent was relaunched or stopped during
the wait, or when its saved session no longer matches. A pass retries at most
`CEL_REX_RESUME_RETRY_MAX` (3) agents within `CEL_REX_RESUME_RETRY_BUDGET_SECS`
(300); the rest are reported with "retry skipped: restore time cap". Retries
add about 3 minutes to that steward tick, at most about 7.

A restarted Rex server restores every saved session under the same session,
window and terminal ids, and each terminal runs a fresh login shell where
the agent ran. That is what the box showed after a managed upgrade on
11 Dec 2026: every agent's session held one window with two terminals, the
resumed agent and the old one, where Rex reported `last_exit` null and the
same login shell (`zsh`) as both child and foreground, in the agent's old
directory. So the restore closes nothing before the resumes: each agent
comes back beside its old terminal, whose shell its relaunch closes (above).
After the resumes it closes the shells left in the old terminals of the
agents it did not bring back - held ones, team members, failed resumes -
and any a relaunch left: only the terminal a dead agent's own receipt
names, only while Rex shows there the idle login shell (no error, child and
foreground the same process, named as your login shell, with no process of
its own) or a finished program, proven twice, the second just before the
close, and only when no process still carries that agent's launch. A window
goes with its last terminal; a session is never closed. Never closed: a
terminal no receipt names (a window or split of your own in an agent's
session), a shell with a program in front of it or a background job, a
terminal Rex does not answer for, and a live agent's terminal. The summary
says whose shells were closed and whose old terminals were kept, and why.

If no server answers, a persistent one (`rex server start`, in its own
systemd scope with `OOMPolicy=continue`, with `--tailscale` when the old one
served the tailnet and each [extra listener](#extra-rex-listeners)) is
started before any resume, and the shells in the sessions it restores are
closed after its resumes the same way. If the old server served the tailnet
and the new one does not, `rex server tailscale on` is run and verified. The
summary names the server's version and API revision before and after.

A resume that still fails is not dropped. Each agent the restore (or a
managed upgrade) could not bring back stays **owed**: the steward tries its
recorded line again on every tick for `CEL_REX_RESUME_FAST_SECS` (600) after
the failure, then every `CEL_REX_RESUME_SLOW_SECS` (1800), until it is back.
A retry never starts a second copy. An agent that is live again, was
relaunched or stopped by someone else, is retiring, or whose saved session
changed is settled instead, and every retry still passes the line's own
duplicate, session-claim and inventory checks. Once an agent has been owed
for `CEL_REX_DOWN_ALERT_SECS` (600), root gets one `blocked` item naming each
such agent, why it failed and the line that brings it back by hand. That item
stays open, and is updated only when the list or a reason changes, for as
long as any retry keeps failing; it clears when they are back. `cel doctor`
fails with the same list. Only an operator cancels a debt: `cel ws down` of
its workspace, a team member's retirement, or:

```sh
cel agent owed                       # what is owed, why, and the line to run by hand
cel agent owed --drop widget-orch    # stop retrying one that is meant to stay down
```

After a reboot, nothing starts the Herdr server until a client attaches, and
`herdr agent list` answers `server_not_running`. Celestial reads that as no
Herdr agents (a Herdr pane cannot outlive its server). The exception is a
process that still looks like a Herdr agent: an agent runtime carrying a Herdr
pane id outside a Rex terminal, or an agent runtime not started by a live Rex
launch standing in a managed agent's directory or a directory with a recorded
session. Then the inventory is unreadable, and every admission is refused
until it reads. A runtime run under a name Celestial does not recognise (not
`omp`, `pi`, `claude`, `codex`, `opencode`, `agy` or a `cli.js` script),
outside those directories, with its environment cleared, is not seen. That gap
is bounded by the session-resumer scan (`--resume`/`--session`, or `-c` in a
directory with a recorded session) that every resume also passes.

Herdr (0.9.1 and later) **resumes its own saved agents** when its server
starts again and a client attaches: panes that reported a native session come
back running, for example, `omp --resume=<file>` or `claude --resume <id>`, in
their saved directories. Disable this with `[session] resume_agents_on_restore
= false` in Herdr's `config.toml`. On 30 Nov 2026, opening Herdr after a
reboot brought back three such omp panes. If those agents have since moved to
Rex, each one is a second copy. The steward and `cel doctor` name it: an agent
runtime Celestial did not start, in a managed agent's directory, beside its
registered runtime ("runs twice"), or two processes on one session file. Root
gets one `blocked` item until it is closed. The same check catches `claude -c`
typed into a shell Rex restored in an agent's old session, and a resume of an
agent whose session such a `-c` already holds is refused.

The same step names a Rex-launched omp agent (its Rex receipt names the process)
whose own log shows a standing model failure: its `models.yml` failed to load and
has not been rewritten since, or a model call found no API key in the last 30
minutes. The restart is in place on its saved session and model; see
[gateway.md](gateway.md).

The steward also keeps rex current, at most every 30 minutes:

```sh
cel agent rex-upgrade --check   # newer rex? busy, not resumable, live reviewers, or unmanaged sessions?
cel agent rex-upgrade           # one round now (the steward's rex_upgrade step)
cel agent rex-upgrade --force   # the owner's "upgrade now": past busy agents and live reviewers
```

A round runs only when apt's candidate for rex is newer than the installed
version and comes from `https://pkgs.superlogical.com` exactly (that host, not
one containing the name; `apt-cache policy rex`, without `apt-get update`). It
waits up to `CEL_REX_UPGRADE_IDLE_SECS` (120) for every live Rex agent to be
idle, and skips the round otherwise. Root is told once, and nothing changes,
while the round is blocked by any live agent it could not resume (an older
receipt, a missing saved session) or by ANY Rex session
that is not a live managed launch - a session you opened yourself, or an old
empty shell: stopping the server ends every session, and only managed agents
come back. Close those sessions (`rex ls`, `rex kill`) to let it proceed. That
alert is said once per rex version, whoever is in the way, and the steward
reminds root once more if that version has stayed blocked for over 24 hours.
A live reviewer blocks it too - a reviewer never resumes, so a restart would
end its review - and is listed as "would be lost; retires when its PR merges".
When live reviewers are all that is in the way, root is told once and not
again, neither for a newer rex nor after a day: each one retires when its PR
merges, and the next round after that upgrades. When what is in the way
changes, the open item does: one that still names a session or agent that is
gone is updated once to say only reviewers remain, and a session or agent
appearing where root was told only of reviewers is said again. A round by
hand while a steward tick is running does not run: it says so and exits 75.
Then
it records the agents, installs exactly the version it vetted
(`sudo -n apt-get install --only-upgrade -y rex=<version>`), restarts the
per-user Rex server in its own systemd scope if the package did not, resumes
each recorded agent, checks it is still alive after a short settle, starts
the reviewers of still-open PRs again ([above](#rex-server-restarts-and-rex-upgrades)),
and sends root one summary. New Celestial launches wait while it runs. If apt
does not install the vetted version, nothing is stopped, and root is told
once that the upgrade failed and why.

When the owner orders the upgrade now, `cel agent rex-upgrade --force` runs
the same round past two checks and nothing else: it does not wait for busy
agents (each is resumed in its saved session, its unfinished turn ended by
the restart), and live reviewers do not block it (the restore starts those of
still-open PRs again, each with a resume brief). An agent it could not
resume, a session Celestial does not manage, and an unreadable receipt or
session list still refuse it, exactly as above. The summary says it was
forced and past which agents and reviewers. `--check` stays open to agents.

`--force` is for the owner's own terminal. Under an agent the command
refuses, and so does the round it runs, and nothing changes. An agent is told
by its launch's marks, the rule [an agent reads only its own
mail](inbox.md#an-agent-reads-only-its-own-mail) uses: `CEL_ROLE` or
`CEL_ROLE_FILE` on the process itself, or `CEL_ROLE`, `CEL_ROLE_FILE` or
`CEL_INBOX_ME` on any process above it, so `env -u CEL_ROLE` or `bash -c`
changes nothing. The guard also refuses an agent's line that runs
`rex-upgrade` with `--force` however it is wrapped, and any line that sets
`CEL_REX_UPGRADE_FORCE`, the round's own switch. The limit is that rule's,
the same-user boundary: a deliberately detached process of the same user
that sheds every mark (a double fork, `systemd-run --user`) can still get
past it.

Rex is the only thing Celestial upgrades on its own. Coding-agent runtimes
and Celestial itself move when you run `cel update` (see
[Versioning & updates](versioning.md#versioning--updates)).

### Extra Rex listeners

A box can have every Rex server cel starts (the restore above and the managed
upgrade) listen on more endpoints, listed in the box config
(`~/.local/share/cel/config.yaml`):

```yaml
rex:
  extra_listen:
    - tailnet://:7878
```

Each one is passed as `--extra-listen <endpoint>`, after `--tailscale`. Each
must be one endpoint word (`scheme://...`, no spaces, quotes or shell
characters); any other value refuses the start with a plain line naming it,
and a managed upgrade then leaves the running server alone. `cel doctor` lists
the configured listeners the running server has (from the `listener:` lines of
`rex server status`) and warns for each it lacks, naming the restart that
applies it.

`rex.log_level` (`warn` by default, or `keep`) sets the log level of the Rex
server. `warn` is the default: cel writes `--log-level warn` into the owner's
Rex unit (`rex.service.d`, the one `ExecStart` line, every other argument and
line kept, a copy of the file kept under `~/.local/state/cel/rex-unit`) and
starts every server it launches with it, so the per-request INFO lines stay out
of syslog. The unit is changed only when the Rex binary names `--log-level` in
its own `server run --help` (within 3 seconds), and only when the drop-in and
its folder are not links. `keep` changes nothing: the owner's own level stands,
and an update does not add the flag back. Any other value, or a config that
cannot be read, leaves the unit alone and is named by `cel setup` and
`cel doctor`. The level applies at Rex's next restart, which cel does not
perform.

`tailnet://:7878` binds the host's own tailscaled addresses (for example
`100.64.0.1:7878` on `host.example.ts.net`) directly, admitting only the
tailnet's owner (`tailscale_owner`). It is not a `tailscale serve` entry, so
it is never funneled to the public internet; `--tailscale` (Rex's own tsnet
node) is separate and unchanged.

## Rex agents' memory: one runaway, one kill

Every program a Rex terminal runs is a child of the Rex server. Each managed
Rex launch therefore starts its terminal's command through
`systemd-run --user --scope` (which execs it in place: same PID, same receipt)
into a scope of its own, `cel-agent-<name>-<epoch>-<pid>.scope`, under
`cel-agents.slice` (systemd nests it as `cel.slice/cel-agents.slice`). The
agent's runtime and everything it starts - builds, test binaries, browsers -
live there, not in the server's cgroup. Past the agent's `MemoryMax` the kernel
kills that agent's largest process; in a box-wide out-of-memory the kernel's
choice is the runaway, in its own scope. Either way the server's scope is not
the one that loses a process, and the server's scope runs with
`OOMPolicy=continue` besides (a scope's default, `stop`, ends the server and
every session when any process in it is killed - what happened on
2026-11-21). `systemd-cgls --user-unit cel-agents.slice` shows who is where.

The limits live in the box config, `~/.local/share/cel/config.yaml`, in MB:

```yaml
agent_memory:
  max_mb: 9583          # one agent's scope MemoryMax          (default: 40% of RAM)
  swap_max_mb: 2047     # one agent's scope MemorySwapMax      (default: 25% of swap)
  slice_max_mb: 20364   # cel-agents.slice MemoryMax, all agents (default: 85% of RAM)
  slice_high_mb: 17968  # cel-agents.slice MemoryHigh, throttle  (default: 75% of RAM)
  oom_policy: continue  # continue | kill | stop                 (default: continue)
```

The numbers shown are the defaults on a 23.4 GiB box with 8 GiB of swap; every
default is computed from `/proc/meminfo` at launch. A value that is not a whole
number of MB (or an unknown policy) is the default; a `config.yaml` that is
there and cannot be read stops the launch, and the slice keeps the limits it
has. `oom_policy` is the agent
scope's: `continue` kills only the process the kernel chose, so an agent sees
its test binary killed and carries on; `kill` ends the agent's whole scope,
runtime included; `stop` stops it. The per-agent limits apply to new launches
(and resumes); the slice limits are set on the live slice at every launch
(`systemctl --user set-property --runtime`), so a change reaches agents already
running at the next launch. `systemd-oomd` is not used.

Without a systemd user manager (no `systemd-run`, or `systemctl --user` not
answering within `CEL_AGENT_MANAGER_TIMEOUT` seconds, default 5) a launch
warns that the agent runs inside the Rex server's own cgroup and proceeds as
before. If the manager refuses the slice limits, the launch warns and the
agent still gets its own scope; a `slice_high_mb` above `slice_max_mb` is
ignored and both take their defaults. Herdr sessions are unchanged.

Nothing here moves what is already running: a running server keeps its
cgroup and `OOMPolicy` (including one a Rex client auto-started inside some
other unit's cgroup), and an agent launched earlier shares the server's cgroup
until it is relaunched. To move a live server without ending any session,
adopt its PID (`pgrep -f '^/usr/bin/rex server run '`) into a scope of its
own:

```sh
busctl --user call org.freedesktop.systemd1 /org/freedesktop/systemd1 \
  org.freedesktop.systemd1.Manager StartTransientUnit 'ssa(sv)a(sa(sv))' \
  "cel-rex-server-$(date +%s).scope" fail 2 PIDs au 1 <pid> OOMPolicy s continue 0
```

Otherwise restart it in one line, which ends every session
([above](#rex-server-restarts-and-rex-upgrades)), adding
`--extra-listen <endpoint>` for each [extra listener](#extra-rex-listeners):
`rex server stop && systemd-run --user --scope --unit cel-rex-server-$(date +%s) -p OOMPolicy=continue -- rex server start --tailscale`.

## Memory restarts

A runtime that runs for days grows: on 2026-12-07 this box's longest-lived
orchestrator (omp 19.4.5) held 5.0 GiB of PSS after 21 hours on a 219 MB
transcript. What grows is the run, not the conversation - the same omp
resuming a copy of that transcript settled at 1.0 GiB (a fresh one at 0.37
GiB) - so resuming the agent's own saved session gives the memory back, with
no handoff note and nothing of the conversation lost.

The steward does that each tick (its `mem_restart` step, after the memory
sweep). A Rex agent with a recorded relaunch line - a product agent, a solo
lane, a lead - whose runtime and everything under it hold more than
`memory.restart_mb` of PSS is restarted with that line and `--restart --pane
<its terminal>`: the in-place restart [above](#restarting-a-rex-agent), back
in its own window, into its saved session. Only while it is idle, every one
of:

* its receipt says idle (the turn state its hooks report);
* its transcript's last message ends a turn, and nothing in the transcript or
  in the directory beside it (where omp and Claude Code keep a session's
  subagent transcripts) was written in the last 15 minutes - an agent whose
  turn ended with subagents or jobs still running in the background reads
  idle, but they report there;
* nothing runs under the runtime that started after its first two minutes,
  other than its own helpers (`<runtime> __*`, its inbox watcher and hooks) -
  an early process is no cover for what it starts later;
* its composer is provably empty (`rex capture`).

A runtime whose transcript is not a JSONL file the steward reads (OpenCode,
Codex, agy) is never restarted for memory. Core never is, nor a reviewer or
team member, nor an agent whose relaunch line names no product (only core's
does not), nor an agent the owner stopped (it is off the roster, or its
retirement has begun).

**Manual means not auto-started, not do-not-touch.** A product's
`orchestrator: manual` (declared, or the default) only says the steward never
starts its agent; a running manual agent is restarted for memory like any
other, since an in-place restart keeps it running. The one manual that keeps
an agent from its restart is the owner's switch for this box,
`orchestrator: manual` in workspace.local.yaml, and `none`.

Each agent is restarted for memory at most once per
`memory.restart_every_hours`, counted from the attempt, so neither a leak nor
a failing restart loops; an attempt the steward cannot record in its state
file is not made.

A restart is a routine `restart` notice for the owner (`cel decide list`),
and the agent is told. One that fails goes to root: an escalation when the
agent still runs untouched, a blocker when nothing of it is running. The
box config, `~/.local/share/cel/config.yaml`:

```yaml
memory:
  restart: true             # false turns memory restarts off  (default: true)
  restart_mb: 2560          # PSS over which an idle agent restarts (default: 2560)
  restart_every_hours: 12   # at most one memory restart per agent (default: 12)
  ceiling_mb: 5120          # PSS over which a busy agent is asked to hand off and stop (default: twice restart_mb)
```

### The hard ceiling: an agent that is never idle

On 2026-12-08 a product's agent was never idle: subagents and land jobs kept
writing to its session, so the steward saw it at 5.3 GB, then 6.8 GB, and
waited each time, until the kernel killed it at 9.3 GB. An agent that is
always busy grows until the kernel kills it.

Over `memory.ceiling_mb` (default twice `memory.restart_mb`) a busy agent is
**asked**, once, by inbox mail: finish the step in hand, write a handoff
saying what is open and what each item waits on (background jobs and
subagents still running included), start nothing new, end the turn and stay
stopped. The handoff goes in the agent's own folder in the workspace:

* a product's agent: `.cel/products/<product>/orchestrator/handoff.md`;
* a lane: `.cel/solo/<product>/lane-<lane>/handoff.md`;
* a lead: `.cel/products/<product>/lead/handoff.md`.

Root is told once, in plain English: the agent, its memory, the limit, the
ceiling and that it was asked to stop. Neither is said again until the
episode is over - the agent has been restarted, or has dropped back under the
limit; a later climb over the ceiling asks again. A ceiling that is not above
`memory.restart_mb` is refused (said once on the steward's output) and the
default is used.

**The ceiling asks; it never kills.** Nothing is stopped mid-turn: the agent
is restarted, exactly as above, only once it is idle - and then not held back
by `memory.restart_every_hours`, since it stopped for this. An agent that
ignores the mail keeps running; the kernel is still the last resort. The
steward does not escalate to a kill. An agent that goes idle without writing
a handoff is restarted the same way. An agent that is idle but has a
long-lived process of its own still running under it (one started after its
first two minutes) reads busy, so it is never restarted; that is left as it
is.

**An asked agent always hears how it ended**, since it starts again only when
it is told. If there is no restart after all - its memory fell back under the
limit, memory restarts were turned off, or its product was switched off on
this box - it is told that, with its memory now and where its handoff is, and
root hears it is over. A message that cannot be sent keeps the episode, and is
tried again on the next tick. An asked agent that has read idle for 30 minutes
and is still not restarted is named to root, once, with what the restart waits
on.

An in-place restart that is refused (the agent was working again) or fails
keeps the ask: root hears of the failure, and the steward tries the restart
again the next time it finds the agent idle, once 15 minutes have passed
since that attempt - so a refusal that persists (such as a receipt that
names no Rex terminal) is tried at most every 15 minutes, not on every
steward tick. It does not ask the agent again, nor tell root of the ceiling
again. The ask is recorded before its
mail is sent, so a steward that dies between the two leaves the agent
recorded as asked but unmailed; and root's mail is sent once, not retried if
it cannot be queued.

The restart is in place, in its saved session, with the owner's usual
`restart` notice. A runtime just resumed may still be loading its saved
session and read small, so the steward reads the agent's memory again only
once the new runtime has run five minutes, and does nothing with it before
then. Under the limit, the agent is told it was restarted and pointed at its
handoff; still over it - the saved session itself is what holds the memory -
the agent is restarted once more, once idle, **fresh** in the same window
(`--restart --fresh`), the owner told again, and its first mail tells it to
read the handoff and carry on from it. That needs a handoff written since the
ask; with none, it is told so and left to `memory.restart_every_hours`.
If the steward cannot write its state to follow the restart up, it says so
on its output, tells the agent at once, and holds the agent to
`memory.restart_every_hours` like any other, so it is not restarted again
each time it goes idle.

Core is told (in root's mailbox, which is its own, in the box's first
workspace), never asked to stop and never restarted: the owner restarts it
with `/cel-restart` when it suits. An agent the owner stopped or switched off
is left alone, as above.

## An agent that died

On 2026-12-08 the kernel killed a product agent's runtime for memory. The
agent list stopped showing it, and nothing else happened for four hours and
forty minutes: its product was `orchestrator: manual`, so nothing started it,
nobody was told, and a test run it had started kept the box's suite lock.

The steward now looks each tick (its `dead_agents` step, as soon as the agent
list is read). It watches core and each product's own agent
(`<product>-orch`), and remembers who of them was on the list, beside its
state (`~/.local/share/cel/steward-state.agents`). An agent that was there and
is not now is judged from what it left behind - nothing is reported about an
agent the steward never saw alive. An agent in a [sandbox](sandboxes.md) is
not watched: its terminal ends whenever its sandbox stops, and a sandbox its
owner stopped stays stopped.

**A stop is not a death**, and is said to nobody:

* its Rex receipt is gone (`cel ws down`, a retirement), or its retirement
  had begun;
* its Rex terminal was closed, or now runs something else;
* its runtime was closed from its own terminal: Rex reports the terminal's
  last exit as 0 (`/exit`) or 130 (Ctrl-C);
* a launch of it is in flight (asked again next tick), or it ended with its
  Rex server and its resume is owed ([above](#rex-server-restarts-and-rex-upgrades):
  `cel agent owed` and the agents-down item say that).

What is left died: the receipt is still that launch, its kept-open terminal
reports another exit status (137 is a kill, which is what the kernel's
out-of-memory killer sends). A herdr agent has no receipt and no exit status:
one gone from a pane that is still open is reported as no longer running
there, and one whose pane was closed was stopped.

Root is told once, in the agent's workspace (core's death in the box's
first): the agent, when it was last seen alive and when it was found dead,
how it ended, the out-of-memory record from the journal when there is one,
why it was or was not restarted, and the line that resumes it. The record is
the kernel's own line (`journalctl -k`: the `Killed process` line naming the
runtime, or the one in the agent's own scope, `cel-agent-<name>-...`); a login
that may not read the kernel's log gets the user manager's line about that
scope instead, and one that can read neither gets the message without it. If
a test run the agent started still holds the suite lock, the message names
the lock, the process and the run. Nothing is killed.

A death left down is a `blocked` item. It is not said again while the agent
stays down, and it comes down when the agent is back on the list (or its
dead terminal was closed since) - after which its next death is said again.

**Who is restarted.** Only a Rex agent of a product that resolves
`orchestrator: auto` on this login. It is restarted at once, by the restart
[memory restarts](#memory-restarts) use: its own recorded launch line with
`--restart`, so it comes back in its own Rex session, in its saved
conversation, on the profile and model that line names. Root hears that it
died and was restarted, and the agent is told too: whatever it was running
died with it. **At most once per agent per hour**: a second death inside the
hour is reported and left down, and so is one whose restart failed - a crash
loop is not restarted forever. While it is left down the steward's "ensure
product agents" step does not start it either; a person runs the line.

Never restarted, only reported: core; a product set to `manual` (declared or
the default) or `none`; a product switched off on this box
(`orchestrator: manual` in workspace.local.yaml); another login's product; a
launch that cannot come back into its own conversation (its runtime never
reported a session, or the directory's saved session is another one). A herdr
agent of an `auto` product is started again by the ensure step as before.

## Retire a completed Rex reviewer, keep its evidence

```sh
cel agent stop reviewer widget#12 --workspace demo --dry-run
cel agent stop reviewer widget#12 --workspace demo
```

`--focus F` or `--qa F` names an extra reviewer or QA agent of the PR instead
of its main reviewer. The targeted command handles Rex reviewers only; Herdr
reviewers are retired by `cel gc`. The PR's state is asked of the repo's own
forge (GitHub or Forgejo). Before a real attempt, a reviewer's own
group-writable evidence is made private; a dry run changes nothing.

The targeted command, reviewer GC and `cel pr land` share the same native
proof. Idle alone is never eligibility: the PR must be merged or closed (an
open PR can still take a push or a re-review request, so its reviewer stays),
the actual Pi leaf must be settled, and no tool, background job, queued input,
inbox retry debt, unread mail or draft may remain.

Once its PR is merged or closed, a reviewer is retirable whatever its rounds.
The retirement rests on its approved round of the PR's final head when there
is one (a dry run's reason: `completed_settled_round`), and otherwise on the
ended PR itself, its state and head as the forge gives them (reason
`pull_request_ended`): a PR neither the workspace's account opened nor
`pr_authors` lists, which `cel pr review` takes no verdict for, a `changes`
round, or an approval of an older head. Either way the reviewer's last
finished turn must come after the last verdict it recorded, if it recorded
one (`native_stop_not_after_verdict`), and retirement never changes a verdict.

A reviewer whose runtime has already ended - a Rex server restart, a box
reset, a crash - has nothing left to retire, and its row would refuse every
relaunch for its PR. The targeted command **reconciles** it instead, whatever
its PR's state, and says `reconciled: runtime already ended` (status
`reconciled`, reason `runtime_already_ended`; `eligible` with that reason on
a dry run), when all of these hold, checked under its receipt's lock: its
receipt is the row's, the PID generation it records (pid and start time) has
exited - the pid is gone, or now another process's - no retirement of that
generation has begun, no launch for it is unresolved, Rex says that launch's
run in its terminal has ended, and no process still carries the launch (one
whose environment names its receipt: a tool's job or a background task that
outlived it; a process whose environment can't be read - another user's -
or that was started with its environment cleared, as by `env -i`, is not
seen, so it does not hold the reconcile back). Rex's word is one of three:
its terminal is gone (no window of any session holds its block - a window moved by hand keeps its block, so the receipt follows it first - or the
session is gone); the terminal it still shows holds only the finished
program - Rex reports no child and no foreground there and records its last
exit; or it holds only the idle login shell a Rex server restart puts in
every terminal it restores - no error, `last_exit` null, child and
foreground the same process, named as your login shell, with no process of
its own. The JSON names which (`terminal`: `gone`, `finished <exit status>`
or `restored-shell`).

Only the registry row goes; the receipt, checkout, native session and
verdicts stay, nothing is closed and the PR's forge is not asked. The
reconcile is recorded beside the retirement proofs, in
`~/.local/state/cel/rex/retirements/reconciled/<alias>-<pid>-<pid start>.json`
(`evidence` in the JSON): the basis, the receipt whole with its hash (a
fresh launch writes over the receipt file), what Rex said of its terminal,
and the native session's path, hash and size. `cel agent start reviewer`
then starts a fresh reviewer for the PR - and given a PR whose recorded
reviewer is not live, it runs this same reconcile first (a dry run asks it
and changes nothing), then goes on to the fresh one. A runtime still alive
(Rex answering or not), a terminal running anything after it (a program in
front of that restored shell, or a background job under it: once it runs
nothing, the reconcile can go ahead), a terminal whose exit Rex did not
record, a Rex that does not answer, a receipt that cannot be read, or a
process the runtime started that still runs keeps the retirement's own
answer, and `cel agent start reviewer` starts no second reviewer beside it.

## Retire a reviewer on purpose: an open PR, or a wedged runtime

`cel agent stop reviewer` takes two flags beyond the plain retirement, for
the owner, the product's own orchestrator and core - `cel gc` and `cel pr
land` never pass them. They are mutually exclusive, and `--dry-run` works
for both and changes nothing.

`--open-pr` retires an **idle** reviewer whose PR is still open. The basis
is the reviewer's own last verdict on record, for any head (reason
`pull_request_open_deliberate`, the dry run's too), and the native proof is
the plain one otherwise: a reviewer recording no verdict of its own is refused
(`no_recorded_verdict`), and so is anything the plain retirement refuses
(working, unread mail, a draft in its composer, background work). On success
its transcript, the verdicts in `.cel/solo-reviews.json` and its checkout,
uncommitted files included, are kept; the row and receipt go; the command
names where each is. A later `cel gc` sweep keeps that checkout while the PR
is open, and `cel agent start reviewer` for the PR starts a fresh reviewer in
that same worktree, on the workspace's current review model, whose brief names
the earlier verdicts. A worktree with nothing uncommitted is moved to the PR's
head first; one with files stays where it is, and the brief names its commit
and the files. The start is refused while another agent stands in it. Of
several kept worktrees (a review's own and its rounds), the last kept is used.
A QA agent's preview and checkout are left as they are.
Without the flag an open PR is refused, and the refusal names the option.

`--wedged` ends a reviewer stuck `working` that cannot answer the native
protocol - its session log has not moved for `CEL_REVIEWER_WEDGED_MIN` minutes
(digits; default 30) - on a PR that has merged or closed. The reviewer must be
its receipt's own live generation, the only terminal in its Rex container and
not idle; an idle reviewer is refused (`reviewer_idle_not_wedged`), as is an
open PR. The last progress is the newer of the session log's modification time
and its last entry or tool result. The receipt's own rewrite is not progress: a
spinner rewrites it. If the log is no longer where the receipt names, the log
under the sessions root with the same session id is read, and the command says
the log is unwritable. Before anything is closed, owner-only evidence is written
to `retirements/wedged-<alias>-<pid>-<pid start>-<uuid>.json` (the PR's state
and head, the last progress and its source, the receipt). The proofs are taken
again immediately before the Rex block is closed, and the command then waits,
bounded, for the exact generation to exit; the reconcile above drops only the
row. cel signals no process: Rex closes the terminal.

After a successful merge, `cel pr land` retires that PR's Rex reviewer the
same way. A reviewer it has to keep (still mid-turn, mail owed, proof
unavailable) is named and left for the next `cel gc` sweep; retirement never
fails a land.

New Rex/Pi reviewers expose a private native handshake. It samples the live
leaf and in-memory debt, checks them again before graceful shutdown, and only
after the runtime has exited is the exact empty Rex session removed and its
registry row reconciled. Extra terminals, replacement processes and unknown
evidence are protected; older reviewers without the handshake are kept. A
reviewer that has gone by other means (off the roster, its PID gone, no
retirement in flight) loses only its registry row to `cel gc`, so the PR can
be reviewed again; its receipt, checkout and native log stay.

A kept checkout does not stay forever: `cel gc` removes reviewer checkouts
(under `~/.local/state/cel/reviews`) whose PR closed more than
`CEL_REVIEW_CHECKOUT_KEEP_DAYS` (default 3) days ago and that hold nothing of
their own - the full rule is in [What `cel gc` keeps](what-lives-where.md#what-cel-gc-keeps).
The verdicts and evidence under the workspace's `.cel` stay.

A reviewer's inbox watcher is owned infrastructure in either of its two
shapes ([inbox.md](inbox.md#the-command-is-rust)). The Rust watcher is one
process, argv `…/cel inbox watch … --parent N`, with no children at all. A
bash watcher, from before the port, counts only while its every child is
recognised: its jq child must run a program a release started watchers with,
listed by sha256 in `tools/reviewers/inbox-watch-programs.mjs`, so a reviewer
whose watcher predates a `cel update` can still be retired. Any other child,
or any child of a Rust watcher, keeps the reviewer `protected`.

The command returns JSON with a status of `eligible` (dry run), `retired`,
`reconciled` (its runtime had already ended), `protected` (outstanding work
or an unsupported context) or `unknown` (missing proof or incomplete
teardown). A partial failure keeps private evidence in
`<receipt>.retirement/` for an identity-checked retry; never purge it to force
cleanup. Native history, verdicts, the checkout and review artefacts are
always kept, and a fresh round uses a separate checkout. For a new head or a
re-review, run `cel agent start reviewer --repo widget --pr 12 --workspace demo`
first, then send its inbox request: it reuses a live reviewer or starts the
next round. Saved retirement history is evidence, not permission to approve
or close a new round.
