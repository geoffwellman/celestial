//! THE RUN ENGINE (docs/pipelines.md "Moving runs"): one pass over one run,
//! at a time it is given, under the run's lock. The steward runs it over
//! every run each tick (`cel pipeline tick`). A pass:
//!
//! - HALTS A RUN WHOSE RECORD HAS PROBLEMS (a gap, a bad seq, a line out of
//!   order, a line that is not an event): it files one card for the owner
//!   and writes the run's halt marker beside its log. A halted run is not
//!   written to ([`Run::update`] refuses). When the owner answers `repaired`
//!   and the record has no problem left, the marker goes and the run goes
//!   on; `end` leaves it halted for good; a record still bad gets one new
//!   card.
//! - MOVES A RUN WHOSE STEP HAS ENDED by its pipeline: by the first `next`
//!   rule that holds (the moved event names it, index and `if`), else on to
//!   the next step in the file, or a failed step to its `unmatched`.
//! - PARKS A RUN AT A LIMIT instead of moving it into a step: a back-edge
//!   whose limit is used up, the run's budget, or its active-time cap. The
//!   run moves to `ask`, the move naming the limit, and one card is filed
//!   (`go on` or `stop`). Nothing of a parked run runs or spends until the
//!   card is answered; then the engine writes the owner's decision and
//!   moves the run where it says. `go on` grants the run that limit once
//!   more.
//!
//! It does not start, run or end steps - what runs a step comes with step
//! kinds (factory plan P5) - and it leaves a run alone that waits at `ask`
//! for another reason (a rule's `to: ask`, an `unmatched: ask`) or that is
//! parked with the product agent (`park`).

use cel_format::time;

use crate::run::{dur, replay, Event, Halt, Limit, Position, Run, RunError, RunState, StepStatus};

/// Who the engine writes as.
pub const ENGINE: &str = "steward";

/// The options of a card the engine files: a parked run's, a halted run's.
pub const GO_ON: &str = "go on";
pub const STOP: &str = "stop";
pub const REPAIRED: &str = "repaired";
pub const END: &str = "end";

/// The owner's decision cards: `cel decide` ([`crate::cards::Decide`]), or
/// a test's.
pub trait Cards {
    /// Files `card` for the owner; its id. Filing a card whose title is
    /// already open is the same card (`cel decide ask` updates it in place).
    fn ask(&mut self, card: &CardAsk) -> Result<String, String>;
    /// What has become of card `id`.
    fn answer(&mut self, id: &str) -> Result<Answer, String>;
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Answer {
    /// Not answered yet.
    Open,
    /// Answered: the name of the option chosen, or the owner's own words.
    Chose(String),
    /// Closed with no answer (dropped or withdrawn), and why.
    Closed(String),
}

/// A card as `cel decide ask` files it, every field of the card filled.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CardAsk {
    /// Who asks: the product's agent (`<product>-orch`), who is told the
    /// owner's answer.
    pub asker: String,
    pub title: String,
    /// What happened (`--happened`).
    pub happened: String,
    /// The question, one line (`--choice`).
    pub choice: String,
    /// Each option: its name and what choosing it does (`--option`,
    /// `--effect`).
    pub options: Vec<(String, String)>,
    /// What happens if nobody answers (`--if-ignored`).
    pub if_ignored: String,
    /// Cards with the same key read as one entry (`--group-key`).
    pub group_key: String,
}

impl CardAsk {
    /// The card in prose, for `cel decide ask --context`.
    pub fn context(&self) -> String {
        let options: Vec<String> = self
            .options
            .iter()
            .map(|(n, e)| format!("{n}: {e}"))
            .collect();
        format!(
            "{} {} {} If nobody answers: {}",
            self.happened,
            self.choice,
            options.join(" "),
            self.if_ignored
        )
    }
}

/// Is the owner's answer `name`?
fn is(answer: &str, name: &str) -> bool {
    answer.trim().eq_ignore_ascii_case(name)
}

/// One pass over `run` at `now` (epoch seconds), filing and reading cards
/// through `cards`: what it did, in words, one line each (none when there
/// was nothing to do).
pub fn advance(run: &Run, now: i64, cards: &mut dyn Cards) -> Result<Vec<String>, RunError> {
    let mut said = Vec::new();
    if halt_pass(run, now, cards, &mut said)? {
        return Ok(said);
    }
    run.write_as(now, |st| Ok::<_, RunError>(decide(st, cards, &mut said)))?;
    Ok(said)
}

