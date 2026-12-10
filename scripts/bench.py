#!/usr/bin/env python3
"""Qwen4-35B-A3B 部署冒烟测试与基准。

只依赖 Python 标准库，不装 openai SDK 也能跑。默认测四件事：
  1. /health 与 /v1/models
  2. 普通对话（流式，测 TTFT 与解码 tok/s）
  3. 严格 JSON 输出
  4. 工具调用（tool_calls）
  5. 长上下文预填（默认 8K token，测 prefill tok/s）

示例：
  python3 scripts/bench.py --base http://127.0.0.1:8091
  python3 scripts/bench.py --base http://127.0.0.1:8091 --smoke
  python3 scripts/bench.py --long-tokens 32768
"""

from __future__ import annotations

import argparse
import json
import os
import re
import secrets
import subprocess
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime
from pathlib import Path

OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))  # 本地请求绕过代理
REPO = Path(__file__).resolve().parent.parent


class BenchError(RuntimeError):
    pass


def color(text: str, code: str) -> str:
    return f"\033[{code}m{text}\033[0m" if sys.stdout.isatty() else text


def request_json(url: str, payload: dict | None = None, timeout: float = 600, api_key: str = "") -> dict:
    headers = {"Content-Type": "application/json"}
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(url, data=data, headers=headers, method="POST" if data else "GET")
    try:
        with OPENER.open(req, timeout=timeout) as resp:
            return json.loads(resp.read())
    except urllib.error.HTTPError as exc:
        body = exc.read()[:600].decode("utf-8", "replace")
        raise BenchError(f"HTTP {exc.code} {url}\n{body}") from None
    except urllib.error.URLError as exc:
        raise BenchError(f"连不上 {url}：{exc.reason}") from None


def chat_stream(url: str, model: str, messages: list[dict], *, max_tokens: int,
                tools: list[dict] | None, timeout: float, api_key: str,
                reasoning_effort: str | None) -> dict:
    payload: dict = {
        "model": model,
        "messages": messages,
        "max_tokens": max_tokens,
        "temperature": 0,
        "stream": True,
        "stream_options": {"include_usage": True},
    }
    if tools:
        payload["tools"] = tools
        payload["tool_choice"] = "auto"
    if reasoning_effort:
        payload["reasoning_effort"] = reasoning_effort

    headers = {"Content-Type": "application/json"}
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"
    req = urllib.request.Request(url, data=json.dumps(payload).encode(), headers=headers)

    start = time.perf_counter()
    first = None
    text: list[str] = []
    reasoning: list[str] = []
    calls: dict[int, dict] = {}
    usage: dict = {}

    try:
        with OPENER.open(req, timeout=timeout) as resp:
            for raw in resp:
                line = raw.decode("utf-8", "replace").strip()
                if not line.startswith("data:"):
                    continue
                data = line[5:].strip()
                if data == "[DONE]":
                    break
                try:
                    obj = json.loads(data)
                except json.JSONDecodeError:
                    continue
                if obj.get("usage"):
                    usage = obj["usage"]
                for choice in obj.get("choices") or []:
                    delta = choice.get("delta") or {}
                    piece = delta.get("content")
                    think = delta.get("reasoning_content") or delta.get("reasoning")
                    if piece or think:
                        if first is None:
                            first = time.perf_counter()
                        if piece:
                            text.append(piece)
                        if think:
                            reasoning.append(think)
                    for call in delta.get("tool_calls") or []:
                        if first is None:
                            first = time.perf_counter()
                        index = call.get("index", 0)
                        slot = calls.setdefault(index, {"id": "", "name": "", "arguments": ""})
                        if call.get("id"):
                            slot["id"] = call["id"]
                        fn = call.get("function") or {}
                        if fn.get("name"):
                            slot["name"] += fn["name"]
                        if fn.get("arguments"):
                            slot["arguments"] += fn["arguments"]
    except urllib.error.HTTPError as exc:
        body = exc.read()[:600].decode("utf-8", "replace")
        raise BenchError(f"HTTP {exc.code} {url}\n{body}") from None
    except urllib.error.URLError as exc:
        raise BenchError(f"连不上 {url}：{exc.reason}") from None

    end = time.perf_counter()
    completion = int(usage.get("completion_tokens") or (len(text) + len(reasoning)))
    ttft = (first - start) if first else None
    decode_tps = None
    if ttft is not None and completion > 1 and end - first > 0:
        decode_tps = (completion - 1) / (end - first)

    return {
        "text": "".join(text),
        "reasoning": "".join(reasoning),
        "tool_calls": [calls[i] for i in sorted(calls)],
        "usage": usage,
        "ttft_s": round(ttft, 3) if ttft is not None else None,
        "wall_s": round(end - start, 3),
        "completion_tokens": completion,
        "decode_tps": round(decode_tps, 1) if decode_tps else None,
    }


