//! `review_sweep` (was lib/steward.sh `_steward_review_sweep`).
//!
//! OUR OPEN PRS, NUDGED ABOUT WHAT NEEDS THEIR AGENT: approved at the current
//! head (land it), changes requested at the current head (address them), red
//! checks (a red gate is a finding), and - on a Linear workspace - a branch
//! with no ticket in its name after a day's grace. A draft is its author's
//! private work and a `superseded` or `hold` label says leave it; neither is
//! looked at. Every nudge goes through `_steward_pr_nudge`, which picks the
//! PR's owner (the product's agent, or the lane the repo declares, handed back
//! while the lane is not running), holds a PR an open owner decision links,
//! and keeps each key's window.
//!
//! ONLY OUR OWN PRS. The tick lists them once per repo (`solo_owned_prs_load`,
//! in the tick's shell under [`crate::REUSE`] so the solo sweep reuses the
//! listing; `solo_owned_prs_github` is gh's own fields); a colleague's PR is
//! never nudged, and a repo whose listing cannot be read is skipped.
//!
//! HEAD-AWARE. reviewDecision is sticky across pushes: an approval of a head
//! that has since moved still reads APPROVED, and a change request already
//! answered by a push still reads CHANGES_REQUESTED. Only a review of the
//! CURRENT head counts, and a change request is over once a later approval of
//! that head exists.
//!
//! The registry is asked once per pass, and the workspace file read as JSON once
//! per pass (`Tick::workspace_json`): the repo names, the settings and the
//! listing's preparation come from that (forge.rs `prefetch_all`). Through the
//! bridge only what the JSON cannot give plainly - `ws_repo_get url` and
//! `ws_repo_prefixes` of a repo a pass sends for, `ws_ticket`, `ws_name`, the
//! listing of a repo its prefetch could not make - and the nudge itself
//! (`_steward_pr_nudge`, shared with the solo sweep).
//! What the bash read with jq is read here, failing where jq failed: a jq
//! error ended its stream there (the rows before it were read).
//!
//! A REPO AS IT WAS IS NOT ASKED AGAIN (b281 part 5a). Each repo's pass is
//! stamped by its inputs (`read_inputs`, `stamp_of`: the workspace files, the
//! checkout's origin, the listing, the nudge records, the window), read before
//! any bridge call. A pass that sent nothing keeps its stamp until the earliest
//! time it read (a nudge window's end, a ticket's day of grace); a pass that
//! acted, or any repo whose stamp cannot be read, keeps none.

use super::{tab_rows, wsyaml, Step};
use crate::state::window;
use crate::{End, Tick};
use cel_format::json::{self, Value};
use std::cmp::Ordering;
use std::io::Write;
use std::process::{Command, Stdio};

pub(crate) fn run(t: &mut Tick) -> End {
    match sweep(t) {
        Ok(()) | Err(End::Ok) => End::Ok,
        Err(e) => e,
    }
}

/// `out="$(argv)"` where a failure ended the bash step (an unguarded
/// assignment under errexit): the output, else the step fails with its status.
fn must(t: &mut Tick, argv: &[&str]) -> Step<String> {
    let r = t.ask(argv)?;
    if r.ok() {
        Ok(r.out)
    } else {
        Err(End::Fail(r.status))
    }
}

/// `_steward_pr_nudge <wsdir> <ws> <repo> <pr> <head> <agents> <key> <msg>`,
/// a plain statement of the step under the tick's reuse flags.
#[allow(clippy::too_many_arguments)]
fn nudge(
    t: &mut Tick,
    quiet: &mut Quiet,
    wsdir: &str,
    repo: &str,
    pr: &str,
    head: &str,
    agents: &str,
    key: &str,
    msg: &str,
) -> Step<()> {
    // `_steward_pr_nudge` returns at once for a key recorded inside its window
    // (its held check and its due check change nothing on that path), so the
    // window is read here and the call is not made. Such a key is a time limit
    // the repo's stamp must wait for: its window ends at the record plus the window.
    if t.state.recorded_within(key, window()) {
        if let Some(at) = t.state.value(key).and_then(|v| v.parse::<i64>().ok()) {
            quiet.until = quiet.until.min(at + window());
        }
        return Ok(());
    }
    quiet.acted = true;
    let ws = t.ask(&["ws_name", wsdir])?.out;
    t.b.run_env(
        crate::REUSE,
        &[
            "_steward_pr_nudge",
            wsdir,
            &ws,
            repo,
            pr,
            head,
            agents,
            key,
            msg,
        ],
    )
    .map_err(|e| End::Fail(crate::died(e)))
}

