#!/usr/bin/env python3
"""Wake a receipt-bound Claude through its native peer socket, never a terminal.

The socket is a notification transport, NOT a delivery acknowledgement. Only
Claude's normal inbox read/Stop hook consumes mail. This process never does.

IN A SANDBOX (docs/sandboxes.md "Mail") cel-agent writes this same file
(`cel hooks write claude`) and a settings file that runs `sandbox <event>`
from claude's own hooks. There is no Rex receipt inside: the runtime is the
process launch.sh became (CEL_AGENT_PID), its turn state is what these hooks
report through `cel agent note` ($CEL_ROOT/state/session.json, which the
watcher reads in place of the receipt), and the watcher says how it is
(`cel agent wake`) for the host's steward to see.
"""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import socket
import stat
import struct
import subprocess
import sys
import time
import uuid

POLL_SECONDS = 5
RETRY_SECONDS = (0, 30, 120)
OWNER_ASK_SECONDS = 15  # a count of the owner's mail that failed is asked again after this
HEARTBEAT_SECONDS = 60

def proc_identity(pid):
    fields = Path(f"/proc/{pid}/stat").read_text().rsplit(") ", 1)[1].split()
    return int(fields[1]), fields[19]


def read_record(path):
    record = json.loads(Path(path).read_text())
    if record.get("agent") != "claude" or record.get("backend") != "rex":
        raise ValueError("not a managed native Claude receipt")
    pid = record["pid"]
    if type(pid) is not int or pid <= 1:
        raise ValueError("invalid process identity")
    if proc_identity(pid)[1] != record["pid_start"]:
        raise ValueError("runtime process was replaced")
    return record


def sandbox_record(path, target):
    # The runtime's own report, written by `cel agent note` from its hooks.
    record = json.loads(Path(path).read_text())
    if record.get("pid") != target["pid"] or proc_identity(target["pid"])[1] != target["pid_start"]:
        raise ValueError("runtime process was replaced")
    if record.get("agent_session") != target["session"]:
        raise ValueError("native session changed")
    return record


def validate_target(path, target):
    if target.get("sandbox"):
        record = sandbox_record(path, target)
    else:
        record = read_record(path)
        expected = {"pid": record["pid"], "pid_start": record["pid_start"],
                    "session": record.get("agent_session", {}).get("value"),
                    "name": record["name"], "cwd": record["cwd"]}
        if any(target.get(key) != value for key, value in expected.items()):
            raise ValueError("native session or receipt changed")
    if not isinstance(target["session"], str) or str(uuid.UUID(target["session"])) != target["session"].lower():
        raise ValueError("invalid native conversation identity")
    if not target.get("sandbox") and record["workspace"] != target["workspace_path"]:
        raise ValueError("workspace receipt changed")
    return record


def atomic_state(path, state):
    serialized = json.dumps(state, sort_keys=True)
    try:
        if path.read_text() == serialized:
            return
    except FileNotFoundError:
        pass
    temporary = path.with_suffix(".tmp")
    with temporary.open("w") as stream:
        os.chmod(temporary, 0o600)
        stream.write(serialized)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temporary, path)
    directory_fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(directory_fd)
    finally:
        os.close(directory_fd)


def unread(root, target):
    # The canonical hole-aware/migration-aware selector, as one process: the
    # Rust `cel inbox count --json` (its unread index answers without
    # re-parsing the mailbox). It is a look, never `cel inbox read`,
    # including on retry and error paths.
    result = subprocess.run(
        [str(Path(root) / "bin" / "cel"), "inbox", "count", "--json",
         "--for", target["name"], "--workspace", target["workspace"]],
        capture_output=True, timeout=10)
    try:
        answer = json.loads(result.stdout)
    except ValueError:
        answer = None
    if result.returncode != 0 or not isinstance(answer, dict) or answer.get("state") != "ok":
        # A selector that FAILED (a corrupt mailbox exits 1 naming the file)
        # is unknown, not empty: wake, so the session's own read surfaces what
        # is wrong. The fingerprint is the mailbox's own, not the poll's, so
        # the wake is sent once for it - retried only until a native receipt,
        # like any unread set - and re-arms when the mailbox reads again.
        return hashlib.sha256(("unreadable-mailbox\0" + target["workspace"]).encode()).hexdigest()
    rows = answer["items"]
    if not rows:
        return None
    canonical = json.dumps(rows, sort_keys=True, separators=(",", ":")).encode()
    return hashlib.sha256(canonical).hexdigest()


