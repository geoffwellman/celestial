//! A PRODUCT'S PIPELINE (factory plan P5; docs/pipelines.md): the steps a
//! change moves through, from the ask to main, declared per product in
//! `<workspace>/.cel/pipelines/<product>.yaml`. This crate reads one into a
//! [`Pipeline`] or says, field by field and in plain words, why it can't;
//! `cel pipeline validate` is its command. Nothing runs a pipeline yet: the
//! run engine (later P5 work, in the steward) is to read the file through
//! [`check`], so what validates is exactly what runs.
//!
//! The file is YAML, read through `lib/yaml.sh`'s JSON cache - the one YAML
//! reader the plane has - so [`check`] takes the JSON it produces.

mod check;
pub mod cli;
mod load;
mod model;
mod secret;
mod ty;

pub use check::{check, Problem};
pub use model::*;
pub use ty::Ty;
