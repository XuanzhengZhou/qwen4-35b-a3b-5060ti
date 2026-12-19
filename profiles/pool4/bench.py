"""Long-output benchmarks for a local Basalt server. One JSON record per batch."""
import argparse
import json
import random
import time
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

TOPICS = ("ocean navigation", "astronomical observation", "public libraries", "rail transport",
          "printing", "bridge construction", "photography", "cartography", "textile manufacture",
          "irrigation", "musical instruments", "glassmaking", "metallurgy", "telecommunications",
          "weather forecasting", "timekeeping")


def prompt(k, clients, index, seed):
    rng = random.Random(f"{seed}-{k}-{clients}-{index}")
    data = " ".join(str(rng.randrange(100, 1000)) for _ in range(k * 256))
    return (f"Dataset {rng.getrandbits(48)}\n{data}\nIgnore the dataset. "
            f"Write a 12,000-word nonfiction book in English on the history of {TOPICS[index]}. "
            "Write 20 chronological chapters of at least 600 words each, with concrete historical "
            "examples and detailed technical explanations. Start directly with Chapter 1. "
            "Do not give an outline or a summary. Continue writing full chapters until the output limit.")


def post(args, path, body):
    req = urllib.request.Request(f"http://127.0.0.1:{args.port}/{path}", json.dumps(body).encode(),
                                 {"Authorization": "Bearer " + args.key, "Content-Type": "application/json"})
    return urllib.request.build_opener(urllib.request.ProxyHandler({})).open(req, timeout=1200)


def request(args, text, start):
    body = dict(model="qwen4-35b-a3b", messages=[dict(role="user", content=text)],
                temperature=0, reasoning_effort="none", max_tokens=args.output, stream=True)
    chunks = []
    finish = usage = timings = None
    done = False
    with post(args, "v1/chat/completions", body) as response:
        for line in response:
            if not line.startswith(b"data:"):
                continue
            data = line[5:].strip()
            if data == b"[DONE]":
                done = True
                break
            obj = json.loads(data)
            if "error" in obj:
                raise RuntimeError(obj["error"])
            if obj.get("usage"):
                usage = obj["usage"]
            if obj.get("timings"):
                timings = obj["timings"]
            for choice in obj.get("choices", []):
                content = choice["delta"].get("content")
                if content:
                    chunks.append((time.monotonic() - start, content))
                if choice.get("finish_reason"):
                    finish = choice["finish_reason"]
    if not (done and usage and timings and chunks and finish):
        raise RuntimeError("Incomplete stream")
    return dict(tokens=usage["completion_tokens"], finish=finish, timings=timings,
                ttft=round(chunks[0][0], 4), last_s=round(chunks[-1][0], 4)), chunks


def summarize(args, row, chunks):
    # Count tokens in visible text after the whole batch has finished.
    text = "".join(c for _, c in chunks)
    with post(args, "tokenize", dict(content=text, parse_special=False)) as r:
        ids = json.load(r)["tokens"]
    row["visible"] = len(ids)
    grams = [tuple(ids[i:i+8]) for i in range(len(ids)-7)]
    row["unique_8gram"] = round(len(set(grams)) / max(1, len(grams)), 4)
    marks = []
    for pct in (0.25, 0.75):
        i = int(len(chunks) * pct)
        prefix = "".join(c for _, c in chunks[:i+1])
        with post(args, "tokenize", dict(content=prefix, parse_special=False)) as r:
            marks.append([len(json.load(r)["tokens"]), round(chunks[i][0], 4)])
    row["marks"] = marks
    return row


def batch(args, k, clients):
    prompts = [prompt(k, clients, i, args.seed) for i in range(clients)]
    with ThreadPoolExecutor(clients) as pool:
        start = time.monotonic()
        results = list(pool.map(lambda text: request(args, text, start), prompts))
        elapsed = time.monotonic() - start
    rows = [summarize(args, row, chunks) for row, chunks in results]
    print(json.dumps(dict(k=k, clients=clients, seed=args.seed, output=args.output, seconds=round(elapsed, 4),
                          output_tps=round(sum(x["tokens"] for x in rows) / elapsed, 2), rows=rows)), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--key-file", type=Path, default=Path("results/pool4/api-key"))
    parser.add_argument("--port", type=int, default=18091)
    parser.add_argument("--seed", type=int, default=1912)
    parser.add_argument("--output", type=int, default=4096)
    parser.add_argument("cases", nargs="+", help="Input Ki tokens x clients, e.g. 4x1 4x4")
    args = parser.parse_args()
    args.key = args.key_file.read_text().strip()
    for case in args.cases:
        k, clients = map(int, case.split("x"))
        if not (1 <= k and 1 <= clients <= 16 and 1 <= args.output <= 1048568 - 1024*k - 256):
            parser.error("Check input length, slot count and output headroom")
        batch(args, k, clients)


if __name__ == "__main__":
    main()
