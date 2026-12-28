import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("claude_idle", ROOT / "tools/hooks/claude-idle-mail.py")
idle = importlib.util.module_from_spec(spec)
spec.loader.exec_module(idle)


class IdleMailTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.path = Path(self.directory.name)
        self.record = self.path / "lane.json"
        self.state_path = self.path / "state.json"
        self.native = "6b90062c-f7b9-4cf4-859c-6bba6e90df1d"
        self.target = {"pid": os.getpid(), "pid_start": idle.proc_identity(os.getpid())[1],
                       "session": self.native, "name": "lane", "workspace": "demo",
                       "workspace_path": str(self.path), "cwd": str(self.path),
                       "socket": str(self.path / "native.sock"),
                       "transcript": str(self.path / (self.native + ".jsonl"))}
        self.row = {"agent": "claude", "backend": "rex", "pid": self.target["pid"],
                    "pid_start": self.target["pid_start"], "name": "lane",
                    "workspace": str(self.path), "cwd": str(self.path),
                    "agent_session": {"value": self.native}, "agent_status": "idle"}
        self.record.write_text(json.dumps(self.row))
        self.state = {"target": self.target, "attempts": 0}

    def tick(self, fingerprint, now):
        with patch.object(idle, "unread", return_value=fingerprint):
            idle.tick(str(ROOT), str(self.record), self.state_path, self.target, self.state, now)

    def test_wake_is_not_delivery_and_retry_backoff_is_capped_across_watcher_restart(self):
        cursor = self.path / "demo.lane.cursor"
        cursor.write_text("unconsumed")
        with patch.object(idle, "send_wake") as send:
            self.tick("mail-one", 1000)
            self.tick("mail-one", 1005)
            self.assertEqual(send.call_count, 1)
            self.state = json.loads(self.state_path.read_text())
            self.tick("mail-one", 1030)
            self.tick("mail-one", 1150)
            self.tick("mail-one", 9999)
            self.assertEqual(send.call_count, 4)
            self.assertEqual(len({call.args[1] for call in send.call_args_list}), 1)
            self.assertEqual(self.state["status"], "notified_not_delivered")
        self.assertEqual(cursor.read_text(), "unconsumed")

    def test_later_mail_and_native_drain_rearm_notifications(self):
        with patch.object(idle, "send_wake") as send:
            self.tick("one", 1000)
            self.tick("two-same-count-new-id", 1005)
            self.assertEqual(send.call_count, 2)
            self.assertNotEqual(send.call_args_list[0].args[1], send.call_args_list[1].args[1])
            self.tick(None, 1010)
            self.assertEqual(self.state["status"], "idle")
            self.tick("three", 1015)
            self.assertEqual(send.call_count, 3)

    def test_busy_session_defers_without_consuming_or_sending(self):
        self.row["agent_status"] = "working"
        self.record.write_text(json.dumps(self.row))
        with patch.object(idle, "send_wake") as send:
            self.tick("one", 1000)
            send.assert_not_called()
        self.assertEqual(self.state["attempts"], 0)

    def test_identity_mismatch_refuses_before_mail_observation(self):
        for key, value in [("pid_start", "reused-pid"), ("session", "wrong-session"),
                           ("name", "other-lane"), ("workspace_path", "/foreign"), ("cwd", "/foreign")]:
            with self.subTest(key=key), patch.object(idle, "unread") as unread:
                target = dict(self.target, **{key: value})
                with self.assertRaises(ValueError):
                    idle.tick(str(ROOT), str(self.record), self.state_path, target, self.state, 1000)
                unread.assert_not_called()

    def test_socket_peer_identity_is_checked_not_just_path_or_uid(self):
        listener = socket.socket(socket.AF_UNIX)
        self.addCleanup(listener.close)
        listener.bind(self.target["socket"])
        listener.listen()
        target = dict(self.target, pid=os.getppid())
        with self.assertRaisesRegex(ValueError, "different process"):
            idle.send_wake(target, self.native)

    def test_unavailable_socket_retains_debt_and_never_marks_delivered(self):
        with patch.object(idle, "send_wake", side_effect=FileNotFoundError("native socket absent")):
            self.tick("one", 1000)
        self.assertEqual(self.state["status"], "retry_backoff")
        self.assertEqual(self.state["fingerprint"], "one")
        self.assertEqual(self.state["attempts"], 1)

    def test_selector_uses_real_canonical_unread_and_does_not_advance_cursor(self):
        inbox = self.path / "inbox"
        inbox.mkdir()
        message = {"id": "00000000000000000001", "to": "lane", "from": "sender",
                   "kind": "status", "message": "retained native mail", "ts": "2026-11-06T00:00:00Z"}
        (inbox / "demo.jsonl").write_text(json.dumps(message) + "\n")
        with patch.dict(os.environ, {"CEL_INBOX_DIR": str(inbox), "CEL_INBOX_ME": "lane"}):
            first = idle.unread(str(ROOT), self.target)
            self.assertIsNotNone(first)
            self.assertEqual(idle.unread(str(ROOT), self.target), first)
            self.assertFalse((inbox / "demo.lane.cursor").exists())
            (inbox / "demo.lane.cursor").write_text(message["id"])
            self.assertIsNone(idle.unread(str(ROOT), self.target))

    def test_a_workspace_nobody_has_is_unknown_not_empty(self):
        # The real `cel inbox count --json` for a name no workspace is registered under and that has no mailbox:
        # status 2, state no_workspace, no items. Nothing is known about its mail, so the hook wakes the session
        # with the unreadable-mailbox fingerprint (the read says what is wrong), and never reads it as empty.
        registry = self.path / "registry.yaml"
        registry.write_text("workspaces:\n  alpha:\n    path: " + str(self.path) + "\n")
        inbox = self.path / "inbox"
        inbox.mkdir()
        target = dict(self.target, workspace="gamma")
        with patch.dict(os.environ, {"CEL_INBOX_DIR": str(inbox), "CEL_INBOX_ME": "lane", "CEL_REGISTRY": str(registry)}):
            found = idle.unread(str(ROOT), target)
        self.assertEqual(found, hashlib.sha256(b"unreadable-mailbox\0gamma").hexdigest())

    def test_an_idle_session_is_woken_across_a_switch_to_the_store_and_back(self):
        # The workspace's mail moves to its store while the session is idle with
        # mail it was already woken for. The move is no new mail: it is not woken
        # again. Mail sent to the store wakes it, and a read quiets it. The mailbox
        # file is only a sealed copy meanwhile, so a watcher that looked at it would
        # hear nothing. Bringing the mail back to the files is no new mail either,
        # and mail sent after that wakes it again.
        inbox = self.path / "inbox"
        inbox.mkdir()

        def cel(*args, role=None):
            env = {k: v for k, v in os.environ.items() if k != "CEL_ROLE"}
            env.update({"CEL_ROLE": role} if role else {})
            done = subprocess.run([str(ROOT / "bin/cel"), *args], capture_output=True, text=True, timeout=60, env=env)
            self.assertEqual(done.returncode, 0, " ".join(args) + ": " + done.stderr)

        def send_mail(text):
            cel("inbox", "send", "lane", text, "--from", "sender", "--workspace", "demo")

        def tick(now):
            idle.tick(str(ROOT), str(self.record), self.state_path, self.target, self.state, now)

        with patch.dict(os.environ, {"CEL_INBOX_DIR": str(inbox), "CEL_INBOX_ME": "lane", "CEL_INBOX_NOTIFY": "0"}), \
                patch.object(idle, "send_wake") as send:
            send_mail("before the switch")
            before = idle.unread(str(ROOT), self.target)
            tick(1000)
            self.assertEqual(send.call_count, 1)

            cel("store", "switch", "demo", role="core")
            self.assertTrue((inbox / "demo.db").exists())
            self.assertEqual(idle.unread(str(ROOT), self.target), before, "the switch is no new mail")
            tick(1005)
            self.assertEqual(send.call_count, 1)

            size = (inbox / "demo.jsonl").stat().st_size
            send_mail("into the store")
            self.assertEqual((inbox / "demo.jsonl").stat().st_size, size, "the file is only the sealed copy")
            tick(1010)
            self.assertEqual(send.call_count, 2)
            cel("inbox", "read", "--for", "lane", "--workspace", "demo")
            tick(1015)
            self.assertEqual((send.call_count, self.state["status"]), (2, "idle"))

            cel("store", "back", "demo", role="core")
            tick(1020)
            self.assertEqual((send.call_count, self.state["status"]), (2, "idle"))
            send_mail("back in the files")
            tick(1025)
            self.assertEqual(send.call_count, 3)

    def test_native_queue_receipt_suppresses_retry_after_native_dedup_expiry(self):
        with patch.object(idle, "send_wake") as send:
            self.tick("one", 1000)
            row = {"type": "queue-operation", "operation": "enqueue", "sessionId": self.native,
                   "content": idle.wake_content(self.target, self.state["message_id"])}
            Path(self.target["transcript"]).write_text(json.dumps(row) + "\n")
            self.state = json.loads(self.state_path.read_text())
            self.tick("one", 1000000)
            self.assertEqual(send.call_count, 1)
            self.assertEqual(self.state["status"], "native_received_mail_unread")
            self.assertEqual(self.state["attempts"], 1)

    def test_receipt_reader_ignores_nested_request_copies_and_foreign_sessions(self):
        with patch.object(idle, "send_wake") as send:
            self.tick("one", 1000)
            copied = {"type": "api-request-blob", "sessionId": self.native,
                      "message": {"uuid": self.state["message_id"], "type": "user", "origin": {"kind": "peer"}}}
            foreign = {"type": "user", "sessionId": "foreign", "uuid": self.state["message_id"], "origin": {"kind": "peer"}}
            Path(self.target["transcript"]).write_text(json.dumps(copied) + "\n" + json.dumps(foreign) + "\n")
            self.tick("one", 1030)
            self.assertEqual(send.call_count, 2)

    def test_receipt_partial_error_freezes_cursor_then_recovers_without_retry(self):
        with patch.object(idle, "send_wake") as send:
            self.tick("one", 1000)
            transcript = Path(self.target["transcript"])
            transcript.write_text(json.dumps({"type": "mode", "sessionId": self.native}) + "\n")
            self.tick("one", 1005)
            cursor = dict(self.state["receipt_cursor"])
            row = {"type": "user", "sessionId": self.native, "uuid": self.state["message_id"], "origin": {"kind": "peer"}}
            encoded = json.dumps(row)
            with transcript.open("a") as stream:
                stream.write(encoded[:20])
            self.tick("one", 1030)
            self.assertEqual(self.state["receipt_cursor"], cursor)
            self.assertEqual(self.state["status"], "blocked_receipt_unknown")
            self.assertIn("Cannot prove native receipt absence", self.state["error"])
            with transcript.open("a") as stream:
                stream.write(encoded[20:] + "\n")
            self.tick("one", 1000000)
            self.assertEqual(send.call_count, 1)
            self.assertEqual(self.state["native_receipt"], "user")

    def test_three_failed_writes_recover_same_unread_set_after_backoff_cap(self):
        cursor = self.path / "demo.lane.cursor"
        cursor.write_text("unconsumed")
        with patch.object(idle, "send_wake", side_effect=[OSError("one"), OSError("two"), OSError("three"), None]) as send:
            for now in (1000, 1030, 1150):
                self.tick("same-unread-mail", now)
            self.assertEqual(send.call_count, 3)
            self.assertEqual(self.state["status"], "retry_backoff")
            self.assertEqual(self.state["next_retry_at"], 1270)
            message_id = self.state["message_id"]
            self.state = json.loads(self.state_path.read_text())
            self.tick("same-unread-mail", 1200)
            self.assertEqual(send.call_count, 3)
            self.tick("same-unread-mail", 1270)
            self.assertEqual(send.call_count, 4)
            self.assertEqual(self.state["message_id"], message_id)
            self.assertEqual(self.state["status"], "notified_not_delivered")
            self.assertNotIn("error", self.state)
            Path(self.target["transcript"]).write_text(json.dumps({"type": "queue-operation", "operation": "enqueue",
                "sessionId": self.native, "content": idle.wake_content(self.target, message_id)}) + "\n")
            self.tick("same-unread-mail", 1000000)
            self.assertEqual(send.call_count, 4)
            self.assertEqual(self.state["status"], "native_received_mail_unread")
        self.assertEqual(cursor.read_text(), "unconsumed")

    def test_corrupt_mailbox_wakes_once_without_raising_or_advancing_cursor(self):
        # A mailbox the canonical selector cannot parse is unknown, not empty:
        # the watcher wakes the session (whose own read names the corrupt
        # file) instead of raising, and wakes once for it - not every poll.
        inbox = self.path / "inbox"
        inbox.mkdir()
        message = {"id": "00000000000000000001", "to": "lane", "from": "sender",
                   "kind": "status", "message": "retained native mail", "ts": "2026-11-06T00:00:00Z"}
        good = json.dumps(message) + "\n"
        (inbox / "demo.jsonl").write_text(good + '{"id":"00000000000000000002","ts":\n')
        with patch.dict(os.environ, {"CEL_INBOX_DIR": str(inbox), "CEL_INBOX_ME": "lane"}), \
                patch.object(idle, "send_wake") as send:
            corrupt = idle.unread(str(ROOT), self.target)
            self.assertIsNotNone(corrupt)
            self.assertEqual(idle.unread(str(ROOT), self.target), corrupt)
            idle.tick(str(ROOT), str(self.record), self.state_path, self.target, self.state, 1000)
            self.assertEqual(send.call_count, 1)
            self.assertEqual(self.state["status"], "notified_not_delivered")
            Path(self.target["transcript"]).write_text(json.dumps({"type": "queue-operation", "operation": "enqueue",
                "sessionId": self.native, "content": idle.wake_content(self.target, self.state["message_id"])}) + "\n")
            for now in (1005, 1200, 100000):
                idle.tick(str(ROOT), str(self.record), self.state_path, self.target, self.state, now)
            self.assertEqual(send.call_count, 1)
            self.assertEqual(self.state["status"], "native_received_mail_unread")
            self.assertFalse((inbox / "demo.lane.cursor").exists())
            # repaired, the mailbox's real unread mail is a new fact
            (inbox / "demo.jsonl").write_text(good)
            repaired = idle.unread(str(ROOT), self.target)
            self.assertNotIn(repaired, (None, corrupt))
            idle.tick(str(ROOT), str(self.record), self.state_path, self.target, self.state, 100005)
            self.assertEqual(send.call_count, 2)


