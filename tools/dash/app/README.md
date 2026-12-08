# The dashboard app

The factory screens of `cel dash`, in React on UI SDK (`@ui-sdk/core` and
`@ui-sdk/react`, both pinned to `0.1.0-beta.24`). `tools/dash/server.mjs`
serves the build in `dist/` at `/` and at each screen's path (`/pipelines`,
`/runs`, `/decisions`, `/backlog`, `/risk`); the classic page stays at `/classic` for one
release. Each screen reads one feed in `tools/dash/v2.mjs`: the home
`/api/v2/home`, Decisions `/api/v2/decisions` (every open record of `cel decide
list --json`, routine notices included for the screen to keep apart, and owner
to-dos, `todo: true`, shown as their own kind), Risk
checkpoint `/api/v2/checkpoint` (each workspace's `.cel/checkpoint/*.jsonl` as
`tools/checkpoint/gate.py page` gives it, read only: the shape
`docs/checkpoint-feed.schema.json`, every number the same as `cel checkpoint
gate`'s), Backlog `/api/v2/backlog`
(each workspace's `cel backlog list --all --json` with each linked PR's
recorded reviews, plain and extra slots, from `.cel/solo-reviews.json`, read
only; a failed refresh keeps the last good read for at most 5 minutes, marked
stale), Runs `/api/v2/runs` (each workspace's `cel pipeline run list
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
