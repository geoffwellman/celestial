### Added
- The owner can accept a halted run's record as it is: `cel pipeline run acknowledge <product> <run-id> --from <seq>`. It adds one `acknowledged` line to the log, naming who, when and the seq. No existing line is changed or removed, and the run goes on once no problem is left. A new problem line after it halts the run again. An agent cannot do it.
