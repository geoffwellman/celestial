//! THE MONTH'S SPEND, SAID ONCE: notices to the owner and the paid-sandbox
//! ceiling (docs/sandboxes.md "Spend").
//!
//! * Each time month-to-date spend crosses another USD 50 the owner gets a
//!   ROUTINE NOTICE (`cel inbox notice spend`, in the box's first
//!   workspace): the total, the top spenders and the one command that stops
//!   every paid sandbox. It asks him nothing, so it never counts as needing
//!   him; the month's notices share a group key and read as one entry. Once
//!   it reaches the monthly ceiling - new paid sandboxes refused - root gets
//!   an escalation (`cel inbox send root … --kind escalation`: mail to root
//!   is read when it is an escalation, decision or blocker, never as
//!   status). Each is its own item, so a later one never rolls into an
//!   earlier one left unread. Nothing else routine is sent. What was said
//!   this month is kept in `spend-notices.json`, under a lock, so each
//!   crossing is said exactly once however many processes book spend; a
//!   jump across several steps is one notice for the highest.
//! * The ceiling (`sandbox.monthly_ceiling_usd` in the box config, default
//!   100): at or above it, a new paid sandbox, or the resume of one, is
//!   refused. Running sandboxes are not touched. A ceiling that cannot be read
//!   refuses too.

use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::process::{Command, Output, Stdio};
use std::time::{Duration, Instant};

use crate::provider::Any;
use crate::{bail, boxconfig, ledger, paths, receipt, util, Error, Result};

pub const STEP_USD: f64 = 50.0;
pub const CEILING_DEFAULT_USD: f64 = 100.0;
/// `sandbox.offload_daily_usd`'s default: the sandbox spend of offloaded runs
/// in a UTC day that tells root and the agents who ran them.
pub const OFFLOAD_DAILY_USD_DEFAULT: f64 = 5.0;
/// The one command that stops every running paid sandbox.
pub const STOP_ALL: &str = "cel sandbox stop --all";

/// `sandbox.monthly_ceiling_usd`, or the default; an error when the file or
/// the value cannot be read.
pub fn ceiling() -> Result<f64> {
    match boxconfig::get("sandbox", "monthly_ceiling_usd")? {
        None => Ok(CEILING_DEFAULT_USD),
        Some(v) => match v.parse::<f64>() {
            Ok(n) if n.is_finite() && n >= 0.0 => Ok(n),
            _ => bail!(
                "sandbox.monthly_ceiling_usd in {} is not a number of dollars: {v:?}",
                boxconfig::path().display()
            ),
        },
    }
}

/// This month's key and everything booked in it.
pub fn month_to_date() -> Result<(String, f64)> {
    let month = util::month_of(util::now());
    let mtd = ledger::month_to_date(&month)?;
    Ok((month, mtd))
}

/// The month's three largest spenders by owner, largest first.
pub fn top_spenders(month: &str) -> Result<Vec<(String, f64)>> {
    let mut by: BTreeMap<String, f64> = BTreeMap::new();
    for e in ledger::read_all()?.into_iter().filter(|e| e.month == month) {
        *by.entry(e.owner).or_default() += e.usd;
    }
    let mut v: Vec<(String, f64)> = by.into_iter().filter(|(_, u)| *u > 0.0).collect();
    v.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    v.truncate(3);
    Ok(v)
}

/// A paid provider may make (or resume) a sandbox only below the ceiling.
pub fn admit(p: &Any, what: &str) -> Result<()> {
    if !p.capabilities().billed {
        return Ok(());
    }
    let ceil = ceiling().map_err(|e| {
        Error(format!(
            "{what} refused: paid sandboxes stop at a monthly ceiling, and it cannot be read: {e}"
        ))
    })?;
    let (month, mtd) = month_to_date()?;
    if mtd >= ceil {
        if let Err(e) = notify() {
            eprintln!("cel sandbox: the ceiling notice was not sent: {e}");
        }
        let (_, measured) = ledger::month_totals(&month)?;
        bail!("{}", ceiling_refusal(what, mtd, measured, ceil));
    }
    Ok(())
}

