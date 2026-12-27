//! ONE GRAPHQL QUERY PER GH ACCOUNT PER TICK, for what the sweeps read from
//! GitHub. The bash listed each repo's open PRs with one `gh pr list
//! --author <a>` per author per repo, and the ready-ticket sweep listed each
//! repo's branches with one `git ls-remote` per repo, about 2.4 s apiece.
//! Here every GitHub repo an account reaches is asked in one aliased query,
//! sent through `_forge_gh` (lib/forge.sh) - the trusted gh, the workspace's
//! account and its token stay bash's rule - and the answer is handed back
//! in the shape the per-repo read produced:
//!   - open PRs: each repo's own (its authors from the workspace file: `@me`,
//!     being the account's viewer, and the logins its `pr_authors` lists), cut
//!     here (`cut_of`) into the forge's fields and gh's `pr list --json` fields,
//!     given to `solo_owned_prs_put`, so the review sweep's and the solo sweep's
//!     `solo_owned_prs_load` answer from them for the rest of the tick;
//!   - the repos' settings - names, url, forge, host, the account and the ssh
//!     alias - are read from each workspace file as JSON, once per pass
//!     (`Tick::workspace_json`), and a plain GitHub remote's forge answer is
//!     kept for the tick as forge_repo_keep keeps one (`forge_repo_put`); a
//!     shape the JSON does not read plainly is asked of the bridge, as before.
//!   - branch heads: `<sha>\trefs/heads/<name>` lines, as `git ls-remote
//!     --heads origin` prints them, for a repo whose checkout's origin is
//!     that same GitHub repo.
//!
//! NOTHING IS CACHED ACROSS TICKS. GitHub does not move a PR's updatedAt when
//! a check finishes, so a rollup kept by updatedAt would hold a red gate back
//! from its nudge; and checking freshness would cost the same one query.
//!
//! ANYTHING NOT ANSWERED HERE IS READ AS BEFORE: a repo that is not on
//! GitHub (or that the file does not declare plainly), a query that fails, a
//! repo the answer leaves out or that does not convert, and a checkout whose
//! origin is another remote all fall back to the per-repo read, so the
//! decisions are the per-repo read's.

use crate::steps::{wsyaml, Step};
use crate::Tick;
use cel_format::json::{self, Value};
use std::cmp::Ordering;
use std::collections::BTreeMap;
use std::rc::Rc;

/// A repo the prefetch asks about: its workspace and name, and the workspace's file as JSON
/// when this pass read it (None: the bridge's readers answer each question, as they did).
struct Want {
    wsdir: String,
    repo: String,
    root: Option<Rc<Value>>,
}

/// A GitHub repo as `forge_repo` describes it, the account that reads it, and the
/// workspace's JSON its repo settings and authors are read from (None: the bridge's).
struct Repo {
    wsdir: String,
    repo: String,
    owner: String,
    name: String,
    root: Option<Rc<Value>>,
}

