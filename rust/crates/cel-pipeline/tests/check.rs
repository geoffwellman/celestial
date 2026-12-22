//! The pipeline file's rules, on its JSON form (the YAML path is
//! tests/pipeline.test.sh): a complete pipeline passes, and each refusal
//! names its field and says why.

use cel_pipeline::shared::{Declared, SharedAgent, SharedKind};
use cel_pipeline::{
    check, check_declared, Decision, JobRole, Kind, Lifespan, Problem, RunsOn, Target,
};
use serde_json::{json, Value};

/// A complete pipeline: intake, implement (sandbox), review (a recurring
/// job), QA (only for UI paths), the risk checkpoint and land.
fn base() -> Value {
    json!({
        "pipeline": "widget",
        "version": 1,
        "start": ["owner", "a2a"],
        "output": ["pr", "merged_sha"],
        "limits": {"budget_usd": 6, "active_time": "3h", "back_edges": 3},
        "steps": [
            {"id": "intake", "kind": "agent", "lifespan": "long-lived", "owner": "product-agent",
             "takes": {"request": "text"},
             "returns": {"task": "text", "acceptance_criteria": "criterion[]", "owned_files": "glob[]", "base_ref": "ref"},
             "unmatched": "ask"},
            {"id": "implement", "kind": "agent", "lifespan": "one-time", "profile": "sonnet55-pi-gateway",
             "runs_on": {"sandbox": "daytona", "image": "code"},
             "env": {"CARGO_BUILD_JOBS": "4"},
             "budget_usd": 2.5, "max_rounds": 3,
             "takes": {"task": "text", "acceptance_criteria": "criterion[]", "owned_files": "glob[]", "base_ref": "ref"},
             "returns": {"pr": "pr", "head": "sha", "plan": "text", "summary": "text"}},
            {"id": "review", "kind": "agent", "lifespan": "long-lived", "owner": "reviewer",
             "takes": {"pr": "pr", "head": "sha", "acceptance_criteria": "criterion[]", "plan": "text"},
             "returns": {"verdict": "approved|changes", "findings": "finding[]", "scope_drift": "none|scope|size|non_convergence"},
             "next": [{"if": "verdict=changes", "to": "implement"}, {"if": "scope_drift!=none", "to": "ask"}],
             "card": {"choice": "Go on, narrow it, or stop?", "group_key": "widget-drift"}},
            {"id": "qa", "kind": "agent", "lifespan": "one-time", "when": {"paths": ["app/**"]},
             "runs_on": {"sandbox": "daytona", "image": "platform"},
             "takes": {"pr": "pr", "head": "sha", "acceptance_criteria": "criterion[]"},
             "returns": {"outcome": "pass|fail|untraceable", "results": "result[]"},
             "next": [{"if": "outcome=fail", "to": "implement", "limit": 2}]},
            {"id": "checkpoint", "kind": "decision", "decision": "checkpoint", "rules": "r1", "mode": "record-only",
             "takes": {"pr": "pr", "head": "sha"},
             "next": [{"if": "call=block", "to": "park"}]},
            {"id": "land", "kind": "script", "run": "cel pr land {pr}",
             "takes": {"pr": "pr"}, "returns": {"merged_sha": "sha"}}
        ],
        "recurring": [
            {"id": "reviewer", "trigger": "pr_head", "runs_on": "host", "profile": "sonnet55-pi-gateway"},
            {"id": "nightly-qa", "trigger": "cron 0 2 * * *", "runs_on": {"sandbox": "daytona", "image": "platform"}}
        ]
    })
}

fn problems(doc: &Value) -> Vec<Problem> {
    check(doc, Some("widget")).expect_err("the file should have been refused")
}

/// The one problem at `field`, whose reason says each of `says`.
fn refused(doc: &Value, field: &str, says: &[&str]) {
    let ps = problems(doc);
    let at: Vec<&Problem> = ps.iter().filter(|p| p.field == field).collect();
    assert!(!at.is_empty(), "no problem at {field}; got {ps:#?}");
    for s in says {
        assert!(
            at.iter().any(|p| p.reason.contains(s)),
            "no problem at {field} says {s:?}; got {at:#?}"
        );
    }
}

fn step<'a>(doc: &'a mut Value, id: &str) -> &'a mut Value {
    doc["steps"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|s| s["id"] == id)
        .unwrap()
}

#[test]
fn a_complete_pipeline_is_read_into_steps_with_targets_resolved() {
    let p = check(&base(), Some("widget")).unwrap_or_else(|e| panic!("{e:#?}"));
    let ids: Vec<&str> = p.steps.iter().map(|s| s.id.as_str()).collect();
    assert_eq!(
        ids,
        ["intake", "implement", "review", "qa", "checkpoint", "land"]
    );
    assert_eq!(p.limits.active_minutes, 180);
    assert_eq!(p.steps[2].next[0].to, Target::Step(1));
    assert_eq!(p.steps[2].next[1].to, Target::Ask);
    assert!(p.steps[2].next[1].negate);
    assert!(matches!(
        &p.steps[1].kind,
        Kind::Agent {
            lifespan: Lifespan::OneTime,
            ..
        }
    ));
    assert!(
        matches!(&p.steps[1].runs_on, RunsOn::Sandbox { provider, .. } if provider == "daytona")
    );
    assert!(
        matches!(&p.steps[4].kind, Kind::Decision(Decision::Checkpoint { mode, .. }) if mode == "record-only")
    );
    // the checkpoint's returns are its decision's, not declared
    let call: Vec<String> = p.steps[4]
        .returns
        .iter()
        .map(|f| format!("{}:{}", f.name, f.ty))
        .collect();
    assert_eq!(
        call,
        ["call:land|ask|block", "score:number", "reasons:text[]"]
    );
    assert_eq!(p.input[0].name, "request");
    assert_eq!(p.recurring.len(), 2);
}

