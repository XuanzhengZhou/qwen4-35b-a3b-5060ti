"""Offline matching, grading and streaming checks, no model or credentials needed."""
import csv
import json
from pathlib import Path
import unittest

import replay


class ReplayTest(unittest.TestCase):
    def test_24_recorded_prompts(self):
        with Path(__file__).with_name("direct.csv").open() as source:
            actual = [r for r in csv.DictReader(source) if r["run"] == "F2"]
        plan = list(replay.agenda())
        self.assertEqual(len(plan), 24)
        expected = [(int(r["repeat"]), r["group"], int(r["n"]), r["input_id"]) for r in actual]
        self.assertEqual([(i, k, n, replay.digest(p)) for i, k, n, p, _ in plan], expected)

    def test_strict_copy(self):
        for kind, every in (("copy", 0), ("sparse", 7), ("dense", 1)):
            result = replay.source(30, every)
            self.assertTrue(replay.grade(kind, 30, result + "\n", "stop"))
            self.assertFalse(replay.grade(kind, 30, result, "length"))
            self.assertFalse(replay.grade(kind, 30, result.replace("backend.fetch", "backend.load"), "stop"))
        self.assertEqual(replay.source(30, 7).count("def load_"), 4)

    def test_json_does_not_allow_repeated_or_reordered_keys(self):
        ref = ('[{"id":1,"name":"item_1","category":"alpha","value":7,'
               '"active":false,"tags":["t1","t2"]}]')
        self.assertTrue(replay.grade("series", 1, ref, "stop"))
        for wrong in (ref.replace('"id":1', '"id":2,"id":1'),
                      ref.replace('"id":1,"name":"item_1"', '"name":"item_1","id":1'),
                      ref.replace("false", "0"), "[]", ref + "done"):
            self.assertFalse(replay.grade("series", 1, wrong, "stop"))

    def test_stream_ignores_empty_first_and_usage_frames(self):
        def frame(delta, stop=None):
            return b"data: " + json.dumps({"choices": [{"delta": delta, "finish_reason": stop}]}).encode()

        stream = [frame({"role": "assistant", "content": ""}), frame({"content": "a"}),
                  frame({"content": "b"}), frame({}, "stop"),
                  b'data: {"choices":[],"usage":{"completion_tokens":2}}', b"data: [DONE]"]
        msg, stop, tokens, timestamps = replay.collect(stream, iter([0, 1, 2, 3, 4, 5]).__next__)
        self.assertEqual((msg, stop, tokens), ("ab", "stop", 2))
        self.assertEqual(len(timestamps), 2)
        for incomplete in (stream[:3], stream[:-2], stream[:-1], [frame({"tool_calls": [1]})] + stream):
            with self.assertRaises(ValueError):
                replay.collect(incomplete)


if __name__ == "__main__":
    unittest.main()
