//! `cel-proc`: /proc reading ([`procfs`]) and the bash bridge ported jobs
//! run their remaining bash functions through ([`bridge`]). Standard library
//! only: it sits inside the `cel-watchdog`/`cel-agent` dependency fence.

pub mod bridge;
pub mod procfs;
pub mod started;
pub mod wyhash;
