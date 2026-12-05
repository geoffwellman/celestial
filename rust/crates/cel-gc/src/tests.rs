use super::*;

fn s(v: &[&str]) -> Vec<String> {
    v.iter().map(|x| x.to_string()).collect()
}

#[test]
fn flags_and_their_refusals() {
    assert_eq!(parse(&s(&[])).unwrap(), Opts::default());
    let o = parse(&s(&["--reap", "12", "--dry-run", "--box"])).unwrap();
    assert_eq!(
        (o.reap.as_deref(), o.dry, o.box_sweep, o.orphans, o.old_host),
        (Some("12"), true, true, false, false)
    );
    // the old spelling sweeps the same and is marked for its warning
    let o = parse(&s(&["--host"])).unwrap();
    assert!(o.box_sweep && o.old_host);
    assert!(parse(&s(&["--orphans"])).unwrap().orphans);
    for bad in [
        &["--reap"][..],
        &["--reap", "0"],
        &["--reap", "012"],
        &["--reap", "1h"],
    ] {
        assert_eq!(
            parse(&s(bad)).unwrap_err(),
            "cel gc: --reap requires a positive whole number of hours"
        );
    }
    assert_eq!(
        parse(&s(&["--nope"])).unwrap_err(),
        "cel gc: unknown argument '--nope' (want --reap <hours>, --orphans, --box, --dry-run)"
    );
}

#[test]
fn kept_line_renders_reasons_in_order_and_omits_zeros() {
    let mut c = HashMap::new();
    assert_eq!(kept_line(&c), "");
    c.insert("unidentified", 3);
    c.insert("owner", 1);
    c.insert("stale", 0);
    assert_eq!(kept_line(&c), " (1 owner, 3 unidentified)");
}

#[test]
fn repo_line_as_the_bash_rendered_it() {
    let o = json::parse(
        r#"{"label":"ws/r","clone":"/c","total":3,"removed":1,"pruned":1,"review":1,"kept":[{"r":"open-pr","n":1}],"dry":true}"#,
    )
    .unwrap();
    assert_eq!(
        repo_render(&o),
        "ws/r (/c): 3 worktrees, 1 would be removed, 1 stale entry would be pruned, 1 left to the review-checkout pass; kept 1 open-pr"
    );
    let o = json::parse(r#"{"label":"a","clone":"/c","total":1,"removed":0,"pruned":0,"review":0,"kept":[],"dry":false}"#)
        .unwrap();
    assert_eq!(repo_render(&o), "a (/c): 1 worktree, 0 removed");
}

#[test]
fn pane_lists_known_and_settled() {
    let p = |st: &str| {
        format!(
            r#"{{"result":{{"panes":[{{"pane_id":"w:1","cwd":"/w","agent_status":"{st}"}}]}}}}"#
        )
    };
    assert!(panes_known(&p("working")) && !panes_settled(&p("working")));
    assert!(panes_settled(&p("idle")) && panes_settled(&p("none")));
    assert!(!panes_known(&p("sleeping")));
    assert!(!panes_known(r#"{"result":{"panes":[]}}"#));
    assert!(!panes_known(""));
    assert_eq!(first_pane_cwd(&p("idle")), "/w");
}

#[test]
fn roster_reads() {
    assert_eq!(
        workspace_ids(r#"{"result":{"workspaces":[{"workspace_id":"a"},{"workspace_id":"b"}]}}"#),
        Some(s(&["a", "b"]))
    );
    assert_eq!(
        workspace_ids(r#"{"result":{"workspaces":[{"workspace_id":""}]}}"#),
        None
    );
    assert_eq!(workspace_ids(r#"{"result":{}}"#), None);
    assert!(agents_valid(
        r#"{"result":{"agents":[{"cwd":"/","pane_id":"p","agent_status":"idle"}]}}"#
    ));
    assert!(!agents_valid(
        r#"{"result":{"agents":[{"cwd":"/","pane_id":1,"agent_status":"idle"}]}}"#
    ));
    assert_eq!(
        cwds_of(
            r#"{"result":{"panes":[{"cwd":"/a"},{"cwd":null},null]}}"#,
            "panes"
        ),
        Some(s(&["/a"]))
    );
    assert_eq!(cwds_of(r#"{"result":{"panes":["x"]}}"#, "panes"), None);
}

#[test]
fn only_the_exact_merged_head_is_attested() {
    assert_eq!(
        merged_head(r#"{"state":"MERGED","headRefOid":"abc"}"#, "abc"),
        Some(true)
    );
    assert_eq!(
        merged_head(r#"{"state":"MERGED","headRefOid":"other"}"#, "abc"),
        Some(false)
    );
    assert_eq!(
        merged_head(r#"{"state":"OPEN","headRefOid":"abc"}"#, "abc"),
        Some(false)
    );
    assert_eq!(merged_head("[]", "abc"), None);
    assert_eq!(merged_head("", "abc"), None);
}
