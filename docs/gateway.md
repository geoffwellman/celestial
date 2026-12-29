# Gateway — several subscriptions behind one door

One Codex or Claude subscription maxes out. `cel gateway` puts **all of them**
behind one loopback door and spreads agents across them, and shows what each
one has left.

```bash
cel gateway install          # CLIProxyAPI as one box service, loopback only (--no-start)
cel gateway status           # one row per account: provider, account id, org, plan, email
cel gateway login claude     # sign another subscription in (--no-browser: device flow)
cel gateway logout <provider> <id>   # by account id
cel gateway pools --check    # check gateway.pools in the box config (--json)
cel gateway pools --apply    # serve each pool from its own accounts (--dry-run first; --confirm <sum> when it asks)
cel gateway pools set [--file f] [--check] [--dry-run] [--json]   # save the pool settings, core's pool too (owner; --check and --dry-run are open to agents)
cel gateway account on|off <id> [--check] [--json]   # switch one account on or off, read back from the gateway (owner; --check is open to agents)
cel gateway panel            # the loopback management panel's URL and an ssh -L tunnel
cel gateway refresh          # re-apply config, service and pi/omp model registrations (cel update runs it)
cel gateway rotate-key       # a client-key rotation: accepted keys, old-key holders, restart plan
```

Under it is **one** process, `cli-proxy-api`: it is both the credential vault —
one OAuth JSON per account in a `0700` auth-dir under the box state directory,
never inside a repo — and an OpenAI/Anthropic-shaped surface on `127.0.0.1`
that mints the OAuth itself and picks an account **by session key**. It
replaced omp's broker + gateway pair, under which every agent queued on one
account, so one hitting its five-hour limit stalled the rest while another
account sat at 16%. omp is still installed — it is an agent runtime — but
nothing under `cel gateway` calls it.

`cel gateway install` writes the proxy's `config.yaml` with settings that are
not negotiable: `host: 127.0.0.1`, because one api-key unlocks every
subscription in the vault; `routing.session-affinity: true` (TTL 1h), because
it defaults to **false** and false means an agent switches account
mid-conversation; a management API with `allow-remote: false` and its own
secret in `<state>/management-key` (0600), so the web panel answers on
loopback only; and an auth-dir in the box state dir. Health is
`GET /healthz`, unauthenticated.

**Every request carrying a gateway secret goes direct.** curl honours
`http_proxy`/`HTTPS_PROXY`/`ALL_PROXY` even for `127.0.0.1` unless told
otherwise, which would hand a proxy the api-key or the management key. So
every such curl - model listings, rotate-key probes, management reads,
loopback service health checks with a bearer - runs with the proxy variables
unset, `--noproxy '*'`, and `--disable` as its first argument so a
`~/.curlrc` cannot add a proxy or a header. The bearer rides curl's stdin,
never its argv.

A profile reaches it with one field:

```yaml
profiles:
  gw: { runtime: pi, model: gpt-6.1-sol, via: gateway }
```

For Pi profiles, `cel agent start <role> --profile gw` writes the gateway's providers
into pi's own agent dir, `~/.pi/agent/models.json` by default (merged — the
owner's other providers are untouched, and the model list comes from the
gateway's own `/v1/models`, with plain ids: Claude models go through pi's
`anthropic-messages` surface, Codex-family models (`gpt-`, `codex-`, `o<n>`)
through `openai-responses`, and other ids are not registered; the provider
sends `x-session-id` from `CEL_SESSION_ID`). Every gateway launch passes `OMP_GATEWAY_TOKEN`
and `CEL_SESSION_ID` as `env K=V` words on the launch line, scoped to the
launched process - nothing is exported into the pane's shell, so a later command
in that pane never inherits one agent's session key. Pi resolves its key there
and the generated provider stores only the variable name. Each agent uses its
own alias as the session affinity key.

**Every registered model carries its real capabilities.** The gateway's
`/v1/models` lists ids only. Pi's `models.json` and omp's `models.yml` give each
published Claude and Codex chat id its context window, max output, reasoning and
thinking levels from one source: omp's model cache (`~/.omp/agent/models.db`,
its newest `anthropic` and `openai-codex` rows, including the
`openai-codex:models-v2:<version>` rows omp writes now). Pi's installed catalog
adds only Pi's own wire settings for the same id; nothing is borrowed from a
neighbouring model. `cel gateway pi-models --list` names the source and each id.
An id with no data is never registered, so no agent runs it at Pi's or omp's
defaults (128K, 16K output, no thinking), and existing entries are kept as they
are. `cel gateway refresh` (and `cel update`) then fails, naming the id, and
`cel doctor` says the same in one line: start omp once so its catalog
refreshes, then `cel gateway refresh`; if you never use the model, add it to
`gateway.models_without_capabilities` in the box config. A listed id stays
unregistered without failing the refresh; doctor reports it once as your
choice, and names any listed id the gateway no longer publishes. The steward
tells you once when the gateway starts publishing an id that has no data.

```yaml
gateway:
  # Published ids no source on this box describes (December 2026): five
  # retired Claude models, two Codex ids with no chat data, two Codex ids
  # Codex's current catalog no longer lists, and one Claude id whose thinking
  # Pi cannot be told without its own wire data.
  models_without_capabilities: claude-3-5-haiku-20241022, claude-3-7-sonnet-20250219, claude-opus-4-1-20250805, claude-opus-4-20250514, claude-sonnet-4-20250514, codex-auto-review, gpt-6-chat-thinking, gpt-5.6-sol, gpt-5.6-terra, claude-sonnet-4-5-20250929
```

**A model released before the gateway's catalog lists it.** The gateway routes
only the model ids in its catalog: the copy built into CLIProxyAPI, refreshed
every three hours from upstream's catalog (`router-for-me/models`). It refuses
any other id with `unknown provider`, even one Anthropic already serves. Until
upstream lists the model, the owner can point the gateway at a catalog that does
with `gateway.models_catalog` in the box config. The value is an absolute file
path or an http(s) URL. `cel gateway refresh` (and `cel update`) writes it into
the gateway's config as `models.catalog`, and the gateway re-reads it every three
hours and whenever it changes.

While the key is set, the gateway takes no catalog from upstream at all, so
`cel doctor` says so until it is removed. To go back to upstream's catalog,
delete the key and run `cel gateway refresh`. A relative path, or a file that is
not there, is not written, and doctor names the value.

```yaml
gateway:
  # upstream's models.json with the two Claude 5.6 entries added (December 2026)
  models_catalog: /srv/cel/models-catalog.json
```

