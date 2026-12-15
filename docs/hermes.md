# Hermes over A2A

A product hands work to Hermes, the owner's agent on the Hermes box, with
`cel hermes`, not with the hermes CLI over ssh. A CLI session is invisible in
the owner's Hermes desktop client; an A2A task is a session he sees.

```sh
cel hermes send --brief-file brief.md --title "Compare the two builds"
cel hermes send --brief-file followup.md --continue <task>
cel hermes get <task>
cel hermes list
```

## Who is asking

The caller is the peer. The Hermes box serves A2A on loopback only, and each
agent that hands work over holds its own bearer token: one line in
`${XDG_CONFIG_HOME:-~/.config}/<alias>/hermes-a2a.token`, mode 0600, which the
owner writes. The alias is `cel inbox whoami`, the same identity `cel decide`
and `cel inbox` use. The process must carry its own agent role (`CEL_ROLE`): a
missing role proves nothing, since an agent can shed its marks, so it is refused,
as `cel pr` refuses it. The launch above it must confirm the identity too, as it
does for `cel pr` and `cel team`.

`cel hermes` takes no token, no alias and no token path. It refuses `--token`,
`--alias`, `--as`, `--from` and any path to a token file, and it refuses a
brief that carries the caller's own token. The token goes to the Hermes box down ssh's stdin, as the
config of the one curl call that sends it, beside the request body. Nothing is written on the box for the
call, so a call cut short leaves no file behind, and the token is on no command line. Nothing it prints,
logs or stores carries it; whatever Hermes sends back is scrubbed of it first.

## Sending a task

`send` starts a new session each time: a fresh message id, no context, and a
first line that titles the session, `Task from <alias>: <title>`. It prints the
task id and that title. `--continue <task>` (or a context id) carries on one of the caller's own tasks in
the same session; any other id is refused. A task whose reply timed out has no context on this side yet, so
`--continue` asks Hermes for it first. A send known only by its key has no task id to continue until
`cel hermes get <key>` has found it.

A brief of 50 KB or less is sent inside the message. A larger one is copied to
`~/.hermes/a2a-briefs/<key>.md` on the Hermes box, and the message points at it.

`send` returns within about 30 seconds. Hermes's reply is capped at 25 seconds. A send with no
reply in time reports the task as working, with its task id not yet known. Each message carries
its task key on its second line, and Hermes logs it in its audit log (`~/.hermes/a2a_audit.jsonl`)
as an inbound line with the caller's alias, the task id and a summary holding that key. `send`
reads that log once, and `cel hermes get <key>` reads it again later, moves the record to the
task's own name, and then asks Hermes for the task's state. A2A's own reply timeout is 900
seconds: past it, A2A marks a task failed with "did not reply in time", and Hermes keeps working.
Both reads are read-only, over ssh. A call cut short before any reply is listed by `cel hermes
list` as sending.

The key is on the message's second line, after the title. Hermes's audit summary keeps the first 500
characters of the message (code points, not bytes: `summary[:500]` in `audit()`, in its A2A plugin's
`security.py`; Hermes said so when asked on 2026-12-15). The title is at most 120 characters (`--title`;
a derived one at most 80) and the alias at most 64, so the key ends within character 59 + alias + title of
the message: at most 243 characters with the longest of each, inside those 500. If Hermes's cut ever
shrinks below that, `send` and `get` stop finding a slow task by its key.

## Checking back

Each task names a result folder on the Hermes box, `~/.hermes/a2a-results/<key>/`.
The message asks Hermes to write its result to `result.md` there, then create
the empty file `done`. `get` reads that folder first, so a task that finished
after the reply timeout still comes back as done, with its result.

- `working`: Hermes has not finished. A reply timeout (A2A stopped waiting at 900 s) is still
  working: check back with `cel hermes get <task>`.
- `done`: with Hermes's result, or the folder it is in.
- `failed`: Hermes ended the task with a reason, and no result was written.

Each caller's own tasks are kept, without the token, in
`${XDG_DATA_HOME:-~/.local/share}/cel/hermes/<alias>/<task>.json` (named by the
key until Hermes gives the task an id). `cel hermes list` reads them.

## What the guard does

The guard refuses every agent's reads and writes of a Hermes peer token by its
name, and of the owner's `~/.hermes` folder. It judges where a word points as well as how it is spelt, the way it
judges every host-only file: a glob by each file it matches on disk, and a path by the file it resolves to:
relative, through a link, after `=` (`dd if=file`) or after a redirect glued to it (`<file`, `x<file`). The
search tool is refused a content search that would walk into a token, by a glob, a whole folder or a link to
it. A glob past the bound is left to the glob rule. It still reads the name as written, so it does not catch a
name built at run time (a variable, or `find ... -name`), or a command that reads the token's folder whole
(`grep -r`, `cp -r`, `tar` of the folder). It is a tripwire, not a wall.

`cel hermes` names a task's result folder as `a2a-results/<key>`, without the owner's Hermes
home in front of it, so what it prints can be quoted into a message or a commit.
