//! `cel-store`: the inbox's mailboxes and cursors, one SQLite file per
//! workspace, `<inbox folder>/<ws>.db`.
//!
//! The store implements the [`cel_format::mailboxes`] traits. Each workspace is
//! kept where [`holder::holder`] says: in the store once `cel store switch` has
//! put it in charge ([`switch`]), in the files until then. `cel` keeps its mail
//! through [`mixed::open`]; `cel-agent` cannot link this crate and keeps files.
//! `cel store import|verify|export` move mail between the two, one workspace at
//! a time.

pub mod cli;
pub mod copy;
mod db;
mod durable;
mod export;
pub mod holder;
mod import;
mod mailboxes;
pub mod mixed;
mod modes;
mod semantics;
pub mod switch;
mod verify;

pub use cli::main;
pub use db::Store;
pub use mailboxes::{StoreFollow, StoreHeld};
