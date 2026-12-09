//! ONE GRAPHQL QUERY PER GH ACCOUNT PER SWEEP, for what gc asks GitHub. The
//! bash asked per worktree (`gh pr list --head <branch>`, and the clone's
//! update feed) and per reviewer or review checkout (`gh pr view <n>`), a
//! second or more apiece. Before the row loop every one of them is asked in
//! one aliased query per account, sent as `ws_gh <wsdir> api graphql` - the
//! account [`Gc::gc_gh`] / [`Gc::forge_pr_json`] would have used, as its own gh -
//! and each answer is read here exactly as the per-call read was:
//!   - a worktree's PRs: gh's `pr list --head B --state all --limit 100` is
//!     `pullRequests(headRefName: B, states: [OPEN, CLOSED, MERGED],
//!     first: 100, orderBy: CREATED_AT DESC)` of its base repo, which for a
//!     clone with exactly ONE remote, on GitHub, and no `remote.*.gh-resolved`
//!     is that remote's repo; any other clone is asked as before;
//!   - the clone's feed (the keep cache's quiet rule): its 100 PRs by update;
//!   - a reviewer's or review checkout's PR by number, of the repo
//!     `forge_repo` names.
//!
//! NOTHING IS CACHED ACROSS SWEEPS, and ANYTHING NOT ANSWERED HERE - a failed
//! query, an alias GitHub refused (null in a `data` that answers the rest),
//! a field this query does not fetch - is asked as before, one call at a
//! time, so the decisions are the per-call read's.

use crate::sys::{git, git_status, readlink_f};
use crate::{jq, lines, Gc, R};
use cel_format::json::{self, Value};
use cel_proc::bridge::Reply;
use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};

/// The fields a PR-by-number ask fetches; a lookup asking any other is not
/// answered from the batch.
const PR_FIELDS: [&str; 6] = [
    "closedAt",
    "headRefOid",
    "mergedAt",
    "number",
    "state",
    "url",
];

/// Asks per query: a hundred PR listings of a hundred nodes each stays far
/// inside GitHub's node limit and one argv string.
const PER_QUERY: usize = 100;

const FEED_QUERY: &str = "query($owner: String!, $name: String!) {
      repository(owner: $owner, name: $name) { pullRequests(first: 100, orderBy: {field: UPDATED_AT, direction: DESC}) {
        nodes { headRefName updatedAt } } } }";

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Item {
    Feed,
    Head(String),
    Pr(String),
}

/// One thing to ask of one GitHub repo.
#[derive(Debug, Clone)]
pub(crate) struct Ask {
    pub owner: String,
    pub name: String,
    pub item: Item,
}

/// What this sweep's queries answered.
#[derive(Default)]
pub(crate) struct Forge {
    /// candidate dir -> (its own account, lowercased owner/name) when batched
    dirs: HashMap<String, (String, String)>,
    /// candidate dirs gh certainly cannot ask: their clone's one remote is on
    /// a host gh does not know, so every per-call lookup fails (UNKNOWN)
    dead: std::collections::HashSet<String>,
    /// (account, slug, branch) -> the PR list's nodes
    lists: HashMap<(String, String, String), Value>,
    /// (account, slug) -> the feed's lines
    feeds: HashMap<(String, String), String>,
    /// (account, slug, number) -> the PR node
    prs: HashMap<(String, String, String), Value>,
    /// (wsdir, repo, repodir) -> forge_repo's GitHub (account, lowercased slug)
    github: HashMap<(String, String, String), (String, String)>,
}

fn slug_key(owner: &str, name: &str) -> String {
    format!("{owner}/{name}").to_ascii_lowercase()
}

/// A positive decimal that is a GraphQL Int.
fn pr_number(pr: &str) -> Option<i32> {
    (!pr.starts_with('0') && !pr.is_empty() && pr.bytes().all(|b| b.is_ascii_digit()))
        .then(|| pr.parse::<i32>().ok())
        .flatten()
}

/// One query for `asks` (aliases `r<k>` per repo, `a<i>` per ask) and the
/// repo alias index of each ask.
pub(crate) fn query(asks: &[Ask]) -> (String, Vec<usize>) {
    let mut repos: Vec<(String, String, String)> = Vec::new();
    let mut at = Vec::with_capacity(asks.len());
    for a in asks {
        let k = slug_key(&a.owner, &a.name);
        let i = repos.iter().position(|r| r.0 == k).unwrap_or_else(|| {
            repos.push((k, a.owner.clone(), a.name.clone()));
            repos.len() - 1
        });
        at.push(i);
    }
    let mut q = String::from("query {");
    for (k, (_, owner, name)) in repos.iter().enumerate() {
        q.push_str(&format!(
            " r{k}: repository(owner: {}, name: {}) {{",
            json::quote(owner),
            json::quote(name)
        ));
        for (i, a) in asks.iter().enumerate().filter(|(i, _)| at[*i] == k) {
            match &a.item {
                Item::Feed => q.push_str(&format!(
                    " a{i}: pullRequests(first: 100, orderBy: {{field: UPDATED_AT, direction: DESC}}) {{ nodes {{ headRefName updatedAt }} }}"
                )),
                Item::Head(b) => q.push_str(&format!(
                    " a{i}: pullRequests(headRefName: {}, states: [OPEN, CLOSED, MERGED], first: 100, orderBy: {{field: CREATED_AT, direction: DESC}}) {{ nodes {{ state updatedAt headRefOid }} }}",
                    json::quote(b)
                )),
                Item::Pr(n) => q.push_str(&format!(
                    " a{i}: pullRequest(number: {n}) {{ state headRefOid closedAt mergedAt number url }}"
                )),
            }
        }
        q.push_str(" }");
    }
    q.push_str(" }");
    (q, at)
}

