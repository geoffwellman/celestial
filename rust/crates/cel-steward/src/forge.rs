//! ONE GRAPHQL QUERY PER GH ACCOUNT PER TICK, for what the sweeps read from
//! GitHub. The bash listed each repo's open PRs with one `gh pr list
//! --author <a>` per author per repo, and the ready-ticket sweep listed each
//! repo's branches with one `git ls-remote` per repo, about 2.4 s apiece.
//! Here every GitHub repo an account reaches is asked in one aliased query,
//! sent through `_forge_gh` (lib/forge.sh) - the trusted gh, the workspace's
//! account and its token stay bash's rule - and the answer is handed back
//! in the shape the per-repo read produced:
//!   - open PRs: each repo's own (filtered to `solo_pr_list_authors`, `@me`
//!     being the account's viewer), in gh's `pr list --json` fields, given
//!     to `solo_owned_prs_put`, so the review sweep's and the solo sweep's
//!     `solo_owned_prs_load` answer from them for the rest of the tick;
//!   - branch heads: `<sha>\trefs/heads/<name>` lines, as `git ls-remote
//!     --heads origin` prints them, for a repo whose checkout's origin is
//!     that same GitHub repo.
//!
//! NOTHING IS CACHED ACROSS TICKS. GitHub does not move a PR's updatedAt when
//! a check finishes, so a rollup kept by updatedAt would hold a red gate back
//! from its nudge; and checking freshness would cost the same one query.
//!
//! ANYTHING NOT ANSWERED HERE IS READ AS BEFORE: a repo that is not on
//! GitHub, a query that fails, a repo the answer leaves out or that does not
//! convert, and a checkout whose origin is another remote all fall back to
//! the per-repo read, so the decisions are the per-repo read's.

use crate::steps::Step;
use crate::Tick;
use cel_format::json::{self, Value};
use std::collections::BTreeMap;

/// A GitHub repo as `forge_repo` describes it, and the account that reads it.
struct Repo {
    wsdir: String,
    repo: String,
    owner: String,
    name: String,
}

/// What `forge_repo <wsdir> <repo> <wsdir>/repos/<repo>` says, when GitHub.
fn github_of(t: &mut Tick, wsdir: &str, repo: &str) -> Step<Option<(String, String)>> {
    let dir = format!("{wsdir}/repos/{repo}");
    // kept in the tick's shell, for the sweeps' own reads of the same repo
    t.ok(&["forge_repo_keep", wsdir, repo, &dir])?;
    let r = t.ask_quiet_env(crate::REUSE, &["forge_repo", wsdir, repo, &dir])?;
    if !r.ok() {
        return Ok(None);
    }
    let Ok(d) = json::parse(&r.out) else {
        return Ok(None);
    };
    if d.get_str("provider") != Some("github") {
        return Ok(None);
    }
    match (d.get_str("owner"), d.get_str("repo")) {
        (Some(o), Some(n)) if !o.is_empty() && !n.is_empty() => {
            Ok(Some((o.to_string(), n.to_string())))
        }
        _ => Ok(None),
    }
}

/// The repos grouped by the gh account `_forge_gh` reads them as.
fn by_account(t: &mut Tick, wanted: &[(String, String)]) -> Step<BTreeMap<String, Vec<Repo>>> {
    let mut groups: BTreeMap<String, Vec<Repo>> = BTreeMap::new();
    for (wsdir, repo) in wanted {
        let Some((owner, name)) = github_of(t, wsdir, repo)? else {
            continue;
        };
        let account = t.ask_quiet(&["ws_github_user", wsdir])?.out;
        groups.entry(account).or_default().push(Repo {
            wsdir: wsdir.clone(),
            repo: repo.clone(),
            owner,
            name,
        });
    }
    Ok(groups)
}

