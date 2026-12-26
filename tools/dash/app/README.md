# The dashboard app

The factory screens of `cel dash`, in React on UI SDK (`@ui-sdk/core` and
`@ui-sdk/react`, both pinned to `0.1.0-beta.24`). `tools/dash/server.mjs`
serves the build in `dist/` at `/` and at each screen's path (`/pipelines`, `/accounts`,
`/runs`, `/inbox` (the Inbox was `/decisions`, which still opens it, with its query), `/backlog`, `/risk`); the classic page stays at `/classic` for one
release. Each screen reads one feed in `tools/dash/v2.mjs`: the home
`/api/v2/home` (Home itself draws only cards with something in them, from that feed and
the Decisions, Runs, Accounts, shell and since feeds), Decisions `/api/v2/decisions` (every open record of `cel decide
list --json`, routine notices included for the screen to keep apart, and owner
to-dos, `todo: true`, shown as their own kind), Activity `/api/v2/news` (the activity
rows with backlog items added or built, finished runs and routine notices, newest first, each
row naming its PR, item, run or card; `seen` is when this browser last looked, set by
`POST /api/v2/seen`), Risk
checkpoint `/api/v2/checkpoint` and its parts (each workspace's `.cel/checkpoint/*.jsonl` as
`tools/checkpoint/gate.py page` gives it, read only, cut to what the page shows by `tools/dash/risk.mjs`: the shape
`docs/checkpoint-feed.schema.json`, every number the same as `cel checkpoint
gate`'s), Backlog `/api/v2/backlog`
(each workspace's `cel backlog list --all --json` with each linked PR's
recorded reviews, plain and extra slots, from `.cel/solo-reviews.json`, read
only; a failed refresh keeps the last good read for at most 5 minutes, marked
stale). The first answer holds only the open items, as rows (the fields the list,
filters, sorting and counts draw), each product's counts of its done and archived
items, the workspaces' read state, and a `stamp`: a short hash of the whole feed's items (everything the parts are cut from),
computed once per feed. A part is asked again only when the stamp moves or after a failure, so an unchanged backlog is not read
again for every new first answer. Its parts are asked for when wanted:
`/api/v2/backlog/list?ws&part=done|archived|all|week` (the finished items, the
archive, every item for the palette, the week's verdicts), `/api/v2/backlog/item?ws&product&id`
(one item whole, with its why, criteria, linked PRs, verdict and history: 200; 404 only once that workspace's backlog and archive
are read and hold no such item, or the first answer does not name the workspace; 503 with words while either is still being read
or could not be read) and
`/api/v2/backlog/search?ws&q` (the search over every item, as rows). Accounts `/api/v2/accounts` (the box's gateway accounts and pools as
`cel gateway pools --json` gives them, each pool's usage as `cel quota --json`
gives its `pools`; the server passes on only the fields the screen names, so no
token, key or vault path reaches the page; Save and Apply post the pool settings
to `/api/v2/accounts/save` and `/api/v2/accounts/apply`, which run `cel gateway
pools set --json` and `cel gateway pools --apply --json` - the owner's: cel
refuses an agent, and guard.sh refuses an agent's request to either door),
Runs `/api/v2/runs` (each workspace's `cel pipeline run list
--latest 20 --json` and `cel pipeline validate --json`: every run not done,
and the latest finished ones), one run `/api/v2/run` (`cel pipeline run show
--json`), and a step's agent terminal `/api/v2/run-pane`. Nothing reads a
run's folder: the record is the CLI's to read ([pipelines.md](../../../docs/pipelines.md#seeing-a-run-on-the-dashboard)).
Decisions answers through the classic panel's route, `POST /api/decide`, with
the page's control token.

## The build is committed

A box installs and updates from git (`cel setup`, `cel update`) and runs the
dashboard as it pulled it, so `dist/` is committed with the sources. Nothing
on the box runs npm, Vite or the network for the dashboard, and a box with no
node toolchain beyond the `node` that runs the server serves the same page.
CI rebuilds `dist/` from the lock file and fails when it differs from what
is committed.

After changing anything under `src/`, `index.html` or the configs:

```sh
cd tools/dash/app
npm ci --ignore-scripts
npm run typecheck && npm test
npm run build          # rewrites dist/; commit it with the change
```

`npm test` runs the ui-sdk skill's checks in jsdom: the agent test (every
control named, and used through `createAgent`), the keyboard and focus walk,
and how a source that is loading or unavailable reads.
`tests/dash-app.test.sh` serves the committed build from the real server and
walks it with real keys in headless Chrome, in both color schemes.

The worker count and the find wait are set for a shared box, and both are
suite-level on purpose. Do not change them to make one slow test pass, and
do not add a per-test timeout: the slowness is CPU contention that every
worker shares, so a per-test timeout only waits longer under it.

- Workers (`vitest.config.ts`, `maxWorkers`): the default is the core count
  minus one. Above full load (the one-minute load average over the core
  count) the count is `max(4, cores - 1 - round(load - cores))`, never more
  than the default, so a loaded box never gets more workers than an idle one.
  Measured on a load-20 box: 9 workers took 99.6 s with a test timed out; 4
  workers took 79.8 s, all green. Below full load the default stays.
- Find wait (`src/test/setup.ts`, `asyncUtilTimeout`): every `find*` waits up
  to 5 s, not Testing Library's 1 s. Each test file runs in a fresh worker, so
  its first render is cold: a file's first find took 1.2 to 1.6 s with three busy
  loops running, and the finds in that run had a median of 0.58 s and a 90th
  percentile of 0.91 s. 5 s is more than three times the worst of those. A
  missing element still fails, only later.

## A preview of a dashboard PR

`tools/dash/preview.sh --host <host> --port <port> --data <dir>` serves a
checkout's own dashboard - its `server.mjs` and the `dist/` it commits - on
fixture data, so a dashboard change can be used in a browser before it lands
(a QA agent's `cel serve preview --qa`, or anyone's `cel serve preview`). It
makes a world of its own under `<dir>/world` from `tests/fixtures/dash-v2`,
afresh at every start, its times moved to now: two workspaces (`alpha`
building `widget`, `bundle` building `gadget`) with their agents, open PRs,
decisions, backlog, checkpoint record, pipeline, runs and shared agents, so
every screen has something on it. The server runs under `env -i` with that
world's HOME, registry, inbox and state, and `cel`, `gh`, `herdr` and `rex`
are stand-ins that answer from it (`tools/dash/preview/standin.mjs`, every
call logged to `<dir>/world/calls.log`): nothing live is read, nothing
outside `<dir>` is written, no forge or provider is asked, and the box's own
dashboard is never touched - the preview never goes through `cel dash`.
Answering or dropping a decision takes it off the list and mail lands in the
world's inbox; saving a pipeline or the gateway pools, starting a run and anything that would
start or drive an agent is refused in words the page shows. A product with
no pipeline file shows no example pipeline here, since the stand-in reads no
YAML.

A workspace that builds Celestial declares it as the `preview:` block of its
`celestial` repo entry (beside the entry's `name` and `url`):

```yaml
repos:
  - name: celestial
    preview:
      cmd: "tools/dash/preview.sh --host {host} --port {port} --data {data}"
      url: "http://{host}:{port}"
```

No `setup:` (the build is committed) and no `seed:` (the script makes its own
data). It needs `node`, `yq` and `python3` on the PATH `cel serve preview`
passes on, as `cel dash` does. `tests/dash-preview.test.sh` runs it from a
copy of the checkout, and through `cel serve preview` with exactly this block.

## Design skill pin

The design pass (factory plan P4, PR 6) uses the `impeccable` skill. It is
not installed anywhere yet; this is the version the pass is to use:

- Source: `github.com/pbakaus/impeccable`, Apache-2.0
- Commit: `fd00b34ef636a3b69b82e500b18370664dc9274e` (main, 2026-12-05)
- `SKILL.md` (version 4.13.1), SHA-256 per harness copy at that commit:
  - `.omp/skills/impeccable/SKILL.md`: `ac2c5f4bdd65671aee8c0e1b2817688325f9dc47d40ac97cf9d7cdb238d92cc6`
  - `.pi/skills/impeccable/SKILL.md`: `07aba7a16ed5426aa9b5c9f2fc564dfd0a9b29da3ce293bf6627b1a5cc9f9506`
  - `.claude/skills/impeccable/SKILL.md`: `0fd732f6f72709c34989b6b1f2b0e462755aeae51877cb0c2b8d24b2682020ab`

Its scripts run a prebuilt engine binary that ships beside them or is
downloaded on first run; review that before installing it on a box.
