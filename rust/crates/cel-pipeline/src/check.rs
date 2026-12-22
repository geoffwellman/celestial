//! FROM THE FILE TO A [`Pipeline`], OR EVERY REASON IT ISN'T ONE. Each
//! problem names its field the way jq would reach it (`limits.budget_usd`,
//! `steps.review.next[0]`; a step without a usable id is `steps[2]`,
//! counting from 0) and says why in plain words. Every problem in the file is
//! reported at once, so one run of `cel pipeline validate` shows them all.

use std::collections::HashMap;

use serde_json::{Map, Value};

use crate::model::*;
use crate::run::SPEND_FLOOR_USD;
use crate::secret;
use crate::shared::{self, Declared, SharedKind};
use crate::steps::{long_lived_owner, LongLivedOwner};
use crate::ty::{is_word, Ty};

/// The pipeline file versions this crate reads.
pub const VERSION: u32 = 1;
/// cel-sandbox's providers (`provider::NAMES`), less its test fake (taken
/// under the test suite alone: [`runs_on`]).
pub const PROVIDERS: &[&str] = &["local-docker", "daytona"];
/// The words a `next` rule's `to` may name besides a step.
const TARGETS: &[&str] = &["ask", "park", "done"];
const STARTS: &[&str] = &["owner", "triage", "a2a"];
const PRODUCT_AGENT: &str = "product-agent";

const TOP: &[&str] = &[
    "pipeline",
    "version",
    "about",
    "start",
    "input",
    "output",
    "limits",
    "steps",
    "recurring",
];
const COMMON: &[&str] = &[
    "id",
    "name",
    "about",
    "kind",
    "when",
    "takes",
    "next",
    "unmatched",
    "card",
];
const AGENT: &[&str] = &[
    "lifespan",
    "owner",
    "profile",
    "repo",
    "runs_on",
    "env",
    "returns",
    "budget_usd",
    "max_rounds",
    "timeout",
];
const SCRIPT: &[&str] = &[
    "run",
    "runs_on",
    "env",
    "returns",
    "budget_usd",
    "max_rounds",
    "timeout",
];
const DECISION: &[&str] = &["decision", "rules", "mode"];
const JOB: &[&str] = &[
    "id",
    "about",
    "trigger",
    "role",
    "runs_on",
    "profile",
    "env",
    "budget_usd",
];

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Problem {
    pub field: String,
    pub reason: String,
}

impl std::fmt::Display for Problem {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}: {}", self.field, self.reason)
    }
}

#[derive(Default)]
pub(crate) struct Ck {
    pub(crate) p: Vec<Problem>,
}

impl Ck {
    pub(crate) fn bad(&mut self, field: &str, reason: impl Into<String>) {
        self.p.push(Problem {
            field: field.to_string(),
            reason: reason.into(),
        });
    }
}

pub(crate) fn join(at: &str, k: &str) -> String {
    if at.is_empty() {
        k.to_string()
    } else {
        format!("{at}.{k}")
    }
}

pub(crate) fn what(v: &Value) -> &'static str {
    match v {
        Value::Null => "nothing",
        Value::Bool(_) => "true or false",
        Value::Number(_) => "a number",
        Value::String(_) => "text",
        Value::Array(_) => "a list",
        Value::Object(_) => "a mapping",
    }
}

/// The edit distance between `a` and `b`, for "did you mean".
fn distance(a: &str, b: &str) -> usize {
    let b: Vec<char> = b.chars().collect();
    let mut row: Vec<usize> = (0..=b.len()).collect();
    for (i, ca) in a.chars().enumerate() {
        let mut prev = row[0];
        row[0] = i + 1;
        for (j, cb) in b.iter().enumerate() {
            let here = row[j + 1];
            row[j + 1] = (prev + usize::from(ca != *cb))
                .min(row[j] + 1)
                .min(here + 1);
            prev = here;
        }
    }
    row[b.len()]
}

/// Every key of `o` not in `known` is a problem: one that belongs to
/// another kind of step says so (`elsewhere`), any other is unknown, with
/// the nearest known key when one is close.
pub(crate) fn keys(
    ck: &mut Ck,
    at: &str,
    o: &Map<String, Value>,
    known: &[&str],
    elsewhere: &[(&str, &str)],
) {
    for k in o.keys() {
        if known.contains(&k.as_str()) {
            continue;
        }
        let field = join(at, k);
        if let Some((_, why)) = elsewhere.iter().find(|(e, _)| e == k) {
            ck.bad(&field, *why);
            continue;
        }
        let mut r = format!("unknown key \"{k}\"");
        if let Some(n) = known
            .iter()
            .map(|n| (distance(k, n), n))
            .filter(|(d, n)| *d <= 2 && *d < n.len())
            .min()
            .map(|(_, n)| n)
        {
            r.push_str(&format!(" - did you mean {n}?"));
        }
        r.push_str(&format!("; the keys here are {}", known.join(", ")));
        ck.bad(&field, r);
    }
}

pub(crate) fn text(ck: &mut Ck, field: &str, v: &Value) -> Option<String> {
    match v {
        Value::String(s) if !s.trim().is_empty() => Some(s.clone()),
        Value::String(_) => {
            ck.bad(field, "is empty");
            None
        }
        v => {
            ck.bad(field, format!("must be text, not {}", what(v)));
            None
        }
    }
}

pub(crate) fn opt_text(ck: &mut Ck, at: &str, o: &Map<String, Value>, k: &str) -> Option<String> {
    o.get(k).and_then(|v| text(ck, &join(at, k), v))
}

/// One of `choices`, else a problem saying which they are.
pub(crate) fn one_of(
    ck: &mut Ck,
    field: &str,
    v: &Value,
    choices: &[&str],
    noun: &str,
    help: &str,
) -> Option<String> {
    let s = text(ck, field, v)?;
    if choices.contains(&s.as_str()) {
        Some(s)
    } else {
        ck.bad(field, format!("\"{s}\" is not {noun}: {help}"));
        None
    }
}

fn usd(ck: &mut Ck, field: &str, v: &Value) -> Option<f64> {
    match v.as_f64() {
        Some(n) if n.is_finite() && n > 0.0 => Some(n),
        _ => {
            ck.bad(
                field,
                format!("must be a number of US dollars above 0, not {}", show(v)),
            );
            None
        }
    }
}

pub(crate) fn count(ck: &mut Ck, field: &str, v: &Value) -> Option<u32> {
    match v.as_u64().and_then(|n| u32::try_from(n).ok()) {
        Some(n) if n >= 1 => Some(n),
        _ => {
            ck.bad(
                field,
                format!("must be a whole number from 1, not {}", show(v)),
            );
            None
        }
    }
}

/// A value as a problem quotes it.
pub(crate) fn show(v: &Value) -> String {
    match v {
        Value::String(s) => format!("\"{s}\""),
        Value::Number(n) => n.to_string(),
        v => what(v).to_string(),
    }
}

/// `3h`, `90m`, `2h30m`: whole minutes, above 0.
fn duration(ck: &mut Ck, field: &str, v: &Value) -> Option<u32> {
    let help = "a duration such as 3h, 90m or 2h30m";
    let Value::String(s) = v else {
        let unit = if v.is_number() {
            " (a number has no unit)"
        } else {
            ""
        };
        ck.bad(field, format!("must be {help}, not {}{unit}", what(v)));
        return None;
    };
    match minutes(s) {
        Some(t) => Some(t),
        None => {
            ck.bad(field, format!("\"{s}\" is not {help}"));
            None
        }
    }
}

/// `42m`, `1h05m`, `3h`: minutes as a duration is written.
fn minutes_said(m: u32) -> String {
    match (m / 60, m % 60) {
        (0, m) => format!("{m}m"),
        (h, 0) => format!("{h}h"),
        (h, m) => format!("{h}h{m:02}m"),
    }
}

