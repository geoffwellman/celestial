### Fixed

- A test run whose agent was killed no longer holds the box-wide suite lock.
  When the agent that started a run dies, the run can no longer open any file,
  so it could never record its result and waited for it without end (68
  minutes on 2026-12-08, every other gate queued behind it). The run now stops
  with a plain line as soon as it cannot write a result, and the lock is
  freed. The same applies when a run's scratch folder is removed under it.
- A test run started by an agent the steward restarted finds cargo again. Such
  an agent has no `~/.cargo/bin` on its PATH, and the guard refuses a PATH set
  on the suite's own line, so every test that needs the built runtime failed
  with "cargo not found". The suite now looks where rustup installs cargo.