/// One query through the account's `_forge_gh`, with `env` set for it; the
/// `data` object, or None. A field GitHub refused (a repo this account
/// cannot read) is null in a `data` that still answers the rest, and gh then
/// exits non-zero: the rest is used, the refused field read per repo as
/// before.
fn graphql(t: &mut Tick, env: &[(&str, &str)], wsdir: &str, query: &str) -> Step<Option<Value>> {
    let r = t.ask_quiet_env(
        env,
        &[
            "_solo_forge",
            "_forge_gh",
            wsdir,
            "api",
            "graphql",
            "-f",
            &format!("query={query}"),
        ],
    )?;
    Ok(json::parse(&r.out)
        .ok()
        .and_then(|v| v.get("data").cloned())
        .filter(|d| matches!(d, Value::Obj(_))))
}

/// What the sweeps read of a PR - gh's `pr list --json` fields for them -
/// and nothing heavier (no review bodies).
const PR_FIELDS: &str = "number state headRefOid headRefName baseRefName isDraft mergeable \
mergeStateStatus mergedAt closedAt url createdAt updatedAt reviewDecision \
author { __typename login ... on User { id name } ... on Bot { id } } \
labels(first: 100) { nodes { id name } } \
reviews(first: 100) { nodes { id author { login } submittedAt state commit { oid } } } \
commits(last: 1) { nodes { commit { statusCheckRollup { contexts(first: 100) { nodes { __typename \
... on CheckRun { name status conclusion startedAt completedAt detailsUrl checkSuite { workflowRun { workflow { name } } } } \
... on StatusContext { context state targetUrl createdAt } } } } } } }";

fn repo_ref(r: &Repo) -> String {
    format!(
        "repository(owner: {}, name: {})",
        json::quote(&r.owner),
        json::quote(&r.name)
    )
}

/// `{ ... }` of a connection page: `after` when following one.
fn page(after: Option<&str>) -> String {
    match after {
        Some(c) => format!("first: 100, after: {}", json::quote(c)),
        None => "first: 100".to_string(),
    }
}

/// The tick's listing for every GitHub repo of every workspace, as the review
/// sweep asks for it at the top of the tick. The solo sweep asks for it too
/// when the tick has not (a `--step solo_sweep` run by hand), so its look
/// reads the same listing either way. `prefetched` records that it was asked.
pub(crate) fn prefetch_all(t: &mut Tick) -> Step<()> {
    let mut wanted = Vec::new();
    for ws in t.registry_names()? {
        let Some(wsdir) = t.registry_path(&ws)? else {
            continue;
        };
        if std::path::Path::new(&format!("{wsdir}/workspace.yaml")).is_file() {
            for repo in t.words(&["ws_repo_names", &wsdir])? {
                wanted.push((wsdir.clone(), repo));
            }
        }
    }
    t.prefetched = true;
    prefetch_prs(t, &wanted)
}

/// THE OPEN PRS: one query per account, holding for every repo and every
/// author `solo_pr_list_authors` names for it the very search `gh pr list
/// --repo <r> --state open --author <a> --limit 50` makes, each under an
/// alias of its own; each repo's results are handed to `solo_owned_prs_put`.
/// A repo any of whose searches the answer leaves out (the forge refused
/// it) is left to the per-repo read, which says so as it always did.
pub(crate) fn prefetch_prs(t: &mut Tick, wanted: &[(String, String)]) -> Step<()> {
    for (_, all) in by_account(t, wanted)? {
        for repos in all.chunks(PER_QUERY) {
            prs_of(t, repos)?;
        }
    }
    Ok(())
}

/// Repos per query: fifty PRs each with a hundred labels, reviews and checks,
/// per author, stays well inside GitHub's node limit at this many.
const PER_QUERY: usize = 12;

