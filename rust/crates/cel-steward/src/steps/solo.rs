//! `solo_sweep` (was lib/steward-legacy.sh `_steward_solo_sweep`): a solo
//! product's PRs nudged about what needs its agent - a ready PR to land, and a
//! `changes` verdict on record at its head. The sweep itself is still bash
//! (`_steward_solo_sweep`, and what it calls); what is native here is THE LOOK
//! that decides whether a repo's pass may do anything this tick at all.
//!
//! THE LOOK (b281 part 5c; the bash `_steward_solo_owes` it replaces is gone).
//! For each solo repo it answers `owed` (the repo's pass may send a nudge or
//! write a state record: run it) or `quiet` (no pass can do either). It answers
//! `owed` at each place marked below and at every doubt, and `quiet` only when
//! none holds. Its inputs are the ones the tick already holds or reads here: the
//! repo's listing (the prefetch, `t.listed`), the verdict file, and the state
//! file. The solo repos (their products, modes and repos) and the review policy's
//! extra reviewers come from each workspace's workspace.yaml, read ONCE per pass
//! as JSON (steps/wsyaml.rs, `_yqr -c .`), and the registry is asked once per
//! pass (`Tick::ask`); an answer the JSON cannot give plainly is a doubt, and the
//! bridge's bash reader answers it as before (no extra reviewer is asked of the
//! bridge for a plain policy). Nothing is kept between ticks beyond the pass.
//!
//! The places, read from `_steward_solo_sweep`, `solo_ready_prs` and
//! `_steward_solo_changes`:
//!  - `solo_ready_prs` mails an approved PR at its head (or an `ask`, the forge's
//!    own word) through `_steward_pr_nudge`, whose due check records the key
//!    `solo-ready-<ws>-<repo>-<pr>-<head12>`; a recorded key is never due again.
//!  - `_steward_solo_changes` mails a `changes` verdict at a 40-hex head whose key
//!    `solo-changes-<ws>-<repo>-<pr>-<head12>` is not recorded, unless its idle
//!    set-aside `solo-changes-idle-...` was recorded inside the day; for a
//!    verdict on a PR the forge does not list, the full pass records that set-aside.
//!  - nothing else in the sweep writes state; a failed read sends nothing.
//!
//! The conditions, numbered as the look's own comments had them:
//!  1. an approved PR whose ready key is not recorded inside its window (due)
//!  2. a changes verdict whose changes key is recorded (nothing to say) - quiet
//!  3. a changes verdict whose idle set-aside is inside its day - quiet
//!  4. a changes verdict that is none of 2 or 3 - owed
//!  5. a PR the forge decides (`ask`) - owed
//!  6. an approved PR the review policy gives extra reviewers, or cannot give - owed
//!  7. a repo whose listing the tick does not hold - owed
//!  8. a worktree checkout (its origin is kept elsewhere) - owed
//!  9. a verdict file that is unreadable or does not parse as an object - owed
//!
//! The doubts (owed with nothing to send) cost one bash pass and nothing else,
//! so every doubt answers owed. A verdict file that is absent or empty is no
//! verdicts (quiet, as the bash read it).
//!
//! THE SWEEP. When no repo is owed, the bash sweep is not run at all. When any
//! is, it runs once with `_STEWARD_SOLO_QUIET` naming the quiet repos
//! (`<wsdir>|<repo>` a line): it skips those (the same skip `solo_ready_prs` and
//! `_steward_solo_changes` already honour), and reads no listing for them.

use super::{wsyaml, Step};
use crate::state::{num, State};
use crate::{bridged, End, Tick};
use cel_format::json::{self, Value};
use std::collections::BTreeMap;
use std::path::Path;

/// `_STEWARD_WINDOW=999999999` of solo_ready_prs' nudge: a ready key is due once.
const READY_WINDOW: i64 = 999_999_999;
/// A changes verdict's idle set-aside lasts a day (`_steward_state_within ... 86400`).
const IDLE_SECS: i64 = 86_400;

pub(crate) fn run(t: &mut Tick) -> End {
    match sweep(t) {
        Ok(()) => End::Ok,
        Err(e) => e,
    }
}

