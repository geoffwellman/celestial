### Fixed

- A stopped sandbox found running again is no longer reported as started by a stranger when the provider won't say who started it: cel says it cannot tell, and why. Its agent still stays stopped until the owner resumes it. (b259)
- Daytona's audit log is asked at most once a day per sandbox while it refuses this box's key, not on every pass. (b259)
