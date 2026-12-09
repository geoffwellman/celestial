### Fixed
- The Runs screen shows a step's terminal only from its agent in the run's own workspace: a same-named agent in another workspace is no longer shown in its place.
- The Runs screen at 1280 px: each run in the list is one row, with nothing scrolled sideways, and the selected step's handover tables fit beside the terminal pane at its default size, where they come from included.
- A halted run's problem is told once, in its banner; the line under the step strip says only that the run is halted.
- The publication scan skips the ticket rule only for the dashboard scripts its built `index.html` loads (as that tree or commit has it); any other script under `dist/assets` is scanned as any file is.