#[derive(Debug, Default, Serialize, Deserialize, PartialEq)]
struct Said {
    month: String,
    /// The highest USD 50 step said this month.
    step: u64,
    /// Whether the ceiling notice went to root.
    ceiling: bool,
    /// Whether the month's top spender is still to be told of the ceiling.
    #[serde(default)]
    ceiling_owed: bool,
    /// Whether the month's half-ceiling mark went. Three quarters of the
    /// ceiling sets this with its own mark.
    #[serde(default)]
    half: bool,
    /// Whether the month's three-quarters mark went.
    #[serde(default)]
    three_quarters: bool,
    /// The UTC day (days since the epoch) whose offload line went.
    #[serde(default)]
    offload_day: u64,
}

/// Sends the notice this month's spend now calls for, if any, and returns
/// it. Called whenever spend is booked, and when the ceiling refuses.
pub fn notify() -> Result<Option<String>> {
    notify_with(&mut |to, ws, msg, fp| send_to(to, ws, msg, fp))
}

/// Mails `msg` as `send(to, workspace, msg, fp)` (`send_to` in a run).
pub(crate) type Sender<'a> = &'a mut dyn FnMut(&str, &str, &str, &str) -> Result<()>;

/// `notify`, mailing through `send`.
fn notify_with(send: Sender<'_>) -> Result<Option<String>> {
    let mut errs = Vec::new();
    fs::create_dir_all(paths::root())?;
    let lock = fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(paths::root().join("spend-notices.lock"))?;
    lock.lock()?;
    let (month, mtd) = month_to_date()?;
    let mut said: Said = fs::read_to_string(paths::notices())
        .ok()
        .and_then(|t| serde_json::from_str(&t).ok())
        .unwrap_or_default();
    if said.month != month {
        said = Said {
            month: month.clone(),
            ..Said::default()
        };
    }
    let step = (mtd / STEP_USD).floor() as u64;
    let top = top_spenders(&month)?
        .iter()
        .map(|(o, u)| format!("{o} USD {u:.2}"))
        .collect::<Vec<_>>()
        .join(", ");
    let ceil = ceiling().ok();
    let reached = |c: f64| {
        format!(
            "Sandbox spend this month ({month}) reached the USD {c:.0} ceiling: USD {mtd:.2} so far. New paid sandboxes and resumes are refused; running ones keep running. Top spenders: {top}. To stop every running paid sandbox: {STOP_ALL}. To change the ceiling: sandbox.monthly_ceiling_usd in {}.",
            boxconfig::path().display()
        )
    };
    let fp = format!("sandbox-spend-{month}-ceiling");
    if let Some(c) = ceil.filter(|c| mtd >= *c && said.ceiling && said.ceiling_owed) {
        said.ceiling_owed = !tell_top_spender(&month, &reached(c), &fp, &mut errs, &mut *send);
    }
    let msg: Option<String> = match ceil {
        Some(c) if mtd >= c && !said.ceiling => {
            let msg = reached(c);
            // Root's mail decides whether the ceiling counts as said. A top
            // spender that cannot be reached is an error and is tried again by
            // the next call; it holds back neither the rest of this one nor
            // what it saves.
            match mail(&mut *send, &[root_reader()], &msg, &fp) {
                Ok(()) => {
                    said.ceiling = true;
                    said.step = said.step.max(step);
                }
                Err(e) => errs.push(e.0),
            }
            said.ceiling_owed = !tell_top_spender(&month, &msg, &fp, &mut errs, &mut *send);
            Some(msg)
        }
        _ if step > said.step => {
            let at = step as f64 * STEP_USD;
            let msg = format!(
                "Sandbox spend this month ({month}) passed USD {at:.0}: USD {mtd:.2} so far. Top spenders: {top}. To stop every running paid sandbox: {STOP_ALL}."
            );
            match notice(
                &format!("Sandbox spend passed USD {at:.0} this month ({month})"),
                &msg,
                &format!("sandbox-spend-{month}"),
            ) {
                Ok(()) => said.step = step,
                Err(e) => errs.push(e.0),
            }
            Some(msg)
        }
        _ => None,
    };
    // The offload line of the UTC day and the month's marks, under the same
    // lock: each is said once, and recorded only once every reader has it. A
    // send that failed is tried again by the next call or pass (its mail
    // folds into the same item).
    let daily = offload_daily_usd().unwrap_or_else(|e| {
        eprintln!(
            "cel sandbox: {e}: the offload line uses USD {OFFLOAD_DAILY_USD_DEFAULT:.0} meanwhile"
        );
        OFFLOAD_DAILY_USD_DEFAULT
    });
    offload_daily(
        &mut said,
        util::now() / 86_400,
        daily,
        &mut errs,
        &mut *send,
    );
    if let Some(c) = ceil.filter(|c| *c > 0.0) {
        monthly_marks(&mut said, &month, mtd, c, &mut errs, &mut *send);
    }
    let tmp = paths::root().join(format!(".spend-notices.{}.tmp", std::process::id()));
    fs::write(&tmp, serde_json::to_string(&said)?)?;
    fs::rename(&tmp, paths::notices())?;
    if !errs.is_empty() {
        bail!("{}", errs.join("; "));
    }
    Ok(msg)
}