#[test]
fn an_unknown_key_is_refused_with_the_nearest_known_one() {
    let mut d = base();
    step(&mut d, "implement")["lifespn"] = json!("one-time");
    refused(
        &d,
        "steps.implement.lifespn",
        &["unknown key \"lifespn\"", "did you mean lifespan?"],
    );

    let mut d = base();
    d["owner"] = json!("me");
    refused(
        &d,
        "owner",
        &["unknown key \"owner\"", "the keys here are pipeline"],
    );
}

#[test]
fn a_key_of_another_kind_of_step_says_which_kind_it_belongs_to() {
    let mut d = base();
    step(&mut d, "land")["lifespan"] = json!("one-time");
    refused(&d, "steps.land.lifespan", &["is for agent steps"]);
    let mut d = base();
    step(&mut d, "checkpoint")["runs_on"] = json!("host");
    refused(
        &d,
        "steps.checkpoint.runs_on",
        &["runs on the host, in the steward"],
    );
}

#[test]
fn an_unknown_step_kind_is_refused_naming_the_kinds() {
    let mut d = base();
    step(&mut d, "land")["kind"] = json!("shell");
    refused(
        &d,
        "steps.land.kind",
        &[
            "\"shell\" is not a step kind",
            "agent",
            "script",
            "decision",
        ],
    );
}

#[test]
fn a_handover_type_mismatch_between_consecutive_steps_is_refused() {
    let mut d = base();
    step(&mut d, "review")["takes"]["head"] = json!("text");
    refused(
        &d,
        "steps.review.takes.head",
        &["review takes head as text, but implement (the step before it) returns it as sha"],
    );
}

#[test]
fn a_field_no_earlier_step_returns_is_refused() {
    let mut d = base();
    step(&mut d, "implement")["takes"]["findings"] = json!("finding[]");
    refused(
        &d,
        "steps.implement.takes.findings",
        &["no step before implement returns findings"],
    );
}

#[test]
fn a_field_only_a_skippable_step_returns_is_refused() {
    let mut d = base();
    step(&mut d, "land")["takes"]["outcome"] = json!("pass|fail|untraceable");
    refused(
        &d,
        "steps.land.takes.outcome",
        &["only qa return outcome", "can be skipped"],
    );
}

#[test]
fn a_taker_may_know_more_choices_than_its_giver_returns_not_fewer() {
    let mut d = base();
    step(&mut d, "qa")["takes"]["verdict"] = json!("approved|changes|abstained");
    assert!(check(&d, Some("widget")).is_ok());
    step(&mut d, "qa")["takes"]["verdict"] = json!("approved|rejected");
    refused(
        &d,
        "steps.qa.takes.verdict",
        &["as approved|rejected, but review (the step before it) returns it as approved|changes"],
    );
}

#[test]
fn a_back_edge_with_no_limit_is_refused() {
    let mut d = base();
    d["limits"].as_object_mut().unwrap().remove("back_edges");
    step(&mut d, "implement")
        .as_object_mut()
        .unwrap()
        .remove("max_rounds");
    refused(
        &d,
        "steps.review.next[0]",
        &[
            "goes back to implement with no limit",
            "limit: 3",
            "max_rounds",
            "limits.back_edges",
        ],
    );
    // qa's rule has its own limit
    assert!(problems(&d)
        .iter()
        .all(|p| !p.field.starts_with("steps.qa")));
}

#[test]
fn a_back_edge_is_limited_by_its_rule_its_target_or_the_run() {
    for (rule, target, run) in [
        (true, false, false),
        (false, true, false),
        (false, false, true),
    ] {
        let mut d = base();
        if !run {
            d["limits"].as_object_mut().unwrap().remove("back_edges");
        }
        if !target {
            step(&mut d, "implement")
                .as_object_mut()
                .unwrap()
                .remove("max_rounds");
        }
        if rule {
            step(&mut d, "review")["next"][0]["limit"] = json!(2);
        }
        assert!(
            check(&d, Some("widget")).is_ok(),
            "rule {rule} target {target} run {run}"
        );
    }
}

#[test]
fn a_rule_to_itself_is_a_back_edge_too() {
    let mut d = base();
    d["limits"].as_object_mut().unwrap().remove("back_edges");
    step(&mut d, "land")["returns"]["merged_sha"] = json!("sha");
    step(&mut d, "land")["returns"]["state"] = json!("merged|behind");
    step(&mut d, "land")["next"] = json!([{"if": "state=behind", "to": "land"}]);
    refused(
        &d,
        "steps.land.next[0]",
        &["goes back to itself with no limit"],
    );
}

#[test]
fn a_missing_run_budget_is_refused() {
    let mut d = base();
    d["limits"].as_object_mut().unwrap().remove("budget_usd");
    refused(
        &d,
        "limits.budget_usd",
        &["missing", "every run needs a budget in US dollars"],
    );

    let mut d = base();
    d.as_object_mut().unwrap().remove("limits");
    refused(&d, "limits.budget_usd", &["missing"]);
    refused(&d, "limits.active_time", &["missing"]);

    let mut d = base();
    d["limits"]["budget_usd"] = json!(0);
    refused(&d, "limits.budget_usd", &["above 0"]);
}