**omp's `models.yml` is read by the running omp first.** A running omp reloads
`models.yml` on its own (every four hours, or when the file changes), and a file
it refuses turns off every custom provider until a good file is read, so its
agents fail with `No API key for provider` until they restart. The omp writer
therefore keeps only the thinking efforts omp reads (`minimal`, `low`, `medium`,
`high`, `xhigh`, `max`; the list is `GATEWAY_OMP_EFFORTS` in `lib/gateway.sh`).
A catalog's other efforts, such as Codex's `persistent`, are dropped with their
`effortMap` keys, and `cel gateway refresh` (and `cel update`) names each id
that lost one. Pi's writer already keeps only the same set of efforts, so a new
catalog value cannot reach Pi's `models.json`. Before the file is replaced,
every distinct omp binary a running process uses reads the candidate alone (its
`models --json` in an empty agent dir, bounded at 10 seconds). If one warns that
`models.yml` failed validation, exits non-zero or does not list the gateway's
ids, the publish is refused, the old file stays byte for byte, and the refusal
names that omp's version and pid. With no omp running, the allow-list alone
applies. The gate sees the omp processes whose executable is the omp binary (its
`/proc/<pid>/exe` is named `omp`, a replaced binary included); an omp started
through bun or node, whose executable is that runtime, is not seen and its binary
is not checked. The check runs with no file lock held, so another writer is not
held up by it; a write that lands during the check is merged into the candidate,
which is checked again, and nothing is published that was not checked. If other
writers keep changing the file through five checks, the last try builds, checks
and replaces it while holding the lock, so a busy file still gets the write.

The steward and `cel doctor` name a Rex-launched omp agent whose own log
(`~/.omp/logs`) shows a standing failure, once, as one root item, with its restart
in place on its saved session and model (`cel agent start <role> ... --restart`,
with the launch line its receipt recorded). A failed `models.yml` load stands until
the file is rewritten after it, or the agent exits; a "No API key" line stands for
30 minutes. The check reads Rex receipts for the agent name and pid, so it covers
Rex-launched agents only; an agent started in a Herdr pane has no receipt and is
not named.

**Pi and OMP never share an agent root.** Both read `PI_CODING_AGENT_DIR`, and
OMP's startup renames every Pi-style `--blue-...--` session directory under its
root, with no check that a Pi process is live; Pi never re-creates a vanished
directory, so its later session writes fail (this lost the unsaved tail of two
live agents on 2026-10-17). Every launch therefore *pins* the launched
runtime's own resolved root - Pi `~/.pi/agent`, OMP `~/.omp/agent` - and an
inherited `PI_CODING_AGENT_DIR` is ignored, never forwarded. Pi gets it as
`PI_CODING_AGENT_DIR`. OMP's own default root is not exported at all (an
inherited value is removed with `env -u`): anything in OMP's environment is in
every child it runs, and a `pi` or `rea setup --client pi` from core's shell
used to take OMP's root for Pi's. Deliberate custom roots are explicit:
`CEL_PI_AGENT_DIR` (Pi) and `CEL_OMP_AGENT_DIR` (OMP; OMP takes a custom root
only from the variable, so its children inherit that one). The same resolution feeds
the models writers, the child's environment and `cel doctor`. If the two roots
overlap - equal, aliased by symlink, or one inside the other - the launch is
refused (and `cel doctor` fails) with the roots named; nothing is moved.
This is prevention only: it does not repair a session already relocated, and a
running process keeps its old environment. Never start OMP against a root that
holds a live Pi's sessions; recovery of an already-affected agent belongs to the
retained-runtime lifecycle (explicit session file selection), not to a launch fix.

Three things are worth knowing before you rely on it:

- **Affinity defaults off upstream.** The config this writes turns it on; a
  hand-edited config that loses the line gives every agent a different account
  from turn to turn, which is worse than one account.
- **The proxy reports no usage; Celestial reads it.** CLIProxyAPI keeps no
  usage accounting, so `cel quota` reads each vault account's windows from
  the provider with that account's stored access token, never refreshing it.
  An expired one reads `token stale` or `needs login`, never 0%.
- **One api-key grants every subscription in the vault** to anything that can
  reach the port. The service binds loopback only, the config is `0600`, and
  nothing prints the key.

**Account ids.** `cel gateway status` names each account by its own id
(ACCOUNT): 6 hex of the sha256 of the account's uuid in its vault file
(`account_uuid` for Claude, `account_id` for Codex). It survives a token
refresh and a re-login, and no email is needed to name it. ORG is the 6 hex
in the file's name, which CLIProxyAPI derives from the *organisation*: two
seats of one organisation share it, so it is not an account. `cel gateway
logout <provider> <id>` takes the account id and drops exactly that account;
an organisation id that names two seats is refused, naming both account ids.

**Account pools.** `gateway.pools` in the box config (`cel_config_file`,
never a repo) groups the claude accounts into named pools, with a default
pool and overflow for launches whose profile names no `pool:` or
`overflow:` of its own:

```yaml
gateway:
  pools:
    work:     { accounts: [a1b2c3, d4e5f6] }
    personal: { accounts: [0a1b2c] }
  default_pool: work
  default_overflow: personal
```

A pool name is lowercase letters, digits and `-`, starting with a letter;
`omp` is reserved while omp's own pool (`cel gateway omp-scope`) exists. An id
YAML would read as a number (all digits) must be quoted. `cel gateway pools
--check` (`--json` for the same as data) lists each pool's accounts with
their org ids, so seats of one organisation are seen together, and refuses -
each fault on its own line naming its field - an account id that is not a
claude account in the vault, an organisation id given as an account id, an
account in two pools, a pool name or shape it cannot read, and a
`default_pool` or `default_overflow` that is no pool (or an overflow that is
the default pool itself). It warns of a claude account in no pool, and of a pool with no usable
account that no workspace or core uses. A pool a workspace or core does use with no usable account is a
fault: every account is disabled, or its login is dead (the last reading says `needs login` and how old it
is; `cel quota --refresh` re-reads it, and a login that completes clears it). A box with no `gateway.pools` is valid: the
check says pools are not set. `cel doctor` prints the same as one line, and
`cel gateway status` adds a POOL column once pools are set. The check only
reads the config and the vault: until the pools are applied, agents are served
exactly as before.

A workspace on the box that would get no pool - not mapped in `gateway.workspace_pools`,
and no `gateway.default_pool` - is a fault too, and so is core when none of `core.pool`,
the agents.yaml default for core or `gateway.default_pool` gives it one. Each names the two
ways out: map the workspace, or set the box default (for core, `core.pool` or the default). Apply
refuses while any is a fault. A save before apply may leave one, since the owner
maps it next; `--check` and `pools --json` report it as a fault, and the Accounts
screen shows it and keeps Apply off.

**The workspace map (strict).** `gateway.workspace_pools` names the pool each
workspace's agents bill, by workspace name:

```yaml
gateway:
  workspace_pools:
    alpha: work
    beta: personal
```