/// The sentence a refused create says: the month's spend and the ceiling, with
/// both figures when the highest is more than the measured part.
pub fn ceiling_refusal(what: &str, highest: f64, measured: f64, ceil: f64) -> String {
    let spent = if highest - measured >= 0.005 {
        format!("USD {highest:.2} at most (USD {measured:.2} measured)")
    } else {
        format!("USD {highest:.2}")
    };
    format!(
        "{what} refused: month-to-date sandbox spend is {spent}, at the USD {ceil:.2} monthly ceiling. Running sandboxes keep running. To change the ceiling, set sandbox.monthly_ceiling_usd in {}",
        boxconfig::path().display()
    )
}

/// `sandbox.offload_daily_usd`, or the default. A value that is not a
/// non-negative number of dollars is an error, which the caller says.
pub fn offload_daily_usd() -> Result<f64> {
    match boxconfig::get("sandbox", "offload_daily_usd")? {
        None => Ok(OFFLOAD_DAILY_USD_DEFAULT),
        Some(v) => match v.parse::<f64>() {
            Ok(n) if n.is_finite() && n >= 0.0 => Ok(n),
            _ => bail!(
                "sandbox.offload_daily_usd in {} is not a number of dollars: {v:?}",
                boxconfig::path().display()
            ),
        },
    }
}

/// What a spend notice says of one owner: how much it spent, on what purpose,
/// for an offload the programs its runs ran and the sandboxes it made. Its
/// mailbox is the workspace its latest charge was made in (for a run, the
/// runner's own), when that is one: the box's own shell, and root, have none
/// to mail as an agent.
#[derive(Default)]
struct Spender {
    owner: String,
    usd: f64,
    purposes: BTreeMap<String, f64>,
    programs: BTreeMap<String, u64>,
    made: u64,
    workspace: Option<String>,
    /// When the charge that set `workspace` was made.
    ws_at: u64,
}

impl Spender {
    fn line(&self) -> String {
        let mut what: Vec<String> = self
            .purposes
            .iter()
            .map(|(p, u)| format!("{p} USD {u:.2}"))
            .collect();
        if !self.programs.is_empty() {
            let progs: Vec<String> = self
                .programs
                .iter()
                .map(|(p, n)| format!("{p} x{n}"))
                .collect();
            what.push(format!("programs: {}", progs.join(", ")));
        }
        if self.made > 0 {
            what.push(format!("{} sandboxes made", self.made));
        }
        format!("{} USD {:.2} ({})", self.owner, self.usd, what.join("; "))
    }

    /// The agent's own mailbox: its workspace, when it has one.
    fn mailbox(&self) -> Option<(String, String)> {
        let ws = self.workspace.as_deref()?;
        (ws != "-" && self.owner != "root").then(|| (self.owner.clone(), ws.to_string()))
    }
}