def strip_fences(text: str) -> str:
    text = text.strip()
    match = re.match(r"^```(?:json)?\s*(.*?)\s*```$", text, re.S)
    return match.group(1) if match else text


def parse_json_reply(text: str):
    body = strip_fences(text)
    start, end = body.find("{"), body.rfind("}")
    if start < 0 or end <= start:
        raise ValueError("回复里没有 JSON 对象")
    return json.loads(body[start:end + 1])


def filler_prompt(target_tokens: int) -> str:
    nonce = secrets.token_hex(8)
    sentence = "The quick brown fox jumps over the lazy dog while the engineer checks the pipeline. "
    repeat = max(1, int(target_tokens * 4.2 / len(sentence)))
    body = sentence * repeat
    return (f"[session {nonce}]\n{body}\n"
            "Ignore the text above. Reply with the single word: OK")


def gpu_info() -> str:
    try:
        out = subprocess.run(
            ["nvidia-smi", "--query-gpu=name,memory.used,memory.total,driver_version",
             "--format=csv,noheader,nounits"],
            capture_output=True, text=True, timeout=10, check=False,
        ).stdout.strip().splitlines()
        return out[0] if out else "unknown"
    except Exception:
        return "unknown"


def print_row(name: str, ok: bool, detail: str) -> None:
    mark = color("PASS", "32") if ok else color("FAIL", "31")
    print(f"  {mark}  {name:<12} {detail}")


