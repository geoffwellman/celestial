//! `ci_runners`: CI JOBS NO ONLINE RUNNER CAN TAKE. For every repo of every
//! registered workspace, the jobs that have waited for a runner for
//! CEL_STEWARD_RUNNER_WAIT_SECS or more (default 1800) - `forge_queued_jobs`
//! (lib/forge.sh: one listing of the in-flight runs - two on GitHub - then
//! the jobs of at most 20 old runs, `_FORGE_QUEUED_RUNS`) - and, only for a
//! repo that has such a job, its runners (`forge_runners`: one read on
//! Forgejo, three when that one is refused; two on GitHub). So a repo costs
//! at most 2 + 20 + 3 reads a tick, and a quiet one 1 or 2. A job whose
//! labels (its runs-on) no online or busy runner carries is told once, in
//! plain English, to the product's builder (`<product>-orch`) and to root:
//! the repo, the job, its labels and the matching runners that are offline.
//! Said again only when the cause changes (other offline runners, or none at
//! all); once no job with those labels waits, the warning is cleared and
//! re-armed. A job whose labels hold an unevaluated expression (`${{`) is
//! left alone: what it runs on is not known.
//!
//! Nothing here changes a runner: both forge calls are reads, through the
//! forge seam and the workspace's existing token. A repo whose jobs or
//! runners cannot be read this tick is left as it was - nothing told,
//! nothing cleared - and the failure is a warning, said once per repo and
//! cause (and again when the cause changes), so a dead alarm says it is. On
//! GitHub a job without the `self-hosted` label that no listed runner
//! matches is for GitHub's own hosted runners, which no API lists: it is
//! left alone.

use super::{done, Step};
use crate::say::warn;
use crate::state::word;
use crate::{End, Tick};
use cel_format::json::{self, Value};

/// The state key prefix: `ci-runners:<ws>/<repo>/<labels>`, its value the
/// cause last said.
const WARNED: &str = "ci-runners:";
/// A read that failed: `ci-runners-read:<ws>/<repo>`, its value why.
const READ_FAILED: &str = "ci-runners-read:";

pub(crate) fn run(t: &mut Tick) -> End {
    done(run_(t))
}

