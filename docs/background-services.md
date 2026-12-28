# What runs in the background

Four kinds of thing run without you: **the steward's timers**, **long-lived
servers**, **hooks**, and **the agents themselves**. Nothing else is hidden.

## The steward — the only scheduled process

`cel steward` is a single pass over the whole box. Its checks do not call a
model, but they can remove verified disposable worktrees, retire eligible
idle agents, maintain servers and prompt agents. Those agents may then spend
tokens under their existing account permissions.

```bash
cel steward --install                  # systemd user timers: a tick every 5 minutes, and gc's own
cel steward --install --interval 10    # a different cadence (both)
cel steward --install --remove         # stop both
cel steward                            # one tick by hand
systemctl --user list-timers | grep cel-steward
journalctl --user -u cel-steward       # what it did, and when
journalctl --user -u cel-steward-gc    # what gc did, and when
```

A **systemd user timer** rather than a shell loop in a pane, because the
steward's whole job is to be running when nobody is watching, and a pane loop
dies silently with the herdr session. The timer is monotonic: two minutes
after boot, one minute after the timer itself starts (`OnActiveSec`, so a
user-manager restart or a `systemctl --user start` schedules a tick rather
than leaving `NEXT` at `-`), then every interval. `cel doctor` rewrites an
older installed timer that lacks this, and a steward unit that runs any cel
but the installed one, and fails when the last tick is more than three
intervals old or the timer has no next trigger. Ticks never overlap: a tick
that finds another still running says so and exits. Enable
`loginctl enable-linger` or it stops when you log out. `cel steward --no-gc`
runs a tick without the gc and box sweeps.

