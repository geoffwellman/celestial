//! `cel inbox watch` and `cel inbox wait`: one process each, asleep in the
//! kernel until the mailbox is written (inotify), the parent exits (pidfd)
//! or INT/TERM arrives (signalfd). Neither polls nor starts processes.

use crate::ident::{alias_norm, env, registry_file, state_dir, with_extra, Ctx};
use crate::mail;
use crate::sys::{self, Fd, Parent};
use crate::{die, Arg, Args};
use cel_format::json::{self, Value};
use cel_format::lock;
use cel_format::mailboxes::{clocks, named_error, Follow, Trouble};
use std::fs::File;
use std::io::Write;
use std::os::unix::fs::MetadataExt;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

fn runtime_dir() -> String {
    env("XDG_RUNTIME_DIR")
        .or_else(|| env("TMPDIR"))
        .unwrap_or_else(|| "/tmp".into())
}

/// One mailbox followed from where it ended when the watch began. `said` is the
/// trouble the watch has told, since when, until the mailbox reads again.
struct Followed {
    ws: String,
    follow: Box<dyn Follow>,
    said: Option<SystemTime>,
}

/// How long a mailbox may be unreadable before a watch or a wait says so: a minute
/// (CEL_INBOX_TROUBLE_SECS, for tests). Longer than every lock and commit wait cel makes:
/// the store's BUSY is 30 seconds, so a writer that holds the store that long is waited
/// for, and is never reported.
fn trouble_limit() -> Duration {
    Duration::from_secs_f64(secs_env("CEL_INBOX_TROUBLE_SECS", 60.0).max(0.0))
}

/// How long ago a trouble began, on the monotonic clock: the limits run on it, so a jump of
/// the wall clock moves no limit (the words alone carry the wall clock).
fn elapsed(since: Instant) -> Duration {
    Instant::now().saturating_duration_since(since)
}

/// A moment as the local time says it, in `date -Is` form.
fn since_text(since: SystemTime) -> String {
    let secs = since
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as i64;
    cel_format::time::iso_local(secs)
}

/// What a trouble says: the mailbox, what the system said of its file, since when. A cursor's
/// trouble is one reader's: the steward, which reads mailboxes, does not see it.
fn trouble_text(ws: &str, t: &Trouble) -> String {
    if t.reason.contains(".cursor: ") {
        return format!(
            "a cursor in {ws} cannot be read: {}; since {}; it goes on trying. Core is not told of a cursor: tell root with cel inbox send",
            t.reason,
            since_text(t.wall)
        );
    }
    format!(
        "the mailbox of {ws} cannot be read: {}; since {}; it goes on trying, and if it lasts ten minutes core is told",
        t.reason,
        since_text(t.wall)
    )
}

/// What a list that cannot be read says: its file, why, since when; it goes on trying.
fn list_trouble(file: &Path, why: &str, since: SystemTime) -> String {
    format!(
        "the list of workspaces cannot be read: {}: {why}; since {}; it goes on trying, and follows every workspace once it reads",
        file.display(),
        since_text(since)
    )
}

/// What the end of a told trouble says: the mailbox reads again, or it is no longer
/// there. A missing mailbox reads as one with no mail, and must not be called readable.
fn over_text(ctx: &Ctx, ws: &str, since: SystemTime) -> (bool, String) {
    let there = ctx.mail.exists(ws);
    let now = if there {
        "can be read again"
    } else {
        "is gone"
    };
    let since = since_text(since);
    let text = format!("the mailbox of {ws} {now} (it could not be read since {since})");
    (there, text)
}

/// Says a mailbox's trouble once it has lasted `limit`, and that it can be read again
/// once it was said. Called before the follow's own lines are written, so the again
/// line comes before the mail that came meanwhile.
fn tell(ctx: &Ctx, f: &mut Followed, limit: Duration) {
    match (f.follow.trouble(), f.said) {
        (Some(t), None) if elapsed(t.since) >= limit => {
            sys::out(format!("cel inbox watch: {}.\n", trouble_text(&f.ws, &t)).as_bytes());
            f.said = Some(t.wall);
        }
        (None, Some(since)) => {
            let (there, over) = over_text(ctx, &f.ws, since);
            let then = if there {
                " What came meanwhile follows."
            } else {
                ""
            };
            sys::out(format!("cel inbox watch: {over}.{then}\n").as_bytes());
            f.said = None;
        }
        _ => {}
    }
}

/// How long a registry that could not be read is left before it is read again: a second
/// at first, and at most this.
const REGISTRY_PAUSE: Duration = Duration::from_secs(60);

/// The registry under a watch of every workspace, so that one added is followed and one
/// removed is let go while the watch runs. Its file is asked for its times on each wake,
/// one stat, and read again only when they moved. No wake is made for it: all mailboxes
/// are in the one folder the watch sleeps on, so the first message to a new workspace
/// wakes the watch, which finds the workspace before it looks for mail.
struct Listed {
    file: PathBuf,
    mark: Option<[i64; 6]>,
    unread: Option<Unread>,
    /// The list could not be read when the watch began, and has not been read since: the
    /// trouble, from when. Said once, when it has lasted the trouble limit.
    start: Option<Started>,
    /// The list reads again after its trouble was said: when the trouble began, for the words.
    again: Option<SystemTime>,
}

/// A list that could not be read when its watch began: when that was, and whether it is said.
struct Started {
    began: Instant,
    wall: SystemTime,
    said: bool,
}

/// A change of the registry that could not be read yet.
struct Unread {
    since: String,
    at: Instant,
    pause: Duration,
}

