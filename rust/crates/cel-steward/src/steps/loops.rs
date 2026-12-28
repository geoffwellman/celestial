//! b290: the steward's `loops` step. It reads the /loop lines of omp's prompt history and, for each live omp agent, the
//! part of its session file written since the last pass; the rules are in `loops/judge.rs`. What they say goes out the
//! ways the other steps use: a word to root (`raise` and `clear` on a fingerprint) and a routine notice to the owner
//! (`cel_inbox::notice::file`, kind `loop`). The state is `loops.json` in the data folder the dashboard reads, beside
//! the steward's own state. Omp's files are read, never written.
//!
//! The reading. The history is omp's `history.db` (WAL), opened read-only. Only the rows whose prompt begins with
//! /loop are selected: `prompt >= '/loop' AND prompt < '/looq'` is exactly that prefix, and it is a range on the unique
//! index (EXPLAIN QUERY PLAN is checked in the tests). A session is read from the offset kept in state. On a first look
//! only the last [`FIRST_LOOK`] bytes are read, never the whole file, so the cost of a loop that began before that is
//! counted from the first read and its notice says so. A pass shares [`PASS_BYTES`] out among the sessions (see
//! [`read_pass`]): a line longer than a session's share waits, keeping its place, for that session's turn with the whole
//! budget, and only a line longer than the whole budget is stepped over. A line is parsed only when it carries a typed
//! message or an assistant turn; a typed message's text is hashed and dropped on the spot. No text reaches state, a log,
//! a mail or a notice.
//!
//! `cel steward --step loops --replay-days <n>` (n from 1 to 30) is a replay: the sessions of the last n days are read
//! whole and the rules run tick by tick, as a look at each steward tick would have run them, and what they would have
//! said is printed (UTC). It changes nothing: no state, no mail, no notice, no stamp.

pub mod judge;

use crate::say::Inbox;
use crate::{End, Tick};
use cel_format::json::{self, Value};
use cel_format::time::{epoch_secs, iso_local, iso_utc, parse_iso};
use judge::{Finding, Msg, Row, Seen, Spend, State, Wait};
use rusqlite::{Connection, OpenFlags};
use sha2::{Digest, Sha256};
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::Duration;

/// The steward's tick: how often a pass sees the box, and the replay's step.
const TICK: i64 = 300;
/// What a first look reads of a session file: its last bytes.
pub const FIRST_LOOK: u64 = 4 << 20;
/// The most one pass reads of one session file.
pub const PASS_CAP: u64 = 16 << 20;
/// What one pass reads of all the sessions together: the rest wait for the next pass, still first looks.
pub const PASS_BYTES: u64 = 8 << 20;

const ROWS_SQL: &str = "SELECT id, prompt, created_at, session_id, cwd, use_count FROM history \
     WHERE prompt >= '/loop' AND prompt < '/looq' ORDER BY id";

/// `PI_CODING_AGENT_DIR` (the default profile's agent folder), else `~/.omp/agent`.
fn omp_dir() -> PathBuf {
    match std::env::var_os("PI_CODING_AGENT_DIR").filter(|s| !s.is_empty()) {
        Some(d) => PathBuf::from(d),
        None => PathBuf::from(std::env::var_os("HOME").unwrap_or_default()).join(".omp/agent"),
    }
}

fn history_db() -> PathBuf {
    omp_dir().join("history.db")
}

/// The state file: `loops.json` in the folder the dashboard reads its own state from.
pub fn state_file() -> PathBuf {
    crate::data_dir().join("cel/loops.json")
}

/// One live omp agent, from the roster.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Live {
    pub name: String,
    pub ws: String,
    pub session: PathBuf,
}

fn basename(p: &str) -> String {
    Path::new(p)
        .file_name()
        .and_then(|f| f.to_str())
        .unwrap_or("")
        .to_string()
}

/// The omp agents on the roster, with their session files (`agent_session.value`). None when the roster has no agent
/// list at all (it was not read): that is not the same as an empty one, and liveness is then not judged.
pub(crate) fn live_from_roster(roster: &str) -> Option<Vec<Live>> {
    let v = json::parse(roster).ok()?;
    let Some(Value::Arr(agents)) = v.get("result").and_then(|r| r.get("agents")) else {
        return None;
    };
    Some(
        agents
            .iter()
            .filter(|a| a.get_str("agent") == Some("omp"))
            .filter_map(|a| {
                let name = a.get_str("name")?.to_string();
                let ws = basename(a.get_str("workspace").unwrap_or(""));
                let s = a.get("agent_session")?;
                let path = s.as_str().or_else(|| s.get_str("value"))?;
                Some(Live {
                    name,
                    ws,
                    session: PathBuf::from(path),
                })
            })
            .collect(),
    )
}

/// The session id of a session file: the UUID after the last underscore of `<time>_<id>.jsonl`.
pub(crate) fn session_id(path: &Path) -> Option<String> {
    let stem = path.file_name()?.to_str()?.strip_suffix(".jsonl")?;
    let id = stem.rsplit('_').next()?;
    (!id.is_empty()).then(|| id.to_string())
}

/// The /loop lines of the history, each read as its command. The text is read and dropped here.
pub(crate) fn read_rows(db: &Path) -> Vec<Row> {
    if !db.exists() {
        return Vec::new();
    }
    let Ok(conn) = Connection::open_with_flags(
        db,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    ) else {
        return Vec::new();
    };
    let _ = conn.busy_timeout(Duration::from_millis(250));
    let Ok(mut q) = conn.prepare(ROWS_SQL) else {
        return Vec::new();
    };
    let found = q.query_map([], |r| {
        Ok((
            r.get::<_, i64>(0)?,
            r.get::<_, String>(1)?,
            r.get::<_, i64>(2)?,
            r.get::<_, Option<String>>(3)?,
            r.get::<_, Option<String>>(4)?,
            r.get::<_, Option<i64>>(5)?,
        ))
    });
    let Ok(found) = found else {
        return Vec::new();
    };
    found
        .filter_map(|r| r.ok())
        .filter_map(|(id, prompt, at, session, cwd, uses)| {
            let cmd = judge::parse_cmd(&prompt)?;
            Some(Row {
                id,
                at,
                uses: uses.unwrap_or(1),
                session: session.unwrap_or_default(),
                cwd: cwd.unwrap_or_default(),
                cmd,
            })
        })
        .collect()
}

/// What one read of a session file holds.
#[derive(Debug, Default, PartialEq)]
pub(crate) struct Reading {
    pub msgs: Vec<Msg>,
    pub spend: Vec<Spend>,
    pub version: String,
    /// When the read began mid-file: the time of its first complete line.
    pub covered_from: Option<i64>,
    pub file: String,
    /// The byte the next read continues from (always at the start of a line).
    pub offset: u64,
    /// The bytes this read read from the file: a pass's budget counts them.
    pub bytes: u64,
    /// The read began inside a line (a first look's window): its first partial line is dropped.
    pub mid: bool,
    /// The first line from the read's start runs past the cap, with no line end in the read. Nothing is taken (the offset
    /// stays at the start): the pass decides whether the read waits for its turn or steps over the line.
    pub long: bool,
    /// Whether the read reached the end of the file: a first look is done once it has.
    pub reached_end: bool,
}

/// A typed message's text, as the text of its content: a string, or the text parts of a list.
fn content_text(m: &Value) -> String {
    match m.get("content") {
        Some(Value::Str(s)) => s.clone(),
        Some(Value::Arr(parts)) => parts.iter().filter_map(|p| p.get_str("text")).collect(),
        _ => String::new(),
    }
}

