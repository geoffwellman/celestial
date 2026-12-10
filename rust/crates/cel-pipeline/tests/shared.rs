//! The box's shared agents file (docs/shared-agents.md), on its JSON form
//! (the YAML path is tests/pipeline.test.sh): the owner's declaration of a
//! reviewer and a QA agent is read with every default filled in, and each
//! refusal names its field and says why.

use cel_pipeline::shared::{check, SharedAgent, SharedKind};
use serde_json::{json, Value};

fn packs() -> Vec<String> {
    ["browser", "exploratory", "mobile-device"]
        .map(String::from)
        .to_vec()
}

/// The declaration docs/shared-agents.md shows.
fn the_box() -> Value {
    json!({
        "version": 1,
        "agents": [
            {"name": "reviewer", "kind": "reviewer",
             "about": "Reviews a run's PR at its exact head, for any product.", "concurrency": 1},
            {"name": "qa", "kind": "qa", "focus": "browser",
             "about": "Uses the change at its head in a browser and checks each criterion."}
        ]
    })
}

/// The one problem at `field`, whose reason says each of `says`.
fn refused(doc: &Value, field: &str, says: &[&str]) {
    let ps = check(doc, &packs()).expect_err("the file should have been refused");
    let at: Vec<_> = ps.iter().filter(|p| p.field == field).collect();
    assert!(!at.is_empty(), "no problem at {field}; got {ps:#?}");
    for s in says {
        assert!(
            at.iter().any(|p| p.reason.contains(s)),
            "no problem at {field} says {s:?}; got {at:#?}"
        );
    }
}

#[test]
fn the_box_declares_a_reviewer_and_a_qa_agent_with_defaults_filled_in() {
    let agents = check(&the_box(), &packs()).unwrap_or_else(|e| panic!("{e:#?}"));
    assert_eq!(
        agents,
        [
            SharedAgent {
                name: "reviewer".into(),
                kind: SharedKind::Reviewer,
                focus: None,
                about: Some("Reviews a run's PR at its exact head, for any product.".into()),
                concurrency: 1,
            },
            SharedAgent {
                name: "qa".into(),
                kind: SharedKind::Qa,
                focus: Some("browser".into()),
                about: Some(
                    "Uses the change at its head in a browser and checks each criterion.".into()
                ),
                concurrency: 1,
            },
        ]
    );
    assert_eq!(
        agents[1].to_json(),
        json!({"name": "qa", "kind": "qa", "focus": "browser",
               "about": "Uses the change at its head in a browser and checks each criterion.", "concurrency": 1})
    );
    // a box with no shared agents is a valid file too
    assert_eq!(
        check(&json!({"version": 1, "agents": []}), &packs()),
        Ok(Vec::new())
    );
}

#[test]
fn each_problem_with_the_box_file_names_its_field_and_says_why() {
    assert!(check(&Value::Null, &packs()).unwrap_err()[0]
        .reason
        .starts_with("is empty"));
    assert!(check(&json!([1]), &packs()).unwrap_err()[0]
        .reason
        .contains("holds a list"));
    let mut d = the_box();
    d.as_object_mut().unwrap().remove("version");
    refused(&d, "version", &["missing: this cel reads version 1"]);
    refused(&json!({"version": 1}), "agents", &["missing"]);
    refused(
        &json!({"version": 1, "agents": {"reviewer": {}}}),
        "agents",
        &["must be a list of shared agents"],
    );
    let mut d = the_box();
    d["agent"] = json!([]);
    refused(
        &d,
        "agent",
        &["unknown key \"agent\"", "did you mean agents?"],
    );

    let mut d = the_box();
    d["agents"][0]["model"] = json!("opus");
    refused(
        &d,
        "agents.reviewer.model",
        &[
            "unknown key \"model\"",
            "name, kind, focus, about, concurrency",
        ],
    );
    let mut d = the_box();
    d["agents"][0]["kind"] = json!("lead");
    refused(
        &d,
        "agents.reviewer.kind",
        &["\"lead\" is not a shared agent's kind: reviewer or qa"],
    );
    let mut d = the_box();
    d["agents"][1].as_object_mut().unwrap().remove("kind");
    refused(&d, "agents.qa.kind", &["missing: reviewer", "or qa"]);

    // a QA agent has one focus pack; a reviewer none
    let mut d = the_box();
    d["agents"][1].as_object_mut().unwrap().remove("focus");
    refused(
        &d,
        "agents.qa.focus",
        &["missing", "browser, exploratory, mobile-device"],
    );
    let mut d = the_box();
    d["agents"][1]["focus"] = json!("tablet");
    refused(
        &d,
        "agents.qa.focus",
        &["\"tablet\" is not a QA focus pack", "mobile-device"],
    );
    let mut d = the_box();
    d["agents"][0]["focus"] = json!("browser");
    refused(&d, "agents.reviewer.focus", &["a reviewer takes no focus"]);

    // a name a step's owner can name, once
    let mut d = the_box();
    d["agents"][1]["name"] = json!("reviewer");
    refused(
        &d,
        "agents[1].name",
        &["\"reviewer\" is the name of another shared agent too"],
    );
    let mut d = the_box();
    d["agents"][0]["name"] = json!("a-reviewer-for-every-product");
    refused(
        &d,
        "agents[0].name",
        &["is not a name", "at most 20 characters"],
    );
    let mut d = the_box();
    d["agents"][0]["name"] = json!("Reviewer");
    refused(&d, "agents[0].name", &["\"Reviewer\" is not a name"]);
    let mut d = the_box();
    d["agents"][0].as_object_mut().unwrap().remove("name");
    refused(
        &d,
        "agents[0].name",
        &["missing: every shared agent has a name"],
    );

    // one to four jobs at once
    let mut d = the_box();
    d["agents"][0]["concurrency"] = json!(5);
    refused(
        &d,
        "agents.reviewer.concurrency",
        &["5 is more than 4, the most jobs one shared agent runs at once"],
    );
    let mut d = the_box();
    d["agents"][0]["concurrency"] = json!(0);
    refused(
        &d,
        "agents.reviewer.concurrency",
        &["a whole number from 1"],
    );
}