impl Listed {
    /// The registry as it is now, and the watch's first look at its names. Taken before they are
    /// read, so a change between the two is seen on the first look. A list that cannot be read
    /// yet is looked at again after a second, as a change that cannot be read is (see `changed`),
    /// and is said once if it lasts; the mail sent meanwhile is followed from `begin`, the moment
    /// the watch promises to begin at (see `--parent` in `watch`), or from now without one.
    fn new(ctx: &Ctx, begin: Option<&str>) -> Listed {
        let file = registry_file();
        let mark = Listed::mark(&file);
        let mut l = Listed {
            file,
            mark,
            unread: None,
            start: None,
            again: None,
        };
        if ctx.registry_known().is_none() {
            let now = Instant::now();
            l.unread = Some(Unread {
                since: begin.map_or_else(cel_format::follow::id_now, str::to_string),
                at: now + Duration::from_secs(1),
                pause: Duration::from_secs(1),
            });
            l.start = Some(Started {
                began: now,
                wall: SystemTime::now(),
                said: false,
            });
        }
        l
    }

    fn mark(file: &Path) -> Option<[i64; 6]> {
        let m = std::fs::metadata(file).ok()?;
        Some([
            m.ino() as i64,
            m.len() as i64,
            m.mtime(),
            m.mtime_nsec(),
            m.ctime(),
            m.ctime_nsec(),
        ])
    }

    /// The names the registry lists since it changed, and the moment of the change as a
    /// message id; None when it did not change, or cannot be read. A registry that cannot
    /// be read changes nothing: it is read again in a while, from the moment it changed.
    fn changed(&mut self, ctx: &Ctx) -> Option<(Vec<String>, String)> {
        let mark = Listed::mark(&self.file);
        let due = self.unread.as_ref().is_some_and(|u| u.at <= Instant::now());
        if mark == self.mark && !due {
            return None;
        }
        self.mark = mark;
        let last = self.unread.take();
        // The change time, which nobody can set back as `cp -p` sets the other one.
        let since = match (&last, mark) {
            (Some(u), _) => u.since.clone(),
            (None, Some(m)) => format!("{}{:09}", m[4], m[5]),
            (None, None) => cel_format::follow::id_now(),
        };
        if let Some(names) = ctx.registry_now() {
            if let Some(s) = self.start.take() {
                if s.said {
                    self.again = Some(s.wall);
                }
            }
            return Some((names, since));
        }
        let pause = last.map_or(Duration::from_secs(1), |u| {
            (u.pause * 2).min(REGISTRY_PAUSE)
        });
        self.unread = Some(Unread {
            since,
            at: Instant::now() + pause,
            pause,
        });
        None
    }

    /// How long until the list is looked at again, or until a list that cannot be read is due to
    /// be said (`limit` after it began); None when neither is pending.
    fn again_in(&self, limit: Duration) -> Option<Duration> {
        let pause = self
            .unread
            .as_ref()
            .map(|u| u.at.saturating_duration_since(Instant::now()));
        let said = self
            .start
            .as_ref()
            .filter(|s| !s.said)
            .map(|s| limit.saturating_sub(elapsed(s.began)));
        [pause, said].into_iter().flatten().min()
    }

    /// What the list has to say now, once: that it cannot be read, when that has lasted `limit`
    /// since the watch began; that it can be read again, once it was said. None when nothing.
    fn tell(&mut self, ctx: &Ctx, limit: Duration) -> Option<String> {
        if let Some(s) = self.start.as_mut() {
            if !s.said && elapsed(s.began) >= limit {
                s.said = true;
                let why = list_trouble(&self.file, &ctx.registry_why(), s.wall);
                return Some(format!("cel inbox watch: {why}.\n"));
            }
        }
        let since = self.again.take()?;
        Some(format!(
            "cel inbox watch: the list of workspaces can be read again (it could not be read since {}); it follows every registered workspace now.\n",
            since_text(since)
        ))
    }
}

/// Follows `names` and nothing else. One that is new is followed from `since`: what was
/// sent to it from then on is announced, and nothing from before. One that is gone is let
/// go without a word, whatever its mailbox had last said.
fn refollow(ctx: &Ctx, followed: &mut Vec<Followed>, names: Vec<String>, since: &str) {
    followed.retain(|f| names.contains(&f.ws));
    for ws in names {
        if followed.iter().any(|f| f.ws == ws) {
            continue;
        }
        let mut follow = ctx.mail.follow(&ws);
        follow.begin_at(since);
        followed.push(Followed {
            ws,
            follow,
            said: None,
        });
    }
}

/// What an every-watch follows, said in its lock: the file it already holds for its parent. The
/// first line is `follows`, then one workspace a line. A lock that does not begin so (a watch
/// from before this, which keeps nothing in its lock) says nothing, and is not judged.
fn say_follows(lock: Option<&mut File>, followed: &[Followed]) {
    let Some(f) = lock else { return };
    let mut body = String::from("follows\n");
    for x in followed {
        body.push_str(&x.ws);
        body.push('\n');
    }
    let _ = f.set_len(0);
    let _ = f.write_all(body.as_bytes());
}

/// The record a wait keeps of the trouble it has told: its moment, in cel's state
/// folder (never the inbox folder), one file per reader and workspace.
fn trouble_record(ws: &str, who: &str) -> PathBuf {
    state_dir()
        .join("inbox-trouble")
        .join(format!("{}.{}", alias_norm(ws), alias_norm(who)))
}

/// How long a record of a told trouble may stand: a day (see `read_record`).
const RECORD_DAY: Duration = Duration::from_secs(86_400);

/// What the workspace's mail files are, for a record of a told trouble: a repair and a new break
/// of the file at fault change it, even a repair that puts the old mode back. The store's file
/// where the store holds the mail (its mailbox file is closed then, and a look by the steward
/// moves that one's change time); else the mailbox file and the store's, since a store that says
/// nothing leaves the mailbox file as the answer to where the mail is.
fn mailbox_fp(ctx: &Ctx, ws: &str) -> String {
    let path = ctx.mail.path(ws);
    let db = path.with_file_name(format!("{ws}.db"));
    if path == db {
        return file_fp(&db, true);
    }
    format!("{},{}", file_fp(&path, false), file_fp(&db, true))
}