**gc runs on a timer of its own** (`cel-steward-gc.timer`, installed beside
the tick's by `cel steward --install`, and by `cel doctor` and `cel update`
on a box that has only the tick's): `cel steward --step gc --wait` at the
tick's interval - gc runs as often as it did inside every tick - two minutes
after the tick (four after boot, three after the timer starts), so the two
rarely meet. gc used to run near the start of each tick and every later step
waited behind it. While that timer is active a tick passes gc by (`steward
step gc skipped (cel-steward-gc.timer runs it)`); without it - not installed
yet, stopped, a box without systemd - the tick runs gc itself, as before.

gc and a tick **never act at the same moment**, as when gc was one of the
tick's steps: both run under the one tick claim. A tick that finds gc running
waits for it (`... is already running (pid N) - this one waits for it, up to
300s`, `CEL_STEWARD_CLAIM_WAIT`) and then runs every step; gc that finds a
tick running waits for the tick - up to 660 s, longer than a tick may run
(its unit stops it at 600 s). So gc never removes a worktree, closes a
reviewer or reaps an agent while a tick step is restarting that agent,
starting that reviewer or nudging that PR: the step finishes first, and gc's
own checks see what it left. Three failed gc runs in a row file one notice
to root, on their own count (`cel-steward-gc-failed.service`); a run that
waited the whole time and did nothing (exit 75: a run by hand held the
claim) skipped its slot - no failure, and the count stays as it was. `cel
doctor` fails a gc timer whose last run is three intervals old.

**The risk checkpoint's labels run on a timer of their own** (`cel-steward-labels.timer`,
installed, upgraded and removed with gc's): `cel steward --step checkpoint_labels --wait`
every `CEL_STEWARD_CHECKPOINT_LABELS_SECS` (default 3600), two minutes after gc's own timer
(six minutes after boot). The labelling step reads the forge and can take up to its
120-second budget; in the tick it held every later step for that long. While that timer is
active a tick passes the step by (`steward step checkpoint_labels skipped
(cel-steward-labels.timer runs it)`); without it the tick runs the step itself, as before.
The two timers' runs and the tick never overlap: they share gc's claim and its waits.
Three failed labelling runs in a row file one notice to root, on their own count
(`cel-steward-labels-failed.service`); a run that waited out the claim (exit 75) is no
failure. The labels' interval is fixed when the timer is installed or upgraded: changing
`CEL_STEWARD_CHECKPOINT_LABELS_SECS` takes effect after `cel steward --install`.

**The bots' pass runs on a timer of its own** (`cel-steward-bots.timer`, installed,
upgraded and removed with the steward's): every minute, PR events noted
(`tools/bots/prwatch.mjs`), then `cel bot tick` ([bots](bots.md#running)). Unlike gc's
and the labels', it takes **no** claim of the tick's and is no steward step: a bot's
round can take minutes, and a tick never waits for one. Two passes never overlap -
systemd starts no second run while one runs, and `cel bot tick` beside a run by hand
exits busy. Only bots the owner turned on run. Three failed passes in a row file one
notice to root (`cel-steward-bots-failed.service`).

**Box units run the installed cel.** The steward's, dashboard's, pages',
decide bridge's and disk timers' user units name a cel by path and outlive
the checkout that wrote them, so only the installed plane writes them: the
`cel` on `PATH` (`cel shellenv` puts it there), or, where none is on `PATH`
(under systemd), the running checkout unless it is a linked worktree. `cel
doctor`, `cel steward --install`, `cel dash --ensure`, `cel pages --ensure`
and `cel setup` run from any other checkout say `not rewriting ... from a
non-installed checkout (<root>)` and write nothing, and `cel doctor` warns
about any `cel-*` user unit whose `ExecStart` names a cel outside the
installed plane.

Each tick, in order:

| Step | What it does |
|---|---|
| **Rex restarts** | a Rex server restart this plane did not drive is noticed first, before any sweep reads the missing agents as gone; [resumable agents are resumed](sessions-herdr-and-rex.md#rex-server-restarts-and-rex-upgrades), reviewers that died with it are reconciled and those of still-open PRs started again with a resume brief, and root gets one summary |
| **Rex upgrade** | at most every 30 minutes, the managed `rex` upgrade (`cel agent rex-upgrade`), only while every Rex agent is idle and no live reviewer would be lost - unless the owner orders it with `cel agent rex-upgrade --force` |
| **garbage collect** | `cel gc --reap 12` (`CEL_STEWARD_REAP_HOURS`; 2 hours when under 2 GiB of memory is available): retains dirty, unlanded, live or unverifiable work; retires only ownership-verified agents observed idle, never merely old processes. Run here only while gc has no timer of its own ([above](#the-steward--the-only-scheduled-process)) |
| **box sweep** | every 6 hours (`CEL_STEWARD_BOX_WINDOW`), docker and toolchain caches (`cel gc --box`) |
| **dead agents** | core, or a product's own agent (`<product>-orch`), that was on the agent list last tick and is not now. A stop is not a death and is said to nobody: its Rex receipt removed (`cel ws down`), its retirement begun, its terminal closed, or its runtime closed from its own terminal (exit status 0, or 130 for Ctrl-C). One that died - killed for memory, a crash - is told to root once, in plain English: the agent, when it was last seen alive and found dead, how it ended, the out-of-memory record from the journal when there is one, the suite lock if a test run it started still holds it, and the line that resumes it. Not said again while it stays down; the item comes down when it is back. A Rex agent of an `orchestrator: auto` product is restarted at once in its saved session, on the model its launch line names, and root and the agent are told - at most once per agent per hour: a second death inside the hour, or a restart that fails, is reported and left down for a person. Core, a `manual` or `none` product and one switched off on this box are reported, never restarted ([details](sessions-herdr-and-rex.md#an-agent-that-died)) |
| **sample** | one line of load, memory, swap, the count of processes started since boot and every pane's status to `~/.local/share/cel/samples.jsonl` (newest 2000 kept) for the dashboard, and for the process rate `cel doctor` judges. Its `watch` field holds the services' starts (not agents', not the steward's own units') of one ten-second look begun at the top of the tick; a sample written before the look is done, or when it failed, has no such field |
| **review sweep** | for each repo, our own open PRs (`--author @me`, plus `repos[].pr_authors`), drafts and `hold`/`superseded` labels left alone: approved at the current head, changes requested at the current head, and failing checks each nudge the PR's owner - the product agent, or the lane the repo declares (`repos[].lane`; the product agent, with a note once per head, while that lane is not running). In a Linear workspace, a PR older than a day whose branch carries no ticket id is surfaced too |
| **solo sweep** | a solo product's PR approved at its head with every check green is "land it: `cel pr land`", and a recorded `changes` verdict at the current head is "address it" - each once per head |
| **feature teams** | a member still `reserved` 10 minutes after `cel team add`, or specialist verdicts older than the repo's candidate head, are told to the team's lead once; nothing is retired |
| **root unread** | unread escalations, decisions and blockers to root older than an hour with nobody reading root's mailbox raise one `blocked` item per workspace |
| **AFK** | an AFK window whose `--until` has passed but is still on is said once |
| **blocked agents** | any agent waiting on input is named every tick, deliberately without dedup; that is your queue |
| **stale mailboxes** | an escalation, decision or blocker from someone else unread for 30 minutes gets an inbox reminder to its recipient, at most every 4 hours; the steward never types into a pane. Once a day root hears how many owner decisions are open, and each asker is asked to confirm or withdraw its questions idle for 3 days (`cel decide confirm` keeps one quiet for 7 days) |
| **page feedback** | feedback whose publishing pane is gone stays a warning until someone drains it |
| **updates** | once a day: on the `main` channel, one status item naming how many commits main is ahead of your build; on `release`, the newer tag is logged and written for the dashboard |
| **ready tickets** | Linear workspaces only, at most every 15 minutes (`CEL_STEWARD_READY_SECS`): tickets in `tickets.trigger_state` (default `Ready`), unassigned or yours, with no branch anywhere, are handed to the product's agent, else root |
| **CI runners** | at most every 10 minutes (`CEL_STEWARD_RUNNERS_SECS`), every repo's in-flight CI runs are listed once (twice on GitHub: queued and in progress), and the jobs of at most 20 runs old enough are read - waiting runs first, then the longest waiting. A job that has waited 30 minutes for a runner (`CEL_STEWARD_RUNNER_WAIT_SECS`) is checked against the repo's runners (`cel ci runners`, read only then and only for that repo): at most 2 + 20 + 3 reads a repo a tick, one or two for a quiet one. When no online or busy runner carries all of the job's labels (its `runs-on`), the product's builder (`<product>-orch`) and root are told once, in plain English: the repo, the job, its labels, the matching runners that are offline (or that none matches), and any runner list the token could not read. Said again only when that changes; cleared, and armed again, once no such job waits. A job whose labels hold an unevaluated `${{ }}` expression is left alone, and on GitHub so is a job without `self-hosted` that no listed runner matches (GitHub's hosted runners). A repo whose jobs or runners cannot be read is a warning naming the repo and why, once per cause, until a read succeeds. Both reads go through the forge's existing token; nothing changes a runner |
| **API balances** | a provider below its floor that a profile routes to raises a blocker (profiles routed there are vetoed); one that recovers takes it down |
| **subscriptions** | the 80% / 100% items per signed-in account, the orchestrators' own Claude pool, and the on-pace forecast ([Subscriptions](profiles.md#subscriptions)) |
| **memory** | under 10% available, one blocker per workspace naming the largest trees and servers (cleared at 15%); under pressure each product agent is told once per condition. Nothing is killed |
| **memory restarts** | a Rex product agent, solo lane or lead whose processes hold more than `memory.restart_mb` of PSS (box config, default 2560 - 2.5 GiB) is restarted in place, in its own Rex window and its saved native session, only while it is idle (no turn, nothing written to its transcript or its subagents' for 15 minutes, no process in flight under it, an empty composer); at most once per agent every `memory.restart_every_hours` (default 12). The owner gets a routine `restart` notice; a restart that fails goes to root. Over the hard ceiling, `memory.ceiling_mb` (default twice the limit), a busy agent is asked once to write a handoff and stop at its turn's end, and root is told once; it is restarted when it stops (fresh, from its handoff, if its saved session alone is still over the limit). Nothing is killed mid-turn: the ceiling asks, the kernel is the last resort. Core is told, never asked or restarted. Never a product switched off on this box; `memory.restart: false` turns it off ([details](sessions-herdr-and-rex.md#memory-restarts)) |
| **orphans** | the `cel gc --orphans` sweep; one line to root when the set changes |
| **services** | probes every service with a `health:`; two consecutive misses raise a blocker (`restart: auto` restarts it once first); a box service's (`services.d`) goes to root in the first registered workspace. A down-count file that cannot be written is a warning naming it and the error, said once while that cause lasts; the probes and the tick go on |
| **suite lock** | names the live holder of the box-wide test lock once it has been held 30 minutes ([below](#the-suite-lock)) |
| **servers** | `cel dash --ensure` and both `cel pages --ensure` tiers - a dashboard or private pages server on loopback while the box has a tailnet address is moved onto it ([below](#after-a-boot)); expired public shares are deleted, not merely refused. A share whose `.share.json` cannot be read is left in place with a warning naming the file, said once while that cause lasts; the sweep and the tick go on |
| **gateway catalog** | the model gateway serving fewer models than it did (CLIProxyAPI fetches its catalog only when it starts, so one started before DNS keeps the catalog built into its binary): it waits while the catalog host does not resolve, then restarts the gateway once and tells the owner; past `CEL_GATEWAY_DNS_WAIT_S` (600 s) without DNS the owner gets one notice naming the missing models; a list still short after that restart is told once more and never restarted again ([Gateway](gateway.md)) |
| **tailnet binds** | tailscaled up or starting but no tailnet address for `CEL_TAILNET_WAIT_S` (600 s): one routine notice to the owner naming each service that binds the address and where it is ([below](#after-a-boot)); the record goes when an address appears |
| **orphan test servers** | a pages/dash server left running in a worktree with no live agent is reported, and stopped once it is an hour old |
| **ensure product agents** | every product resolving `orchestrator: auto`, homed on this login, with no live agent gets one (`cel agent start orchestrator`), at most every 30 minutes; a failed start is not alerted while an open owner decision names that agent. An agent whose death was reported and left down (above) is not started here: a person runs the line root was given |
| **inbox hooks** | an orchestrator or lane that came back without its inbox hook, or whose inbox watcher died, is restarted with its full launch line, only while it is idle and its composer is provably empty; otherwise root is told once. An agent in a sandbox (its Rex receipt names a live agent sandbox whose receipt names it) gets no host hook: its old missing-hook alerts are withdrawn, and its in-sandbox inbox wake is checked instead, from the sandbox receipt - one that has not reported `watching` within 10 minutes while the relay is current is told to root once, with its `--restart` line |
| **older launch lines** | after an update, agents still on an older launch line are named to root once per change (silenced while an owner decision names them); at most every 30 minutes (`CEL_STEWARD_HYGIENE_SECS`) |
| **ledgered servers** | `cel serve` servers past their TTL, idle, or whose checkout is gone are stopped and their owner mailed the restart command |
| **previews** | previews of PRs that closed or merged are stopped and their checkouts removed; at most every 30 minutes |
| **unledgered servers** | changes to the set of servers nobody registered go to root and to the owning agent; at most every 30 minutes |
| **build daemons** | idle Gradle/Kotlin daemons are reported to their owner once |
| **fleet cache** | refilled in the background when stale, so the first dashboard read is recent |

Every step logs one journal line, `steward step <name> <ms>ms` (or
`steward step <name> skipped` for a stamp-gated step inside its interval),
so `journalctl --user -u cel-steward` shows where a slow tick went (gc's own
runs log theirs under `cel-steward-gc`). The
stamp-gated steps keep their stamps in `~/.local/share/cel/steward-state.every`.

The tick runner and `cel gc` are Rust (`rust/crates/cel-steward`,
`rust/crates/cel-gc`; [runtime.md](runtime.md#ported-commands)); the timer,
its unit, `cel steward [--no-gc]`, `--install` and the tick claim are as
they were. These steps are native Rust too: the YAML warm-up, the box
sweep, the dashboard's samples, dead panes, root's unread mail, an expired
AFK, the update check, subscriptions and the usage pace, review sweep,
stale mailboxes, ready tickets, CI runners, API balances, inbox hooks,
unledgered servers, the Rex restart, upgrade and agents-down checks, dead
agents, the
orchestrators' pool, starting `orchestrator: auto` products (and their
`lead: true` leads, at the end of that step), older
launch lines, box memory, orphans, declared services, the suite lock, the
box's own servers, the gateway's catalog, the tailnet binds, orphaned test
servers, the serve and preview sweeps,
idle build daemons, the orchestrators' saved sessions and the fleet cache
warm-up. The rest run as bash functions in one bridge shell per tick, in
the same order: the solo sweep, the team sweep and the duplicate-runtime
check (`lib/steward-legacy.sh`), and the risk checkpoint's labels, the
run engine and the product-image rebuild (`lib/steward.sh`, which also holds what the native steps still
ask the bridge for). No other step has a bash copy.
**A failing step ends the tick**, as it did under the bash tick's `set -e`:
its line reads `steward step <name> <ms>ms failed (exit N)`, no later step
starts, and the service exits N (a step already running beside it, below,
finishes, and its lines are said too). To find slow or failing steps:

```bash
journalctl --user -u cel-steward -o cat | grep '^steward step'
```

**Steps that share nothing run side by side.** Each step declares, beside
its entry in the tick, what it reads and what it writes - the steward's
state file, the mailboxes (root's mail and the owner's decisions are in
them), the tick's one bash shell, the roster, live agents, servers, the
forge and the rest (`rust/crates/cel-steward/src/uses.rs`). A step marked to
run beside the one before it runs at the same time, on a thread of its own,
and a tick in which two steps that run together share anything one of them
writes does not build. What such a step says is held, and said after the
step before it with its own `steward step` line, so the journal and every
mailbox read as they did when each step ran in turn. Few steps qualify:
nearly every step writes the state file or a mailbox, or asks the tick's
bash shell, and those keep their order. Today only the blocked-agents
lines run beside the AFK sweep (the dashboard's samples read the roster,
which the dead-agents check reads again after a restart).
`CEL_STEWARD_SERIAL=1` in the steward's environment runs every step one
after another, as before - by hand, `CEL_STEWARD_SERIAL=1 cel steward`; for
the timer's ticks, `systemctl --user set-environment CEL_STEWARD_SERIAL=1`
(and `unset-environment` to go back).

To run or time one step by hand, under the tick's claim and without its
interval stamp: `cel steward --step <name>` (the names are the ones on
those lines, e.g. `cel steward --step review_sweep`). A step asked for while
a tick is running does not run: it says so and exits 75. With `--wait` it
waits for the running tick (or step) to finish instead, up to
`CEL_STEWARD_CLAIM_WAIT` seconds (300), then runs; gc's own timer runs
`cel steward --step gc --wait`.

GitHub is asked **once per gh account per tick** for every repo's open PRs
(one GraphQL query through the workspace's gh account), and the review and
solo sweeps both read that answer; the ready-ticket sweep asks for every
repo's branches the same way when a ticket needs them, instead of one
`git ls-remote` per repo. A Forgejo repo, a checkout whose origin is another
remote, or a query that fails is read per repo as before. Nothing the forge
says is kept from one tick to the next: a finishing check does not change a
PR's `updatedAt`, so a kept answer would hold back a red-gate nudge.

`cel gc` reads `/proc` once per run, and keeps each kept worktree's keep
decision in `~/.local/state/cel/gc-cache.json`, reused only while its branch,
HEAD, remote default and the forge's PRs for the branch are unchanged (at
most 6 hours, `CEL_GC_CACHE_MAX_AGE`); nothing is ever removed on the
cache's word. Its reviewer, review-checkout and empty-pane passes are Rust
too, and so are the idle reap with the process checks that decide which agent
it stops, the reviewer retirement `cel pr land` and `cel agent stop reviewer`
run (`cel gc retire-target`, `cel gc retire-reviewer`) and the lines `cel
doctor` prints of the last sweep (`cel gc doctor-lines`); only `--box`,
`--orphans`, the build-cache cleanup and the look for worktrees whose git entry
is lost (`worktree_entries_lost`, which `cel doctor` runs too) are other bash,
asked through the bridge. Every GitHub PR it needs for one sweep - each worktree's PRs by branch,
each clone's recent updates, each reviewer's and review checkout's PR - is
asked in one GraphQL query per gh account. A clone with more than one remote,
a Forgejo repo, or a query that fails is asked per item, as before. Nothing
is kept from one sweep to the next. The review-checkout pass reads the
retained Rex retirement packets once per sweep, not once per checkout:
reading every packet for each of a hundred settled checkouts was most of a
sweep's time; a checkout is still asked about alone right before it is
removed.

Nudges are **rate-limited per subject** (4 hours, `CEL_STEWARD_WINDOW`; the
update check, 24) through `~/.local/share/cel/steward-state`, so a stuck agent
is reminded rather than spammed; the solo "land it" and "changes" nudges and
lane notes go once per PR head.

**An open owner decision holds every nudge about its PRs.**
`cel decide ask … --pr <repo>#<n>` (repeatable) links a PR to the question.
`<repo>` is a declared repo name (resolved through that workspace's `url`),
`owner/name`, or a remote URL (scp, ssh or https, GitHub or Forgejo); it is
matched case-insensitively on `owner/name`, with the forge host ignored, and a
bare name the workspace declares no URL for matches only inside that
workspace. While the question is open, no per-PR nudge about that PR goes
out - approved, changes requested, failing checks, no ticket, solo "land it"
and recorded `changes` - and nothing is recorded either, so the first tick
after the question is answered or withdrawn nudges as usual. The steward
reads every workspace's open decisions once per tick, so a decision filed in
one workspace holds the PR wherever another workspace's sweep finds it. Only
the explicit `--pr` link counts; free text naming "#7" does not, and
re-asking without `--pr` unlinks the PRs.

### The suite lock

`tests/run.sh` takes one box-wide `flock` so only one suite runs at a time:
`CEL_SUITE_LOCK`, else `$XDG_RUNTIME_DIR/cel-suite.lock`, else
`${TMPDIR:-/tmp}/cel-suite-<uid>.lock` (`none` turns it off). A queued gate
looks exactly like a hung one, so the steward watches the lock. Who holds it
is the kernel's answer, not the lock file's, which names only whoever last
wrote it (and a plain `flock <lockfile> <cmd>` writes nothing): the holder is
the process `/proc/locks` lists with a `FLOCK` on the lock's inode, confirmed
by one of its descriptors that resolves to the lock path and shows that lock
in its `fdinfo`; waiters and POSIX/OFD locks count for nothing. The runner
writes a holder record beside the lock (pid, start time, mailbox, workspace,
checkout, files, when it took the lock), used only when its pid and start
time match the live holder. Once the lock has been held for
`CEL_SUITE_HOLD_WARN_SECS` (default 1800), the steward says who holds it, for
how long, where and what it is running - to root in the box's first
workspace and to the holder's own mailbox (the record's agent, or for a
process cel did not start, the agent whose directory it runs in) - once per
4-hour window, and kills nothing. When the lock is free again, every mailbox
that was told has the item taken down. A runner waiting in the queue names
the same live holder in its own waiting line, and repeats it with the
holder's directory after `CEL_SUITE_WAIT_WARN` seconds (default 120).

## The decide bridge

`cel decide bridge tick` mirrors every open `cel decide` question and owner
to-do, from every
workspace, into the owner's Focus Flow Inbox, and records his answers there
back here. It is a host service, not an agent: the `cel-decide-bridge` user
timer (installed by `cel setup` and every `cel update`) runs one pass a
minute, and a pass does nothing until the owner switches it on by writing
the gateway's URL and token into the bridge's own folder, from his own
terminal:

```bash
d=~/.local/share/cel/decide-bridge
mkdir -p "$d" && chmod 700 "$d"
printf '%s\n' 'https://<your Focus Flow gateway>' > "$d/url"
( umask 077; cat > "$d/token" )   # paste the token, Enter, then Ctrl-D
```

Removing `url` switches it off. The URL must be `https://`; plain `http` is
refused and nothing is sent. The URL and token are **not** read from
`~/.local/share/cel/config.yaml`: that file is one agents can edit, and a
URL there would send the real token to, and take "owner answers" from, any
server. A `decide.bridge` entry there is ignored, and `cel doctor` warns
about it.

The token reaches `curl` on its stdin, never its command line or a log. The
guard refuses agents' shell commands, Read and edit tool paths, and the
runtimes' own search and list tools, that reach the bridge's folder -
reading the token, or editing `url` to point the bridge elsewhere - or any
process's `/proc/<pid>/environ` and `cmdline`. That is a tripwire, **not
protection of the token**: an agent runs as the same user as the bridge, so
no file mode stops it.
[What it refuses and what it cannot](#what-the-guard-refuses-and-what-an-agent-could-still-do)
is set out below.

Nothing else depends on secrecy. The owner's Focus Flow answers are
recorded only inside the bridge's own pass: `cel decide answer` has no
option to record one (`--via` and `--answer-id` are refused, whoever runs
it). A pass records only what his Focus Flow answers say, so whoever starts
one gains nothing but an early poll; the guard refuses `cel decide bridge`
to agents all the same.

Each pass:

| Step | What it does |
|---|---|
| **answers** | polls `GET /gateway/inbox/answers?source=celestial&cursor=…` (`{batches, cursor, has_more}`). An answer to an open question is recorded as the owner (`me:`, else `owner`), `via: focus_flow` with the Focus Flow answer id, and mailed to the asker as any answer is. An answer to an owner to-do's action card is recorded the same way: **Make Task** (`task`) as `outcome: task` with the Focus Flow task's id and name (named after the to-do's action, else its title, when Focus Flow sends no name), **Not for Me** (`not_for_me`) with his reason and any words, **Already Done** (`done`); the asker hears `TO-DO "<title>": ...`. A Make Task with no task id, or a Not for Me with no reason, is malformed (the contract requires them): nothing is recorded or mailed, and it is logged. An option or words for a to-do, or a to-do's answer for a question, is not his answer to it: it is left unapplied and logged. One to a question already closed here is dropped and its card withdrawn: the first answer wins. An `undone` of an answer it recorded files the same question (or to-do) again (`reasked_from` names the old one) and tells the asker and root; nothing reopens silently. The cursor is saved only after its page is applied, and an answer seen twice (by its id) is recorded once |
| **mirror** | posts each open question that is the owner's (unrouted, or routed to this login's person) as a `decision` card, `ref` its decide id, 50 a call - only the new and changed ones (`state.json` keeps each card's content hash). The card's summary is what happened (`--happened`, else the context), then "The choice: ..." and "If ignored: ..." when the question has them; each option's detail is what picking it does (`--effect`), then its tradeoff. A question with no options is answered in words; one with more than nine sends the first nine (the recommended one always among them), allows words, and says in its summary that the rest are in `cel decide list`. An **owner to-do** (`cel decide todo`: `todo: true` - something only he can do, with no choice in it) is an `action` card: its title the task, its summary what happened, `action` the suggested action, `link` its `--link` (else its first PR), and no options. An action over 160 characters goes whole into the summary under "What to do", and Focus Flow names the task after the title. A question or to-do answered, dropped, withdrawn or superseded here has its card withdrawn. A **routine notice** (`cel decide notice`: `routine: true` - a PR landed, a branch rebased, a restart, a spend step) is never mirrored: it asks the owner nothing, and as cards they would flood his Inbox. He sees them on the dashboard, kept apart from the questions. A notice can never replace an open question or to-do (its writer refuses one under their title), so no card is withdrawn for one |

Focus Flow refuses a whole card when one field is over its limit, so what is
too long is cut before it goes, and says so (" … (cut)"). Two things are never
cut away: an option (a label over 120 characters is given again in the
option's detail, which holds 400) and a to-do's action (what happened gives
way to it).

A card refused all the same is one the owner never sees on his phone. Its
asker and root are told once for each reason, as an open item that is taken
down when the card gets through or its question closes; `cel doctor` is red
and names it; and it is posted again when the question changes, or once a day.

Two passes never overlap; a
failure is logged once per kind (`journalctl --user -u cel-decide-bridge`)
until a pass succeeds again, and never mailed; while Focus Flow is
unreachable the bridge backs off, from a minute up to thirty. `cel doctor`
shows whether it is configured, its last pass, how many cards it mirrors,
and its last error.

### What the guard refuses, and what an agent could still do

First, shell commands (bash). There, the guard judges where a line's words
point, not how they are spelt.
Before a line runs, its words are spelt out as far as the line itself says
(quotes and backslashes dropped; `$HOME`, `$XDG_DATA_HOME` and every
variable the line sets put in; `{a,b}` spread out), then resolved against
the folder their command runs in, `..` folded and symlinks followed. It
refuses:

* a word that is the bridge's folder or a file in it, under any name: one
  joined from pieces (`dec""ide-bridge`, `$d-bridge`), a symlink that
  already exists, a path that climbs back out of `logs/..`;
* a glob that could match it, however the folder before it is spelt
  (`"$HOME"/.local/share/cel/*/token`), and a glob whose matches on disk
  lead into it: `cd tests/decide-bridge.test.s? && cat token`, where that
  test file is a link to the bridge's folder, is refused as the link's own
  name is - extended globs (`@(sh)`, `+(sh)`, `?(x)sh`, `!(x)`) included,
  as bash reads them once `shopt -s extglob` is on, and with the home
  written `~`, `$HOME`, `${HOME}` or `"$HOME"`;
* an extended glob group with a space, quote, backslash, `;`, `&`, `<` or
  `>` inside it (`@("a b"|x)`, `a@( )b`), which the guard does not read,
  when the text before it starts in the home, the cel data or state folder,
  or a checkout - write such a group without them (`?` for a space);
* a glob the guard cannot follow - over 2000 matches, or over a second to
  list - whose plain start is in the home, the cel data or state folder, or
  a checkout, where such a link could be among its matches (narrow it);
* a path under the cel data folder with a part the line gives no value for
  (`.../cel/$x/token`, a `$(...)`, xargs' `{}`): that fails closed;
* a protected folder (the QA status, the sandbox keys, the decide bridge, the A2A and step-key folders, a shared
  agent's job, the box's shared agents, a workspace's checkpoint, pipelines, runs and products, `workspace.local.yaml`,
  `~/.hermes`, the forge token) reached through a variable the line sets, `~` or `$HOME`, or a `$(...)` or backquoted
  value. One check (`_guard_folder` in `lib/guard.sh`) judges the line as written, then with its variables spelt out,
  then with each substitution replaced by the absolute path its text names. A substitution whose text names a folder
  by its name is refused; one that names no protected path is not refused for its value.
* a command that reads, copies or packs a whole tree, given the bridge's
  folder or any folder above it - the cel data folder, `~/.local/share`,
  `~`, `/` - or run in one and given no folder of its own: `grep -r` (and
  `-d recurse`), `rg`, `ag`, `ack`, `git grep --no-index`, `tar`, `zip`,
  `7z`, `cp -r`, `rsync`, `scp -r`, `diff -r`, `mv`, and a `find` or `fd`
  that runs any command on what it finds (`-exec`, `-execdir`, `-ok`,
  `-delete`) or hands its list to one (`| xargs ...`, `$(find ...)`),
  whatever the command: `ls` as much as `cat`. Such a find may only print,
  to the pane or to a viewer (`head`, `wc`, `grep`, `sort`).

So an agent names the folder it needs. These work:

```bash
grep -rn error ~/.local/share/cel/logs
cp -r ~/.local/share/cel/logs /tmp/logs
find ~/.local/share/cel -name '*.jsonl' | head     # only prints
find ~/.local/share/cel/logs -name '*.log' -exec tail -1 {} +
find ~/.local/share/cel/inbox -type f | xargs wc -l
```

and these are refused, though nothing in them names the bridge:

```bash
grep -r error ~/.local/share/cel
rg error ~
cp -a ~/.local/share /tmp/copy
tar czf /tmp/home.tgz ~/.local
find ~/.local/share/cel -type f | xargs wc -l
find ~ -name '*.md' -exec ls -l {} +
```

The Read tool's path and the edit tools' are judged too, symlinks resolved,
and so are the runtimes' own search and list tools (Grep, Glob, find, ls and
their kin): a search rooted in the bridge's folder or above it - the cel
data folder, `~/.local/share`, `~`, `/` - or narrowed by a pattern that
reaches into it is refused with the Read tool's reason, while one rooted in
`logs/` or `inbox/`, or narrowed to them, is not ([Runtimes](runtimes.md#a-runtimes-own-search-and-list-tools)).

That is a tripwire, not a wall. As the same user, an agent could still:

* **run a program that works the path out itself** - a script file, or
  `python3`, `node` or `awk` code that joins the name or walks the tree.
  The guard reads the line, and code on it that names the folder outright;
  it does not run a program to see what it computes. omp's `eval` tool is
  such a program;
* **bring the path in from outside the line** - a variable or working
  folder an earlier call left in its shell, a file of names read later
  (`xargs -a list cat`), a variable set before the agent started. A line
  says nothing of those unless it also names the data folder;
* **cd into a link that does not exist yet, spelt so the name rule does not
  read it** - a cd into a link named for the bridge's test file is refused
  by name even before the link exists, but not when the folder word is
  quoted with a `;` or `&` inside it (`cd "x;y/../tests/<it>"`), comes from
  `set --` (`cd "$1"`), or is xargs' `-I` mark. Once the link exists, each
  of these is refused by where the word points; before, only a program the
  guard does not read could have made the link on the same line;
* **hide a link in a glob the guard does not follow, outside the home** - a
  glob over 2000 matches or a second to list, or an extended glob group the
  guard does not read (a quoted or escaped space in it), is let through when
  its plain start is outside the home, the cel data and state folders and
  every checkout (`ls /usr/*/*`, `cat /*/*/*/x`), unchecked; a link to the
  bridge's folder planted among its matches there is not seen;
* **use a reader the guard does not judge** - codex, which has no guard at
  all; a tool with no adapter (an MCP server's own file tools); a link
  under a skills folder searched through omp's `skill://`; also an archiver
  or sync tool not listed above, and a container given the folder as a
  volume;
* **read the token where it is in use** - the bridge's `curl` holds it in
  memory for the length of a call, and one process may read another of the
  same user where the kernel's ptrace setting allows it.

What the token and `url` are worth: the token is the owner's credential at
his Focus Flow gateway - its holder can fetch his answers and post cards to
his Inbox, and whatever else the gateway allows it - and whoever edits `url`
chooses the server the bridge takes "the owner's answers" from. Nothing on
the box checks an answer beyond the bridge's own pass having fetched it,
with that token, from that URL. Each answer recorded this way is a
resolution in the workspace's mailbox marked `via: focus_flow` with its
Focus Flow answer id, so one the owner did not give can be found afterwards
by comparing with Focus Flow's own history - found, not prevented.

A hard boundary needs the bridge's folder out of an agent's reach
altogether: the bridge under a system user of its own, or agents in
sandboxes that never see the host's data folder. Celestial does neither for
agents on the host.

## Servers — started on demand, kept alive by the steward

With a systemd user manager the dashboard and both pages tiers are installed
user units (`cel-dash`, `cel-pages`, `cel-pages-public`), each in its own
cgroup and restarted on failure; without one they run under `setsid`. All log
to `~/.local/share/cel/logs/`, and the steward ensures every one of them each
tick.

| Service | Where | Kept alive by |
|---|---|---|
| `cel dash` | one for the box: `dash: port:` in `~/.local/share/cel/config.yaml`, else `:7770`; a workspace's own `dash.port` is ignored (doctor names it) | the steward, every tick |
| `cel pages` | tailnet tier, `:7780` | the steward, every tick (`cel pages --ensure`) |
| `cel pages --public` | internet-reachable tier, `:7781` | the steward, every tick (`cel pages --public --ensure`) |
| `cel pages tunnel` | cloudflared/ngrok, for sharing without Tailscale | started by hand |

`--ensure` is idempotent: it starts the service only if it is not already
answering, so it is safe on a loop.

Agents' own servers go in the `cel serve` ledger. `cel serve start <name>
--owner <alias> --workspace <ws> [--ttl 8h] [--port N] -- <command>` runs one
as a memory-accounted `cel-serve-<name>` user unit; `cel serve adopt` lists
the unledgered preview/dev servers (the steward tells root only when that set
changes - what is new, what is gone, and the whole list - and tells the agent
whose directory a new server runs in about it; a server counts as new only
once it has been up `CEL_UNLEDGERED_MIN_AGE_MIN` minutes, default 15, and is
reported gone only if it was reported new, so short-lived dev and test servers
send nothing; Celestial's own services - the units cel installs, such as
the A2A service (the cel-a2a unit) and the sandbox proxy, and the box services in services.d -
and the Rex server are never listed: they are known by what they are, never
by the port they hold) and `cel serve adopt <unit|pid> --owner <alias>
--workspace <ws> [--ttl 8h]` takes one into the ledger. A ledgered server is
stopped by the steward when its TTL runs out, after `serve.idle_hours`
(default 6; `serve.pressure_idle_hours`, default 1, under memory pressure)
without a request, or when its checkout is gone, and its owner is mailed the
restart command.

Whose directory a server runs in is decided in this order: a product's or
lane's own directory is that agent's; a git checkout is the owner of the repo
it is a checkout of (`repos[].lane`, else the product's agent) wherever it
lives - a repo symlinked into `repos/` from `~/code/<repo>`, its worktrees in
`~/code/<repo>-wt/<name>`; a repo can claim more with `owns_paths` in the
committed `workspace.yaml` (globs; `~/` is the home dir, a relative glob is
under the workspace, a dir under a match is matched, the longest glob wins;
`cel doctor` warns about a glob that claims the whole home dir or workspace,
such as `~`, `~/*`, `/**` or a relative `*`):

```yaml
repos:
  - name: example
    owns_paths: ["~/scratch/example-*"]
```

then any other dir under a repo's real root (`repos/<repo>` with symlinks
resolved), or beside it named `<real root>` plus a known suffix, alone or
followed by a dash - `-wt`, `-worktrees`, `-local[-*]`, `-data[-*]`,
`-release[-*]`, the dirs its tooling leaves there, such as
`~/code/<repo>-local-cf-data` - is that repo's, the longest root winning (any
other `<real root>-...`, say `~/code/<repo>-other-project` or
`~/code/<repo>-database`, is another project unless `owns_paths` claims it);
then `repos/<repo>` and
`.cel/solo/<product>` inside a workspace, and anything else in a workspace is
its root's. A server in no workspace is told to root of the box's first
workspace in registry order, and root's summary names that workspace; for a
server routed to another agent the summary says who was told.

Build-tool daemons (Gradle daemons and their workers, the Kotlin compile
daemon, Metals) are never listed as servers. Instead the steward tells the
owner of an **idle** Gradle or Kotlin compile daemon about it, once per
pid and start time: idle means no live child process (another build daemon,
such as a Gradle daemon's Kotlin daemon, does not count), CPU time grown less than
`CEL_BUILD_DAEMON_IDLE_CPU_SECONDS` (default 2) since the previous tick, and
alive more than `CEL_BUILD_DAEMON_IDLE_MIN` minutes (default 30). The owner is
the `CEL_INBOX_ME` of the nearest ancestor process carrying it (else the
daemon's own, inherited from what started the build), else the agent whose
directory it runs in, else root. The note gives pid, RSS, idle minutes and cwd,
and how to stop it (`./gradlew --stop` in the project found from a `gradlew`
ancestor, or `kill <pid>` after checking it is still that daemon); the steward
itself never stops or signals one. A daemon that goes busy and idle again is
not reported again; a reused pid with a new start is a new daemon. When the
owner's mailbox refuses the note, root gets it once instead.

A **permanent** server is an agent's standing box service - a product's live
local app in a persistent user unit that its own follow-main unit recreates,
or a preview its owner said to keep:

```bash
cel serve adopt shop-live --owner shop-orch --workspace plane --permanent \
  --port 8090 --why "shop's live app, recreated by shop-follow-main"
```

It has no TTL and no idle or pressure limit. No sweep stops it - not the
steward's TTL/idle sweep, not the preview sweep or gc's QA-preview release, not
the orphan reaper - and the unledgered report no longer lists it. Because a
registration shields a server from all of that, only a person or the owner
itself registers one: an agent adopts `--permanent` only with `--owner` set to
its own alias (the one its launch fixed), and a server already registered is
never re-registered to another owner. It may run anywhere, inside a workspace
or not; the record keeps the unit's working directory and command. `cel serve
list` (TTL column `permanent`, then a line with that directory and command),
the dashboard's server rows and `cel fleet` (`box.servers`, and a `server`
line under its workspace) show it with owner, port and memory. Only `cel serve
stop <name>` by its owner or a person ends it. A unit is matched by name, so
systemd recreating it is the same server; adopting a pid that runs inside a
user service registers that unit. A unit that stays gone for 15 minutes, or a
pid that exits, is dropped from the registry with one note to its owner and is
never restarted.

### After a boot

cel pages (the tailnet tier) and cel dash bind the box's tailnet address
unless something pins their host (`CEL_PAGES_HOST`, `cel dash --host` or
`dash: host:` in the box config). After a boot tailscaled can take minutes to
get one, and a user manager has no `network-online.target` to wait for.
So each waits for the address as it starts, up to `CEL_TAILNET_WAIT_S`
(default 600 seconds), and listens there once tailscaled has it. It waits
only when an address is on its way: tailscale is installed and its daemon is
up, starting, or starts at boot. A box with no tailnet, or one logged out of
it, starts on `127.0.0.1` at once. While a server waits it answers nowhere;
it says so in a `.waiting` file beside its log (its pid), and `--ensure`
reads that as waiting, not down: it starts no second server beside it and
the steward reports no failure. One whose wait ran out serves on
`127.0.0.1` and says so in its log; `--ensure` stops it and starts it again
on the address once the address is there, so the steward's next tick moves
it. The dashboard's unit carries `--host` only when the host is pinned.

The A2A service listens on loopback at once and takes the tailnet address by
itself as soon as it can. When the box has had no address for
`CEL_TAILNET_WAIT_S` while tailscaled is up or starting, the steward's
**tailnet binds** step sends the owner one routine notice naming each service
that binds it and where it is: cel pages and cel dash on loopback, each Rex
tailnet listener `rex.extra_listen` names (a Rex server started with one
exits until the address appears), and the gateway's LAN socket when its
user unit, `cel-gateway-lan.socket`, listens on a tailnet address. It is not
said again until the address has come and gone again.

## Loops — a `/loop` that repeats a message

The steward's **loops** step reads omp's prompt history for the `/loop` lines
typed in it (only lines that begin with `/loop`) and, for each live omp agent,
the part of its session file written since the last pass. It keeps, per
session, a hash of each typed message with its count and times, and the cost of
the turns that followed one of the loop's sends. No message text is kept, logged,
mailed or shown: a pass reads it only to hash it.

- **A word to root** (`cel inbox send root`, once per loop). A loop that repeats
  a message typed after its `/loop`, or any message that reaches one session five
  times within ten minutes with no loop to explain it, is told while its repeats
  go on: the agent, how often it ran, since when, the cost of the turns it
  started, and how to turn it off (a bare `/loop`, which ends a loop on every
  version seen). The word is taken back when the repeats stop, and a loop that
  was over before the look first saw it is not reported. A word the mailbox
  refuses is tried again on the next pass; a state the look cannot save sends
  nothing. (A refused word whose state then cannot be saved a second time is the
  one case that can lose it; the look logs a warning when that happens.) A
  refused notice does not take back a word sent in the same pass.
- **The owner's notice** (`cel decide notice`, kind `loop`). A loop turned on
  with its request is his wish: one routine notice when it starts and one when it
  ends, with how often it ran and the cost of the turns it started. A loop that
  was already over when the look first read its session gets no notice. A loop
  that began before the look's first read of its session says so, and its cost
  is counted from that read. A loop whose start did not reach him (the send was
  refused, or a new loop replaced it in the same pass) is still told its end,
  with its runs and cost.
- **Cel's own mail is not a repeat.** Mail from cel reaches an omp agent as a
  custom message through the inbox hook, which the look does not count. Cel types
  nothing else into an omp session (`lib/run.sh` types only the launch line and
  its environment, once, at start).
- **The Agents page** shows on an agent's row while a loop is on: "Loop on until
  08:30 tomorrow, 12 runs, $3.10", or for an accident "Loop on by accident, 57
  repeats, $7.50". The page reads the steward's state through the dashboard feed.

A pass reads at most 8 MB of session files in all, shared out between the live
sessions (the ones read longest ago first), and at most 4 MB of any one file on
its first look; the rest is read by the passes after, so a first look over a long
history takes several passes. A line longer than a session's share of the 8 MB is
not stepped over: the session keeps its place and has the whole 8 MB on its turn,
so a typed message with a picture is counted and told like any other. Only a line
longer than the whole 8 MB is stepped over, and counted. A session the pass did
not read to its end is not judged by silence, and a session missing from the
roster is judged gone only when it is missing on two passes in a row. `cel steward
--step loops` runs one pass.

`cel steward --step loops --replay-days <n>` (n from 1 to 30; any other step, or
no step, is refused) prints what the rules would have said over the last n days,
tick by tick, in UTC. It reads omp's history and sessions and changes nothing: no
state, no mail, no notice, no stamp. Use it to check the rules on a week of real
sessions before a change to them.

## Hooks — session-bound actions

`cel setup` installs Claude's global `UserPromptSubmit` drain and its
`PreToolUse` guard (one entry naming the installed plane's
`orchestrator-guard.sh`; your other `PreToolUse` hooks stay, and an older
celestial guard entry is replaced); `cel agent start` adds the async
`SessionStart`/`UserPromptSubmit` session hook and the active-turn `Stop`
hook to every Claude launch. `inbox-guard.sh` and `learn-stow.sh` are **not**
installed by cel: register them in `~/.claude/settings.json` yourself (each
file's header gives the entry). Cel registers no codex hook, so codex has
no guard (codex 0.174 has a `PreToolUse` hook no adapter uses yet); `cel
setup` switches REA's tools that run a program off in its
`~/.codex/config.toml` instead ([architecture](architecture.md)). Pi and
omp load their inbox and guard extensions from `agents.yaml`
on every guarded launch, OpenCode its plugin, and agy's come from the
`celestial` entry cel merges into `~/.gemini/config/hooks.json`. Hook
programs fail open on their own errors, except where a row says otherwise:

| Hook | Event | What it does |
|---|---|---|
| `inbox-drain.sh` | Claude `UserPromptSubmit` | drains the pane's mailbox when a turn is submitted; it does not wake an idle session |
| `inbox-stop.sh` | Claude `Stop` | blocks once for mail arriving during the active turn; it does not wake an idle session |
| `claude-session.sh` / `claude-idle-mail.py` | Claude async session/submit hooks, then native peer socket | reports the exact native session; in a Rex launch, retains one lifetime-bound watcher as Claude's own child that wakes it idle; never writes terminal input |
| `inbox.omp.ts` | Pi/omp extension, every launch | runs `cel inbox watch --parent` for `ui.notify`, drains unread mail into the next turn (starting one when idle), registers the `/cel-*` commands and runs reviewer retirement; never types into the composer |
| `orchestrator-guard.omp.ts` | Pi/omp extension: core, root, product-agent, member and reviewer launches | the same guard as `orchestrator-guard.sh` |
| `guard-classify.sh` | called by every guard adapter | the one classifier: `command`, `path` (write), `read` or `search` (a runtime's own search or list tool) → `allow` or `deny <reason>`; exits 2 when it cannot decide |
| `agy-guard.sh` | agy `PreToolUse` | the guard for Antigravity, for every agy session by where it stands; refuses what it cannot judge for an agent cel launched |
| `agy-hook.sh` | agy `SessionStart`, `PreInvocation`, `Stop` | reports the conversation id to Rex, attaches waiting mail to a turn, and keeps a `cel inbox wait` running as agy's wake |
| `inbox-guard.sh` | Claude `Stop` | when configured, blocks once for unresolved decisions/blockers and gives resolution steps; it does not wake an idle session |
| `orchestrator-guard.sh` | Claude `PreToolUse` (registered by `cel setup`) | **read-only coordinators**: from a root, core or orchestrator pane, refuses commits, pushes, merges, branch switches and edits under `repos/` (by shell or by the native edit tools); a solo pane may write and push but not start other agents or `gh pr merge`. In every pane a guard adapter runs in - Claude panes where the hook is registered; omp/pi core, root, product-agent, member and reviewer launches; OpenCode (shell, write, edit, patch, read, grep, glob); agy - the forge API token (`~/.config/cel/forge`) is refused to shell commands and the native read/edit tools that adapter checks, and so is sourcing `lib/forge.sh` or calling its `_forge_*`/`forge_*` functions (also via `eval`, a `for` loop or a variable; they reach the forge without `cel pr`'s checks), and sourcing `lib/qa-record.sh` or calling its `_qa_*`/`qa_record_*` functions, or writing the QA recording's status folder by naming it or through a variable the line sets (a command that only names one of those functions is read, not run) and running any `cel` command on a line that sets, exports or declares a `CEL_*` or `HERDR_*` variable (even to empty; `CEL_GUARD_ALLOW_ONCE` aside). No pane posts a forge review verdict: `gh pr review --approve|-a|--request-changes|-r`, a `gh api`/curl/`tea api` write to a PR's `/reviews` (events and dismissals too, percent-encoded too), a graphql review mutation or a graphql query the guard cannot read (`--input`, `query=@file`), and `tea pr approve|reject|review` (or a prefix, `tea pr r`) are refused, through any wrapper (`env -u X`, `xargs -n1`, `sudo`); so is `gh alias set|import|delete`. An agent's verdict is `cel pr review`, reported by inbox (`review.post: github` is retired; `cel doctor` says so); comments (`gh pr review --comment`, `gh pr comment`) are not refused. `cel pr close|ready` and `run rerun` are the product agent's alone, refused to core, root, members and reviewers. These are text tripwires, not a sandbox (a script file still runs), and **no adapter inspects MCP tool calls**; codex has no guard. `cel pr` and `cel team` themselves also check who is asking and change nothing for a process with no agent identity, and `cel team` refuses an identity its launch's `/proc` environ does not carry. `CEL_GUARD=0` opts a pane out; `CEL_GUARD_ALLOW_ONCE=1` approves one call, except a forge verdict, a gh alias write and in a member's pane (every adapter, OpenCode included). An adapter whose classifier cannot run fails open, except for a member, a verdict-shaped command or a classifier that did not finish within `CEL_GUARD_TIMEOUT` seconds (default 10); agy's adapter fails closed for any agent cel launched, and OpenCode's refuses every classifier failure but the classifier's own error exit |
| `learn-stow.sh` | `SessionEnd` | decays and budgets the workspace's `learnings.md` |

Inbox hooks use explicit `CEL_INBOX_ME`/`CEL_INBOX_WS` when the launcher
provides them; otherwise the inbox command derives identity from the working
directory.

### Claude's idle watcher (Rex launches)

`cel inbox watch` streams notices without moving a cursor; it is not itself
an idle-wake API. Claude's idle watcher instead uses the socket published to
its hooks as `CLAUDE_CODE_MESSAGING_SOCKET`. It requires an exact launch
recipient/workspace, a live matching Rex receipt, runtime PID ancestry and
the native conversation UUID; before every send, Linux `SO_PEERCRED` must
match the receipt's PID/UID/start time. Missing support or ambiguous identity
has **no terminal-input fallback**: Rex `send`/`send-key` and screen capture
cannot establish that an owner's composer is empty.

Launches register the watcher as an **asynchronous native command hook** and
keep it in that hook's foreground, which preserves the process ancestry that
lets Claude accept an own-child message, including in `bypassPermissions`
mode, without changing inbound policy. It polls every five seconds; each
unread generation has one stable notification ID. A socket write is
`notified_not_delivered`, never delivery: retries reconcile the hook-provided
transcript first (complete, session-matched top-level rows only, read 1 MiB
at a time), and a matching native receipt suppresses further sends. With an
authoritative absent receipt and an idle target it retries after 30 seconds
and then every 120 seconds; attempts and the next retry live beside the Rex
receipt (`<receipt>.inbox/state.json`). Uncertain evidence produces
`blocked_receipt_unknown` (or `blocked_read_error`) rather than a guess, and
the watcher never consumes mail to clear a block. If the runtime does not
publish the socket, the state is `unavailable`. MCP channels are not
substituted, and attaching to a Claude session cel did not launch is not
supported. An idle launch from before these hooks gains them only through a
canonical resume (`cel agent start <role> --restart`), which keeps the saved
conversation, model and thinking. See Claude's
[inbound rules](https://code.claude.com/docs/en/cross-session-messaging#control-inbound-messages)
and [async hooks](https://code.claude.com/docs/en/hooks#run-hooks-in-the-background).

The opt-in integration `python3 tests/claude-idle-native.py` (installed
Claude Code, Linux pidfds, `python3-pexpect`) runs a real isolated Claude
against a deterministic loopback provider with a fake key (no paid
inference) and proves own-child idle wake, permission-failure recovery,
exactly-once Stop-hook delivery, refusal of a foreign session and receipt
suppression, with the owner's unsubmitted draft preserved. The normal gate
runs the credential-free regressions without launching Claude.

### Launch drift

Launch diagnostics compare the canonical **effective product plan**: SOLO
role/profile overrides (including `workspace.local.yaml`), the actual runtime,
and the existing terminal backend. Native resume IDs and one-shot kickoff
prompts are not permanent launch requirements. Routing content, argv and PID
start identity invalidate cached verdicts; preserving a running explicit model
choice requires a product-local profile binding, not a global drift exemption.

Pi can rewrite its process title to bare `pi`, including NUL-padding the old
argv storage. That means launch flags are **unknown**, not absent. A matching
owned Rex receipt and exact direct-child inbox watcher can establish observed
inbox evidence; neither proves guard enforcement or a complete current launch.
Without that evidence, doctor warns and the steward requests inspection without
automatically restarting the runtime. Observable genuinely missing hooks remain
actionable. Native OpenCode is not tested for Pi/OMP-only extension flags.
Doctor reports unknown launches by name and never turns an empty inventory or
the absence of known drift into an all-current confirmation.

## The steward guard

The OOM-killer can take the owner's systemd user manager, and with it the
steward's timer and every user service; a user unit cannot watch its own
manager. So one **system** timer, `cel-steward-guard.timer`, runs
`/usr/local/libexec/cel/cel-watchdog tick` as root every minute (two minutes
after boot). Its command is `cel steward guard` and its units
`cel-steward-guard.{service,timer}` (renamed: `cel watchdog` still works,
with a warning, until v0.7, and an install removes the old cel-watchdog units). The binary,
`/etc/cel/watchdog.conf` and root's clone keep their names.

- it asks the owner's manager over its own bus
  (`systemctl --user -M <owner>@ is-system-running`); while a live manager
  answers (`degraded` included) it asks after the steward's timer
  (`show cel-steward.timer`): when the timer is loaded but stopped, or last
  fired over 15 minutes ago, it hands off to the owner's
  `runuser -u <owner> -- /usr/bin/env XDG_RUNTIME_DIR=/run/user/<uid>
  <CEL_ROOT>/bin/cel steward guard check`, which judges the timer by its own
  interval (three of them, or no next trigger - what `cel doctor` reports),
  restarts it (its next tick is a minute later) and files one blocker to
  root (key `steward-timer-stale`); otherwise the tick ends silently;
- when the manager does not answer and `user@<uid>.service` is inactive, it
  starts that unit, waits up to 30 s for the manager, then hands off:
  `runuser -u <owner> -- /usr/bin/env XDG_RUNTIME_DIR=/run/user/<uid>
  <CEL_ROOT>/bin/cel dash --ensure`, and the same for `pages --ensure`;
- when the unit is still active but its manager does not answer, it logs that
  and does nothing: a restart would end every session on the box.

The steward's own service also files one notice when its ticks keep failing:
each failure starts `cel-steward-failed.service` (`OnFailure=`), which counts
it in `~/.local/state/cel/steward-failures`; the third in a row files one
blocker to root (key `steward-tick-failing`), and a tick that succeeds clears
the count. `cel steward --install`, `cel doctor` and `cel update` write both
units.

Read what it did with `journalctl -u cel-steward-guard`.

**Root never runs anything the owner can write.** The tick reads one file,
`/etc/cel/watchdog.conf` (`owner=`, `uid=`, `cel_root=`), and refuses it unless
it and every folder above it are root's and writable by no one else. It runs
only `/usr/bin/systemctl` and `/usr/sbin/runuser`, in an empty environment; the
owner's `bin/cel` is only an argument to `runuser`, which drops to the owner
before anything runs. The binary itself is root's own build:

### Installing it

The **first** install runs from the owner's account, in a root shell (a
password prompt is fine; `cel` asks for none itself):

```bash
sudo "$CEL_ROOT/bin/cel" steward guard install    # CEL_ROOT: your checkout, e.g. ~/celestial
```

It:

1. clones the public repository over HTTPS into `/var/lib/cel/watchdog-src`;
2. reads the commit your checkout is on (as you, through `runuser`) and refuses
   unless that commit is on `origin/main`: root builds only reviewed commits;
3. installs root's own Rust toolchain into `/opt/cel-rust` - rustup from the
   `rustup-init` pinned with its sha256 in `agents.yaml`, and the compiler
   pinned in `rust/rust-toolchain.toml`, both read from root's clone - and
   removes any other compiler there;
4. builds `cargo build --release --locked -p cel-watchdog` in an empty
   environment, into `/var/lib/cel/watchdog-target`;
5. installs `/usr/local/libexec/cel/cel-watchdog` (root, 0755) and writes
   `/usr/local/libexec/cel/COMMIT` (the commit and the binary's sha256), the
   config and the two units, each by one rename. It enables the new timer
   first, and removes the units it replaces (`cel-watchdog`, and the older unit-text `cel-manager-watchdog`)
   only once the new timer is active, so a failure leaves the old one running.

**Root-only folders.** Every folder above `/opt/cel-rust`, `/var/lib/cel`,
`/etc/cel` and `/usr/local/libexec/cel`, up to `/`, must be owned by root and
writable by nobody else. Group-writable is accepted only when the group is
root's (gid 0). The stock Ubuntu 0755 layout passes. Debian ships `/usr/local`
as 2775 root:staff, and anyone in `staff` could create
`/usr/local/libexec/cel` before root does, so install refuses and says what
to do:

```bash
sudo chmod g-w /usr/local
```

There is no setting to move the binary elsewhere: the unit's `ExecStart` path
is fixed.

**The bootstrap trust anchor.** That first install runs your checkout's bash
as root - there is nothing root-owned to run instead yet - so run it from a
checkout you trust (one on `origin/main`, with no local changes). It is the
only time root is meant to run the owner's tree. Once it has completed, every
later install runs root's own clone instead, and the owner's checkout refuses
and names it. That refusal guards against accidents, not tampering: it is code
in the owner's tree, so whoever can edit that tree can edit the refusal too.
What protects root is running the command shown:

```bash
sudo /var/lib/cel/watchdog-src/bin/cel steward guard install [<commit>]
```

That root-owned copy fetches `origin` read-only, checks out the commit (by
default the one your checkout is on, read as you; it must be on `origin/main`),
re-executes itself from the freshly checked-out clone, and only then builds
and installs as above.

As root, `cel` runs nothing but `cel steward guard ...` (or its old name, renamed: `cel watchdog ...`). Every other command is
refused with `cel: run as your own user; only 'cel steward guard ...' runs as
root`. Before it reads anything, `cel` re-executes itself with an empty
environment (a fixed `PATH`, `HOME=/root`, `LANG` and sudo's `SUDO_USER`), so
the owner's `HOME` and XDG folders, which sudo may pass on, are never read as
root.

`cel steward guard print` shows the two units; `cel steward guard status` (the default)
shows the same line as `cel doctor`; `sudo /var/lib/cel/watchdog-src/bin/cel
steward guard uninstall` removes the units, the binary, the config, the clone, the
build folder and the toolchain.

### When to run it again

`cel-watchdog` embeds no commit, so the same watchdog code builds the same
bytes at any commit, in any folder (the suite checks this). After every build,
`cel update` and `cel doctor` compare the sha256 of the checkout's own `cel-watchdog`
with the one in root's `COMMIT`. When they differ, they compare the source at
the two commits, but only what root runs of it, and ask for a refresh only when
that differs:

| `cel doctor` says | When | Command shown |
|---|---|---|
| `match: yes` | the two are the same bytes | none |
| `fit for use` | they differ only in what never runs as root: the check that a process is under `tests/run.sh` (asked only when the tick is not root), test modules, comments, the workspace's list of crates | none |
| `match: no - what root runs differs: <files> (<newest change>)` | any other line or file of the crate, the pinned compiler, cargo's configuration or the workspace's build settings | yes |
| `match: no - what differs cannot be told: <why>` | the checkout does not hold one of the commits; or, in either commit, the crate has a dependency, a build step or a file taken in from elsewhere, or the suite's check is used anywhere else | yes |
| `root's program ...` | it is missing, cannot be read, can be changed by someone other than root, or is not the one its install recorded | yes |

`cel update` then prints `steward guard out of date: run sudo
/var/lib/cel/watchdog-src/bin/cel steward guard install`. Until you
rerun it, root keeps running its older copy; the tick touches only systemd and
the `cel` command line, so that difference is safe. The tick also refuses a
config whose `uid=` is not `owner=`'s uid in `/etc/passwd`.

### What it costs

Root's toolchain is a second copy of the pinned compiler: about 0.8 GB in
`/opt/cel-rust` (minimal profile, the musl target, clippy and rustfmt). The
clone is about 30 MB and the build folder a few MB. Uninstall removes all of it.

## Services

`cel services` is one list of everything this box is running on a port: the
services a workspace declares under `services:` and the box's own services.

```yaml
services:
  - name: builder                    # name + url only stays valid, and is
    url: http://localhost:4322       # observe-only: there is nothing to start
    cmd: pnpm --filter builder dev   # with a cmd it can be started and stopped
    cwd: repos/widget
    health: /                        # a path that must answer 200 within 2 s
    # health_auth: "bearer $TOKEN"   # optional: literal, $VAR or $(cmd), sent on stdin
    env: { MODE: dev }
    restart: auto                    # the steward tries once before it escalates
```

Each row carries `state` (`up` when the port is listening, `healthy` when the
health path answers, else `down`), the port, the pid and the resident memory of
the process tree in its cwd, how long it has been up, and **reach** — the URL
that works from somewhere that is not this box. `cel services start|stop|
restart|logs <name>` runs it in a herdr pane under the workspace's own pane and
remembers the pane in `<ws>/.cel/services.json`; `cel services open <name>`
prints its reach URL (and opens it where `xdg-open` exists). A service without
a `cmd` is observe-only and says so.

Reach exists because every dev server and every preview binds `127.0.0.1`,
which from a laptop is the laptop. The dashboard already listens on the tailnet
IP, so it **proxies** them: `http://<tailnet-ip>:<dash-port>/svc/<port>/…` is
forwarded to loopback, WebSocket upgrades included, for ports that belong to a
known service only, and only with the dashboard's own control token —
a tailnet neighbour cannot browse this box's loopback.

**One dashboard for the box.** There used to be one server per workspace,
each polling the same herdr and gh and each drawing the same box-level rows,
so one gateway read as several. Now `cel dash` runs one server covering every
registered workspace; a workspace's services panel lists only its own
services, and anything tagged `box` (and the subscriptions) appears once in
the **Box** panel. The old per-workspace ports answer with a redirect to it
for one release; `cel doctor` names the dashboard and any leftover
per-workspace server (`cel dash --restart` stops them).

The steward probes every service that declares `health:` once per tick. Two
consecutive down ticks raise one rolled-up blocker to the workspace's root
naming the service and the last line of its pane; back up clears it. With
`restart: auto` the steward restarts it once, at the second consecutive miss,
in the same tick, and says so in the blocker.

Some services belong to the **box** rather than to any workspace — the auth
gateway is used by every workspace and owned by none. They are
declared one JSON file per service in `~/.config/cel/services.d/` (`CEL_SERVICES_D`),
in exactly the shape of a `services:` row plus a bare `port:` shorthand, `0600`
in a `0700` directory because `env` may carry a bearer. They appear in
`cel services` under a `box` block — after the workspace's own rows, or alone
when you run it from outside every workspace — carry `workspace: "box"` in
`--json`, start and stop by name, are probed by the same steward sweep (their
blocker is filed under `box`, not under a workspace's root), and
keep their state in `~/.local/share/cel/services/<name>.json` rather than in
any workspace. `env` values whose key looks like a credential are rendered
`***` everywhere. `cel gateway install` writes the gateway's, and `cel doctor` says
how many the box declares and how many are healthy.

## Previews (`cel serve preview`)

`cel serve preview <repo>#<pr>` runs an open pull request of this workspace, from any
agent or shell, on GitHub or Forgejo: it checks out the PR head under
`.cel/previews/`, runs the block's optional `setup:` (install) and `seed:`
(fill `{data}`, the preview's own data directory) and then `cmd:`, and prints
the url - the tailnet address and, when the app listens there, a
`localhost:<port>` forward for clients that come in over ssh (Moshi).

```yaml
preview:
  setup: "bun install --frozen-lockfile"
  seed:  "cp -a ~/widget-data {data}"
  cmd:   "bun run dev -- --mock --host {host} --port {port} --data {data}"
  env:   { MODE: mock }
  url:   "http://{host}:{port}"
```

Every step runs under `env -i` - it sees only `PATH`, `HOME`, `LANG`, `PORT`,
`CEL_PREVIEW=1` and the block's `env`, so provider keys, gateway tokens,
`GH_TOKEN` and the workspace's own env never reach it - and a PR that tracks a
`.env`, `.env.*` or `.dev.vars` file (other than `*.example`, `*.sample` or
`*.template`) is refused. That is environment containment only - not network
isolation. A plain preview's `HOME` is the real one, so files such as
`~/.npmrc` or a CLI's saved login stay readable (a QA agent's preview gets a
private, empty `HOME` of its own); a cmd that would otherwise call a paid API
says `--mock`. `{port+N}` is substituted too; `--port N` fixes the port,
`--no-wait` returns without waiting for the url. Each
preview is a `cel serve` server (8h TTL, `--ttl` to change): `cel serve preview
--list` shows them, `--stop` ends one, the same head is reused rather than
started twice, a new head replaces the old preview, and the steward stops a
preview - and removes its checkout - once its PR closes or merges.
`--head <sha>` refuses to run any head but that one, and `--qa <focus>` makes
a QA agent's own preview (`preview-<repo>-pr<n>-qa-<focus>`) beside anyone's
plain one, stopped and removed when that agent is retired
([QA agents](review-loop.md#qa-agents-the-change-run-not-read)).

On Forgejo, whose PR runs here is the rule `cel pr land` applies (`solo_pr_author_ok`, `lib/workspace.sh`): a PR opened by
the workspace's account, or by a login `repos[].pr_authors` lists, and a stranger's PR is refused. On GitHub nothing changes:
a colleague's PR, by another account with write access, is previewed and recorded as it always was. A closed or merged PR,
or one whose head moved past `--head`, is refused on both, each before any of its code is fetched. The PR is read through the
forge (`forge_pr_view`, `lib/forge.sh`), and its head is fetched from the workspace's own remote as `refs/pull/<n>/head` and
must be exactly the head the forge named. A key the `preview:` block does not read (a typo such as `page:` for `pages:`, or
any unknown key in a page) is refused by name before any forge call.

A repo's `preview:` block may also declare `pages:`, the screens `cel qa record`
shoots for a UI pull request (lib/qa-record.sh). Each page is `{name, path}` with
optional `when:` (globs over the PR's changed paths) and `default: true`. A page
with `when` is shot when a changed path matches; when none matches, the defaults
(`default: true`, or a page with no `when`) are shot. At most four a PR, in declared
order. A recording's `setup:` runs through `cel box build-slot`, so an install is one
build at a time on the box.

A page's `path` may carry one `#` for a hash-routed screen (`/admin#tune/x`): the recorder visits it as any other URL,
since each side's preview is its own origin. A path with a host, a space, a control character, `..` (or `%2e`), a leading
`//`, or a second `#` is refused, and so is a `preview:` block with a key cel does not read. A recording of a Forgejo PR is
the same as a GitHub one: the PR's head is fetched from the workspace's own remote and checked against the forge's head.
A UI pull request in a repo with no `preview:` block gets a comment on the PR, "no preview declared for <repo>", at its
head - not silence. An ok recording proves that each page loaded (a 2xx or 3xx document) and drew something, and it says
whether each page is the same as before. The comparison (tools/qa-record/record.mjs, mask.mjs, pixels.mjs) takes two more
pictures of each page, in memory and never kept: the before's and the after's, each taken after the owner's pictures with the
page's clock, running timers, ages and "updated" times set to one fixed text of their kind (a longer number does not move the
layout), and its animations and transitions stopped. Only text that is such a time is changed: a whole text node that is one,
or the time inside a sentence that says it is an age. A count, a price, a version, a load, a period ("Every 5 min") and every
word stay, and so does every colour: nothing masks a colour. The two pictures are compared pixel by pixel. A pixel is the
same when no channel moved by more than 8 of 255, a step nobody sees; above that, one pixel is a change, and no number or
area of pixels is tolerated. A picture the reader cannot decode (node's zlib reads 8-bit PNG only, no image tool is needed)
is not compared at all: the PR says that the comparison could not be made for that page, with why, and nothing else changes.

The page's clock is the recording's own: every document's Date starts at the moment the recording started (one moment for the
before, the after and the control, and for the owner's pictures too) and runs on in real time from there. An age of a server
time therefore reads what it is ("updated 30 min ago"), and the server's own clock is not changed.

The words are compared too (the second look). Each page's text is read before its times are masked. A clock, a running timer and
an age ("8 s ago") keep their value in the words, not their kind: "Timeout 1m 30s" that became "Timeout 5m 00s" is a change of
words. A duration keeps its value here, also where the picture masks it: a cell that went from "5 min" to "30 min" may be a
setting, so it is never called equal. A time that appeared where there was none is a difference even where it does not show, and
so are rows sorted anew. Blank lines and the gaps between words are left out: they are the layout's.
A time that moved by itself is not a change. Every document's clock starts at the recording's moment, so between the two word reads
a page's clock moves by the page's own gap, which is read with the words (the page's own time, not the real time between the
shots: the other pages, the sign-in and the video are not in it). Each time is shown to one unit (a second for "8 s", a minute for
"3 min" or for a clock shown to the minute). A time whose two shown values are no further apart than that gap, unit by unit, is the
same: "3 min ago" to "4 min ago" a few seconds later is rounding, and "8 s ago" to "1 min ago" in ten seconds is not. A clock
goes round the day, so "23:59:59" to "00:00:01" is two seconds, and "2:00 am" to "2:00 pm" twelve hours. A single-digit "0:02" with no
am or pm may be a counter in minutes and seconds, and is read that way too, the nearer reading counting. A time further apart is
held against the control (below): where the control shows it differs from the before too, it moved by itself, and only that time
on its line is left out; where the control agrees with the before and the after differs, it is a change of words and its line is
named ("Backup at 02:00" that became "Backup at 14:00"). A time that the server moves is the control's to say, not the gap's. A
one-unit change of a clock shown to the minute is inside that rounding and is not named. A page whose words alone differ, as in a line below what the picture shows, is not called changed beside two equal pictures:
the PR names the line ("Only words differ: risk (gone: 21 Dec: it called land)."; "new" and "moved" the same way), and the
builder is asked as for an equal page. Before the comparing picture each side's rail counts must have held the same text for
4.5 s with no question mark, so a count the feeds answer late is read as its answer; a rail that does not settle within 30 s
fails that page's comparison and says so, and nothing else changes.

The PR comment and the status say the result, changed pages first: "Changed: risk. Equal: home." When no page differs it says
"No visible difference on these pages: home, risk." The dashboard then shows that sentence in place of the equal pages'
pictures, which are kept but not shown as pairs. Nobody judges how the pages look: the comparison says only whether they
differ, and a clock or a timer that the masking misses shows as a change, never as the same.

A page that changed is shot on the control: a second preview of the before commit, started only when a page changed, signed
in to like the others, and stopped by its exact pid on every way out. The other two previews stay up until then, since the
changed pages are recorded again on all three. Each changed page is shot on the control twice, as two looks: once each in
turn, then every changed page again at the end of the pass while the control is still up, so a figure that stands still for
one moment moves in the other look. The places where the before and its control differ in either look are the page's own
moving parts (a figure, a timer, a live count), grown by 12 pixels each way. Widening a moving part to the whole text line
was dropped: the 12 pixels are all the margin there is. A pixel that differs between before and after outside those places is
a change, and only those pixels are counted. A line of words is held against the control looks in the same way. A difference
only in numbers (each run of digits read as one sign), with no pixel outside the moving parts, is unjudged, not changed, so a
live figure such as a memory use does not make a screen look changed. A page whose differences lie only in its moving parts
is unjudged, not same, and so is a page the control cannot be shot for. The PR says each with its cause: "Changes by itself:
hosts." "Only numbers differ: pulls (Pull requests 2)." "Could not be checked against a second look: risk." The limit: a
change inside a moving part is not seen, so it shows as unjudged. The record keeps the pixel count outside, the box of the
moving parts and the first differing line. No control picture is kept.

When no page changed or failed and the PR changes a screen's code, the PR's builder (`ws_repo_pr_owner`, the product's agent)
is asked once for that head, by `cel inbox send`: a picture of the state that changed (`cel qa shots`), or one line why there is
nothing to see (`cel qa shots --why`). A head whose builder has sent either before its recording ends is not asked. A later head
is asked in its turn: what was sent for an older one does not count. The line and the pictures are bound to the head they
were given for, so a later head shows neither, and the risk card says "Neither a picture nor a line was given." when the
builder gave none. A comparison that could not be made asks nobody.

A recording that is killed (its timeout, a unit stop) stops its Chrome,
removes its profile and scratch folders, and leaves the box's recording lock free.

### Screens behind a sign-in

A `signin:` in the preview block says how the recorder signs in before it films the listed pages:

```yaml
preview:
  cmd:  "bun run dev -- --host {host} --port {port} --data {data}"
  url:  "http://{host}:{port}"
  pages: [{ name: home, path: / }]
  signin:
    env:  { APP_PASSWORD: "{secret}" }   # what tells the app about the test login
    seed: "bun scripts/add-user.ts"      # optional: makes the account in {data}
    path: /login                         # optional, default /
    steps:                               # 1 to 12, in order, each on a CSS selector
      - { fill: "#email", with: "{user}" }
      - { fill: "#password", with: "{secret}" }
      - { click: "button[type=submit]" }
    done: "nav.account"                  # an element only a signed-in page has
```

A step is `fill` with `with`, `click` or `wait`. `{user}` and `{secret}` are a test login cel makes for that one
recording; the seed and the cmd also read it as `$CEL_SIGNIN_USER` and `$CEL_SIGNIN_SECRET`. A sign-in with a fixed
password, or one the app is never given, is refused by name.

The login works for the recorder only:

- It is given to the two previews of one recording and to the recorder's browser, and ends with them. A plain
  `cel serve preview`, which every device on your network can open, never has it and runs nothing of `signin:`.
- Those two previews are told to listen on this machine only (`{host}` is `127.0.0.1`). An app that ignores `{host}` can
  still be opened from another device while the recording runs. It cannot be signed in to with this login: the password
  is 52 random characters that nobody else is given. Pages that need no sign-in, or an open sign-up, are as open as the
  app makes them.
- The app runs on its own `{data}` with an empty `HOME`. A block that sets `HOME` or names the home folder (`~/`,
  `$HOME`) is refused. The browser reaches no other machine, so a sign-in that goes through an account service elsewhere
  cannot be recorded. The app's own server is not cut off from the network: give it no real key.
- cel puts the secret on no command line, and takes it out of the app's log. Have the seed and the cmd read it from the
  environment: given as an argument (`--password "$CEL_SIGNIN_SECRET"`), every user of the box can list it.
- The sign-in is not filmed, and neither is a page that shows the secret in its text or a form field, frames of its own
  origin and open shadow roots included. The secret drawn in a canvas, a picture or CSS content is not noticed.

`cel doctor` names any key in a `preview:` block that cel does not read, with the keys it may be, and a sign-in that would
be refused.

When no preview can run, the owner or a builder of that product (solo, lane or team
builder) can attach the pictures they took to the open PR. From the workspace, run
`cel qa shots widget#7 --head "$(git rev-parse HEAD)" home.png settings.jpg`.
`--head` is optional; supplying it refuses a PR that has moved. `--why "<one line>"` says
instead why there is nothing to see at this head: one line of at most 200 characters, kept beside the shots
(`.cel/reviews/pr-7/qa-builder-widget.why-<head>.txt`), never with them. Give one to twelve
PNG, JPEG or WebP screenshots, up to 25 MiB each, using test data, never a private
session. Each submission replaces that PR's builder set under
`.cel/reviews/pr-7/qa-builder-widget.shots/`. Nothing is uploaded. Pull requests
and risk calls label builder screenshots separately and prefer the recording at
that head. Submit again after pushing a new head. These images do not count as
a QA pass or a recording for the risk checkpoint.

```yaml
preview:
  cmd:   "tools/dash/preview.sh --host {host} --port {port} --data {data}"
  url:   "http://{host}:{port}"
  pages:
    - { name: home, path: /,     when: [tools/dash/app/src/screens/Home.tsx],  default: true }
    - { name: risk, path: /risk, when: [tools/dash/app/src/screens/Risk.tsx],  default: true }
```
