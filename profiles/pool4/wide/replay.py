"""Replay the 12 direct-output cases on a local Chat Completions server."""
import argparse
import hashlib
import json
from pathlib import Path
import time
import urllib.request

NAMES = (
    "catalog billing payments audit profiles support settings jobs queue search posts articles "
    "authors reviews images invoices orders refunds shipments returns accounts customers "
    "receipts metrics assets credits workers tables indexes dashboards"
).split()


def digest(text):
    return hashlib.sha256(json.dumps(text, ensure_ascii=False).encode()).hexdigest()


def source(n, every):
    parts = ["from myapp import api, backend"]
    for i, name in enumerate(NAMES[:n], 1):
        prefix = "load" if every and i % every == 0 else "fetch"
        parts.append(f'@api.get("/{name}/{{key}}")\nasync def {prefix}_{name}(key: str):\n'
                     f'    return await backend.fetch("{name}", key)')
    return "\n\n".join(parts)


def code_prompt(n, instruction="Do not edit any line."):
    return ("Return exactly the Python source between BEGIN and END without fences or explanations. "
            + instruction + "\nBEGIN\n" + source(n, 0) + "\nEND")


def agenda():
    plan = [("copy", n, code_prompt(n), n * 34 + 108) for n in (2, 4, 8, 16, 30)]
    for kind, target in [("sparse", "only these functions: fetch_settings, fetch_reviews, fetch_accounts, fetch_tables"),
                         ("dense", "all functions")]:
        prompt = code_prompt(30, f"Change function names from fetch_* to load_* for {target}. "
                             "Keep every other character, including calls to backend.fetch, exactly the same.")
        plan.append((kind, 30, prompt, 1180))
    for n in (4, 12, 32, 80, 160):
        prompt = (f'Output a JSON array of {n} objects, no prose, no fence. Keys in order: "id" (1..{n}), '
                  '"name" ("item_"+id), "category" (cycle alpha,beta,gamma,delta), "value" (id*7), '
                  '"active" (true if id even), "tags" (["t1","t2"]). Start with [ end with ].')
        plan.append(("series", n, prompt, n * 48 + 100))
    for repeat, cases in enumerate((plan, reversed(plan))):
        for case in cases:
            yield repeat, *case


def unique_keys(pairs):
    if len(dict(pairs)) != len(pairs):
        raise ValueError("Duplicate JSON key")
    return dict(pairs)


def grade(kind, n, text, stop):
    if stop != "stop":
        return False
    if kind != "series":
        return text.rstrip("\n") == source(n, {"copy": 0, "sparse": 7, "dense": 1}[kind])
    try:
        obj = json.loads(text, object_pairs_hook=unique_keys)
    except (ValueError, RecursionError):
        return False
    categories = ("alpha", "beta", "gamma", "delta")
    expected = [dict(id=i, name=f"item_{i}", category=categories[(i - 1) % 4], value=7 * i,
                     active=i % 2 == 0, tags=["t1", "t2"]) for i in range(1, n + 1)]
    return json.dumps(obj) == json.dumps(expected)


def collect(lines, clock=time.perf_counter):
    tok = stop = None
    chunks, ticks = [], []
    for line in lines:
        if not line.startswith(b"data:"):
            continue
        tick = clock()
        data = line[5:].strip()
        if data == b"[DONE]":
            if tok and stop and chunks:
                return "".join(chunks), stop, tok, ticks
            break
        event = json.loads(data)
        if event.get("error"):
            raise ValueError("Chat Completions stream error")
        if event.get("usage"):
            tok = event["usage"]["completion_tokens"]
        for choice in event.get("choices", []):
            delta = choice["delta"]
            if delta.get("reasoning_content") or delta.get("tool_calls"):
                raise ValueError("Expected a direct reply")
            if delta.get("content"):
                chunks.append(delta["content"])
                ticks.append(tick)
            if choice.get("finish_reason"):
                stop = choice["finish_reason"]
    raise ValueError("Incomplete SSE stream")


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def request(port, key, prompt, limit):
    payload = dict(model="qwen4-35b-a3b", messages=[dict(role="user", content=prompt)],
                   reasoning_effort="none", temperature=0, seed=1700, max_tokens=limit,
                   stream=True, stream_options=dict(include_usage=True))
    req = urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions",
                                 json.dumps(payload).encode(),
                                 {"Authorization": "Bearer " + key, "Content-Type": "application/json"})
    client = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    start = time.perf_counter()
    with client.open(req, timeout=120) as response:
        text, stop, tokens, ticks = collect(response)
    elapsed = time.perf_counter() - start
    gap = max((b - a for a, b in zip(ticks, ticks[1:])), default=0)
    return text, stop, dict(http_s=round(elapsed, 6), completion=tokens, first_s=round(ticks[0] - start, 6),
                            max_gap_ms=round(gap * 1000, 4), input_id=digest(prompt), output_id=digest(text))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=18091)
    parser.add_argument("--key-file", type=Path, default=Path("results/pool4/api-key"))
    parser.add_argument("--quick", action="store_true", help="One 30-function copy and one 32-object array")
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        parser.error("Invalid local port")
    key = args.key_file.read_text().strip()
    total = passed = 0
    for repeat, kind, n, prompt, limit in agenda():
        if args.quick and (repeat or (kind, n) not in {("copy", 30), ("series", 32)}):
            continue
        text, stop, stats = request(args.port, key, prompt, limit)
        ok = grade(kind, n, text, stop)
        print(json.dumps(dict(group=kind, n=n, repeat=repeat, ok=ok, stop=stop, **stats)), flush=True)
        total += 1
        passed += ok
    if passed != total:
        raise SystemExit(f"Passed {passed}/{total}")


if __name__ == "__main__":
    main()