fn prs_of(t: &mut Tick, repos: &[Repo]) -> Step<()> {
    let Some(first) = repos.first() else {
        return Ok(());
    };
    let call_dir = first.wsdir.clone();
    let mut authors: Vec<Vec<String>> = Vec::with_capacity(repos.len());
    for r in repos {
        authors.push(
            t.ask_quiet(&["solo_pr_list_authors", &r.wsdir, &r.repo])?
                .out
                .lines()
                .filter(|a| !a.is_empty())
                .map(str::to_string)
                .collect(),
        );
    }
    let mut q = String::from("query { ");
    for (i, r) in repos.iter().enumerate() {
        for (j, a) in authors[i].iter().enumerate() {
            let search = format!(
                "repo:{}/{} is:pr is:open author:{a} sort:created-desc",
                r.owner, r.name
            );
            q.push_str(&format!(
                "s{i}_{j}: search(query: {}, type: ISSUE, first: 50) {{ nodes {{ ... on PullRequest {{ {PR_FIELDS} }} }} }} ",
                json::quote(&search)
            ));
        }
    }
    q.push('}');
    let Some(data) = graphql(t, &[], &call_dir, &q)? else {
        return Ok(());
    };
    'repo: for (i, r) in repos.iter().enumerate() {
        let mut prs: Vec<Value> = Vec::new();
        for j in 0..authors[i].len() {
            let Some(Value::Arr(ns)) = data.get(&format!("s{i}_{j}")).and_then(|s| s.get("nodes"))
            else {
                continue 'repo;
            };
            prs.extend(ns.iter().filter_map(gh_pr_list_json));
        }
        let listing = Value::Arr(prs).compact();
        if t.ok_env(
            crate::REUSE,
            &["solo_owned_prs_put", &r.wsdir, &r.repo, &listing],
        )? {
            t.listed
                .insert(format!("{}\x1f{}", r.wsdir, r.repo), listing);
        }
    }
    Ok(())
}

fn s(v: Option<&Value>) -> Value {
    v.cloned().unwrap_or(Value::Null)
}

/// One PR node as `gh pr list --json` gives it: the author's login as gh
/// shows it (`app/<name>` for an App), an absent review decision as "",
/// labels, reviews and the last commit's check rollup flattened to arrays.
pub(crate) fn gh_pr_list_json(n: &Value) -> Option<Value> {
    if !matches!(n.get("number"), Some(Value::Num(_))) {
        return None;
    }
    let author = match n.get("author") {
        Some(a @ Value::Obj(_)) => {
            let bot = a.get_str("__typename") == Some("Bot");
            let login = a.get_str("login").unwrap_or("");
            let mut o = vec![
                ("id".to_string(), s(a.get("id"))),
                ("is_bot".to_string(), Value::Bool(bot)),
                (
                    "login".to_string(),
                    Value::str(if bot {
                        format!("app/{login}")
                    } else {
                        login.to_string()
                    }),
                ),
            ];
            if let Some(nm) = a.get("name") {
                o.push(("name".to_string(), nm.clone()));
            }
            Value::Obj(o)
        }
        _ => Value::obj([("login", Value::str("ghost"))]),
    };
    let nodes = |v: Option<&Value>| match v.and_then(|c| c.get("nodes")) {
        Some(Value::Arr(a)) => a.clone(),
        _ => Vec::new(),
    };
    let rollup: Vec<Value> = nodes(n.get("commits"))
        .first()
        .and_then(|c| c.get("commit"))
        .and_then(|c| c.get("statusCheckRollup"))
        .map(|r| nodes(r.get("contexts")))
        .unwrap_or_default()
        .into_iter()
        .map(|c| {
            if c.get_str("__typename") == Some("StatusContext") {
                Value::obj([
                    ("__typename", Value::str("StatusContext")),
                    ("context", s(c.get("context"))),
                    ("startedAt", s(c.get("createdAt"))),
                    ("state", s(c.get("state"))),
                    ("targetUrl", s(c.get("targetUrl"))),
                ])
            } else {
                let wf = c
                    .get("checkSuite")
                    .and_then(|x| x.get("workflowRun"))
                    .and_then(|x| x.get("workflow"))
                    .and_then(|x| x.get("name"))
                    .cloned()
                    .unwrap_or(Value::str(""));
                Value::obj([
                    ("__typename", Value::str("CheckRun")),
                    ("completedAt", s(c.get("completedAt"))),
                    ("conclusion", s(c.get("conclusion"))),
                    ("detailsUrl", s(c.get("detailsUrl"))),
                    ("name", s(c.get("name"))),
                    ("startedAt", s(c.get("startedAt"))),
                    ("status", s(c.get("status"))),
                    ("workflowName", wf),
                ])
            }
        })
        .collect();
    let decision = match n.get("reviewDecision") {
        Some(Value::Null) | None => Value::str(""),
        Some(v) => v.clone(),
    };
    let reviews: Vec<Value> = nodes(n.get("reviews"));
    let labels: Vec<Value> = nodes(n.get("labels"));
    let mut o = Vec::new();
    for k in [
        "number",
        "state",
        "headRefOid",
        "headRefName",
        "baseRefName",
        "isDraft",
        "mergeable",
        "mergeStateStatus",
        "mergedAt",
        "closedAt",
        "url",
        "createdAt",
        "updatedAt",
    ] {
        o.push((k.to_string(), s(n.get(k))));
    }
    o.push(("author".into(), author));
    o.push(("labels".into(), Value::Arr(labels)));
    o.push(("reviewDecision".into(), decision));
    o.push(("reviews".into(), Value::Arr(reviews)));
    o.push(("statusCheckRollup".into(), Value::Arr(rollup)));
    Some(Value::Obj(o))
}