/// `_gc_pr_state`'s reading of `pr list --json state,updatedAt`: NONE for
/// none, else the state of the last-updated (the later listed on a tie).
pub(crate) fn list_state(rows: &Value) -> &'static str {
    let Value::Arr(rows) = rows else {
        return "UNKNOWN";
    };
    if rows.is_empty() {
        return "NONE";
    }
    let mut best: Option<(&str, &'static str)> = None;
    for r in rows {
        let s = match r.get_str("state") {
            Some("MERGED") => "MERGED",
            Some("CLOSED") => "CLOSED",
            Some("OPEN") => "OPEN",
            _ => return "UNKNOWN",
        };
        let Some(u) = r.get_str("updatedAt") else {
            return "UNKNOWN";
        };
        if best.is_none_or(|(b, _)| u >= b) {
            best = Some((u, s));
        }
    }
    best.map_or("UNKNOWN", |b| b.1)
}

/// `_gc_solo_pr_state`'s reading of `pr list --json state,headRefOid`: only
/// a PR at exactly `head` speaks, MERGED before OPEN before CLOSED.
pub(crate) fn solo_state(rows: &Value, head: &str) -> &'static str {
    let Value::Arr(rows) = rows else {
        return "UNKNOWN";
    };
    let (mut m, mut o, mut c) = (false, false, false);
    for r in rows {
        match r {
            Value::Null => continue,
            Value::Obj(_) => {}
            _ => return "UNKNOWN",
        }
        if r.get_str("headRefOid") != Some(head) {
            continue;
        }
        match r.get_str("state") {
            Some("MERGED") => m = true,
            Some("OPEN") => o = true,
            Some("CLOSED") => c = true,
            _ => {}
        }
    }
    if m {
        "MERGED"
    } else if o {
        "OPEN"
    } else if c {
        "CLOSED"
    } else {
        "NONE"
    }
}