# IN A SANDBOX (docs/sandboxes.md "Mail"): no Rex receipt. The runtime is the
# process launch.sh became (CEL_AGENT_PID), and its turn state is what the
# hooks report through `cel agent note` into $CEL_ROOT/state/session.json,
# which the watcher reads in place of the receipt.
class SandboxModeTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        (self.root / "bin").mkdir()
        (self.root / "state").mkdir()
        # cel-agent's two session verbs, as files: the note and the wake.
        cel = self.root / "bin" / "cel"
        cel.write_text("""#!/bin/bash
printf '%s\\n' "$*" >> "$CEL_ROOT/calls.log"
case "$1 $2" in
  'agent note') printf '{"pid":%s,"agent_status":"%s","ts":1,"agent_session":"%s"}\\n' "$3" "$4" "$5" > "$CEL_ROOT/state/session.json" ;;
  'agent wake') printf '{"pid":%s,"state":"%s","ts":1}\\n' "$3" "$4" > "$CEL_ROOT/state/wake.json" ;;
  *) exit 1 ;;
esac
""")
        cel.chmod(0o755)
        self.native = "6b90062c-f7b9-4cf4-859c-6bba6e90df1d"
        self.socket = self.root / "native.sock"
        self.env = {"CEL_ROOT": str(self.root), "CEL_AGENT_PID": str(os.getpid()),
                    "CEL_INBOX_ME": "widget-orch", "CEL_INBOX_WS": "demo",
                    "CLAUDE_CODE_MESSAGING_SOCKET": str(self.socket)}

    def hook(self, event, verdict=None, **extra):
        payload = {"session_id": self.native, "cwd": str(self.root), "hook_event_name": event,
                   "transcript_path": str(self.root / (self.native + ".jsonl")), **extra}
        with patch.dict(os.environ, self.env), patch.object(sys, "stdin", io.StringIO(json.dumps(payload))), \
                patch.object(idle, "watch") as watch:
            idle.sandbox_hook(event, verdict)
        return watch

    def calls(self):
        try:
            return (self.root / "calls.log").read_text().splitlines()
        except FileNotFoundError:
            return []

    def session(self):
        return json.loads((self.root / "state" / "session.json").read_text())

    def listen(self):
        listener = socket.socket(socket.AF_UNIX)
        self.addCleanup(listener.close)
        listener.bind(str(self.socket))
        listener.listen()

    def test_session_start_notes_idle_and_watches_with_the_runtimes_own_report(self):
        self.listen()
        watch = self.hook("SessionStart", source="startup")
        self.assertEqual(self.calls(), [f"agent note {os.getpid()} idle {self.native}"])
        watch.assert_called_once()
        root, record_path, state_path, target, _ = watch.call_args.args
        self.assertEqual(root, str(self.root))
        self.assertEqual(record_path, str(self.root / "state" / "session.json"))
        self.assertEqual(state_path, self.root / "state" / "claude-wake" / "state.json")
        self.assertTrue(target["sandbox"])
        self.assertEqual((target["pid"], target["session"], target["name"], target["workspace"]),
                         (os.getpid(), self.native, "widget-orch", "demo"))

    def test_turn_edges_note_state_and_only_session_hooks_start_the_watcher(self):
        self.listen()
        self.assertEqual(self.hook("UserPromptSubmit").call_count, 1)
        self.assertEqual(self.session()["agent_status"], "working")
        self.assertEqual(self.hook("Stop", "idle").call_count, 0)
        self.assertEqual(self.session()["agent_status"], "idle")
        self.assertEqual(self.hook("Stop", "working").call_count, 0)
        self.assertEqual(self.session()["agent_status"], "working")
        self.assertEqual(self.hook("SessionStart", source="compact").call_count, 1)
        self.assertEqual(self.session()["agent_status"], "working")

    def test_a_subagent_or_foreign_payload_reports_nothing(self):
        self.hook("Stop", "idle", agent_id="sub-1")
        self.hook("Stop", "maybe")
        self.hook("SessionStart", source="other")
        self.assertEqual(self.calls(), [])
        with self.assertRaises(ValueError):
            self.hook("Stop", "idle", session_id="not-a-uuid")
        with self.assertRaises(ValueError):
            self.hook("UserPromptSubmit", hook_event_name="Stop")
        self.assertEqual(self.calls(), [])

    def test_a_process_that_is_not_its_runtime_is_refused_before_any_report(self):
        child = subprocess.Popen(["sleep", "30"])
        self.addCleanup(child.wait)
        self.addCleanup(child.kill)
        self.env["CEL_AGENT_PID"] = str(child.pid)
        with self.assertRaisesRegex(ValueError, "not a child of its runtime"):
            self.hook("SessionStart", source="startup")
        self.assertEqual(self.calls(), [])

    def test_no_native_socket_says_deaf_and_keeps_the_mail(self):
        self.env["CLAUDE_CODE_MESSAGING_SOCKET"] = ""
        watch = self.hook("SessionStart", source="startup")
        watch.assert_not_called()
        self.assertEqual(json.loads((self.root / "state" / "wake.json").read_text())["state"], "deaf")
        state = json.loads((self.root / "state" / "claude-wake" / "state.json").read_text())
        self.assertEqual(state["status"], "unavailable")

    def test_the_watcher_judges_the_runtimes_report_not_a_receipt(self):
        self.listen()
        self.hook("SessionStart", source="startup")
        record = self.root / "state" / "session.json"
        target = {"sandbox": True, "pid": os.getpid(), "pid_start": idle.proc_identity(os.getpid())[1],
                  "session": self.native, "name": "widget-orch", "workspace": "demo",
                  "socket": str(self.socket), "transcript": str(self.root / (self.native + ".jsonl"))}
        state = {"target": target, "attempts": 0}
        state_path = self.root / "state" / "claude-wake" / "state.json"
        with patch.object(idle, "unread", return_value="mail"), patch.object(idle, "send_wake") as send:
            idle.tick(str(self.root), str(record), state_path, target, state, 1000)
            self.assertEqual(send.call_count, 1)
            self.hook("UserPromptSubmit")
            idle.tick(str(self.root), str(record), state_path, target, state, 9999)
            self.assertEqual(state["status"], "waiting_for_idle")
            self.assertEqual(send.call_count, 1)
        for key, value in [("pid_start", "reused-pid"), ("session", "1b90062c-f7b9-4cf4-859c-6bba6e90df1d")]:
            with self.subTest(key=key), patch.object(idle, "unread") as unread:
                with self.assertRaises(ValueError):
                    idle.tick(str(self.root), str(record), state_path, dict(target, **{key: value}), state, 1000)
                unread.assert_not_called()

    def test_the_watcher_says_watching_then_deaf_once_a_minute(self):
        target = {"sandbox": True, "pid": os.getpid()}
        states = iter(["pending", "notified_not_delivered", "blocked_receipt_unknown"])
        clock = iter([1000, 1030, 1061])

        def tick(root, record_path, state_path, target, state, now):
            state["status"] = next(states)

        sleeps = []
        real_sleep = idle.time.sleep

        # idle.time IS the time module, so this patch is everyone's sleep:
        # subprocess.run(timeout=...) in the wake note sleeps while its child
        # exits. Only the watcher's poll counts; any other sleep is real.
        def sleep(seconds):
            if seconds != idle.POLL_SECONDS:
                return real_sleep(seconds)
            sleeps.append(seconds)
            if len(sleeps) == 3:
                raise StopIteration

        with patch.dict(os.environ, self.env), patch.object(idle, "tick", side_effect=tick), \
                patch.object(idle.time, "time", side_effect=lambda: next(clock)), \
                patch.object(idle.time, "sleep", side_effect=sleep), \
                patch.object(idle, "proc_identity", return_value=(1, "start")), \
                self.assertRaises(StopIteration):
            idle.watch(str(self.root), "unused", self.root / "state.json", target, 0)
        self.assertEqual([c for c in self.calls() if c.startswith("agent wake")],
                         [f"agent wake {os.getpid()} watching", f"agent wake {os.getpid()} deaf"])


if __name__ == "__main__":
    unittest.main()
