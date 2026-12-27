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
//! Through the bridge, because the rules live in other bash: the registry and
//! workspace YAML (`registry_names`, `registry_path`, `ws_repo_names`,
//! `ws_repo_get`, `ws_repo_prefixes`, `ws_ticket`, `ws_name`), the listing,
//! and the nudge itself (`_steward_pr_nudge`, shared with the solo sweep).
//! What the bash read with jq is read here, failing where jq failed: a jq
//! error ended its stream there (the rows before it were read).

use super::{tsv_rows, Step};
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
    // window is read here and the call is not made.
    if t.state.recorded_within(key, window()) {
        return Ok(());
    }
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
    crate::forge::prefetch_prs(t, &wanted)?;
    for ws in t.registry_names()? {
        let Some(wsdir) = t.registry_path(&ws)? else {
            continue;
        };
        if !std::path::Path::new(&format!("{wsdir}/workspace.yaml")).is_file() {
            continue;
        }
        for repo in t.words(&["ws_repo_names", &wsdir])? {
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
            let linear = t.ask(&["ws_ticket", &wsdir, "system"])?.out == "linear";
            if linear && !tprefix.is_empty() {
                let now = cel_format::time::epoch_secs();
                for row in tsv_rows(&ticket_rows(&prs), 4) {
                    let [unum, ubranch, uage, uhead] = &row[..] else {
                        continue;
                    };
                    if unum.is_empty() || ticketed(ubranch, &tprefix) {
                        continue;
                    }
                    let born = cel_format::time::parse_iso(uage)
                        .unwrap_or_else(cel_format::time::epoch_secs);
                    if (now - born) / 86400 < 1 {
                        continue;
                    }
                    nudge(
                        t,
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
            for row in tsv_rows(&review_rows(&prs), 5) {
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
        }
    }
    Ok(())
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
}