/// jq's `fromdateiso8601`: `YYYY-MM-DDTHH:MM:SSZ` only.
pub(crate) fn epoch(t: &str) -> Option<i64> {
    let b = t.as_bytes();
    let shape = b.len() == 20
        && b[4] == b'-'
        && b[7] == b'-'
        && b[10] == b'T'
        && b[13] == b':'
        && b[16] == b':'
        && b[19] == b'Z';
    if !shape {
        return None;
    }
    let n = |r: std::ops::Range<usize>| -> Option<i64> {
        let s = &t[r];
        s.bytes()
            .all(|c| c.is_ascii_digit())
            .then(|| s.parse().ok())
            .flatten()
    };
    let (y, mo, d, h, mi, s) = (
        n(0..4)?,
        n(5..7)?,
        n(8..10)?,
        n(11..13)?,
        n(14..16)?,
        n(17..19)?,
    );
    if !(1..=12).contains(&mo) || !(1..=31).contains(&d) || h > 23 || mi > 59 || s > 60 {
        return None;
    }
    // days from civil (Howard Hinnant)
    let y2 = if mo <= 2 { y - 1 } else { y };
    let era = y2.div_euclid(400);
    let yoe = y2 - era * 400;
    let mp = (mo + 9) % 12;
    let doy = (153 * mp + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146097 + doe - 719468;
    Some(days * 86400 + h * 3600 + mi * 60 + s)
}

/// `gc_forge_feed`'s `.nodes[] | [.headRefName, (.updatedAt |
/// fromdateiso8601)] | @tsv` lines, or None where that jq fails.
pub(crate) fn feed_lines(nodes: Option<&Value>) -> Option<String> {
    let Some(Value::Arr(ns)) = nodes else {
        return None;
    };
    let mut out = String::new();
    for n in ns {
        let name = match n.get("headRefName") {
            Some(Value::Str(s)) => s
                .replace('\\', "\\\\")
                .replace('\t', "\\t")
                .replace('\n', "\\n")
                .replace('\r', "\\r"),
            None | Some(Value::Null) => String::new(),
            _ => return None,
        };
        let at = epoch(n.get_str("updatedAt")?)?;
        if !out.is_empty() {
            out.push('\n');
        }
        out.push_str(&format!("{name}\t{at}"));
    }
    Some(out)
}

/// A PR node in the words of `gh pr view --json <fields>` (with `verify`,
/// also `number,url`, which must be exactly this PR of `slug`). None: the
/// batch cannot answer these fields; Some(None): it answers "no".
pub(crate) fn pr_json(
    node: &Value,
    slug: &str,
    pr: &str,
    fields: &str,
    verify: bool,
) -> Option<Option<String>> {
    if !matches!(node, Value::Obj(_)) {
        return None;
    }
    let mut want: Vec<&str> = fields.split(',').collect();
    if verify {
        want.extend(["number", "url"]);
    }
    if !want.iter().all(|f| PR_FIELDS.contains(f)) {
        return None;
    }
    want.sort_unstable();
    want.dedup();
    if verify {
        let n = pr_number(pr)?;
        let num_ok = matches!(node.get("number"), Some(Value::Num(x)) if x.parse::<i64>().ok() == Some(n as i64));
        let tail = format!("/{slug}/pull/{pr}").to_ascii_lowercase();
        let url_ok = node
            .get_str("url")
            .is_some_and(|u| u.to_ascii_lowercase().ends_with(&tail));
        if !(num_ok && url_ok) {
            return Some(None);
        }
    }
    let o = Value::Obj(
        want.iter()
            .map(|f| (f.to_string(), node.get(f).cloned().unwrap_or(Value::Null)))
            .collect(),
    );
    Some(Some(o.compact()))
}

/// gh's own answer is exactly PR `pr` of `slug`: its number, and a url
/// ending (in any case) in /<slug>/pull/<pr>.
fn verified(v: &Value, slug: &str, pr: &str) -> bool {
    let tail = format!("/{slug}/pull/{pr}").to_ascii_lowercase();
    matches!(v, Value::Obj(_))
        && v.get("number")
            .is_some_and(|n| jq::eq(n, &Value::Num(pr.into())))
        && v.get_str("url")
            .is_some_and(|u| u.to_ascii_lowercase().ends_with(&tail))
}

/// A Forgejo PR (forge_pr_view) in the gh words this pass reads: {state:
/// MERGED|CLOSED|OPEN, headRefOid, closedAt, mergedAt}. The answer must be
/// exactly this PR - its number, and a url ending in `tail`
/// (/<owner>/<name>/pulls/<n>) - with a full head; anything else is None,
/// which every caller reads as UNKNOWN: kept.
fn forgejo_pr(text: &str, tail: &str) -> Option<String> {
    let v = json::parse(text).ok()?;
    let n = tail.rsplit('/').next()?;
    let state = v
        .get_str("state")
        .filter(|s| ["open", "merged", "closed"].contains(s))?;
    let head = v
        .get_str("head_sha")
        .filter(|h| h.len() == 40 && h.bytes().all(|b| matches!(b, b'a'..=b'f' | b'0'..=b'9')))?;
    if !v
        .get("number")
        .is_some_and(|x| jq::eq(x, &Value::Num(n.into())))
        || !v.get_str("url").is_some_and(|u| u.ends_with(tail))
    {
        return None;
    }
    let opt = |k: &str| {
        v.get(k)
            .filter(|x| x.truthy())
            .cloned()
            .unwrap_or(Value::Null)
    };
    Some(
        Value::obj([
            ("state", Value::str(state.to_ascii_uppercase())),
            ("headRefOid", Value::str(head)),
            ("closedAt", opt("closed_at")),
            ("mergedAt", opt("merged_at")),
        ])
        .compact(),
    )
}

/// The worktree's git dir HEAD branch and its clone's common dir, read from
/// the files git keeps (no process); None for anything else.
fn head_of(d: &str) -> Option<(PathBuf, String)> {
    let dotgit = Path::new(d).join(".git");
    let gitdir = if std::fs::symlink_metadata(&dotgit).ok()?.is_dir() {
        dotgit
    } else {
        let s = std::fs::read_to_string(&dotgit).ok()?;
        let p = Path::new(s.strip_prefix("gitdir: ")?.trim_end());
        Path::new(d).join(p)
    };
    let head = std::fs::read_to_string(gitdir.join("HEAD")).ok()?;
    let branch = head
        .trim_end()
        .strip_prefix("ref: refs/heads/")?
        .to_string();
    let common = match std::fs::read_to_string(gitdir.join("commondir")) {
        Ok(c) => gitdir.join(c.trim_end()),
        Err(_) => gitdir,
    };
    Some((std::fs::canonicalize(common).ok()?, branch))
}

/// The one remote's fetch url, when the clone has exactly one and gh has
/// not been told another base repo.
fn sole_remote(d: &str) -> Option<String> {
    let r = git(d, &["remote", "-v"]);
    if !r.ok {
        return None;
    }
    let (mut name, mut url) = (None, None);
    for l in lines(&r.out) {
        let (n, rest) = l.split_once('\t')?;
        if name.is_some_and(|x| x != n) {
            return None;
        }
        name = Some(n);
        if let Some(u) = rest.strip_suffix(" (fetch)") {
            url = Some(u.to_string());
        }
    }
    if git_status(d, &["config", "--get-regexp", r"^remote\..*\.gh-resolved$"]) != Some(1) {
        return None;
    }
    url
}

/// The host gh reads a remote url as: an ssh url's (scp-like included)
/// through `ssh -G`, as gh's translator does; None when unsure.
fn remote_host(url: &str) -> Option<String> {
    let (auth, ssh) = if let Some(r) = url.strip_prefix("ssh://") {
        (r.split('/').next()?, true)
    } else if let Some(r) = url.strip_prefix("https://") {
        (r.split('/').next()?, false)
    } else if url.contains("://") {
        return None;
    } else {
        let (a, _) = url.split_once(':')?;
        if a.contains('/') {
            return None;
        }
        (a, true)
    };
    let host = auth.rsplit_once('@').map_or(auth, |x| x.1);
    if host.starts_with('[') {
        return None;
    }
    let host = host.split(':').next()?;
    if host.is_empty() || host.starts_with('-') {
        return None;
    }
    if !ssh {
        return Some(host.to_ascii_lowercase());
    }
    let r = crate::sys::run("ssh", &["-G", host], false);
    if !r.ok {
        return None;
    }
    let h = lines(&r.out)
        .find_map(|l| l.strip_prefix("hostname "))
        .map(|h| h.trim().to_ascii_lowercase())
        .filter(|h| !h.is_empty());
    h
}

/// The hosts gh's hosts.yml lists (GH_CONFIG_DIR, else XDG_CONFIG_HOME/gh,
/// else ~/.config/gh): none when it does not exist; None when unreadable.
fn gh_hosts() -> Option<Vec<String>> {
    let env = |v: &str| std::env::var(v).ok().filter(|x| !x.is_empty());
    let dir = env("GH_CONFIG_DIR")
        .map(PathBuf::from)
        .or_else(|| env("XDG_CONFIG_HOME").map(|x| PathBuf::from(x).join("gh")))
        .or_else(|| env("HOME").map(|h| PathBuf::from(h).join(".config/gh")))?;
    let f = dir.join("hosts.yml");
    let text = match std::fs::read_to_string(&f) {
        Ok(t) => t,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Some(Vec::new()),
        Err(_) => return None,
    };
    Some(hosts_of(&text))
}

/// hosts.yml's top-level keys, lowercased.
pub(crate) fn hosts_of(text: &str) -> Vec<String> {
    text.lines()
        .filter(|l| !l.is_empty() && !l.starts_with([' ', '\t', '#', '-']))
        .filter_map(|l| {
            l.trim_end()
                .strip_suffix(':')
                .or_else(|| l.split_once(": ").map(|x| x.0))
        })
        .map(|k| k.trim().trim_matches(['"', '\'']).to_ascii_lowercase())
        .collect()
}

/// Certain that gh knows no GitHub host by this name: not github.com or
/// anything gh would normalise to a GitHub host, and not in hosts.yml.
pub(crate) fn gh_unknown_host(host: &str, known: &[String]) -> bool {
    let h = host.to_ascii_lowercase();
    !(h == "github.com"
        || h.ends_with(".github.com")
        || h.ends_with("ghe.com")
        || h.ends_with("github.localhost")
        || h.starts_with("www.")
        || known.contains(&h))
}

/// `<repo>-pr-<n>`, `-review-*`, `-qa-*` or `.round.*` after: the PR number.
fn checkout_pr<'a>(base: &'a str, repo: &str) -> Option<&'a str> {
    let rest = base.strip_prefix(repo)?.strip_prefix("-pr-")?;
    let end = rest
        .bytes()
        .position(|c| !c.is_ascii_digit())
        .unwrap_or(rest.len());
    let (n, tail) = rest.split_at(end);
    pr_number(n)?;
    let ok = tail.is_empty()
        || tail.strip_prefix("-review-").is_some_and(|t| !t.is_empty())
        || tail.strip_prefix("-qa-").is_some_and(|t| !t.is_empty())
        || tail.starts_with(".round.");
    ok.then_some(n)
}