def wake_content(target, message_id):
    return ("New celestial inbox mail is waiting for this session. "
            "Read your own mailbox with `cel inbox read --for " + target["name"] +
            " --workspace " + target["workspace"] + "` and act on it. "
            "This is only a wake notification, not the mail itself. "
            "Do not type into any terminal composer. Mail notification id: " + message_id)


def receipt_start(target):
    try:
        info = Path(target["transcript"]).lstat()
    except FileNotFoundError:
        return {"offset": 0, "file": None}
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
        raise ValueError("native transcript is not an owned regular file")
    return {"offset": info.st_size, "file": [info.st_dev, info.st_ino]}


def receipt_status(target, state):
    # Native body dedup expires (30 seconds on observed 2.1.318). A stable ID
    # alone is NOT a durable receipt. Read only complete, structurally matched
    # native queue/user rows after our pre-send offset; never API-request blobs.
    if state.get("native_receipt"):
        return "present"
    cursor = state["receipt_cursor"]
    try:
        fd = os.open(target["transcript"], os.O_RDONLY | os.O_NOFOLLOW)
    except FileNotFoundError:
        return "absent" if cursor["file"] is None else "unknown"
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        identity = [info.st_dev, info.st_ino]
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
                or cursor["file"] not in (None, identity) or info.st_size < cursor["offset"]):
            return "unknown"
        stream.seek(cursor["offset"])
        budget = 1024 * 1024
        while budget > 0:
            line = stream.readline(budget)
            if not line:
                state["receipt_cursor"] = {"offset": stream.tell(), "file": identity}
                return "absent"
            if not line.endswith(b"\n"):
                return "unknown"  # partial/oversized row: freeze, never infer absence
            budget -= len(line)
            item = json.loads(line)
            if item.get("sessionId") == target["session"] and (
                    (item.get("type") == "user" and item.get("uuid") == state["message_id"]
                     and item.get("origin", {}).get("kind") == "peer" and not item.get("isSidechain"))
                    or (item.get("type") == "queue-operation" and item.get("operation") == "enqueue"
                        and item.get("content") == wake_content(target, state["message_id"]))):
                state["native_receipt"] = item["type"]
                state["receipt_cursor"] = {"offset": stream.tell(), "file": identity}
                return "present"
        state["receipt_cursor"] = {"offset": stream.tell(), "file": identity}
        return "unknown"  # bounded catch-up continues before any retry


