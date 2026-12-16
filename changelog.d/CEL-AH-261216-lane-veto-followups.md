### Fixed
- The steward's memory restart no longer resumes a sandboxed agent whose sandbox is stopped: it is refused and its runtime keeps running, as a Rex restore already held it.
- A sandbox's state is read with a time limit (`CEL_REX_SANDBOX_STATUS_SECS`, 5 seconds), and a state that cannot be read holds the relaunch rather than letting it resume the sandbox. A sandbox reported running or starting is not held.
