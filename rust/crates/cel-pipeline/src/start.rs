//! STARTING A RUN FROM AN ASK (docs/pipelines.md "Starting a run from an
//! ask"): the one way an ask becomes a run of a product's pipeline - the
//! owner's own ([`owners_ask`]: `cel pipeline run start`, and the
//! dashboard's Start run, which runs it) and another app's task over A2A
//! (docs/a2a.md), started by the steward; a triage job's is to come through
//! here too. Whoever asks, the run is made by [`Run::create_for`] from the
//! product's own pipeline file, as the owner saved it, with the ask as its
//! input and nothing else: the asker chooses no step, no limit and no rule.
//! So a run another app starts is held to the same budget, active-time cap,
//! risk checkpoint and land step as one the owner starts - the run engine
//! never reads who started a run - and the pipeline's `start` says who may
//! start one at all.

use std::fmt;
use std::path::Path;

use serde_json::{Map, Value};

use crate::check::check_declared;
use crate::load;
use crate::run::{A2aTask, Run, RunError, OWNER};
use crate::shared::{self, Declared};
use crate::ty::Ty;

/// What is asked, and what it is asked of.
pub struct Ask<'a> {
    /// The product whose pipeline runs it.
    pub product: &'a str,
    /// The workspace's products (workspace.yaml).
    pub products: &'a [String],
    /// The product's pipeline file as JSON; None when it has none, or why
    /// it cannot be read.
    pub pipeline: Result<Option<&'a Value>, String>,
    /// The box's shared agents, which a step a shared agent owns is checked
    /// against, as `cel pipeline validate` checks it.
    pub shared: &'a Declared,
    /// Who starts the run: one of a pipeline's `start` (owner, triage, a2a).
    pub start: &'a str,
    /// The ask itself, the run's input: a brief, in words.
    pub request: &'a str,
    /// The A2A task it is for, when another app asked.
    pub a2a: Option<&'a A2aTask>,
    /// Who writes the run's first line.
    pub by: &'a str,
}

/// Why no run was started.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum NotStarted {
    /// It cannot be started as asked: why. Asking again changes nothing.
    Refused(String),
    /// What it reads or writes could not be, now (a read that failed, a
    /// lock held): asking again may start it.
    NotNow(String),
}

impl fmt::Display for NotStarted {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            NotStarted::Refused(w) | NotStarted::NotNow(w) => f.write_str(w),
        }
    }
}

/// Starts the run `ask` asks for in the workspace `ws`, or says why it
/// cannot be started. Nothing is written when it is not.
pub fn start(ws: &Path, ask: &Ask) -> Result<Run, NotStarted> {
    let p = ask.product;
    let no = NotStarted::Refused;
    if !ask.products.iter().any(|x| x == p) {
        return Err(no(format!(
            "\"{p}\" is not a product of this workspace (its products: {})",
            ask.products.join(", ")
        )));
    }
    let doc = ask.pipeline.clone().map_err(no)?.ok_or_else(|| {
        no(format!(
            "{p} has no pipeline file ({}): a run follows the pipeline the owner saved for its product (cel pipeline save {p})",
            load::pipeline_path(ws, p).display()
        ))
    })?;
    let pipeline = check_declared(doc, Some(p), ask.shared).map_err(|ps| {
        no(format!(
            "{p}'s pipeline file is not valid ({} problem{}, the first: {}): see cel pipeline validate {p}",
            ps.len(),
            if ps.len() == 1 { "" } else { "s" },
            ps.first().map(ToString::to_string).unwrap_or_default()
        ))
    })?;
    // An ask is one text, its brief: the run's input when the pipeline
    // starts from exactly that.
    let input = match pipeline.input.as_slice() {
        [f] if matches!(&f.ty, Ty::Named(n) if n == "text") => {
            let mut m = Map::new();
            m.insert(f.name.clone(), Value::from(ask.request));
            m
        }
        fields => {
            let said: Vec<String> = fields
                .iter()
                .map(|f| format!("{}: {}", f.name, f.ty))
                .collect();
            return Err(no(format!(
                "{p}'s pipeline starts a run from {{{}}}, and an ask is one text, its brief: a pipeline that takes it has an input of one text field (input: {{request: text}})",
                said.join(", ")
            )));
        }
    };
    Run::create_for(ws, doc, ask.start, input, ask.by, ask.a2a).map_err(|e| match e {
        RunError::Io(_) | RunError::Busy(_) => NotStarted::NotNow(e.to_string()),
        e => no(e.to_string()),
    })
}

/// [`start`], reading the workspace's products, the product's pipeline
/// file and the box's shared agents from this host (`lib/workspace.sh`,
/// `lib/yaml.sh`).
pub fn from_host(
    ws: &Path,
    product: &str,
    start_by: &str,
    request: &str,
    a2a: Option<&A2aTask>,
    by: &str,
) -> Result<Run, NotStarted> {
    let products = load::products(ws).map_err(|e| {
        NotStarted::NotNow(format!("this workspace's products cannot be read now: {e}"))
    })?;
    let doc = if products.iter().any(|x| x == product) {
        load::pipeline_file(ws, product)
    } else {
        Ok(None)
    };
    start(
        ws,
        &Ask {
            product,
            products: &products,
            pipeline: doc.as_ref().map(Option::as_ref).map_err(Clone::clone),
            shared: &shared::declared(),
            start: start_by,
            request,
            a2a,
            by,
        },
    )
}

/// THE OWNER'S OWN ASK: a run of `product` started by [`OWNER`], its first
/// line written by him, `request` its input - [`from_host`], as any ask.
/// `agent` is the agent this process is, when it is one
/// (`cel_inbox::agent_mailbox`, the rule `cel pipeline save` refuses an
/// agent by): an agent never starts a run as the owner. An ask with no
/// words asks nothing. Nothing is written for either.
pub fn owners_ask(
    ws: &Path,
    product: &str,
    request: &str,
    agent: Option<&str>,
) -> Result<Run, NotStarted> {
    if let Some(own) = agent {
        return Err(NotStarted::Refused(format!(
            "starting a run of {product} from an ask is the owner's, and this is an agent ({own}) - no run started; tell the owner what to ask for"
        )));
    }
    if request.trim().is_empty() {
        return Err(NotStarted::Refused(
            "the ask is empty: say what the run is to do, in words".into(),
        ));
    }
    from_host(ws, product, OWNER, request, None, OWNER)
}
