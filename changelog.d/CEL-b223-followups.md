### Fixed
- The steward and `cel doctor` keep naming an omp agent whose `models.yml` failed to load until the file is rewritten after that failure or the agent exits. Before, the 30-minute window cleared the notice while an idle agent still had no custom providers.
- `cel update`'s gateway refresh no longer holds the models file lock while every running omp checks the new file. Each check is capped at 10 seconds, and a write that lands during the check is merged in and checked again rather than overwritten.
- A failure in the steward's duplicate-runtime check no longer skips its omp model check.