A workspace on the map is strict. Its launches bill its mapped pool, whichever
kind of agent starts them (orchestrator, lead, solo lane, team member, reviewer,
sandbox), and a launch that names another pool is refused by name before a pane
spawns: `alpha's agents bill pool work (gateway.workspace_pools); this launch
names personal`. A pool is named by a model's `celgw/<pool>/<id>`, or set by a
profile's `pool:`, the workspace's `review.pool`, or core's `core.pool`. A mapped
workspace never overflows: an `overflow:` naming another pool is refused, and
`gateway.default_overflow` does not reach it. Personal usage must bill personal
agents and work usage must bill work agents, and a spill from one pool into
another would break that. `cel gateway pools --check` gives the same refusal for
each workspace profile or review block that names another pool than its
workspace's mapped one, naming the workspace, the field and both pools.

A workspace not on the map, and core, keep the order a launch always had: a pool
named in the model, then the profile's `pool:`, then `gateway.default_pool`. A
launch whose workspace cannot be told is refused rather than billed to a guessed
pool. A map entry for a workspace this box does not have is a warning, since the
map may be written before the workspace is created.

Until the pools are applied, a plain model name carries no pool and the gateway picks
any account for it: an agent of a work workspace can be paid for by a personal account,
and the other way round, its helpers included. After the apply and the agent's restart
each request names the pool of its workspace.

**Applying the pools.** `cel gateway pools --apply --dry-run` lists each claude
account with the prefix it has and the pool it would get, and changes nothing.
`cel gateway pools --apply` then:

- sends one management `PATCH` per claude account setting its `prefix` to its
  pool (the key on stdin, never through a proxy), so `<pool>/<id>` is served
  only by that pool's accounts. Codex accounts are not touched;
- writes `pools-applied.json` (0600, account ids and pools only) in the
  gateway's state directory;
- switches `force-model-prefix` on the RUNNING gateway, before the first PATCH, with
  its management API (`PUT /v0/management/force-model-prefix {"value": true}`) and
  reads it back. Why the switch and not the file: a running gateway does not read a
  config file moved over its own (measured on cli-proxy-api 8.0.29, claude-facts/q12),
  so after an apply made by rewriting the file a plain `claude-...` id was still served.
  The config file is written afterwards in the gateway's layout, with the same value;
  it is never the step that changes it. An unprefixed claude id is then refused
  (`unknown provider for model claude-...`) - Codex ids are still
  served plain. The order keeps no gap: the switch first (plain names refused), then
  the prefixes (`omp/` is served once its account is patched, then `<pool>/`). A
  switch the gateway refuses changes nothing; a PATCH that fails puts back the
  accounts already patched and the switch, and names what it could not put back. It removes only a
  record it made itself, and only once all is back: a second apply that fails leaves the cut one
  as it found it, to finish or undo;
- under heavy load the gateway may still answer a few plain names in the first tenth
  of a second after the switch is on (measured: 2 and 4 requests, none later). The
  apply has not said that it is done by then;
- ends on a look: `/v1/models` is read with a limit until it lists each pool's ids and
  no bare claude id. Only then is the apply said done; if the limit passes, the last
  line says what is still served and to restart the gateway;
- the record stays in `pools-applying.json` until the last step. An apply and an undo hold
  one lock, `pools.lock` in the gateway's state dir, taken without waiting: an apply or an
  undo that starts while another holds it is refused and changes nothing. The lock is held
  until the apply's last PATCH is over: a killed apply's PATCHes may still land for ten
  seconds, so the cut is not shown while one can. An apply is cut off once `pools-applying.json`
  is there and nothing holds the lock. If the apply is cut off, that lasts until it is
  finished (apply again) or undone (cel gateway pools --undo).
- also writes the config (`force-model-prefix: true`) so the file matches the switch, and
  `cel gateway install` keeps it so. (The other writers of the file - refresh, install and
  rotate-key - still do not switch the running gateway; `cel gateway refresh` does not
  take the file, see docs.)
- forgets the steward's kept model catalog: the bare claude ids become pool ids
  on purpose.

A cut apply is finished by the next `cel gateway pools --apply`: it says in one line that it
finishes the apply that was cut off, and each account keeps the first prefix it had before
the pools (the cut record holds it, and an account only the applied record holds keeps its
own). An unreadable record refuses it before anything is changed.

It refuses, changing nothing, while `--check` has a fault (a workspace or core
with no pool included) or a claude account is in no pool (it would serve whatever
an agent asks for), and a PATCH that fails
leaves `pools-applied.json` unwritten. Only that file turns the forced prefix on:
pools in the box config alone, or a `cel update`, never do.

**What the apply stops serving.** Before the first PATCH the apply works out, from its
plan, what it would stop serving. An id is still served after the apply when it is not a
claude id, or when its pool prefix is a pool with an account in the plan. Every spelling a
launch can have is checked: `celgw/<pool>/<id>`, `celgw/omp/<id>`, `ompgw-claude/<pool>/<id>`,
a bare `claude-...`, and a runtime's alias such as sonnet or opus. A model that is not known
counts as cannot tell, never as fine. What is named, with cel's own words:

- a pipeline run in progress, in every registered workspace: its product, run, step and
  agent. Its Claude requests are refused from then on; the step stops when it times out, by
  the time shown when that is known; its work is kept; start it again after the apply;
- a sandbox agent whose receipt still names an id the apply would stop serving, with the
  same words. A run's agent judges every live sandbox of that name in the run's workspace,
  and names the refused ones; a sandbox that is only unknown is listed on its own;
- a box agent, with the restart it needs. An omp or pi agent is judged by the model its session
  has answered on since its process began, and by its launch only until it has (the list says for
  which agents its launch line had to answer, in `by_line`): a model chosen in
  an open session is what it runs, and its restart line then names that model, so the restart
  does not take the choice back. That line works as it is printed: a launch puts a
  gateway id that names no pool on the workspace's own (for Claude Code a bare id and an alias
  too), and a stale pool in the id (`celgw/omp/...`) is taken out of the line. Where no launch
  would take the model (`opusplan`), the line says so. A Claude Code agent on the box's own login
  is refused by the apply when its profile has no `via: gateway`: the list names it with its
  workspace, its profile and the file that holds the fix (add `via: gateway` there), in the same
  words the launch refuses with. Box agents alone never ask: they are listed
  before and after the apply, and under `--dry-run` too. A lane's model is read from its
  folder's `launch-model` (its restart line does not carry it), when that file is for the
  lane's runtime; a file that cannot be read or parsed is cannot tell. Once pools apply,
  every launch in Rex records the id it runs on with its pool in it, and the agent is judged
  by that: one restarted from its line is not listed by the next apply;
