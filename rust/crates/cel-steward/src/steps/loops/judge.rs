//! b290: the rules behind the steward's `loops` step, as pure functions.
//!
//! What goes in: a line of omp's prompt history that begins with /loop, read as its [`Cmd`] (never its text); the
//! messages the owner typed into each session since the last pass, as their times and a hash of their text; the cost of
//! each assistant turn; and what the roster says is live. What comes out: the [`Finding`]s (a word to core, its taking
//! back, a routine notice to the owner) and the next [`State`]. No clock and no file are read here: the time comes in
//! as `now`. A message is known in this module only by its key, so no state, finding or text built from it can hold
//! what it said.
//!
//! The rules. A /loop with no request after it (`/loop`, `/loop 48 hours`) turns a loop on and waits: the next message
//! the owner types is the one repeated. Once that message has gone out [`ACCIDENT_RUNS`] times, the loop is an accident
//! and core is told, once. A /loop with its request (`/loop 24 hours - <request>`) is the owner's wish: he gets one
//! routine notice when it starts and one when it ends, and no alarm. Any message that reaches one session
//! [`BURST_HITS`] times within [`REPEAT_WINDOW`] seconds, with no loop on to explain it, is told to core too. A word to
//! core is taken back when its repeats stop. A loop ends by a bare /loop (seen), by its limit, by its session going, or,
//! inferred from silence, by [`STOPPED`] (worded "has stopped", never "turned off").
//!
//! `/loop off` is not read as an end. On 19.8.8 it did not end a loop: the next message became the loop's prompt (the
//! owner's session: `/loop off`, then the word "off" repeated seven times). The installed 19.8.14 documents it as ending
//! a loop, and no changelog in the box says when that changed, so the look waits for what follows: a message keeps the
//! loop on, and [`QUIET`] with none ends it as inferred.
//!
//! The state file, `loops.json` beside the steward's own, is written from [`State::to_json`] and read by the dashboard's
//! Agents page. Its shape is fixed by the functions here: `rows` (history row id to `[created_at, use_count]`) and
//! `sessions` (session id to its entry), which holds the loop (`lp`), any open word to core (`alarm`) and the reader's
//! place in the session file (`file`, `offset`, and `waiting` while its next line is held for its turn).

use cel_format::json::Value;
use std::collections::BTreeMap;

/// A loop whose message has gone out this many times is an accident, and core is told.
pub const ACCIDENT_RUNS: u32 = 3;
/// A message that reaches one session this many times within [`REPEAT_WINDOW`] with no loop to explain it is a burst.
/// Four in ten minutes is an owner asking twice, and is not reported.
pub const BURST_HITS: usize = 5;
/// The window of [`BURST_HITS`], in seconds.
pub const REPEAT_WINDOW: i64 = 600;
/// No message and no turn for this long: the repeats have stopped (a word to core is taken back), and after a `/loop off`
/// that no message followed, the loop has stopped.
pub const QUIET: i64 = 900;
/// No message and no turn for this long, on an unbounded loop that has sent its message: it has stopped, inferred from
/// silence. A silent loop is paused or waiting, not stopped, so a loop that is waiting for its message, or bounded, is
/// never ended by silence: its bound, or a bare /loop, ends it.
pub const STOPPED: i64 = 43_200;
/// A turn that follows a send of the loop's message is the loop's cost, for this long after the send. A turn after a
/// loop has gone quiet is not counted: the agent's own work is not the loop's.
pub const TURN: i64 = 3_600;
/// The ten minutes in which a word to core or a notice is news: a loop or a burst is reported only while its last repeat is
/// this recent, so a first look never reports what is already over.
pub const RECENT: i64 = 600;
/// The most hits kept per message key: a burst's count is never more than this.
const HITS_KEPT: usize = 16;
/// A session no look has seen for this long, that is off the roster and has no open loop or word, is forgotten.
const SESSION_KEPT: i64 = 3 * 86_400;

/// How a loop is bounded, as its /loop line says.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Bound {
    Open,
    /// Seconds from the loop's start.
    Secs(i64),
    /// Its message is sent this many times.
    Runs(u32),
}

/// What a line of the prompt history that begins with /loop does.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Cmd {
    /// `/loop` alone: on and waiting for the next message; on an active loop it ends the loop.
    Bare,
    /// `/loop off`.
    Off,
    /// `/loop <bound>`: on and waiting, with no request after it.
    Bounded(Bound),
    /// `/loop [<bound> -] <request>`: on, sending its request at once.
    Request(Bound),
    /// `/loop --while ...` or `--until ...`: the gate is not read here, so the request is not known.
    Gated,
}

/// Reads a prompt-history line as a loop command. None when it is not one (a word that only starts with `/loop`, or
/// no `/loop` at all). The line's text is read here and nowhere else.
pub fn parse_cmd(text: &str) -> Option<Cmd> {
    let rest = text.trim().strip_prefix("/loop")?;
    if !(rest.is_empty() || rest.starts_with(char::is_whitespace)) {
        return None;
    }
    let rest = rest.trim();
    if rest.is_empty() {
        return Some(Cmd::Bare);
    }
    if rest == "off" {
        return Some(Cmd::Off);
    }
    if rest.starts_with("--while") || rest.starts_with("--until") {
        return Some(Cmd::Gated);
    }
    let (bound, after) = take_bound(rest);
    if bound == Bound::Open {
        return Some(Cmd::Request(Bound::Open));
    }
    let request = after.trim().strip_prefix('-').unwrap_or(after).trim();
    Some(if request.is_empty() {
        Cmd::Bounded(bound)
    } else {
        Cmd::Request(bound)
    })
}

/// A leading `<n> <unit>` bound and the text after it. Open (the text unchanged) when there is none.
fn take_bound(s: &str) -> (Bound, &str) {
    let digits = s.bytes().take_while(u8::is_ascii_digit).count();
    if digits == 0 || digits > 6 {
        return (Bound::Open, s);
    }
    let n: i64 = s[..digits].parse().unwrap_or(0);
    if n == 0 {
        return (Bound::Open, s);
    }
    let tail = s[digits..].trim_start();
    let word = tail.bytes().take_while(u8::is_ascii_alphabetic).count();
    let bound = match &tail[..word] {
        "m" | "min" | "mins" | "minute" | "minutes" => Bound::Secs(n * 60),
        "h" | "hr" | "hrs" | "hour" | "hours" => Bound::Secs(n * 3_600),
        "d" | "day" | "days" => Bound::Secs(n * 86_400),
        "time" | "times" | "run" | "runs" => Bound::Runs(n as u32),
        _ => return (Bound::Open, s),
    };
    (bound, &tail[word..])
}

/// A line of the prompt history that begins with /loop, as the reader keeps it: no text.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Row {
    pub id: i64,
    /// `created_at`: the last time this text was typed.
    pub at: i64,
    pub uses: i64,
    /// The session it was last typed in (the session id, a UUID).
    pub session: String,
    /// The folder it was last typed in (only the replay reads it, to name a session).
    pub cwd: String,
    pub cmd: Cmd,
}

/// A message the owner typed into a session: when, and a hash of its text.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Msg {
    pub at: i64,
    pub key: u64,
}

/// What one assistant turn cost, in USD at list price.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Spend {
    pub at: i64,
    pub usd: f64,
}

/// One session as this pass read it: what it is, and what was typed and spent in it since the last pass.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Seen {
    pub id: String,
    /// The agent's name; the replay's folder name when it has none.
    pub label: String,
    /// The workspace whose mailbox a word to core goes to.
    pub ws: String,
    /// The omp version the session records ("" when it records none).
    pub version: String,
    /// When this pass's read started mid-file: the time of its first complete line, else None.
    pub covered_from: Option<i64>,
    /// The state held nothing for this session before this pass: its first look.
    pub first: bool,
    /// Read to the end of the file this pass. A read the byte budget cut short is not: a session not read to its end is
    /// judged by no silence (see [`judge`]).
    pub complete: bool,
    pub msgs: Vec<Msg>,
    pub spend: Vec<Spend>,
}

/// What kind of loop it is, from its /loop line.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    /// No request after the /loop: a message typed later is what repeats.
    Accident,
    /// Turned on with its request: the owner's wish.
    Wish,
    /// Gated by --while or --until: the request is not known, so it is neither told nor alarmed.
    Gated,
}

/// How a loop ended. `Bare`, `Bound` and `Gone` are seen; `Off` and `Quiet` are inferred, and worded "has stopped".
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum End {
    /// A bare /loop typed in its session, at this time.
    Bare(i64),
    /// Its limit was reached (the time the limit fell due, or the last run for a run count).
    Bound(i64),
    /// Its session went (not on the roster any more), at this time.
    Gone(i64),
    /// No message and no turn for [`STOPPED`]: from this time (its last activity).
    Quiet(i64),
    /// A `/loop off` at this time, and no message after it for [`QUIET`].
    Off(i64),
}

/// A loop in one session: from its /loop line to its end.
#[derive(Clone, Debug, PartialEq)]
pub struct Lp {
    /// Its word to core has been raised: a loop is told once, however often it stops and starts again.
    pub told: bool,
    pub kind: Kind,
    pub bound: Bound,
    /// The history row it was typed in.
    pub row: i64,
    pub started: i64,
    /// Sends of its message since it started.
    pub runs: u32,
    pub last_run: i64,
    /// The last message or turn in its session while it was on.
    pub last_act: i64,
    /// USD of the turns that followed one of its sends (see [`TURN`]).
    pub cost: f64,
    pub end: Option<End>,
    pub said_start: bool,
    pub said_end: bool,
    /// Met as history of its session's first look: its row was read while that look was open. A loop met so is no news,
    /// so when a newer loop replaces it its end is not held (see [`apply_row`]). Kept in the state; an older state reads
    /// it from its session's `open_first`.
    pub history: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AlarmKind {
    Loop,
    Burst,
}

/// A word to core that is open for a session: taken back when its repeats stop.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Alarm {
    pub kind: AlarmKind,
    pub raised: i64,
    pub last_hit: i64,
}

/// Why a session's read waits: its next line runs past its share of a pass, and the read resumes on the session's turn
/// with the whole budget. `Line`: the read starts at a line. `Mid`: it starts inside a line (a first look's window), and
/// that first partial line is dropped on the turn.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Wait {
    Line,
    Mid,
}

/// One session's state.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Sess {
    pub label: String,
    pub ws: String,
    pub version: String,
    /// On the roster this pass (true for every session of a replay).
    pub live: bool,
    /// Its first look is open until a pass reads its file to the end (see [`judge`]): a loop is decided only then.
    pub open_first: bool,
    /// The last time it was live or had an event.
    pub last: i64,
    /// When the reader's first read of it started mid-file.
    pub covered_from: Option<i64>,
    /// The key of the message its loop sends, once the first one has gone out (kept after the loop ends, so a silent
    /// stop that is repeated resumes).
    pub prompt: Option<u64>,
    /// A `/loop off` on an active loop, awaiting the next message.
    pub off: Option<i64>,
    /// Per message key, the times it was typed within [`REPEAT_WINDOW`].
    pub hits: BTreeMap<u64, Vec<i64>>,
    /// The last unexplained burst hit, and how many hits it had then.
    pub burst: Option<i64>,
    pub burst_n: usize,
    pub lp: Option<Lp>,
    /// An ended loop whose end is not said yet, held while a newer loop replaces it (see [`apply_row`]).
    pub prev: Option<Lp>,
    pub alarm: Option<Alarm>,
    /// The session file the reader last read, and the byte it read to.
    pub file: String,
    pub offset: u64,
    /// When the reader last read it (0: never). The reader serves the sessions read longest ago first.
    pub read_at: i64,
    /// Off the roster on the last pass as well as this one: a session missing on one pass only is not gone.
    pub missing: bool,
    /// Set while its next line runs past its share of a pass: the session keeps its place (its offset stays before the
    /// line), and has the whole budget on its turn (see `loops::read_pass`). Nothing is stepped over while it is set.
    pub waiting: Option<Wait>,
}

/// What the look knows so far, kept between passes.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct State {
    /// History row id to `(created_at, use_count)` as last applied.
    pub rows: BTreeMap<i64, (i64, i64)>,
    pub sessions: BTreeMap<String, Sess>,
}

/// What a told word is about.
#[derive(Clone, Debug, PartialEq)]
pub enum What {
    Loop {
        started: i64,
        runs: u32,
        cost: f64,
        /// The look began reading this session after the loop started: the cost is from that point.
        partial: bool,
    },
    Burst {
        hits: usize,
    },
}

/// A word to core, under the fingerprint `fp`.
#[derive(Clone, Debug, PartialEq)]
pub struct Told {
    pub fp: String,
    pub ws: String,
    pub label: String,
    pub version: String,
    pub what: What,
}

/// Why a word to core is taken back.
#[derive(Clone, Debug, PartialEq)]
pub enum Why {
    Ended(End),
    /// No message for [`QUIET`].
    Quiet,
    /// The session is no longer live.
    Gone,
}

/// A word to core that no longer holds.
#[derive(Clone, Debug, PartialEq)]
pub struct Taken {
    pub fp: String,
    pub ws: String,
    pub label: String,
    pub why: Why,
}

/// A routine notice to the owner about a loop with its request (or a gated one): it starts, or it ends.
#[derive(Clone, Debug, PartialEq)]
pub struct Notice {
    pub start: bool,
    pub sid: String,
    pub ws: String,
    pub label: String,
    pub version: String,
    pub partial: bool,
    pub lp: Lp,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Finding {
    Told(Told),
    Taken(Taken),
    Notice(Notice),
}

/// The session a finding is about.
pub fn session_of(f: &Finding) -> &str {
    match f {
        Finding::Told(t) => sid_of(&t.fp),
        Finding::Taken(t) => sid_of(&t.fp),
        Finding::Notice(n) => &n.sid,
    }
}

/// A finding whose send was refused: the flags it set go back to what `before` held, so the next pass decides it again.
/// A refused word's alarm and loop word come back. A refused notice leaves the alarm alone, so a word sent earlier in the
/// pass stays open. The counts, the rows and the reader's place stay as read. A loop
/// is matched by its start, not its row: the same text typed again keeps its row. The end of a loop that is no longer the
/// session's current one goes back to `prev`. False when it cannot go back, because a newer loop's end holds that slot:
/// the end is lost, and the caller counts it.
pub fn unsend(st: &mut State, before: &State, f: &Finding) -> bool {
    let sid = session_of(f);
    let Some(e) = st.sessions.get_mut(sid) else {
        return true;
    };
    let was = before.sessions.get(sid);
    // a word refused goes back to the alarm it had before; a notice does not touch the alarm, so a word sent earlier in
    // the same pass stays open
    if !matches!(f, Finding::Notice(_)) {
        e.alarm = was.and_then(|w| w.alarm);
    }
    if let Finding::Notice(n) = f {
        if !n.start && e.lp.as_ref().is_none_or(|l| l.started != n.lp.started) {
            if e.prev.is_some() {
                return false;
            }
            let mut back = n.lp.clone();
            back.said_end = false;
            e.prev = Some(back);
            return true;
        }
    }
    let Some(l) = e.lp.as_mut() else {
        return true;
    };
    let w = was
        .and_then(|w| w.lp.as_ref())
        .filter(|w| w.started == l.started);
    match f {
        Finding::Told(_) => l.told = w.is_some_and(|w| w.told),
        Finding::Notice(n) if n.start => l.said_start = w.is_some_and(|w| w.said_start),
        Finding::Notice(_) => l.said_end = w.is_some_and(|w| w.said_end),
        Finding::Taken(_) => {}
    }
    true
}

/// The fingerprint a session's word to core is filed under.
pub fn fp_of(session: &str) -> String {
    format!("loop-{session}")
}

enum Ev {
    Row(i64, Cmd),
    Msg(u64),
    Spend(f64),
    /// The prompt for a loop that began before the window it was first read from (see [`judge`]).
    Hint(u64),
}

struct Timed {
    at: i64,
    sid: String,
    ev: Ev,
}

/// The session's entry, made if new: live when there is no roster (a replay), else when the roster has it.
fn session<'a>(st: &'a mut State, sid: &str, live: Option<&[String]>) -> &'a mut Sess {
    let is_live = live.is_none_or(|ids| ids.iter().any(|x| x == sid));
    st.sessions.entry(sid.to_string()).or_insert_with(|| Sess {
        live: is_live,
        // a session the rows made before any read: its first look is still to come
        open_first: true,
        ..Sess::default()
    })
}

