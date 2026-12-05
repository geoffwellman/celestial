### Removed
- The workspace root pane: `cel run root`, its role file (`core/roles/root-orchestrator.md`, `<ws>/.cel/role-root.md`), its `<ws>-root` agent name, its rows in `cel update`'s and doctor's orchestrator checks, its restart line in `cel gateway rotate` and its `runtime.root` key. Core (`cel core`) reads every workspace's root mailbox, as it already did; a pane named `<ws>-root` is no longer taken for its reader.
- The bodyless `core/roles/project-orchestrator.md`; a product's agent runs `core/roles/solo.md`.
- The scalar `layout: <id>` in `workspace.yaml` (the herdr workspace-manager layout only the root pane applied), the workspace's own `layouts.yml` and doctor's layout check. A scalar `layout:` now reads as no layout; the map form (`layout: { orchestrators, panes }`) is unchanged.

### Changed
- `cel budget` counts core as `core` (JSON key `core`, was `core_root`).
