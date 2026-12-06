### Changed
- PR reviewers run only the tests that exercise what a PR touches, never a repo's whole gate or a whole slow suite: CI runs the full gate on every head, and reviewers read it with `cel pr checks`. A finding that needs a long run says what to run, for the author or orchestrator to run. This keeps the shared box's load down while several products' reviews run at once.
