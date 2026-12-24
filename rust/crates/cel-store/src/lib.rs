//! `cel-store`: the inbox's mailboxes and cursors in one SQLite file,
//! `<inbox folder>/cel.db` (design CEL-b37-sqlite-store.design.md, section 2).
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
pub use db::{Store, STORE_FILE};
pub use mailboxes::{StoreFollow, StoreHeld};
