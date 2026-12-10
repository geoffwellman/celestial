//! `cel a2a start-runs` (docs/a2a.md "A task for a product is a run"): a
//! peer has one unfinished task per product, so its asks never add up to
//! more than one run's budget; a task canceled while its run is being
//! started never gets one, and a run made for a task canceled before its
//! link is the owner's to end or keep, on a card; a run that names the
//! task is never started twice, even when its record cannot be read; one
//! pass at a time. A peer's cancel of a task that is a run asks the owner
//! on one card, and only a person's answer on it ends the run or keeps it,
//! the peer told which.

use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::{Mutex, MutexGuard};

use cel_a2a::runs::{self, END_IT, KEEP_IT, NOT_TAKEN};
use cel_a2a::store::{self, Task};
use cel_pipeline::engine::{Answer, CardAsk, Cards};
use cel_pipeline::shared::Declared;
use cel_pipeline::start::{start, Ask, NotStarted};
use cel_pipeline::{A2aTask, Event, Position, Run, A2A};
use serde_json::{json, Map, Value};

/// The store is the process's (XDG_DATA_HOME): one test at a time.
static STORE: Mutex<()> = Mutex::new(());

struct Fixture {
    dir: PathBuf,
    ws: PathBuf,
    _one: MutexGuard<'static, ()>,
}

