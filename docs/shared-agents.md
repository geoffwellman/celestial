# Shared agents

A **shared agent** is an agent the owner declares once for the whole box -
a reviewer, a QA agent - for any product's pipeline to name as the owner of
a step. Each product's pipeline does not need a reviewer of its own: its
review step names `shared:reviewer`, its QA step `shared:qa`, and the same
declaration serves every product.

So far a shared agent is a **declaration** that pipelines are checked
against, and the **launch of one job's session**
([A job's session](#a-jobs-session)). Nothing dispatches a job to it yet:
a run that reaches a step a shared agent owns waits on a card
([Coming next](#coming-next)).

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
```

It exits 0 when the file is valid or there is none, 1 when it is not valid,
and 2 for a usage error. A valid file gets one line:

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
so the dashboard's Pipelines screen shows it unchanged.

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
([pipelines.md](pipelines.md#the-repo-reviewer)). The dispatcher that
writes it is still to come; until then nothing launches a job.

What the launch makes:

| | |
|---|---|
| Session | A Rex session named `<name>-j<seq>`, one per job, on the pi runtime. |
| Mailbox and signing | The PR's review alias, `<repo>-pr-<n>-review` (a QA agent's: `<repo>-pr-<n>-qa-<focus>`), recorded in its Rex receipt's `inbox`: it reads that PR's mail and records that PR's verdict with `cel pr review`, as the PR's own reviewer would. |
| Its job's folder | `<ws>/.cel/shared/<name>/<product>/<seq>/job/`: `review`, a checkout of the product's repo detached at the job's head and made new; `pi-memory`, pi's own memory for this job alone (`PI_MEMORY_DIR`), so nothing of it carries over to another job; and `role-reviewer.md`, its brief. |
| Its memory | `<ws>/.cel/shared/<name>/<product>/MEMORY.md`, one per agent and product, above every job's folder: made when the product has none, with three sections - *Conventions*, *Recurring findings*, *Known flakes* - and never written over. It is the only memory a shared agent keeps. |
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
  `~/.local/share/cel/shared/<name>/events.jsonl`, ends in `stopped`
  (written by the stop command still to come);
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
narrows it. The memory file is not screened for a PR's text yet: that
comes with jobs.

## When a run reaches one

A shared agent takes no job yet. A run that reaches a step one owns starts
nothing: no step key is given, no task is mailed, no session is launched.
The step fails at once, and the tick says why:

```
started review (round 1), and it failed: its owner is the shared agent shared:reviewer, and shared agents take no jobs yet: nothing was started for it
```

The run goes to the step's `unmatched` (`park` by default), where it waits
on one card that says so, as for any failed step
([Moving runs](pipelines.md#moving-runs)).

## Coming next

What a shared agent will do, as it lands:

- **Jobs.** A run that reaches its step queues a job; a box-wide dispatcher
  (each steward tick) launches one session per job through the command
  above; the step hands over through its step key and `cel pr review`, as
  a product agent's step does; when the job ends its session and folder go,
  and its memory file is screened for the PR's text.
- **Fair turns.** Among products with a job waiting, the one served least
  recently goes first, within the agent's `concurrency` and the box budget.
- **Stop and start.** `cel shared stop <name>` and `cel shared start
  <name>`, the owner's alone: a stopped agent takes no job from any
  product.
- **Listing.** `cel shared list` and a Shared agents panel on the
  dashboard's Runs screen: what each agent is working on, its queue by
  product, and its recent jobs.
