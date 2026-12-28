import importlib.util
import json
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("turn_errors", ROOT / "tools/hooks/turn_errors.py")
te = importlib.util.module_from_spec(spec)
spec.loader.exec_module(te)
POLICY = json.loads((ROOT / "tools/hooks/turn-errors.json").read_text())


class PacingTests(unittest.TestCase):
    def test_the_pause_is_10_20_40_then_an_hour(self):
        self.assertEqual([te.pause_seconds(n) for n in (1, 2, 3, 4, 9)], [600, 1200, 2400, 3600, 3600])

    def test_the_spread_is_fixed_per_agent_and_within_five_minutes(self):
        spread = te.spread_seconds("alpha-orch")
        self.assertEqual(spread, te.spread_seconds("alpha-orch"))
        self.assertTrue(0 <= spread <= 300 and spread % 60 == 0)

    def test_the_next_try_counts_from_the_end_of_the_turn(self):
        self.assertEqual(te.next_try(1000, 2, "alpha-orch"), 1000 + 1200 + te.spread_seconds("alpha-orch"))

    def test_a_stated_reset_replaces_the_table_but_not_past_the_hour(self):
        name = "alpha-orch"
        spread = te.spread_seconds(name)
        self.assertEqual(te.next_try(1000, 1, name, until=600), 600 + spread)
        self.assertEqual(te.next_try(1000, 1, name, until=10**6), 1000 + 3600)


class SortingTests(unittest.TestCase):
    def test_a_request_error_does_not_pass_by_itself(self):
        for reason in ("400 invalid_request", "401 authentication_failed", "403", "404",
                       "413 request_too_large", "prompt_too_long", "billing_error", "max_output_tokens"):
            self.assertEqual(te.kind(reason, 1), "stops", reason)

    def test_throttling_and_outages_pass(self):
        for reason in ("429 rate_limit", "529 overloaded", "500 server_error", "503", "408",
                       "stream_truncated", "connection"):
            self.assertEqual(te.kind(reason, 1), "passes", reason)

    def test_an_unknown_reason_is_tried_three_times_then_stops(self):
        self.assertEqual([te.kind("unknown", n) for n in (1, 2, 3, 4)],
                         ["passes", "passes", "passes", "stops"])


class ReasonTests(unittest.TestCase):
    def test_the_refusal_of_20_december_is_shown_as_429_rate_limit_with_its_model(self):
        text = ("API Error: Request rejected (429) · All credentials for model claude-opus-5-5 "
                "are cooling down (last error: rate_limit_error: ...)")
        found = te.from_claude("rate_limit", text)
        self.assertEqual(found["reason"], "429 rate_limit")
        self.assertEqual(found["model"], "claude-opus-5-5")

    def test_a_400_is_not_shown_as_unknown(self):
        text = 'API Error: 400 {"type":"error","error":{"type":"invalid_request_error"}}'
        self.assertEqual(te.from_claude("unknown", text)["reason"], "400 invalid_request_error")

    def test_a_cut_stream_is_shown_as_stream_truncated(self):
        text = "API returned an empty or malformed response (stream_truncated)"
        self.assertEqual(te.from_claude("unknown", text)["reason"], "stream_truncated")

    def test_words_the_model_wrote_are_never_kept(self):
        found = te.from_claude("unknown", "I could not finish: 429 rate_limit in my plan")
        self.assertEqual(found["reason"], "unknown")
        self.assertIsNone(found["model"])

    def test_the_reset_time_is_read_from_resets_in(self):
        found = te.from_claude("rate_limit", "API Error: 429 rate_limit, resets in 2h10m")
        self.assertEqual(found["until"], 7800)

    def test_a_reason_is_one_line_without_control_characters_and_cut(self):
        self.assertEqual(te.reason_text("rate\x1b_limit\n\tx"), "rate _limit x")
        self.assertEqual(len(te.reason_text("a" * 400)), POLICY["reason_max"])

    def test_a_word_after_model_is_a_model_only_when_it_is_a_model_id(self):
        found = te.from_text("the model overloaded and token secret-7f3 failed")
        self.assertIsNone(found["model"])
        self.assertEqual(found["reason"], "overloaded")
        self.assertNotIn("secret", json.dumps(found))
        self.assertEqual(te.from_text("refused for model claude-opus-5-5")["model"], "claude-opus-5-5")

    def test_omp_and_pi_errors_read_with_the_same_patterns(self):
        self.assertEqual(te.from_text("Connection error.")["reason"], "connection")
        self.assertEqual(te.from_text("429 rate limit reached")["reason"], "429 rate_limit")


if __name__ == "__main__":
    unittest.main()