/// A run whose record has problems, or that has a halt marker: the halt's
/// card, filed or read. True while the run stays halted.
fn halt_pass(
    run: &Run,
    now: i64,
    cards: &mut dyn Cards,
    said: &mut Vec<String>,
) -> Result<bool, RunError> {
    run.with_lock(|_, bytes| {
        let st = replay(run.product(), run.id(), &bytes, true)?;
        if st.at == Position::Done {
            // a finished run: nothing to move, and nothing to halt
            return Ok(true);
        }
        let Some(m) = run.halt()? else {
            if st.problems.is_empty() {
                return Ok(false);
            }
            file_halt(run, &st, now, cards, said, None)?;
            return Ok(true);
        };
        if m.ended {
            return Ok(true);
        }
        let Some(card) = m.card.clone() else {
            file_halt(run, &st, now, cards, said, None)?;
            return Ok(true);
        };
        let answer = match cards.answer(&card) {
            Ok(a) => a,
            Err(e) => {
                said.push(format!(
                    "halted; could not read card {card}: {e} - read again next time"
                ));
                return Ok(true);
            }
        };
        match answer {
            Answer::Open => Ok(true),
            Answer::Chose(a) if is(&a, END) => {
                run.set_halt(
                    Some(&Halt {
                        ended: true,
                        ..m
                    }),
                    &st.problems,
                )?;
                said.push(format!(
                    "the owner ended it on card {card}: it stays halted for good"
                ));
                Ok(true)
            }
            // repaired, or the card closed another way, with nothing left
            // to repair: it goes on
            _ if st.problems.is_empty() => {
                run.set_halt(None, &[])?;
                said.push(format!(
                    "its record has no problem left and card {card} is answered: it goes on"
                ));
                Ok(false)
            }
            Answer::Chose(a) => {
                let why = if is(&a, REPAIRED) {
                    format!("You answered card {card} \"{REPAIRED}\", but the record still has problems.")
                } else {
                    format!("Your answer on card {card}, \"{a}\", is neither {REPAIRED} nor {END}.")
                };
                file_halt(run, &st, now, cards, said, Some(&why))?;
                Ok(true)
            }
            Answer::Closed(w) => {
                let why = format!("Card {card} was closed with no answer ({w}).");
                file_halt(run, &st, now, cards, said, Some(&why))?;
                Ok(true)
            }
        }
    })
}

/// Files a halted run's card and writes its marker (with no card, when it
/// could not be filed: the next pass files it).
fn file_halt(
    run: &Run,
    st: &RunState,
    now: i64,
    cards: &mut dyn Cards,
    said: &mut Vec<String>,
    note: Option<&str>,
) -> Result<(), RunError> {
    let first = st.problems.first().map_or("", String::as_str);
    let card = match cards.ask(&halt_card(run, st, note)) {
        Ok(id) => {
            said.push(format!(
                "halted: its record has a problem ({first}) - filed card {id}"
            ));
            Some(id)
        }
        Err(e) => {
            said.push(format!(
                "halted: its record has a problem ({first}); could not file its card: {e} - filed next time"
            ));
            None
        }
    };
    run.set_halt(
        Some(&Halt {
            card,
            at: time::iso_local(now),
            ended: false,
        }),
        &st.problems,
    )
}

/// The card for a run whose record has problems.
fn halt_card(run: &Run, st: &RunState, note: Option<&str>) -> CardAsk {
    let n = st.problems.len();
    let shown: Vec<&str> = st.problems.iter().take(3).map(String::as_str).collect();
    let more = if n > 3 {
        format!("; and {} more", n - 3)
    } else {
        String::new()
    };
    let (p, id) = (&st.product, &st.id);
    let path = run.events_path().display().to_string();
    CardAsk {
        asker: format!("{p}-orch"),
        title: format!("{p} run {id} is halted: its record has problems"),
        happened: format!(
            "{}The record of {p}'s run {id} ({path}) has {n} line{} that {} not the run's next event: {}{more}. A record like that cannot be trusted to say where the run is or what it did, so the run engine has halted the run: nothing more is written to it, no step of it runs and it spends nothing until you answer.",
            note.map(|w| format!("{w} ")).unwrap_or_default(),
            if n == 1 { "" } else { "s" },
            if n == 1 { "is" } else { "are" },
            shown.join("; ")
        ),
        choice: format!("Repair the record of {p} run {id} so it goes on, or end the run?"),
        options: vec![
            (
                REPAIRED.into(),
                format!("Answer this once you have fixed or removed the lines named above in {path}: the run goes on from where its good lines leave it. If the record still has a problem, the run stays halted and you get a new card."),
            ),
            (
                END.into(),
                "The run ends for good where it is: it stays halted, nothing more is written to it, no step of it runs and it spends nothing. Its record is kept as it is.".into(),
            ),
        ],
        if_ignored: "The run stays halted: nothing is written to it, no step of it runs and it spends nothing. No other run waits on it.".into(),
        group_key: format!("{p}-halted-runs"),
    }
}

