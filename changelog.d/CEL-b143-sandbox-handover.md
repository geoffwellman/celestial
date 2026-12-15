### Added
- A pipeline step that runs in a sandbox and hands over its PR now gets that PR from the engine. The engine brings the step's run branch (`pipeline/<run id>`) out of the sandbox itself: it bundles the branch, checks it against the run's owned files, pushes it and opens its PR (b143). A later round of the same run updates the same PR. The branch is checked against the base commit it was cut from, recorded when its sandbox was made, so origin's main moving on does not refuse it. A branch it cannot bring out fails the step, saying exactly why (no commits beyond the round's start, the work on another branch, or a collect refusal), and the sandbox is kept with its work; the refusal names that sandbox and how to bring it out by hand or destroy it.

### Changed
- A sandboxed pipeline step is launched on its run's branch, named from the run id, and not on the base branch. Its sandbox's record names that branch.
- A sandboxed agent of a pipeline run is told it has no push and no forge: its work leaves the sandbox as commits on its run's branch.

### Fixed
- `cel sandbox collect --pr` on a branch that already has an open PR updates that PR instead of trying to open a second one.