def connect_peer(target):
    path = Path(target["socket"])
    info = path.lstat()
    if not stat.S_ISSOCK(info.st_mode) or info.st_uid != os.getuid():
        raise ValueError("native inbox path is not an owned Unix socket")
    peer = socket.socket(socket.AF_UNIX)
    try:
        peer.settimeout(2)
        peer.connect(str(path))
        pid, uid, _ = struct.unpack("3i", peer.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
        if pid != target["pid"] or uid != os.getuid() or proc_identity(pid)[1] != target["pid_start"]:
            raise ValueError("native socket belongs to a different process")
        return peer
    except BaseException:
        peer.close()
        raise


def send_wake(target, message_id, content=None):
    with connect_peer(target) as peer:
        frames = []
        token = os.environ.get("CLAUDE_CODE_MESSAGING_TOKEN")
        if token:
            frames.append({"type": "auth", "token": token})
        frames.append({"type": "user", "session_id": target["session"],
                       "uuid": message_id, "msg_id": message_id, "priority": "next",
                       "message": {"role": "user", "content": content or wake_content(target, message_id)}})
        peer.sendall(b"".join(json.dumps(frame).encode() + b"\n" for frame in frames))


def mark_blocked(state, status, reason):
    if state.get("status") != status or state.get("error") != reason:
        print("cel Claude idle mail blocked: " + reason, file=sys.stderr, flush=True)
    state.update(status=status, error=reason)
    state.pop("next_retry_at", None)


def cel_command(root, *args):
    return [str(Path(root) / "bin" / "cel"), *args]


def owner_waiting(root, target):
    # Mail from the owner is his own word: it is never held back by a pause. The ids of what waits from him,
    # or None when cel could not say: that is not "nothing", and is asked again.
    try:
        result = subprocess.run(cel_command(root, "inbox", "count", "--json", "--for", target["name"],
                                            "--workspace", target["workspace"]),
                                capture_output=True, timeout=10)
        answer = json.loads(result.stdout)
    except (OSError, ValueError, subprocess.SubprocessError):
        return None
    if result.returncode != 0 or not isinstance(answer, dict):
        return None
    return " ".join(str(row.get("id")) for row in answer.get("items", [])
                    if isinstance(row, dict) and row.get("from") == "owner")


def error_wake_content(target, message_id, reason, mail):
    text = ("Your last turn ended in an error (" + reason + ") and may have been cut in the middle. "
            "Before you go on, look at what you had done, so that a half-finished step is not done twice. ")
    if mail:
        text += ("New celestial inbox mail is waiting for this session: read it with `cel inbox read --for " +
                 target["name"] + " --workspace " + target["workspace"] + "` and act on it. "
                 "This is only a wake notification, not the mail itself. ")
    else:
        text += "Then continue the work you were doing. "
    return text + "Do not type into any terminal composer. Mail notification id: " + message_id


def error_turn(root, record, state_path, target, state, fingerprint, now):
    # A turn that ended on an error. The one table (turn_errors) decides when it is tried again.
    # Imported here, not at load: a watcher whose table is missing or unreadable still runs.
    here = str(Path(__file__).resolve().parent)
    if here not in sys.path:
        sys.path.insert(0, here)
    import turn_errors
    reason = record.get("agent_error") or "unknown"
    model = record.get("error_model") or ""
    count = max(int(record.get("error_count") or 1), 1)
    ts = int(record.get("ts") or state.setdefault("seen_error_at", now))
    since = int(record.get("error_since") or ts)
    last = max(ts, int(state.get("last_attempt") or 0))
    until = record.get("error_until")
    refusal = until if isinstance(until, int) and until > last else None
    shape = turn_errors.kind(reason, count)
    mail = fingerprint is not None
    due = turn_errors.next_try(last, count, target["name"], until=refusal)
    tell = "stops" if shape == "stops" else "stuck" if now - since >= turn_errors.stuck_seconds() else None
    if tell and state.get("told") != since \
            and turn_errors.tell_core(root, target["name"], target["workspace"], tell, reason, model, since):
        state["told"] = since
    # The owner's mail is asked of cel once per new fingerprint, never on every poll; a count that failed is asked
    # again. One word of his is one wake, early or at the table's time: a turn that fails before it reads the mail
    # leaves it unread, and is not woken for it again. A wake that went while cel could not say counts for all that
    # waited then.
    if mail and state.get("owner_checked") != fingerprint and now >= state.get("owner_ask_at", 0):
        waiting = owner_waiting(root, target)
        if waiting is None:
            state["owner_ask_at"] = now + OWNER_ASK_SECONDS
        else:
            state.update(owner_checked=fingerprint, owner_waiting=waiting)
            state.pop("owner_ask_at", None)
            if state.get("woken_for") == fingerprint:
                state["owner_woken"] = waiting
    known = mail and state.get("owner_checked") == fingerprint
    owner = known and bool(set(state["owner_waiting"].split()) - set(state.get("owner_woken", "").split()))
    if (shape == "passes" or mail) and (now >= due or owner):
        message_id = str(uuid.uuid4())
        state.update(attempts=state.get("attempts", 0) + 1, last_attempt=now, status="error_tried",
                     message_id=message_id)
        if mail:
            state["woken_for"] = fingerprint
        if known:
            state["owner_woken"] = state["owner_waiting"]
        atomic_state(state_path, state)
        try:
            send_wake(target, message_id, error_wake_content(target, message_id, reason, mail))
            state["status"] = "error_notified"
            state.pop("retry_reason", None)
        except (OSError, ValueError) as error:
            state.update(status="error_retry", retry_reason=str(error))
    elif shape == "passes" or mail:
        state.update(status="error_held", next_retry_at=due)
    else:
        state.update(status="error_stopped")
        state.pop("next_retry_at", None)


def drop_pending(pending, seen):
    # Removed only while it is still the note that was read. The hook keeps and removes it under the same lock
    # (claude-session.sh note_state), so a newer one written meanwhile is never the one that goes.
    with open(str(pending) + ".lock", "a") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        try:
            if pending.read_text() == seen:
                pending.unlink()
        except FileNotFoundError:
            pass


def flush_pending_state(root, record_path, target, state, now):
    # A state note the hook could not write is kept beside the receipt, and written again until it
    # is written, with a pause that doubles up to a minute between tries. It is dropped when the
    # runtime that owed it is gone (pid or start time), so it never outlives that runtime. A newer
    # note replaces it (the hook writes the file). The hook may be writing the same state now: the note
    # carries the state's number, and the receipt takes a number once, and never an older one.
    if now < state.get("flush_next", 0):
        return
    pending = Path(str(record_path) + ".pending-state")
    try:
        seen = pending.read_text()
    except FileNotFoundError:
        return
    try:
        note = json.loads(seen)
    except ValueError:
        drop_pending(pending, seen)
        return
    if note.get("pid") != target["pid"] or str(note.get("pid_start", "")) != str(target["pid_start"]):
        drop_pending(pending, seen)
        return
    args = ["agent", "note", str(target["pid"]), note["state"], note.get("native", ""), note.get("error", ""),
            str(note.get("until", "")), note.get("model", ""), "", str(note.get("seq", ""))]
    try:
        written = subprocess.run(cel_command(root, *args), capture_output=True, timeout=10).returncode == 0
    except (OSError, subprocess.SubprocessError):
        written = False
    if written:
        drop_pending(pending, seen)
        state.pop("flush_wait", None)
        state.pop("flush_next", None)
    else:
        wait = min(state.get("flush_wait", 2) * 2, 60)
        state.update(flush_wait=wait, flush_next=now + wait)


def tick(root, record_path, state_path, target, state, now):
    record = validate_target(record_path, target)
    fingerprint = unread(root, target)
    # The sandbox has this watcher and not the table: its error turns are not handled here.
    if record.get("agent_status") == "error" and not target.get("sandbox"):
        error_turn(root, record, state_path, target, state, fingerprint, now)
        atomic_state(state_path, state)
        return
    if fingerprint is None:
        state.update(fingerprint=None, attempts=0, status="idle")
        state.pop("error", None)
        state.pop("next_retry_at", None)
        atomic_state(state_path, state)
        return
    if state.get("fingerprint") != fingerprint:
        state.update(fingerprint=fingerprint, attempts=0,
                     message_id=str(uuid.uuid4()), status="pending",
                     receipt_cursor=receipt_start(target))
        state.pop("native_receipt", None)
    attempts = state.get("attempts", 0)
    receipt = receipt_status(target, state) if attempts else "absent"
    if receipt == "present":
        state["status"] = "native_received_mail_unread"
        state.pop("error", None)
        state.pop("next_retry_at", None)
    elif receipt == "unknown":
        mark_blocked(state, "blocked_receipt_unknown",
                     "Cannot prove native receipt absence; retries are paused and unread mail is retained. Inspect the native transcript or resume through the canonical launcher.")
    elif record.get("agent_status") != "idle":
        state["status"] = "waiting_for_idle"
        state.pop("next_retry_at", None)
    else:
        delay = RETRY_SECONDS[min(attempts, len(RETRY_SECONDS) - 1)]
        state["next_retry_at"] = state.get("last_attempt", 0) + delay
        if now < state["next_retry_at"]:
            state["status"] = "retry_backoff"
        else:
            # Cap the retry interval, not the lifetime of unread debt. Persist
            # the pre-send boundary so restarts reconcile native receipts first.
            state.update(attempts=attempts + 1, last_attempt=now, status="pending",
                         next_retry_at=now + RETRY_SECONDS[min(attempts + 1, len(RETRY_SECONDS) - 1)])
            atomic_state(state_path, state)
            try:
                send_wake(target, state["message_id"])
                state["status"] = "notified_not_delivered"
                state.pop("error", None)
            except (OSError, ValueError) as error:
                state.update(status="retry_backoff", error=str(error))
    atomic_state(state_path, state)


def watch(root, record_path, state_path, target, lock_fd):
    # Holding this inherited lock is the only watcher ownership proof. A stale
    # PID file or a new hook invocation cannot start a second watcher.
    os.fstat(lock_fd)
    try:
        state = json.loads(state_path.read_text())
    except FileNotFoundError:
        state = {}
    if state.get("target") != target:
        state = {"target": target, "attempts": 0}
    state["watcher"] = {"pid": os.getpid(), "pid_start": proc_identity(os.getpid())[1]}
    beat = None
    while True:
        now = time.time()
        try:
            flush_pending_state(root, record_path, target, state, now)
        except (OSError, ValueError, KeyError, subprocess.SubprocessError):
            pass  # the kept state is tried again on the next poll
        try:
            tick(root, record_path, state_path, target, state, now)
        except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
            # Receipt replacement ends this owner. Selector outages leave
            # canonical inbox debt untouched and can recover on a later poll.
            try:
                validate_target(record_path, target)
            except (OSError, ValueError, KeyError):
                return
            mark_blocked(state, "blocked_read_error", "Cannot inspect native/inbox state; unread mail is retained: " + str(error))
            atomic_state(state_path, state)
        # In a sandbox the wake says how it is, once a minute: a blocked one
        # cannot wake its session.
        if target.get("sandbox") and (beat is None or now - beat >= HEARTBEAT_SECONDS):
            beat = now
            wake_note(root, target["pid"], "deaf" if state.get("status", "").startswith("blocked") else "watching")
        time.sleep(POLL_SECONDS)


def wake_note(root, pid, word):
    # `cel agent wake`, for the relay to bring up; the wake works on without it.
    try:
        subprocess.run([str(Path(root) / "bin" / "cel"), "agent", "wake", str(pid), word],
                       capture_output=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        pass


def descends_from(pid):
    ancestor = os.getpid()
    while ancestor > 1 and ancestor != pid:
        ancestor = proc_identity(ancestor)[0]
    return ancestor == pid


def start(native, pid, transcript):
    record_path = os.environ["CEL_REX_RECORD"]
    record = read_record(record_path)
    if record["pid"] != pid:
        raise ValueError("reporter and receipt process differ")
    if not descends_from(pid):
        raise ValueError("watcher launch is not a child of its target")
    root = os.environ["CEL_ROOT"]
    resolved = subprocess.run(
        ["bash", "-c", 'source "$1/lib/workspace.sh"; ws_name "$2"',
         "cel-claude-workspace", root, record["workspace"]],
        capture_output=True, text=True, timeout=10, check=True).stdout.strip()
    name, workspace = os.environ["CEL_INBOX_ME"], os.environ["CEL_INBOX_WS"]
    if name != record["name"] or not name or not workspace or not all(c.isalnum() or c in "-_" for c in name + workspace):
        raise ValueError("ambiguous inbox identity")
    if resolved != workspace:
        raise ValueError("inbox workspace does not match launch receipt")
    target = {"pid": pid, "pid_start": record["pid_start"], "session": native,
              "name": name, "workspace": workspace, "workspace_path": record["workspace"],
              "cwd": record["cwd"], "socket": os.environ.get("CLAUDE_CODE_MESSAGING_SOCKET", ""),
              "transcript": transcript}
    validate_target(record_path, target)
    if not Path(transcript).is_absolute() or Path(transcript).name != native + ".jsonl":
        raise ValueError("exact native hook transcript path is required for retry reconciliation")
    own(root, record_path, Path(record_path + ".inbox"), target)


def own(root, record_path, directory, target):
    directory.mkdir(mode=0o700, exist_ok=True)
    os.chmod(directory, 0o700)
    state_path = directory / "state.json"
    with (directory / "watch.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            # A new native process/session must not lose its only async hook
            # merely because the old watcher is finishing its bounded poll.
            if not state_path.exists() or json.loads(state_path.read_text()).get("target") == target:
                return
            deadline = time.monotonic() + POLL_SECONDS + 11
            while time.monotonic() < deadline:
                validate_target(record_path, target)
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    time.sleep(0.1)
            else:
                raise ValueError("previous native watcher did not release its lease; unread mail is retained")
        if not target["socket"]:
            atomic_state(state_path, {"target": target, "status": "unavailable",
                         "error": "Claude did not publish CLAUDE_CODE_MESSAGING_SOCKET; native peer messaging is required. Inbox remains unread."})
            if target.get("sandbox"):
                wake_note(root, target["pid"], "deaf")
            return
        # Keep the native async hook ancestry for the whole watcher lifetime.
        # External attach cannot safely prove effective native permission
        # policy, and is deliberately not supported.
        watch(root, record_path, state_path, target, lock.fileno())


SANDBOX_STATES = {"UserPromptSubmit": "working"}


def sandbox_hook(event, verdict=None):
    """claude's hook `event` in a sandbox, its payload on stdin: the turn
    state through `cel agent note`, then (session start and each prompt)
    the watcher, kept as this hook's own process, as on the host."""
    payload = json.loads(sys.stdin.read())
    # A subagent's turns are not the agent's.
    if not isinstance(payload, dict) or payload.get("agent_id"):
        return
    native = payload.get("session_id")
    if payload.get("hook_event_name") != event:
        raise ValueError("hook payload is for another event")
    if not isinstance(native, str) or str(uuid.UUID(native)) != native.lower():
        raise ValueError("invalid native conversation identity")
    if event == "SessionStart":
        state = {"startup": "idle", "resume": "idle", "clear": "idle", "compact": "working"}.get(payload.get("source"))
    elif event == "Stop":
        # Stop's inbox handler decides whether this is really idle or continuing.
        state = verdict if verdict in ("idle", "working") else None
    elif event in SANDBOX_STATES:
        state = SANDBOX_STATES[event]
    else:
        raise ValueError("unknown hook event")
    if state is None:
        return
    root = os.environ["CEL_ROOT"]
    pid = int(os.environ["CEL_AGENT_PID"])
    if pid <= 1 or not descends_from(pid):
        raise ValueError("this hook is not a child of its runtime (CEL_AGENT_PID)")
    record_path = Path(root) / "state" / "session.json"
    subprocess.run([str(Path(root) / "bin" / "cel"), "agent", "note", str(pid), state, native],
                   capture_output=True, timeout=10, check=True)
    if event == "Stop":
        return
    name, workspace = os.environ["CEL_INBOX_ME"], os.environ["CEL_INBOX_WS"]
    if not name or not workspace or not all(c.isalnum() or c in "-_" for c in name + workspace):
        raise ValueError("ambiguous inbox identity")
    transcript = payload.get("transcript_path") or ""
    if not Path(transcript).is_absolute() or Path(transcript).name != native + ".jsonl":
        raise ValueError("exact native hook transcript path is required for retry reconciliation")
    target = {"sandbox": True, "pid": pid, "pid_start": proc_identity(pid)[1], "session": native,
              "name": name, "workspace": workspace,
              "socket": os.environ.get("CLAUDE_CODE_MESSAGING_SOCKET", ""), "transcript": transcript}
    validate_target(record_path, target)
    own(root, str(record_path), Path(root) / "state" / "claude-wake", target)


if __name__ == "__main__":
    try:
        if sys.argv[1] == "run":
            start(sys.argv[2], int(sys.argv[3]), sys.argv[4])
        elif sys.argv[1] == "sandbox":
            sandbox_hook(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else None)
        else:
            raise ValueError("unknown idle mail operation")
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        # Hooks must never block an owner turn because the optional native
        # facility is absent. Nothing has read or acknowledged their inbox.
        print(f"cel Claude idle mail unavailable: {error}", file=sys.stderr)
        sys.exit(1)