/// The spend of the ledger rows `keep` selects, by owner, largest first. Each
/// sandbox `made` selects counts for its owner; `purpose` (when given) keeps
/// only the rows of sandboxes of that purpose.
fn spenders(
    keep: impl Fn(&ledger::Entry) -> bool,
    made: impl Fn(&receipt::Receipt) -> bool,
    purpose: Option<&str>,
) -> Result<Vec<Spender>> {
    let recs = receipt::all().0;
    let kinds: HashMap<&str, &str> = recs
        .iter()
        .map(|r| (r.id.as_str(), r.purpose.as_str()))
        .collect();
    let mut by: BTreeMap<String, Spender> = BTreeMap::new();
    for e in ledger::read_all()?.iter().filter(|e| keep(e)) {
        let kind = kinds.get(e.sandbox.as_str()).copied().unwrap_or("sandbox");
        if purpose.is_some_and(|p| p != kind) {
            continue;
        }
        let s = by.entry(e.owner.clone()).or_insert_with(|| Spender {
            owner: e.owner.clone(),
            ..Spender::default()
        });
        s.usd += e.usd;
        *s.purposes.entry(kind.to_string()).or_default() += e.usd;
        if let Some(run) = e.run.as_ref().filter(|r| r.place == "sandbox") {
            *s.programs.entry(run.what.clone()).or_default() += 1;
        }
        if let Some(ws) = e
            .workspace
            .as_ref()
            .filter(|w| w.as_str() != "-" && e.ts >= s.ws_at)
        {
            s.workspace = Some(ws.clone());
            s.ws_at = e.ts;
        }
    }
    let mut out: Vec<Spender> = by.into_values().filter(|s| s.usd > 0.0).collect();
    for s in &mut out {
        s.made = recs
            .iter()
            .filter(|r| r.owner == s.owner && made(r))
            .count() as u64;
        // A charge booked before rows named their workspace: the mailbox of
        // the owner's latest sandbox, as it was.
        if s.workspace.is_none() {
            s.workspace = recs
                .iter()
                .filter(|r| r.owner == s.owner)
                .max_by_key(|r| r.created_at)
                .map(|r| r.workspace.clone());
        }
    }
    out.sort_by(|a, b| b.usd.total_cmp(&a.usd).then_with(|| a.owner.cmp(&b.owner)));
    Ok(out)
}

/// Mails `msg` under `fp` to each reader, `(name, workspace)`, and returns the
/// first failure. A reader that got it keeps it; the next try folds into the
/// same item (`--fp`).
fn mail(send: Sender<'_>, readers: &[(String, String)], msg: &str, fp: &str) -> Result<()> {
    let mut first: Result<()> = Ok(());
    for (to, ws) in readers {
        if let Err(e) = send(to, ws, msg, fp) {
            first = first.and(Err(e));
        }
    }
    first
}

/// Mails `msg` to the month's top spender, where it has a mailbox. False when
/// it is still to be told; why goes to `errs`.
fn tell_top_spender(
    month: &str,
    msg: &str,
    fp: &str,
    errs: &mut Vec<String>,
    send: Sender<'_>,
) -> bool {
    let told = month_spenders(month).and_then(|top| {
        let readers: Vec<_> = top.iter().take(1).filter_map(|s| s.mailbox()).collect();
        mail(send, &readers, msg, fp)
    });
    match told {
        Ok(()) => true,
        Err(e) => {
            errs.push(e.0);
            false
        }
    }
}

fn root_reader() -> (String, String) {
    ("root".into(), root_ws())
}

/// The UTC day's offload line: once a day, when the sandbox spend of offloaded
/// runs that day reaches the daily line, to root and each agent that ran one,
/// with who spent how much on what.
fn offload_daily(said: &mut Said, day: u64, limit: f64, errs: &mut Vec<String>, send: Sender<'_>) {
    if said.offload_day == day {
        return;
    }
    let since = day * 86_400;
    let rows = match spenders(
        |e| e.ts >= since,
        |r| r.purpose == crate::offload::PURPOSE && r.created_at >= since,
        Some(crate::offload::PURPOSE),
    ) {
        Ok(v) => v,
        Err(e) => return errs.push(e.0),
    };
    let total: f64 = rows.iter().map(|s| s.usd).sum();
    if total <= 0.0 || total < limit {
        return;
    }
    let mut readers = vec![root_reader()];
    readers.extend(rows.iter().filter_map(|s| s.mailbox()));
    let who: Vec<String> = rows.iter().map(Spender::line).collect();
    let date = util::date_of(since);
    let msg = format!(
        "Sandbox offload spend on {date} (UTC) passed the USD {limit:.2} daily line (sandbox.offload_daily_usd): USD {total:.2} so far. Who spent it: {}. To change the line: sandbox.offload_daily_usd in {}.",
        who.join("; "),
        boxconfig::path().display()
    );
    match mail(
        send,
        &readers,
        &msg,
        &format!("sandbox-offload-daily-{date}"),
    ) {
        Ok(()) => said.offload_day = day,
        Err(e) => errs.push(e.0),
    }
}

/// The month's spenders, largest first: the ones the month's marks and the
/// ceiling notice name, and whose mailbox they reach.
fn month_spenders(month: &str) -> Result<Vec<Spender>> {
    spenders(
        |e| e.month == month,
        |r| util::month_of(r.created_at) == month,
        None,
    )
}

