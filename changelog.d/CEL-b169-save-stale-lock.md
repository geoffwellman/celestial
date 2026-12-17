### Fixed
- A save of a sandbox that was cut off in the middle of making its bundle no longer leaves a lock that fails every save after it. The next save removes the leftover lock and says so once ("removed a stale save lock from … ago"). A second save started while one is still running is refused at once, naming the lock.
