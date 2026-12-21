### Changed
- The dashboard asks its repo PR lists every minute instead of all at once every five (a list not yet due costs nothing), so each is read in its own minute; a Forgejo PR whose checks have all finished is not asked about again for half an hour.