fn sweep(t: &mut Tick) -> Step<()> {
    let agents = t.agents.clone();
    if !roster_ok(&agents) {
        return Ok(());
    }
    // ONE QUERY PER GH ACCOUNT for every GitHub repo's open PRs
    // (crate::forge), kept in the tick shell's listing: the loads below - and
    // the solo sweep's after them - answer from it. A repo it did not answer
    // is listed per repo, as before.
    crate::forge::prefetch_all(t)?;
    for ws in t.registry_names()? {
        let Some(wsdir) = t.registry_path(&ws)? else {
            continue;
        };
        if !std::path::Path::new(&format!("{wsdir}/workspace.yaml")).is_file() {
            continue;
        }
        // the names as the prefetch read them: the file's JSON (this pass's memo), else the bridge's reader
        let json = t.workspace_json(&wsdir)?;
        let names = match json.as_deref().and_then(wsyaml::repo_names) {
            Some(n) => n,
            None => t.words(&["ws_repo_names", &wsdir])?,
        };
        for repo in names {
            // A REPO AS IT WAS IS NOT ASKED AGAIN BEFORE ITS TIME (b281 part 5a): its stamp (repo_stamp) is
            // computed from what the sweep reads of it, before any bridge call; while the stamp recorded by the
            // last pass that ended well still holds and no time limit it read has passed, the repo is skipped.
            let now = cel_format::time::epoch_secs();
            let key = format!("review-stamp-{ws}-{repo}");
            let stamp = repo_stamp(t, &ws, &wsdir, &repo);
            if let Some(h) = stamp {
                if stamp_holds(&t.state.record(&key), h, now) {
                    continue;
                }
            }
            let mut quiet = Quiet::default();
            let slug = slug(&must(t, &["ws_repo_get", &wsdir, &repo, "url"])?);
            if slug.is_empty() {
                continue;
            }
            if !t.ok_env(crate::REUSE, &["solo_owned_prs_load", &wsdir, &repo])? {
                continue;
            }
            let Some(listed) = t.get(&["solo_owned_prs_github", &wsdir, &repo])? else {
                continue;
            };
            let Some(prs) = json::parse(&listed).ok().as_ref().and_then(kept) else {
                continue;
            };
            let tprefix = must(t, &["ws_repo_prefixes", &wsdir, &repo])?
                .lines()
                .collect::<Vec<_>>()
                .join("|");
            let tcanon = must(t, &["ws_repo_get", &wsdir, &repo, "prefix"])?;
            let system = t.ask(&["ws_ticket", &wsdir, "system"])?;
            // a setting that could not be read is not "no tickets": the pass leaves out the
            // ticket nudges, and no stamp says that there was nothing to send
            quiet.acted |= system.status != 0;
            let linear = system.out == "linear";
            if linear && !tprefix.is_empty() {
                for row in ticket_cells(&prs) {
                    let [unum, ubranch, uage, uhead] = &row[..] else {
                        continue;
                    };
                    if unum.is_empty() || ticketed(ubranch, &tprefix) {
                        continue;
                    }
                    let born = cel_format::time::parse_iso(uage)
                        .unwrap_or_else(cel_format::time::epoch_secs);
                    if (now - born) / 86400 < 1 {
                        // the grace ends a day after the PR was opened: a time limit the stamp waits for
                        quiet.until = quiet.until.min(born + 86400);
                        continue;
                    }
                    nudge(
                        t,
                        &mut quiet,
                        &wsdir,
                        &repo,
                        unum,
                        uhead,
                        &agents,
                        &format!("{slug}#{unum}-noticket"),
                        &format!(
                            "steward: PR #{unum} on {repo} ({ubranch}) has no {tcanon} ticket in its branch name, so Linear cannot link it and it is invisible on the board. Find or create the ticket (cel-linear search / create), comment the PR link on it, and set its state. Name future branches {tcanon}-<n>-<slug>."
                        ),
                    )?;
                }
            }
            // THE PR'S OWN AGENT opened it and fixes it on the branch: the
            // nudge goes to it, never to a worker it does not have.
            for row in review_cells(&prs) {
                let [num, branch, review, failing, head] = &row[..] else {
                    continue;
                };
                if num.is_empty() {
                    continue;
                }
                let failing = if failing.is_empty() { "0" } else { failing };
                if review == "APPROVED" {
                    nudge(
                        t,
                        &mut quiet,
                        &wsdir,
                        &repo,
                        num,
                        head,
                        &agents,
                        &format!("{slug}#{num}-approved"),
                        &format!(
                            "steward: PR #{num} on {repo} is APPROVED - action it now (merge per policy, or surface for the human)."
                        ),
                    )?;
                } else if review == "CHANGES_REQUESTED" {
                    nudge(
                        t,
                        &mut quiet,
                        &wsdir,
                        &repo,
                        num,
                        head,
                        &agents,
                        &format!("{slug}#{num}-changes"),
                        &format!(
                            "steward: PR #{num} on {repo} has changes requested at its current head - address them on {branch}, push, and ask its reviewer to re-review (cel agent start reviewer --repo {repo} --pr {num} if none is running)."
                        ),
                    )?;
                } else if test_int(failing).is_some_and(|n| n > 0) {
                    nudge(
                        t,
                        &mut quiet,
                        &wsdir,
                        &repo,
                        num,
                        head,
                        &agents,
                        &format!("{slug}#{num}-red"),
                        &format!(
                            "steward: PR #{num} on {repo} has FAILING checks on {branch} - a red gate is a finding: fix it on the branch and push."
                        ),
                    )?;
                }
            }
            // the repo's pass ended well and sent nothing: its stamp is kept, until the earliest time it read or
            // an hour, whichever is first - and only if its inputs are the same once the pass has run (a file
            // that changed during the pass leaves no stamp of the text before it)
            if let Some(h) = stamp {
                if !quiet.acted && settled(Some(h), repo_stamp(t, &ws, &wsdir, &repo)) {
                    let (hex, until) = (
                        format!("{h:016x}"),
                        held_until(quiet.until, now).to_string(),
                    );
                    let _ = t.state.set(&key, &[hex.as_str(), until.as_str()]);
                }
            }
        }
    }
    Ok(())
}

/// What one repo's pass read and did: whether it sent or started anything,
/// and the earliest moment one of the time limits it read passes. Nothing it
/// read is due before that moment.
struct Quiet {
    acted: bool,
    until: i64,
}

