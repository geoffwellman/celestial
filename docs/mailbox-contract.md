# The mailbox contract

**Mailbox protocol version 2.** Every program that reads or writes a Celestial
mailbox follows this text: the Rust `cel inbox` (crate `cel-inbox`, formats
in `cel-format`) - which bash libraries reach through `cmd_inbox`, and which
files the records `cel decide` forms itself (`cel inbox append`) - the
sandbox relay and `cel-agent` inside a sandbox. `cel version --json`
reports the version as `mailbox_protocol`. A change that an older reader
would misread is a new version; adding a field readers ignore is not.

Reader-facing behaviour is in [inbox.md](inbox.md). This page is the on-disk
format and the locking rules.

## Where a workspace's mail is kept

A workspace's mail is held either by its files (`<ws>.jsonl`, its archive and
its cursors, as protocol 1 kept them) or by its store (`<ws>.db`, in
inbox.md). One answer says which, and every program asks it on each open: the
store is in charge when `<ws>.db` says so, otherwise the files are. Where the
store holds the mail, the files are its sealed copy, and a reader of the files
sees the mail as it was at the switch, so a program must read the workspace
through `cel inbox`, never the file. A switch seals the files read-only (0444)
and then, once the store is in charge, closes them (mode 000): nothing can open
a closed file to read, so a script that does is refused ("Permission denied").

`cel store switch <ws>` moves a workspace to the store, `cel store back <ws>`
moves it to the files, and `cel store reconcile <ws>` takes a line a writer
appended to a sealed file after the seal, once, and closes any of its files
that is still open. Only core and the owner run them. Every interrupted step
leaves one of the two in charge, whole, and the
next run finishes it. A switch that stopped after its seal leaves the files in
charge and sealed: a second switch goes on, and a back makes them writable
again. That holds when the machine stops too, not only the
process: the files and their folder are synced before the store commits anything
about them (a length, a hash, or that they are in charge). A `<ws>.db` that is damaged, or a sealed mailbox whose
store is missing or unrecorded, is refused by name: nothing is read from the
files in its place. `cel store restore <ws>` puts the store's last copy there
("The copy of a store", inbox.md).

A writer that opened the mailbox before its seal can still append a line to
it, and the store does not hold that line until a reconcile takes it. The
steward's `stores` step looks at the sealed files each tick, and runs one when
they changed, when the store is another file, or when one of them is still open
(a kill left it at 0400, or an older build's switch left it read-only): that run
closes it. Core can run it sooner, and a back and a restore run it themselves.
A closed file is opened by a reader for a moment, with its owner's read bit
added, under a lock on the inbox folder itself (`flock` on the folder, taken for
a chmod and an open only). Every change of a mailbox, archive or cursor mode
takes that lock too. No reader keeps the read bit on for longer, `cel store
verify` included: it opens each file the same way. A verify of a switched
workspace compares the store with what the switch sealed, not with what came
since (inbox.md, `cel store verify`).
A reconcile during a back takes the line and leaves the back open: the store
stays in charge until `cel store back <ws>` finishes it.

Protocol 2 exists because a protocol-1 reader would read a switched workspace's
sealed files and show their old mail. The runtime's own window (lib/rt.sh)
refuses a runtime whose protocol differs from the checkout's, and says to run
`cel update`. `cel update --rollback` stops before a build of an older protocol
while any workspace's files are sealed, and names the `cel store back <ws>` to
run first. A rollback that goes on gives a switched workspace's closed files (its
mailbox, archive and cursors) back mode 0444, since the older build may read them
with a plain open. It does so just before the older build is in place, so that a
rollback killed there leaves nothing closed, and once more after it. A build that
closes files closes them again at its next look.

A build reads one version of the store's schema and refuses every other by
name. So a build with a later schema must also upgrade a store in use, or that
workspace's mail stops at the update:
`rust/crates/cel-store/tests/fixtures/store-v2.sql` is a store of version 2 as it
is in use, and every build must go on reading and sending with it.

## Files

