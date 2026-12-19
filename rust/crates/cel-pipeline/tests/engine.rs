//! The run engine (docs/pipelines.md "Moving runs"), on a fixed clock with
//! a fake `cel decide`: a run moves only by its pipeline's rules, and the
//! move names the rule; a back-edge limit, the budget and the active-time
//! cap park it with one card; a parked run spends nothing until the card is
//! answered; a record with problems halts the run with one card, and
//! nothing is written to it meanwhile.

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use cel_pipeline::engine::{
    acknowledge, advance, end, owners_acknowledge, owners_stop, pass, stopped_on, tick, Answer,
    CardAsk, Cards,
};
use cel_pipeline::steps::{Hands, KeyAt, Launch, Mail, Spawn, Spent, StepKey};
use cel_pipeline::{Event, Position, Run, RunError, HALT};
use serde_json::{json, Map, Value};

/// intake > implement (2 rounds at most) > review (back to implement on
/// changes) > land; a budget of USD 5 and 2h of active time.
fn pipeline() -> Value {
    json!({
        "pipeline": "widget",
        "version": 1,
        "start": ["owner"],
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "intake", "kind": "agent", "lifespan": "long-lived", "owner": "product-agent",
             "takes": {"request": "text"}, "returns": {"task": "text"}},
            {"id": "implement", "kind": "agent", "lifespan": "one-time", "max_rounds": 2,
             "takes": {"task": "text"}, "returns": {"pr": "pr"}},
            {"id": "review", "kind": "agent", "lifespan": "long-lived", "owner": "product-agent",
             "takes": {"pr": "pr"}, "returns": {"verdict": "approved|changes"},
             "next": [{"if": "verdict=changes", "to": "implement"}]},
            {"id": "land", "kind": "script", "run": "cel pr land {pr}",
             "takes": {"pr": "pr"}, "returns": {"merged_sha": "sha"}}
        ]
    })
}

/// A fixed clock: a minute after now, so no time the test writes goes
/// back before the run's creation.
fn t0() -> i64 {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs();
    i64::try_from(now).unwrap() + 60
}

/// `cel decide`, faked: a card filed again under a title still open is the
/// same card, as `cel decide ask` does. `failing` makes that many filings
/// fail; `log`, when set, is the run whose log is checked at each filing:
/// a card is filed only for a run already moved to ask.
#[derive(Default)]
struct Fake {
    asked: Vec<(String, CardAsk)>,
    answers: HashMap<String, Answer>,
    failing: usize,
    log: Option<PathBuf>,
    /// the cards the engine closed: (id, who asked it, why)
    withdrawn: Vec<(String, String, String)>,
}

/// An answer a person gave, from his shell.
fn by_hand(a: &str) -> Answer {
    Answer::Chose {
        answer: a.into(),
        via: Some("shell".into()),
    }
}

impl Fake {
    fn answer_last(&mut self, a: Answer) {
        let id = self.asked.last().unwrap().0.clone();
        self.answers.insert(id, a);
    }
    fn open(&self, id: &str) -> bool {
        matches!(self.answers.get(id), None | Some(Answer::Open))
    }
}

impl Cards for Fake {
    fn ask(&mut self, c: &CardAsk) -> Result<String, String> {
        if let Some(log) = &self.log {
            let text = std::fs::read_to_string(log).unwrap();
            let last: Value = serde_json::from_str(text.lines().last().unwrap()).unwrap();
            assert_eq!(
                (last["event"].as_str(), last["to"].as_str()),
                (Some("moved"), Some("ask")),
                "a card was filed before the run's move to ask was written"
            );
        }
        if self.failing > 0 {
            self.failing -= 1;
            return Err("cel decide is not there".into());
        }
        if let Some((id, _)) = self
            .asked
            .iter()
            .find(|(id, a)| a.title == c.title && self.open(id))
        {
            let id = id.clone();
            self.asked.push((id.clone(), c.clone()));
            return Ok(id);
        }
        let id = format!("card-{}", self.asked.len() + 1);
        self.asked.push((id.clone(), c.clone()));
        Ok(id)
    }
    fn answer(&mut self, id: &str) -> Result<Answer, String> {
        Ok(self.answers.get(id).cloned().unwrap_or(Answer::Open))
    }
    fn withdraw(&mut self, id: &str, asker: &str, why: &str) -> Result<(), String> {
        self.withdrawn.push((id.into(), asker.into(), why.into()));
        Ok(())
    }
    fn tell(&mut self, _to: &str, _text: &str) -> Result<(), String> {
        Ok(())
    }
}

/// The steward's hands, faked: what a tick starts is recorded, and no
/// step it starts ever hands over.
#[derive(Default)]
struct Started {
    launched: Vec<Launch>,
}

impl Hands for Started {
    fn bring_out(
        &mut self,
        _: &cel_pipeline::steps::BringOut,
    ) -> Result<cel_pipeline::steps::BroughtOut, String> {
        Err("no sandbox here".into())
    }
    fn launch(&mut self, l: &Launch) -> Result<(), String> {
        self.launched.push(l.clone());
        Ok(())
    }
    fn image(
        &mut self,
        _product: &str,
        _variant: &str,
    ) -> Result<Option<cel_pipeline::StepImage>, String> {
        Ok(None)
    }
    fn gone(&mut self, _k: &StepKey) -> Option<String> {
        None
    }
    fn shut_down(&mut self, _s: &cel_pipeline::steps::Shutdown) -> Result<(), String> {
        Ok(())
    }
    fn stop(&mut self, _unit: &str, _dir: &Path) -> Result<(), String> {
        Ok(())
    }
    fn mail(&mut self, _to: &str, _text: &str) -> Result<(), String> {
        Ok(())
    }
    fn keep_key(&mut self, _k: &StepKey, _key: &str) -> Result<KeyAt, String> {
        Ok(KeyAt::Host)
    }
    fn kept_key(&mut self, _k: &StepKey) -> Result<Option<String>, String> {
        Ok(Some("k".into()))
    }
    fn forget_key(&mut self, _k: &StepKey) {}
    fn handovers(&mut self, _prefix: &str, _to: &str) -> Result<Vec<Mail>, String> {
        Ok(Vec::new())
    }
    fn spawn(&mut self, _s: &Spawn) -> Result<(), String> {
        Ok(())
    }
    fn touches(
        &mut self,
        _pr: &str,
        _globs: &[String],
    ) -> Result<Option<(String, String)>, String> {
        Ok(None)
    }
    fn spent(&mut self, _s: &Spent) -> Result<f64, String> {
        Ok(0.0)
    }
    fn out_of_time(&mut self) -> bool {
        false
    }
    // no shared agent's step runs here
    fn declared(&mut self) -> cel_pipeline::shared::Declared {
        cel_pipeline::shared::Declared {
            file: PathBuf::from("/box/cel/shared/agents.yaml"),
            agents: Ok(Vec::new()),
        }
    }
    fn job_runtime(&mut self, _: &str, _: u32) -> Option<cel_pipeline::recurring::Runtime> {
        None
    }
    fn job_gone(
        &mut self,
        _: &str,
        _: u32,
        _: &(i64, String),
    ) -> cel_pipeline::recurring::AgentNow {
        cel_pipeline::recurring::AgentNow::Working
    }
    fn job_reviewed(
        &mut self,
        _: &cel_pipeline::recurring::Review,
        _: &str,
        _: i64,
    ) -> Result<cel_pipeline::recurring::Reviewed, String> {
        Err("no shared job here".into())
    }
    fn end_job(&mut self, _: &cel_pipeline::steps::JobEnd) -> Result<(), String> {
        Ok(())
    }
}

