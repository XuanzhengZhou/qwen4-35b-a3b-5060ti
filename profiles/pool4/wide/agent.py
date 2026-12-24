"""Run the three whole-file tasks from the daily suite on a loopback Responses server."""
import argparse
from collections import defaultdict
import hashlib
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import time
import urllib.request

from replay import NoRedirect, unique_keys

FIXTURES = {
    "logs": ("stream_logs", "c0d2a9108cd5c77620b011311a939ae2979e20f3158877eb8c3a3dc20e5689ab"),
    "structured": ("check_format", "725c8fee3eb4ce7b9fe2c746fd22ec0e3b0fe1e7c66fcc8279ef38a7fc58f3e5"),
    "grammar": ("grammar_spec", "024b51a0ec31f42b37bfa619224b162038bd6b5280725cee85e76c2d8856cf55"),
}
INSTRUCTIONS = ("You are an engineering agent. Use the available tools, validate the result, "
                "and return only the requested final answer. Never invent a tool result.")
SCHEMAS = {
    "read_file": ("Read a UTF-8 file in this task workspace.", ["path"]),
    "write_file": ("Create or replace the complete file. Content must be a single string, including newlines.",
                   ["path", "content"]),
    "run_tests": ("Run the regression tests on the saved file. No arguments.", []),
}


def read_fixture(module, source):
    # Keep the same input bytes across engine releases. These modules are read as text only.
    path = (source / "serve/api" / f"{module}.py" if source is not None
            else Path(__file__).with_name("fixtures") / f"{module}.py.txt")
    content = path.read_bytes()
    if hashlib.sha256(content).hexdigest() != FIXTURES[module][1]:
        raise ValueError(f"Unexpected {module}.py revision")
    return content.decode("utf-8")


def tool_spec(name):
    desc, args = SCHEMAS[name]
    params = dict(type="object", properties={k: dict(type="string") for k in args},
                  required=args, additionalProperties=False)
    return dict(type="function", name=name, description=desc, parameters=params)


class Task:
    def __init__(self, root, module, function, original, variant):
        self.src = f"serve/api/{module}.py"
        self.dst = f"example/{module}.py"
        self.output = root / self.dst
        self.original = original
        self.read = self.passed = False
        self.steps = []
        prefix = ("client", "demo", "review")[variant % 3]
        old, new = f"def {function}(", f"def {prefix}_{function}("
        if original.count(old) != 1:
            raise ValueError("Unexpected fixture")
        self.expected = original.replace(old, new)
        self.prompt = (f"给独立示例工程新建 {self.dst}。先读取原文件 {self.src}，将完整内容复制到新文件，"
                       f"唯一改动是把 {old} 改为 {new}。保留所有空行、注释和其他符号，不改源文件。"
                       "新建后用 run_tests 验证，通过后只回复 PASS。")

    def verified(self):
        return self.passed and self.output.read_text(encoding="utf-8").rstrip("\n") == self.expected.rstrip("\n")

    def call(self, name, args):
        if (name not in SCHEMAS or not isinstance(args, dict) or set(args) != set(SCHEMAS[name][1])
                or any(not isinstance(x, str) or len(x) > 32000 for x in args.values())):
            raise ValueError("invalid tool or arguments")
        if name == "read_file" and args["path"] == self.src:
            self.read = True
            result = self.original
        elif name in ("read_file", "run_tests") and not self.output.exists():
            raise ValueError("target missing")
        elif name == "write_file" and not self.read:
            raise ValueError("read source first")
        elif "path" in args and args["path"] != self.dst:
            raise ValueError("unknown file")
        elif name == "read_file":
            result = self.output.read_text(encoding="utf-8")
        elif name == "write_file":
            # All writes go to a fixed path inside a fresh temporary directory.
            self.output.parent.mkdir(exist_ok=True)
            self.output.write_text(args["content"], encoding="utf-8")
            self.passed = False
            result = "updated " + self.dst
        else:
            # Never execute model output. Only compare the requested file.
            text = self.output.read_text(encoding="utf-8").rstrip("\n")
            reference = self.expected.rstrip("\n")
            self.passed = text == reference
            if self.passed:
                result = "PASS: all lines validated"
            else:
                a, b = text.splitlines(), reference.splitlines()
                i = next((j for j, (x, y) in enumerate(zip(a, b)) if x != y), min(len(a), len(b)))
                result = f"FAIL: first difference at line {i+1}, received {len(a)} lines, expected {len(b)}."
        self.steps.append(name)
        return result


