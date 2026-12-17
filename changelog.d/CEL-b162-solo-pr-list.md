### Fixed
- The steward no longer stops seeing a repo's pull requests when one author has many open. The list is now read from a pipe, not passed as one argument, which failed with "Argument list too long" at about 14 open PRs by one author.
- A recurring job's open PR and issue lists are also read from a pipe, so a read stopped by its time limit leaves no temporary file behind.
