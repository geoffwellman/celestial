//! `cel a2a start-runs` (docs/a2a.md "A task for a product is a run"): a
//! peer has one unfinished task per product, so its asks never add up to
//! more than one run's budget; a task canceled while its run is being
//! started never gets one, and a run made for a task canceled before its
//! link is the owner's to hear of, on a card; a run that names the task is
//! never started twice, even when its record cannot be read; one pass at a
//! time.

use std::cell::{Cell, RefCell};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard};

use cel_a2a::runs::{self, NOT_TAKEN};
use cel_a2a::store::{self, Task};
use cel_pipeline::engine::CardAsk;
use cel_pipeline::start::{start, Ask, NotStarted};
use cel_pipeline::{A2aTask, Run, A2A};
use serde_json::{json, Value};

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
    start(
        ws,
        &Ask {
            product: "widget",
            products: &products,
            pipeline: Ok(Some(&doc)),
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

fn no_card(_: &Path, c: &CardAsk) -> Result<String, String> {
    panic!("no card is filed here: {c:?}")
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
        &no_card,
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
        &no_card,
    )
    .unwrap();
    assert_eq!(runs_in(&f.ws), 0, "{said:?}");
    let t = load(&t.id);
    assert_eq!(t.state, store::CANCELED);
    assert!(t.run.is_none());
}

#[test]
fn a_run_made_for_a_task_canceled_before_its_link_is_told_to_the_owner_on_a_card() {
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
    let ws = f.ws.clone();
    let cards = RefCell::new(Vec::new());
    let pass = || {
        runs::start_runs(
            &|_| Ok(Some(ws.clone())),
            &|_, _, _| panic!("a run was started for a canceled task"),
            &|w, c| {
                assert_eq!(w, ws.as_path());
                cards.borrow_mut().push(c.clone());
                Ok("D-1".into())
            },
        )
        .unwrap()
    };
    let said = pass();
    let cards = cards.take();
    assert_eq!(cards.len(), 1, "{said:?}");
    let name = format!("widget run {}", run.id());
    assert!(cards[0].title.contains(&name), "{:?}", cards[0]);
    assert!(cards[0].happened.contains(&t.id), "{:?}", cards[0]);
    assert_eq!(cards[0].asker, "widget-orch");
    assert!(
        said[0].contains("the owner is told on card D-1"),
        "{said:?}"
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
    assert!(pass().is_empty());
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
        &no_card,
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
        &no_card,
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
        &no_card,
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