/// One pass of the look. `rows` are the history's /loop lines (each applied once, by its time and use count), `seen`
/// the messages and turns read since the last pass, and `live` the session ids on the roster (None for a replay, where
/// every session counts as live). Findings come out in session order.
pub fn judge(
    now: i64,
    st: &mut State,
    rows: &[Row],
    seen: &[Seen],
    live: Option<&[String]>,
) -> Vec<Finding> {
    if let Some(ids) = live {
        for (id, s) in st.sessions.iter_mut() {
            s.live = ids.iter().any(|x| x == id);
        }
    }
    for s in seen {
        let e = session(st, &s.id, live);
        e.live = true;
        e.last = e.last.max(now);
        if !s.label.is_empty() {
            e.label = s.label.clone();
        }
        if !s.ws.is_empty() {
            e.ws = s.ws.clone();
        }
        if !s.version.is_empty() {
            e.version = s.version.clone();
        }
        if s.covered_from.is_some() {
            e.covered_from = s.covered_from;
        }
        // the first look is open until the pass that reads its session to the end: that pass closes it
        e.open_first = s.first && !s.complete;
    }
    let mut evs: Vec<Timed> = Vec::new();
    for r in rows {
        if r.at > now || st.rows.get(&r.id) == Some(&(r.at, r.uses)) {
            continue;
        }
        st.rows.insert(r.id, (r.at, r.uses));
        evs.push(Timed {
            at: r.at,
            sid: r.session.clone(),
            ev: Ev::Row(r.id, r.cmd),
        });
    }
    for s in seen {
        // read once and never read again: a message or turn is kept whatever its time, so clock skew drops none
        for m in &s.msgs {
            evs.push(Timed {
                at: m.at,
                sid: s.id.clone(),
                ev: Ev::Msg(m.key),
            });
        }
        // a session first read from a window that begins after its loop did: the window's first message is not
        // necessarily the loop's prompt, so the message the window repeats most is taken as it, before its messages
        if let Some(c) = s.covered_from.filter(|_| s.first) {
            let begun_before = rows.iter().any(|r| r.session == s.id && r.at < c);
            if let (true, Some(k)) = (begun_before, most_repeated(&s.msgs)) {
                evs.push(Timed {
                    at: c - 1,
                    sid: s.id.clone(),
                    ev: Ev::Hint(k),
                });
            }
        }
        for p in &s.spend {
            evs.push(Timed {
                at: p.at,
                sid: s.id.clone(),
                ev: Ev::Spend(p.usd),
            });
        }
    }
    // at the same second a /loop comes before the message it sends, and a message before the turn it prompted: the
    // order they were pushed in (rows, then messages, then turns), which a stable sort keeps
    evs.sort_by_key(|t| t.at);
    // the sessions whose first look is read this pass: a loop a row starts in one of them is history of that look
    let firsts: Vec<&str> = seen
        .iter()
        .filter(|s| s.first)
        .map(|s| s.id.as_str())
        .collect();
    // the ends that a third loop in a pass must say first (see apply_row), before the notices of this pass
    let mut early: Vec<Finding> = Vec::new();
    for t in evs {
        let e = session(st, &t.sid, live);
        match t.ev {
            Ev::Row(id, cmd) => {
                let first = firsts.contains(&t.sid.as_str());
                apply_row(e, &t.sid, t.at, id, cmd, first, &mut early)
            }
            Ev::Msg(key) => apply_msg(e, t.at, key),
            Ev::Hint(key) => apply_hint(e, key),
            Ev::Spend(usd) => apply_spend(e, t.at, usd),
        }
    }
    let mut out = early;
    let complete: Vec<&str> = seen
        .iter()
        .filter(|s| s.complete)
        .map(|s| s.id.as_str())
        .collect();
    for (sid, e) in st.sessions.iter_mut() {
        let first = firsts.contains(&sid.as_str());
        // a session not read to its end this pass is judged by no silence: its last read is old, and what is not read
        // yet may be the message that answers the silence
        let quiet_ok = complete.contains(&sid.as_str());
        // gone only when it was off the roster on the pass before as well: one pass without it says nothing. A pass with no
        // roster (live None) says nothing about who is live, so it neither counts a miss nor judges one
        let gone = live.is_some() && !e.live && e.missing;
        if live.is_some() {
            e.missing = !e.live;
        }
        end_checks(now, e, quiet_ok, gone);
        alarm_checks(now, sid, e, quiet_ok, gone, &mut out);
        notice_checks(now, sid, e, first, quiet_ok, &mut out);
        e.hits.retain(|_, v| {
            v.retain(|t| now - *t <= REPEAT_WINDOW);
            !v.is_empty()
        });
    }
    // History rows are kept for good: a row is applied once for each time it is typed, and pruning one would have it
    // applied again on every pass (a /loop typed a month ago would end a live loop or repeat its notices).
    // end_checks and alarm_checks have ended every open loop and taken back every word of a session off the roster, so
    // a session kept is one on the roster, or one with activity within SESSION_KEPT.
    st.sessions
        .retain(|_, e| e.live || now - e.last <= SESSION_KEPT);
    out
}

/// The message that a window repeats most, when one is repeated at least twice.
fn most_repeated(msgs: &[Msg]) -> Option<u64> {
    let mut n: BTreeMap<u64, usize> = BTreeMap::new();
    for m in msgs {
        *n.entry(m.key).or_default() += 1;
    }
    n.into_iter()
        .filter(|(_, c)| *c >= 2)
        .max_by_key(|(_, c)| *c)
        .map(|(k, _)| k)
}

/// A loop that began before its session's first window has no prompt yet: the message the window repeats is it.
fn apply_hint(e: &mut Sess, key: u64) {
    if let Some(l) = e.lp.as_ref() {
        if l.end.is_none() && l.runs == 0 && e.prompt.is_none() {
            e.prompt = Some(key);
        }
    }
}

fn apply_row(
    e: &mut Sess,
    sid: &str,
    at: i64,
    row: i64,
    cmd: Cmd,
    first: bool,
    early: &mut Vec<Finding>,
) {
    let active = e.lp.as_ref().is_some_and(|l| l.end.is_none());
    match cmd {
        Cmd::Off => {
            if active {
                e.off = Some(at);
                e.prompt = None;
            }
        }
        Cmd::Bare if active => {
            if let Some(l) = e.lp.as_mut() {
                l.end = Some(End::Bare(at));
            }
            e.off = None;
        }
        other => {
            let (kind, bound) = match other {
                Cmd::Bare => (Kind::Accident, Bound::Open),
                Cmd::Bounded(b) => (Kind::Accident, b),
                Cmd::Request(b) => (Kind::Wish, b),
                _ => (Kind::Gated, Bound::Open),
            };
            if active {
                // on an active loop the new /loop replaces what it sends; the loop goes on with it
                if let Some(l) = e.lp.as_mut() {
                    l.kind = kind;
                    l.bound = bound;
                    l.last_act = at;
                }
            } else {
                // The loop it replaces has ended. Its end is not said yet: that end is held in `prev` until notice_checks
                // says it, so the owner hears the loops in the order they ended. A third loop in the same pass finds `prev`
                // held already: that older end is said now, into this pass's findings and before the newer loop's start, so
                // it is never dropped. Its start may not have been said (refused, or not yet in this pass): its end is still
                // told, with its runs and cost. A loop met as history of a first look is no news, and nothing is said of a
                // session with no name (see notice_checks): neither has its end held.
                if let Some(old) = e.lp.take() {
                    if old.kind != Kind::Accident
                        && old.end.is_some()
                        && (old.said_start || (!old.history && !e.label.is_empty()))
                        && !old.said_end
                    {
                        if let Some(held) = e.prev.replace(old) {
                            early.push(ended_notice(sid, e, held));
                        }
                    }
                }
                e.lp = Some(Lp {
                    kind,
                    bound,
                    row,
                    started: at,
                    runs: 0,
                    last_run: at,
                    last_act: at,
                    cost: 0.0,
                    end: None,
                    said_start: false,
                    said_end: false,
                    told: false,
                    history: e.open_first || first,
                });
            }
            e.prompt = None;
            e.off = None;
        }
    }
}

fn apply_msg(e: &mut Sess, at: i64, key: u64) {
    let hits = e.hits.entry(key).or_default();
    hits.push(at);
    hits.retain(|t| at - *t <= REPEAT_WINDOW);
    if hits.len() > HITS_KEPT {
        let drop = hits.len() - HITS_KEPT;
        hits.drain(..drop);
    }
    let n = hits.len();
    let mut explained = false;
    if let Some(l) = e.lp.as_mut() {
        match l.end {
            None => {
                l.last_act = at;
                if e.prompt.is_none() {
                    // the next message is the one the loop sends
                    e.prompt = Some(key);
                    e.off = None;
                }
                if e.prompt == Some(key) {
                    l.runs += 1;
                    l.last_run = at;
                    explained = true;
                }
            }
            // its own message again after a silent stop: the loop is on again
            Some(End::Quiet(_)) if e.prompt == Some(key) => {
                l.end = None;
                l.runs += 1;
                l.last_run = at;
                l.last_act = at;
                explained = true;
            }
            Some(_) => {
                // a message after a loop ended is no loop's, but it still counts as a hit below
                if e.prompt == Some(key) {
                    l.last_act = at;
                }
            }
        }
    }
    if !explained && n >= BURST_HITS {
        e.burst = Some(at);
        e.burst_n = n;
    }
}

fn apply_spend(e: &mut Sess, at: i64, usd: f64) {
    if let Some(l) = e.lp.as_mut() {
        if l.end.is_none() && l.runs > 0 && at <= l.last_run + TURN {
            l.cost += usd;
        }
    }
}

/// When a loop ends: its session went; its bound fell due; a `/loop off` was not followed by a message; or it has been
/// silent for [`STOPPED`].
fn end_checks(now: i64, e: &mut Sess, quiet_ok: bool, gone: bool) {
    let last = e.last;
    let off = e.off;
    let sending = e.prompt.is_some();
    let Some(l) = e.lp.as_mut() else { return };
    if l.end.is_some() {
        return;
    }
    if gone {
        l.end = Some(End::Gone(last));
        return;
    }
    match l.bound {
        Bound::Secs(s) if now >= l.started + s => l.end = Some(End::Bound(l.started + s)),
        Bound::Runs(n) if l.runs >= n => l.end = Some(End::Bound(l.last_run)),
        _ => {
            if let Some(at) = off {
                if quiet_ok && now - at >= QUIET {
                    l.end = Some(End::Off(at));
                }
            } else if quiet_ok && sending && l.bound == Bound::Open && now - l.last_act >= STOPPED {
                l.end = Some(End::Quiet(l.last_act));
            }
        }
    }
}

fn told_loop(sid: &str, e: &Sess, l: &Lp) -> Finding {
    Finding::Told(Told {
        fp: fp_of(sid),
        ws: e.ws.clone(),
        label: e.label.clone(),
        version: e.version.clone(),
        what: What::Loop {
            started: l.started,
            runs: l.runs,
            cost: l.cost,
            partial: e.covered_from.is_some_and(|c| l.started < c),
        },
    })
}

/// The word to core: one per loop (or burst), taken back when its repeats stop. A loop that begins while a burst's word
/// is open takes it over under the same fingerprint, so core has one item for the session.
fn alarm_checks(
    now: i64,
    sid: &str,
    e: &mut Sess,
    quiet_ok: bool,
    gone: bool,
    out: &mut Vec<Finding>,
) {
    let wants = e.lp.as_ref().is_some_and(|l| {
        l.kind == Kind::Accident
            && l.end.is_none()
            && l.runs >= ACCIDENT_RUNS
            && now - l.last_run <= RECENT
    });
    match e.alarm {
        Some(a) if a.kind == AlarmKind::Loop => {
            let why = if gone {
                Some(Why::Gone)
            } else {
                match e.lp.as_ref() {
                    Some(l) if l.end.is_some() => l.end.map(Why::Ended),
                    Some(l) if quiet_ok && now - l.last_act >= QUIET => Some(Why::Quiet),
                    _ => None,
                }
            };
            if let Some(why) = why {
                out.push(Finding::Taken(Taken {
                    fp: fp_of(sid),
                    ws: e.ws.clone(),
                    label: e.label.clone(),
                    why,
                }));
                e.alarm = None;
            }
        }
        Some(a) => {
            let last = e.burst.unwrap_or(a.last_hit).max(a.last_hit);
            if gone || (quiet_ok && now - last >= QUIET) {
                let why = if gone { Why::Gone } else { Why::Quiet };
                out.push(Finding::Taken(Taken {
                    fp: fp_of(sid),
                    ws: e.ws.clone(),
                    label: e.label.clone(),
                    why,
                }));
                e.alarm = None;
                e.burst = None;
            } else {
                e.alarm = Some(Alarm {
                    last_hit: last,
                    ..a
                });
            }
        }
        None => {}
    }
    let open = e.alarm.is_some_and(|a| a.kind == AlarmKind::Loop);
    let told = e.lp.as_ref().is_some_and(|l| l.told);
    if wants && !open && !told {
        if let Some(l) = e.lp.clone() {
            out.push(told_loop(sid, e, &l));
            e.alarm = Some(Alarm {
                kind: AlarmKind::Loop,
                raised: now,
                last_hit: l.last_act,
            });
            if let Some(lp) = e.lp.as_mut() {
                lp.told = true;
            }
        }
    } else if e.alarm.is_none() {
        if let Some(at) = e.burst.filter(|at| now - at <= RECENT) {
            out.push(Finding::Told(Told {
                fp: fp_of(sid),
                ws: e.ws.clone(),
                label: e.label.clone(),
                version: e.version.clone(),
                what: What::Burst { hits: e.burst_n },
            }));
            e.alarm = Some(Alarm {
                kind: AlarmKind::Burst,
                raised: now,
                last_hit: at,
            });
        }
    }
}

/// The owner's end notice for a loop that is no longer the session's current one: its own runs and cost.
fn ended_notice(sid: &str, e: &Sess, mut l: Lp) -> Finding {
    l.said_end = true;
    Finding::Notice(Notice {
        start: false,
        sid: sid.to_string(),
        ws: e.ws.clone(),
        label: e.label.clone(),
        version: e.version.clone(),
        partial: e.covered_from.is_some_and(|c| l.started < c),
        lp: l,
    })
}

