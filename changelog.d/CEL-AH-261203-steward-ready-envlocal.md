### Fixed
- The steward's ready-ticket sweep reads a repo's branches with the workspace's own `GH_*`, `GIT_*` and `FORGEJO_*` settings from `env.local` again. A repo whose GitHub access depends on them is read as that workspace, instead of as the box's default account.