impl Gc {
    /// Ask everything this sweep will ask of GitHub, one query per account.
    pub(crate) fn forge_prefetch(&mut self, clones: &str) -> R<()> {
        // A base repo or host chosen by the environment is gh's, not ours.
        if ["GH_REPO", "GH_HOST"]
            .iter()
            .any(|v| std::env::var(v).is_ok_and(|x| !x.is_empty()))
        {
            return Ok(());
        }
        // account -> (wsdir to ask as, asks, what each ask answers)
        let mut by: BTreeMap<String, (String, Vec<Ask>)> = BTreeMap::new();

        // the worktrees, by clone
        let mut per_clone: BTreeMap<PathBuf, Vec<(String, String)>> = BTreeMap::new();
        for c in &self.cands {
            if let Some((common, branch)) = head_of(&c.dir) {
                per_clone
                    .entry(common)
                    .or_default()
                    .push((c.dir.clone(), branch));
            }
        }
        // Which worktrees gh certainly cannot ask about (their only remote on
        // a host it does not know); unsure whenever the environment names
        // another host or base repo.
        let env_set = |v: &str| std::env::var(v).is_ok_and(|x| !x.is_empty());
        let known = if ["GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN"]
            .iter()
            .any(|v| env_set(v))
        {
            None
        } else {
            gh_hosts()
        };
        let mut req: Vec<(String, String)> = Vec::new();
        for wts in per_clone.values() {
            let Some(url) = sole_remote(&wts[0].0) else {
                continue;
            };
            if let Some(known) = &known {
                if remote_host(&url).is_some_and(|h| gh_unknown_host(&h, known)) {
                    self.forge.dead.extend(wts.iter().map(|(d, _)| d.clone()));
                    continue;
                }
            }
            req.push((wts[0].0.clone(), url));
        }
        // The account [`Gc::gc_gh`] asks as: [`Gc::gh_ws`] reads it from the
        // clone's common git dir (ws_of_checkout, the registered clones),
        // never from the worktree's own path, so one answer per clone is
        // every worktree's. A dir with no workspace, or two that disagree, is
        // asked as before.
        for (rep, url) in &req {
            let Some(wsdir) = self.gh_ws(rep)?.filter(|w| !w.is_empty()) else {
                continue;
            };
            let host = self.b.call_quiet(&["ws_github_ssh_host", &wsdir])?.out;
            let s = self.b.call_quiet(&["github_slug_from_url", url, &host])?;
            let slug = if s.ok() { s.out } else { String::new() };
            let acct = self.b.call_quiet(&["ws_github_user", &wsdir])?.out;
            let (Some((owner, name)), Some(wts)) = (
                slug.split_once('/'),
                per_clone.values().find(|w| w[0].0 == *rep),
            ) else {
                continue;
            };
            let key = slug_key(owner, name);
            let e = by
                .entry(acct.clone())
                .or_insert_with(|| (wsdir.clone(), Vec::new()));
            let has = |e: &Vec<Ask>, it: &Item| {
                e.iter()
                    .any(|a| a.item == *it && slug_key(&a.owner, &a.name) == key)
            };
            for (d, b) in wts {
                for it in [Item::Feed, Item::Head(b.to_string())] {
                    if !has(&e.1, &it) {
                        e.1.push(Ask {
                            owner: owner.into(),
                            name: name.into(),
                            item: it,
                        });
                    }
                }
                self.forge
                    .dirs
                    .insert(d.to_string(), (acct.clone(), key.clone()));
            }
        }

        // reviewers' and review checkouts' PRs, by the repo forge_repo names
        let clones: Vec<(&str, &str)> = lines(clones)
            .filter_map(|l| {
                let mut f = l.split('\t');
                let (_, w, r) = (f.next()?, f.next()?, f.next()?);
                Some((w, r))
            })
            .collect();
        let mut wants: Vec<((String, String, String), String)> = Vec::new();
        let mut want = |w: &str, r: &str, rd: &str, pr: &str| {
            let k = (w.to_string(), r.to_string(), rd.to_string());
            if pr_number(pr).is_some() && !wants.iter().any(|(x, p)| *x == k && p == pr) {
                wants.push((k, pr.to_string()));
            }
        };
        let rdir = self.b.call(&["_run_review_dir"])?.out;
        if let Ok(rd) = std::fs::read_dir(&rdir) {
            for e in rd.flatten() {
                let base = e.file_name().to_string_lossy().into_owned();
                if base.starts_with('.') || !e.file_type().is_ok_and(|t| t.is_dir()) {
                    continue;
                }
                for (w, r) in &clones {
                    if let Some(n) = checkout_pr(&base, r) {
                        want(w, r, &format!("{w}/repos/{r}"), n);
                    }
                }
            }
        }
        let agents = self.agents.clone();
        for (r, pr, rd) in self.reviewer_prs(&agents)? {
            for (w, cr) in &clones {
                if *cr == r {
                    want(w, &r, &format!("{w}/repos/{r}"), &pr);
                    if !rd.is_empty() {
                        want(w, &r, &rd, &pr);
                    }
                }
            }
        }
        let mut triples: Vec<&(String, String, String)> = Vec::new();
        for (k, _) in &wants {
            if !triples.contains(&k) {
                triples.push(k);
            }
        }
        for t in triples {
            let Some((prov, slug, acct)) = self.forge_of(&t.0, &t.1, &t.2)? else {
                continue;
            };
            let Some((o, n)) = slug.split_once('/') else {
                continue;
            };
            if prov != "github" || o.is_empty() || n.is_empty() {
                continue;
            }
            self.forge
                .github
                .insert((*t).clone(), (acct.clone(), slug_key(o, n)));
            let e = by.entry(acct).or_insert_with(|| (t.0.clone(), Vec::new()));
            for (k, pr) in &wants {
                if k == t
                    && !e.1.iter().any(|a| {
                        a.item == Item::Pr(pr.clone())
                            && slug_key(&a.owner, &a.name) == slug_key(o, n)
                    })
                {
                    e.1.push(Ask {
                        owner: o.into(),
                        name: n.into(),
                        item: Item::Pr(pr.clone()),
                    });
                }
            }
        }

        for (acct, (wsdir, asks)) in by {
            for chunk in asks.chunks(PER_QUERY) {
                let (q, at) = query(chunk);
                let r = self.b.call_quiet(&[
                    "ws_gh",
                    &wsdir,
                    "api",
                    "graphql",
                    "-f",
                    &format!("query={q}"),
                ])?;
                let Some(data) = json::parse(&r.out)
                    .ok()
                    .and_then(|v| v.get("data").cloned())
                else {
                    continue;
                };
                for (i, a) in chunk.iter().enumerate() {
                    let Some(v) = data
                        .get(&format!("r{}", at[i]))
                        .and_then(|x| x.get(&format!("a{i}")))
                    else {
                        continue;
                    };
                    let slug = slug_key(&a.owner, &a.name);
                    match &a.item {
                        Item::Feed => {
                            if let Some(f) = feed_lines(v.get("nodes")) {
                                self.forge.feeds.insert((acct.clone(), slug), f);
                            }
                        }
                        Item::Head(b) => {
                            if let Some(n @ Value::Arr(_)) = v.get("nodes") {
                                self.forge
                                    .lists
                                    .insert((acct.clone(), slug, b.clone()), n.clone());
                            }
                        }
                        Item::Pr(n) => {
                            if matches!(v, Value::Obj(_)) {
                                self.forge
                                    .prs
                                    .insert((acct.clone(), slug, n.clone()), v.clone());
                            }
                        }
                    }
                }
            }
        }
        Ok(())
    }

