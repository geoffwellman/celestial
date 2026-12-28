# Agents talk without hijacking your keyboard

`herdr agent prompt` types into a pane, so a status report landing while you
are mid-sentence merges with your draft. Routine agent-to-agent traffic goes
through `cel inbox` instead - a JSONL mailbox per workspace, with a read
cursor per *reader* so `cel agent start core` and a monitor reading on its behalf can
both drain root's mail without stealing each other's place. Delivery is inbox-only, but
idle wake depends on runtime (the [Runtimes](runtimes.md#runtimes) table):

- **pi and omp**: the inbox extension watches mail, raises `ui.notify`, and
  injects unread items into a turn, starting one when the agent is idle.
- **Claude Code**: the global `UserPromptSubmit` hook drains mail on
  submission and the launch-time `Stop` hook continues for mail arriving
  during a turn. Only a **Rex** launch also gets a receipt-bound idle watcher
  (`claude-session.sh`), which sends a native Unix peer event, not terminal
  text, into the same conversation without submitting the owner's draft; an
  idle Claude in a Herdr pane is not woken.
- **OpenCode**: its plugin hands mail to the idle session as native input.
- **An error turn** (Claude Code, omp and Pi on the host): a turn that ends on an API error is shown as `error`, with its reason (for example `429 rate_limit` or `400 invalid_request_error`), since when, and the next try. Mail does not restart it before that try: the pauses are 10, 20, 40 and then 60 minutes from the end of the failed turn, with up to 5 minutes more that is fixed for each agent; a reset time the error names replaces the pauses, up to an hour. A reason that does not pass by itself (a 400, 401, 403, a prompt too long) is not tried on its own: core is told at once. Mail from the owner never waits for a pause; one message of his is one wake, so a turn that fails before it reads it is not started again for it. A restart into the same conversation is tried within five minutes, whatever is left of the pause; one into a new conversation carries no error. The one table is `tools/hooks/turn-errors.json`.
- **agy**: it wakes only when one of its own background tasks finishes, so its
  hooks keep `cel inbox wait` running as that task; it exits on new mail
  without reading it, and that exit is the wake. Mail waiting when a turn
  starts is attached to it.
- **codex**: no inbox hook; mail waits until the agent runs `cel inbox read`.

Mail stays unread until the agent's own hook or `cel inbox read` reads it.
Direct `herdr agent prompt` is limited to one-time launch kickoffs and the
owner's deliberate interrupts. Escalations remain inbox items, not pane
prompts.

**One name per mailbox.** A mailbox is named by the same string as the herdr
agent that reads it: `cel_alias_norm` (lowercase, `[a-z0-9_-]` only, starts
with a letter, at most 32 characters) is the single rule behind `cel agent start`,
the steward, every `cel inbox` sender, reader, counter and watcher, and an
explicit `CEL_INBOX_ME`. It is idempotent - normalising a name twice is
normalising it once - so mail to an agent's full name and mail
to its 32-character alias reach the same mailbox, even when the cut falls
right after a dash (that dash is kept: it is the alias herdr already holds).
Before this, such a name came out one character shorter the second time and
the mail sat in a phantom mailbox nobody opened. `cel inbox migrate
--workspace <w>` repairs mail already split that way. It is a dry run by
default and it does not guess: the canonical name must be a live agent or own
a worktree (a sender name or a cursor is typed by whoever runs a command, so
it can disprove a phantom but never prove a target); a legacy name with any
trace of its own is `unsafe` (two real recipients) and left alone; one with no
trace is `unverified`, because a genuine dead recipient looks exactly the same,
and is migrated only when the operator attests it with `--apply --only
<legacy-name>`. Applying keeps every message and id and each reader's unread
position, exactly once. It is journalled: the mailbox and cursors are saved
under `<inbox>/migrate-backup/` first, and if the run is killed the next send,
read or `migrate --apply` finishes it before touching the mailbox.

**Mail to `root` is for a person: `escalation`, `decision`, `blocked`.**
Status belongs in `cel fleet` and the dashboard, so nothing reports it to root
as mail; `cel inbox send root --kind status` warns and still sends.

**A blank message is refused.** `cel inbox send`, `cel talk reply` and `cel
decide ask`, `todo` and `notice` exit non-zero and say nothing was sent when the
message, or a text they require, is empty or only white space - usually a file
read before it was written.

A mailbox nobody reads is a **fault**, not silence. `cel fleet --json` carries
`mail: {to_root_unread, oldest_secs, reader}` per workspace — `reader` is the
live pane whose alias matches the mailbox, or a running `cel agent start core`, or empty —
`cel doctor` says `alpha: root has 13 unread, oldest 7h, nobody reading it`,
and the steward raises one rolled-up `blocked` item per workspace (which takes
the desktop-notification path, as an `escalation` now does too) when an
unread escalation, decision or blocker (the steward's own mail aside) is
older than `CEL_ROOT_UNREAD_SECS` (default 3600, an hour) and nobody -
matching pane or `cel agent start core` - is reading root's mailbox.

What is left gets **ranked**. `cel inbox open --for root --ranked` and the
dashboard card show the top `inbox.top_n` (3) of the
unread, then `and N more`. A decision model scores each message once against
four concrete levels (`0 informational` … `3 blocking work right now`) and
supplies *only* that level; counts, ages, ordering, the cut and the caching
are the code's. Below `triage.min_confidence` (0.6) a message keeps its kind's
default rank, so an unreachable model degrades to the old ordering rather than
losing messages.

## An agent reads only its own mail

Reading moves a mailbox's cursor, so mail one agent reads for another is gone
before its owner sees it. An agent's `cel inbox read`, `count`, `watch`,
`wait`, `open` and `resolve --all` act only on the mailbox its launch named
(`CEL_INBOX_ME` as `cel agent start` set it; root for core). Naming another,
with `--for` or by exporting a different `CEL_INBOX_ME`, is refused. An agent is
a process carrying a launch marker (`CEL_ROLE`, `CEL_ROLE_FILE`) itself, or
below an ancestor whose environment carries one or `CEL_INBOX_ME`, so
unsetting one variable changes nothing. A person's own shell keeps `--for`
anyone, and the guard refuses the agent's spellings however they are wrapped.

One exception, in the command and the guard alike: the agent that owns a
reviewer's pull request may run a plain `cel inbox count --for <reviewer>`.
Retiring a reviewer (`cel pr land`, `cel agent stop reviewer`, both run as the
product's agent) first proves its mail is all read, and a count is only a
number: it moves no cursor and shows no message. The owner is the agent named
by the reviewer's Rex receipt - role reviewer, its repo and PR - as that
repo's PR owner: the repo's declared lane, else `<product>-orch`, or the
product's agent either way - read from the workspace the counting agent's own
launch named (`CEL_WORKSPACE`), which the receipt must name too; a receipt
pointing at another workspace names no owner. `count --json` (whose items are the messages) and
every other verb stay refused, and so does every other agent.

This is a best effort against a deliberately detached process, the same
same-user boundary as the rest of the guard: an agent that sheds every
marker and detaches from its launch (a double fork, `systemd-run`) looks like
a person.

## An agent signs with its own name

Agents act on what core and the owner say, so whose name mail carries matters.
What an agent's `cel inbox send`, `notice` and `resolve` write is signed with the
mailbox its launch named, found the same way as above, and not with what the
sending shell's environment or folder suggests: a runtime's helper shell can lack
its agent's marks, and mail sent from one used to go out as `root`. `--from` and
`--by` with any other name are refused, and so are `append`'s ready-made records.
Where the launch names no mailbox, nothing is written. `cel agent send` speaks as
the owner, so an agent is refused it too. Inside a sandbox `--from` is passed
over instead: the relay stamps the agent's own name on its mail
([sandboxes.md](sandboxes.md)).

A person's shell and a service sign as they like. cel's own commands do as well,
whoever ran them - a decision's answer goes out as the person who gave it, the
steward's mail as the steward's - and mark the one `cel inbox` they start with
`CEL_SENT_BY_CEL`; the guard refuses that variable on a line an agent types. The
same best effort: an agent that gets round the guard to set it, or to start a
process with another agent's `CEL_ROLE` or `CEL_INBOX_ME` in a script of its own,
signs as it likes.

## The command is Rust

`cel inbox` runs in the Rust `cel` ([runtime.md](runtime.md)); its output and
exit statuses are the bash command's, byte for byte. The mailbox, cursor,
lock and journal formats every implementation follows are written down in
[mailbox-contract.md](mailbox-contract.md) (mailbox protocol version 1), and
`tests/inbox-conformance.test.sh` holds the Rust command to fixtures the bash
command wrote, and to the last bash mailbox helpers (pinned at the commit
before they were deleted): the same records and cursors, and no mail lost or
doubled while both write at once. No bash mailbox code is left: a bash
library mails, looks and files through `cmd_inbox` (lib/rt.sh), the Rust
command in a child.

- **`cel decide` defer, recommendation, several at once** (the owner's own
  verbs; an agent is refused, as for answer). `cel decide defer <id>...
  --until <when> [--why <text>]` puts a card off: `later` (3 hours),
  `tomorrow` (09:00 next day, box time), `next-week` (Monday 09:00), an ISO
  time, or `landed:<repo>#<n>` (back when that PR lands - the one event the
  steward can check cheaply and honestly; an undeclared repo, an unreadable
  PR or one already landed or closed is refused at defer time). A deferred
  card leaves `cel decide list` (`--deferred` lists it with when it returns);
  its asker is mailed on defer and on return. The steward's tick runs `cel
  decide return-due`, and `cel decide return <id>... [--why <text>]` brings
  one back now (who may is who may defer; the asker is told who did it); a returned card is new: `age_secs` and its order run
  from the return, `asked_secs` and `ts` keep when it was first asked, and
  the text shows `0m (back; first asked 69d ago)`. It can still be answered,
  dropped or withdrawn, and the asker's re-ask keeps it deferred. `cel
  decide answer <id>... --recommended` answers with the recommended option
  (refused on a card with none). `defer`, `drop` and `answer --recommended`
  take several ids: each is its own write under the mailbox lock and its own
  line, one refusal stops no other, and the exit status is 1 if any failed.
  `cel decide answer <id> --option <n> --label <text> --if-recommended <n>` is
  the dashboard's "go with the recommendation": refused, nothing recorded,
  when a re-ask has moved the card's recommendation or its option label since
  the answerer saw them, and cel says what it recommends now.
  New record kinds `defer` and `return` only add; no field is renamed.
- **For a script that files or reads records itself** (`cel decide`, the
  risk checkpoint, `cel fleet`, the steward's bash sweeps) there are four
  more verbs, none of which moves a cursor:
  `cel inbox append --workspace <w>` files records it was handed on stdin
  (one JSON object a line, exactly as given, in one write under the mailbox
  lock); `cel inbox path` says where a mailbox file is (`--dir` the folder,
  `--json` whether the box knows the workspace); `cel inbox mail --for
  <who>…` gives each recipient's unread, count, open, oldest wait and live
  reader as one JSON line - counts, never a message; and `cel inbox open
  --fp <key>` lists the ids of every open item carrying a condition key, so
  the sender of a condition can take every copy of it down (`--from` and
  `--for` narrow it; ids, never a message; an agent may ask only about what the steward raised, `--from steward`, or what it raised itself).

- **For a script that reads mail**, `cel inbox export --workspace <w>` (or
  `--all-workspaces`, one line each prefixed `[ws]`) gives the records as they
  are kept, and nothing else opens a mailbox or a cursor file. `--if-exists`
  makes a workspace with no mailbox an empty answer instead of an error (use
  it where no mail is a normal answer); `--kind decision,resolution` keeps only
  the complete lines of those kinds, so a reader of a few kinds reads a small
  answer, and `--id <id>` only the record with that id. A mailbox that cannot be read fails the export, and a script must
  report that failure rather than read it as no mail. With
  `--all-workspaces` the other mailboxes are still given: the unreadable one
  is named on stderr and the status is 1.
- **`cel inbox watch … --parent N` is one process** with no children. It
  sleeps on inotify for the mailbox and on a pidfd for its parent, so it
  neither polls nor starts processes, and it ends the moment the parent
  does. Its lines (`INBOX <kind> from <from>: …`), its desktop notices and
  its lock under `$XDG_RUNTIME_DIR/cel-inbox-watch/` are unchanged, and an every-workspace watch now writes into that lock what it follows (see "What a watch follows" below).
- **`cel inbox count --json`** prints one object, `{state, reader,
  workspace, unread, items}`, for a hook that wants the unread records
  without moving a cursor: the reader's own unread mail (by its cursor),
  whoever asks. Claude's idle-mail checker
  (`tools/hooks/claude-idle-mail.py`) asks it once per check. Counts read a
  per-mailbox unread index under `~/.cache/cel/inbox-index/`, so a large
  mailbox is not re-parsed on every look.
- **A torn last line** (no newline yet) is a write in progress while another
  process holds the mailbox lock, and is not reported until it finishes.

**The mixed-version window.** An agent started before this release keeps its
bash watcher (`bash …/bin/cel inbox watch` with `tail` and `jq` children)
until it restarts. Reviewer retirement, run evidence, the steward's hook
check, `cel doctor` and orphan cleanup accept both shapes, and `cel doctor`
says `bash watchers still running: N`; the window has closed when that is 0.

## Mail to a name that is not a workspace

A send names its workspace with `--workspace`, or stands in one (its folder, `CEL_INBOX_WS`, or a sandbox's own). With none of those:

- **root's mail** waits in the first workspace the registry lists, the one the steward names, and core reads root in every workspace. The queued line says which.
- **anyone else's mail is refused**: nothing is queued, the status is 1, and one line on standard error asks for `--workspace <name>`. A registry with no workspace in it refuses root's mail the same way.

A name that no workspace is registered under is still queued, as it always was, and the send says so on standard error: `no workspace named 'X' is registered here: the mail waits under that name until one is`. When one registered name plainly means it, the line adds `did you mean 'Y'?`: the same name in another case, a clear prefix of at least four letters, or one or two letters off (two only for a name of eight letters or more). A name under four letters is never guessed at. Nothing is said when the registry cannot be read, or inside a sandbox.

The other verbs that file mail for a person or an agent from the command line behave as follows. `cel inbox notice` refuses a name no workspace is registered under while any workspace is registered, and files without a line when none is. `cel decide ask`, `todo` and `notice` refuse a name that is neither registered nor already holding mail; `cel inbox append`, which scripts file through, says nothing.

`cel inbox strays [--json]` lists each mailbox that no registered workspace is named by and that holds unread mail: its name, how many messages are unread, when the earliest of them was filed, and its recipients with how many each has not read. A message several recipients have not read is counted once. It reads only: no cursor moves and no message text is printed. Backups (`*.bak-*`) and archives (`*.archive.jsonl`) are not mailboxes. A mailbox that cannot be read, or that holds a line that is no record, is named with the reason, and the status is 1: its mail is not known, which is not the same as none. When no mailbox is found, the status is 0 and the answer says so.

`cel doctor` warns once for each such mailbox: its name, how many are unread, since when, its main recipients, and the command that reads it (`cel inbox read --for <who> --workspace <name>`). The warning goes once that mail is read. Doctor's exit status does not change for it, and it asks one process for all the mailboxes. A mailbox that cannot be read is named in a warning too.

Reads and upkeep that name no workspace (`cel inbox open`, `resolve`, `watch`, `prune` and the hooks' quiet look) still look at a mailbox called `default` when they stand in none; a send never does. A `default` mailbox that holds unread mail is a stray like any other.

## A mailbox that cannot be read

A watch or a wait whose mailbox cannot be read says so, once, when that has lasted a minute (`CEL_INBOX_TROUBLE_SECS`, 60 by default). A minute is above every lock and commit wait cel makes: a store's busy timeout is 30 seconds, so a writer that holds the store that long is waited for and never reported. What counts as a mailbox that cannot be read: a file or store without permission, a store that is damaged or refused, a folder where the mailbox file should be, a read that gives an error. What does not: a mailbox that is not there yet, a torn or corrupt line in a file-kept mailbox (a line a writer has not finished, or one that does not parse), and a switch or a back under the watch.

`cel inbox watch` writes one line on stdout, where its mail lines go, and goes on trying:

    cel inbox watch: the mailbox of demo cannot be read: <file>: <reason>; since <time>; it goes on trying, and if it lasts ten minutes core is told.

When the mailbox can be read again it writes `cel inbox watch: the mailbox of demo can be read again (it could not be read since <time>). What came meanwhile follows.`, before the mail that came meanwhile, which is delivered once. Nothing announced before the trouble is announced again. A watch says each workspace's trouble with its own name.

**A list of workspaces that cannot be read.** An every-workspace watch (`--all-workspaces`) that starts while the registry cannot be read (its file is missing, unreadable or torn, or `yq` is not on `PATH`) says so once, when that has lasted the same limit, naming the file and the reason:

    cel inbox watch: the list of workspaces cannot be read: <file>: <reason>; since <time>; it goes on trying, and follows every workspace once it reads.

It looks at the list again after a second, then after twice the pause each time, up to a minute, and follows every registered workspace once it reads: mail sent to any of them since the watch started is announced once, and the watch says once that the list can be read again. A list mended before the limit is not said at all. A list that cannot be read after the watch has read it changes nothing, as before: the watch keeps what it follows. A workspace named with `--workspace` is followed from the start.

**What a watch follows.** An every-workspace watch with `--parent N` writes into its lock, each time what it follows changes, a line `follows` and then one workspace a line. `cel doctor` reads that and names a running watch that follows fewer workspaces than are registered, as a failure: `inbox watch of every workspace for <who> (pid <P>) follows 1 of 2 registered workspaces; not following beta`. A lock with no `follows` line (a watch from before this record) is not judged, and nor is a watch with no `--parent`, which keeps no lock. A registry change is taken at the watch's next look, which a mail write or its own timer makes. An idle watch sleeps up to an hour (its longest sleep), so doctor does not judge a registry changed after the watch's lock within the last hour; from then on it names the watch as it would any other short one.

A wait names one mailbox and reads no list: a list that cannot be read changes nothing for it.

`cel inbox wait` ends at that point: its line is `cel inbox wait: stopped without mail for <who> in <ws> - the mailbox of <ws> cannot be read: ...`, and it exits 4, its own status (0 is mail, 3 is stopped without mail, 1 is refused or failed). It is not started again by cel. The next wait for that reader and workspace is quiet while the trouble lasts: it goes on trying without a word, and it ends when there is mail, or when the mailbox reads again, with the "can be read again" line and exit 0. That wait's record of what it said is in cel's state folder (`${XDG_STATE_HOME:-$HOME/.local/state}/cel/inbox-trouble/`), never in the inbox folder. The record names the workspace's mailbox file and store file as they were when told (inode, mode, change time; mail added to the mailbox file does not count): a repair and a new break after it are another trouble, which the next wait tells afresh after the minute. `cel inbox read` by that reader drops the record too, and so does its age, a day, so it never silences a reader for good. A cursor or archive file that is mended and breaks again, with no wait running and nothing read in between, is the one new trouble it can keep quiet, for that day at most. The minute runs on the monotonic clock; the wall clock gives only the times the words name. agy's Stop hook sees no armed waiter after exit 4 and asks the conversation to start one (lib/agy.sh).

A cursor that cannot be read is one reader's trouble, and its line names the cursor file: the reader's place in the mail is not known, so mail it has read may be told again once the file is mended. The steward looks at mailboxes, not at cursors, so core is not told of one, and the line says so.

Ten minutes: the steward tells core once, as an escalation in the root mailbox of a workspace that can be read, and takes the word back when the mailbox reads again (`CEL_STEWARD_TROUBLE_SECS`, 600 by default). If the workspace the word went through stops reading, or leaves the registry, core is told again through another that reads, once. A workspace that leaves the registry has its word taken back where its target reads, and both of the steward's records of it dropped. Its ten minutes are measured on the wall clock, which every steward process shares: a clock that jumps back ends the silence at once, and one that jumps forward tells early by at most its own size. Core reads root's mail in every workspace, so the broken mailbox is not needed for it. The steward writes nothing into a mailbox it cannot read. If no workspace can be read, the steward says so on its own output and tells nobody. `cel doctor` shows a red line for each registered workspace whose root mailbox cannot be read, naming the file and the reason, and `cel update` ends with doctor's report.

An idle watch or wait costs no more than before: while the mail is unchanged a look reads nothing, and nothing is timed while all is well.

## The store, and who holds a workspace's mail

`cel store` keeps the inbox's mailboxes, archives and cursors in SQLite, one file per workspace: `<ws>.db` in the inbox folder, beside the workspace's `<ws>.jsonl`. A workspace's mail is held by its files until core runs `cel store switch <ws>` on it, and then by its store (`<ws>.db`); mailbox-contract.md says which, and how a switch, a bring-back and a late line are finished. A script reads a workspace through `cel inbox export|cursors|workspaces|count|read` either way and never opens the file or the store itself. Switching is not done by any change to the code: on this box it is done by core, one workspace at a time. The mail inside a sandbox always stays in files: its inbox folder is the sandbox's own, `cel-agent` has no store verb there, and the verbs on the host move the host's folder alone. What the relay brings up from a sandbox is written on the host as any sender writes it, so it goes to whoever holds the workspace's mail.

- `cel store import [--from DIR] [--to DIR] [--workspace WS]... [--replace WS]...` reads the files of DIR and writes the store files into DIR-to, one workspace at a time: each workspace has its own import lock and its own transaction. A workspace with a corrupt line, or a line SQLite cannot read as JSON, is not imported and the line is named; the others are. A file that only grew since the last import gets its new lines added; any other change imports it again whole. The files are taken only while the store is a copy of them: a workspace that was changed in the store since its last import, or whose mailbox or archive file is gone while the store holds its lines, is refused. `--replace WS` says the files win for that workspace, and what only the store held of it is lost.
- `cel store verify [--from DIR] [--to DIR] [--workspace WS]...` checks the store against the files, workspace by workspace. A workspace the store is in charge of is checked against what its switch sealed: each record of before the switch must be in the store as often as the files have it, unchanged, and each cursor of the files must be in the store at a place not behind the files'; each cursor the switch sealed must still have its file and its row; and a hole the store has below a place the files have read is a record the store counts unread again, a difference. A line a writer appended to a sealed file after the seal is a difference until `cel store reconcile` takes it. The store is read at one moment for the whole comparison. What came since is not a difference: new mail, archive lines that prune moved, places that readers moved forward, resolutions; the exit status is 0, and the line says how many records of the switch are identical and how many came since. Not compared after a switch: a record prune moved to the archive since the switch (prune moves a record its recipient has read, and an unread record or open ask only once it is older than 30 days, to an agent with no live session, and verify has no roster to say that agent is back), the readers' unread and open items, the `#merged` lines of a cursor, and mail written since the switch, which no file holds to compare it with. A workspace the files hold, and one that a back has given back to the files, is checked strictly: each line, each archive, each cursor's bytes, then what each reader sees unread and what each recipient has open. A workspace that differs is named, the others are still checked, and the total says how many differ; the exit status is 1 when any does. **Read time:** cel's own readings of a closed file leave its access time alone: they open it with `O_NOATIME`, which the kernel allows the file's owner, and a verify, a look, the hourly copy and the steward's stat of the files do not move it. A file cel cannot open that way (another owner; a file system without the flag) is opened as a plain open does, and then its access time moves. So a moved access time on a closed file means somebody else opened it. What still moves it: any read by someone else (a script, `cat`), and a plain open where `O_NOATIME` is refused. Each cel read of a closed file puts its mode back at once, so the mode is the same after it; the window's two chmods do move its change time, which no reader can avoid. A write (a switch, a back, a late line) moves the modification time, as a write does; a read changes neither the mode nor the modification time.
- `cel store export [--from DIR] --to DIR [--workspace WS]...` writes the store back as files, byte for byte. A workspace whose store file cannot be read is refused and named; the others are written.
- `cel store copy [<ws>]...`, `cel store copies [<ws>]...` and `cel store restore <ws>`: see "The copy of a store" below.

`--workspace WS` may be given more than once and limits a verb to the workspaces named. A name that neither the files nor the store know is refused before anything is done, and export refuses one the store does not hold. A store file that is damaged, or that was copied or renamed by hand (its own name says another workspace), refuses that workspace alone, and the error names the file. A read of a workspace that has no store file creates nothing.

DIR defaults to this box's inbox folder for import and verify, but that folder must be named with `--from`; import into it also needs `--to`. Nothing ever makes a store file in the box's own folder, and export never writes into it. The verbs that move mail are for core and the owner: an agent is refused, and reading (verify, `cel inbox export|cursors|workspaces`) is open as the other `cel inbox` reads are. The source files are read only: nothing is created, written or renamed in their folder. The store files and their write-ahead logs are owner-only (0600).

**The files of a switched workspace are closed.** Once the store is in charge, the workspace's mailbox, archive and cursor files are closed: mode 000, so nothing can open them to read. A script that opens `<ws>.jsonl` itself gets "Permission denied". That is meant: the file holds the mail as it was at the switch, not the mail now. To read the mail, run `cel inbox export --workspace <ws>` (or `cel inbox read`), which reads the store. To take the mail back to the files, run `cel store back <ws>`: it restores the bytes and each file's mode as they were. `cel store switch` says the files are closed when it closes them. A look that finds a file of a switched workspace still open (left by a switch of an older build, or by a kill) closes it.

**The mail is two files.** What was sent last is in the store's log, `<ws>.db-wal`, until a writer moves it into `<ws>.db`, which it does once the log has grown to about 4 MB. So copy both files, or use `cel store export`; the `.db` alone can lack the newest mail. A switch and an import end with everything in the `.db`.

**The copy of a store.** Every hour the steward runs `cel store copy`, which copies each store that is in charge to `copies/<ws>.db` in the inbox folder. The copy is taken with SQLite's own backup from one moment of the store, so it has the mail that is still in the log. It is one file, and it is checked before it takes the last one's place. A store that has not changed since is not copied again: its copy's file time is set to now, so that time says when the copy was last checked against the store, not when mail last came. `cel store copies` says both, and `cel doctor` has that line for each workspace whose mail is in its store: "checked at" must be of the last two hours, "last changed at" may be as old as the mail. The line is red as soon as a copy fails, and stays so until one works (`copies/<ws>.failed` keeps why); it is red too for a store that is gone and for a switch that stopped halfway. A store that is damaged is not copied: its last good copy stays, and root is told. A switch takes the first copy, and a bring-back removes it.

**The copies of the last days.** The first copy of each day is kept for a week as well, as `copies/<date>/<ws>.db`. The hourly copy is for a damaged file. These are for mail that went missing while the store stayed whole: the next hourly copy lacks it too, and a restore refuses a store that reads whole. Nothing puts one back. To read the mail of a day, write that copy out as files in a folder of your own and look there:

```
cel store export --from ~/.local/share/cel/inbox/copies/2026-12-20 --to ~/old-mail --workspace <ws>
```

That changes nothing in the inbox, and `~/old-mail/<ws>.jsonl` holds the mail as it was; delete the folder afterwards. The next copy of a workspace removes its own that are older than a week. A store that is damaged and cannot be copied keeps the ones it has, however old. After a bring-back nothing removes them: `cel store back` says so, and they can be deleted by hand.

`cel store restore <ws>` puts that copy in the place of a store that is damaged or gone. Mail sent, and places read, after the copy are not in it; what was there is kept as `copies/<ws>.damaged-<when>.db`, where they can be looked for. Late lines in the sealed files that the copy lacks are taken again. It refuses a store that reads whole, one it cannot show to be damaged (a later cel's, another workspace's, one it may not open, a link whose target is away), and a workspace whose files are not sealed. One read that fails is not damage: the store is read again, and a disk that cannot be read is named as that. While it runs the mail is refused, never empty, and one that was stopped is finished by running it again. A watch goes on across it and tells nothing twice.

**A read does not wait for a stuck writer.** A change is written to the log, flushed to disk, and only then shown to readers. A read made in between waits for it, so that mail already on its way is not missed. If the writer is frozen, or its flush hangs, a single read (`count`, `open`, `export`, `cursors` and the rest, and so the dashboard) gives up after 2 seconds. It answers with the mail as it was before that change and says on stderr that a newer message may be on its way. `cel inbox watch` and `cel inbox wait` never settle on such an answer: they look again until they have the message. A send, and `cel inbox read`, which moves the reader's place, do wait for the writer, as they do for the files' lock.

**A full disk.** What cannot be written fails and says so, and keeps nothing of it: a send, a switch, a bring-back, a reconcile, a copy, a restore. None of them loses mail or leaves a workspace between the two, and each finishes when it is run again with room. The mail still reads: SQLite makes a 32 kB file of shared memory for the first process that opens a store, and a single read does without it when there is no room. `cel inbox watch` waits for room, and mail cannot be sent to a store meanwhile.

A store has no torn line (a row is whole or absent) and no migration journal. Its append refuses a line that is not a record; the files can still hold one, and import refuses that mailbox.
