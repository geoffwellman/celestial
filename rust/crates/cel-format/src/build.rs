//! What a binary was built from, compared by `bin/cel` before it hands a
//! command over.

/// The git commit embedded at build time (see `build.rs`).
pub const COMMIT: &str = env!("CEL_BUILD_COMMIT");

/// The mailbox protocol this build reads and writes.
pub const MAILBOX_PROTOCOL: u32 = 1;

/// The model relay protocol `cel-agent relay` speaks (cel-mux's `PROTOCOL`).
pub const MODEL_RELAY_PROTOCOL: u32 = 1;

/// `release` or `debug`.
pub const PROFILE: &str = if cfg!(debug_assertions) {
    "debug"
} else {
    "release"
};