/// The look for every solo repo, then the bash sweep for the owed ones (none at all
/// when no repo is owed).
fn sweep(t: &mut Tick) -> Step<()> {
    if !t.prefetched {
        crate::forge::prefetch_all(t)?;
    }
    let now = cel_format::time::epoch_secs();
    // the state file as the look reads it; the bridge's own edits land in the same file
    let st = State::new(t.state.path().to_path_buf());
    // one look per repo, however many products name it
    let mut looks: BTreeMap<String, bool> = BTreeMap::new();
    for (ws, wsdir, repo) in solo_repos(t)? {
        let key = format!("{wsdir}|{repo}");
        if looks.contains_key(&key) {
            continue;
        }
        let listing = t.listed.get(&format!("{wsdir}\x1f{repo}")).cloned();
        let owed = owes(
            &Repo {
                ws: &ws,
                wsdir: &wsdir,
                repo: &repo,
            },
            listing.as_deref(),
            &st,
            now,
            &mut || extras_empty(t, &wsdir, &repo),
        )?;
        looks.insert(key, owed);
    }
    if !looks.values().any(|owed| *owed) {
        return Ok(());
    }
    let quiet: Vec<&str> = looks
        .iter()
        .filter(|(_, owed)| !**owed)
        .map(|(k, _)| k.as_str())
        .collect();
    let quiet = quiet.join("\n");
    let agents = t.agents.clone();
    let mut env = crate::REUSE.to_vec();
    env.push(("_STEWARD_SOLO_QUIET", quiet.as_str()));
    match bridged(t.b.run_env(&env, &["_steward_solo_sweep", &agents])) {
        End::Ok => Ok(()),
        e => Err(e),
    }
}

/// The solo repos as `_steward_solo_sweep` walks them: each registry workspace
/// with a workspace.yaml, each product whose build mode is `solo`, each repo of
/// the product (`ws`, its directory, the repo).
fn solo_repos(t: &mut Tick) -> Step<Vec<(String, String, String)>> {
    let mut repos = Vec::new();
    for ws in t.registry_names()? {
        let Some(wsdir) = t.registry_path(&ws)? else {
            continue;
        };
        if !Path::new(&format!("{wsdir}/workspace.yaml")).is_file() {
            continue;
        }
        // the file as JSON, once per pass; a doubt (None) asks the bridge's readers below
        let json = t.workspace_json(&wsdir)?;
        let products = match json.as_deref().and_then(wsyaml::product_names) {
            Some(p) => p,
            None => t.words(&["ws_product_names", &wsdir])?,
        };
        for product in products {
            let mode = match json
                .as_deref()
                .and_then(|j| wsyaml::build_mode(j, &product))
            {
                Some(m) => m,
                None => t.ask(&["ws_build_mode", &wsdir, &product])?.out,
            };
            if mode.trim_end_matches('\n') != "solo" {
                continue;
            }
            let names = match json
                .as_deref()
                .and_then(|j| wsyaml::product_repos(j, &product))
            {
                Some(r) => r,
                None => t
                    .ask(&["ws_product_repos", &wsdir, &product])?
                    .out
                    .lines()
                    .map(str::to_string)
                    .collect(),
            };
            for repo in names.into_iter().filter(|r| !r.is_empty()) {
                repos.push((ws.clone(), wsdir.clone(), repo));
            }
        }
    }
    Ok(repos)
}

/// `review_extra_entries <wsdir> <repo>` is `[]`: the review policy names no
/// extra reviewer for the repo. A failed read is not `[]`.
pub(crate) fn extras_empty(t: &mut Tick, wsdir: &str, repo: &str) -> Step<bool> {
    if let Some(j) = t.workspace_json(wsdir)? {
        if let Some(quiet) = wsyaml::extra_reviewers_quiet(&j, repo) {
            return Ok(quiet);
        }
    }
    let r = t.ask_quiet(&["review_extra_entries", wsdir, repo])?;
    Ok(r.ok() && r.out.trim_end_matches('\n') == "[]")
}

/// One repo's coordinates, as its state keys name them.
struct Repo<'a> {
    ws: &'a str,
    wsdir: &'a str,
    repo: &'a str,
}

