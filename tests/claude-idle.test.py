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


TURN_ERRORS = ROOT / "tools/hooks/turn_errors.py"


def load_turn_errors():
    # The one table and its arithmetic. Loaded per test, so a missing module
    # fails only the tests that need it.
    spec = importlib.util.spec_from_file_location("turn_errors", TURN_ERRORS)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class TurnErrorTests(unittest.TestCase):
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
                    "agent_session": {"value": self.native}}
        self.set_error("429 rate_limit")
        self.state = {"target": self.target, "attempts": 0}
        self.sent = subprocess.CompletedProcess([], 0)  # what cel answers when a message went out

    def set_error(self, reason, count=1, since=1000, ts=1000):
        self.row.update(agent_status="error", agent_error=reason, ts=ts,
                        error_since=since, error_count=count)
        self.record.write_text(json.dumps(self.row))

    def tick(self, fingerprint, now, owner=""):
        with patch.object(idle, "unread", return_value=fingerprint), \
                patch.object(idle, "owner_waiting", return_value=owner, create=True):
            idle.tick(str(ROOT), str(self.record), self.state_path, self.target, self.state, now)

    def test_a_passing_error_is_tried_again_after_its_pause_even_with_no_mail(self):
        with patch.object(idle, "send_wake") as send:
            self.tick(None, 1000 + 599)
            send.assert_not_called()
            self.tick(None, 1000 + 600 + 5 * 60)
            self.assertEqual(send.call_count, 1)
        content = send.call_args.args[2]
        self.assertIn("ended in an error", content)
        self.assertIn("429 rate_limit", content)
        self.assertIn("may have been cut", content)

    def test_a_stopping_error_is_woken_by_mail_only_and_only_after_the_pause(self):
        self.set_error("400 invalid_request_error")
        with patch.object(idle, "send_wake") as send:
            self.tick(None, 5000)
            self.tick("mail-1", 1000 + 599)
            send.assert_not_called()
            self.tick("mail-1", 1000 + 600 + 5 * 60)
            self.assertEqual(send.call_count, 1)

    def test_owner_mail_is_not_held_back_by_the_pause(self):
        self.set_error("400 invalid_request_error")
        with patch.object(idle, "send_wake") as send:
            self.tick("owner-mail", 1005, owner="his-1")
            self.assertEqual(send.call_count, 1)

    def test_one_unread_mail_from_the_owner_wakes_a_failing_agent_once_not_after_every_failure(self):
        # The woken turn fails before it reads the mail, so the same mail is still there.
        with patch.object(idle, "send_wake") as send:
            self.tick("owner-mail", 1005, owner="his-1")
            self.assertEqual(send.call_count, 1)
            self.set_error("429 rate_limit", count=2, ts=1010)
            self.tick("owner-mail", 1015, owner="his-1")
            self.tick("owner-mail-and-roots", 1020, owner="his-1")
            self.assertEqual(send.call_count, 1, "his one word is one wake; then the pause holds")
            self.tick("owner-mail-two", 1025, owner="his-1 his-2")
            self.assertEqual(send.call_count, 2, "a new word from him is a new wake")

    def test_a_try_at_its_time_is_the_wake_for_the_owners_mail_that_waits(self):
        # His mail waits when the table's try comes, and that turn fails before it reads it.
        with patch.object(idle, "send_wake") as send, patch.object(idle.subprocess, "run"):
            self.tick("owner-mail", 2000, owner="his-1")
            self.assertEqual(send.call_count, 1)
            self.set_error("429 rate_limit", count=2, ts=2005)
            self.tick("owner-mail", 2012, owner="his-1")
            self.assertEqual(send.call_count, 1, "the try was the wake for it; the pause holds")
            self.tick("owner-mail-two", 2020, owner="his-1 his-2")
            self.assertEqual(send.call_count, 2, "a new word from him is a new wake")

    def test_a_count_of_the_owners_mail_that_failed_is_not_nothing_and_is_asked_again(self):
        self.set_error("400 invalid_request_error")
        with patch.object(idle, "send_wake") as send, patch.object(idle.subprocess, "run"), \
                patch.object(idle, "unread", return_value="mail-1"), \
                patch.object(idle, "owner_waiting", side_effect=[None, "his-1"], create=True) as asked:
            for second in (1000, 1005, 1010):
                idle.tick(str(ROOT), str(self.record), self.state_path, self.target, self.state, second)
            self.assertEqual((asked.call_count, send.call_count), (1, 0), "asked again after a pause, not on every poll")
            idle.tick(str(ROOT), str(self.record), self.state_path, self.target, self.state, 1015)
            self.assertEqual((asked.call_count, send.call_count), (2, 1))
        with patch.object(idle.subprocess, "run", side_effect=idle.subprocess.TimeoutExpired("cel", 10)):
            self.assertIsNone(idle.owner_waiting(str(ROOT), self.target))

    def test_a_wake_that_went_while_the_count_failed_counts_for_what_waited(self):
        with patch.object(idle, "send_wake") as send, patch.object(idle.subprocess, "run"):
            self.tick("owner-mail", 2000, owner=None)
            self.assertEqual(send.call_count, 1)
            self.set_error("429 rate_limit", count=2, ts=2005)
            self.tick("owner-mail", 2020, owner="his-1")
            self.assertEqual(send.call_count, 1)

    def test_core_is_told_again_when_the_message_could_not_be_sent(self):
        self.set_error("400 invalid_request_error")
        refused, sent = subprocess.CompletedProcess([], 1), subprocess.CompletedProcess([], 0)
        with patch.object(idle.subprocess, "run", side_effect=[refused, sent]) as run, patch.object(idle, "send_wake"):
            for second in range(1000, 1020, 5):
                self.tick(None, second)
        self.assertEqual(run.call_count, 2)

    def test_a_sandbox_error_is_not_handled_by_the_host_table(self):
        # The sandbox has the watcher and not the table: its error turns are another change (b303, part S).
        self.target["sandbox"] = True
        with patch.object(idle, "error_turn", side_effect=AssertionError("asked for the table")), \
                patch.object(idle, "validate_target", return_value=self.row), patch.object(idle, "send_wake") as send:
            self.tick(None, 99000)
            send.assert_not_called()

    def test_mail_from_root_is_held_by_the_pause(self):
        self.set_error("400 invalid_request_error")
        with patch.object(idle, "send_wake") as send:
            self.tick("root-mail", 1005)
            send.assert_not_called()

    def test_a_restart_of_the_watcher_keeps_the_next_try(self):
        with patch.object(idle, "send_wake") as send:
            self.tick(None, 1000 + 600 + 5 * 60)
            self.assertEqual(send.call_count, 1)
            self.state = json.loads(self.state_path.read_text())
            self.tick(None, 1000 + 600 + 5 * 60 + 599)
            self.assertEqual(send.call_count, 1)
            self.tick(None, 1000 + 2 * (600 + 5 * 60) + 1)
            self.assertEqual(send.call_count, 2)

    def test_the_pause_grows_with_each_error_turn_in_a_row(self):
        self.set_error("429 rate_limit", count=2)
        with patch.object(idle, "send_wake") as send:
            self.tick(None, 1000 + 1199)
            send.assert_not_called()
            self.tick(None, 1000 + 1200 + 5 * 60)
            self.assertEqual(send.call_count, 1)

    def test_a_stopping_error_is_told_to_core_once_at_once_with_its_reason(self):
        self.set_error("400 invalid_request_error")
        with patch.object(idle.subprocess, "run", return_value=self.sent) as run, patch.object(idle, "send_wake"):
            self.tick(None, 1000)
            self.tick(None, 1001)
        told = [c for c in run.call_args_list if "turn-error" in " ".join(c.args[0])]
        self.assertEqual(len(told), 1)
        self.assertIn("400 invalid_request_error", " ".join(told[0].args[0]))

    def test_a_passing_error_is_told_to_core_once_after_an_hour_without_a_pass(self):
        with patch.object(idle.subprocess, "run", return_value=self.sent) as run, patch.object(idle, "send_wake"):
            self.tick(None, 1000 + 3599)
            self.assertEqual(len([c for c in run.call_args_list if "turn-error" in " ".join(c.args[0])]), 0)
            self.tick(None, 1000 + 3700)
            self.tick(None, 1000 + 4000)
        told = [c for c in run.call_args_list if "turn-error" in " ".join(c.args[0])]
        self.assertEqual(len(told), 1)
        self.assertIn("429 rate_limit", " ".join(told[0].args[0]))

    def test_an_unknown_error_is_tried_three_times_then_only_told(self):
        self.set_error("unknown", count=3)
        with patch.object(idle, "send_wake") as send:
            self.tick(None, 1000 + 2399)
            send.assert_not_called()
            self.tick(None, 1000 + 2400 + 5 * 60)
            self.assertEqual(send.call_count, 1)
        self.set_error("unknown", count=4)
        with patch.object(idle.subprocess, "run", return_value=self.sent) as run, patch.object(idle, "send_wake") as send:
            self.tick(None, 9000)
            self.tick(None, 99000)
            send.assert_not_called()
        told = [c for c in run.call_args_list if "turn-error" in " ".join(c.args[0])]
        self.assertEqual(len(told), 1)

    def test_the_owners_mail_is_asked_for_once_per_new_mail_not_on_every_poll(self):
        self.set_error("400 invalid_request_error")
        with patch.object(idle, "send_wake"), patch.object(idle.subprocess, "run"), \
                patch.object(idle, "unread", return_value="mail-1"), \
                patch.object(idle, "owner_waiting", return_value="", create=True) as asked:
            for second in range(1000, 1100, 5):
                idle.tick(str(ROOT), str(self.record), self.state_path, self.target, self.state, second)
        self.assertEqual(asked.call_count, 1)

    def test_a_table_that_cannot_be_read_is_an_error_to_the_watcher_and_never_an_idle_turn(self):
        t = load_turn_errors()
        t.POLICY_PATH = self.path / "missing.json"
        with self.assertRaises(ValueError):
            t.kind("429 rate_limit", 1)

    def test_a_stopping_error_with_no_mail_is_never_tried_on_its_own(self):
        self.set_error("max_output_tokens")
        with patch.object(idle, "send_wake") as send, patch.object(idle.subprocess, "run"):
            self.tick(None, 1000 + 10 * 3600)
            send.assert_not_called()

    def test_a_state_note_that_could_not_be_written_is_written_again_until_it_is(self):
        pending = self.record.with_name(self.record.name + ".pending-state")
        pending.write_text(json.dumps({"pid": self.target["pid"], "pid_start": self.target["pid_start"],
                                       "state": "error", "native": self.native,
                                       "error": "429 rate_limit", "until": "", "model": ""}))
        failed, done = subprocess.CompletedProcess([], 1), subprocess.CompletedProcess([], 0)
        flush = {}
        with patch.object(idle.subprocess, "run", side_effect=[failed, done]) as run:
            idle.flush_pending_state(str(ROOT), self.record, self.target, flush, 100)
            self.assertTrue(pending.exists())
            idle.flush_pending_state(str(ROOT), self.record, self.target, flush, 101)
            self.assertTrue(pending.exists(), "the try waits for its pause")
            idle.flush_pending_state(str(ROOT), self.record, self.target, flush, 104)
            self.assertFalse(pending.exists())
        note = run.call_args_list[0].args[0]
        self.assertIn("note", note)
        self.assertIn("429 rate_limit", note)

    def test_the_flushed_note_carries_its_number_and_a_newer_one_kept_meanwhile_stays(self):
        pending = self.record.with_name(self.record.name + ".pending-state")
        note = {"pid": self.target["pid"], "pid_start": self.target["pid_start"], "native": self.native,
                "seq": "1000000000000000001", "state": "working", "error": "", "until": "", "model": ""}
        pending.write_text(json.dumps(note))

        def newer(*args, **kwargs):
            pending.write_text(json.dumps({**note, "seq": "1000000000000000002", "state": "idle"}))
            return subprocess.CompletedProcess([], 0)
        with patch.object(idle.subprocess, "run", side_effect=newer) as run:
            idle.flush_pending_state(str(ROOT), self.record, self.target, {}, 100)
        self.assertEqual(run.call_args.args[0][-1], "1000000000000000001")
        self.assertEqual(json.loads(pending.read_text())["state"], "idle", "the newer state is still owed")

    def test_a_kept_state_of_a_runtime_that_restarted_with_the_same_pid_is_dropped(self):
        pending = self.record.with_name(self.record.name + ".pending-state")
        pending.write_text(json.dumps({"pid": self.target["pid"], "pid_start": "1", "state": "idle",
                                       "native": self.native}))
        self.target["pid_start"] = "2"
        with patch.object(idle.subprocess, "run") as run:
            idle.flush_pending_state(str(ROOT), self.record, self.target, {}, 100)
        run.assert_not_called()
        self.assertFalse(pending.exists())

    def test_the_table_is_ten_twenty_forty_then_sixty_minutes(self):
        t = load_turn_errors()
        self.assertEqual([t.pause_seconds(n) for n in range(1, 6)], [600, 1200, 2400, 3600, 3600])

    def test_each_agent_adds_its_own_spread_of_zero_to_five_minutes_the_same_every_time(self):
        t = load_turn_errors()
        names = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel"]
        spreads = [t.spread_seconds(name) for name in names]
        for spread in spreads:
            self.assertIn(spread, range(0, 5 * 60 + 1, 60))
        self.assertGreater(len(set(spreads)), 1)
        self.assertEqual([t.spread_seconds(name) for name in names], spreads)

    def test_errors_sort_into_passing_stopping_and_unknown_by_their_reason(self):
        t = load_turn_errors()
        for reason in ["429 rate_limit", "408 timeout", "500 server_error", "529 overloaded_error",
                       "503", "overloaded", "connection error", "stream cut"]:
            self.assertEqual(t.kind(reason, 1), "passes", reason)
        for reason in ["400 invalid_request_error", "401 authentication_error", "403 permission_error",
                       "404 not_found_error", "413 request_too_large", "authentication_failed",
                       "billing_error", "invalid_request", "prompt_too_long", "max_output_tokens"]:
            self.assertEqual(t.kind(reason, 1), "stops", reason)
        self.assertEqual(t.kind("unknown", 3), "passes")
        self.assertEqual(t.kind("unknown", 4), "stops")

    def test_a_refusal_that_says_when_the_account_is_back_replaces_the_table_up_to_the_hour(self):
        t = load_turn_errors()
        spread = t.spread_seconds("lane")
        self.assertEqual(t.next_try(last=1000, count=1, name="lane", until=1000 + 120),
                         1000 + 120 + spread)
        self.assertEqual(t.next_try(last=1000, count=1, name="lane", until=1000 + 7800), 1000 + 3600)

    def test_the_reason_from_claude_takes_only_strict_parts_of_its_api_error(self):
        t = load_turn_errors()
        text = ("API Error: 400 {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\","
                "\"message\":\"the secret prompt text\"}}")
        reason = t.from_claude("unknown", text)
        self.assertEqual(reason["reason"], "400 invalid_request_error")
        self.assertNotIn("secret", json.dumps(reason))
        cooling = ("API Error: Request rejected (429) \u00b7 All credentials for model claude-opus-5-5 "
                   "are cooling down (last error: rate_limit_error: detail with fixture-token-7f3)")
        reason = t.from_claude("rate_limit", cooling)
        self.assertEqual(reason["reason"], "429 rate_limit")
        self.assertEqual(reason["model"], "claude-opus-5-5")
        self.assertNotIn("fixture-token-7f3", json.dumps(reason))
        own_words = t.from_claude("rate_limit", "Please run /login with fixture-token-7f3")
        self.assertEqual(own_words["reason"], "rate_limit")
        self.assertNotIn("fixture-token-7f3", json.dumps(own_words))
        self.assertEqual(t.from_claude("something-odd", "no api error here")["reason"], "unknown")

    def test_a_resets_in_time_in_a_refusal_is_read_as_its_back_time(self):
        t = load_turn_errors()
        reason = t.from_claude("rate_limit", "API Error: Request rejected (429) pool work is full: "
                                              "every account in it is cooling down (resets in 2h10m)")
        self.assertEqual(reason["until"], 7800)

    def test_a_cut_stream_is_read_from_its_malformed_response_text_and_tried_again(self):
        t = load_turn_errors()
        reason = t.from_claude("unknown", "API returned an empty or malformed response (HTTP 200) "
                                          "\u00b7 stream_truncated: partial body")
        self.assertEqual(reason["reason"], "stream_truncated")
        self.assertEqual(t.kind(reason["reason"], 1), "passes")

    def test_the_pause_counts_from_the_end_of_the_failed_turn_not_from_the_wake_before_it(self):
        with patch.object(idle, "send_wake") as send:
            self.tick(None, 1900)
            self.assertEqual(send.call_count, 1)
            # the woken turn ran about three minutes and failed at 2080
            self.set_error("429 rate_limit", count=2, since=1000, ts=2080)
            self.tick(None, 2080 + 1199)
            self.assertEqual(send.call_count, 1)
            self.tick(None, 2080 + 1200 + 5 * 60)
            self.assertEqual(send.call_count, 2)

    def test_a_reason_is_one_line_without_control_characters_and_cut(self):
        t = load_turn_errors()
        self.assertEqual(t.reason_text("  a\x1b[31m\n b  "), "a [31m b")
        self.assertEqual(len(t.reason_text("x" * 1000)), 300)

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