/// One file's inode, mode and change time; `-` when it is not there. Without `writes`, a change
/// time that is the time of the last write is left out: a chmod moves the change time alone, and
/// a line added moves both. New mail is no repair, and must not tell a cursor's trouble again.
fn file_fp(p: &Path, writes: bool) -> String {
    let Ok(m) = std::fs::metadata(p) else {
        return "-".to_string();
    };
    let changed = (m.ctime(), m.ctime_nsec());
    if !writes && changed == (m.mtime(), m.mtime_nsec()) {
        return format!("{}:{:o}", m.ino(), m.mode());
    }
    format!("{}:{:o}:{}.{:09}", m.ino(), m.mode(), changed.0, changed.1)
}

/// `who` has read its mail in `ws`: a trouble a wait told it of is over, and the next one is new,
/// whatever the files look like.
pub(crate) fn trouble_over(ws: &str, who: &str) {
    let _ = std::fs::remove_file(trouble_record(ws, who));
}

/// The moment a told trouble began, and the mailbox as it was when told, from a record less than a
/// day old. An older record, or one whose moment is in the future (the clock went back), is removed:
/// a record can never silence a reader for good.
fn read_record(p: &Path) -> Option<(SystemTime, String)> {
    let text = std::fs::read_to_string(p).ok()?;
    let mut fields = text.split_whitespace();
    let secs: u64 = fields.next()?.parse().ok()?;
    let fp = fields.next().unwrap_or("").to_string();
    let since = UNIX_EPOCH + Duration::from_secs(secs);
    let young = SystemTime::now()
        .duration_since(since)
        .is_ok_and(|age| age < RECORD_DAY);
    if young {
        return Some((since, fp));
    }
    let _ = std::fs::remove_file(p);
    None
}

fn write_record(p: &Path, since: SystemTime, fp: &str) {
    let secs = since
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    if let Some(dir) = p.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    let _ = std::fs::write(p, format!("{secs} {fp}\n"));
}

/// jq's `@tsv` for one field.
fn tsv(v: Option<&Value>) -> String {
    let s = match v {
        None | Some(Value::Null) => return String::new(),
        Some(Value::Str(s)) => s.clone(),
        Some(o) => o.compact(),
    };
    let mut o = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '\\' => o.push_str("\\\\"),
            '\t' => o.push_str("\\t"),
            '\n' => o.push_str("\\n"),
            '\r' => o.push_str("\\r"),
            c => o.push(c),
        }
    }
    o
}

/// `IFS=$'\t' read -r a b c d rest`: tabs are IFS whitespace, so empty
/// fields vanish; the last variable takes what is left.
fn read_tab_fields(line: &str, n: usize) -> Vec<String> {
    let mut out = Vec::new();
    let mut rest = line.trim_matches('\t');
    while out.len() + 1 < n {
        match rest.find('\t') {
            Some(i) => {
                out.push(rest[..i].to_string());
                rest = rest[i..].trim_start_matches('\t');
            }
            None => {
                out.push(rest.to_string());
                rest = "";
            }
        }
    }
    out.push(rest.to_string());
    out
}

/// The watcher's line for one record, or None when it is not for `who`.
/// Returns (line, kind, from, ws, message, route).
fn render(raw: &[u8], who: &str, file_ws: &str, single: bool) -> Option<(String, [String; 5])> {
    let m = json::parse_object(&String::from_utf8_lossy(raw))?;
    if m.get_str("kind") == Some("resolution") {
        return None;
    }
    let to = m.get("to");
    if to != Some(&Value::str(who)) && to != Some(&Value::str("all")) {
        return None;
    }
    let people = match m.get("route").and_then(|r| r.get("people")) {
        Some(Value::Arr(a)) => a.iter().map(|p| tsv(Some(p))).collect::<Vec<_>>().join(","),
        _ => String::new(),
    };
    let msg = match m.get("message") {
        Some(v) if v.truthy() => v.interp(),
        _ => String::new(),
    }
    .replace('\n', " ");
    let row = format!(
        "w:{file_ws}\t{}\t{}\tr:{people}\t{}",
        tsv(m.get("kind")),
        tsv(m.get("from")),
        tsv(Some(&Value::Str(msg)))
    );
    let f = read_tab_fields(&row, 5);
    let ws = f[0].strip_prefix("w:").unwrap_or(&f[0]).to_string();
    let route = f[3].strip_prefix("r:").unwrap_or(&f[3]).to_string();
    let prefix = if single {
        String::new()
    } else {
        format!("[{ws}] ")
    };
    let line = format!(
        "{prefix}INBOX {} from {}: {}  (cel inbox read --for {who})\n",
        f[1], f[2], f[4]
    );
    Some((line, [f[1].clone(), f[2].clone(), ws, f[4].clone(), route]))
}

/// A decision must not wait for the operator to change tabs: the kinds
/// that block someone also raise a desktop notice. Best-effort, and never
/// in the watcher's way: each notice is a child in its own process group,
/// started and left to run while the watcher keeps listening for mail, its
/// parent and INT/TERM; one still running after NOTICE_SECS is killed with
/// its group.
struct Notices(Vec<(std::process::Child, Instant)>);

const NOTICE_SECS: u64 = 20;

/// The shell's `_inbox_notify`: the route check and the herdr call, as
/// they were.
const NOTIFY_SH: &str = r#"if [ -n "$5" ]; then
  . "$L/registry.sh"; . "$L/workspace.sh"
  d="$(registry_path "$3" 2>/dev/null || true)"; me="$([ -z "$d" ] || ws_me "$d")"
  [ -z "$me" ] || [[ ",$5," == *",$me,"* ]] || exit 0
fi
exec herdr notification show "$1 from $2 ($3)" --body "$(printf '%.120s' "$4")""#;