/// What the engine writes for a run that is not halted, as `st` stands.
fn decide(st: &RunState, cards: &mut dyn Cards, said: &mut Vec<String>) -> Vec<(String, Event)> {
    match st.at {
        Position::Done | Position::Park => Vec::new(),
        Position::Ask => at_ask(st, cards, said),
        Position::Step(i) => at_step(st, i, cards, said),
    }
}

fn engine(ev: Event) -> (String, Event) {
    (ENGINE.to_string(), ev)
}

/// A run at step `i`: moved on when the step has ended, by its rules -
/// or parked at a limit instead of going into a step.
fn at_step(
    st: &RunState,
    i: usize,
    cards: &mut dyn Cards,
    said: &mut Vec<String>,
) -> Vec<(String, Event)> {
    if !st.ended_here() {
        // running, or not started since the run got here: a step not yet
        // started still does not start past a run-wide limit
        if st.steps[i].status == StepStatus::Running {
            return Vec::new();
        }
        return match st.run_limit_reached() {
            Some(l) => park(st, i, l, Position::Step(i), cards, said),
            None => Vec::new(),
        };
    }
    let (to, rule) = st.would_go(i);
    if let Position::Step(_) = to {
        if let Some((l, used, may)) = rule.and_then(|r| st.back_edge(i, r)) {
            if used >= may {
                return park(st, i, l, to, cards, said);
            }
        }
        if let Some(l) = st.run_limit_reached() {
            return park(st, i, l, to, cards, said);
        }
    }
    let cond = rule.map(|r| st.cond_of(i, r));
    let from = st.name_of(Position::Step(i));
    let goes = st.name_of(to);
    said.push(match (rule, &cond) {
        (Some(r), Some(c)) => format!("moved {from} > {goes} by next[{r}] ({c})"),
        _ if st.steps[i].status == StepStatus::Failed => {
            format!("moved {from} > {goes}: {from} failed, and goes to its unmatched")
        }
        _ => format!("moved {from} > {goes}, the next step in the file"),
    });
    vec![engine(Event::Moved {
        to: goes.to_string(),
        rule,
        cond,
        reason: None,
        limit: None,
        then: None,
    })]
}

/// Parks the run from step `i`, on its way to `then`, at limit `l`: the
/// move to ask and its card.
fn park(
    st: &RunState,
    i: usize,
    l: Limit,
    then: Position,
    cards: &mut dyn Cards,
    said: &mut Vec<String>,
) -> Vec<(String, Event)> {
    let key = st.limit_key(l);
    let mut out = vec![engine(Event::Moved {
        to: "ask".into(),
        rule: None,
        cond: None,
        reason: Some(st.limit_said(l)),
        limit: Some(key.clone()),
        then: Some(st.name_of(then).to_string()),
    })];
    let from = st.name_of(Position::Step(i));
    match cards.ask(&limit_card(st, l, then, None)) {
        Ok(id) => {
            said.push(format!(
                "parked at {key} on its way from {from} to {}: {} - filed card {id}",
                st.name_of(then),
                st.limit_said(l)
            ));
            out.push(engine(Event::Card { card: id }));
        }
        Err(e) => said.push(format!(
            "parked at {key} on its way from {from} to {}: {}; could not file its card: {e} - filed next time",
            st.name_of(then),
            st.limit_said(l)
        )),
    }
    out
}

/// A run waiting at ask. One a limit parked: its card filed when it has
/// none, else read, and the owner's answer written and followed. Any other
/// is left alone.
fn at_ask(st: &RunState, cards: &mut dyn Cards, said: &mut Vec<String>) -> Vec<(String, Event)> {
    let Some(p) = st.parked else {
        return Vec::new();
    };
    let Some(card) = st.card.clone() else {
        return refile(st, cards, said, None);
    };
    let answer = match cards.answer(&card) {
        Ok(a) => a,
        Err(e) => {
            said.push(format!(
                "could not read card {card}: {e} - read again next time"
            ));
            return Vec::new();
        }
    };
    let decided = |to: &str, note: String| {
        vec![
            (
                "owner".to_string(),
                Event::Decided {
                    to: to.into(),
                    note: Some(note),
                },
            ),
            engine(Event::Moved {
                to: to.into(),
                rule: None,
                cond: None,
                reason: None,
                limit: None,
                then: None,
            }),
        ]
    };
    match answer {
        Answer::Open => Vec::new(),
        Answer::Chose(a) if is(&a, GO_ON) => {
            let then = st.name_of(p.then).to_string();
            said.push(format!(
                "the owner answered card {card} \"{GO_ON}\": moved ask > {then}, with {} once more",
                st.limit_key(p.limit)
            ));
            decided(&then, format!("{GO_ON}, on card {card}"))
        }
        Answer::Chose(a) if is(&a, STOP) => {
            said.push(format!(
                "the owner answered card {card} \"{STOP}\": moved ask > done"
            ));
            decided("done", format!("{STOP}, on card {card}"))
        }
        Answer::Chose(a) => refile(
            st,
            cards,
            said,
            Some(&format!(
                "Your answer on card {card}, \"{a}\", is neither {GO_ON} nor {STOP}."
            )),
        ),
        Answer::Closed(w) => refile(
            st,
            cards,
            said,
            Some(&format!("Card {card} was closed with no answer ({w}).")),
        ),
    }
}

