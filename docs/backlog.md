# The backlog

Each product can keep a backlog: what to build, why, the criteria the
result is judged by, the order, and where each item stands. `cel backlog`
is the only way to change it. Each verb checks who is asking. The items live
in a **backend**. This release has one backend, a file on this box. A
tracker backend can be added later without changing the verbs.

```sh
cel backlog add --title "Sign in with a magic link" --why-file why.md --acceptance-file criteria.yaml
cel backlog ready b1                                   # the lead signs off the criteria
cel backlog next                                       # the builder: what to build now
cel backlog take b1
cel backlog link b1 --pr web#12
cel backlog built b1
cel backlog accept b1 --pr web#12 --head <full-40-char-sha>   # the lead, at the PR's current head
cel backlog list --all --json                          # every product's items, for a script
cel backlog archive --dry-run                           # the done items that would move to the archive
cel backlog search magic link                           # find an item by its id or words, the archive too
```

## An item

| Field | Meaning |
|---|---|
| `id` | `b<n>`, numbered per product. Never ticket-shaped. |
| `title`, `why` | What to build, and the problem, who it is for and what is in or out of scope. |
| `acceptance` | `[{id, text, evidence}]`, the same shape as a feature team's `acceptance.yaml`. |
| `rank` | `1` comes first. Ranks are unique per product and have no gaps. Landed and dropped items have no rank. |
| `status` | `proposed → ready → building → built → accepted` or `rejected`, then `landed`; or `dropped`. |
| `ready` | `{by, at}`: who signed off the criteria, and when. |
| `assignee`, `builder` | The builder the lead meant it for (optional), and the builder that took it. |
| `prs` | `[{repo, number, url}]`, the PRs that build it. |
| `verdict` | `{result, by, at, heads, note, evidence}`. `heads` maps each judged PR to the exact head the verdict covers. |
| `rev` | Goes up with every change. A write sends the `rev` it read and is refused if the item changed in between. |

An acceptance file is a YAML or JSON list, or a team-style `criteria:` list:

```yaml
- { text: "A link mailed to a known address signs in once", evidence: "test auth/magic_link::signs_in_once" }
- { id: a2, text: "An expired link says so" }
```

A criterion without an `id` gets `a1`, `a2` and so on.

## Who may run each verb

| Verb | Who |
|---|---|
| `list`, `show <id>`, `search`, `next`, `sync` | anyone |
| `add`, `edit`, `rank`, `assign`, `drop`, `ready`, `accept`, `reject`, `archive`, `restore` | the product's **lead seat** |
| `take`, `link`, `built`, `release` | the product's **builder** |

- **The lead seat** is one of these:
  - the product's lead agent (`CEL_ROLE=lead`, launched for that product, mailbox `<p>-lead`);
  - a person, from their own shell. With no `people:` in `workspace.yaml`, that person is the owner and is recorded as `owner`. With `people:`, it is the person this login names (`me:` in `workspace.local.yaml`), if they hold `product-lead` for the product (recorded by id) or `owner` (recorded as `<id> (owner)`).
- **The builder** is the product's own solo agent, `<p>-orch` or one of its lanes. A person's shell is refused here: ask the builder by `cel inbox send <p>-orch`.
- Core and every other agent role are refused every write. An agent's write is checked against the launch that started it, as for `cel team`. A process with no agent role that still carries an agent's identity (`CEL_PRODUCT`, `CEL_INBOX_ME`, a team member's variables) is refused, not taken for a person.
- The agent guard backs this up by verb, because an agent that sheds its role and detaches from its launch (`env -u CEL_ROLE setsid -f ...`) looks like a person to `cel backlog`. Whatever wraps the call (`env`, `setsid`, `nohup`, `bash -c`, a path to `cel`), the seat's verbs are refused to every agent but a lead, and the builder's to every agent but the product's solo agent and its lanes. No agent may write `workspace.local.yaml`, where `me:` says which person a login is.
- The agent guard also refuses any agent's direct write to the store: an edit tool, or a shell command that writes there (a redirect, or `sed -i`, `tee`, `rm`, `mv`, `cp` and the like naming it). Reading the file stays open. Like every rule the guard keeps against an agent running as the same user, this is best effort: a write from an interpreter (`python3 -c`, `node -e`) or to a path built from a variable is not caught. Agents' Celestial state elsewhere, such as `.cel/solo-reviews.json`, has no stronger protection. The file backend's own checks are what keep the file a backlog.

## The lead agent

A product can have a standing lead: an agent, `<p>-lead`, that holds the
lead seat so nobody has to run the seat's verbs by hand. The product opts in
in the committed `workspace.yaml` (a `workspace.local.yaml` cannot):

```yaml
products:
  - name: shop
    repos: [web, api]
    orchestrator: auto
    lead: true            # a repo in no product says it on its repos[] entry
```

```sh
cel agent start lead --product shop --workspace acme   # start it by hand (core may too)
cel agent start lead --product shop --restart          # relaunch it on its own session
```

- **What it does** (`core/roles/lead.md`): turns the owner's asks and the
  reports in its inbox into items with acceptance criteria, ranks them, signs
  ready items off for the builder, judges built items against their criteria
  at the PR's current head (`accept` or `reject`, recorded on the item), and
  brings real product choices to the owner with `cel decide ask` and the
  card's fields (`--happened`, `--choice`, `--effect`, `--if-ignored`,
  `--topic product`). Its verdict does not hold `cel pr land`.
