//! `cel-sandbox`: sandboxes (docs/sandboxes.md).
//!
//! * [`provider`]: the one provider interface, with the `fake`,
//!   `local-docker` and `daytona` adapters; every call carries a deadline.
//! * [`receipt`] and [`ledger`]: the receipt and spend-ledger formats. A
//!   receipt is written before any provider call that could make a sandbox.
//! * [`reaper`]: the only code that destroys sandboxes. What it cannot
//!   account for is kept and alerted on.
//! * [`bundle`]: the checks on a git bundle leaving a sandbox.
//! * [`relay`]: an agent sandbox's mail, carried both ways by the host.
//! * [`cli`]: `cel sandbox <op>`; [`lifecycle`]: `cel sandbox-lifecycle`.
//! * [`spend`]: the month's spend notices and the paid-sandbox ceiling;
//!   [`boxconfig`]: the box config file, read-only.
//! * [`expose`]: `cel sandbox expose`, publishing the model proxy for remote
//!   sandboxes.

pub mod alert;
pub mod boxconfig;
pub mod bundle;
pub mod cli;
pub mod daytona;
pub mod docker;
pub mod error;
pub mod expose;
pub mod fake;
pub mod ledger;
pub mod lifecycle;
pub mod notify;
pub mod paths;
pub mod provider;
pub mod reaper;
pub mod receipt;
pub mod relay;
pub mod spend;
pub mod tty;
pub mod util;

pub use error::{Error, Result};
