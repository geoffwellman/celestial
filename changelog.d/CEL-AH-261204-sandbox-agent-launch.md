### Fixed
- An agent in a sandbox (`cel run … --sandbox`) no longer gets the host's hooks: pi's `--extension`, omp's `--hook` and claude's hook `--settings` are left out, and what was left out is said. pi failed at start on an inbox extension whose sibling files were not there.
- Its model is named as the sandbox's model proxy serves it, not with the host gateway's provider prefix; a model `--sandbox-models` does not name is refused before anything is made. pi gets a models config inside that points at the proxy, with the token taken from `model.env` by name.
- Its terminal works: the host's terminfo entry for `$TERM` is compiled into the sandbox at each start and each `cel sandbox attach` (new `cel sandbox terminfo <id>`), else the terminal is `xterm-256color` inside. The image now has `ncurses-term`.
- An agent started again in a resumed sandbox starts from the launch the current cel writes; the checkout and other files under `/cel` stay.