impl Notices {
    fn raise(&mut self, kind: &str, from: &str, ws: &str, msg: &str, route: &str) {
        if std::env::var("CEL_INBOX_NOTIFY").as_deref() == Ok("0")
            || std::env::var("HERDR_ENV").as_deref() != Ok("1")
            || !sys::have("herdr")
        {
            return;
        }
        let root = std::env::var("CEL_ROOT").unwrap_or_default();
        let child = sys::command("bash")
            .arg("-c")
            .arg(format!(
                "L={}/lib; {NOTIFY_SH}",
                crate::ident::shell_quote(&root)
            ))
            .args(["cel-inbox", kind, from, ws, msg, route])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .process_group(0)
            .spawn();
        if let Ok(c) = child {
            self.0.push((c, Instant::now()));
        }
    }

    /// Reaps the finished, kills (with their groups) the overdue.
    fn tend(&mut self) {
        self.0.retain_mut(|(c, at)| {
            if matches!(c.try_wait(), Ok(Some(_))) {
                return false;
            }
            if at.elapsed() >= Duration::from_secs(NOTICE_SECS) {
                sys::kill_group(c.id() as i32);
                let _ = c.wait();
                return false;
            }
            true
        });
    }

    /// How long the watcher may sleep before tending them again.
    fn next(&self) -> Duration {
        if self.0.is_empty() {
            Duration::from_secs(3600)
        } else {
            Duration::from_millis(500)
        }
    }
}

impl Drop for Notices {
    /// A watch that ends takes its unfinished notices with it.
    fn drop(&mut self) {
        for (c, _) in self.0.iter_mut() {
            if !matches!(c.try_wait(), Ok(Some(_))) {
                sys::kill_group(c.id() as i32);
                let _ = c.wait();
            }
        }
    }
}

fn secs_env(k: &str, default: f64) -> f64 {
    std::env::var(k)
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(default)
}

/// What woke a wait.
enum Woke {
    Mail,
    Parent,
    Signal,
    Timeout,
}

/// Sleeps until a mailbox write (when `ino` watches one), the parent's
/// exit, INT/TERM or `timeout`.
fn sleep_for(ino: Option<&Fd>, sig: &Fd, parent: &Option<Parent>, timeout: Duration) -> Woke {
    let mut fds = vec![sig.0];
    let mut step = timeout;
    match parent {
        Some(Parent::Fd(p)) => fds.push(p.0),
        Some(Parent::Poll(_)) => {
            step = step.min(Duration::from_secs_f64(secs_env(
                "CEL_WATCH_PARENT_POLL",
                5.0,
            )))
        }
        _ => {}
    }
    let pidfd = fds.len() == 2;
    if let Some(i) = ino {
        fds.push(i.0);
    }
    let ms = i32::try_from(step.as_millis()).unwrap_or(i32::MAX);
    let r = sys::wait_readable(&fds, ms);
    if r[0] {
        return Woke::Signal;
    }
    if pidfd && r[1] {
        return Woke::Parent;
    }
    if let Some(Parent::Poll(pid)) = parent {
        if !sys::alive(*pid) {
            return Woke::Parent;
        }
    }
    if let Some(i) = ino {
        if r[fds.len() - 1] {
            i.drain();
            return Woke::Mail;
        }
    }
    Woke::Timeout
}

