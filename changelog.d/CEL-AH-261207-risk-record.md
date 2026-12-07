### Added
- The risk checkpoint's record page (P8 PR 4 of the factory plan): `/api/v2/checkpoint` now serves one documented shape, `docs/checkpoint-feed.schema.json`, computed by `tools/checkpoint/gate.py page` - each product is `cel checkpoint gate --json`'s own object for it (the gate's numbers since the last reset, the 3×3 table of calls against your labels, the resets log, every replay with each call it remade, the floors), and each call is the command's row with its evidence and who made it. The dashboard counts and parses nothing itself, so the screen's numbers are the command's. A record of 1,000 calls loads in well under a second.
- The Risk checkpoint screen shows the resets log, newest first, and each rules change's replay with the calls it called differently and whether the counts carried over or reset; a long record draws its newest 100 calls, with the rest 100 at a time.
- `cel checkpoint gate` lists every reset of the last 90 days.

### Changed
- `tools/checkpoint/gate.py` counts only calls of a PR head (repo, number and head recorded) and outcomes that are land, ask or block, as the dashboard always did, so the two never disagree on a malformed line; its replays now carry each remade call.
