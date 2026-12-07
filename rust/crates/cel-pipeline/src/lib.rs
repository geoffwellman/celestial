//! A PRODUCT'S PIPELINE (factory plan P5; docs/pipelines.md): the steps a
//! change moves through, from the ask to main, declared per product in
//! `<workspace>/.cel/pipelines/<product>.yaml`. This crate reads one into a
//! [`Pipeline`] or says, field by field and in plain words, why it can't;
//! `cel pipeline validate` is its command.
//!
//! It also keeps each run's record ([`Run`]): an append-only log of events
//! under `<workspace>/.cel/runs/<product>/<id>/`, one lock per run, from
//! which the run's state is derived; `cel pipeline run show|list` read it.
//! Nothing starts or moves a run yet: the run engine (later P5 work, in the
//! steward) is to create runs from the file through [`check`], so what
//! validates is exactly what runs, and append to them through [`Run`].
//!
//! The file is YAML, read through `lib/yaml.sh`'s JSON cache - the one YAML
//! reader the plane has - so [`check`] takes the JSON it produces.

mod check;
pub mod cli;
mod load;
mod model;
mod run;
mod secret;
mod ty;

pub use check::{check, Problem};
pub use model::*;
pub use run::{
    is_run_id, runs_dir, CostEntry, Event, Move, OwnerDecision, Position, Run, RunError, RunState,
    StepState, StepStatus, Verdict, EVENTS,
};
pub use ty::Ty;
