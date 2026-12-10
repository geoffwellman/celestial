# Shared agents

A **shared agent** is an agent the owner declares once for the whole box -
a reviewer, a QA agent - for any product's pipeline to name as the owner of
a step. Each product's pipeline does not need a reviewer of its own: its
review step names `shared:reviewer`, its QA step `shared:qa`, and the same
declaration serves every product.

So far a shared agent is a **declaration** that pipelines are checked
against. It takes no job yet: a run that reaches a step a shared agent owns
waits on a card ([Coming next](#coming-next)).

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

`cel pipeline validate`, `cel pipeline save` (and `--check`) and
`cel pipeline run start` check it against the box's declaration:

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
  (each steward tick) launches one fresh session per job, in the product's
  own workspace, on its own checkout, its run's handover and a memory file
  of that product's alone. The step hands over through its step key and
  `cel pr review`, as a product agent's step does.
- **Fair turns.** Among products with a job waiting, the one served least
  recently goes first, within the agent's `concurrency` and the box budget.
- **Stop and start.** `cel shared stop <name>` and `cel shared start
  <name>`, the owner's alone: a stopped agent takes no job from any
  product.
- **Listing.** `cel shared list` and a Shared agents panel on the
  dashboard's Runs screen: what each agent is working on, its queue by
  product, and its recent jobs.
