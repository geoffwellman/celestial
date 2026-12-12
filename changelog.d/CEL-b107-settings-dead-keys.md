### Added
- `cel doctor` names every setting that does nothing, with the line to delete: `tools:` and `review.runtime` in a workspace file, and `classifier.provider`, `classifier.model`, `classifier.router.min_confidence`, `console.router.min_confidence` and `gateway.broker_port` in the box config. A clean file stays quiet, and no provider key is ever printed.
- `cel doctor` names the old names still read - the box `gateway.gateway_port` and the `console:` section - and says they stop being read at v0.7, as `host:` and `worker_profiles:` already do.
- `docs/settings.md` gives the defaults and readers of the memory thresholds, `fleet.cache_secs`, `gateway.omp_exclude`, `gateway.omp_include_all` and `repos[].prefix_aliases`, and lists every dead and legacy name.

### Changed
- `cel ws new` no longer writes a top-level `tools:` key.
- A reviewer launches on a `review:` block that holds only a retired key; the block is what counts, not a runtime or a model. `cel agent start reviewer` no longer comments on `review.runtime`, which reviewers ignore: `cel doctor` names it.
- `cel update` moves the classifier's provider key from `console:` to `classifier:`, so the key is kept in one place. `console:` keeps its other keys for a rollback.