/// The month's marks: half, then three quarters of the ceiling, each said once
/// a month to root and the month's top spender, with who spent how much on
/// what. A jump over both is one message, for the higher.
fn monthly_marks(
    said: &mut Said,
    month: &str,
    mtd: f64,
    ceil: f64,
    errs: &mut Vec<String>,
    send: Sender<'_>,
) {
    // At or past the ceiling the ceiling's own notice says it: the marks are
    // set here and never sent, so one booking that crosses them all says once.
    if mtd >= ceil {
        said.half = true;
        said.three_quarters = true;
        return;
    }
    let (word, mark, three) = if mtd >= 0.75 * ceil && !said.three_quarters {
        ("three quarters", 0.75 * ceil, true)
    } else if mtd >= 0.5 * ceil && !said.half {
        ("half", 0.5 * ceil, false)
    } else {
        return;
    };
    let top = match month_spenders(month) {
        Ok(v) => v,
        Err(e) => return errs.push(e.0),
    };
    let mut readers = vec![root_reader()];
    readers.extend(top.iter().take(1).filter_map(|s| s.mailbox()));
    let who: Vec<String> = top.iter().take(3).map(Spender::line).collect();
    let msg = format!(
        "Sandbox spend this month ({month}) reached {word} of the USD {ceil:.0} ceiling (USD {mark:.2}): USD {mtd:.2} so far. Top spenders: {}. To stop every running paid sandbox: {STOP_ALL}.",
        who.join("; ")
    );
    let fp = format!("sandbox-spend-{month}-{}", word.replace(' ', "-"));
    match mail(send, &readers, &msg, &fp) {
        Ok(()) => {
            said.half = true;
            said.three_quarters |= three;
        }
        Err(e) => errs.push(e.0),
    }
}

/// The workspace the owner's mail waits in: the box's first registered workspace, the rule the
/// steward and `cel inbox send root` use (registry order). None when none is registered.
fn owner_ws() -> Option<String> {
    cel_inbox::send::root_workspace()
}

/// `owner_ws` as a send names it: always that one, wherever the command is run, so that mail with the same
/// key folds into one item. Empty when none is registered: `cel inbox` then refuses the send and says why.
fn root_ws() -> String {
    owner_ws().unwrap_or_default()
}

/// `cel inbox send root <msg> --kind escalation --fp <fp>`, by this same binary.
pub(crate) fn send(msg: &str, fp: &str) -> Result<()> {
    send_to("root", &root_ws(), msg, fp)
}

/// A `spend` notice for the owner of the box's first workspace, filed
/// in-process as `cel-sandbox` (cel_inbox::notice): this code path is the
/// sender's proof - the command line takes no sender at all.
fn notice(title: &str, msg: &str, group: &str) -> Result<()> {
    let cwd = std::env::current_dir()
        .map(|p| p.display().to_string())
        .unwrap_or_default();
    let n = cel_inbox::notice::Notice {
        asker: "cel-sandbox",
        kind: "spend",
        title,
        happened: msg,
        group_key: group,
        cwd: &cwd,
    };
    let dir = cel_format::mailbox::inbox_dir();
    fs::create_dir_all(&dir)?;
    let Some(ws) = owner_ws() else {
        bail!("cel inbox notice: no workspace is registered, so the owner's notice has nowhere to wait");
    };
    if let Err(e) = cel_inbox::notice::file(&dir, &ws, &n) {
        bail!("cel inbox notice: {e}");
    }
    Ok(())
}

/// Sends the cap warnings receipt `id` has just come to owe
/// (receipt::cap_warnings).
///
/// Detached: the sends run on a thread of their own, and the caller - a model
/// request in the proxy - never waits for them, however slow they are. What
/// this does not send (a send that failed, this process stopped) the receipt
/// still owes, and the reaper's next pass sends.
pub fn warn_cap(id: &str) {
    let owed = id.to_string();
    let id = id.to_string();
    let started = std::thread::Builder::new()
        .name("cap-warning".into())
        .spawn(move || {
            for e in send_owed(&id, true) {
                eprintln!("cel sandbox: {e}");
            }
        });
    // Said, not dropped: what owed is still owed, and the reaper's next pass sends it.
    if let Err(e) = started {
        eprintln!("cel sandbox: {owed}: its cap warnings were not sent, and are tried again by the reaper: {e}");
    }
}