/// A step's `timeout`: a duration, a minute or more, and no more than the
/// run's whole active time (`run_active`, in minutes, when that was read).
/// Each problem names the step.
fn timeout(
    ck: &mut Ck,
    field: &str,
    step: &str,
    v: &Value,
    run_active: Option<u32>,
) -> Option<u32> {
    let help = "a duration of a minute or more, such as 30m, 2h or 1h30m";
    let Value::String(s) = v else {
        let unit = if v.is_number() {
            " (a number has no unit)"
        } else {
            ""
        };
        ck.bad(
            field,
            format!("{step}'s timeout must be {help}, not {}{unit}", what(v)),
        );
        return None;
    };
    let Some(t) = minutes(s) else {
        ck.bad(field, format!("{step}'s timeout, \"{s}\", is not {help}"));
        return None;
    };
    match run_active {
        Some(a) if t > a => {
            ck.bad(
                field,
                format!(
                    "{step}'s timeout, {}, is more than the whole run's active time (limits.active_time: {}): a round of {step} that long would take the run past its cap",
                    minutes_said(t),
                    minutes_said(a)
                ),
            );
            None
        }
        _ => Some(t),
    }
}

fn minutes(s: &str) -> Option<u32> {
    let (h, rest) = match s.split_once('h') {
        Some((h, rest)) => (Some(h), rest),
        None => (None, s),
    };
    let m = if rest.is_empty() {
        None
    } else {
        Some(rest.strip_suffix('m')?)
    };
    let num = |p: &str| -> Option<u32> {
        if p.is_empty() || !p.bytes().all(|c| c.is_ascii_digit()) {
            return None;
        }
        p.parse().ok()
    };
    let h = match h {
        Some(h) => num(h)?,
        None => 0,
    };
    let m = match m {
        Some(m) => num(m)?,
        None => 0,
    };
    h.checked_mul(60)?.checked_add(m).filter(|t| *t > 0)
}

fn field_name(s: &str) -> bool {
    let mut c = s.chars();
    matches!(c.next(), Some('a'..='z')) && c.all(|c| matches!(c, 'a'..='z' | '0'..='9' | '_'))
}

/// A mapping of field name to type: what a step takes or returns, or what a
/// run starts with.
fn fields(ck: &mut Ck, at: &str, v: &Value) -> Vec<Field> {
    let o = match v {
        Value::Object(o) => o,
        Value::Array(_) => {
            ck.bad(
                at,
                "must map each field to its type (task: text), not list the names: the types are what let validate check the handover",
            );
            return Vec::new();
        }
        v => {
            ck.bad(
                at,
                format!(
                    "must be a mapping of field to type (task: text), not {}",
                    what(v)
                ),
            );
            return Vec::new();
        }
    };
    let mut out = Vec::new();
    for (k, t) in o {
        let f = join(at, k);
        if !field_name(k) {
            ck.bad(
                &f,
                "is not a field name: lower-case letters, digits and _, starting with a letter",
            );
            continue;
        }
        let Some(t) = text(ck, &f, t) else { continue };
        match Ty::parse(&t) {
            Ok(ty) => out.push(Field {
                name: k.clone(),
                ty,
            }),
            Err(e) => ck.bad(&f, e),
        }
    }
    out
}

fn runs_on(ck: &mut Ck, at: &str, v: &Value) -> Option<RunsOn> {
    let help = "host, or a sandbox ({sandbox: daytona, image: code})";
    match v {
        Value::String(s) if s == "host" => Some(RunsOn::Host),
        Value::String(s) => {
            ck.bad(at, format!("\"{s}\" is not a place to run: {help}"));
            None
        }
        Value::Object(o) => {
            keys(ck, at, o, &["sandbox", "image", "size"], &[]);
            let provider = match o.get("sandbox") {
                None => {
                    ck.bad(
                        &join(at, "sandbox"),
                        "missing: name the sandbox provider (local-docker or daytona)",
                    );
                    None
                }
                // cel-sandbox's test fake, and only under the test suite
                // (lib/common.sh cel_under_suite): the suite runs a sandbox
                // step there, never a real one.
                Some(Value::String(s)) if s == "fake" && cel_inbox::under_suite() => {
                    Some(s.clone())
                }
                Some(v) => one_of(
                    ck,
                    &join(at, "sandbox"),
                    v,
                    PROVIDERS,
                    "a sandbox provider",
                    "local-docker or daytona",
                ),
            };
            let image = match o.get("image") {
                None => Some("code".to_string()),
                Some(v) => one_of(
                    ck,
                    &join(at, "image"),
                    v,
                    &["code", "platform"],
                    "an image",
                    "code (implement, review) or platform (the app's services and a browser, for QA)",
                ),
            };
            let size = match o.get("size") {
                None => Ok(None),
                Some(v) => one_of(
                    ck,
                    &join(at, "size"),
                    v,
                    &["small", "medium", "large"],
                    "a size",
                    "small, medium or large",
                )
                .map(Some)
                .ok_or(()),
            };
            match (provider, image, size) {
                (Some(provider), Some(image), Ok(size)) => Some(RunsOn::Sandbox {
                    provider,
                    image,
                    size,
                }),
                _ => None,
            }
        }
        v => {
            ck.bad(at, format!("must be {help}, not {}", what(v)));
            None
        }
    }
}

/// The environment of a step or job; `sandbox` when it runs in one, where
/// nothing may reach a host key.
fn env(ck: &mut Ck, at: &str, v: &Value, sandbox: bool, noun: &str) -> Vec<(String, String)> {
    let Value::Object(o) = v else {
        ck.bad(
            at,
            format!("must be a mapping of NAME: value, not {}", what(v)),
        );
        return Vec::new();
    };
    let mut out = Vec::new();
    for (k, v) in o {
        let f = join(at, k);
        let mut c = k.chars();
        if !(matches!(c.next(), Some('A'..='Z' | 'a'..='z' | '_'))
            && c.all(|c| c.is_ascii_alphanumeric() || c == '_'))
        {
            ck.bad(&f, "is not an environment variable name: letters, digits and _, not starting with a digit");
            continue;
        }
        let val = match v {
            Value::String(s) => s.clone(),
            Value::Number(n) => n.to_string(),
            v => {
                ck.bad(&f, format!("must be text, not {}", what(v)));
                continue;
            }
        };
        if sandbox {
            if let Some(why) = secret::sandbox_env(k, &val) {
                ck.bad(
                    &f,
                    format!(
                        "a {noun} that runs in a sandbox cannot ask for host keys or secrets: {why}. Keys stay on the host; a sandbox gets only its own capped model token (docs/sandboxes.md)"
                    ),
                );
                continue;
            }
        } else if let Some(why) = secret::literal(&val) {
            ck.bad(
                &f,
                format!("{why}: a credential is never written into a pipeline file (a host {noun} already has the host's environment)"),
            );
            continue;
        }
        out.push((k.clone(), val));
    }
    out
}