def answer(items):
    return "".join(c.get("text", "") for x in items if x["type"] == "message" for c in x["content"])


def collect(stream):
    created = False
    last = None
    pieces, done, text = defaultdict(list), {}, []
    for line in stream:
        if not line.startswith(b"data:"):
            continue
        data = line[5:].strip()
        if data == b"[DONE]":
            break
        event = json.loads(data)
        name, number = event["type"], event.get("sequence_number")
        if last is not None and number is not None and number != last + 1:
            raise ValueError("Responses sequence gap")
        last = number
        if name == "response.created":
            created = True
        elif name in ("error", "response.incomplete", "response.failed"):
            raise ValueError(name)
        elif name == "response.output_text.delta":
            text.append(event["delta"])
        elif name == "response.function_call_arguments.delta":
            pieces[event["item_id"]].append(event["delta"])
        elif name == "response.function_call_arguments.done":
            key = event["item_id"]
            if key in done or "".join(pieces[key]) != event["arguments"]:
                raise ValueError("Inconsistent tool arguments")
            done[key] = event["arguments"]
        elif name == "response.completed":
            obj = event["response"]
            calls = [x for x in obj["output"] if x["type"] == "function_call"]
            if (not created or obj["status"] != "completed" or not obj.get("usage")
                    or set(pieces) != set(done) or len(done) != len(calls)
                    or done != {x["id"]: x["arguments"] for x in calls}
                    or "".join(text) != answer(obj["output"])):
                raise ValueError("Incomplete or inconsistent response")
            return obj
    raise ValueError("Missing completion event")


def run(task, args, key, variant):
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    items = [dict(role="user", content=task.prompt)]
    tokens = errors = 0
    ok = False
    start = time.perf_counter()
    for step in range(1, 9):
        payload = dict(model="qwen4-35b-a3b", stream=True, store=False, input=items,
                       instructions=INSTRUCTIONS, tools=[tool_spec(k) for k in SCHEMAS],
                       tool_choice="auto", reasoning=dict(effort="high"), reasoning_budget_tokens=0)
        if args.greedy:
            payload.update(temperature=0, seed=1700 + variant)
        req = urllib.request.Request(f"http://127.0.0.1:{args.port}/v1/responses",
                                     json.dumps(payload, ensure_ascii=False).encode(),
                                     {"Authorization": "Bearer " + key, "Content-Type": "application/json"})
        with opener.open(req, timeout=90) as stream:
            obj = collect(stream)
        tokens += obj["usage"]["output_tokens"]
        items.extend(obj["output"])
        calls = [x for x in obj["output"] if x["type"] == "function_call"]
        if not calls:
            ok = answer(obj["output"]).strip() == "PASS" and task.verified()
            break
        if not all(x.get("call_id") for x in calls) or len({x["call_id"] for x in calls}) != len(calls):
            raise ValueError("Missing or duplicate tool call ID")
        for call in calls:
            try:
                result = task.call(call["name"], json.loads(call["arguments"], object_pairs_hook=unique_keys))
            except (ValueError, TypeError, RecursionError) as exc:
                result = "Tool error: " + str(exc)[:260]
                errors += 1
            items.append(dict(type="function_call_output", call_id=call["call_id"], output=result))
    return dict(variant=variant, greedy=args.greedy, ok=ok, files_ok=task.verified(), steps=task.steps,
                requests=step, completion=tokens, tool_errors=errors, wall=round(time.perf_counter() - start, 5))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, help="Override the bundled, hash-checked Basalt v0.9.0 benchmark inputs")
    parser.add_argument("--port", type=int, default=18091)
    parser.add_argument("--key-file", type=Path, default=Path("results/pool4/api-key"))
    parser.add_argument("--quick", action="store_true", help="One logs.py task instead of nine tasks")
    parser.add_argument("--greedy", action="store_true", help="Temperature 0 and fixed seed for smoke tests")
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        parser.error("Invalid local port")
    key = args.key_file.read_text().strip()
    failed = 0
    for variant in (6, 7, 8):
        for module, (function, _) in FIXTURES.items():
            if args.quick and (variant != 6 or module != "logs"):
                continue
            content = read_fixture(module, args.source)
            with TemporaryDirectory() as tmp:
                task = Task(Path(tmp), module, function, content, variant)
                result = run(task, args, key, variant)
            print(json.dumps(dict(task="clone_" + module, **result)), flush=True)
            failed += not result["ok"]
    if failed:
        raise SystemExit(f"{failed} strict failures")


if __name__ == "__main__":
    main()