/// The look for one repo: true when its pass may send or write (run it), false
/// when none can. `listing` is the repo's listing as the tick holds it, None
/// when it holds none; `extras_empty` says the review policy names no extra
/// reviewer, asked only for a ready PR whose nudge is recorded; `now` is the
/// clock the state's times are read against.
fn owes(
    r: &Repo,
    listing: Option<&str>,
    st: &State,
    now: i64,
    extras_empty: &mut dyn FnMut() -> Step<bool>,
) -> Step<bool> {
    // 8 a worktree checkout: its origin is kept elsewhere
    if Path::new(&format!("{}/repos/{}/.git", r.wsdir, r.repo)).is_file() {
        return Ok(true);
    }
    // 7 the listing the tick does not hold, or one that does not read
    let Some(prs) = listing.and_then(listing_prs) else {
        return Ok(true);
    };
    // 9 the verdict file, read before any PR: the one read every PR's word takes
    let verdicts = match verdict_file(r.wsdir) {
        Verdicts::Bad => return Ok(true),
        Verdicts::Absent => None,
        Verdicts::Object(v) => Some(v),
    };
    let mut seen: Vec<&str> = Vec::new();
    for pr in &prs {
        // a PR named twice: the first is the one the listing keeps (unique_by)
        let Some(n) = number_of(pr) else {
            return Ok(true);
        };
        if seen.contains(&n) {
            continue;
        }
        seen.push(n);
        // not a draft, not conflicting, a full head: the PRs solo_ready_prs reads
        if !matches!(pr.get("isDraft"), Some(Value::Bool(false)))
            || pr.get_str("mergeable") == Some("CONFLICTING")
        {
            continue;
        }
        let head = match pr.get("headRefOid") {
            None | Some(Value::Null) | Some(Value::Bool(false)) => continue,
            Some(Value::Str(h)) => h.as_str(),
            Some(_) => return Ok(true),
        };
        if !is_sha(head) {
            continue;
        }
        let rec = verdicts
            .as_ref()
            .and_then(|v| v.get(&format!("{}#{n}", r.repo)));
        let word = if plain(rec, "", head) == "approved" {
            "approved"
        } else if pr.get("reviewDecision").is_some() {
            let Ok(decision) = decision_word(pr) else {
                return Ok(true);
            };
            plain(rec, decision, head)
        } else {
            "ask"
        };
        match word {
            // 5 the forge decides: the bash sweep asks it
            "ask" => return Ok(true),
            "approved" => {
                // 1 the ready nudge is due: its key is not recorded inside its window
                let key = format!("solo-ready-{}-{}-{n}-{}", r.ws, r.repo, &head[..12]);
                if !recorded_within(st, &key, READY_WINDOW, now) {
                    return Ok(true);
                }
                // 6 the review policy's extra reviewers read a forge file list
                if !extras_empty()? {
                    return Ok(true);
                }
            }
            _ => {}
        }
    }
    // 9 no verdict file: nothing recorded, so nothing owed from it
    let Some(v) = verdicts else {
        return Ok(false);
    };
    // 2 to 4 each changes verdict at a head: its key recorded, or set aside within its day
    let Ok(rows) = changes_rows(&v, r.repo) else {
        return Ok(true);
    };
    for (pr_num, head) in rows {
        let h12 = &head[..12];
        if st.has(&format!("solo-changes-{}-{}-{pr_num}-{h12}", r.ws, r.repo)) {
            continue;
        }
        let idle = format!("solo-changes-idle-{}-{}-{pr_num}-{h12}", r.ws, r.repo);
        if within(st, &idle, IDLE_SECS, now) {
            continue;
        }
        return Ok(true);
    }
    Ok(false)
}

/// The listing's PR objects, or None when it is not a JSON array.
fn listing_prs(text: &str) -> Option<Vec<Value>> {
    match json::parse(text).ok()? {
        Value::Arr(prs) => Some(prs),
        _ => None,
    }
}

/// A PR's number as jq's `tostring` writes it: a plain integer, else None.
fn number_of(pr: &Value) -> Option<&str> {
    match pr.get("number")? {
        Value::Num(n) if !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()) => Some(n.as_str()),
        _ => None,
    }
}

/// `^[0-9a-f]{40}$`.
fn is_sha(s: &str) -> bool {
    s.len() == 40 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// The forge's review decision as `gh_reviews.decision` maps it (`reviewDecision`
/// read as `{...}[.reviewDecision // ""] // "none"`): an error where jq's object
/// index would fail (a value that is neither null nor a string).
fn decision_word(pr: &Value) -> Result<&'static str, ()> {
    match pr.get("reviewDecision") {
        None | Some(Value::Null) | Some(Value::Bool(false)) => Ok("none"),
        Some(Value::Str(s)) => Ok(match s.as_str() {
            "APPROVED" => "approved",
            "CHANGES_REQUESTED" => "changes_requested",
            "REVIEW_REQUIRED" => "review_required",
            _ => "none",
        }),
        Some(_) => Err(()),
    }
}