fn card(ck: &mut Ck, at: &str, v: &Value, owner_decision: bool) -> Option<Card> {
    let Value::Object(o) = v else {
        ck.bad(at, format!("must be a mapping (choice, options, recommend, if_ignored, group_key, urgent), not {}", what(v)));
        return None;
    };
    keys(
        ck,
        at,
        o,
        &[
            "choice",
            "options",
            "recommend",
            "if_ignored",
            "group_key",
            "urgent",
        ],
        &[],
    );
    let n = ck.p.len();
    let mut c = Card {
        choice: opt_text(ck, at, o, "choice"),
        if_ignored: opt_text(ck, at, o, "if_ignored"),
        group_key: opt_text(ck, at, o, "group_key"),
        ..Card::default()
    };
    if let Some(v) = o.get("urgent") {
        match v {
            Value::Bool(b) => c.urgent = *b,
            v => ck.bad(
                &join(at, "urgent"),
                format!("must be true or false, not {}", show(v)),
            ),
        }
    }
    let oat = join(at, "options");
    match o.get("options") {
        None => {}
        Some(_) if !owner_decision => ck.bad(
            &oat,
            "only an owner decision's card has options of its own: the card of a parked run carries the run engine's",
        ),
        Some(Value::Array(a)) => {
            for (i, v) in a.iter().enumerate() {
                let at = format!("{oat}[{i}]");
                let Value::Object(op) = v else {
                    ck.bad(&at, format!("must be a mapping (name, effect), not {}", what(v)));
                    continue;
                };
                keys(ck, &at, op, &["name", "effect"], &[]);
                let name = match op.get("name") {
                    None => {
                        ck.bad(&join(&at, "name"), "missing: the option's one-word name");
                        None
                    }
                    Some(v) => text(ck, &join(&at, "name"), v).filter(|n| {
                        let ok = is_word(n) && !c.options.iter().any(|(o, _)| o == n);
                        if !ok {
                            ck.bad(&join(&at, "name"), format!("\"{n}\" is not a new one-word name (lower-case letters, digits, _ and -)"));
                        }
                        ok
                    }),
                };
                let effect = match op.get("effect") {
                    None => {
                        ck.bad(&join(&at, "effect"), "missing: what choosing this option does");
                        None
                    }
                    Some(v) => text(ck, &join(&at, "effect"), v),
                };
                if let (Some(n), Some(e)) = (name, effect) {
                    c.options.push((n, e));
                }
            }
        }
        Some(v) => ck.bad(&oat, format!("must be a list of options ({{name, effect}}), not {}", what(v))),
    }
    if owner_decision {
        if !o.contains_key("choice") {
            ck.bad(
                &join(at, "choice"),
                "missing: the one line the owner answers",
            );
        }
        if !o.contains_key("options") {
            ck.bad(
                &oat,
                "missing: an owner decision needs at least two options",
            );
        } else if c.options.len() < 2 && ck.p.len() == n {
            ck.bad(&oat, "an owner decision needs at least two options");
        }
    }
    if let Some(v) = o.get("recommend") {
        if let Some(r) = text(ck, &join(at, "recommend"), v) {
            if c.options.iter().any(|(n, _)| *n == r) {
                c.recommend = Some(r);
            } else {
                ck.bad(
                    &join(at, "recommend"),
                    format!("\"{r}\" is not one of the card's options"),
                );
            }
        }
    }
    (ck.p.len() == n).then_some(c)
}

/// What a step's `next` rule says, before the cross-step checks.
struct RuleAt {
    at: String,
    rule: Rule,
}

/// A step as far as it parsed, for the cross-step checks.
struct Draft {
    at: String,
    label: String,
    takes: Vec<Field>,
    returns: Vec<Field>,
    conditional: bool,
    max_rounds: Option<u32>,
    rules: Vec<RuleAt>,
    step: Option<Step>,
}

struct Ctx<'a> {
    index: &'a HashMap<String, usize>,
    ids: &'a [String],
    jobs: &'a [String],
    /// The product's repo reviewer: its recurring job with role: reviewer.
    reviewer_job: Option<&'a str>,
    /// The box's shared agents, when the file is checked against them
    /// ([`check_declared`]).
    shared: Option<&'a Declared>,
    run_budget: Option<f64>,
    /// The run's `limits.active_time`, in minutes.
    run_active: Option<u32>,
}

fn condition(ck: &mut Ck, at: &str, s: &str, returns: &[Field]) -> Option<(String, bool, String)> {
    let (f, negate, v) = match s.split_once("!=") {
        Some((f, v)) => (f, true, v),
        None => match s.split_once('=') {
            Some((f, v)) => (f, false, v),
            None => ("", false, ""),
        },
    };
    let (f, v) = (f.trim(), v.trim());
    if f.is_empty() || v.is_empty() {
        ck.bad(at, format!("\"{s}\" is not a condition: field=value or field!=value, with a field this step returns"));
        return None;
    }
    let Some(field) = returns.iter().find(|x| x.name == f) else {
        let have: Vec<&str> = returns.iter().map(|x| x.name.as_str()).collect();
        let list = if have.is_empty() {
            "it returns nothing".to_string()
        } else {
            format!("it returns {}", have.join(", "))
        };
        ck.bad(at, format!("{f} is not a field this step returns ({list})"));
        return None;
    };
    let fits = match &field.ty {
        Ty::Choice(w) => {
            if !w.iter().any(|w| w == v) {
                ck.bad(
                    at,
                    format!("\"{v}\" is not one of {f}'s choices ({})", w.join(", ")),
                );
                return None;
            }
            true
        }
        Ty::List(_) => {
            ck.bad(at, format!("{f} is a list, which a rule cannot compare: return the outcome as a field of its own"));
            return None;
        }
        Ty::Named(n) if n == "bool" => v == "true" || v == "false",
        Ty::Named(n) if n == "number" || n == "usd" => v.parse::<f64>().is_ok(),
        Ty::Named(_) => true,
    };
    if !fits {
        ck.bad(
            at,
            format!("\"{v}\" is not a value {f} can hold ({})", field.ty),
        );
        return None;
    }
    Some((f.to_string(), negate, v.to_string()))
}

fn rules(ck: &mut Ck, at: &str, v: &Value, returns: &[Field], ctx: &Ctx) -> Vec<RuleAt> {
    let Value::Array(a) = v else {
        let why = if v.is_object() {
            "must be a list of rules, each {if: <field>=<value>, to: <step>}, checked in order - a mapping cannot keep their order"
                .to_string()
        } else {
            format!(
                "must be a list of rules ({{if: <field>=<value>, to: <step>}}), not {}",
                what(v)
            )
        };
        ck.bad(at, why);
        return Vec::new();
    };
    let mut out = Vec::new();
    for (i, v) in a.iter().enumerate() {
        let at = format!("{at}[{i}]");
        let Value::Object(o) = v else {
            ck.bad(
                &at,
                format!(
                    "must be a rule ({{if: <field>=<value>, to: <step>}}), not {}",
                    what(v)
                ),
            );
            continue;
        };
        keys(ck, &at, o, &["if", "to", "limit"], &[]);
        let cond = match o.get("if") {
            None => {
                ck.bad(
                    &join(&at, "if"),
                    "missing: the condition, field=value or field!=value",
                );
                None
            }
            Some(v) => text(ck, &join(&at, "if"), v)
                .and_then(|s| condition(ck, &join(&at, "if"), &s, returns)),
        };
        let to = match o.get("to") {
            None => {
                ck.bad(&join(&at, "to"), "missing: the step the run goes to (or ask, park or done)");
                None
            }
            Some(v) => text(ck, &join(&at, "to"), v).and_then(|t| match t.as_str() {
                "ask" => Some(Target::Ask),
                "park" => Some(Target::Park),
                "done" => Some(Target::Done),
                t => match ctx.index.get(t) {
                    Some(i) => Some(Target::Step(*i)),
                    None => {
                        ck.bad(
                            &join(&at, "to"),
                            format!(
                                "\"{t}\" is not a step of this pipeline ({}), nor ask, park or done",
                                ctx.ids.join(", ")
                            ),
                        );
                        None
                    }
                },
            }),
        };
        let limit = o
            .get("limit")
            .and_then(|v| count(ck, &join(&at, "limit"), v));
        if o.contains_key("limit") && limit.is_none() {
            continue;
        }
        if let (Some((field, negate, value)), Some(to)) = (cond, to) {
            out.push(RuleAt {
                at,
                rule: Rule {
                    field,
                    negate,
                    value,
                    to,
                    limit,
                },
            });
        }
    }
    out
}