    /// `_gc_pr_state` / `_gc_solo_pr_state`: MERGED|CLOSED|OPEN|NONE|UNKNOWN.
    /// Unlike pr view, a successful empty list distinguishes no PR from an
    /// outage. A solo worktree's PR counts only at its exact head: `cel pr
    /// land` deletes the merged branch, and a fresh worktree reusing the
    /// name must not inherit its MERGED.
    pub(crate) fn pr_state(&mut self, d: &str, solo: bool) -> R<String> {
        if self.forge.dead.contains(d) {
            return Ok("UNKNOWN".into());
        }
        let b = git(d, &["symbolic-ref", "--quiet", "--short", "HEAD"]);
        if !b.ok {
            return Ok("UNKNOWN".into());
        }
        let head = if solo {
            let h = git(d, &["rev-parse", "--verify", "HEAD"]);
            if !h.ok {
                return Ok("UNKNOWN".into());
            }
            Some(h.out)
        } else {
            None
        };
        let read = |rows: &Value| match &head {
            Some(h) => solo_state(rows, h),
            None => list_state(rows),
        };
        if let Some(rows) = self
            .forge
            .dirs
            .get(d)
            .and_then(|(a, s)| self.forge.lists.get(&(a.clone(), s.clone(), b.out.clone())))
        {
            return Ok(read(rows).into());
        }
        let fields = if solo {
            "state,headRefOid"
        } else {
            "state,updatedAt"
        };
        let r = self.gc_gh(
            d,
            &[
                "pr", "list", "--head", &b.out, "--state", "all", "--limit", "100", "--json",
                fields,
            ],
        )?;
        if !r.ok() {
            return Ok("UNKNOWN".into());
        }
        Ok(json::parse(&r.out).map_or("UNKNOWN", |v| read(&v)).into())
    }