def main() -> int:
    parser = argparse.ArgumentParser(description="Qwen4-35B-A3B smoke test & benchmark")
    parser.add_argument("--base", default="http://127.0.0.1:8091", help="服务地址，不含 /v1")
    parser.add_argument("--model", default="", help="模型 ID；默认从 /health 读取")
    parser.add_argument("--api-key", default=os.environ.get("BASALT_API_KEY", ""))
    parser.add_argument("--timeout", type=float, default=900)
    parser.add_argument("--long-tokens", type=int, default=8192, help="长上下文测试的目标 token 数；0 跳过")
    parser.add_argument("--smoke", action="store_true", help="只跑功能测试，不跑长上下文")
    parser.add_argument("--reasoning-effort", default="off",
                        choices=["off", "low", "high", "xhigh", "default"],
                        help="off 让冒烟测试更快；default 用服务端默认")
    parser.add_argument("--out", default="", help="结果 JSON 路径")
    args = parser.parse_args()

    base = args.base.rstrip("/")
    effort = None if args.reasoning_effort == "default" else args.reasoning_effort
    model = args.model

    print(color("\nQwen4-35B-A3B · 部署验证", "1;36"))
    print(f"  服务   {base}")
    print(f"  显卡   {gpu_info()}")
    print(f"  时间   {datetime.now().astimezone().isoformat(timespec='seconds')}\n")

    results: dict = {"time": datetime.now().astimezone().isoformat(), "base": base,
                     "gpu": gpu_info(), "tests": {}}
    failures = 0

    # 1. health
    try:
        health = request_json(f"{base}/health", timeout=10, api_key=args.api_key)
        ctx = health.get("max_context")
        model = model or health.get("model") or ""
        loaded = health.get("loaded")
        ok = health.get("status") == "ok" and loaded is True
        print_row("health", ok, f"model={model} ctx={ctx} loaded={loaded}")
        results["tests"]["health"] = {"ok": ok, "response": health}
        failures += 0 if ok else 1
    except BenchError as exc:
        print_row("health", False, str(exc))
        print(color("\n服务没起来。先看 ./bin/status.sh 和 ./bin/logs.sh -n 80\n", "31"))
        return 2

    # 2. models
    try:
        models = request_json(f"{base}/v1/models", timeout=10, api_key=args.api_key)
        ids = [m.get("id") for m in models.get("data", [])]
        ok = bool(model and model in ids)
        print_row("models", ok, f"{ids}")
        results["tests"]["models"] = {"ok": ok, "ids": ids}
        failures += 0 if ok else 1
    except BenchError as exc:
        print_row("models", False, str(exc))
        failures += 1

    # 3. 普通对话
    try:
        reply = chat_stream(
            f"{base}/v1/chat/completions", model,
            [{"role": "user", "content": "用一句话说明 MoE 模型为什么在同样显存下能装下更大的参数量。"}],
            max_tokens=256, tools=None, timeout=args.timeout, api_key=args.api_key,
            reasoning_effort=effort,
        )
        ok = bool(reply["text"] or reply["reasoning"])
        snippet = (reply["text"] or reply["reasoning"]).replace("\n", " ")[:48]
        print_row("chat", ok, f"ttft={reply['ttft_s']}s decode={reply['decode_tps']} tok/s | {snippet}…")
        results["tests"]["chat"] = {"ok": ok, **{k: v for k, v in reply.items() if k not in ("text", "reasoning")},
                                    "text": reply["text"][:500]}
        failures += 0 if ok else 1
    except BenchError as exc:
        print_row("chat", False, str(exc))
        results["tests"]["chat"] = {"ok": False, "error": str(exc)}
        failures += 1

    # 4. JSON
    try:
        reply = chat_stream(
            f"{base}/v1/chat/completions", model,
            [{"role": "system", "content": "只输出 JSON，不要解释，不要 Markdown 代码块。"},
             {"role": "user", "content": '输出杭州今天的天气，格式严格为 {"city": "...", "temp_c": 18, "condition": "..."}'}],
            max_tokens=512, tools=None, timeout=args.timeout, api_key=args.api_key,
            reasoning_effort=effort,
        )
        data = parse_json_reply(reply["text"])
        ok = {"city", "temp_c", "condition"} <= set(data)
        print_row("json", ok, json.dumps(data, ensure_ascii=False)[:70])
        results["tests"]["json"] = {"ok": ok, "parsed": data}
        failures += 0 if ok else 1
    except (BenchError, ValueError, json.JSONDecodeError) as exc:
        print_row("json", False, str(exc))
        results["tests"]["json"] = {"ok": False, "error": str(exc)}
        failures += 1

    # 5. 工具调用
    tools = [{
        "type": "function",
        "function": {
            "name": "lookup_ticket",
            "description": "按工单号查询工单状态",
            "parameters": {
                "type": "object",
                "properties": {"ticket": {"type": "string", "description": "工单号，例如 R27"}},
                "required": ["ticket"],
            },
        },
    }]
    try:
        reply = chat_stream(
            f"{base}/v1/chat/completions", model,
            [{"role": "user", "content": "帮我查一下工单 R27 的状态。你必须调用 lookup_ticket 工具。"}],
            max_tokens=512, tools=tools, timeout=args.timeout, api_key=args.api_key,
            reasoning_effort=effort,
        )
        call = next((c for c in reply["tool_calls"] if c["name"] == "lookup_ticket"), None)
        ok = call is not None and "R27" in call["arguments"]
        shown = f"{call['name']}({call['arguments']})" if call else f"没有 tool_calls（{reply['text'][:40]}）"
        print_row("tools", ok, shown[:80])
        results["tests"]["tools"] = {"ok": ok, "tool_calls": reply["tool_calls"]}
        failures += 0 if ok else 1
    except BenchError as exc:
        print_row("tools", False, str(exc))
        results["tests"]["tools"] = {"ok": False, "error": str(exc)}
        failures += 1

    # 6. 长上下文预填
    if not args.smoke and args.long_tokens > 0:
        try:
            prompt = filler_prompt(args.long_tokens)
            t0 = time.perf_counter()
            resp = request_json(
                f"{base}/v1/chat/completions",
                {"model": model, "messages": [{"role": "user", "content": prompt}],
                 "max_tokens": 1, "temperature": 0, "stream": False,
                 **({"reasoning_effort": effort} if effort else {})},
                timeout=args.timeout, api_key=args.api_key,
            )
            wall = time.perf_counter() - t0
            usage = resp.get("usage") or {}
            prompt_tokens = int(usage.get("prompt_tokens") or 0)
            cached = (usage.get("prompt_tokens_details") or {}).get("cached_tokens")
            prefill_tps = prompt_tokens / wall if wall > 0 and prompt_tokens else 0
            ok = prompt_tokens > 0
            print_row("long-ctx", ok,
                      f"{prompt_tokens} tok in {wall:.2f}s = {prefill_tps:,.0f} tok/s"
                      f"  cached={cached}")
            results["tests"]["long"] = {
                "ok": ok, "prompt_tokens": prompt_tokens, "wall_s": round(wall, 3),
                "prefill_tps": round(prefill_tps, 1), "cached_tokens": cached,
            }
            failures += 0 if ok else 1
        except BenchError as exc:
            print_row("long-ctx", False, str(exc))
            results["tests"]["long"] = {"ok": False, "error": str(exc)}
            failures += 1

    # 汇总
    print()
    if failures:
        print(color(f"{failures} 项失败", "31"))
    else:
        print(color("全部通过", "32"))

    out = Path(args.out) if args.out else REPO / "results" / f"bench-{datetime.now():%Y%m%d-%H%M%S}.json"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(results, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"结果: {out}")
    print("提示: 本脚本默认 reasoning_effort=off；改 --reasoning-effort default 可测模型默认思考模式。\n")
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print("\n已中断")
        sys.exit(130)