impl Default for Quiet {
    fn default() -> Quiet {
        Quiet {
            acted: false,
            until: i64::MAX,
        }
    }
}

/// The inputs of one repo's pass, as its stamp reads them, each read where the
/// sweep reads it: `workspace.yaml` and its gitignored `workspace.local.yaml`
/// overlay (ws_repo_get, ws_repo_prefixes, ws_repo_prefix, ws_ticket,
/// ws_repo_names, ws_name, and the merged view _yqr_ws reads); the checkout's
/// `.git/config`, where the origin of a repo that declares no url is kept; the
/// listing the prefetch cut for the repo (forge.rs cut_of), so the PRs' heads, reviews,
/// checks, labels and creation times; the nudge records of this repo's PRs in the
/// state file (every line with a `#`: a nudge key is `<slug>#<n>-<kind>`); and the
/// nudge window (CEL_STEWARD_WINDOW). The roster is not an input: it is read only
/// when a nudge is attempted, and an attempt leaves no stamp.
#[derive(Debug, Clone, PartialEq, Default)]
struct Inputs {
    /// The stamp's own format, and the installed cel (its build commit): the
    /// same inputs can have another answer after an install.
    format: u32,
    build: String,
    ws: String,
    wsdir: String,
    repo: String,
    window: i64,
    yaml: Vec<u8>,
    local: Option<Vec<u8>>,
    git: Option<Vec<u8>>,
    listing: String,
    nudges: String,
}

/// The format of a stamp: bump it when what a stamp reads changes.
const STAMP_FORMAT: u32 = 1;

/// FNV-1a over every input, each length-prefixed (so two different lists of
/// inputs never make one byte string), with an absent file told from an empty one.
fn stamp_of(i: &Inputs) -> u64 {
    fn put(h: &mut u64, bytes: &[u8]) {
        for c in (bytes.len() as u64).to_le_bytes().iter().chain(bytes) {
            *h ^= *c as u64;
            *h = h.wrapping_mul(0x100000001b3);
        }
    }
    fn opt(h: &mut u64, b: &Option<Vec<u8>>) {
        match b {
            None => put(h, &[0]),
            Some(b) => {
                put(h, &[1]);
                put(h, b);
            }
        }
    }
    let mut h: u64 = 0xcbf29ce484222325;
    put(&mut h, &i.format.to_le_bytes());
    put(&mut h, i.build.as_bytes());
    put(&mut h, i.ws.as_bytes());
    put(&mut h, i.wsdir.as_bytes());
    put(&mut h, i.repo.as_bytes());
    put(&mut h, i.window.to_string().as_bytes());
    put(&mut h, &i.yaml);
    opt(&mut h, &i.local);
    opt(&mut h, &i.git);
    put(&mut h, i.listing.as_bytes());
    put(&mut h, i.nudges.as_bytes());
    h
}