/// The key of a message: the first eight bytes of the SHA-256 of its text.
pub(crate) fn key_of(text: &str) -> u64 {
    let d = Sha256::digest(text.as_bytes());
    u64::from_be_bytes(d[..8].try_into().expect("eight bytes"))
}

/// Reads a session file from where the last pass left it (`prior`: the file, its offset, and whether the offset is inside
/// a line), or, for a file not read before, another file, or one shorter than its offset, from `first` bytes before its
/// end. At most `cap` bytes.
/// Only typed messages (role user, attribution user) and, when `need_spend`, assistant turns are parsed out of it.
pub(crate) fn read_session(
    path: &Path,
    prior: Option<(&str, u64, bool)>,
    first: u64,
    cap: u64,
    need_spend: bool,
) -> std::io::Result<Reading> {
    let file = path.to_string_lossy().to_string();
    let mut f = File::open(path)?;
    let size = f.metadata()?.len();
    let (start, reset) = match prior {
        Some((p, off, mid)) if p == file && off <= size => (off, mid),
        _ => (size.saturating_sub(first), true),
    };
    let mut out = Reading {
        file,
        offset: start,
        ..Reading::default()
    };
    if start >= size {
        out.reached_end = true;
        return Ok(out);
    }
    f.seek(SeekFrom::Start(start))?;
    let want = (size - start).min(cap);
    let more_after = size - start > want;
    let mut buf = Vec::new();
    f.take(want).read_to_end(&mut buf)?;
    out.bytes = want;
    out.mid = reset && start > 0;
    // a read that starts inside a line drops its first, partial line: its lines begin after the first line end
    let Some(first_end) = buf.iter().position(|&b| b == b'\n') else {
        if more_after {
            // the line runs past the read: nothing is taken, and the pass decides whether it waits or is stepped over
            out.long = true;
        } else if out.mid {
            // the rest of the file is the end of a line that began before the read: it is dropped with its first part
            out.offset = size;
        }
        // else the last line has no newline yet: it is not taken, and the offset stays before it
        out.reached_end = out.offset >= size;
        return Ok(out);
    };
    let from = if out.mid { first_end + 1 } else { 0 };
    let end = buf.iter().rposition(|&b| b == b'\n').map_or(0, |p| p + 1);
    out.offset = start + end as u64;
    out.reached_end = out.offset >= size;
    let mut covered = None;
    for line in buf[from..end].split(|&b| b == b'\n') {
        if line.is_empty() {
            continue;
        }
        let Ok(text) = std::str::from_utf8(line) else {
            continue;
        };
        // parsed only when it can be a typed message or a turn's cost: the rest of a session is tool output and
        // thinking, which nothing here reads
        let typed = text.contains("\"role\":\"user\"") && text.contains("\"attribution\":\"user\"");
        let costed =
            need_spend && text.contains("\"role\":\"assistant\"") && text.contains("\"total\"");
        if !(typed || costed) {
            continue;
        }
        let Ok(v) = json::parse(text) else {
            continue;
        };
        if let Some(ver) = v.get("runtime").and_then(|r| r.get_str("version")) {
            out.version = ver.to_string();
        }
        let (Some(m), Some(at)) = (v.get("message"), v.get_str("timestamp").and_then(parse_iso))
        else {
            continue;
        };
        covered.get_or_insert(at);
        match m.get_str("role") {
            Some("user") if m.get_str("attribution") == Some("user") => {
                out.msgs.push(Msg {
                    at,
                    key: key_of(&content_text(m)),
                });
            }
            Some("assistant") if need_spend => {
                let usd = m
                    .get("usage")
                    .and_then(|u| u.get("cost"))
                    .and_then(|c| c.get("total"));
                if let Some(Value::Num(n)) = usd {
                    if let Ok(usd) = n.parse::<f64>() {
                        out.spend.push(Spend { at, usd });
                    }
                }
            }
            _ => {}
        }
    }
    // a read that begins mid-file says where its coverage begins; a resumed read (the pass before read on from there)
    // says nothing, so the first read's coverage is kept
    if out.mid {
        out.covered_from = covered;
    }
    Ok(out)
}

/// The box's clock for a word: `YYYY-MM-DD HH:MM` in the box's own zone.
fn clock(t: i64) -> String {
    let s = iso_local(t);
    s.get(..16).map_or(s.clone(), |x| x.replace('T', " "))
}

/// A finding as the other steps file it: a word to root, its taking back, or the owner's routine notice. True when the
/// mail was taken in (a refused write, or a mailbox that does not parse, is false).
pub(crate) fn act(inbox: &Inbox, f: &Finding) -> bool {
    match f {
        Finding::Told(t) => {
            inbox.send(&t.ws, "root", "status", &t.fp, &judge::tell_text(t, &clock))
        }
        Finding::Taken(t) => clear_word(inbox, &t.ws, &t.fp, &judge::taken_text(t)),
        Finding::Notice(n) => {
            let (title, happened) = judge::notice_text(n, &clock);
            cel_inbox::notice::file(
                &inbox.dir,
                &n.ws,
                &cel_inbox::notice::Notice {
                    asker: "steward",
                    kind: "loop",
                    title: &title,
                    happened: &happened,
                    group_key: "loops",
                    cwd: &cel_inbox::pwd(),
                },
            )
            .is_ok()
        }
    }
}

/// The word under `fp` resolved, as `Inbox::clear` does, with its result: true when the mailbox parses and every open
/// word under the key was resolved (none open is true). The `cleared:` line to root is sent as `clear` sends it.
fn clear_word(inbox: &Inbox, ws: &str, fp: &str, message: &str) -> bool {
    let Some(ids) = inbox.open_fp_ids(ws, fp, "steward", "root") else {
        return false;
    };
    let mut all = true;
    let mut resolved = 0;
    for id in ids.iter().filter(|id| !id.is_empty()) {
        if inbox.resolve(ws, id) {
            resolved += 1;
        } else {
            all = false;
        }
    }
    if resolved > 0 {
        inbox.send(ws, "root", "status", "", &format!("cleared: {message}"));
        crate::say::ok(&format!("{ws}: cleared - {message}"));
    }
    all
}

fn load(path: &Path) -> State {
    fs::read_to_string(path)
        .map(|t| State::from_json(&t))
        .unwrap_or_default()
}

/// The state, written whole to a temporary file and renamed over the old one. False when either step failed.
fn save(path: &Path, st: &State) -> bool {
    if let Some(dir) = path.parent() {
        if fs::create_dir_all(dir).is_err() {
            return false;
        }
    }
    let tmp = path.with_extension("json.tmp");
    fs::write(&tmp, st.to_json()).is_ok() && fs::rename(&tmp, path).is_ok()
}

