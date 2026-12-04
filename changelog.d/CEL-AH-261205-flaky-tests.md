### Fixed
- `cel run reviewer`, `cel preview` and `cel run member` no longer fail now and then with "could not check out" under git 2.54 or later. The fetch just before the new worktree is made no longer starts git's background maintenance, which could prune the worktree's half-made entry while `git worktree add` was still writing it.