/// The owner hears of a loop with its request (or a gated one) once when it starts and once when it ends.
fn notice_checks(
    now: i64,
    sid: &str,
    e: &mut Sess,
    first: bool,
    complete: bool,
    out: &mut Vec<Finding>,
) {
    let (ws, label, version, partial) = (
        e.ws.clone(),
        e.label.clone(),
        e.version.clone(),
        e.covered_from.is_some(),
    );
    // a loop of a session no look has read has no agent to name: nothing is said of it
    if e.label.is_empty() {
        return;
    }
    if e.open_first && !complete {
        return;
    }
    // the held end of a loop that a newer one replaced, said before the newer one's start (see apply_row)
    if let Some(p) = e.prev.take() {
        out.push(ended_notice(sid, e, p));
    }
    let Some(l) = e.lp.as_mut() else { return };
    if l.kind == Kind::Accident {
        return;
    }
    // A first look is decided only once its session has been read to its end: an early pass has not reached the sends
    // yet, so nothing is said of the loop until the pass that reads the end. A loop over by then is no news: neither its
    // start nor its end is said. A loop still on whose last send is older than RECENT gets no start, and its end is said.
    // (The history keeps one row per text, so a bare /loop typed later in another session can hide this loop's end; a
    // start is then not said.)
    if first && l.end.is_some() {
        l.said_start = true;
        l.said_end = true;
    } else if first && now - l.last_run > RECENT {
        l.said_start = true;
    }
    if !l.said_start {
        l.said_start = true;
        out.push(Finding::Notice(Notice {
            start: true,
            sid: sid.to_string(),
            ws: ws.clone(),
            label: label.clone(),
            version: version.clone(),
            partial: partial && e.covered_from.is_some_and(|c| l.started < c),
            lp: l.clone(),
        }));
    }
    if l.end.is_some() && !l.said_end {
        l.said_end = true;
        out.push(Finding::Notice(Notice {
            start: false,
            sid: sid.to_string(),
            ws,
            label,
            version,
            partial: partial && e.covered_from.is_some_and(|c| l.started < c),
            lp: l.clone(),
        }));
    }
}

// ---- the words: what core and the owner read. Pure: the clock is a closure, and no message text is in any of them.

/// A session's name for a word: its agent's, else the first eight characters of its id.
fn name_of(label: &str, sid: &str) -> String {
    if !label.is_empty() {
        label.to_string()
    } else if !sid.is_empty() {
        sid.chars().take(8).collect()
    } else {
        "a session".to_string()
    }
}

/// The session id a fingerprint was made from.
fn sid_of(fp: &str) -> &str {
    fp.strip_prefix("loop-").unwrap_or(fp)
}

fn span(secs: i64) -> String {
    if secs % 86_400 == 0 {
        let d = secs / 86_400;
        format!("{d} day{}", if d == 1 { "" } else { "s" })
    } else if secs % 3_600 == 0 {
        format!("{} hours", secs / 3_600)
    } else {
        format!("{} minutes", secs / 60)
    }
}

/// The word to core. It names the agent, how often the loop ran, since when, the cost so far, and how to turn it off:
/// a bare /loop, which ends a loop on every version seen (19.8.8 did not stop one with /loop off).
pub fn tell_text(t: &Told, when: &dyn Fn(i64) -> String) -> String {
    let who = name_of(&t.label, sid_of(&t.fp));
    match &t.what {
        What::Loop {
            started,
            runs,
            cost,
            partial,
        } => format!(
            "steward: {who} has a loop on (omp {}), started {}, with no request after its /loop. Its message has gone out {runs} times since, cost ${cost:.2}, for the turns it started{}. The owner did not ask for a repeat. To turn it off, type a bare /loop in that session.",
            if t.version.is_empty() { "?" } else { t.version.as_str() },
            when(*started),
            if *partial { " (counted from the look's first read of the session)" } else { "" },
        ),
        What::Burst { hits } => format!(
            "steward: {who} got one message {hits} times within {} (omp {}), and no loop in that session explains it. Someone may be sending it again, or a loop may be on that the look cannot see: check that session.",
            span(REPEAT_WINDOW),
            if t.version.is_empty() { "?" } else { t.version.as_str() },
        ),
    }
}

/// The word taken back. A loop that stopped by silence says so; it is never said to be turned off unless a bare /loop
/// was seen to do it.
pub fn taken_text(t: &Taken) -> String {
    let why = match &t.why {
        Why::Ended(End::Bare(_)) => "a bare /loop turned its loop off".to_string(),
        Why::Ended(End::Bound(_)) => "its limit was reached".to_string(),
        Why::Ended(End::Gone(_)) => "its session ended".to_string(),
        Why::Ended(End::Off(_)) => {
            "/loop off was typed and no prompt followed; the end was not seen".to_string()
        }
        Why::Ended(End::Quiet(_)) => format!(
            "it has stopped: no message for {}, and its end was not seen",
            span(STOPPED)
        ),
        Why::Quiet => format!("no message for {}", span(QUIET)),
        Why::Gone => "its session ended".to_string(),
    };
    format!(
        "steward: the repeats from {} have stopped ({why}). This word is taken back.",
        name_of(&t.label, sid_of(&t.fp))
    )
}

/// The owner's notice: its title and its one line of what happened.
pub fn notice_text(n: &Notice, when: &dyn Fn(i64) -> String) -> (String, String) {
    let l = &n.lp;
    let who = name_of(&n.label, &n.sid);
    let partial = if n.partial {
        " (counted from the look's first read of the session)"
    } else {
        ""
    };
    if n.start {
        let bound = match (l.bound, l.kind) {
            (_, Kind::Gated) => {
                "gated by --while or --until, which the look does not read".to_string()
            }
            (Bound::Open, _) => "with no limit".to_string(),
            (Bound::Secs(s), _) => format!("with a limit of {}", span(s)),
            (Bound::Runs(r), _) => format!("with a limit of {r} runs"),
        };
        let began = if n.partial {
            " It began before the look first read its session."
        } else {
            ""
        };
        (
            format!("Loop started on {who}, {}", when(l.started)),
            format!(
                "{who} has a loop on, started {} {bound}.{began} It sends its request again after each turn. You get one more notice when it ends, with how often it ran and what it cost.",
                when(l.started)
            ),
        )
    } else {
        let end = l.end.unwrap_or(End::Quiet(l.last_act));
        let (verb, at, how) = match end {
            End::Bare(a) => ("ended", a, "A bare /loop typed in its session ended it.".to_string()),
            End::Bound(a) => ("ended", a, "It reached its limit.".to_string()),
            End::Gone(a) => ("ended", a, "Its session ended.".to_string()),
            End::Off(a) => ("has stopped", a, "/loop off was typed and no prompt followed. It has stopped; the end was not seen.".to_string()),
            End::Quiet(a) => ("has stopped", a, format!("No message for {}. It has stopped (inferred from silence: the end was not seen).", span(STOPPED))),
        };
        (
            format!("Loop on {who} {verb}, {}", when(at)),
            format!(
                "{} runs from {} to {}, cost ${:.2}, for the turns it started{partial}. {how}",
                l.runs,
                when(l.started),
                when(at),
                l.cost
            ),
        )
    }
}

// ---- the state file

fn int(n: i64) -> Value {
    Value::Num(n.to_string())
}

fn flt(x: f64) -> Value {
    Value::Num(format!("{x}"))
}

fn opt_int(n: Option<i64>) -> Value {
    n.map_or(Value::Null, int)
}

fn hex(k: u64) -> String {
    format!("{k:016x}")
}

fn get_i(v: &Value, k: &str) -> Option<i64> {
    match v.get(k)? {
        Value::Num(n) => n.parse().ok(),
        _ => None,
    }
}

fn get_f(v: &Value, k: &str) -> Option<f64> {
    match v.get(k)? {
        Value::Num(n) => n.parse().ok(),
        _ => None,
    }
}

fn get_s(v: &Value, k: &str) -> String {
    v.get_str(k).unwrap_or("").to_string()
}

fn get_b(v: &Value, k: &str) -> bool {
    matches!(v.get(k), Some(Value::Bool(true)))
}

fn bound_text(b: Bound) -> String {
    match b {
        Bound::Open => "open".into(),
        Bound::Secs(s) => format!("secs:{s}"),
        Bound::Runs(r) => format!("runs:{r}"),
    }
}

fn bound_of(s: &str) -> Bound {
    if let Some(n) = s.strip_prefix("secs:").and_then(|n| n.parse().ok()) {
        Bound::Secs(n)
    } else if let Some(n) = s.strip_prefix("runs:").and_then(|n| n.parse().ok()) {
        Bound::Runs(n)
    } else {
        Bound::Open
    }
}

fn end_value(e: End) -> Value {
    let (how, at) = match e {
        End::Bare(a) => ("bare", a),
        End::Bound(a) => ("bound", a),
        End::Gone(a) => ("gone", a),
        End::Quiet(a) => ("quiet", a),
        End::Off(a) => ("off", a),
    };
    Value::obj([("how", Value::str(how)), ("at", int(at))])
}

fn end_of(v: &Value) -> Option<End> {
    let at = get_i(v, "at")?;
    Some(match v.get_str("how")? {
        "bare" => End::Bare(at),
        "bound" => End::Bound(at),
        "gone" => End::Gone(at),
        "quiet" => End::Quiet(at),
        "off" => End::Off(at),
        _ => return None,
    })
}

fn lp_value(l: &Lp) -> Value {
    let kind = match l.kind {
        Kind::Accident => "accident",
        Kind::Wish => "wish",
        Kind::Gated => "gated",
    };
    Value::obj([
        ("kind", Value::str(kind)),
        ("bound", Value::str(bound_text(l.bound))),
        ("row", int(l.row)),
        ("started", int(l.started)),
        ("runs", int(l.runs as i64)),
        ("last_run", int(l.last_run)),
        ("last_act", int(l.last_act)),
        ("cost", flt(l.cost)),
        ("end", l.end.map_or(Value::Null, end_value)),
        ("said_start", Value::Bool(l.said_start)),
        ("said_end", Value::Bool(l.said_end)),
        ("told", Value::Bool(l.told)),
        ("history", Value::Bool(l.history)),
    ])
}

fn lp_of(v: &Value, open_first: bool) -> Lp {
    Lp {
        kind: match v.get_str("kind") {
            Some("wish") => Kind::Wish,
            Some("gated") => Kind::Gated,
            _ => Kind::Accident,
        },
        bound: bound_of(v.get_str("bound").unwrap_or("open")),
        row: get_i(v, "row").unwrap_or(0),
        started: get_i(v, "started").unwrap_or(0),
        runs: get_i(v, "runs").unwrap_or(0).max(0) as u32,
        last_run: get_i(v, "last_run").unwrap_or(0),
        last_act: get_i(v, "last_act").unwrap_or(0),
        cost: get_f(v, "cost").unwrap_or(0.0),
        end: v.get("end").and_then(end_of),
        said_start: get_b(v, "said_start"),
        said_end: get_b(v, "said_end"),
        told: get_b(v, "told"),
        history: match v.get("history") {
            Some(Value::Bool(h)) => *h,
            _ => open_first,
        },
    }
}

fn alarm_value(a: &Alarm) -> Value {
    let kind = match a.kind {
        AlarmKind::Loop => "loop",
        AlarmKind::Burst => "burst",
    };
    Value::obj([
        ("kind", Value::str(kind)),
        ("raised", int(a.raised)),
        ("last", int(a.last_hit)),
    ])
}

fn alarm_of(v: &Value) -> Option<Alarm> {
    let kind = match v.get_str("kind")? {
        "loop" => AlarmKind::Loop,
        "burst" => AlarmKind::Burst,
        _ => return None,
    };
    Some(Alarm {
        kind,
        raised: get_i(v, "raised")?,
        last_hit: get_i(v, "last")?,
    })
}

fn wait_value(w: Wait) -> Value {
    Value::str(match w {
        Wait::Line => "line",
        Wait::Mid => "mid",
    })
}

fn wait_of(s: &str) -> Option<Wait> {
    match s {
        "line" => Some(Wait::Line),
        "mid" => Some(Wait::Mid),
        _ => None,
    }
}

fn sess_value(e: &Sess) -> Value {
    let hits = Value::obj(
        e.hits
            .iter()
            .map(|(k, ts)| (hex(*k), Value::Arr(ts.iter().map(|t| int(*t)).collect()))),
    );
    Value::obj([
        ("label", Value::str(e.label.clone())),
        ("ws", Value::str(e.ws.clone())),
        ("version", Value::str(e.version.clone())),
        ("live", Value::Bool(e.live)),
        ("open_first", Value::Bool(e.open_first)),
        ("last", int(e.last)),
        ("covered", opt_int(e.covered_from)),
        (
            "prompt",
            e.prompt.map_or(Value::Null, |k| Value::str(hex(k))),
        ),
        ("off", opt_int(e.off)),
        ("hits", hits),
        ("burst", opt_int(e.burst)),
        ("burst_n", int(e.burst_n as i64)),
        ("lp", e.lp.as_ref().map_or(Value::Null, lp_value)),
        ("prev", e.prev.as_ref().map_or(Value::Null, lp_value)),
        ("alarm", e.alarm.as_ref().map_or(Value::Null, alarm_value)),
        ("file", Value::str(e.file.clone())),
        ("offset", int(e.offset as i64)),
        ("read", int(e.read_at)),
        ("missing", Value::Bool(e.missing)),
        ("waiting", e.waiting.map_or(Value::Null, wait_value)),
    ])
}

fn sess_of(v: &Value) -> Sess {
    let hits = match v.get("hits") {
        Some(Value::Obj(h)) => h
            .iter()
            .filter_map(|(k, ts)| {
                let key = u64::from_str_radix(k, 16).ok()?;
                let Value::Arr(a) = ts else { return None };
                let times = a
                    .iter()
                    .filter_map(|x| match x {
                        Value::Num(n) => n.parse().ok(),
                        _ => None,
                    })
                    .collect();
                Some((key, times))
            })
            .collect(),
        _ => BTreeMap::new(),
    };
    let open_first = get_b(v, "open_first");
    Sess {
        label: get_s(v, "label"),
        ws: get_s(v, "ws"),
        version: get_s(v, "version"),
        live: get_b(v, "live"),
        open_first,
        last: get_i(v, "last").unwrap_or(0),
        covered_from: get_i(v, "covered"),
        prompt: v
            .get_str("prompt")
            .and_then(|p| u64::from_str_radix(p, 16).ok()),
        off: get_i(v, "off"),
        hits,
        burst: get_i(v, "burst"),
        burst_n: get_i(v, "burst_n").unwrap_or(0).max(0) as usize,
        lp: match v.get("lp") {
            Some(l) if matches!(l, Value::Obj(_)) => Some(lp_of(l, open_first)),
            _ => None,
        },
        prev: match v.get("prev") {
            Some(l) if matches!(l, Value::Obj(_)) => Some(lp_of(l, open_first)),
            _ => None,
        },
        alarm: v.get("alarm").and_then(alarm_of),
        file: get_s(v, "file"),
        offset: get_i(v, "offset").unwrap_or(0).max(0) as u64,
        read_at: get_i(v, "read").unwrap_or(0),
        missing: get_b(v, "missing"),
        waiting: v.get_str("waiting").and_then(wait_of),
    }
}

impl State {
    /// The state as the file holds it.
    pub fn to_json(&self) -> String {
        let rows = Value::obj(
            self.rows
                .iter()
                .map(|(id, (at, uses))| (id.to_string(), Value::Arr(vec![int(*at), int(*uses)]))),
        );
        let sessions = Value::obj(
            self.sessions
                .iter()
                .map(|(sid, e)| (sid.clone(), sess_value(e))),
        );
        Value::obj([("v", int(1)), ("rows", rows), ("sessions", sessions)]).compact()
    }

