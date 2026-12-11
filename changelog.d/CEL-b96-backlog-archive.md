### Changed

- `cel backlog list` shows the open items by default (proposed, ready, building, built, rejected), with a count of the done ones and `--done` to show them. The Backlog screen opens on open items and has a Done choice with the count.
- Accepted and dropped items older than the product's age move to `backlog.archive.yaml` beside the working file, whole, with their verdicts, links and history. Nothing is deleted. The age is `archive_after_days` in `workspace.yaml` (7 by default, per product or for the workspace). Each accept or drop runs the pass for its product. `cel backlog archive [--older-than Nd] [--dry-run]` runs it by hand.

### Added

- `cel backlog archive` and `cel backlog restore <id>` (the lead seat). A restored item comes back open, unbuilt and last in rank.
- `cel backlog search <words>` finds an item by its id or its words, in the working list and the archive. `cel backlog show <id>` finds an archived item too; `cel backlog list --archived` lists the archive.
- The Backlog screen has a search box, which finds archived items, and the Done choice.

### Fixed

- Item ids are never reused: a new item's id is past every id in the archive, even if the working file's counter is lost. A move between the two files that is cut short by a crash is finished by the next archive or restore, with no item lost.
