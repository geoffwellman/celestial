//! `cel-format`: the on-disk formats every program shares - mailbox, cursor,
//! receipt, spend-ledger and claim files, with their flock helpers - and the
//! build identity each binary reports.
//!
//! Only [`build`] and [`version`] exist in R0; the format modules arrive with
//! the inbox port (R2).

pub mod build;
pub mod version;
