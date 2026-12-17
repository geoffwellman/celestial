### Fixed
- `cel gateway pools --check` and `--apply` no longer say core has no pool when the pool is set in agents.yaml `defaults.core.pool`. They now look in the same two places a core launch does.
- Tests now prove that the model door never cuts a request body that keeps arriving slowly, and that a client dropping mid-body gives its slot back at once.