#[test]
fn the_active_time_cap_is_a_duration_with_its_unit() {
    let mut d = base();
    d["limits"]["active_time"] = json!(90);
    refused(&d, "limits.active_time", &["a number has no unit"]);
    for bad in ["3", "h", "3h5", "0m", "1h2h"] {
        d["limits"]["active_time"] = json!(bad);
        refused(&d, "limits.active_time", &["is not a duration"]);
    }
    d["limits"]["active_time"] = json!("2h30m");
    assert_eq!(
        check(&d, Some("widget")).unwrap().limits.active_minutes,
        150
    );
}

#[test]
fn a_sandbox_step_asking_for_host_keys_or_secrets_is_refused() {
    // built here, so no credential-shaped text sits in the source
    let seed = ["gh", "p_", "0123456789abcdefghij", "ABCDEFGHIJ"].concat();
    for (name, value) in [
        ("A", "$GHTOKEN"),
        ("B", "$ANTHROPIC_CRED"),
        ("C", "$OPENAI"),
        ("D", "${GH_TOKEN}"),
        ("E", "$(gh auth token)"),
        ("F", "$XDG_CONFIG_HOME/gh/hosts.yml"),
        ("G", "/run/secrets/db"),
        ("H", "~/.gnupg/x"),
        ("I", "~/.cargo/credentials.toml"),
        ("J", "id_rsa"),
        ("K", "*.pem"),
        ("L", "/var/run/docker.sock"),
        ("M", "~/.config/gh/hosts.yml"),
        ("N", "../.dev.vars"),
        ("SEED", seed.as_str()),
        ("GIT_SSH_COMMAND", "ssh -i deploy"),
    ] {
        let mut d = base();
        step(&mut d, "implement")["env"][name] = json!(value);
        refused(
            &d,
            &format!("steps.implement.env.{name}"),
            &[
                "a step that runs in a sandbox cannot ask for host keys or secrets",
                "Keys stay on the host",
            ],
        );
    }
    let mut d = base();
    d["recurring"][1]["env"] = json!({"NPM_RC": "~/.npmrc"});
    refused(
        &d,
        "recurring.nightly-qa.env.NPM_RC",
        &["a job that runs in a sandbox cannot ask"],
    );
}

#[test]
fn a_sandbox_variable_is_judged_by_its_value_not_its_name() {
    let mut d = base();
    step(&mut d, "implement")["env"] = json!({
        "CACHE_KEY": "v1", "SORT_KEY": "name", "PRIMARY_KEY": "id",
        "KEY_PREFIX": "ci-", "PASS": "2", "GH_TOKEN_HELP": "none here"
    });
    assert!(check(&d, Some("widget")).is_ok());
    let seed = ["gh", "p_", "0123456789abcdefghij", "ABCDEFGHIJ"].concat();
    step(&mut d, "implement")["env"]["CACHE_KEY"] = json!(seed);
    refused(
        &d,
        "steps.implement.env.CACHE_KEY",
        &["shaped like a credential"],
    );
}

#[test]
fn a_credential_in_a_script_command_is_refused_on_the_host_or_in_a_sandbox() {
    let header = format!(
        "curl -H \"Authorization: Bearer {}\" https://example.com/{{pr}}",
        ["gh", "p_", "0123456789abcdefghij", "ABCDEFGHIJ"].concat()
    );
    for sandbox in [false, true] {
        let mut d = base();
        step(&mut d, "land")["run"] = json!(header);
        if sandbox {
            step(&mut d, "land")["runs_on"] = json!({"sandbox": "local-docker"});
        }
        refused(
            &d,
            "steps.land.run",
            &[
                "shaped like a credential",
                "nor into the command a step runs",
            ],
        );
    }
}

#[test]
fn a_host_step_may_name_a_secret_but_never_hold_one_in_the_file() {
    let mut d = base();
    let land = step(&mut d, "land");
    land["env"] = json!({"GH_TOKEN_FILE_HINT": "use the host's"});
    assert!(check(&d, Some("widget")).is_ok());
    let seed = ["sk-", "ant-api03-", "abcdefghijkl"].concat();
    step(&mut d, "land")["env"] = json!({ "SEED": seed });
    refused(
        &d,
        "steps.land.env.SEED",
        &[
            "shaped like a credential",
            "never written into a pipeline file",
        ],
    );
}

#[test]
fn a_rule_tests_a_field_the_step_returns_against_its_choices() {
    let mut d = base();
    step(&mut d, "review")["next"][0]["if"] = json!("verdict=maybe");
    refused(
        &d,
        "steps.review.next[0].if",
        &["\"maybe\" is not one of verdict's choices"],
    );
    let mut d = base();
    step(&mut d, "review")["next"][0]["if"] = json!("colour=red");
    refused(
        &d,
        "steps.review.next[0].if",
        &["colour is not a field this step returns"],
    );
    let mut d = base();
    step(&mut d, "review")["next"][0]["to"] = json!("deploy");
    refused(
        &d,
        "steps.review.next[0].to",
        &[
            "\"deploy\" is not a step of this pipeline",
            "ask, park or done",
        ],
    );
    let mut d = base();
    step(&mut d, "review")["next"] = json!({"verdict=changes": "implement"});
    refused(
        &d,
        "steps.review.next",
        &["must be a list of rules", "cannot keep their order"],
    );
}