/// `solo_plain($v; $rd; $h)` (lib/solo.sh): the plain reviewer's word for a PR
/// at head `h`, from its recorded verdict `rec` (None for no verdict) and the
/// forge's decision `rd`.
fn plain(rec: Option<&Value>, rd: &str, h: &str) -> &'static str {
    if let Some(v @ Value::Obj(_)) = rec {
        if v.get_str("verdict") == Some("approved") && v.get_str("head") == Some(h) {
            return "approved";
        }
    }
    if rd == "approved" {
        return "approved";
    }
    if rd == "changes_requested" {
        return "changes";
    }
    match rec {
        None | Some(Value::Null) | Some(Value::Bool(false)) => "",
        Some(v @ Value::Obj(_)) => {
            if v.get_str("head") != Some(h) {
                "stale"
            } else if v.get_str("verdict") == Some("changes") {
                "changes"
            } else {
                "none"
            }
        }
        Some(_) => "none",
    }
}

enum Verdicts {
    /// No file, or an empty one (`-s` false): no verdicts on record.
    Absent,
    /// A file the look cannot read as an object: a doubt.
    Bad,
    Object(Value),
}

/// `.cel/solo-reviews.json` of a workspace, as the look reads it. A key named twice keeps its last
/// value, as jq's `fromjson` keeps it (json::parse's `set`).
fn verdict_file(wsdir: &str) -> Verdicts {
    let f = format!("{wsdir}/.cel/solo-reviews.json");
    match std::fs::metadata(&f) {
        Err(_) => return Verdicts::Absent,
        Ok(m) if m.len() == 0 => return Verdicts::Absent,
        Ok(_) => {}
    }
    match std::fs::read_to_string(&f)
        .ok()
        .and_then(|t| json::parse(&t).ok())
    {
        Some(v @ Value::Obj(_)) => Verdicts::Object(v),
        _ => Verdicts::Bad,
    }
}

/// The `<num> <head>` of each `changes` verdict at a 40-hex head for `<repo>#`
/// (`_SOLO_CHANGES_JQ`): an error (a doubt) where that jq fails - a root that is
/// not an object, or a head that is neither null nor a string.
fn changes_rows(root: &Value, repo: &str) -> Result<Vec<(String, String)>, ()> {
    let Value::Obj(kvs) = root else {
        return Err(());
    };
    let prefix = format!("{repo}#");
    let mut rows = Vec::new();
    for (k, v) in kvs {
        let Some(n) = k.strip_prefix(&prefix) else {
            continue;
        };
        if n.is_empty() || !n.bytes().all(|b| b.is_ascii_digit()) {
            continue;
        }
        if v.get_str("verdict") != Some("changes") {
            continue;
        }
        match v.get("head") {
            None | Some(Value::Null) | Some(Value::Bool(false)) => {}
            Some(Value::Str(h)) if is_sha(h) => rows.push((n.to_string(), h.clone())),
            Some(Value::Str(_)) => {}
            Some(_) => return Err(()),
        }
    }
    Ok(rows)
}

/// `_steward_due_recorded <key> <now> <window>`: the key's last record is a whole
/// time inside the window.
fn recorded_within(st: &State, key: &str, window: i64, now: i64) -> bool {
    match st.value(key) {
        Some(v) if !v.is_empty() && v.bytes().all(|b| b.is_ascii_digit()) => {
            v.parse::<i64>().is_ok_and(|t| now - t < window)
        }
        _ => false,
    }
}

