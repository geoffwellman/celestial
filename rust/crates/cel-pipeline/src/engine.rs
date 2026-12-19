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
//!   card. A last line torn by a crash, every line before it whole, is not
//!   a problem: it is dropped, and a `truncated` event says so
//!   ([`Run::heal`]).
//! - MOVES A RUN WHOSE STEP HAS ENDED by its pipeline: by the first `next`
//!   rule that holds (the moved event names it, index and `if`), else on to
//!   the next step in the file, or a failed step to its `unmatched`.
//! - PARKS A RUN AT A LIMIT instead of moving it into a step: a back-edge
//!   whose limit is used up, the run's budget, or its active-time cap. The
//!   run moves to `ask`, the move naming the limit, and once that move is
//!   written one card is filed (`go on` or `stop`). Nothing of a parked run
//!   runs or spends until a person answers the card; then the engine
//!   writes the owner's decision and moves the run where it says. `go on`
//!   grants the run that limit once more. An answer given another way
//!   (core, or no way said) is no answer: one new card says a person must
//!   answer.
//! - FILES ONE CARD FOR A RUN A RULE OR A FAILED STEP SENT TO `ask` OR
//!   `park`, the same way: once that move is written, with the step's own
//!   `card` fields over the engine's (`go on` to the next step, `retry` the
//!   step, or `stop`), and only a person's answer moves it. A run sent to
//!   `park` is parked with the product agent, who is told.
//! - RUNS THE STEP THE RUN IS AT ([`crate::steps`], by its kind), in
//!   [`pass`]: an agent's, a command's or a decision's, and when it ends
//!   writes what it handed over - checked against the fields it declares -
//!   or why it failed.
//!
//! [`tick`] passes over a workspace's runs: a finished run is skipped from
//! the end of its log alone, and a tick stops at its time budget, the next
//! one carrying on from the run after the last it passed over.

use std::path::Path;

use cel_format::time;

use crate::run::{
    dur, replay, Event, Halt, Limit, Position, Run, RunError, RunState, StepStatus, PERSON_VIAS,
};
use crate::steps::{self, Hands};

/// Who the engine writes as.
pub const ENGINE: &str = "steward";

