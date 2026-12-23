# What lives where

The repo is **mechanism only**. Your setup never lands in it:

| | Where | Committed? |
|---|---|---|
| The tool | `~/celestial` | public repo (this one) |
| Which workspaces exist on this box | `~/.local/share/cel/registry.yaml` | never |
| Published pages | `~/.local/share/cel/pages*` | never |
| The Rust runtime, one folder per commit ([runtime](runtime.md)) | `~/.local/share/cel/bin/<commit>/`, `bin/current` | never (built by `cel update`) |
| The runtime's cargo build cache | `~/.cache/cel/target` | never (pruned by `cel gc`) |
| Reviewers' cargo builds, one folder per repo shared by its reviewers | `~/.cache/cel/target-review-<repo>` | never; `cel gc` removes it once its repo has no open review and it is a day untouched (see below) |
| Settings files read as JSON (one entry per file and content) | `~/.cache/cel/yaml-json` | never; `cel gc` removes an entry no read has used for 7 days, and a read makes it again (see below) |
| Workspace content + overrides | `~/ws/<name>` (own private repo) | yours |
| A product's backlog under the file backend ([backlog](backlog.md)) | `<ws>/.cel/products/<p>/backlog.yaml` (open and recently done items) and `backlog.archive.yaml` (archived done items), beside its lock, log and cache | never (`.cel/` is gitignored; `cel backlog list --all --json` exports the open items, `cel backlog list --archived --json` the archive) |
| Secrets | `<ws>/env.local` (gitignored) | never |

Every setting a file can hold, its default and its reader, and the names that do
nothing or are still read: [settings](settings.md).

Workspace files always win over plane defaults: `externals.yaml` additively,
`env:`/`env.local` over your profile, workspace `skills/` scoped to that
workspace's repos only.

## Reviewers' cargo builds

