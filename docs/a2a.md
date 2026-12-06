# Core over A2A

Core - the box's coordinator, the one agent the owner talks to about every
product - can be reached by the owner's own apps over
[A2A v1.0](https://a2a-protocol.org/v1.0.0/specification/). Focus Flow is the
first: the owner chats with core and hands it tasks with a brief from there,
on any of his devices. This is the thin version of the A2A hub idea: one
agent (core), one service, tasks delivered to core's mailbox.

A message from a peer is **the owner speaking through another app**. It gets
no more authority than his own ask: core keeps every rule it has (spend caps,
decisions, merge policy; it still never builds or lands).

## Switching it on

Off until the owner switches it on, from his own terminal (zsh is fine):

```sh
cel update                                   # installs cel-a2a.service and the runtime
cel a2a on --workspace <ws>                  # loopback only: http://127.0.0.1:7790/
cel a2a on --workspace <ws> --tailnet        # ...and the box's tailnet address (tailscale ip -4)
cel a2a peer add <name> --raw | ssh <peer-host> 'umask 077; cat > <token-file>'
cel a2a status
```

* `--workspace` names the workspace whose `root` mailbox core's tasks are
  mailed to (core reads `root` in every workspace; one is enough). With one
  workspace registered it is the default.
* `--port <n>` changes the port (default 7790). `--listen <tailnet-ip>` names
  the tailnet address by hand; `--loopback-only` drops it again. A peer on
  another tailnet host (Focus Flow's tunnel daemon) needs the tailnet address.
* `cel a2a off` stops the service; tasks are kept. `cel a2a on` again starts
  it where it left off.

`cel a2a on` writes `on: true` to the service's config and starts the unit;
every `cel update` keeps the unit running exactly while it is on (and stops
it on a rollback to a runtime without it). The unit is
`~/.config/systemd/user/cel-a2a.service`, running
`~/.local/share/cel/bin/current/cel a2a-serve`; its log is
`journalctl --user -u cel-a2a`.

## Peers and tokens

`cel a2a peer add <name>` mints a peer's bearer token and prints it **once**:
to the terminal with a line of instructions, or with `--raw` the token alone
on stdout, so it can be piped straight to the peer's host without being shown.
Only its sha256 is kept, so a lost token is replaced, never recovered:
`cel a2a peer remove <name>` (the old token is refused from that moment) and
add it again. `cel a2a peer list` names the peers.

## Connecting Focus Flow

Focus Flow's client (its tunnel daemon's A2A client) needs two things:

* the URL: `http://<box-tailnet-ip>:7790/` (the card's
  `supportedInterfaces[0].url`; `cel a2a status` prints it);
* the token `cel a2a peer add <name>` printed for it, sent as `Authorization: Bearer <token>`.

It sends `SendStreamingMessage` with `params.message = {role: "ROLE_USER",
parts: [{text}], messageId, contextId?, taskId?}`: `contextId` continues a
chat, `taskId` answers a task that asked (INPUT_REQUIRED). The first event of
the stream is the task (its `id` and `contextId`); then status and artifact
events as core works, with a `: keepalive` comment every 15 seconds. Core
answers on its own turn, minutes or hours later, so a client may drop the
stream and poll `GetTask {id}` instead - after its own restart too.

## The protocol

JSON-RPC 2.0 at `POST /` (A2A v1.0 method names), and the Agent Card at
`GET /.well-known/agent-card.json`:

| Method | What it does |
|---|---|
| `SendMessage` | A new task (or, with `taskId`, more input for one) is mailed to core. Waits until the task completes or asks, at most 10 minutes; `configuration.returnImmediately: true` returns the task at once. |
| `SendStreamingMessage` | The same, then the task's events over SSE until it completes, fails, is canceled or asks. |
| `GetTask` | The task: its status, artifacts and history (`historyLength` limits it). |
| `CancelTask` | Cancels the task and mails core that it was canceled. A finished task cannot be canceled. |
| `SubscribeToTask` | The stream again, for a task still open. |
| `ListTasks` | The peer's tasks, newest first; `contextId` and `status` filter them. |

Push notifications are not offered (`capabilities.pushNotifications: false`):
stream, or poll `GetTask`.

* **States.** `TASK_STATE_SUBMITTED` (recorded), then `TASK_STATE_WORKING`
  (mailed to core; a progress update keeps it so), then
  `TASK_STATE_COMPLETED` (core's answer, as an artifact with a text part),
  `TASK_STATE_INPUT_REQUIRED` (core's question, in the status message),
  `TASK_STATE_FAILED` (why, in the status message) or `TASK_STATE_CANCELED`.
* **A resend is the same task.** A message whose `messageId` this peer sent
  before returns the task it made; core is mailed once.
* **More input.** A message with the `taskId` of a task that asked resumes
  it; core gets the answer with its own question. Without `taskId`, a message
  in the same `contextId` is a new task, and core's mail quotes the context's
  earlier turns. A finished task takes no more input (`-32004`).
* **Errors** are JSON-RPC errors with A2A's codes: `-32001` no such task (a
  task of another peer is no task of this one's), `-32002` not cancelable,
  `-32003` push not supported, `-32004` unsupported (a finished task),
  `-32005` a part that is not text, `-32009` an `A2A-Version` other than 1.0.

## How core answers

Each task arrives in core's `root` mailbox as mail of kind `owner`, headed
`A2A from <peer> (the owner, through it) - task <id>, context <id>`, with the
context's earlier turns and the message. Core answers with:

```sh
cel a2a reply <task-id> "<answer>"                    # completes it
cel a2a reply <task-id> "<question>" --needs-input    # asks the owner (INPUT_REQUIRED)
cel a2a reply <task-id> "<why>" --failed              # it cannot be done
cel a2a progress <task-id> "<what is happening>"      # a WORKING update
cel a2a show <task-id>                                # the whole conversation
cel a2a list [--all]                                  # the open tasks
```

A reply whose text starts `[INPUT_REQUIRED]` asks too. When a question is a
real owner decision core may also file a `cel decide ask` card and reply
`--needs-input --card <decide-id>`; when the answer comes back through A2A,
core's mail says to withdraw that card. A canceled task is mailed to core,
and a reply to it is refused. **A task core never answers stays WORKING**:
nothing answers for it, and `GetTask` shows it so.

## Security

* **Where it listens.** 127.0.0.1 always; the box's tailnet address only when
  the config names one, and only an address in Tailscale's ranges
  (100.64.0.0/10, fd7a:115c:a1e0::/48). A LAN or public address, or "every
  interface", is refused by `cel a2a on` and again by the service.
* **Who may call.** Every method needs a peer's bearer token; a missing or
  wrong one gets `401` and an audit row (at most 60 a minute, then one row
  counting the rest). The Agent Card is open: it holds no secret.
* **Who may switch it.** `cel a2a on|off` and `cel a2a peer add|remove` run
  only from a person's own terminal: stdin a terminal (stdout may be a pipe,
  for `--raw`), no agent's marks in the environment, and no agent launch above
  the process. The guard refuses these lines to every agent too.
* **The state is host-only.** `~/.local/share/cel/a2a/` (0700, files 0600)
  holds the config, the peers' token hashes, one file per task and
  `audit.jsonl`. The guard refuses every agent any shell command naming it and
  every read or write of it; agents use `cel a2a status|list|show`, and core
  answers through `cel a2a reply|progress` (which only core, or the owner,
  may run).
* **The audit log** has a row per call (peer, method, task, outcome), per
  refusal and per verb (`peer add`, `reply`, ...). Tokens never appear in it.
* **Durable.** Tasks are written whole by one rename under a lock, so a
  restart keeps every one; a task recorded but not yet mailed when the
  service stopped is mailed when it starts (once - the mail carries a `via`
  key the mailbox dedupes on).
