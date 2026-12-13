### Added

- `cel skills`, the source of the dashboard's Skills screen. `list`, `show` and `sets` read every skill cel can see with its kind, its scope and who loads it. The owner's writes are `edit`, `rm` (to trash, restored by `restore` for 30 days), `scope` (box, a workspace, a product or off), `add` (from a file or a GitHub URL, checked first with `--check`), and `set-on` / `set-off` for a vendored skill set in one workspace. Each validates first and writes nothing when refused; every agent is refused every write.
- A skill can be scoped to one workspace or to one product. A product's orchestrator, lead, lanes, reviewers and team members get that product's skills at launch, on every runtime that can scope them; a runtime that cannot refuses the launch, as before.
- Every skill write is recorded in `~/.local/share/cel/skills/audit.jsonl`: when, by whom, what, and where it moved from and to.

### Changed

- A workspace's launch view carries its own skills as well as its sets, and each product with skills of its own has a view that adds them. Codex links a workspace's and a product's scoped skills disabled and enables a launch's own only, so no codex agent of another workspace or product gets them.
- `cel skills list` counts a runtime's link into an installed plane's `core/skills` or `core/workspace-skills` once, as that plane, vendored or set skill, not as a second "other" skill; a folder two runtime dirs reach is listed once. `show`, `edit`, `rm` and `scope` accept `--kind` or `--path` to pick one of several places a name is in, and their refusal says so.