    /// The clone's PRs by last update, for the keep cache's quiet-feed rule:
    /// "<head branch>\t<epoch>" lines; None when the forge did not answer.
    pub(crate) fn forge_feed(&mut self, d: &str) -> R<Option<String>> {
        if self.forge.dead.contains(d) {
            return Ok(None);
        }
        if let Some(f) = self.forge.dirs.get(d).and_then(|k| self.forge.feeds.get(k)) {
            return Ok(Some(f.clone()));
        }
        let r = self.gc_gh(
            d,
            &[
                "api",
                "graphql",
                "-F",
                "owner={owner}",
                "-F",
                "name={repo}",
                "-f",
                &format!("query={FEED_QUERY}"),
            ],
        )?;
        if !r.ok() {
            return Ok(None);
        }
        Ok(json::parse(&r.out).ok().and_then(|v| {
            feed_lines(
                v.get("data")
                    .and_then(|x| x.get("repository"))
                    .and_then(|x| x.get("pullRequests"))
                    .and_then(|x| x.get("nodes")),
            )
        }))
    }

    /// The PR `pr` of the repo `forge_repo` names, in gh's words for
    /// `fields` (with `verify`, also exactly this PR: its number, and a url
    /// ending in /<owner>/<name>/pull/<n>); None when the forge did not say.
    pub(crate) fn forge_pr_json(
        &mut self,
        wsdir: &str,
        repo: &str,
        repodir: &str,
        pr: &str,
        fields: &str,
        verify: bool,
    ) -> R<Option<String>> {
        let k = (wsdir.to_string(), repo.to_string(), repodir.to_string());
        if let Some((acct, slug)) = self.forge.github.get(&k) {
            if verify && pr_number(pr).is_none() {
                return Ok(None);
            }
            if let Some(a) = self
                .forge
                .prs
                .get(&(acct.clone(), slug.clone(), pr.to_string()))
                .and_then(|n| pr_json(n, slug, pr, fields, verify))
            {
                return Ok(a);
            }
        }
        let d = self.b.call_quiet(&["forge_repo", wsdir, repo, repodir])?;
        let Some(desc) = d.ok().then(|| json::parse(&d.out).ok()).flatten() else {
            return Ok(None);
        };
        let (Some(owner), Some(name)) = (desc.get_str("owner"), desc.get_str("repo")) else {
            return Ok(None);
        };
        let slug = format!("{owner}/{name}");
        match desc
            .get("provider")
            .filter(|p| p.truthy())
            .map(Value::interp)
            .as_deref()
        {
            Some("forgejo") => {
                if pr_number(pr).is_none() {
                    return Ok(None);
                }
                let r = self.b.call_quiet(&["forge_pr_view", wsdir, repo, pr])?;
                Ok(r.ok()
                    .then(|| forgejo_pr(&r.out, &format!("/{slug}/pulls/{pr}")))
                    .flatten())
            }
            Some("github") => {
                if verify && pr_number(pr).is_none() {
                    return Ok(None);
                }
                let f = if verify {
                    format!("{fields},number,url")
                } else {
                    fields.to_string()
                };
                let r = self.b.call_quiet(&[
                    "ws_gh", wsdir, "pr", "view", pr, "--repo", &slug, "--json", &f,
                ])?;
                if !r.ok() {
                    return Ok(None);
                }
                if !verify {
                    return Ok(Some(r.out));
                }
                Ok(json::parse(&r.out)
                    .ok()
                    .filter(|v| verified(v, &slug, pr))
                    .map(|v| v.compact()))
            }
            _ => Ok(None),
        }
    }

    /// `gh <args>` run in `d`, as its workspace's account ([`Gc::gh_ws`]):
    /// `ws_gh` for a workspace, else the box's own gh (cel_gh_bin), never
    /// one the caller's PATH offers. A clone two workspaces with different
    /// accounts register is nobody's: the call fails, which every caller
    /// reads as UNKNOWN - kept, never closed.
    pub(crate) fn gc_gh(&mut self, d: &str, args: &[&str]) -> R<Reply> {
        let fail = Reply {
            status: 1,
            out: String::new(),
        };
        let Some(w) = self.gh_ws(d)? else {
            return Ok(fail);
        };
        let bin = if w.is_empty() {
            let b = self.b.call_quiet(&["cel_gh_bin"])?;
            if !b.ok() {
                return Ok(fail);
            }
            b.out
        } else {
            String::new()
        };
        let mut argv: Vec<&str> = vec!["cel_bridge_in", d];
        if w.is_empty() {
            argv.extend(["cel_gh_run", bin.as_str()]);
        } else {
            argv.extend(["ws_gh", w.as_str()]);
        }
        argv.extend_from_slice(args);
        self.b.call_quiet(&argv)
    }