/// How long a job waits before it is worth a word: CEL_STEWARD_RUNNER_WAIT_SECS,
/// else 30 minutes.
fn wait_secs() -> u64 {
    std::env::var("CEL_STEWARD_RUNNER_WAIT_SECS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(1800)
}

fn run_(t: &mut Tick) -> Step<()> {
    let age = wait_secs().to_string();
    for ws in t.registry_names()? {
        let Some(wsdir) = t.registry_path(&ws)? else {
            continue;
        };
        for repo in t.words(&["ws_repo_names", &wsdir])? {
            repo_(t, &ws, &wsdir, &repo, &age)?;
        }
    }
    Ok(())
}

/// `_forge_read_why <read> <wsdir> <repo> [args]` (lib/forge.sh): the JSON
/// answer, or why it could not be had.
fn read(
    t: &mut Tick,
    f: &str,
    wsdir: &str,
    repo: &str,
    more: &[&str],
) -> Step<Result<Value, String>> {
    let mut argv = vec!["_forge_read_why", f, wsdir, repo];
    argv.extend_from_slice(more);
    let r = t.ask_quiet(&argv)?;
    if !r.ok() {
        return Ok(Err(r.out.trim().to_string()));
    }
    Ok(json::parse(&r.out).map_err(|e| format!("its answer is not JSON ({e})")))
}

/// Said once per repo and cause: a read that failed.
fn read_failed(t: &mut Tick, ws: &str, repo: &str, what: &str, why: &str) {
    let key = format!("{READ_FAILED}{ws}/{repo}");
    if t.state.news(&key, &format!("{what}: {why}")) {
        warn(&format!(
            "steward: could not read {what} for {repo} ({ws}): {why} - a CI job stuck waiting for a runner on {repo} goes unreported until it can be read (cel ci runners {repo} --workspace {ws})"
        ));
    }
}

fn repo_(t: &mut Tick, ws: &str, wsdir: &str, repo: &str, age: &str) -> Step<()> {
    let what = "its waiting CI jobs";
    let jobs = match read(t, "forge_queued_jobs", wsdir, repo, &["--older-than", age])? {
        Ok(Value::Arr(j)) => j,
        Ok(_) => {
            read_failed(t, ws, repo, what, "the answer is not a list");
            return Ok(());
        }
        Err(why) => {
            read_failed(t, ws, repo, what, &why);
            return Ok(());
        }
    };
    let prefix = format!("{WARNED}{ws}/{repo}/");
    let mut keep: Vec<String> = Vec::new();
    let mut builder = None;
    if !jobs.is_empty() {
        let runners = match read(t, "forge_runners", wsdir, repo, &[])? {
            Ok(r) => r,
            Err(why) => {
                read_failed(t, ws, repo, "its runners", &why);
                return Ok(());
            }
        };
        for s in stuck(&jobs, &runners) {
            let lw = word(&s.labels.join(","));
            let key = format!("{prefix}{lw}");
            keep.push(key.clone());
            if !t.state.news(&key, &s.cause()) {
                continue;
            }
            let msg = s.message(ws, repo);
            warn(&msg);
            let to = builder_of(t, &mut builder, wsdir, repo)?;
            let fp = fp(repo, &lw);
            t.inbox.raise_to(ws, &to, &fp, "status", &msg);
            t.inbox.raise_to(ws, "root", &fp, "blocked", &msg);
        }
    }
    // Both reads answered: a failure said before is over.
    let failed = format!("{READ_FAILED}{ws}/{repo}");
    if t.state.has(&failed) {
        t.state.forget(&failed);
    }
    // What no longer waits is cleared, and may be said again if it returns.
    let gone: Vec<String> = t
        .state
        .keys(&prefix)
        .into_iter()
        .filter(|k| !keep.contains(k))
        .collect();
    if gone.is_empty() {
        return Ok(());
    }
    let to = builder_of(t, &mut builder, wsdir, repo)?;
    for k in &gone {
        let lw = &k[prefix.len()..];
        let msg = format!(
            "{repo}: no CI job is waiting any more for a runner labelled {}",
            unword(lw)
        );
        t.inbox.clear(ws, &fp(repo, lw), &msg, &to);
        t.inbox.clear(ws, &fp(repo, lw), &msg, "root");
    }
    t.state.forget_unseen(&prefix, &keep);
    Ok(())
}

/// The product's builder, `<product>-orch`, asked once per repo.
fn builder_of(t: &mut Tick, b: &mut Option<String>, wsdir: &str, repo: &str) -> Step<String> {
    if let Some(b) = b {
        return Ok(b.clone());
    }
    let p = t.ask(&["ws_product_of_repo", wsdir, repo])?.out;
    // No product owns the repo: the owner, never `<repo>-orch` of a product it is not.
    let to = if p.is_empty() {
        "root".to_string()
    } else {
        format!("{p}-orch")
    };
    *b = Some(to.clone());
    Ok(to)
}

/// One mailbox key per repo and label set: a changed cause rolls into the
/// open item.
fn fp(repo: &str, labels_word: &str) -> String {
    format!("ci-runners:{repo}:{labels_word}")
}

/// [`word`] read back.
fn unword(w: &str) -> String {
    let mut out = String::with_capacity(w.len());
    let mut rest = w;
    while let Some(i) = rest.find('%') {
        out.push_str(&rest[..i]);
        match rest
            .get(i + 1..i + 3)
            .and_then(|h| u8::from_str_radix(h, 16).ok())
        {
            Some(c) => {
                out.push(char::from(c));
                rest = &rest[i + 3..];
            }
            None => {
                out.push('%');
                rest = &rest[i + 1..];
            }
        }
    }
    out.push_str(rest);
    out
}

/// A job as `forge_queued_jobs` gives it.
#[derive(Debug, Clone)]
struct Job {
    name: String,
    run: String,
    waited: u64,
}

/// A runner as `forge_runners` gives it.
struct Runner {
    name: String,
    labels: Vec<String>,
    status: String,
}

/// Jobs with one label set that no online runner can take.
#[derive(Debug)]
struct Stuck {
    /// Lowercased, sorted, each once.
    labels: Vec<String>,
    /// Longest wait first.
    jobs: Vec<Job>,
    /// The matching runners that are not online, by name.
    offline: Vec<String>,
    /// The scopes that could not be read: "<scope> <name> (<why>)".
    unreadable: Vec<String>,
}

impl Stuck {
    /// What the warning is about: a change is news.
    fn cause(&self) -> String {
        if self.offline.is_empty() {
            "none".to_string()
        } else {
            format!("offline:{}", self.offline.join(","))
        }
    }

    fn message(&self, ws: &str, repo: &str) -> String {
        let j = &self.jobs[0];
        let more = match self.jobs.len() {
            1 => String::new(),
            2 => " (and 1 more job like it)".to_string(),
            n => format!(" (and {} more jobs like it)", n - 1),
        };
        let labels = self.labels.join(", ");
        let why = if self.offline.is_empty() {
            "No runner I can see has those labels - register a runner with them, or change the job's runs-on.".to_string()
        } else {
            let (them, it) = if self.offline.len() == 1 {
                ("runner that has them is", "it")
            } else {
                ("runners that have them are", "one")
            };
            format!(
                "The {them} offline: {} - bring {it} back online (start the runner on its machine) and the job will start.",
                self.offline.join(", ")
            )
        };
        let blind = if self.unreadable.is_empty() {
            String::new()
        } else {
            format!(
                " I could not read every runner list ({}), so a matching runner may exist that I cannot see.",
                self.unreadable.join("; ")
            )
        };
        format!(
            "steward: CI on {repo} ({ws}) is stuck waiting for a runner - job '{}' (run {}) has waited {} minutes for a runner labelled {labels}{more}, and no online runner has those labels. {why}{blind} See the runners with: cel ci runners {repo} --workspace {ws}",
            j.name,
            j.run,
            j.waited / 60
        )
    }
}

fn strs(v: Option<&Value>) -> Vec<String> {
    match v {
        Some(Value::Arr(a)) => a
            .iter()
            .filter_map(Value::as_str)
            .map(str::to_string)
            .collect(),
        _ => Vec::new(),
    }
}

/// A label set as it is compared: case does not matter (GitHub's rule).
fn norm(labels: &[String]) -> Vec<String> {
    let mut l: Vec<String> = labels.iter().map(|s| s.to_lowercase()).collect();
    l.sort();
    l.dedup();
    l
}

/// The jobs no online (or busy) runner can take, by label set: a runner
/// matches a job when it carries every label the job asks for.
fn stuck(jobs: &[Value], runners: &Value) -> Vec<Stuck> {
    let github = runners.get_str("provider") == Some("github");
    let rs: Vec<Runner> = match runners.get("runners") {
        Some(Value::Arr(a)) => a
            .iter()
            .map(|r| Runner {
                name: r.get_str("name").unwrap_or("?").to_string(),
                labels: norm(&strs(r.get("labels"))),
                status: r.get_str("status").unwrap_or("unknown").to_string(),
            })
            .collect(),
        _ => Vec::new(),
    };
    let unreadable: Vec<String> = match runners.get("scopes") {
        Some(Value::Arr(a)) => a
            .iter()
            .filter(|s| s.get("readable") != Some(&Value::Bool(true)))
            .map(|s| {
                format!(
                    "the {} {}: {}",
                    s.get_str("scope").unwrap_or("?"),
                    s.get_str("name").unwrap_or("?"),
                    s.get_str("error").unwrap_or("unreadable")
                )
            })
            .collect(),
        _ => Vec::new(),
    };
    let mut groups: Vec<(Vec<String>, Vec<Job>)> = Vec::new();
    for j in jobs {
        let labels = norm(&strs(j.get("labels")));
        // An unevaluated expression (`${{ matrix.os }}`) is no label a
        // runner carries: what the job runs on is not known.
        if labels.is_empty() || labels.iter().any(|l| l.contains("${{")) {
            continue;
        }
        let job = Job {
            name: j.get_str("name").unwrap_or("?").to_string(),
            run: j
                .get("run_id")
                .map_or_else(|| "?".to_string(), Value::interp),
            waited: j
                .get("waited_secs")
                .map(Value::interp)
                .and_then(|s| s.parse().ok())
                .unwrap_or(0),
        };
        match groups.iter_mut().find(|(l, _)| *l == labels) {
            Some((_, js)) => js.push(job),
            None => groups.push((labels, vec![job])),
        }
    }
    let mut out = Vec::new();
    for (labels, mut js) in groups {
        let matching: Vec<&Runner> = rs
            .iter()
            .filter(|r| labels.iter().all(|l| r.labels.contains(l)))
            .collect();
        if matching
            .iter()
            .any(|r| r.status == "online" || r.status == "busy")
        {
            continue;
        }
        if github && matching.is_empty() && !labels.iter().any(|l| l == "self-hosted") {
            continue;
        }
        let mut offline: Vec<String> = matching.iter().map(|r| r.name.clone()).collect();
        offline.sort();
        offline.dedup();
        js.sort_by_key(|j| std::cmp::Reverse(j.waited));
        out.push(Stuck {
            labels,
            jobs: js,
            offline,
            unreadable: unreadable.clone(),
        });
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn v(s: &str) -> Value {
        json::parse(s).unwrap()
    }
    fn jobs(s: &str) -> Vec<Value> {
        match v(s) {
            Value::Arr(a) => a,
            _ => panic!(),
        }
    }

    const FJ: &str = r#"{"provider":"forgejo","scopes":[{"scope":"repo","name":"o/r","readable":true,"error":null},{"scope":"site","name":"h","readable":false,"error":"HTTP 403: no"}],
      "runners":[{"name":"mac","labels":["macOS","arm64"],"status":"offline"},
                 {"name":"nuc","labels":["ubuntu-latest","docker"],"status":"busy"},
                 {"name":"old-mac","labels":["macos"],"status":"offline"}]}"#;

    #[test]
    fn a_job_only_offline_runners_match_names_them() {
        let j = jobs(
            r#"[{"name":"build","run_id":9,"labels":["macos"],"waited_secs":3600},
               {"name":"test","run_id":10,"labels":["MACOS"],"waited_secs":4000},
               {"name":"lint","run_id":11,"labels":["ubuntu-latest"],"waited_secs":4000}]"#,
        );
        let s = stuck(&j, &v(FJ));
        assert_eq!(s.len(), 1, "{s:?}");
        assert_eq!(s[0].labels, vec!["macos"]);
        assert_eq!(s[0].offline, vec!["mac", "old-mac"]);
        assert_eq!(s[0].cause(), "offline:mac,old-mac");
        let m = s[0].message("ws", "r");
        assert!(m.contains("job 'test' (run 10) has waited 66 minutes for a runner labelled macos (and 1 more job like it)"), "{m}");
        assert!(m.contains("offline: mac, old-mac"), "{m}");
        assert!(m.contains("the site h: HTTP 403: no"), "{m}");
    }

    #[test]
    fn a_job_no_runner_matches_says_so_and_a_busy_match_is_not_stuck() {
        let j = jobs(
            r#"[{"name":"gpu","run_id":3,"labels":["gpu","docker"],"waited_secs":2000},
                        {"name":"img","run_id":4,"labels":["docker"],"waited_secs":2000}]"#,
        );
        let s = stuck(&j, &v(FJ));
        assert_eq!(s.len(), 1);
        assert_eq!(s[0].cause(), "none");
        assert!(s[0]
            .message("ws", "r")
            .contains("No runner I can see has those labels"));
    }

    #[test]
    fn github_hosted_jobs_are_left_alone_but_self_hosted_ones_are_not() {
        let gh = v(r#"{"provider":"github","scopes":[],"runners":[]}"#);
        let j = jobs(
            r#"[{"name":"a","run_id":1,"labels":["ubuntu-latest"],"waited_secs":9999},
                        {"name":"b","run_id":2,"labels":["self-hosted","linux"],"waited_secs":9999}]"#,
        );
        let s = stuck(&j, &gh);
        assert_eq!(s.len(), 1);
        assert_eq!(s[0].labels, vec!["linux", "self-hosted"]);
    }

    #[test]
    fn a_job_whose_labels_are_an_unevaluated_expression_is_left_alone() {
        let j = jobs(
            r#"[{"name":"m","run_id":5,"labels":["${{ matrix.os }}"],"waited_secs":9999},
               {"name":"n","run_id":6,"labels":["self-hosted","${{ inputs.arch }}"],"waited_secs":9999}]"#,
        );
        assert!(stuck(&j, &v(FJ)).is_empty());
    }

    #[test]
    fn unword_reads_word_back() {
        for s in ["macos,arm64", "a b%c", "x\ty"] {
            assert_eq!(unword(&word(s)), s);
        }
    }
}