// scope_drift is a review's word: the example's review step returns it as
// the plan's four words (base() passes), a review may return fewer of them
// so long as none is one; a word of its own, a choice without none, any
// other type, or a step that gives no review verdict is refused.
#[test]
fn scope_drift_is_a_review_steps_word_with_none_among_its_choices() {
    let mut d = base();
    step(&mut d, "review")["returns"]["scope_drift"] = json!("none|size");
    step(&mut d, "review")["next"] = json!([{"if": "verdict=changes", "to": "implement"}]);
    check(&d, Some("widget")).unwrap_or_else(|e| panic!("{e:#?}"));
    for (ty, says) in [
        ("none|scope|huge", "not none|scope|huge"),
        ("scope|size", "not scope|size"),
        ("text", "not text"),
    ] {
        let mut d = base();
        step(&mut d, "review")["returns"]["scope_drift"] = json!(ty);
        step(&mut d, "review")["next"] = json!([{"if": "verdict=changes", "to": "implement"}]);
        refused(
            &d,
            "steps.review.returns.scope_drift",
            &[
                "a review's word on how far the change has drifted from its handover",
                "none|scope|size|non_convergence",
                says,
            ],
        );
    }
    let mut d = base();
    step(&mut d, "qa")["returns"]["scope_drift"] = json!("none|scope");
    refused(
        &d,
        "steps.qa.returns.scope_drift",
        &["is returned only by a review step", "approved and changes"],
    );
}

#[test]
fn the_checkpoint_only_records_until_live_mode_lands() {
    let mut d = base();
    step(&mut d, "checkpoint")["mode"] = json!("live");
    refused(
        &d,
        "steps.checkpoint.mode",
        &["live is not available yet", "P8"],
    );
}

#[test]
fn an_owner_decision_is_a_card_with_a_choice_and_options() {
    let mut d = base();
    let steps = d["steps"].as_array_mut().unwrap();
    steps.insert(
        1,
        json!({"id": "approve", "kind": "decision", "decision": "owner",
               "card": {"choice": "Build it now?", "options": [{"name": "yes", "effect": "builds it"}, {"name": "later", "effect": "parks it"}],
                        "recommend": "yes", "urgent": true},
               "next": [{"if": "answer=later", "to": "park"}]}),
    );
    let p = check(&d, Some("widget")).unwrap_or_else(|e| panic!("{e:#?}"));
    assert_eq!(p.steps[1].returns[0].ty.to_string(), "yes|later");
    d["steps"][1]["card"]["options"] = json!([{"name": "yes", "effect": "builds it"}]);
    refused(&d, "steps.approve.card.options", &["at least two options"]);
    d["steps"][1].as_object_mut().unwrap().remove("card");
    refused(&d, "steps.approve.card", &["missing", "decision card"]);
}

#[test]
fn a_long_lived_step_names_a_real_agent_and_a_one_time_step_none() {
    let mut d = base();
    step(&mut d, "review")["owner"] = json!("reviewr");
    refused(
        &d,
        "steps.review.owner",
        &[
            "not product-agent, a recurring job's id or shared:<name>",
            "reviewer, nightly-qa",
        ],
    );
    let mut d = base();
    step(&mut d, "implement")["owner"] = json!("product-agent");
    refused(
        &d,
        "steps.implement.owner",
        &["a one-time step's agent is made for the step"],
    );
    let mut d = base();
    step(&mut d, "review")["runs_on"] = json!("host");
    refused(&d, "steps.review.runs_on", &["runs where its agent lives"]);
}

#[test]
fn a_script_takes_every_field_its_command_fills() {
    let mut d = base();
    step(&mut d, "land")["run"] = json!("cel pr land {pr} --note {summary}");
    refused(
        &d,
        "steps.land.run",
        &["uses {summary}, which this step does not take"],
    );
}

#[test]
fn ids_types_and_names_are_checked() {
    let mut d = base();
    step(&mut d, "land")["id"] = json!("implement");
    refused(&d, "steps[5].id", &["is the id of steps[1] too"]);
    let mut d = base();
    step(&mut d, "land")["id"] = json!("done");
    refused(&d, "steps[5].id", &["a word next rules use"]);
    let mut d = base();
    step(&mut d, "implement")["returns"]["head"] = json!("commit");
    refused(
        &d,
        "steps.implement.returns.head",
        &["\"commit\" is not a type"],
    );
    let mut d = base();
    step(&mut d, "implement")["runs_on"]["sandbox"] = json!("e2b");
    refused(
        &d,
        "steps.implement.runs_on.sandbox",
        &["not a sandbox provider: local-docker or daytona"],
    );
    let mut d = base();
    step(&mut d, "implement")["takes"] = json!(["task"]);
    refused(
        &d,
        "steps.implement.takes",
        &["must map each field to its type"],
    );
    assert!(check(&base(), Some("gadget"))
        .unwrap_err()
        .iter()
        .any(|p| p.field == "pipeline"
            && p.reason
                .contains("does not match the file's name (gadget.yaml)")));
}

#[test]
fn a_step_budget_above_the_run_budget_can_never_be_spent() {
    let mut d = base();
    step(&mut d, "implement")["budget_usd"] = json!(10);
    refused(
        &d,
        "steps.implement.budget_usd",
        &["more than the whole run's budget"],
    );
}

#[test]
fn a_sandbox_step_budget_under_the_floor_would_never_start() {
    let mut d = base();
    step(&mut d, "implement")["budget_usd"] = json!(0.2);
    refused(
        &d,
        "steps.implement.budget_usd",
        &["less than USD 0.50, the least a step that runs in a sandbox starts with"],
    );
    // on the host, a step spends nothing from the run, so any budget is one
    let mut d = base();
    step(&mut d, "implement")["budget_usd"] = json!(0.2);
    step(&mut d, "implement")
        .as_object_mut()
        .unwrap()
        .remove("runs_on");
    assert!(check(&d, Some("widget")).is_ok());
}

