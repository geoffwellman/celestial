### Added
- The risk checkpoint's gate (factory plan P8, PR 3). `cel checkpoint gate [--product p] [--json]` prints, per product, the numbers that decide when its calls are good enough to act on, all since the last reset:
  - matches (50 needed);
  - score-decided risky PRs caught: labelled ask or block, no floor fired, not called land (29 needed);
  - correct blocks (5 needed);
  - unsafe misses (none allowed);
  - cautious misses in the last 50 labelled calls (at most 5);
  - whether the product has an overlay.

  Floor-caught risky PRs are printed beside them and never counted.
- What changes the counts: an unsafe miss resets every count to 0 (only calls made after it count); a cautious miss neither counts nor resets; calls older than 90 days drop out.
- Replay on a rules change. The rules are now data and versioned (`RULES` in `tools/checkpoint/checkpoint.py`, r1), and a call can be remade from its record alone. When the installed rules are a version some labelled calls of the last 90 days were not made under, each of those calls is remade from its stored signals under the new rules and compared with its label: with no unsafe miss the counts carry over, otherwise every count resets. The result is stored beside the calls as a line of kind `replay`. The steward's hourly labelling step replays when one is due; `cel checkpoint replay [--product p] [--dry-run]` does it at once, or with `--dry-run` only shows what it would find.
- A floor that has not fired in 90 days is reported as possibly dead, once a product's record covers 90 days.

### Changed
- The gate's numbers are one computation, `tools/checkpoint/gate.py`. `cel checkpoint labels`, `cel checkpoint gate`, the replay and the dashboard's Risk checkpoint screen all take them from it, so the screen and the commands can't disagree. The screen now counts the cautious misses of the last 50 since the last reset, and says when a rules change reset the counts.
- `cel checkpoint labels --json` gives the labelled set's tallies under `window` and the gate's under `gate`.
