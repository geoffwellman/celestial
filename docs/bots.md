# Bots

A bot is a standing agent that is not a step of any product's pipeline: it
watches repos, products or an app's address, and does small, capped work for
the owner. (A pipeline's [recurring jobs](pipelines.md#recurring-jobs) stay as
they are: per product, inside its pipeline file.)

**Status.** All templates ship off. The owner enables individual declarations;
installation and the steward never enable one. Set `scope.workspace` to the
actual workspace to bill before enabling a copied template. A session requires
gateway pools to be applied on the box.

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

The session requests actions from a broker that checks `tools/bots/guard.mjs`.
`cel bot guard <id>` checks a JSON action for diagnosis only. It never performs
an action and cannot grant write access without the broker's product lookup.

- `read`: read the repos it watches; write its own report page or one card.
- `propose`: also add **proposed** backlog items, to its own product, through the lead's route.
- `pr`: also commit to a branch of its product's repos and open a PR from it. Writing and opening PRs are limited to the repos of the bot's own product (what the launch gives as `product_repos`), whatever it watches; with none given, a bot writes nowhere. `watches` is for reading only. The PR goes through that product's review and landing.
- No bot lands, merges, approves, ranks or edits a backlog.
- Nothing outside the box unless the owner listed that exact `verb:target` in `outside`.