/// THE BRANCH HEADS of each listed repo whose checkout's `origin` is the
/// GitHub repo `forge_repo` names: `<sha>\trefs/heads/<name>` lines, by repo
/// name. One query per account (more pages as needed), asked with `env` set
/// for it (the caller's choice of the workspace's own token); a repo left
/// out is for `git ls-remote` as before.
pub(crate) fn heads(
    t: &mut Tick,
    env: &[(&str, &str)],
    wsdir: &str,
    repos: &[String],
) -> Step<BTreeMap<String, String>> {
    let wanted: Vec<(String, String)> = repos
        .iter()
        .map(|r| (wsdir.to_string(), r.clone()))
        .collect();
    let mut out = BTreeMap::new();
    for (_, all) in by_account(t, &wanted)? {
        // only a checkout whose origin IS that repo: ls-remote asks origin
        let mut mine = Vec::new();
        for r in all {
            if origin_is(t, &r)? {
                mine.push(r);
            }
        }
        for repos in mine.chunks(PER_QUERY) {
            heads_of(t, env, repos, &mut out)?;
        }
    }
    Ok(out)
}

fn heads_of(
    t: &mut Tick,
    env: &[(&str, &str)],
    repos: &[Repo],
    out: &mut BTreeMap<String, String>,
) -> Step<()> {
    {
        let Some(first) = repos.first() else {
            return Ok(());
        };
        let call_dir = first.wsdir.clone();
        let mut lines: Vec<String> = vec![String::new(); repos.len()];
        let mut ok = vec![true; repos.len()];
        let mut cursor: Vec<Option<String>> = vec![None; repos.len()];
        let mut todo: Vec<usize> = (0..repos.len()).collect();
        while !todo.is_empty() {
            let mut q = String::from("query { ");
            for &i in &todo {
                q.push_str(&format!(
                    "r{i}: {} {{ refs(refPrefix: \"refs/heads/\", {}) {{ pageInfo {{ hasNextPage endCursor }} nodes {{ name target {{ oid }} }} }} }} ",
                    repo_ref(&repos[i]),
                    page(cursor[i].as_deref())
                ));
            }
            q.push('}');
            let Some(data) = graphql(t, env, &call_dir, &q)? else {
                todo.iter().for_each(|&i| ok[i] = false);
                break;
            };
            let mut next = Vec::new();
            for &i in &todo {
                let conn = data.get(&format!("r{i}")).and_then(|r| r.get("refs"));
                let Some(Value::Arr(ns)) = conn.and_then(|c| c.get("nodes")) else {
                    ok[i] = false;
                    continue;
                };
                for n in ns {
                    let (Some(name), Some(oid)) = (
                        n.get_str("name"),
                        n.get("target").and_then(|x| x.get_str("oid")),
                    ) else {
                        ok[i] = false;
                        continue;
                    };
                    lines[i].push_str(&format!("{oid}\trefs/heads/{name}\n"));
                }
                let info = conn.and_then(|c| c.get("pageInfo"));
                if info.and_then(|p| p.get("hasNextPage")) == Some(&Value::Bool(true)) {
                    match info.and_then(|p| p.get_str("endCursor")) {
                        Some(c) => {
                            cursor[i] = Some(c.to_string());
                            next.push(i);
                        }
                        None => ok[i] = false,
                    }
                }
            }
            todo = next;
        }
        for (i, r) in repos.iter().enumerate() {
            if ok[i] {
                // `$(...)` strips the trailing newline, as the caller's did
                let l = std::mem::take(&mut lines[i]);
                out.insert(r.repo.clone(), l.trim_end_matches('\n').to_string());
            }
        }
    }
    Ok(())
}

