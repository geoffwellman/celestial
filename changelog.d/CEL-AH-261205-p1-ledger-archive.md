### Removed
- The stall classifier nothing called any more (`lib/stall.sh`: the pane-marker, quiet-age, candidate, verdict, severity and escalation-message functions); `lib/stall.sh` keeps `stall_work_at_risk`, which `cel ws down` uses.
- The liveness classifier (`lib/liveness.sh`) and its `cel doctor` "Liveness" section, which reported settings for a classifier nothing ran. The `liveness:` section of `~/.local/share/cel/config.yaml` and `~/.local/share/cel/liveness-state` are no longer read.

### Changed
- `cel update`'s reconcile pass archives the retired fan-out ledger once: in every registered workspace, `.cel/delegations.json`, its `.bak*` backups, `delegations.json.lock` and `delegations.lock` move under their own names into `.cel/archive/`. Nothing is deleted or written over; a name the archive already holds leaves its source in place with a warning.