- **What it never does**: write code or commit anywhere (the workspace repo
  included), open, comment on, review or merge a PR, land, rerun CI, start or
  stop agents, run a feature team, or change settings. The agent guard
  refuses each at the tool call, and no `CEL_GUARD_ALLOW_ONCE` one-off covers
  a lead. Its files are its own directory, `<ws>/.cel/products/<p>/lead/`,
  and /tmp. It runs only the `cel` verbs above, `cel talk reply` (its
  answer to a voice talk, [talk.md](talk.md)) and reads (`cel pr
  view|checks|reviews|list`, `cel ci list|view|logs|runners`, `cel fleet`,
  `cel agent list`, `cel team status`).
- **Where it runs**: in Herdr or Rex like every agent, standing in
  `.cel/products/<p>/lead/` with its role file beside it
  (`.cel/products/<p>/role-lead.md`). Its launch carries `CEL_ROLE=lead`,
  `CEL_PRODUCT=<p>` and `CEL_INBOX_ME=<p>-lead`, which `cel backlog` checks
  against the launch that started it. One lead per product: a second start
  over a live one is refused, as for the product's agent. A product without
  `lead: true` cannot start one.
- **Kept running**: where the product's agent is `orchestrator: auto` on this
  login, `cel ws up` starts its lead beside it and the steward keeps it up
  (retried at most every 30 minutes; a lead that will not start is raised to
  `root` once). A `manual` product's lead is started by hand.
