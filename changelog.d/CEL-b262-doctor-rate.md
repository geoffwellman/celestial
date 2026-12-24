### Changed

- `cel doctor` judges how fast the box starts processes over the last 10 to 30 minutes, not over 2 seconds, so one steward pass no longer turns it red. When the rate stays over the bound, the line names the services or agents that start the most. It has its own line, `processes started`. On a box whose steward has not kept a count yet, it says so and judges nothing.
- `cel update` offers a rollback only for a check that is newly red. Box load, and what was already red before the update, are warnings, and the update carries on. The check from before runs while the new version builds.
