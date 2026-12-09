### Fixed
- The guard on Claude Code's own tools no longer lets a path through when it is not a string: a `Grep` or `Glob` `path`, Grep's `glob`, Glob's `pattern`, or a read or edit tool's `file_path` or `notebook_path` given as a list, a number, an object or null is refused with a one-line reason, where before it read as "no path" (for a search, the session's folder). A path left out still means the session's folder.

### Changed
- `docs/runtimes.md` lists more of what a runtime's own tools can still reach: omp's `security_scan` (takes paths), `lsp` and `debug` (take paths) and `memory_edit` (no path), with its document readers named as part of the judged `read` and `delete` as no tool at all; a symlink inside a search pattern (`ln/**`, with `ln` a link to a store) as well as one below a root; and that omp's `find`, `ast_grep` and `ast_edit` argument shapes come from the binary's strings, not a live call.
