### Added
- `cel serve preview <repo>#<n>` and `cel qa record <repo>#<n>` work for a Forgejo repo as for a GitHub one (b168). The PR is read through the forge seam (`forge_pr_view`), bound to its exact head, and that head is fetched from the workspace's own remote as `refs/pull/<n>/head` and checked against the forge's answer. A UI PR in a Forgejo repo can now get a preview and QA pictures.
- A preview page path may hold one `#` for a hash-routed screen (`/admin#tune/x`). The recorder visits it like any other URL. A path with a host, a space, a control character, `..` (or `%2e`), a leading `//`, or a second `#` is still refused.
- A `preview:` block with a key cel does not read (a typo such as `page:` for `pages:`, or an unknown key in a page) is refused by name before any forge call. The box's workspace files were checked: none has such a key.

### Changed
- On Forgejo, whose PR runs here is the rule `cel pr land` applies (`solo_pr_author_ok`, now in `lib/workspace.sh`): a PR is previewed or recorded only when its author is the workspace's account or a login `repos[].pr_authors` lists, and a stranger's PR is refused before its code is fetched and skipped by the steward's QA tick. GitHub is unchanged: colleagues' PRs are previewed and recorded as before.
- The steward's preview sweep reads a PR's state through the forge (`_preview_pr_state`) instead of `gh`, so a Forgejo preview stops when its PR closes or merges.
### Fixed
- `cel qa record` for a Forgejo PR no longer fails with "cannot tell which GitHub repo" (it needed a GitHub slug). Its PR, files and comment all go through the forge.
- A preview page path containing `..` or a leading `//` is refused (they were accepted; they stayed on the preview's own origin but are not valid page paths).
