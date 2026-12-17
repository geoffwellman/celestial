### Fixed
- Pipelines read a forge's open PR and issue lists from a file, not as one command argument. A repo with about 300 open PRs no longer breaks recurring jobs with "Argument list too long".