pub fn watch(ctx: &Ctx, args: &[String]) -> i32 {
    // INT/TERM end the watch with 130 from its first moment, however early.
    let Ok(sig) = sys::signals() else { return 1 };
    let mut a = Args::new("watch", args);
    let (mut ws, mut who, mut every, mut parent) = ("", String::new(), false, "");
    loop {
        match a.next() {
            Arg::End => break,
            Arg::Flag("--workspace") => match a.value("--workspace") {
                Ok(v) => ws = v,
                Err(rc) => return rc,
            },
            Arg::Flag("--all-workspaces") => every = true,
            Arg::Flag("--for") => match a.value("--for") {
                Ok(v) => who = alias_norm(v),
                Err(rc) => return rc,
            },
            Arg::Flag("--parent") => match a.value("--parent") {
                Ok(v) => parent = v,
                Err(rc) => return rc,
            },
            Arg::Flag(x) => return a.unknown(x),
        }
    }
    if who.is_empty() {
        who = ctx.me().to_string();
    }
    if let Some(e) = ctx.for_refused("watch", &who) {
        return crate::die(&e);
    }
    // ONE WATCH PER PARENT AND READER, by a lock: a short wait covers the
    // old watcher still exiting; anything holding it after that is a live
    // duplicate, and this one exits quietly.
    let mut lock_file: Option<File> = if parent.is_empty() {
        None
    } else {
        let p = PathBuf::from(runtime_dir())
            .join("cel-inbox-watch")
            .join(format!("{}.{parent}.lock", alias_norm(&who)));
        match lock::open_append(&p) {
            Ok(f) => {
                let wait =
                    Duration::from_secs_f64(secs_env("CEL_INBOX_WATCH_LOCK_WAIT", 1.0).max(0.0));
                if !lock::lock_within(&f, wait).unwrap_or(false) {
                    return 0;
                }
                Some(f)
            }
            Err(_) => None,
        }
    };
    // With --parent the watch begins at the moment its process started, not at the
    // moment it reads the mail: a hook counts the mail as it starts the watch, so a
    // message that lands between is new, and is announced once. That holds for a
    // workspace it can only follow later, when the list reads, as for the others.
    let begin = if parent.is_empty() {
        None
    } else {
        sys::process_start_id()
    };
    let mut listed =
        (every && ctx.sandbox_ws().is_none()).then(|| Listed::new(ctx, begin.as_deref()));
    let (names, single) = if every {
        (ctx.every_ws(ws), false)
    } else {
        (vec![ctx.ws(ws)], true)
    };
    let mut followed: Vec<Followed> = Vec::new();
    let mut dirs: Vec<PathBuf> = Vec::new();
    for n in &names {
        // Nothing is made for a name: a watch of an unknown workspace waits for
        // its mail, as a file does. A refused workspace is said once, and waited
        // for: it is followed from the end of its mail once it can be read.
        followed.push(Followed {
            ws: n.clone(),
            follow: ctx.mail.follow(n),
            said: None,
        });
        dirs.push(ctx.mail.wake_dir(n));
    }
    if let Some(start) = &begin {
        for f in followed.iter_mut() {
            f.follow.begin_at(start);
        }
    }
    // A watch of the registry is woken by the folder all mail is in, whichever workspaces it
    // follows now: a workspace the list names later has its mail woken on from the moment it is
    // followed, and a list that cannot be read yet leaves nothing to follow.
    if listed.is_some() {
        dirs.push(ctx.dir.clone());
    }
    dirs.sort();
    dirs.dedup();
    if followed.is_empty() && listed.is_none() {
        return 0;
    }
    if every {
        say_follows(lock_file.as_mut(), &followed);
    }
    let parent = match parent.parse::<i32>() {
        _ if parent.is_empty() => None,
        Ok(pid) => Some(sys::follow(pid)),
        // a parent that is not a pid is a process tail cannot follow
        Err(_) => Some(Parent::Gone),
    };
    if matches!(parent, Some(Parent::Gone)) {
        return 0;
    }
    let limit = trouble_limit();
    let mut notices = Notices(Vec::new());
    dirs.iter().for_each(|d| make_wake_dir(d));
    let Ok(ino) = sys::inotify(&dirs.iter().map(PathBuf::as_path).collect::<Vec<_>>()) else {
        return 1;
    };
    loop {
        if let Some(l) = listed.as_mut() {
            if let Some((names, since)) = l.changed(ctx) {
                refollow(ctx, &mut followed, with_extra(names, ws), &since);
                say_follows(lock_file.as_mut(), &followed);
            }
            if let Some(text) = l.tell(ctx, limit) {
                sys::out(text.as_bytes());
            }
        }
        for f in followed.iter_mut() {
            let mut raws = f.follow.new_lines();
            // It could not tell where it was: what is still unread for its
            // reader is announced, rather than nothing.
            if f.follow.lost() {
                unread_added(f.follow.as_mut(), &mut raws, unread_raws(ctx, &f.ws, &who));
            }
            tell(ctx, f, limit);
            for raw in raws {
                if let Some((line, [kind, from, ws, msg, route])) =
                    render(&raw, &who, &f.ws, single)
                {
                    sys::out(line.as_bytes());
                    if matches!(kind.as_str(), "escalation" | "decision" | "blocked") {
                        notices.raise(&kind, &from, &ws, &msg, &route);
                    }
                }
            }
        }
        notices.tend();
        // A follow whose look gave up is asked again in its own time, whether or not
        // anything changes by then (see `Follow::again_in`).
        // A trouble not yet said is looked at again when it reaches its limit.
        let wait = followed
            .iter()
            .filter_map(|f| f.follow.again_in())
            .chain(
                followed
                    .iter()
                    .filter(|f| f.said.is_none())
                    .filter_map(|f| {
                        f.follow
                            .trouble()
                            .map(|t| limit.saturating_sub(elapsed(t.since)))
                    }),
            )
            .chain(listed.as_ref().and_then(|l| l.again_in(limit)))
            .fold(notices.next(), Duration::min);
        match sleep_for(Some(&ino), &sig, &parent, wait) {
            Woke::Signal => return 130,
            Woke::Parent => return 0,
            Woke::Mail | Woke::Timeout => {}
        }
    }
}

/// Adds to a look's lines what is unread for the reader, when the follow lost its
/// place. What the follow has announced before, or in this look, is left out. A
/// message appended while the unread list was read is in both, and comes once.
/// What is added is recorded with the follow, so a later look does not take it again.
fn unread_added(follow: &mut dyn Follow, raws: &mut Vec<Vec<u8>>, unread: Vec<Vec<u8>>) {
    let added: Vec<Vec<u8>> = unread.into_iter().filter(|r| !follow.knows(r)).collect();
    follow.announced(&added);
    raws.extend(added);
}

/// What is unread for `who` in `ws`, as the raw lines a look renders.
fn unread_raws(ctx: &Ctx, ws: &str, who: &str) -> Vec<Vec<u8>> {
    let muted = StderrMute::new();
    let items = mail::unread_json(ctx, ws, who).unwrap_or_default();
    drop(muted);
    items.iter().map(|v| v.compact().into_bytes()).collect()
}

/// Makes the folder a watch wakes on when it is not there yet, and no mailbox
/// in it: a fresh sandbox has no inbox folder until its first mail, and without
/// one there is nothing to wait on. A folder that cannot be made fails the
/// inotify that follows.
fn make_wake_dir(dir: &Path) {
    let _ = std::fs::create_dir_all(dir);
}

/// The agent that started this process: the nearest ancestor whose name is
/// a runtime's executable.
fn runtime_ancestor(ctx: &Ctx) -> Option<i32> {
    let bins = ctx.runtime_bins();
    let mut p = sys::parent_pid();
    for _ in 0..64 {
        if p <= 1 {
            return None;
        }
        let comm = std::fs::read_to_string(format!("/proc/{p}/comm")).ok()?;
        if bins.iter().any(|b| b == comm.trim_end_matches('\n')) {
            return Some(p);
        }
        let status = std::fs::read_to_string(format!("/proc/{p}/status")).ok()?;
        p = status
            .lines()
            .find_map(|l| l.strip_prefix("PPid:"))
            .and_then(|v| v.trim().parse().ok())?;
    }
    None
}

/// How often a waiter asks for its turn on the gate.
const GATE_STEP: Duration = Duration::from_millis(10);