// A ONE-TIME STEP ON A SANDBOX NAMES THE REPO ITS AGENT WORKS IN: a host
// step's agent works in its product's folder, and a long-lived step's agent
// keeps its own checkout, so repo is refused on either - and on a script.
#[test]
fn a_repo_is_named_by_a_one_time_sandbox_step_and_refused_elsewhere() {
    let mut d = base();
    step(&mut d, "implement")["repo"] = json!("gizmo");
    let p = check(&d, Some("widget")).unwrap_or_else(|e| panic!("{e:#?}"));
    assert!(matches!(
        &p.steps[1].kind,
        Kind::Agent { repo: Some(r), .. } if r == "gizmo"
    ));
    let mut d = base();
    step(&mut d, "implement")["repo"] = json!("gizmo");
    step(&mut d, "implement")
        .as_object_mut()
        .unwrap()
        .remove("runs_on");
    refused(
        &d,
        "steps.implement.repo",
        &["names the repo a sandboxed step's agent works in"],
    );
    let mut d = base();
    step(&mut d, "intake")["repo"] = json!("gizmo");
    refused(
        &d,
        "steps.intake.repo",
        &["a long-lived step's agent keeps its own checkout"],
    );
    let mut d = base();
    step(&mut d, "land")["repo"] = json!("gizmo");
    refused(&d, "steps.land.repo", &["is for one-time agent steps"]);
}
#[test]
fn a_step_timeout_is_a_duration_with_a_default_within_the_runs_active_time() {
    // set on an agent step and a script step: read, in minutes
    let mut d = base();
    step(&mut d, "implement")["timeout"] = json!("1h30m");
    step(&mut d, "land")["timeout"] = json!("10m");
    let p = check(&d, Some("widget")).unwrap_or_else(|e| panic!("{e:#?}"));
    let of = |id: &str| p.steps.iter().position(|s| s.id == id).unwrap();
    assert_eq!(p.steps[of("implement")].timeout_minutes, Some(90));
    assert_eq!(p.timeout_minutes(of("implement")), Some(90));
    assert_eq!(p.timeout_minutes(of("land")), Some(10));
    // not set: the default, an hour - for the checkpoint's call too - and
    // an owner decision has none
    assert_eq!(p.steps[of("intake")].timeout_minutes, None);
    assert_eq!(p.timeout_minutes(of("intake")), Some(60));
    assert_eq!(p.timeout_minutes(of("checkpoint")), Some(60));
    let mut d = base();
    d["steps"].as_array_mut().unwrap().insert(
        5,
        json!({"id": "approve", "kind": "decision", "decision": "owner",
               "card": {"choice": "Ship it?", "options": [
                   {"name": "ship", "effect": "It lands."}, {"name": "hold", "effect": "It waits."}]}}),
    );
    let p = check(&d, Some("widget")).unwrap_or_else(|e| panic!("{e:#?}"));
    assert_eq!(p.timeout_minutes(5), None);
    // a run whose whole active time is under an hour: the default is that
    let mut d = base();
    d["limits"]["active_time"] = json!("45m");
    let p = check(&d, Some("widget")).unwrap_or_else(|e| panic!("{e:#?}"));
    assert_eq!(p.timeout_minutes(0), Some(45));

    // its type: a duration with its unit, a minute or more - each refusal
    // names the step
    for (bad, says) in [
        (json!(30), "implement's timeout must be a duration of a minute or more, such as 30m, 2h or 1h30m, not a number (a number has no unit)"),
        (json!(true), "implement's timeout must be a duration of a minute or more, such as 30m, 2h or 1h30m, not true or false"),
        (json!("soon"), "implement's timeout, \"soon\", is not a duration of a minute or more"),
        (json!("0m"), "implement's timeout, \"0m\", is not a duration of a minute or more"),
        (json!("45s"), "implement's timeout, \"45s\", is not a duration of a minute or more"),
    ] {
        let mut d = base();
        step(&mut d, "implement")["timeout"] = bad;
        refused(&d, "steps.implement.timeout", &[says]);
    }
    // its bounds: no more than the run's whole active time
    let mut d = base();
    step(&mut d, "land")["timeout"] = json!("4h");
    refused(
        &d,
        "steps.land.timeout",
        &["land's timeout, 4h, is more than the whole run's active time (limits.active_time: 3h): a round of land that long would take the run past its cap"],
    );
    let mut d = base();
    step(&mut d, "land")["timeout"] = json!("3h");
    assert!(
        check(&d, Some("widget")).is_ok(),
        "the cap itself is allowed"
    );
    // a decision step takes none
    let mut d = base();
    step(&mut d, "checkpoint")["timeout"] = json!("5m");
    refused(
        &d,
        "steps.checkpoint.timeout",
        &["is for agent and script steps: an owner decision waits for a person, however long, and the checkpoint's call has the default timeout"],
    );
}

#[test]
fn the_output_a2a_reports_must_be_returned_by_some_step() {
    let mut d = base();
    d["output"] = json!(["pr", "deploy_url"]);
    refused(&d, "output[1]", &["deploy_url is returned by no step"]);
}