/// Sends the mail receipt `id` owes (`usage.owed`): a cap warning to the agent
/// in the sandbox, whose mail the relay carries in, and to root. Each is tried
/// on its own and leaves the receipt once it is sent; what failed is returned
/// with its reason and tried again by the next call. A sandbox that has ended
/// owes root one word naming what was never sent (Receipt::owe_ended).
///
/// One sender at a time for a sandbox: with `wait` this one waits its turn,
/// else it leaves the mail to the one at it.
pub fn send_owed(id: &str, wait: bool) -> Vec<String> {
    send_owed_with(id, wait, |o, ws, fp| send_to(&o.to, ws, &o.msg, fp))
}

fn send_owed_with(
    id: &str,
    wait: bool,
    mut send: impl FnMut(&receipt::Owed, &str, &str) -> Result<()>,
) -> Vec<String> {
    let owing = || -> Result<Option<(receipt::Lock, receipt::Receipt)>> {
        let Some(turn) = receipt::owed_lock(id, wait)? else {
            return Ok(None);
        };
        let r = receipt::load(id)?;
        if r.state.live() || r.usage.owed.is_empty() {
            return Ok(Some((turn, r)));
        }
        let r = receipt::update(id, |x| {
            x.owe_ended();
            Ok(())
        })?;
        Ok(Some((turn, r)))
    };
    let (_turn, r) = match owing() {
        Ok(Some(x)) => x,
        Ok(None) => return Vec::new(),
        Err(e) => return vec![format!("{id}: its cap warnings were not sent: {e}")],
    };
    let mut errs = Vec::new();
    for o in &r.usage.owed {
        let ws = if o.to == "root" {
            root_ws()
        } else {
            r.workspace.clone()
        };
        if let Err(e) = send(o, &ws, &format!("sandbox-cap:{id}:{}", o.msg)) {
            errs.push(format!(
                "{id}: the cap warning to {} was not sent, and is tried again: {e}",
                o.to
            ));
            continue;
        }
        let sent = receipt::update(id, |x| {
            x.usage.owed.retain(|y| y != o);
            Ok(())
        });
        if let Err(e) = sent {
            errs.push(format!(
                "{id}: the cap warning to {} was sent, but its receipt could not be written: {e}",
                o.to
            ));
        }
    }
    errs
}

/// How long one `cel inbox send` may take. A mailbox can be held or stuck, and
/// neither the next reader's mail nor the reaper's pass may wait on it for
/// ever. A send stopped here is tried again; had it got as far as its item,
/// the second folds into that one (`--fp`).
const SEND_LIMIT: Duration = Duration::from_secs(20);

