### Added
- `cel gateway pools --apply --dry-run` shows its whole list also while the pools cannot be applied yet, with the reasons first; it then ends with 1 and gives no sum to confirm.
- `cel gateway pools look` gives core and the plane's lead the same list, reading only.

### Fixed
- A Claude Code agent for which no pool is settled is named in that list; it was left out without a word.