    /// The workspace [`Gc::gc_gh`] asks about `d` as: Some("") when none,
    /// None when two workspaces with different accounts register its clone.
    /// ws_of_checkout first; else the workspace that registers the clone `d`
    /// is a checkout of, by the real path of its repos/<r> (the sweep's one
    /// reading of them).
    pub(crate) fn gh_ws(&mut self, d: &str) -> R<Option<String>> {
        let w = self.b.call_quiet(&["ws_of_checkout", d])?;
        if w.ok() {
            return Ok(Some(w.out));
        }
        let c = git(
            d,
            &["rev-parse", "--path-format=absolute", "--git-common-dir"],
        );
        let real =
            c.ok.then(|| {
                Path::new(&c.out)
                    .parent()
                    .map(|p| p.to_string_lossy().into_owned())
            })
            .flatten()
            .and_then(|p| readlink_f(&p));
        let Some(real) = real else {
            return Ok(Some(String::new()));
        };
        let mut hit: Option<(String, String)> = None;
        for l in lines(&self.clones.clone()) {
            let mut f = l.split('\t');
            let (Some(cl), Some(ws)) = (f.next(), f.next()) else {
                continue;
            };
            if cl.is_empty() || cl != real {
                continue;
            }
            let u = self.b.call_quiet(&["ws_github_user", ws])?;
            if !u.ok() {
                return Ok(None);
            }
            match &hit {
                None => hit = Some((ws.to_string(), u.out)),
                Some((_, user)) if *user != u.out => return Ok(None),
                Some(_) => {}
            }
        }
        Ok(Some(hit.map(|h| h.0).unwrap_or_default()))
    }

    /// forge_repo's answer for a repo: (provider, "<owner>/<name>", the
    /// workspace's gh account); None when it refuses or names no repo.
    pub(crate) fn forge_of(
        &mut self,
        w: &str,
        r: &str,
        rd: &str,
    ) -> R<Option<(String, String, String)>> {
        let d = self.b.call_quiet(&["forge_repo", w, r, rd])?;
        if !d.ok() {
            return Ok(None);
        }
        let Some(desc) = json::parse(&d.out).ok() else {
            return Ok(None);
        };
        let (Some(owner), Some(name)) = (desc.get_str("owner"), desc.get_str("repo")) else {
            return Ok(None);
        };
        let prov = desc
            .get("provider")
            .filter(|p| p.truthy())
            .map(Value::interp)
            .unwrap_or_default();
        let slug = format!("{owner}/{name}");
        let acct = self.b.call_quiet(&["ws_github_user", w])?.out;
        Ok(Some((prov, slug, acct)))
    }