impl Fixture {
    fn new(name: &str) -> Fixture {
        let one = STORE
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let dir = std::env::temp_dir().join(format!("cel-a2a-start-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let ws = dir.join("ws");
        std::fs::create_dir_all(&ws).unwrap();
        std::env::set_var("XDG_DATA_HOME", dir.join("data"));
        Fixture { dir, ws, _one: one }
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn pipeline() -> Value {
    json!({
        "pipeline": "widget", "version": 1, "start": ["owner", "a2a"],
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [{"id": "build", "kind": "script", "run": "true", "takes": {"request": "text"}}]
    })
}

/// A recorded task of `peer` for widget, waiting for its run; `at` orders
/// it among the others.
fn task(id: &str, peer: &str, at: &str) -> Task {
    let mut t = Task::new(id, &format!("ctx-{id}"), peer, "handoff");
    t.product = "widget".into();
    t.workspace = "demo".into();
    t.created = at.into();
    t.add_user_message(
        json!({"role": "ROLE_USER", "messageId": format!("m-{id}"), "parts": [{"text": "Add a widget"}]}),
    );
    t.set_status(store::SUBMITTED, "");
    store::save_task(&t).unwrap();
    t
}

/// The steward's start, from widget's pipeline as the owner saved it.
fn start_widget(ws: &Path, t: &Task, a: &A2aTask) -> Result<Run, NotStarted> {
    let doc = pipeline();
    let products = ["widget".to_string()];
    let none = Declared {
        file: "/box/cel/shared/agents.yaml".into(),
        agents: Ok(Vec::new()),
    };
    start(
        ws,
        &Ask {
            product: "widget",
            products: &products,
            pipeline: Ok(Some(&doc)),
            shared: &none,
            start: A2A,
            request: &runs::brief(t),
            a2a: Some(a),
            by: "steward",
        },
    )
}

fn load(id: &str) -> Task {
    store::load_task(id).unwrap().unwrap()
}

fn runs_in(ws: &Path) -> usize {
    Run::all(ws, Some("widget")).unwrap().len()
}

fn no_cards(_: &Path) -> Box<dyn Cards> {
    panic!("no card is filed here")
}

/// A fixed clock: a minute after now, so no time written goes back before
/// a run's creation.
fn t0() -> i64 {
    cel_format::time::epoch_secs() + 60
}

/// `cel decide`, faked, behind every workspace's filer: each card filed
/// (its id, the workspace, the card), and the answers given. As `cel decide
/// ask` does, asking again under a title of the same asker still open is
/// that same card: its id, nothing new filed. `break_save`, when set, is a
/// task whose next save fails: filing makes its write's way blocked.
#[derive(Default)]
struct Book {
    asked: Vec<(String, PathBuf, CardAsk)>,
    answers: HashMap<String, Answer>,
    break_save: Option<String>,
}

struct Decide(Rc<RefCell<Book>>, PathBuf);

impl Cards for Decide {
    fn ask(&mut self, c: &CardAsk) -> Result<String, String> {
        let mut b = self.0.borrow_mut();
        if let Some(t) = b.break_save.take() {
            let tmp = store::tasks_dir().join(format!("{t}.tmp.{}", std::process::id()));
            std::fs::create_dir_all(tmp).unwrap();
        }
        let open = b.asked.iter().find(|(id, _, a)| {
            a.title == c.title && a.asker == c.asker && !b.answers.contains_key(id)
        });
        if let Some((id, _, _)) = open {
            return Ok(id.clone());
        }
        let id = format!("D-{}", b.asked.len() + 1);
        b.asked.push((id.clone(), self.1.clone(), c.clone()));
        Ok(id)
    }
    fn answer(&mut self, id: &str) -> Result<Answer, String> {
        Ok(self
            .0
            .borrow()
            .answers
            .get(id)
            .cloned()
            .unwrap_or(Answer::Open))
    }
    fn tell(&mut self, _to: &str, _text: &str) -> Result<(), String> {
        Ok(())
    }
}

impl Book {
    /// The last card filed, answered `answer` `via` a way (a person's:
    /// shell; core's: not).
    fn answer_last(&mut self, answer: &str, via: &str) {
        let id = self.asked.last().unwrap().0.clone();
        self.answers.insert(
            id,
            Answer::Chose {
                answer: answer.into(),
                via: Some(via.into()),
            },
        );
    }
}

/// A start-runs pass in `ws`, its cards filed in `book`.
fn pass(ws: &Path, book: &Rc<RefCell<Book>>) -> Vec<String> {
    let w = ws.to_path_buf();
    runs::start_runs(
        &|_| Ok(Some(w.clone())),
        &|_, _, _| panic!("no run is started here"),
        &mut |at| Box::new(Decide(book.clone(), at.to_path_buf())),
        t0(),
    )
    .unwrap()
}

#[test]
fn a_peer_has_one_unfinished_task_per_product_and_start_runs_starts_only_its_first() {
    let f = Fixture::new("one");
    let a = task(
        "a0000000-0000-4000-8000-000000000001",
        "ff",
        "2026-12-01T00:00:01Z",
    );
    let b = task(
        "b0000000-0000-4000-8000-000000000002",
        "ff",
        "2026-12-01T00:00:02Z",
    );
    let c = task(
        "c0000000-0000-4000-8000-000000000003",
        "hb",
        "2026-12-01T00:00:03Z",
    );
    let ws = f.ws.clone();
    let started = Cell::new(0);
    let said = runs::start_runs(
        &|_| Ok(Some(ws.clone())),
        &|w, t, x| {
            started.set(started.get() + 1);
            start_widget(w, t, x)
        },
        &mut no_cards,
        t0(),
    )
    .unwrap();
    // ff's first and hb's own start; ff's second is refused, saying which
    // of its tasks runs
    assert_eq!(started.get(), 2, "{said:?}");
    assert_eq!(runs_in(&f.ws), 2);
    assert!(load(&a.id).run.is_some());
    assert!(load(&c.id).run.is_some());
    let b = load(&b.id);
    assert_eq!(b.state, store::FAILED);
    assert!(b.run.is_none());
    assert_eq!(
        b.status_text,
        format!(
            "Its run was not started: you already have a task running for this product (task {}): send more to that task, or wait until it ends.",
            a.id
        )
    );
    // a further ask of ff's for widget is refused while its first runs
    // (SendMessage asks this of a task not recorded yet); another product's
    // is not, nor another peer's
    let mut next = Task::new(
        "d0000000-0000-4000-8000-000000000004",
        "ctx-d",
        "ff",
        "handoff",
    );
    next.product = "widget".into();
    assert_eq!(
        runs::open_sibling(&next, true).map(|o| o.id),
        Some(a.id.clone())
    );
    next.product = "gadget".into();
    assert!(runs::open_sibling(&next, true).is_none());
    next.product = "widget".into();
    next.peer = "zz".into();
    assert!(runs::open_sibling(&next, true).is_none());
}

#[test]
fn a_task_canceled_while_its_run_is_being_started_gets_no_run() {
    let f = Fixture::new("cancel");
    let t = task(
        "a0000000-0000-4000-8000-000000000011",
        "ff",
        "2026-12-01T00:00:01Z",
    );
    let ws = f.ws.clone();
    // the peer cancels it after the pass read the tasks, before its run is
    // made
    let ws_of = |_: &str| {
        store::update(&t.id, |x| {
            x.set_status(store::CANCELED, "Canceled by ff.");
            Ok(())
        })
        .unwrap();
        Ok(Some(ws.clone()))
    };
    let said = runs::start_runs(
        &ws_of,
        &|_, _, _| panic!("a run was started for a canceled task"),
        &mut no_cards,
        t0(),
    )
    .unwrap();
    assert_eq!(runs_in(&f.ws), 0, "{said:?}");
    let t = load(&t.id);
    assert_eq!(t.state, store::CANCELED);
    assert!(t.run.is_none());
}

#[test]
fn a_run_made_for_a_task_canceled_before_its_link_is_the_owners_to_end_on_a_card() {
    let f = Fixture::new("orphan");
    let t = task(
        "a0000000-0000-4000-8000-000000000021",
        "ff",
        "2026-12-01T00:00:01Z",
    );
    // a pass made the run and stopped before linking it; the peer canceled
    // the task meanwhile
    let run = start_widget(&f.ws, &t, &runs::a2a_of(&t)).unwrap();
    store::update(&t.id, |x| {
        x.set_status(store::CANCELED, "Canceled by ff.");
        Ok(())
    })
    .unwrap();
    let book = Rc::new(RefCell::new(Book::default()));
    let said = pass(&f.ws, &book);
    let name = format!("widget run {}", run.id());
    {
        let b = book.borrow();
        assert_eq!(b.asked.len(), 1, "{said:?}");
        let (id, w, c) = &b.asked[0];
        assert_eq!((id.as_str(), w), ("D-1", &f.ws));
        assert!(c.title.contains(&name), "{c:?}");
        assert!(c.happened.contains(&t.id), "{c:?}");
        assert_eq!(c.asker, "widget-orch");
        let options: Vec<&str> = c.options.iter().map(|(n, _)| n.as_str()).collect();
        assert_eq!(options, [END_IT, KEEP_IT]);
    }
    assert_eq!(
        said,
        [format!(
            "task {} (from the ff app) was canceled, but {name} was made for it: the owner is asked on card D-1 whether to end it",
            t.id
        )]
    );
    let x = load(&t.id);
    assert_eq!(x.state, store::CANCELED);
    assert_eq!(x.run.as_ref().map(|l| l.id.as_str()), Some(run.id()));
    let audit = std::fs::read_to_string(store::audit_path()).unwrap();
    assert!(
        audit.lines().any(|l| {
            let v: Value = serde_json::from_str(l).unwrap();
            v["decision"] == "orphan" && v["run"] == run.id() && v["card"] == "D-1"
        }),
        "{audit}"
    );
    // told once
    assert!(pass(&f.ws, &book).is_empty());
    assert_eq!(book.borrow().asked.len(), 1);
    // an agent's answer (through core) ends nothing: the card is filed again
    book.borrow_mut().answer_last(END_IT, "core");
    let said = pass(&f.ws, &book);
    assert_eq!(book.borrow().asked.len(), 2, "{said:?}");
    assert!(
        book.borrow().asked[1]
            .2
            .happened
            .starts_with("Card D-1 was answered via core, not by a person"),
        "{said:?}"
    );
    assert!(run.state().unwrap().stopped.is_none());
    // the owner's "end it", from his shell, really ends it: the run's
    // record names him, the card, and why he was asked
    book.borrow_mut().answer_last(END_IT, "shell");
    let said = pass(&f.ws, &book);
    assert_eq!(
        said,
        [format!(
            "task {} (from the ff app): the owner ended {name} on card D-2: it is done",
            t.id
        )]
    );
    let st = run.state().unwrap();
    assert_eq!(st.at, Position::Done);
    let s = st.stopped.unwrap();
    assert_eq!(
        (s.by.as_str(), s.card.as_str(), s.via.as_deref()),
        ("owner", "D-2", Some("shell"))
    );
    assert_eq!(
        s.note.as_deref(),
        Some(
            format!(
                "the ff app canceled its task {} before the run was linked to it",
                t.id
            )
            .as_str()
        )
    );
    assert!(pass(&f.ws, &book).is_empty());
    assert_eq!(book.borrow().asked.len(), 2);
}

/// build (an agent) > approve (the owner's decision).
fn two_steps() -> Value {
    json!({
        "pipeline": "widget", "version": 1, "start": ["owner", "a2a"],
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "build", "kind": "agent", "lifespan": "one-time", "unmatched": "ask",
             "takes": {"request": "text"}, "returns": {"summary": "text"}},
            {"id": "approve", "kind": "decision", "decision": "owner",
             "card": {"choice": "Ship it?",
                      "options": [{"name": "ship", "effect": "The run ends as done."},
                                  {"name": "hold", "effect": "The run is parked with widget-orch."}]}}
        ]
    })
}

/// Task `id` of ff, its run of [`two_steps`] linked and at build, which has
/// handed over: the task WORKING.
fn working(ws: &Path, id: &str) -> (Task, Run) {
    let t = task(id, "ff", "2026-12-01T00:00:01Z");
    let doc = two_steps();
    let products = ["widget".to_string()];
    let none = Declared {
        file: "/box/cel/shared/agents.yaml".into(),
        agents: Ok(Vec::new()),
    };
    let run = start(
        ws,
        &Ask {
            product: "widget",
            products: &products,
            pipeline: Ok(Some(&doc)),
            shared: &none,
            start: A2A,
            request: &runs::brief(&t),
            a2a: Some(&runs::a2a_of(&t)),
            by: "steward",
        },
    )
    .unwrap();
    let mut h = Map::new();
    h.insert("summary".into(), json!("Adds the widget"));
    for ev in [
        Event::Started {
            step: "build".into(),
            image: None,
        },
        Event::Returned {
            step: "build".into(),
            handover: h,
        },
    ] {
        run.append_at("steward", t0(), &ev).unwrap();
    }
    let (_, t) = store::update(&t.id, |x| {
        runs::link(x, ws, &run);
        Ok(())
    })
    .unwrap();
    assert_eq!(t.state, store::WORKING);
    (t, run)
}

/// The peer's CancelTask: asked under the store's lock, as the listener
/// does. True when the owner is asked now.
fn cancel(id: &str) -> bool {
    store::update(id, |x| Ok(runs::ask_to_stop(x))).unwrap().0
}

/// What GetTask says of task `id`: its state and status message.
fn get(id: &str) -> (String, String) {
    let t = runs::observed(id).unwrap().unwrap();
    (t.state, t.status_text)
}

/// The stream's status events, state and message, in order.
fn stream(id: &str) -> Vec<(String, String)> {
    runs::observed(id)
        .unwrap()
        .unwrap()
        .events
        .iter()
        .filter_map(|e| e.get("statusUpdate"))
        .map(|s| {
            (
                s["status"]["state"].as_str().unwrap_or("").to_string(),
                s.pointer("/status/message/parts/0/text")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string(),
            )
        })
        .collect()
}

#[test]
fn a_peers_cancel_of_a_run_asks_the_owner_on_one_card_and_only_his_end_stops_it() {
    let f = Fixture::new("stop");
    let id = "a0000000-0000-4000-8000-000000000051";
    let (t, run) = working(&f.ws, id);
    let name = format!("widget run {}", run.id());
    let book = Rc::new(RefCell::new(Book::default()));
    // the cancel asks the owner, once: a repeated cancel asks nothing more
    assert!(cancel(id));
    assert!(!cancel(id));
    let (state, text) = get(id);
    assert_eq!(state, store::WORKING);
    assert!(
        text.ends_with(&format!(
            "You asked to stop {name}: the owner is being asked on a decision card, and it goes on until he answers."
        )),
        "{text}"
    );
    // the steward files one card naming the peer and the run
    let said = pass(&f.ws, &book);
    assert_eq!(
        said,
        [format!(
            "task {id} (from the ff app) asks to stop {name}: the owner is asked on card D-1 whether to end it"
        )]
    );
    {
        let b = book.borrow();
        let c = &b.asked[0].2;
        assert_eq!(c.title, format!("The ff app asks to stop {name}"));
        assert!(c.happened.contains(&t.id), "{c:?}");
        assert_eq!(c.choice, format!("End {name}, or keep it running?"));
        assert_eq!(c.asker, "widget-orch");
    }
    assert!(get(id).1.ends_with(&format!(
        "You asked to stop {name}: the owner is asked on his decision card D-1, and it goes on until he answers."
    )));
    // a cancel again, and passes while he has not answered: no second card,
    // and the run goes on
    assert!(!cancel(id));
    assert!(pass(&f.ws, &book).is_empty());
    assert!(pass(&f.ws, &book).is_empty());
    assert_eq!(book.borrow().asked.len(), 1);
    assert!(run.state().unwrap().stopped.is_none());
    // an agent cannot answer it: one through core ends nothing, and a new
    // card says a person must answer
    book.borrow_mut().answer_last(END_IT, "core");
    pass(&f.ws, &book);
    assert_eq!(book.borrow().asked.len(), 2);
    let st = run.state().unwrap();
    assert!(st.stopped.is_none());
    assert_eq!(st.at, Position::Step(0));
    assert_eq!(get(id).0, store::WORKING);
    // the owner's "end it" ends the run; GetTask and the stream say CANCELED
    book.borrow_mut().answer_last(END_IT, "shell");
    let said = pass(&f.ws, &book);
    assert_eq!(
        said,
        [format!(
            "task {id} (from the ff app): the owner ended {name} on card D-2: it is done"
        )]
    );
    let st = run.state().unwrap();
    assert_eq!(st.at, Position::Done);
    let s = st.stopped.unwrap();
    assert_eq!((s.by.as_str(), s.card.as_str()), ("owner", "D-2"));
    assert_eq!(
        s.note.as_deref(),
        Some(format!("the ff app asked over A2A to stop it (task {id})").as_str())
    );
    let done = (
        store::CANCELED.to_string(),
        format!("The owner stopped {name} on his decision card D-2."),
    );
    assert_eq!(get(id), done);
    assert_eq!(stream(id).last(), Some(&done));
    // and stays so: nothing more is filed
    assert!(pass(&f.ws, &book).is_empty());
    assert_eq!(book.borrow().asked.len(), 2);
}

#[test]
fn the_owner_keeps_a_run_a_peer_asked_to_stop_and_the_peer_is_told() {
    let f = Fixture::new("keep");
    let id = "a0000000-0000-4000-8000-000000000061";
    let (_, run) = working(&f.ws, id);
    let name = format!("widget run {}", run.id());
    let book = Rc::new(RefCell::new(Book::default()));
    assert!(cancel(id));
    pass(&f.ws, &book);
    book.borrow_mut().answer_last(KEEP_IT, "shell");
    let said = pass(&f.ws, &book);
    assert_eq!(
        said,
        [format!(
            "task {id} (from the ff app): the owner keeps {name} running (card D-1)"
        )]
    );
    let kept = format!("You asked to stop {name}: the owner kept it running.");
    let (state, text) = get(id);
    assert_eq!(state, store::WORKING);
    assert!(text.ends_with(&kept), "{text}");
    assert!(stream(id).last().unwrap().1.ends_with(&kept));
    let st = run.state().unwrap();
    assert!(st.stopped.is_none());
    assert_ne!(st.at, Position::Done);
    // asking again files no second card: he has answered
    assert!(!cancel(id));
    assert!(pass(&f.ws, &book).is_empty());
    assert_eq!(book.borrow().asked.len(), 1);
    assert!(get(id).1.ends_with(&kept));
}

#[test]
fn a_run_that_names_the_task_is_never_started_again_even_when_its_record_cannot_be_read() {
    let f = Fixture::new("unreadable");
    let t = task(
        "a0000000-0000-4000-8000-000000000031",
        "ff",
        "2026-12-01T00:00:01Z",
    );
    let run = start_widget(&f.ws, &t, &runs::a2a_of(&t)).unwrap();
    // its record no longer reads as a run; its first line still names the
    // task
    let path = run.events_path();
    let mut first: Value = serde_json::from_str(
        std::fs::read_to_string(&path)
            .unwrap()
            .lines()
            .next()
            .unwrap(),
    )
    .unwrap();
    first["pipeline"] = json!("not a pipeline");
    std::fs::write(&path, format!("{first}\n")).unwrap();
    assert!(run.state().is_err());
    let ws = f.ws.clone();
    runs::start_runs(
        &|_| Ok(Some(ws.clone())),
        &|_, _, _| panic!("a second run was started for the task"),
        &mut no_cards,
        t0(),
    )
    .unwrap();
    assert_eq!(runs_in(&f.ws), 1);
    assert_eq!(
        load(&t.id).run.as_ref().map(|l| l.id.as_str()),
        Some(run.id())
    );
}

#[test]
fn one_start_runs_pass_at_a_time_and_a_refused_task_tells_the_peer_no_more() {
    let f = Fixture::new("pass");
    let t = task(
        "a0000000-0000-4000-8000-000000000041",
        "ff",
        "2026-12-01T00:00:01Z",
    );
    let held = store::start_runs_lock().unwrap().expect("the lock is free");
    let said = runs::start_runs(
        &|_| panic!("a second pass read the tasks"),
        &|_, _, _| panic!("a second pass started a run"),
        &mut no_cards,
        t0(),
    )
    .unwrap();
    assert_eq!(
        said,
        ["another start-runs pass is running - this one starts nothing"]
    );
    drop(held);
    // a refusal: the owner hears why, the peer only that it is not taken
    let why = format!(
        "widget's pipeline file {}/.cel/pipelines/widget.yaml is not valid",
        f.ws.display()
    );
    let said = runs::start_runs(
        &|_| Ok(Some(f.ws.clone())),
        &|_, _, _| Err(NotStarted::Refused(why.clone())),
        &mut no_cards,
        t0(),
    )
    .unwrap();
    assert!(said[0].contains(&why), "{said:?}");
    let x = load(&t.id);
    assert_eq!(
        (x.state.as_str(), x.status_text.as_str()),
        (store::FAILED, NOT_TAKEN)
    );
    let task_file =
        std::fs::read_to_string(store::tasks_dir().join(format!("{}.json", t.id))).unwrap();
    assert!(
        !task_file.contains(&f.ws.display().to_string()),
        "{task_file}"
    );
    let audit = std::fs::read_to_string(store::audit_path()).unwrap();
    assert!(audit.contains("is not valid"), "{audit}");
}

/// A card filed whose id could not be kept on the task (its save failed) is
/// not filed twice: the next pass asks under the same title, still open, and
/// keeps that card's id.
#[test]
fn a_stop_card_filed_but_not_kept_is_not_filed_a_second_time() {
    let f = Fixture::new("refile");
    let id = "a0000000-0000-4000-8000-000000000071";
    let (_, run) = working(&f.ws, id);
    let book = Rc::new(RefCell::new(Book::default()));
    assert!(cancel(id));
    book.borrow_mut().break_save = Some(id.to_string());
    let said = pass(&f.ws, &book);
    assert!(
        said.iter().any(|l| l.contains("cannot write task")),
        "{said:?}"
    );
    assert_eq!(book.borrow().asked.len(), 1);
    assert_eq!(load(id).stop.unwrap().card, "");
    std::fs::remove_dir(store::tasks_dir().join(format!("{id}.tmp.{}", std::process::id())))
        .unwrap();
    let said = pass(&f.ws, &book);
    assert_eq!(
        said,
        [format!(
            "task {id} (from the ff app) asks to stop widget run {}: the owner is asked on card D-1 whether to end it",
            run.id()
        )]
    );
    assert_eq!(book.borrow().asked.len(), 1);
    assert_eq!(load(id).stop.unwrap().card, "D-1");
}