/// A file read where its absence is an answer: Some(None) when it does not
/// exist, None when it cannot be read.
fn optional(path: &str) -> Option<Option<Vec<u8>>> {
    match std::fs::read(path) {
        Ok(b) => Some(Some(b)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Some(None),
        Err(_) => None,
    }
}

/// The inputs of one repo's pass, or None where any of them cannot be read
/// or stamped: a listing the prefetch did not hand over (a failed or partial
/// forge answer), a checkout that is a worktree or a file (its origin is kept
/// elsewhere), or a state file that cannot be read.
fn read_inputs(
    ws: &str,
    wsdir: &str,
    repo: &str,
    listing: Option<&String>,
    state: &std::path::Path,
) -> Option<Inputs> {
    let listing = listing?.clone();
    // A mergeable still UNKNOWN is the forge working it out: a partial answer, never kept.
    if listing.contains("\"mergeable\":\"UNKNOWN\"") {
        return None;
    }
    let yaml = std::fs::read(format!("{wsdir}/workspace.yaml")).ok()?;
    let local = optional(&format!("{wsdir}/workspace.local.yaml"))?;
    let gitdir = format!("{wsdir}/repos/{repo}/.git");
    let git = match std::fs::metadata(&gitdir) {
        Err(_) => None,
        Ok(m) if m.is_dir() => Some(std::fs::read(format!("{gitdir}/config")).ok()?),
        Ok(_) => return None,
    };
    let text = match std::fs::read_to_string(state) {
        Ok(s) => s,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(_) => return None,
    };
    let mut nudges: Vec<&str> = text.lines().filter(|l| l.contains('#')).collect();
    nudges.sort_unstable();
    Some(Inputs {
        format: STAMP_FORMAT,
        build: cel_format::build::COMMIT.to_string(),
        ws: ws.to_string(),
        wsdir: wsdir.to_string(),
        repo: repo.to_string(),
        window: window(),
        yaml,
        local,
        git,
        listing,
        nudges: nudges.join("\n"),
    })
}

/// The longest a stamp holds: an input that was missed costs a repo one full
/// pass an hour, never a PR waiting for good.
const STAMP_MAX_SECS: i64 = 3600;

/// The time a stamp recorded at `now` holds to: the earliest time its pass read,
/// and at most an hour on.
fn held_until(until: i64, now: i64) -> i64 {
    until.min(now + STAMP_MAX_SECS)
}

/// True when the stamp read before a pass is the one read after it: the pass
/// changed none of what it stamps, so the stamp may be recorded.
fn settled(before: Option<u64>, after: Option<u64>) -> bool {
    before.is_some() && before == after
}

/// True when the record a pass left - the stamp and the earliest time it read -
/// still holds: the same stamp, and now before that time.
fn stamp_holds(record: &[String], stamp: u64, now: i64) -> bool {
    let [hex, until, ..] = record else {
        return false;
    };
    hex == &format!("{stamp:016x}") && until.parse::<i64>().is_ok_and(|u| now < u)
}

/// The stamp of one repo's pass as it stands, from the tick's listing and the
/// state file; None where an input cannot be stamped.
fn repo_stamp(t: &Tick, ws: &str, wsdir: &str, repo: &str) -> Option<u64> {
    let listing = t.listed.get(&format!("{wsdir}\x1f{repo}"));
    read_inputs(ws, wsdir, repo, listing, t.state.path()).map(|i| stamp_of(&i))
}

/// `jq -e '.result.agents | type == "array"'`: a roster that was read.
fn roster_ok(agents: &str) -> bool {
    let Ok(v) = json::parse(agents) else {
        return false;
    };
    matches!(
        idx(&v, "result").and_then(|r| idx(r, "agents")),
        Ok(Value::Arr(_))
    )
}

/// The repo's `owner/name` from its url: `sed -E 's#^git@[^:]+:##;
/// s#^https?://[^/]+/##; s#\.git$##'`.
fn slug(url: &str) -> String {
    let mut s = url;
    if let Some(rest) = s.strip_prefix("git@") {
        if let Some(i) = rest.find(':').filter(|&i| i > 0) {
            s = &rest[i + 1..];
        }
    }
    for scheme in ["https://", "http://"] {
        if let Some(rest) = s.strip_prefix(scheme) {
            if let Some(i) = rest.find('/').filter(|&i| i > 0) {
                s = &rest[i + 1..];
            }
            break;
        }
    }
    s.strip_suffix(".git").unwrap_or(s).to_string()
}

/// Is the branch named for a ticket: `grep -qiE "(${tprefix})-[0-9]+"`.
/// Plain ASCII prefixes are matched here; anything a pattern could read
/// differently is asked of grep itself, as the bash did.
fn ticketed(branch: &str, tprefix: &str) -> bool {
    let plain = |s: &str| {
        s.bytes()
            .all(|b| b.is_ascii() && !b"\\.[]()*+?{}^$".contains(&b))
    };
    if plain(tprefix) && branch.is_ascii() {
        let b = branch.to_ascii_lowercase();
        let b = b.as_bytes();
        return tprefix.split('|').any(|p| {
            let p = format!("{}-", p.to_ascii_lowercase());
            (0..b.len()).any(|i| {
                b[i..].starts_with(p.as_bytes())
                    && b.get(i + p.len()).is_some_and(u8::is_ascii_digit)
            })
        });
    }
    let Ok(mut grep) = Command::new("grep")
        .args(["-qiE", &format!("({tprefix})-[0-9]+")])
        .stdin(Stdio::piped())
        .spawn()
    else {
        return false;
    };
    if let Some(mut i) = grep.stdin.take() {
        let _ = i.write_all(branch.as_bytes());
    }
    grep.wait().is_ok_and(|s| s.success())
}

/// `[ "$x" -gt 0 ]`'s reading of an integer: blanks around an optionally
/// signed run of digits; None where test refuses it.
fn test_int(s: &str) -> Option<i64> {
    let t = s.trim_matches([' ', '\t', '\n']);
    let d = t.strip_prefix(['-', '+']).unwrap_or(t);
    if d.is_empty() || !d.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    t.parse().ok()
}

// --- the jq the bash read the listing with -------------------------------------

/// jq's error: it ends the stream.
type Jq<T> = Result<T, ()>;

static NULL: Value = Value::Null;
static EMPTY: Value = Value::Str(String::new());

/// `.k`: an object's member (null when absent), null on null, else an error.
fn idx<'a>(v: &'a Value, k: &str) -> Jq<&'a Value> {
    match v {
        Value::Obj(_) => Ok(v.get(k).unwrap_or(&NULL)),
        Value::Null => Ok(&NULL),
        _ => Err(()),
    }
}

/// `.[]?`: an array's elements, an object's values, else nothing.
fn each_opt(v: &Value) -> Vec<&Value> {
    match v {
        Value::Arr(a) => a.iter().collect(),
        Value::Obj(o) => o.iter().map(|(_, x)| x).collect(),
        _ => Vec::new(),
    }
}

/// `a // b`.
fn alt<'a>(a: &'a Value, b: &'a Value) -> &'a Value {
    if a.truthy() {
        a
    } else {
        b
    }
}

/// `$_STEWARD_JQ_LEFT_ALONE [.[] | select([.labels[]?.name] | left_alone |
/// not)]`: the PRs no `superseded` or `hold` label (any case) leaves alone;
/// None where jq failed.
fn kept(prs: &Value) -> Option<Vec<Value>> {
    let all = match prs {
        Value::Arr(a) => a.iter().collect::<Vec<_>>(),
        Value::Obj(o) => o.iter().map(|(_, v)| v).collect(),
        _ => return None,
    };
    let mut keep = Vec::new();
    for pr in all {
        let mut alone = false;
        for l in each_opt(idx(pr, "labels").ok()?) {
            if let Value::Str(s) = idx(l, "name").ok()? {
                let s = s.to_ascii_lowercase();
                alone |= s == "superseded" || s == "hold";
            }
        }
        if !alone {
            keep.push(pr.clone());
        }
    }
    Some(keep)
}