#[test]
fn every_problem_is_reported_at_once() {
    let mut d = base();
    d["limits"].as_object_mut().unwrap().remove("budget_usd");
    step(&mut d, "land")["kind"] = json!("shell");
    step(&mut d, "review")["takes"]["head"] = json!("text");
    let fields: Vec<String> = problems(&d).into_iter().map(|p| p.field).collect();
    for f in [
        "limits.budget_usd",
        "steps.land.kind",
        "steps.review.takes.head",
    ] {
        assert!(fields.iter().any(|x| x == f), "{f} not in {fields:?}");
    }
}

#[test]
fn an_empty_or_shapeless_file_says_so() {
    assert_eq!(
        check(&Value::Null, None).unwrap_err()[0]
            .reason
            .split(':')
            .next(),
        Some("is empty")
    );
    assert!(check(&json!([1]), None).unwrap_err()[0]
        .reason
        .contains("holds a list"));
}

/// What `cel pipeline validate --json` gives for a valid file, and the
/// dashboard's Pipelines screen draws: each step's kind, lifespan, owner and
/// where it runs (a default resolved), its typed handover in and out, its
/// rules by target name, the run-wide limits and the recurring jobs.
#[test]
fn a_valid_pipeline_reads_as_json_with_every_default_resolved() {
    let j = check(&base(), Some("widget")).unwrap().to_json();
    let s = &j["steps"];
    assert_eq!(j["product"], "widget");
    assert_eq!(
        j["limits"],
        json!({"budget_usd": 6.0, "active_time_secs": 10800, "back_edges": 3})
    );
    assert_eq!(
        [
            &s[0]["kind"],
            &s[0]["lifespan"],
            &s[0]["owner"],
            &s[0]["runs_on"]
        ],
        [
            &json!("agent"),
            &json!("long-lived"),
            &json!("product-agent"),
            &json!("host")
        ]
    );
    assert_eq!(
        [
            &s[1]["lifespan"],
            &s[1]["owner"],
            &s[1]["profile"],
            &s[1]["runs_on"]
        ],
        [
            &json!("one-time"),
            &Value::Null,
            &json!("sonnet55-pi-gateway"),
            &json!({"sandbox": "daytona", "image": "code", "size": null})
        ]
    );
    assert_eq!(
        s[1]["takes"],
        json!([{"name": "acceptance_criteria", "type": "criterion[]"}, {"name": "base_ref", "type": "ref"},
            {"name": "owned_files", "type": "glob[]"}, {"name": "task", "type": "text"}])
    );
    assert_eq!(
        [
            &s[1]["budget_usd"],
            &s[1]["max_rounds"],
            &s[1]["timeout_secs"]
        ],
        [&json!(2.5), &json!(3), &json!(3600)]
    );
    assert_eq!(
        s[2]["next"],
        json!([{"if": "verdict=changes", "to": "implement", "limit": null, "back_edge": true},
            {"if": "scope_drift!=none", "to": "ask", "limit": null, "back_edge": false}])
    );
    assert_eq!(s[3]["when_paths"], json!(["app/**"]));
    assert_eq!(
        s[4]["decision"],
        json!({"call": "checkpoint", "rules": "r1", "mode": "record-only"})
    );
    assert_eq!(
        s[4]["returns"][0],
        json!({"name": "call", "type": "land|ask|block"})
    );
    assert_eq!(
        [&s[5]["kind"], &s[5]["run"], &s[5]["lifespan"]],
        [&json!("script"), &json!("cel pr land {pr}"), &Value::Null]
    );
    assert_eq!(
        j["recurring"],
        json!([
            {"id": "reviewer", "about": null, "trigger": "pr_head", "role": "solo", "runs_on": "host", "profile": "sonnet55-pi-gateway", "budget_usd": null},
            {"id": "nightly-qa", "about": null, "trigger": "cron 0 2 * * *", "role": "solo",
             "runs_on": {"sandbox": "daytona", "image": "platform", "size": null}, "profile": null, "budget_usd": null}
        ])
    );
    assert!(
        s[1].get("env").is_none(),
        "a step's environment is not shown"
    );
}

/// The repo reviewer (docs/pipelines.md "The repo reviewer"): a recurring
/// job with role: reviewer reviews each PR's new head on this host, and a
/// pipeline has one; any other role, trigger or place is refused, saying
/// why. A job with no role is a lane of the product's agent, as before.
#[test]
fn a_repo_reviewer_is_one_pr_head_job_on_this_host() {
    let mut d = base();
    d["recurring"][0]["role"] = json!("reviewer");
    let p = check(&d, Some("widget")).unwrap_or_else(|e| panic!("{e:#?}"));
    assert_eq!(
        [p.recurring[0].role, p.recurring[1].role],
        [JobRole::Reviewer, JobRole::Solo]
    );
    assert_eq!(p.to_json()["recurring"][0]["role"], "reviewer");

    let mut d = base();
    d["recurring"][1]["role"] = json!("reviewer");
    let ps = problems(&d);
    assert!(
        ps.iter().any(|p| p.field == "recurring.nightly-qa.trigger"
            && p.reason.contains("its trigger is pr_head")),
        "{ps:#?}"
    );
    assert!(
        ps.iter().any(|p| p.field == "recurring.nightly-qa.runs_on"
            && p.reason.contains("a reviewer runs on this host")),
        "{ps:#?}"
    );

    let mut d = base();
    d["recurring"][0]["role"] = json!("reviewer");
    d["recurring"][1] = json!({"id": "second", "trigger": "pr_head", "role": "reviewer"});
    refused(
        &d,
        "recurring.second.role",
        &["\"reviewer\" is the product's repo reviewer already"],
    );

    let mut d = base();
    d["recurring"][0]["role"] = json!("lead");
    refused(
        &d,
        "recurring.reviewer.role",
        &["\"lead\" is not a job's role", "solo", "reviewer"],
    );
}

