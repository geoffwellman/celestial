### Fixed
- The sandbox idle-mail watcher's heartbeat test no longer fails under load: it counted every `time.sleep`, including the ones `subprocess.run` makes while waiting for the wake note's child, and stopped before the `deaf` note. It now counts only the watcher's own poll sleeps.
