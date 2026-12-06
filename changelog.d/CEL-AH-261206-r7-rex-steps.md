### Changed
- The steward's Rex and orchestrator steps (`rex_generation`, `rex_upgrade`, `rex_agents_down`, `orch_pool`, `orchestrators`, `stale_orchestrators`) run natively in the Rust tick instead of as bash functions through the bridge; what each says, mails and records is unchanged. `cel agent rex-upgrade` runs one round through the steward's own step (`cel steward --step rex_upgrade`), under the tick's claim.

### Fixed
- The managed rex upgrade lists a live reviewer as what it is - "would be lost; retires when its PR merges" - instead of as an agent that could not be resumed with a line to start it again by hand, and `cel agent rex-upgrade --check` names live reviewers on a line of their own. When live reviewers are all that blocks the upgrade, root is told once and not again for every newer rex or after a day.