/// One `@tsv` cell.
fn cell(v: &Value, out: &mut String) -> Jq<()> {
    match v {
        Value::Null => {}
        Value::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        Value::Num(n) => out.push_str(n),
        Value::Str(s) => {
            for c in s.chars() {
                match c {
                    '\\' => out.push_str("\\\\"),
                    '\t' => out.push_str("\\t"),
                    '\n' => out.push_str("\\n"),
                    '\r' => out.push_str("\\r"),
                    c => out.push(c),
                }
            }
        }
        Value::Arr(_) | Value::Obj(_) => return Err(()),
    }
    Ok(())
}

/// `[cells] | @tsv` and its newline.
fn row(cells: &[&Value], out: &mut String) -> Jq<()> {
    let mut line = String::new();
    for (i, c) in cells.iter().enumerate() {
        if i > 0 {
            line.push('\t');
        }
        cell(c, &mut line)?;
    }
    out.push_str(&line);
    out.push('\n');
    Ok(())
}

/// The non-draft PRs, rows up to where jq would have failed.
fn rows(prs: &[Value], f: impl Fn(&Value, &mut String) -> Jq<()>) -> String {
    let mut out = String::new();
    for pr in prs {
        let draft = match idx(pr, "isDraft") {
            Ok(d) => d.truthy(),
            Err(()) => break,
        };
        if !draft && f(pr, &mut out).is_err() {
            break;
        }
    }
    out
}

/// The unticketed-PR rows of the review sweep: `number branch created head`.
fn ticket_cells(prs: &[Value]) -> Vec<Vec<String>> {
    tab_rows(&ticket_rows(prs), 4)
}

/// The review rows of the review sweep: `number branch review failing head`.
fn review_cells(prs: &[Value]) -> Vec<Vec<String>> {
    tab_rows(&review_rows(prs), 5)
}

/// `.[] | select(.isDraft | not) | [.number, .headRefName, .createdAt,
/// (.headRefOid // "-")] | @tsv`.
fn ticket_rows(prs: &[Value]) -> String {
    let dash = Value::str("-");
    rows(prs, |pr, out| {
        row(
            &[
                idx(pr, "number")?,
                idx(pr, "headRefName")?,
                idx(pr, "createdAt")?,
                alt(idx(pr, "headRefOid")?, &dash),
            ],
            out,
        )
    })
}

/// `.[] | select(.isDraft | not) | [.number, .headRefName, <the head-aware
/// review>, <failing checks>, (.headRefOid // "-")] | @tsv`.
fn review_rows(prs: &[Value]) -> String {
    let dash = Value::str("-");
    rows(prs, |pr, out| {
        let review = Value::str(review(pr)?);
        let failing = Value::Num(failing(pr)?.to_string());
        row(
            &[
                idx(pr, "number")?,
                idx(pr, "headRefName")?,
                &review,
                &failing,
                alt(idx(pr, "headRefOid")?, &dash),
            ],
            out,
        )
    })
}

/// `(.commit.oid // "")`.
fn oid(r: &Value) -> Jq<&Value> {
    Ok(alt(idx(idx(r, "commit")?, "oid")?, &EMPTY))
}

fn is(v: &Value, s: &str) -> bool {
    v.as_str() == Some(s)
}

/// The review that counts at the PR's current head:
/// ```jq
/// . as $pr | .headRefOid as $h | ([.reviews[]?] | sort_by(.submittedAt // "")) as $rs
/// | ([$rs[] | select(.state == "CHANGES_REQUESTED")] | last) as $cr
/// | if ($pr.reviewDecision // "") == "APPROVED" then
///     (if [$rs[] | select(.state == "APPROVED" and (.commit.oid // "") == $h)] | length > 0
///      then "APPROVED" else "NONE" end)
///   elif ($pr.reviewDecision // "") == "CHANGES_REQUESTED" then
///     (if $cr != null and ($cr.commit.oid // "") == $h
///         and ([$rs[] | select(.state == "APPROVED" and (.commit.oid // "") == $h
///           and (.submittedAt // "") > ($cr.submittedAt // ""))] | length == 0)
///      then "CHANGES_REQUESTED" else "NONE" end)
///   else "NONE" end
/// ```
fn review(pr: &Value) -> Jq<&'static str> {
    let h = idx(pr, "headRefOid")?;
    let mut rs: Vec<(&Value, &Value)> = Vec::new();
    for r in each_opt(idx(pr, "reviews")?) {
        rs.push((alt(idx(r, "submittedAt")?, &EMPTY), r));
    }
    // jq's sort_by is stable
    rs.sort_by(|a, b| cmp(a.0, b.0));
    let mut cr = None;
    for (at, r) in &rs {
        if is(idx(r, "state")?, "CHANGES_REQUESTED") {
            cr = Some((*at, *r));
        }
    }
    let decision = alt(idx(pr, "reviewDecision")?, &EMPTY);
    // every APPROVED review of the head, in order
    let approved_at_head = || -> Jq<Vec<&Value>> {
        let mut v = Vec::new();
        for (at, r) in &rs {
            if is(idx(r, "state")?, "APPROVED") && eq(oid(r)?, h) {
                v.push(*at);
            }
        }
        Ok(v)
    };
    if is(decision, "APPROVED") {
        return Ok(if approved_at_head()?.is_empty() {
            "NONE"
        } else {
            "APPROVED"
        });
    }
    if is(decision, "CHANGES_REQUESTED") {
        let Some((cr_at, cr)) = cr else {
            return Ok("NONE");
        };
        if !eq(oid(cr)?, h) {
            return Ok("NONE");
        }
        let later = approved_at_head()?
            .into_iter()
            .any(|at| cmp(at, cr_at) == Ordering::Greater);
        return Ok(if later { "NONE" } else { "CHANGES_REQUESTED" });
    }
    Ok("NONE")
}