/// What a pass does with its findings, in this order. The state is saved with every flag the findings set first: a
/// state that cannot be saved sends nothing, and the next pass judges again from the state on disk. Then each finding
/// is sent; one whose send is refused has its flags put back ([`judge::unsend`]) and the state is saved again, so the
/// next pass decides it again. False when the state could not be saved (nothing was sent).
pub(crate) fn settle(
    path: &Path,
    st: &mut State,
    before: &State,
    findings: &[Finding],
    send: &mut dyn FnMut(&Finding) -> bool,
) -> bool {
    if !save(path, st) {
        crate::say::warn(
            "steward: the loops state could not be saved, so nothing was said this pass",
        );
        return false;
    }
    let mut refused = false;
    let mut lost = 0;
    for f in findings {
        if !send(f) {
            if !judge::unsend(st, before, f) {
                lost += 1;
            }
            refused = true;
        }
    }
    if lost > 0 {
        crate::say::warn(&format!(
            "steward: {lost} loop end(s) were refused and could not be held for the next pass, so they are lost"
        ));
    }
    if refused && !save(path, st) {
        crate::say::warn(
            "steward: a loops word was refused and its state could not be saved again",
        );
    }
    true
}

/// One pass of the step, in the steward's tick.
pub(crate) fn run(t: &mut Tick) -> End {
    let now = epoch_secs();
    let path = state_file();
    let mut st = load(&path);
    let rows = read_rows(&history_db());
    let live = live_from_roster(&t.agents);
    let (seen, ids, stepped) = read_pass(&mut st, live.as_deref().unwrap_or(&[]), now, PASS_BYTES);
    if stepped > 0 {
        crate::say::warn(&format!(
            "steward: loops: {stepped} line(s) longer than the whole budget of a pass were stepped over unread, and any typed message in them is not counted"
        ));
    }
    // a roster that was not read says nothing about who is live: no session is judged gone by it
    let roster = live.as_ref().map(|_| ids.as_slice());
    let before = st.clone();
    let findings = judge::judge(now, &mut st, &rows, &seen, roster);
    settle(&path, &mut st, &before, &findings, &mut |f| {
        act(&t.inbox, f)
    });
    End::Ok
}

/// The reads of one pass, the live omp sessions' files from where the last pass left them. `budget` bytes are shared
/// out in turn to the sessions read longest ago first (never read: first of all): each takes an equal part of what is
/// left, and what one does not use goes to the rest, so one session that writes a lot takes its share and no more. A
/// session whose next line runs past its part is held: its offset stays before the line and it is marked `waiting`. On
/// its turn it has the whole budget, so any line that fits the whole budget is read then; while an earlier session has
/// spent part of the budget, its turn waits for a later pass. Only a line longer than the whole budget is stepped over,
/// and counted. Returns what was read, the ids of every live session that has a file, and the lines stepped over.
pub(crate) fn read_pass(
    st: &mut State,
    live: &[Live],
    now: i64,
    budget: u64,
) -> (Vec<Seen>, Vec<String>, u64) {
    let whole = budget.min(PASS_CAP);
    let mut left = budget;
    let mut todo: Vec<(&Live, String)> = live
        .iter()
        .filter_map(|l| session_id(&l.session).map(|id| (l, id)))
        .collect();
    let ids: Vec<String> = todo.iter().map(|(_, id)| id.clone()).collect();
    todo.sort_by_key(|(_, id)| st.sessions.get(id).map_or(0, |s| s.read_at));
    let mut seen = Vec::new();
    let mut stepped = 0;
    for (i, (l, id)) in todo.iter().enumerate() {
        // a session waiting for its turn is passed over while an earlier one has spent part of the budget: it keeps its
        // place, and its turn comes in a later pass, with the whole budget
        let waiting = st.sessions.get(id).and_then(|s| s.waiting);
        let slice = match waiting {
            Some(_) if left < whole => continue,
            Some(_) => whole,
            None => (left / (todo.len() - i) as u64).min(PASS_CAP),
        };
        if slice == 0 {
            continue;
        }
        let first = st.sessions.get(id).is_none_or(|s| s.open_first);
        let prior = st
            .sessions
            .get(id)
            .map(|s| (s.file.clone(), s.offset, s.waiting == Some(Wait::Mid)));
        let prior = prior.as_ref().map(|(f, o, m)| (f.as_str(), *o, *m));
        let Ok(read) = read_session(&l.session, prior, FIRST_LOOK, slice, true) else {
            continue;
        };
        left -= read.bytes;
        // a line that runs past the read waits for its turn when the read was short of the whole budget; a read that was
        // the whole budget and still has no line end steps over that line, as it always did
        let wait = read.long && slice < whole;
        let step = read.long && !wait;
        stepped += u64::from(step);
        let e = st.sessions.entry(id.clone()).or_default();
        e.file = read.file.clone();
        e.offset = if step {
            read.offset + read.bytes
        } else {
            read.offset
        };
        e.waiting = match (wait, read.mid) {
            (false, _) => None,
            (true, false) => Some(Wait::Line),
            (true, true) => Some(Wait::Mid),
        };
        // a session that waits keeps its place in the order: only a read that took its bytes moves it to the back
        if !wait {
            e.read_at = now;
        }
        seen.push(Seen {
            id: id.clone(),
            label: l.name.clone(),
            ws: l.ws.clone(),
            version: read.version,
            covered_from: read.covered_from,
            first,
            complete: read.reached_end,
            msgs: read.msgs,
            spend: read.spend,
        });
    }
    (seen, ids, stepped)
}

/// The session files of the last `days` days, under the omp sessions folder `omp`.
fn recent_sessions(omp: &Path, days: i64, now: i64) -> Vec<PathBuf> {
    let since = now - days * 86_400;
    let mut out = Vec::new();
    let Ok(dirs) = fs::read_dir(omp.join("sessions")) else {
        return out;
    };
    for d in dirs.flatten() {
        let Ok(files) = fs::read_dir(d.path()) else {
            continue;
        };
        for f in files.flatten() {
            let p = f.path();
            let fresh = f
                .metadata()
                .ok()
                .and_then(|m| m.modified().ok())
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                .is_some_and(|t| t.as_secs() as i64 >= since);
            if fresh && p.extension().is_some_and(|x| x == "jsonl") {
                out.push(p);
            }
        }
    }
    out.sort();
    out
}

/// The workspace a session ran in, named by the folder of the last /loop typed in it (`.../ws/<name>/...`).
fn ws_of(rows: &[Row], sid: &str) -> String {
    rows.iter()
        .filter(|r| r.session == sid)
        .max_by_key(|r| r.at)
        .and_then(|r| {
            let mut parts = r.cwd.split('/');
            parts.by_ref().find(|p| *p == "ws")?;
            parts.next().map(str::to_string)
        })
        .unwrap_or_default()
}

/// A session's name in a replay: the folder of the last /loop typed in it, else its own folder's last word.
fn replay_label(rows: &[Row], sid: &str, folder: &str) -> String {
    rows.iter()
        .filter(|r| r.session == sid)
        .max_by_key(|r| r.at)
        .map(|r| basename(&r.cwd))
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| folder.rsplit('-').next().unwrap_or(folder).to_string())
}

/// `cel steward --step loops --replay-days <n>`: what the rules would have said over the last `days` days, tick by tick,
/// printed in UTC. It reads omp's history and sessions and changes nothing.
pub fn replay(days: i64, now: i64) {
    for line in replay_lines(&omp_dir(), days, now) {
        crate::out(&line);
    }
}

