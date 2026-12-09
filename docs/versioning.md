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
