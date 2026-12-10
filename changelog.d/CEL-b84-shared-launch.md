### Added
- One shared agent's job, launched for one product (b84, second part): `cel agent start reviewer --repo <repo> --pr <n> --shared <name> [--qa <focus>]` starts a fresh session for the PR and head that product's record of the agent is launching, and refuses any other. The session is named `<name>-j<n>`, reads and signs as the PR's review (or QA) alias, stands in a checkout of its own at that head under `.cel/shared/<name>/<product>/`, keeps pi's own memory in that job's folder so none of it carries over, and keeps one memory file per product, made with three sections when the product has none. It runs on the workspace's own reviewer or QA model. It is refused, in plain words, when the record launches no job or another PR's, when the PR's own reviewer is live, when the box's agent budget is full, and for a name you have not declared or have stopped. Nothing dispatches jobs yet (docs/shared-agents.md).
- A shared agent's job is kept to its own product and its own job: the guard lets it read and write only its product's memory file and its own job's folder, and refuses its reads, edits, searches and shell lines - a recursive `grep`, `rg`, `find` or copy from a folder above included - that reach an earlier job's folder, another product's folder under `.cel/shared/`, or the box's shared folder.

### Changed
- `cel pipeline adopt` checks a pipeline against your shared agents as `cel pipeline run start` does: a step owned by a shared agent you have not declared adopts no PR.

### Fixed
- The guard's rule on your shared agents file no longer refuses writes to a repo's own files under a folder named `cel/shared/` on a line that names neither `XDG_DATA_HOME` nor `.local/share`; every spelling of the box's data folder is still refused.
- `cel pr land`'s local gate never runs in a shared agent's job checkout.
