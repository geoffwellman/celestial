### Fixed
- A test suite run in a sandbox gives the results CI gives. The image now has Node 24, `gh`, gawk, `column`, bubblewrap and a UTF-8 locale; without them about 160 tests failed there for reasons that were not the code's. For an agent at work in a sandbox, `cel subagents`, `cel settings` and `cel checkpoint` print their tables, and sizes over 2 GB are right. CI fails, naming the program, when the image lacks one or has it too old. A test that needs what no package brings says so and skips.
- `cel setup` installs `column` when it is missing: cel's own tables came out empty without it.
