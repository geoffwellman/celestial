//! A PRODUCT'S PIPELINE (factory plan P5; docs/pipelines.md): the steps a
//! change moves through, from the ask to main, declared per product in
//! `<workspace>/.cel/pipelines/<product>.yaml`. This crate reads one into a
//! [`Pipeline`] or says, field by field and in plain words, why it can't;
//! `cel pipeline validate` is its command.
//!
//! It also keeps each run's record ([`Run`]): an append-only log of events
//! under `<workspace>/.cel/runs/<product>/<id>/`, one lock per run, from
//! which the run's state is derived; `cel pipeline run show|list` read it.
//! The run engine ([`engine`]) moves runs by their pipeline's rules and
//! parks them at its limits, as decision cards; the steward runs it each
//! tick (`cel pipeline tick`). Runs are created from the file through
//! [`check`], so what validates is exactly what runs.
//!
//! The file is YAML, read through `lib/yaml.sh`'s JSON cache - the one YAML
//! reader the plane has - so [`check`] takes the JSON it produces.

mod cards;
mod check;
pub mod cli;
pub mod engine;
mod load;
mod model;
mod run;
mod secret;
mod ty;

pub use cards::Decide;
pub use check::{check, Problem};
pub use model::*;
pub use run::{
    is_run_id, runs_dir, CostEntry, Event, Halt, Limit, Move, OwnerDecision, Parked, Position, Run,
    RunError, RunState, StepState, StepStatus, Verdict, EVENTS, HALT,
};
pub use ty::Ty;