/// Is `<wsdir>/repos/<repo>`'s origin the GitHub repo `forge_repo` named?
/// The same `github_slug_from_url` rule reads both, case-insensitively, as
/// GitHub names are.
fn origin_is(t: &mut Tick, r: &Repo) -> Step<bool> {
    let o = std::process::Command::new("git")
        .args(["-C", &format!("{}/repos/{}", r.wsdir, r.repo)])
        .args(["remote", "get-url", "origin"])
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output();
    let Ok(o) = o else { return Ok(false) };
    if !o.status.success() {
        return Ok(false);
    }
    let url = String::from_utf8_lossy(&o.stdout).trim_end().to_string();
    let alias = t.ask_quiet(&["ws_github_ssh_host", &r.wsdir])?.out;
    let slug = t.ask_quiet(&["github_slug_from_url", &url, &alias])?;
    Ok(slug.ok()
        && slug
            .out
            .eq_ignore_ascii_case(&format!("{}/{}", r.owner, r.name)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_node_reads_as_gh_pr_list_does() {
        let n = json::parse(
            r#"{"number":7,"state":"OPEN","headRefOid":"h","headRefName":"b","isDraft":false,
            "reviewDecision":null,"author":{"__typename":"Bot","login":"helper","id":"x"},
            "labels":{"nodes":[{"name":"hold"}]},
            "reviews":{"nodes":[{"state":"APPROVED","commit":{"oid":"h"}}]},
            "commits":{"nodes":[{"commit":{"statusCheckRollup":{"contexts":{"nodes":[
              {"__typename":"CheckRun","name":"ci","conclusion":"FAILURE","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},
              {"__typename":"StatusContext","context":"x","state":"ERROR","createdAt":"t"}]}}}}]}}"#,
        )
        .unwrap();
        let p = gh_pr_list_json(&n).unwrap();
        assert_eq!(
            p.get("author").unwrap().get_str("login"),
            Some("app/helper")
        );
        assert_eq!(p.get_str("reviewDecision"), Some(""));
        let Some(Value::Arr(r)) = p.get("statusCheckRollup") else {
            panic!()
        };
        assert_eq!(r[0].get_str("workflowName"), Some("CI"));
        assert_eq!(r[1].get_str("startedAt"), Some("t"));
        assert_eq!(p.get("labels").unwrap().compact(), r#"[{"name":"hold"}]"#);
        assert!(gh_pr_list_json(&json::parse(r#"{"number":"7"}"#).unwrap()).is_none());
    }
}