All files live in one directory, the **inbox directory**:
`$CEL_INBOX_DIR`, else `${XDG_DATA_HOME:-$HOME/.local/share}/cel/inbox`.
On the host, outside this checkout's test suite (an ancestor running its
`tests/run.sh`; a variable proves nothing), `cel inbox send`, `read` and
`count` refuse a `CEL_INBOX_DIR` that is not this box's own inbox, so a
shell that kept a test's export is told, not misrouted. `send`
names the mailbox it wrote to.

| File | What it is |
|---|---|
| `<ws>.jsonl` | The mailbox of workspace `<ws>`: one JSON object per line |
| `<ws>.<recipient>.cursor` | The recipient's own read position |
| `<ws>.<recipient>.<reader>.cursor` | The position of another reader of that mailbox (a monitor reading on a recipient's behalf) |
| `<ws>.archive.jsonl` | Lines `prune` removed, appended verbatim |
| `<ws>.migrate.pending` | The journal of an unfinished `migrate --apply` |
| `<ws>.generation` | One decimal number, moved by every rewrite in place (written to `<ws>.generation.tmp`, then renamed) |
| `migrate-backup/<ws>.<epoch>/` | The mailbox and cursors as they were before a migration |

Names (`<ws>`, `<recipient>`, `<reader>`) never contain a dot. Recipients and
readers are aliases normalised by `cel_alias_norm`: lowercase `[a-z0-9_-]`,
starting with a letter, at most 32 characters, trailing dashes trimmed when
shorter than 32.

## Records

Each line is one JSON object, compact (`jq -c` form), ending in `\n`. Fields:

| Field | Type | Meaning |
|---|---|---|
| `id` | string | Fixed-width id, below |
| `ts` | string | ISO 8601 with seconds and offset (`date -Is`): `2026-12-02T10:11:12+00:00` |
| `to` | string | Recipient alias, `all` (broadcast) or `root` |
| `from` | string | Sender, as given (`--from`) or derived from the sender's cwd |
| `kind` | string | `status`, `escalation`, `decision`, `blocked`, `owner`, `update` or `resolution` |
| `message` | string | The text; may contain any character, newlines included |
| `cwd` | string | Sender's working directory (new items only) |
| `pane` | string | Sender's `HERDR_PANE_ID`, or empty (new items only) |
| `fp` | string | Condition key: present only when the sender gave one |
| `ref` | string | On `update`: the open item it repeats. On `resolution`: the item it closes |
| `by` | string | On `resolution`: who closed it |
| `route` | object | On decisions filed by `cel decide`: `{role, product, people: [ids]}` |
| `routine`, `notice` | bool, string | On decisions filed by `cel inbox notice` / `cel decide notice`: `routine: true` and the notice's kind (`landed`, `rebased`, `restart`, `session`, `spend`, `talk`, `loop`). A routine notice has no options and never counts as needing the owner |
| `todo`, `action`, `link` | bool, string, string | On decisions filed by `cel decide todo`: `todo: true` (an owner to-do - something only he can do, no choice in it), the suggested action and an https link when given. A to-do has no options; its context is what happened |
| `outcome`, `task`, `reason`, `text` | string, object, string, string | On the `resolution` of a to-do: `outcome` is `task` (with `task: {name, id?}` - `id` only from Focus Flow), `not_for_me` (with `reason` and, when given, `text`) or `done` |
| `legacy_to` | string | Set by `migrate`: the recipient name the line had before |
| `via` | string | Set by the sandbox relay on mail an agent inside a sandbox sent: `<sandbox id>/<its outbox id>`, and by core's A2A service on the mail a peer's message becomes: `a2a/<task id>/<message id>` (or `a2a/<task id>/cancel`); last on the record; a `via` is appended at most once (docs/sandboxes.md, docs/a2a.md) |

Key order as written is preserved by every rewrite. Readers ignore fields
they do not know.

* **New item:** `{id, ts, to, from, kind, message, cwd, pane}` plus `fp` when
  given.
* **Update** (a repeat of a still-open condition key, see below):
  `{id, ts, to, from, kind: "update", ref, message}`.
* **Resolution:** `{id, ts, kind: "resolution", ref, by, to, message}`.
  Resolutions are never shown by `read`, `count` or `watch`.

**Open items.** A `decision` or `blocked` item is open until a `resolution`
names its id in `ref`, however often it is read. An item of any other kind
with an `fp` is open the same way for roll-up and `resolve`, but it is not
listed by `cel inbox open`.

**Roll-up.** A send with `--fp K`, while an item from the same sender to the
same recipient with `fp == K` (not an update, not a resolution) is open,
appends an `update` whose `ref` is the newest such item. The lookup and the
append hold one mailbox lock. A read says of an update how many are new to that
reader, then the total and the day the item began: `(1 new, 54 since 15 Nov)`,
or `(2 of 5 new, ...)` when several came. `read --json` carries the same words
in `said`, which the wake text prints, and the running total in `count`.

## Ids: fixed-width `%s%N`

An id is the decimal Unix time in seconds followed by the nanoseconds as
exactly nine digits: `date +%s%N`, 19 digits until the year 2286. Because
every id has the same width, **string order is the order of the ids**: a reader
compares ids as strings, never as numbers. A writer never produces an id of
another width.

## The lock: `flock` on the mailbox file itself

* Every writer, and every `read` that moves a cursor, takes an exclusive
  `flock(2)` on the mailbox file `<ws>.jsonl` itself, opened for append
  (creating it if absent), so writers exclude each other whichever program
  they run in.
* The lock belongs to the file's **inode**. Nothing ever replaces the mailbox
  by `rename` or by unlink-and-create: a sender waiting on the lock holds the
  old inode and would append to a file nobody reads. Every rewrite (`prune`,
  `migrate`, the sandbox relay's cut of an acknowledged outbox) writes **in
  place** while holding the lock, and moves `<ws>.generation` before its
  first byte changes and again after its last (see "The unread index").
  The new value is above the old one and above the clock in nanoseconds
  (`date +%s%N`), so a generation file removed by hand never brings an old
  value back.
* Under the lock a writer appends whole lines, each with one `write` of the
  line and its `\n`.
* Lookups that decide what to write (roll-up, `resolve`, `resolve --all`,
  `prune`, `migrate`, the steward's reminder supersede and ready-clear) read
  and write under one hold of the lock.
* `cel decide` checks a question is still open and closes it under its own
  lock, `<ws>.decide.lock` in the inbox directory, taken **before** the
  mailbox lock. So `resolve`, and a send to `owner` or of kind `decision`,
  take `<ws>.decide.lock` first too, then the mailbox lock, never the other
  order.
* `read --all`, `count`, `open` and `watch` take no lock: they write nothing.

## The `migrate.pending` journal

`cel inbox migrate --apply` repairs a mailbox split by an old alias rule. It
is journalled so a run killed at any point is finished by the next lock
holder.

1. Under the lock, the mailbox and every `<ws>.*.cursor` are copied to
   `migrate-backup/<ws>.<epoch>/`.
2. The journal `<ws>.migrate.pending` is written (temp file, then rename):

   ```
   map {"<legacy>":"<canonical>",...}
   bak <absolute backup directory>
   ```

3. **The mailbox phase.** Unless the journal has a line `file-done`: the
   mailbox is restored from the backup when it differs, then every line whose
   `to` is a key of the map is rewritten with `legacy_to` set to the old `to`
   and `to` set to the canonical name (the object re-serialised compactly;
   every other line byte for byte). The rewrite goes in place from the first
   differing byte, so a `tail -F` sees growth, and truncates when the result
   is shorter. Then `file-done` is appended to the journal.
4. **The cursor phase.** For each (canonical name, reader) pair that has a
   cursor of either name, one new cursor file is written to a temp file and
   renamed over the canonical cursor (layout below, with a `#merged <legacy>`
   line for each legacy name folded in); then the legacy cursors are removed.
   A legacy name already listed as `#merged` is never folded in again.
5. The journal is removed.

**Completion rule.** Whoever takes the mailbox lock next - a send, a resolve,
a prune, a moving `read` or another `migrate --apply` - finds the journal and
runs steps 3 to 5 **before touching the mailbox**. No line is ever appended
to a half-rewritten mailbox. A look (`read --all`, `count`, `open`, `watch`)
does not finish a journal.

## Prune rewrites in place

`cel inbox prune` says what it would take before it moves anything: by kind
and by name, and how much of it is unread or open. On a terminal it then asks,
with no lock held, so mail sent while the question stands is delivered at
once. On a yes it takes the lock, lists the agents again, reads the mailbox
again and moves only what was said and is still taken: a line that has become
kept meanwhile stays, and a line that was not said is not taken. With
`--apply` there is no question: one reading, under one hold, is what is moved.
With no terminal and no `--apply` it moves nothing; a dry run says the same and
writes nothing.

A line is kept, and every other line is taken:

- a line that does not parse, and a line with no recipient (`to`);
- a recipient that stays whatever the age: `all`, `root`, `owner`,
  `steward`, a name ending in `-orch` or `-lead`, and a live agent;
- a line whose time (`ts`, read as `date -Is` writes it) cannot be read;
- a line younger than 30 days, counted from its own `ts`, that its recipient
  has not read (the recipient's cursor, read by the rule under "Cursors"; no
  cursor, or one that cannot be read, is unread), or that is an open ask: a
  `decision` or `blocked` line that no `resolution` names in `ref`, which is
  what `cel inbox open` lists;
- a line linked to a kept line, either way: a line whose `ref`, `answer_id` or
  `reasked_from` is the `id` of a kept line (a resolution stays while the item
  it closes stays, and an item is never open again because its resolution
  went), and a line that a kept line's `ref`, `answer_id` or `reasked_from`
  names (an old ask that a young update answers stays with it). This is
  followed until nothing changes. A relayed line's double is not followed by
  its `via`: a relay that stops between writing a line and marking it, with a
  prune of exactly that line in between, delivers it twice.

Every other line is appended verbatim to `<ws>.archive.jsonl`, and the kept
lines are written back over the mailbox **in place** (same inode), under that
same hold: the archive first, then the rewrite. Rust writes the kept lines
over the start of the file and only then cuts the file to their length, so
the mailbox never looks empty to a watcher, and a crash between the two steps
leaves every kept line on disk. Lines are copied raw, never re-serialised.
Mail sent while a prune waits for the lock lands after the rewrite; mail sent
while it asks is not held back. A prune moves the mailbox's generation, which invalidates every
unread index (below).

## Cursors: mark, holes, `#merged`

A cursor file is one atomic unit, read line by line:

```
<mark>            line 1: the highest id this reader has read ("" = none)
<id>              zero or more lines: ids BELOW the mark still unread (holes)
#merged <name>    zero or more lines: legacy names already folded in
```

* A plain cursor is just the mark with **no trailing newline**. A cursor
  written by `migrate` ends each line with `\n`.
* Lines that are neither digits nor `#merged …` are ignored.
* A message is **unread** by a reader when its id is greater than the mark
  (string comparison) **or** is listed as a hole.
* Several cursors can say a message was read; it is unread only if **every**
  cursor consulted says unread. No cursor at all means everything is unread.
  `count` consults the recipient's own cursor and the caller's per-reader
  cursor.
* A moving `read` writes the cursor as one plain line: the larger of the old
  mark and the last delivered id. The mark never moves back, and every hole
  it had was delivered by that read.
* A cursor is replaced only by writing it whole (`>`) or by rename; it is
  never appended to.

## A torn line versus a corrupt line

* **Torn:** the **last** line of the mailbox has no `\n` yet. Every writer
  appends under the lock, so a torn line is a write still in progress only
  while **someone else holds the mailbox lock**. Then the Rust reader treats
  it as not yet there: it is neither delivered nor reported, and is read
  once its `\n` arrives. A watcher never emits a line before its `\n`.
* **Corrupt:** a **complete** line (ending in `\n`) that is not a JSON
  object, or a torn last line while the lock is free (or held by the reader
  itself): no writer can still finish it. Then the mail is **unknown, not
  empty**: `read` fails naming the file on stderr (`inbox: <file> is corrupt
  (<reason>) - its mail is unknown, not empty; nothing was marked read`, the
  reason being `jq -c .`'s own error for the file, or `a line is not a JSON
  object` when jq parses it), exit 1, and moves no cursor; `read --json` also
  prints `{"state":"corrupt",...,"file":"<file>",...}`; `count` prints the
  unread count before the bad line (a floor) and exits 1; `open` and
  `resolve` exit 1. Nothing repairs the file: which lines to keep is a
  person's decision.

A script that reads the whole file with `jq` itself (`cel decide`, the risk
checkpoint) sees a torn last line as unparseable while a write is in flight;
`cel inbox` waits for it as above.

Empty lines, and lines holding just `null`, are skipped by every reader.

## The watcher

`cel inbox watch [--for X] [--workspace W | --all-workspaces] [--parent N]`
prints one line per new item addressed to the reader or to `all`
(resolutions excluded), as it is appended:

```
INBOX <kind> from <from>: <message>  (cel inbox read --for <who>)
```

* `<message>` has each `\n` replaced by a space.
* With `--all-workspaces` every line is prefixed `[<ws>] `.
* It reads nothing: no cursor moves.
* For `escalation`, `decision` and `blocked` it also raises a desktop notice
  (`herdr notification show "<kind> from <from> (<ws>)" --body <first 120
  bytes>`) when `HERDR_ENV=1` and `CEL_INBOX_NOTIFY` is not `0`; a routed
  decision (`route.people`) notifies only a login whose `me:` is one of them.
  The notice runs beside the watcher in its own process group: the watcher
  keeps reading mail and answering INT/TERM (exit 130) while it runs, kills
  one still running after 20 seconds, and takes any left with it on exit.

**What a watcher announces.** Each message addressed to the reader is
announced once, in the order it was sent, whatever is sent, pruned, switched or
brought back between two looks of the watcher. A watcher keeps a place: where
the mail ended when it last read it, and the bytes of the line that ends there.
A look that still finds that line where the place says reads only what came
after it. A look that does not (a prune, a switch or a bring-back moved the
mail) takes every line that is new: sent after the watch began (its id is above
the highest id the mail held then) and not announced yet. An id the mail held
then that is above the clock, or that is no number, is not that highest id: it
is old by name, and hides nothing sent after it. A line a prune moved
to `<ws>.archive.jsonl` (or the store's archive) is taken the same way, so a
message pruned before a look is still announced. A line is never announced
before its newline is written, so no message is announced in half.

The limit: one writer takes a message's id before it takes the mailbox lock,
`lib/decide.sh` (its `date +%s%N` runs before `cel inbox append`). A message from
it can carry an id below the highest id a watch began with and still be written
after that watch began. The watch announces it from its place as any other, and
misses it only when a prune, a switch or a bring-back moved the place before the
watch looked. The Rust writer
(`cel inbox send`) takes its id under the lock, so it has no such gap.

A watch started with `--parent` begins at the start of its own process, not at
the moment it reads the mail, so a message that lands between the two is
announced once. A look that could not settle (the store was refused, or the mail
changed while it was read) is asked again within half a second, without waiting
for another change to the folder, and then at twice the interval each time, up to
half a minute.

A line a writer delivered through a file descriptor that a seal had left open
reaches the watcher when it arrives, and is announced once then, even if later
messages were announced first.

A watcher that cannot read its mail when it begins cannot tell where it was.
On the first look that can read it, it reports that it lost its place: the
watcher then announces what is still unread for its reader (`cel inbox count`
would count it), rather than nothing. Nothing is announced while the mail
cannot be read.

**An idle look reads nothing.** While a workspace's mail is unchanged, a look
asks nothing of it. A store-kept workspace's connection is held open for as
long as its watcher, and `cel inbox wait`, run: otherwise the store's log file
is removed and made again by each open, which changes what the watcher looks at
and wakes it again. `cel inbox wait` looks at a mark of its mail first: a read
of file metadata only, which opens nothing. It takes no count of unread mail
while the mark is the same as the last count of none.

**One watcher per parent and reader.** With `--parent N` it takes an
exclusive `flock` on

```
$XDG_RUNTIME_DIR/cel-inbox-watch/<who>.<N>.lock
```

(`$TMPDIR`, then `/tmp`, when `XDG_RUNTIME_DIR` is unset), waiting up to
`CEL_INBOX_WATCH_LOCK_WAIT` seconds (default 1). A second watcher that cannot
take it exits 0 without output. The watcher exits when process `N` exits.
With `--all-workspaces` the watcher writes into this lock what it follows,
each time that changes: the line `follows`, then one workspace a line. Doctor
reads it (docs/inbox.md, "What a watch follows"); a lock without that first
line is a watcher from before it, and is not judged.

**After an update.** A running watcher keeps the build it was started with. The
steward's `old_watchers` step, each tick, sends TERM to one an agent's hook
started (`--parent` names its own parent) whose program file is not the
installed build's; the hook starts another within seconds and counts the unread
mail then. A watcher with no `--parent` is left alone: nothing would start it
again. One started by hand with `--parent` naming its own shell is ended like a
hook's, and stays ended.

What a watcher does while `cel update` runs, then, is what it did before: it is a
process of its own, reads the files or the store itself, and needs neither the
checkout nor `current`. If the new build changed the store's schema and a command
of it has written one, the old watcher refuses that store and asks again at growing
intervals up to 30 seconds; the next tick ends it, and the agent's hook counts what
arrived meanwhile when it starts the new one. The hooks call `current`, which moves
in one step.

**Process shapes.** Recognisers (reviewer retirement, run evidence, the
steward's hook check, `cel doctor`, orphan cleanup) accept both while any
bash watcher may still run:

* Rust: one process, argv `<bin dir>/cel inbox watch … --parent N`, no
  children.
* bash: argv `bash <root>/bin/cel inbox watch … --parent N` with `tail`, `jq`
  (running the program whose sha256 is listed in
  `tools/reviewers/inbox-watch-programs.mjs`) and line-loop children.

## `cel inbox wait`

One waiter per reader, by an exclusive `flock` on
`$XDG_RUNTIME_DIR/cel-inbox-wait/<ws>.<who>.lock`, with a gate lock
`<…>.lock.gate` that a `--check` probe and a waiter's attempt take turns on.
`--check` exits 0 while a waiter holds the lock, 1 otherwise.

A probe can ask the lock only by taking it for a moment, so **neither a
probe nor a waiter touches the lock without holding the gate**: behind the
gate, a lock held is an armed waiter's, never a probe's. A waiter waits for
the gate as long as its holder keeps it (still ending on INT/TERM, its
parent's exit and `CEL_INBOX_WAIT_MAX`), then tries the lock once and, when
it is held, stands down: `already armed … - nothing started`. A probe waits
up to 5 seconds for the gate; one not let go by then is answered 1 (not
armed) without asking the lock.

`cel inbox wait` ends with status 4 when its mailbox cannot be read for `CEL_INBOX_TROUBLE_SECS` (60 seconds by default), with a line that says so; the next wait for the same reader and workspace is quiet while the trouble lasts and ends when the mailbox reads again (exit 0). Its record is kept in `${XDG_STATE_HOME:-~/.local/state}/cel/inbox-trouble/<ws>.<who>`, not in the inbox folder. See docs/inbox.md, "A mailbox that cannot be read".

## The unread index (Rust only)

`cel inbox count` (and `wait`, and the "elsewhere" line of an empty read)
keeps, per mailbox, a cache file
`${XDG_CACHE_HOME:-$HOME/.cache}/cel/inbox-index/<ws>.<hash of the mailbox path>.idx`
holding the mailbox's generation, device, inode, size, modification and
change times (nanoseconds), the length and hash of its last complete line,
and the byte offset, id and recipient of every record that is not a
resolution. The generation is read before the mailbox, so an index taken
before or during a rewrite in place never matches once the rewrite has
begun: whatever size the file ends at, whatever line ends it, and in
whatever clock tick (a coarse clock gives every write in one tick the same
times). A count reads only the index when the generation, inode, size and
both times match, and parses only the bytes appended since when the
generation and inode match, the size grew and the old last line is
unchanged. The times and the last line catch an edit by hand, which moves
no generation. Any other change rebuilds it. A generation file that does
not read as a number trusts no index and saves none. Every record read back
through an offset must carry the id and recipient the index named, or the
answer comes from a full scan. The index is a cache: deleting it is always
safe, and it never decides anything the mailbox itself would not.