/// The box's shared agents: a reviewer and a QA agent with the browser
/// focus, declared in `/box/cel/shared/agents.yaml`.
fn the_box() -> Declared {
    Declared {
        file: "/box/cel/shared/agents.yaml".into(),
        agents: Ok(vec![
            SharedAgent {
                name: "reviewer".into(),
                kind: SharedKind::Reviewer,
                focus: None,
                about: None,
                concurrency: 1,
            },
            SharedAgent {
                name: "qa".into(),
                kind: SharedKind::Qa,
                focus: Some("browser".into()),
                about: None,
                concurrency: 1,
            },
        ]),
    }
}

/// `product`'s pipeline whose review step the box's shared reviewer owns
/// and whose QA step its shared QA agent owns.
fn shared(product: &str) -> Value {
    json!({
        "pipeline": product, "version": 1,
        "limits": {"budget_usd": 6, "active_time": "3h", "back_edges": 3},
        "steps": [
            {"id": "implement", "kind": "agent", "lifespan": "long-lived", "owner": "product-agent",
             "takes": {"request": "text"}, "returns": {"pr": "pr", "head": "sha", "plan": "text"}},
            {"id": "review", "kind": "agent", "lifespan": "long-lived", "owner": "shared:reviewer",
             "takes": {"pr": "pr", "head": "sha", "plan": "text"},
             "returns": {"verdict": "approved|changes", "findings": "finding[]"},
             "next": [{"if": "verdict=changes", "to": "implement"}]},
            {"id": "qa", "kind": "agent", "lifespan": "long-lived", "owner": "shared:qa",
             "takes": {"pr": "pr", "head": "sha"},
             "returns": {"outcome": "pass|fail|untraceable", "results": "result[]"}},
            {"id": "land", "kind": "script", "run": "cel pr land {pr}", "takes": {"pr": "pr"}}
        ]
    })
}

/// The one problem at `field` when `doc` is checked against `declared`,
/// whose reason says each of `says`.
fn refused_by(doc: &Value, declared: &Declared, field: &str, says: &[&str]) {
    let stem = doc["pipeline"].as_str();
    let ps = check_declared(doc, stem, declared).expect_err("the file should have been refused");
    let at: Vec<&Problem> = ps.iter().filter(|p| p.field == field).collect();
    assert!(!at.is_empty(), "no problem at {field}; got {ps:#?}");
    for s in says {
        assert!(
            at.iter().any(|p| p.reason.contains(s)),
            "no problem at {field} says {s:?}; got {at:#?}"
        );
    }
}

/// SHARED AGENTS (docs/shared-agents.md): any product's pipeline names one
/// of the box's shared agents as a long-lived step's owner - its reviewer
/// on a review step, its QA agent on a QA step - and validate gives the
/// owner as written.
#[test]
fn a_step_names_a_shared_agent_of_the_box_in_any_products_pipeline() {
    for product in ["widget", "gadget"] {
        let p = check_declared(&shared(product), Some(product), &the_box())
            .unwrap_or_else(|e| panic!("{product}: {e:#?}"));
        assert!(matches!(
            &p.steps[1].kind,
            Kind::Agent { lifespan: Lifespan::LongLived, owner: Some(o), .. } if o == "shared:reviewer"
        ));
        let j = p.to_json();
        assert_eq!(
            [&j["steps"][1]["owner"], &j["steps"][2]["owner"]],
            [&json!("shared:reviewer"), &json!("shared:qa")]
        );
    }
}

/// The name is the box's, and its kind fits what the step returns: a
/// reviewer's step a review's verdict, a QA agent's QA's outcome. A box
/// file that is not valid is no box to check against, and says so.
#[test]
fn a_shared_owner_is_declared_by_the_box_and_of_a_kind_that_fits_its_step() {
    let mut d = shared("widget");
    step(&mut d, "review")["owner"] = json!("shared:reviewr");
    refused_by(
        &d,
        &the_box(),
        "steps.review.owner",
        &["\"shared:reviewr\" is not a shared agent of this box (declared in /box/cel/shared/agents.yaml: reviewer, qa)"],
    );
    let none = Declared {
        file: "/box/cel/shared/agents.yaml".into(),
        agents: Ok(Vec::new()),
    };
    refused_by(
        &shared("widget"),
        &none,
        "steps.qa.owner",
        &["\"shared:qa\" is not a shared agent of this box (declared in /box/cel/shared/agents.yaml: none)"],
    );

    let mut d = shared("widget");
    step(&mut d, "review")["owner"] = json!("shared:qa");
    step(&mut d, "qa")["owner"] = json!("shared:reviewer");
    refused_by(
        &d,
        &the_box(),
        "steps.review.owner",
        &["shared:qa is a QA agent, and review returns a review's verdict (approved|changes): a step a QA agent owns returns QA's outcome (pass|fail)"],
    );
    refused_by(
        &d,
        &the_box(),
        "steps.qa.owner",
        &["shared:reviewer is a reviewer, and qa returns QA's outcome (pass|fail)"],
    );
    let mut d = shared("widget");
    step(&mut d, "review")["returns"] = json!({"findings": "finding[]"});
    step(&mut d, "review")
        .as_object_mut()
        .unwrap()
        .remove("next");
    refused_by(
        &d,
        &the_box(),
        "steps.review.owner",
        &["shared:reviewer is a reviewer, and review returns no verdict"],
    );

    let broken = Declared {
        file: "/box/cel/shared/agents.yaml".into(),
        agents: Err("is not valid (1 problem, the first: agents.qa.focus: missing)".into()),
    };
    refused_by(
        &shared("widget"),
        &broken,
        "steps.review.owner",
        &["\"shared:reviewer\" cannot be checked: the box's shared agents file (/box/cel/shared/agents.yaml) is not valid (1 problem, the first: agents.qa.focus: missing) - see cel shared validate"],
    );
}