/// The options of a card the engine files: a parked run's (`go on`, and
/// `retry` for one a rule or a failed step sent there), a halted run's.
pub const GO_ON: &str = "go on";
pub const RETRY: &str = "retry";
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
    /// Tells agent `to` something, by mail (a run parked with it).
    fn tell(&mut self, to: &str, text: &str) -> Result<(), String>;
    /// Closes card `id`, which `asker` filed, saying `why`: a card the run no
    /// longer waits on (its halt, once the owner has acknowledged the record).
    /// Nothing by default: a stand-in with no card to close.
    fn withdraw(&mut self, _id: &str, _asker: &str, _why: &str) -> Result<(), String> {
        Ok(())
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Answer {
    /// Not answered yet.
    Open,
    /// Answered: the name of the option chosen, or the words given; and
    /// how (lib/decide.sh's `via`: shell, dashboard, focus_flow, voice,
    /// core), when said.
    Chose { answer: String, via: Option<String> },
    /// Closed with no answer (dropped or withdrawn), why, and how.
    Closed { why: String, via: Option<String> },
}

/// Was it a person who answered (or closed) the card? Only a person's
/// answer is the owner's decision: one through core, or through no way
/// said, is not.
fn by_person(via: Option<&str>) -> bool {
    via.is_some_and(|v| PERSON_VIAS.contains(&v))
}

/// What the engine makes of an answer: a person's, or why it is none.
pub enum Heard {
    Open,
    Chose(String, String),
    Closed(String),
    NotAPerson(String),
}

pub fn heard(a: Answer) -> Heard {
    match a {
        Answer::Open => Heard::Open,
        Answer::Chose { via, .. } | Answer::Closed { via, .. } if !by_person(via.as_deref()) => {
            Heard::NotAPerson(via.unwrap_or_else(|| "no way said".into()))
        }
        Answer::Chose { answer, via } => Heard::Chose(answer, via.unwrap_or_default()),
        Answer::Closed { why, .. } => Heard::Closed(why),
    }
}

/// The note on a new card when the last was answered not by a person.
pub fn not_a_person(card: &str, via: &str) -> String {
    format!(
        "Card {card} was answered via {via}, not by a person: only a person's answer moves the run, so a person must answer this one."
    )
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
    /// The option recommended, by its name (`--recommend`).
    pub recommend: Option<String>,
    /// An urgent card (`--urgent`).
    pub urgent: bool,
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
pub fn is(answer: &str, name: &str) -> bool {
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
    let (st, _) = run.write_as(now, true, |st| {
        Ok::<_, RunError>(decide(st, cards, &mut said))
    })?;
    // A run waiting at ask or park with no card yet - parked at a limit, or
    // sent there by a rule or a failed step: its card is filed only now its
    // move there is written, under the lock again and only while it still
    // waits with none, so a crash between the two files the card on the
    // next pass, once.
    let wants_card =
        |st: &RunState| matches!(st.at, Position::Ask | Position::Park) && st.card.is_none();
    if wants_card(&st) {
        run.write_as(now, true, |st| {
            Ok::<_, RunError>(if wants_card(st) {
                refile(st, cards, &mut said, None)
            } else {
                Vec::new()
            })
        })?;
    }
    Ok(said)
}

/// A run whose record has problems, or that has a halt marker: the halt's
/// card, filed or read. True while the run stays halted (or is done).
fn halt_pass(
    run: &Run,
    now: i64,
    cards: &mut dyn Cards,
    said: &mut Vec<String>,
) -> Result<bool, RunError> {
    run.with_lock(|f, bytes| {
        let bytes = run.heal(f, bytes, now)?;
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
            Ok(a) => heard(a),
            Err(e) => {
                said.push(format!(
                    "halted; could not read card {card}: {e} - read again next time"
                ));
                return Ok(true);
            }
        };
        match answer {
            Heard::Open => Ok(true),
            Heard::NotAPerson(via) => {
                file_halt(run, &st, now, cards, said, Some(&not_a_person(&card, &via)))?;
                Ok(true)
            }
            Heard::Chose(a, via) if is(&a, END) => {
                // his end, named in the record as any end is (an older
                // record ended this way before has none, and reads as before)
                if st.stopped.is_none() {
                    let why = match (st.problems.first(), st.problems.len()) {
                        (None, _) => "its record was halted".to_string(),
                        (Some(p), 1) => format!("its record has 1 problem ({p})"),
                        (Some(p), n) => format!("its record has {n} problems ({p})"),
                    };
                    run.write_halted_end(
                        f,
                        &bytes,
                        now,
                        &Event::Stopped {
                            card: card.clone(),
                            via: Some(via),
                            note: Some(format!(
                                "{why}: the owner was asked to repair it or end the run"
                            )),
                        },
                    )?;
                }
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
            // repaired, or the card closed another way, by a person, with
            // nothing left to repair: it goes on
            _ if st.problems.is_empty() => {
                run.set_halt(None, &[])?;
                said.push(format!(
                    "its record has no problem left and card {card} is answered: it goes on"
                ));
                Ok(false)
            }
            Heard::Chose(a, _) => {
                let why = if is(&a, REPAIRED) {
                    format!("You answered card {card} \"{REPAIRED}\", but the record still has problems.")
                } else {
                    format!("Your answer on card {card}, \"{a}\", is neither {REPAIRED} nor {END}.")
                };
                file_halt(run, &st, now, cards, said, Some(&why))?;
                Ok(true)
            }
            Heard::Closed(w) => {
                let why = format!("Card {card} was closed with no answer ({w}).");
                file_halt(run, &st, now, cards, said, Some(&why))?;
                Ok(true)
            }
        }
    })
}

/// THE OWNER ACKNOWLEDGES A HALTED RUN'S RECORD, AS IT IS ("Halted runs" in
/// docs/pipelines.md): an `acknowledged` event, by owner and a person's way
/// (`via`), appended after the log's good lines. From seq `from` on, the
/// problems the log holds are accepted: the log is never rewritten, and no
/// line of it changes. When none is left, the halt marker goes and the run
/// moves again; a problem before `from` keeps it halted. Whatever problem
/// line is written after this one halts the run again, as any does. What it
/// did, in words.
pub fn acknowledge(
    run: &Run,
    now: i64,
    from: u64,
    via: &str,
    note: Option<&str>,
    cards: &mut dyn Cards,
) -> Result<String, RunError> {
    let name = format!("{} run {}", run.product(), run.id());
    run.with_lock(|f, bytes| {
        let bytes = run.heal(f, bytes, now)?;
        let st = replay(run.product(), run.id(), &bytes, true)?;
        if st.at == Position::Done {
            return Err(RunError::Refused(format!(
                "{name} is done already: nothing to acknowledge"
            )));
        }
        let m = run.halt()?;
        if m.as_ref().is_some_and(|m| m.ended) {
            return Err(RunError::Refused(format!(
                "{name} was ended while halted: it stays halted for good, and nothing more is written to it"
            )));
        }
        if st.problems.is_empty() && m.is_none() {
            return Err(RunError::Refused(format!(
                "{name} is not halted: its record has no problem to acknowledge"
            )));
        }
        // nothing to accept from there: refuse, and write nothing (a line that accepted
        // nothing would stay in the log for good)
        if let Some(lowest) = st.problem_seqs.iter().min() {
            if st.problem_seqs.iter().all(|k| *k < from) {
                return Err(RunError::Refused(format!(
                    "{name}'s record has no problem at seq {from} or after: its problems sit at seq {lowest} and after - acknowledge from seq {lowest} (nothing was written)"
                )));
            }
        }
        run.write_halted_end(
            f,
            &bytes,
            now,
            &Event::Acknowledged {
                from,
                via: Some(via.into()),
                note: note.map(String::from),
            },
        )?;
        let after = run.state()?;
        if after.problems.is_empty() {
            run.set_halt(None, &[])?;
            // the card about the record no longer holds the run: close it, so an
            // answer on it afterwards is not left to do nothing
            let closed = match m.and_then(|m| m.card) {
                Some(card) => match cards.withdraw(
                    &card,
                    &format!("{}-orch", run.product()),
                    &format!("the owner acknowledged the record from seq {from}"),
                ) {
                    Ok(()) => format!("; card {card} is closed"),
                    Err(e) => format!("; could not close card {card}: {e}"),
                },
                None => String::new(),
            };
            Ok(format!(
                "the owner acknowledged {name}'s record from seq {from}: its log is as it was, and the run goes on{closed}"
            ))
        } else {
            run.set_halt(m.as_ref(), &after.problems)?;
            Ok(format!(
                "the owner acknowledged {name}'s record from seq {from}, but it still has {} problem{} before it ({}): the run stays halted",
                after.problems.len(),
                if after.problems.len() == 1 { "" } else { "s" },
                after.problems[0]
            ))
        }
    })
}

/// [`acknowledge`] as a person at a shell asks it, by `cel pipeline run
/// acknowledge`: `agent` is the agent this process is, when it is one
/// (`cel_inbox::agent_mailbox`, the rule `cel pipeline run start` refuses an
/// agent by, and `cel decide answer` too). An agent never acknowledges a
/// record; nothing is written for it.
pub fn owners_acknowledge(
    run: &Run,
    now: i64,
    from: u64,
    note: Option<&str>,
    agent: Option<&str>,
    cards: &mut dyn Cards,
) -> Result<String, RunError> {
    if let Some(own) = agent {
        return Err(RunError::Refused(format!(
            "acknowledging a run's record is the owner's, and this is an agent ({own}) - nothing was written; tell the owner which run and from which seq"
        )));
    }
    acknowledge(run, now, from, "shell", note, cards)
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
    // to accept the record as it is, from the first line that is a problem
    let accept = st.problem_seqs.iter().min().map_or_else(String::new, |seq| {
        format!(" Or accept the record as it is, its bad lines kept, from the first of them: cel pipeline run acknowledge {p} {id} --from {seq}.")
    });
    let accept_short = st.problem_seqs.iter().min().map_or_else(String::new, |seq| {
        format!(" To keep the record as it is instead, do not answer: run cel pipeline run acknowledge {p} {id} --from {seq}, and the run goes on with its log untouched.")
    });
    CardAsk {
        asker: format!("{p}-orch"),
        title: format!("{p} run {id} is halted: its record has problems"),
        happened: format!(
            "{}The record of {p}'s run {id} ({path}) has {n} line{} that {} not the run's next event: {}{more}. A record like that cannot be trusted to say where the run is or what it did, so the run engine has halted the run: nothing more is written to it, no step of it runs and it spends nothing until you answer.{accept}",
            note.map(|w| format!("{w} ")).unwrap_or_default(),
            if n == 1 { "" } else { "s" },
            if n == 1 { "is" } else { "are" },
            shown.join("; ")
        ),
        choice: halt_choice(st),
        options: vec![
            (
                REPAIRED.into(),
                format!("Answer this once you have fixed or removed the lines named above in {path}: the run goes on from where its good lines leave it. If the record still has a problem, the run stays halted and you get a new card.{accept_short}"),
            ),
            (
                END.into(),
                "The run ends for good where it is: it stays halted, nothing more is written to it, no step of it runs and it spends nothing. Its record is kept as it is.".into(),
            ),
        ],
        if_ignored: "The run stays halted: nothing is written to it, no step of it runs and it spends nothing. No other run waits on it.".into(),
        group_key: format!("{p}-halted-runs"),
        recommend: None,
        urgent: false,
    }
}

/// The one line a halted run's card asks.
fn halt_choice(st: &RunState) -> String {
    format!(
        "Repair the record of {} run {} so it goes on, or end the run?",
        st.product, st.id
    )
}

/// THE OWNER'S CARD A RUN WAITS ON NOW, and the one line it asks him: at
/// `ask` or `park` once its card is filed, at an owner decision while it
/// runs, or halted and waiting on the card about its record. None when no
/// card of the owner's holds the run (docs/a2a.md: its A2A task asks for
/// input exactly then).
pub fn waits_on(st: &RunState) -> Option<(String, String)> {
    if let Some(h) = &st.halt {
        return match (&h.card, h.ended) {
            (Some(c), false) => Some((c.clone(), halt_choice(st))),
            _ => None,
        };
    }
    let card = st.card.clone()?;
    let choice = match st.at {
        Position::Ask | Position::Park => match st.parked {
            Some(p) => limit_card(st, p.limit, p.then, None).choice,
            None => step_card(st, None)?.choice,
        },
        Position::Step(i) if st.owner_decision(i) && st.steps[i].status == StepStatus::Running => {
            steps::owner_choice(st, i)
        }
        _ => return None,
    };
    Some((card, choice))
}

/// The note on the owner's decision `name` on `card`.
fn decided_note(name: &str, card: &str) -> String {
    format!("{name}, on card {card}")
}

/// The card on which the owner stopped a run that is done: his `stop`,
/// when that is how it ended - not by its last step, nor by his `go on`
/// past it - or the card on which he ended it ([`end`]).
pub fn stopped_on(st: &RunState) -> Option<String> {
    if st.at != Position::Done {
        return None;
    }
    if let Some(s) = &st.stopped {
        return Some(s.card.clone());
    }
    let d = st.decisions.last()?;
    let card = d.card.clone()?;
    let last = st.moves.last()?;
    (d.to == Position::Done
        && matches!(last.from, Position::Ask | Position::Park)
        && d.note.as_deref() == Some(decided_note(STOP, &card).as_str()))
    .then_some(card)
}

/// THE OWNER ENDS A RUN (docs/pipelines.md "Ending a run"): his answer
/// on card `card`, given `via` a person's way, which asked him whether to
/// end it because `why` - another app asked to stop the run it asked for,
/// or canceled its task before the run was linked to it. The run's record
/// says so, by owner ([`Event::Stopped`]), and the run goes to done now
/// when no step of it runs; a running step is stopped first, on the
/// steward's next pass, as one past its timeout is ([`steps::work`]),
/// and the run goes to done then. An owner decision running is simply
/// let go: its card no longer holds the run. A run halted over its record
/// gets the same event, after its good lines, and stays halted for good,
/// as `end` on its own card leaves it. What it did, in words.
pub fn end(run: &Run, now: i64, card: &str, via: &str, why: &str) -> Result<String, RunError> {
    let name = format!("{} run {}", run.product(), run.id());
    let halted = run.with_lock(|f, bytes| {
        let bytes = run.heal(f, bytes, now)?;
        let st = replay(run.product(), run.id(), &bytes, true)?;
        if st.at == Position::Done {
            return Ok(Some(format!("{name} is done already: nothing to end")));
        }
        let m = run.halt()?;
        if st.problems.is_empty() && m.is_none() {
            return Ok(None);
        }
        let ended = m.as_ref().is_some_and(|m| m.ended);
        let for_good = |m: Option<Halt>| {
            run.set_halt(
                Some(&Halt {
                    card: m.as_ref().and_then(|m| m.card.clone()),
                    at: m.map_or_else(|| time::iso_local(now), |m| m.at),
                    ended: true,
                }),
                &st.problems,
            )
        };
        if let Some(s) = &st.stopped {
            // ended, and stopped before its marker said so: it says so now
            if !ended {
                for_good(m)?;
            }
            return Ok(Some(format!(
                "{name} was ended already{}",
                card_comma(&s.card)
            )));
        }
        if ended {
            return Ok(Some(format!("{name} is halted for good already")));
        }
        run.write_halted_end(
            f,
            &bytes,
            now,
            &Event::Stopped {
                card: card.into(),
                via: Some(via.into()),
                note: Some(why.into()),
            },
        )?;
        for_good(m)?;
        Ok(Some(format!(
            "the owner ended {name}{}: it was halted over its record, and stays halted for good",
            on_card(card)
        )))
    })?;
    if let Some(line) = halted {
        return Ok(line);
    }
    let mut said = Vec::new();
    let (st, _) = run.write_as(now, true, |st| {
        if st.stopped.is_some() || st.at == Position::Done {
            return Ok::<_, RunError>(Vec::new());
        }
        let mut out = vec![(
            "owner".to_string(),
            Event::Stopped {
                card: card.into(),
                via: Some(via.into()),
                note: Some(why.into()),
            },
        )];
        out.extend(ending(st, card, &mut said));
        Ok(out)
    })?;
    Ok(match (st.at, &st.stopped) {
        (Position::Done, Some(s)) if s.card == card => {
            format!("the owner ended {name}{}: it is done", on_card(card))
        }
        (Position::Step(i), Some(s)) if s.card == card => format!(
            "the owner ended {name}{}: {} is running, and is stopped on the steward's next pass",
            on_card(card),
            st.pipeline.steps[i].id
        ),
        (_, Some(s)) => format!("{name} was ended already{}", card_comma(&s.card)),
        _ => format!("{name} is done already: nothing to end"),
    })
}

/// THE OWNER STOPS A RUN FROM THE DASHBOARD (`cel pipeline run stop`). An
/// agent is refused, as [`owners_ask`] refuses one, and nothing is written.
/// Otherwise the run ends as [`end`] ends it, with no card: its record gets
/// a `stopped` event by the owner, via `dashboard` (a person's way). The card
/// the run waits on (at ask or park, a halt's, a running owner decision's) is
/// closed as [`owners_acknowledge`] closes one, so an answer on it afterwards
/// is not left to do nothing.
pub fn owners_stop(
    run: &Run,
    now: i64,
    agent: Option<&str>,
    cards: &mut dyn Cards,
) -> Result<String, String> {
    if let Some(own) = agent {
        return Err(format!(
            "stopping {} run {} is the owner's, and this is an agent ({own}) - nothing stopped; tell the owner",
            run.product(),
            run.id()
        ));
    }
    let open = run
        .state()
        .ok()
        .and_then(|st| waits_on(&st))
        .map(|(card, _)| card);
    let said = end(
        run,
        now,
        "",
        "dashboard",
        "the owner stopped it from the dashboard",
    )
    .map_err(|e| e.to_string())?;
    Ok(match open {
        Some(card) => match cards.withdraw(
            &card,
            &format!("{}-orch", run.product()),
            "the owner stopped the run from the dashboard",
        ) {
            Ok(()) => format!("{said}; card {card} is closed"),
            Err(e) => format!("{said}; could not close card {card}: {e}"),
        },
        None => said,
    })
}

/// The last lines a step's output keeps (`cel pipeline run output`), of each
/// stream.
pub const OUTPUT_LINES: usize = 200;

/// The bytes of a stream `cel pipeline run output` reads, from its end at most.
const OUTPUT_TAIL_BYTES: u64 = 256 * 1024;

/// The last [`OUTPUT_LINES`] lines of a step's output stream `path` (read from
/// a bounded tail, never the whole file), None when it cannot be read. Bytes
/// that are not UTF-8 show as U+FFFD: they never drop the stream.
fn output_tail(path: &Path) -> Option<String> {
    use std::io::{Read, Seek, SeekFrom};
    let mut f = std::fs::File::open(path).ok()?;
    let from = f.metadata().ok()?.len().saturating_sub(OUTPUT_TAIL_BYTES);
    f.seek(SeekFrom::Start(from)).ok()?;
    let mut buf = Vec::new();
    f.take(OUTPUT_TAIL_BYTES).read_to_end(&mut buf).ok()?;
    let text = String::from_utf8_lossy(&buf);
    // a read that began inside a line drops that partial line
    let body: &str = if from > 0 {
        text.split_once('\n').map_or("", |(_, rest)| rest)
    } else {
        &text
    };
    let lines: Vec<&str> = body.lines().collect();
    Some(lines[lines.len().saturating_sub(OUTPUT_LINES)..].join("\n"))
}

/// THE OWNER READS A STEP'S OUTPUT (`cel pipeline run output`): the last
/// lines its last round wrote, on stdout and on stderr, for the dashboard to
/// show beside a failed step. An agent is refused, as [`owners_stop`] refuses
/// one, and reads nothing.
pub fn owners_output(
    run: &Run,
    step: &str,
    agent: Option<&str>,
) -> Result<serde_json::Value, String> {
    if let Some(own) = agent {
        return Err(format!(
            "reading {} run {}'s output is the owner's, and this is an agent ({own}) - nothing read; tell the owner",
            run.product(),
            run.id()
        ));
    }
    let st = run.state().map_err(|e| e.to_string())?;
    let i = st
        .pipeline
        .steps
        .iter()
        .position(|p| p.id == step)
        .ok_or_else(|| format!("the run has no step {step}"))?;
    let round = st.steps[i].rounds;
    let dir = steps::round_dir(run, step, round);
    let stream = |f: &str| {
        output_tail(&dir.join(f)).map_or(serde_json::Value::Null, serde_json::Value::from)
    };
    Ok(serde_json::json!({
        "product": run.product(),
        "id": run.id(),
        "step": step,
        "round": round,
        "stdout": stream("stdout"),
        "stderr": stream("stderr"),
    }))
}

/// A run the owner ended ([`end`]): to done once no step of it runs. An
/// owner decision running is let go; any other running step is stopped by
/// its kind first ([`steps::work`]), and the run waits for that.
fn ending(st: &RunState, card: &str, said: &mut Vec<String>) -> Vec<(String, Event)> {
    let reason = format!("the owner ended it{}", on_card(card));
    let mut out = Vec::new();
    match st.at {
        Position::Done => return out,
        Position::Step(i) if st.steps[i].status == StepStatus::Running => {
            if !st.owner_decision(i) {
                return out;
            }
            out.push(engine(Event::Failed {
                step: st.pipeline.steps[i].id.clone(),
                reason: reason.clone(),
            }));
        }
        _ => {}
    }
    said.push(format!(
        "the owner ended it{}: moved {} > done",
        on_card(card),
        st.name_of(st.at)
    ));
    out.push(engine(Event::Moved {
        to: st.name_of(Position::Done).to_string(),
        rule: None,
        cond: None,
        reason: Some(reason),
        limit: None,
        then: None,
    }));
    out
}

/// What the engine writes for a run that is not halted, as `st` stands.
fn decide(st: &RunState, cards: &mut dyn Cards, said: &mut Vec<String>) -> Vec<(String, Event)> {
    if let Some(s) = &st.stopped {
        return ending(st, &s.card, said);
    }
    match st.at {
        Position::Done => Vec::new(),
        Position::Ask | Position::Park => at_wait(st, cards, said),
        Position::Step(i) => at_step(st, i, said),
    }
}

fn engine(ev: Event) -> (String, Event) {
    (ENGINE.to_string(), ev)
}

/// " on card <id>" as a run's record and its moves name the card the owner
/// answered; nothing for a stop the dashboard made with no card.
pub(crate) fn on_card(card: &str) -> String {
    if card.is_empty() {
        String::new()
    } else {
        format!(" on card {card}")
    }
}

/// ", on card <id>" for the words that say a run was ended already; nothing
/// for a stop made with no card.
pub(crate) fn card_comma(card: &str) -> String {
    if card.is_empty() {
        String::new()
    } else {
        format!(", on card {card}")
    }
}

/// A run at step `i`: moved on when the step has ended, by its rules -
/// or parked at a limit instead of going into a step.
fn at_step(st: &RunState, i: usize, said: &mut Vec<String>) -> Vec<(String, Event)> {
    if !st.ended_here() {
        // running, or not started since the run got here: a step not yet
        // started still does not start past a run-wide limit
        if st.steps[i].status == StepStatus::Running {
            return Vec::new();
        }
        return match st.limit_before(i) {
            Some(l) => park(st, i, l, Position::Step(i), said),
            None => Vec::new(),
        };
    }
    let (to, rule) = st.would_go(i);
    if let Position::Step(t) = to {
        if let Some((l, used, may)) = rule.and_then(|r| st.back_edge(i, r)) {
            if used >= may {
                return park(st, i, l, to, said);
            }
        }
        if let Some(l) = st.limit_before(t) {
            return park(st, i, l, to, said);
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
/// move to ask. Its card is filed once the move is written ([`advance`]).
fn park(
    st: &RunState,
    i: usize,
    l: Limit,
    then: Position,
    said: &mut Vec<String>,
) -> Vec<(String, Event)> {
    let key = st.limit_key(l);
    said.push(format!(
        "parked at {key} on its way from {} to {}: {}",
        st.name_of(Position::Step(i)),
        st.name_of(then),
        st.limit_said(l)
    ));
    vec![engine(Event::Moved {
        to: "ask".into(),
        rule: None,
        cond: None,
        reason: Some(st.limit_said(l)),
        limit: Some(key),
        then: Some(st.name_of(then).to_string()),
    })]
}

/// The step a run waiting at ask or park that no limit parked left to get
/// there (a rule of it sent the run, or it failed).
fn waited_from(st: &RunState) -> Option<usize> {
    match st.moves.last()?.from {
        Position::Step(j) => Some(j),
        _ => None,
    }
}

/// The step after step `j` in the file, or done after the last.
fn after(st: &RunState, j: usize) -> Position {
    if j + 1 < st.steps.len() {
        Position::Step(j + 1)
    } else {
        Position::Done
    }
}

/// A run waiting at ask or park, its card filed: the card read, and a
/// person's answer written and followed. A run with no card yet has it
/// filed by [`advance`].
fn at_wait(st: &RunState, cards: &mut dyn Cards, said: &mut Vec<String>) -> Vec<(String, Event)> {
    let Some(card) = st.card.clone() else {
        return Vec::new();
    };
    let answer = match cards.answer(&card) {
        Ok(a) => heard(a),
        Err(e) => {
            said.push(format!(
                "could not read card {card}: {e} - read again next time"
            ));
            return Vec::new();
        }
    };
    let wait = st.name_of(st.at).to_string();
    // Each option the card has: its name, where it sends the run, and what
    // more the engine says of the move.
    let options: Vec<(&str, Position, String)> = match st.parked {
        Some(p) => vec![
            (
                GO_ON,
                p.then,
                format!(", with {} once more", st.limit_key(p.limit)),
            ),
            (STOP, Position::Done, String::new()),
        ],
        None => match waited_from(st) {
            Some(j) => vec![
                (GO_ON, after(st, j), String::new()),
                (RETRY, Position::Step(j), String::new()),
                (STOP, Position::Done, String::new()),
            ],
            None => return Vec::new(),
        },
    };
    let decided = |to: &str, note: String, via: String| {
        vec![
            (
                "owner".to_string(),
                Event::Decided {
                    to: to.into(),
                    note: Some(note),
                    card: Some(card.clone()),
                    via: Some(via),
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
        Heard::Open => Vec::new(),
        Heard::NotAPerson(via) => refile(st, cards, said, Some(&not_a_person(&card, &via))),
        Heard::Chose(a, via) => match options.iter().find(|(n, _, _)| is(&a, n)) {
            Some((name, to, more)) => {
                let to = st.name_of(*to).to_string();
                said.push(format!(
                    "the owner answered card {card} \"{name}\": moved {wait} > {to}{more}"
                ));
                decided(&to, decided_note(name, &card), via)
            }
            None => {
                let names: Vec<&str> = options.iter().map(|(n, _, _)| *n).collect();
                let why = match names.as_slice() {
                    [a1, b1] => format!("neither {a1} nor {b1}"),
                    _ => format!(
                        "none of {} or {}",
                        names[..names.len() - 1].join(", "),
                        names[names.len() - 1]
                    ),
                };
                refile(
                    st,
                    cards,
                    said,
                    Some(&format!("Your answer on card {card}, \"{a}\", is {why}.")),
                )
            }
        },
        Heard::Closed(w) => refile(
            st,
            cards,
            said,
            Some(&format!("Card {card} was closed with no answer ({w}).")),
        ),
    }
}

/// Files the waiting run's card: the first, once its move to ask or park
/// is written, or a new one after an answer that moved nothing. The first
/// card of a run parked with the product agent tells that agent too.
fn refile(
    st: &RunState,
    cards: &mut dyn Cards,
    said: &mut Vec<String>,
    note: Option<&str>,
) -> Vec<(String, Event)> {
    let (card, what) = match st.parked {
        Some(p) => (limit_card(st, p.limit, p.then, note), st.limit_key(p.limit)),
        None => match step_card(st, note) {
            Some(c) => (c, format!("its wait at {}", st.name_of(st.at))),
            None => return Vec::new(),
        },
    };
    match cards.ask(&card) {
        Ok(id) => {
            said.push(format!("filed card {id} for {what}"));
            if note.is_none() && st.at == Position::Park {
                let text = format!(
                    "{} run {} is parked with you. {} The owner answers card {id} ({}); cel pipeline run show {} {} shows the run.",
                    st.product,
                    st.id,
                    card.happened,
                    card.options
                        .iter()
                        .map(|(n, _)| n.as_str())
                        .collect::<Vec<_>>()
                        .join(", "),
                    st.product,
                    st.id
                );
                match cards.tell(&card.asker, &text) {
                    Ok(()) => said.push(format!("told {} it is parked with it", card.asker)),
                    Err(e) => said.push(format!("could not tell {}: {e}", card.asker)),
                }
            }
            vec![engine(Event::Card { card: id })]
        }
        Err(e) => {
            said.push(match st.parked {
                Some(p) => format!(
                    "parked at {}; could not file its card: {e} - filed next time",
                    st.limit_key(p.limit)
                ),
                None => format!(
                    "waiting at {}; could not file its card: {e} - filed next time",
                    st.name_of(st.at)
                ),
            });
            Vec::new()
        }
    }
}

/// The card for a run a rule or a failed step sent to ask or park: the
/// step's own `card` fields where it has them, the engine's otherwise, and
/// the engine's options - on to the next step, the step again, or stop.
fn step_card(st: &RunState, note: Option<&str>) -> Option<CardAsk> {
    let j = waited_from(st)?;
    let m = st.moves.last()?;
    let (p, id) = (&st.product, &st.id);
    let step = &st.pipeline.steps[j];
    let sid = &step.id;
    let s = &st.steps[j];
    let park = st.at == Position::Park;
    let to = st.name_of(st.at);
    let why = if s.status == StepStatus::Failed {
        format!(
            "its step {sid} failed: {}",
            s.reason.as_deref().unwrap_or("it gave no reason")
        )
    } else if let (Some(r), Some(c)) = (m.rule, &m.cond) {
        format!("{sid} returned, and its rule next[{r}] ({c}) sends the run to {to}")
    } else if let Some(r) = &m.reason {
        format!("it left {sid} for {to}: {r}")
    } else {
        format!("it left {sid} for {to}")
    };
    let waits = if park {
        format!("parked with {p}'s agent ({p}-orch), who has been told")
    } else {
        "waiting on your decision".to_string()
    };
    let next = after(st, j);
    let go_on = match next {
        Position::Done => format!("The run ends as done here, without running {sid} again."),
        n => format!(
            "The run goes on to {}, the step after {sid} in its pipeline.{}",
            st.name_of(n),
            if s.status == StepStatus::Failed {
                format!(" A field {} takes that {sid} did not hand over makes it fail in turn, naming the field.", st.name_of(n))
            } else {
                String::new()
            }
        ),
    };
    let c = step.card.clone().unwrap_or_default();
    Some(CardAsk {
        asker: format!("{p}-orch"),
        title: format!(
            "{p} run {id} {} after {sid}",
            if park { "is parked" } else { "waits on you" }
        ),
        happened: format!(
            "{}{p}'s run {id}: {why}. So it is {waits}: no step of it runs and it spends nothing until you answer.",
            note.map(|w| format!("{w} ")).unwrap_or_default()
        ),
        choice: c.choice.unwrap_or_else(|| {
            format!(
                "Let {p} run {id} go on to {}, run {sid} again, or stop it here?",
                st.name_of(next)
            )
        }),
        options: vec![
            (GO_ON.into(), go_on),
            (
                RETRY.into(),
                format!("{sid} runs again (its round {}), as its pipeline says to run it, and the run goes on from there.", s.rounds + 1),
            ),
            (
                STOP.into(),
                "The run ends here: no step of it runs again and it spends nothing more. Anything it made so far, such as a branch or a PR, is left as it is.".into(),
            ),
        ],
        if_ignored: c.if_ignored.unwrap_or_else(|| {
            format!(
                "The run stays {}: no step of it runs and it spends nothing until you answer.",
                if park { "parked" } else { "waiting" }
            )
        }),
        group_key: c
            .group_key
            .unwrap_or_else(|| format!("{p}-run-{}", if park { "parks" } else { "asks" })),
        recommend: None,
        urgent: c.urgent,
    })
}

/// How many times one pass moves a run and works its step before it lets
/// the run be until the next tick: a step that ends moves the run on, and
/// the next step starts, in the same pass.
const PASS_ROUNDS: usize = 8;

/// One pass over `run` at `now`: [`advance`] (halt, move, park, cards),
/// then the step the run is at worked ([`steps::work`]: started by its
/// kind, or what it handed over taken in), again while either does
/// something new - so a run goes as far as it can before it waits on an
/// agent, a command or the owner.
pub fn pass(
    run: &Run,
    now: i64,
    cards: &mut dyn Cards,
    hands: &mut dyn Hands,
) -> Result<Vec<String>, RunError> {
    let mut said = Vec::new();
    let mut last: Vec<String> = Vec::new();
    for _ in 0..PASS_ROUNDS {
        let mut did = advance(run, now, cards)?;
        did.extend(steps::work(run, now, cards, hands)?);
        // nothing new, or only what the last round said again (a card or a
        // mailbox that cannot be read): it waits
        if did.is_empty() || did == last {
            break;
        }
        said.extend(did.iter().cloned());
        last = did;
    }
    Ok(said)
}

/// How long one tick passes over runs before it stops, carrying on from
/// there on the next.
pub const TICK_BUDGET_SECS: i64 = 20;

/// What a tick did.
#[derive(Debug, Default)]
pub struct TickReport {
    /// Each run it passed over (product, id): what it did, or its error.
    pub runs: Vec<(String, String, Result<Vec<String>, String>)>,
    /// The finished runs it skipped, from the end of their logs.
    pub done: usize,
    /// The runs it left for the next tick, its budget spent.
    pub left: usize,
}

/// One tick over the runs of the workspace `ws` (of `product` only, when
/// named), reading the time from `clock`: [`pass`] on each, the oldest
/// first, from the run after the last one the tick before stopped at. A
/// finished run is skipped from the end of its log, without reading the
/// rest ([`Run::looks_done`]); a one-time agent of it not yet shut down
/// (a crash came between its step's end and that) is ([`steps::sweep_done`]).
/// Once `budget_secs` have gone by, and it has
/// passed over at least one run, it stops, noting where in
/// `<ws>/.cel/runs/.tick-cursor`, so the next tick carries on from there;
/// a tick that passes over every run removes the note.
pub fn tick(
    ws: &Path,
    product: Option<&str>,
    cards: &mut dyn Cards,
    hands: &mut dyn Hands,
    clock: &mut dyn FnMut() -> i64,
    budget_secs: i64,
) -> Result<TickReport, RunError> {
    let runs = Run::all(ws, product)?;
    let cursor = crate::run::runs_dir(ws).join(match product {
        Some(p) => format!(".tick-cursor.{p}"),
        None => ".tick-cursor".into(),
    });
    let name = |r: &Run| format!("{}/{}", r.product(), r.id());
    let start = std::fs::read_to_string(&cursor)
        .ok()
        .and_then(|c| runs.iter().position(|r| name(r) == c.trim()))
        .map_or(0, |i| i + 1);
    let order: Vec<&Run> = runs[start..].iter().chain(&runs[..start]).collect();
    let began = clock();
    let mut report = TickReport::default();
    let mut passed = 0;
    for (n, r) in order.iter().enumerate() {
        if r.looks_done() {
            report.done += 1;
            let did = steps::sweep_done(r, began, hands);
            if !did.is_empty() {
                report
                    .runs
                    .push((r.product().to_string(), r.id().to_string(), Ok(did)));
            }
            continue;
        }
        let now = clock();
        // at least one run a tick, so every tick gets somewhere
        if passed > 0 && now - began >= budget_secs {
            report.left = order.len() - n;
            std::fs::write(&cursor, name(order[n - 1]))
                .map_err(|e| RunError::Io(format!("cannot write {}: {e}", cursor.display())))?;
            return Ok(report);
        }
        let did = pass(r, now, cards, hands).map_err(|e| e.to_string());
        passed += 1;
        report
            .runs
            .push((r.product().to_string(), r.id().to_string(), did));
    }
    let _ = std::fs::remove_file(&cursor);
    Ok(report)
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
    // where the run was when it parked: the card is filed once it waits at
    // ask, so that is where the move to ask came from
    let from = match st.at {
        Position::Ask => st.moves.last().map_or(st.at, |m| m.from),
        at => at,
    };
    let going = match l {
        Limit::Rule { .. } | Limit::Rounds { .. } | Limit::BackEdges => format!("back to {to}"),
        _ if matches!(then, Position::Step(_)) && from == then => format!("into {to}"),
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
        recommend: None,
        urgent: false,
    }
}