- **Its model**: `role_profiles.lead` (a product's own first), else the
  binding the product's agent launches on (`solo`, then `orchestrator`).
- **Budget**: like the product's agent, a lead is never counted against the
  box's helper budget.
- **The builder** (`core/roles/solo.md`) takes the next ready item with
  `cel backlog next` and `take`, links its PR, marks it built once review
  approves, and mails the lead which head to judge.

## Lifecycle rules

- `ready` needs at least one acceptance criterion.
- `edit --acceptance-file` with criteria that differ from the current ones puts an item that is past `proposed` back to `proposed`, with its sign-off cleared (the log says so). The seat signs the new criteria off with `ready`.
- `take` refuses an item that is not `ready`, and one assigned to another builder.
- `link` takes a repo of the product's own. `link`, `built` and `release` belong to the builder that took the item.
- `built` needs a linked PR.
- `release --why` hands a `building` item back as `ready`.
- `accept` and `reject` judge a `built` item, one `--pr <repo>#<n> --head <sha>` pair per PR. Each head must be that PR's current head on its forge, read the way `cel pr review` reads it. `accept` must name every linked PR. `reject` needs `--note`. `--evidence f` (repeatable) records `{path, sha256}`.
- `drop --why` ends an item that has not landed.
- An accepted or dropped item older than the product's age moves to the archive (see [the archive](#the-archive)). `archive` and `restore` belong to the lead seat.

Acceptance is recorded on the item and does not gate `cel pr land`.

## The archive

Accepted and dropped items do not stay in the working list forever. An
accepted or dropped item last changed longer ago than the product's age moves to
`backlog.archive.yaml`, beside the working file, whole: its verdict, links,
evidence and history are kept, and nothing is deleted.

- **The age** is `archive_after_days` in the committed `workspace.yaml`: under a
  product's `backlog:` for that product, else under the workspace's `backlog:`,
  else 7 days. It must be a whole number of days from 1 to 3650. A value that is
  not is refused by `archive`, and an accept or drop says the pass did not run.
- **When it moves.** `cel backlog archive [--older-than Nd] [--dry-run]` moves
  the items now; `--older-than 0d` takes every done item. Each accept or drop
  also runs the pass for the product, after its own verdict is recorded. An
  install never runs it. On a box with many done items, run `--dry-run` first,
  then the real archive.
- **Reading.** `list` shows the open items; `list --done` the done items still
  in the working file; `list --archived` the archive. Each takes `--status`, and
  `--all` for every product. `show <id>` finds an item in either file, and
  `search <words>` searches both: an id matches exactly, and words match every
  item whose title, why, criteria, evidence or verdict note holds each of them.
  An archived item says so, and it is read, never changed: a write to it is
  refused until it is restored.
- **Restore.** `cel backlog restore <id>` (the lead seat) brings an archived item
  back into the working list, open: `ready` if its criteria were signed off,
  else `proposed`. It has no builder, it is last in rank, and its verdict and
  links are kept.
- **Ids are never reused.** A new item's id is past every id the archive holds,
  even if the working file's counter was lost.
- **Crash safety.** A move writes the archive first and the working file second,
  each by an atomic rename, under the backlog lock. A crash between them leaves
  the item in both files and loses nothing. The next archive or restore settles
  it: the working copy is the record, and an archive copy newer than it is
  refused for a hand fix.
- **The log** (`backlog.log.jsonl`) gets one `archive` line per archived item and
  one `restore` line per restored item.

## Backends

```yaml
# workspace.yaml (committed)
backlog: { backend: file }        # workspace default; optional
products:
  - name: shop
    repos: [web, api]
    backlog: { backend: file }    # per product; wins over the default
```

The backend is read from the committed `workspace.yaml` only.
`workspace.local.yaml` cannot change it. With no `backlog:` anywhere, the
backend is `file`. A backend this release does not have is refused by name,
and nothing is read or written.

**The file backend** keeps a product's items in
`<ws>/.cel/products/<p>/backlog.yaml` on this box, which is not in git. Next to
it are `backlog.lock`, `backlog.log.jsonl` (one line per write: who, what, the
note) and the cache.

- Every write holds the lock, reads the file again, checks it before and after
  the change, and replaces it whole through a temporary file and a rename. Two
  writers never lose each other's item.
- A file that is not a backlog (one YAML document with `product`, `next` and
  well-formed `items`) is refused for every write, never overwritten. Fix it
  by hand or move it aside.
- Losing the box loses the backlog. `cel backlog list --all --json` is the
  export.

A product with no items has no file, and reading it creates nothing.

**A product that cannot be read.** A file that is not a backlog is refused
for reads as well as writes. `cel backlog list --all` (with `--archived` and/or
`--json`) then does not stop: it lists the other products, and names the one
it cannot read on stderr, in one plain line with the file:

```
cel backlog list: shop's backlog (/ws/.cel/products/shop/backlog.yaml) cannot be read
cel backlog list: shop's archive (/ws/.cel/products/shop/backlog.archive.yaml) cannot be read
```

The working list reads the archive only with `--archived`, so a broken archive
is named by `--archived` alone; a broken working file is named by `--archived`
too, as the archive cannot be read past it. The status is 1 for such a partial
answer, as `cel decide list` and `cel inbox export --all-workspaces` give for
one unreadable workspace. A product's cache is shown as its items were (see
[the cache](#the-cache)) and it is named all the same. `--json` keeps its shape:
the items as an array, with the named product's cached items when it has a
cache. A refused backend is named the same way.

**The backend seam.** Each backend implements six ops (`caps`, `list`, `get`,
`create`, `update`, `link`). A backend may also implement three more for an
archive: `archive`, `restore` and `archived`. Each op takes one JSON request and
prints one JSON value: exit `0` ok, `2` not found, `3` conflict, `4` refused,
`5` an optional op the backend does not have. A backend without an archive
refuses `archive` and `restore` by name, and nothing moves. The contract is at
the top of `lib/backlog.sh`.

## The cache

Each list that `cel backlog` reads is kept in
`<ws>/.cel/products/<p>/backlog.cache.json`. If the backend cannot answer a
read, `list`, `show` and `next` show the cache and say how old it is. A write
is never queued: it is refused, and nothing is recorded. `cel backlog sync`
reads the backend now. The dashboard reads every product's backlog through
`cel backlog list --all --json`, and sends its open items first; the finished
and archived items, one item's whole record and the search are read when the
page asks for them.