    /// The state the file holds; an empty state for a file that is missing or unreadable.
    pub fn from_json(text: &str) -> State {
        let Ok(v) = cel_format::json::parse(text) else {
            return State::default();
        };
        let mut st = State::default();
        if let Some(Value::Obj(rows)) = v.get("rows") {
            for (k, r) in rows {
                let id = k.parse::<i64>();
                let pair = match r {
                    Value::Arr(a) => match (a.first(), a.get(1)) {
                        (Some(Value::Num(at)), Some(Value::Num(uses))) => {
                            at.parse::<i64>().ok().zip(uses.parse::<i64>().ok())
                        }
                        _ => None,
                    },
                    _ => None,
                };
                if let (Ok(id), Some(pair)) = (id, pair) {
                    st.rows.insert(id, pair);
                }
            }
        }
        if let Some(Value::Obj(ss)) = v.get("sessions") {
            for (sid, s) in ss {
                st.sessions.insert(sid.clone(), sess_of(s));
            }
        }
        st
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const WISH: u64 = 0x11;
    const OFF_MSG: u64 = 0x22;
    const OTHER: u64 = 0x44;
    const T0: i64 = 1_798_320_000;
    const SID: &str = "01a134fd-e4ae-7487-9aaf-f08de53c3559";

    fn when(t: i64) -> String {
        format!("t{t}")
    }

    fn row(id: i64, at: i64, uses: i64, cmd: Cmd) -> Row {
        Row {
            id,
            at,
            uses,
            session: SID.into(),
            cwd: "/x/widget".into(),
            cmd,
        }
    }

    fn seen(label: &str, msgs: &[(i64, u64)], spend: &[(i64, f64)]) -> Seen {
        Seen {
            id: SID.into(),
            label: label.into(),
            ws: "sandbox".into(),
            version: "19.8.8".into(),
            covered_from: None,
            first: false,
            complete: true,
            msgs: msgs
                .iter()
                .map(|(at, key)| Msg { at: *at, key: *key })
                .collect(),
            spend: spend
                .iter()
                .map(|(at, usd)| Spend { at: *at, usd: *usd })
                .collect(),
        }
    }

    /// One pass with the session live. A session the pass gives no reading is read and quiet: nothing was new in it.
    fn tick(st: &mut State, now: i64, rows: &[Row], s: &[Seen]) -> Vec<Finding> {
        if s.iter().any(|x| x.id == SID) {
            judge(now, st, rows, s, Some(&[SID.to_string()]))
        } else {
            let mut all = s.to_vec();
            all.push(Seen {
                complete: true,
                ..seen("", &[], &[])
            });
            judge(now, st, rows, &all, Some(&[SID.to_string()]))
        }
    }

    fn told(fs: &[Finding]) -> Vec<&Told> {
        fs.iter()
            .filter_map(|f| match f {
                Finding::Told(t) => Some(t),
                _ => None,
            })
            .collect()
    }

    fn taken(fs: &[Finding]) -> Vec<&Taken> {
        fs.iter()
            .filter_map(|f| match f {
                Finding::Taken(t) => Some(t),
                _ => None,
            })
            .collect()
    }

    fn notices(fs: &[Finding]) -> Vec<&Notice> {
        fs.iter()
            .filter_map(|f| match f {
                Finding::Notice(n) => Some(n),
                _ => None,
            })
            .collect()
    }

    #[test]
    fn parse_cmd_reads_each_form_and_nothing_else() {
        assert_eq!(parse_cmd("/loop"), Some(Cmd::Bare));
        assert_eq!(parse_cmd("/loop   "), Some(Cmd::Bare));
        assert_eq!(parse_cmd("/loop off"), Some(Cmd::Off));
        assert_eq!(
            parse_cmd("/loop 48 hours"),
            Some(Cmd::Bounded(Bound::Secs(172_800)))
        );
        assert_eq!(
            parse_cmd("/loop 24 hours - check the queue"),
            Some(Cmd::Request(Bound::Secs(86_400)))
        );
        assert_eq!(
            parse_cmd("/loop check the queue"),
            Some(Cmd::Request(Bound::Open))
        );
        assert_eq!(
            parse_cmd("/loop 3 times - ping"),
            Some(Cmd::Request(Bound::Runs(3)))
        );
        assert_eq!(
            parse_cmd("/loop 30 minutes"),
            Some(Cmd::Bounded(Bound::Secs(1_800)))
        );
        assert_eq!(parse_cmd("/loop --until done"), Some(Cmd::Gated));
        assert_eq!(parse_cmd("/loopy"), None);
        assert_eq!(parse_cmd("/look"), None);
        assert_eq!(parse_cmd("please /loop"), None);
    }

    #[test]
    fn a_loop_is_told_once_even_when_it_goes_quiet_and_starts_again() {
        let mut st = State::default();
        let r = [row(18, T0, 1, Cmd::Bare)];
        let burst: Vec<(i64, u64)> = std::iter::once((T0 + 5, WISH))
            .chain((1..=3).map(|i| (T0 + 5 + i * 10, WISH)))
            .collect();
        let fs0 = tick(&mut st, T0 + 60, &r, &[seen("alpha-orch", &burst, &[])]);
        assert_eq!(told(&fs0).len(), 1);
        // quiet for a quarter hour: the word is taken back, once
        let quiet = tick(&mut st, T0 + 60 + QUIET + 60, &[], &[]);
        assert_eq!(taken(&quiet).len(), 1);
        assert!(
            told(&quiet).is_empty(),
            "the retraction does not raise the word again in the same pass"
        );
        // its message starts again: no second word to core for the same loop
        let again = tick(
            &mut st,
            T0 + 60 + QUIET + 120,
            &[],
            &[seen(
                "alpha-orch",
                &[(T0 + 60 + QUIET + 100, WISH), (T0 + 60 + QUIET + 110, WISH)],
                &[],
            )],
        );
        assert!(told(&again).is_empty(), "told once per loop");
        assert!(taken(&again).is_empty());
    }

    #[test]
    fn a_first_look_that_begins_after_a_loop_takes_its_repeat_as_the_prompt() {
        let mut st = State::default();
        let r = [row(20, T0, 1, Cmd::Request(Bound::Open))];
        // the window begins five minutes after the loop: its first message is the owner's, then the loop's repeats
        let mut msgs = vec![(T0 + 300, OTHER)];
        msgs.extend((0..6).map(|i| (T0 + 310 + 20 * i, WISH)));
        let mut s = seen("alpha-orch", &msgs, &[]);
        s.covered_from = Some(T0 + 300);
        s.first = true;
        let fs = tick(&mut st, T0 + 500, &r, &[s]);
        assert!(
            told(&fs).is_empty(),
            "the loop explains its own repeats: no word to core"
        );
        let lp = st.sessions[SID].lp.as_ref().unwrap();
        assert_eq!(lp.runs, 6, "the repeats are the loop's runs");
    }

    #[test]
    fn a_session_already_read_keeps_the_prompt_its_own_first_message_set() {
        let mut st = State::default();
        let r = [row(21, T0, 1, Cmd::Bare)];
        // a bare /loop, read by a pass that saw no message yet
        tick(&mut st, T0 + 1, &r, &[seen("alpha-orch", &[], &[])]);
        // a later window: the owner's message came first, so it is the prompt, and the other message's repeats are a burst
        let mut msgs = vec![(T0 + 300, OTHER)];
        msgs.extend((0..6).map(|i| (T0 + 310 + 20 * i, WISH)));
        let mut s = seen("alpha-orch", &msgs, &[]);
        s.covered_from = Some(T0 + 300);
        let fs = tick(&mut st, T0 + 500, &r, &[s]);
        assert!(
            matches!(told(&fs).as_slice(), [t] if matches!(t.what, What::Burst { .. })),
            "a message that repeats but is not the loop's prompt is a burst, not the loop's word"
        );
    }

    #[test]
    fn a_loop_no_look_has_read_is_said_of_by_no_one() {
        let mut st = State::default();
        let rows = [
            row(40, T0, 1, Cmd::Request(Bound::Open)),
            row(41, T0 + 40, 2, Cmd::Bare),
        ];
        let fs = tick(&mut st, T0 + 100, &rows, &[]);
        assert!(
            fs.is_empty(),
            "a loop from a row alone has no agent to name, so nothing is filed"
        );
    }

    #[test]
    fn a_first_look_over_a_finished_accident_says_nothing() {
        let mut st = State::default();
        let rows = [row(30, T0, 1, Cmd::Bare), row(31, T0 + 40, 2, Cmd::Bare)];
        let msgs: Vec<(i64, u64)> = (0..4).map(|i| (T0 + 5 + 5 * i, WISH)).collect();
        let mut s = seen("alpha-orch", &msgs, &[]);
        s.first = true;
        let fs = tick(&mut st, T0 + 10_000, &rows, &[s]);
        assert!(
            fs.is_empty(),
            "a loop over before the first look is not reported"
        );
    }

    #[test]
    fn a_session_the_rows_made_before_its_first_read_is_silent_too() {
        let mut st = State::default();
        let rows = [
            row(42, T0, 1, Cmd::Request(Bound::Open)),
            row(43, T0 + 40, 2, Cmd::Bare),
        ];
        // a pass that read no session still has the rows: the loop is made, its first look still to come (no reading is
        // invented for it, as tick would do)
        judge(T0 + 45, &mut st, &rows, &[], Some(&[SID.to_string()]));
        assert!(
            st.sessions[SID].open_first,
            "a session made by rows has its first look open"
        );
        let msgs: Vec<(i64, u64)> = (0..3).map(|i| (T0 + 5 + 10 * i, WISH)).collect();
        let mut s = seen("alpha-orch", &msgs, &[]);
        s.first = true;
        let fs = tick(&mut st, T0 + 10_000, &rows, &[s]);
        assert!(
            fs.is_empty(),
            "a wish over before its first read is not reported"
        );
    }

    #[test]
    fn a_first_look_over_a_finished_wish_says_nothing() {
        let mut st = State::default();
        let rows = [
            row(32, T0, 1, Cmd::Request(Bound::Open)),
            row(33, T0 + 40, 2, Cmd::Bare),
        ];
        let msgs: Vec<(i64, u64)> = (0..3).map(|i| (T0 + 5 + 10 * i, WISH)).collect();
        let mut s = seen("alpha-orch", &msgs, &[]);
        s.first = true;
        let fs = tick(&mut st, T0 + 10_000, &rows, &[s]);
        assert!(
            fs.is_empty(),
            "a wish over before the first look gets no start and no end notice"
        );
    }

    #[test]
    fn a_first_look_in_the_middle_of_an_accident_tells_core_once() {
        let mut st = State::default();
        let rows = [row(34, T0, 1, Cmd::Bare)];
        let msgs: Vec<(i64, u64)> = (0..4).map(|i| (T0 + 5 + 5 * i, WISH)).collect();
        let mut s = seen("alpha-orch", &msgs, &[]);
        s.first = true;
        let fs = tick(&mut st, T0 + 25, &rows, &[s]);
        assert!(
            matches!(told(&fs).as_slice(), [t] if matches!(t.what, What::Loop { .. })),
            "one word to core for an accident that is on now"
        );
    }

    #[test]
    fn a_first_look_in_the_middle_of_a_wish_gives_its_start_once() {
        let mut st = State::default();
        let rows = [row(35, T0, 1, Cmd::Request(Bound::Open))];
        let msgs: Vec<(i64, u64)> = (0..3).map(|i| (T0 + 5 + 5 * i, WISH)).collect();
        let mut s = seen("alpha-orch", &msgs, &[]);
        s.first = true;
        let fs = tick(&mut st, T0 + 25, &rows, &[s]);
        let n = notices(&fs);
        assert!(
            n.len() == 1 && n[0].start,
            "one start notice for a wish that is on now"
        );
        assert!(told(&fs).is_empty());
    }

    #[test]
    fn a_loop_whose_repeats_are_over_ten_minutes_old_is_not_told() {
        let mut st = State::default();
        let rows = [row(36, T0, 1, Cmd::Bare)];
        let msgs: Vec<(i64, u64)> = (0..4).map(|i| (T0 + 5 + 5 * i, WISH)).collect();
        let fs = tick(
            &mut st,
            T0 + 20 + 601,
            &rows,
            &[seen("alpha-orch", &msgs, &[])],
        );
        assert!(
            told(&fs).is_empty(),
            "a word to core is news only while the loop goes on"
        );
    }

    #[test]
    fn a_burst_whose_last_hit_is_over_ten_minutes_old_is_not_told() {
        let mut st = State::default();
        let msgs: Vec<(i64, u64)> = (0..5).map(|i| (T0 + 5 + 2 * i, OTHER)).collect();
        let fs = tick(
            &mut st,
            T0 + 13 + 601,
            &[],
            &[seen("alpha-orch", &msgs, &[])],
        );
        assert!(
            told(&fs).is_empty(),
            "a burst is news only while its repeats go on"
        );
    }

    #[test]
    fn an_accident_loop_is_told_to_core_once_at_its_third_run() {
        let mut st = State::default();
        let start = T0;
        let r = [row(1, start, 1, Cmd::Bounded(Bound::Secs(172_800)))];
        // the first message after the /loop is the one repeated; a repeat every five seconds
        let mut msgs = vec![(start + 60, WISH)];
        msgs.extend((1..=52).map(|i| (start + 60 + 5 * i, WISH)));
        let fs0 = tick(
            &mut st,
            start + 60,
            &r,
            &[seen("alpha-orch", &msgs[..1], &[])],
        );
        assert!(told(&fs0).is_empty());
        let fs1 = tick(
            &mut st,
            start + 75,
            &[],
            &[seen("alpha-orch", &msgs[1..3], &[])],
        );
        let t = told(&fs1);
        assert_eq!(t.len(), 1, "the loop's third send tells core");
        assert_eq!(t[0].fp, fp_of(SID));
        assert_eq!(t[0].ws, "sandbox");
        assert!(matches!(t[0].what, What::Loop { runs: 3, .. }));
        let text = tell_text(t[0], &when);
        assert!(text.contains("alpha-orch"), "names the agent: {text}");
        assert!(text.contains("3 times"), "says how often: {text}");
        assert!(text.contains("cost $"), "says the cost: {text}");
        assert!(text.contains("omp 19.8.8"), "says the version: {text}");
        assert!(
            text.contains("bare /loop"),
            "says how to turn it off: {text}"
        );
        let fs2 = tick(
            &mut st,
            start + 400,
            &[],
            &[seen("alpha-orch", &msgs[3..], &[])],
        );
        assert!(told(&fs2).is_empty(), "told once, however long it runs");
        assert_eq!(st.sessions[SID].lp.as_ref().unwrap().runs, 53);
    }

    #[test]
    fn a_wish_loop_gets_one_start_and_one_end_notice_and_no_alarm() {
        let mut st = State::default();
        let r = [row(2, T0, 1, Cmd::Request(Bound::Secs(86_400)))];
        // a pass reads the session before it can name the agent, so the first look has read it
        let fs0 = tick(&mut st, T0 + 1, &r, &[seen("alpha-orch", &[], &[])]);
        let start = notices(&fs0);
        assert_eq!(start.len(), 1);
        assert!(start[0].start);
        // twenty sends of its request over the day, each with a turn that costs
        let mut msgs = Vec::new();
        let mut spend = Vec::new();
        for i in 0..20 {
            msgs.push((T0 + 10 + i * 1_800, WISH));
            spend.push((T0 + 20 + i * 1_800, 0.15));
        }
        let fs1 = tick(
            &mut st,
            T0 + 36_000,
            &[],
            &[seen("gizmo-orch", &msgs, &spend)],
        );
        assert!(
            told(&fs1).is_empty(),
            "the owner's wish is never told to core"
        );
        // a bare /loop ends it
        let end_row = [row(2, T0 + 36_005, 2, Cmd::Bare)];
        let fs2 = tick(&mut st, T0 + 36_006, &end_row, &[]);
        let end = notices(&fs2);
        assert_eq!(end.len(), 1, "one notice when it ends");
        assert!(!end[0].start);
        assert_eq!(end[0].lp.runs, 20);
        assert!(
            (end[0].lp.cost - 3.0).abs() < 1e-9,
            "cost of its turns: {}",
            end[0].lp.cost
        );
        let (title, happened) = notice_text(end[0], &when);
        assert!(title.starts_with("Loop on gizmo-orch ended"), "{title}");
        assert!(happened.contains("20 runs"), "{happened}");
        assert!(happened.contains("cost $3.00"), "{happened}");
        assert!(happened.contains("bare /loop"), "{happened}");
        let fs3 = tick(&mut st, T0 + 40_000, &[], &[]);
        assert!(notices(&fs3).is_empty(), "no second end notice");
    }

    #[test]
    fn loop_off_on_19_8_8_is_not_an_end_and_its_word_becomes_the_prompt() {
        let mut st = State::default();
        let r = [row(3, T0, 1, Cmd::Bounded(Bound::Secs(172_800)))];
        let mut msgs = vec![(T0 + 60, WISH)];
        msgs.extend((1..=20).map(|i| (T0 + 60 + 5 * i, WISH)));
        tick(&mut st, T0 + 170, &r, &[seen("widget-orch", &msgs, &[])]);
        // /loop off, then the word "off" goes out seven times: the loop goes on with it
        let off = [row(4, T0 + 200, 1, Cmd::Off)];
        let off_msgs: Vec<(i64, u64)> = (0..7).map(|i| (T0 + 201 + 5 * i, OFF_MSG)).collect();
        let fs = tick(
            &mut st,
            T0 + 240,
            &off,
            &[seen("widget-orch", &off_msgs, &[])],
        );
        assert!(
            taken(&fs).is_empty(),
            "/loop off did not end it, so nothing is taken back"
        );
        let lp = st.sessions[SID].lp.as_ref().unwrap();
        assert_eq!(lp.end, None);
        assert_eq!(lp.runs, 21 + 7, "the off word's sends are the loop's");
        // then silence: quiet is inferred, and the alarm is taken back as the repeats stop
        let fs2 = tick(&mut st, T0 + 240 + QUIET + 1, &[], &[]);
        let t = taken(&fs2);
        assert_eq!(t.len(), 1);
        assert!(matches!(t[0].why, Why::Quiet));
    }

    #[test]
    fn a_five_in_ten_minute_burst_with_no_loop_is_told_and_four_are_not() {
        let mut st = State::default();
        let four: Vec<(i64, u64)> = (0..4).map(|i| (T0 + i * 60, OTHER)).collect();
        assert!(told(&tick(
            &mut st,
            T0 + 300,
            &[],
            &[seen("beta-orch", &four, &[])]
        ))
        .is_empty());
        let fifth = [(T0 + 400, OTHER)];
        let fs = tick(&mut st, T0 + 400, &[], &[seen("beta-orch", &fifth, &[])]);
        let t = told(&fs);
        assert_eq!(t.len(), 1, "five within ten minutes is told");
        assert!(matches!(t[0].what, What::Burst { hits: 5 }));
        assert!(tell_text(t[0], &when).contains("5 times"));
    }

    #[test]
    fn five_spread_over_more_than_ten_minutes_is_not_a_burst() {
        let mut st = State::default();
        let msgs: Vec<(i64, u64)> = (0..5).map(|i| (T0 + i * 180, OTHER)).collect();
        let fs = tick(&mut st, T0 + 720, &[], &[seen("beta-orch", &msgs, &[])]);
        assert!(
            told(&fs).is_empty(),
            "no more than four are ever inside one ten-minute window"
        );
    }

    #[test]
    fn a_burst_word_is_taken_back_when_the_repeats_stop() {
        let mut st = State::default();
        let msgs: Vec<(i64, u64)> = (0..5).map(|i| (T0 + i * 30, OTHER)).collect();
        assert_eq!(
            told(&tick(
                &mut st,
                T0 + 120,
                &[],
                &[seen("beta-orch", &msgs, &[])]
            ))
            .len(),
            1
        );
        let fs = tick(&mut st, T0 + 120 + 899, &[], &[]);
        assert!(
            taken(&fs).is_empty(),
            "still within a quarter hour of the last repeat"
        );
        let fs = tick(&mut st, T0 + 120 + 900, &[], &[]);
        assert_eq!(taken(&fs).len(), 1);
        assert!(matches!(taken(&fs)[0].why, Why::Quiet));
        assert!(taken_text(taken(&fs)[0]).contains("have stopped"));
    }

    #[test]
    fn a_bare_loop_ends_an_accident_and_the_word_is_taken_back_as_turned_off() {
        let mut st = State::default();
        let r = [row(5, T0, 1, Cmd::Bare)];
        let msgs: Vec<(i64, u64)> = std::iter::once((T0 + 5, WISH))
            .chain((1..=4).map(|i| (T0 + 5 + i * 10, WISH)))
            .collect();
        assert_eq!(
            told(&tick(
                &mut st,
                T0 + 60,
                &r,
                &[seen("alpha-orch", &msgs, &[])]
            ))
            .len(),
            1
        );
        let end = [row(5, T0 + 100, 2, Cmd::Bare)];
        let fs = tick(&mut st, T0 + 101, &end, &[]);
        let t = taken(&fs);
        assert_eq!(t.len(), 1);
        assert!(matches!(t[0].why, Why::Ended(End::Bare(_))));
        assert!(taken_text(t[0]).contains("turned its loop off"));
    }

    #[test]
    fn a_bound_ends_a_wish_and_says_its_limit_was_reached() {
        let mut st = State::default();
        let r = [row(6, T0, 1, Cmd::Request(Bound::Secs(600)))];
        tick(&mut st, T0 + 1, &r, &[]);
        let msgs = [(T0 + 5, WISH)];
        tick(&mut st, T0 + 6, &[], &[seen("gamma-orch", &msgs, &[])]);
        let fs = tick(&mut st, T0 + 600, &[], &[]);
        let n = notices(&fs);
        assert_eq!(n.len(), 1);
        assert_eq!(n[0].lp.end, Some(End::Bound(T0 + 600)));
        assert!(notice_text(n[0], &when).1.contains("limit"));
    }

    #[test]
    fn a_session_that_goes_takes_its_word_back_and_tells_no_one_new() {
        let mut st = State::default();
        let r = [row(7, T0, 1, Cmd::Bare)];
        let msgs: Vec<(i64, u64)> = (0..4).map(|i| (T0 + 2 + i * 10, WISH)).collect();
        assert_eq!(
            told(&tick(
                &mut st,
                T0 + 60,
                &r,
                &[seen("alpha-orch", &msgs, &[])]
            ))
            .len(),
            1
        );
        // the session is no longer on the roster: one pass without it says nothing
        let fs = judge(T0 + 120, &mut st, &[], &[], Some(&[]));
        assert!(
            told(&fs).is_empty() && taken(&fs).is_empty(),
            "one pass without it: {fs:?}"
        );
        // and a second one says it is gone, taking its word back once
        let fs = judge(T0 + 180, &mut st, &[], &[], Some(&[]));
        assert!(told(&fs).is_empty());
        let t = taken(&fs);
        assert_eq!(t.len(), 1);
        assert!(matches!(t[0].why, Why::Gone));
    }

    #[test]
    fn silence_ends_a_loop_worded_has_stopped_and_never_turned_off() {
        let mut st = State::default();
        let r = [row(8, T0, 1, Cmd::Request(Bound::Open))];
        tick(&mut st, T0 + 1, &r, &[]);
        tick(
            &mut st,
            T0 + 5,
            &[],
            &[seen("delta-orch", &[(T0 + 4, WISH)], &[])],
        );
        let fs = tick(&mut st, T0 + 5 + STOPPED, &[], &[]);
        let n = notices(&fs);
        assert_eq!(n.len(), 1);
        assert_eq!(n[0].lp.end, Some(End::Quiet(T0 + 4)));
        let (title, happened) = notice_text(n[0], &when);
        assert!(title.contains("has stopped"), "{title}");
        assert!(happened.contains("has stopped"), "{happened}");
        assert!(!title.contains("turned off") && !happened.contains("turned off"));
    }

    #[test]
    fn silence_does_not_end_a_waiting_loop_or_a_bounded_one() {
        let mut st = State::default();
        // a bare /loop waits for its message: five hours of nothing is not a stop
        tick(&mut st, T0, &[row(16, T0, 1, Cmd::Bare)], &[]);
        tick(&mut st, T0 + 13 * 3_600, &[], &[]);
        assert_eq!(
            st.sessions[SID].lp.as_ref().unwrap().end,
            None,
            "waiting is not stopped"
        );
        // a bounded loop that has sent its message is paused by silence, not stopped: its bound ends it
        let mut st2 = State::default();
        tick(
            &mut st2,
            T0,
            &[row(17, T0, 1, Cmd::Request(Bound::Secs(2 * 86_400)))],
            &[],
        );
        tick(
            &mut st2,
            T0 + 5,
            &[],
            &[seen("alpha-orch", &[(T0 + 4, WISH)], &[])],
        );
        tick(&mut st2, T0 + 13 * 3_600, &[], &[]);
        assert_eq!(
            st2.sessions[SID].lp.as_ref().unwrap().end,
            None,
            "a bounded loop is not stopped by silence"
        );
    }

    #[test]
    fn a_sending_loop_is_stopped_at_twelve_hours_of_silence_and_not_before() {
        let mut st = State::default();
        let r = [row(43, T0, 1, Cmd::Request(Bound::Open))];
        tick(
            &mut st,
            T0 + 5,
            &r,
            &[seen("delta-orch", &[(T0 + 2, WISH)], &[])],
        );
        tick(&mut st, T0 + 2 + 43_199, &[], &[]);
        assert_eq!(
            st.sessions[SID].lp.as_ref().unwrap().end,
            None,
            "not stopped a second short of twelve hours"
        );
        tick(&mut st, T0 + 2 + 43_200, &[], &[]);
        assert!(
            st.sessions[SID].lp.as_ref().unwrap().end.is_some(),
            "stopped at twelve hours of silence"
        );
    }

    #[test]
    fn an_accident_loop_is_not_told_before_its_third_run() {
        let mut st = State::default();
        let r = [row(44, T0, 1, Cmd::Bare)];
        let two: Vec<(i64, u64)> = (1..=2).map(|i| (T0 + 5 * i, WISH)).collect();
        let fs = tick(&mut st, T0 + 12, &r, &[seen("alpha-orch", &two, &[])]);
        assert!(told(&fs).is_empty(), "two repeats are not yet an accident");
        let third = [(T0 + 15, WISH)];
        let fs = tick(&mut st, T0 + 16, &[], &[seen("alpha-orch", &third, &[])]);
        assert_eq!(told(&fs).len(), 1, "the third repeat tells core");
    }

    #[test]
    fn a_new_loop_while_the_word_for_the_last_is_open_adds_no_second_word() {
        let mut st = State::default();
        let r1 = [row(40, T0, 1, Cmd::Bare)];
        let m1: Vec<(i64, u64)> = (1..=3).map(|i| (T0 + 10 * i, WISH)).collect();
        let fs = tick(&mut st, T0 + 40, &r1, &[seen("alpha-orch", &m1, &[])]);
        assert_eq!(told(&fs).len(), 1);
        // in one pass the first loop is ended by a bare /loop and a new one starts; the new loop repeats three times
        let r2 = [
            row(41, T0 + 100, 1, Cmd::Bare),
            row(42, T0 + 101, 1, Cmd::Bare),
        ];
        let m2: Vec<(i64, u64)> = (0..3).map(|i| (T0 + 110 + 10 * i, OTHER)).collect();
        let fs = tick(&mut st, T0 + 140, &r2, &[seen("alpha-orch", &m2, &[])]);
        assert!(
            told(&fs).is_empty(),
            "the word still open is the session's: no second word: {fs:?}"
        );
    }

    #[test]
    fn a_silent_stop_resumes_when_its_own_message_repeats() {
        let mut st = State::default();
        let r = [row(9, T0, 1, Cmd::Request(Bound::Open))];
        tick(
            &mut st,
            T0 + 5,
            &r,
            &[seen("delta-orch", &[(T0 + 2, WISH)], &[])],
        );
        tick(&mut st, T0 + 2 + STOPPED, &[], &[]);
        assert!(st.sessions[SID].lp.as_ref().unwrap().end.is_some());
        tick(
            &mut st,
            T0 + 3 + STOPPED,
            &[],
            &[seen("delta-orch", &[(T0 + 3 + STOPPED, WISH)], &[])],
        );
        let lp = st.sessions[SID].lp.as_ref().unwrap();
        assert_eq!(lp.end, None, "its own message again: on again");
        assert_eq!(lp.runs, 2);
    }

    #[test]
    fn cost_counts_only_the_turns_that_follow_a_send_and_says_when_it_is_partial() {
        let mut st = State::default();
        let mut s = seen(
            "alpha-orch",
            &[(T0 + 5, WISH)],
            &[
                (T0 - 50, 9.0),
                (T0 + 10, 0.5),
                (T0 + 20, 0.25),
                (T0 + 125, 0.1),
                (T0 + 3606, 7.0),
            ],
        );
        s.covered_from = Some(T0 + 5);
        let r = [row(10, T0, 1, Cmd::Request(Bound::Open))];
        tick(&mut st, T0 + 1, &r, &[]);
        tick(&mut st, T0 + 3625, &[], &[s]);
        let lp = st.sessions[SID].lp.as_ref().unwrap();
        assert!(
            (lp.cost - 0.85).abs() < 1e-9,
            "turns before the first send and an hour after it are not its cost: {}",
            lp.cost
        );
        let fs = tick(&mut st, T0 + 3645, &[], &[]);
        assert!(fs.is_empty());
        let mut st2 = State::default();
        tick(
            &mut st2,
            T0 + 1,
            &[row(11, T0 - 100, 1, Cmd::Request(Bound::Open))],
            &[],
        );
        let mut late = seen("alpha-orch", &[], &[(T0, 1.0)]);
        late.covered_from = Some(T0 + 5);
        tick(&mut st2, T0 + 10, &[], &[late]);
        let fs = tick(&mut st2, T0 + 11, &[row(11, T0 + 11, 2, Cmd::Bare)], &[]);
        let n = notices(&fs);
        assert_eq!(n.len(), 1);
        assert!(
            n[0].partial,
            "a loop that began before the first read says its cost is partial"
        );
    }

    #[test]
    fn a_start_notice_for_a_loop_begun_before_the_first_read_says_so() {
        let mut st = State::default();
        let r = [row(13, T0 - 100, 1, Cmd::Request(Bound::Open))];
        let mut s = seen("alpha-orch", &[(T0 + 6, WISH)], &[]);
        s.covered_from = Some(T0 + 5);
        let fs = tick(&mut st, T0 + 7, &r, &[s]);
        let n = notices(&fs);
        assert_eq!(n.len(), 1, "one start notice");
        assert!(n[0].start && n[0].partial, "{n:?}");
        let (_, happened) = notice_text(n[0], &|t| t.to_string());
        assert!(
            happened.contains("began before the look first read"),
            "the owner is told the start was not read: {happened}"
        );
    }

    #[test]
    fn a_history_row_moved_to_another_session_is_remembered_from_the_earlier_pass() {
        let mut st = State::default();
        let r1 = [row(12, T0, 1, Cmd::Request(Bound::Open))];
        tick(&mut st, T0 + 1, &r1, &[]);
        // the same text is typed later in another session: the row moves to it
        let other = "01a0b9a3-c824-7000-8000-000000000000";
        let r2 = [Row {
            id: 12,
            at: T0 + 100,
            uses: 2,
            session: other.into(),
            cwd: "/x/gizmo".into(),
            cmd: Cmd::Bare,
        }];
        let fs = judge(
            T0 + 101,
            &mut st,
            &r2,
            &[],
            Some(&[SID.to_string(), other.to_string()]),
        );
        assert!(
            st.sessions.contains_key(SID),
            "the earlier session is still known"
        );
        assert!(st.sessions[SID].lp.is_some(), "and its loop is still on");
        assert_eq!(
            st.sessions[other].lp.as_ref().unwrap().kind,
            Kind::Accident,
            "the bare /loop typed there is its own loop"
        );
        assert_eq!(
            st.sessions[SID].lp.as_ref().unwrap().end,
            None,
            "the earlier session's loop is still on"
        );
        assert!(told(&fs).is_empty());
    }

    #[test]
    fn a_row_already_applied_is_not_applied_twice_and_a_future_row_waits() {
        let mut st = State::default();
        let r = [row(13, T0, 1, Cmd::Request(Bound::Open))];
        tick(&mut st, T0 + 1, &r, &[]);
        tick(&mut st, T0 + 2, &r, &[]);
        assert_eq!(st.sessions[SID].lp.as_ref().unwrap().started, T0);
        let future = [row(14, T0 + 500, 1, Cmd::Bare)];
        tick(&mut st, T0 + 10, &future, &[]);
        assert_eq!(
            st.sessions[SID].lp.as_ref().unwrap().end,
            None,
            "a row after now waits for its time"
        );
        tick(&mut st, T0 + 500, &future, &[]);
        assert!(st.sessions[SID].lp.as_ref().unwrap().end.is_some());
    }

    #[test]
    fn a_row_typed_a_month_ago_is_applied_once_and_not_on_every_pass() {
        let mut st = State::default();
        let old = [row(
            21,
            T0 - 31 * 86_400,
            1,
            Cmd::Request(Bound::Secs(86_400)),
        )];
        // its first look: a loop that ended before the look is said of by no one
        let mut first = seen("alpha-orch", &[], &[]);
        first.first = true;
        let fs = tick(&mut st, T0, &old, &[first]);
        assert!(
            notices(&fs).is_empty(),
            "a loop over before the first look is no news"
        );
        // a later pass: the row is not applied again, so its loop does not start and end again
        let again = tick(&mut st, T0 + 300, &old, &[seen("alpha-orch", &[], &[])]);
        assert!(
            notices(&again).is_empty() && taken(&again).is_empty() && told(&again).is_empty(),
            "a row applied on an earlier pass is not applied again: {again:?}"
        );
    }

    #[test]
    fn a_flood_of_one_message_keeps_no_more_than_its_last_hits() {
        let mut st = State::default();
        let msgs: Vec<(i64, u64)> = (0..40).map(|i| (T0 + i, OTHER)).collect();
        tick(&mut st, T0 + 60, &[], &[seen("alpha-orch", &msgs, &[])]);
        let kept = st.sessions[SID].hits.get(&OTHER).map(Vec::len);
        assert_eq!(
            kept,
            Some(HITS_KEPT),
            "the state keeps the last {HITS_KEPT} times a message came, not all forty"
        );
    }

    #[test]
    fn a_session_off_the_roster_is_forgotten_after_three_days_and_a_live_one_never() {
        let mut st = State::default();
        let live = [SID.to_string()];
        judge(
            T0,
            &mut st,
            &[],
            &[seen("alpha-orch", &[(T0, OTHER)], &[])],
            Some(&live),
        );
        let gone: &[String] = &[];
        judge(T0 + 2 * 86_400, &mut st, &[], &[], Some(gone));
        assert!(
            st.sessions.contains_key(SID),
            "kept two days after its last activity"
        );
        judge(T0 + 4 * 86_400, &mut st, &[], &[], Some(gone));
        assert!(
            !st.sessions.contains_key(SID),
            "forgotten four days after it"
        );
        // on the roster and quiet for a week: its read place and prompt are kept, so it is not read as new
        judge(
            T0,
            &mut st,
            &[],
            &[seen("alpha-orch", &[(T0, OTHER)], &[])],
            Some(&live),
        );
        judge(T0 + 7 * 86_400, &mut st, &[], &[], Some(&live));
        assert!(
            st.sessions.contains_key(SID),
            "a live session is kept however quiet"
        );
    }

    #[test]
    fn a_first_look_window_with_no_repeat_takes_no_prompt() {
        let mut st = State::default();
        let r = [row(50, T0, 1, Cmd::Request(Bound::Open))];
        let msgs = [(T0 + 300, OTHER), (T0 + 310, WISH), (T0 + 320, 0x55)];
        let mut s = seen("alpha-orch", &msgs, &[]);
        s.covered_from = Some(T0 + 300);
        s.first = true;
        tick(&mut st, T0 + 330, &r, &[s]);
        assert_eq!(
            st.sessions[SID].prompt,
            Some(OTHER),
            "no message is repeated in the window, so the first one typed is the prompt"
        );
    }

    #[test]
    fn a_key_not_typed_within_the_window_leaves_the_state() {
        let mut st = State::default();
        tick(&mut st, T0, &[], &[seen("alpha-orch", &[(T0, OTHER)], &[])]);
        assert!(st.sessions[SID].hits.contains_key(&OTHER));
        tick(&mut st, T0 + 601, &[], &[]);
        assert!(
            !st.sessions[SID].hits.contains_key(&OTHER),
            "a message not typed within ten minutes is dropped from the state"
        );
    }

    #[test]
    fn a_row_for_a_session_off_the_roster_ends_its_loop_at_once() {
        let mut st = State::default();
        let none: &[String] = &[];
        let r = [row(51, T0, 1, Cmd::Request(Bound::Open))];
        judge(T0 + 1, &mut st, &r, &[], Some(none));
        assert!(
            !st.sessions.contains_key(SID),
            "a loop of a session that is not on the roster is ended and forgotten, not left on"
        );
    }

    #[test]
    fn a_run_count_bound_ends_its_wish_at_its_last_send() {
        let mut st = State::default();
        let r = [row(52, T0, 1, Cmd::Request(Bound::Runs(2)))];
        tick(
            &mut st,
            T0 + 5,
            &r,
            &[seen("alpha-orch", &[(T0 + 2, WISH)], &[])],
        );
        assert_eq!(
            st.sessions[SID].lp.as_ref().unwrap().end,
            None,
            "one send of two"
        );
        tick(
            &mut st,
            T0 + 20,
            &[],
            &[seen("alpha-orch", &[(T0 + 10, WISH)], &[])],
        );
        assert!(
            matches!(st.sessions[SID].lp.as_ref().unwrap().end, Some(End::Bound(t)) if t == T0 + 10),
            "its limit is reached at its last send"
        );
    }

    #[test]
    fn a_loop_off_that_no_message_follows_has_stopped_after_fifteen_minutes() {
        let mut st = State::default();
        let on = [row(53, T0, 1, Cmd::Request(Bound::Open))];
        tick(
            &mut st,
            T0 + 5,
            &on,
            &[seen("alpha-orch", &[(T0 + 2, WISH)], &[])],
        );
        let off = [row(54, T0 + 100, 1, Cmd::Off)];
        tick(&mut st, T0 + 100, &off, &[]);
        tick(&mut st, T0 + 999, &[], &[]);
        assert_eq!(
            st.sessions[SID].lp.as_ref().unwrap().end,
            None,
            "a second short of fifteen minutes"
        );
        tick(&mut st, T0 + 1000, &[], &[]);
        assert!(
            matches!(st.sessions[SID].lp.as_ref().unwrap().end, Some(End::Off(_))),
            "stopped after fifteen minutes with no message"
        );
    }

    #[test]
    fn a_gated_loop_is_neither_told_nor_alarmed_and_gets_its_start_notice() {
        let mut st = State::default();
        let r = [row(55, T0, 1, Cmd::Gated)];
        let msgs: Vec<(i64, u64)> = (1..=4).map(|i| (T0 + 5 * i, WISH)).collect();
        let fs = tick(&mut st, T0 + 25, &r, &[seen("alpha-orch", &msgs, &[])]);
        assert!(
            told(&fs).is_empty(),
            "a gate is not read, so its repeats are not an accident"
        );
        assert!(
            matches!(notices(&fs).as_slice(), [n] if n.start && n.lp.kind == Kind::Gated),
            "its start is the owner's notice"
        );
    }

    #[test]
    fn a_new_loop_typed_on_an_active_one_keeps_its_count() {
        let mut st = State::default();
        let r = [row(56, T0, 1, Cmd::Request(Bound::Open))];
        tick(
            &mut st,
            T0 + 12,
            &r,
            &[seen("alpha-orch", &[(T0 + 5, WISH), (T0 + 10, WISH)], &[])],
        );
        let r2 = [row(57, T0 + 20, 1, Cmd::Bounded(Bound::Secs(3_600)))];
        tick(&mut st, T0 + 21, &r2, &[]);
        let lp = st.sessions[SID].lp.as_ref().unwrap();
        assert_eq!(
            (lp.runs, lp.kind, lp.bound),
            (2, Kind::Accident, Bound::Secs(3_600)),
            "the loop goes on with the new /loop's kind and bound, and keeps its count"
        );
    }

    #[test]
    fn an_accident_gets_no_notice_at_its_start() {
        let mut st = State::default();
        let r = [row(58, T0, 1, Cmd::Bare)];
        let fs = tick(&mut st, T0 + 5, &r, &[seen("alpha-orch", &[], &[])]);
        assert!(
            notices(&fs).is_empty(),
            "an accident is told to core, not to the owner"
        );
    }

    #[test]
    fn a_wish_notice_is_partial_only_when_its_loop_began_before_the_first_read() {
        for (started, partial) in [(T0, true), (T0 + 200, false)] {
            let mut st = State::default();
            let r = [row(59, started, 1, Cmd::Request(Bound::Open))];
            let mut s = seen("alpha-orch", &[(started + 5, WISH)], &[]);
            s.covered_from = Some(T0 + 100);
            s.first = true;
            let fs = tick(&mut st, T0 + 300, &r, &[s]);
            let n = notices(&fs);
            assert_eq!(n.len(), 1, "started and still on: one start notice");
            assert_eq!(n[0].partial, partial, "begun at {started}");
        }
    }

    #[test]
    fn a_word_to_core_is_partial_only_when_its_loop_began_before_the_first_read() {
        for (started, partial) in [(T0, true), (T0 + 200, false)] {
            let mut st = State::default();
            let r = [row(60, started, 1, Cmd::Bare)];
            let msgs: Vec<(i64, u64)> = (1..=3).map(|i| (started + 5 * i, WISH)).collect();
            let mut s = seen("alpha-orch", &msgs, &[]);
            s.covered_from = Some(T0 + 100);
            let fs = tick(&mut st, started + 20, &r, &[s]);
            let t = told(&fs);
            assert_eq!(t.len(), 1, "three repeats are told");
            assert!(
                matches!(t[0].what, What::Loop { partial: p, .. } if p == partial),
                "begun at {started}"
            );
        }
    }

    #[test]
    fn a_burst_word_stays_open_while_its_repeats_go_on() {
        let mut st = State::default();
        let first: Vec<(i64, u64)> = (0..5).map(|i| (T0 + 60 * i, OTHER)).collect();
        assert_eq!(
            told(&tick(
                &mut st,
                T0 + 240,
                &[],
                &[seen("alpha-orch", &first, &[])]
            ))
            .len(),
            1
        );
        let more: Vec<(i64, u64)> = (5..=10).map(|i| (T0 + 60 * i, OTHER)).collect();
        tick(&mut st, T0 + 600, &[], &[seen("alpha-orch", &more, &[])]);
        let fs = tick(&mut st, T0 + 1140, &[], &[]);
        assert!(
            taken(&fs).is_empty(),
            "taken back fifteen minutes after its last repeat, not its first"
        );
    }

    #[test]
    fn a_wish_whose_session_goes_has_its_end_said() {
        let mut st = State::default();
        let r = [row(61, T0, 1, Cmd::Request(Bound::Open))];
        let start = tick(
            &mut st,
            T0 + 5,
            &r,
            &[seen("alpha-orch", &[(T0 + 2, WISH)], &[])],
        );
        assert_eq!(notices(&start).len(), 1, "its start is said");
        let none: &[String] = &[];
        let once = judge(T0 + 10, &mut st, &[], &[], Some(none));
        assert!(
            notices(&once).is_empty(),
            "one pass without it says nothing"
        );
        let end = judge(T0 + 20, &mut st, &[], &[], Some(none));
        let n = notices(&end);
        assert!(
            matches!(n.as_slice(), [e] if !e.start),
            "its end is said once"
        );
        let (_, happened) = notice_text(n[0], &|t| t.to_string());
        assert!(happened.contains("Its session ended"), "{happened}");
    }

    #[test]
    fn a_session_not_read_to_its_end_is_judged_by_no_silence() {
        // a bare /loop and three repeats: an accident, told once
        let mut st = State::default();
        let r = [row(70, T0, 1, Cmd::Bare)];
        let msgs: Vec<(i64, u64)> = (1..=3).map(|i| (T0 + 10 * i, WISH)).collect();
        let fs = tick(&mut st, T0 + 40, &r, &[seen("alpha-orch", &msgs, &[])]);
        assert_eq!(told(&fs).len(), 1);
        // a quarter hour on, the pass did not reach the end of the session: silence is no judgement
        let mut cut = seen("alpha-orch", &[], &[]);
        cut.complete = false;
        let fs = tick(&mut st, T0 + 40 + QUIET + 60, &[], &[cut]);
        assert!(
            taken(&fs).is_empty(),
            "not read to its end: its word stays: {fs:?}"
        );
        // read to its end, the same silence takes the word back
        let fs = tick(&mut st, T0 + 40 + QUIET + 61, &[], &[]);
        assert_eq!(taken(&fs).len(), 1, "read to its end: taken back");
        // and a wish that sent its message is not stopped by a silence the pass did not read to its end
        let mut st = State::default();
        let r = [row(71, T0, 1, Cmd::Request(Bound::Open))];
        tick(
            &mut st,
            T0 + 5,
            &r,
            &[seen("alpha-orch", &[(T0 + 2, WISH)], &[])],
        );
        let mut cut = seen("alpha-orch", &[], &[]);
        cut.complete = false;
        tick(&mut st, T0 + 2 + STOPPED + 10, &[], &[cut]);
        assert_eq!(
            st.sessions[SID].lp.as_ref().unwrap().end,
            None,
            "silent for twelve hours, but not read to its end: not stopped"
        );
    }

    #[test]
    fn a_first_look_gives_a_start_only_while_the_loop_is_news() {
        // the loop's message went out at T0+5: news within RECENT of it, not after
        for (now, said) in [(T0 + 5 + RECENT, true), (T0 + 5 + RECENT + 1, false)] {
            let mut st = State::default();
            let r = [row(72, T0, 1, Cmd::Request(Bound::Open))];
            let mut s = seen("alpha-orch", &[(T0 + 5, WISH)], &[]);
            s.first = true;
            let fs = tick(&mut st, now, &r, &[s]);
            assert_eq!(
                notices(&fs).len(),
                usize::from(said),
                "a first look at {now}: its start is said only while news"
            );
        }
    }

    #[test]
    fn a_refused_word_is_decided_again_on_the_next_pass() {
        let mut st = State::default();
        let r = [row(80, T0, 1, Cmd::Bare)];
        let msgs: Vec<(i64, u64)> = (1..=3).map(|i| (T0 + 10 * i, WISH)).collect();
        let before = st.clone();
        let fs = tick(&mut st, T0 + 40, &r, &[seen("alpha-orch", &msgs, &[])]);
        assert_eq!(told(&fs).len(), 1);
        unsend(&mut st, &before, &fs[0]);
        let fs = tick(&mut st, T0 + 41, &[], &[seen("alpha-orch", &[], &[])]);
        assert_eq!(told(&fs).len(), 1, "the refused word is decided again");
    }

    #[test]
    fn a_refused_burst_take_back_is_decided_again() {
        let mut st = State::default();
        let msgs: Vec<(i64, u64)> = (0..5).map(|i| (T0 + 10 * i, WISH)).collect();
        let fs = tick(&mut st, T0 + 50, &[], &[seen("alpha-orch", &msgs, &[])]);
        assert_eq!(
            told(&fs).len(),
            1,
            "five repeats in ten minutes are a burst"
        );
        let before = st.clone();
        let fs = tick(
            &mut st,
            T0 + 50 + QUIET + 1,
            &[],
            &[seen("alpha-orch", &[], &[])],
        );
        assert_eq!(
            taken(&fs).len(),
            1,
            "quiet for the window takes the word back"
        );
        unsend(&mut st, &before, &fs[0]);
        let fs = tick(
            &mut st,
            T0 + 50 + QUIET + 2,
            &[],
            &[seen("alpha-orch", &[], &[])],
        );
        assert_eq!(
            taken(&fs).len(),
            1,
            "the refused take-back is decided again"
        );
    }

    #[test]
    fn a_refused_start_notice_is_decided_again() {
        let mut st = State::default();
        let r = [row(90, T0, 1, Cmd::Request(Bound::Open))];
        let before = st.clone();
        let fs = tick(
            &mut st,
            T0 + 5,
            &r,
            &[seen("alpha-orch", &[(T0 + 2, WISH)], &[])],
        );
        assert_eq!(notices(&fs).len(), 1, "one start notice");
        unsend(&mut st, &before, &fs[0]);
        let fs = tick(&mut st, T0 + 6, &[], &[seen("alpha-orch", &[], &[])]);
        assert_eq!(notices(&fs).len(), 1, "the refused start is said again");
    }

    #[test]
    fn a_wish_still_on_at_its_first_look_gets_no_start_but_its_end_when_it_ends() {
        let mut st = State::default();
        let r = [row(20, T0 - 1000, 1, Cmd::Request(Bound::Open))];
        let mut s = seen("alpha-orch", &[(T0 - 900, WISH)], &[]);
        s.first = true;
        let fs = tick(&mut st, T0, &r, &[s]);
        assert!(
            notices(&fs).is_empty(),
            "its last send is over ten minutes old: no start: {fs:?}"
        );
        let fs = tick(
            &mut st,
            T0 + 100,
            &[row(20, T0 + 100, 2, Cmd::Bare)],
            &[seen("alpha-orch", &[], &[])],
        );
        let n = notices(&fs);
        assert!(
            matches!(n.as_slice(), [e] if !e.start),
            "its end is said when it ends: {fs:?}"
        );
    }

    #[test]
    fn a_first_look_over_two_passes_with_its_sends_only_in_the_last_gets_no_start_but_its_end() {
        let mut st = State::default();
        let r = [row(21, T0 - 1000, 1, Cmd::Request(Bound::Open))];
        let mut early = seen("alpha-orch", &[], &[]);
        early.first = true;
        early.complete = false;
        let fs = tick(&mut st, T0 - 100, &r, &[early]);
        assert!(
            notices(&fs).is_empty(),
            "an early pass decides nothing: {fs:?}"
        );
        let mut last = seen("alpha-orch", &[(T0 - 900, WISH)], &[]);
        last.first = true;
        let fs = tick(&mut st, T0, &[], &[last]);
        assert!(
            notices(&fs).is_empty(),
            "its last send is over ten minutes old: no start: {fs:?}"
        );
        let fs = tick(
            &mut st,
            T0 + 100,
            &[row(21, T0 + 100, 2, Cmd::Bare)],
            &[seen("alpha-orch", &[], &[])],
        );
        let n = notices(&fs);
        assert!(
            matches!(n.as_slice(), [e] if !e.start),
            "its end is said when it ends: {fs:?}"
        );
    }

    #[test]
    fn a_wish_over_before_its_first_look_says_nothing_even_when_the_look_takes_two_passes() {
        let mut st = State::default();
        let r = [row(22, T0 - 1000, 1, Cmd::Request(Bound::Open))];
        let mut early = seen("alpha-orch", &[], &[]);
        early.first = true;
        early.complete = false;
        tick(&mut st, T0 - 100, &r, &[early]);
        let mut last = seen("alpha-orch", &[(T0 - 900, WISH)], &[]);
        last.first = true;
        let fs = tick(&mut st, T0, &[row(22, T0 - 500, 2, Cmd::Bare)], &[last]);
        assert!(
            notices(&fs).is_empty(),
            "over before its first look: silent: {fs:?}"
        );
    }

    #[test]
    fn a_pass_with_an_unread_roster_is_not_a_second_miss() {
        let mut st = State::default();
        let r = [row(23, T0 - 100, 1, Cmd::Request(Bound::Open))];
        judge(
            T0,
            &mut st,
            &r,
            &[seen("alpha-orch", &[(T0 - 50, WISH)], &[])],
            Some(&[SID.to_string()]),
        );
        let fs = judge(T0 + 10, &mut st, &[], &[], Some(&[]));
        assert!(
            taken(&fs).is_empty() && notices(&fs).is_empty(),
            "one real miss says nothing: {fs:?}"
        );
        let fs = judge(T0 + 20, &mut st, &[], &[], None);
        assert!(fs.is_empty(), "an unread roster says nothing: {fs:?}");
        let fs = judge(
            T0 + 30,
            &mut st,
            &[],
            &[seen("alpha-orch", &[], &[])],
            Some(&[SID.to_string()]),
        );
        assert!(fs.is_empty(), "back on the roster, nothing ended: {fs:?}");
        assert!(st.sessions[SID].lp.as_ref().unwrap().end.is_none());
    }

    #[test]
    fn two_real_misses_with_an_unread_roster_between_them_still_end_the_loop() {
        let mut st = State::default();
        let r = [row(24, T0 - 100, 1, Cmd::Request(Bound::Open))];
        judge(
            T0,
            &mut st,
            &r,
            &[seen("alpha-orch", &[(T0 - 50, WISH)], &[])],
            Some(&[SID.to_string()]),
        );
        judge(T0 + 10, &mut st, &[], &[], Some(&[]));
        judge(T0 + 20, &mut st, &[], &[], None);
        let fs = judge(T0 + 30, &mut st, &[], &[], Some(&[]));
        assert_eq!(
            notices(&fs).len(),
            1,
            "the second real miss ends it: {fs:?}"
        );
        assert!(matches!(
            st.sessions[SID].lp.as_ref().unwrap().end,
            Some(End::Gone(_))
        ));
    }

    #[test]
    fn a_first_look_whose_last_pass_brings_recent_sends_gets_its_start() {
        let mut st = State::default();
        let r = [row(25, T0 - 1000, 1, Cmd::Request(Bound::Open))];
        let mut early = seen("alpha-orch", &[], &[]);
        early.first = true;
        early.complete = false;
        let fs = tick(&mut st, T0 - 100, &r, &[early]);
        assert!(
            notices(&fs).is_empty(),
            "an early pass decides nothing: {fs:?}"
        );
        let mut last = seen("alpha-orch", &[(T0 - 30, WISH)], &[]);
        last.first = true;
        let fs = tick(&mut st, T0, &[], &[last]);
        let n = notices(&fs);
        assert!(
            matches!(n.as_slice(), [e] if e.start),
            "its sends are recent at the last pass, so its start is said: {fs:?}"
        );
    }

    #[test]
    fn a_loop_replaced_in_one_pass_says_its_end_with_its_own_runs_and_then_the_new_start() {
        let mut st = State::default();
        let r1 = [row(30, T0, 1, Cmd::Request(Bound::Open))];
        let fs = tick(
            &mut st,
            T0 + 5,
            &r1,
            &[seen("alpha-orch", &[(T0 + 10, WISH), (T0 + 20, WISH)], &[])],
        );
        assert_eq!(
            notices(&fs).len(),
            1,
            "pass 1: the first loop's start: {fs:?}"
        );
        // pass 2: a bare /loop ends it, and a new request follows inside the same tick
        let rows = [
            row(31, T0 + 100, 2, Cmd::Bare),
            row(32, T0 + 101, 3, Cmd::Request(Bound::Open)),
        ];
        let fs = tick(
            &mut st,
            T0 + 110,
            &rows,
            &[seen("alpha-orch", &[], &[(T0 + 30, 0.5)])],
        );
        let n = notices(&fs);
        assert_eq!(
            n.len(),
            2,
            "the first loop's end, then the second loop's start: {fs:?}"
        );
        assert!(!n[0].start && n[0].lp.started == T0, "{fs:?}");
        let (_, happened) = notice_text(n[0], &|t| t.to_string());
        assert!(
            happened.contains("cost $0.50") && happened.contains("runs from"),
            "its own runs and cost: {happened}"
        );
        assert!(n[1].start && n[1].lp.started == T0 + 101, "{fs:?}");
    }

    #[test]
    fn a_refused_end_is_said_once_when_a_new_loop_comes_before_its_retry() {
        let mut st = State::default();
        let r1 = [row(40, T0, 1, Cmd::Request(Bound::Open))];
        let fs = tick(
            &mut st,
            T0 + 5,
            &r1,
            &[seen("alpha-orch", &[(T0 + 10, WISH)], &[])],
        );
        assert_eq!(notices(&fs).len(), 1);
        let before = st.clone();
        let fs = tick(
            &mut st,
            T0 + 100,
            &[row(41, T0 + 100, 2, Cmd::Bare)],
            &[seen("alpha-orch", &[], &[])],
        );
        assert!(
            matches!(notices(&fs).as_slice(), [e] if !e.start),
            "the end is said: {fs:?}"
        );
        assert!(
            unsend(&mut st, &before, &fs[0]),
            "the refused end goes back"
        );
        let fs = tick(
            &mut st,
            T0 + 200,
            &[row(42, T0 + 200, 3, Cmd::Request(Bound::Open))],
            &[seen("alpha-orch", &[], &[])],
        );
        let n = notices(&fs);
        assert!(
            n.len() == 2 && !n[0].start && n[0].lp.started == T0 && n[1].start,
            "the held end, then the new start: {fs:?}"
        );
        let fs = tick(&mut st, T0 + 210, &[], &[seen("alpha-orch", &[], &[])]);
        assert!(
            notices(&fs).is_empty(),
            "the end is said once, not again: {fs:?}"
        );
    }

    #[test]
    fn the_same_text_typed_again_is_not_taken_for_the_loop_it_replaces() {
        let mut st = State::default();
        let r1 = [row(50, T0, 1, Cmd::Request(Bound::Open))];
        tick(
            &mut st,
            T0 + 5,
            &r1,
            &[seen("alpha-orch", &[(T0 + 10, WISH)], &[])],
        );
        let before = st.clone();
        // the same request is typed again after a bare /loop, and keeps its row
        let rows = [
            row(51, T0 + 100, 2, Cmd::Bare),
            row(50, T0 + 101, 3, Cmd::Request(Bound::Open)),
        ];
        let fs = tick(&mut st, T0 + 110, &rows, &[seen("alpha-orch", &[], &[])]);
        let at = fs
            .iter()
            .position(|f| matches!(f, Finding::Notice(n) if n.start))
            .expect("the second loop's start");
        assert!(
            unsend(&mut st, &before, &fs[at]),
            "the refused start goes back"
        );
        let fs = tick(&mut st, T0 + 120, &[], &[seen("alpha-orch", &[], &[])]);
        assert!(
            matches!(notices(&fs).as_slice(), [e] if e.start && e.lp.started == T0 + 101),
            "its start is said again, once: {fs:?}"
        );
    }

    #[test]
    fn a_state_file_without_the_held_end_field_still_reads() {
        let mut st = State::default();
        let r1 = [row(60, T0, 1, Cmd::Request(Bound::Open))];
        tick(
            &mut st,
            T0 + 5,
            &r1,
            &[seen("alpha-orch", &[(T0 + 10, WISH)], &[])],
        );
        let text = st.to_json();
        assert!(
            text.contains("\"prev\":null"),
            "the field is written as null: {text}"
        );
        let old = text.replacen(",\"prev\":null", "", 1);
        let back = State::from_json(&old);
        assert!(back.sessions[SID].prev.is_none());
        assert_eq!(back.sessions[SID].lp.as_ref().map(|l| l.started), Some(T0));
    }

    #[test]
    fn a_held_end_survives_the_state_file() {
        let mut st = State::default();
        let r1 = [row(61, T0, 1, Cmd::Request(Bound::Open))];
        tick(
            &mut st,
            T0 + 5,
            &r1,
            &[seen("alpha-orch", &[(T0 + 10, WISH)], &[])],
        );
        let before = st.clone();
        let rows = [
            row(62, T0 + 100, 2, Cmd::Bare),
            row(63, T0 + 101, 3, Cmd::Request(Bound::Open)),
        ];
        let fs = tick(&mut st, T0 + 110, &rows, &[seen("alpha-orch", &[], &[])]);
        assert!(unsend(&mut st, &before, &fs[0]), "the first end is refused");
        let back = State::from_json(&st.to_json());
        let held = back.sessions[SID]
            .prev
            .as_ref()
            .map(|l| (l.started, l.said_end));
        assert_eq!(held, Some((T0, false)), "the held end is still held");
    }

    #[test]
    fn a_third_loop_in_one_pass_says_the_held_end_first_and_a_second_refused_end_is_lost() {
        let mut st = State::default();
        let r1 = [row(70, T0, 1, Cmd::Request(Bound::Open))];
        tick(
            &mut st,
            T0 + 5,
            &r1,
            &[seen("alpha-orch", &[(T0 + 10, WISH)], &[])],
        );
        let before = st.clone();
        let rows = [
            row(71, T0 + 100, 2, Cmd::Bare),
            row(72, T0 + 101, 3, Cmd::Request(Bound::Open)),
        ];
        let fs = tick(&mut st, T0 + 110, &rows, &[seen("alpha-orch", &[], &[])]);
        assert_eq!(
            notices(&fs).len(),
            2,
            "pass 2: the first end, the second start: {fs:?}"
        );
        // the first end is refused: it is held again for the next pass
        assert!(unsend(&mut st, &before, &fs[0]));
        let before = st.clone();
        // pass 3: the second loop ends and a third begins: the held first end is said first, then the second's end
        let rows = [
            row(73, T0 + 200, 4, Cmd::Bare),
            row(74, T0 + 201, 5, Cmd::Request(Bound::Open)),
        ];
        let fs = tick(&mut st, T0 + 210, &rows, &[seen("alpha-orch", &[], &[])]);
        let n = notices(&fs);
        assert!(
            n.len() == 3
                && !n[0].start
                && n[0].lp.started == T0
                && !n[1].start
                && n[1].lp.started == T0 + 101
                && n[2].start,
            "the held end first, then the second end, then the third start: {fs:?}"
        );
        // both ends are refused: the first goes back to the held slot, the second cannot, and that loss is reported
        assert!(
            unsend(&mut st, &before, &fs[0]),
            "the first end goes back to the held slot"
        );
        assert!(
            !unsend(&mut st, &before, &fs[1]),
            "the second end cannot go back: it is lost"
        );
        let fs = tick(&mut st, T0 + 220, &[], &[seen("alpha-orch", &[], &[])]);
        assert!(
            matches!(notices(&fs).as_slice(), [e] if !e.start && e.lp.started == T0),
            "the held first end is said on the next pass: {fs:?}"
        );
    }

    #[test]
    fn an_end_already_said_is_not_said_again_when_a_new_loop_comes() {
        let mut st = State::default();
        tick(
            &mut st,
            T0 + 5,
            &[row(80, T0, 1, Cmd::Request(Bound::Open))],
            &[seen("alpha-orch", &[(T0 + 10, WISH)], &[])],
        );
        let fs = tick(
            &mut st,
            T0 + 100,
            &[row(81, T0 + 100, 2, Cmd::Bare)],
            &[seen("alpha-orch", &[], &[])],
        );
        assert!(
            matches!(notices(&fs).as_slice(), [e] if !e.start),
            "the end is said: {fs:?}"
        );
        let fs = tick(
            &mut st,
            T0 + 200,
            &[row(82, T0 + 200, 3, Cmd::Request(Bound::Open))],
            &[seen("alpha-orch", &[], &[])],
        );
        assert!(
            matches!(notices(&fs).as_slice(), [e] if e.start),
            "only the new start, not the old end again: {fs:?}"
        );
    }

    #[test]
    fn a_refused_start_notice_leaves_the_word_sent_in_the_same_pass_open() {
        let mut st = State::default();
        // five repeats of one text within ten minutes, with no loop to explain them: a word to core. In the same pass a
        // loop with its request starts, and its start notice is refused.
        let msgs: Vec<(i64, u64)> = (0..5).map(|i| (T0 + 10 * i, OTHER)).collect();
        let before = st.clone();
        let rows = [row(70, T0 + 100, 1, Cmd::Request(Bound::Open))];
        let fs = tick(&mut st, T0 + 110, &rows, &[seen("alpha-orch", &msgs, &[])]);
        assert_eq!(told(&fs).len(), 1, "the repeats are told: {fs:?}");
        let refused = fs
            .iter()
            .find(|f| matches!(f, Finding::Notice(_)))
            .expect("the loop's start notice");
        assert!(unsend(&mut st, &before, refused), "the notice goes back");
        // the repeats stop: the word told in that pass is taken back, though its notice was refused
        let fs = tick(
            &mut st,
            T0 + 110 + QUIET + 1,
            &[],
            &[seen("alpha-orch", &[], &[])],
        );
        assert_eq!(
            taken(&fs).len(),
            1,
            "taken back when the repeats stop: {fs:?}"
        );
    }

    #[test]
    fn a_loop_whose_start_was_refused_is_told_its_end_when_a_new_loop_replaces_it() {
        let mut st = State::default();
        let r1 = [row(80, T0, 1, Cmd::Request(Bound::Open))];
        let before = st.clone();
        let fs = tick(
            &mut st,
            T0 + 5,
            &r1,
            &[seen("alpha-orch", &[(T0 + 10, WISH)], &[])],
        );
        assert_eq!(notices(&fs).len(), 1, "the start is due: {fs:?}");
        assert!(unsend(&mut st, &before, &fs[0]), "the start is refused");
        // a bare /loop ends that loop, and a new request follows in the same pass: the old loop's end is still told
        let rows = [
            row(81, T0 + 100, 2, Cmd::Bare),
            row(82, T0 + 101, 3, Cmd::Request(Bound::Open)),
        ];
        let fs = tick(&mut st, T0 + 110, &rows, &[seen("alpha-orch", &[], &[])]);
        let n = notices(&fs);
        assert!(
            n.len() == 2
                && !n[0].start
                && n[0].lp.started == T0
                && n[1].start
                && n[1].lp.started == T0 + 101,
            "the old loop's end, then the new loop's start: {fs:?}"
        );
        let (_, happened) = notice_text(n[0], &|t| t.to_string());
        assert!(
            happened.contains("runs from") && happened.contains("cost $"),
            "with its runs and cost: {happened}"
        );
        let fs = tick(&mut st, T0 + 120, &[], &[seen("alpha-orch", &[], &[])]);
        assert!(notices(&fs).is_empty(), "said once: {fs:?}");
    }

    #[test]
    fn a_first_look_finished_in_one_pass_says_nothing_of_two_loops_over_in_its_history() {
        let mut st = State::default();
        let rows = [
            row(90, T0 - 900, 1, Cmd::Request(Bound::Open)),
            row(91, T0 - 800, 2, Cmd::Bare),
            row(92, T0 - 700, 1, Cmd::Request(Bound::Open)),
            row(93, T0 - 600, 2, Cmd::Bare),
        ];
        let mut s = seen("alpha-orch", &[], &[]);
        s.first = true;
        let fs = tick(&mut st, T0, &rows, &[s]);
        assert!(
            fs.is_empty(),
            "loops over in the history of a first look are no news: {fs:?}"
        );
    }

    #[test]
    fn a_first_look_finished_in_one_pass_says_nothing_of_four_loops_over_in_its_history() {
        let mut st = State::default();
        let rows = [
            row(94, T0 - 900, 1, Cmd::Request(Bound::Open)),
            row(95, T0 - 850, 2, Cmd::Bare),
            row(96, T0 - 800, 1, Cmd::Request(Bound::Open)),
            row(97, T0 - 750, 2, Cmd::Bare),
            row(98, T0 - 700, 1, Cmd::Request(Bound::Open)),
            row(99, T0 - 650, 2, Cmd::Bare),
            row(100, T0 - 600, 1, Cmd::Request(Bound::Open)),
            row(101, T0 - 550, 2, Cmd::Bare),
        ];
        let mut s = seen("alpha-orch", &[], &[]);
        s.first = true;
        let fs = tick(&mut st, T0, &rows, &[s]);
        assert!(fs.is_empty(), "four loops over before the look: {fs:?}");
    }

    #[test]
    fn a_first_look_finished_in_one_pass_says_only_the_start_of_a_loop_still_on() {
        let mut st = State::default();
        let rows = [
            row(130, T0 - 900, 1, Cmd::Request(Bound::Open)),
            row(131, T0 - 800, 2, Cmd::Bare),
            row(132, T0 - 300, 1, Cmd::Request(Bound::Open)),
        ];
        let mut s = seen("alpha-orch", &[], &[]);
        s.first = true;
        let fs = tick(&mut st, T0, &rows, &[s]);
        let n = notices(&fs);
        assert!(
            matches!(n.as_slice(), [e] if e.start && e.lp.started == T0 - 300),
            "the loop still on is news, the loop over before is not: {fs:?}"
        );
    }

    #[test]
    fn a_first_look_over_two_passes_says_nothing_of_loops_over_in_its_history() {
        let mut st = State::default();
        let mut early = seen("alpha-orch", &[], &[]);
        early.first = true;
        early.complete = false;
        let fs = tick(
            &mut st,
            T0 - 100,
            &[
                row(120, T0 - 900, 1, Cmd::Request(Bound::Open)),
                row(121, T0 - 800, 2, Cmd::Bare),
            ],
            &[early],
        );
        assert!(
            notices(&fs).is_empty(),
            "an early pass decides nothing: {fs:?}"
        );
        let mut last = seen("alpha-orch", &[], &[]);
        last.first = true;
        let fs = tick(
            &mut st,
            T0,
            &[
                row(122, T0 - 700, 1, Cmd::Request(Bound::Open)),
                row(123, T0 - 600, 2, Cmd::Bare),
            ],
            &[last],
        );
        assert!(fs.is_empty(), "over before the look ends: {fs:?}");
    }

    #[test]
    fn a_loop_started_after_a_first_look_has_its_end_told_when_a_new_loop_replaces_it() {
        let mut st = State::default();
        let mut look = seen("alpha-orch", &[], &[]);
        look.first = true;
        tick(
            &mut st,
            T0 - 100,
            &[
                row(140, T0 - 900, 1, Cmd::Request(Bound::Open)),
                row(141, T0 - 800, 2, Cmd::Bare),
            ],
            &[look],
        );
        let fs = tick(
            &mut st,
            T0,
            &[row(142, T0 - 30, 1, Cmd::Request(Bound::Open))],
            &[seen("alpha-orch", &[(T0 - 20, WISH)], &[])],
        );
        assert!(
            matches!(notices(&fs).as_slice(), [e] if e.start && e.lp.started == T0 - 30),
            "its start is told: {fs:?}"
        );
        let rows = [
            row(143, T0 + 10, 2, Cmd::Bare),
            row(144, T0 + 11, 3, Cmd::Request(Bound::Open)),
        ];
        let fs = tick(&mut st, T0 + 20, &rows, &[seen("alpha-orch", &[], &[])]);
        let n = notices(&fs);
        assert!(
            n.len() == 2
                && !n[0].start
                && n[0].lp.started == T0 - 30
                && n[1].start
                && n[1].lp.started == T0 + 11,
            "its end, then the new loop's start: {fs:?}"
        );
    }

    #[test]
    fn a_loop_met_as_history_of_an_unnamed_session_is_not_told_once_the_session_is_named() {
        let mut st = State::default();
        let mut unnamed = seen("", &[], &[]);
        unnamed.first = true;
        tick(
            &mut st,
            T0,
            &[
                row(150, T0 - 900, 1, Cmd::Request(Bound::Open)),
                row(151, T0 - 800, 2, Cmd::Bare),
            ],
            &[unnamed],
        );
        // the state is saved and read back between the passes
        let mut st = State::from_json(&st.to_json());
        // the session is named, and a new loop replaces the one met as history
        let fs = tick(
            &mut st,
            T0 + 50,
            &[row(152, T0 + 40, 1, Cmd::Request(Bound::Open))],
            &[seen("alpha-orch", &[], &[])],
        );
        let n = notices(&fs);
        assert!(
            matches!(n.as_slice(), [e] if e.start && e.lp.started == T0 + 40),
            "only the new loop's start: {fs:?}"
        );
    }

    #[test]
    fn a_loop_of_an_unnamed_session_is_not_told_its_end_once_the_session_is_named() {
        let mut st = State::default();
        tick(
            &mut st,
            T0 - 100,
            &[row(170, T0 - 300, 1, Cmd::Request(Bound::Open))],
            &[seen("", &[], &[])],
        );
        // a bare /loop ends it and a new request replaces it, the session still with no name: nothing is said
        let fs = tick(
            &mut st,
            T0,
            &[
                row(171, T0 - 200, 2, Cmd::Bare),
                row(172, T0 - 150, 3, Cmd::Request(Bound::Open)),
            ],
            &[seen("", &[], &[])],
        );
        assert!(
            fs.is_empty(),
            "nothing is said of an unnamed session: {fs:?}"
        );
        // the session is named: only the new loop's start is news
        let fs = tick(&mut st, T0 + 10, &[], &[seen("alpha-orch", &[], &[])]);
        let n = notices(&fs);
        assert!(
            matches!(n.as_slice(), [e] if e.start && e.lp.started == T0 - 150),
            "only the new loop's start: {fs:?}"
        );
    }

    #[test]
    fn a_state_file_from_before_the_history_field_reads_a_loop_of_an_open_look_as_history() {
        let mut st = State::default();
        let mut early = seen("alpha-orch", &[], &[]);
        early.first = true;
        early.complete = false;
        tick(
            &mut st,
            T0 - 100,
            &[
                row(160, T0 - 900, 1, Cmd::Request(Bound::Open)),
                row(161, T0 - 800, 2, Cmd::Bare),
            ],
            &[early],
        );
        let old = st
            .to_json()
            .replace(",\"history\":true", "")
            .replace(",\"history\":false", "");
        assert!(!old.contains("\"history\""), "{old}");
        let mut st = State::from_json(&old);
        let mut last = seen("alpha-orch", &[], &[]);
        last.first = true;
        let fs = tick(
            &mut st,
            T0,
            &[
                row(162, T0 - 700, 1, Cmd::Request(Bound::Open)),
                row(163, T0 - 600, 2, Cmd::Bare),
            ],
            &[last],
        );
        assert!(
            fs.is_empty(),
            "the loop was met during the open look: {fs:?}"
        );
    }

    #[test]
    fn a_session_waiting_for_its_turn_says_so_in_the_state_and_reads_back() {
        let mut st = State::default();
        st.sessions.insert(
            SID.into(),
            Sess {
                label: "alpha-orch".into(),
                file: "/x/s.jsonl".into(),
                offset: 4_096,
                waiting: Some(Wait::Mid),
                ..Sess::default()
            },
        );
        let text = st.to_json();
        assert!(text.contains("\"waiting\":\"mid\""), "{text}");
        assert_eq!(State::from_json(&text), st, "the state reads back whole");
    }

    #[test]
    fn a_state_file_from_before_the_waiting_field_reads_with_no_session_waiting() {
        let mut st = State::default();
        st.sessions.insert(
            SID.into(),
            Sess {
                label: "alpha-orch".into(),
                offset: 4_096,
                ..Sess::default()
            },
        );
        let text = st.to_json();
        assert!(
            text.contains("\"waiting\":null"),
            "the field is written as null: {text}"
        );
        let old = text.replacen(",\"waiting\":null", "", 1);
        let back = State::from_json(&old);
        assert_eq!(back.sessions[SID].waiting, None);
        assert_eq!(back.sessions[SID].offset, 4_096);
    }

    #[test]
    fn state_round_trips_through_its_file_and_keeps_no_text() {
        let mut st = State::default();
        let r = [row(15, T0, 1, Cmd::Request(Bound::Secs(3_600)))];
        let msgs: Vec<(i64, u64)> = (0..3).map(|i| (T0 + 5 + i, WISH)).collect();
        tick(
            &mut st,
            T0 + 6,
            &r,
            &[seen("alpha-orch", &msgs, &[(T0 + 7, 0.1)])],
        );
        let text = st.to_json();
        assert_eq!(State::from_json(&text), st);
        assert_eq!(State::from_json("not json"), State::default());
    }

    #[test]
    fn the_word_for_a_loop_names_the_form_it_is_and_never_a_message() {
        let t = Told {
            fp: fp_of(SID),
            ws: "sandbox".into(),
            label: "gizmo-orch".into(),
            version: "19.8.8".into(),
            what: What::Loop {
                started: T0,
                runs: 12,
                cost: 3.1,
                partial: false,
            },
        };
        let text = tell_text(&t, &when);
        assert!(text.contains("12 times") && text.contains("$3.10") && text.contains("bare /loop"));
        assert!(!text.contains("has stopped") && !text.contains("turned off"));
    }
}