/// Keys that belong to another kind of step, and what to say about them.
fn elsewhere(kind: &str) -> Vec<(&'static str, &'static str)> {
    let agent = "is for agent steps";
    let script = "is for script steps (run is the command)";
    let decision = "is for decision steps";
    match kind {
        "agent" => vec![
            ("run", script),
            ("decision", decision),
            ("rules", decision),
            ("mode", decision),
        ],
        "script" => vec![
            ("lifespan", agent),
            ("owner", agent),
            ("profile", agent),
            ("repo", "is for one-time agent steps: the repo a sandboxed agent works in"),
            ("decision", decision),
            ("rules", decision),
            ("mode", decision),
        ],
        _ => vec![
            ("lifespan", agent),
            ("owner", agent),
            ("profile", agent),
            ("repo", "is for one-time agent steps: the repo a sandboxed agent works in"),
            ("run", script),
            ("runs_on", "a decision step runs on the host, in the steward: it takes no runs_on"),
            ("env", "a decision step runs on the host, in the steward: it takes no env"),
            ("returns", "a decision step's returns are fixed by its decision (docs/pipelines.md)"),
            ("budget_usd", "a decision step spends nothing"),
            ("max_rounds", "is for agent and script steps: limit a back-edge to a decision step with the rule's limit"),
            ("timeout", "is for agent and script steps: an owner decision waits for a person, however long, and the checkpoint's call has the default timeout"),
        ],
    }
}

