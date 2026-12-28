### Changed
- `cel doctor` and `cel update` ask for `sudo ... cel steward guard install` only when something root runs has changed, and doctor names it. A copy of the steward guard that differs only in code root never runs (the test suite's check, tests, comments) is called fit for use.

### Fixed
- `cel doctor` looks at the steward guard's program itself, not only at the record of its install: a copy that was changed by hand, is missing, cannot be read or can be changed by someone other than root is said, with the command that puts it right.
