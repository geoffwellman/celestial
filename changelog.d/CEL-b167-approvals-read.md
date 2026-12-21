### Fixed
- `cel pr approvals` answers any number of PRs with a fixed number of processes. It used to fork a subshell and run several jq and forge reads for every PR, so one approvals read of a workspace with 123 open PRs started 362 processes in a minute while a page was open. Each repo's open PRs are now read once and every answer is decided in one pass; the answers are the same as before.
- The dashboard asks `cel pr approvals` only for the PRs of solo products. Cel answers any other product's PR `n/a`, so a workspace with no solo product is not asked at all.
- The approval rule is written once, in one jq program used by `cel pr land`, the steward's land nudge, the risk checkpoint and `cel pr approvals`.
