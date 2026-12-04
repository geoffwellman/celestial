### Changed
- `cel gc`'s reviewer, review-checkout and empty-pane passes now run in Rust, with the same keep and close decisions and the same output. GitHub PR lookups for worktrees, reviewers and review checkouts are sent as one GraphQL query per gh account per sweep, instead of one `gh` call each. A repo the batch can't answer is read as before.