- a Claude Code agent that another account would pay for: on the box's own login, at another
  address, or straight at the gateway with another pool's id. An alias is read by the line that
  says what it stands for (`ANTHROPIC_DEFAULT_OPUS_MODEL`), and an agent that takes its model
  from the owner's settings file is judged on that file's new lines too. The apply refuses
  while there is one;
- an omp or pi agent on a gateway Codex id (`celgw-codex/`, `ompgw-codex/`) holds the key it had before the apply, so it is
  listed as refused, with its own launch words as its restart line, unless its process began after the applied record's time;
  a profile of OpenCode that goes through the gateway is listed once per workspace, since OpenCode cannot start through the
  gateway yet.
- a source that cannot be read (a sandbox receipt that is not JSON, or `cel agent list`
  that fails), named in `unread` with why.

It also says how the owner's own Claude Code stands. When his settings file sends to the
gateway it prints the lines that change, as they are and as they have to be on
`gateway.default_pool`, and asks for his word until the file has them. The address, the token
and the key are in neither block, so that nothing he copies can go over them. A file that
sends to his own login, another address or another provider is said to be left alone, and
gets no lines: an id on a pool is refused there. His running sessions are named by folder;
one that would be refused asks for his word too. Nothing writes his file.

A model may stand there backwards. Claude Code takes only names that begin with `claude-`,
so the gateway lists every other one to it as `claude-fable-5-dd-` and the id written
backwards, and `/model` saves that: `claude-fable-5-dd-6-5-supo-edualc/pmo` is
`omp/claude-opus-5-6`. cel reads it as the id it means, for his file and for an agent. A
model of the Codex accounts is in no pool: its plain id is served after the apply as before,
and an `omp/` before it is taken off. A model name that cel cannot read is never passed over:
cel says that it cannot tell, and the apply refuses until his file, his session or the agent
names one it can. In his file a pool that is not there is refused the same way; an agent or a
session on one is listed as cut off, since the gateway serves that id to nobody.

A run or sandbox that is over is not listed. On a terminal the apply prints the list and
asks one plain yes or no question, default no. Without a terminal and without a
confirmation it refuses, changing nothing, and says to run `cel gateway pools --apply
--confirm <sum>` with the sum the list printed. The sum is of the list shown, and it is
worked out again right before the first PATCH: if it differs, nothing is applied and the
new list is printed. The Accounts screen's Apply shows the same list, from the same cel
answer.

From then on every launch names its pool. omp launches on `celgw/<pool>/<id>`,
pi on `ompgw-claude/<pool>/<id>`, a reviewer on `review.pool` (in the
workspace's `review:` block), core on `core.pool` in the box config's `core:`
block, a profile on its `pool:` ([profiles](profiles.md)) - and each without one
on `gateway.default_pool`. That is for core and for a workspace with no pool of its
own: one that `gateway.workspace_pools` maps bills that pool, and a setting or an
explicit `--model` that names another is refused at launch. Without a mapped pool, a
pool spelled in an explicit `--model` wins. A
sandbox's `--sandbox-models` names `<pool>/<id>`, and `cel profiles` says which
pool, where it came from, the overflow and how many of its accounts are usable.
A gateway Claude launch that resolves to no pool - or names one the box does not
have, a stale `celgw/omp/<id>` included - is refused before a pane spawns. So is
a claude launch with no `via: gateway`: it runs on the box's own Claude login,
which no pool holds, and it is refused before anything moves (its profile gets
`via: gateway`, and the refusal says so). `--check` names each such profile
that a workspace uses - a role binding, a pipeline step's or recurring job's
profile, or a lane's launch-profile; a reviewer's binding is none, since a
reviewer runs on pi through the gateway - so the owner sees it before he applies
the pools. Such a profile does not block a save: `pools set` says it as a warning,
and the dashboard's Check shows it, but `pools --apply` refuses until it is fixed.

**The programs that call the gateway for Claude.** The apply's list also names the
programs cel did not start that send Claude requests to the gateway: each one running
now, by its name and folder, with the Claude requests the gateway's log shows it
sending. A program is one with a connection to the gateway's port, or a client key in
its environment, and not cel's own (a live agent, a `cel-*` unit, or cel itself,
whatever its role mark says), nor a box service that runs in a pane (the gateway's door,
say), with what stands under it. A connection that is closing with no process left to
read is neither a program nor an unread line. Of a chain of programs only the topmost is
named. What cannot be read is said as an unread line. What cel cannot tell is said once
under the list: which program sent a request, a bare Claude id, and a program that hides
its environment from its own user, whose key cannot be compared. cel does not change
their settings: a Claude model needs the pool before it, such as `<pool>/claude-...`.

After the apply, the steward looks at most once an hour, and only once `pools-applied.json`
exists; before that it reads nothing. It mails core the refusals before an account was
picked since the apply, the programs running then, and the models they asked for before
the apply, as far back as the log goes. It mails once per apply, at the first refusal, and
not again for it. The record of what it mailed is
`callers-said.json` in the gateway's state dir, and it holds no key.

A cut apply is not waited for: the steward mails core about it at its next pass, once per cut
(keyed by the time the apply began), and again only for a new cut, or when the mail was not
taken. The mail says when the apply began, which accounts are moved to their pools and which
are not, that an old omp/ name still reaches the accounts not moved whatever pool they belong
to, and both ways out (finish it with cel gateway pools --apply, or undo it with cel gateway
pools --undo). Both are the owner's to run, not core's. The steward starts nothing on a box
with neither record, and it says nothing while an apply or an undo runs.