/// What the file alone says is checked whatever the box declares: a shared
/// agent owns a long-lived step - never a one-time step, and with no
/// profile, runs_on or env of its own - by its name, and the step takes the
/// PR and the head its job works on.
#[test]
fn a_shared_owner_owns_a_long_lived_step_that_takes_a_pr_at_a_head() {
    assert!(check(&shared("widget"), Some("widget")).is_ok());
    let mut d = shared("widget");
    step(&mut d, "review")["lifespan"] = json!("one-time");
    refused(
        &d,
        "steps.review.owner",
        &["a one-time step's agent is made for the step"],
    );
    let mut d = shared("widget");
    step(&mut d, "review")["profile"] = json!("opus");
    refused(&d, "steps.review.profile", &["keeps its own profile"]);
    let mut d = shared("widget");
    step(&mut d, "qa")["runs_on"] = json!({"sandbox": "daytona"});
    refused(&d, "steps.qa.runs_on", &["runs where its agent lives"]);
    let mut d = shared("widget");
    step(&mut d, "qa")["takes"] = json!({"pr": "pr"});
    refused(
        &d,
        "steps.qa.takes",
        &["qa is owned by shared:qa, whose job is a PR at a head: it takes a pr and a sha"],
    );
    let mut d = shared("widget");
    step(&mut d, "review")["owner"] = json!("shared:Review Bot");
    refused(
        &d,
        "steps.review.owner",
        &["\"shared:Review Bot\" names no shared agent"],
    );
}

/// A shared reviewer and the product's own repo reviewer cannot serve one
/// product: both read and sign as each PR's review alias. A shared QA agent
/// beside a repo reviewer is fine.
#[test]
fn a_shared_reviewer_is_refused_beside_the_products_repo_reviewer() {
    let mut d = shared("widget");
    d["recurring"] = json!([{"id": "reviewer", "trigger": "pr_head", "role": "reviewer"}]);
    refused_by(
        &d,
        &the_box(),
        "steps.review.owner",
        &["shared:reviewer is a shared reviewer, and recurring.reviewer is this product's repo reviewer", "keep one"],
    );
    step(&mut d, "review")["owner"] = json!("product-agent");
    assert!(check_declared(&d, Some("widget"), &the_box()).is_ok());
}

/// A step a recurring job owns is one the engine does not run yet: a file
/// checked against the box refuses it, naming the step and the shared agent
/// of the box that fits what it returns. A run's own copy is read without
/// the box and without that rule, so an old run still reads.
#[test]
fn a_step_a_recurring_job_owns_is_refused_when_checked_and_still_read() {
    let mut d = shared("widget");
    step(&mut d, "review")["owner"] = json!("reviewer");
    d["recurring"] = json!([{"id": "reviewer", "trigger": "pr_head"}]);
    refused_by(
        &d,
        &the_box(),
        "steps.review.owner",
        &[
            "\"reviewer\" is a recurring job, and the run engine does not run a step a recurring job owns yet",
            "use owner: shared:reviewer (the box's shared reviewer",
        ],
    );
    assert!(
        check(&d, Some("widget")).is_ok(),
        "a run's copy is read by its own rules"
    );
}

/// The product's repo reviewer (role: reviewer) takes the product's PRs, so a
/// shared reviewer beside it is refused: the advice names taking that role
/// off, and following it - the role off, owner shared:reviewer - gives a valid
/// file, as does the product's agent.
#[test]
fn a_recurring_reviewer_job_owned_step_advises_what_checks_clean() {
    let mut d = shared("widget");
    step(&mut d, "review")["owner"] = json!("reviewer");
    d["recurring"] = json!([{"id": "reviewer", "trigger": "pr_head", "role": "reviewer"}]);
    refused_by(
        &d,
        &the_box(),
        "steps.review.owner",
        &["take role: reviewer off reviewer (the box's shared reviewer then reviews this product's PRs) and use owner: shared:reviewer"],
    );
    let mut taken = d.clone();
    step(&mut taken, "review")["owner"] = json!("shared:reviewer");
    taken["recurring"] = json!([{"id": "reviewer", "trigger": "pr_head", "role": "solo"}]);
    assert!(
        check_declared(&taken, Some("widget"), &the_box()).is_ok(),
        "the advice's file is refused"
    );
    let mut agent = d.clone();
    step(&mut agent, "review")["owner"] = json!("product-agent");
    assert!(check_declared(&agent, Some("widget"), &the_box()).is_ok());
}

/// With no shared agent of the box that fits the step, the message says what
/// to use instead: the product's agent, or a shared agent whose kind fits.
#[test]
fn a_recurring_job_owned_step_with_no_fitting_box_agent_says_what_to_use() {
    let mut d = shared("widget");
    step(&mut d, "review")["owner"] = json!("reviewer");
    d["recurring"] = json!([{"id": "reviewer", "trigger": "pr_head"}]);
    let none = Declared {
        file: "/box/cel/shared/agents.yaml".into(),
        agents: Ok(Vec::new()),
    };
    refused_by(
        &d,
        &none,
        "steps.review.owner",
        &["use owner: product-agent, or a shared agent of the box whose kind fits"],
    );
}