**Whose name a bot's work is under.** A bot has no forge account of its own, by design: its commit
is pushed with the box's own git, and its PR is opened with `cel pr open` as the workspace's own
forge identity - so the PR's author is the owner's account (the commit's author says `bot <id>`, and
the PR's title and body name the bot). That is why a bot's PR goes through the same review as any
other and never lands itself.

**The paths a bot may not write.** `.git` (anywhere in a path), `.github/`, `.forgejo/`, `.gitea/`,
`.gitmodules` and `.gitattributes` are refused by name, matched as ASCII without regard to case.
A Unicode, HFS+ or NTFS lookalike of `.git` (a zero-width character inside it, a trailing dot or
space, `git~1`) is not in that list: git itself refuses it, because the broker makes every commit
in a scratch repository with `core.protectHFS` and `core.protectNTFS` on.

## A round

A fresh session each time, with the bot's own `MEMORY.md`, billing its
workspace's account pool. Every bot names that workspace in `scope.workspace`
(a box bot too): billing is always to a workspace's own pool. The daily cap is
counted per local calendar day on the box and resets at local midnight. It stops
at its per-run cap. Past its daily cap it
runs no more that day and says so once. The owner's stop holds against every
way of running, a run by hand included. A bot reports only when what it found
changed since its last report; when its findings clear, the report says
"nothing to report". A bot whose state file cannot be read does not run (and
the file is left as it is), so a damaged file never clears the owner's stop.

## Templates

`templates/bots/`: docs, research, pr-cleanup, security, live-app-tester,
content-pipeline and housekeeper. All ship off, read-only and with a small cap.
`cel bot templates` lists them, and the Bots page lists each one not yet added beside the declared bots (see below).

The housekeeper runs every hour, reads every repo, and reports to one page only
when its list changes: PRs with no change for more than 2 days, branches with no
commit for more than 14 days, main CI red, and owner cards older than 2 days.

## Running

`cel bot tick` is one pass: for each bot that is on and not stopped, is a round
due? It runs the ones that are, one at a time, and two passes never overlap.
Manual runs and the steward share a lock per bot, released even on exit.
`cel steward --install` (and `cel update`, beside an installed steward) runs it every
minute on a timer of its own, `cel-steward-bots.timer` - apart from the steward's tick,
so a long round never holds a tick back. Three failed passes in a row file one notice.

- **Scheduled**: at the minute its cron names, in the box's local time. A minute
  missed while the box was down is run once, up to a day late. A bot just turned on
  does not run for a minute long past.
- **Heartbeat**: `every_minutes` after the last round *ended*, never while one runs.
- **Triggered**: once for the events it waits for that have come since it last looked.
  For example, `cel bot event pr_updated --workspace alpha --repo widget --pr 4 --product bundle`.
  PR events require a workspace, repo and number. Product bots match only events
  naming their product. Each bot sees its own batch of matching events.
  `pr_opened`, `pr_updated` and `pr_merged` are noted by
  the box itself, before each pass (`tools/bots/prwatch.mjs`): for the repos an enabled bot
  waiting for them watches, it asks the forge which PRs changed in the last two days (`cel pr
  list`) and notes each transition once - a PR opened (or reopened), its head moved, or merged.
  A repo's first look notes nothing (it records every open PR, so a later push to one is noted);
  with no bot waiting, the forge is not asked. A merged or closed PR is remembered for 30 days
  after it was last listed, so a comment on it later notes nothing; a PR first seen after the
  fact (merged weeks ago and touched today) notes nothing either. A look reads up to 1000 PRs
  changed in its window; a repo with more says so, and a transition past them may not be noted.
  A PR reopened more than 30 days after it was last seen closed is not noted as opened.

The round reserves the lower of the per-run cap and remaining daily budget
before starting a fresh session, then accounts for the gateway's measured
spend even if reporting fails. A crash or an unreadable final meter leaves
the reservation charged rather than making that money available twice. A
missing gateway adapter fails the round; there is no shell-command fallback.
See the [round and broker contract](bots-contract.md) for the integration.

Results go where the bot declares: a report page in its folder
(`~/.local/state/cel/bots/<id>/reports/`, or `$CEL_BOTS_STATE_DIR`), proposed items mailed
to the product's lead, or one owner to-do card.

## The owner's verbs

`cel bot enable <id>`, `disable <id>`, `run <id>` (once, now) and `add <template|file>
[--id <id>]` are the owner's alone: an agent (a process under a launch's role mark) is
refused before anything is read or written. Each checks the bot first and names the bad
field; nothing is written for an invalid bot. `add` puts a copy in the bots folder, off, and
refuses one that is already there. A bare template name is always the shipped template, even
where a folder of that name sits in the working directory; a path is a file. `disable` also
sets the owner's stop, which holds against every way of running, a `run` by hand included;
`enable` lifts it. `cel bot set-workspace <id> <ws>` changes the one workspace a bot belongs to (the bot's `scope.workspace`):
the name must be one the registry names, the file's other lines, comments included, stay byte for byte, the new file is checked
as a bot before anything is written, and a run in progress refuses the change until it ends. A bot that is on stays on, and
its next run bills the new workspace; one that is off stays off. (`cel bots` works too.)

## The Bots page

The dashboard shows every declared bot under Settings > Agents & models > Bots, and beneath them every shipped template
not yet added, as a row marked "Template - not added": off, with its scope, how it runs, what it may do and its caps per
run and per day, and no spend and no run. A template a bot already declares shows once, as that bot. Its one act is
**Add from template**, which runs `cel bot add <id> --workspace <ws>` (the workspace is the one the owner picks: a shipped template
names a placeholder workspace, so the add is refused without one; the workspace must be one the registry names; the id is checked against the shipped list first, and a path is never
taken from the page); the row is then the declared bot, off, and its switch is `cel bot enable`. Add does not turn the bot
on: it is two acts, as cel's two verbs are. A failed read of the templates says so on the page and never shows as none.
Each declared bot's row shows its scope, how it runs and when it next
runs in plain words (`hourly`, `hourly at :15`, `every 20 min`, `daily 02:00`, `Sunday 02:00`, `weekdays 09:00`, `monthly on the 1st 09:00`, `every 60 min`, `when a PR opens or is updated`; a cron reads in the box's local time, and anything outside those shapes reads `on a schedule`; the raw cron and event names are in the bot's Details), what it may do, its state (on, off, stopped by the owner, at its daily cap, or not
valid), its last run and outcome, today's spend against its daily cap, and its latest report on the line under its row. The
table's last column holds the switch, Run now and Details (or Add from template), each kept whole on screen, and every time
reads as the day, the short month and the 24-hour clock, `21 Dec 20:00`. A bot's own recent runs and
report texts open beneath the table. The page only reads: `cel bot list --json` for the declarations, and each bot's
folder as it stands (its state and reports), without writing anything. Its Enable, Disable and Run now are the owner's
`cel bot enable|disable|run`, through the dashboard's control: a dashboard an agent started refuses each of them, and
nothing is changed. A bot whose workspace the registry does not name says so on its row, names the workspace, and says it
cannot run or bill until one is chosen; its next run is not shown. Every declared bot's row has the workspace picker Add
uses and a **Set workspace** button, which runs `cel bot set-workspace`, through the same owner's-only door.
