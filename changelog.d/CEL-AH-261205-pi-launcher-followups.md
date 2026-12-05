### Fixed
- `cel setup` moves a pi that npm put under a mise node onto cel's launcher at the version it runs, as `cel update` does at the latest. Before, only an update did it.
- A pi version is no longer removed when the data directory is reached through a symlink: the check that decides whether a running pi uses it now compares real paths. A version also stays for 60 seconds after launches stop reaching it, so a launch that resolved it just before an update switched away can still start.
- The pi that npm put under a mise node is kept while a pi on a mise node has not yet renamed itself `pi` (it is recognised by its command line), not only once it has.
- `cel doctor` warns when `pi` on its PATH, or on the PATH a cel user unit sets, is not cel's launcher, with the fix.
