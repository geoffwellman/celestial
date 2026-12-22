### Fixed
- An approval given after a push shows on the open dashboard within seconds. The dashboard kept its list of open PRs, with the old head, for up to about five minutes, and showed no approval of the new head until then. When `cel pr approvals` answers for another head than the list, that repo's list is now read again at once.
- A backlog edit reaches the open Backlog page sooner on a busy box: it costs one `cel backlog list`, not three. The archive is read again only when its own file changed.