/// The lines of a replay over omp's folder `omp` (its `history.db` and its `sessions`), one per thing the rules would
/// have said, each from the tick it fell in.
pub(crate) fn replay_lines(omp: &Path, days: i64, now: i64) -> Vec<String> {
    let rows = read_rows(&omp.join("history.db"));
    let mut sessions: Vec<(String, String, Reading)> = Vec::new();
    for p in recent_sessions(omp, days, now) {
        let Some(id) = session_id(&p) else { continue };
        let folder = p
            .parent()
            .and_then(|d| d.file_name())
            .and_then(|f| f.to_str())
            .unwrap_or("")
            .to_string();
        let label = replay_label(&rows, &id, &folder);
        let loops = rows.iter().any(|r| r.session == id);
        if let Ok(r) = read_session(&p, None, u64::MAX, u64::MAX, loops) {
            sessions.push((id, label, r));
        }
    }
    let mut events: Vec<i64> = rows.iter().map(|r| r.at).collect();
    for (_, _, r) in &sessions {
        events.extend(r.msgs.iter().map(|m| m.at));
        events.extend(r.spend.iter().map(|s| s.at));
    }
    let (Some(&first), Some(&last)) = (events.iter().min(), events.iter().max()) else {
        return vec!["loops replay: nothing in the window\n".to_string()];
    };
    let mut lines = Vec::new();
    let mut st = State::default();
    let mut t = first - first.rem_euclid(TICK);
    let end = last + judge::STOPPED + judge::QUIET + TICK;
    while t <= end {
        let window = t..t + TICK;
        let rs: Vec<Row> = rows
            .iter()
            .filter(|r| window.contains(&r.at))
            .cloned()
            .collect();
        let seen: Vec<Seen> = sessions
            .iter()
            .map(|(id, label, r)| {
                let msgs: Vec<Msg> = r
                    .msgs
                    .iter()
                    .filter(|m| window.contains(&m.at))
                    .copied()
                    .collect();
                let spend: Vec<Spend> = r
                    .spend
                    .iter()
                    .filter(|s| window.contains(&s.at))
                    .copied()
                    .collect();
                // every session is read whole in each window (a quiet one too): its silence is judged on that reading
                Seen {
                    id: id.clone(),
                    label: label.clone(),
                    ws: ws_of(&rows, id),
                    version: r.version.clone(),
                    covered_from: None,
                    first: false,
                    complete: true,
                    msgs,
                    spend,
                }
            })
            .collect();
        let now_t = t + TICK - 1;
        for f in judge::judge(now_t, &mut st, &rs, &seen, None) {
            lines.push(format!("{} {}\n", iso_utc(now_t), describe(&f)));
        }
        t += TICK;
    }
    lines
}

