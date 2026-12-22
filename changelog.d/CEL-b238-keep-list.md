### Fixed
- A dashboard page keeps its list while a new one loads. After a change, a read slower than one second made the Backlog, Runs, Pipelines and Skills screens answer an empty list until it ended, and a landed PR did the same to the open PRs on Home and Pull requests. Each now shows what it last read, says it is still reading, and changes when the new list arrives.
