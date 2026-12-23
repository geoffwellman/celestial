### Added
- A skill can be switched off for one workspace or one product without deleting it: `cel skills off|on <name> --ws <ws> [--product <p>]`, kept in `skills_off:` in `workspace.yaml` (or the product's entry, or a bare repo's `repos:` entry). Agents pick it up at their next start. Claude, codex and omp leave the skill out of those launches. OpenCode's switch is not proven yet, and pi and agy have no switch for a skill they load; `cel skills list --json` and the Skills screen say so. A malformed `skills_off` refuses the launch. A sandboxed omp or OpenCode launch cannot take the switch, since its config is a host file, and says so.

### Fixed
- Turning a skill set on or off for a workspace (`cel skills set-on|set-off`, and the Skills screen's set switches) keeps every comment and line of `workspace.yaml`; it used to rewrite the whole file, which deleted them.