fn step(ck: &mut Ck, at: &str, label: &str, o: &Map<String, Value>, ctx: &Ctx) -> Draft {
    let kind = match o.get("kind") {
        None => {
            ck.bad(
                &join(at, "kind"),
                "missing: a step is agent (an agent's judgement), script (a command's certainty) or decision (control)",
            );
            None
        }
        Some(Value::String(k)) if matches!(k.as_str(), "agent" | "script" | "decision") => {
            Some(k.clone())
        }
        Some(Value::String(k)) => {
            ck.bad(
                &join(at, "kind"),
                format!("\"{k}\" is not a step kind: a step is agent (an agent's judgement), script (a command's certainty) or decision (control: the checkpoint or the owner)"),
            );
            None
        }
        Some(v) => {
            ck.bad(
                &join(at, "kind"),
                format!("must be agent, script or decision, not {}", what(v)),
            );
            None
        }
    };
    let k = kind.as_deref().unwrap_or("");
    let known: Vec<&str> = match k {
        "agent" => [COMMON, AGENT].concat(),
        "script" => [COMMON, SCRIPT].concat(),
        "decision" => [COMMON, DECISION].concat(),
        _ => {
            let mut all = [COMMON, AGENT, SCRIPT, DECISION].concat();
            all.sort_unstable();
            all.dedup();
            all
        }
    };
    let away = if kind.is_some() {
        elsewhere(k)
    } else {
        Vec::new()
    };
    keys(ck, at, o, &known, &away);
    let start = ck.p.len();

    let name = opt_text(ck, at, o, "name");
    let about = opt_text(ck, at, o, "about");
    let takes = o
        .get("takes")
        .map(|v| fields(ck, &join(at, "takes"), v))
        .unwrap_or_default();
    let when_paths = match o.get("when") {
        None => Vec::new(),
        Some(Value::Object(w)) => {
            let wat = join(at, "when");
            keys(ck, &wat, w, &["paths"], &[]);
            let pat = join(&wat, "paths");
            match w.get("paths") {
                None => {
                    ck.bad(
                        &pat,
                        "missing: the change paths that make the step run (globs)",
                    );
                    Vec::new()
                }
                Some(Value::Array(a)) if !a.is_empty() => a
                    .iter()
                    .enumerate()
                    .filter_map(|(i, v)| text(ck, &format!("{pat}[{i}]"), v))
                    .collect(),
                Some(v) => {
                    ck.bad(
                        &pat,
                        format!(
                            "must be a list of one or more path patterns, not {}",
                            what(v)
                        ),
                    );
                    Vec::new()
                }
            }
        }
        Some(v) => {
            ck.bad(
                &join(at, "when"),
                format!("must be a mapping ({{paths: [...]}}), not {}", what(v)),
            );
            Vec::new()
        }
    };
    let unmatched = match o.get("unmatched") {
        None => Some(Unmatched::Park),
        Some(v) => one_of(
            ck,
            &join(at, "unmatched"),
            v,
            &["park", "ask"],
            "where a stuck run goes",
            "park (with the product agent) or ask (a decision card for the owner)",
        )
        .map(|s| {
            if s == "ask" {
                Unmatched::Ask
            } else {
                Unmatched::Park
            }
        }),
    };
    let spends = k == "agent" || k == "script";
    let max_rounds = o
        .get("max_rounds")
        .filter(|_| spends)
        .and_then(|v| count(ck, &join(at, "max_rounds"), v));
    let budget_usd = o.get("budget_usd").filter(|_| spends).and_then(|v| {
        let f = join(at, "budget_usd");
        let b = usd(ck, &f, v)?;
        match ctx.run_budget {
            Some(r) if b > r => {
                ck.bad(&f, format!("is more than the whole run's budget (limits.budget_usd: {r}), so it can never be spent"));
                None
            }
            _ => Some(b),
        }
    });
    let timeout_minutes = o
        .get("timeout")
        .filter(|_| spends)
        .and_then(|v| timeout(ck, &join(at, "timeout"), label, v, ctx.run_active));

    // Where it runs, and its environment: one-time agent steps and scripts.
    let lifespan = if k == "agent" {
        match o.get("lifespan") {
            None => {
                ck.bad(
                    &join(at, "lifespan"),
                    "missing: one-time (an agent made for this step) or long-lived (the product agent, or a recurring job's agent)",
                );
                None
            }
            Some(v) => one_of(
                ck,
                &join(at, "lifespan"),
                v,
                &["one-time", "long-lived"],
                "a lifespan",
                "one-time or long-lived",
            )
            .map(|s| {
                if s == "one-time" {
                    Lifespan::OneTime
                } else {
                    Lifespan::LongLived
                }
            }),
        }
    } else {
        None
    };
    let long = lifespan == Some(Lifespan::LongLived);
    let mut runs = Some(RunsOn::Host);
    let mut envs = Vec::new();
    if long {
        if o.contains_key("runs_on") {
            ck.bad(
                &join(at, "runs_on"),
                "a long-lived step runs where its agent lives: the product agent and a shared agent on the host, a recurring job where its recurring[].runs_on says",
            );
        }
        if o.contains_key("env") {
            ck.bad(&join(at, "env"), "a long-lived step's agent keeps its own environment: give env to its recurring job (the product agent and a shared agent keep theirs)");
        }
    } else if k == "agent" || k == "script" {
        if let Some(v) = o.get("runs_on") {
            runs = runs_on(ck, &join(at, "runs_on"), v);
        }
        if let (Some(v), Some(r)) = (o.get("env"), runs.as_ref()) {
            envs = env(
                ck,
                &join(at, "env"),
                v,
                matches!(r, RunsOn::Sandbox { .. }),
                "step",
            );
        }
    }
    // A one-time step on a sandbox names the repo its agent works in (none
    // when its product has one; cel agent start says which it is).
    let repo = match o.get("repo") {
        Some(_) if long => {
            ck.bad(
                &join(at, "repo"),
                "a long-lived step's agent keeps its own checkout: repo is for a one-time step on a sandbox",
            );
            None
        }
        Some(v) if k == "agent" => match runs.as_ref() {
            Some(RunsOn::Sandbox { .. }) => text(ck, &join(at, "repo"), v),
            Some(RunsOn::Host) => {
                ck.bad(
                    &join(at, "repo"),
                    "a step on the host works in its product's folder: repo names the repo a sandboxed step's agent works in (runs_on: sandbox)",
                );
                None
            }
            None => None,
        },
        _ => None,
    };
    if let (Some(b), Some(RunsOn::Sandbox { .. })) = (budget_usd, runs.as_ref()) {
        if b < SPEND_FLOOR_USD {
            ck.bad(
                &join(at, "budget_usd"),
                format!("is less than USD {SPEND_FLOOR_USD:.2}, the least a step that runs in a sandbox starts with, so it would never start"),
            );
        }
    }

    let mut returns = if k == "agent" || k == "script" {
        o.get("returns")
            .map(|v| fields(ck, &join(at, "returns"), v))
            .unwrap_or_default()
    } else {
        Vec::new()
    };
    scope_drift(ck, &join(at, "returns"), &returns);
    let owner_decision =
        k == "decision" && o.get("decision").and_then(Value::as_str) == Some("owner");
    let card_v = match o.get("card") {
        Some(v) => card(ck, &join(at, "card"), v, owner_decision),
        None if owner_decision => {
            ck.bad(
                &join(at, "card"),
                "missing: an owner decision is a decision card - its choice and at least two options",
            );
            None
        }
        None => None,
    };

    let kind_v = match k {
        "agent" => {
            let owner = match (lifespan, o.get("owner")) {
                (Some(Lifespan::LongLived), None) => {
                    ck.bad(
                        &join(at, "owner"),
                        "missing: a long-lived step names its agent: product-agent, a recurring job's id, or shared:<name> (a shared agent of the box)",
                    );
                    None
                }
                (Some(Lifespan::LongLived), Some(v)) => text(ck, &join(at, "owner"), v).filter(|w| {
                    if let Some(name) = w.strip_prefix(shared::PREFIX) {
                        return shared_owner(ck, at, label, name, &takes, &returns, ctx);
                    }
                    let ok = w == PRODUCT_AGENT || ctx.jobs.contains(w);
                    // The engine does not run a step a recurring job owns:
                    // a checked file (validate, save, run start, adopt) says
                    // so. A run's own copy is read without the box, and
                    // without this rule.
                    if let (true, Some(d), LongLivedOwner::RecurringJob(job)) =
                        (ok, ctx.shared, long_lived_owner(w))
                    {
                        ck.bad(
                            &join(at, "owner"),
                            job_owned(d, label, job, &returns, ctx.reviewer_job),
                        );
                    }
                    if !ok {
                        let jobs = if ctx.jobs.is_empty() { "none".to_string() } else { ctx.jobs.join(", ") };
                        ck.bad(
                            &join(at, "owner"),
                            format!("\"{w}\" is not product-agent, a recurring job's id or shared:<name> (recurring jobs: {jobs})"),
                        );
                    }
                    ok
                }),
                (Some(Lifespan::OneTime), Some(_)) => {
                    ck.bad(
                        &join(at, "owner"),
                        "a one-time step's agent is made for the step: owner names a long-lived step's agent (take it out, or make the step long-lived)",
                    );
                    None
                }
                _ => None,
            };
            let profile = match o.get("profile") {
                Some(_) if long => {
                    ck.bad(
                        &join(at, "profile"),
                        "a long-lived step's agent keeps its own profile: the product agent's role profile, its recurring job's profile, or, for a shared agent, this workspace's reviewer or QA model",
                    );
                    None
                }
                Some(v) => text(ck, &join(at, "profile"), v),
                None => None,
            };
            lifespan.map(|lifespan| Kind::Agent {
                lifespan,
                owner,
                profile,
                repo,
            })
        }
        "script" => {
            let run = match o.get("run") {
                None => {
                    ck.bad(
                        &join(at, "run"),
                        "missing: the command the step runs, with {field} for what it takes",
                    );
                    None
                }
                Some(v) => text(ck, &join(at, "run"), v),
            };
            if let Some(why) = run.as_deref().and_then(secret::literal) {
                ck.bad(
                    &join(at, "run"),
                    format!("{why}: a credential is never written into a pipeline file, nor into the command a step runs"),
                );
            }
            if let Some(r) = &run {
                for p in placeholders(r) {
                    if !takes.iter().any(|f| f.name == p) {
                        ck.bad(
                            &join(at, "run"),
                            format!(
                                "uses {{{p}}}, which this step does not take: add {p} to takes"
                            ),
                        );
                    }
                }
            }
            run.map(|run| Kind::Script { run })
        }
        "decision" => {
            let d = match o.get("decision") {
                None => {
                    ck.bad(
                        &join(at, "decision"),
                        "missing: checkpoint (the risk checkpoint's call: land, ask or block) or owner (a decision card the owner answers)",
                    );
                    None
                }
                Some(v) => one_of(
                    ck,
                    &join(at, "decision"),
                    v,
                    &["checkpoint", "owner"],
                    "a decision",
                    "checkpoint or owner",
                ),
            };
            match d.as_deref() {
                Some("checkpoint") => {
                    let rules = match o.get("rules") {
                        None => Some("r1".to_string()),
                        Some(v) => text(ck, &join(at, "rules"), v).filter(|r| {
                            let ok = r.len() > 1
                                && r.starts_with('r')
                                && r[1..].bytes().all(|c| c.is_ascii_digit());
                            if !ok {
                                ck.bad(
                                    &join(at, "rules"),
                                    format!("\"{r}\" is not a rules version (r1, r2, ...)"),
                                );
                            }
                            ok
                        }),
                    };
                    let mode = match o.get("mode") {
                        None => Some("record-only".to_string()),
                        Some(Value::String(m)) if m == "live" => {
                            ck.bad(
                                &join(at, "mode"),
                                "live is not available yet: the checkpoint only records until its gate is met and live mode lands (factory plan P8); use record-only",
                            );
                            None
                        }
                        Some(v) => one_of(
                            ck,
                            &join(at, "mode"),
                            v,
                            &["record-only"],
                            "a mode",
                            "record-only (live comes with P8)",
                        ),
                    };
                    returns = vec![
                        fixed("call", "land|ask|block"),
                        fixed("score", "number"),
                        fixed("reasons", "text[]"),
                    ];
                    match (rules, mode) {
                        (Some(rules), Some(mode)) => {
                            Some(Kind::Decision(Decision::Checkpoint { rules, mode }))
                        }
                        _ => None,
                    }
                }
                Some(_) => {
                    for x in ["rules", "mode"] {
                        if o.contains_key(x) {
                            ck.bad(&join(at, x), "is for the checkpoint decision");
                        }
                    }
                    if let Some(c) = card_v.as_ref().filter(|c| c.options.len() >= 2) {
                        let names: Vec<&str> = c.options.iter().map(|(n, _)| n.as_str()).collect();
                        returns = vec![fixed("answer", &names.join("|"))];
                    }
                    Some(Kind::Decision(Decision::Owner))
                }
                None => None,
            }
        }
        _ => None,
    };

    let rules_v = o
        .get("next")
        .map(|v| rules(ck, &join(at, "next"), v, &returns, ctx))
        .unwrap_or_default();
    let ok = ck.p.len() == start;
    let step = match (ok, kind_v, runs, unmatched, ctx.index.get(label)) {
        (true, Some(kind), Some(runs_on), Some(unmatched), Some(_)) => Some(Step {
            id: label.to_string(),
            name,
            about,
            kind,
            runs_on,
            env: envs,
            when_paths: when_paths.clone(),
            takes: takes.clone(),
            returns: returns.clone(),
            next: rules_v.iter().map(|r| r.rule.clone()).collect(),
            unmatched,
            budget_usd,
            max_rounds,
            timeout_minutes,
            card: card_v,
        }),
        _ => None,
    };
    Draft {
        at: at.to_string(),
        label: label.to_string(),
        takes,
        returns,
        conditional: !when_paths.is_empty(),
        max_rounds,
        rules: rules_v,
        step,
    }
}

