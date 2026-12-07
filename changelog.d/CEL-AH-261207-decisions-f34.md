### Fixed
- Decisions screen: words typed in a group's "In my own words" box are no longer lost when you choose "Answer them one by one"; the first member's box opens with them.
- `bash tests/run.sh` waiting on the box's build slot now says who holds it at once and again within every minute, instead of waiting silently: the slot's waiting lines used to be kept with cargo's output for the report. `cel box build-slot` repeats its "held by" line every 55 seconds (`CEL_BUILD_SLOT_REPEAT`) while it waits.