/// `cel inbox wait`: block until the reader has unread mail, say so, exit 0.
pub fn wait(ctx: &Ctx, args: &[String]) -> i32 {
    // INT/TERM end the wait with 130 from its first moment, however early.
    let Ok(sig) = sys::signals() else { return 1 };
    let mut a = Args::new("wait", args);
    let (mut who, mut ws, mut parent, mut check) = (String::new(), "", String::new(), false);
    loop {
        match a.next() {
            Arg::End => break,
            Arg::Flag("--for") => match a.value("--for") {
                Ok(v) => who = alias_norm(v),
                Err(rc) => return rc,
            },
            Arg::Flag("--workspace") => match a.value("--workspace") {
                Ok(v) => ws = v,
                Err(rc) => return rc,
            },
            Arg::Flag("--parent") => match a.value("--parent") {
                Ok(v) => parent = v.to_string(),
                Err(rc) => return rc,
            },
            Arg::Flag("--check") => check = true,
            Arg::Flag(x) => return a.unknown(x),
        }
    }
    if who.is_empty() {
        who = ctx.me().to_string();
    }
    if let Some(e) = ctx.for_refused("wait", &who) {
        return crate::die(&e);
    }
    let ws = ctx.ws(ws);
    let lock_path = PathBuf::from(runtime_dir())
        .join("cel-inbox-wait")
        .join(format!("{}.{who}.lock", alias_norm(&ws)));
    let gate_path = PathBuf::from(format!("{}.gate", lock_path.display()));
    // A PROBE NEVER REFUSES A WAITER. --check can ask the lock only by taking
    // it for a moment, so a probe and a waiter's try take turns on a gate
    // beside the lock, each holding it only across its one try, and NEITHER
    // TOUCHES THE LOCK WITHOUT THE GATE: behind the gate, a held lock is an
    // armed waiter's, never a probe's.
    if check {
        if !lock_path.exists() {
            return 1;
        }
        let (Ok(gate), Ok(l)) = (lock::open_append(&gate_path), lock::open_append(&lock_path))
        else {
            return 1;
        };
        // A gate not let go in 5s (its holder stopped mid-try) is answered
        // "not armed" without asking the lock: sending an agent back to
        // start a waiter costs a turn, while standing a starting waiter down
        // would leave it idle with nobody armed.
        if !lock::lock_within(&gate, Duration::from_secs(5)).unwrap_or(false) {
            return 1;
        }
        let armed = !lock::try_lock(&l).unwrap_or(false);
        // the lock before the gate: a waiter next in line finds it free
        drop(l);
        drop(gate);
        return if armed { 0 } else { 1 };
    }
    let (Ok(gate), Ok(l)) = (lock::open_append(&gate_path), lock::open_append(&lock_path)) else {
        return die(&format!(
            "cel inbox wait: cannot open {}",
            lock_path.display()
        ));
    };
    let parent = if parent.is_empty() {
        runtime_ancestor(ctx)
    } else {
        parent.parse::<i32>().ok()
    };
    // A WAITER IS BOUNDED: every waiter ends after CEL_INBOX_WAIT_MAX seconds.
    let max_raw = env("CEL_INBOX_WAIT_MAX").unwrap_or_else(|| "86400".into());
    let deadline = Instant::now()
        + Duration::from_secs_f64(max_raw.parse::<f64>().unwrap_or(86400.0).max(0.0));
    let follow = parent.map(sys::follow);
    let stopped = |why: String| {
        sys::out(
            format!(
                "cel inbox wait: stopped without mail for {who} in {ws} - {why}. Start cel inbox wait again if you are still running.\n"
            )
            .as_bytes(),
        );
        3
    };
    let gone = || {
        stopped(format!(
            "the agent that started it ({}) is gone",
            parent.unwrap_or(0)
        ))
    };
    // ITS TURN ON THE GATE, HOWEVER LONG IT TAKES: a probe keeps the gate
    // for one try, and a waiter that went ahead without it would take that
    // probe's moment on the lock for another waiter's and stand down with
    // nobody armed. Waiting, it still ends on INT/TERM, its parent's exit
    // and its limit.
    loop {
        match lock::try_lock(&gate) {
            Ok(true) => break,
            Ok(false) => {}
            Err(e) => {
                return die(&format!(
                    "cel inbox wait: cannot lock {}: {e}",
                    gate_path.display()
                ))
            }
        }
        if matches!(follow, Some(Parent::Gone)) {
            return gone();
        }
        let now = Instant::now();
        if now >= deadline {
            return stopped(format!("it reached its {max_raw}s limit"));
        }
        match sleep_for(None, &sig, &follow, GATE_STEP.min(deadline - now)) {
            Woke::Signal => return 130,
            Woke::Parent => return gone(),
            Woke::Mail | Woke::Timeout => {}
        }
    }
    if !lock::try_lock(&l).unwrap_or(false) {
        sys::out(
            format!("cel inbox wait: already armed for {who} in {ws} - nothing started\n")
                .as_bytes(),
        );
        return 0;
    }
    drop(gate);
    // The store stays open while this waits (see `Mailboxes::keep_open`): its
    // own checks would otherwise wake it on every look.
    let _keep = ctx.mail.keep_open(&ws);
    let wake = ctx.mail.wake_dir(&ws);
    make_wake_dir(&wake);
    let Ok(ino) = sys::inotify(&[wake.as_path()]) else {
        return 1;
    };
    let backstop = Duration::from_secs_f64(secs_env("CEL_INBOX_WAIT_POLL", 30.0).max(0.1));
    let limit = trouble_limit();
    // A trouble an earlier wait told of is kept in cel's state folder: this wait is quiet
    // about it while it lasts, and ends once the mailbox reads again.
    // A reader told before is quiet while the mailbox fails as it did when told (`mailbox_fp`); a
    // failing look of another mailbox state is a new trouble, and a readable one says again.
    let record = trouble_record(&ws, &who);
    let (mut told, told_fp) = match read_record(&record) {
        Some((since, fp)) => (Some(since), fp),
        None => (None, String::new()),
    };
    // When this wait's looks began to fail (monotonic for the limit, wall for the words), and how
    // long until the next look.
    let mut failing: Option<(Instant, SystemTime)> = None;
    let mut again = Duration::from_millis(500);
    // An idle waiter reads nothing: a count of none cannot change until the
    // mailbox does, so it is kept with the mailbox's mark and not taken again
    // while the mark stays the same. The mark is read by stat before the count,
    // so a write during the count is counted on the next look; and reading it
    // opens nothing, so it wakes no watcher.
    let mut none_at: Option<String> = None;
    let mut early = false;
    let n = loop {
        let mark = ctx.mail.mark(&ws);
        let mut n = 0;
        let mut failed = false;
        if !(mark.is_some() && none_at == mark) {
            // a mailbox that does not parse is something to read, not nothing
            let counted = {
                let devnull = StderrMute::new();
                let r = mail::count_one(ctx, &ws, &who);
                drop(devnull);
                r
            };
            match counted {
                Ok((c, _, corrupt)) => {
                    failing = None;
                    again = Duration::from_millis(500);
                    n = if corrupt { c.max(1) } else { c };
                    // A trouble an earlier wait told of has ended: say so, and forget it.
                    if let Some(since) = told.take() {
                        let _ = std::fs::remove_file(&record);
                        let (_, over) = over_text(ctx, &ws, since);
                        if n == 0 {
                            sys::out(
                                format!(
                                    "cel inbox wait: {over}. Nothing new for {who}; if you are still running, start cel inbox wait again.\n"
                                )
                                .as_bytes(),
                            );
                            return 0;
                        }
                        sys::out(
                            format!("cel inbox wait: {over}. What came meanwhile follows.\n")
                                .as_bytes(),
                        );
                    }
                    // A count made without a change that is stuck (its writer frozen, its
                    // flush hanging) is not kept: this looks again until it has it.
                    early = !ctx.mail.early().is_empty();
                    if n == 0 {
                        none_at = mark.filter(|_| !early);
                    }
                }
                Err(e) => {
                    // A mailbox that cannot be read is a trouble: told once it has lasted the
                    // limit, which ends this wait. A wait that told it is quiet until it reads.
                    failed = true;
                    // A failed look keeps no count: the next look counts again, so a repair that
                    // puts the mark back as it was is seen (`none_at` would hide it).
                    none_at = None;
                    // A trouble the record is not of (the mailbox is not as it was when told) is a new
                    // trouble: it is told afresh after its own limit.
                    if told.is_some() && told_fp != mailbox_fp(ctx, &ws) {
                        told = None;
                        let _ = std::fs::remove_file(&record);
                    }
                    let (began, wall) = *failing.get_or_insert_with(clocks);
                    if told.is_none() && elapsed(began) >= limit {
                        let t = Trouble {
                            reason: named_error(&ctx.mail.path(&ws), &e),
                            since: began,
                            wall,
                        };
                        write_record(&record, wall, &mailbox_fp(ctx, &ws));
                        sys::out(
                            format!(
                                "cel inbox wait: stopped without mail for {who} in {ws} - {}. If you are still running, start cel inbox wait again.\n",
                                trouble_text(&ws, &t)
                            )
                            .as_bytes(),
                        );
                        return 4;
                    }
                    again = (again * 2).min(backstop);
                }
            }
        }
        if n > 0 {
            break n;
        }
        if matches!(follow, Some(Parent::Gone)) {
            return gone();
        }
        let now = Instant::now();
        if now >= deadline {
            return stopped(format!("it reached its {max_raw}s limit"));
        }
        let step = if failed {
            // A mailbox that cannot be read is looked at again in its own time, and no later
            // than the moment its trouble reaches the limit, when this wait has not told it yet.
            match (told.is_none(), failing) {
                (true, Some((began, _))) => again.min(limit.saturating_sub(elapsed(began))),
                _ => again,
            }
        } else if early {
            backstop.min(Duration::from_secs(1))
        } else {
            backstop
        };
        match sleep_for(Some(&ino), &sig, &follow, step.min(deadline - now)) {
            Woke::Signal => return 130,
            Woke::Parent => return gone(),
            Woke::Mail | Woke::Timeout => {}
        }
    };
    drop(l);
    sys::out(format!("cel inbox: {n} unread for {who} in {ws}\n").as_bytes());
    // A preview only: the last three unread, one line each.
    let muted = StderrMute::new();
    let items = mail::unread_json(ctx, &ws, &who).unwrap_or_default();
    drop(muted);
    let lines: Vec<String> = items
        .iter()
        .map(|m| {
            let kind = m
                .get("kind")
                .filter(|v| v.truthy())
                .map_or("status".into(), Value::interp);
            let from = m
                .get("from")
                .filter(|v| v.truthy())
                .map_or("?".into(), Value::interp);
            let msg: String = m
                .get("message")
                .filter(|v| v.truthy())
                .map_or(String::new(), Value::interp)
                .replace('\n', " ")
                .chars()
                .take(300)
                .collect();
            format!("INBOX {kind} from {from}: {msg}\n")
        })
        .collect();
    for l in &lines[lines.len().saturating_sub(3)..] {
        sys::out(l.as_bytes());
    }
    sys::out(
        format!(
            "Read it (cel inbox read --for {who} --workspace {ws}; an agy turn has it attached), act on it, and start cel inbox wait again before the turn ends.\n"
        )
        .as_bytes(),
    );
    0
}