**The sign-in reading.** Each claude account that could be used (its credential loads and it is not disabled) is
judged from its last quota reading, and says one of four things. `ok`: the reading is there and the login is not
rejected. `needs login`: the provider rejected the login, and the reading says how old it is. `not read yet`: it has
no reading of its own, as on a new box, for a new account, or for one omp answers for (that reading is kept under
omp's key); that is not a failure, so it counts as usable and nothing is said about it. `sign-in unknown`:
the reading failed for it (its reading file cannot be read or parsed, its credential is not in the vault listing, or
the whole reading could not be made). An unknown account is **not usable**: nothing shows its login is dead, and
nothing shows it works. `--check`, `--json` and the Accounts screen name it in a warning (`gateway.sign_in`), and a
pool whose accounts are all dead or unknown refuses `--apply`, saying to try again or to read the quota afresh with
`cel quota --refresh`. A pool with one known good account still applies. `--json` gives each claude account a
`sign_in` field (`{state, read?, why?}`, or null where it is not checked), and lists in `unread` the faults that stand
only because a sign-in could not be read. An apply waits for those; an agent's launch and a bot do not, since the
gateway itself answers if that login is dead.

**A workspace that cannot be checked.** The check reads each registered workspace's settings. A workspace it
cannot read is a fault, not a clean one: a folder that is missing or has no `workspace.yaml`, a `workspace.yaml`
that is not YAML, a settings shape the check cannot read (a `role_profiles` that is not a map, a `repos` or
`products` entry that is not one), a pipeline file that is not YAML, a registry that cannot be read. `--check`
says each one in plain words, with the key at fault where it is known, `--json` lists it in `unchecked` and in
`faults` (so `ok` is false), and `pools --apply` refuses while one stands, including from the Accounts screen,
whose Apply is off whenever `faults` is not empty. A workspace whose settings parse but has one key of the wrong
shape is named with that key, and the checks still answer for the keys that are sound. The reads covered are the
the merged settings and their shape (`runtime`, `role_profiles`, `repos`, `products`, `worker_profiles`,
`profiles`), each pipeline file, each lane's `launch-profile`, and the folders they are listed from.
A `workspace.local.yaml` that is not YAML is not a fault. The merge drops it with a warning, so the check and a
launch both read `workspace.yaml`'s view without its overrides; `--check` says it as a warning (`its overrides are
ignored; checked with workspace.yaml alone`), and its rc and `--apply` are not affected. Mending the file brings back
the launch refusal for a Claude profile with no `via:`.
Three places are not faults. `pools set` saves a workspace that cannot be checked and says it as a warning, since
a save applies nothing and the owner corrects the pools there; once the pools apply, the save does not re-apply
while one stands, and says so. With no pools configured at all, `--check` stays rc 0 and says each one as a
warning, since nothing would be applied. Once the pools apply, a launch of claude from such a workspace is refused,
with the same sentence as the last line of the refusal, and the fix. This is every claude launch from it, with or
without `via: gateway`, since its settings are the ones that would name its pool. A launch of another runtime
(omp, pi, codex, opencode) from it is not refused: those runtimes do not bill the box's Claude login, and the
gateway door picks their pool from the workspace map in the box config, which these settings do not change.
Solo and orchestrator product agents with no profile bound (on the workspace or
the product) warn in `--check` when their workspace runs claude, and name the key
to bind; the apply still goes through. A profile nothing names is declared, not in use, and is no fault. The
pi and OMP model files register each pool's ids with the bare id's metadata,
OpenCode's catalog lists them under `ompgw-claude`, and the steward's catalog
watch counts `<pool>/<id>` as `<id>`, so applying is not read as lost models. A
running agent keeps the id it was launched with: restart it to move it onto a
pool. Run `cel gateway refresh` after applying to register the pool ids at once.

Subagents follow the same rule. An omp agent's subagents take their models from the box's omp `modelRoles` (task, tiny, plan, default and the rest). Once pools apply, each omp launch whose box roles name a Claude model also writes a per-launch `--config` overlay, 0600 and named `<name>.subagents.yml` beside the agent's Rex receipt, that names each Claude role in the launch's pool as `celgw/<pool>/<id>`, so `plan` moves through the gateway into the pool. Codex roles (`smol`, `advisor`) keep their native route: Codex is not pooled yet, and omp keeps the box's own model for every role the overlay does not name. A box with no Claude role gets no overlay and no `--config`. Every Claude role the overlay names must be a model the pool serves (the gateway's model list); a launch whose pool lacks one is refused by name before it starts. The overlay goes with the receipt and when a step or job ends; a herdr-backed agent has no receipt, so its overlay is replaced by each launch of that name. An omp agent with pools applied is refused in a sandbox by name: its subagents' pool roles are not carried into a sandbox yet. Before apply nothing is written and the launch line does not change. A pi agent's subagents inherit its parent's model, which is already the pool's.

`cel gateway pools --apply --json` prints `{ok, applied, changed, refused, faults,
affected, confirm, needs_confirm, list_changed}` instead. `affected` is `{runs,
sandboxes, agents, unread}`, each entry with cel's own `text`; `confirm` is the sum of
that list, leaving out each sandbox's `state` (a sandbox that goes idle does not change the
list the owner was shown; the JSON still carries `state`); `needs_confirm` is true while runs, sandboxes or unread sources need the
owner's word; `list_changed` is true when `--confirm` names a list that is no longer the
one shown. Under `--dry-run` the same object is printed and nothing changes. Only the
owner applies: the verb and the guard both refuse an agent, and
`--apply --dry-run` is refused to agents as well.

A dry run shows its list also while the pools cannot be applied yet (no default pool, no
account that works in a pool, a profile without `via: gateway`): it says why not first,
ends with 1 and gives no sum. `cel gateway pools look [--json]` is the same list for core
and the lead of the product that owns the plane, reading only: they check it against `cel
agent list` in good time, and get no sum to confirm with.

**The door (the pool fence).** A launch that names its workspace's pool is
routing, not a fence: one gateway key reaches every pool, so an agent's
`/model`, an omp subagent's per-call model or a hand-written file could name
the other pool. Once pools are applied, every client goes through
`cel-gateway-door` instead: a box service on loopback (`gateway.door_port`,
8319 by default), watched by the steward like the gateway, in front of it. Each
workspace gets its own door token (minted once, 0600 under the gateway's state
directory, never in a launch line or log), and agents get that token, not the
gateway key. The door takes it as `Authorization: Bearer` (omp, Claude Code) or as
`x-api-key` (pi); a request with two that differ is refused. The door's policy (`door/policy.json`,
token hashes only) maps each token to its workspace's pool. A request whose model is `<pool>/<id>` with
another pool is refused before it reaches the gateway, in the client's own
error shape: `acme's agents bill pool work; this request names
personal/claude-opus-5-5`. An unprefixed claude id is refused `pool_required`.
A workspace not on the map, and core, follow the order above. A full pool's
429 passes through with its text naming the pool; nothing is retried and
nothing overflows. Everything else streams through unchanged. Before pools are
applied the door is not in the path: launch lines are byte-identical to
before. Applying refuses while the door does not answer, and an applied launch
is refused before a pane spawns while it is down. `cel gateway status` and
`cel doctor` say whether it is up. [Every program that asks a model](model-callers.md)
lists each kind, the way it goes and whether it was tried through the door.

The door bounds its own waits. A request body the gateway takes no bytes of for
60 seconds is cut: the request is answered 504 naming the door, and its body slot
is freed. A request that waits 30 seconds for one of the eight body slots is
answered 503, "the model door is busy", rather than queued behind them.

The fence holds for clients that go through it, which is every agent Celestial
launches. Everything runs as one OS user, so a process that reads the gateway
key (`<state>/api-key`) or another workspace's token can still call the gateway
or the door directly: the door keeps honest agents on their pool, it is not a
security boundary against a process trying to get out. CLIProxyAPI 8.0.29 has no
per-client-key pool binding of its own, which is why the door exists.

**Saving the pools (owner only).** `cel gateway pools set` takes the whole pool
settings as JSON, from `--file` or stdin:

```json
{"pools": {"work": ["a1b2c3", "d4e5f6"], "personal": ["0a1b2c"]},
 "default_pool": "work", "default_overflow": "personal",
 "workspace_pools": {"alpha": "work", "beta": "personal"}}
```

An absent key is removed from the box config. The settings are checked exactly
as `--check` checks the file, and invalid settings are refused with the check's
words, writing nothing. A save changes only those keys of the box config,
in one atomic rename: every other key and section, with its comments and order,
is kept. Once pools are applied a save re-applies (the `--apply` path), so each
account's prefix follows its new pool, and the JSON lists the accounts it changed. When
that re-apply would stop serving a run or a sandbox, the save is still kept but the
re-apply waits: the applied pools keep their old membership, cel prints the list, and says
to apply with `--confirm <sum>`. Box agents alone do not hold it back; they are listed for
a restart. `apply_waits` is true while the pools are applied and a re-apply would still
change an account's prefix: `cel gateway pools --json` and the save's `--json` answer carry
it. The Accounts screen then says the saved pools are not in force yet, and its Apply puts
them in force (asking the same question as an apply). `--check` and `--dry-run` change nothing and are open to agents; a save
and `--apply` are the owner's, from his own shell.

**Core's pool.** Core has its own `core_pool` key: a pool name, which is checked
like the others (the name must be in `gateway.pools`) and written to `core.pool` in
the box config. An absent `core_pool` leaves `core.pool` exactly as it is, so a
caller that predates the key changes nothing. `"core_pool": null` (or `""`) clears
it, and core falls back to the agents.yaml default or the box default. The rest of
the `core:` section, its keys and comments, is kept byte for byte. The configured
`core.pool` is reported by `pools --json` whether or not pools are set, and the
Accounts screen sends `core_pool` only when the owner changed it, so a save never
clears a core pool it did not touch. Where agents.yaml gives core its pool, the picker
names that pool and what clearing does: "No core.pool: agents.yaml's <pool>". Removing
the pool core bills says where core lands, as the workspaces' notice does.

A save before apply may leave a workspace or core on no pool, since the owner maps
it next. Once the pools are applied, a save that would leave one is refused: the
re-apply it runs would refuse it too, and nothing is written.

`cel gateway pools --json` reads the whole picture as data, is open to agents,
and exits 0 even with faults: `set`, `ok`, `applied`, `faults` and `warnings`
(each `{field, line}`), `core` (`pool`, and `from`: `core.pool`, `agents.yaml
default`, `box default` or `none`), `default_pool`, `default_overflow`, `pools` with their
members, `accounts` (every gateway account with its pool and whether it is
usable), and `workspaces` (every one on the box, with its `kind`, its `mapped`
pool, the `pool` it gets and `from`: `map`, `box default` or `none`). A workspace
off the map that falls to the box default pool is a warning, not a fault: apply
still goes ahead, and the check names it so the owner maps it or knows it is there.
The accounts carry each account's email, the owner's own surface; the human check
prints none.

**Switching one account (owner only).** `cel gateway account on <id>` or
`off <id>` sets one gateway account's disabled flag through the gateway's own
management API (`PATCH /v0/management/auth-files/status` with `{name, disabled}`,
the call the web panel makes). The key rides stdin and never a proxy, as for the
pools apply. The answer is read back from the gateway's own listing
(`GET /v0/management/auth-files`) after the change, so a change the gateway did not
keep is reported as what is still true. Refused in words, and nothing is sent, when
the id is no account in the vault (an organisation id is named as one), when two
files share the id, when the gateway is down or its list cannot be read, when the
gateway does not list the account's file, or when the account is already in the
state asked for. Claude and Codex accounts both switch; the gateway's status route
serves either.

Before the change the verb asks the question, by provider, pooled, applied and on or
off. The sentences are one table, `tests/fixtures/account-questions.json`, which the
gateway suite runs through the verb and the Accounts dialog reads through its own
test. Codex accounts are never pooled, and an account in no pool is never restricted
by an apply: both say so, applied or not, and never say "until the pools are applied".
A pooled Claude account before an apply loses for every agent on the box, not only its
pool's workspaces; once applied it loses for the pool's workspaces and core, and turning
off the last usable account of an applied pool says who will be refused. Turning an
account on before an apply lets every agent use it, whatever its pool. `--json` prints
`{ok, action, id, provider, pool, disabled, changed, applied, uses, lines, warnings,
sent, read_back, refused}`.

The answer after a change says what is true, in three cases. `read_back: as_asked`:
the gateway's listing reads the account as asked. `not_as_asked`: it reads the account
as it was, and cel says so in its words (refused). `unknown`: the PATCH was sent but the
listing could not be read back, so the account may or may not have changed. A PATCH
whose answer timed out may still have taken effect, and is read back like any other.
The dashboard reads the gateway again after every switch, whatever cel answered, and
says `unknown` as unknown. `--check` reads the same and changes nothing; an agent may
run it, and the guard refuses an agent the switch.

**Claude Code through the gateway.** A `via: gateway` profile on
`runtime: claude` hands Claude Code its whole route in the launch's one
`--settings`: `ANTHROPIC_BASE_URL` is the gateway (the door once pools apply), and
an `apiKeyHelper` prints the token from the file it is kept in, so the token is in
no argument and in no new file. Every other sign-in and provider
(`ANTHROPIC_AUTH_TOKEN`, `ANTHROPIC_API_KEY`, `CLAUDE_CODE_OAUTH_TOKEN`, and the
six switches `CLAUDE_CODE_USE_BEDROCK`, `_VERTEX`, `_FOUNDRY`, `_MANTLE`,
`_ANTHROPIC_AWS`, `_ANTHROPIC_GOOGLE_CLOUD`) is set to nothing there, which
  removes one that a settings file sets. What Claude Code goes by, from the top: the
  launch's `--settings`, the project's `.claude/settings.local.json` and
  `.claude/settings.json`, the owner's `~/.claude/settings.json`, the shell. So a
  file that names another address or token changes nothing for an agent cel starts.
  For a Claude Code already running, cel reads that order (`lib/claude-route.sh`) and says
  where its requests go: the door, the gateway, another address, or the box's own login. A
  set provider switch sends its requests to that provider, whatever the address says, and
  cel names the switch. An address cel cannot read is said as not known, never as the box's own login.
Before pools are applied the model is the bare id the gateway serves today; once applied it is
`<pool>/<id>`, and a launch that resolves to no pool is refused before a pane
spawns. The same goes for a `--model` on the launch and for a lane's remembered
model: an id with no pool, or the alias opus, sonnet, haiku or fable, runs on the
workspace's pool, and `<pool>/<id>` on that one, if this box has it and the workspace
bills it. The launch's one `--settings` keeps the runtime's three hooks and carries
the route's model env (`ANTHROPIC_DEFAULT_OPUS_MODEL`, `_SONNET_`, `_HAIKU_`,
`_FABLE_`, all in the same pool) and the session header
`x-session-id`, the gateway's balancing key. Claude Code reads only the last
`--settings`, so there is never a second one. A claude profile without
`via: gateway` launches exactly as it always did. A claude gateway route cannot
run in a sandbox yet, so a sandboxed claude launch is refused once pools apply,
because billing outside the pools is ruled out.

**The Accounts screen.** The dashboard's Accounts screen (`/accounts`) shows the
accounts, the pools and each pool's usage in cel's words, and builds the pools from
nothing: add a pool by name (lowercase letters, digits and `-`, starting with a
letter; `omp` is reserved), rename it or remove it, move an account into a pool or
out of them, map a workspace to a pool or to the box default, choose the box
default pool, and choose core's pool (a row among the workspaces; "Box default" clears
it). Each account has a switch: turning it off or on asks first, and the question
names the pool and the workspaces it stops or starts serving, with the warnings above.
A switch the gateway does not keep, or cel refuses, shows cel's words and changes
nothing on the page; a switch shows the state read back. The switch is a door of the
dashboard that refuses an agent's dashboard and needs the page's token, as Save does.
Nothing is written until Save, which runs `cel gateway pools set --json`
with the whole draft (an empty pool list or map is removed from the box config).
Removing a pool puts its accounts in no pool and sends its workspaces to the box
default; before Save the screen names where each lands - the default pool by name,
or no pool - since that can be another person's pool. The draft holds only accounts
the gateway lists and workspaces this box has, so Save drops a saved pool member or
workspace map that names neither. Apply runs `cel gateway pools --apply
--json` after a question that lists what it would stop serving (read first with `--dry-run
--json`, the same words the terminal prints). When there is something to confirm, the
button sends that list's sum, and if the list has moved the question shows the new one.
Both are the owner's: cel refuses
an agent, and an agent's request to either dashboard door is refused. The screen
says whether the saved pools are applied or waiting to be applied.

**Holding the apply.** `cel gateway pools hold --why "<reason>"` puts the apply on hold,
and `cel gateway pools lift` ends that. Core, the owner and the lead of the product that
owns the plane may do either. While it stands, `--apply` changes nothing and says who
placed the hold, when and why; a save on a box with applied pools is kept and applied to
nothing; the Accounts page says ON HOLD with the same words, and its Apply button is off
whatever the faults say; and `cel doctor` names it. A dry run still shows its list. A hold
has no end: it stands over a restart and an update until it is lifted, and a hold file
that cannot be read counts as a hold. Only the owner goes past one, at a terminal in his
own shell: `cel gateway pools --apply --despite-hold <id>`, which says the reason first
and is written to `pools-hold-history.jsonl`. The undo is never held. A box that is rolled
back to a cel from before this knows no hold.

**Undoing the pools.** `cel gateway pools --undo --dry-run` says what it would
change and changes nothing: each claude account with the prefix it has and the
one it goes back to (the `prefix_before` the apply recorded, `omp` for an
omp-scope account), any account changed or added since the apply, and any gone,
named and left alone. `cel gateway pools --undo` asks on a terminal (default no;
`--yes` skips the question). It then:

- reads the first prefix of every account in `pools-undo.json`, `pools-applying.json` and
  `pools-applied.json` (whichever are there; the first record's row wins for an account two
  of them hold), writes them into `pools-undo.json` in one write, and removes the other two,
  so the pools read as not applied from then on, and a second apply refuses until the undo is
  finished. An undo holds the same lock as an apply: one that starts while an apply runs is
  refused and changes nothing;
- switches `force-model-prefix` off on the running gateway (the same management switch as
  the apply), so a bare id is served from then on, then writes the config with the same
  value. The order: the switch, the config, then each prefix back, then the look; the look
  is what says the undo is done;
- puts each prefix back, one management PATCH per account, writing down each one
  that is done. A PATCH that fails is named and the others go on;
- forgets the kept model catalog and refreshes pi's and omp's model files, then
  removes `pools-undo.json`.

A run cut short leaves `pools-undo.json` behind; the next `cel gateway pools
--undo` finds it and finishes, and says which accounts were already back. Nothing
here needs a model, an agent or the dashboard: the old names are served again as
soon as the config and the prefixes are back, and the command says when.

Your own Claude Code settings file (`~/.claude/settings.json`) is read too, and the undo names the lines of it that go back to plain names:
a model line on a pool that no account keeps, which the gateway now refuses with a 400. A file that sends to the door also needs its address
and its key back to the gateway's, since the door refuses a plain name; the key is named, never shown. Nothing is written to that file: put
the named lines back yourself, then start each open Claude Code session again (`claude --continue` or `--resume`): `/model` does not bring a refused session back.

The door is not used after an undo: a launch goes to the gateway itself with its
key, as before the pools. The door service keeps running and stands idle; its code
and its policy are untouched. An agent still sending through it names a pool the
gateway no longer serves, so it is restarted, not fenced. The next
`cel gateway pools --apply` rewrites the door's policy before it uses the door again.

After the undo the command names the agents to restart, core first, each with
its own line, respelled for the pools being off: Claude Code takes the bare id,
omp `celgw/omp/<id>` (its omp-scope route, which needs an account with the omp
prefix: the one `prefix_before` gives back), and Pi `ompgw-claude/<id>`. A lane
keeps its model in its folder's `launch-model` file; its line carries the
respelled `--model`, which a launch reads first. The by-hand way, for a record
that is missing or cannot be read: in the management panel put each claude
account back to the prefix it had before the apply, then set
`force-model-prefix` to false with `cel gateway refresh`.

An omp or pi agent on a gateway Codex id is named too, with its own launch words, but only after an apply that was completed: a
cut-off apply never rewrote the model files. The Codex key or address such an agent holds is the one from before the apply, which
the undo does not give back.

A second apply after an undo works as the first did: the record is written again,
and a re-apply keeps each account's first `prefix_before` (the prefix it had before
the pools, not the pool it was moved from), so the next undo returns every account
to that first prefix.

**Quota per pool.** No provider window is per pool, so once `gateway.pools` is
set `cel quota` shows each pool as its member accounts' windows plus the
gateway's own word on which are cooling down (the `unavailable` and
`next_retry_after` its management API reports per credential, read with the
existing management key on loopback). Each vault row gains a POOL column (`-`
for an account in no pool), and a POOL section follows the accounts:

```
  POOL       ACCOUNTS               STATE
  work       a1b2c3 d4e5f6          1 of 2 usable (d4e5f6 disabled) · tightest 5h 87% (a1b2c3) · cooling none · overflow -> personal
  personal   0a1b2c                 FULL until 15:40 · 1 of 1 usable · tightest 5h 100% (0a1b2c) · cooling 0a1b2c until 14:40
  not in a pool: widget-lead - Claude Code on this box's own Claude login, outside the gateway
```

An account is *out* when the gateway has it cooling or an account-wide window
(no model scope) is at 100%; a scoped window at 100% (`7d Fable`) refuses only
that model, so it shows as the tightest window and never fills a pool. A pool
is FULL when every usable account in it is out, or it has none usable; it
comes back when its first out account does (the later of that account's
cooling and its spent windows' resets). `overflow ->` names the default
pool's `default_overflow`. Overflow counts (`served work's overflow 2 times
today`, `overflowed to personal 2 times today`) are read from `overflow.jsonl`
in the gateway's state directory, which only the pool door writes: a row
counts when its `reason` is `model_cooldown` or `unusable` and its `at` is
today. With no such file nothing is said about overflow. Claude Code agents
launched through the gateway by Rex are grouped by the requested pool in
their live launch receipt, not today's profile or the pool that served an
overflow request. A bare gateway model is shown without a pool. The
*not in a pool* line lists host Claude Code agents with no recorded gateway
route; older launches must restart to publish one. Sandboxes are excluded;
a roster that cannot be read says `unknown`. Until `cel
gateway pools --apply` has run, the gateway still serves every account to
every agent, so the POOL section is a preview and says, in one line under
the pools, that they are set but not applied.

`cel quota --json` gains `pools` - per pool `name`, `default`, `overflow`,
`total`, `usable`, `state` (`free`, `full` or `unknown`), `full`,
`resets_at`, `tightest`, `cooling`, `cooling_unknown`, `unusable`, `out`,
`accounts` (account ids, never emails), and `overflow_today` (`served` and
`sent`, by pool) only when `overflow.jsonl` exists - plus
`pools_applied`, `gateway_claude_agents` (name, model and pool, `null` pool
for a bare gateway model), `agents_not_in_a_pool` (both lists `null` when
the roster cannot be read), and each vault row in `subscriptions` carries `pool`. Once pools are
applied, the steward's `subscriptions` step raises one `blocked` item per
full pool to root (`pool-<name>`), naming the accounts that are out and the
reset, and clears it when an account in the pool is free again; before that
no pool refuses anyone and it says nothing about pools (each spent account
is still said on its own). With no `gateway.pools`, `cel quota`, its JSON and
the steward are exactly what they were before pools.

**Rotating the client key (owner only).** A running agent keeps the key it
was launched with, so the key is replaced in stages, with no downtime:

```bash
cel gateway rotate-key --stage    # mint a new key; the gateway accepts old + new; new launches get the new key
cel gateway rotate-key --status   # who still holds the old key (name, pid) and the exact restart for each
cel gateway rotate-key --finish   # refused while anyone holds the old key (--force cuts them off); old -> 401
cel gateway rotate-key --abort    # before --finish: the old key becomes the only key again
```

`--stage` checks that both keys get HTTP 200 from `/v1/models` before
`api-key` changes. The old key waits in `api-key.previous` until `--finish`,
which confirms the old key now gets 401 and the new one 200. Restart the
holders in the order `--status` prints, with root and core last. Reviewers
finish their round on their own. Holders are matched by the sha256 of the
key in their `/proc` environment, and no key value is ever printed. Staging,
finishing and aborting are refused to agents. Run them from your own shell.
Any agent may read `--status`.

**The pinned release has a floor: 8.0.22.** `agents.yaml` pins CLIProxyAPI
8.0.29. Releases before 8.0.22 can bench a Claude account until the monthly
billing reset after a single 429 that carries an overage claim (upstream
#6465), so on a box with several accounts the pool shrinks for weeks. A
scratch run confirmed it: 7.3.14 never went back to the account inside 60s,
while 8.0.29 went back after the 3s Retry-After plus jitter. The config this
writes is unchanged. v8 reads the legacy layout as it is and does not rewrite
it on load, and the account files keep their names. Bumping the pin does
**not** upgrade a box that already has the gateway: setup keeps any base tool
already on `PATH`. Moving a box over is a deliberate step:

```bash
CEL_ROOT=<checkout> bash -c '. "$CEL_ROOT/lib/common.sh"; . "$CEL_ROOT/lib/install.sh"; install_pinned_binary base_tools cli-proxy-api'
cel services restart cel-auth-gateway
```

To roll back, copy the 7.3.14 binary back over `~/.local/bin/cli-proxy-api`
and restart the service. Restore the vault only if it is damaged, because
OAuth refresh tokens rotate and an old copy of a file holds tokens that are
already retired.

**After a reboot.** CLIProxyAPI fetches its model catalog only when it
starts (from `raw.githubusercontent.com`), and when that fails it keeps the
catalog built into the binary, which lacks every newer model. A user manager
has no `network-online.target`, so after a boot the gateway can start before
DNS works and serve fewer models: an agent on one it dropped fails every
request. The steward watches what `/v1/models` serves (its `gateway_catalog`
step). It keeps the models the gateway served at its fullest, in
`catalog.json` in the gateway's state directory, with the run of the gateway
that served them. Models that go missing within that same run cost no restart:
that run did fetch the catalog, so the gateway took them off itself, because the
provider refused a model or every account for it is at its limit or switched
off. You get one routine notice, and they come back by themselves. Nothing is
looked at while an apply or an undo of the pools runs or is cut off, and the
kept list starts afresh after one. When a gateway that started anew lacks some:

- while the catalog host does not resolve it waits, since a restart could
  not fetch the catalog either. Past `CEL_GATEWAY_DNS_WAIT_S` (default 600
  seconds) you get one routine notice naming the missing models. The gateway
  keeps serving what it has.
- once the host resolves, it restarts the gateway once - through its user
  unit `cel-auth-gateway.service` when that is what runs it, else its
  box-service pane - and tells you (the same notice, updated) and core.
- if the list is still short at the next tick after that one restart, it
  looks once more a tick later (a gateway restarted moments before may still
  be loading its catalog), then tells you once more and never restarts the
  gateway again for this loss. With the host resolving, the catalog itself
  lists fewer models now, and the shorter list is what it keeps from then
  on.

Every model back clears it. `cel gateway logout` forgets the kept list:
dropping an account drops its models on purpose. An account dropped any
other way (its file deleted by hand) looks like a loss: one notice, and at the
gateway's next start one restart, after which the shorter list is kept. So,
rarely, does a logout that lands while a tick is reading `/v1/models`: that
tick can write the old list back after the logout forgot it.

Its accounts land in the same places the signed-in
[subscriptions](profiles.md#subscriptions) do: the
QUOTA view's `via gateway` section, the dashboard's Subscriptions card, and
`cel gateway status --json` - one row per account, carrying `source: gateway`
and its vault file's name (`file`).
