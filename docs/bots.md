# Bots

A bot is a standing agent that is not a step of any product's pipeline: it
watches repos, products or an app's address, and does small, capped work for
the owner. (A pipeline's [recurring jobs](pipelines.md#recurring-jobs) stay as
they are: per product, inside its pipeline file.)

**Status.** Built: the config check, the permission guard, a round of a bot
(caps, memory, stop, change-only reporting), the schedule, heartbeat and event
timing, one pass over the bots (`cel bot tick`), the owner's verbs, the
housekeeper's check and the templates. Not built yet: the box's session launcher
(`CEL_BOT_SESSION_CMD`), the housekeeper's live readers, the steward calling
`cel bot tick` and `cel bot event`, and the Bots screen on the dashboard. Until
those are in, no template is on.

## Declaring a bot

One file per bot in the box's bots folder (`~/.local/share/cel/bots/<id>.yaml`,
or `$CEL_BOTS_DIR`). `cel bot validate` checks it and names each bad field.

```yaml
id: housekeeper               # the file is housekeeper.yaml
about: one line
enabled: false                # only the owner turns it on
scope: {kind: box, workspace: alpha}         # box | workspace | product (a product bot also names its product)
watches: {repos: [all]}       # repos, products, urls - at least one
run: {mode: heartbeat, every_minutes: 60}
                              # scheduled: {mode: scheduled, cron: "0 7 * * *"}
                              # triggered: {mode: triggered, on: [pr_opened, pr_updated, pr_merged, main_ci_failed, release, issue_opened, card_answered]}
may: read                     # read | propose | pr
outside: []                   # exact actions the owner allows, each <verb>:<target>
model: cheapest
cap: {per_run_usd: 0.05, per_day_usd: 0.50}
results: {to: report}         # report | backlog | card
instructions: |
  ...
```

Any bot can also be run once by hand, whatever its way of running.

## What a bot may do

Enforced by `tools/bots/guard.mjs`, which is all a session is handed:

- `read`: read the repos it watches; write its own report page or one card.
- `propose`: also add **proposed** backlog items, to its own product, through the lead's route.
- `pr`: also commit to a branch of its product's repos and open a PR from it. Writing and opening PRs are limited to the repos of the bot's own product (what the launch gives as `product_repos`), whatever it watches; with none given, a bot writes nowhere. `watches` is for reading only. The PR goes through that product's review and landing.
- No bot lands, merges, approves, ranks or edits a backlog.
- Nothing outside the box unless the owner listed that exact `verb:target` in `outside`.

## A round

A fresh session each time, with the bot's own `MEMORY.md`, billing its
workspace's account pool. Every bot names that workspace in `scope.workspace`
(a box bot too): billing is always to a workspace's own pool. The daily cap is
counted per UTC day and resets at 00:00 UTC. It stops at its per-run cap. Past its daily cap it
runs no more that day and says so once. The owner's stop holds against every
way of running, a run by hand included. A bot reports only when what it found
changed since its last report; when its findings clear, the report says
"nothing to report". A bot whose state file cannot be read does not run (and
the file is left as it is), so a damaged file never clears the owner's stop.

## Templates

`templates/bots/`: docs, research, pr-cleanup, security, live-app-tester,
content-pipeline and housekeeper. All ship off, read-only and with a small cap.
`cel bot templates` lists them.

The housekeeper runs every hour, reads every repo, and reports to one page only
when its list changes: PRs with no change for more than 2 days, branches with no
commit for more than 14 days, main CI red, and owner cards older than 2 days.

## Running

`cel bot tick` is one pass: for each bot that is on and not stopped, is a round
due? It runs the ones that are, one at a time, and two passes never overlap. The
box's steward is to call it every minute.

- **Scheduled**: at the minute its cron names, in the box's local time. A minute
  missed while the box was down is run once, up to a day late. A bot just turned on
  does not run for a minute long past.
- **Heartbeat**: `every_minutes` after the last round *ended*, never while one runs.
- **Triggered**: once for the events it waits for that have come since it last looked.
  Events are noted with `cel bot event <name> [--repo r] [--pr n]` (names as in `on:`);
  each bot sees each event once.

A session is started by the command in `CEL_BOT_SESSION_CMD`, fresh each round. It gets
`$CEL_BOT_SPEC` (the round's spec as a JSON file), `$CEL_BOT_POOL` (the workspace
account pool it bills), `$CEL_BOT_MEMORY` (its memory file) and `$CEL_BOT_SPENT_FILE` (it
appends what it has spent, in USD, a number a line). It reaches past its own folder only
through `cel bot guard <id>` (an action as JSON on stdin; exit 1 and the reason when
refused). It prints `{"report": "...", "findings": [{"id", "text"}]}` last. Past its
per-run cap it is stopped (SIGTERM, then SIGKILL after 10 seconds).

Results go where the bot declares: a report page in its folder
(`~/.local/state/cel/bots/<id>/reports/`, or `$CEL_BOTS_STATE_DIR`), proposed items mailed
to the product's lead, or one owner to-do card.

## The owner's verbs

`cel bot enable <id>`, `disable <id>`, `run <id>` (once, now) and `add <template|file>
[--id <id>]` are the owner's alone: an agent (a process under a launch's role mark) is
refused before anything is read or written. Each checks the bot first and names the bad
field; nothing is written for an invalid bot. `add` puts a copy in the bots folder, off, and
refuses one that is already there. `disable` also sets the owner's stop, which holds against
every way of running, a `run` by hand included; `enable` lifts it. (`cel bots` works too.)
