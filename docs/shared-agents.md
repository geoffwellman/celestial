# Shared agents

A **shared agent** is an agent the owner declares once for the whole box -
a reviewer, a QA agent - for any product's pipeline to name as the owner of
a step. Each product's pipeline does not need a reviewer of its own: its
review step names `shared:reviewer`, its QA step `shared:qa`, and the same
declaration serves every product.

A shared agent is a **declaration** that pipelines are checked against,
and **jobs**: a run that reaches a step one owns queues a job in its
product's record of the agent, the box's dispatcher launches each in its
product's turn, and the step runs in a session made for that job alone
([How a job runs](#how-a-job-runs)).

## The declaration

The owner declares them in one file of the box's own:

```yaml
# ~/.local/share/cel/shared/agents.yaml - the owner's; cel shared validate checks it
version: 1
agents:
  - name: reviewer
    kind: reviewer
    about: Reviews a run's PR at its exact head, for any product.
    concurrency: 1
  - name: qa
    kind: qa
    focus: browser
    about: Uses the change at its head in a browser and checks each criterion.
```

The file is `${XDG_DATA_HOME:-~/.local/share}/cel/shared/agents.yaml`. No
file declares no shared agents.

| Key | | What it is |
|---|---|---|
| `version` | required | `1`, the version this cel reads. |
| `agents` | required | The shared agents, a list (it may be empty). |
| `agents[].name` | required | The name a step's owner gives after `shared:`: lower-case letters, digits, `_` and `-`, at most 20 characters (each job's session will be named `<name>-j<n>`). Unique. |
| `kind` | required | `reviewer` (reviews a run's PR at its head, core/roles/pr-reviewer.md) or `qa` (uses the change at its head and checks each criterion, core/roles/pr-qa.md). |
| `focus` | `qa`: required | A QA agent's focus pack: one of core/roles/focus/qa/ (`browser`, `exploratory`, `mobile-device`). A reviewer takes none. |
| `about` | | One line on what it does; each of its jobs will be given it. |
| `concurrency` | default `1` | How many jobs it may run at once, box-wide: 1 to 4. |

**A key that is not listed is refused**, as in a pipeline file. There is no
model key: a shared agent's job will run on the reviewer or QA model of the
workspace whose run it serves, which pays for it.

**The owner's alone.** `lib/guard.sh` refuses every agent's edit tools and
any shell command that writes under `~/.local/share/cel/shared/`, as it
refuses an agent's write to a product's pipeline file. Reading it stays open
to everyone.

## Checking it

```
cel shared validate             the box's file: one line, or one per problem
cel shared validate --json      one object: file, exists, valid, problems, agents
cel shared list [--json]        what each agent is doing, box-wide (Listing, below)
cel shared stop <name> [--note <text>]
                                the owner stops an agent (Stop and start, below)
cel shared start <name>         the owner starts it again
cel shared tick                 the box's dispatcher, one pass: what each agent launched, or why not
cel shared tick --json          one object: agents, each with what it did or why it could not pass
```

`validate` exits 0 when the file is valid or there is none, 1 when it is
not valid, and 2 for a usage error. A valid file gets one line:

```
~/.local/share/cel/shared/agents.yaml: valid - 2 shared agents: reviewer (reviewer), qa (qa, focus browser)
```

An invalid one gets one line per problem, each naming its field (an agent by
its name, or `agents[1]` when it has none) and saying why, then a count:

```
~/.local/share/cel/shared/agents.yaml: agents.qa.focus: "tablet" is not a QA focus pack (core/roles/focus/qa/): browser, exploratory, mobile-device
~/.local/share/cel/shared/agents.yaml: not valid - 1 problem
```

## A step owned by a shared agent

A long-lived agent step names one as its `owner`, with the `shared:` prefix
([pipelines.md](pipelines.md#steps)):

```yaml
  - id: review
    kind: agent
    lifespan: long-lived
    owner: shared:reviewer
    takes: { pr: pr, head: sha, acceptance_criteria: criterion[], plan: text }
    returns: { verdict: approved|changes, findings: finding[] }
```

`cel pipeline validate`, `cel pipeline save` (and `--check`),
`cel pipeline run start` and `cel pipeline adopt` check it against the box's
declaration:

- the name is declared in the box's file - a name it does not declare is
  refused, listing the names it does; a box file that is not valid is
  quoted, with its first problem;
- its kind fits what the step returns: a `reviewer` owns a step that returns
  a review's verdict (`approved|changes`), a `qa` agent one that returns
  QA's outcome (`pass|fail`) - `shared:qa is a QA agent, and review returns a
  review's verdict (approved|changes): a step a QA agent owns returns QA's
  outcome (pass|fail)`;
- a shared reviewer is not beside the product's own repo reviewer (a
  recurring job with `role: reviewer`, [pipelines.md](pipelines.md#the-repo-reviewer)):
  both would read and sign as each PR's review alias, so a pipeline keeps
  one.

Whatever the box declares, the file itself must say: the step is long-lived
(a one-time step has no owner), it has no `profile`, `runs_on` or `env` of
its own, the name after `shared:` is a name, and the step takes a `pr` and a
`sha` - a shared agent's job is a PR at a head.

**A run is not checked against the box.** A run keeps a copy of its
pipeline and checks it every time it is read ([pipelines.md](pipelines.md#the-log)),
by the file's own rules only. So a shared agent the owner drops from the
box later never makes a run that names it unreadable; the step finds out
when it starts.

`validate --json` gives the owner as written (`"owner": "shared:reviewer"`),
and the dashboard's Pipelines screen names it as the box declares it
([On the dashboard](#on-the-dashboard)).

## A job's session

A shared agent is not a process. Each of its jobs - one round of one run's
step, for one product - runs in a **fresh session made for it**, in the
product's own workspace, started by

```
cel agent start reviewer --repo <repo> --pr <n> --shared <name> [--qa <focus>] --session-backend rex
```

in that workspace. It starts only the job the product's **record** of the
agent is launching: `<ws>/.cel/shared/<name>/<product>/events.jsonl`, whose
last `launching` entry - `{"event": "launching", "key": "<repo>#<n>@<head>",
"seq": <n>}` - no later entry of that key (`started`, `done`, `failed`,
`ended`, `cancelled`) has followed, as a repo reviewer's job record is read
([pipelines.md](pipelines.md#the-repo-reviewer)). The box's dispatcher
writes it, and starts this command ([How a job runs](#how-a-job-runs)).

What the launch makes:

| | |
|---|---|
| Session | A Rex session named `<name>-j<seq>`, one per job, on the pi runtime. |
| Mailbox and signing | The PR's review alias, `<repo>-pr-<n>-review` (a QA agent's: `<repo>-pr-<n>-qa-<focus>`), recorded in its Rex receipt's `inbox`: it reads that PR's mail and records that PR's verdict with `cel pr review`, as the PR's own reviewer would. |
| Its job's folder | `<ws>/.cel/shared/<name>/<product>/<seq>/job/`: `review`, a checkout of the product's repo detached at the job's head and made new; `pi-memory`, pi's own memory for this job alone (`PI_MEMORY_DIR`), so nothing of it carries over to another job; and `role-reviewer.md`, its brief. |
| Its memory | `<ws>/.cel/shared/<name>/<product>/MEMORY.md`, one per agent and product, above every job's folder: made when the product has none, with three sections - *Conventions*, *Recurring findings*, *Known flakes* - and never written over. It is the only memory a shared agent keeps. What it held as the job started is kept in `<seq>/memory.before`, and when the job ends each line it added that copies a line of its PR's text is taken out ([How a job runs](#how-a-job-runs)). |
| Its role and brief | core/roles/pr-reviewer.md (a QA agent: core/roles/pr-qa.md and its focus pack), and a brief naming the product, the job's head and base, what the agent does (`about`), the memory file, and whose PR it is. |
| Its model | The workspace's own: the `review:` block's model (a QA agent: `role_profiles.qa`, then `role_profiles.reviewer`, then `review.model`). `--profile`, `--model` and `--thinking` are refused. |
| Its environment | `CEL_SHARED_AGENT=<name>`, by which the guard keeps it to its own product's folder (below), and `CEL_REVIEW_CHECKOUT`, its checkout, as any reviewer's. |

It opens no pane and writes no row in the reviewer registry: it is the
run's. The local gate of `cel pr land` never runs in a job's checkout.

**Refused**, saying why, and nothing is made:

- the product's record is launching no job, or another PR's;
- the PR's own reviewer (or QA agent) is live, or another session reads
  the PR's alias - it keeps the PR until it is retired;
- the box's agent budget is full - each job is a new reviewer session,
  admitted as `cel agent start reviewer` admits one (`cel box budget`);
- the name is not declared in the box's file, the file is not valid, or
  the kind does not fit: a reviewer takes no `--qa`, a QA agent takes
  `--qa` with its declared focus;
- the owner stopped the agent: its box record,
  `~/.local/share/cel/shared/<name>/events.jsonl`, says `stopped`
  ([Stop and start](#stop-and-start));
- `--focus`, `--job`, or a model flag beside `--shared`.

**Kept to its own product and its own job.** With `CEL_SHARED_AGENT` set,
the guard lets the job read and write its product's `MEMORY.md` and its own
job's folder (`<seq>/job`) under `.cel/shared/`, and nothing else there. It
refuses the job's read, edit and search tools and any shell line that
reaches another path in a `.cel/shared/` folder - an earlier job's folder
of the same product (another PR's checkout, pi memory and brief, kept until
that job's end sweep), the product's record, another product's folder in
its workspace or another, the agent's folder above its products - or the
box's shared folder: spelt out, relative, by a glob or built from pieces
the line gives. A search tool from above its workspace, or a workspace
beside it, is refused unless its patterns keep out; so is a recursive
read, search, copy or pack at the shell (`grep -r`, `rg`, `find`, `tar`,
`cp -r`, `rsync`, ...) given such a folder, or one the line gives no value
for (`grep -r x $CEL_WORKSPACE`), or run in one with no folder named. A
launch that names no job of its own has none, and every `.cel/shared/` path
is refused.

**Limits.** The guard is a tripwire, not a wall: a path a program builds
(a script's own directory walk), a variable set by an earlier command, or a
workspace elsewhere on the box walked into from above, is not seen.
Hindsight memory is outside Celestial: the box's Hindsight plugin keeps one
bank per repo, named after the repo, so a job in a product's checkout reads
and writes that repo's bank as the product's own agents do, and two
products whose repos share a name share a bank. Celestial neither sets nor
narrows it.

## How a job runs

A job is one round of one run's step, for one product. Its life, as each
product's record of the agent writes it
(`<ws>/.cel/shared/<name>/<product>/events.jsonl`, appended under its
lock):

1. **Queued, by the run engine.** When a run reaches a step a shared agent
   owns - and is not at its budget or active-time cap - `cel pipeline
   tick` checks the agent against the box's file, reads the PR and head
   the step takes, writes `queued {run, step, round, pr, head, inbox}` in
   the product's record and `step_queued` in the run
   ([pipelines.md](pipelines.md#the-log)). The step is now **queued**,
   not started: no step key, no task, and no active time - its time and
   its `timeout` count from its start. A name the box does not declare
   (any more) fails the step at once, saying why, and nothing is queued.
2. **Launched, by the box's dispatcher.** `cel shared tick`, which the
   steward runs once each tick after every workspace's runs, passes over
   each declared agent under its lock
   (`~/.local/share/cel/shared/<name>/dispatch.lock`). It reads every
   registered workspace's records, and launches the next job in turn (see
   [Fair turns](#fair-turns)) while the agent has a place: no more than its
   `concurrency` at once box-wide, and one job of a product at a time (its
   memory file has one writer). It re-reads the chosen record under its
   lock first: a job whose run no longer waits for it is `cancelled` and
   never launched. Then the box admits it - its agent budget and memory
   floor (`cel box budget`), as for any reviewer - the product's memory
   file is made if it has none and what it holds kept as the job's
   baseline, `launching {key, seq}` is written and the launch above is
   started detached, stopped after 3 minutes. `seq` is the box's: one more
   than any job of the agent, in any product, so `<name>-j<seq>` is never
   two sessions. A refusal - the budget, the memory floor - writes nothing
   in any product's record and keeps its turn; it is said once, until its
   reason changes. While the owner has stopped the agent it launches
   nothing. The dispatcher's pass keeps to 20 seconds of the tick: it
   waits for no lock past them (an agent's `dispatch.lock`, a product's
   record), and an agent it has not reached by then is passed over next
   tick, said once. The steward stops the whole command at 60 seconds.
3. **Started, by the run engine.** Once the launch has ended well and its
   session's runtime runs, the record says `started` and the step starts:
   its step key is given to the job's mailbox - the PR's alias, not
   `<product>-orch` - and its task is mailed there from the steward. The
   task holds the round's handover in, the agent's `about`, the path of
   the product's memory file, and the verdicts that PR was given before,
   from this product's record only. A launch that failed, was stopped, or
   left no session running fails the step, saying why.
4. **Handed over, through the paths every step takes.** The session hands
   over by mail to `<product>-orch` with the step's key
   ([pipelines.md](pipelines.md#the-handover)); a review also records
   `cel pr review`, which writes the run's verdict as for any reviewer.
   There is no other verdict path.
5. **Ended.** When the step returns, fails or times out, or the job's
   session is gone (it died, its record was removed - the step fails "its
   job's session `<name>-j<seq>` is gone"; its terminal closed by the
   owner - see [Stop and start](#stop-and-start)), the record
   says `done` or `ended`, and the memory file is **screened**: each line
   the job added that copies a line of its PR's text - its diff, the
   findings its alias mailed (the PR's review or QA alias), its verdict's
   note - is taken out, as the repo reviewer's memory is
   ([pipelines.md](pipelines.md#the-repo-reviewer)). Then its session is
   closed and its job's folder removed, checkout and pi's memory with it;
   the memory file, above it, stays. A run the owner ends, or that moves
   on, while its job waits has that job `cancelled`, and it is never
   launched.

### Fair turns

Each product keeps its own queue, first in first out. Among products with
a job waiting, **the one whose last launch is oldest goes first** - one
never launched counts as oldest - and a tie goes to the oldest waiting
job. A product is its workspace and name, as names may repeat across
workspaces. So with P products waiting, a job waits behind at most P-1
launches of other products (and jobs already running): one product's
flood of runs never starves another's.

`cel pipeline run show` gives a queued step its state, `queued`, and where
its job stands:

```
review: queued for shared:reviewer since 10:02, 2nd of 3 waiting
review: shared:reviewer launches no job now: box agent budget: 8 helper agents live, the limit is 8 ...
```

The second line only while the agent launches nothing: why the box's
budget refuses it, or, while the owner has stopped it,

```
review: waiting for shared:reviewer, which the owner stopped at 2026-12-11T10:02:00+00:00 ("box work"): it takes no job from any product until he starts it again (cel shared start reviewer)
```

**Limits.** A shared job runs on this host, where no USD is recorded for
an agent: `active_time` and the step's `timeout` bound it. A QA job's
findings mail is screened from the memory file, but its outcome's note is
not read for the screen - only a review's verdict note is.

## Stop and start

```
cel shared stop <name> [--note <text>]
cel shared start <name>
```

**The owner's alone.** Each refuses an agent - by the test `cel pipeline
resume` uses, the agent's own launch - says so and writes nothing, and
`lib/guard.sh` refuses the line to every agent role, a shared job's own
session included. A name the box's file does not declare is refused too.

`stop` writes `stopped` - `by: owner`, when, and the note - in the agent's
box record, `~/.local/share/cel/shared/<name>/events.jsonl`; `start`
writes `started`. Stopping a stopped agent, or starting one that is not
stopped, writes nothing and says so. While the agent is stopped:

- **the dispatcher launches nothing** of it, for any product, and says so
  once;
- **its running jobs are ended.** On each run's next pass, a step whose
  job was launched and has not handed over fails, "shared:reviewer was
  stopped by the owner at ... ("box work"); its job's session ... is shut
  down", and the run goes to the step's `unmatched` with its one card
  ([pipelines.md](pipelines.md#when-a-step-ends)); the job's session is
  then closed and its folder removed by the end sweep, as any ended job's;
- **its queued jobs wait**, still queued, and `cel pipeline run show` says
  what for (the line above);
- **each product's agent is told once**: `<product>-orch` is mailed from
  the steward, on its first run's pass after the stop, that the agent was
  stopped, what that means for its steps, and that it waits for `cel
  shared start` - not again on later passes. A later stop is told again.

Once he starts it again, the dispatcher's next pass launches its waiting
jobs in [fair turns](#fair-turns): the product served least recently
first.

**Closing one job's terminal ends that job only.** When the owner closes a
job's session from its own terminal (Rex says it was stopped, not that it
died), its step fails "its session was closed by the owner
(`<name>-j<seq>`: ...) before it handed over: this job is not started
again, and shared:<name> goes on taking other jobs". Nothing launches
that job again; the agent goes on taking every other product's, and its
own product's next, jobs.

## Listing

```
cel shared list [--json]
```

What each shared agent is doing, box-wide and read only: from the box's
file, each agent's box record and every registered workspace's records of
it - never a handover's text. A workspace or record that cannot be read
is named, and the rest is given. It exits 0, or 1 when the box's file is
not valid. A person gets one short block an agent:

```
shared:reviewer (reviewer, 1 at a time) - taking jobs
  running: alpha's widget, run 261211-100200-a1b2 review (round 1), widget#7 at 777777777777, started since 10:02 (reviewer-j3)
  waiting: alpha's gadget 2, the oldest since 10:01; beta's doohickey 1, the oldest since 10:03
  ended: alpha's widget, run 261211-093000-c3d4 review (round 1), widget#6 at 666666666666: done, approved at 09:58, took 12m
```

(the 3 latest ended; `--json` has 10). With `--json`, one object - what
the dashboard reads, kept stable:

| Field | What it is |
|---|---|
| `file` | The box's shared agents file. |
| `error` | Only when the file is not valid (then `agents` is empty): why. |
| `agents[]` | One per declared agent, in the file's order: |
| `.name`, `.kind`, `.focus`, `.about`, `.concurrency` | As declared (`focus` and `about` may be null). |
| `.state` | `taking jobs`, `stopped by the owner at <time> ("<note>")`, or `unknown: its box record could not be read`. |
| `.stopped` | `{at, note}` while the owner has stopped it, else null. |
| `.jobs[]` | Its live jobs: `ws`, `product`, `run`, `step`, `round`, `pr` (`<repo>#<n>`), `head`, `job` (its session, `<name>-j<seq>`), `state` (`launching` or `started`), `since` (when it was launched). |
| `.queue[]` | Per product with jobs waiting: `ws`, `product`, `waiting` (how many), `oldest` (when the oldest was queued). |
| `.recent[]` | Its last 10 ended jobs, the latest first: `ws`, `product`, `run`, `step`, `round`, `pr`, `head`, `job` (null when none was launched), `outcome` (`done`, `ended`, `failed` or `cancelled`), `why` (null when it returned), `verdict` (the PR's, when one was recorded while it ran, else null), `ended`, `took_secs` (from its launch; null when none). |
| `.unread[]` | Each workspace or record that could not be read, and why. |

Times are local ISO 8601 (`2026-12-11T10:02:00+00:00`).

## On the dashboard

The dashboard's **Runs** screen shows the box's shared agents in a
**Shared agents** panel above the runs, read from `cel shared list --json`
(the server asks it once per refresh of the runs, box-wide, whichever
workspace the page shows). For each agent: its kind and how many jobs it
may run at once; whether it takes jobs, or when you stopped it and your
note; each job it works on now - product, run (linked to the run), step and
round, PR, head, since when; its jobs waiting by product - how many, the
oldest; and its latest ended jobs - product, run, PR, how it ended or its
verdict, when, how long it took (the 3 latest, the rest a click away). A
workspace or record cel could not read is named on its agent. A box with
no shared agents gets one line, and a list cel could not give is said in
its words ("Could not read the shared agents: ..."), never drawn as none.

The panel is read only: stopping and starting an agent stays yours, from
your shell.

On the Pipelines screen and in a run, a step a shared agent owns names it
as the box declares it - `shared:reviewer, a shared reviewer` (or `a
shared QA agent`; `a shared agent` when the box no longer declares it, or
its list could not be read). In a run, while its job is queued, the step
reads `queued` and gives `cel pipeline run show`'s line on where its job
stands, or what it waits for while you have stopped the agent.
