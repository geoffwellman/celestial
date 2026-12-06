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
| `list`, `show <id>`, `next`, `sync` | anyone |
| `add`, `edit`, `rank`, `assign`, `drop`, `ready`, `accept`, `reject` | the product's **lead seat** |
| `take`, `link`, `built`, `release` | the product's **builder** |

- **The lead seat** is one of these:
  - the product's lead agent (`CEL_ROLE=lead`, launched for that product, mailbox `<p>-lead`);
  - a person, from their own shell. With no `people:` in `workspace.yaml`, that person is the owner and is recorded as `owner`. With `people:`, it is the person this login names (`me:` in `workspace.local.yaml`), if they hold `product-lead` for the product (recorded by id) or `owner` (recorded as `<id> (owner)`).
- **The builder** is the product's own solo agent, `<p>-orch` or one of its lanes. A person's shell is refused here: ask the builder by `cel inbox send <p>-orch`.
- Core and every other agent role are refused every write. An agent's write is checked against the launch that started it, as for `cel team`. A process with no agent role that still carries an agent's identity (`CEL_PRODUCT`, `CEL_INBOX_ME`, a team member's variables) is refused, not taken for a person.
- The agent guard backs this up by verb, because an agent that sheds its role and detaches from its launch (`env -u CEL_ROLE setsid -f ...`) looks like a person to `cel backlog`. Whatever wraps the call (`env`, `setsid`, `nohup`, `bash -c`, a path to `cel`), the seat's verbs are refused to every agent but a lead, and the builder's to every agent but the product's solo agent and its lanes. No agent may write `workspace.local.yaml`, where `me:` says which person a login is.
- The agent guard also refuses any agent's direct write to the store: an edit tool, or a shell command that writes there (a redirect, or `sed -i`, `tee`, `rm`, `mv`, `cp` and the like naming it). Reading the file stays open. Like every rule the guard keeps against an agent running as the same user, this is best effort: a write from an interpreter (`python3 -c`, `node -e`) or to a path built from a variable is not caught. Agents' Celestial state elsewhere, such as `.cel/solo-reviews.json`, has no stronger protection. The file backend's own checks are what keep the file a backlog.

## Lifecycle rules

- `ready` needs at least one acceptance criterion.
- `edit --acceptance-file` with criteria that differ from the current ones puts an item that is past `proposed` back to `proposed`, with its sign-off cleared (the log says so). The seat signs the new criteria off with `ready`.
- `take` refuses an item that is not `ready`, and one assigned to another builder.
- `link` takes a repo of the product's own. `link`, `built` and `release` belong to the builder that took the item.
- `built` needs a linked PR.
- `release --why` hands a `building` item back as `ready`.
- `accept` and `reject` judge a `built` item, one `--pr <repo>#<n> --head <sha>` pair per PR. Each head must be that PR's current head on its forge, read the way `cel pr review` reads it. `accept` must name every linked PR. `reject` needs `--note`. `--evidence f` (repeatable) records `{path, sha256}`.
- `drop --why` ends an item that has not landed.

Acceptance is recorded on the item and does not gate `cel pr land`.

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

**The backend seam.** Each backend implements six ops (`caps`, `list`, `get`,
`create`, `update`, `link`). Each op takes one JSON request and prints one
JSON value: exit `0` ok, `2` not found, `3` conflict, `4` refused. The
contract is at the top of `lib/backlog.sh`.

## The cache

Each list that `cel backlog` reads is kept in
`<ws>/.cel/products/<p>/backlog.cache.json`. If the backend cannot answer a
read, `list`, `show` and `next` show the cache and say how old it is. A write
is never queued: it is refused, and nothing is recorded. `cel backlog sync`
reads the backend now. The dashboard reads every product's backlog through
`cel backlog list --all --json`.
