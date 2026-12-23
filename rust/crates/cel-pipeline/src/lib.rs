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
//! parks them at its limits, as decision cards, and runs the step each run
//! is at by its kind ([`steps`]: an agent's, a command's, a decision's),
//! checking what it hands over against the fields it declares; the steward
//! runs it each tick (`cel pipeline tick`). Runs are created from the file
//! through [`check`], so what validates is exactly what runs. A run is
//! started from an ask - the owner's own (`cel pipeline run start`), or
//! another app's task over A2A - through [`start`], the one way an ask
//! becomes a run. An open PR built before its product had runs becomes one
//! through [`adopt`] (`cel pipeline adopt`),
//! at the step its review and checks imply. Its recurring jobs
//! ([`recurring`]) run in the same tick: each trigger starts a fresh
//! session of the job's long-lived agent. A long-lived step may name a
//! shared agent instead, one the owner declares once for the box
//! ([`shared`], `cel shared validate`): the run engine queues its step's
//! job in the product's record of the agent, and the box's dispatcher
//! launches each in its turn ([`jobs`], `cel shared tick`).
//!
//! The file is YAML, read through `lib/yaml.sh`'s JSON cache - the one YAML
//! reader the plane has - so [`check`] takes the JSON it produces.

pub mod adopt;
mod cards;
mod check;
pub mod cli;
pub mod engine;
mod hands;
pub mod jobs;
mod load;
mod model;
pub mod recurring;
mod run;
mod secret;
pub mod shared;
pub mod start;
pub mod steps;
mod ty;
pub mod verdicts;

pub use cards::Decide;
pub use check::{check, check_declared, Problem};
pub use hands::{BoxHost, Host};
pub use load::yaml_json;
pub use model::*;
pub use run::{
    is_run_id, runs_dir, A2aTask, Adopted, CostEntry, Event, Halt, Limit, Move, OwnerDecision,
    Parked, Position, QueuedFor, Run, RunError, RunState, StepImage, StepState, StepStatus, Stop,
    Verdict, A2A, ADOPT, EVENTS, HALT, OWNER, SPEND_FLOOR_USD,
};
pub use ty::{is_word, Ty};
