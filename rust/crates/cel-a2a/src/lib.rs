//! `cel a2a`: core, the box's coordinator, as an A2A v1.0 agent for the
//! owner's own apps (docs/a2a.md). `cel a2a-serve` is the service
//! (systemd/cel-a2a.service); `cel a2a <verb>` switches it on, mints peer
//! tokens and is how core answers the tasks it is mailed. A task that
//! names a product is a run of that product's pipeline instead ([`runs`]),
//! which the steward starts (`cel a2a start-runs`).

mod card;
mod cli;
mod mail;
mod person;
pub mod runs;
mod server;
pub mod store;

pub use cli::main;
pub use server::main as serve_main;
