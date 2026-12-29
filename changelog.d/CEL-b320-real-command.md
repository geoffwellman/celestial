### Fixed
- `cel gateway pools --apply` and `--undo`, run as the real command, name every running agent again: under the command's strict shell mode the agents were left out of the list without a word.
- The list says how many running agents it looked at. When cel cannot look at every one, it says so and the apply is refused; the dry run then does not end with 0.
