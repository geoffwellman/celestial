# The risk checkpoint

The risk checkpoint looks at a pull request's head and makes a **call**:

- **land**: low risk, nothing needs you;
- **ask**: a person should look before it merges;
- **block**: it should not merge as it is.

The call comes from three things, each listed with the call so it can be
explained: **hard floors** from a base map of high-risk changes, **process
signals**, and a **score**. The rules are version **r6**. Every number in
them is a starting value, not a tuned one.

## Record-only mode

For now the checkpoint only **records**. A call changes nothing:

- `cel pr land` records the call on the head it is about to merge, then
  merges **whatever the call says**. The checkpoint never refuses a land and
  never holds one up for long:
  - The whole step has a time budget, 60 seconds by default
    (`CEL_CHECKPOINT_LAND_BUDGET`). It covers the forge reads, git and the
    rules. A step that runs out is ended, the land goes on, and the record
    gets a line of kind `timeout` for that head, so nothing is silently
    dropped. The head can still be called later with `cel checkpoint record`.
  - The step runs in a session of its own. Anything it started that is still
    running when it ends, in time or not, is killed with it. The kill happens
    only while that session still has members, and never in the caller's own
    session, because a session id is a pid and pids are reused.
  - Each forge read has its own deadline, 20 seconds by default
    (`CEL_CHECKPOINT_FORGE_TIMEOUT`). A read that runs out leaves its fact
    `null`. Each git call has a 120-second deadline and never prompts for a
    password.
  - Land reads at most 2 MiB of what the rules read (`CEL_CHECKPOINT_LAND_MAX_DIFF`).
    A generated file's body is left out before that cap applies when its source
    is in the change ([below](#hard-floors)): the cap is spent on files that are
    read. Whatever is still over it is cut there and recorded as cut.
  - If no call can be made (no checkout of the repo to diff, no `python3` or
    `jq`, the forge unreachable), land prints a warning and merges as before.
- `cel checkpoint record <repo>#<n>` makes and records the call on an open PR
  that is not landing yet. The steward or a person can run it.

Recording starts the checkpoint's learning clock. Each call is then labelled
against what really happened: from its outcome where that can say, and by
you, through one question per PR, where it cannot ([Labels](#labels)). The
labels feed the [gate](#the-gate), which decides when a product's calls are
good enough to act on. Live mode, where land calls merge by themselves and
ask and block calls become decision cards, is not switched on yet.

## Commands

    cel checkpoint record widget#7          # make and record the call on #7's head
    cel checkpoint show widget#7            # every call recorded for #7, one per head
    cel checkpoint list --product shop      # the latest calls (all products without --product)
    cel checkpoint labels --product shop    # your labels on the last 90 days' calls
    cel checkpoint gate --product shop      # the gate's numbers since the last reset
    cel checkpoint replay --dry-run         # what a replay under the installed rules would find

`show`, `list`, `labels`, `gate` and `replay` take `--json`. Every command
but `record` and `show` takes `--product NAME`, and all of them take
`--workspace NAME` outside a workspace directory.

## Labels

Most PRs land by the product agent's own `cel pr land`, so what you would
have done does not exist for them. Each call is labelled instead: from what
happened, where that can say, and from you where it cannot.

1. **What happened** is worked out from the forge and git, for each call's
   head, and recorded as a line of kind `outcome` beside the call (the call
   itself is never edited):
   - landed at the head called, with no changes asked for after the call:
     **land** ("landed unchanged");
   - changes asked for after the call (a forge review, or a recorded
     `cel pr review ... changes`), or a later head landed: **ask** ("landed
     after changes");
   - closed without landing: **block** ("closed");
   - a revert of its merge on the base branch within 14 days (a commit saying
     `This reverts commit <the merge>`, or a subject that is exactly
     `Revert "<title> (#<n>)"`; a revert of that revert, a re-land, is not
     one): **block** ("reverted").

   A PR still open has no outcome yet. A landed one stays open to a revert
   for 14 days; its outcome is **final** after that, or once it is closed or
   reverted. A later line for the same call wins, so a revert within those
   14 days is recorded as a **corrective outcome**: a second `outcome` line,
   block ("reverted").
2. **An outcome labels its call, with no question.** When the outcome is
   final, the call takes the label its outcome stands for: land for a PR that
   landed unchanged, ask for one that landed after changes, block for one
   that was closed or reverted. Such a label is marked as coming from the
   outcome, not from you: its `source` is `outcome` and it has no `by`.
3. **You are asked only where the outcome cannot answer.** Two kinds of call
   need your answer:
   - a **land that was reverted** within 14 days, or **fixed by a later
     commit** (hot-fixed). It merged, but the outcome cannot say whether the
     check should have stopped it;
   - a **block or ask that merged unchanged** while a secret, personal-data,
     money or network signal tripped the check. The outcome shows the check
     was wrong about it; only you can say how.

   Apart from those, a call whose outcome is not final yet waits: a land can
   still be reverted for 14 days. Every other call is labelled from its
   outcome with no question.
4. **One question per PR, grouped per product.** Each PR that needs you gets
   its own decision (`cel decide`), filed once and kept in place under its
   product's group key, `checkpoint-labels:<product>`, so the decision list
   shows the product's questions together. A question is filed as soon as its
   outcome shows it is needed; it is not held back for a day. A PR you have
   answered or skipped is not asked again.

   Each question opens with the PR's link at the head the check judged (for a
   GitHub pull request, its files at that head), then says what changed, in a few
   plain sentences, and names each data, settings, money or deploy path it
   touches: one line for each path a sensitive signal tripped on, of the kind of its
   strongest signal (money, then deploy, data, settings), with every signal on that path
   on the same line. Then at most five more the model adds, each one a real data,
   settings, money or deploy path (tests, fakes, fixtures and screenshots are not
   touches); a model touch that names a path the check tripped on, or says only a path,
   is dropped. A model touch is one short line, "file - why" (about 100 characters): the
   file whole, and the why cut at a clause or a word that fits, never ending on a joining
   word. The explanation is whole sentences about the change, at most 900
   characters: a sentence that reads the diff itself is dropped, and a sentence
   is never cut. A sensitive path the check tripped on is always named; a
   sensitive signal with no file is named with its match and place when the
   diff shows them, and left out of the touches when it does not. The
   explanation is written by a model from the diff at that head, once per call
   and head, and kept in the record as a line of kind `explanation`. Its touches are
   worked out again from the record when the card is rendered, so a card written under
   an earlier rule shows the current one, with no new model call. A PR that
   changes UI shows its own screenshots and video: those its description links, and the image and
   video files its diff adds, linked at the head the check judged. A PR with none says so, or says
   plainly that it has none.

   A question is filed only with all of these. A call whose explanation cannot
   be made waits, and the next run asks again. If the model cannot be reached,
   or the box has no key, nothing is filed and the step says so once. The model
   is `checkpoint.explain_model` in the box config (default
   `deepseek/deepseek-v4.1-flash`), reached through the classifier's provider and
   key; its prompt is `tools/checkpoint/explain.txt`.

   What is sent, and to whom: the explanation model is OpenRouter, reached with
   the classifier's key. Each request carries the PR's title, the start of its
   description, the check's signals and up to 98 KB of the PR's diff at the
   judged head. Before it leaves the box, every span the checkpoint's secret
   rules match is redacted from the text, every added or removed line the
   scanner reads as a credential is redacted, and the contents of secret-named
   files (`.env`, `*.pem`, `*.key`, `id_*`, and the access-secrets names) are not
   sent at all. The request asks OpenRouter to deny data collection by default;
   `checkpoint.explain_data_collection` may be `allow`. The explanation step has
   its own time (`CEL_CHECKPOINT_EXPLAIN_BUDGET`, default 120 seconds), apart from
   the labelling step's 60; no model call starts with less than 20 seconds left
   (`CEL_CHECKPOINT_EXPLAIN_FLOOR`). A run makes at most five explanations, counted
   across all products and workspaces. A call whose explanation cannot be made is
   recorded with its reason and asked again after six hours, at most three
   times. Once its three tries are used, its open card says that what it changed
   could not be explained from its diff, and nothing asks again.

   Screenshots and video are shown inline only when they come from GitHub's own
   attachments or image hosts, or from the forge the PR lives on; any other
   address is a plain link and is not loaded. The image and video files a PR
   adds are always links, to the forge's own page for the file at the judged
   head: a private repo's file needs your forge login, which the dashboard
   cannot send for an image.

   The old daily "Risk check review" cards are withdrawn once, by the
   steward's first labelling run after this release, with the reason given on
   each. Calls on them are labelled from their outcomes or asked about on
   their own questions like any other call. An answer you gave to one of
   those cards before it was withdrawn still labels its calls.
5. **Your answer is the label.** Each question has four buttons, and each
   says what it teaches the check:
   - **Land - it was fine**: the check was too cautious on this PR, and a PR
     like it may merge;
   - **Ask - a person should look first**: a person should have looked at
     this PR before it merged;
   - **Block - it should not have merged**: this PR should have been stopped;
   - **Skip this PR**: nothing is learned from it, and it is not asked again.

   Your answer writes one line of kind `label` for that call: `label`, `by`
   and `via` (how you answered: dashboard, shell, Focus Flow or core), `at`,
   `note` (your answer) and `card` (the question), with `source` `owner`. The
   steward reads answers within the hour. An answer that gives no clear label
   leaves the call unlabelled, and it is asked once more on the next question.
   A later answer replaces an earlier label.

   An answer to a question from before this release still reads as it did.
   **Yes, all fine** (or **Confirm all**) gives every call the label its
   outcome stands for, and **Skip this card** (or **Leave them unlabelled**)
   labels nothing. Typed text works as before: `widget#12 block, the rest
   fine` labels #12 and confirms the others; `#12 should not be land, it is
   ask` labels #12 ask; a negated label such as `#12 isn't land` gives #12 no
   clear label.

**Unlabelled calls count for nothing**, rather than counting as matches. The
gate counts each call's latest label, so a relabel replaces the earlier one.
`cel checkpoint labels` shows, per product, the calls of the last 90 days
with what happened and their label, and what the labels came to over those
days: matches (from your answers and from outcomes), cautious misses, unsafe
misses, ask/block mix-ups, risky PRs caught and correct blocks. A call made
before the last reset is marked so: the gate no longer counts it.

The steward's labelling step runs every hour (`CEL_STEWARD_CHECKPOINT_LABELS_SECS`, default
3600), on its own timer while one is installed (`cel-steward-labels.timer`, see
[background services](background-services.md)). It has a time budget for
all workspaces together, `CEL_CHECKPOINT_LABELS_BUDGET` (default 120 seconds). Its
phases share that time fairly, each in turn, so one workspace or product cannot take
another's share:

- **Labelling** reads each workspace's outcomes in turn, each with its share of the
  labelling time (a third of the budget is kept back for the fill-in). A workspace
  whose forge never answers takes only its share, and the next workspace's outcomes
  are still read in the same run. The calls are read in three groups. First, a call
  with no outcome yet that was not tried within `CEL_CHECKPOINT_RETRY_SECS` (default
  2 hours). Then a call with a known outcome that is not final, once its last try is
  `CEL_CHECKPOINT_RECHECK_SECS` old (default 8 hours), since a revert or hot-fix only
  needs checking now and then. Last, a call with no outcome that was tried within the
  retry window. A call whose read keeps timing out is therefore tried again every
  retry window, and it never holds back a due re-check in two runs in a row. Within
  each group the least recently tried call goes first.
  A read is started only with three
  seconds left, so a try is never spent on a read that is cut off. Each forge read and
  git call gets no more than the time left; the first one that runs out of time ends
  that workspace's labelling, and the next run starts where this one stopped. The calls
  of one PR share its forge and git reads within a run. Within the time left, the
  open questions whose text has moved are worked out again after the outcomes.
- **Asks** run on the explanation budget. Each workspace gets its share of it, in
  turn, and within a workspace each product gets its fair share of what is left. The
  product that has waited longest for an explanation goes first, where "waited" is
  the time of its latest explanation (or failed one) in its own record. A product
  whose fair share is under one model call's floor still gets that floor when the
  time allows, so the product first in that order always has a chance to be explained.
  A product's cards are written after every workspace's asks, outside that budget, so one product's card writes cannot take the next product's share.
- **Fill-in** runs after all workspaces are labelled, on the fill-in slice, product
  by product in the same order of waiting. A product takes part when it has a blank
  card, or an open question whose text has moved since it was last worked out, even
  when labelling used all its time. Its blanks come first: up to five open questions
  a run (the least recently tried first) get a title, first line or location that
  could not be read when they were filed, and are updated in place. Then the open
  questions whose text has moved are worked out again, least recently tried first,
  for as long as the product's share lasts. A question the run does not reach keeps
  its old fingerprint and is first in line on the next run. A question is worked out
  at most once in a run, and one whose fingerprint has not moved is not worked out at
  all. An answered question is never touched.

A product whose open questions cannot be read is named in the log every run it
happens. When it fails on two runs in a row, the steward raises it once to root (the
owner hears it once, not on every run), and clears it when the read works again. An
unreadable decision mailbox is one such item for its whole workspace, not one for each
product. The labelling step keeps its run's counts in a folder of its own under the cel
state folder, named by its process; the next run removes the folder of any run that has
ended, so a run killed at its deadline leaves nothing behind for long. The labelling step
only reads the forge and git and writes the record and the questions: it never merges,
closes or holds a PR.

### What the question says

A question is about one PR, so it can be judged from the decision alone:

- **The title**: the PR's title. For a call recorded before this release it is
  read from the forge, one list of the repo's recently changed PRs for each repo,
  and kept as a line of kind `title`, read once, with the first line of its
  description (the explanation's prompt reads that line; the question does not
  show it). When the title cannot be read the question says so ("its title could
  not be read from the forge"), and when it is not read yet it says that too ("is
  read from the forge on a later run").
- **What changed**: the explanation, in a few plain sentences, and the paths it
  touches. While a call has no explanation, its question says "What it changed is
  explained from its diff on a later run." in that place. The first line of a PR's
  description is never shown on a question: a description that opens with a
  heading, or is cut off mid-sentence, would show clipped.
- **What the check said and what happened**: the call and its outcome, in a
  sentence, with why it is asked (a reverted or hot-fixed land, or a sensitive
  signal on a PR that merged unchanged).
- **Where each signal tripped**: each signal with its file, its line in the
  new file (a line in the old file is marked so), and the matched text. A
  secret shows its file and line, never its value. A call recorded before
  lines were kept has its locations read from its PR's diff at the head it was
  called on, the same diff and rules a new call is judged by, and each location
  is kept as a line of kind `location`, read once. A signal whose location
  cannot be read is said once, in one line ("Where each signal tripped could
  not be read from the PR's diff: this head is no longer on the forge. It is
  read again on a later run.").
- **The PR's link**, when its repo is on GitHub.
- **The four buttons**, each with what it teaches the check (above).

A title is shown as plain words, since whoever opens a PR writes it: control
and invisible characters, markdown and HTML characters (`[ ] ( ) * _ < > ! @
# | & ~`, backticks) and a URL's scheme are taken out, so it cannot draw a
link, a mention or an image on the question.

A question reads like this (the fields are the decision's `happened` text):

```
Risk check: widget#406 at c0ffee406d00

widget#406 "Settings page gets a dark scheme". The check said block.

It merged without changes.

What changed: Adds a dark colour scheme to the settings page.

It touches:
- money: src/billing/refund.ts (charging and refunds)

Where each signal tripped:
- src/billing/refund.ts line 41, matched "stripe" (charging and refunds)
- src/log.ts line 7, matched "email" (personal data in logs)

It is asked about because a sensitive signal tripped the check and it merged unchanged.
```

Its options are the four buttons above. Each question shows the PR's head as
well as its title. A question whose call has no explanation yet says so in the
place of what changed, and it is filled in on a later run.


## The gate

`cel checkpoint gate` prints, per product, the numbers that decide when its
calls are good enough to act on (factory plan 3.6). Every number counts the
labelled calls of the last 90 days, made **since the last reset**:

| Requirement | Needed |
| --- | --- |
| **Matches**: the call equals your label, from your answer or from its outcome | 50 |
| **Score-decided risky PRs caught**: labelled ask or block, no floor fired, and not called land (ask and block both keep you in the loop) | 29 |
| **Correct blocks**: called block, labelled block | 5 |
| **Unsafe misses**: called land, labelled ask or block | none |
| **Cautious misses in the last 50 labelled**: it asked or blocked, you landed | at most 5 |
| **Overlay declared**: the product's latest call was made with an overlay | yes |

**Floor-caught** risky PRs (labelled ask or block, a floor fired) are
printed beside them and never counted: a floor catches its PRs by
construction, so counting them would pass the gate without testing the
score.

**Outcome labels count toward matches only.** A label taken from an outcome
counts when the call matches it, and that is all: an outcome that is not a
match (a cautious miss, another miss, or an unsafe one) counts for nothing
and resets nothing. Risky catches, correct blocks, unsafe misses and cautious
misses come from your answers alone, because an outcome cannot show a block
was right. The record page shows the matches from your answers and from
outcomes apart.

What changes the counts:

- **An unsafe miss resets every count to 0.** Calls are taken in the order
  they were made; only calls made after the unsafe one count.
- **A cautious miss neither counts nor resets.** It shows only in the
  cautious misses of the last 50.
- **Calls older than 90 days drop out** of every count, by when the call
  was made. An unsafe miss among them resets nothing.
- **A rules change** is replayed ([below](#rules-versions-and-replay)): the
  counts carry over, or reset.
- Unlabelled calls count for nothing.
- A call line that lacks its repo, PR number or head is not a call: it is
  not counted, and neither is any label on it. An outcome other than land,
  ask or block is ignored.

The command also says what the last reset was and lists every reset of the
last 90 days, oldest first (the resets log), and lists the floors that fired
in the last 90 days. Once the record covers 90 days, **a floor that has not
fired in 90 days is reported as possibly dead**: its signal may no longer see
real changes.

These numbers are one computation, `tools/checkpoint/gate.py`. `cel
checkpoint labels`, `cel checkpoint gate`, the replay and the dashboard's
Risk checkpoint screen ([the record page](#the-record-page)) all take them
from there, so the screen and the command can never disagree.

## Rules versions and replay

The rules are versioned: `RULES` in `tools/checkpoint/checkpoint.py` holds
every case's effect and every number, with its version (**r6** now). Each call
records the version it was made under (`rules`) and every signal it saw, so
it can be made again from the record alone. Changing any value, or what a
rule reads, means a new version (r4, ...), landed by hand like any change to
the checkpoint's rules.

The versions so far:

- **r1**: the first rules.
- **r2**: three signals that r1 read in the wrong place are read in the
  right one, and one floor reads two more paths. No score, threshold or
  other signal changed.
  - `money-invoices` does not fire on a receipt whose path says it is a
    sandbox's, a run's, a delivery's or a read receipt and names no money
    ([a money document](#hard-floors)). Under r1 a change to a sandbox's
    receipt format got this floor. Every other receipt fires as under r1,
    and every path r2 matches, r1 matched too.
  - A case seen by what a change adds or removes does not read a
    machine-written file when the same change also changes a source file
    of the same build ([below](#hard-floors)). Under r1 a rebuilt, minified
    bundle, beside the source change that rebuilt it, fired `privacy-logs`:
    one of its lines held a library's logging call and, far along it, the
    word `email`. A machine-written file with no source of its build in the
    change is read in full, as under r1. Each call records what this rule
    read (`machine_written`).
  - `untested-area` knows a Rust crate's integration tests, and a test the
    change itself adds for the file's module
    ([Process signals](#process-signals)). Under r1 a change to two files of
    a crate's `src/`, which added the crate's `tests/check.rs` and the
    repository's own suite for that crate, was told no test names them.
    Each call now records what this signal read (`tested`,
    [What is recorded](#what-is-recorded)).
  - `ship-infra` also fires on a product's agent image recipe
    (`.cel/images/`) and on the setup scripts every agent image is built
    with (`docker/image-tools/`): an image's contents ship as surely as a
    Dockerfile's. This one widens a floor; it needs no approval.

  The first two lower a hard floor, which is the owner's to approve. Each is
  kept beside the rules (`NARROWED` in `tools/checkpoint/checkpoint.py`) with
  its reason and the decision that approved it.
- **r3**: a review's scope drift is a process signal. When the PR's
  reviewer says, at the head called, that the change drifted from its
  handover (`scope_drift` `scope`, `size` or `non_convergence`, read from
  the PR's run), a land call is raised to ask, the reason naming the word
  ([Process signals](#process-signals)). It never lowers a call and leaves
  every floor, point and threshold as r2 had them, so it needs no approval.
  Each call records the word (`signals.scope_drift`) and a replay reads it
  back; a call made before r3 recorded none, so a replay remakes it exactly
  as r2 or r1 made it.
- **r4**: `money-invoices` fires on financial reports and ledgers, as its
  title always said. Up to r3 it read no report at all, and a ledger only
  where a part of the path starts with the word (`ledger.rs`, not
  `general_ledger.rs` or `0042_create_ledger_entries.sql`). From r4 it also
  fires on a report or a statement at a path that names finance, on a
  financial statement by its own name, on a ledger wherever the word is in
  the path, and on a line that creates or changes a ledger table
  ([a money document](#hard-floors)). It only raises: every path r3
  matched, r4 matches, and no other floor, point or threshold changes, so
  it needs no approval. A sandbox's receipt still does not fire it, and a
  bundle beside its own app's source is not read for a ledger table, as
  for every case that reads lines.
- **r5**: `money-invoices` sees an invoice or payroll wherever the word is
  in the path. Up to r4 it saw one only where a part of the path started
  with the word (`src/invoices/`, `payroll-run.ts`), so
  `customer_invoices.ts`, `CustomerInvoices.tsx` and `staff-payroll/` went
  unseen. From r5 a path that holds `invoic` or `payroll` anywhere, in any
  case, fires ([a money document](#hard-floors)). It only raises: every
  path r4 matched, r5 matches, and nothing else changes, so it needs no
  approval. Tests and documents are still not read for this case.
- **r6**: the cap does not count a generated file's body whose source is in
  the change. Up to r5 the diff was cut at its size cap in path order, and git
  lists `dist/` before `src/`: a rebuilt bundle could use up the whole cap, so
  the sources after it were never read, the bundle's lines were, and the call
  said the diff was too large to scan. From r6 the rules take the file list
  from the whole change, leave the skipped bodies out, and only then cut: the
  cap is spent on what is read. The file and code-file counts and the changed
  lines count the whole change. `unscanned` is set only when a file the rules
  read was cut. Nothing else changes; a floor that fired only from a cut inside
  a skipped bundle no longer fires.

When the installed rules are a version some labelled calls of the last 90
days were not made under, those calls are **replayed**: each is remade from
its stored signals under the installed rules and compared with your label.

- No unsafe miss: **the counts carry over**. The calls keep counting as they
  were called.
- An unsafe miss (a call you labelled ask or block that the new rules would
  have landed): **every count resets**. Only calls made after the replay count.

The result is stored beside the calls as one line of kind `replay`: the
version, the versions replayed from, each call's old call, new call, new
score, label and result, the unsafe misses, and whether the counts reset. A
call labelled later, made under the older rules, is replayed the next time
round, and so is one relabelled since its replay; a miss already found does
not reset the counts twice.

A record keeps what was seen, not the diff. So where a version changes what
a rule reads, a replay reads a call again only as far as its record can say:

- **A floor's evidence is kept** (each file and what was seen there, up to
  20 pieces), so a floor is dropped when the installed rules would take
  none of it: a path the case no longer matches, or lines read from a
  machine-written file that the record proves was the change's own output,
  by the path of a source file of the same build. An r2 call says so itself
  (`machine_written.by`: the file and its source, for the first 20 files it
  skipped; a file past those is not proven, and neither is a pair whose
  paths do not bear it out). An r1 call has to prove it from what it holds,
  and two things do: a file it lists as untested, which r1 counted a code
  file (for a bundle, one in the folder that holds its `dist`), and for a
  lockfile its manifest named in a floor's evidence. Its count of code
  files proves nothing. Neither does a file named only in a floor's
  evidence: the record does not say that was a code file, since your
  overlay or the repository's rules may have called it a test. Where a
  record proves nothing, the floor stays: r2 would have read the file. A
  floor with any piece these rules still take stays. So does a path your
  overlay named, a literal secret wherever it was written, and a floor with
  20 pieces, since there may have been more.
- **What `untested-area` read is kept, from r2 on** (`tested`: each changed
  file some test cleared, with every ground that held, up to 20 files). A
  replay under rules that count fewer grounds (`tested_by` in `RULES`)
  decides the signal again from it: a call that was land only because the
  change added a test to its module's suite becomes ask under rules that do
  not count that. Where the call cleared more files than the 20 it lists,
  such a replay keeps the signal: nothing says the rest still have a test.
- **What a record does not keep stays as it was recorded**: a path the
  older rules did not match and the installed ones do, the lines behind a
  `+15` case, the lines of a machine-written file an r2 call did not read,
  and, in an r1 call, the tests behind `untested-area` (it keeps the names
  of up to five untested files and nothing else).
- **A call whose lists of files cannot be read is not replayed**: a floor's
  evidence, `tested` or `machine_written` with an entry that names no file.
  The replay lists it as `unreplayable`, as it does a call that keeps no
  signals, and goes on with the rest.

For r2 that means a replay of r1 calls shows `money-invoices` no longer
firing on a sandbox's, a run's, a delivery's or a read receipt, and a
content floor such as `privacy-logs` no longer firing from a built file
where the record lists a source file of the same build as untested. It
cannot show `untested-area` no longer firing: an r1 call that was ask for
that signal alone is replayed as ask, though r2 might have called it land,
so a replay of r1 calls cannot find an unsafe miss that comes from that
change.

For r4 and r5 it means a replay remakes every older call as it was made:
the record keeps no path that no floor matched and no line, so it cannot
show a report, a ledger, an invoice or payroll the newer rules would now
see. Both only raise a floor, so neither can make an unsafe miss; what
they newly catch shows on the calls made under them.

For r6 it means a replay cannot show what changed in what the rules read. The
counts a call was made with are the ones its record keeps: a call made under
r5 counted the cut text, and a replay does not read the diff again. A replay
shows an r6 skip only where the record proves it (`machine_written`). The
change itself shows on the calls made under r6.

A replay is triggered two ways:

- **On the next labelling step.** The steward's hourly step replays every
  product that has calls due, right after reading your answers, so an update
  that installs new rules is replayed within the hour.
- **`cel checkpoint replay`**, at once. With `--dry-run` it shows what a
  replay under the installed rules would find and records nothing; run from
  a checkout carrying proposed rules, that is the replay before they are
  adopted.

`cel checkpoint gate` says when a replay is due and lists the replays so far.
Nothing in either merges, lands or changes a PR.

## The record page

The dashboard's **Risk checkpoint** screen reads
`/api/v2/checkpoint?ws=<workspace or all>`, read only. Its shape is
[`checkpoint-feed.schema.json`](checkpoint-feed.schema.json), a JSON Schema
with every field described. This first answer is the same size however many
calls a record holds:

- `products`: one object per product, with the figures of **`cel checkpoint
  gate --json`'s object for it**, field for field and number for number: the
  calls of the last 90 days, labelled and unlabelled (`unlabelled` is every
  call not counted yet: `no_label` with no label, and `outcome_misses` whose
  outcome is not a match and waits for your answer), the gate's numbers
  since the last reset (`gate`) and what it needs (`needs`), what the labels
  came to in 90 days (`window`), the 3x3 table of calls against your labels
  (`table[call][label]`) and the last reset (`reset`). The page adds the
  workspace (`ws`), the latest call's time (`last_call`) and its mode
  (`mode`), how many calls are older than 90 days (`older_calls`), how many
  rows each filter of the list has (`counts`) and how many resets, replays
  and calls due a replay there are (`log`). A record that cannot be read, or
  counted, is `{ws, product, unavailable: true}` and named in `unavailable`:
  its progress is unknown, never zero.
- `calls`: the newest 100 rows of the product called most recently
  (`first`), as the list draws them: the PR, its head, the call, its score
  and its result.

The rest is read when the page needs it:

- `/api/v2/checkpoint/calls?ws&product=<ws>/<product>&filter&n`: the newest
  `n` rows of a product under a filter (`all`, `misses`, `careful` for ask
  and block, `unlabelled`, `likely` for an outcome that is not a match), and
  how many it has. Every row of the last 90
  days is there; older calls count for nothing and are not sent (`cel
  checkpoint show` and `list` still read them).
- `/api/v2/checkpoint/call?ws&product&id`, or `?ws&pr=<repo>#<n>` for a pull
  request's newest call: one call whole, with its place in the list. It is
  the command's row for that call (its result, class and whether the gate
  counts it, your label and note, what happened), with who made the call
  (`made`) and its evidence (`evidence`: the floors with what each saw, the
  points, the process signals, the reasons, the gates and every raw signal,
  as recorded). A row of kind `timeout` is a land step of the last 90 days
  that ran out of time on a head never called.
- `/api/v2/checkpoint/cards?ws`: for each open risk card, what it draws of
  the call it asks about.
- `/api/v2/checkpoint/record?ws&product`: the product's whole object, with
  the resets log (`resets`), the floors, every replay with the calls it
  called differently (`replays`) and the calls due one (`replay_due`). The
  page reads it when it is scrolled to the resets.

All of them are cut (`tools/dash/risk.mjs`) from one `gate.py page`, run once
for every record and kept for a minute while no record changes; the dashboard
counts no label and parses no record itself.

## What is judged

- **The diff** between the base branch's merge base and the PR's head. The
  head is fetched from the forge (`refs/pull/<n>/head`, which GitHub and
  Forgejo both serve) into the workspace's own checkout of the repo
  (`<ws>/repos/<repo>`). It is never read from the agent's worktree. If the
  forge's head is not the head the PR reports, no call is made.
- **The repo's own rules**: `.cel/checkpoint/rules.json`, read **from the base
  branch's tip**, never from the head being judged. A PR cannot add, loosen or
  remove the rules it is judged by. A PR that edits them is itself a block
  (below).
- **The product's overlay**: `checkpoint:` under the product in
  `workspace.yaml` **as committed**, read from the workspace repo's `HEAD`.
  An uncommitted edit counts for nothing, and neither does a box's
  `workspace.local.yaml`. A workspace with no git is read from its file.
- **Facts from the forge**: whose PR it is, its checks and approvals at this
  head, a QA agent's verdict, review rounds, and failed CI runs on the branch.
  These follow the same rules `cel pr land` uses.
- **The PR's run**, when it has one ([pipelines.md](pipelines.md#review-and-qa-in-a-run),
  `cel pipeline verdicts`): a QA step's outcome at this head, and the
  review's `scope_drift` at this head. A QA step that returned `fail` at
  the head called is QA failing it: the `qa-fail` block floor below, as a
  QA agent's `changes` is. The scope drift is the `scope-drift` process
  signal below, recorded with the call's signals (`signals.scope_drift`),
  and the call names the PR's runs
  (`runs`). A verdict in the run for another head counts for nothing, and
  a PR with no run - or whose runs cannot be read - is judged exactly as
  before, its `runs` and `signals.scope_drift` null.

Inline suppression comments are **ignored**: `gitleaks:allow`, `nosec`,
`noqa`, `pragma: allowlist secret`, `cel-checkpoint: ignore` and the like. A
line that carries one is scanned like any other. The comments a change adds
are listed in its record as evidence.

## The overlay and the repo's rules

Both have the same shape, and both only **add** to the base map. Nothing in
either can lower or remove a built-in floor.

```yaml
products:
  - name: shop
    repos: [shop-web]
    checkpoint:
      sensitive: [src/payroll/**]        # the product's own high-risk paths
      cases:                             # paths that are a base-map case
        money-charge: [src/wallet/**]
        contract-clients: [api/mobile/**]
      partners: [api.partner.example]    # outbound hosts that are partners
      personal_fields: [loyalty_number]  # fields that are personal data
      tests: [checks/**]                 # where tests live, if not tests/
      ui: [web/templates/**]             # UI paths beyond the usual extensions
```

`.cel/checkpoint/rules.json` in a repo takes the same keys as JSON. A product
with no overlay is recorded as having none. Such a product can never leave
record-only, because its own sensitive areas are unknown.

## Hard floors

A floor sets the lowest call a change can get. The highest floor wins. The
score can raise a call above its floors but never lower one below them.

| Group | Case (`case` in the record) | Floor | Seen by |
| --- | --- | --- | --- |
| Money | `money-charge`: charging, refunds, payouts, credits | ask | billing/payment paths; payment SDK names in added code |
| Money | `money-pricing`: prices, tax, discounts, plan limits | ask | pricing, plan, tax paths |
| Money | `money-invoices`: invoices, receipts, ledgers, financial reports | ask | invoice, ledger, payroll, receipt and financial report paths; a line that creates or changes a ledger table; not a receipt of something that is not money (below) |
| Money | `money-checkout`: checkout, sign-up, upgrade flows | +15 | checkout, sign-up, upgrade paths |
| Money | `money-per-call`: anything that spends per call | +15 | paid API hosts and SDKs in added code |
| Data | `data-destructive`: drop, rename, retype | ask | SQL and migration helpers (`DROP`, `RENAME`, `ALTER ... TYPE`, `dropColumn` ...) |
| Data | `data-bulk`: bulk updates and deletes, one-off scripts | ask | `DELETE`/`UPDATE` without `WHERE`; a new file under `scripts/` |
| Data | `data-retention`: retention, purge, anonymisation | ask | paths |
| Data | `data-backup`: backup and restore configuration | ask (T0) | backup, restore, snapshot paths; Litestream, bucket lifecycle |
| Messages | `msg-send`: email, SMS, push | ask | messaging SDKs in added code |
| Messages | `msg-wording`: transactional message wording | +15 | email and message template paths |
| Messages | `msg-webhooks`: data sent to partners | ask | a partner host from the overlay in added code |
| Messages | `msg-public`: public URLs and redirects | +15 | redirects, sitemap, robots.txt |
| Access | `access-auth`: login, sessions, passwords, SSO | ask | auth paths; auth libraries in added code |
| Access | `access-permissions`: roles, permissions, tenants | ask | permission, RBAC, tenant paths |
| Access | `access-secrets`: secrets, keys, CORS, network rules | ask (T0) | env files, CORS/CSP, firewall config |
| Access | `access-secret-literal`: a literal secret in the diff | **block** | the same secret rules as the publication hygiene scan; the record keeps only the kind of secret, never its value |
| Access | `access-deps`: new dependency or major upgrade | +15 | manifests (package.json, Cargo.toml, go.mod, requirements, pyproject, Gemfile) |
| Privacy | `privacy-new-data`: a new kind of personal data | ask (T0) | personal-data fields in schemas and migrations; the overlay's `personal_fields` |
| Privacy | `privacy-logs`: personal data in logs, analytics, prompts | ask | a logging or tracking call naming a personal field |
| Privacy | `privacy-terms`: terms, consent, regulated wording | ask (T0) | legal, terms, privacy, consent paths (documents too) |
| Privacy | `privacy-exports`: exports to third parties | ask | export paths |
| Contracts | `contract-api`: public API shape, webhook payloads | ask | OpenAPI, protobuf, GraphQL, webhook paths |
| Contracts | `contract-clients`: released mobile or desktop clients | ask | the overlay's `cases.contract-clients` |
| Contracts | `contract-analytics`: removing or changing an event | +15 | tracking plans; a removed `track(...)` call |
| Shipping | `ship-rules`: the checkpoint's rules, agent rules, roles | **block** | `AGENTS.md`/`CLAUDE.md`, `.cel/pipelines/`, `.cel/checkpoint/`, `core/roles/`, CODEOWNERS and rulesets, the checkpoint's own code |
| Shipping | `ship-tests`: tests removed, skipped or weakened | ask | the test scanner (below) |
| Shipping | `ship-infra`: CI, deploy, infrastructure | ask | workflows, Dockerfiles, compose, `wrangler.*`, Terraform, systemd units, setup scripts, agent image recipes (`.cel/images/`) and the setup scripts every agent image is built with (`docker/image-tools/`) |
| Shipping | `ship-flags`: flag defaults, schedules, rate limits | +15 | flag, cron and rate-limit paths |
| Shipping | `ui-no-qa`: UI paths changed, no QA pass | ask | UI files with no QA agent approval at the head, and no ok QA recording of the head (`cel qa record`; its status in `${XDG_STATE_HOME:-~/.local/state}/cel/qa-record/`, written by the recorder alone, docs in `lib/qa-record.sh`); a failed recording does not answer it |
| Shipping | `unscanned`: the diff is too large to scan whole | ask | what the rules read is over 2 MiB on the land path (`CEL_CHECKPOINT_LAND_MAX_DIFF`), or 16 MiB for `cel checkpoint record` (`CEL_CHECKPOINT_MAX_DIFF`), and a file they read was cut; a generated body left out for its source does not count |

Test files are not read for content cases (the test scanner reads them), and
documentation files only for the cases that live in documents (`ship-rules`,
`privacy-terms`, `msg-wording`).

**A money document** (`money-invoices`) is one of these:

- **An invoice or payroll**: a path that holds `invoic` or `payroll`
  anywhere, in any case (`src/invoices/list.ts`, `customer_invoices.ts`,
  `CustomerInvoices.tsx`, `invoicer.rb`, `staff-payroll/run.py`), from r5.
  Up to r4, only where a part of the path started with the word. No word
  in code holds either but an invoice's or payroll's.

The rest go by whole words of the path (between `/`, `.`, `_` and `-`),
singular or plural:

- **A ledger**, wherever the word is in the path (`src/spend/ledger.rs`,
  `gl/general_ledger.rs`, `db/migrations/0042_create_ledger_entries.sql`),
  from r4. And from r4 **a line that creates or changes a ledger table**: a
  table whose name holds `ledger`, in SQL (`CREATE TABLE`, `ALTER TABLE`)
  or by a migration helper (`create_table`, `createTable`, `alter_table`,
  `alterTable`, `change_table`): `CREATE TABLE IF NOT EXISTS
  general_ledger (`, `create_table :ledger_lines`. A migration is often
  named for nothing in it (`0007_init.sql`, a generated name), so its path
  alone cannot say. Like every case seen by lines, this reads no test, no
  document, and no machine-written file beside its build's source (below).
- **A financial report**, from r4: a report or a statement (`report`,
  `reporting`, `statement`) at a path that also names finance - `finance`,
  `financial(s)`, `accounting`, `bookkeeping`, `revenue`, `sales`,
  `expense(s)`, `tax(es)`, `billing`, `payment(s)`, `payout(s)`,
  `refund(s)`, `earnings`, `fiscal`
  or `profit(s)` (`src/finance/reports/quarterly.ts`, `src/sales-report.ts`,
  `billing/statements/export.ts`) - or a financial statement by its own
  name: `financials`, `balance sheet`, `profit and loss`, `pnl`, `cash
  flow`, `trial balance`, `bank statement` or `account statement`, written
  with `-`, `_` or nothing between the words (`lib/balance_sheet.rb`).
  These finance words are fewer than the money words below on purpose:
  there a word only stops a receipt being left out, here it makes a report
  a money document, and a statement, a transaction, a store or a plan is
  as often a database's or a parser's. So a report or a statement that
  names no finance is none: a coverage report, `parser/statements/`,
  `db/transactions/statement.rs`. Your overlay names a product's own
  report paths (`cases: {money-invoices: [reports/**]}`).
- **A receipt**, as under r1, with one exception: a receipt is left out
  when its path says what it is a receipt of, that is not money, and the
  path names no money besides. The kinds, each a record that something ran
  or arrived:
  - `sandbox`: that a sandbox was made, and what became of it
    (`crates/cel-sandbox/src/receipt.rs`);
  - `run`: that a job, a pipeline or an agent ran (`src/runs/receipt.ts`);
  - `delivery`: that a message, a webhook or a file arrived
    (`services/delivery/receipts/render.go`);
  - `read`: that a message was opened (`chat/receipts/read.ts`).

The money words are `billing`, `payment(s)`, `purchase(s)`, `orders`,
`sales`, `subscription(s)`, `refund(s)`, `payout(s)`, `tax(es)`, `finance`,
`financial(s)`, `revenue`, `expense(s)`, `stripe`, `paypal`, `checkout`,
`cart(s)`, `shop(s)`, `store(s)`, `pos`,
`accounting`, `transaction(s)`, `wallet(s)`, `charge(s)`, `credit(s)`,
`pricing`, `price(s)` and `plan(s)`, each as a whole word of the path:
`payments/run/receipt.ts` and `shop/delivery/receipt.ts` fire. The list of
kinds is short on purpose, because a hard floor fires when unsure: a
receipt of a kind not listed, or at a path that says nothing
(`templates/receipt.html`, `lib/receipt_store.py`), fires. Your overlay can
add paths to this case and cannot take one away; another kind of receipt
that is not money is left out by a later rules version.

What this does not catch, from r4: a statement or a report whose path
names no finance word (`statements/export.ts` - `privacy-exports` asks
about that path anyway); a ledger table declared only as an ORM model (a
Prisma `model`, a Django model class) and not in a migration's SQL or a
helper above; and a table helper whose table name is on another line.

**A machine-written file beside its own build's source is not read for
content.** A case seen by what a change adds or removes (`privacy-logs`, a
payment SDK's name, a `DROP TABLE` ...) does not read a machine-written
file when the same change also changes a source file of the same build.
Machine-written goes by a file's name alone, never by how it looks:

- **A built file below a directory named exactly `dist`**, at any depth
  (`dist/app.js`, `web/app/dist/assets/index-1a2b.js`; not a file named
  `dist.js`, and not `dist-old/`), whose extension is one a bundler or a
  compiler writes: `.js`, `.mjs`, `.cjs`, `.css`, `.html`, `.htm`, `.map`,
  a type declaration (`.d.ts`, `.d.mts`, `.d.cts`) and the static assets
  `.svg`, `.png`, `.jpg`, `.jpeg`, `.gif`, `.webp`, `.avif`, `.ico`,
  `.woff`, `.woff2`, `.ttf`, `.eot` and `.wasm`. Anything else under a
  `dist` directory is source and is always read: `src/dist/x.py`,
  `cmd/dist/main.go`, a `.ts`, `.rs` or `.sh` file, a `.json` file. Its
  source is **a code file in the folder that holds the `dist` directory**:
  `tools/dash/app/src/App.tsx` for `tools/dash/app/dist/assets/x.js`.
- **A minified file or a source map**, wherever it is: a name ending
  `.min.js`, `.min.css`, `.js.map`, `.mjs.map`, `.cjs.map` or `.css.map`.
  Its source is a code file in the same directory or below it.
- **A lockfile**, by its exact name at any depth; no other `*.lock` file.
  Its source is **its manifest in the same directory**: `package.json` for
  `package-lock.json`, `npm-shrinkwrap.json`, `yarn.lock`,
  `pnpm-lock.yaml`, `bun.lock` and `bun.lockb`; `Cargo.toml` for
  `Cargo.lock`; `go.mod` for `go.sum`; `pyproject.toml` for `poetry.lock`
  and `uv.lock`; `Pipfile` for `Pipfile.lock`; `Gemfile` for
  `Gemfile.lock`; `composer.json` for `composer.lock`. For `Cargo.lock` a
  `Cargo.toml` below its directory counts too: a Cargo workspace keeps one
  lockfile at its root, and it moves when a member crate's manifest
  changes.

The skip holds for the cap too: a skipped body is left out of the text the
rules read before the cap is applied, so it never makes a call unscanned. Its
path still counts for every path case, and the file counts see it. The
literal-secret scan still reads a skipped body, from the whole diff, so a
secret written in one still blocks.

A code file is what the checkpoint counts as one everywhere else, and no
doc: never a test, never another machine-written file. Each machine-written
file is decided on its own, so one change can hold one app's bundle beside
its source (not read) and another app's bundle with no source change (read
in full). With no source of its build in the change every line is read, as
under r1: a bundle edited by hand beside only a doc, a bundle beside
another app's code, a vendored bundle, a lockfile changed alone or beside
an unrelated manifest. The same line in a source file fires as before, and
so it does in a `build/` directory, which often holds build scripts written
by hand. A path always counts: a UI file under `dist/` is a UI change and
`dist/billing/` is a billing path. The literal-secret scan reads every
file, since a secret is a block wherever it is written; the test scanner
and the dependency scanner read their own files as before.

What this does not catch. The rule goes by names: a file with one of those
extensions at any depth under a directory named `dist`, and any file named
`*.min.js`, `*.min.css` or a source map, is taken for machine-written
whoever wrote it. So **a line written by hand in such a file is not read
when the same change also changes a code file of the same build**: a `.js`
file written by hand under a `dist` directory, or a bundle edited by hand,
beside any code file of its app; a lockfile edited by hand beside its
manifest. Where a `dist` directory is at the root of the repository, the
folder that holds it is the whole repository, and any code file in the
change stands for it. Which source a bundle was built from is in the
build's own configuration, not in the paths, so the checkpoint cannot
narrow this further without guessing from a file's content.

**T0 cases** (`data-backup`, `access-secrets`, `privacy-new-data`,
`privacy-terms`) are ask floors. While `cel afk` is on they are marked
**decide first**: in live mode such a change waits for your decision before
any build starts. The record keeps that mode as `t0.mode`.

Three floors come from the gates rather than from the change, and only when
the gate has definitely failed at this head: `checks-red` (a check failed),
`review-changes` (the reviewer asked for changes), `qa-fail` (a QA agent
failed it, or a QA step of the PR's run returned `fail` at this head). All
three are blocks. A review or check that has not finished
yet is not a floor. It is recorded under `gates`, and `cel pr land` enforces
it as it always has.

### The test scanner

`ship-tests` fires when a change, in a test file:

- deletes the file, or renames it to a path that is not a test;
- removes test cases (`it(`, `test(`, `def test_`, `#[test]`, `func Test`,
  `test_name() {` ...);
- adds `skip`, `only`, `todo`, `xit`, `xfail`, `#[ignore]` or similar markers;
- has fewer assertions than before, with no new call to a test helper where
  they were. A helper is a function the test files define (on the base
  branch, or in the change itself) or already call there: two `expect` lines
  replaced by `expectSums(...)` are assertions moved, not lost. Any other
  call (`console.log(a)`) is not a helper, and neither is a framework
  assertion such as `expect` or `assert_eq` added in their place;
- turns an exact assertion into a looser one (`toBe` into `toBeTruthy`,
  `assert_eq` into `assert_contains` ...);
- raises a timeout, retry count or tolerance.

Test files are found by name (`tests/`, `*.test.*`, `*_test.*`, `test_*.py`
...) plus the `tests` globs of the overlay and the base branch's rules. Edits
to a run's frozen acceptance criteria are not seen yet: runs do not exist
until the pipeline work.

## The score

| Signal | Points |
| --- | --- |
| Each `+15` case above | +15, at most 30 |
| A path in the overlay's `sensitive` list that no case covers | +25 |
| Changed lines (lockfiles, generated files, snapshots left out): over 150 / 400 / 1,000 | +8 / +15 / +30 |
| More than 20 files | +5 |
| Code files changed, coverage unknown | +10 |
| Each review round after the first (forge reviews) | +5 |
| An outside author (a login `repos[].pr_authors` lists, or anyone else's) | +10 |
| A changed file reverted on the base branch in the last 30 days | +8 |

**0-19** is land, **20-59** ask, **60 and over** block.

## Process signals

Each one raises a land call to ask, whatever the area:

- `untested-area`: a changed code file with no test. A file has one on any
  of three grounds (`tested_by` in `RULES` names the ones that count: all
  three):
  - **name**: a test file names it, at the base or in the change;
  - **crate**: it is under the `src/` of a Rust crate (a directory with a
    `Cargo.toml`) that has an integration test: a `.rs` file directly in
    `<crate>/tests/`, which is cargo's own rule. `common.rs`, `mod.rs` and
    `main.rs` there, and anything in a subdirectory of `tests/`, are
    helpers and do not count. One at the base counts where it is known to
    declare a test (the checkpoint reads the base's test files; one it
    could not read is not known to). One the change adds or changes counts
    where the change adds a test in it;
  - **module**: the change itself adds a test in a test file named for
    the file's module. The module is the directory the file is in, or its
    crate. The test's name is the module's, whole or without its leading
    words, alone or followed by `-`: `tests/pipeline.test.sh` and
    `tests/pipeline-steps.test.sh` for `crates/cel-pipeline/`,
    `tests/planner.test.sh` for `tools/planner/`. A directory that only
    holds code (`src`, `lib`, `tools`, `scripts`, `crates` ...) names no
    module.

  "Adds a test" is the test scanner's own measure: the change adds more
  test declarations to the file (`it(`, `test(`, `def test_`, `#[test]`,
  `test_name() {` ...) than it removes. A file made empty, a new comment, a
  changed assertion and a renamed test add none.

  A test for another area does not count, wherever in the change it is, and
  neither does the module's own suite when the change leaves it untouched
  or adds no test to it. The name ground goes by a test file's path alone,
  as under r1. The call records what was read, as `tested`;
- `review-disagreement`: three or more rounds of changes requested;
- `gate-failed`: CI failed more than twice on the PR's branch;
- `scope-drift` (from r3): the PR's reviewer says, at this head, that the
  change drifted from its handover - `scope_drift` `scope` (out of its
  stated scope), `size` (much larger than it said) or `non_convergence`
  (rounds that do not converge), read from the PR's run
  ([What is judged](#what-is-judged)). `none`, a word given at another
  head, or a PR with no run raises nothing.

## What is recorded

One JSON line per call in `<ws>/.cel/checkpoint/<product>.jsonl`. The file is
append-only and keyed by the head. A head is called once. A later
`cel checkpoint record` or land at the same head shows that call and records
nothing new. A new push is a new head and gets its own line.

| Field | What it holds |
| --- | --- |
| `kind`, `id` | `call`, and `<repo>#<n>@<head>`. A land step that ran out of time writes a line of kind `timeout` instead, with `status: "timed out"` and `budget_seconds`; it is not a call |
| `at`, `workspace`, `product`, `repo`, `pr`, `head` | when and what was called |
| `base`, `base_sha`, `merge_base`, `author`, `title` | what the diff was taken against, whose PR it is, and its title as the forge gave it (shown on the question) |
| `mode`, `rules`, `via`, `by`, `role` | `record`, `r6`, `land` or `record`, and who made the call |
| `call`, `score`, `band` | the call, its score, and the call the score alone gives |
| `floors` | each floor: case, group, tier, `ask` or `block`, `decide_first`, and up to 20 pieces of evidence (file and what was seen) |
| `points` | each scored signal with its points and why |
| `process` | each process signal and why |
| `t0` | the T0 mode (`ask` or `decide-first`) and the T0 cases hit |
| `overlay` | whether the product has an overlay |
| `gates` | checks, approval and QA as they stood at the call (QA `changes` too when the PR's run has a QA step's `fail` at this head) |
| `runs` | the ids of the PR's runs, or null when it has none |
| `signals` | every raw signal, including suppression comments added; the ones not read yet are `null` (below) |
| `tested` | what `untested-area` read (from r2): `files`, each changed code file some test cleared as `{file, by}`, `by` listing every ground that held (`name`, `crate`, `module`), fewest grounds first, at most 20; `more`, how many cleared files are past those 20; `tests`, the test files of the change that were counted, at most 20. A file no test cleared is not here: it is in `process` |
| `machine_written` | what the machine-written rule read (from r2): `read`, how many machine-written files had no source of their build in the change and were read in full; `skipped`, how many were not read; `by`, for the first 20 of those, `{file, source}`: the file and the changed source file of the same build that stood for it |
| `reasons` | the call explained, one line each |

Not read yet, and recorded as `null` until the work that provides them lands:
coverage, CI reruns at the head, flaky tests, blocking findings fixed, the
author's owned files, the handover's assumptions and size estimate, and a
contradicted decision. `scope_drift` is read from the PR's run (null with no
run, or none there at this head); from r3 it is the `scope-drift` process
signal when it is not `none`.

Later lines in the same file, never editing a call ([Labels](#labels)):
`outcome` (what happened: `outcome`, `happened`, `final`, `evidence`,
`merged_at`, `merged_head`), `card` (a question: its decision id, `day`, and
the one call it asks about with the outcome that call had then), `label`
(`label`, `by`, `via`, `at`, `note`, `card`, and `source`: `owner` for your
answer, `outcome` for a label taken from the outcome), `answer` (that a
question's answer was read; `changed` lists the calls reverted since it, which
it did not label), `title` (a PR's title and first line, read from the forge
for a question whose call was recorded without them; one line a PR, so read
once), `location` (where a call's signals tripped, read from its diff at its
head for a question whose call kept no line for them; one line a call) and
`replay` (a rules
change replayed, [above](#rules-versions-and-replay)). Outcome
and label lines carry the call's `id`, and a later one for the same call wins. The result
(match, cautious miss, unsafe miss) is computed from the call and its label
by `tools/checkpoint/gate.py`, not stored.

Agents read the records freely, through `cel checkpoint show`, `list` and
`labels` or the file itself. Only its writers write them: `cel pr land`'s
record step, `cel checkpoint record` and the steward's labelling step. The
guard refuses an agent's edit or shell write under `<ws>/.cel/checkpoint/`, so
no agent can rewrite the call its own PR got, or its label.
