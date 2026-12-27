# Versioning & updates

Celestial follows [semver](https://semver.org); `VERSION` + `v*` tags are the
truth and every release is announced on
[GitHub Releases](https://github.com/geoffwellman/celestial/releases) with
notes from [CHANGELOG.md](../CHANGELOG.md) — **Watch → Custom → Releases** to get
notified. On the box, `cel version` tells you what you're running as
`celestial v0.5.0+31 (d43910c, main)`: the nearest tag, **the commits since
it**, the sha and the branch — the `+31` is the part people quote, because a
version alone says v0.5.0 for thirty-odd merges.

Cutting a version of celestial is the same verb every other product gets
([Releasing a product](releasing.md)): `cel release celestial <x.y.z>`, or
**Run workflow** on the Release workflow in the Actions tab, whose `cut` job is
"Open the version bump PR". It opens a reviewed `release: v<x.y.z>` pull
request, and merging it tags `v<x.y.z>` and publishes the Release; the
[release checklist](release-checklist.md#cutting-a-version) has the full
sequence. A change
worth a changelog line adds its own `changelog.d/<branch>.md` — first line the
category heading (`### Added`, `### Changed`, `### Fixed`, `### Removed`), the
rest the entry — and the cut assembles those fragments into the section and
deletes them, so two open pull requests never edit the same `CHANGELOG.md` line.

A box follows one of two **channels**, set in `~/.local/share/cel/config.yaml`
(box-level, created 0600) and switched with `cel update --channel
main|release`:

```yaml
update:
  channel: release      # release (default) | main
```

On `release` — the default, and what you want unless you are working on the
plane itself — `cel doctor`, the steward and `cel update --check` compare you
to the newest release tag and `cel update` lands on it. On `main` they compare
you to `origin/main`: `--check` names how many commits are ahead of your
build, lists their subjects oldest first and the `[Unreleased]` notes you
haven't got, and `cel update` fast-forwards to main's tip. Both channels
refuse to touch a dirty tree or one that is off `main`, record where they came
from, and undo with `cel update --rollback`.

An update that moved the plane then re-links, syncs every workspace, restarts
the dashboard and the pages servers, updates the agents and runs doctor. It
does all of that even when what reads its output stops reading (`cel update |
grep ... | head`): its output is copied, whole, into
`~/.local/share/cel/update/last.log` (readable by you alone; the run before it
is kept as `last.log.1`), so a filtered run hides nothing for good.
The restarted dashboard must serve the installed commit - its `/api/version`
names the commit it was started from - and one that does not is said, and
root is told once, until an update or `cel doctor` finds it current again; `cel doctor` names a dashboard serving another commit than
the installed plane, with both.

`cel update` also brings every installed coding agent up to date with the
updater `agents.yaml` names ([Runtimes](runtimes.md#runtimes)), Pi extensions to their
pins, and npm tools and gateway registrations, unless `--skip-agents` is
given; `--components` runs only that step. The agents' safety settings -
codex's `disabled_tools` for REA's tools that run a program, and Claude's
guard hook and its matcher - are settings, not agents: every `cel update`
sets them, `--skip-agents` or not, and restarts nothing. An agent named in the box
config's `update.hold` (or `CEL_UPDATE_HOLD`) is reported and left alone, an
updater that "succeeds" while still behind counts as a failure, and the old
version is recorded for `--rollback`. An agent `agents.yaml` pins on purpose
(`update.pinned`, with the reason) is behind only when it is off its pin: a
newer published release is one line under Pinned exceptions, never a
failure. `--check --agents` compares installed agents with their latest
releases, and pinned ones with their pins.

`cel update` exits 0 when everything completed and 1 when part of Celestial's
own update did not. When Celestial itself completed and only third-party
CLIs (the coding agents above) did not update, its last line names each with
the version it stayed on and says Celestial completed, and it exits 2. Every
non-zero exit means "not done": rerun `cel update` once the cause is fixed.

`--restart-orchestrators` restarts the
idle orchestrators still on an older launch line, resumed. The steward checks
once a day and tells you when a release (or new main commits) is waiting; it
never updates Celestial itself.

## Holding updates

A quiet period is a **hold**: `cel update hold --why "<reason>" --until <when>`
keeps `cel update` off this box until `<when>`, so that nobody installs over
it by forgetting it. `<when>` is an ISO time, a `HH:MM` (today while it is still
ahead, else tomorrow), or `+<n>h` / `+<n>d`. A hold always has an end, and it
is refused when that end is in the past or more than seven days off. One hold
stands at a time. `cel update hold` with no arguments shows it.

Core, the owner (from his own shell or the dashboard) and the lead of the
product that owns the plane (`<product>-lead`) place one. Whoever placed it
changes its reason or end; whoever placed it, core or the owner lifts it:
`cel update lift [--why <reason>]`. Anyone else is refused, and the refusal says
who may.

While a hold stands, every form of `cel update` that changes something - plain,
`--skip-agents`, `--restart-orchestrators`, `--channel`, and the steps a running
update starts - stops before it writes, fetches or logs anything, and exits 1.
Its last line names who placed the hold, why, until when and who can lift it.
An agent, core, a script and a timer are refused alike. `--check` and `--check --agents` go on and
name the hold. `--rollback` goes on too and says that the hold stands, since a
rollback is a repair. When it goes back to a build from before holds existed, that
build would update over the hold, so each agent that may update is told by mail
before the move, and the rollback's last line says it too: do not run `cel update`
until the hold's end. A line that names two modes (`--check --rollback`, `--rollback --components`)
is refused with or without a hold: a line takes one mode. `cel setup` installs no other version of cel while a hold
stands either; it stops at that step, so the steps after it do not run.

A hold can be placed while an update runs. The update looks again as the last thing
before it moves the plane, and stops there when a hold stands: nothing has moved, and
what it fetched or built stays for the next one, and `cel update --rollback` still goes
back to where it did before. An update that finds nothing to move looks again before it
goes on to the agent programs. One that is past that point finishes. `cel update hold`
says so when it finds an update running.

Only the owner updates in spite of a hold, and only by naming it:
`cel update --despite <id>`, the id the refusal shows. That update is recorded in
`hold-history.jsonl`, beside the hold, with its time and the versions it moved
from and to; when nothing moves (nothing to pull), from and to are the same, since
the update still reconciles the box.

A hold ends by itself at its end: from then on `cel update` reads it as no
hold. The steward takes the expired file down at its next tick, writes `ended`
to the history, and tells each agent that may update - core, the plane
product's orchestrator, its lead and its live lanes - once. Placing, changing
and lifting are told the same way, by `cel inbox`, once each, when they happen.

It is seen in `cel version` (one line while it stands), in `cel doctor`, in
`cel update --check`, and on the dashboard, where its update line says the hold
instead of offering an update. The dashboard gives the end of the hold with its
date when that is not today, in the box's zone.

The state is `~/.local/share/cel/update/hold.json`, written whole and renamed,
with `hold-history.jsonl` beside it. A hold file that is there but cannot be
read or parsed refuses every changing update and says so: it is never taken for
no hold. `update.hold` in the box config is another thing: it pins single agent
programs (see Agents above), and `cel update hold` is what keeps the box still.
