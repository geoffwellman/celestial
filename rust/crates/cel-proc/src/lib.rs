//! `cel-proc`: /proc and cgroup reading, and pidfd parent tracking.
//!
//! Its modules arrive with their first user: the steward (R1) and the inbox
//! watcher (R2). It exists from R0 so the dependency fence for `cel-watchdog`
//! and `cel-agent` has its final shape.
