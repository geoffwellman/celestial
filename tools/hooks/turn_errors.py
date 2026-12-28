#!/usr/bin/env python3
"""The one table for a turn that ended in an error.

The numbers and the reason lists are in turn-errors.json beside this file. This
module is the only code that reads a runtime's error text, works out when the
next try is due and tells core. The Claude watcher imports it; the omp and Pi
hook and the host's shell call its command line (`python3 turn_errors.py`).

A reason is short and has no message body in it: a status code and a word,
such as "429 rate_limit". Only the parts a strict pattern finds are kept.
"""
import hashlib
import json
import re
import subprocess
import sys
import time
import unicodedata
from pathlib import Path

POLICY_PATH = Path(__file__).resolve().with_name("turn-errors.json")


class PolicyError(ValueError):
    """The table cannot be read. Callers treat the error as unknown, never as idle."""


def policy():
    # Read when it is needed, not at import: a broken table must not stop the
    # watcher that imports this module from running.
    try:
        return json.loads(POLICY_PATH.read_text())
    except (OSError, ValueError) as error:
        raise PolicyError("turn-errors.json cannot be read: " + str(error))


def pause_seconds(count):
    """The wait after the count-th error turn in a row: 10, 20, 40, then 60 minutes."""
    pauses = [minutes * 60 for minutes in policy()["pause_minutes"]]
    return pauses[min(max(count, 1), len(pauses)) - 1]


def spread_seconds(name):
    """This agent's own extra wait, whole minutes from 0 to the maximum, from its name."""
    maximum = policy()["spread_max_minutes"] * 60
    digest = hashlib.sha256(name.encode()).digest()
    return (digest[0] % (maximum // 60 + 1)) * 60


def next_try(last, count, name, until=None):
    """When the next try is due. `until` is when the refusal says the account is
    back: it replaces the table, plus this agent's spread, and never reaches past
    the hour after the last try."""
    if until is None:
        return last + pause_seconds(count) + spread_seconds(name)
    return min(until + spread_seconds(name), last + stuck_seconds())


def stuck_seconds():
    """How long a passing error may go without a good turn before core is told."""
    return policy()["stuck_minutes"] * 60


def kind(reason, count):
    """`passes` (tried again on its own), or `stops` (not tried on its own: mail
    wakes it under the pause, and core is told). An unknown reason is tried
    unknown_tries times, then treated as one that stops."""
    data = policy()
    tokens = set(re.findall(r"[a-z0-9_]+", reason.lower()))
    if tokens & set(data["stopping"]):
        return "stops"
    if tokens & set(data["passing"]):
        return "passes"
    return "passes" if count <= data["unknown_tries"] else "stops"


def reason_text(raw):
    """One line, control characters out, cut to the fixed length."""
    spaced = "".join(" " if unicodedata.category(c) == "Cc" else c for c in raw)
    return " ".join(spaced.split())[:policy()["reason_max"]]


def parse(error_code, text):
    """The shown reason, the model and the reset time, from a runtime's error code
    and the text it wrote about the error. Only what a strict pattern finds is kept:
    a status code of 4xx or 5xx written as an API status, and the words the table
    knows. Any other word of the text is never kept."""
    data = policy()
    known = set(data["stopping"]) | set(data["passing"]) | set(data["known_codes"])
    found = {"reason": "unknown", "model": None, "until": None}
    status = re.search(r"^API Error: ([45]\d\d)\b|^([45]\d\d)\b|\(([45]\d\d)\)|\bHTTP ([45]\d\d)\b", text)
    status_code = next((group for group in (status.groups() if status else ()) if group), None)
    word = error_code if error_code in known else None
    if word is None:
        words = [token for token in re.findall(r"[a-z0-9_]+", text.lower()) if token in known and not token.isdigit()]
        word = words[0] if words else None
    if word is None:
        lowered = text.lower()
        word = next((keyword for phrase, keyword in (tuple(p) for p in data["keywords"]) if phrase in lowered), None)
    parts = [part for part in (status_code, word) if part]
    if parts:
        found["reason"] = reason_text(" ".join(parts))
    model = re.search(r"\bmodel ([a-z][a-z0-9.]*-[a-z0-9.-]+)", text)
    if model and any(c.isdigit() for c in model.group(1)) and len(model.group(1)) <= 64:
        found["model"] = model.group(1)
    back = re.search(r"resets in (?:(\d+)h)?(?:(\d+)m)?", text)
    if back and (back.group(1) or back.group(2)):
        found["until"] = int(back.group(1) or 0) * 3600 + int(back.group(2) or 0) * 60
    return found


CLAUDE_WRITTEN = ("API Error", "API returned an empty or malformed response")


def from_claude(error_code, text):
    """Claude Code's StopFailure: its `error` code, and its `last_assistant_message`
    only when Claude Code wrote it (a request's API Error, or a cut stream), never the model's words."""
    return parse(error_code, text if text.startswith(CLAUDE_WRITTEN) else "")


def from_text(text):
    """omp's and Pi's error message, read with the same patterns."""
    return parse("", text)


def since_text(since):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(since))


def cel_command(root, *args):
    return [str(Path(root) / "bin" / "cel"), *args]


def core_text(kind_name, name, reason, model, since):
    named = reason + (" on " + model if model else "")
    if kind_name == "stuck":
        return (name + " has ended its turns on " + named + " for over an hour, with no good turn since " +
                since_text(since) + ". It is tried again on its pause.")
    return (name + " ended its turn on " + named + ", which does not pass by itself: it is not tried again on " +
            "its own. Since " + since_text(since) + ".")


def tell_core(root, name, workspace, kind_name, reason, model, since):
    """The one message to core about an error turn; whether it was sent. One condition key per
    reason and model, so every agent in one full account rolls into one open item."""
    key = ("turn-error-stuck:" if kind_name == "stuck" else "turn-error:") + reason + (":" + model if model else "")
    return subprocess.run(cel_command(root, "inbox", "send", "core", core_text(kind_name, name, reason, model, since),
                                      "--from", name, "--workspace", workspace, "--kind", "escalation", "--fp", key),
                          capture_output=True, timeout=10).returncode == 0


def main(argv):
    command, args = argv[0], argv[1:]
    if command == "reason-claude":
        print(json.dumps(from_claude(args[0], args[1])))
    elif command == "reason-text":
        print(json.dumps(from_text(args[0])))
    elif command == "clean":
        print(reason_text(args[0]))
    elif command == "plan":
        last, count, name = int(args[0]), int(args[1]), args[2]
        until = int(args[3]) if len(args) > 3 and args[3] else None
        reason = args[4]
        print(json.dumps({"kind": kind(reason, count), "next": next_try(last, count, name, until)}))
    elif command == "tell-core":
        root, kind_name, name, workspace, reason, model, since = args[:7]
        return 0 if tell_core(root, name, workspace, kind_name, reason, model, int(since)) else 1
    else:
        raise SystemExit("turn_errors: unknown command " + command)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
