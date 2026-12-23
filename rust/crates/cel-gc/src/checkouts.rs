//! REVIEWER CHECKOUTS, LONG AFTER THEIR REVIEW (port of
//! `_gc_review_checkouts`). A finished reviewer's checkout is kept on purpose
//! (`cel agent start reviewer` for its PR brings it back) and a live reviewer's is
//! never touched, so the checkouts under <reviews> (lib/run.sh
//! reviewer_checkout_path) only ever grew - by the hundred. One goes when
//! every one of these is a fact:
//!   - gc can name it: a directory directly under <reviews>, not a symlink, a
//!     git checkout (linked worktree or private clone) of a repo a registered
//!     workspace declares, named <repo>-pr-<n>[-<kind>-<focus>][.round.<x>];
//!   - no reviewer of that PR is recorded (reviewers.json), and no pane, and
//!     no process of this user - its cwd or an open file - is in it (only
//!     this user's processes are visible in /proc; one whose cwd or files
//!     cannot be read keeps every checkout, bar an exited one, a system
//!     process, and smbd, which keeps only a checkout inside, equal to or
//!     containing a share it exports: [`procs::open_paths`]);
//!   - its PR is merged or closed, asked of the repo's own forge as the
//!     reviewer pass asks (GitHub by its declared owner/name, Forgejo
//!     through forge_pr_view), the answer naming exactly that PR, and closed
//!     (an ISO-8601 instant from 2000 on, [`epoch`]) more than
//!     CEL_REVIEW_CHECKOUT_KEEP_DAYS days ago (default 3); unreadable is kept;
//!   - nothing in it is its own: no untracked or modified file (ignored build
//!     output is not), no commit only it has, and a private clone proves it
//!     is the PR's - one that cannot is kept and named;
//!   - no retained Rex retirement packet cites it (#284's evidence rule,
//!     through the bridge: every packet read once for the pass,
//!     rex_reviewer_checkouts_preserved, and the one checkout asked again
//!     before its removal, rex_reviewer_checkout_preserved).
//!
//! A CHECKOUT WHOSE GIT ENTRY IS LOST (its .git names a git record that is
//! gone: lib/common.sh _worktree_entry_lost) has no git to name it or read its
//! status. cel's own retirement record does instead: a retained reviewer packet
//! that names its folder, for one declared repo's PR, whose retirement
//! completed (rex_reviewer_retired_checkout). Its files must then be exactly
//! those of the commit that retirement recorded, in the repo's main checkout,
//! ignoring only the regenerable folders gc ignores
//! (rex_reviewer_checkout_matches_head). Anything else is kept and named:
//! unrecorded (no packet names it), unfinished (its retirement did not
//! complete), differs (a file changed, is extra or is missing), no-commit
//! (the commit is not in the repo), unresolved (the records disagree).
//!
//! The pass reads all this once to choose; then, under the agent launch lock
//! a reviewer's start holds, [`Gc::rc_final`] asks every question again right
//! before the remove. A linked worktree goes by a plain `git worktree
//! remove`, which itself refuses one that changed since; a private clone by
//! rm. The verdicts and evidence in the workspace (.cel/reviews,
//! .cel/solo-reviews.json) are never touched.
//!
//! ONE PASS IS BOUNDED: at most CEL_GC_REVIEW_CHECKOUT_CAP (default 30)
//! checkouts are asked of the forge per pass, oldest first. What the forge
//! said is remembered (gc-review-checkouts.json) only to skip asking again -
//! an open PR for an hour, a recent close until its window ends; a removal
//! always rests on a fresh answer.

use crate::procs::{self, overlaps, Open};
use crate::sys::{self, git, ok, out, readlink_f, warn};
use crate::{lines, samba, Gc, R};
use cel_format::json::{self, Value};
use std::collections::{HashMap, HashSet};
use std::fs::{File, OpenOptions};
use std::os::unix::fs::{DirBuilderExt, MetadataExt};
use std::path::Path;
use std::process::{Command, Stdio};

/// Why a checkout was kept, in the order the summary lists them.
const REASONS: [&str; 17] = [
    "reviewer",
    "live",
    "busy",
    "open-pr",
    "recent",
    "unknown",
    "unique",
    "unproven",
    "evidence",
    "deferred",
    "refused",
    "link",
    "unrecorded",
    "unfinished",
    "differs",
    "no-commit",
    "unresolved",
];

/// Whose checkout it is (`_gc_rc_identify`): the workspace and declared repo
/// whose clone it is a worktree of (a private clone: whose name it carries),
/// the PR its name gives, and the clone's common git dir ("" for a private
/// clone).
#[derive(Debug, Clone, PartialEq, Eq)]
struct Ident {
    wsdir: String,
    repo: String,
    pr: String,
    common: String,
    /// Set for a checkout whose git entry is lost ([`Gc::lost_ident`]): the
    /// head its retirement recorded, and the repo's main checkout it is looked
    /// for in.
    lost: Option<Lost>,
}

/// What cel's retirement record says of a lost-entry checkout's commit.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Lost {
    head: String,
    repodir: String,
}

