//! `cel-sandbox`: sandboxes (docs/sandboxes.md).
//!
//! * [`provider`]: the one provider interface, with the `fake` and
//!   `local-docker` adapters; every call carries a deadline.
//! * [`receipt`] and [`ledger`]: the receipt and spend-ledger formats. A
//!   receipt is written before any provider call that could make a sandbox.
//! * [`reaper`]: the only code that destroys sandboxes. What it cannot
//!   account for is kept and alerted on.
//! * [`bundle`]: the checks on a git bundle leaving a sandbox.
//! * [`relay`]: an agent sandbox's mail, carried both ways by the host.
//! * [`cli`]: `cel sandbox <op>`; [`lifecycle`]: `cel sandbox-lifecycle`.

pub mod alert;
pub mod bundle;
pub mod cli;
pub mod docker;
pub mod error;
pub mod fake;
pub mod ledger;
pub mod lifecycle;
pub mod notify;
pub mod paths;
pub mod provider;
pub mod reaper;
pub mod receipt;
pub mod relay;
pub mod tty;
pub mod util;

pub use error::{Error, Result};
