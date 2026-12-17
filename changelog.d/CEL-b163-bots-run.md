### Added
- Bots can run. `cel bot tick` runs every bot that is due: scheduled bots at their cron minute, heartbeat bots every N minutes after the last round ends, and triggered bots on the events they wait for (`cel bot event`, now also `pr_merged`). Two passes never overlap.
- `cel bot enable`, `disable`, `run` and `add` are the owner's alone and are refused for agents. Each checks the bot before it writes anything. `cel bot guard <id>` is what a bot's session asks before it acts outside its folder.
