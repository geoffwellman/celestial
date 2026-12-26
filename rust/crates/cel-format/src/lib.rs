//! `cel-format`: the on-disk formats every program shares - mailbox, cursor,
//! receipt, spend-ledger and claim files, with their flock helpers - and the
//! build identity each binary reports.
//!
//! The mailbox formats follow docs/mailbox-contract.md (protocol version
//! [`build::MAILBOX_PROTOCOL`]). Standard library only, so `cel-agent` and
//! `cel-watchdog` can share it inside their dependency fence.

pub mod build;
pub mod cursor;
pub mod follow;
pub mod index;
mod journal;
pub mod json;
pub mod lock;
pub mod mailbox;
pub mod mailboxes;
pub mod term;
pub mod time;
pub mod version;