    /// The PR of every reviewer the sweep will ask the forge about - a Herdr
    /// one, recorded or not, whose pane is on the roster (a gone row is
    /// dropped unasked; a Rex one is rex_reviewer_retire's to read): (repo,
    /// pr, recorded repodir).
    pub(crate) fn reviewer_prs(&mut self, agents: &str) -> R<Vec<(String, String, String)>> {
        let mut out = Vec::new();
        let rows = self.b.call_quiet(&["reviewers_rows"])?;
        if rows.ok() {
            let text = crate::retire::jq_out(
                &[
                    "-r",
                    "--argjson",
                    "a",
                    agents,
                    r#"($a.result.agents // []) as $ag | .[]?
                    | . as $r | ([$ag[] | select(.pane_id == $r.pane)][0]) as $live
                    | select($live != null and ($live.backend // $r.backend // "herdr") != "rex" and ($r.pane | startswith("rex/") | not))
                    | [.repo, (.pr | tostring), (.repodir // "")] | @tsv"#,
                ],
                &rows.out,
            );
            for l in lines(&text) {
                let mut f = l.split('\t');
                let (r, pr, rd) = (f.next(), f.next(), f.next());
                out.push((
                    r.unwrap_or_default().to_string(),
                    pr.unwrap_or_default().to_string(),
                    rd.unwrap_or_default().to_string(),
                ));
            }
        }
        let found = self.b.call_quiet(&["reviewers_discover", agents])?.out;
        for l in lines(&found) {
            let f: Vec<&str> = l.split('\t').collect();
            let at = |i: usize| f.get(i).copied().unwrap_or("");
            if at(5) != "rex" && !at(2).starts_with("rex/") {
                out.push((at(0).to_string(), at(1).to_string(), String::new()));
            }
        }
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn p(s: &str) -> Value {
        json::parse(s).unwrap()
    }

    #[test]
    fn the_query_asks_each_repo_once_with_an_alias_per_ask() {
        let a = |o: &str, item| Ask {
            owner: o.into(),
            name: "w".into(),
            item,
        };
        let (q, at) = query(&[
            a("o", Item::Feed),
            a("x", Item::Pr("7".into())),
            a("O", Item::Head("fix\"it".into())),
        ]);
        assert_eq!(at, vec![0, 1, 0]);
        assert!(q.starts_with("query { r0: repository(owner: \"o\", name: \"w\") { a0: pullRequests(first: 100, orderBy: {field: UPDATED_AT, direction: DESC})"));
        assert!(q.contains(" a2: pullRequests(headRefName: \"fix\\\"it\", states: [OPEN, CLOSED, MERGED], first: 100, orderBy: {field: CREATED_AT, direction: DESC}) { nodes { state updatedAt headRefOid } } }"));
        assert!(q.contains(" r1: repository(owner: \"x\", name: \"w\") { a1: pullRequest(number: 7) { state headRefOid closedAt mergedAt number url } }"));
    }

    #[test]
    fn states_read_as_the_jq_did() {
        assert_eq!(list_state(&p("[]")), "NONE");
        assert_eq!(list_state(&p("{}")), "UNKNOWN");
        let r = p(
            r#"[{"state":"OPEN","updatedAt":"2026-01-02T00:00:00Z"},{"state":"MERGED","updatedAt":"2026-01-01T00:00:00Z"},{"state":"CLOSED","updatedAt":"2026-01-02T00:00:00Z"}]"#,
        );
        assert_eq!(list_state(&r), "CLOSED");
        assert_eq!(
            list_state(&p(r#"[{"state":"DRAFT","updatedAt":"x"}]"#)),
            "UNKNOWN"
        );
        assert_eq!(list_state(&p(r#"[{"state":"OPEN"}]"#)), "UNKNOWN");
        let s = p(
            r#"[{"state":"CLOSED","headRefOid":"h"},null,{"state":"OPEN","headRefOid":"h"},{"state":"MERGED","headRefOid":"g"}]"#,
        );
        assert_eq!(solo_state(&s, "h"), "OPEN");
        assert_eq!(solo_state(&s, "z"), "NONE");
        assert_eq!(solo_state(&p("[1]"), "h"), "UNKNOWN");
    }

    #[test]
    fn the_feed_reads_as_fromdateiso8601_and_tsv() {
        assert_eq!(epoch("1970-01-01T00:00:00Z"), Some(0));
        assert_eq!(epoch("2026-01-01T00:00:00Z"), Some(1767225600));
        assert_eq!(epoch("2026-01-01T00:00:00.5Z"), None);
        let n = p(
            r#"[{"headRefName":"a\tb","updatedAt":"2026-01-01T00:00:01Z"},{"headRefName":"c","updatedAt":"1970-01-01T00:00:00Z"}]"#,
        );
        assert_eq!(
            feed_lines(Some(&n)).as_deref(),
            Some("a\\tb\t1767225601\nc\t0")
        );
        assert_eq!(feed_lines(Some(&p("[]"))).as_deref(), Some(""));
        assert_eq!(feed_lines(None), None);
        assert_eq!(
            feed_lines(Some(&p(r#"[{"headRefName":"c","updatedAt":"x"}]"#))),
            None
        );
    }

    #[test]
    fn a_pr_reads_as_gh_pr_view_and_verifies() {
        let n = p(
            r#"{"state":"MERGED","headRefOid":"h","closedAt":null,"mergedAt":"t","number":7,"url":"https://github.com/O/W/pull/7"}"#,
        );
        assert_eq!(
            pr_json(&n, "o/w", "7", "state", false),
            Some(Some(r#"{"state":"MERGED"}"#.into()))
        );
        assert_eq!(
            pr_json(&n, "o/w", "7", "state,closedAt,mergedAt,headRefOid", true),
            Some(Some(r#"{"closedAt":null,"headRefOid":"h","mergedAt":"t","number":7,"state":"MERGED","url":"https://github.com/O/W/pull/7"}"#.into()))
        );
        assert_eq!(pr_json(&n, "o/x", "7", "state", true), Some(None));
        assert_eq!(pr_json(&n, "o/w", "8", "state", true), Some(None));
        assert_eq!(pr_json(&n, "o/w", "7", "title", false), None);
        assert_eq!(pr_json(&Value::Null, "o/w", "7", "state", false), None);
    }

    #[test]
    fn a_review_checkout_name_gives_its_pr() {
        assert_eq!(checkout_pr("widget-pr-71", "widget"), Some("71"));
        assert_eq!(checkout_pr("widget-pr-71-review-x", "widget"), Some("71"));
        assert_eq!(checkout_pr("widget-pr-71.round.2", "widget"), Some("71"));
        assert_eq!(checkout_pr("widget-pr-071", "widget"), None);
        assert_eq!(checkout_pr("widget-pr-71-qa-", "widget"), None);
        assert_eq!(checkout_pr("widgets-pr-71", "widget"), None);
    }

    #[test]
    fn only_a_host_gh_certainly_does_not_know_is_unknown() {
        let known = hosts_of(
            "# gh\ngithub.com:\n    user: me\n\"ghe.corp.example\":\n    oauth_token: x\n",
        );
        assert_eq!(known, vec!["github.com", "ghe.corp.example"]);
        assert!(gh_unknown_host("forgejo.internal", &known));
        assert!(!gh_unknown_host("GitHub.com", &known));
        assert!(!gh_unknown_host("ssh.github.com", &known));
        assert!(!gh_unknown_host("acme.ghe.com", &known));
        assert!(!gh_unknown_host("www.example.com", &known));
        assert!(!gh_unknown_host("ghe.corp.example", &known));
        assert_eq!(
            remote_host("https://Forge.Example:3000/o/r.git").as_deref(),
            Some("forge.example")
        );
        assert_eq!(remote_host("git://host/o/r"), None);
        assert_eq!(remote_host("./local/path"), None);
    }
}
