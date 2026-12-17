### Fixed
- `cel gc` no longer treats a retirement folder it cannot read in full as "nothing is cited". If the folder is unsafe, has too many packets, or cannot be listed or read, gc keeps every checkout that depends on it and says so once per pass.
- The retirement folder can now hold 50,000 packets (it counted every file, so 10,000 files stopped gc's evidence check). 5,000 settled packets read in well under a second.
- A note about a retirement that cannot be retried no longer wipes the other notes when the notes file fails to read for a moment.
