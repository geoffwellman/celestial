# Pipelines

A **pipeline** is how a product's changes move from an ask to `main`: a list
of steps, each done by an agent, a command or a decision, handing the next
ones a typed set of results. It is declared per product in one YAML file and
checked with `cel pipeline validate`. Each change that goes through it is a
**run**, with a record of its own ([Runs](#runs)).

**This is the file, its check, the run record, the engine that moves a run
and runs its steps, the ways a run starts, nothing more.** A run begins when
the owner asks for one (`cel pipeline run start`, Start run on the
dashboard's Pipelines screen, or by voice in a Talk), when another app asks for one over A2A
([Starting a run from an ask](#starting-a-run-from-an-ask)), or when an open
PR is adopted ([Adopting open PRs](#adopting-open-prs)); nothing else starts
one yet, and `cel pr land` does not look at a pipeline
file, so a product without runs works exactly as before. The run engine
([Moving runs](#moving-runs)) moves a run that has one and runs the step it
is at by its kind ([Running steps](#running-steps)): it reads the pipeline
through the same code `cel pipeline validate` runs, so what validates is
what runs, and writes each run's record through the same code
`cel pipeline run show` reads it with.

## Where the file lives

```
<workspace>/.cel/pipelines/<product>.yaml
```

One file per product, in the workspace's own `.cel/` folder, beside the
product's other records (`.cel/checkpoint/<product>.jsonl`, and its runs'
records in `.cel/runs/<product>/`). Why there and not in the product's repo:

- **A pipeline belongs to a product, and a product can be several repos**
  (workspace.yaml `products:`). A file in one repo would have to pick a repo,
  or be copied into each.
- **The pipeline is the factory's rules for the product, so the change it
  judges must not be able to edit it.** A file inside the repo would sit in
  the very diff an agent writes; the risk checkpoint reads its own rules from
  the base branch for the same reason ([checkpoint.md](checkpoint.md)). In the
  workspace, a PR to the product cannot touch the pipeline that moves it,
  and no agent can edit it either: `lib/guard.sh` refuses every agent's
  edit tools and shell writes into `<ws>/.cel/pipelines/`, as it does for
  the checkpoint's record. Agents read it and run `cel pipeline validate`;
  the owner edits it himself, by hand or with `cel pipeline save` (from his
  shell or the dashboard's Pipelines screen), which refuses an agent.
- **It is configuration, like workspace.yaml**, so it is YAML and is read
  the way workspace.yaml is: through `lib/yaml.sh`'s JSON cache, the plane's
  one YAML reader.

The file's name is the product's name, and the file says it again
(`pipeline: <product>`); validate refuses a file whose two names differ, or
whose product the workspace does not have.

**No history.** The workspace's `.cel/` folder is not in git (its
`.gitignore` leaves it out), so a change to a pipeline file has no history
and no review: what it says now is all there is. A save is checked first
and written whole ([Saving](#saving)), so the file is never half-written or
invalid by a save, but the version it replaces is gone.

## An example: Celestial's own pipeline

The six steps every change to Celestial goes through: intake, implement,
review, QA, the risk checkpoint and land.

```yaml
# <plane workspace>/.cel/pipelines/celestial.yaml
pipeline: celestial
version: 1
about: How a change to Celestial goes from an ask to main.
start: [owner, a2a]
input:
  request: text
output: [pr, summary]
limits:
  budget_usd: 6
  active_time: 3h
  back_edges: 3

steps:
  - id: intake
    name: Intake
    kind: agent
    lifespan: long-lived
    owner: product-agent
    about: The product agent turns the ask into a typed handover.
    takes:
      request: text
    returns:
      task: text
      acceptance_criteria: criterion[]
      owned_files: glob[]
      base_ref: ref
      size_estimate: number
    unmatched: ask

  - id: implement
    name: Implement
    kind: agent
    lifespan: one-time
    about: A short-lived agent builds the change on its own branch, test first.
    profile: opus-pi
    runs_on:
      sandbox: daytona
      image: code
    env:
      CARGO_BUILD_JOBS: "4"
    budget_usd: 2.50
    max_rounds: 3
    timeout: 2h
    takes:
      task: text
      acceptance_criteria: criterion[]
      owned_files: glob[]
      base_ref: ref
    returns:
      pr: pr
      branch: ref
      head: sha
      plan: text
      tests_added: path[]
      summary: text

  - id: review
    name: Review
    kind: agent
    lifespan: long-lived
    owner: shared:reviewer
    about: The box's reviewer records its verdict at the exact head.
    takes:
      pr: pr
      head: sha
      acceptance_criteria: criterion[]
      plan: text
    returns:
      verdict: approved|changes
      findings: finding[]
      scope_drift: none|scope|size|non_convergence
    next:
      - { if: verdict=changes, to: implement }
      - { if: scope_drift!=none, to: ask }
    card:
      choice: The change has drifted from its handover - go on to QA, review it again, or stop it?
      group_key: celestial-scope-drift

  - id: qa
    name: QA
    kind: agent
    lifespan: long-lived
    owner: shared:qa
    about: When the dashboard changes, the box's QA agent checks each criterion in a browser.
    when:
      paths: ["tools/dash/**"]
    max_rounds: 2
    takes:
      pr: pr
      head: sha
      acceptance_criteria: criterion[]
    returns:
      outcome: pass|fail|untraceable
      results: result[]
      evidence: path[]
    next:
      - { if: outcome=fail, to: implement }
      - { if: outcome=untraceable, to: ask }

  - id: checkpoint
    name: Risk checkpoint
    kind: decision
    decision: checkpoint
    rules: r1
    mode: record-only
    takes:
      pr: pr
      head: sha
    next:            # these apply once the checkpoint is live; a record-only call changes nothing
      - { if: call=ask, to: ask }
      - { if: call=block, to: park }

  - id: land
    name: Land
    kind: script
    run: cel pr land {pr}
    timeout: 10m
    takes:
      pr: pr
    # cel pr land writes no fields: land hands over none
```

Read top to bottom: the owner (or another app, over A2A) asks for something;
the product agent writes the handover; a one-time agent in a Daytona sandbox
builds it, within two hours (its `timeout`), and is shut down when its step
ends; the box's reviewer (`shared:reviewer`, [shared-agents.md](shared-agents.md))
judges the PR at its exact head, sending it back to implement while it asks for
changes (at most 3 rounds, implement's `max_rounds`) and asking the owner if the
change drifted from its handover; the box's QA agent (`shared:qa`) runs only when
`tools/dash/**` changed; the checkpoint records its call; `cel pr land` merges it.

## Validating

```
cel pipeline validate                   every file in this workspace's .cel/pipelines/
cel pipeline validate celestial         .cel/pipelines/celestial.yaml
cel pipeline validate path/to/file.yaml that file
cel pipeline validate --json            one object per file: file, valid, problems, text, pipeline
```

It exits 0 when every file is valid, 1 when any is not, and 2 for a usage
error. A valid file gets one line:

```
.../.cel/pipelines/celestial.yaml: valid - 6 steps (intake > implement > review > qa > checkpoint > land)
```

An invalid one gets one line per problem, each naming the field (as jq would
reach it, a step by its id) and saying why, then a count. Every problem in the
file is reported at once:

```
celestial.yaml: steps.implement.lifespn: unknown key "lifespn" - did you mean lifespan?; the keys here are ...
celestial.yaml: steps.land.kind: "shell" is not a step kind: a step is agent (an agent's judgement), script (a command's certainty) or decision (control: the checkpoint or the owner)
celestial.yaml: steps.review.takes.head: review takes head as text, but implement (the step before it) returns it as sha
celestial.yaml: steps.review.next[0]: goes back to implement with no limit, so a run could loop forever: give the rule a limit ({if: ..., to: implement, limit: 3}), give implement max_rounds, or set limits.back_edges
celestial.yaml: limits.budget_usd: missing: every run needs a budget in US dollars; reaching it parks the run as a decision card
celestial.yaml: steps.implement.env.GITHUB: a step that runs in a sandbox cannot ask for host keys or secrets: its value expands something ($NAME, ${...}, $(...) or `...`): a sandbox's environment holds plain values, as written in the file, never the host's. Keys stay on the host; a sandbox gets only its own capped model token (docs/sandboxes.md)
celestial.yaml: not valid - 6 problems
```

`cel pipeline` is a Rust command ([runtime.md](runtime.md)): the YAML is read
by `lib/yaml.sh` and checked by `rust/crates/cel-pipeline`, the crate the run
engine will use.

A step a shared agent owns (`owner: shared:<name>`) is checked against the
box's shared agents too: the name is declared there, and its kind fits the
step ([shared-agents.md](shared-agents.md)). `save`, `run start` and
`adopt` check it the same way; a run's own copy of its pipeline is never
checked against the box.

A long-lived step whose owner is a recurring job's id is refused by these same
checks: the run engine does not run a step a recurring job owns yet, so the
problem names the step and what to use instead - the box's shared agent whose
kind fits what the step returns (`owner: shared:reviewer`), or `product-agent`:

```
celestial.yaml: steps.review.owner: "reviewer" is a recurring job, and the run engine does not run a step a recurring job owns yet (its agent runs on its own triggers only): use owner: shared:reviewer (the box's shared reviewer, which fits what the step returns), or owner: product-agent
```

A run keeps its own copy of its pipeline and is read by the file's own rules
([Moving runs](#moving-runs)), so a run made before the rule still shows, and
the recurring job itself still runs while the file says so.

With `--json`, each file's object also holds the file as written (`text`,
null when there is none) and the pipeline as it is read (`pipeline`): for a
valid file, the pipeline the box's rules read; for a file the box refuses,
the pipeline its own rules read (a run follows those, so its steps and jobs
still show), and null when its own rules refuse it too. Each step's kind,
lifespan, owner, where it runs (a default filled in), its typed handover in
and out, its rules by target name, the
run-wide limits and the recurring jobs. The dashboard's Pipelines screen
draws from it.

## Saving

```
cel pipeline save celestial --file new.yaml   write .cel/pipelines/celestial.yaml from new.yaml
cel pipeline save celestial < new.yaml        the same, the file piped in
cel pipeline save celestial --file new.yaml --check   check it as save would; write nothing
cel pipeline save celestial --json ...         one object, as validate's, with saved
```

`save` writes a product's pipeline file in this workspace. The new file is
checked first exactly as `cel pipeline validate celestial` checks the file
there - the same validator, the same lines, the product's name against the
file's and against the workspace's products - and while it is not valid
nothing is written and the old file stays as it was. A valid one is written
beside the file and renamed over it, so a reader sees the old file or the
new one, whole. `--check` checks a draft the same way and writes nothing.
It exits 0 for a valid file (saved, or checked), 1 when it is not valid or
cannot be written, and 2 for a usage error.

**The owner's alone.** `save` refuses an agent, by the rule an agent reads
only its own mail by: any mark of an agent's launch, on the process or on
one above it (`cel pipeline key` and `cel inbox --for` use the same test).
A person's shell and the dashboard's own service carry none, so they save; a
dashboard an agent started cannot. `lib/guard.sh` refuses an agent's `cel
pipeline save` line (but `--check`) and any request it sends to the
dashboard's save door, as it does the decisions door. Same-user limits
apply, as everywhere: a process that sheds every mark and detaches from its
launch looks like a person.

### The Pipelines screen

The dashboard's **Pipelines** screen (`cel dash`, `/pipelines`) shows a
product's pipeline file: its steps in order, each with its kind, lifespan,
owner and where it runs; the selected step's handover in and out with their
types, its limits and its rules; the run-wide limits; and the recurring
jobs. The YAML tab edits the file: each edit is checked by `cel pipeline
save --check` as it is typed, and its problems are listed in validate's own
words, a problem at its line where cel gives one (YAML that does not read).
Save is pressed once the draft is valid, and the server refuses an invalid
one anyway: it runs `cel pipeline save`, with the page's control token. An
agent driving the page is refused Save. A product with no file yet shows
the example above, and Start from the example puts it in the editor under
the product's name.

**Start run** sits beside a product's pipeline when its saved file's
`start` names `owner`: the owner writes his ask in its box and presses Start
run, and the server runs `cel pipeline run start <product> --request
<his words>` with the page's control token, as Save runs `cel pipeline
save`. It shows the new run's id, linked to it on the Runs screen, or cel's
refusal in cel's own words. A dashboard an agent started cannot start one
(cel refuses its agent), and an agent driving the page is refused the
button, as it is Save.

The **Canvas** tab draws the same draft as a graph: each step a node with
its kind and where it runs, in file order, and `ask`, `park` and `done` as
end nodes of their own; each `next` rule an edge labelled with its
condition, a back-edge with its limit and where that limit comes from
(`at most 3 · implement's max_rounds`); and, dashed, the moves the file makes
without a rule - `otherwise` on to the next step (after the last, `done`),
and `fails or returns nothing` to the step's `unmatched`. Add step, Connect
(a new rule from a step to a step or an end, with its condition and
limit), a rule's own condition, limit and Remove, and a step's `unmatched`
and Remove each rewrite the draft the YAML tab shows - only the lines they
change, so comments, key order and flow style stay as written - and cel
checks it as it checks a typed edit. Removing a step removes the rules that
went to it too, and the status line says how many. A problem validate
finds is shown on the step or the rule its field names
(`steps.review.next[0]`), and the rest are listed under the canvas. Every
action has a key: Up and Down move between steps, Right and Left along a
step's moves, Enter opens one and Delete removes it. The canvas draws the
draft as written, so a draft cel finds invalid is still drawn, with cel's
problems on it; draft text that is not YAML at all is not drawn. Saving is
the same Save, the owner's alone. Besides the canvas reading the draft,
every value on the screen is what `cel pipeline validate --json` gives.

## The file

Every key is listed below. **A key that is not listed is refused**, so a typo
never passes silently; a key that belongs to another kind of step says which
kind it is for.

### Top level

| Key | | What it is |
|---|---|---|
| `pipeline` | required | The product's name; the same as the file's name. |
| `version` | required | `1`, the version this cel reads. |
| `about` | | One line on what the pipeline is for. |
| `start` | default `[owner]` | Who may start a run: `owner` (the owner's ask), `triage` (a new issue a triage job turned into a run), `a2a` (another app's task over A2A). |
| `input` | default `{request: text}` | The fields a run starts with, `field: type`. |
| `output` | | The fields a finished run reports. Each must be returned by a step or be in `input`. |
| `limits` | required | Run-wide limits, below. |
| `steps` | required | The steps, in the order a run takes them. At least one. |
| `recurring` | | Long-lived agents: the jobs below. |

### Limits

Reaching any limit parks the run as a decision card. A run that loops must
stop somewhere, so the first two are required.

| Key | | What it is |
|---|---|---|
| `budget_usd` | required | The most a run may spend, in US dollars, above 0. |
| `active_time` | required | The most active time a run may take: `3h`, `90m`, `2h30m`. Active time is the time the run's steps spend running - from each round's `step_started` to its `step_returned` or `step_failed`, summed over every step and round - and nothing else: not the time between one step ending and the next starting, a skipped step, the time a step waits queued for a shared agent's job (`step_queued`), or the time the run waits on the owner's card or is parked. A decision step's rounds count like any other's, so an `owner` decision counts until the owner answers. Agents on a subscription spend no dollars, so only this cap stops one that loops. |
| `back_edges` | | How often a run may take any back-edge that has no limit of its own. |

### Steps

Every step has these keys:

| Key | | What it is |
|---|---|---|
| `id` | required | Unique; lower-case letters, digits, `_` and `-`. Not `ask`, `park` or `done`. |
| `kind` | required | `agent` (an agent's judgement), `script` (a command's certainty) or `decision` (control). |
| `name`, `about` | | A display name and one line on what the step does. |
| `takes` | | The fields it takes, `field: type` (see [The handover](#the-handover)). |
| `next` | | Rules that move the run on (see [Moving on](#moving-on)). |
| `unmatched` | default `park` | Where the run goes when the step ends without returning its fields: `park` (with the product agent) or `ask` (a decision card for the owner). |
| `when` | | `{paths: [<glob>...]}`: the step runs only when the change touches one of them, and is skipped otherwise. |
| `card` | | What a decision card the step raises says (see [Cards](#cards)). |

**An agent step** also has:

| Key | | What it is |
|---|---|---|
| `lifespan` | required | `one-time`: an agent made for this step, and shut down when the step ends ([When a step ends](#when-a-step-ends)). `long-lived`: an agent that outlives the run. |
| `owner` | long-lived: required | The long-lived agent: `product-agent`, a recurring job's `id`, or a shared agent of the box, `shared:<name>` ([shared-agents.md](shared-agents.md)). A one-time step has none. |
| `profile` | one-time only | The profile its agent starts with (workspace.yaml's profiles). A long-lived agent keeps its own. Profile names are checked when the step starts, not by validate. |
| `runs_on` | one-time only | `host` (the default) or a sandbox (see [Where a step runs](#where-a-step-runs)). A long-lived step runs where its agent lives. |
| `repo` | one-time, on a sandbox only | The repo of its product its sandboxed agent works in: its checkout is that repo at the run's base ([Where a step runs](#where-a-step-runs)). Required when the product has several repos, and one of them; a product's only repo is the default. A host step's agent works in its product's folder, so it takes none. |
| `env` | one-time only | Its environment, `NAME: value`. |
| `returns` | | The fields it returns, `field: type`. |
| `budget_usd` | | The most this step may spend; no more than the run's budget, and, for a step in a sandbox, at least USD 0.50 (less would never start: [Running steps](#running-steps)). |
| `max_rounds` | | How many times a run may do this step. |
| `timeout` | default `1h` | How long a round of this step may run before it fails ([Timeouts](#timeouts)): a duration of a minute or more (`30m`, `2h`, `1h30m`), no more than the run's `limits.active_time`. Not set, it is an hour, or the run's `active_time` when that is less. |

**A script step** has `run`, the command, with `{field}` for a field it
takes (every `{field}` must be in `takes`); and `runs_on`, `env`, `returns`,
`budget_usd`, `max_rounds` and `timeout` as an agent step has them. A
`{field}` is filled with its value as one quoted word, never code. Write `--`
before a field your command takes as an argument (`git push origin --
{base}`), so a value can never be read as an option; a value of type `ref`,
`path`, `pr` or `url` starting with `-` is refused anyway.

**A decision step** has `decision`, one of:

- `checkpoint`: the risk checkpoint ([checkpoint.md](checkpoint.md)), with
  `rules` (default `r1`) and `mode`. Its returns are fixed: `call`
  (`land|ask|block`), `score` (`number`) and `reasons` (`text[]`). `mode` is
  `record-only`, the default and, for now, the only one: validate refuses
  `live` until the checkpoint's live mode lands (factory plan P8). While it
  only records, its call changes nothing and the run goes on to the next step;
  its `next` rules are written now for when it is live.
- `owner`: a decision card the owner answers. Its `card` needs a `choice` and
  at least two `options`; it returns `answer`, one of the options' names.

A decision step runs on the host, in the steward: it takes no `runs_on`,
`env`, `returns`, `budget_usd`, `max_rounds` or `timeout`. An owner decision
waits for a person, however long; the checkpoint's call has the default
timeout.

### The handover

A step hands the next ones a set of named fields. Each step says the type of
every field it takes and returns, and validate checks them against each
other: **for each field a step takes, the steps before it that return it must
return the same type.** The nearest one before it counts first; a step that
can be skipped (`when`) does not count on its own, so validate looks further
back for one that always runs, or the run's `input`. A field nobody before it
returns is refused too. (A step may take more choices than its giver returns:
`approved|changes|abstained` takes `approved|changes`; not fewer.)

A type is a named type, a list of one (`criterion[]`), or a closed set of
choices (`approved|changes`). The named types:

| Type | Holds |
|---|---|
| `text` | free text |
| `number` | a number |
| `usd` | an amount in US dollars |
| `bool` | true or false |
| `sha` | a commit id |
| `ref` | a git branch or tag name |
| `path` | a path in the repo |
| `glob` | a path pattern, such as `lib/**` |
| `url` | a URL |
| `pr` | a pull request, `<repo>#<n>`; a sandboxed step's is the PR its run's branch was brought out to ([Bringing a sandboxed branch out](#where-a-step-runs)) |
| `criterion` | an acceptance criterion: its id and text |
| `finding` | a review finding: its severity, text and place |
| `result` | one criterion's QA result: its id, pass, fail or untraceable, and its evidence |

A value of type `ref`, `path`, `pr` or `url` never starts with `-` (a
command would read it as an option): one that does is refused, in a run's
input and in a handover alike.

### Moving on

When a step returns, its `next` rules are checked in order, and the first that
matches moves the run. When none matches, the run goes on to the next step in
the file; after the last, it is done. A step that is skipped goes on to the
next step the same way; a step that fails goes to its `unmatched`.

```yaml
next:
  - { if: verdict=changes, to: implement, limit: 3 }
  - { if: scope_drift!=none, to: ask }
```

- `if`: `field=value` or `field!=value`. The field must be one the step
  returns; a choice field's value must be one of its choices. A list cannot be
  compared.
- `to`: a step's id, or `ask` (park the run as a decision card for the
  owner), `park` (park it with the product agent) or `done` (end it).
- `limit`: how often a run may take this rule.

A rule that sends the run back - to an earlier step, or to the same one - is a
**back-edge**, and a back-edge must have a limit, or a run could loop
forever. It is the rule's own `limit`, else the target step's `max_rounds`,
else `limits.back_edges`; validate refuses a back-edge with none of the three.
A rule list is a list, not a mapping, because the order of its rules matters.

### Where a step runs

`runs_on: host` runs it on this host. A sandbox ([sandboxes.md](sandboxes.md))
is a mapping:

| Key | | What it is |
|---|---|---|
| `sandbox` | required | The provider: `local-docker` or `daytona`. |
| `image` | default `code` | `code` (light: implement, review) or `platform` (the app's services and a browser, for QA). A one-time agent step on `local-docker` starts from its product's current image of this variant, built by `cel image build`, and its `step_started` records which ([agent-images.md](agent-images.md#steps-start-from-it)); on `daytona` it boots the agent snapshot. |
| `size` | | `small`, `medium` or `large`. |

**What a sandboxed agent starts from.** Its checkout is the product's repo its step names (`repo`, or the product's only one) at the run's base: the `base_ref` an earlier step handed over, a branch of that repo's `origin`, or else the repo's default branch. Only what `origin` already has is read; nothing is fetched. Its sandbox is on **the run's branch**, `pipeline/<run id>`, cut from that base: the branch is named from the run's id, which is fixed when the run is created, so every round of every sandboxed step of a run works on the same branch. A later round starts from that branch where `origin` already has it, so its work continues it. No other file of the workspace or of another repo is in the sandbox. When the step ends its work is saved into that repo, never the workspace's ([sandboxes.md](sandboxes.md)).

**A sandboxed agent has no push and no forge.** Its work leaves the sandbox only as commits on the run's branch, which it is told so ([Where a step runs](#where-a-step-runs), its role). It is never sent a host key, a token or a forge login.

**Bringing a sandboxed branch out.** A one-time step in a sandbox that returns a `pr` brings its run's branch out when it hands over - the engine does this, not the agent, so no step depends on an agent following text. Inside the sandbox the engine checks that the branch exists and has commits beyond the base; then it bundles that branch (`git bundle`, the base excluded) and runs `cel sandbox collect ... --pr`, with the run's base, the run's title (the task's first line) and body, and the product's allow-list: the `owned_files` the step takes, which the product's intake declared as the files the change may touch. Collect checks the bundle as it does for any sandbox, pushes the branch, and opens its PR - or, when a PR is already open on the branch (a later round of the same run), updates that one: never a second PR. The step's `pr` becomes that PR (`<repo>#<n>`), and its `head` the commit brought out, where it returns them. A step that returns no `pr` brings nothing out.

A bring-out that cannot be done fails the step, and its reason is the one that stops it, in cel's words: `no commits` (the run's branch has none beyond its round's start: the base it was cut from, or the head an earlier round pushed to origin), `wrong branch` (the sandbox's work is on another branch, named), a handover naming another branch, `no allow-list` (the step takes no `owned_files`), `collect refuses` (a path outside the allow-list, a branch that is not a fast-forward of the base commit it was cut from, or the push or PR failing), or a branch with no base on record (see below). The base commit is recorded when the run's sandbox is made from its base, under `refs/cel-sandbox/bases/<branch>` in the product's repo, and a bring-out collects against it: `origin/<base>` moving on (a land, a fetch) does not refuse the branch, and a later round, which starts from the branch's head on origin, keeps the record of the round that cut it. The record stays in the repo after the run (one ref a run). A branch a person rebases onto a newer base between rounds no longer descends from its recorded base, so the next round is refused as not a fast-forward of it; merging the base in keeps it bringing out. A branch with no record is refused, never measured against `origin/<base>` instead.

A failed bring-out keeps the sandbox with its work. The step's host session is shut down; cel does not stop the runtime inside the sandbox, which goes idle, and the sandbox stops when it idles, its work saved into the repo as `refs/cel-sandbox/<id>/`. Every refusal names the kept sandbox and the owner's two ways out: `cel sandbox collect <id> --repo <checkout> --branch <branch> --base <base commit> --allow <glob>... --pr --forge-repo <repo> --pr-base <base branch> --title <title>` brings it out by hand, and `cel sandbox destroy <id> --discard` throws its work away. Once a branch is brought out, collect's local ref of it is removed from the repo; it is on origin and in its PR.

**Keys stay on the host.** A sandbox gets code and its own capped model token,
never a host key. A sandbox step's environment holds plain values, as written
in the file, so validate refuses an `env` entry of a step or job that runs in
a sandbox when:

- its value expands anything - `$NAME`, `${NAME}`, `$(...)` or a backtick -
  whatever the name: only an expansion could fetch something from the host
  (`$XDG_CONFIG_HOME/gh/hosts.yml` as much as `$GH_TOKEN`);
- its value points at a place the host keeps keys: `~/.ssh`, `~/.gnupg`,
  `~/.config/gh`, `~/.cargo/credentials`, `~/.local/share/cel`, `~/.aws`,
  `~/.kube` ..., mounted secrets (`/run/secrets`), Docker's socket
  (`docker.sock`), a key file (`id_rsa`, `id_ed25519`, `id_ecdsa`, `*.pem`,
  `*.key`), an env file (`.env`, `.dev.vars`, `env.local`) or a secret store
  (`op://`, `vault:`);
- its value is shaped like a credential (GitHub, OpenAI and Anthropic, AWS
  and Slack keys, a JWT, a long hex or encoded string);
- it is a variable git or ssh runs as a command (`GIT_SSH_COMMAND`,
  `GIT_SSH`, `GIT_ASKPASS`, `SSH_ASKPASS`): it reaches a login whatever it
  says.

**A name alone refuses nothing.** With every expansion refused, a plain value
cannot fetch a host secret, so `CACHE_KEY: v1` or `PASS: "2"` is fine; the
same name with a credential-shaped value, or a key place, is refused - for
its value. These are the rules the host already applies to sandboxes
(`lib/run.sh`, `lib/offload.sh`). On the host a step already has the host's
environment, so its `env` is checked for one thing only: **no step writes a
credential's value into the file** - not in `env`, and not in the command a
script step runs (`run`), wherever it runs.

### Recurring jobs

A recurring job is a long-lived agent, such as the repo's reviewer, nightly QA
or dependency bumps. It keeps its role and a warm environment, and starts a
fresh session for each job. A long-lived step names one as its `owner`.

| Key | | What it is |
|---|---|---|
| `id` | required | Unique; not `product-agent` (the product's own agent is built in). |
| `trigger` | required | `pr_head` (each new head of each open PR), `issue_opened` (each new issue) or `cron <minute hour day month weekday>`. |
| `about` | | One line on what it does; its agent is given it with each job. |
| `role` | default `solo` | `solo` (a lane of the product's agent) or `reviewer` (the product's repo reviewer: [The repo reviewer](#the-repo-reviewer)). |
| `runs_on`, `env` | | As a step's; `runs_on` defaults to `host`. |
| `profile` | | Its profile; without one, the profile workspace.yaml gives its role. |
| `budget_usd` | | The most one job may spend. |

**How a job runs.** The steward's pipeline tick (`cel pipeline tick`, after
the runs) passes over every job of every valid pipeline file; a file that
is not valid runs no job (`cel pipeline validate` says why).

- **Its agent** is lane `job-<id>` of the product's agent, named
  `<product>-job-<id>` (`cel agent list` calls it `long-lived`), standing in
  its own folder, `.cel/solo/<product>/lane-job-<id>`: a warm checkout that
  outlives its jobs, with its **memory file**, `MEMORY.md`, made once and
  never written over by cel - the agent keeps it short (decisions,
  conventions, known flakes). Nothing shuts it down between jobs.
- **Each trigger fires one job, once**, however many ticks see it, keyed:
  `pr_head`, a new head of an open PR of the product's repos that is ready
  for review (a draft is not), `<repo>#<n>@<head>`; `issue_opened`, a new
  open issue, `<repo>#<n>`; a `cron` schedule, its latest minute (in this
  host's local time) since the last it fired, `cron:<YYYY-MM-DDTHH:MM>` - a
  minute missed while the host was down is made up once, up to a month back,
  never one per minute missed. The forge is read through `lib/forge.sh`.
- **The first time a job is seen, what is already there fires nothing**: the
  open PRs' heads and the open issues of that moment are its baseline, and
  a schedule starts from that minute. Only what comes after is a job.
- **Triggers that cannot be read** (no forge named for a repo, a forge that
  does not answer) queue nothing and take no baseline; they are read again
  each tick, and the reason is said **once** - again only when it changes,
  or once they can be read again.
- **One job at a time.** A job waits while the agent is busy, or still on
  its last job. A newer head of a PR whose older head is still waiting
  replaces it (and a schedule's newer minute its older one): only the
  latest of each runs.
- **Each job is a fresh session**: `cel agent start solo --product
  <product> --lane job-<id> --session-backend rex --restart --fresh` (with
  its `profile`; in a sandbox, `--sandbox` as a step's), detached from the
  tick as a step's agent is - never the last job's conversation. Once it is
  up, the job is mailed to it from the steward, under the condition key
  `recurring:<product>:<id>:<n>`: what fired it, its `about`, and its memory
  file. The job has ended once the agent has read that mail and is idle
  again; then the next starts.
- **An agent the owner stopped stays stopped.** One closed from its own
  terminal (`/exit`, Ctrl-C), whose terminal was closed, or whose Rex
  record is gone (`cel ws down`, a retirement) - or, in a sandbox, whose
  sandbox is his to resume (he stopped it, at its provider or with `cel
  sandbox stop`) - is never started by a trigger, nor restarted. Each
  trigger while it is stopped is recorded as **skipped**, and that is said
  **once** - mailed to `<product>-orch` with the line that starts it again -
  until it is running again, which is the owner's to do (`cel agent start
  solo --product <product> --lane job-<id> --session-backend rex`). An agent
  that died - killed, crashed - was not stopped: the next job starts it in
  a fresh session.

Each job's record is one append-only log,
`<workspace>/.cel/recurring/<product>/<id>/events.jsonl`, written under its
lock: `baseline`, then for each key `queued`, then `launching` and `started`
(with its runtime), `done`, `ended` (its agent stopped or died first),
`failed` (its start), `superseded` or `skipped`; `said` and `live` mark a
stop told and over, `unreadable` and `readable` a read of its triggers that
failed and one that worked again. Each job's launch keeps its output in `<n>/launch/`
beside it.

Not yet applied: a job's `env` and `budget_usd` are checked by validate,
but its agent is started with the lane's own environment, and what a job
spends is not capped. A long-lived step owned by a recurring job does not
run yet either.

### The repo reviewer

A product's **repo reviewer** is a recurring job with `role: reviewer`:
one reviewer for all its repos' PRs, with a memory it keeps, and a fresh
session for each PR's review - where a product without one has a reviewer
pane per PR.

```yaml
recurring:
  - id: review
    trigger: pr_head
    role: reviewer
    about: Reviews each PR at its new head.
```

A pipeline has at most one; its trigger is `pr_head` and it runs on this
host (`runs_on: host`, the default). Its agent is `<product>-job-<id>`.

**Each new head of each PR is one job, and each job is one fresh session**,
started by `cel agent start reviewer --repo <repo> --pr <n> --job <id>`,
which starts only the review the job's record is launching. The session
replaces the last review's runtime (never resumes it) and stands in
`.cel/solo/<product>/lane-job-<id>/review`, a checkout detached at that
head and made new for this review: the last review's checkout, of whatever
PR, is removed first. It reads and signs as that PR's review alias,
`<repo>-pr-<n>-review`, which its Rex receipt records, so only it can
record that PR's verdict. Its signing is bound to the receipt's repo, PR
and alias, not to the head it was started at: `cel pr review` still takes
the `--head` it read, and an approval counts only at the PR's current head.

**Its handover is that PR's alone**: the PR, its head, base and title, and
its own earlier verdicts on that PR from the job's record. It records its
verdict with `cel pr review` (the record `cel pr land` checks) and mails
its findings to the PR's author by inbox, as a PR's own reviewer does.

**Its memory** is `MEMORY.md` in its job's folder, made with three
sections - *Conventions*, *Recurring findings*, *Known flakes* - and
written by the reviewer alone, in its own words: what holds for the repos
beyond any one PR. It is told never to keep a PR's diff, title, findings
or its author's mail there. What cel enforces: when a review ends, however
it ends - done, its agent dead, stopped by the owner, its session a
resumed one, or its start failed - each line the review added that copies
a line of that PR's diff (added or removed, against its merge base with
the base branch), its title, its verdict's note or the mail its review
alias sent while it ran (its findings) - one of at least 20 characters,
whitespace aside - is taken out, and said so. When the PR's text cannot be
read, every line the review added is taken out. Lines it held before the
review stay. A review whose screen could not be done has every line it
added taken out before the next review starts, so no review's baseline
holds another's unscreened lines. The author's mail to the reviewer is not
matched: only the reviewer's own words about it are, when it mails them.

**A limit**: only `MEMORY.md` is screened. Pi keeps its own memory and
daily logs in its shared agent directory (`PI_CODING_AGENT_DIR`), not in
the job's folder, so a session can still load what an earlier session of
another PR wrote there - as a PR's own reviewers can today.

**Each job's record says the session it ran in**, from the runtime's Rex
receipt; a job whose session an earlier job ran in was resumed, not fresh,
and ends so instead of done.

**Asking for a review by hand** queues a job too:
`cel agent start reviewer --repo <repo> --pr <n>`, for a PR whose product
has a repo reviewer, asks it for the PR at its current head (`cel pipeline
review`) and opens no pane - a head reviewed already is reviewed again.
Extra reviewers and QA agents still start as their own. A PR whose own
reviewer is still live (started before its product had a repo reviewer)
keeps it until it is retired. **Re-review** is a new job: a new head is one
as soon as the steward sees it, and the author's mail to the PR's review
alias waits for that PR's next session; a re-review of the same head is
asked for by hand.

A repo reviewer the owner stopped has its triggers skipped, as any job's;
`cel pipeline resume <product> <job>` (the owner's alone) lets its next job
start it, in a fresh session.

### Cards

A run waits on a decision card when a rule sends it to `ask` or `park`,
when its step fails and its `unmatched` is either, and while an owner
decision runs. `card` says what that card says, in the fields
`cel decide ask` takes (`--choice`, `--effect`, `--recommend`,
`--if-ignored`, `--group-key`, `--urgent`); what it leaves out, the run
engine fills in ([Running steps](#running-steps)):

| Key | What it is |
|---|---|
| `choice` | The one line the owner answers. |
| `options` | An owner decision's options, each `{name, effect}`: its one-word name and what choosing it does. Only an owner decision has its own; a waiting run's card carries the run engine's (`go on`, `retry`, `stop`). |
| `recommend` | The option recommended. |
| `if_ignored` | What happens if nobody answers. |
| `group_key` | Cards with the same key read as one entry. |
| `urgent` | `true` for an urgent card. |

## Runs

A **run** is one change going through a product's pipeline, from its start
to `done`. Each run has a record, one file in its own folder:

```
<workspace>/.cel/runs/<product>/<id>/events.jsonl
```

The id is when the run was created and four random hex digits,
`<yymmdd>-<hhmmss>-<xxxx>` (`261207-100000-a1b2`), so ids sort by time. The
record sits beside the product's pipeline file, in the workspace's `.cel/`,
for the same reason: a product's change must not be able to edit it.

### The log

The record is a log, one event per line, and **a line is only ever added**.
The run's state - where it is, each step's state and rounds, what each step
handed over, the verdicts and the costs - is stored nowhere: it is worked out
by reading the log from the top. Nothing is edited in place, and the whole
history stays.

Every line has `seq` (the event's number: 1 for `run_created`, then each one
more than the event before it), `at` (when it was written, as `date -Is`
prints it; never before the event before it), `by` (who wrote it: the
steward, an agent's alias, the owner) and `event`, then the event's own
fields:

| `event` | Its fields | What it records |
|---|---|---|
| `run_created` | `pipeline`, `start`, `input`, `adopted`, `a2a` | The first line, once. `pipeline` is the pipeline file, as JSON, as it was when the run was created, so a later edit of the file does not change a run under way; `start` is who started it (one of the pipeline's `start` - `owner` for the owner's own ask, written by him - or `adopt` for a run made from an open PR); `input` holds the run's `input` fields. A run made from an open PR says so in `adopted`: its `pr`, the PR's `head`, and what its `review` and `checks` said then ([Adopting open PRs](#adopting-open-prs)). A run another app asked for over A2A (`start` is `a2a`) names it in `a2a` - the `peer` that asked, and its A2A `task` and `context` - and no other run has one ([Starting a run from an ask](#starting-a-run-from-an-ask)). The run is at its first step. |
| `step_queued` | `step`, `agent`, `inbox` | A step a shared agent owns (`agent`, `shared:<name>`) waits for that agent's job, whose session reads and signs as `inbox` (the PR's review or QA alias) ([shared-agents.md](shared-agents.md#how-a-job-runs)). Written by the run engine alone, at the step the run is at, before that step's `step_started`, once a round, and not while the run is at a limit or the owner has ended it. The step reads `queued` until it starts: queue time is not active time. |
| `step_started` | `step`, `image` | The step the run is at starts a round. A one-time agent step that starts from its product's image records it in `image`: the image's `tag` and `digest`, the `repo` and `commit` its lockfiles were read at, and the `setup_sha256` of the setup scripts every image is built with ([agent-images.md](agent-images.md#steps-start-from-it)); its sandbox is made from that digest, and refused when its provider says it runs another. No other step has one. |
| `step_returned` | `step`, `handover` | The running step ended and handed over its fields: every field it `returns`, each of its type, and no other. A decision step's are its decision's (`call`, `score`, `reasons`; `answer`). An owner decision's is written by `owner`, and only by the run engine, from a person's answer to its card. |
| `step_failed` | `step`, `reason` | The running step ended without returning its fields; its `unmatched` says where the run goes. |
| `step_skipped` | `step`, `reason` | The step the run is at does not run (its `when` paths were not touched). |
| `verdict` | `step`, `verdict`, `head`, `note`, `scope_drift` | A verdict on a step's work, such as a review's or QA's, at the head it was given at; a review's may say how far the change drifted from its handover (`scope_drift`). See [Review and QA in a run](#review-and-qa-in-a-run). |
| `cost` | `step`, `usd`, `note` | Money spent, in US dollars, by a step or (with no `step`) by the run as a whole. |
| `acknowledged` | `from`, `via`, `note` | The owner accepted a halted run's record as it is, from seq `from` on (see [Halted runs](#halted-runs)). Written by `owner`, only by `cel pipeline run acknowledge`, and only through a person's way (`via`). It changes no earlier line, and moves nothing. |
| `late_cost` | `step`, `usd`, `note` | A bill for a round of `step` that had already ended, arriving after the run moved on: it counts toward the run's cost and never moves the run. The only way a bill is recorded while the run waits at `ask` or `park`. |
| `moved` | `from`, `to`, `rule`, `if`, `reason`, `limit`, `then` | The run moves: to a step, `ask` (it waits on the owner's decision card), `park` (parked with the product agent) or `done`. `rule` is the index of the `next` rule of the step it left that moved it, and `if` that rule's condition as the file says it (`verdict=changes`), so the line names its rule; there is none when it went on to the next step in file order, when its step failed and it went to the step's `unmatched`, when it left `ask` or `park` by the owner's decision, or when it moved for the engine's own `reason`. When that reason is a limit, `limit` names it as the file's field (`limits.budget_usd`, `limits.active_time`, `limits.back_edges`, `steps.<id>.max_rounds`, `steps.<id>.next[<n>].limit`) and `then` is the step the run was on its way to. |
| `decided` | `to`, `note`, `card`, `via` | The owner's decision on a run waiting at `ask` or parked at `park`: where it goes next, a step or `done`. Written only by the run engine, as `owner`, from the owner's answer to the run's card: `card` is that card, and `via` how he answered it (`shell`, `dashboard`, `focus_flow` or `voice`: a person's way). The run then moves there; a later decision, before that move, replaces it. |
| `card` | `card` | The id of the decision card (`cel decide`'s) the run waits on: at `ask` or `park`, or at an owner decision while it runs. The latest filed since the run got there (or the step started) is the one it waits on. |
| `stopped` | `card`, `via`, `note` | The owner ended the run ([Ending a run](#ending-a-run)): his answer **end it** on a card that asked him whether to - another app asking to stop the run it asked for, or a run whose task that app canceled - or **end** on the card about a halted run's record. Written only by the run engine, as `owner`, from a person's answer: `card` is that card, `via` how he answered it, `note` why he was asked. From then no step starts and the run moves only to `done`. |
| `truncated` | `bytes` | The log's last line was torn by a crash, every line before it whole: cel cut those `bytes` off and wrote this in their place ([Halted runs](#halted-runs)). Written by `cel`, never by a caller. |

**An adopted line says so.** The events `cel pipeline adopt` writes for an
open PR - the run's first lines, up to where the PR's state puts it - each
carry `"adopted": true` beside their own fields: the step did not run in
this run, its event stands for work done before the run began. No other
line carries it.

A few lines of the run shown below, where review asked for changes and its
first `next` rule sent the run back to implement:

```jsonl
{"seq":1,"at":"2026-12-07T10:00:00+11:00","by":"owner","event":"run_created","pipeline":{...},"start":"owner","input":{"request":"Say how long each step took, in cel pipeline run show"}}
{"seq":11,"at":"2026-12-07T10:57:40+11:00","by":"steward","event":"step_returned","step":"review","handover":{"findings":[{"severity":"major","text":"No test for a run with a step still running","place":"tests/pipeline.test.sh"}],"scope_drift":"none","verdict":"changes"}}
{"seq":12,"at":"2026-12-07T10:57:40+11:00","by":"celestial-pr-460-review","event":"verdict","step":"review","verdict":"changes","head":"4f2a9c1e0b7d3a5f6c8e9d0a1b2c3d4e5f607182","note":"a running step is not tested"}
{"seq":13,"at":"2026-12-07T10:57:45+11:00","by":"steward","event":"moved","from":"review","to":"implement","rule":0,"if":"verdict=changes"}
{"seq":14,"at":"2026-12-07T10:58:00+11:00","by":"steward","event":"step_started","step":"implement"}
{"seq":23,"at":"2026-12-07T11:20:15+11:00","by":"steward","event":"step_skipped","step":"qa","reason":"the change touches no path under tools/dash/**"}
```

### What a write checks

Each event is checked against the state the log gives before it is written.
One that does not fit is refused, says why, and nothing is written:

- A step starts, returns, fails or is skipped only where the run is; it
  returns or fails only while it is running; and once it has ended there, it
  starts again only after the run has moved (back to it, by a rule).
- A step returns exactly the fields it declares, each of its type (below).
- The run moves only once the step it is at has ended (returned, failed or
  been skipped) since the run got there, and only where the pipeline sends
  it:
  - from a step that returned, by the first of its `next` rules that holds
    for what it returned (`rule` says which, and `if` says its condition,
    as the file does); when none holds, on to the next step in the file,
    or `done` after the last, with no `rule`. A `checkpoint` that only
    records its call has no rule that holds;
  - from a step that was skipped, on to the next step in the file;
  - from a step that failed, to its `unmatched` (`park` or `ask`), and
    nowhere else;
  - from a step that returned or was skipped, or one that has not started
    since the run got to it, to `ask` or `park` for the engine's own
    `reason`, whatever its rules say. When the reason is a limit, it names
    the `limit`, which must be reached, goes to `ask`, and says in `then`
    the step the run was on its way to;
  - from `ask` or `park`, only where the owner's decision taken since the
    run got there (`decided`) sends it: back to a step, or `done`. Only the
    run engine writes that move and that decision. Nothing else moves a
    waiting or parked run.
- A move into a step is refused at a limit: by a back-edge whose limit is
  used up, or while the run is at its budget or its active-time cap. The
  run parks there instead ([Limits park a run](#limits-park-a-run)).
- No step starts while the run is at its budget or its active-time cap.
- A decision is taken only while the run is at `ask` or `park`, only by
  the run engine (as `owner`), naming the card the run waits on and a
  person's way of answering it (`via`), and sends the run to a step or
  `done`.
- A card is filed only for a run at `ask` or `park`, or for an owner
  decision while it runs; that decision's answer (its `step_returned`) is
  written only by the run engine, as `owner`.
- **A run at `ask` or `park` records no `cost` and no `verdict`**: it spends
  nothing and is judged on nothing new while it waits. A bill that arrives
  then, for a round that had already ended, is a `late_cost`: it is added
  to the run's cost, and moves nothing. A `late_cost` is refused for a step
  still running (its bill is a `cost`) or one that has not run.
- Once a run is `done`, only a verdict, a cost or a late cost is recorded.
- **A verdict is at the run's current head**: when anything has handed a
  commit (a field of type `sha`) over before its step, the verdict names
  that commit - the latest handed over, in full or its short form - and one
  at any other head, or at none, is refused. A step that returns its
  verdict in a choice (a review's `approved|changes`, QA's
  `pass|fail|untraceable`) takes one of those words, and a `scope_drift`
  only when the step returns one, as one of its words.
- A cost is 0 dollars or more.
- **Nothing is written to a halted run** ([Halted runs](#halted-runs)).

A created run is checked too: its pipeline must be valid (the same check as
`cel pipeline validate`), it is started by one of the pipeline's `start`, and
its input is exactly the pipeline's `input` fields, each of its type.

A handed-over value, by its type: `text`, any text; `number`, a number;
`usd`, a number, 0 or more; `bool`, true or false; `sha`, 7 to 64 hex
digits; `ref` and `path`, one word; `glob`, a pattern on one line; `url`,
one word with `://`; `pr`, `<repo>#<n>`; `criterion`, `{id, text}`;
`finding`, `{severity, text}` (and `place`); `result`, `{id, outcome}` with
`outcome` pass, fail or untraceable; a list, a JSON list of them; choices,
one of them.

**An `adopted` mark is only where adopt put it**: on the first lines of a
run whose `run_created` says it was adopted, each line up to the first that
is not marked. A marked line after an unmarked one, or in a run started
another way, is not the run's next event: it is a problem, and the run
halts ([Halted runs](#halted-runs)).

### One lock per run

A writer takes the run's lock - an exclusive `flock` on its
`events.jsonl` - reads the log, decides what to write from the state it
gives, checks each event against the state the ones before it leave, and
appends them all in one write, then lets go. **Two writers on one run take
turns**: neither's line is cut into the other's, and neither decides or
writes from a state the other has already moved on, so no write is lost.
Writers on two runs never wait for each other. A writer waits up to 30
seconds for another, then gives up and says so. When any of its events does
not fit, none is written.

**A new run is made under its product's lock** - an exclusive `flock` on
the empty file `<workspace>/.cel/runs/<product>/.create.lock` - held only
while its record is filed. Every new run of the product is made holding it,
however the run is started, so a product's runs are made one at a time,
and while one writer holds it no run of that product appears. A write to a
run that is already there takes only that run's lock.

A writer reads the log under the run's lock, so no other writer is halfway
through a line. A last line torn by a crash (the box died mid-write), with
every line before it whole, is cut off and a `truncated` event written in
its place, so the run goes on; of several events written at once, a crash
keeps those before the torn line, each whole and in order, and drops the
rest. Any other line that is not the run's next event - its `seq` not one
more than the event before it (a gap, a repeat, or no number at all), its
`at` before that event's, an event that does not fit, or a torn line after
another problem - is left out and shown by `cel pipeline run show` as a
problem, never hidden, and the state is worked out from the rest; while
there is one, **the run is halted** ([Halted runs](#halted-runs)). A reader
that does not take the lock treats a torn last line as one still being
written. A writer whose clock is behind the log's last event writes that
event's time, so a log's times never go back.

### Who writes it

**Only cel.** The guard refuses every agent's edit tools and every shell
command that writes into `<ws>/.cel/runs/`, as it does for the risk
checkpoint's record ([checkpoint.md](checkpoint.md)): no agent rewrites the
record of its own work by hand. When an agent's part goes into a run - a
reviewer's verdict, a step's handover - it goes in through a cel command,
which appends through `rust/crates/cel-pipeline`, under the run's lock and
the checks above. The run engine writes its moves, parks and cards as
`steward`, and the owner's decision, read from his answer to a card, as
`owner`; no one else writes a decision or a move out of `ask` or `park`.
`cel pipeline adopt` writes a new run's first lines, whole and at once, as
who ran it ([Adopting open PRs](#adopting-open-prs)), and `cel pipeline run
start` a new run's first line as `owner` ([Starting a run from an
ask](#starting-a-run-from-an-ask)). Anyone may read a record.

## Moving runs

The **run engine** moves runs. The steward runs it each tick
(`cel pipeline tick` in every workspace with run records, one pass over
each run, under that run's lock); the owner can run the same by hand:

```
cel pipeline tick [<product>] [--json]   one pass over this workspace's runs; prints what it did
```

A tick reads the workspace's decision mailbox once, however many runs wait
on cards. A finished run (`done`) is skipped from the end of its log,
without reading the rest. A tick stops after 20 seconds (having passed
over at least one run) and the next tick carries on from the run after the
last one it reached, so many runs cannot hold up the steward's tick.

For a run at a step that has ended, it writes the move the pipeline makes,
as [What a write checks](#what-a-write-checks) says: by the first `next`
rule that holds, named by its index and `if`; else on to the next step in
the file; a failed step to its `unmatched`. **A run never moves by
anything else**, and the record refuses any other move, from the engine or
anyone. The step the run is at, it runs ([Running steps](#running-steps)),
in the same pass: a step that ends moves the run on, and the next step
starts, until the run waits on an agent, a command or the owner.

**A run that a rule or a failed step sends to `ask` or `park` gets one
card**, the same way a limit's does: filed only once the move is written,
with every field of a card filled - what happened (the step that failed
and why, or the rule that sent it, with its `if`), the choice (the step's
`card.choice`, else "go on to ..., run ... again, or stop it here?"),
three options and what each does (`go on`: to the step after it in the
file, or `done` after the last; `retry`: the step runs again; `stop`: the
run ends), what happens if nobody answers (the step's `card.if_ignored`,
else it stays waiting), and a group key (the step's `card.group_key`, else
`<product>-run-asks` or `<product>-run-parks`). A run sent to `park` is
parked with the product agent (`<product>-orch`): the card is filed as it,
and it is mailed that the run is parked with it. Only a person's answer
moves the run, as for a limit's card: an answer relayed by `core`, or one
that is none of the options, or a card closed with no answer, gets one new
card saying so.

### Limits park a run

Before the engine moves a run into a step, it checks the limits. **When
one is reached, the run is parked instead**: it moves to `ask` with the
limit named (`limit`, and in `reason` in words, with its numbers), and
**one decision card** is filed for the owner. The limits:

- **A back-edge's limit.** A rule that sends the run back (to its own step
  or an earlier one) may be taken as often as its limit says: the rule's
  own `limit` (the times that rule has moved the run), else the target's
  `max_rounds` (the rounds the target has had), else `limits.back_edges`
  (the times the run has gone back by any back-edge with no limit of its
  own). When the rule that holds would go past it, the run parks.
- **The run's budget** (`limits.budget_usd`): when the run's costs reach
  it, the run parks. A step that runs in a sandbox needs at least USD 0.50
  of it left to start: with less, the run parks at its budget on its way
  into that step (`it has USD 0.40 left of its USD 5.00 budget, less than
  the USD 0.50 a step that runs in a sandbox starts with`).
- **The run's active-time cap** (`limits.active_time`): when the time its
  steps spent running reaches it, the run parks.

A run whose costs reach its budget after it got to a step, before that
step started (a late bill), parks from there too. A step already running
is not stopped; the run parks when it ends.

The engine writes the move to `ask` first, and files the card only after
that move is in the log, under the run's lock and only while the run still
waits there with no card: a crash between the two files the card on the
next pass, and no answer can come for a run that never parked. The card is
filed with `cel decide ask`, as the product's agent (`<product>-orch`, who
is told the answer), with every field of the card filled: what happened
(the limit, with the run's numbers), the choice in one line ("Let celestial
run 261207-100000-a1b2 go on to review, or stop it here?"), each option
with what it does, what happens if nobody answers, and a group key
(`<product>-run-limits`):

- **go on**: the run goes on to the step it was on its way to, and the
  limit counts once more - another `budget_usd`, another `active_time`,
  another rule `limit` or `max_rounds` - before it parks again;
- **stop**: the run ends here (`done`); no step of it runs again.

**A parked run spends nothing until its card is answered.** It is at
`ask`, where no step starts, no cost or verdict is recorded (a late bill is
a `late_cost`), and only the owner's decision moves it; the engine files
its card once and then only reads it, however often it passes. **Only a
person's answer counts**: one given from his shell, the dashboard, Focus
Flow or by voice. When he answers, the engine writes his decision
(`decided`, by `owner`, naming the card and how he answered it) and moves
the run there. An answer given any other way - by `core` relaying it, or
with no way said - moves nothing: one new card says so, for a person to
answer. So does an answer that is neither option, or a card dropped or
withdrawn; the run stays parked meanwhile.

### Halted runs

**When a run's record has problems, the engine halts the run.** A problem
is a line that is not the run's next event: a gap in the seqs, a bad seq
(a repeat, or none that is a number), a line out of order (its `at` before
the event before it), or an event that does not fit. A record like that
cannot be trusted to say where the run is, so:

- **The run is parked**: nothing more is written to it - `Run::update`, and
  so every cel command and the engine, refuses to append while the record
  has a problem or the run waits on the halt's card - and no step of it
  runs. The one line written to it is the owner's end of it, on a card
  that asked him whether to ([Ending a run](#ending-a-run)).
  `cel pipeline run show` and `run list` show it as `halted`, with the first problem.
- **The owner gets one plain-English card**: what is wrong (the first
  problems, and the record's path), and two options: **repaired** (he has
  fixed or removed the bad lines; the run goes on from where its good
  lines leave it) or **end** (the run stays halted for good, its record
  kept as it is but for one `stopped` event naming him, the card, how he
  answered and why: [Ending a run](#ending-a-run)). If nobody answers,
  the run stays halted. The card's id is kept in the run's halt marker,
  `halt.json`, beside its log (the log itself is not written to, but for
  that one event); the engine files the card once, and then
  only reads it.
- Only the owner repairs the record, by hand: the guard keeps agents out of
  `.cel/runs/`. Once he has, and has answered, the marker goes and the run
  goes on. Answered `repaired` while a problem is still there, or with an
  answer that is neither option, or a card closed with no answer: one new
  card says so. A finished run (`done`) is left alone.

**The owner can instead accept the record as it is**, without repairing or
rewriting it: `cel pipeline run acknowledge <product> <run-id> --from <seq>
[--note <text>]`. It appends one `acknowledged` event, by `owner`, naming the
seq he accepts the record from, how he asked (`via`) and when. The problems
the log holds at that seq and after are then accepted; no existing line is
changed or removed, so the audit trail stays whole. When none is left, the
halt marker goes and the run goes on. A problem before `<seq>` keeps it
halted, and an acknowledge that would accept nothing is refused, naming the lowest seq that would, and writes nothing. A problem sits at the seq its line should have had ("its seq should be N"), whatever seq the line claims. A problem line written after the acknowledgement is a new problem
and halts the run again, with a new card. Only a person acknowledges: the
command is refused to an agent, and an `acknowledged` event is refused unless
it is by `owner` through a person's way (`shell`, `dashboard`, `focus_flow`
or `voice`); `lib/guard.sh` also refuses an agent's `cel pipeline run acknowledge`
line. The halt's card names the seq to give `--from`, and is closed once the
run goes on, so answering it afterwards is not left to do nothing. A run that
is done has nothing to acknowledge: the command refuses it. A run the owner ended while halted stays halted for good.

**A last line torn by a crash does not halt a run** when every line before
it is whole and the run's: the next writer, under the run's lock, cuts the
torn line off and writes a `truncated` event (with the bytes it dropped) in
its place, and the run goes on. The event that line was writing is lost,
as the crash left it; its writer did not see it written. A torn line after
any other problem is not cut: it is one more problem, and the run halts.

### Ending a run

**The owner can end a run wherever it is**, on a card that asks him
whether to: another app asking over A2A to stop the run it asked for, or a
run made for a task that app canceled before the run was linked to it
([a2a.md](a2a.md#a-task-for-a-product-is-a-run)). Its options are **end
it** and **keep it running**; only a person's answer counts, as for every
card. On **end it** the run's log gets a `stopped` event, by `owner`,
naming the card, how he answered it and why he was asked - so the record
says who ended it - and then:

- **between steps, waiting or parked**, it moves to `done` at once (the
  move's `reason`: "the owner ended it on card ...");
- **at an owner decision**, that step fails with the same reason, its card
  no longer holds the run, and it moves to `done`;
- **while a step runs**, the step is stopped on the engine's next pass as
  one past its timeout is - its command stopped, a one-time agent shut
  down, what it spent read - and the run moves to `done` then. A command
  in a sandbox is left for its sandbox to end (at its timeout at the
  latest), so what it spent is still read and recorded. No step starts
  after the `stopped` event.

`cel pipeline run show` shows the run `done`; an A2A task that is the run
reads `CANCELED`. **A run halted over its record** gets the same
`stopped` event, written after its good lines - the one line ever written
to a halted run, so its record names who ended it too - and stays halted
for good, its problem lines kept as they were. **End** on its own card
about its record does the same: a `stopped` event naming him and that card.
Nothing more is written to it, and no step of it runs. Its A2A
task reads `CANCELED` ("The owner stopped ... on his decision card ...;
its record had problems, and is kept as it was."), not `FAILED`: it ended
because he chose to end it. A record ended before its end was named in it
(no `stopped` event) reads as it did: halted for good, its task `FAILED`.
**Keep it running** changes nothing.

**The dashboard's Stop** (the Runs screen, on a run's row or its page) and
`cel pipeline run stop <product> <run-id>` are the same owner's end, with no
card: the log gets a `stopped` event by `owner`, its `card` empty and `via`
`dashboard`, and the run ends as "end it" does above. Only the owner
can do it: an agent is refused, and nothing is written.

### Showing a run

```
cel pipeline run list [<product>] [--latest <n>] [--json]   every run in this workspace (of one product), oldest first
cel pipeline run show <product> <run-id> [--json]           one run
cel pipeline run stop <product> <run-id>                     the owner ends a run, no card (above)
cel pipeline run output <product> <run-id> <step>            a step's output in its last round (the owner's alone)
```

```
$ cel pipeline run show celestial 261207-100000-a1b2
celestial run 261207-100000-a1b2: running, at checkpoint
started by owner at 2026-12-07T10:00:00+11:00; last event at 2026-12-07T11:20:20+11:00, 24 events
asked by the owner: Say how long each step took, in cel pipeline run show
cost USD 2.04 of its USD 6.00 budget; active 1h19m of its 3h

step        state     rounds  cost USD  active  verdict
intake      returned  1       0.08      4m      -
implement   returned  2       1.76      51m     -
review      returned  2       0.20      24m     approved at 9b7d3e0 by celestial-pr-460-review
qa          skipped   0       0.00      -       -
checkpoint  pending   0       0.00      -       -
land        pending   0       0.00      -       -

handed over
  intake (round 1):
    acceptance_criteria: 1 item
    base_ref: main
    owned_files: 1 item
    size_estimate: 1
    task: Say how long each step took, in cel pipeline run show
  implement (round 2):
    branch: CEL-AH-261207-step-times
    head: 9b7d3e0f1a2c4b6d8e0f1a3c5b7d9e1f2a4c6b8d
    plan: Sum each step's rounds; print them beside its cost
    pr: celestial#460
    summary: run show prints each step's active time, a running round's too
    tests_added: 1 item
  review (round 2):
    findings: 0 items
    scope_drift: none
    verdict: approved
  qa (skipped): the change touches no path under tools/dash/**

moves
  intake > implement
  implement > review
  review > implement  by next[0]: verdict=changes
  implement > review
  review > qa
  qa > checkpoint
```

A run is `new` (at its first step, nothing done yet), `running` (at a step),
`waiting` (on the owner's decision card), `parked` (with the product agent),
`done` or `halted` (its record has problems, or it waits on the owner's
card about them). A step is `pending`, `running`, `returned`, `failed` or `skipped`,
as its latest round left it, and what it handed over is its latest round's.
Active time is the time its rounds ran, from each `step_started` to its
round's end, a round still running counted up to now; the run's is the sum
over its steps, shown against the pipeline's `active_time`, which caps
exactly that, as its cost is against `budget_usd`. The time between steps,
and the time the run waits at `ask` or is parked, are not active time. A
move out of `ask` or `park` is shown `by the owner's decision`, a move to a
limit `at` that limit, and the owner's decisions are listed after the
moves, each with its note.

`--json` prints the same as one object: `product`, `id`, `status`, `at` (the
step it is at), `said` (the status line the text form prints), `start`,
`input`, `adopted` (for a run made from an open PR: its `pr`, `head`,
`review`, `checks`, and `events`, how many of the log's first lines adopt
wrote; else null), `a2a` (for a run another app asked for: its `peer`,
`task` and `context`; else null), `created_at`, `created_by`, `updated_at`, `events`,
`record` (the path of its `events.jsonl`), `cost_usd`, `budget_usd`,
`active_secs`, `active_time_secs`, `limits` (the budget and active time the
run is held to now, an owner's grant included, and `back_edges`, `used` of
`may`, when the pipeline sets a run-wide back-edge limit), and `steps` (each
with `id`, `name`, `about`, `state`, `kind` (`agent`, `script` or
`decision`), `lifespan`, `owner`, `agent` (the agent its round runs as, when
there is one), `decision`, `run`, `runs_on`, `when_paths`, `rounds`,
`max_rounds`, `budget_usd`, `timeout_secs`, `cost_usd`, `active_secs`,
`started_at`, `ended_at`, `reason`, `takes` (each field it takes, its type,
the value it gets and the step it is `from`, or `input`), `returns`, `next`
(its rules, each with `if`, `to`, `limit`, and for a back-edge `back_edge`,
`limit_key`, `used` and `may`), `unmatched`, `handover`, `verdicts`),
`moves` (`from`, `to`, `rule`, `if`, `reason`, `limit`, `then`, `by`, `at`), `decisions`
(`taken_at`, `to`, `note`, `by`, `at`), `costs` (`step`,
`usd`, `note`, `by`, `at`), `problems`, `halted` (why it is halted, or
null), `halt_card` (the card a halted run filed), `card` (the card it waits on: at `ask` or `park`, or an owner decision's), `parked_at` (the limit that
parked it), `grants` (each limit the owner has let it go on past, and
how often) and `log` (its events as read, newest last). `run list --json` gives each run's `product`, `id`, `status`,
`at`, `said`, `input`, `card`, `cost_usd`, `created_at` and `updated_at`, and for the dashboard's list `steps` (each step's state, in order), `start` (`owner`, or the agent that started it), `active_secs` and `budget_usd` (the budget it has now, with any the owner has granted);
with `--latest <n>` it lists every run not yet done and, of each product's
done runs, only the `n` latest (the older ones are not read). `tick --json` gives, for
each run, what it did (`did`, one line each) or its `error`.

All three exit 0 when they read (or passed over) what they were asked
for, 1 when a run is not there or cannot be read or written, and 2 for a
usage error.

### Seeing a run on the dashboard

The dashboard's **Runs** screen (`cel dash`, `/runs`) lists each product's
runs, live first, with where each is and what it has cost; a run opens on
its own view: the step strip (each step's state, lifespan, owner, round and
cost, in pipeline order, back-edges marked), the selected step's details
(what it takes and from where, what it returns, its verdicts, timing, its
limits and its `next` rules), the run's limits, and its moves. A halted run
shows why and a parked one which limit parked it, each with a link to its
decision card on the Decisions screen. Beside them, in a pane that can be
resized, is the step's agent terminal as its session backend lets it be
read (`rex capture` for Rex, `herdr pane read` for Herdr; nothing for a
sandbox or a script step, which says so), with the command that opens it in
Rex or Herdr. While a step runs, the owner can mail its agent one message
(`cel inbox send`). Everything on it comes through `cel pipeline run list
--latest` and `run show --json`; nothing on it moves or runs a run.

## Running steps

In each pass over a run, after moving it, the run engine runs the step the
run is at (`rust/crates/cel-pipeline/src/steps.rs`, its hands on this host
in `hands.rs` and `lib/pipeline.sh`). Each step is run through cel's own
commands - `cel agent start`, `cel inbox send`, `cel sandbox dispatch`,
`cel decide ask`, `cel checkpoint record` - never a launcher of its own.

**Starting a step.** A step not started since the run got there is
started, unless the run is at its budget or its active-time cap (then it
parks there: [Limits park a run](#limits-park-a-run)), or the tick's time
is spent (it starts next tick):

1. A step with `when` paths is skipped when the run's PR (the latest field
   of type `pr` handed over before it, else the run's input) touches none of
   them (`step_skipped`, its reason naming the PR and the globs). When the
   PR's files cannot be read, or no PR has been handed over, it runs, and
   the tick says why.
2. Its **handover in**: each field it takes, from the latest round of the
   nearest step before it that handed it over, else the run's input. A
   field nothing has handed over - its giver failed or was skipped - starts
   the step and fails it at once, the reason naming the field and its giver
   (`implement takes task (text), and intake (which returns it) has not
   handed it over: it failed (...)`). The handover in is written for the
   step to read, beside the run's log: `steps/<step>.<round>/in.json` (what
   it takes, what it returns and their types, its `env`, its budget).
3. It starts (`step_started`), by its kind:

| Kind | How it runs | How it hands over |
|---|---|---|
| `agent`, `one-time` | Its agent is a lane of the product's agent, `<product>-<lane>` with the lane `<run's 4 hex>-<step>-r<round>` (`celestial-a1b2-implement-r1`), started by `cel agent start solo --product <p> --lane <lane> --session-backend rex`, with `--profile` when the step names one: its session is a Rex session whatever the workspace's `session_backend`, as that is the one its shutdown closes. In a sandbox (`runs_on: {sandbox: ...}`) it adds `--sandbox <provider> --sandbox-models <model>`, the model of the step's profile (else the one the product's agent starts on) as the sandbox's proxy serves it; on `local-docker` also `--sandbox-image <digest>`, its product's current image of the step's `image` variant, which `step_started` records ([agent-images.md](agent-images.md#steps-start-from-it)). Its start runs detached from the tick ([Time](#time)); once it is up, a later tick gives it its [step key](#step-keys) and mails it its task, from `steward`, and says how long its start took. It is shut down when its round ends ([When a step ends](#when-a-step-ends)). | One message, to `<product>-orch`, that is a JSON object of its fields, its condition key the step's, `pipeline:<product>:<run>:<step>:<round>`, followed by `:` and its step key: `cel inbox send <product>-orch '{"pr": "celestial#460", ...}' --fp "pipeline:...:1:$(cel pipeline key <product> <run> <step>)"` (in a sandbox, `$(cat /cel/state/step-key.<step>.<round>)`). Its task says so, with the fields and their types. Only mail with its step key, from its own agent, counts. |
| `agent`, `one-time`, sandboxed: its checkout | `cel agent start --sandbox` also gets `--repo <repo>` when the step names one (`repo:`, required when the product has several repos) and `--base-ref <branch>` when its run handed over a `base_ref` (an earlier step's, or the run's input); with neither, the checkout is the repo's default branch (`origin/HEAD`, `origin/main` or `origin/master`). Its checkout is that repo at that base, as [Where a step runs](#where-a-step-runs) says. A launch that names a repo the product does not have, or several repos with none named, is refused before anything is made, and the step fails with that reason. |
| `agent`, `long-lived` | Owned by `product-agent`: it is given its step key and its task is mailed to `<product>-orch`. Owned by a recurring job: it fails - the job's agent runs on its own triggers only ([Recurring jobs](#recurring-jobs)), and a run's step it owns does not run yet (factory plan P6, the repo reviewer). Owned by a shared agent: it is queued (`step_queued`) for that agent's job, which the box's dispatcher launches in its product's turn; once the job's session is up the step starts, its step key given to the job's mailbox (the PR's review or QA alias) and its task mailed there ([shared-agents.md](shared-agents.md#how-a-job-runs)). | As a one-time agent's, to `<product>-orch`; a shared job's from the PR's alias. |
| `script` | Its `run`, each `{field}` replaced by the field's value in single quotes (so a value is one word of the command, never code), runs detached from the steward's tick (a user unit of its own, as the tick's end would end it; `setsid` when there is no user manager), in the workspace's folder. On this host it runs with **exactly** `PATH` (cel's own `bin`, then `/usr/local/bin:/usr/bin:/bin`), `HOME`, `CEL_HANDOVER` and the step's `env` - no other variable of the steward's. In a sandbox it runs in a fresh one through `cel sandbox dispatch`, on the commit of the latest field of type `sha` handed over (else the checkout's `HEAD`), capped at what the run has left to spend (or the step's `budget_usd`, when that is less), with exactly `PATH`, `HOME`, `CEL_HANDOVER` and its `env` there. | It writes its fields to `$CEL_HANDOVER` as one JSON object; a command that exits 0 and writes nothing hands over no fields. One that exits non-zero fails, the reason its exit code and its last line of output. |
| `decision`, `owner` | One card for the owner, the step's `card`: its choice and options (and `recommend`, `if_ignored`, `group_key`, `urgent`), what happened saying what it was handed over. | A person's answer, one of its options, is what it returns (`answer`), written as `owner`. An answer relayed by `core`, or one that is not an option, or a card closed with no answer, gets one new card saying so; the step keeps running meanwhile, and its time counts as active time. |
| `decision`, `checkpoint` | `cel checkpoint record --json -- <pr>` on the PR it takes, detached as a script is, with the steward's environment (the checkpoint is cel's own). | Its call: `call`, `score`, and `reasons` - its floors, process signals and points, one line each. |

**Taking a step's handover in.** When a running step has handed over -
its agent's message is in the mailbox, its command has exited, the owner
has answered - **what it handed over is checked against the fields it
declares before the run moves on**: every field it `returns`, each of its
type ([The handover](#the-handover)), and no other. Then it returned
(`step_returned`), and the engine moves the run by its `next` rules. Any
field missing, of the wrong type or not declared, and the step failed
(`step_failed`), the reason naming each one:

```
check failed: its handover does not fit: check returns report (text), and it is missing
```

and the run goes to the step's `unmatched`, where it waits on one card
([Moving runs](#moving-runs)). A command that ended without saying how
(its process gone with no exit code), or that never started, fails the
same way, saying so. A step still running is left alone until its
[timeout](#timeouts): no limit stops a running step.

### Timeouts

**A running step does not run for ever.** Each round of an agent or script
step, and of the checkpoint, has a timeout, counted from its
`step_started`: the step's `timeout`, else an hour (the run's
`limits.active_time`, when that is less). An owner decision has none. A
round that passes it without handing over **fails** (`step_failed`), the
reason naming the step, the timeout, where the file sets it, and when the
round started:

```
implement failed: implement did not hand over within its timeout of 2h (steps.implement.timeout): it started at 2026-12-08T10:00:00+00:00, 2h ago; its agent celestial-a1b2-implement-r1 is shut down
```

and the run goes to the step's `unmatched`, where it waits on its one card
([Moving runs](#moving-runs)) - filed only once the move is written, and
again by the next tick when a crash came between, as a limit's card is.
Its active time stops counting there, and nothing but a person's answer
moves it. What is done with what was running:

- **An agent step**: its step key is forgotten, so a handover its agent
  sends afterwards is not taken. A one-time agent is shut down ([When a
  step ends](#when-a-step-ends)); a long-lived one is left running, the
  reason saying so.
- **A command on this host** is stopped, with everything it started (its
  user unit, else its process group).
- **A command in a sandbox** is stopped by its sandbox at the timeout
  (`cel sandbox dispatch --timeout`), which brings back what it wrote and
  says what it spent; only when it has not ended 5 minutes past its timeout
  is it stopped from here.

**A one-time agent that is gone fails its step at the next tick**, without
waiting for the timeout: `its agent celestial-a1b2-implement-r1 is gone,
and it has not handed over: no process of it runs on this host any more
(its runtime ended, or the box restarted)`. An agent on this host is gone
when no agent of its name stands in its own folder and nothing of cel's is
bringing it back - no launch or restart of it under way, no resume owed to
it, no Rex server coming back with its sessions. An agent in a sandbox is
gone when it has no sandbox being made, running or stopped: a stopped
sandbox is resumed by its mail, and one the owner stopped is his to resume,
so there the timeout is what ends the step. When the roster or the
sandboxes cannot be read, nothing is made of it: the step stays running.
That reading never holds the tick: it is stopped after 5 seconds, or
sooner when less of the tick's 20 seconds is left, and is not started once
they are spent - a listing slower than that says nothing this tick, and is
read again on the next. A handover already in the mailbox is taken first,
timeout or not.

### When a step ends

**A one-time step's agent is shut down when its round ends** - returned,
failed or timed out - once the round's end is written to the run's record
**and its launch has ended**. A round can time out or fail while `cel agent
start` is still running (a timeout may be a minute; a launch may take 3):
a shutdown then would find nothing, and the launch would make the agent
after it. So the tick waits for the launch's exit code - a few minutes at
most, as a launch is stopped after 3 - and only then shuts down what it
made. Nothing of it is left running, and no session, sandbox, worktree or
record of it is left behind:

- **its sandbox** is destroyed by `cel sandbox destroy`, which saves its
  work to the host first and keeps, stopped, a sandbox whose work cannot be
  saved ([sandboxes.md](sandboxes.md)); never with `--discard`, which is
  the owner's;
- **its session** is closed - the terminal cel opened for it, nothing the
  owner added beside it - and no resume is owed to it any more. Its Rex
  record goes with it: the receipt, its lock files once nothing holds them,
  and what a launch that never finished left (its pending markers), once
  Rex shows no session under its name - nothing is closed by its label;
- **its session's row** in the map `cel agent start` resumes a folder's
  last conversation from goes, so no launch can come back into it;
- **its folder** (`.cel/solo/<product>/lane-<lane>`) goes, with every git
  worktree of the product's repos in it. Commits on a branch stay in the
  repo; what a worktree held uncommitted is kept there first, as a commit
  under `refs/cel-step/<agent>/` (`<key>-wip`, and a detached `HEAD` as
  `<key>-head`; list them with `git for-each-ref refs/cel-step/<agent>/`).
  `<key>` is the worktree's own - its name, then 8 hex of the sha256 of its
  path under the agent's folder (`feat-1a2b3c4d`) - so two worktrees of one
  name in different subfolders each keep their work. A worktree whose work
  cannot be kept so stays. **Everything else in the folder is deleted with
  it and kept nowhere**: a file the agent wrote beside its worktrees, in no
  git worktree, is gone. The agent's task says so; what must outlive the
  step goes into a worktree, or into its handover.

The shutdown runs detached from the tick, as the agent's launch does, and
is stopped after 10 minutes. A later tick reads how it ended:

- **It could not be started**: the tick says so, and the next pass starts
  it. A crash between the round's end and the shutdown is the same.
- **It was lost** - it never started (nothing of it two minutes after it
  was asked for), or it ended without an exit code (the box restarted, or
  it was killed): it is safe to run again, so it is started again, up to 3
  starts in all. After the third, what follows applies.
- **It ran and left something** - a sandbox kept because its work could
  not be saved, a session that would not close, a Rex session from a launch
  that never finished that still runs something, a lock something still
  holds, a folder that still holds a checkout - or was stopped at its 10
  minutes: that is said by the tick
  and mailed to `<product>-orch`, **once, and the shutdown is not run
  again**: what it left needs a person, and the mail names it.

A finished run is passed over until every one-time agent it started is
shut down, or what was left of one has been mailed.

**A halted run ends them too.** A run whose record has problems is halted and moves on nothing; the halt stops its steps, so each one-time agent it launched is shut down the same way, on the ticks after the halt, and what it left is mailed as above.

**A long-lived agent is never shut down by this**: the product's agent
(`<product>-orch`), its lead and a recurring job's agent (`<product>-job-<id>`)
outlive every run, and only a step's own lane (`<run's 4 hex>-<step>-r<round>`)
is ever ended.

### Step keys

A sender's name in the mailbox is whatever the sender gave (`cel inbox
send --from` is anyone's), so it is never what makes mail an agent step's
handover. **Each round of an agent step has a step key**: 32 hex digits from
the system's random source, made when the step starts. It is

- **kept on the host**, in
  `~/.local/share/cel/step-keys/<workspace>/<product>/<run>/<step>.<round>`
  (the folder 0700, the file 0600), which the guard (`lib/guard.sh`)
  refuses to every agent: a shell line naming it, a read or an edit under
  it. It is removed when the step ends;
- **given to the step's agent alone**: when the agent has a running
  sandbox (a one-time step in a sandbox, or a product agent that lives in
  one) it is put into it, `/cel/state/step-key.<step>.<round>` (0600),
  and nothing else of the host's goes with it; on this host, `cel pipeline
  key <product> <run> <step>` prints it, to that step's agent and no other
  (by the rule an agent reads only its own mail by,
  [inbox.md](inbox.md#an-agent-reads-only-its-own-mail)) - or to a person's
  own shell;
- **never mailed and never logged**: the task says where the key is, not
  what it is, and no line of the run's record holds it.

The agent hands over with its key after the step's condition key. The
engine takes **the first mail to `<product>-orch` that carries the
round's key and is from the step's agent**. Any other mail with the step's
condition key - no key, a wrong one, another step's or round's, or the
right one from another sender - is ignored, and the tick says so once
(`build: ignored mail 1765... from widget-orch: its condition key does not
carry the step's key, so it is not its agent's handover`), never with
what its key was. So a forger who sends first blocks nothing: its mail
is not the handover, and the agent's own still is. A key seen in the
mailbox after its handover opens no other step: each round has its own.
A step whose key is lost (its file gone) fails rather than take anyone's
mail, saying so, and the run goes to its `unmatched`.

The limit is the guard's own: an agent runs as the same user as the
steward, so an agent that sheds every launch marker and reads the folder
by a path the guard cannot see past could take a key - the same boundary
[inbox.md](inbox.md#an-agent-reads-only-its-own-mail) states.

### Keys stay on the host

An agent step in a sandbox is started by `cel agent start --sandbox`,
which puts no host key, token or credential file in the sandbox: its
runtime reaches models through the sandbox's own capped model token and
model link ([sandboxes.md](sandboxes.md)), its mail through the relay.
Validate already refuses a sandbox step's `env` that could reach a host
key ([Where a step runs](#where-a-step-runs)); an agent step's `env` is
given to its agent in its task, as the environment its commands run with,
and in its handover in.

### Spend

No step starts while the run is at its budget, and a step that runs in a
sandbox starts only with at least USD 0.50 left of it (the run parks at
its budget otherwise, [Limits park a run](#limits-park-a-run)). A sandbox
script is capped at what the run has left (or its own `budget_usd`, when
less) - never at 0, which a sandbox reads as no cap. An agent's sandbox
has no USD cap: `cel agent start --sandbox` caps its model use by
requests and tokens, not dollars, so the floor is what keeps it from
starting on the budget's last cents, and it may spend past what the run
has left. What a step's sandbox spent (`cel sandbox cost`) is recorded as
the step's `cost` when it ends, so the run parks at its budget before its
next step starts. **A step whose spend cannot be read does not end**: it
stays running, the tick saying so, and ends on a later tick once its
spend is read - never without its cost.

### Time

Every call the engine waits for - the mailbox, a PR's files from its
forge, `cel sandbox cost`, `cel decide` - is stopped when it
runs too long (a minute to put a key into a sandbox, 5 seconds to read
whether a one-time agent is gone, 30 seconds for the rest), with everything
it started, and fails saying so. **A one-time
agent's start never holds the tick**: `cel agent start` runs detached, as a
step's command does, stopped after 3 minutes. The step is started
(`step_started`) when its launch is, and a later tick reads how the launch
ended: an agent that is up is given its step key and mailed its task; a
launch that failed, was stopped or is gone fails the step with its reason
(`its agent celestial-a1b2-implement-r1 could not be started: ...`), and
what it left behind is shut down. A tick stops passing over runs after 20
seconds, and no step starts after that in the run it is on: the next tick
starts it.

## Review and QA in a run

**A step that judges writes its verdict into the run's record**: a review
step (one that returns a choice with `approved` and `changes`) and a QA
step (one that returns a choice with `pass` and `fail`), whether an agent's
or a command's. When such a step hands over - through its step key, as any
agent step does ([Step keys](#step-keys)) - the engine writes, with its
`step_returned`, a `verdict` on it: by its agent (the steward, for a
command), its word from that choice, at the head it judged - the commit it
returns when it returns one, else the one it was handed - and, for a
review, its `scope_drift`. The record takes it only at the run's current
head ([What a write checks](#what-a-write-checks)): a step that judged
another head fails, the reason saying so, nothing of its handover taken,
and the run goes to its `unmatched`.

**`scope_drift`** is a review's word on how far the change has drifted from
its handover: `none`, `scope` (out of the handover's scope), `size` (much
larger than its size estimate) or `non_convergence` (rounds that do not
converge). Validate takes it only on a review step, as a choice of those
words that has `none`.

**The plain reviewer's verdict reaches the run too, through one writer.**
`cel pr review` (the PR's own reviewer, no `--focus` or `--qa`) takes
`--scope-drift`, and when the PR has a run at a review step it writes the
verdict into that run's record first, through `cel pipeline verdict`: a
`verdict` on the review step, by the reviewer, under the run's lock and
its checks. When the run refuses it - another head than the run's, a word
the step does not have - nothing is recorded anywhere; only once the run
has taken it does `cel pr review` write its own record,
`.cel/solo-reviews.json`. That record stays the source `cel pr land`
proves a head by, as it was before runs: it is the PR's, outlives any run,
and is written only by the reviewer, an approval only for the head the
forge says the PR is at. The
run's record keeps the verdict as history of the step, so the two never
disagree. A PR with no run at a review step is reviewed exactly as before.

```
cel pipeline verdict <product> <repo>#<n> <approved|changes> --head <sha> --by <alias> [--note <text>] [--scope-drift <word>] [--json]
cel pipeline verdicts <product> <repo>#<n> --head <sha> [--json]
```

`verdict` is what `cel pr review` runs: by the agent named `--by`, or a
person, never a solo agent or a lead. It exits 0 when the verdict is
written, or the PR has no run at a review step (it says so), and 1 when a
run refuses it. `verdicts` says what a PR's runs hold at a head: their ids,
the latest review verdict there with its `scope_drift`, and the latest QA
outcome. The risk checkpoint reads it ([checkpoint.md](checkpoint.md)).

## Starting a run from an ask

An ask becomes a run through one function, whoever asks
(`rust/crates/cel-pipeline/src/start.rs`): the run is made from the
product's own pipeline file, as the owner saved it, its input the ask's
text and nothing else. The pipeline's `input` must be one text field
(`{request: text}`, the default); its `start` must name who asks. Nothing
is written for an ask that cannot be started, and it says why: a product
the workspace does not have, no pipeline file (a run follows the pipeline
the owner saved; none is made up for it), a file that does not validate,
an input that is not one text, a `start` that does not name the asker.

**The owner's own ask** is `cel pipeline run start`, from his shell or from
**Start run** on the dashboard's Pipelines screen, which runs it
([The Pipelines screen](#the-pipelines-screen)), or by voice: in a Talk
with the product's orchestrator he asks for a run, the voice reads his ask
back, and on his yes the dashboard runs it through the same door as Start
run ([talk.md](talk.md#runs-by-voice)):

```
cel pipeline run start celestial --request 'Say how long each step took'
cel pipeline run start celestial --request '...' --json   one object: product, id, at, started, record
```

```
$ cel pipeline run start celestial --request 'Say how long each step took'
started celestial run 261207-100000-a1b2 at intake, asked by the owner: the steward's next pass starts intake (cel pipeline run show celestial 261207-100000-a1b2)
```

The run is at the pipeline's first step, started by `owner` and its `run_created`
written by `owner`; `cel pipeline run show` says so under its first line:
`asked by the owner: <his ask>`. It runs no step itself: the steward's next
pass of the run engine starts the first step, as it does every run
([Moving runs](#moving-runs)). An empty ask is refused, and so is an
agent, by the rule `cel pipeline save` refuses one by (any mark of an
agent's launch, on the process or one above it), with nothing written;
`lib/guard.sh` refuses an agent's `cel pipeline run start` line and any
request it sends to the dashboard's start door (`/api/v2/pipeline/start`).
It exits 0 when the run is made, 1 when it is refused or cannot be made now
(with `--json`: `refused`, asking again changes nothing; `error`, it may),
and 2 for a usage error.

**Another app**, over A2A ([a2a.md](a2a.md#a-task-for-a-product-is-a-run)):
the steward, each tick before its pass over the runs, starts the run each
A2A task that names a product waits for (`cel a2a start-runs`), started by
`a2a`, its `run_created` naming the peer and the task (`a2a`).
`cel pipeline run show` says so under its first line: `asked by the
planner app over A2A, on the owner's behalf: task <id>, context <id>`.

**No more authority than the owner's own ask.** The asker chooses no
step, no limit and no rule: the run's steps, budget, active-time cap, risk
checkpoint and land step are its pipeline's, and the run engine never
reads who started a run - so a run the owner starts and one another app
starts park at the same budget, go through the same checkpoint and land
through the same `cel pr land`. Who may start a run at all is the
pipeline's `start`: one that does not name `owner` refuses even his ask.

## Adopting open PRs

Work already under way when a product gets its pipeline - a PR its agent
opened, its reviewer judged and CI checked - enters the pipeline as a run,
without being done again:

```
cel pipeline adopt <repo>#<n> [--dry-run] [--json]   one open PR
cel pipeline adopt <product> [--dry-run] [--json]    every open PR of each of the product's repos
```

Each open PR becomes a run at the step its state implies, and **every open
PR is listed with what became of it**: adopted, already a run, or not
adopted and why. None is passed over without a word.

```
$ cel pipeline adopt celestial
celestial#460: already a run (261207-100000-a1b2)
celestial#461: adopted as run 261209-101500-3c9e, at review: no review verdict is on record for its head 51d0c2a
celestial#462: adopted as run 261209-101500-7a40, at implement: celestial-pr-462-review asked for changes at its head 4f2a9c1, and review's rule next[0] (verdict=changes) sends it back for round 2
celestial#463: adopted as run 261209-101500-b1f2, at qa: celestial-pr-463-review approved it at its head 9b7d3e0; its checks: green
celestial#464: not adopted: it is a draft: its author has not said it is ready for review. Mark it ready (cel pr ready celestial#464), then adopt it
celestial: 3 adopted, 1 already a run, 1 not adopted
```

It exits 0 when every PR was adopted or had a run, 1 when any was not
adopted or could not be read, and 2 for a usage error. `--dry-run` reads
the same and prints `would be adopted at <step>` for each, and **writes
nothing**. `--json` prints one object: `product`, `dry_run`, `prs` (each
with `pr`, `outcome` - `adopted`, `already_a_run` or `not_adopted` - and
`run`, `at` and `said`, or `why`) and `errors`.

### Where a PR enters

The step is read from the pipeline itself, never from a step's name:

- **the step that makes the PR** is the first step that returns a field of
  type `pr` (`implement`, in the example above);
- **the review step** is the first step after it, an agent's or a command's,
  that returns a choice with both `approved` and `changes` (`review`, with
  `verdict: approved|changes`).

What is read of the PR: from its forge, through the same reads `cel pr view`,
`cel pr reviews` and `cel pr checks` make, that it is open, whether it is a
draft, its head, branch, base branch, title and URL; and **the plain
reviewer's word on its current head, by the rule `cel pr land` reads it
by** - approved when the verdict `cel pr review` recorded
(`<workspace>/.cel/solo-reviews.json`) approves exactly that head or the
forge's own review decision is an approval, changes when the forge's
decision asks for them or the recorded verdict does at that head. Its
checks are read only when it is approved at its head, where they decide;
by `cel pr land`'s words, a check that concluded `failure` or `error` has
failed, and one not yet completed is running. A PR conflicts with its base
when its forge says so. On Forgejo the forge layer never says so (a PR there
reads only `clean`, `behind` or `unknown`), so adopt cannot see a conflict
there: an approved PR that conflicts with its base is adopted after review,
and its land step refuses it, visibly - the step fails and the run goes to
its `unmatched`, with its card.

| The PR's state | Where its run is |
|---|---|
| **No verdict for its current head**: none on record, or one for an older head, which counts as none | At the step after the one that makes the PR - the review step, in the usual pipeline - **not started**. |
| **Changes asked for at its current head** | The review step is adopted as returned with the verdict `changes`, and the run moves where that step's own `next` rule sends it: back to `implement` in the example, for round 2. The round the PR was built in is counted, so `max_rounds` and the back-edge limits count it too. |
| **Approved at its current head, no check failed** (green, still running, or none) **and no conflict with its base** | The review step is adopted as returned with the verdict `approved`, and the run moves on by its rules to **the step after review, not started**. Nothing after review is adopted, whatever its checks say: QA, the checkpoint and the land step's own look at CI are the pipeline's to run. Adopt never lands. |
| **Approved at its current head, which cannot land as it is**: a check failed there, or it conflicts with its base branch (the two things `cel pr land` refuses a head for) | **Not adopted: it fits no step.** What fixes it makes a new head, a new head is reviewed again, and nothing after review takes an approved change back for that. Once it is fixed or rebased, adopt enters it at review. |
| **A draft** | **Not adopted**: its author has not said it is ready for review. Mark it ready (`cel pr ready`), then adopt it. |
| **It has a run already**, adopted or started any other way | Left exactly as it is ([Adopting twice](#adopting-twice)). |

A PR is not adopted, and its line says which of these it is, when:

- its product has no pipeline file, or one `cel pipeline validate` refuses;
- the pipeline has no step that fits an open PR: no step returns a `pr`;
  the step that does is the last one; a step up to it is a decision (the
  owner's answer and the checkpoint's call are never adopted), or returns a
  field an open PR gives no value for ([below](#what-an-adopted-step-hands-over));
  or changes were asked for and the review step has no rule that sends a
  change back, so the run would go on as if it were approved;
- its forge gives a state no open PR has: no head commit, or no word on
  whether it is a draft;
- its forge, or a run record of its product, cannot be read: nothing is
  guessed.

Three finer points, each decided by the pipeline's own rules:

- **Steps between the one that makes the PR and the review step.** For a PR
  reviewed at its head they are adopted as skipped (`step_skipped`, the
  reason starting `adopted:`): it is past them, and nothing is on record of
  them. For a PR with no verdict the run is at the first of them, and they
  run.
- **A limit in the way.** When the move out of review would pass a limit -
  the back-edge's, with the PR's round counted - adopt leaves the run at the
  review step, ended, and the run engine parks it at that limit, with its
  card, on its next pass. The same when the review step's rule sends the run
  to `ask`, `park` or `done`: that move is the engine's.
- **A review step that returns more than a review recorded.** When it
  returns a field no record gives (a choice without `none`, say), the
  verdict is kept on the step (a `verdict` event) and the run is put before
  it, so review runs in the pipeline. A pipeline with no review step reads
  no verdict: every PR is at the step after the one that makes it.

### What an adopted step hands over

A step adopted as returned hands over every field it declares, as any step
does, so the steps after it take what they take. What each field holds is
what the PR and its review give; a field they say nothing of gets its type's
empty value, because nothing was recorded:

| A field of type | Holds |
|---|---|
| `pr` | the PR, `<repo>#<n>` |
| `sha` | its head |
| `url` | its URL |
| `ref` | its branch; its base branch in a step before the one that makes the PR |
| `text` | its title; in the review step, the verdict's note |
| a list (`criterion[]`, `finding[]`, `path[]`...) | empty |
| `number`, `usd` | 0 |
| `bool` | false |
| the review's verdict (a choice with `approved` and `changes`), in the review step | the verdict on record |
| any other choice that has `none` among its choices | `none` |
| anything else (`path`, `glob`, one `criterion`, `finding` or `result`, a choice without `none`) | nothing: a step that returns one cannot be adopted |

The run's `input` is filled the same way (`request: text` is the PR's
title).

### The record adopt writes

The run engine's own events, from the run's start to where the PR's state
puts it, as if the run had got there itself - a step started and returned,
the move after it, the review's verdict - **each marked `adopted`**, and
each checked against the run's state as any write to a run is
([What a write checks](#what-a-write-checks)). For `celestial#462` above:

```jsonl
{"seq":1,"at":"2026-12-09T10:15:00+11:00","by":"owner","event":"run_created","adopted":{"checks":null,"head":"4f2a9c1e0b7d3a5f6c8e9d0a1b2c3d4e5f607182","pr":"celestial#462","review":"changes"},"input":{"request":"Say how long each step took"},"pipeline":{...},"start":"adopt"}
{"seq":2,"at":"2026-12-09T10:15:00+11:00","by":"owner","event":"step_started","adopted":true,"step":"intake"}
{"seq":3,"at":"2026-12-09T10:15:00+11:00","by":"owner","event":"step_returned","adopted":true,"handover":{"acceptance_criteria":[],"base_ref":"main","owned_files":[],"size_estimate":0,"task":"Say how long each step took"},"step":"intake"}
{"seq":4,"at":"2026-12-09T10:15:00+11:00","by":"owner","event":"moved","adopted":true,"from":"intake","to":"implement"}
{"seq":5,"at":"2026-12-09T10:15:00+11:00","by":"owner","event":"step_started","adopted":true,"step":"implement"}
{"seq":6,"at":"2026-12-09T10:15:00+11:00","by":"owner","event":"step_returned","adopted":true,"handover":{"branch":"step-times","head":"4f2a9c1e0b7d3a5f6c8e9d0a1b2c3d4e5f607182","plan":"Say how long each step took","pr":"celestial#462","summary":"Say how long each step took","tests_added":[]},"step":"implement"}
{"seq":7,"at":"2026-12-09T10:15:00+11:00","by":"owner","event":"moved","adopted":true,"from":"implement","to":"review"}
{"seq":8,"at":"2026-12-09T10:15:00+11:00","by":"owner","event":"step_started","adopted":true,"step":"review"}
{"seq":9,"at":"2026-12-09T10:15:00+11:00","by":"owner","event":"step_returned","adopted":true,"handover":{"findings":[],"scope_drift":"none","verdict":"changes"},"step":"review"}
{"seq":10,"at":"2026-12-09T10:15:00+11:00","by":"celestial-pr-462-review","event":"verdict","adopted":true,"head":"4f2a9c1e0b7d3a5f6c8e9d0a1b2c3d4e5f607182","note":"a running step is not tested","step":"review","verdict":"changes"}
{"seq":11,"at":"2026-12-09T10:15:00+11:00","by":"owner","event":"moved","adopted":true,"from":"review","if":"verdict=changes","rule":0,"to":"implement"}
```

- `run_created` says how the run began: `start` is `adopt`, and `adopted`
  holds the PR, its head, and what its review (`none`, `older head`,
  `changes`, `approved`) and its checks (`none`, `green`, `running`; null
  when they were not read) said.
- `by` is who ran adopt: `owner` for a person, or the product's agent. A
  `verdict` is by the reviewer whose recorded verdict it is, or `forge`
  when it is the forge's own review decision.
- Every line has the one time, the time of adoption: no step ran, so the
  run has no active time and no cost. A PR with no verdict gets lines 1 to
  7; a PR approved at its head gets the same eleven, its verdict `approved`
  and its last move the one to the step after review.
- The record is written whole, at once: a run is adopted entirely or not at
  all. What the run engine writes after it is not marked, and a mark
  anywhere else is a problem that halts the run.

`cel pipeline run show` says it of an adopted run, under its first line:
`adopted from celestial#462 at its head 4f2a9c1 (review: changes; checks:
not read): its first 11 events were written by cel pipeline adopt, and no
step ran for them`.

### Adopting twice

**A PR that has a run is left exactly as it is.** Adopt looks through the
product's runs for the PR by its repo and number - the PR a run was adopted
from, and any field of type `pr` in a run's input or in what its steps
handed over, so a run started any other way counts too, and a finished one.
It finds one, says `already a run (<id>)`, and reads nothing more of that
PR: no new run, no new event, every file of every run byte for byte as it
was. So adopting a product again is safe at any time, and picks up only the
PRs opened, marked ready or fixed since. A run record that cannot be read
could be any PR's, so while there is one nothing of that product is
adopted.

**What the lock covers.** Adopt looks through the runs once before it
reads the forge, and again for each PR just before it files that PR's run,
holding the lock every new run of the product is made under
([One lock per run](#one-lock-per-run)); it files only if the PR still has
no run. So a run made for the PR while adopt was reading its forge -
started any other way, or by a second adoption - is found then, and the PR
is said to be `already a run`, not given a second; so is a run already
there whose step handed the PR over meanwhile. The lock is held for that
one look and that one filing, never while the forge is read, so a run
started meanwhile waits for it a moment at most. It does not hold off
writes to a run already there: a step that hands the PR over after that
last look, in the instant before adopt files, is not seen.

### What adopt does not do

**Adopt reads and records, and nothing else.** It starts no agent, no
reviewer and no command; it mails nothing and files no card; it asks its
forge only to read, so the PR is not commented on, marked, merged or
closed; nothing is landed. The run it leaves is an ordinary one, and the
run engine's next pass ([Moving runs](#moving-runs)) takes it on as it does
any other, by where it is:

| The adopted run is | The run engine's next pass |
|---|---|
| at the review step, not started (or a step before it) | Starts that step by its kind ([Running steps](#running-steps)): its agent is given its step key and mailed its task, with `pr`, `head` and whatever else it takes from the adopted steps' handovers. A review step owned by a recurring job is refused by adopt's check, so the file must name a shared agent or the product's agent first ([Recurring jobs](#recurring-jobs)). |
| back at the step that makes the PR, after changes | Starts its next round as after any review that asked for changes: a one-time agent for round 2, handed what the step takes. |
| at the step after review | Starts it by its kind: a step with `when` paths is skipped or run by the PR's files, a command runs, the checkpoint makes its call. A land step runs its own command, and `cel pr land` proves the approval and the checks at the head itself; a PR whose checks are still running or have since failed makes that step fail, and the run goes to its `unmatched`, with its card. |
| at the review step, ended, with a limit or a rule to `ask`, `park` or `done` ahead | Moves it as the rule says, or parks it at the limit, with one card ([Limits park a run](#limits-park-a-run)). |

From there the run's limits, cards and halts are any run's.

**Whose PRs.** A PR is of a product when its repo is one of the product's
repos in workspace.yaml. A product's PRs are adopted by a person, or by the
product's own agent (`<product>-orch`); any other agent - another
product's, a step's one-time agent, a reviewer - is refused before any PR
is read, and nothing is written, by the rule `cel pipeline key` knows an
agent by ([Step keys](#step-keys)), with that rule's limit.

**Not read.** A feature team's own verdicts (`cel team verdict`) are not:
a team's PR lands through `cel pr land` like any other, on the plain
reviewer's verdict, which is the one adopt reads. An extra reviewer's or a
QA agent's verdict is not read either; the land step's command proves
those.

## What plugs in later

The schema already has a place for each of these; none is built here.

- **Starting runs from a triage job's ask** (P5): it is to start through
  the same function the owner's own ask and another app's task start
  through ([Starting a run from an ask](#starting-a-run-from-an-ask)); no
  triage job starts one yet.
- **Steps owned by a recurring job** (P6, the repo reviewer): a recurring
  job's agent runs on its own triggers today ([Recurring jobs](#recurring-jobs));
  a long-lived step it owns (`owner: reviewer`) is refused by validate, save,
  `run start` and adopt, naming the step and what to use instead.
- **The risk checkpoint** (P8) is a `decision: checkpoint` step; its live mode
  makes its `next` rules count.
- **Images** (P6, P7): a one-time agent step on `local-docker` starts from
  its product's image ([agent-images.md](agent-images.md#steps-start-from-it));
  on Daytona it boots the agent snapshot until images are pushed to
  providers, a script step boots the provider's base image, and `size` is
  not applied yet.

## YAML notes

- A number where text is wanted (`CARGO_BUILD_JOBS: 4`) is accepted in `env`;
  elsewhere, quote it.
- A duration is text with its unit (`3h`, `90m`, `1h30m`); a bare number is
  refused, since it has none.
- A key given twice keeps only its last value, without a word: `yq` says
  nothing about it, so validate cannot either.