/// `_steward_state_within <key> <window>`: the key's last record's time (awk's
/// number, so a non-number reads as zero) is inside the window.
fn within(st: &State, key: &str, window: i64, now: i64) -> bool {
    match st.value(key) {
        Some(v) if !v.is_empty() => (now as f64) - num(&v) < window as f64,
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The clock of every test: recorded keys are this minus a few seconds.
    const NOW: i64 = 1_800_000_000;

    /// A head: forty hex digits, the number's own.
    fn head(n: u32) -> String {
        format!("{n:040}")
    }

    /// An open, non-draft PR as the listing holds it: a head of `head(n)`, with
    /// the forge's decision (None: the key is absent, as Forgejo's list has it).
    fn pr(n: u32, decision: Option<&str>) -> String {
        let rd = match decision {
            Some(d) => format!(r#","reviewDecision":"{d}""#),
            None => String::new(),
        };
        format!(
            r#"{{"number":{n},"isDraft":false,"mergeable":"MERGEABLE","headRefOid":"{}","headRefName":"b{n}"{rd}}}"#,
            head(n)
        )
    }

    fn listing(prs: &[String]) -> String {
        format!("[{}]", prs.join(","))
    }

    /// A workspace directory of one repo `widget`, cleaned up when dropped.
    struct Ws(std::path::PathBuf);
    impl Ws {
        fn new(tag: &str) -> Ws {
            let d = std::env::temp_dir().join(format!(
                "cel-steward-solo-{tag}-{}-{}",
                std::process::id(),
                NOW
            ));
            let _ = std::fs::remove_dir_all(&d);
            std::fs::create_dir_all(d.join("repos/widget")).unwrap();
            std::fs::create_dir_all(d.join(".cel")).unwrap();
            Ws(d)
        }
        fn dir(&self) -> String {
            self.0.display().to_string()
        }
        fn verdicts(&self, text: &str) {
            std::fs::write(self.0.join(".cel/solo-reviews.json"), text).unwrap();
        }
        fn state(&self, lines: &[String]) -> State {
            let f = self.0.join("state");
            let text: String = lines.iter().map(|l| format!("{l}\n")).collect();
            std::fs::write(&f, text).unwrap();
            State::new(f)
        }
        fn worktree(&self) {
            std::fs::write(self.0.join("repos/widget/.git"), "gitdir: /elsewhere\n").unwrap();
        }
    }
    impl Drop for Ws {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// The look on one workspace: `listing` as the tick holds it, `extras` the
    /// policy's answer, `state` the records a tick finds.
    fn look(ws: &Ws, listing: Option<&str>, extras: bool, state: &[String]) -> (bool, Vec<bool>) {
        let st = ws.state(state);
        let dir = ws.dir();
        let mut asked = Vec::new();
        let owed = owes(
            &Repo {
                ws: "sq",
                wsdir: &dir,
                repo: "widget",
            },
            listing,
            &st,
            NOW,
            &mut || {
                asked.push(true);
                Ok(extras)
            },
        )
        .ok()
        .expect("the look answers from the inputs it is given");
        (owed, asked)
    }

    fn at(key: &str, when: i64) -> String {
        format!("{key} {when}")
    }

    fn ready_key(n: u32) -> String {
        format!("solo-ready-sq-widget-{n}-{}", &head(n)[..12])
    }

    fn changes_key(n: u32) -> String {
        format!("solo-changes-sq-widget-{n}-{}", &head(n)[..12])
    }

    fn idle_key(n: u32) -> String {
        format!("solo-changes-idle-sq-widget-{n}-{}", &head(n)[..12])
    }

    /// `{"widget#<n>": {verdict, head, by, note}}` for each verdict.
    fn changes_at(n: u32, head_of: &str) -> String {
        format!(
            r#"{{"widget#{n}":{{"verdict":"changes","head":"{head_of}","by":"reviewer","note":"x"}}}}"#
        )
    }

    // The sixteen states of tests/steward-solo-quiet.test.sh, each as the tick finds it. The
    // comment on each names the condition that decides it.

    #[test]
    fn state_empty_is_quiet() {
        let ws = Ws::new("empty");
        let (owed, asked) = look(&ws, Some(&listing(&[])), true, &[]);
        assert!(!owed);
        assert!(asked.is_empty());
    }

    #[test]
    fn state_approved_unrecorded_owes_on_1() {
        let ws = Ws::new("approved-unrec");
        let (owed, asked) = look(&ws, Some(&listing(&[pr(7, Some("APPROVED"))])), true, &[]);
        assert!(
            owed,
            "an approved PR whose ready key is not recorded is due"
        );
        assert!(
            asked.is_empty(),
            "the policy is asked only for a recorded ready PR"
        );
    }

    #[test]
    fn state_approved_recorded_is_quiet_on_1_and_6() {
        let ws = Ws::new("approved-rec");
        let st = [at(&ready_key(7), NOW - 10)];
        let (owed, asked) = look(&ws, Some(&listing(&[pr(7, Some("APPROVED"))])), true, &st);
        assert!(!owed);
        assert_eq!(asked.len(), 1, "a recorded ready PR asks the policy once");
    }

    #[test]
    fn state_changes_listed_unrecorded_owes_on_4() {
        let ws = Ws::new("changes-listed");
        ws.verdicts(&changes_at(7, &head(7)));
        let (owed, _) = look(&ws, Some(&listing(&[pr(7, Some(""))])), true, &[]);
        assert!(owed);
    }

    #[test]
    fn state_changes_listed_recorded_is_quiet_on_2() {
        let ws = Ws::new("changes-listed-rec");
        ws.verdicts(&changes_at(7, &head(7)));
        let st = [at(&changes_key(7), 1)];
        let (owed, _) = look(&ws, Some(&listing(&[pr(7, Some(""))])), true, &st);
        assert!(!owed);
    }

    #[test]
    fn state_changes_unlisted_unrecorded_owes_on_4() {
        let ws = Ws::new("changes-unlisted");
        ws.verdicts(&changes_at(8, &head(8)));
        let (owed, _) = look(&ws, Some(&listing(&[pr(7, Some(""))])), true, &[]);
        assert!(owed);
    }

    #[test]
    fn state_changes_unlisted_idle_fresh_is_quiet_on_3() {
        let ws = Ws::new("changes-idle-fresh");
        ws.verdicts(&changes_at(8, &head(8)));
        let st = [at(&idle_key(8), NOW - 100)];
        let (owed, _) = look(&ws, Some(&listing(&[pr(7, Some(""))])), true, &st);
        assert!(!owed);
    }

    #[test]
    fn state_changes_unlisted_idle_expired_owes_on_4() {
        let ws = Ws::new("changes-idle-expired");
        ws.verdicts(&changes_at(8, &head(8)));
        let st = [at(&idle_key(8), NOW - 200_000)];
        let (owed, _) = look(&ws, Some(&listing(&[pr(7, Some(""))])), true, &st);
        assert!(owed, "a set-aside older than its day is not kept");
    }

    #[test]
    fn state_listing_unreadable_owes_on_7() {
        let ws = Ws::new("listing-unreadable");
        let st = [at(&ready_key(7), NOW - 10)];
        let (owed, _) = look(&ws, None, true, &st);
        assert!(owed, "no listing the tick holds is a doubt");
    }

    #[test]
    fn state_no_decision_key_owes_on_5() {
        let ws = Ws::new("no-decision");
        let st = [at(&ready_key(7), NOW - 10)];
        let (owed, _) = look(&ws, Some(&listing(&[pr(7, None)])), true, &st);
        assert!(
            owed,
            "a listing without the forge's decision is the forge's word to ask"
        );
    }

    #[test]
    fn state_worktree_checkout_owes_on_8() {
        let ws = Ws::new("worktree");
        ws.worktree();
        let st = [at(&ready_key(7), NOW - 10)];
        let (owed, _) = look(&ws, Some(&listing(&[pr(7, Some("APPROVED"))])), true, &st);
        assert!(owed);
    }

    #[test]
    fn state_extras_approved_owes_on_6() {
        let ws = Ws::new("extras");
        let st = [at(&ready_key(7), NOW - 10)];
        let (owed, asked) = look(&ws, Some(&listing(&[pr(7, Some("APPROVED"))])), false, &st);
        assert!(
            owed,
            "an approved PR the policy gives extra reviewers is not quiet"
        );
        assert_eq!(asked.len(), 1);
    }

    #[test]
    fn state_verdict_unparsable_owes_on_9() {
        let ws = Ws::new("unparsable");
        ws.verdicts("not json");
        let st = [at(&ready_key(7), NOW - 10)];
        let (owed, _) = look(&ws, Some(&listing(&[pr(7, Some("APPROVED"))])), true, &st);
        assert!(owed);
    }

    #[test]
    fn state_red_check_unrecorded_owes_on_1() {
        let ws = Ws::new("red");
        let (owed, _) = look(&ws, Some(&listing(&[pr(7, Some("APPROVED"))])), true, &[]);
        assert!(
            owed,
            "a red check is the review sweep's; the ready nudge is due either way"
        );
    }

    #[test]
    fn state_open_unapproved_is_quiet() {
        let ws = Ws::new("open");
        let (owed, asked) = look(&ws, Some(&listing(&[pr(7, Some(""))])), true, &[]);
        assert!(!owed);
        assert!(asked.is_empty());
    }

    #[test]
    fn state_mixed_owes_on_4() {
        let ws = Ws::new("mixed");
        ws.verdicts(&changes_at(7, &head(7)));
        let st = [at(&ready_key(7), NOW - 10)];
        let (owed, _) = look(&ws, Some(&listing(&[pr(7, Some("APPROVED"))])), true, &st);
        assert!(owed);
    }

    // The verdict's own rule, row by row. A file that is absent or empty is no
    // verdicts; one that does not parse, or names a key twice, is a doubt.

    #[test]
    fn an_empty_verdict_file_is_no_verdicts() {
        let ws = Ws::new("empty-file");
        ws.verdicts("");
        let (owed, _) = look(&ws, Some(&listing(&[])), true, &[]);
        assert!(!owed);
    }

    #[test]
    fn a_repeated_key_in_the_verdict_file_keeps_its_last_value() {
        // jq's fromjson keeps the last record of a key: the earlier changes verdict is replaced by a none
        let ws = Ws::new("dup-key");
        ws.verdicts(&format!(
            r#"{{"widget#7":{{"verdict":"changes","head":"{}"}},"widget#7":{{"verdict":"none"}}}}"#,
            head(7)
        ));
        let (owed, _) = look(&ws, Some(&listing(&[])), true, &[]);
        assert!(!owed);
    }

    #[test]
    fn a_verdict_file_that_cannot_be_read_is_a_doubt() {
        // a directory where the file is: its size reads, its text does not
        let ws = Ws::new("unreadable");
        std::fs::create_dir_all(ws.0.join(".cel/solo-reviews.json")).unwrap();
        let (owed, _) = look(&ws, Some(&listing(&[])), true, &[]);
        assert!(owed);
    }

    #[test]
    fn a_changes_head_that_is_not_text_is_a_doubt() {
        let ws = Ws::new("head-number");
        ws.verdicts(r#"{"widget#7":{"verdict":"changes","head":7}}"#);
        let (owed, _) = look(&ws, Some(&listing(&[])), true, &[]);
        assert!(owed);
    }

    #[test]
    fn a_changes_verdict_at_a_short_head_is_not_a_row() {
        let ws = Ws::new("short-head");
        ws.verdicts(r#"{"widget#7":{"verdict":"changes","head":"abc"}}"#);
        let (owed, _) = look(&ws, Some(&listing(&[])), true, &[]);
        assert!(!owed);
    }

    #[test]
    fn the_word_follows_the_verdict_and_the_forge_as_solo_plain_does() {
        let h = head(7);
        let approved = format!(r#"{{"verdict":"approved","head":"{h}"}}"#);
        let v = json::parse(&approved).unwrap();
        assert_eq!(plain(Some(&v), "", &h), "approved");
        assert_eq!(plain(None, "approved", &h), "approved");
        assert_eq!(plain(None, "changes_requested", &h), "changes");
        assert_eq!(plain(None, "none", &h), "");
        let other = json::parse(r#"{"verdict":"approved","head":"abc"}"#).unwrap();
        assert_eq!(plain(Some(&other), "", &h), "stale");
        let bare = json::parse("true").unwrap();
        assert_eq!(plain(Some(&bare), "none", &h), "none");
        assert_eq!(
            decision_word(&json::parse(r#"{"reviewDecision":"REVIEW_REQUIRED"}"#).unwrap()),
            Ok("review_required")
        );
        assert!(decision_word(&json::parse(r#"{"reviewDecision":true}"#).unwrap()).is_err());
    }

    #[test]
    fn a_recorded_key_is_read_as_the_bash_read_it() {
        let ws = Ws::new("recorded-reads");
        let st = ws.state(&[
            at("k-old", NOW - 1),
            at("k-new", NOW - 1),
            at("k-new", NOW - 1_000_000_000),
            at("k-back", NOW - 1_000_000_000),
            at("k-back", NOW - 1),
            at("k-text", NOW - 5),
            "k-text not-a-time".to_string(),
        ]);
        assert!(recorded_within(&st, "k-old", 999_999_999, NOW));
        assert!(
            !recorded_within(&st, "k-new", 999_999_999, NOW),
            "the last record decides"
        );
        assert!(
            recorded_within(&st, "k-back", 999_999_999, NOW),
            "and a later one can bring it back"
        );
        assert!(!recorded_within(&st, "k-text", 999_999_999, NOW));
        assert!(!recorded_within(&st, "missing", 999_999_999, NOW));
        assert!(!within(&st, "missing", IDLE_SECS, NOW));
        assert!(!within(&st, "k-text", IDLE_SECS, NOW));
    }
}
