### Fixed

- CI: the publication scan on a push no longer reads the branch's whole history, which took 7-10 minutes and ran into the job's 10-minute limit (a cancelled scan turned the required check red). A push to a branch scans the branch's own commits, a push to main the commits since the tip it replaced; main's full history and every other ref stay with the nightly every-ref scan.
