### Fixed

- The pools check says when a sign-in could not be read instead of "none": `--check`, `--json` and the Accounts screen name each claude account whose sign-in is unknown, that account is no longer counted usable, and an apply refuses a pool with no account known to be usable, saying to try again or read the quota afresh with `cel quota --refresh`. A pool with one known good account still applies, and an account never read yet is not a failure.
