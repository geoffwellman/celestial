### Fixed
- A build-slot record is written under a hidden temporary name, so a count of waiting builds never reads one half written or removes it (the waiter then went unrecorded).