/// What `forge_repo <wsdir> <repo> <wsdir>/repos/<repo>` says, when GitHub. A repo the file
/// declares plainly as GitHub is answered from the file's JSON (github_plain) and kept for the
/// tick the way forge_repo_keep keeps an answer; any other repo is asked of the bridge.
fn github_of(t: &mut Tick, w: &Want) -> Step<Option<(String, String)>> {
    let dir = format!("{}/repos/{}", w.wsdir, w.repo);
    if let Some(p) = w.root.as_deref().and_then(|j| github_plain(j, &w.repo)) {
        if t.ok(&["forge_repo_put", &w.wsdir, &w.repo, &dir, &p.json])? {
            return Ok(Some((p.owner, p.name)));
        }
    }
    // kept in the tick's shell, for the sweeps' own reads of the same repo
    t.ok(&["forge_repo_keep", &w.wsdir, &w.repo, &dir])?;
    let r = t.ask_quiet_env(crate::REUSE, &["forge_repo", &w.wsdir, &w.repo, &dir])?;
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

/// The repos grouped by the gh account `_forge_gh` reads them as (`ws_github_user`, from the
/// file's JSON when it reads plainly).
fn by_account(t: &mut Tick, wanted: &[Want]) -> Step<BTreeMap<String, Vec<Repo>>> {
    let mut groups: BTreeMap<String, Vec<Repo>> = BTreeMap::new();
    for w in wanted {
        let Some((owner, name)) = github_of(t, w)? else {
            continue;
        };
        let account = match w
            .root
            .as_deref()
            .and_then(|j| wsyaml::github_text(j, "user"))
        {
            Some(a) => a,
            None => t.ask_quiet(&["ws_github_user", &w.wsdir])?.out,
        };
        groups.entry(account).or_default().push(Repo {
            wsdir: w.wsdir.clone(),
            repo: w.repo.clone(),
            owner,
            name,
            root: w.root.clone(),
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
            // the file as JSON, once per pass; a doubt names the repos through the bridge's own reader
            let root = t.workspace_json(&wsdir)?;
            let names = match root.as_deref().and_then(wsyaml::repo_names) {
                Some(n) => n,
                None => t.words(&["ws_repo_names", &wsdir])?,
            };
            for repo in names {
                wanted.push(Want {
                    wsdir: wsdir.clone(),
                    repo,
                    root: root.clone(),
                });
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
fn prefetch_prs(t: &mut Tick, wanted: &[Want]) -> Step<()> {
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
        // solo_pr_list_authors: @me, then the logins the repo lists (from the file's JSON when it reads plainly)
        let listed = r
            .root
            .as_deref()
            .and_then(|j| wsyaml::pr_authors(j, &r.repo));
        authors.push(match listed {
            Some(extra) => std::iter::once("@me".to_string()).chain(extra).collect(),
            None => t
                .ask_quiet(&["solo_pr_list_authors", &r.wsdir, &r.repo])?
                .out
                .lines()
                .filter(|a| !a.is_empty())
                .map(str::to_string)
                .collect(),
        });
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
    for (i, r) in repos.iter().enumerate() {
        let Some(cut) = cut_of(&data, i, authors[i].len()) else {
            continue;
        };
        if t.ok_env(
            crate::REUSE,
            &["solo_owned_prs_put", &r.wsdir, &r.repo, &cut.forge, &cut.gh],
        )? {
            t.listed
                .insert(format!("{}\x1f{}", r.wsdir, r.repo), cut.listing);
        }
    }
    Ok(())
}

/// One repo's listing, cut from the one GraphQL answer: `listing` is the PRs the repo's
/// searches gave, compact (what the stamps read); `gh` is the same PRs as the shell's
/// `solo_owned_prs_put` keeps them, one of each number, newest first, in gh's fields; and
/// `forge` is each of those as `gh_pr` gives it (lib/forge.sh `_FORGE_JQ_GH`).
struct Cut {
    listing: String,
    gh: String,
    forge: String,
}

/// The cut of repo `i`'s searches `s<i>_<j>` (one per author, `searches` of them). None where
/// one search is missing or null (the forge left it out: the repo is read per repo, as before)
/// or where a PR does not convert, which is the shell's jq failing: the repo is not kept.
fn cut_of(data: &Value, i: usize, searches: usize) -> Option<Cut> {
    let mut prs: Vec<Value> = Vec::new();
    for j in 0..searches {
        let Some(Value::Arr(ns)) = data.get(&format!("s{i}_{j}")).and_then(|s| s.get("nodes"))
        else {
            return None;
        };
        prs.extend(ns.iter().filter_map(gh_pr_list_json));
    }
    let listing = Value::Arr(prs.clone()).compact();
    let gh = newest_unique(prs);
    let forge = gh.iter().map(forge_pr).collect::<Option<Vec<Value>>>()?;
    Some(Cut {
        listing,
        gh: Value::Arr(gh).compact(),
        forge: Value::Arr(forge).compact(),
    })
}

/// jq's `unique_by(.number) | reverse`: one PR of each number (the first the searches gave),
/// the highest number first.
fn newest_unique(mut prs: Vec<Value>) -> Vec<Value> {
    let num = |v: &Value| match v.get("number") {
        Some(Value::Num(n)) => n.parse::<f64>().unwrap_or(f64::NAN),
        _ => f64::NAN,
    };
    // a stable sort keeps the first of each number first; dedup keeps that one
    prs.sort_by(|a, b| num(a).partial_cmp(&num(b)).unwrap_or(Ordering::Equal));
    prs.dedup_by(|later, kept| num(later) == num(kept));
    prs.reverse();
    prs
}

/// jq's `gh_pr` (lib/forge.sh `_FORGE_JQ_GH`): one PR in the forge's fields, with the same
/// empty-is-null rule and the same mergeable words. None where jq would fail: a state or an
/// author that is not text or an object.
fn forge_pr(p: &Value) -> Option<Value> {
    if !matches!(p.get("number"), Some(Value::Num(_))) {
        return None;
    }
    let state = match p.get("state") {
        None | Some(Value::Null) => Value::Null,
        Some(Value::Str(s)) if s.is_empty() => Value::Null,
        Some(Value::Str(s)) => Value::str(s.to_ascii_lowercase()),
        Some(_) => return None,
    };
    let login = match p.get("author") {
        None | Some(Value::Null) => Value::Null,
        Some(a @ Value::Obj(_)) => blank_null(a.get("login")),
        Some(_) => return None,
    };
    let draft = match p.get("isDraft") {
        Some(Value::Bool(b)) => Value::Bool(*b),
        _ => Value::Null,
    };
    let mergeable = match (p.get_str("mergeable"), p.get_str("mergeStateStatus")) {
        (Some("CONFLICTING"), _) => "conflicting",
        (Some("MERGEABLE"), Some("BEHIND")) => "behind",
        (Some("MERGEABLE"), _) => "clean",
        _ => "unknown",
    };
    Some(Value::obj([
        ("number", p.get("number").cloned().unwrap_or(Value::Null)),
        ("title", blank_null(p.get("title"))),
        ("state", state),
        ("head_sha", blank_null(p.get("headRefOid"))),
        ("head_ref", blank_null(p.get("headRefName"))),
        ("base_ref", blank_null(p.get("baseRefName"))),
        ("author", login),
        ("draft", draft),
        ("mergeable", Value::str(mergeable)),
        ("created_at", blank_null(p.get("createdAt"))),
        ("updated_at", blank_null(p.get("updatedAt"))),
        ("merged_at", blank_null(p.get("mergedAt"))),
        ("closed_at", blank_null(p.get("closedAt"))),
        ("url", blank_null(p.get("url"))),
        ("body", blank_null(p.get("body"))),
        ("labels", Value::Arr(label_names(p.get("labels")))),
    ]))
}

/// jq's `_s`: an absent, null or empty value is null; anything else is itself.
fn blank_null(v: Option<&Value>) -> Value {
    match v {
        None | Some(Value::Null) => Value::Null,
        Some(Value::Str(s)) if s.is_empty() => Value::Null,
        Some(v) => v.clone(),
    }
}

/// `[(.labels // [])[]? | .name? | strings]`: the names that are text, in order.
fn label_names(v: Option<&Value>) -> Vec<Value> {
    let items: Vec<&Value> = match v {
        None | Some(Value::Null) | Some(Value::Bool(false)) => Vec::new(),
        Some(Value::Arr(a)) => a.iter().collect(),
        Some(Value::Obj(o)) => o.iter().map(|(_, x)| x).collect(),
        Some(_) => Vec::new(),
    };
    items
        .into_iter()
        .filter_map(|l| match l.get("name") {
            Some(n @ Value::Str(_)) => Some(n.clone()),
            _ => None,
        })
        .collect()
}

/// What `forge_repo` says of a repo the file declares plainly as GitHub: its owner and name,
/// and the JSON `forge_repo` prints for it (the tick keeps that answer).
struct Plain {
    owner: String,
    name: String,
    json: String,
}

/// `forge_repo` (lib/workspace.sh) for a repo whose url is a GitHub remote and whose `forge`
/// is github or unset and whose `host` is github.com or unset. Anything else - no url (the
/// checkout's origin is read), a Forgejo or unknown forge, a host that is not GitHub's, a url
/// that is not a remote this plane reads - is None, and the bridge's forge_repo answers it.
fn github_plain(root: &Value, repo: &str) -> Option<Plain> {
    let url = wsyaml::repo_text(root, repo, "url")?;
    let forge = wsyaml::repo_text(root, repo, "forge")?;
    let host = wsyaml::repo_text(root, repo, "host")?;
    let alias = wsyaml::github_text(root, "ssh_host")?;
    if url.is_empty()
        || !(forge.is_empty() || forge == "github")
        || !(host.is_empty() || host == "github.com")
    {
        return None;
    }
    let (owner, name) = github_slug(&forge_url(&url)?, &alias)?;
    let ssh_host = if alias.is_empty() {
        "github.com"
    } else {
        &alias
    };
    let path = format!("{owner}/{name}");
    let json = Value::obj([
        ("provider", Value::str("github")),
        ("host", Value::str("github.com")),
        ("owner", Value::str(owner.as_str())),
        ("repo", Value::str(name.as_str())),
        ("ssh_host", Value::str(ssh_host)),
        ("web_url", Value::str(format!("https://github.com/{path}"))),
        (
            "api_url",
            Value::str(format!("https://api.github.com/repos/{path}")),
        ),
    ])
    .compact();
    Some(Plain { owner, name, json })
}

/// `forge_url_parse` (lib/workspace.sh): a remote url's scheme, user, host, port and path (its
/// owner/name, one trailing .git removed). Plain ASCII only; anything else is None.
struct Url<'a> {
    scheme: &'static str,
    user: &'a str,
    host: &'a str,
    port: &'a str,
    path: &'a str,
}

/// A non-empty run of letters and digits, and the `extra` bytes the grammar allows in it.
fn class(s: &str, extra: &[u8]) -> bool {
    !s.is_empty()
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || extra.contains(&b))
}

/// `host[:port]` where the port is digits only: the host and the port's text ("" when none).
fn host_port(hp: &str) -> Option<(&str, &str)> {
    match hp.split_once(':') {
        Some((h, p)) if !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit()) => Some((h, p)),
        Some(_) => None,
        None => Some((hp, "")),
    }
}

fn forge_url(u: &str) -> Option<Url<'_>> {
    if !u.bytes().all(|b| (0x21..=0x7e).contains(&b)) {
        return None;
    }
    let (scheme, user, host, port, path) = if let Some(rest) = u.strip_prefix("https://") {
        let (hp, path) = rest.split_once('/')?;
        let (host, port) = host_port(hp)?;
        if !class(host, b".-") {
            return None;
        }
        ("https", "", host, port, path)
    } else if let Some(rest) = u.strip_prefix("ssh://") {
        let (ua, path) = rest.split_once('/')?;
        let (user, hp) = ua.split_once('@')?;
        let (host, port) = host_port(hp)?;
        if !class(user, b"._-") || !class(host, b"._-") {
            return None;
        }
        ("ssh", user, host, port, path)
    } else if !u.contains("://") {
        let (user, rest) = u.split_once('@')?;
        let (host, path) = rest.split_once(':')?;
        if !class(user, b"._-") || !class(host, b"._-") {
            return None;
        }
        ("scp", user, host, "", path)
    } else {
        return None;
    };
    let path = path.strip_suffix(".git").unwrap_or(path);
    let (owner, name) = path.split_once('/')?;
    if !class(owner, b"._-") || !class(name, b"._-") {
        return None;
    }
    Some(Url {
        scheme,
        user,
        host,
        port,
        path,
    })
}

/// `github_slug_from_url` (lib/workspace.sh): the owner and name of a GitHub remote. The host
/// is github.com exactly, or the workspace's ssh alias for an scp url; an ssh or https url
/// carries no port, and an scp or ssh url's user is git.
fn github_slug(u: &Url<'_>, alias: &str) -> Option<(String, String)> {
    let github = match u.scheme {
        "scp" => {
            u.user == "git" && (u.host == "github.com" || (!alias.is_empty() && u.host == alias))
        }
        "ssh" => u.user == "git" && u.host == "github.com" && u.port.is_empty(),
        "https" => u.host == "github.com" && u.port.is_empty(),
        _ => false,
    };
    if !github {
        return None;
    }
    let (owner, name) = u.path.split_once('/')?;
    Some((owner.to_string(), name.to_string()))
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
    let wanted: Vec<Want> = repos
        .iter()
        .map(|r| Want {
            wsdir: wsdir.to_string(),
            repo: r.clone(),
            root: None,
        })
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
    use std::process::Stdio;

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

    /// The root of the repo the bash libraries are read from, for the shell judge.
    const ROOT: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../../../");

    /// One workspace file in a scratch folder, read by the shell both ways: its JSON as `_yqr -c .` reads
    /// it, and `forge_repo`'s printed answer for the repo (None where the shell refuses it).
    fn shell_forge(yaml: &str, repo: &str) -> (Option<Value>, Option<String>) {
        let tag = yaml
            .bytes()
            .fold(0u64, |h, b| h.wrapping_mul(31).wrapping_add(b as u64));
        let d =
            std::env::temp_dir().join(format!("cel-steward-forge-{}-{}", std::process::id(), tag));
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(d.join("workspace.yaml"), yaml).unwrap();
        let script = r#"CEL_ROOT="$1"; ws="$2"; r="$3"
. "$CEL_ROOT/lib/review-policy.sh" || exit 3
printf 'J\t%s\n' "$(_yqr -c . "$ws/workspace.yaml" 2>/dev/null)"
if out="$(forge_repo "$ws" "$r" "$ws/repos/$r" 2>/dev/null)"; then printf 'F\t%s\n' "$out"; fi
"#;
        let out = std::process::Command::new("/bin/bash")
            .arg("-c")
            .arg(script)
            .arg("probe")
            .arg(ROOT)
            .arg(&d)
            .arg(repo)
            .output()
            .unwrap();
        assert!(
            out.status.code() != Some(3),
            "the shell libraries did not source"
        );
        let text = String::from_utf8_lossy(&out.stdout).to_string();
        let _ = std::fs::remove_dir_all(&d);
        let json = text
            .lines()
            .find_map(|l| l.strip_prefix("J\t"))
            .and_then(|j| json::parse(j).ok());
        let forge = text
            .lines()
            .find_map(|l| l.strip_prefix("F\t"))
            .map(str::to_string);
        (json, forge)
    }

    /// `github_plain` answers the remotes `forge_repo` answers as GitHub, with the same JSON, and doubts
    /// every other shape; a plain GitHub remote never doubts.
    #[test]
    fn a_plain_github_repo_gets_forge_repos_answer() {
        let cases: &[(&str, bool, &str)] = &[
            ("scp", true, "repos:\n  - name: widget\n    url: \"git@github.com:someone/widget.git\"\n"),
            ("https", true, "repos:\n  - name: widget\n    url: \"https://github.com/someone/widget\"\n"),
            ("ssh", true, "repos:\n  - name: widget\n    url: \"ssh://git@github.com/someone/widget.git\"\n"),
            ("declared", true, "repos:\n  - name: widget\n    url: \"git@github.com:someone/widget\"\n    forge: github\n    host: github.com\n"),
            ("alias", true, "github:\n  ssh_host: gh-alias\nrepos:\n  - name: widget\n    url: \"git@gh-alias:someone/widget.git\"\n"),
            ("alias_on_github_com", true, "github:\n  ssh_host: gh-alias\nrepos:\n  - name: widget\n    url: \"git@github.com:someone/widget.git\"\n"),
            ("dot_git_twice", true, "repos:\n  - name: widget\n    url: \"git@github.com:someone/widget.git.git\"\n"),
            ("forgejo", false, "repos:\n  - name: widget\n    url: \"git@forge.example:someone/widget.git\"\n    forge: forgejo\n    host: forge.example\n"),
            ("undeclared_host", false, "repos:\n  - name: widget\n    url: \"git@forge.example:someone/widget.git\"\n"),
            ("evil_host", false, "repos:\n  - name: widget\n    url: \"git@evilgithub.com:someone/widget.git\"\n"),
            ("https_port", false, "repos:\n  - name: widget\n    url: \"https://github.com:443/someone/widget\"\n"),
            ("path_depth", false, "repos:\n  - name: widget\n    url: \"https://github.com/someone/widget/x\"\n"),
            ("no_url", false, "repos:\n  - name: widget\n"),
            ("host_other", false, "repos:\n  - name: widget\n    url: \"git@github.com:someone/widget.git\"\n    host: forge.example\n"),
            ("github_on_other_host", false, "repos:\n  - name: widget\n    url: \"git@forge.example:someone/widget.git\"\n    forge: github\n"),
            ("ssh_port", false, "repos:\n  - name: widget\n    url: \"ssh://git@github.com:22/someone/widget.git\"\n"),
        ];
        for (name, plain, yaml) in cases {
            let (root, shell) = shell_forge(yaml, "widget");
            let root = root.unwrap_or_else(|| panic!("{name}: the file has no JSON"));
            match github_plain(&root, "widget") {
                Some(p) => assert_eq!(
                    shell.as_deref(),
                    Some(p.json.as_str()),
                    "{name}: forge_repo answers otherwise"
                ),
                None => assert!(!plain, "{name}: a plain GitHub remote is doubted"),
            }
        }
    }

    /// The shell's own GitHub PR program, `_FORGE_JQ_GH`, as lib/forge.sh has it.
    fn forge_jq() -> String {
        let out = std::process::Command::new("/bin/bash")
            .arg("-c")
            .arg(r#". "$1/lib/review-policy.sh" || exit 3; printf '%s' "$_FORGE_JQ_GH""#)
            .arg("probe")
            .arg(ROOT)
            .output()
            .unwrap();
        assert!(out.status.success(), "the shell libraries did not source");
        String::from_utf8(out.stdout).unwrap()
    }

    /// `jq -c <program>` over `input`: its value, or None where jq fails.
    fn jq(program: &str, input: &str) -> Option<Value> {
        use std::io::Write;
        let mut child = std::process::Command::new("jq")
            .args(["-c", program])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        child
            .stdin
            .take()
            .unwrap()
            .write_all(input.as_bytes())
            .unwrap();
        let out = child.wait_with_output().unwrap();
        out.status
            .success()
            .then(|| json::parse(&String::from_utf8_lossy(&out.stdout)).unwrap())
    }

    /// One PR node as the GraphQL answer gives it (the fields PR_FIELDS asks for), for a made-up repo.
    fn node(number: u32, login: &str, state: &str) -> String {
        format!(
            concat!(
                r#"{{"number":{n},"state":"{s}","headRefOid":"h{n}","headRefName":"b{n}","baseRefName":"main","#,
                r#""isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"BEHIND","mergedAt":null,"closedAt":null,"#,
                r#""url":"https://github.com/acme-one/widget/pull/{n}","createdAt":"2020-01-01T00:00:00Z","#,
                r#""updatedAt":"2020-01-02T00:00:00Z","reviewDecision":"","author":{{"__typename":"User","login":"{l}"}},"#,
                r#""labels":{{"nodes":[{{"id":"L1","name":"hold"}}]}},"reviews":{{"nodes":[]}},"commits":{{"nodes":[]}}}}"#
            ),
            n = number,
            s = state,
            l = login
        )
    }

    /// The shell's cut of PRs: the listing the steward keeps (compact), jq's `unique_by | reverse`
    /// (solo_owned_prs_put's gh fields) and jq's `map(gh_pr)` (its forge fields), of the nodes given.
    fn judged(prog: &str, nodes: &[String]) -> (String, Value, Value) {
        let gh: Vec<Value> = nodes
            .iter()
            .filter_map(|n| gh_pr_list_json(&json::parse(n).unwrap()))
            .collect();
        let listing = Value::Arr(gh).compact();
        let uniq = jq("unique_by(.number) | reverse", &listing).unwrap();
        let forge = jq(&format!("{prog} map(gh_pr)"), &uniq.compact()).unwrap();
        (listing, uniq, forge)
    }

    /// The forge's PR mapping and the newest-first cut are the shell's jq over PRs of odd shapes: each PR
    /// maps as jq maps it, and a PR jq refuses is refused here too.
    #[test]
    fn the_forge_pr_mapping_and_the_newest_cut_are_the_shells_jq() {
        let prog = forge_jq();
        let nodes = [
            node(12, "someone", "OPEN"),
            node(7, "app/helper", "open"),
            node(12, "dupe", "CLOSED"),
            node(9, "x", ""),
            node(30, "someone", "MERGED"),
        ];
        let (listing, uniq, forge) = judged(&prog, &nodes);
        let gh: Vec<Value> = nodes
            .iter()
            .filter_map(|n| gh_pr_list_json(&json::parse(n).unwrap()))
            .collect();
        assert_eq!(json::parse(&listing).unwrap(), Value::Arr(gh.clone()));
        let cut = newest_unique(gh);
        assert_eq!(Value::Arr(cut.clone()), uniq);
        let mapped: Option<Vec<Value>> = cut.iter().map(forge_pr).collect();
        assert_eq!(Value::Arr(mapped.unwrap()), forge);
        for odd in [
            r#"{"number":1,"state":5}"#,
            r#"{"number":2,"state":true}"#,
            r#"{"number":3,"author":"someone"}"#,
            r#"{"number":4,"author":null,"state":"MERGED","labels":"x","isDraft":"no","mergeable":"CONFLICTING"}"#,
            r#"{"number":5,"labels":[{"name":7},"x",{"name":"ok"}],"title":"","body":null}"#,
            r#"{"number":6,"mergeable":"MERGEABLE","mergeStateStatus":"BEHIND","state":""}"#,
            r#"{"number":7,"author":{"login":""},"createdAt":7}"#,
            r#"{"number":8,"labels":true,"state":"OPEN","mergeable":"UNKNOWN"}"#,
        ] {
            let p = json::parse(odd).unwrap();
            let want = jq(&format!("{prog} gh_pr"), &p.compact());
            assert_eq!(forge_pr(&p), want, "{odd}");
        }
    }

    /// The listing cut of one GraphQL answer, as the steward reads it, against the shell's jq made of the same
    /// PRs: two accounts' answers (one query each), a repo the answer leaves out, an error entry (a search
    /// that came back null), an empty list, and a page that is the limit of the search (50 PRs, not the last).
    #[test]
    fn the_listing_cut_of_one_answer_is_the_shells_jq() {
        let prog = forge_jq();
        let search = |nodes: &[String]| format!(r#"{{"nodes":[{}]}}"#, nodes.join(","));
        // account one: widget's own and its listed author's searches, and an empty repo
        let one = json::parse(&format!(
            r#"{{"s0_0":{},"s0_1":{},"s1_0":{{"nodes":[]}}}}"#,
            search(&[node(12, "someone", "OPEN"), node(7, "someone", "OPEN")]),
            search(&[
                node(12, "app/helper", "OPEN"),
                node(30, "app/helper", "MERGED")
            ]),
        ))
        .unwrap();
        // account two: gadget's search is an error entry, and a repo of it (s1_0) is a page of 50 with more to come
        let page: Vec<String> = (100..150).map(|n| node(n, "someone", "OPEN")).collect();
        let two = json::parse(&format!(
            r#"{{"s0_0":null,"s1_0":{{"nodes":[{}],"pageInfo":{{"hasNextPage":true,"endCursor":"c"}}}}}}"#,
            page.join(",")
        ))
        .unwrap();
        let widget = [
            node(12, "someone", "OPEN"),
            node(7, "someone", "OPEN"),
            node(12, "app/helper", "OPEN"),
            node(30, "app/helper", "MERGED"),
        ];
        let cut = cut_of(&one, 0, 2).expect("widget is listed");
        let (listing, uniq, forge) = judged(&prog, &widget);
        assert_eq!(cut.listing, listing);
        assert_eq!(json::parse(&cut.gh).unwrap(), uniq);
        assert_eq!(json::parse(&cut.forge).unwrap(), forge);
        let empty = cut_of(&one, 1, 1).expect("an empty list is an answer");
        assert_eq!(
            (
                empty.listing.as_str(),
                empty.gh.as_str(),
                empty.forge.as_str()
            ),
            ("[]", "[]", "[]")
        );
        assert!(
            cut_of(&one, 2, 1).is_none(),
            "a repo the answer leaves out is read per repo"
        );
        assert!(
            cut_of(&two, 0, 1).is_none(),
            "an error entry is read per repo"
        );
        assert!(
            cut_of(&two, 2, 1).is_none(),
            "a repo of account two the answer leaves out is read per repo"
        );
        let limit = cut_of(&two, 1, 1).expect("a page of the limit is an answer");
        assert!(matches!(json::parse(&limit.gh), Ok(Value::Arr(a)) if a.len() == 50));
        let (limit_listing, limit_uniq, limit_forge) = judged(&prog, &page);
        assert_eq!(limit.listing, limit_listing);
        assert_eq!(json::parse(&limit.gh).unwrap(), limit_uniq);
        assert_eq!(json::parse(&limit.forge).unwrap(), limit_forge);
    }
}
