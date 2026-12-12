### Added
- `cel doctor` names every setting that does nothing, with the line to delete: `review.runtime` in a workspace file, and `classifier.provider`, `classifier.model`, `classifier.router.min_confidence`, `console.router.min_confidence` and `gateway.broker_port` in the box config. A clean file stays quiet, and no provider key is ever printed.
- `cel doctor` names the old names still read - the box `gateway.gateway_port` and the `console:` section - and says they stop being read at v0.7, as `host:` and `worker_profiles:` already do.
- `docs/settings.md` gives the defaults and readers of the memory thresholds, `fleet.cache_secs`, `gateway.omp_exclude`, `gateway.omp_include_all`, `repos[].prefix_aliases` and a workspace's top-level `tools:`, and lists every dead and legacy name.

### Changed
- A `review:` block holding only a retired key counts as declared, so `cel agent start reviewer` asks for `review.model` rather than saying the workspace declares no review block; the policy agents read names a reviewer launch only when `review.model` is set. `cel agent start reviewer` no longer comments on `review.runtime`, which reviewers ignore: `cel doctor` names it.
- `cel update` moves the classifier's provider key from `console:` to `classifier:`, so the key is kept in one place. `console:` keeps its other keys for a rollback.
