//! `cel-store`: the inbox's mailboxes and cursors, one SQLite file per
//! workspace, `<inbox folder>/<ws>.db`.
//!
//! The store implements the [`cel_format::mailboxes`] traits, so a program
//! given either implementation behaves the same way. Nothing uses it by
//! default yet: `cel store import|verify|export` move mail between the files
//! and the store, and `cel inbox export|cursors|workspaces` read either one
//! through the traits. Outside cel-agent's dependency fence (rust/deny-deps.toml).

pub mod cli;
mod db;
mod export;
mod import;
mod mailboxes;
mod semantics;
mod verify;

pub use cli::main;
pub use db::Store;
pub use mailboxes::{StoreFollow, StoreHeld};
