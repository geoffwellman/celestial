### Changed
- In a workspace with a read-only repo, run a push in its own call, apart from changes to git config, HOME, XDG_CONFIG_HOME or any GIT_* variable. The guard now catches shell writes such as `read HOME` and edits made directly to git config files.