/// `[.statusCheckRollup[]? | select((.conclusion // .state) as $s | $s ==
/// "FAILURE" or $s == "ERROR")] | length`.
fn failing(pr: &Value) -> Jq<usize> {
    let mut n = 0;
    for c in each_opt(idx(pr, "statusCheckRollup")?) {
        let s = idx(c, "conclusion")?;
        let s = if s.truthy() { s } else { idx(c, "state")? };
        if is(s, "FAILURE") || is(s, "ERROR") {
            n += 1;
        }
    }
    Ok(n)
}

fn rank(v: &Value) -> u8 {
    match v {
        Value::Null => 0,
        Value::Bool(false) => 1,
        Value::Bool(true) => 2,
        Value::Num(_) => 3,
        Value::Str(_) => 4,
        Value::Arr(_) => 5,
        Value::Obj(_) => 6,
    }
}

/// jq's order: by kind (null, false, true, numbers, strings, arrays,
/// objects), numbers by value, strings by bytes, arrays element by element,
/// objects by their sorted keys and then their values in that key order.
fn cmp(a: &Value, b: &Value) -> Ordering {
    match (a, b) {
        (Value::Num(x), Value::Num(y)) => {
            let (x, y) = (
                x.parse::<f64>().unwrap_or(0.0),
                y.parse::<f64>().unwrap_or(0.0),
            );
            x.partial_cmp(&y).unwrap_or(Ordering::Equal)
        }
        (Value::Str(x), Value::Str(y)) => x.as_bytes().cmp(y.as_bytes()),
        (Value::Arr(x), Value::Arr(y)) => {
            for (p, q) in x.iter().zip(y) {
                let o = cmp(p, q);
                if o != Ordering::Equal {
                    return o;
                }
            }
            x.len().cmp(&y.len())
        }
        (Value::Obj(x), Value::Obj(y)) => {
            fn keys(o: &[(String, Value)]) -> Vec<&str> {
                let mut k: Vec<&str> = o.iter().map(|(k, _)| k.as_str()).collect();
                k.sort_unstable();
                k
            }
            let (kx, ky) = (keys(x), keys(y));
            let o = kx
                .iter()
                .map(|k| k.as_bytes())
                .cmp(ky.iter().map(|k| k.as_bytes()));
            if o != Ordering::Equal {
                return o;
            }
            for k in kx {
                let o = cmp(a.get(k).unwrap_or(&NULL), b.get(k).unwrap_or(&NULL));
                if o != Ordering::Equal {
                    return o;
                }
            }
            Ordering::Equal
        }
        _ => rank(a).cmp(&rank(b)),
    }
}

/// jq's `==`.
fn eq(a: &Value, b: &Value) -> bool {
    cmp(a, b) == Ordering::Equal
}

#[cfg(test)]
mod tests {
    use super::*;

    // A PR with no branch name: its created time stays in the created cell.
    #[test]
    fn a_pr_row_with_no_branch_keeps_its_created_time_in_place() {
        let p = prs(
            r#"[{"number":5,"createdAt":"2020-01-01T00:00:00Z","headRefOid":"abc","isDraft":false}]"#,
        );
        assert_eq!(ticket_cells(&p), [["5", "", "2020-01-01T00:00:00Z", "abc"]]);
    }

    fn prs(text: &str) -> Vec<Value> {
        kept(&json::parse(text).unwrap()).unwrap()
    }

    fn rev(state: &str, at: &str, oid: &str) -> String {
        format!(r#"{{"state":"{state}","submittedAt":"{at}","commit":{{"oid":"{oid}"}}}}"#)
    }

    fn state_of(decision: &str, head: &str, reviews: &[String]) -> &'static str {
        let pr = json::parse(&format!(
            r#"{{"number":1,"headRefOid":"{head}","reviewDecision":"{decision}","reviews":[{}]}}"#,
            reviews.join(",")
        ))
        .unwrap();
        review(&pr).unwrap()
    }

    #[test]
    fn a_verdict_counts_only_at_the_current_head() {
        let d1 = "2020-01-02T00:00:00Z";
        let d2 = "2020-01-03T00:00:00Z";
        assert_eq!(
            state_of("APPROVED", "h", &[rev("APPROVED", d1, "h")]),
            "APPROVED"
        );
        assert_eq!(
            state_of("APPROVED", "h", &[rev("APPROVED", d1, "old")]),
            "NONE"
        );
        assert_eq!(
            state_of(
                "CHANGES_REQUESTED",
                "h",
                &[rev("CHANGES_REQUESTED", d1, "old")]
            ),
            "NONE"
        );
        assert_eq!(
            state_of(
                "CHANGES_REQUESTED",
                "h",
                &[rev("CHANGES_REQUESTED", d1, "h")]
            ),
            "CHANGES_REQUESTED"
        );
        // answered by a later approval of the head - in either listing order
        assert_eq!(
            state_of(
                "CHANGES_REQUESTED",
                "h",
                &[rev("APPROVED", d2, "h"), rev("CHANGES_REQUESTED", d1, "h")]
            ),
            "NONE"
        );
        // a later approval of an older head answers nothing
        assert_eq!(
            state_of(
                "CHANGES_REQUESTED",
                "h",
                &[
                    rev("CHANGES_REQUESTED", d1, "h"),
                    rev("APPROVED", d2, "old")
                ]
            ),
            "CHANGES_REQUESTED"
        );
        // an approval before the change request answers nothing either
        assert_eq!(
            state_of(
                "CHANGES_REQUESTED",
                "h",
                &[rev("APPROVED", d1, "h"), rev("CHANGES_REQUESTED", d2, "h")]
            ),
            "CHANGES_REQUESTED"
        );
        assert_eq!(state_of("", "h", &[rev("APPROVED", d1, "h")]), "NONE");
        assert_eq!(state_of("REVIEW_REQUIRED", "h", &[]), "NONE");
    }