/// One replay line: what would have been said, and to whom.
fn describe(f: &Finding) -> String {
    let utc = |t: i64| iso_utc(t);
    match f {
        Finding::Told(t) => format!(
            "TELL to root ({}) [{}]: {}",
            t.ws,
            t.label,
            judge::tell_text(t, &utc)
        ),
        Finding::Taken(t) => format!(
            "TAKEN from root ({}) [{}]: {}",
            t.ws,
            t.label,
            judge::taken_text(t)
        ),
        Finding::Notice(n) => {
            let (title, happened) = judge::notice_text(n, &utc);
            format!(
                "NOTICE to owner ({}) [{}]: {title} - {happened}",
                n.ws, n.label
            )
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use judge::{Bound, Cmd, Kind, Lp, Notice, Why};
    use std::io::Write;

    const SENTINEL: &str = "SENTINEL-OWNER-TEXT-7f3a";
    const SID: &str = "01a134fd-e4ae-7487-9aaf-f08de53c3559";
    /// 2026-12-26T21:20:00Z
    const T0: i64 = 1_798_320_000;

    /// A scratch folder, removed when the test ends.
    struct Scratch(PathBuf);

    impl std::ops::Deref for Scratch {
        type Target = std::path::Path;

        fn deref(&self) -> &std::path::Path {
            self.0.as_path()
        }
    }

    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn scratch(name: &str) -> Scratch {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let d =
            std::env::temp_dir().join(format!("cel-loops-{name}-{nanos}-{}", std::process::id()));
        fs::create_dir_all(&d).expect("scratch dir");
        Scratch(d)
    }

    /// A typed message of a session file, at `at` (RFC 3339, UTC).
    fn user_line(at: &str, text: &str) -> String {
        format!(
            "{{\"type\":\"message\",\"timestamp\":\"{at}\",\"runtime\":{{\"version\":\"19.8.8\"}},\"message\":{{\"role\":\"user\",\"attribution\":\"user\",\"content\":\"{text}\"}}}}\n"
        )
    }

    /// An assistant turn with its cost, at `at`.
    fn turn_line(at: &str, usd: f64) -> String {
        format!(
            "{{\"type\":\"message\",\"timestamp\":\"{at}\",\"message\":{{\"role\":\"assistant\",\"usage\":{{\"cost\":{{\"total\":{usd}}}}}}}}}\n"
        )
    }

    #[test]
    fn the_roster_gives_the_omp_agents_and_their_session_files() {
        let roster = format!(
            "{{\"result\":{{\"agents\":[\
             {{\"name\":\"alpha-orch\",\"agent\":\"omp\",\"workspace\":\"/home/x/ws/sandbox\",\"agent_session\":{{\"value\":\"/home/x/.omp/agent/sessions/-ws-s/2026-12-27T02-25-16-814Z_{SID}.jsonl\"}}}},\
             {{\"name\":\"pi-one\",\"agent\":\"pi\",\"workspace\":\"/home/x/ws/sandbox\",\"agent_session\":{{\"value\":\"/x/y.jsonl\"}}}},\
             {{\"name\":\"beta-orch\",\"agent\":\"omp\",\"workspace\":\"/home/x/ws/plane\"}}\
             ]}}}}"
        );
        let live = live_from_roster(&roster).expect("an agent list");
        assert_eq!(live.len(), 1, "omp agents with a session file only");
        assert_eq!(live[0].name, "alpha-orch");
        assert_eq!(live[0].ws, "sandbox");
        assert_eq!(session_id(&live[0].session).as_deref(), Some(SID));
        assert_eq!(
            live_from_roster("{\"result\":{}}"),
            None,
            "no list is not an empty one"
        );
        assert_eq!(live_from_roster("not json"), None);
    }

    #[test]
    fn the_history_query_is_the_loop_prefix_by_index_and_only_loop_commands_come_back() {
        let dir = scratch("history");
        let db = dir.join("history.db");
        {
            let c = Connection::open(&db).expect("db");
            c.execute_batch(
                "CREATE TABLE history (id INTEGER PRIMARY KEY AUTOINCREMENT, prompt TEXT NOT NULL UNIQUE, \
                 created_at INTEGER NOT NULL, cwd TEXT, session_id TEXT, use_count INTEGER);",
            )
            .expect("schema");
            for (p, at, s, u) in [
                ("/loop", 100, "s1", 4),
                ("/loop 48 hours", 200, "s2", 1),
                ("/loop off", 300, "s2", 1),
                ("/loopy", 400, "s3", 1),
                ("/look at this", 500, "s3", 1),
                ("/loop\u{2014}x", 600, "s3", 1),
                ("say /loop", 700, "s3", 1),
            ] {
                c.execute(
                    "INSERT INTO history (prompt, created_at, cwd, session_id, use_count) VALUES (?1, ?2, '/w/x', ?3, ?4)",
                    rusqlite::params![p, at, s, u],
                )
                .expect("row");
            }
            let plan: Vec<String> = c
                .prepare(&format!("EXPLAIN QUERY PLAN {ROWS_SQL}"))
                .expect("plan")
                .query_map([], |r| r.get::<_, String>(3))
                .expect("rows")
                .filter_map(|r| r.ok())
                .collect();
            let joined = plan.join(" | ");
            assert!(joined.contains("INDEX"), "uses an index: {joined}");
            assert!(!joined.contains("SCAN"), "no table scan: {joined}");
        }
        let rows = read_rows(&db);
        let got: Vec<(i64, Cmd)> = rows.iter().map(|r| (r.id, r.cmd)).collect();
        assert_eq!(
            got,
            vec![
                (1, Cmd::Bare),
                (2, Cmd::Bounded(Bound::Secs(172_800))),
                (3, Cmd::Off),
            ],
            "only the lines that are loop commands: not /loopy, /look, a dash after /loop, or a sentence"
        );
        assert_eq!(rows[0].uses, 4);
        assert_eq!(rows[1].session, "s2");
        assert_eq!(rows[1].cwd, "/w/x");
    }

    #[test]
    fn a_read_reports_the_bytes_it_took_and_whether_it_reached_the_end() {
        let dir = scratch("took");
        let path = dir.join("s.jsonl");
        let line = "{\"type\":\"message\",\"timestamp\":\"2026-12-27T02:00:00.000Z\",\"message\":{\"role\":\"user\",\"attribution\":\"user\",\"content\":\"x\"}}\n";
        fs::write(&path, line.repeat(40)).expect("session");
        let whole = read_session(&path, None, u64::MAX, u64::MAX, false).expect("read");
        assert_eq!(whole.bytes, (line.len() * 40) as u64);
        assert!(whole.reached_end);
        let part = read_session(&path, None, u64::MAX, 500, false).expect("read");
        assert!(
            part.bytes <= 500 && !part.reached_end,
            "a read capped short says so: {}",
            part.bytes
        );
    }

    #[test]
    fn a_first_look_reads_only_its_bound_of_a_long_session() {
        let dir = scratch("first");
        let path = dir.join(format!("2026-12-27T02-00-00-000Z_{SID}.jsonl"));
        // about 10 MB of typed messages, each line near a kilobyte: a first look must stop at its bound
        let pad = "x".repeat(900);
        let mut text = String::new();
        for i in 0..10_000 {
            text.push_str(&user_line(
                &format!("2026-12-27T01:{:02}:{:02}.000Z", (i / 60) % 60, i % 60),
                &format!("{pad}{i}"),
            ));
        }
        fs::write(&path, &text).expect("write");
        let size = text.len() as u64;
        let r = read_session(&path, None, FIRST_LOOK, u64::MAX, false).expect("read");
        assert!(
            r.offset >= size - FIRST_LOOK,
            "starts within the bound: {} of {size}",
            r.offset
        );
        assert!(r.offset <= size);
        assert_eq!(
            text.as_bytes()[r.offset as usize - 1],
            b'\n',
            "the start is a line start"
        );
        assert!(
            r.msgs.len() > 3_500 && r.msgs.len() < 4_300,
            "about the bound's worth of lines, not the file's ten thousand: {}",
            r.msgs.len()
        );
        assert!(
            r.covered_from.is_some(),
            "a mid-file read says where its coverage begins"
        );
    }

    #[test]
    fn a_read_resumes_at_its_offset_and_holds_back_a_partial_line() {
        let dir = scratch("resume");
        let path = dir.join(format!("2026-12-27T02-00-00-000Z_{SID}.jsonl"));
        let mut text = user_line("2026-12-27T02:00:00.000Z", "one");
        text.push_str(&user_line("2026-12-27T02:00:05.000Z", "two"));
        fs::write(&path, &text).expect("write");
        let first = read_session(&path, None, FIRST_LOOK, u64::MAX, false).expect("read");
        assert_eq!(first.msgs.len(), 2);
        assert_eq!(first.offset, text.len() as u64);
        // a line still being written has no newline yet: it is not read, and the offset stays before it
        let partial = user_line("2026-12-27T02:00:09.000Z", "three");
        let (head, tail) = partial.split_at(partial.len() - 10);
        fs::write(&path, format!("{text}{head}")).expect("append");
        let second = read_session(
            &path,
            Some((&first.file, first.offset, false)),
            FIRST_LOOK,
            u64::MAX,
            false,
        )
        .expect("read");
        assert!(second.msgs.is_empty(), "the partial line is not read");
        assert_eq!(
            second.offset, first.offset,
            "the offset stays at the partial line"
        );
        fs::write(&path, format!("{text}{partial}")).expect("finish");
        let third = read_session(
            &path,
            Some((&second.file, second.offset, false)),
            FIRST_LOOK,
            u64::MAX,
            false,
        )
        .expect("read");
        assert_eq!(third.msgs.len(), 1, "read once it is whole");
        assert_eq!(third.msgs[0].key, key_of("three"));
        let _ = tail;
    }

    #[test]
    fn a_file_that_is_shorter_or_another_starts_over() {
        let dir = scratch("reset");
        let path = dir.join(format!("2026-12-27T02-00-00-000Z_{SID}.jsonl"));
        let text = user_line("2026-12-27T02:00:00.000Z", "a")
            + &user_line("2026-12-27T02:00:01.000Z", "b");
        fs::write(&path, &text).expect("write");
        let p = path.to_string_lossy().to_string();
        let short = read_session(
            &path,
            Some((p.as_str(), 10_000_000, false)),
            FIRST_LOOK,
            u64::MAX,
            false,
        )
        .expect("read");
        assert_eq!(
            short.msgs.len(),
            2,
            "an offset past the end starts over, from the whole short file"
        );
        let other = read_session(
            &path,
            Some(("/some/other.jsonl", 5, false)),
            FIRST_LOOK,
            u64::MAX,
            false,
        )
        .expect("read");
        assert_eq!(other.msgs.len(), 2, "another file starts over");
    }

    #[test]
    fn only_typed_messages_and_turn_costs_are_read_and_custom_messages_never_count() {
        let dir = scratch("kinds");
        let path = dir.join(format!("2026-12-27T02-00-00-000Z_{SID}.jsonl"));
        let mut text = String::new();
        for _ in 0..6 {
            // inbox and steward mail arrive as custom messages, and an agent's own lines are not the owner's
            text.push_str("{\"type\":\"custom_message\",\"timestamp\":\"2026-12-27T02:00:00.000Z\",\"customType\":\"cel-inbox\",\"content\":\"mail\"}\n");
            text.push_str("{\"type\":\"message\",\"timestamp\":\"2026-12-27T02:00:00.000Z\",\"message\":{\"role\":\"user\",\"attribution\":\"agent\",\"content\":\"nudge\"}}\n");
        }
        text.push_str(&user_line("2026-12-27T02:01:00.000Z", "typed"));
        text.push_str(&turn_line("2026-12-27T02:01:05.000Z", 0.42));
        fs::write(&path, &text).expect("write");
        let r = read_session(&path, None, FIRST_LOOK, u64::MAX, true).expect("read");
        assert_eq!(
            r.msgs.len(),
            1,
            "one typed message: custom messages and agent lines are no repeats"
        );
        assert_eq!(r.msgs[0].key, key_of("typed"));
        assert_eq!(r.spend.len(), 1);
        assert!((r.spend[0].usd - 0.42).abs() < 1e-9);
        assert_eq!(r.version, "19.8.8");
        let quiet = read_session(&path, None, FIRST_LOOK, u64::MAX, false).expect("read");
        assert!(
            quiet.spend.is_empty(),
            "no turn is parsed when the look does not need them"
        );
    }

    #[test]
    fn no_message_text_reaches_the_state_the_words_or_the_findings() {
        let dir = scratch("notext");
        let path = dir.join(format!("2026-12-27T02-00-00-000Z_{SID}.jsonl"));
        let mut text = String::new();
        for i in 1..=6 {
            text.push_str(&user_line(&format!("2026-12-26T21:20:0{i}.000Z"), SENTINEL));
        }
        fs::write(&path, &text).expect("write");
        let read = read_session(&path, None, FIRST_LOOK, u64::MAX, false).expect("read");
        let mut st = State::default();
        let seen = Seen {
            id: SID.into(),
            label: "alpha-orch".into(),
            ws: "sandbox".into(),
            version: read.version.clone(),
            covered_from: read.covered_from,
            first: false,
            complete: true,
            msgs: read.msgs.clone(),
            spend: vec![],
        };
        let row = Row {
            id: 1,
            at: T0,
            uses: 1,
            session: SID.into(),
            cwd: "/x/widget".into(),
            cmd: Cmd::Bare,
        };
        let findings = judge::judge(T0 + 600, &mut st, &[row], &[seen], Some(&[SID.to_string()]));
        assert!(
            !findings.is_empty(),
            "the repeats are told, so the words are real"
        );
        let mut said = st.to_json();
        for f in &findings {
            if let Finding::Told(t) = f {
                said.push_str(&judge::tell_text(t, &|x| x.to_string()));
            }
        }
        assert!(
            !said.contains(SENTINEL),
            "the message text is in no state or word"
        );
        assert!(
            !format!("{findings:?}").contains(SENTINEL),
            "nor in a finding"
        );
    }

    #[test]
    fn a_told_word_is_filed_once_and_taken_back_on_its_fingerprint() {
        cel_format::mailboxes::keep_files_for_tests();
        let dir = scratch("mail");
        fs::create_dir_all(dir.join("inbox")).expect("inbox");
        let inbox = Inbox::at(dir.join("inbox"));
        let told = Finding::Told(judge::Told {
            fp: judge::fp_of(SID),
            ws: "sandbox".into(),
            label: "alpha-orch".into(),
            version: "19.8.8".into(),
            what: judge::What::Burst { hits: 5 },
        });
        act(&inbox, &told);
        assert_eq!(
            inbox
                .open_fp_ids("sandbox", &judge::fp_of(SID), "steward", "root")
                .map(|v| v.len()),
            Some(1),
            "one open word to root"
        );
        let taken = Finding::Taken(judge::Taken {
            fp: judge::fp_of(SID),
            ws: "sandbox".into(),
            label: "alpha-orch".into(),
            why: Why::Quiet,
        });
        act(&inbox, &taken);
        assert_eq!(
            inbox
                .open_fp_ids("sandbox", &judge::fp_of(SID), "steward", "root")
                .map(|v| v.len()),
            Some(0),
            "taken back"
        );
    }

    #[test]
    fn the_owners_routine_notice_is_filed_as_kind_loop_in_the_workspace() {
        cel_format::mailboxes::keep_files_for_tests();
        let dir = scratch("notice");
        fs::create_dir_all(dir.join("inbox")).expect("inbox");
        let inbox = Inbox::at(dir.join("inbox"));
        let lp = Lp {
            kind: Kind::Wish,
            bound: Bound::Secs(86_400),
            row: 1,
            started: T0,
            runs: 20,
            last_run: T0 + 40_000,
            last_act: T0 + 40_000,
            cost: 3.0,
            end: Some(judge::End::Bare(T0 + 40_005)),
            said_start: true,
            said_end: false,
            told: false,
            history: false,
        };
        let n = Finding::Notice(Notice {
            start: false,
            sid: SID.into(),
            ws: "sandbox".into(),
            label: "gizmo-orch".into(),
            version: "19.8.8".into(),
            partial: false,
            lp,
        });
        act(&inbox, &n);
        let text =
            fs::read_to_string(dir.join("inbox/sandbox.jsonl")).expect("the owner's mailbox");
        assert!(
            text.contains("\"notice\":\"loop\""),
            "filed as a loop notice: {text}"
        );
        assert!(text.contains("gizmo-orch"), "names the agent: {text}");
        assert!(!text.contains(SENTINEL));
    }

    /// Every file and folder under `dir`, sorted: a replay must leave this list as it found it.
    fn tree(dir: &Path) -> Vec<PathBuf> {
        let mut out = Vec::new();
        let mut todo = vec![dir.to_path_buf()];
        while let Some(d) = todo.pop() {
            for e in fs::read_dir(&d).expect("a folder").flatten() {
                let p = e.path();
                if p.is_dir() {
                    todo.push(p.clone());
                }
                out.push(p);
            }
        }
        out.sort();
        out
    }

    #[test]
    fn a_resumed_read_claims_no_coverage_of_its_own() {
        let dir = scratch("resume-cover");
        let path = dir.join("s.jsonl");
        let line = user_line("2026-12-27T02:00:00.000Z", "x");
        fs::write(&path, line.repeat(40)).expect("session");
        let first = read_session(&path, None, 200, u64::MAX, false).expect("read");
        assert!(
            first.covered_from.is_some(),
            "a first look over the end of a long session is partial"
        );
        fs::write(&path, [line.repeat(40), line.clone()].concat()).expect("grow");
        let prior = (first.file.as_str(), first.offset, false);
        let resumed = read_session(&path, Some(prior), 200, u64::MAX, false).expect("read");
        assert_eq!(
            resumed.covered_from, None,
            "a resumed read claims no coverage of its own"
        );
    }

    #[test]
    fn a_session_that_writes_a_lot_does_not_starve_the_next_one() {
        let dir = scratch("starve");
        let big = dir.join(format!("2026-12-27T02-00-00-000Z_{SID}.jsonl"));
        let small = dir.join("2026-12-27T02-00-00-000Z_0f6a1c2e-3b4d-4e5f-8a9b-0c1d2e3f4a5b.jsonl");
        fs::write(&big, user_line("2026-12-27T02:00:00.000Z", "x").repeat(400)).expect("big");
        fs::write(&small, user_line("2026-12-27T02:00:00.000Z", "y")).expect("small");
        let live = [
            Live {
                name: "big-orch".into(),
                ws: "sandbox".into(),
                session: big,
            },
            Live {
                name: "small-orch".into(),
                ws: "sandbox".into(),
                session: small,
            },
        ];
        let mut st = State::default();
        // a budget far below the big session: the big one takes its share, and the small one is read in the same pass
        let (seen, _, _) = read_pass(&mut st, &live, 1_800_000_000, 2_000);
        let big_read = seen
            .iter()
            .find(|s| s.label == "big-orch")
            .expect("the big one is read");
        assert!(!big_read.complete, "the big one is cut short by its share");
        let small_read = seen.iter().find(|s| s.label == "small-orch");
        assert!(
            small_read.is_some_and(|s| s.complete),
            "the small one is read to its end in the same pass"
        );
    }

    #[test]
    fn a_line_longer_than_the_whole_budget_is_stepped_over_and_counted() {
        let dir = scratch("stepped");
        let path = dir.join(format!("2026-12-27T02-00-00-000Z_{SID}.jsonl"));
        fs::write(&path, format!("{}\n", "x".repeat(300))).expect("session");
        let live = [Live {
            name: "big-orch".into(),
            ws: "sandbox".into(),
            session: path,
        }];
        let mut st = State::default();
        // a budget of 200 bytes for one session, and a line of 300 bytes: the line is longer than the whole budget
        let (_, _, stepped) = read_pass(&mut st, &live, 1_800_000_000, 200);
        assert_eq!(
            stepped, 1,
            "the line longer than the whole budget is stepped over and counted"
        );
    }

    /// A session file's second name: its id is not SID.
    const OTHER_FILE: &str = "2026-12-27T02-00-00-000Z_0f6a1c2e-3b4d-4e5f-8a9b-0c1d2e3f4a5b.jsonl";

    fn live_of(name: &str, session: PathBuf) -> Live {
        Live {
            name: name.into(),
            ws: "sandbox".into(),
            session,
        }
    }

    #[test]
    fn a_loop_of_a_message_longer_than_a_share_is_counted_and_told_like_any_other() {
        let dir = scratch("picture");
        let looping = dir.join(format!("2026-12-27T02-00-00-000Z_{SID}.jsonl"));
        let other = dir.join(OTHER_FILE);
        // one message with a picture: a line of 299 bytes, typed three times. A share of 200 bytes cannot take a line;
        // the whole budget of 400 bytes can.
        let picture = user_line("2026-12-27T02:00:10.000Z", &"p".repeat(150));
        fs::write(&looping, picture.repeat(3)).expect("looping session");
        fs::write(&other, user_line("2026-12-27T02:00:00.000Z", "y")).expect("other session");
        let live = [live_of("loop-orch", looping), live_of("other-orch", other)];
        let rows = [Row {
            id: 1,
            at: T0,
            uses: 1,
            session: SID.into(),
            cwd: "/x/widget".into(),
            cmd: Cmd::Bare,
        }];
        let base = parse_iso("2026-12-27T02:00:00.000Z").expect("a time");
        let mut st = State::default();
        let mut found = Vec::new();
        for pass in 0..6 {
            let now = base + 100 + pass * 10;
            let (seen, ids, stepped) = read_pass(&mut st, &live, now, 400);
            assert_eq!(stepped, 0, "nothing is stepped over");
            found.extend(judge::judge(
                now,
                &mut st,
                &rows,
                &seen,
                Some(ids.as_slice()),
            ));
        }
        assert!(
            found
                .iter()
                .any(|f| matches!(f, Finding::Told(t) if t.fp == judge::fp_of(SID))),
            "the loop is told to core: {found:?}"
        );
    }

    #[test]
    fn a_line_past_its_share_waits_for_its_turn_and_is_read_with_the_whole_budget() {
        let dir = scratch("waits");
        let big = dir.join(format!("2026-12-27T02-00-00-000Z_{SID}.jsonl"));
        let small = dir.join(OTHER_FILE);
        fs::write(&big, format!("{}\n", "x".repeat(300))).expect("big");
        fs::write(&small, user_line("2026-12-27T02:00:00.000Z", "y")).expect("small");
        let live = [live_of("big-orch", big), live_of("small-orch", small)];
        let mut st = State::default();
        // a budget of 400 bytes for two sessions: a share of 200 cannot take the 300-byte line, the whole budget can
        let (seen, _, stepped) = read_pass(&mut st, &live, 1_800_000_000, 400);
        assert_eq!(stepped, 0, "nothing is stepped over");
        assert_eq!(
            st.sessions[SID].waiting,
            Some(Wait::Line),
            "the state says it waits"
        );
        assert_eq!(st.sessions[SID].offset, 0, "and it keeps its place");
        assert!(
            seen.iter().any(|s| s.label == "small-orch" && s.complete),
            "the other session has its share"
        );
        let (_, _, stepped) = read_pass(&mut st, &live, 1_800_000_300, 400);
        assert_eq!(stepped, 0);
        assert_eq!(st.sessions[SID].waiting, None, "read on its turn");
        assert_eq!(st.sessions[SID].offset, 301, "the whole line is taken");
    }

    #[test]
    fn a_line_longer_than_the_whole_budget_is_stepped_over_once_and_not_before_its_turn() {
        let dir = scratch("stepped-turn");
        let big = dir.join(format!("2026-12-27T02-00-00-000Z_{SID}.jsonl"));
        let small = dir.join(OTHER_FILE);
        fs::write(&big, format!("{}\n", "x".repeat(499))).expect("big");
        fs::write(&small, user_line("2026-12-27T02:00:00.000Z", "y")).expect("small");
        let live = [live_of("big-orch", big), live_of("small-orch", small)];
        let mut st = State::default();
        // a budget of 400 bytes for two sessions: the 500-byte line is longer than the whole budget
        let (_, _, stepped) = read_pass(&mut st, &live, 1_800_000_000, 400);
        assert_eq!(stepped, 0, "not stepped over before its turn");
        assert_eq!(st.sessions[SID].waiting, Some(Wait::Line));
        let (_, _, stepped) = read_pass(&mut st, &live, 1_800_000_300, 400);
        assert_eq!(stepped, 1, "stepped over on its turn, and counted");
        assert_eq!(st.sessions[SID].waiting, None);
        assert_eq!(
            st.sessions[SID].offset, 400,
            "the whole budget is stepped over"
        );
    }

    #[test]
    fn several_lines_past_their_share_take_their_turns_and_a_writer_is_read_in_every_pass() {
        let dir = scratch("turns");
        // the writer is first in the roster: a session that waits keeps its place even when it ties on its last read
        let writer =
            dir.join("2026-12-27T02-00-00-000Z_00000009-0000-4000-8000-000000000000.jsonl");
        let line = user_line("2026-12-27T02:00:00.000Z", "w");
        fs::write(&writer, &line).expect("writer");
        let mut live = vec![live_of("writer-orch", writer.clone())];
        let mut longs = Vec::new();
        for i in 1..=3u32 {
            let p = dir.join(format!(
                "2026-12-27T02-00-00-000Z_{i:08x}-0000-4000-8000-000000000000.jsonl"
            ));
            fs::write(&p, format!("{}\n", "x".repeat(350))).expect("long session");
            longs.push(format!("{i:08x}-0000-4000-8000-000000000000"));
            live.push(live_of(&format!("long{i}-orch"), p));
        }
        let mut st = State::default();
        for pass in 0..4i64 {
            // four sessions in a budget of 1000 bytes: a share of 250 cannot take a 281-byte line, the whole budget can
            let (seen, _, stepped) = read_pass(&mut st, &live, 1_800_000_000 + pass * 300, 1_000);
            assert_eq!(stepped, 0, "nothing is stepped over in pass {pass}");
            assert!(
                seen.iter().any(|s| s.label == "writer-orch" && s.complete),
                "the writer is read in pass {pass}"
            );
            // one turn a pass: the long line whose turn has come is read, and the rest keep their places
            for (k, id) in longs.iter().enumerate() {
                let want = if (k as i64) < pass { 351 } else { 0 };
                assert_eq!(st.sessions[id].offset, want, "pass {pass}: long line {k}");
            }
            let mut f = fs::OpenOptions::new()
                .append(true)
                .open(&writer)
                .expect("writer");
            f.write_all(line.as_bytes())
                .expect("a line for the next pass");
        }
    }

    #[test]
    fn a_last_line_without_its_newline_yet_is_neither_stepped_over_nor_held_on_its_turn() {
        let dir = scratch("unfinished");
        let big = dir.join(format!("2026-12-27T02-00-00-000Z_{SID}.jsonl"));
        let small = dir.join(OTHER_FILE);
        let line = format!("{}\n", "x".repeat(280));
        // the line is still being written: its newline is not there yet
        fs::write(&big, &line[..line.len() - 1]).expect("big, unfinished");
        fs::write(&small, user_line("2026-12-27T02:00:00.000Z", "y")).expect("small");
        let live = [
            live_of("big-orch", big.clone()),
            live_of("small-orch", small),
        ];
        let mut st = State::default();
        let (_, _, stepped) = read_pass(&mut st, &live, 1_800_000_000, 400);
        assert_eq!(stepped, 0);
        let (_, _, stepped) = read_pass(&mut st, &live, 1_800_000_300, 400);
        assert_eq!(stepped, 0, "on its turn it is not stepped over");
        assert_eq!(
            st.sessions[SID].waiting, None,
            "and not held: it is neither long nor finished"
        );
        assert_eq!(st.sessions[SID].offset, 0, "its offset stays before it");
        fs::write(&big, &line).expect("finished");
        for pass in 2..4 {
            read_pass(&mut st, &live, 1_800_000_000 + pass * 300, 400);
        }
        assert_eq!(
            st.sessions[SID].offset,
            line.len() as u64,
            "read once whole"
        );
    }

    #[test]
    fn a_first_look_that_starts_inside_a_long_line_waits_and_then_reads_past_it() {
        let dir = scratch("mid");
        let big = dir.join(format!("2026-12-27T02-00-00-000Z_{SID}.jsonl"));
        let small = dir.join(OTHER_FILE);
        let ordinary = user_line("2026-12-27T02:00:00.000Z", "ord");
        // about a megabyte of ordinary lines, a 4.5 MB picture line, then 200 KB of ordinary lines: the first look's window
        // (the last 4 MB) starts inside the picture
        let picture = user_line("2026-12-27T02:01:00.000Z", &"p".repeat(4_500_000));
        let mut text = ordinary.repeat(6_500);
        text.push_str(&picture);
        text.push_str(&ordinary.repeat(1_250));
        fs::write(&big, &text).expect("big");
        fs::write(&small, user_line("2026-12-27T02:00:00.000Z", "y")).expect("small");
        let live = [live_of("big-orch", big), live_of("small-orch", small)];
        let mut st = State::default();
        let (_, _, stepped) = read_pass(&mut st, &live, 1_800_000_000, 4_096);
        assert_eq!(stepped, 0);
        assert_eq!(
            st.sessions[SID].waiting,
            Some(Wait::Mid),
            "its window starts inside a line: it waits"
        );
        let (seen, _, stepped) = read_pass(&mut st, &live, 1_800_000_300, 8 << 20);
        assert_eq!(stepped, 0);
        let read = seen
            .iter()
            .find(|s| s.label == "big-orch")
            .expect("read on its turn");
        assert_eq!(
            read.msgs.len(),
            1_250,
            "the lines after the picture; the picture's partial line is dropped"
        );
        assert!(
            read.covered_from.is_some(),
            "a mid-file read says where its coverage begins"
        );
        assert_eq!(st.sessions[SID].waiting, None);
        assert_eq!(st.sessions[SID].offset, text.len() as u64);
    }

    #[test]
    fn a_waiting_session_whose_file_is_cut_short_starts_over_and_is_no_longer_waiting() {
        let dir = scratch("cut");
        let big = dir.join(format!("2026-12-27T02-00-00-000Z_{SID}.jsonl"));
        let other = dir.join(OTHER_FILE);
        let short = user_line("2026-12-27T02:00:00.000Z", "one");
        fs::write(&big, format!("{short}{}\n", "x".repeat(280))).expect("big");
        fs::write(&other, user_line("2026-12-27T02:00:00.000Z", "y")).expect("other");
        let live = [
            live_of("big-orch", big.clone()),
            live_of("other-orch", other),
        ];
        let mut st = State::default();
        read_pass(&mut st, &live, 1_800_000_000, 400);
        read_pass(&mut st, &live, 1_800_000_300, 400);
        assert_eq!(st.sessions[SID].waiting, Some(Wait::Line));
        assert_eq!(st.sessions[SID].offset, short.len() as u64);
        // the file is cut short, to less than the place it waits at
        fs::write(&big, "one\n").expect("cut short");
        let (_, _, stepped) = read_pass(&mut st, &live, 1_800_000_600, 400);
        assert_eq!(stepped, 0);
        assert_eq!(
            st.sessions[SID].waiting, None,
            "a file shorter than its place starts over"
        );
        assert_eq!(st.sessions[SID].offset, 4);
    }

    #[test]
    fn a_state_that_cannot_be_saved_sends_nothing() {
        let dir = scratch("unsaved");
        let blocker = dir.join("not-a-folder");
        fs::write(&blocker, "x").expect("a file in the way");
        let path = blocker.join("loops.json");
        let finding = Finding::Taken(judge::Taken {
            fp: "fp".into(),
            ws: "sandbox".into(),
            label: "alpha-orch".into(),
            why: Why::Quiet,
        });
        let mut st = State::default();
        let before = st.clone();
        let mut sent = 0;
        let saved = settle(&path, &mut st, &before, &[finding], &mut |_| {
            sent += 1;
            true
        });
        assert!(!saved, "the state could not be saved");
        assert_eq!(sent, 0, "so no word is sent");
    }

    /// `cel steward --step loops --replay-days <n>` over a made-up omp folder: a bare /loop, then the owner's message
    /// five times within ten minutes, so the rules say it is an accident and tell root. What the replay prints is the
    /// rules' words, with no message text, and the folder is left as it was: nothing is filed, sent or stamped.
    #[test]
    fn a_replay_over_a_made_up_history_says_what_the_rules_say_and_writes_nothing() {
        let dir = scratch("replay");
        let omp = dir.join("omp");
        let folder = omp.join("sessions/-home-x-ws-widget");
        fs::create_dir_all(&folder).expect("sessions");
        let now = epoch_secs();
        {
            let c = Connection::open(omp.join("history.db")).expect("db");
            c.execute_batch(
                "CREATE TABLE history (id INTEGER PRIMARY KEY AUTOINCREMENT, prompt TEXT NOT NULL UNIQUE, \
                 created_at INTEGER NOT NULL, cwd TEXT, session_id TEXT, use_count INTEGER);",
            )
            .expect("schema");
            c.execute(
                "INSERT INTO history (prompt, created_at, cwd, session_id, use_count) \
                 VALUES ('/loop', ?1, '/home/x/ws/widget', ?2, 1)",
                rusqlite::params![now - 900, SID],
            )
            .expect("row");
        }
        let mut text = String::new();
        for i in 0..5 {
            text.push_str(&user_line(&iso_utc(now - 600 + i * 60), SENTINEL));
        }
        fs::write(
            folder.join(format!("2026-12-28T00-00-00-000Z_{SID}.jsonl")),
            text,
        )
        .expect("session");
        let before = tree(&dir);
        let lines = replay_lines(&omp, 7, now);
        assert_eq!(
            tree(&dir),
            before,
            "the replay writes no file and no folder"
        );
        let said = lines.concat();
        assert!(
            said.contains("TELL to root (widget) [widget]"),
            "the accident is told to root: {said}"
        );
        assert!(
            !said.contains(SENTINEL),
            "no message text is printed: {said}"
        );
        assert!(
            replay_lines(&dir.join("nowhere"), 7, now)
                == vec!["loops replay: nothing in the window\n".to_string()],
            "a folder with no history says so, and reads nothing"
        );
    }
}