/// Sends this process's stderr to /dev/null until dropped (`2>/dev/null`).
struct StderrMute(Option<i32>);

impl StderrMute {
    fn new() -> StderrMute {
        extern "C" {
            fn dup(fd: i32) -> i32;
            fn dup2(a: i32, b: i32) -> i32;
        }
        use std::os::fd::AsRawFd;
        let Ok(null) = std::fs::OpenOptions::new().write(true).open("/dev/null") else {
            return StderrMute(None);
        };
        // SAFETY: duplicating descriptors we own onto stderr.
        unsafe {
            let saved = dup(2);
            if saved < 0 {
                return StderrMute(None);
            }
            dup2(null.as_raw_fd(), 2);
            StderrMute(Some(saved))
        }
    }
}

impl Drop for StderrMute {
    fn drop(&mut self) {
        extern "C" {
            fn dup2(a: i32, b: i32) -> i32;
            fn close(fd: i32) -> i32;
        }
        if let Some(s) = self.0 {
            // SAFETY: restoring the saved stderr.
            unsafe {
                dup2(s, 2);
                close(s);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    /// A line added leaves a mailbox's print as it was; a chmod there and back does not. A
    /// store's print moves with a write too.
    #[test]
    fn a_print_of_a_file_tells_a_repair_from_new_mail() {
        use std::io::Write;
        use std::os::unix::fs::PermissionsExt;
        let d = std::env::temp_dir().join(format!("cel-inbox-print-{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        let p = d.join("w.jsonl");
        std::fs::write(&p, "{}\n").unwrap();
        // longer than a step of the clock the times are taken from
        let pause = || std::thread::sleep(std::time::Duration::from_millis(30));
        let (mail, store) = (super::file_fp(&p, false), super::file_fp(&p, true));
        pause();
        let mut f = std::fs::OpenOptions::new().append(true).open(&p).unwrap();
        f.write_all(b"{}\n").unwrap();
        assert_eq!(super::file_fp(&p, false), mail, "new mail is no repair");
        assert_ne!(super::file_fp(&p, true), store, "a store that was written");
        let mode = std::fs::metadata(&p).unwrap().permissions().mode();
        pause();
        for m in [0o000, mode] {
            std::fs::set_permissions(&p, std::fs::Permissions::from_mode(m)).unwrap();
        }
        assert_ne!(super::file_fp(&p, false), mail, "a chmod there and back");
        assert_eq!(super::file_fp(&d.join("none"), false), "-");
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_deleted_file_in_the_watched_folder_wakes_the_watch() {
        let d = std::env::temp_dir().join(format!("cel-inotify-{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        let f = d.join("x.db-wal");
        std::fs::write(&f, b"x").unwrap();
        let ino = sys::inotify(&[d.as_path()]).unwrap();
        std::fs::remove_file(&f).unwrap();
        let woke = sys::wait_readable(&[ino.0], 0)[0];
        std::fs::remove_dir_all(&d).unwrap();
        assert!(woke, "an unlink in the watched folder must wake the watch");
    }

    #[test]
    fn the_process_start_is_a_recent_epoch_id() {
        let id: u128 = sys::process_start_id().unwrap().parse().unwrap();
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        assert!(id <= now, "the start is not after now");
        assert!(
            now - id < 600_000_000_000,
            "the start is within ten minutes"
        );
    }

    struct Fake {
        next: Vec<Vec<u8>>,
        seen: std::collections::HashSet<String>,
    }

    impl Follow for Fake {
        fn new_lines(&mut self) -> Vec<Vec<u8>> {
            let raws = std::mem::take(&mut self.next);
            self.announced(&raws);
            raws
        }

        fn announced(&mut self, raws: &[Vec<u8>]) {
            for r in raws {
                if let Some(id) = cel_format::follow::id_of(r) {
                    self.seen.insert(id);
                }
            }
        }

        fn knows(&self, raw: &[u8]) -> bool {
            cel_format::follow::id_of(raw).is_some_and(|id| self.seen.contains(&id))
        }
    }

    fn msg(id: &str) -> Vec<u8> {
        format!("{{\"id\":\"{id}\"}}").into_bytes()
    }

    fn ids(raws: &[Vec<u8>]) -> Vec<String> {
        raws.iter()
            .filter_map(|r| cel_format::follow::id_of(r))
            .collect()
    }

    #[test]
    fn a_message_in_the_unread_list_and_in_the_look_comes_once() {
        let mut f = Fake {
            next: vec![msg("3"), msg("4")],
            seen: std::collections::HashSet::new(),
        };
        let mut raws = f.new_lines();
        // The unread list was read after message 5 came, so it has 5 as well.
        unread_added(&mut f, &mut raws, vec![msg("3"), msg("4"), msg("5")]);
        assert_eq!(ids(&raws), ["3", "4", "5"]);
        let mut again = f.new_lines();
        unread_added(&mut f, &mut again, vec![msg("3"), msg("4"), msg("5")]);
        assert!(
            again.is_empty(),
            "announced before, so not again: {:?}",
            ids(&again)
        );
    }

    use super::*;

    #[test]
    fn a_line_as_the_shell_watcher_printed_it() {
        let raw =
            br#"{"id":"1","to":"root","from":"w1","kind":"decision","message":"ship\nit? a\\b"}"#;
        let (line, f) = render(raw, "root", "demo", true).unwrap();
        assert_eq!(
            line,
            "INBOX decision from w1: ship it? a\\\\b  (cel inbox read --for root)\n"
        );
        assert_eq!(f[2], "demo");
        let (line, _) = render(raw, "root", "demo", false).unwrap();
        assert!(line.starts_with("[demo] INBOX decision"));
        assert!(render(br#"{"kind":"resolution","to":"root"}"#, "root", "d", true).is_none());
        assert!(render(br#"{"to":"other"}"#, "root", "d", true).is_none());
        assert!(render(b"not json", "root", "d", true).is_none());
    }

    #[test]
    fn empty_fields_vanish_as_bash_read_drops_them() {
        assert_eq!(
            read_tab_fields("w:d\t\tfrom\tr:\tmsg", 5),
            ["w:d", "from", "r:", "msg", ""]
        );
        assert_eq!(
            read_tab_fields("a\tb\tc\td\te\tf", 5),
            ["a", "b", "c", "d", "e\tf"]
        );
    }
}