    #[test]
    fn rows_are_jqs_tsv_and_stop_where_jq_failed() {
        let p = prs(
            r#"[{"number":7,"headRefName":"a\tb","isDraft":false,"createdAt":"c","headRefOid":null,
                 "statusCheckRollup":[{"conclusion":"FAILURE"},{"__typename":"StatusContext","state":"ERROR"},
                                      {"conclusion":"","state":"FAILURE"},{"conclusion":"SUCCESS"}]},
                {"number":8,"headRefName":"d","isDraft":true},
                {"number":9,"headRefName":{"x":1},"isDraft":null},
                {"number":10,"headRefName":"e"}]"#,
        );
        assert_eq!(ticket_rows(&p), "7\ta\\tb\tc\t-\n");
        assert_eq!(review_rows(&p), "7\ta\\tb\tNONE\t2\t-\n");
    }

    #[test]
    fn left_alone_labels_drop_the_pr_and_a_bad_label_fails() {
        let p = prs(
            r#"[{"number":1,"labels":[{"name":"Hold"}]},{"number":2,"labels":[{"name":"SUPERSEDED"}]},
                        {"number":3,"labels":[{"name":"bug"},{"name":7}]},{"number":4},{"number":5,"labels":"x"}]"#,
        );
        let n: Vec<String> = p
            .iter()
            .map(|v| v.get("number").unwrap().compact())
            .collect();
        assert_eq!(n, ["3", "4", "5"]);
        assert!(kept(&json::parse(r#"[{"labels":["hold"]}]"#).unwrap()).is_none());
        assert!(kept(&json::parse(r#""x""#).unwrap()).is_none());
    }

    #[test]
    fn a_ticket_is_any_prefix_then_a_number_in_any_case() {
        assert!(ticketed("WG-12-x", "WG|OLDWG"));
        assert!(ticketed("feat/oldwg-4-x", "WG|OLDWG"));
        assert!(!ticketed("WG-only", "WG|OLDWG"));
        assert!(!ticketed("noticket", "WG"));
        // grouped: "ABCD|ABC" never reads as "ABCD" or "ABC-<n>"
        assert!(!ticketed("ABCD-x", "ABCD|ABC"));
        // a pattern is grep's to read
        assert!(ticketed("ABC-3", "A.C"));
        assert!(!ticketed("ABCD-3", "A.C"));
    }

    #[test]
    fn slugs_and_rosters() {
        assert_eq!(slug("git@github.com:someone/widget.git"), "someone/widget");
        assert_eq!(slug("https://github.com/someone/slots"), "someone/slots");
        assert_eq!(slug("http://forge.example/a/b.git"), "a/b");
        assert_eq!(slug(""), "");
        assert!(roster_ok(r#"{"result":{"agents":[]}}"#));
        assert!(!roster_ok(""));
        assert!(!roster_ok(r#"{"result":{"agents":{}}}"#));
        assert!(!roster_ok(r#"{"result":"x"}"#));
        assert_eq!(test_int(" 3"), Some(3));
        assert_eq!(test_int("h7"), None);
    }

    fn base() -> Inputs {
        Inputs {
            format: STAMP_FORMAT,
            build: "abc123".into(),
            ws: "w".into(),
            wsdir: "/d/w".into(),
            repo: "r".into(),
            window: 14400,
            yaml: b"name: w\n".to_vec(),
            local: None,
            git: Some(b"[remote \"origin\"]\n".to_vec()),
            listing: "[{\"number\":1}]".into(),
            nudges: "r#1-approved 100".into(),
        }
    }

    /// Changing one input, and only that one, makes the recorded stamp stop
    /// holding - the repo's work is done again - while the unchanged stamp holds.
    fn moves(f: impl FnOnce(&mut Inputs)) {
        let b = base();
        let mut c = b.clone();
        f(&mut c);
        let recorded = [format!("{:016x}", stamp_of(&b)), "2000".to_string()];
        assert!(stamp_holds(&recorded, stamp_of(&b), 1000));
        assert_ne!(stamp_of(&b), stamp_of(&c));
        assert!(!stamp_holds(&recorded, stamp_of(&c), 1000));
    }

    #[test]
    fn a_stamp_moves_with_the_workspace_yaml() {
        moves(|i| i.yaml = b"name: w\nrepos: []\n".to_vec());
    }

    #[test]
    fn a_stamp_moves_with_the_local_overlay() {
        moves(|i| i.local = Some(b"policy: {merge: self}\n".to_vec()));
    }

    #[test]
    fn a_stamp_moves_with_the_checkout_origin() {
        moves(|i| i.git = Some(b"[remote \"origin\"]\n\turl = x\n".to_vec()));
    }

    #[test]
    fn a_stamp_moves_with_the_listing() {
        moves(|i| i.listing = "[{\"number\":2}]".into());
    }

    #[test]
    fn a_stamp_moves_with_a_nudge_record() {
        moves(|i| i.nudges = "r#1-approved 200".into());
    }

    #[test]
    fn a_stamp_moves_with_the_window() {
        moves(|i| i.window = 3600);
    }

    #[test]
    fn a_stamp_moves_with_the_workspace_name() {
        moves(|i| i.ws = "w2".into());
    }

    #[test]
    fn a_stamp_moves_with_the_repo_name() {
        moves(|i| i.repo = "r2".into());
    }

    #[test]
    fn a_stamp_moves_with_the_workspace_directory() {
        moves(|i| i.wsdir = "/d/w2".into());
    }

    #[test]
    fn a_stamp_moves_with_the_installed_build() {
        moves(|i| i.build = "def456".into());
    }

    #[test]
    fn a_stamp_moves_with_its_own_format() {
        moves(|i| i.format = STAMP_FORMAT + 1);
    }

    #[test]
    fn a_torn_or_unreadable_stamp_record_holds_nothing() {
        let s = stamp_of(&base());
        assert!(!stamp_holds(
            &["zz".to_string(), "2000".to_string()],
            s,
            1000
        ));
        assert!(!stamp_holds(&[format!("{s:016x}")], s, 1000));
        assert!(!stamp_holds(&[], s, 1000));
    }

    #[test]
    fn a_stamp_holds_at_most_an_hour() {
        let stamp = stamp_of(&base());
        let rec = [
            format!("{stamp:016x}"),
            held_until(i64::MAX, 1000).to_string(),
        ];
        assert!(stamp_holds(&rec, stamp, 1000 + 3599));
        assert!(!stamp_holds(&rec, stamp, 1000 + 3601));
    }

    #[test]
    fn a_stamp_read_across_a_change_is_not_recorded() {
        let d = scratch("settled");
        let wsdir = d.join("w").display().to_string();
        let listing = "[{\"number\":1,\"mergeable\":\"MERGEABLE\"}]".to_string();
        let state = d.join("state");
        let before = read_inputs("w", &wsdir, "r", Some(&listing), &state).map(|i| stamp_of(&i));
        assert!(settled(before, before));
        std::fs::write(d.join("w/workspace.yaml"), "name: w\nrepos: []\n").unwrap();
        let after = read_inputs("w", &wsdir, "r", Some(&listing), &state).map(|i| stamp_of(&i));
        assert!(!settled(before, after));
        assert!(!settled(None, None));
        let _ = std::fs::remove_dir_all(&d);
    }

    /// A row the prefetch makes from a GraphQL node, as the listing holds it: the same conversion, then the same
    /// compact text the steward reads. Its spelling of an unknown mergeable is what read_inputs refuses.
    #[test]
    fn a_mergeable_still_unknown_leaves_no_stamp() {
        let d = scratch("unknown");
        let wsdir = d.join("w").display().to_string();
        let row = |m: &str| {
            let n = json::parse(&format!(
                r#"{{"number":1,"state":"OPEN","headRefOid":"h","headRefName":"b","baseRefName":"main",
                "isDraft":false,"mergeable":"{m}","mergeStateStatus":"CLEAN","reviewDecision":null}}"#
            ))
            .unwrap();
            crate::forge::gh_pr_list_json(&n).unwrap()
        };
        let listed = |m: &str| json::Value::Arr(vec![row(m)]).compact();
        assert!(
            read_inputs("w", &wsdir, "r", Some(&listed("UNKNOWN")), &d.join("state")).is_none()
        );
        assert!(read_inputs(
            "w",
            &wsdir,
            "r",
            Some(&listed("MERGEABLE")),
            &d.join("state")
        )
        .is_some());
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_stamp_holds_only_until_its_time() {
        let rec = [format!("{:016x}", stamp_of(&base())), "2000".to_string()];
        assert!(stamp_holds(&rec, stamp_of(&base()), 1999));
        assert!(!stamp_holds(&rec, stamp_of(&base()), 2000));
    }

    fn scratch(tag: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!(
            "cel-steward-review-{tag}-{}-{}",
            std::process::id(),
            cel_format::time::epoch_secs()
        ));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(d.join("w/repos/r/.git")).unwrap();
        std::fs::write(d.join("w/workspace.yaml"), "name: w\n").unwrap();
        std::fs::write(d.join("w/repos/r/.git/config"), "[remote \"origin\"]\n").unwrap();
        d
    }

    #[test]
    fn an_unreadable_listing_leaves_no_stamp() {
        let d = scratch("listing");
        let state = d.join("state");
        assert!(read_inputs("w", &d.join("w").display().to_string(), "r", None, &state).is_none());
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_checkout_that_is_a_worktree_is_not_stamped() {
        let d = scratch("worktree");
        std::fs::remove_dir_all(d.join("w/repos/r/.git")).unwrap();
        std::fs::write(d.join("w/repos/r/.git"), "gitdir: /elsewhere\n").unwrap();
        let listing = "[]".to_string();
        let wsdir = d.join("w").display().to_string();
        assert!(read_inputs("w", &wsdir, "r", Some(&listing), &d.join("state")).is_none());
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn an_absent_overlay_and_absent_state_are_stamped_as_absent() {
        let d = scratch("absent");
        let listing = "[]".to_string();
        let wsdir = d.join("w").display().to_string();
        let i = read_inputs("w", &wsdir, "r", Some(&listing), &d.join("state")).unwrap();
        assert_eq!(i.local, None);
        assert_eq!(i.nudges, "");
        let _ = std::fs::remove_dir_all(&d);
    }
}
