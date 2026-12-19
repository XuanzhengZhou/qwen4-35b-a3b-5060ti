"""Replay the README workloads on a local Basalt server. Print one JSON object per batch."""

import argparse
import json
import random
import time
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path


def prompt(k, clients, index, seed):
    # Each three-digit number and its separator take four tokens with this tokenizer.
    rng = random.Random(f"{seed}-{k}-{clients}-{index}")
    data = " ".join(str(rng.randrange(100, 1000)) for _ in range(k * 256))
    return (f"Dataset {rng.getrandbits(48)}\n{data}\nIgnore the dataset. "
            "Write a detailed 500-word essay on the history of ocean navigation.")


def request(text, port, key):
    body = dict(model="qwen4-35b-a3b", messages=[dict(role="user", content=text)],
                temperature=0, reasoning_effort="none", max_tokens=128)
    url = f"http://127.0.0.1:{port}/v1/chat/completions"
    req = urllib.request.Request(url, json.dumps(body).encode(), {
        "Authorization": "Bearer " + key, "Content-Type": "application/json"})
    with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(req, timeout=600) as r:
        reply = json.load(r)
    if not reply["choices"][0]["message"]["content"]:
        raise RuntimeError("No visible answer")
    return dict(tokens=reply["usage"]["completion_tokens"], timings=reply["timings"])


def batch(k, clients, seed, port, key):
    prompts = [prompt(k, clients, i, seed) for i in range(clients)]
    with ThreadPoolExecutor(clients) as pool:
        start = time.monotonic()
        rows = list(pool.map(lambda text: request(text, port, key), prompts))
        elapsed = time.monotonic() - start
    print(json.dumps(dict(k=k, clients=clients, seed=seed, seconds=round(elapsed, 4),
                          output_tps=round(sum(x["tokens"] for x in rows) / elapsed, 2),
                          rows=rows)), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--key-file", type=Path, default=Path("results/pool4/api-key"))
    parser.add_argument("--port", type=int, default=18091)
    parser.add_argument("--seed", type=int, default=1909, help="Change for a new prompt prefix")
    parser.add_argument("cases", nargs="+", help="Input Ki tokens x clients, e.g. 4x1 4x4")
    args = parser.parse_args()
    key = args.key_file.read_text().strip()
    for case in args.cases:
        try:
            k, clients = map(int, case.split("x"))
        except ValueError:
            parser.error(f"Invalid case: {case}")
        if not (1 <= k <= 1023 and 1 <= clients <= 16):
            parser.error("Expected 1..1023 Ki tokens and 1..16 clients")
        batch(k, clients, args.seed, args.port, key)


if __name__ == "__main__":
    main()
