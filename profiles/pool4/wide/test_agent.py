"""No network or generated code execution in these checks."""
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import agent


class AgentTest(unittest.TestCase):
    def test_source_and_target_are_fixed(self):
        with TemporaryDirectory() as path:
            task = agent.Task(Path(path), "logs", "stream_logs", "def stream_logs():\n    pass\n", 6)
            with self.assertRaises(ValueError):
                task.call("write_file", {"path": task.dst, "content": "early"})
            self.assertEqual(task.call("read_file", {"path": task.src}), task.original)
            for target in ("../logs.py", task.src, "/etc/hosts", "./" + task.dst):
                with self.assertRaises(ValueError):
                    task.call("write_file", {"path": target, "content": "unsafe"})
            with self.assertRaises(ValueError):
                task.call("run_tests", {"cmd": "not allowed"})
            task.call("write_file", {"path": task.dst, "content": task.expected})
            self.assertFalse(task.verified())
            self.assertTrue(task.call("run_tests", {}).startswith("PASS"))
            self.assertTrue(task.verified())
            task.call("write_file", {"path": task.dst, "content": "bad"})
            self.assertFalse(task.verified())
            self.assertTrue(task.call("run_tests", {}).startswith("FAIL"))

    def test_streamed_arguments_must_match(self):
        call = dict(id="a", call_id="c", type="function_call", arguments="{}", name="run_tests")
        reply = dict(status="completed", usage={"output_tokens": 7}, output=[call])
        events = [dict(type="response.created"),
                  dict(type="response.function_call_arguments.delta", item_id="a", delta="{}"),
                  dict(type="response.function_call_arguments.done", item_id="a", arguments="{}"),
                  dict(type="response.completed", response=reply)]
        stream = [b"data: " + json.dumps(dict(e, sequence_number=i)).encode() for i, e in enumerate(events)]
        self.assertEqual(agent.collect(stream), reply)
        for broken in (stream[1:], stream[:-1], stream[:1] + stream[2:],
                       [line.replace(b'"delta": "{}"', b'"delta": "[]"') for line in stream]):
            with self.assertRaises(ValueError):
                agent.collect(broken)


if __name__ == "__main__":
    unittest.main()
