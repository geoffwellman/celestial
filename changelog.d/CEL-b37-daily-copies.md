### Added
- The first copy of each day of a workspace's mail store is kept for a week, as `copies/<date>/<ws>.db` in the inbox folder. Mail that went missing while the store stayed whole can be read out of one with `cel store export`; docs/inbox.md says how.