/// A LONG-LIVED STEP A SHARED AGENT OWNS (`owner: shared:<name>`,
/// docs/shared-agents.md). Always: the name is a shared agent's, and the
/// step takes the PR and the head its job works on. With the box's shared
/// agents (`ctx.shared`): the name is declared there, its kind fits what the
/// step returns (a reviewer's step a review's verdict, a QA agent's QA's
/// outcome), and a shared reviewer is not beside the product's own repo
/// reviewer - both would read and sign as each PR's review alias. Whether
/// it is declared is never part of reading a run's record ([`check`]). True
/// when the owner names a shared agent.
fn shared_owner(
    ck: &mut Ck,
    at: &str,
    label: &str,
    name: &str,
    takes: &[Field],
    returns: &[Field],
    ctx: &Ctx,
) -> bool {
    let f = join(at, "owner");
    let owner = format!("{}{name}", shared::PREFIX);
    if !is_word(name) || name.len() > shared::NAME_MAX {
        ck.bad(
            &f,
            format!(
                "\"{owner}\" names no shared agent: after {} comes its name (lower-case letters, digits, _ and -, at most {} characters)",
                shared::PREFIX,
                shared::NAME_MAX
            ),
        );
        return false;
    }
    let has = |t: &str| {
        takes
            .iter()
            .any(|x| matches!(&x.ty, Ty::Named(n) if n == t))
    };
    if !has("pr") || !has("sha") {
        ck.bad(
            &join(at, "takes"),
            format!("{label} is owned by {owner}, whose job is a PR at a head: it takes a pr and a sha (takes: {{pr: pr, head: sha, ...}})"),
        );
    }
    let Some(d) = ctx.shared else {
        return true;
    };
    let a = match shared::find(d, name) {
        Ok(a) => a,
        Err(why) => {
            ck.bad(&f, why);
            return true;
        }
    };
    if let Err(why) = shared::kind_fits(a, label, judgement_of(returns).map(|(_, j)| j)) {
        ck.bad(&f, why);
    }
    if let (SharedKind::Reviewer, Some(j)) = (a.kind, ctx.reviewer_job) {
        ck.bad(
            &f,
            format!("{owner} is a shared reviewer, and recurring.{j} is this product's repo reviewer: both would review this product's PRs as each PR's review alias and sign as it - keep one (take role: reviewer off {j}, or give {label} another owner)"),
        );
    }
    true
}

/// The problem for a step a recurring job owns, in a file checked against
/// the box: the engine does not run such a step yet, so the message names
/// what to use instead - a shared agent of the box whose kind fits what the
/// step returns, when it declares one.
fn job_owned(
    d: &Declared,
    label: &str,
    job: &str,
    returns: &[Field],
    reviewer_job: Option<&str>,
) -> String {
    let judges = judgement_of(returns).map(|(_, j)| j);
    let instead = match &d.agents {
        Ok(agents) => match agents
            .iter()
            .find(|a| shared::kind_fits(a, label, judges).is_ok())
        {
            // A shared reviewer is refused beside the product's repo reviewer
            // (shared_owner), so following the advice there means taking the
            // reviewer role off that job too.
            Some(a) if a.kind == SharedKind::Reviewer && reviewer_job.is_some() => format!(
                "use owner: product-agent, or take role: reviewer off {} (the box's shared reviewer then reviews this product's PRs) and use owner: shared:{}",
                reviewer_job.unwrap_or_default(),
                a.name
            ),
            Some(a) => format!(
                "use owner: shared:{} (the box's shared {}, which fits what the step returns), or owner: product-agent",
                a.name,
                a.kind.word()
            ),
            None => "use owner: product-agent, or a shared agent of the box whose kind fits what the step returns (cel shared validate lists them)".to_string(),
        },
        Err(_) => "use owner: product-agent, or shared:<name> once the box's shared agents file is valid (cel shared validate)".to_string(),
    };
    format!(
        "\"{job}\" is a recurring job, and the run engine does not run a step a recurring job owns yet (its agent runs on its own triggers only): {instead}"
    )
}

/// `scope_drift` IS A REVIEW'S WORD on how far the change has drifted from
/// its handover: a step returns it only beside a review's verdict (a
/// choice with approved and changes), as a choice of [`DRIFTS`] that has
/// `none` - a review that finds no drift says so.
fn scope_drift(ck: &mut Ck, at: &str, returns: &[Field]) {
    let Some(f) = returns.iter().find(|f| f.name == SCOPE_DRIFT) else {
        return;
    };
    let at = join(at, SCOPE_DRIFT);
    let fits = matches!(&f.ty, Ty::Choice(w)
        if w.iter().all(|x| DRIFTS.contains(&x.as_str())) && w.iter().any(|x| x == "none"));
    if !fits {
        ck.bad(
            &at,
            format!(
                "is a review's word on how far the change has drifted from its handover: a choice of {} that has none (a review that finds no drift says so), not {}",
                DRIFTS.join("|"),
                f.ty
            ),
        );
    }
    let reviews = returns
        .iter()
        .any(|g| matches!(&g.ty, Ty::Choice(w) if Judges::of(w) == Some(Judges::Review)));
    if !reviews {
        ck.bad(
            &at,
            "is returned only by a review step: one that returns a review's verdict, a choice with approved and changes",
        );
    }
}

fn fixed(name: &str, ty: &str) -> Field {
    Field {
        name: name.to_string(),
        ty: Ty::parse(ty).expect("a built-in type parses"),
    }
}

/// The `{field}` names in a script's command.
fn placeholders(run: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut rest = run;
    while let Some(i) = rest.find('{') {
        rest = &rest[i + 1..];
        if let Some(j) = rest.find('}') {
            if field_name(&rest[..j]) {
                out.push(rest[..j].to_string());
            }
        }
    }
    out
}

fn job(ck: &mut Ck, at: &str, o: &Map<String, Value>) -> Option<Job> {
    keys(ck, at, o, JOB, &[]);
    let start = ck.p.len();
    let about = opt_text(ck, at, o, "about");
    let trigger = match o.get("trigger") {
        None => {
            ck.bad(&join(at, "trigger"), "missing: pr_head (each PR head), issue_opened (each new issue) or cron <five fields>");
            None
        }
        Some(v) => text(ck, &join(at, "trigger"), v).and_then(|t| match t.as_str() {
            "pr_head" => Some(Trigger::PrHead),
            "issue_opened" => Some(Trigger::IssueOpened),
            t => match t.strip_prefix("cron ") {
                Some(c)
                    if c.split_whitespace().count() == 5
                        && c.split_whitespace().all(|f| f.bytes().all(|b| b.is_ascii_digit() || b"*/,-".contains(&b))) =>
                {
                    Some(Trigger::Cron(c.split_whitespace().collect::<Vec<_>>().join(" ")))
                }
                Some(_) => {
                    ck.bad(
                        &join(at, "trigger"),
                        format!("\"{t}\" is not a cron schedule: five fields (minute hour day month weekday), such as cron 0 2 * * *"),
                    );
                    None
                }
                None => {
                    ck.bad(
                        &join(at, "trigger"),
                        format!("\"{t}\" is not a trigger: pr_head (each PR head), issue_opened (each new issue) or cron <five fields>"),
                    );
                    None
                }
            },
        }),
    };
    let runs = match o.get("runs_on") {
        None => Some(RunsOn::Host),
        Some(v) => runs_on(ck, &join(at, "runs_on"), v),
    };
    // THE REPO REVIEWER (docs/pipelines.md "The repo reviewer"): a job whose
    // agent reviews each new head of each PR, so its trigger is pr_head, and
    // it runs on this host, beside the clones its reviews check out.
    let role = match o.get("role") {
        None => Some(JobRole::Solo),
        Some(v) => text(ck, &join(at, "role"), v).and_then(|r| match r.as_str() {
            "solo" => Some(JobRole::Solo),
            "reviewer" => Some(JobRole::Reviewer),
            r => {
                ck.bad(
                    &join(at, "role"),
                    format!("\"{r}\" is not a job's role: solo (a lane of the product's own agent, the default) or reviewer (the product's repo reviewer)"),
                );
                None
            }
        }),
    };
    if role == Some(JobRole::Reviewer) {
        if trigger.as_ref().is_some_and(|t| *t != Trigger::PrHead) {
            ck.bad(
                &join(at, "trigger"),
                "a reviewer's jobs are each PR's new heads: its trigger is pr_head",
            );
        }
        if matches!(runs, Some(RunsOn::Sandbox { .. })) {
            ck.bad(
                &join(at, "runs_on"),
                "a reviewer runs on this host, beside the clones its reviews check out: leave runs_on out",
            );
        }
    }
    let envs = match (o.get("env"), runs.as_ref()) {
        (Some(v), Some(r)) => env(
            ck,
            &join(at, "env"),
            v,
            matches!(r, RunsOn::Sandbox { .. }),
            "job",
        ),
        _ => Vec::new(),
    };
    let profile = opt_text(ck, at, o, "profile");
    let budget_usd = o
        .get("budget_usd")
        .and_then(|v| usd(ck, &join(at, "budget_usd"), v));
    let id = o.get("id").and_then(Value::as_str)?.to_string();
    if ck.p.len() != start {
        return None;
    }
    Some(Job {
        id,
        about,
        trigger: trigger?,
        role: role?,
        runs_on: runs?,
        profile,
        env: envs,
        budget_usd,
    })
}

