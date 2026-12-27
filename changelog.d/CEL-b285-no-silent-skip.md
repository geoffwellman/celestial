### Fixed
- A test that passes without having checked anything is never passed over: whatever it says after `SKIP` is shown under its name and counted in the run's last line. The dashboard's browser tests used to pass in silence on a machine without Chrome; now they step aside, aloud, in the sandbox image alone, and fail anywhere else.