Every reviewer launch sets `CARGO_TARGET_DIR` to `~/.cache/cel/target-review-<repo>`,
so a `cargo test` in a review checkout builds there, not in the checkout, and
the repo's next reviewer reuses its dependencies. Cargo would also take a
workspace crate another PR's checkout compiled there as this one's whenever
this checkout's files are older, so a reviewer's `cargo` is the plane's
`tools/reviewers/bin/cargo`, first on its PATH: it runs the real cargo through
`rt_cargo` (`lib/rt.sh`), which recompiles the workspace's own crates when
another checkout or commit built there last ([runtime](runtime.md)). The real
cargo is rustup's, `${CARGO_HOME:-~/.cargo}/bin/cargo`, which every reviewer
launch also puts on its PATH after the shim's folder, whatever PATH the
launch came with; else the next cargo on PATH; with neither, the shim says
where it looked and fails. `cel gc` removes one of these folders when all of these hold (rust/crates/cel-gc/src/caches.rs):
its repo has no open review in the reviewer registry (`~/.local/state/cel/reviewers.json`, one row per
review); nothing in it was written for a day; no cargo build holds its lock (a `.cel-checkout.lock`, or a
profile's `.cargo-lock`); and no process has a working directory, file or mapping in it. The sweep judges it
again after moving it to a private name, so a review that starts while gc looks keeps it. If the registry
cannot be read, every folder is kept and the kept line says so. A `--job` or `--shared` reviewer writes no
registry row, so a folder it shares is kept by the lock, the holds and the day, which cover it; a miss costs
a rebuild. The shared `target` (the runtime's), a `target-review`
without a repo, and `rt-src` are never removed. `cel gc --dry-run` lists each folder it would remove.

## The parsed settings cache

`~/.cache/cel/yaml-json` holds the settings files as JSON (lib/yaml.sh), one entry per file and content.
A read makes the entry it needs, and a hit records its use without starting a process: the shell reads the
entry's first byte, and the kernel sets the access time under the mount's rule (relatime, the usual mount,
updates it once a day). `cel gc` removes an entry whose access time is a week old. On a noatime mount no read
records a use, so an entry is made again once a week instead: harmless, one conversion. A pass examines at
most 5,000 entries, and its walk stops at 3 seconds (the clock starts after the folder is listed), but never
before 500 entries, so a spent budget still advances the cursor. A pass cut by time says so in its line. The
pass resumes where the last one stopped (`gc-yaml-json.cursor` in the gc state), so
successive passes cover the whole folder. A temp file a killed writer left is removed once it is a day
old. A reader whose entry is removed under it opens the entry on a descriptor, and when it is already gone,
makes it again; a moved copy of an entry a reader made again is removed, since an entry is keyed by its
content. `CEL_YAML_CACHE` moves the folder.

## Cleanup safety

GC protects every removal path with process checks. It requires a clean
attached Git HEAD and proven default-branch ancestry, or a merged PR whose
recorded head is exactly the local HEAD. A missing/broken default, unknown
discovery or newer local commit blocks removal.

The reaper uses herdr foreground-process evidence, a workspace role-file
ownership stamp and a durable observed-idle clock under
`~/.local/state/cel/gc-idle.json`. Its first observation never kills.
Working/blocked/unknown agents, root/core, manually launched processes
and unsupported ownership stamps are retained regardless of age. Cooperating
Celestial operations share lifecycle locks; unrelated manual Git/herdr changes
cannot be made transactional with external tools. Atomic state replacement
prevents partial readers, but is not a promise of power-loss durability.

## What `cel gc` keeps

`cel gc` removes a worktree only when it can show the tree is finished and
nobody is in it. Anything it cannot read counts as in use.

**Which trees.** Herdr worktrees; each solo agent's own worktrees
(`<ws>/.cel/solo/<product>/`); and every other linked worktree
`git worktree list` records for any repo a registered workspace declares. A
repo is taken by the real path of its clone, so `repos/<name>` may be a
symlink to a clone outside `~/ws`, and its worktrees may sit beside it, in
`/tmp`, or anywhere; a clone several workspaces name is swept once. Those
trees go by the solo rules: a merged or closed PR whose head is exactly the
tree's HEAD, a clean attached HEAD that has landed, no live process and no
agent. A clone is asked about as the GitHub account its workspace declares;
one registered by workspaces declaring different accounts is not asked
about, so its trees are kept. Trees under the review-checkout directory are
left to that pass.

**Kept before any other rule, in every pass:**

- `owner`: anything under `~/orca/workspaces`, compared as given and resolved.
- `follow-main owned`: a tree whose directory name starts `local-`. A
  product's follow-main loop makes one per main commit and retires them
  itself.
- `claimed`: a tree that contains the owner root, another worktree, a clone,
  a workspace or its `repos/<name>`, or the review checkouts; is a registered
  checkout; is locked in git; or (repo trees only) has a pane or agent in it -
  an unreadable pane list claims every repo tree.

After those come `symlink`, `live`, `detached` (no branch, so no PR can speak
for it), `open-pr`, `no-pr`, `unlanded`, `busy`, `unidentified` and `refused`
(git or herdr refused the plain, non-forced remove). A tree with a Rex agent
in it is never removed.

**Which process keeps a tree live.** Only this user's processes are visible.
One whose cwd is in the tree keeps it. One whose cwd cannot be read keeps
every tree, with three exceptions:

- **A zombie or dead process** (`Z`/`X`) runs nothing and keeps nothing - unless
  it is a thread-group leader whose other threads still run: a `Z` leader with
  any thread that is not `Z`/`X` is alive. A pid whose state cannot be read
  counts as alive. An exiting process loses its cwd a moment before it turns
  `Z` or leaves `/proc`, so an unreadable cwd that would keep every tree is
  read once more after 20 ms: a process that is then gone or `Z`/`X` keeps
  nothing, one whose cwd now reads keeps its own tree, and any other keeps
  every tree as before.
- **Fixed system processes:** the user's own `systemd`, `(sd-pam)`,
  `ssh-agent`, `sshd-session` and `sftp-server`, matched by exact name.
- **An own-uid `smbd`** (Samba forks one per client, running as the connecting
  user) occupies exactly the directories Samba exports: a tree inside, equal to
  or containing a share is kept, and nothing else is. The shares come from
  `testparm -s`, else `/etc/samba/smb.conf` with its includes, plus
  `net usershare` files when usershares are enabled; `[homes]` is the passwd
  home and symlinks are resolved. If they cannot all be named (a `%`-macro or
  relative path, an unparsable line, an unreadable usershare), that `smbd`
  keeps everything.

The sweep reads `/proc` once to choose, then walks it again (and reads the
shares afresh) immediately before each removal. The reviewer-checkout pass
applies the same rules to open files as well as cwds.

**Stale records.** A record whose directory is gone is pruned with
`git worktree prune --expire 7.days.ago` (git measures the age of the
record's admin files, not how long the directory has been missing). An
owner's record, and one whose parent directory is missing too
(`parent-missing`: an unmounted disk or share, a dangling symlink), are kept;
prune clears every due record of a clone at once, so one such record keeps
all of that clone's stale records (`stale`), as does a record younger than the
grace. `--dry-run` names what would be pruned. cel itself never runs a plain
`git worktree prune`: git deregisters any record whose folder the pruning process
cannot see, even while its files are there. A checkout's record goes only with the
folder cel removes itself. A record whose folder is already gone at a cel fixed path
(a preview, a reviewer checkout, a review folder, a team builder's worktree, a lane's
worktree) is cleared by that exact path just before cel adds a worktree there, and
when a lane's missing worktree is dropped: `git worktree remove --force <path>`, which
git resolves itself, so a symlinked path or a relative `gitdir` still finds it. A record
whose parent directory is also gone is kept, and so is every record at another path;
any other stale record waits for this seven-day prune.

**Reviewer checkouts** under `~/.local/state/cel/reviews` go once all of these
are facts: the PR is merged or closed - asked of the repo's own forge, the
answer naming exactly that PR; unreadable is kept - and closed more than
`CEL_REVIEW_CHECKOUT_KEEP_DAYS` (default 3) days ago; no reviewer of the PR is
recorded and no pane, process cwd or open file is in it (by the rules above);
no retained Rex retirement packet cites it; and it holds nothing of its own -
an untracked or modified file (ignored build output does not count) or a
commit only it has keeps it, and the sweep names it. A private clone must
also be the PR's (HEAD at or behind the PR's head, or cloned from the repo).
All of it is asked again right before the remove, under the lock `cel agent start`
holds while it starts a reviewer. At most `CEL_GC_REVIEW_CHECKOUT_CAP`
(default 30) are asked of the forge per pass, oldest first. A checkout whose git
entry is lost (its folder and files are there, the record its `.git` names is gone)
is not rebuilt: `cel review sync` names the loss and moves nothing. Git cannot read
such a checkout, so the sweep asks cel's own retirement record instead: a retained
packet naming its folder, for a PR of one declared repo, whose retirement completed.
It goes only when every other rule above holds, its PR ended and its window passed,
and its files are exactly those of the commit that retirement recorded, in the repo's
main checkout, ignoring only the regenerable folders gc ignores (a cargo target dir,
a dependency folder beside its lockfile). Anything else is kept and named: `unrecorded`
(no packet names it), `unfinished` (its retirement did not complete), `differs` (a file
changed, is extra or is missing; the summary names them), `no-commit` (the commit is not
in the repo). `cel doctor` names it too (below).
A retirement packet of a finished review (its retirement completed and its PR
ended) stops citing its checkout once gc has copied the task files the packet
lists beside it and written a `.settled.json` record; where the checkout or the
files are already gone, the record says so and nothing is kept for them. A pass
settles at most 50 such packets, and the next pass carries on. `--dry-run` writes
nothing and is not capped, so over a backlog its "would remove" count can be higher
than what one real pass removes: the real passes settle 50 at a time and get there
over a few runs.
A malformed entry in `~/.local/state/cel/gc-review-checkouts.json` reads as
unknown and that PR is asked of the forge afresh; the bash sweep stopped there.
The reviewer pass still stops mid-sweep, with the bash's exit status, where the
bash did: an unreadable or unwritable `gc-reviewer-unknown.json`, or a Rex
reviewer whose repo no workspace resolves.

Each sweep prints one line per registered repo with worktrees: total,
removed, stale records pruned, left to the review-checkout pass, and kept by
reason. `cel doctor` repeats them from the last sweep (`last gc sweep Nm
ago`), read from `~/.local/state/cel/gc-kept.json`.

**Worktrees whose git entry is lost.** A folder whose `.git` names a record git
no longer has keeps all its files, but git no longer knows it is a checkout:
every git command in it fails with "not a git repository", and the sweep keeps it
(as `unlanded`, since it is not a linked worktree it can judge). `cel doctor` and
each sweep look for such folders in every place cel keeps worktrees: herdr's
(`~/.herdr/worktrees/<repo>/<name>`), the review checkouts, and in each registered
workspace the solo worktrees (`.cel/solo/<product>/<name>`), lanes and pipeline
steps (`.cel/solo/<product>/lane-<lane>/<name>`), previews (`.cel/previews/<name>`),
team builders (`.cel/teams/<feature>/wt/<name>`) and shared agents' jobs
(`.cel/shared/<agent>/<product>/<seq>/job/<name>`). Only each folder's `.git` is
read and its record tested; no git runs per folder. Each is named once, with the
command that re-attaches it in place: a fresh record is added beside the folder
(`git worktree add --no-checkout <folder>.reattach <branch>`), its `.git` moved
into the folder, `git worktree repair` and `git reset` rebuild the record and the
index, and every file of the folder stays as it is, changed, untracked or ignored.
The branch is the one named like the folder, or the one branch named like it but
for case (herdr's folders are their branches in lower case); where there is none,
the commit the lost record held is not known and the command says `<commit>`.
The files are kept against the branch's tip as it is now: if the branch moved
after the loss (a reset, a rebase, a later commit made elsewhere), or `<commit>`
is not the one the files came from, they show as changes against it, and
committing them would undo the newer commits. The line says so; check
`git diff` before committing.
Nothing is moved or removed. `cel doctor` names every one each time it runs; a
sweep names a folder the first time it finds it, and after that only counts it in
its summary (`N worktrees whose git entry is lost`), remembering which it has named
in `~/.local/state/cel/gc-lost-entries.json`. A folder whose entry is back is
forgotten, so a later loss is named again; `--dry-run` names every one and writes
nothing.

A worktree kept as open-pr, no-pr or unlanded is not asked about again while
nothing it was judged on has changed: `~/.local/state/cel/gc-cache.json`
keeps its PR state, its ancestry of the remote default, the unlanded commit
count and last commit time, keyed by its path, branch, HEAD and the default's
commit. One listing per clone per sweep of the forge's most recently updated
PRs must show no PR of the branch updated since, and an entry is read afresh
at least every 6 hours (`CEL_GC_CACHE_MAX_AGE`). The working tree's status is
read on every sweep, and a worktree is never removed on the cache's word:
everything is asked again first.

## Scratch folders in `~/.cache/cel-tmp`

Cel's own tests and probes make their folders under `~/.cache/cel-tmp` (the
box's `TMPDIR`). A run removes its own: `tests/run.sh` removes its
`cel-tests.XXXXXX` folder when it ends, on exit, TERM or INT, and the QA
recording's Chrome profiles (`cel-chrome-XXXXXX`) go when the process that made
them exits. A process killed by SIGKILL cannot run that, so `cel gc` removes
what it leaves behind.

`cel gc` removes a folder under `~/.cache/cel-tmp` only when all of these hold:

- Its name is one cel makes, and only these:
  - `cel-tests.` and `cel-chrome-`, each with six letters or digits (`mktemp`);
  - the node tests' folders, which carry the marker `cel-test-` (`cel-test-bots-`,
    `cel-test-botsreaders-`, `cel-test-botsrun-`, `cel-test-botsession-`,
    `cel-test-risk-media-`, `cel-test-risk-broken-`, `cel-test-risk-branches-`,
    `cel-test-pv-state-`), then six letters or digits (`mkdtemp`);
  - the Rust tests' folders: one of the formats their tests give them
    (`RUST_TEMPLATES` in `rust/crates/cel-gc/src/scratch.rs`), filled in exactly
    as the test fills it. A pid, a counter or 12 hex digits sit where the format
    puts them; a tag or a name sits only where the format has one. So
    `cel-mail-backup-261223` is not one of cel's, and `cel-gc-procs-4242-tag` is.
    A test that makes a folder under a name with no listed format fails the suite
    until its format is listed, and a listed format no test makes fails it too.

  Folders the node tests made before the marker (`botsession-XXXXXX`, `bots-XXXXXX`,
  and the rest of that family) are not swept by any rule. See "Removing the old
  node folders" below.
- It is a real folder, not a link. Nothing inside it is followed out of it, and
  a link named like a folder is kept.
- Nothing in it changed for a day.
- No process of your user holds it. A hold is found three ways, and any one
  keeps the folder: by path (a working directory, root, open file, mapped file
  or mount point under the folder); by identity (the device and inode a process
  stats through its working directory, root or open files, or the inode of a
  mapped file, which is matched alone because a maps line does not give a device
  that compares reliably on btrfs or overlay); and by mount (a bind mount whose
  source overlaps the folder's path inside its filesystem, or any bind mount on
  btrfs or overlay, whose device numbers do not compare reliably). The ordinary
  mount of the folder's own filesystem, as this process sees it (HOME, say), is
  not a hold; another mount namespace's copy of it is. A process
  whose holds cannot be read keeps the folder, as does a mount table of your own
  processes that cannot be read. A fd entry that closed between the listing and
  the read is skipped; any other error keeps the folder.
- Processes of another user cannot be read through /proc. Their mount tables
  are read where the kernel allows it; their open files and working directories
  are not in the proof. A root-run container's holds on a folder are therefore
  not seen, and that is a limit of this sweep. A Samba worker that cannot be read
  holds only what its exported shares name; it keeps the folder only when those
  are unknown or one of them covers it.
- It is judged again just before it goes. The sweep first moves every folder it
  would remove to a private name (`.cel-moved-<pid>-<name>`), which no process can
  enter by its old name, reads /proc once more, and reads the folder's age and
  identities again under that name. A folder still unused is removed; any other
  is moved back under its own name, with the reason it stayed. A move never
  replaces a name: a folder moves only to a free name, and a filesystem that
  cannot refuse replacement leaves its folders where they are. A folder whose own
  name is taken again by the time it goes back, or whose sweep (a cel process) is
  still running, stays under its private name, and the sweep reports it. The next
  sweep puts back the folders whose sweep is gone.

A sweep run in a pid namespace of its own, one that shares HOME with other
namespaces, refuses to sweep and says why: its /proc shows only its own
namespace's processes, so it cannot see the holds of the others. Nothing is
moved or removed.

Files you keep there as plain files are never touched, and neither are folders
with any other name. `cel gc --dry-run` lists each folder it would remove with
its size and why, and each one it keeps with why, and moves nothing.

### Removing the old node folders

The node tests' folders from before the marker (`botsession-XXXXXX` and the
rest of that family: 1,771 on the box when this landed, 1,065 of them untouched
for more than a day) are not swept. Remove them once by hand:

1. List them: `find ~/.cache/cel-tmp -maxdepth 1 -type d \( -name 'botsession-??????' -o -name 'botsreaders-??????' -o -name 'botsrun-??????' -o -name 'bots-??????' -o -name 'risk-media-??????' -o -name 'risk-broken-??????' -o -name 'risk-branches-??????' -o -name 'pv-state-??????' \) -mtime +1 > ~/.cache/cel-old-node-folders.txt`
2. Check that no process of yours holds any of them: a folder is unused when no
   process's working directory, root, open file or mapped file is under it. The
   sweep's own proof does this for you, but it only reads folders with the marker;
   so check by hand, for example with `find /proc/[0-9]*/cwd /proc/[0-9]*/fd -lname "$HOME/.cache/cel-tmp/*" 2>/dev/null` and `grep -l "$HOME/.cache/cel-tmp" /proc/[0-9]*/maps 2>/dev/null` (both empty when nothing holds one).
3. Remove the listed folders, one name at a time, with `rm -rf` (not a glob).

Keep the list file; it is yours and is not under the folder.

## Private HTTP services

Private pages and dashboard listeners are local/tailnet control surfaces, not
multi-user authenticated applications. Do not tunnel them onto the public
internet. Published private HTML is trusted active same-origin content.
Only the separate token-addressed public pages tier is intended for sharing.

Private requests require an exact trusted Host. Browser mutations also require
an allowed Origin and a per-process `X-Cel-CSRF` token; built-in controls supply
it automatically. For reverse proxies or extra tailnet names, configure
`CEL_PAGES_TRUSTED_ORIGINS` / `CEL_DASH_TRUSTED_ORIGINS` with comma-separated
exact origins such as `https://control.example` before starting the service.
Forwarded headers never grant trust. Wildcard binding does not grant arbitrary
Host access. Restart after configuration changes.

Local automation reads `{csrfToken}` from `GET /api/session`, then supplies
that value in `X-Cel-CSRF` with `Content-Type: application/json` on mutations.
The session endpoint has no CORS permission and is not available on the public
tier. Generated tokens rotate on restart. A refusal for a missing or wrong token
is `403` with `X-Cel-Refusal: token`; the dashboard's own pages take the current
token from `/api/session` and send that request once more, and say so in plain
words if it is refused again. Other private pages (the pages server) still need
a reload.
Optional `CEL_PAGES_CSRF_TOKEN` / `CEL_DASH_CSRF_TOKEN` overrides require at least
32 URL-safe characters; treat them as secrets. This is anti-CSRF and
DNS-rebinding protection, **not account authentication**: a directly trusted
local/tailnet caller can obtain the token.