/// Reads the JSON form of a pipeline file. `stem` is the file's name without
/// `.yaml`, which must be the product the file names. A step a shared agent
/// owns is checked as far as the file says ([`shared_owner`]); a run's own
/// copy of its pipeline is read with this alone, so a shared agent the
/// owner drops from the box later never makes a run unreadable.
pub fn check(doc: &Value, stem: Option<&str>) -> Result<Pipeline, Vec<Problem>> {
    check_in(doc, stem, None)
}

/// [`check`], and each step a shared agent owns against the box's shared
/// agents, `shared`: `cel pipeline validate`, `save` and `run start` check a
/// file so.
pub fn check_declared(
    doc: &Value,
    stem: Option<&str>,
    shared: &Declared,
) -> Result<Pipeline, Vec<Problem>> {
    check_in(doc, stem, Some(shared))
}

fn check_in(
    doc: &Value,
    stem: Option<&str>,
    shared: Option<&Declared>,
) -> Result<Pipeline, Vec<Problem>> {
    let mut ck = Ck::default();
    let o = match doc {
        Value::Object(o) => o,
        Value::Null => {
            ck.bad(
                "(file)",
                "is empty: a pipeline file is a mapping with pipeline, version, limits and steps",
            );
            return Err(ck.p);
        }
        v => {
            ck.bad(
                "(file)",
                format!(
                    "holds {}, not a mapping with pipeline, version, limits and steps",
                    what(v)
                ),
            );
            return Err(ck.p);
        }
    };
    keys(&mut ck, "", o, TOP, &[]);

    let product = match o.get("pipeline") {
        None => {
            ck.bad(
                "pipeline",
                "missing: the product this pipeline is for (pipeline: <product>)",
            );
            None
        }
        Some(v) => text(&mut ck, "pipeline", v).filter(|p| {
            let ok = p
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'));
            if !ok {
                ck.bad("pipeline", format!("\"{p}\" is not a product name"));
            }
            ok
        }),
    };
    if let (Some(p), Some(stem)) = (&product, stem) {
        if p != stem {
            ck.bad(
                "pipeline",
                format!("\"{p}\" does not match the file's name ({stem}.yaml): a product's pipeline is .cel/pipelines/<product>.yaml"),
            );
        }
    }
    let version = match o.get("version") {
        None => {
            ck.bad(
                "version",
                format!("missing: this cel reads version {VERSION} (version: {VERSION})"),
            );
            None
        }
        Some(v) if v.as_u64() == Some(u64::from(VERSION)) => Some(VERSION),
        Some(v) => {
            ck.bad(
                "version",
                format!(
                    "{} is not a version this cel reads: it reads version {VERSION}",
                    show(v)
                ),
            );
            None
        }
    };
    let about = opt_text(&mut ck, "", o, "about");

    // limits: a missing block reports each field it should have held
    let empty = Map::new();
    let lo = match o.get("limits") {
        None => Some(&empty),
        Some(Value::Object(l)) => Some(l),
        Some(v) => {
            ck.bad(
                "limits",
                format!(
                    "must be a mapping (budget_usd, active_time, back_edges), not {}",
                    what(v)
                ),
            );
            None
        }
    };
    let mut budget = None;
    let mut active = None;
    let mut back_edges = None;
    if let Some(l) = lo {
        keys(
            &mut ck,
            "limits",
            l,
            &["budget_usd", "active_time", "back_edges"],
            &[],
        );
        budget = match l.get("budget_usd") {
            None => {
                ck.bad(
                    "limits.budget_usd",
                    "missing: every run needs a budget in US dollars; reaching it parks the run as a decision card",
                );
                None
            }
            Some(v) => usd(&mut ck, "limits.budget_usd", v),
        };
        active = match l.get("active_time") {
            None => {
                ck.bad(
                    "limits.active_time",
                    "missing: every run needs a cap on its active time, such as 3h; agents on a subscription spend no dollars, so only this cap stops one that loops",
                );
                None
            }
            Some(v) => duration(&mut ck, "limits.active_time", v),
        };
        back_edges = l
            .get("back_edges")
            .and_then(|v| count(&mut ck, "limits.back_edges", v));
    }

    let input = match o.get("input") {
        None => vec![fixed("request", "text")],
        Some(v) => fields(&mut ck, "input", v),
    };
    let start = match o.get("start") {
        None => vec!["owner".to_string()],
        Some(Value::Array(a)) if !a.is_empty() => {
            let mut out: Vec<String> = Vec::new();
            for (i, v) in a.iter().enumerate() {
                let f = format!("start[{i}]");
                if let Some(s) = one_of(
                    &mut ck,
                    &f,
                    v,
                    STARTS,
                    "a way to start a run",
                    "owner (the owner's ask), triage (a new issue) or a2a (another app's task)",
                ) {
                    if out.contains(&s) {
                        ck.bad(&f, format!("\"{s}\" is listed twice"));
                    } else {
                        out.push(s);
                    }
                }
            }
            out
        }
        Some(v) => {
            ck.bad(
                "start",
                format!(
                    "must be a list of one or more of owner, triage and a2a, not {}",
                    what(v)
                ),
            );
            Vec::new()
        }
    };

    // recurring jobs first: a long-lived step's owner may name one
    let mut jobs = Vec::new();
    let mut job_ids: Vec<String> = Vec::new();
    match o.get("recurring") {
        None => {}
        Some(Value::Array(a)) => {
            for (i, v) in a.iter().enumerate() {
                let Value::Object(jo) = v else {
                    ck.bad(
                        &format!("recurring[{i}]"),
                        format!(
                            "must be a mapping (id, trigger, runs_on, ...), not {}",
                            what(v)
                        ),
                    );
                    continue;
                };
                let at = match jo.get("id") {
                    None => {
                        ck.bad(
                            &format!("recurring[{i}].id"),
                            "missing: every recurring job has an id",
                        );
                        format!("recurring[{i}]")
                    }
                    Some(Value::String(id))
                        if is_word(id) && id != PRODUCT_AGENT && !job_ids.contains(id) =>
                    {
                        job_ids.push(id.clone());
                        format!("recurring.{id}")
                    }
                    Some(v) => {
                        let why = match v.as_str() {
                            Some(PRODUCT_AGENT) => {
                                "product-agent is the product's own agent, not a recurring job"
                                    .to_string()
                            }
                            Some(id) if job_ids.iter().any(|j| j == id) => format!(
                                "\"{id}\" is the id of another recurring job too: ids are unique"
                            ),
                            Some(id) => format!(
                                "\"{id}\" is not an id: lower-case letters, digits, _ and -"
                            ),
                            None => format!("must be text, not {}", what(v)),
                        };
                        ck.bad(&format!("recurring[{i}].id"), why);
                        format!("recurring[{i}]")
                    }
                };
                if let Some(j) = job(&mut ck, &at, jo) {
                    if j.role == JobRole::Reviewer {
                        if let Some(r) = jobs.iter().find(|r: &&Job| r.role == JobRole::Reviewer) {
                            ck.bad(
                                &format!("{at}.role"),
                                format!("\"{}\" is the product's repo reviewer already: a pipeline has one reviewer job", r.id),
                            );
                            continue;
                        }
                    }
                    jobs.push(j);
                }
            }
        }
        Some(v) => ck.bad(
            "recurring",
            format!("must be a list of recurring jobs, not {}", what(v)),
        ),
    }

    // steps: ids first, so a rule may name any step
    let arr: &[Value] = match o.get("steps") {
        None => {
            ck.bad("steps", "missing: a pipeline has at least one step");
            &[]
        }
        Some(Value::Array(a)) if a.is_empty() => {
            ck.bad("steps", "is empty: a pipeline has at least one step");
            &[]
        }
        Some(Value::Array(a)) => a,
        Some(v) => {
            ck.bad("steps", format!("must be a list of steps, not {}", what(v)));
            &[]
        }
    };
    let mut index: HashMap<String, usize> = HashMap::new();
    let mut ids: Vec<String> = Vec::new();
    let mut labels: Vec<(String, String)> = Vec::new(); // (field path, label) per step
    for (i, s) in arr.iter().enumerate() {
        let at = format!("steps[{i}]");
        let id = match s.as_object().map(|so| so.get("id")) {
            None => None,
            Some(None) => {
                ck.bad(
                    &join(&at, "id"),
                    "missing: every step has an id, which next rules and the run record use",
                );
                None
            }
            Some(Some(Value::String(id))) if !is_word(id) => {
                ck.bad(
                    &join(&at, "id"),
                    format!("\"{id}\" is not an id: lower-case letters, digits, _ and -"),
                );
                None
            }
            Some(Some(Value::String(id))) if TARGETS.contains(&id.as_str()) => {
                ck.bad(
                    &join(&at, "id"),
                    format!("\"{id}\" is a word next rules use (ask, park, done): call the step something else"),
                );
                None
            }
            Some(Some(Value::String(id))) if index.contains_key(id) => {
                ck.bad(
                    &join(&at, "id"),
                    format!(
                        "\"{id}\" is the id of steps[{}] too: step ids are unique",
                        index[id]
                    ),
                );
                None
            }
            Some(Some(Value::String(id))) => {
                index.insert(id.clone(), i);
                ids.push(id.clone());
                Some(id.clone())
            }
            Some(Some(v)) => {
                ck.bad(&join(&at, "id"), format!("must be text, not {}", what(v)));
                None
            }
        };
        labels.push(match id {
            Some(id) => (format!("steps.{id}"), id),
            None => (at.clone(), at),
        });
    }
    let ctx = Ctx {
        index: &index,
        ids: &ids,
        jobs: &job_ids,
        reviewer_job: jobs
            .iter()
            .find(|j| j.role == JobRole::Reviewer)
            .map(|j| j.id.as_str()),
        shared,
        run_budget: budget,
        run_active: active,
    };
    let mut drafts: Vec<Draft> = Vec::new();
    for (i, s) in arr.iter().enumerate() {
        let (at, label) = &labels[i];
        match s {
            Value::Object(so) => drafts.push(step(&mut ck, at, label, so, &ctx)),
            v => {
                ck.bad(
                    at,
                    format!("must be a mapping (id, kind, ...), not {}", what(v)),
                );
                drafts.push(Draft {
                    at: at.clone(),
                    label: label.clone(),
                    takes: Vec::new(),
                    returns: Vec::new(),
                    conditional: false,
                    max_rounds: None,
                    rules: Vec::new(),
                    step: None,
                });
            }
        }
    }

    // back-edges: a rule that sends the run to this step or an earlier one
    for (i, d) in drafts.iter().enumerate() {
        for r in &d.rules {
            let Target::Step(t) = r.rule.to else { continue };
            if t > i {
                continue;
            }
            let target = &drafts[t].label;
            if r.rule
                .limit
                .or(drafts[t].max_rounds)
                .or(back_edges)
                .is_none()
            {
                let back = if t == i {
                    "back to itself".to_string()
                } else {
                    format!("back to {target}")
                };
                ck.bad(
                    &r.at,
                    format!(
                        "goes {back} with no limit, so a run could loop forever: give the rule a limit ({{if: ..., to: {target}, limit: 3}}), give {target} max_rounds, or set limits.back_edges"
                    ),
                );
            }
        }
    }

    // the handover: what a step takes, the steps before it return
    for (i, d) in drafts.iter().enumerate() {
        for f in &d.takes {
            let at = format!("{}.takes.{}", d.at, f.name);
            let mut givers: Vec<(String, &Ty)> = Vec::new();
            let mut sure = false;
            for (j, e) in drafts[..i].iter().enumerate().rev() {
                if let Some(g) = e.returns.iter().find(|g| g.name == f.name) {
                    let who = if j + 1 == i {
                        format!("{} (the step before it)", e.label)
                    } else {
                        e.label.clone()
                    };
                    givers.push((who, &g.ty));
                    if !e.conditional {
                        sure = true;
                        break;
                    }
                }
            }
            if !sure {
                if let Some(g) = input.iter().find(|g| g.name == f.name) {
                    givers.push(("the run's input".to_string(), &g.ty));
                    sure = true;
                }
            }
            if givers.is_empty() {
                ck.bad(
                    &at,
                    format!(
                        "no step before {} returns {}, and the run's input does not hold it",
                        d.label, f.name
                    ),
                );
                continue;
            }
            for (who, ty) in &givers {
                if !f.ty.accepts(ty) {
                    ck.bad(
                        &at,
                        format!(
                            "{} takes {} as {}, but {who} returns it as {ty}",
                            d.label, f.name, f.ty
                        ),
                    );
                }
            }
            if !sure {
                let who: Vec<&str> = givers.iter().map(|(w, _)| w.as_str()).collect();
                ck.bad(
                    &at,
                    format!(
                        "only {} return {} before {}, and can be skipped (when: paths): return it from a step that always runs",
                        who.join(", "),
                        f.name,
                        d.label
                    ),
                );
            }
        }
    }

    let output = match o.get("output") {
        None => Vec::new(),
        Some(Value::Array(a)) => {
            let mut out = Vec::new();
            for (i, v) in a.iter().enumerate() {
                let f = format!("output[{i}]");
                let Some(name) = text(&mut ck, &f, v) else {
                    continue;
                };
                let given = input.iter().any(|g| g.name == name)
                    || drafts
                        .iter()
                        .any(|d| d.returns.iter().any(|g| g.name == name));
                if given {
                    out.push(name);
                } else {
                    ck.bad(
                        &f,
                        format!(
                            "{name} is returned by no step, and the run's input does not hold it"
                        ),
                    );
                }
            }
            out
        }
        Some(v) => {
            ck.bad(
                "output",
                format!(
                    "must be a list of the fields a finished run reports, not {}",
                    what(v)
                ),
            );
            Vec::new()
        }
    };

    if !ck.p.is_empty() {
        return Err(ck.p);
    }
    let steps: Option<Vec<Step>> = drafts.into_iter().map(|d| d.step).collect();
    match (product, version, budget, active, steps) {
        (Some(product), Some(version), Some(budget_usd), Some(active_minutes), Some(steps)) => {
            Ok(Pipeline {
                product,
                version,
                about,
                start,
                input,
                output,
                limits: Limits {
                    budget_usd,
                    active_minutes,
                    back_edges,
                },
                steps,
                recurring: jobs,
            })
        }
        _ => Err(vec![Problem {
            field: "(file)".into(),
            reason: "could not be read into a pipeline".into(),
        }]),
    }
}
