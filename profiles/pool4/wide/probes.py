"""Reproduce the 16-client copy or schema probe on a private loopback server."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
from pathlib import Path
import threading
import time
import urllib.request

from replay import NoRedirect, unique_keys


def compact(obj):
    return json.dumps(obj, separators=(",", ":"))


def digest(text):
    return hashlib.sha256(json.dumps(text, ensure_ascii=False).encode()).hexdigest()


def target(i):
    return compact(dict(id=i, items=list(range(101 + i, 181 + i))))


def wrapped(raw):
    # Historical format errors. A surrounding explanation still fails the strict check.
    fence = chr(96) * 3
    for prefix in ("The result is:\n\n", "The result of this task is:\n\n"):
        yield prefix + raw
        for language in ("", "result"):
            yield prefix + fence + language + "\n" + raw + "\n" + fence


def request_body(kind, i):
    settings = {}
    if kind == "copy":
        expected = json.loads(target(i))
        instruction = "Copy exactly this compact JSON object, without fences, comments or spaces.\n"
    else:
        label = hashlib.sha256(f"wide-check-{i}".encode()).hexdigest()[:20]
        expected = dict(ticket=label, slot=i, items=[i * 7 + j for j in range(12)])
        instruction = ("Read this record and reproduce its JSON data exactly. Copy the ticket character by character "
                       "and include every integer in order. No spaces.\n")
        props = dict(ticket=dict(type="string"), slot=dict(type="integer"),
                     items=dict(type="array", items=dict(type="integer")))
        schema = dict(type="object", properties=props, required=list(props), additionalProperties=False)
        settings["response_format"] = dict(type="json_schema", json_schema=dict(name="record", schema=schema, strict=True))
    body = dict(model="qwen4-35b-a3b", messages=[dict(role="user", content=instruction + compact(expected))],
                reasoning_effort="none", temperature=0, max_tokens=540 if kind == "copy" else 200, seed=91, **settings)
    return body, expected


def grade(kind, text, expected):
    raw = compact(expected)
    if kind == "copy":
        return dict(exact=text == raw, contains=raw in text, output_digest=digest(text))
    try:
        obj = json.loads(text, object_pairs_hook=unique_keys)
    except (ValueError, RecursionError):
        obj = None
    tags = (isinstance(obj, dict) and obj.get("ticket") == expected["ticket"]
            and type(obj.get("slot")) is int and obj["slot"] == expected["slot"])
    return dict(exact=text == raw, tag_ok=tags,
                values_ok=tags and obj == expected and all(type(i) is int for i in obj["items"]))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("case", choices=("copy", "tickets"))
    parser.add_argument("--serial", action="store_true", help="Replay the same inputs one at a time")
    parser.add_argument("--port", type=int, default=18091)
    parser.add_argument("--key-file", type=Path, default=Path("results/pool4/api-key"))
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        parser.error("Invalid local port")
    headers = {"Authorization": "Bearer " + args.key_file.read_text().strip(), "Content-Type": "application/json"}

    def call(path, body=None):
        client = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
        data = json.dumps(body).encode() if body else None
        request = urllib.request.Request(f"http://127.0.0.1:{args.port}/{path}", data, headers)
        with client.open(request, timeout=90) as resp:
            return json.load(resp)

    barrier = None if args.serial else threading.Barrier(17, timeout=15)

    def client(i):
        body, expected = request_body(args.case, i)
        if barrier:
            barrier.wait()
        response = call("v1/chat/completions", body)
        choice = response["choices"][0]
        text = choice["message"].get("content") or ""
        return dict(request=i, tokens=response["usage"]["completion_tokens"], stop=choice["finish_reason"],
                    **grade(args.case, text, expected))

    with ThreadPoolExecutor(1 if args.serial else 16) as pool:
        pending = [pool.submit(client, i) for i in range(16)]
        if barrier:
            barrier.wait()
        peak = 0
        while not all(p.done() for p in pending):
            peak = max(peak, sum(row["is_processing"] for row in call("slots")))
            time.sleep(0.05 if args.case == "tickets" else 0.1)
        rows = [p.result() for p in pending]
    print(json.dumps(dict(case=args.case, serial=args.serial, peak=peak, rows=rows)))


if __name__ == "__main__":
    main()