/// Files the parked run's card again (or for the first time, when filing
/// it failed when it parked).
fn refile(
    st: &RunState,
    cards: &mut dyn Cards,
    said: &mut Vec<String>,
    note: Option<&str>,
) -> Vec<(String, Event)> {
    let Some(p) = st.parked else {
        return Vec::new();
    };
    match cards.ask(&limit_card(st, p.limit, p.then, note)) {
        Ok(id) => {
            said.push(format!(
                "parked at {}: filed card {id}",
                st.limit_key(p.limit)
            ));
            vec![engine(Event::Card { card: id })]
        }
        Err(e) => {
            said.push(format!(
                "parked at {}; could not file its card: {e} - filed next time",
                st.limit_key(p.limit)
            ));
            Vec::new()
        }
    }
}

/// The card for a run a limit parked on its way to `then`.
fn limit_card(st: &RunState, l: Limit, then: Position, note: Option<&str>) -> CardAsk {
    let (p, id) = (&st.product, &st.id);
    let to = st.name_of(then);
    let key = st.limit_key(l);
    let pl = &st.pipeline;
    let n_more = |base: u32, now: u32, what: &str| {
        format!(
            "up to {base} more {what}{} ({} in all) before it parks again",
            if base == 1 { "" } else { "s" },
            now.saturating_add(base)
        )
    };
    let may_now = st.back_edge_use(l).map_or(0, |(_, may)| may);
    let (what, more) = match l {
        Limit::Budget => (
            "its budget".to_string(),
            format!(
                "may spend up to USD {:.2} more (USD {:.2} in all) before it parks again",
                pl.limits.budget_usd,
                st.budget_now() + pl.limits.budget_usd
            ),
        ),
        Limit::ActiveTime => {
            let base = i64::from(pl.limits.active_minutes) * 60;
            (
                "its active-time cap".to_string(),
                format!(
                    "may be active up to {} more ({} in all) before it parks again",
                    dur(base),
                    dur(st.active_cap_now() + base)
                ),
            )
        }
        Limit::Rule { step, rule } => (
            format!("the limit of {}'s rule next[{rule}]", pl.steps[step].id),
            format!(
                "may go back by that rule {}",
                n_more(
                    pl.steps[step].next[rule].limit.unwrap_or(0),
                    may_now,
                    "time"
                )
            ),
        ),
        Limit::Rounds { step } => (
            format!("{}'s max_rounds", pl.steps[step].id),
            format!(
                "{} may have {}",
                pl.steps[step].id,
                n_more(pl.steps[step].max_rounds.unwrap_or(0), may_now, "round")
            ),
        ),
        Limit::BackEdges => (
            "its back-edge limit".to_string(),
            format!(
                "may go back {}",
                n_more(pl.limits.back_edges.unwrap_or(0), may_now, "time")
            ),
        ),
    };
    let going = match l {
        Limit::Rule { .. } | Limit::Rounds { .. } | Limit::BackEdges => format!("back to {to}"),
        _ if matches!(then, Position::Step(_)) && st.at == then => format!("into {to}"),
        _ => format!("on to {to}"),
    };
    CardAsk {
        asker: format!("{p}-orch"),
        title: format!("{p} run {id} is parked at {what}"),
        happened: format!(
            "{}{p}'s run {id} has reached a limit its pipeline sets ({key}): {}. So the run engine parked it on its way {going}, and nothing of it runs and it spends nothing until you answer.",
            note.map(|w| format!("{w} ")).unwrap_or_default(),
            st.limit_said(l)
        ),
        choice: format!("Let {p} run {id} go {going}, or stop it here?"),
        options: vec![
            (GO_ON.into(), format!("The run goes {going} and {more}.")),
            (
                STOP.into(),
                "The run ends here: no step of it runs again and it spends nothing more. Anything it made so far, such as a branch or a PR, is left as it is.".into(),
            ),
        ],
        if_ignored: "The run stays parked: no step of it runs and it spends nothing until you answer.".into(),
        group_key: format!("{p}-run-limits"),
    }
}