/// Runs `c` to its end, or stops it after `limit`.
fn bounded(c: &mut Command, limit: Duration) -> Result<Output> {
    let mut child = c
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()?;
    let end = Instant::now() + limit;
    while child.try_wait()?.is_none() {
        if Instant::now() >= end {
            let _ = child.kill();
            let _ = child.wait();
            bail!("no answer within {limit:?}: stopped");
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    Ok(child.wait_with_output()?)
}

fn send_to(to: &str, ws: &str, msg: &str, fp: &str) -> Result<()> {
    let mut c = Command::new(std::env::current_exe()?);
    c.env(cel_inbox::SENT_BY_CEL, "1")
        .args([
            "inbox",
            "send",
            to,
            msg,
            "--from",
            "cel-sandbox",
            "--kind",
            "escalation",
        ])
        .args(["--fp", fp]);
    // An empty or "-" workspace (a receipt that names none) is left to cel inbox, as root's is.
    if !ws.is_empty() && ws != "-" {
        c.args(["--workspace", ws]);
    }
    let o = bounded(&mut c, SEND_LIMIT).map_err(|e| Error(format!("cel inbox send {to}: {e}")))?;
    if !o.status.success() {
        bail!(
            "cel inbox send {to}: {}",
            // `cel inbox` says a refusal on stdout.
            String::from_utf8_lossy(if o.stderr.is_empty() {
                &o.stdout
            } else {
                &o.stderr
            })
            .trim()
        );
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::receipt::tests::{sample, tmp_home, ENV};
    use crate::receipt::{Caps, State};

    #[test]
    fn ceiling_defaults_reads_and_fails_closed() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        std::env::remove_var("CEL_CONFIG_FILE");
        assert_eq!(ceiling().unwrap(), CEILING_DEFAULT_USD);
        let f = d.join("cel/config.yaml");
        fs::create_dir_all(f.parent().unwrap()).unwrap();
        fs::write(&f, "sandbox:\n  monthly_ceiling_usd: 250\n").unwrap();
        assert_eq!(ceiling().unwrap(), 250.0);
        fs::write(&f, "sandbox:\n  monthly_ceiling_usd: lots\n").unwrap();
        assert!(ceiling().is_err());
        fs::remove_file(&f).unwrap();
        fs::create_dir(&f).unwrap(); // a folder where the file should be: unreadable
        assert!(ceiling().is_err());
        fs::remove_dir_all(d).unwrap();
    }

    /// Records `sbx-o`, running, which has just come to owe its agent `w1` and
    /// root the same warning.
    fn owing() {
        std::env::remove_var("CEL_REGISTRY");
        let mut r = sample("sbx-o");
        r.state = State::Running;
        r.agent = Some("w1".into());
        r.token_sha256 = Some("x".into());
        r.caps = Caps {
            max_tokens: 100,
            max_requests: 10,
            token_expires_at: u64::MAX,
            ..Caps::default()
        };
        r.usage.tokens = 80;
        assert_eq!(r.cap_warnings(5).len(), 1);
        receipt::create(&r).unwrap();
    }

    #[test]
    fn a_warning_that_fails_is_tried_again_for_that_reader_alone() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        for (down, up) in [("w1", "root"), ("root", "w1")] {
            let d = tmp_home();
            owing();
            let mut sent = Vec::new();
            let errs = send_owed_with("sbx-o", false, |o, _, _| {
                if o.to == down {
                    bail!("disk full");
                }
                sent.push(o.to.clone());
                Ok(())
            });
            assert_eq!(errs.len(), 1, "{errs:?}");
            assert!(
                errs[0].contains(&format!("to {down} ")) && errs[0].contains("disk full"),
                "{errs:?}"
            );
            for _ in 0..2 {
                let errs = send_owed_with("sbx-o", false, |o, _, _| {
                    sent.push(o.to.clone());
                    Ok(())
                });
                assert!(errs.is_empty(), "{errs:?}");
            }
            assert_eq!(sent, [up, down], "each once, however many calls");
            fs::remove_dir_all(d).unwrap();
        }
    }

    #[test]
    fn a_warning_never_sent_before_the_end_is_named_to_root_once() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        owing();
        receipt::update("sbx-o", |x| {
            x.state = State::Destroyed;
            Ok(())
        })
        .unwrap();
        let mut tried = Vec::new();
        for ok in [false, true, true] {
            // a request that was in flight at the end settles after it, past
            // another cap: it neither replaces the note nor makes a second
            receipt::update("sbx-o", |x| {
                x.usage.requests = 10;
                assert!(x.cap_warnings(6).is_empty());
                Ok(())
            })
            .unwrap();
            send_owed_with("sbx-o", false, |o, _, _| {
                tried.push((o.to.clone(), o.msg.clone()));
                if !ok {
                    bail!("disk full");
                }
                Ok(())
            });
        }
        assert_eq!(tried.len(), 2, "one that failed, one sent: {tried:?}");
        assert_eq!(tried[0], tried[1]);
        let (to, msg) = &tried[1];
        assert_eq!(to, "root");
        for part in ["sbx-o ended before", "to w1: ", "to root: ", "--max-tokens"] {
            assert!(msg.contains(part), "{part:?} is not in {msg}");
        }
        fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn senders_at_the_same_time_send_each_warning_once() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        owing();
        let sent = std::sync::Mutex::new(Vec::new());
        std::thread::scope(|s| {
            for wait in [true, true, false, false] {
                let sent = &sent;
                s.spawn(move || {
                    send_owed_with("sbx-o", wait, |o, _, _| {
                        std::thread::sleep(Duration::from_millis(50));
                        sent.lock().unwrap().push(o.to.clone());
                        Ok(())
                    })
                });
            }
        });
        assert_eq!(*sent.lock().unwrap(), ["w1", "root"]);
        fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_stuck_send_is_stopped_at_its_limit() {
        let began = Instant::now();
        let e = bounded(Command::new("sleep").arg("30"), Duration::from_millis(100)).unwrap_err();
        assert!(e.0.contains("no answer within 100ms"), "{e}");
        assert!(began.elapsed() < Duration::from_secs(10));
        let o = bounded(Command::new("echo").arg("hi"), Duration::from_secs(10)).unwrap();
        assert_eq!(o.stdout, b"hi\n");
    }

    #[test]
    fn a_refusal_names_both_figures_when_the_highest_and_the_measured_differ() {
        let differ = ceiling_refusal("sandbox create", 120.0, 30.0, 100.0);
        assert!(
            differ.contains("USD 120.00 at most (USD 30.00 measured)"),
            "{differ}"
        );
        let same = ceiling_refusal("sandbox create", 120.0, 120.0, 100.0);
        assert!(
            same.contains("USD 120.00, at the USD 100.00 monthly ceiling"),
            "{same}"
        );
        assert!(!same.contains("measured"), "{same}");
    }

    /// The ceiling notice is said to root once, and a second reader that cannot
    /// be reached holds nothing back: root is not mailed the notice again, and
    /// the day's offload line still goes out.
    #[test]
    fn a_ceiling_notice_root_has_is_not_sent_again_and_a_failing_reader_holds_nothing_back() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        std::env::remove_var("CEL_REGISTRY");
        std::env::remove_var("CEL_CONFIG_FILE");
        fs::create_dir_all(d.join("cel")).unwrap();
        fs::write(
            d.join("cel/config.yaml"),
            "sandbox:\n  monthly_ceiling_usd: 10\n",
        )
        .unwrap();
        receipt::create(&sample("sbx-s")).unwrap();
        ledger::append(&ledger::Entry::new(
            "sbx-s", "alice", "fake", "compute", 12.0,
        ))
        .unwrap();
        let mut off = sample("sbx-o");
        off.owner = "bob".into();
        off.workspace = "ws-b".into();
        off.purpose = crate::offload::PURPOSE.into();
        receipt::create(&off).unwrap();
        ledger::append(&ledger::Entry::new("sbx-o", "bob", "fake", "compute", 6.0)).unwrap();
        let sent = std::cell::RefCell::new(Vec::<(String, String)>::new());
        let held = std::cell::Cell::new(true);
        let mut send = |to: &str, _ws: &str, _msg: &str, fp: &str| -> Result<()> {
            sent.borrow_mut().push((to.into(), fp.into()));
            if to == "alice" && held.get() {
                bail!("mailbox held");
            }
            Ok(())
        };
        let first = notify_with(&mut send);
        assert!(first.is_err(), "alice's failed mail is reported");
        let count = |who: &str, part: &str| {
            sent.borrow()
                .iter()
                .filter(|(to, fp)| to == who && fp.contains(part))
                .count()
        };
        assert_eq!(count("root", "ceiling"), 1);
        assert_eq!(count("root", "offload"), 1, "the day's line is reached");
        assert_eq!(count("bob", "offload"), 1);
        let _ = notify_with(&mut send);
        assert_eq!(
            count("root", "ceiling"),
            1,
            "root is not mailed the notice again"
        );
        assert_eq!(count("root", "offload"), 1, "the line is said once");
        // Alice is tried again until she has it, and then left alone.
        assert_eq!(count("alice", "ceiling"), 2);
        held.set(false);
        assert!(notify_with(&mut send).is_ok());
        assert!(notify_with(&mut send).is_ok());
        assert_eq!(count("alice", "ceiling"), 3);
        assert_eq!(count("root", "ceiling"), 1);
        let said: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(paths::notices()).unwrap()).unwrap();
        assert_eq!(said["ceiling"], true);
        assert_eq!(said["offload_day"].as_u64(), Some(util::now() / 86_400));
        fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn top_spenders_by_owner() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        for (o, u) in [("a", 1.0), ("b", 5.0), ("a", 5.0), ("c", 0.5), ("d", 0.1)] {
            ledger::append(&ledger::Entry::new("sbx-x", o, "fake", "compute", u)).unwrap();
        }
        let m = util::month_of(util::now());
        assert_eq!(
            top_spenders(&m).unwrap(),
            vec![("a".into(), 6.0), ("b".into(), 5.0), ("c".into(), 0.5)]
        );
        fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn owner_mailbox_is_the_first_registered_workspace() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        std::env::remove_var("CEL_REGISTRY");
        assert_eq!(owner_ws(), None);
        fs::create_dir_all(d.join("cel")).unwrap();
        fs::write(
            d.join("cel/registry.yaml"),
            "workspaces:\n  first:\n    path: /x\n    remote: null\n  second:\n    path: /y\n",
        )
        .unwrap();
        assert_eq!(owner_ws(), Some("first".to_string()));
        fs::remove_dir_all(d).unwrap();
    }
}