/// A keep the final check or [`Gc::rc_holds`] gives: its reason and, when
/// it names something the owner may want, a detail listed at the end.
type Veto = (&'static str, String);

/// Where [`Gc::rc_holds`] reads the retirement-evidence veto from.
enum Cited<'a> {
    /// One lookup for this checkout, now: the final check before a removal.
    Fresh,
    /// The pass's one read of every retained packet ([`Gc::rc_cited`]), made
    /// the first time a checkout needs it.
    Pass(&'a mut Option<HashSet<String>>),
}

#[derive(Default)]
struct Tally {
    dry: bool,
    why: HashMap<&'static str, u64>,
    own: Vec<String>,
}

impl Tally {
    /// `_gc_rc_keep`.
    fn keep(&mut self, d: &str, r: &'static str) {
        *self.why.entry(r).or_insert(0) += 1;
        if self.dry {
            out(&format!("  kept review checkout {d}: {r}\n"));
        }
    }

    /// `_gc_rc_note`.
    fn note(&mut self, d: &str, (r, detail): Veto) {
        if !detail.is_empty() {
            self.own.push(detail);
        }
        self.keep(d, r);
    }
}

impl Gc {
    /// `_gc_review_checkouts <dry>`, given the declared clones (`_gc_rc_clones`
    /// lines): the summary fragment for the closing line.
    pub(crate) fn review_checkouts(&mut self, clones: &str) -> R<String> {
        let dry = self.o.dry;
        let blind = |why: &str| {
            warn(&format!("review checkouts: {why} - every one kept"));
            format!(", review checkouts kept ({why})")
        };
        let none = ", 0 review checkouts removed".to_string();
        let dir = self.b.call(&["_run_review_dir"])?.out;
        if !Path::new(&dir).is_dir() {
            return Ok(none);
        }
        let Some(dir) = readlink_f(&dir) else {
            return Ok(none);
        };
        let days = std::env::var("CEL_REVIEW_CHECKOUT_KEEP_DAYS")
            .ok()
            .filter(|d| procs_digits(d))
            .map_or(3, |d| bash_int(&d));
        let cap: u64 = match std::env::var("CEL_GC_REVIEW_CHECKOUT_CAP") {
            Ok(c) if procs_digits(&c) && !c.starts_with('0') => c.parse().unwrap_or(u64::MAX),
            _ => 30,
        };
        let window = days.wrapping_mul(86400);
        let now = sys::now();
        let rows = self.b.call_quiet(&["reviewers_rows"])?;
        if !rows.ok() {
            return Ok(blind("the reviewer registry is unreadable"));
        }
        let rows = json::parse(&rows.out).unwrap_or(Value::Null);
        let roster = self.b.call_quiet(&["cel_agent_list"])?;
        let Some(panes) = roster.ok().then(|| roster_cwds(&roster.out)).flatten() else {
            return Ok(blind("the agent roster is unreadable"));
        };
        let Some(open) = self.open_at(&dir)? else {
            return Ok(blind("cannot read every process's cwd and open files"));
        };
        let f = self.env_path("CEL_GC_REVIEW_CHECKOUT_STATE", "gc-review-checkouts.json");
        let mut cache = match std::fs::read_to_string(&f) {
            Ok(t) if !t.is_empty() => match json::parse(&t) {
                Ok(v @ Value::Obj(_)) => v,
                _ => Value::Obj(Vec::new()),
            },
            _ => Value::Obj(Vec::new()),
        };
        let mut t = Tally {
            dry,
            ..Tally::default()
        };
        let (mut removed, mut kib_total, mut looked) = (0u64, 0u64, 0u64);
        let mut cited = None;
        // Oldest first: the longest-settled checkouts go first under the cap.
        let items = items(&dir);
        for d in &items {
            let d = d.as_str();
            if !Path::new(d).is_dir() {
                continue;
            }
            // a link in the folder is never a checkout gc removes, and the summary says so
            if is_symlink(d) {
                t.keep(d, "link");
                continue;
            }
            let id = match identify(d, clones) {
                Some(id) => id,
                None => match self.lost_ident(d, clones)? {
                    Ok(id) => id,
                    Err(v) => {
                        t.note(d, v);
                        continue;
                    }
                },
            };
            if recorded(&rows, &id.repo, &id.pr) {
                t.keep(d, "reviewer");
                continue;
            }
            if within(d, &panes) || within(d, &open.paths) || overlaps(d, &open.shares) {
                t.keep(d, "live");
                continue;
            }
            let (cstate, cached_at, cclosed) = cached(&cache, d);
            if cstate == "OPEN"
                && cached_at.is_some_and(|at| at <= now && now.wrapping_sub(at) < 3600)
            {
                t.keep(d, "open-pr");
                continue;
            }
            let mut old = false;
            if matches!(cstate.as_str(), "MERGED" | "CLOSED") {
                if now.wrapping_sub(cclosed) < window {
                    t.keep(d, "recent");
                    continue;
                }
                old = true;
            }
            // Known settled long ago: what it holds is read before the forge
            // is asked again, so a checkout kept for its own files spends no
            // lookup per pass.
            if old {
                if let Some(v) = self.rc_holds(d, &id, Cited::Pass(&mut cited))? {
                    t.note(d, v);
                    continue;
                }
            }
            if looked >= cap {
                t.keep(d, "deferred");
                continue;
            }
            looked += 1;
            let repodir = format!("{}/repos/{}", id.wsdir, id.repo);
            let answer = self.forge_pr_json(
                &id.wsdir,
                &id.repo,
                &repodir,
                &id.pr,
                "state,closedAt,mergedAt,headRefOid",
                true,
            )?;
            let (state, ts, head) = answer
                .as_deref()
                .and_then(forge_answer)
                .unwrap_or_else(|| ("UNKNOWN".into(), String::new(), String::new()));
            let closed = match state.as_str() {
                "OPEN" => {
                    cache.set(
                        d,
                        Value::obj([
                            ("state", Value::str("OPEN")),
                            ("at", Value::Num(now.to_string())),
                        ]),
                    );
                    t.keep(d, "open-pr");
                    continue;
                }
                "MERGED" | "CLOSED" => {
                    let Some(closed) = epoch(&ts) else {
                        t.keep(d, "unknown");
                        continue;
                    };
                    cache.set(
                        d,
                        Value::obj([
                            ("state", Value::str(state.clone())),
                            ("at", Value::Num(now.to_string())),
                            ("closed", Value::Num(closed.to_string())),
                        ]),
                    );
                    closed
                }
                _ => {
                    t.keep(d, "unknown");
                    continue;
                }
            };
            if now.wrapping_sub(closed) < window {
                t.keep(d, "recent");
                continue;
            }
            let kib = du_k(d);
            let age = now.wrapping_sub(closed) / 86400;
            // Every veto again, adjacent to the remove. A real removal holds
            // the launch lock around it; a dry run takes no lock and removes
            // nothing, but asks the same questions.
            let verdict = if dry {
                self.rc_final(d, &id, clones, &head)?
            } else {
                match self.launch_lock()? {
                    Some(lock) => {
                        let v = self.rc_final(d, &id, clones, &head)?;
                        drop(lock);
                        v
                    }
                    None => Err(("busy", String::new())),
                }
            };
            if let Err(v) = verdict {
                if v.0 == "refused" {
                    warn(&format!("{d}: git worktree remove refused - kept"));
                }
                t.note(d, v);
                continue;
            }
            let (repo, pr) = (&id.repo, &id.pr);
            if dry {
                ok(&format!(
                    "would remove review checkout {d} ({repo}#{pr} {state} {age}d ago, ~{})",
                    size(kib)
                ));
            } else {
                ok(&format!(
                    "removed review checkout {d} ({repo}#{pr} {state} {age}d ago, ~{} freed)",
                    size(kib)
                ));
            }
            removed += 1;
            kib_total += kib;
        }
        if !dry {
            // Only the answers about checkouts still here are worth remembering.
            if let Value::Obj(p) = &mut cache {
                p.retain(|(k, _)| items.iter().any(|d| d == k && Path::new(d).is_dir()));
            }
            if let Some(parent) = f.parent() {
                if std::fs::create_dir_all(parent).is_ok() {
                    crate::state::write(&f, &(cache.compact() + "\n"));
                }
            }
        }
        let mut parts = Vec::new();
        let mut kept = 0;
        for r in REASONS {
            if let Some(&n) = t.why.get(r).filter(|n| **n > 0) {
                parts.push(format!("{n} {r}"));
                kept += n;
            }
        }
        out(&format!(
            "gc: review checkouts: {} {removed} (~{}), kept {kept}{}\n",
            if dry { "would remove" } else { "removed" },
            size(kib_total),
            if parts.is_empty() {
                String::new()
            } else {
                format!(" ({})", parts.join(", "))
            }
        ));
        for r in &t.own {
            warn(&format!("review checkout kept - look at it: {r}"));
        }
        Ok(if dry {
            format!(
                ", {removed} review checkouts would be removed (~{})",
                size(kib_total)
            )
        } else {
            format!(
                ", {removed} review checkouts removed (~{} freed)",
                size(kib_total)
            )
        })
    }

    /// [`procs::open_paths`] with Samba's exports named afresh.
    fn open_at(&mut self, prefix: &str) -> R<Option<Open>> {
        Ok(procs::open_paths(&self.proc, prefix, &mut samba::System))
    }

    /// `_gc_rc_holds`: what only this checkout holds - an untracked or
    /// modified file (ignored build output is not its own), or a retained Rex
    /// retirement packet citing it. An unreadable status is a veto too.
    /// GIT_OPTIONAL_LOCKS=0: reading the status must not write the index.
    fn rc_holds(&mut self, d: &str, id: &Ident, cited: Cited) -> R<Option<Veto>> {
        match &id.lost {
            Some(lost) => {
                if let Some(v) = self.lost_differences(d, lost)? {
                    return Ok(Some(v));
                }
            }
            None => {
                let st = Command::new("git")
                    .args(["-C", d, "status", "--porcelain", "--untracked-files=all"])
                    .env("GIT_OPTIONAL_LOCKS", "0")
                    .stdin(Stdio::null())
                    .stderr(Stdio::null())
                    .output();
                let st = match st {
                    Ok(o) if o.status.success() => String::from_utf8_lossy(&o.stdout).into_owned(),
                    _ => return Ok(Some(("unknown", String::new()))),
                };
                let st = st.trim_end_matches('\n');
                if !st.is_empty() {
                    return Ok(Some(("unique", unique_detail(d, st))));
                }
            }
        }
        let mut preserved = match cited {
            Cited::Fresh if self.o.dry => {
                // a dry run writes nothing, so nothing changes between asks: one read serves
                // every candidate (asking per candidate took minutes over ~150 of them). It is
                // the pass's own read, so a folder it could not read in full is `cited_unknown`
                // (below) and keeps every candidate, as in a real run.
                if self.dry_cited.is_none() {
                    self.dry_cited = Some(self.rc_cited()?);
                }
                self.dry_cited.as_ref().is_some_and(|s| s.contains(d))
            }
            // kept unless the lookup said `clear`, out loud: a status is not trusted (a missing
            // node, a script that fails to load or throws, a kill all end in a status). A lookup
            // that could not read the packets in full says `unknown <why>`: said once per pass.
            Cited::Fresh => {
                let out = self.b.call(&["rex_reviewer_checkout_preserved", d])?.out;
                let out = out.trim();
                if let Some(why) = out.strip_prefix("unknown ") {
                    self.rc_unknown(why.to_string());
                }
                out != "clear"
            }
            Cited::Pass(c) => {
                if c.is_none() {
                    *c = Some(self.rc_cited()?);
                }
                c.as_ref().is_some_and(|s| s.contains(d))
            }
        };
        // A lookup that could not read the packets in full judged nothing: the checkout stays.
        if self.cited_unknown.is_some() {
            preserved = true;
        }
        if preserved {
            return Ok(Some(("evidence", String::new())));
        }
        Ok(None)
    }

    /// The identity of a checkout whose git entry is lost (see the module doc):
    /// cel's own retirement record must name it as one declared repo's PR's
    /// review, every packet that names it must agree, and the retirement must
    /// have completed. Otherwise it is kept and says why: no record
    /// (`unrecorded`), a retirement not completed (`unfinished`), anything that
    /// does not agree (`unresolved`), a head that is no commit name
    /// (`no-commit`), or packets that cannot be read in full (`evidence`, said
    /// once by rc_unknown).
    fn lost_ident(&mut self, d: &str, clones: &str) -> R<Result<Ident, Veto>> {
        let unresolved = || -> R<Result<Ident, Veto>> { Ok(Err(("unresolved", String::new()))) };
        if !entry_lost(d) {
            return unresolved();
        }
        let b = d.rsplit('/').next().unwrap_or(d);
        if !clone_lines(clones).any(|(_, _, repo)| pr_named(b, &repo).is_some()) {
            return unresolved();
        }
        let mut argv = vec!["rex_reviewer_retired_checkout", d];
        if self.o.dry {
            argv.push("--dry");
        }
        let r = self.b.call(&argv)?;
        let parsed = if r.ok() {
            json::parse(&r.out).ok()
        } else {
            None
        };
        let Some(v) = parsed else {
            self.rc_unknown("the retirement records could not be read".into());
            return Ok(Err(("evidence", String::new())));
        };
        if let Some(why) = v.get_str("unknown") {
            self.rc_unknown(why.to_string());
            return Ok(Err(("evidence", String::new())));
        }
        // an unreadable packet that may name this checkout keeps this checkout alone, and says why for it:
        // the pass goes on with every other checkout
        if let Some(why) = v.get_str("blocked") {
            return Ok(Err(("evidence", format!("{d} ({why})"))));
        }
        let Some(Value::Arr(records)) = v.get("records") else {
            return unresolved();
        };
        if records.is_empty() {
            return Ok(Err(("unrecorded", String::new())));
        }
        let mut who: Option<(String, String, String, String, String)> = None;
        let mut finished = true;
        for rec in records {
            let (Some(ws), Some(repo), Some(pr), Some(head)) = (
                rec.get_str("workspace"),
                rec.get_str("repo"),
                rec.get_str("pr"),
                rec.get_str("head"),
            ) else {
                return unresolved();
            };
            let Some(repodir) = clone_of(clones, ws, repo) else {
                return unresolved();
            };
            if pr_named(b, repo).as_deref() != Some(pr) {
                return unresolved();
            }
            let here: (String, String, String, String, String) =
                (ws.into(), repo.into(), pr.into(), repodir, head.into());
            let same = who.as_ref().map(|first| *first == here);
            match same {
                Some(false) => return unresolved(),
                Some(true) => {}
                None => who = Some(here),
            }
            finished &= matches!(rec.get("completed"), Some(Value::Bool(true)));
        }
        let Some((wsdir, repo, pr, repodir, head)) = who else {
            return unresolved();
        };
        if !finished {
            return Ok(Err(("unfinished", String::new())));
        }
        if !full_sha(&head) {
            return Ok(Err(("no-commit", String::new())));
        }
        Ok(Ok(Ident {
            wsdir,
            repo,
            pr,
            common: String::new(),
            lost: Some(Lost { head, repodir }),
        }))
    }

    /// What a lost-entry checkout holds, against the commit its retirement
    /// recorded (rex_reviewer_checkout_matches_head): None when it holds exactly
    /// that commit's files and nothing else, else the veto naming what differs.
    /// Nothing is written.
    fn lost_differences(&mut self, d: &str, lost: &Lost) -> R<Option<Veto>> {
        let r = self.b.call(&[
            "rex_reviewer_checkout_matches_head",
            d,
            lost.repodir.as_str(),
            lost.head.as_str(),
        ])?;
        let v = if r.ok() {
            json::parse(&r.out).ok()
        } else {
            None
        };
        let status = v.as_ref().and_then(|v| v.get_str("status")).unwrap_or("");
        let short = &lost.head[..12];
        Ok(match status {
            "match" => None,
            "no-commit" => Some((
                "no-commit",
                format!("{d} (commit {} is not in {})", lost.head, lost.repodir),
            )),
            "differs" => {
                let diffs: &[Value] = match v.as_ref().and_then(|v| v.get("differences")) {
                    Some(Value::Arr(a)) => a.as_slice(),
                    _ => &[],
                };
                let named: Vec<String> = diffs
                    .iter()
                    .take(3)
                    .map(|x| {
                        format!(
                            "{} ({})",
                            x.get_str("path").unwrap_or("?"),
                            x.get_str("kind").unwrap_or("?")
                        )
                    })
                    .collect();
                Some((
                    "differs",
                    format!(
                        "{d} ({} differ from {short}: {}{})",
                        diffs.len(),
                        named.join(", "),
                        if diffs.len() > 3 { ", ..." } else { "" }
                    ),
                ))
            }
            _ => Some((
                "unresolved",
                format!("{d} (its files could not be compared with {short})"),
            )),
        })
    }

    /// Every checkout a retained Rex retirement packet cites, from one read
    /// of the packets (`rex_reviewer_checkouts_preserved`): reading them all
    /// once per checkout was most of a sweep. The read also settles finished
    /// reviews' packets (at most 50 a call) unless this is a dry run. A lookup
    /// that fails, or says it could not read the folder in full, JUDGES
    /// NOTHING: it is recorded in `cited_unknown`, said once, and every
    /// checkout it would have judged is kept (the single-checkout lookup keeps
    /// by its own answer).
    fn rc_cited(&mut self) -> R<HashSet<String>> {
        let mut argv = vec!["rex_reviewer_checkouts_preserved"];
        if self.o.dry {
            argv.push("--dry");
        }
        let r = self.b.call(&argv)?;
        let mut set = HashSet::new();
        let why = match (r.ok(), json::parse(&r.out)) {
            (true, Ok(Value::Arr(a))) => {
                for v in a {
                    if let Value::Str(s) = v {
                        set.insert(s);
                    }
                }
                None
            }
            (true, Ok(o @ Value::Obj(_))) => Some(
                o.get_str("unknown")
                    .unwrap_or("the packets could not be read in full")
                    .to_string(),
            ),
            _ => Some("the lookup of the retirement packets failed".to_string()),
        };
        if let Some(why) = why {
            self.rc_unknown(why);
        }
        Ok(set)
    }

    /// The packets could not be read in full this pass: said once, and every checkout judged
    /// from them is kept (`rc_holds`).
    fn rc_unknown(&mut self, why: String) {
        if self.cited_unknown.is_none() {
            warn(&format!(
                "review checkouts: the retirement packets could not be read in full ({why}) - every checkout that needs them is kept"
            ));
        }
        self.cited_unknown = Some(why);
    }

    /// `_gc_rc_clone_is_pr`: a private clone is named by its directory
    /// alone, so before it goes it must also prove it is that PR's: its HEAD
    /// is the PR's head or an ancestor of it, or its origin is the repo's
    /// (the url the workspace declares, or its clone's origin).
    fn rc_clone_is_pr(&mut self, d: &str, id: &Ident, head: &str) -> R<bool> {
        if !head.is_empty()
            && sys::git_status(d, &["merge-base", "--is-ancestor", "HEAD", head]) == Some(0)
        {
            return Ok(true);
        }
        let u = git(d, &["remote", "get-url", "origin"]);
        if !u.ok || u.out.is_empty() {
            return Ok(false);
        }
        let want = self
            .b
            .call_quiet(&["ws_repo_get", &id.wsdir, &id.repo, "url"])?;
        if want.ok() && !want.out.is_empty() && u.out == want.out {
            return Ok(true);
        }
        let want = git(
            &format!("{}/repos/{}", id.wsdir, id.repo),
            &["remote", "get-url", "origin"],
        );
        Ok(want.ok && !want.out.is_empty() && u.out == want.out)
    }

    /// Whether a pane's agent stands in `d`, or a process of this user has its cwd or an open file in it
    /// (the live checks of rc_final).
    fn rc_live(&mut self, d: &str) -> R<bool> {
        if self.b.call(&["_reviewer_checkout_occupant", d])?.ok() {
            return Ok(true);
        }
        Ok(!matches!(self.open_at(d)?, Some(o) if o.paths.is_empty() && o.shares.is_empty()))
    }

    /// THE LAST WORD (`_gc_rc_final`), run right before the removal and
    /// adjacent to it - nothing else runs between these checks and the
    /// remove. Every veto of the pass is taken again here: the directory is
    /// still itself (no symlink, the same checkout of the same repo and PR),
    /// no reviewer of the PR is recorded, no pane stands in it (a fresh
    /// roster), no process has its cwd or an open file in it (a fresh /proc
    /// walk), it holds nothing of its own, no commit only it has, and a
    /// private clone proves it is the PR's. A dry run stops before the
    /// remove. The caller holds the agent launch lock around it.
    fn rc_final(&mut self, d: &str, id: &Ident, clones: &str, head: &str) -> R<Result<(), Veto>> {
        let v = |r: &'static str| -> R<Result<(), Veto>> { Ok(Err((r, String::new()))) };
        if !Path::new(d).is_dir() || is_symlink(d) || readlink_f(d).as_deref() != Some(d) {
            return v("unresolved");
        }
        let same = match &id.lost {
            None => identify(d, clones).as_ref() == Some(id),
            Some(_) => match self.lost_ident(d, clones)? {
                Ok(again) => again == *id,
                Err(veto) => return Ok(Err(veto)),
            },
        };
        if !same {
            return v("unresolved");
        }
        let rows = self.b.call_quiet(&["reviewers_rows"])?;
        if !rows.ok() {
            return v("unknown");
        }
        if recorded(
            &json::parse(&rows.out).unwrap_or(Value::Null),
            &id.repo,
            &id.pr,
        ) {
            return v("reviewer");
        }
        if self.rc_live(d)? {
            return v("live");
        }
        // a lost entry's files were compared with the commit it recorded (rc_holds); git can say
        // nothing more of it - no commit of its own, no private clone to prove - so those are skipped
        if let Some(h) = self.rc_holds(d, id, Cited::Fresh)? {
            return Ok(Err(h));
        }
        // the comparison took time, and a process may have come into the folder during it: the live
        // checks are asked again, right before the remove
        if id.lost.is_some() && self.rc_live(d)? {
            return v("live");
        }
        if id.lost.is_none() {
            match own_commits(d, head, &id.common) {
                Some(true) => {
                    return Ok(Err((
                        "unique",
                        format!("{d} (commits no branch, tag or remote has)"),
                    )))
                }
                None => return v("unknown"),
                Some(false) => {}
            }
            if id.common.is_empty() && !self.rc_clone_is_pr(d, id, head)? {
                return Ok(Err((
                    "unproven",
                    format!(
                        "{d} (a private clone neither at {}#{}'s head nor cloned from {})",
                        id.repo, id.pr, id.repo
                    ),
                )));
            }
        }
        if self.o.dry {
            return Ok(Ok(()));
        }
        let gone = if !id.common.is_empty() {
            Command::new("git")
                .arg(format!("--git-dir={}", id.common))
                .args(["worktree", "remove", d])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .is_ok_and(|s| s.success())
        } else {
            Command::new("rm")
                .args(["-rf", "--", d])
                .stdin(Stdio::null())
                .status()
                .is_ok_and(|s| s.success())
        };
        if gone {
            Ok(Ok(()))
        } else {
            v("refused")
        }
    }

    /// THE SAME LOCK A REVIEWER'S LAUNCH HOLDS (`_gc_rc_lock`). `cel agent start`
    /// (lib/run.sh cmd_run) holds <rex state>/launch.lock from its roster
    /// check through reviewer_checkout_make to the agent standing in its
    /// pane, so a reviewer being started for this PR right now either
    /// finishes first - and the final check sees its row, its pane or its
    /// process - or waits until the remove is done and makes a fresh
    /// checkout. Not had within CEL_GC_LAUNCH_LOCK_WAIT seconds (default 10):
    /// None, and the checkout is kept as busy. The descriptor is close-on-exec:
    /// nothing the final check starts inherits it.
    fn launch_lock(&mut self) -> R<Option<File>> {
        let ld = self.b.call(&["_rex_state"])?;
        if !ld.ok()
            || std::fs::DirBuilder::new()
                .recursive(true)
                .mode(0o700)
                .create(&ld.out)
                .is_err()
        {
            return Ok(None);
        }
        let Ok(f) = OpenOptions::new()
            .append(true)
            .create(true)
            .open(Path::new(&ld.out).join("launch.lock"))
        else {
            return Ok(None);
        };
        let wait = std::env::var("CEL_GC_LAUNCH_LOCK_WAIT")
            .ok()
            .filter(|w| !w.is_empty())
            .unwrap_or_else(|| "10".into());
        let Some(wait) = wait
            .parse::<f64>()
            .ok()
            .filter(|w| w.is_finite() && *w >= 0.0)
        else {
            return Ok(None);
        };
        let end = std::time::Instant::now() + std::time::Duration::from_secs_f64(wait);
        loop {
            if f.try_lock().is_ok() {
                return Ok(Some(f));
            }
            if std::time::Instant::now() >= end {
                return Ok(None);
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
    }
}

/// A checkout whose git entry is lost (lib/common.sh `_worktree_entry_lost`):
/// its `.git` is a file naming a git record folder that is no longer there.
/// Only the `.git` file is read.
fn entry_lost(d: &str) -> bool {
    let git = Path::new(d).join(".git");
    if !git.is_file() {
        return false;
    }
    let Ok(text) = std::fs::read_to_string(&git) else {
        return false;
    };
    let Some(gd) = text.lines().find_map(|l| l.strip_prefix("gitdir: ")) else {
        return false;
    };
    // Path::join keeps an absolute record and reads a relative one from the checkout, as git does
    !Path::new(d).join(gd).is_dir()
}

/// Each declared clone as (its real path, its workspace, its repo): the lines
/// `rc_clones` gives.
fn clone_lines(clones: &str) -> impl Iterator<Item = (String, String, String)> + '_ {
    lines(clones).filter_map(|line| {
        let (cl, rest) = sys::read2(line, '\t');
        let (ws, repo) = sys::read2(&rest, '\t');
        (!repo.is_empty()).then_some((cl, ws, repo))
    })
}

/// The real clone path of repo `repo` in workspace `ws`: the same folder,
/// however it is spelled.
fn clone_of(clones: &str, ws: &str, repo: &str) -> Option<String> {
    clone_lines(clones)
        .find(|(_, w, r)| {
            r.as_str() == repo && (w.as_str() == ws || readlink_f(w) == readlink_f(ws))
        })
        .map(|(cl, _, _)| cl)
}

/// The PR number a checkout's folder name gives for `repo` (`<repo>-pr-<n>`,
/// as `pr_of` reads it).
fn pr_named(folder: &str, repo: &str) -> Option<String> {
    folder
        .strip_prefix(&format!("{repo}-pr-"))
        .and_then(pr_of)
        .map(str::to_string)
}

/// A full commit id: 40 lowercase hex digits, as git writes one.
fn full_sha(s: &str) -> bool {
    s.len() == 40 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// `[[ $s =~ ^[0-9]+$ ]]`.
fn procs_digits(s: &str) -> bool {
    cel_proc::procfs::digits(s)
}

/// A digit string as bash arithmetic reads it: a leading 0 is octal (one
/// with an 8 or 9 is read as decimal here, where bash would fail the
/// expansion), and a value past 64 bits wraps.
fn bash_int(s: &str) -> i64 {
    let octal = s.len() > 1 && s.starts_with('0') && s.bytes().all(|b| b < b'8');
    let base = if octal { 8 } else { 10 };
    s.bytes().fold(0i64, |v, b| {
        v.wrapping_mul(base).wrapping_add(i64::from(b - b'0'))
    })
}

fn is_symlink(p: &str) -> bool {
    std::fs::symlink_metadata(p).is_ok_and(|m| m.file_type().is_symlink())
}

/// `"$dir"/*/` by modification time, oldest first, as `stat -c '%Y\t%n' |
/// sort -n | cut -f2-` gave them (without the trailing slash): equal times
/// are ordered by `sort` itself, whose last resort is the locale's.
fn items(dir: &str) -> Vec<String> {
    let Ok(rd) = std::fs::read_dir(dir) else {
        return Vec::new();
    };
    let mut v: Vec<(i64, String)> = rd
        .filter_map(|e| {
            let name = e.ok()?.file_name().into_string().ok()?;
            if name.starts_with('.') {
                return None;
            }
            let p = format!("{dir}/{name}");
            let m = std::fs::metadata(&p).ok().filter(|m| m.is_dir())?;
            Some((m.mtime(), p))
        })
        .collect();
    v.sort();
    if v.windows(2).any(|w| w[0].0 == w[1].0) {
        if let Some(s) = sort_n(&v) {
            return s;
        }
    }
    v.into_iter().map(|(_, p)| p).collect()
}

/// `sort -n` over "<mtime>\t<path>/" lines: the paths in its order.
fn sort_n(v: &[(i64, String)]) -> Option<Vec<String>> {
    use std::io::Write;
    let mut c = Command::new("sort")
        .arg("-n")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    let mut input = String::new();
    for (t, p) in v {
        input.push_str(&format!("{t}\t{p}/\n"));
    }
    c.stdin.take()?.write_all(input.as_bytes()).ok()?;
    let o = c.wait_with_output().ok()?;
    if !o.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&o.stdout);
    let out: Vec<String> = text
        .lines()
        .filter_map(|l| l.split_once('\t'))
        .map(|(_, p)| p.strip_suffix('/').unwrap_or(p).to_string())
        .collect();
    (out.len() == v.len()).then_some(out)
}

/// `.result.agents[] | .cwd // "" | strings` as lines, once
/// `.result.agents` is an array; None when jq would fail.
fn roster_cwds(roster: &str) -> Option<Vec<String>> {
    let v = json::parse(roster).ok()?;
    let Some(Value::Arr(a)) = crate::path(&v, &["result", "agents"]) else {
        return None;
    };
    let mut out = Vec::new();
    for x in a {
        match x {
            Value::Null => {}
            Value::Obj(_) => {
                if let Some(Value::Str(s)) = x.get("cwd") {
                    out.extend(s.split('\n').map(str::to_string));
                }
            }
            _ => return None,
        }
    }
    Some(out)
}

/// `_gc_rc_in`: one of `paths` (less a " (deleted)") is `d` or below it.
fn within(d: &str, paths: &[String]) -> bool {
    paths.iter().any(|p| {
        let p = p.strip_suffix(" (deleted)").unwrap_or(p);
        p.strip_prefix(d)
            .is_some_and(|r| r.is_empty() || r.starts_with('/'))
    })
}

/// A reviewer of `repo#pr` is recorded:
/// `any(.[]; .repo == $r and (.pr | tostring) == $p)`.
fn recorded(rows: &Value, repo: &str, pr: &str) -> bool {
    let Value::Arr(rows) = rows else {
        return false;
    };
    rows.iter().any(|r| {
        r.get_str("repo") == Some(repo)
            && match r.get("pr") {
                Some(Value::Str(s)) => s == pr,
                Some(v) => v.compact() == pr,
                None => pr == "null",
            }
    })
}

/// The cache's answer for `d`: its state ("" or "-" when none), when it was
/// read, and when the PR closed (bash's `0` for anything not digits).
///
/// DELIBERATE DEVIATION FROM THE BASH: a malformed entry (not an object, or
/// a state that is not text) made the bash sweep stop under `set -e`; here
/// it reads as no state at all, so the PR is asked of the forge afresh and
/// the keep/remove decision is the one a missing entry would get.
fn cached(cache: &Value, d: &str) -> (String, Option<i64>, i64) {
    let e = match cache.get(d) {
        None | Some(Value::Null | Value::Bool(false)) => return ("-".into(), Some(0), 0),
        Some(e @ Value::Obj(_)) => e,
        Some(_) => return (String::new(), Some(0), 0),
    };
    let text = |k: &str| match e.get(k) {
        None | Some(Value::Null | Value::Bool(false)) => None,
        Some(Value::Str(s)) => Some(s.clone()),
        Some(v) => Some(v.compact()),
    };
    let state = match e.get("state") {
        Some(Value::Arr(_) | Value::Obj(_)) => return (String::new(), Some(0), 0),
        _ => text("state").unwrap_or_else(|| "-".into()),
    };
    let num = |k: &str| text(k).filter(|s| procs_digits(s));
    // `[ $at -le $now ]` cannot read a value past 64 bits; `$(( ))` wraps it
    let at = match num("at") {
        Some(s) => s.parse::<i64>().ok(),
        None => Some(0),
    };
    let closed = num("closed").map_or(0, |s| bash_int(&s));
    (state, at, closed)
}

/// The forge's answer as `[(.state|s), (.closedAt|s, else .mergedAt|s),
/// (.headRefOid|s)]`, strings only; None where jq would fail (UNKNOWN).
fn forge_answer(out: &str) -> Option<(String, String, String)> {
    let v = json::parse(out).ok()?;
    if !matches!(v, Value::Obj(_) | Value::Null) {
        return None;
    }
    let s = |k: &str| v.get_str(k).unwrap_or("").to_string();
    let c = s("closedAt");
    let ts = if c.is_empty() { s("mergedAt") } else { c };
    let line = format!("{}\x1f{ts}\x1f{}", s("state"), s("headRefOid"));
    let line = line.split('\n').next().unwrap_or("");
    let mut f = line.splitn(3, '\x1f').map(str::to_string);
    Some((
        f.next().unwrap_or_default(),
        f.next().unwrap_or_default(),
        f.next().unwrap_or_default(),
    ))
}

/// `_gc_rc_identify`: whose checkout this is - the one declared repo whose
/// clone it is a worktree of (a private clone: whose name it carries), and
/// the PR its name gives. Anything else - not a checkout's top level, no
/// repo or two of them, a name that is not <repo>-pr-<n>... - is None, and
/// is kept.
fn identify(d: &str, clones: &str) -> Option<Ident> {
    let b = d.rsplit('/').next().unwrap_or(d);
    let r = git(
        d,
        &[
            "rev-parse",
            "--absolute-git-dir",
            "--path-format=absolute",
            "--git-common-dir",
            "--show-toplevel",
        ],
    );
    if !r.ok {
        return None;
    }
    let mut l = r.out.split('\n');
    let (gitdir, common, top) = (l.next()?, l.next()?, l.next()?);
    if l.next().is_some() || top != d {
        return None;
    }
    let real = if gitdir == common {
        if gitdir != format!("{d}/.git") {
            return None;
        }
        String::new()
    } else {
        let parent = match common.rfind('/') {
            Some(0) => "/",
            Some(i) => &common[..i],
            None => ".",
        };
        readlink_f(parent)?
    };
    let mut hit = None;
    let mut n = 0;
    for line in lines(clones) {
        let (cl, rest) = sys::read2(line, '\t');
        let (ws, repo) = sys::read2(&rest, '\t');
        if repo.is_empty() {
            continue;
        }
        let Some(rest) = b.strip_prefix(&format!("{repo}-pr-")) else {
            continue;
        };
        if !real.is_empty() && cl != real {
            continue;
        }
        let Some(pr) = pr_of(rest) else { continue };
        n += 1;
        hit = Some(Ident {
            wsdir: ws,
            repo,
            pr: pr.to_string(),
            common: if real.is_empty() {
                String::new()
            } else {
                common.to_string()
            },
            lost: None,
        });
    }
    (n == 1).then_some(hit).flatten()
}

/// The PR number of a checkout name's tail after `<repo>-pr-`:
/// `^([1-9][0-9]*)($|-(review|qa)-.|\.round\.)`.
fn pr_of(rest: &str) -> Option<&str> {
    let end = rest
        .find(|c: char| !c.is_ascii_digit())
        .unwrap_or(rest.len());
    let (n, after) = rest.split_at(end);
    if n.is_empty() || n.starts_with('0') {
        return None;
    }
    let tagged = ["-review-", "-qa-"]
        .iter()
        .any(|p| after.strip_prefix(p).is_some_and(|x| !x.is_empty()));
    (after.is_empty() || tagged || after.starts_with(".round.")).then_some(n)
}

/// `_gc_rc_holds`' detail for a dirty checkout: how many entries, the
/// first three as `cut -c4- | paste -sd, | sed 's/,/, /g'` named them.
fn unique_detail(d: &str, st: &str) -> String {
    let all: Vec<&str> = st.split('\n').collect();
    let n = all.iter().filter(|l| !l.is_empty()).count();
    let first = all
        .iter()
        .take(3)
        .map(|l| l.get(3..).unwrap_or(""))
        .collect::<Vec<_>>()
        .join(",")
        .replace(',', ", ");
    format!(
        "{d} ({n} untracked or modified: {first}{})",
        if n > 3 { ", ..." } else { "" }
    )
}

/// `_gc_rc_own_commits`: a commit only this checkout has. A reviewer runs
/// read-only git, so this is the belt to that brace: HEAD that no branch,
/// tag or remote reaches and that is not the PR's head, made here (its
/// reflog says commit/merge/...); and in a private clone, any branch commit
/// no remote has. Some(true) has, Some(false) not, None unknown.
fn own_commits(d: &str, pr_head: &str, common: &str) -> Option<bool> {
    let head = git(d, &["rev-parse", "--verify", "-q", "HEAD"]);
    if !head.ok {
        return None;
    }
    if common.is_empty() {
        let o = git(
            d,
            &[
                "rev-list",
                "-n1",
                "--branches",
                "--tags",
                "--not",
                "--remotes",
            ],
        );
        if !o.ok {
            return None;
        }
        if !o.out.is_empty() {
            return Some(true);
        }
    }
    if head.out == pr_head {
        return Some(false);
    }
    let o = git(
        d,
        &[
            "rev-list",
            "-n1",
            "HEAD",
            "--not",
            "--branches",
            "--tags",
            "--remotes",
        ],
    );
    if !o.ok {
        return None;
    }
    if o.out.is_empty() {
        return Some(false);
    }
    let g = git(d, &["rev-parse", "--absolute-git-dir"]);
    if !g.ok {
        return None;
    }
    let log = Path::new(&g.out).join("logs/HEAD");
    if !log.is_file() {
        return Some(false);
    }
    let b = std::fs::read(&log).ok()?;
    Some(made_here(&b))
}

/// The reflog has an entry `grep -E '\t(commit|merge|cherry-pick|rebase|revert|am)'` matches.
fn made_here(log: &[u8]) -> bool {
    log.split(|c| *c == b'\t').skip(1).any(|r| {
        ["commit", "merge", "cherry-pick", "rebase", "revert", "am"]
            .iter()
            .any(|w| r.starts_with(w.as_bytes()))
    })
}

/// WHEN THE PR CLOSED (`_gc_rc_epoch`), as an instant the forge stated: an
/// ISO-8601 date-time (Z or a numeric offset) from 2000 on. `date -d` reads
/// "now", "@0" and "1 year ago" too, and Forgejo's zero time (0001-01-01)
/// parses as ancient - each would read as closed long ago. Anything else is
/// None: kept. A well-formed instant is read here; any other text the
/// pattern lets through is left to `date -d`, as before.
fn epoch(ts: &str) -> Option<i64> {
    let b = ts.as_bytes();
    let dig =
        |r: std::ops::Range<usize>| b.get(r).is_some_and(|x| x.iter().all(u8::is_ascii_digit));
    let dc = |r: std::ops::Range<usize>| {
        b.get(r)
            .is_some_and(|x| x.iter().all(|c| c.is_ascii_digit() || *c == b':'))
    };
    if !(dig(0..4)
        && b.get(4) == Some(&b'-')
        && dig(5..7)
        && b.get(7) == Some(&b'-')
        && dig(8..10)
        && b.get(10) == Some(&b'T')
        && dc(11..19))
    {
        return None;
    }
    let mut i = 19;
    if b.get(i) == Some(&b'.') {
        let s = i + 1;
        i = s;
        while b.get(i).is_some_and(u8::is_ascii_digit) {
            i += 1;
        }
        if i == s {
            return None;
        }
    }
    let zone = &ts[i..];
    let zoned = zone == "Z"
        || (zone.len() == 6
            && (zone.starts_with('+') || zone.starts_with('-'))
            && dc(i + 1..i + 6));
    if !zoned || ts[0..4].parse::<i64>().ok()? < 2000 {
        return None;
    }
    native_epoch(ts, i).or_else(|| {
        let r = sys::run("date", &["-d", ts, "+%s"], false);
        (r.ok && procs_digits(&r.out))
            .then(|| r.out.parse().ok())
            .flatten()
    })
}

/// A well-formed `YYYY-MM-DDTHH:MM:SS[.f](Z|±HH:MM)` with every field in
/// range, as seconds since the epoch (the fraction dropped, as `date +%s`
/// drops it); None for anything else, which `date -d` decides.
fn native_epoch(ts: &str, zone_at: usize) -> Option<i64> {
    let n = |r: std::ops::Range<usize>| ts.get(r)?.parse::<i64>().ok();
    let colon = |i: usize| ts.as_bytes().get(i) == Some(&b':');
    if !(colon(13) && colon(16)) {
        return None;
    }
    let (y, mo, d, h, mi, s) = (
        n(0..4)?,
        n(5..7)?,
        n(8..10)?,
        n(11..13)?,
        n(14..16)?,
        n(17..19)?,
    );
    let leap = y % 4 == 0 && (y % 100 != 0 || y % 400 == 0);
    let dim = [
        31,
        if leap { 29 } else { 28 },
        31,
        30,
        31,
        30,
        31,
        31,
        30,
        31,
        30,
        31,
    ];
    if !(1..=12).contains(&mo) || d < 1 || d > dim[(mo - 1) as usize] || h > 23 || mi > 59 || s > 59
    {
        return None;
    }
    let zone = &ts[zone_at..];
    let off = if zone == "Z" {
        0
    } else {
        if zone.as_bytes()[3] != b':' {
            return None;
        }
        let (zh, zm) = (
            zone[1..3].parse::<i64>().ok()?,
            zone[4..6].parse::<i64>().ok()?,
        );
        if zh > 14 || zm > 59 {
            return None;
        }
        let o = zh * 3600 + zm * 60;
        if zone.starts_with('-') {
            -o
        } else {
            o
        }
    };
    // days from the civil date (Howard Hinnant's algorithm)
    let (yy, m) = if mo <= 2 {
        (y - 1, mo + 9)
    } else {
        (y, mo - 3)
    };
    let era = yy.div_euclid(400);
    let yoe = yy - era * 400;
    let doy = (153 * m + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146097 + doe - 719468;
    Some(days * 86400 + h * 3600 + mi * 60 + s - off)
}

/// `du -sk -- <d> | cut -f1`, 0 when it says nothing usable.
///
/// DELIBERATE DEVIATION FROM THE BASH: a failing `du` stopped the bash sweep
/// under `set -e`; here it counts as 0 KiB and the pass carries on - the size
/// is only reported, never a reason to keep or remove.
fn du_k(d: &str) -> u64 {
    let r = sys::run("du", &["-sk", "--", d], false);
    r.out
        .split(['\t', '\n'])
        .next()
        .filter(|k| procs_digits(k))
        .and_then(|k| k.parse().ok())
        .unwrap_or(0)
}

/// `numfmt --to=iec --from-unit=1024 <KiB>`, exactly: one decimal below 10,
/// every step rounded up (from zero, numfmt's default).
pub(crate) fn size(kib: u64) -> String {
    const SUFFIX: [&str; 11] = ["", "K", "M", "G", "T", "P", "E", "Z", "Y", "R", "Q"];
    if kib == 0 {
        return "0".into();
    }
    let v = u128::from(kib) * 1024;
    let (mut p, mut d) = (0usize, 1u128);
    while v >= d * 1024 {
        d *= 1024;
        p += 1;
    }
    if v < 10 * d {
        let n10 = (v * 10).div_ceil(d);
        if n10 >= 100 {
            return format!("10{}", SUFFIX[p]);
        }
        return format!("{}.{}{}", n10 / 10, n10 % 10, SUFFIX[p]);
    }
    let n = v.div_ceil(d);
    if n >= 1024 {
        return format!("1.0{}", SUFFIX[p + 1]);
    }
    format!("{n}{}", SUFFIX[p])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sizes_read_as_numfmt_prints_them() {
        for (k, want) in [
            (0, "0"),
            (1, "1.0K"),
            (9, "9.0K"),
            (10, "10K"),
            (1023, "1023K"),
            (1024, "1.0M"),
            (1025, "1.1M"),
            (10239, "10M"),
            (10240, "10M"),
            (10241, "11M"),
            (1047552, "1023M"),
            (1048064, "1.0G"),
            (1572864, "1.5G"),
            (123456789, "118G"),
        ] {
            assert_eq!(size(k), want, "{k}");
        }
    }

    #[test]
    fn only_an_iso_instant_from_2000_on_is_a_close_time() {
        assert_eq!(epoch("2026-01-01T00:00:00Z"), Some(1767225600));
        assert_eq!(epoch("2026-01-01T13:00:00+13:00"), Some(1767225600));
        assert_eq!(epoch("2025-12-31T23:30:00.999-00:30"), Some(1767225600));
        assert_eq!(epoch("2000-02-29T00:00:00Z"), Some(951782400));
        for bad in [
            "0001-01-01T00:00:00Z",
            "",
            "now",
            "@0",
            "1 year ago",
            "2026-11-01",
            "1999-12-31T00:00:00Z",
            "junk",
            "2026-01-01T00:00:00",
            "2026-01-01T00:00:00.Z",
        ] {
            assert_eq!(epoch(bad), None, "{bad}");
        }
        assert_eq!(native_epoch("2026-02-30T00:00:00Z", 19), None);
        assert_eq!(native_epoch("2026-01-01T24:00:00Z", 19), None);
    }

    #[test]
    fn a_checkout_name_gives_its_pr() {
        assert_eq!(pr_of("71"), Some("71"));
        assert_eq!(pr_of("71-review-security"), Some("71"));
        assert_eq!(pr_of("71-qa-x"), Some("71"));
        assert_eq!(pr_of("71.round.2"), Some("71"));
        for bad in ["071", "71-review-", "71x", "71-other-x", "", "x71"] {
            assert_eq!(pr_of(bad), None, "{bad}");
        }
    }

    #[test]
    fn cached_answers_read_as_the_bash_read_them() {
        let c = json::parse(r#"{"/a":{"state":"OPEN","at":5},"/b":{"state":"MERGED","at":"7","closed":9},"/c":3,"/d":{"state":[1]},"/e":{"at":1.5}}"#).unwrap();
        assert_eq!(cached(&c, "/a"), ("OPEN".into(), Some(5), 0));
        assert_eq!(cached(&c, "/b"), ("MERGED".into(), Some(7), 9));
        assert_eq!(cached(&c, "/c"), (String::new(), Some(0), 0));
        assert_eq!(cached(&c, "/d"), (String::new(), Some(0), 0));
        assert_eq!(cached(&c, "/e"), ("-".into(), Some(0), 0));
        assert_eq!(cached(&c, "/z"), ("-".into(), Some(0), 0));
    }

    #[test]
    fn a_dirty_checkout_is_named_with_its_first_three_entries() {
        assert_eq!(
            unique_detail("/r/w", "?? a,b\n M c"),
            "/r/w (2 untracked or modified: a, b, c)"
        );
        assert_eq!(
            unique_detail("/r/w", "?? a\n?? b\n?? c\n?? d"),
            "/r/w (4 untracked or modified: a, b, c, ...)"
        );
    }

    #[test]
    fn a_reflog_entry_made_here_is_tab_then_the_verb() {
        assert!(made_here(b"0 1 t <t> 1 +0000\tcommit: x\n"));
        assert!(made_here(
            b"0 1 t <t> 1 +0000\tcheckout: x\n0 1 t <t> 1 +0000\tam: y\n"
        ));
        assert!(!made_here(
            b"0 1 t <t> 1 +0000\tcheckout: moving from a to commit\n"
        ));
    }

    #[test]
    fn bash_arithmetic_reads_a_leading_zero_as_octal() {
        assert_eq!(bash_int("3"), 3);
        assert_eq!(bash_int("010"), 8);
        assert_eq!(bash_int("0"), 0);
    }
}