/// Every field of a card is filled, in words, with an effect per option.
fn card_is_whole(c: &CardAsk) {
    for (name, f) in [
        ("title", &c.title),
        ("happened", &c.happened),
        ("choice", &c.choice),
        ("if_ignored", &c.if_ignored),
        ("group_key", &c.group_key),
    ] {
        assert!(!f.trim().is_empty(), "{name} is empty: {c:?}");
    }
    assert!(!c.choice.contains('\n'), "{c:?}");
    assert_eq!(c.asker, "widget-orch");
    assert_eq!(c.options.len(), 2, "{c:?}");
    for (n, e) in &c.options {
        assert!(!n.is_empty() && e.len() > 20, "{c:?}");
    }
    assert!(c.context().len() >= 120);
}

fn obj(v: Value) -> Map<String, Value> {
    match v {
        Value::Object(o) => o,
        _ => panic!("not an object"),
    }
}

struct Ws(PathBuf);

impl Ws {
    fn new(name: &str) -> Ws {
        let d = std::env::temp_dir().join(format!("cel-engine-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        Ws(d)
    }
}

impl Drop for Ws {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn new_run(ws: &Path, p: &Value) -> Run {
    Run::create(
        ws,
        p,
        "owner",
        obj(json!({"request": "Add a widget"})),
        "owner",
    )
    .unwrap()
}

fn started(step: &str) -> Event {
    Event::Started {
        step: step.into(),
        image: None,
    }
}

fn returned(step: &str, h: Value) -> Event {
    Event::Returned {
        step: step.into(),
        handover: obj(h),
    }
}

fn cost(step: &str, usd: f64) -> Event {
    Event::Cost {
        step: Some(step.into()),
        usd,
        note: None,
    }
}

/// The work a step's runner writes ([`advance`] starts no step: [`tick`] does).
fn work(run: &Run, now: i64, events: &[Event]) {
    for ev in events {
        run.append_at("steward", now, ev)
            .unwrap_or_else(|e| panic!("{ev:?}: {e}"));
    }
}

/// The log's lines as JSON, from line `from` (1 is run_created).
fn lines(run: &Run, from: usize) -> Vec<Value> {
    std::fs::read_to_string(run.events_path())
        .unwrap()
        .lines()
        .skip(from - 1)
        .map(|l| serde_json::from_str(l).unwrap())
        .collect()
}

fn log_len(run: &Run) -> usize {
    std::fs::read_to_string(run.events_path())
        .unwrap()
        .lines()
        .count()
}

/// A run at review, which has just returned `verdict` in its first round.
fn at_review(ws: &Path, p: &Value, cards: &mut Fake, now: i64, verdict: &str) -> Run {
    let run = new_run(ws, p);
    work(
        &run,
        now,
        &[started("intake"), returned("intake", json!({"task": "x"}))],
    );
    advance(&run, now, cards).unwrap();
    work(
        &run,
        now,
        &[
            started("implement"),
            returned("implement", json!({"pr": "widget#7"})),
        ],
    );
    advance(&run, now, cards).unwrap();
    work(
        &run,
        now,
        &[
            started("review"),
            returned("review", json!({"verdict": verdict})),
        ],
    );
    run
}

#[test]
fn a_run_moves_only_by_its_rules_and_a_move_by_a_rule_names_it() {
    let ws = Ws::new("rules");
    let mut cards = Fake::default();
    let now = t0();
    let run = new_run(&ws.0, &pipeline());
    // nothing has ended where the run is: nothing moves
    assert!(advance(&run, now, &mut cards).unwrap().is_empty());
    work(&run, now, &[started("intake")]);
    let n = log_len(&run);
    assert!(advance(&run, now, &mut cards).unwrap().is_empty());
    assert_eq!(log_len(&run), n, "a running step was moved");

    // intake returned: on to implement, the next step in the file
    work(&run, now, &[returned("intake", json!({"task": "x"}))]);
    let did = advance(&run, now, &mut cards).unwrap();
    assert_eq!(did, ["moved intake > implement, the next step in the file"]);
    let m = &lines(&run, log_len(&run))[0];
    assert_eq!(
        (m["event"].as_str(), m["from"].as_str(), m["to"].as_str()),
        (Some("moved"), Some("intake"), Some("implement"))
    );
    assert!(m.get("rule").is_none() && m.get("if").is_none(), "{m}");

    // review asks for changes: back to implement by review's next[0], and
    // the move names it, index and if
    work(
        &run,
        now,
        &[
            started("implement"),
            returned("implement", json!({"pr": "widget#7"})),
        ],
    );
    advance(&run, now, &mut cards).unwrap();
    work(
        &run,
        now,
        &[
            started("review"),
            returned("review", json!({"verdict": "changes"})),
        ],
    );
    let did = advance(&run, now, &mut cards).unwrap();
    assert_eq!(
        did,
        ["moved review > implement by next[0] (verdict=changes)"]
    );
    let m = &lines(&run, log_len(&run))[0];
    assert_eq!(m["from"], "review");
    assert_eq!(m["to"], "implement");
    assert_eq!(m["rule"], 0);
    assert_eq!(m["if"], "verdict=changes");
    let st = run.state().unwrap();
    assert_eq!(
        st.moves.last().unwrap().cond.as_deref(),
        Some("verdict=changes")
    );
    assert_eq!(st.to_json()["moves"][2]["if"], "verdict=changes");

    // approved: no rule holds, so on to land in file order
    work(
        &run,
        now,
        &[
            started("implement"),
            returned("implement", json!({"pr": "widget#7"})),
        ],
    );
    advance(&run, now, &mut cards).unwrap();
    work(
        &run,
        now,
        &[
            started("review"),
            returned("review", json!({"verdict": "approved"})),
        ],
    );
    assert_eq!(
        advance(&run, now, &mut cards).unwrap(),
        ["moved review > land, the next step in the file"]
    );
    assert!(
        cards.asked.is_empty(),
        "no limit was reached: {:?}",
        cards.asked
    );

    // and the record holds every writer to the same: a move by a rule must
    // name the rule, and name it right
    let mut cards = Fake::default();
    let run = at_review(&ws.0, &pipeline(), &mut cards, now, "changes");
    let mv = |cond: Option<&str>| Event::Moved {
        to: "implement".into(),
        rule: Some(0),
        cond: cond.map(String::from),
        reason: None,
        limit: None,
        then: None,
    };
    for (cond, needle) in [
        (
            None,
            "a move by a rule names it: review's next[0] is if verdict=changes",
        ),
        (
            Some("verdict=approved"),
            "review's next[0] is if verdict=changes, not if verdict=approved",
        ),
    ] {
        match run.append_at("steward", now, &mv(cond)) {
            Err(RunError::Refused(why)) => assert!(why.contains(needle), "{why}"),
            other => panic!("{other:?}"),
        }
    }
    let unruled = Event::Moved {
        to: "land".into(),
        rule: None,
        cond: None,
        reason: None,
        limit: None,
        then: None,
    };
    match run.append_at("steward", now, &unruled) {
        Err(RunError::Refused(why)) => assert!(
            why.contains("holds for what review returned: the run moves by it, to implement"),
            "{why}"
        ),
        other => panic!("{other:?}"),
    }
}

#[test]
fn a_back_edge_at_its_limit_parks_the_run_with_one_card() {
    let ws = Ws::new("backedge");
    let mut cards = Fake::default();
    let now = t0();
    let run = at_review(&ws.0, &pipeline(), &mut cards, now, "changes");
    advance(&run, now, &mut cards).unwrap(); // back to implement, round 2 of 2
    work(
        &run,
        now,
        &[
            started("implement"),
            returned("implement", json!({"pr": "widget#7"})),
        ],
    );
    advance(&run, now, &mut cards).unwrap();
    work(
        &run,
        now,
        &[
            started("review"),
            returned("review", json!({"verdict": "changes"})),
        ],
    );

    // the rule would send it back a third time: no writer may
    let back = Event::Moved {
        to: "implement".into(),
        rule: Some(0),
        cond: Some("verdict=changes".into()),
        reason: None,
        limit: None,
        then: None,
    };
    match run.append_at("steward", now, &back) {
        Err(RunError::Refused(why)) => assert!(
            why.contains("goes back to implement, but implement has had 2 rounds, all its max_rounds allows (2): the run parks at that limit (steps.implement.max_rounds)"),
            "{why}"
        ),
        other => panic!("{other:?}"),
    }
    // the engine parks it instead, naming the limit, and files one card
    let did = advance(&run, now, &mut cards).unwrap();
    assert_eq!(did.len(), 2, "{did:?}");
    assert_eq!(did[1], "filed card card-1 for steps.implement.max_rounds");
    assert!(
        did[0].starts_with(
            "parked at steps.implement.max_rounds on its way from review to implement"
        ),
        "{did:?}"
    );
    let tail = lines(&run, log_len(&run) - 1);
    assert_eq!(tail[0]["event"], "moved");
    assert_eq!(tail[0]["to"], "ask");
    assert_eq!(tail[0]["limit"], "steps.implement.max_rounds");
    assert_eq!(tail[0]["then"], "implement");
    assert_eq!(
        tail[0]["reason"],
        "implement has had 2 rounds, all its max_rounds allows (2)"
    );
    assert_eq!(tail[1]["event"], "card");
    assert_eq!(tail[1]["card"], "card-1");
    assert_eq!(cards.asked.len(), 1);
    let c = &cards.asked[0].1;
    card_is_whole(c);
    assert_eq!(
        c.title,
        format!(
            "widget run {} is parked at implement's max_rounds",
            run.id()
        )
    );
    assert!(
        c.happened.contains("implement has had 2 rounds"),
        "{}",
        c.happened
    );
    assert_eq!(c.options[0].0, "go on");
    assert!(
        c.options[0]
            .1
            .contains("implement may have up to 2 more rounds (4 in all)"),
        "{}",
        c.options[0].1
    );
    assert_eq!(c.options[1].0, "stop");
    let st = run.state().unwrap();
    assert_eq!(st.status(), "waiting");
    assert_eq!(st.card.as_deref(), Some("card-1"));

    // one card: the next passes, the card unanswered, file nothing
    let n = log_len(&run);
    for _ in 0..3 {
        assert!(advance(&run, now, &mut cards).unwrap().is_empty());
    }
    assert_eq!((log_len(&run), cards.asked.len()), (n, 1));

    // go on: the owner's decision, then the move, and implement gets its
    // max_rounds once more
    cards.answer_last(by_hand("go on"));
    advance(&run, now, &mut cards).unwrap();
    let tail = lines(&run, n + 1);
    assert_eq!(
        (
            tail[0]["event"].as_str(),
            tail[0]["by"].as_str(),
            tail[0]["to"].as_str()
        ),
        (Some("decided"), Some("owner"), Some("implement"))
    );
    assert_eq!(
        (
            tail[1]["event"].as_str(),
            tail[1]["from"].as_str(),
            tail[1]["to"].as_str()
        ),
        (Some("moved"), Some("ask"), Some("implement"))
    );
    let st = run.state().unwrap();
    assert_eq!(st.at, Position::Step(1));
    assert_eq!(st.grants["steps.implement.max_rounds"], 1);
    assert_eq!(
        st.back_edge(2, 0).map(|(_, used, may)| (used, may)),
        Some((2, 4))
    );
    work(&run, now, &[started("implement")]);
}

#[test]
fn the_budget_parks_the_run_and_a_parked_run_spends_nothing_until_its_card_is_answered() {
    let ws = Ws::new("budget");
    let mut cards = Fake::default();
    let now = t0();
    let run = new_run(&ws.0, &pipeline());
    work(
        &run,
        now,
        &[started("intake"), returned("intake", json!({"task": "x"}))],
    );
    advance(&run, now, &mut cards).unwrap();
    work(
        &run,
        now,
        &[
            started("implement"),
            returned("implement", json!({"pr": "widget#7"})),
            cost("implement", 5.25),
        ],
    );

    // over budget: it does not go on to review, it parks there
    let did = advance(&run, now, &mut cards).unwrap();
    assert_eq!(did, ["parked at limits.budget_usd on its way from implement to review: it has spent USD 5.25 of its USD 5.00 budget", "filed card card-1 for limits.budget_usd"]);
    let c = &cards.asked[0].1;
    card_is_whole(c);
    assert_eq!(
        c.title,
        format!("widget run {} is parked at its budget", run.id())
    );
    assert_eq!(
        c.choice,
        format!(
            "Let widget run {} go on to review, or stop it here?",
            run.id()
        )
    );
    assert!(
        c.options[0]
            .1
            .contains("may spend up to USD 5.00 more (USD 10.00 in all)"),
        "{}",
        c.options[0].1
    );
    assert!(c.if_ignored.contains("spends nothing"), "{}", c.if_ignored);

    // parked: no step starts, nothing the engine writes, however often it
    // passes, until the card is answered
    let n = log_len(&run);
    for step in ["review", "implement", "land"] {
        assert!(matches!(
            run.append_at("steward", now, &started(step)),
            Err(RunError::Refused(_))
        ));
    }
    for _ in 0..5 {
        assert!(advance(&run, now + 3600, &mut cards).unwrap().is_empty());
    }
    assert_eq!((log_len(&run), cards.asked.len()), (n, 1));
    // and it records no new cost or verdict while it waits: a bill for a
    // round that ended is a late cost, which moves nothing
    match run.append_at("steward", now, &cost("implement", 1.0)) {
        Err(RunError::Refused(why)) => assert!(
            why.contains(
                "the run waits on the owner's decision card: no cost is recorded while it waits"
            ),
            "{why}"
        ),
        other => panic!("{other:?}"),
    }
    run.append_at(
        "steward",
        now,
        &Event::LateCost {
            step: "implement".into(),
            usd: 0.5,
            note: None,
        },
    )
    .unwrap();
    assert_eq!(run.state().unwrap().at, Position::Ask);

    // answered go on: it goes on to review with its budget once more
    cards.answer_last(by_hand("Go on"));
    let did = advance(&run, now, &mut cards).unwrap();
    assert_eq!(did, ["the owner answered card card-1 \"go on\": moved ask > review, with limits.budget_usd once more"]);
    let st = run.state().unwrap();
    assert_eq!(st.at, Position::Step(2));
    assert_eq!(st.budget_now(), 10.0);
    assert_eq!(
        st.decisions[0].note.as_deref(),
        Some("go on, on card card-1")
    );
    work(&run, now, &[started("review")]);

    // a late bill past the new budget before a step starts: the step does
    // not start, and the engine parks the run where it stands
    let run = new_run(&ws.0, &pipeline());
    work(
        &run,
        now,
        &[started("intake"), returned("intake", json!({"task": "x"}))],
    );
    advance(&run, now, &mut cards).unwrap();
    work(&run, now, &[cost("intake", 6.0)]);
    match run.append_at("steward", now, &started("implement")) {
        Err(RunError::Refused(why)) => assert!(why.contains("the run is at a limit (limits.budget_usd) - it has spent USD 6.00 of its USD 5.00 budget: no step starts"), "{why}"),
        other => panic!("{other:?}"),
    }
    let did = advance(&run, now, &mut cards).unwrap();
    assert!(
        did[0].starts_with("parked at limits.budget_usd on its way from implement to implement"),
        "{did:?}"
    );
    // stop: the run ends
    cards.answer_last(by_hand("stop"));
    assert_eq!(
        advance(&run, now, &mut cards).unwrap(),
        [format!(
            "the owner answered card {} \"stop\": moved ask > done",
            cards.asked.last().unwrap().0
        )]
    );
    assert_eq!(run.state().unwrap().status(), "done");
}

#[test]
fn the_active_time_cap_parks_the_run_and_an_unclear_answer_gets_a_new_card() {
    let ws = Ws::new("active");
    let mut cards = Fake::default();
    let t = t0();
    let run = new_run(&ws.0, &pipeline());
    work(
        &run,
        t,
        &[started("intake"), returned("intake", json!({"task": "x"}))],
    );
    advance(&run, t, &mut cards).unwrap();
    // implement runs 2h, the run's whole active time
    work(&run, t + 100, &[started("implement")]);
    work(
        &run,
        t + 100 + 7200,
        &[returned("implement", json!({"pr": "widget#7"}))],
    );
    let did = advance(&run, t + 9000, &mut cards).unwrap();
    assert!(did[0].starts_with("parked at limits.active_time on its way from implement to review: it has been active 2h of its 2h cap"), "{did:?}");
    card_is_whole(&cards.asked[0].1);
    assert!(cards.asked[0].1.options[0]
        .1
        .contains("may be active up to 2h more (4h in all)"));

    // an answer that is neither option: one new card saying so
    cards.answer_last(by_hand("maybe later"));
    advance(&run, t + 9100, &mut cards).unwrap();
    assert_eq!(cards.asked.len(), 2);
    assert_ne!(cards.asked[1].0, cards.asked[0].0);
    assert!(cards.asked[1]
        .1
        .happened
        .starts_with("Your answer on card card-1, \"maybe later\", is neither go on nor stop."));
    assert_eq!(
        run.state().unwrap().card.as_deref(),
        Some(cards.asked[1].0.as_str())
    );
    assert_eq!(run.state().unwrap().status(), "waiting");
}

/// A run whose record has had `bad` appended by hand, the engine passed
/// over it: one card, the marker, and nothing written to it after.
fn halted_by(name: &str, bad: impl Fn(&str) -> Value, problem: &str) {
    let ws = Ws::new(name);
    let mut cards = Fake::default();
    let now = t0();
    let run = new_run(&ws.0, &pipeline());
    work(&run, now, &[started("intake")]);
    let at = run.state().unwrap().updated_at;
    let mut f = std::fs::OpenOptions::new()
        .append(true)
        .open(run.events_path())
        .unwrap();
    std::io::Write::write_all(&mut f, format!("{}\n", bad(&at)).as_bytes()).unwrap();
    let good = log_len(&run) - 1;

    let did = advance(&run, now, &mut cards).unwrap();
    assert_eq!(did.len(), 1, "{did:?}");
    assert!(
        did[0].starts_with("halted: its record has a problem"),
        "{did:?}"
    );
    assert!(did[0].contains(problem), "{did:?}");
    assert_eq!(cards.asked.len(), 1);
    let c = &cards.asked[0].1;
    card_is_whole(c);
    assert_eq!(
        c.title,
        format!("widget run {} is halted: its record has problems", run.id())
    );
    assert!(c.happened.contains(problem), "{}", c.happened);
    assert_eq!(
        (c.options[0].0.as_str(), c.options[1].0.as_str()),
        ("repaired", "end")
    );
    assert!(ws
        .0
        .join(".cel/runs/widget")
        .join(run.id())
        .join(HALT)
        .is_file());
    let st = run.state().unwrap();
    assert_eq!(st.status(), "halted");
    assert_eq!(st.halt.as_ref().unwrap().card.as_deref(), Some("card-1"));

    // Run::update refuses while it is halted, and the log stays as it is
    let before = std::fs::read(run.events_path()).unwrap();
    for ev in [
        returned("intake", json!({"task": "x"})),
        cost("intake", 1.0),
    ] {
        match run.append_at("steward", now, &ev) {
            Err(RunError::Halted(why)) => {
                assert!(why.contains("is halted: its record has 1 problem"), "{why}")
            }
            other => panic!("{other:?}"),
        }
    }
    // one card, however often the engine passes
    for _ in 0..3 {
        assert!(advance(&run, now, &mut cards).unwrap().is_empty());
    }
    assert_eq!(std::fs::read(run.events_path()).unwrap(), before);
    assert_eq!(cards.asked.len(), 1);

    // "repaired" while the line is still there: one new card
    cards.answer_last(by_hand("repaired"));
    advance(&run, now, &mut cards).unwrap();
    assert_eq!(cards.asked.len(), 2);
    assert!(cards.asked[1]
        .1
        .happened
        .starts_with("You answered card card-1 \"repaired\", but the record still has problems."));

    // the owner removes the line, then answers: the marker goes and the
    // run goes on, written to again
    let text = std::fs::read_to_string(run.events_path()).unwrap();
    let kept: Vec<&str> = text.lines().take(good).collect();
    std::fs::write(run.events_path(), format!("{}\n", kept.join("\n"))).unwrap();
    assert!(
        matches!(
            run.append_at("steward", now, &cost("intake", 1.0)),
            Err(RunError::Halted(_))
        ),
        "the card is not answered yet"
    );
    cards.answer_last(by_hand("repaired"));
    let did = advance(&run, now, &mut cards).unwrap();
    assert_eq!(
        did,
        [format!(
            "its record has no problem left and card {} is answered: it goes on",
            cards.asked[1].0
        )]
    );
    assert!(run.halt().unwrap().is_none());
    work(&run, now, &[returned("intake", json!({"task": "x"}))]);
    assert_eq!(
        advance(&run, now, &mut cards).unwrap(),
        ["moved intake > implement, the next step in the file"]
    );
}

#[test]
fn a_gap_in_the_record_halts_the_run_with_one_card() {
    halted_by(
        "gap",
        |at| json!({"seq": 5, "at": at, "by": "x", "event": "cost", "usd": 1}),
        "line 3 (seq 5): its seq should be 3",
    );
}

#[test]
fn a_bad_seq_halts_the_run_with_one_card() {
    halted_by(
        "badseq",
        |at| json!({"seq": "three", "at": at, "by": "x", "event": "cost", "usd": 1}),
        "line 3: it has no seq",
    );
}

#[test]
fn an_out_of_order_line_halts_the_run_with_one_card() {
    halted_by(
        "order",
        |_| json!({"seq": 3, "at": "2026-01-01T00:00:00+00:00", "by": "x", "event": "cost", "usd": 1}),
        "line 3 (seq 3): its at, 2026-01-01T00:00:00+00:00, is before the event before it",
    );
}

/// A run halted by one line appended by hand: seq 5 where seq 3 is next.
fn halted_run(name: &str, cards: &mut Fake) -> (Ws, Run, i64) {
    let ws = Ws::new(name);
    let now = t0();
    let run = new_run(&ws.0, &pipeline());
    work(&run, now, &[started("intake")]);
    append_bad(&run, 5);
    advance(&run, now, cards).unwrap();
    assert_eq!(run.state().unwrap().status(), "halted");
    (ws, run, now)
}

fn append_bad(run: &Run, seq: u64) {
    let at = run.state().unwrap().updated_at;
    let mut f = std::fs::OpenOptions::new()
        .append(true)
        .open(run.events_path())
        .unwrap();
    std::io::Write::write_all(
        &mut f,
        format!(
            "{}\n",
            json!({"seq": seq, "at": at, "by": "x", "event": "cost", "usd": 1})
        )
        .as_bytes(),
    )
    .unwrap();
}

/// b51 review: a problem is keyed by where its line SITS in the run (the seq it should have
/// had, which the problem's own words name), not by the seq it claims.
/// A line claiming seq 0 is acknowledged from the seq it should be.
#[test]
fn a_line_claiming_seq_zero_is_acknowledged_from_the_seq_it_should_be() {
    let mut cards = Fake::default();
    let ws = Ws::new("ack-zero");
    let now = t0();
    let run = new_run(&ws.0, &pipeline());
    work(&run, now, &[started("intake")]);
    append_bad(&run, 0);
    advance(&run, now, &mut cards).unwrap();
    assert!(run.state().unwrap().problems[0].contains("its seq should be 3"));
    owners_acknowledge(&run, now, 3, None, None, &mut cards).unwrap();
    assert_ne!(run.state().unwrap().status(), "halted");
}

/// A line repeated by hand (its seq the one before it) is acknowledged as its problem says:
/// "its seq should be 3".
#[test]
fn a_duplicated_line_is_acknowledged_from_the_seq_its_problem_names() {
    let mut cards = Fake::default();
    let ws = Ws::new("ack-dup");
    let now = t0();
    let run = new_run(&ws.0, &pipeline());
    work(&run, now, &[started("intake")]);
    let text = std::fs::read_to_string(run.events_path()).unwrap();
    let last = text.lines().last().unwrap().to_string();
    let mut f = std::fs::OpenOptions::new()
        .append(true)
        .open(run.events_path())
        .unwrap();
    std::io::Write::write_all(&mut f, format!("{last}\n").as_bytes()).unwrap();
    advance(&run, now, &mut cards).unwrap();
    assert!(run.state().unwrap().problems[0].contains("its seq should be 3"));
    owners_acknowledge(&run, now, 3, None, None, &mut cards).unwrap();
    assert_ne!(run.state().unwrap().status(), "halted");
}

/// An acknowledgement that would accept nothing is refused and writes nothing: the log stays
/// byte for byte, and the refusal names the lowest seq that would cover the problems.
#[test]
fn an_acknowledge_that_accepts_nothing_is_refused_and_writes_nothing() {
    let mut cards = Fake::default();
    let (_ws, run, now) = halted_run("ack-nothing", &mut cards);
    let before = std::fs::read(run.events_path()).unwrap();
    for from in [4u64, 9] {
        match owners_acknowledge(&run, now, from, None, None, &mut cards) {
            Err(RunError::Refused(why)) => {
                assert!(why.contains("from seq 3"), "{why}");
            }
            other => panic!("{other:?}"),
        }
    }
    assert_eq!(std::fs::read(run.events_path()).unwrap(), before);
    assert_eq!(run.state().unwrap().status(), "halted");
    // and from the seq it names, it is accepted
    owners_acknowledge(&run, now, 3, None, None, &mut cards).unwrap();
}

/// The halt card offers acknowledging, in its text and in the repair option.
#[test]
fn the_halt_card_offers_to_accept_the_record_as_it_is() {
    let mut cards = Fake::default();
    let (_ws, run, _now) = halted_run("ack-card-offer", &mut cards);
    let c = &cards.asked[0].1;
    let cmd = format!("cel pipeline run acknowledge widget {} --from 3", run.id());
    assert!(c.happened.contains(&cmd), "{}", c.happened);
    assert!(c.options[0].1.contains(&cmd), "{}", c.options[0].1);
}

/// b51 a1 + a2: the owner accepts the record from seq 3, one `acknowledged`
/// line is added (who, when, the seq), the old lines are byte for byte as
/// they were, and the run is written to and moves again.
#[test]
fn the_owner_acknowledging_a_halted_runs_record_lets_it_move_with_its_log_only_added_to() {
    let mut cards = Fake::default();
    let (_ws, run, now) = halted_run("ack", &mut cards);
    let before = std::fs::read(run.events_path()).unwrap();
    let said = owners_acknowledge(
        &run,
        now,
        3,
        Some("seen, the line is harmless"),
        None,
        &mut cards,
    )
    .unwrap();
    assert!(
        said.contains("from seq 3") && said.contains("the run goes on"),
        "{said}"
    );
    // the halt's card is closed, by the product agent that filed it
    assert!(said.contains("card card-1 is closed"), "{said}");
    assert_eq!(cards.withdrawn.len(), 1);
    assert_eq!(
        (cards.withdrawn[0].0.as_str(), cards.withdrawn[0].1.as_str()),
        ("card-1", "widget-orch")
    );
    let after = std::fs::read(run.events_path()).unwrap();
    assert!(
        after.starts_with(&before),
        "an existing line of the log changed"
    );
    let added = String::from_utf8(after[before.len()..].to_vec()).unwrap();
    assert_eq!(added.lines().count(), 1, "{added}");
    let l: Value = serde_json::from_str(added.trim()).unwrap();
    assert_eq!(l["event"], "acknowledged");
    assert_eq!(l["by"], "owner");
    assert_eq!(l["from"], 3);
    assert_eq!(l["via"], "shell");
    assert_eq!(l["seq"], 3);
    assert!(l["at"].as_str().is_some_and(|t| !t.is_empty()));
    // it moves again: no marker, written to
    assert!(run.halt().unwrap().is_none());
    assert_eq!(run.state().unwrap().status(), "running");
    work(&run, now, &[returned("intake", json!({"task": "x"}))]);
    assert_eq!(
        advance(&run, now, &mut cards).unwrap(),
        ["moved intake > implement, the next step in the file"]
    );
    // the bad line is still in the log, and is not a problem now
    assert!(std::fs::read_to_string(run.events_path())
        .unwrap()
        .contains("\"seq\":5"));
}

/// The halt's card says how to accept the record, with the seq to give.
#[test]
fn the_halt_card_says_which_seq_to_acknowledge_from() {
    let mut cards = Fake::default();
    let (_ws, run, _now) = halted_run("ack-card", &mut cards);
    let happened = &cards.asked[0].1.happened;
    assert!(
        happened.contains(&format!(
            "cel pipeline run acknowledge widget {} --from 3",
            run.id()
        )),
        "{happened}"
    );
}

/// A run that is done has nothing to acknowledge: refused, never "acknowledged".
#[test]
fn acknowledging_a_finished_run_is_refused() {
    let mut cards = Fake::default();
    let ws = Ws::new("ack-done");
    let run = new_run(&ws.0, &pipeline());
    let now = t0();
    end(&run, now, "card-9", "shell", "no longer wanted").unwrap();
    let before = std::fs::read(run.events_path()).unwrap();
    match owners_acknowledge(&run, now, 1, None, None, &mut cards) {
        Err(RunError::Refused(why)) => assert!(why.contains("is done already"), "{why}"),
        other => panic!("{other:?}"),
    }
    assert_eq!(std::fs::read(run.events_path()).unwrap(), before);
}

/// b51 a3: only the owner, as a person, acknowledges. An agent is refused,
/// a way that is not a person's is refused, and no other writer may write the
/// event. Nothing is written for any of them.
#[test]
fn an_agent_cannot_acknowledge_a_halted_runs_record() {
    let mut cards = Fake::default();
    let (_ws, run, now) = halted_run("ack-agent", &mut cards);
    let before = std::fs::read(run.events_path()).unwrap();
    match owners_acknowledge(&run, now, 3, None, Some("widget-orch"), &mut cards) {
        Err(RunError::Refused(why)) => assert!(why.contains("is the owner's"), "{why}"),
        other => panic!("{other:?}"),
    }
    match acknowledge(&run, now, 3, "core", None, &mut cards) {
        Err(RunError::Refused(why)) => assert!(why.contains("a person's act"), "{why}"),
        other => panic!("{other:?}"),
    }
    let ev = Event::Acknowledged {
        from: 3,
        via: Some("shell".into()),
        note: None,
    };
    assert!(run.append_at("owner", now, &ev).is_err());
    assert!(run.append_at("widget-orch", now, &ev).is_err());
    assert_eq!(std::fs::read(run.events_path()).unwrap(), before);
    assert_eq!(run.state().unwrap().status(), "halted");
}

/// b51 a4: a problem line after the acknowledgement halts the run again,
/// with a card of its own; and an acknowledgement from a seq after the
/// problem leaves the run halted.
#[test]
fn a_new_problem_after_the_acknowledged_seq_halts_the_run_again() {
    let mut cards = Fake::default();
    let (_ws, run, now) = halted_run("ack-again", &mut cards);
    // from seq 4 does not reach the problem at seq 3: refused, still halted
    assert!(owners_acknowledge(&run, now, 4, None, None, &mut cards).is_err());
    assert_eq!(run.state().unwrap().status(), "halted");
    owners_acknowledge(&run, now, 3, None, None, &mut cards).unwrap();
    assert_ne!(run.state().unwrap().status(), "halted");
    assert_eq!(cards.asked.len(), 1);
    // a new bad line, after it
    append_bad(&run, 40);
    let did = advance(&run, now, &mut cards).unwrap();
    assert!(
        did[0].starts_with("halted: its record has a problem"),
        "{did:?}"
    );
    assert!(did[0].contains("seq 40"), "{did:?}");
    assert_eq!(cards.asked.len(), 2);
    assert_eq!(run.state().unwrap().status(), "halted");
}

#[test]
fn a_halted_run_the_owner_ends_stays_halted_for_good() {
    let ws = Ws::new("end");
    let mut cards = Fake::default();
    let now = t0();
    let run = new_run(&ws.0, &pipeline());
    let at = run.state().unwrap().updated_at;
    let mut f = std::fs::OpenOptions::new()
        .append(true)
        .open(run.events_path())
        .unwrap();
    std::io::Write::write_all(
        &mut f,
        format!(
            "{}\n",
            json!({"seq": 9, "at": at, "by": "x", "event": "cost", "usd": 1})
        )
        .as_bytes(),
    )
    .unwrap();
    advance(&run, now, &mut cards).unwrap();
    cards.answer_last(by_hand("end"));
    assert_eq!(
        advance(&run, now, &mut cards).unwrap(),
        ["the owner ended it on card card-1: it stays halted for good"]
    );
    // even with the record repaired, it is not written to again, and no card comes back
    std::fs::write(
        run.events_path(),
        format!(
            "{}\n",
            std::fs::read_to_string(run.events_path())
                .unwrap()
                .lines()
                .next()
                .unwrap()
        ),
    )
    .unwrap();
    for _ in 0..2 {
        assert!(advance(&run, now, &mut cards).unwrap().is_empty());
    }
    assert_eq!(cards.asked.len(), 1);
    assert!(matches!(
        run.append_at("steward", now, &started("intake")),
        Err(RunError::Halted(_))
    ));
    assert_eq!(run.state().unwrap().status(), "halted");
}

/// A run at implement, which has just returned with `usd` spent.
fn spent(ws: &Path, cards: &mut Fake, now: i64, usd: f64) -> Run {
    let run = new_run(ws, &pipeline());
    work(
        &run,
        now,
        &[started("intake"), returned("intake", json!({"task": "x"}))],
    );
    advance(&run, now, cards).unwrap();
    work(
        &run,
        now,
        &[
            started("implement"),
            returned("implement", json!({"pr": "widget#7"})),
            cost("implement", usd),
        ],
    );
    run
}

#[test]
fn an_answer_not_given_by_a_person_moves_nothing_and_a_new_card_says_so() {
    let ws = Ws::new("notaperson");
    let mut cards = Fake::default();
    let now = t0();
    let run = spent(&ws.0, &mut cards, now, 6.0);
    advance(&run, now, &mut cards).unwrap();
    let n = log_len(&run);
    // core answered it (an agent relaying), or no one said how
    for (k, via) in [(1, Some("core")), (2, None)] {
        cards.answer_last(Answer::Chose {
            answer: "go on".into(),
            via: via.map(String::from),
        });
        let did = advance(&run, now, &mut cards).unwrap();
        let id = format!("card-{}", k + 1);
        assert_eq!(did, [format!("filed card {id} for limits.budget_usd")]);
        assert!(
            cards.asked.last().unwrap().1.happened.starts_with(&format!(
                "Card card-{k} was answered via {}, not by a person: only a person's answer moves the run, so a person must answer this one.",
                via.unwrap_or("no way said")
            )),
            "{:?}",
            cards.asked.last()
        );
        let st = run.state().unwrap();
        assert_eq!(
            (st.at, st.card.as_deref()),
            (Position::Ask, Some(id.as_str()))
        );
        assert!(st.decisions.is_empty());
    }
    assert_eq!(log_len(&run), n + 2, "only the new cards were written");
    // a person's answer then moves it, and the decision says how
    cards.answer_last(by_hand("stop"));
    advance(&run, now, &mut cards).unwrap();
    let st = run.state().unwrap();
    assert_eq!(st.status(), "done");
    assert_eq!(
        (
            st.decisions[0].card.as_deref(),
            st.decisions[0].via.as_deref()
        ),
        (Some("card-3"), Some("shell"))
    );
}

#[test]
fn a_limits_card_is_filed_only_once_the_move_to_ask_is_written() {
    let ws = Ws::new("cardafter");
    let mut cards = Fake::default();
    let now = t0();
    let run = spent(&ws.0, &mut cards, now, 6.0);
    cards.log = Some(run.events_path());
    // the filing fails, as a crash right after the move would leave it:
    // the run is parked with no card, and nothing could have answered one
    cards.failing = 1;
    let did = advance(&run, now, &mut cards).unwrap();
    assert_eq!(did.len(), 2, "{did:?}");
    assert!(
        did[1].ends_with("could not file its card: cel decide is not there - filed next time"),
        "{did:?}"
    );
    let st = run.state().unwrap();
    assert_eq!((st.at, st.card.as_deref()), (Position::Ask, None));
    assert!(cards.asked.is_empty());
    // the next pass files it, once, and later passes file nothing
    assert_eq!(
        advance(&run, now, &mut cards).unwrap(),
        ["filed card card-1 for limits.budget_usd"]
    );
    cards.log = None;
    for _ in 0..3 {
        assert!(advance(&run, now, &mut cards).unwrap().is_empty());
    }
    assert_eq!(cards.asked.len(), 1);
    assert_eq!(run.state().unwrap().card.as_deref(), Some("card-1"));
}

#[test]
fn a_tick_skips_finished_runs_from_their_logs_end_and_stops_at_its_budget() {
    let ws = Ws::new("tick");
    let mut cards = Fake::default();
    let now = t0();
    // a finished run whose first line is broken: reading it whole fails,
    // so a tick that skips it never read it whole
    let done = spent(&ws.0, &mut cards, now, 6.0);
    advance(&done, now, &mut cards).unwrap();
    cards.answer_last(by_hand("stop"));
    advance(&done, now, &mut cards).unwrap();
    assert!(done.looks_done());
    let text = std::fs::read_to_string(done.events_path()).unwrap();
    let rest: Vec<&str> = text.lines().skip(1).collect();
    std::fs::write(
        done.events_path(),
        format!(
            "{}\n{}\n",
            json!({"seq": 1, "at": "2026-01-01T00:00:00+00:00", "by": "x", "event": "cost", "usd": 1}),
            rest.join("\n")
        ),
    )
    .unwrap();
    assert!(advance(&done, now, &mut cards).is_err());

    // three runs whose step has returned, each with a move to make
    let mut live = Vec::new();
    for _ in 0..3 {
        let r = new_run(&ws.0, &pipeline());
        work(
            &r,
            now,
            &[started("intake"), returned("intake", json!({"task": "x"}))],
        );
        live.push(r.id().to_string());
    }
    live.sort();

    // a clock 15s on at each look, a 20s budget: one run a tick, each
    // tick carrying on from the run after the last
    let mut t = now;
    let mut clock = || {
        t += 15;
        t
    };
    let mut passed = Vec::new();
    let mut hands = Started::default();
    for _ in 0..3 {
        let r = tick(
            &ws.0,
            Some("widget"),
            &mut cards,
            &mut hands,
            &mut clock,
            20,
        )
        .unwrap();
        assert_eq!(r.runs.len(), 1, "{r:?}");
        assert!(r.left > 0, "{r:?}");
        let (_, id, did) = &r.runs[0];
        // moved on, and the step it moved to started, in the same pass
        let did = did.as_ref().unwrap();
        assert_eq!(
            did[0],
            "moved intake > implement, the next step in the file"
        );
        assert!(did[1].starts_with("started implement (round 1)"), "{did:?}");
        passed.push(id.clone());
    }
    assert_eq!(hands.launched.len(), 3);
    let mut seen = passed.clone();
    seen.sort();
    assert_eq!(seen, live, "each run once, in turn");
    assert!(ws.0.join(".cel/runs/.tick-cursor.widget").is_file());

    // with time enough, a tick passes over every run, skips the finished
    // one without reading it whole, and leaves no note behind; each run's
    // step runs, and has handed nothing over yet
    let r = tick(
        &ws.0,
        Some("widget"),
        &mut cards,
        &mut hands,
        &mut || now,
        20,
    )
    .unwrap();
    assert_eq!((r.runs.len(), r.done, r.left), (3, 1, 0), "{r:?}");
    assert!(
        r.runs
            .iter()
            .all(|(_, _, d)| d.as_ref().unwrap().is_empty()),
        "{r:?}"
    );
    assert!(!ws.0.join(".cel/runs/.tick-cursor.widget").exists());
}

/// THE OWNER ENDS A RUN (docs/pipelines.md "Ending a run"), on a card that
/// asked him whether to: between steps it goes to done at once; a step
/// running is stopped on the next pass, as one past its timeout is, and the
/// run goes to done then. Its record names who ended it - the owner, how he
/// answered, on which card, and why he was asked - and only the engine
/// writes that, from a person's answer.
#[test]
fn the_owner_ends_a_run_wherever_it_is_and_its_record_names_him() {
    let ws = Ws::new("ended");
    let p = pipeline();
    let now = t0();
    let mut cards = Fake::default();
    let why = "the ff app asked to stop it over A2A (task t-1)";
    // between steps: intake has returned, implement has not started
    let run = new_run(&ws.0, &p);
    work(
        &run,
        now,
        &[started("intake"), returned("intake", json!({"task": "x"}))],
    );
    advance(&run, now, &mut cards).unwrap();
    let before = log_len(&run);
    let said = end(&run, now, "card-9", "shell", why).unwrap();
    assert_eq!(
        said,
        format!(
            "the owner ended widget run {} on card card-9: it is done",
            run.id()
        )
    );
    let st = run.state().unwrap();
    assert_eq!(st.at, Position::Done);
    assert_eq!(stopped_on(&st).as_deref(), Some("card-9"));
    let l = lines(&run, before + 1);
    assert_eq!(l.len(), 2, "{l:?}");
    assert_eq!(
        (
            &l[0]["event"],
            &l[0]["by"],
            &l[0]["card"],
            &l[0]["via"],
            &l[0]["note"]
        ),
        (
            &json!("stopped"),
            &json!("owner"),
            &json!("card-9"),
            &json!("shell"),
            &json!(why)
        )
    );
    assert_eq!(
        (&l[1]["event"], &l[1]["to"], &l[1]["from"], &l[1]["reason"]),
        (
            &json!("moved"),
            &json!("done"),
            &json!("implement"),
            &json!("the owner ended it on card card-9")
        )
    );
    // ended once: a second answer writes nothing, and no pass moves it again
    assert_eq!(
        end(&run, now, "card-10", "shell", why).unwrap(),
        format!("widget run {} is done already: nothing to end", run.id())
    );
    assert!(advance(&run, now, &mut cards).unwrap().is_empty());
    assert_eq!(log_len(&run), before + 2);

    // a step running: it is stopped on the steward's next pass, and only
    // then does the run go to done; no step starts after it
    let run = new_run(&ws.0, &p);
    work(&run, now, &[started("intake")]);
    assert_eq!(
        end(&run, now, "card-11", "shell", why).unwrap(),
        format!(
            "the owner ended widget run {} on card card-11: intake is running, and is stopped on the steward's next pass",
            run.id()
        )
    );
    let st = run.state().unwrap();
    assert_eq!(st.at, Position::Step(0));
    assert_eq!(st.status(), "running");
    assert!(matches!(
        run.append_at("steward", now, &started("implement")),
        Err(RunError::Refused(_))
    ));
    let mut hands = Started::default();
    pass(&run, now, &mut cards, &mut hands).unwrap();
    let st = run.state().unwrap();
    assert_eq!(st.at, Position::Done);
    assert_eq!(stopped_on(&st).as_deref(), Some("card-11"));
    assert!(
        st.steps[0]
            .reason
            .as_deref()
            .is_some_and(|r| r.starts_with("the owner ended the run on card card-11")),
        "{:?}",
        st.steps[0]
    );
    assert!(hands.launched.is_empty());

    // only the engine writes it, from a person's answer
    let run = new_run(&ws.0, &p);
    let stop = Event::Stopped {
        card: "card-12".into(),
        via: Some("shell".into()),
        note: None,
    };
    let e = run.append_at("owner", now, &stop).unwrap_err().to_string();
    assert!(
        e.contains("the owner's end of the run is the run engine's to write"),
        "{e}"
    );
    let e = end(&run, now, "card-12", "core", why)
        .unwrap_err()
        .to_string();
    assert!(e.contains("ending a run is a person's answer"), "{e}");
    let st = run.state().unwrap();
    assert!(st.stopped.is_none());
    assert_eq!(st.status(), "new");
}

/// THE OWNER'S END OF A HALTED RUN NAMES HIM TOO: on a card that asked him
/// whether to end it, a run halted over its record gets the same `stopped`
/// event as any run - by owner, the card, how he answered and why he was
/// asked - written after its good lines, the problem lines left as they
/// are; it then stays halted for good. Ended once: a second answer writes
/// nothing, and no answer but a person's ends it.
#[test]
fn the_owner_ending_a_halted_run_is_named_in_its_record() {
    let ws = Ws::new("ended-halted");
    let mut cards = Fake::default();
    let now = t0();
    let why = "the ff app asked to stop it over A2A (task t-1)";
    let halted = || {
        let run = new_run(&ws.0, &pipeline());
        let at = run.state().unwrap().updated_at;
        let mut f = std::fs::OpenOptions::new()
            .append(true)
            .open(run.events_path())
            .unwrap();
        std::io::Write::write_all(
            &mut f,
            format!(
                "{}\n",
                json!({"seq": 9, "at": at, "by": "x", "event": "cost", "usd": 1})
            )
            .as_bytes(),
        )
        .unwrap();
        run
    };
    let run = halted();
    advance(&run, now, &mut cards).unwrap();
    assert_eq!(run.state().unwrap().status(), "halted");
    let before = log_len(&run);
    assert_eq!(
        end(&run, now, "card-7", "shell", why).unwrap(),
        format!(
            "the owner ended widget run {} on card card-7: it was halted over its record, and stays halted for good",
            run.id()
        )
    );
    let l = lines(&run, before + 1);
    assert_eq!(l.len(), 1, "{l:?}");
    assert_eq!(
        (
            &l[0]["seq"],
            &l[0]["event"],
            &l[0]["by"],
            &l[0]["card"],
            &l[0]["via"],
            &l[0]["note"]
        ),
        (
            &json!(2),
            &json!("stopped"),
            &json!("owner"),
            &json!("card-7"),
            &json!("shell"),
            &json!(why)
        )
    );
    let st = run.state().unwrap();
    let s = st.stopped.as_ref().unwrap();
    assert_eq!((s.by.as_str(), s.card.as_str()), ("owner", "card-7"));
    assert!(st.halt.as_ref().is_some_and(|h| h.ended));
    assert_eq!(st.status(), "halted");
    // the problem line is kept as it was
    assert_eq!(st.problems.len(), 1, "{:?}", st.problems);
    // ended once
    assert_eq!(
        end(&run, now, "card-8", "shell", why).unwrap(),
        format!("widget run {} was ended already, on card card-7", run.id())
    );
    assert_eq!(log_len(&run), before + 1);
    assert!(advance(&run, now, &mut cards).unwrap().is_empty());
    // no answer but a person's ends one
    let run = halted();
    advance(&run, now, &mut cards).unwrap();
    let e = end(&run, now, "card-9", "core", why)
        .unwrap_err()
        .to_string();
    assert!(e.contains("ending a run is a person's answer"), "{e}");
    let st = run.state().unwrap();
    assert!(st.stopped.is_none());
    assert!(st.halt.as_ref().is_some_and(|h| !h.ended));
}

/// THE OWNER'S "END" ON A HALTED RUN'S OWN CARD NAMES HIM: the same
/// `stopped` event as any end - by owner, that card, how he answered and
/// why he was asked - written after the good lines; the run stays halted
/// for good. A second answer writes nothing; an answer not a person's ends
/// nothing (a new card says a person must answer).
#[test]
fn the_owners_end_on_a_halted_runs_own_card_is_named_in_its_record() {
    let ws = Ws::new("halt-card-end");
    let mut cards = Fake::default();
    let now = t0();
    let halted = || {
        let run = new_run(&ws.0, &pipeline());
        let at = run.state().unwrap().updated_at;
        let mut f = std::fs::OpenOptions::new()
            .append(true)
            .open(run.events_path())
            .unwrap();
        std::io::Write::write_all(
            &mut f,
            format!(
                "{}\n",
                json!({"seq": 9, "at": at, "by": "x", "event": "cost", "usd": 1})
            )
            .as_bytes(),
        )
        .unwrap();
        run
    };
    let run = halted();
    advance(&run, now, &mut cards).unwrap();
    let card = cards.asked.last().unwrap().0.clone();
    let before = log_len(&run);
    cards.answer_last(by_hand("end"));
    advance(&run, now, &mut cards).unwrap();
    let l = lines(&run, before + 1);
    assert_eq!(l.len(), 1, "{l:?}");
    assert_eq!(
        (
            &l[0]["seq"],
            &l[0]["event"],
            &l[0]["by"],
            &l[0]["card"],
            &l[0]["via"]
        ),
        (
            &json!(2),
            &json!("stopped"),
            &json!("owner"),
            &json!(card),
            &json!("shell")
        )
    );
    assert!(l[0]["note"]
        .as_str()
        .is_some_and(|n| n.starts_with("its record has 1 problem")));
    let st = run.state().unwrap();
    assert_eq!(st.status(), "halted");
    assert!(st.halt.as_ref().is_some_and(|h| h.ended));
    assert_eq!(
        st.stopped.as_ref().map(|s| s.card.as_str()),
        Some(card.as_str())
    );
    // a second answer writes nothing
    for _ in 0..2 {
        assert!(advance(&run, now, &mut cards).unwrap().is_empty());
    }
    assert_eq!(log_len(&run), before + 1);
    // an answer through core ends nothing
    let run = halted();
    advance(&run, now, &mut cards).unwrap();
    let asked = cards.asked.len();
    cards.answer_last(Answer::Chose {
        answer: "end".into(),
        via: Some("core".into()),
    });
    advance(&run, now, &mut cards).unwrap();
    assert_eq!(cards.asked.len(), asked + 1);
    let st = run.state().unwrap();
    assert!(st.stopped.is_none());
    assert!(st.halt.as_ref().is_some_and(|h| !h.ended));
}

/// The owner stops a run that waits on its card (past its budget, at ask):
/// the stop closes that card, so an answer on it afterwards is not left to do
/// nothing, and the card is not left open in his Needs you.
#[test]
fn a_dashboard_stop_at_ask_withdraws_the_card_the_run_waits_on() {
    let ws = Ws::new("stop-ask");
    let mut cards = Fake::default();
    let now = t0();
    let run = spent(&ws.0, &mut cards, now, 6.0);
    advance(&run, now, &mut cards).unwrap();
    let card = cards.asked.last().unwrap().0.clone();
    assert_eq!(run.state().unwrap().card.as_deref(), Some(card.as_str()));

    let said = owners_stop(&run, now, None, &mut cards).unwrap();
    assert!(
        said.ends_with(&format!("; card {card} is closed")),
        "{said}"
    );
    assert_eq!(
        cards.withdrawn,
        [(
            card.clone(),
            "widget-orch".to_string(),
            "the owner stopped the run from the dashboard".to_string()
        )]
    );
    assert_eq!(run.state().unwrap().status(), "done");
}
