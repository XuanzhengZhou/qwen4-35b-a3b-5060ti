"""Recompute the published tables from local CSV/JSONL. No engine, GPU or network needed."""
import argparse
import csv
import json
from pathlib import Path
from statistics import median

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]


def check(condition, error):
    if not condition:
        raise ValueError(error)


def read(stem):
    with (HERE / f"{stem}.csv").open(encoding="utf-8", newline="") as stream:
        return list(csv.DictReader(stream))


def select(rows, **where):
    return [r for r in rows if all(r[k] == str(v) for k, v in where.items())]


def total(rows, key):
    cast = float if key in ("wall", "joules") else int
    return sum(cast(r[key]) for r in rows)


def paired(left, right, fields=("variant", "task", "mode", "group")):
    def keys(rows):
        return {tuple(r[k] for k in fields) for r in rows}

    check(len(left) == len(right) == len(keys(left)) and keys(left) == keys(right),
          "Missing, duplicated or mismatched tasks")


def table(header, rows):
    def line(cells):
        check(len(cells) == len(header), "Table width")
        return "| " + " | ".join(str(x) for x in cells) + " |"

    return "\n".join([line(header), "|" + "---|" + "---:|" * (len(header) - 1),
                      *(line(row) for row in rows)])


def agents():
    data = read("agents")
    core = [r for r in data if r["suite"] in ("mix", "field")]
    check(len(core) == 368 and total(core, "requests") == 1438 and total(core, "ok") == 283,
          "Main cohort totals")
    check(total(core, "files_ok") == total(core, "files") == 292, "File checks")
    mix, field = select(data, suite="mix"), select(data, suite="field")
    check(all(r["wide"] == "" for r in field), "Unlogged windows must remain empty")
    check(len(mix) == 224 and len(field) == 144, "Suite sizes")
    overview, sensitivity = [], []
    for width in [0, 32, 40, 64, 96, 120, 232]:
        row = [width or "F"]
        for suite, n in [(mix, 32), (field, 36)]:
            if n == 36 and width not in [0, 32, 64, 120]:
                row.extend(["—"] * 3)
                continue
            group = select(suite, width=width)
            check(len(group) == n, "Incomplete suite")
            paired(select(suite, width=0), group)
            time, passed = total(group, "wall"), total(group, "ok")
            row.extend([f"{time:.2f}", f"{passed}/{n}", f"{60 * passed / time:.2f}"])
            if n == 36:
                rest = [r for r in group if r["task"] != "api_choice"]
                short = select(rest, group="short")
                long = select(rest, group="long")
                check(len(short) == 21 and len(long) == total(long, "ok") == 12, "Sensitivity split")
                sensitivity.append([width or "F", f'{total(rest, "wall"):.2f}', f'{total(rest, "ok")}/33',
                                    f'{total(short, "wall"):.2f}', f'{total(long, "wall"):.2f}'])
        overview.append(row)
    on, off = select(mix, width=120), select(data, suite="off")
    paired(on, off)
    check(total(off, "wide") == 0 and total(on, "accepted") == 8970, "Wide draft counters")
    check({x["buffer"] for x in on + off} == {"720.0"}, "Workspace mismatch")
    cost = []
    for group in ["short", "long"]:
        a, b = (total(select(rows, group=group), "wall") for rows in (off, on))
        cost.append(["短任务" if group == "short" else "长写入", f"{a:.2f}", f"{b:.2f}", f"{a/b:.3f}×"])
    return {
        "agents": table(["验证行数", "受控秒", "严格通过", "通过/分", "日常秒", "严格通过", "通过/分"], overview),
        "sensitivity": table(["验证行数", "剩余 33 题秒", "严格通过", "21 道短题秒", "12 道长题秒"], sensitivity),
        "ablation": table(["受控组各 16 题", "关提议秒", "开提议秒", "吞吐倍数"], cost),
    }


def decode():
    records = read("weighted")
    check(len(records) == 80 and total(records, "reuse") == 0, "Engine samples")
    rows = []
    for app, width in (("narrow", 0), ("big", 32), ("big", 64), ("big", 120), ("big", 232)):
        sample = select(records, app=app, width=width)
        check(len(sample) == (20 if width == 232 else 10), "Missing weighted sample")
        groups = [select(sample, name=name) for name in ("conv", "struct", "prose")]
        check(all(r["valid"] == "True" and r["bad"] == "0" for r in groups[1]), "Invalid 200-item JSON")
        check(total(groups[0] + groups[2], "wide") == 0, "Unexpected draft trigger")

        def rate(entries):
            return f'{1000 * total(entries, "n") / total(entries, "decode_ms"):,.1f}'

        row = [width or "F", *(rate(part) for part in groups), rate(sum(groups, []))]
        for size in ["pp16", "pp64"]:
            pre = [x for x in sample if x["name"].startswith(size)]
            row.append(f'{1000 * total(pre, "input") / total(pre, "prompt_ms"):,.0f}')
        rows.append(row)
    return table(["验证行数", "对话", "200 项 JSON", "散文", "混合解码", "16K 预填", "64K 预填"], rows)


def direct():
    records = read("direct")
    base = select(records, run="F2")
    check(len(base) == 24 and len(records) == total(records, "ok") == 144, "Direct cases")
    rows = []
    for run, width in [("F1", 0), ("F2", 0), ("W", 32), ("W", 64), ("W", 120), ("W", 232)]:
        group = select(records, run=run, width=width)
        paired(base, group, ("group", "n", "repeat", "input_id", "output_id"))
        t = total(group, "wall")
        gap = "—" if run == "F1" else f'{max(float(r["max_gap_ms"]) for r in group):.1f}'
        offered = total(group, "wide_offered")
        ratio = f'{total(group, "wide_accepted") / offered:.2%}' if offered else "—"
        rows.append([width or run, f"{t:.3f}", f'{total(base, "wall") / t:.3f}×',
                     f'{median(float(r["first_s"]) for r in group):.3f}', gap, ratio, group[0]["buffer"]])
    return table(["验证行数", "24 次总秒", "相对 F2", "首字中位秒", "最长间隔 ms", "宽草稿接受率", "工作区 MiB"], rows)


def waves():
    records = read("waves")
    rows = []
    for width in (0, 32, 120):
        multi = sorted((r for r in select(records, width=width) if int(r["n"]) > 1), key=lambda r: int(r["n"]))
        check([int(r["n"]) for r in multi] == [2, 4, 8, 16] and total(multi, "ok") == 30, "Concurrent groups")
        check(total(multi[2:], "wide") == 0, "Unexpected wide windows at 8 or 16 clients")
        rows.append([width or "F", *(f'{float(r["wall"]):.2f}' for r in multi), f'{total(multi, "wall"):.2f}',
                     f'{total(multi, "wide_accepted") / total(multi, "completion"):.2%}'])
    return table(["验证行数", "2 路秒", "4 路秒", "8 路秒", "16 路秒", "四批总秒", "宽草稿占输出"], rows)


def format_probe():
    records = read("format")
    rows = []
    for width in (0, 120):
        for enabled in (0, 1):
            data = select(records, width=width, enabled=enabled)
            paired(select(records, width=0, enabled=0), data, ("task", "seed"))
            check(len(data) == total(data, "ready") == 8 and total(data, "final_windows") == 0,
                  "Final answer probe")
            rows.append([width or "F", "追加提醒" if enabled else "原提示", f'{total(data, "ok")}/8',
                         f'{total(data, "ready")}/8', total(data, "errors"), f'{total(data, "wall"):.2f}'])
    return table(["验证行数", "系统提示", "严格通过", "工具或文件达标", "中途报错", "总秒"], rows)


def long_output(path=HERE / "long.jsonl"):
    rows = []
    for line in path.read_text(encoding="utf-8").splitlines():
        batch = json.loads(line)
        r, = batch["rows"]
        t = r["timings"]
        check(batch["clients"] == 1 and r["tokens"] == 4096 and t["cache_n"] == 0, "Long text protocol")
        rows.append([f'{batch["k"]}K', f'{t["prompt_n"]:,}', f'{t["prompt_per_second"]:,.0f}',
                     f'{r["ttft"]:.2f}', t["predicted_per_second"], f'{batch["seconds"]:.2f}',
                     f'{t["draft_n_accepted"]/t["draft_n"]:.2%}'])
    return table(["规模", "输入 token", "预填 tok/s", "首字秒", "生成 tok/s", "总秒", "草稿接受率"], rows)


V11 = HERE / "v0.11.0"


def v11_rows(name):
    return [json.loads(line) for line in (V11 / f"{name}.jsonl").read_text(encoding="utf-8").splitlines()]


def v11_tasks(data, suite, greedy):
    if suite == "agent":
        expected = {(f"clone_{m}", n) for m in ("logs", "structured", "grammar") for n in (6, 7, 8)}
        keys = [(r["task"], r["variant"]) for r in data]
        check(all(r["greedy"] is greedy and r["files_ok"] and r["tool_errors"] == 0 and
                  {"read_file", "write_file", "run_tests"} <= set(r["steps"]) for r in data), "Agent protocol")
    else:
        import replay
        expected = {(rep, group, n, replay.digest(prompt)) for rep, group, n, prompt, _ in replay.agenda()}
        keys = [(r["repeat"], r["group"], r["n"], r["input_id"]) for r in data]
        check(all(r["stop"] == "stop" and r["http_s"] >= r["first_s"] > 0 for r in data), "Stream protocol")
    check(len(keys) == len(expected) and set(keys) == expected, "Missing or duplicate benchmark case")
    check(all(r["ok"] and r["completion"] > 0 for r in data), "Benchmark acceptance changed")


def v11_pairs(data):
    check(len(data) == 66, "Expected two sets of 33 requests or tasks")
    for r in data:
        check((r["experts"], r["allocated"], r["buffer_mib"]) == (4600, 120, 720.0), "Unequal workspaces")
        windows = {int(w): count for w, count in r["hist"].items() if int(w) > 8}
        check(r["wide"] == sum(windows.values()) and r["wide_offered"] ==
              sum((w - 1) * count for w, count in windows.items()), "Window totals")
        check(0 <= r["wide_accepted"] <= r["wide_offered"], "Acceptance range")
        if r["profile"] == "off":
            check(not windows, "Wide drafts in control")
    comparison = []
    breakdown = []

    def measurement(label, groups, field):
        times = [sum(r[field] for r in rows) for rows in groups]
        size = len(groups[0])
        return [label, f"{size}/{size}", *[f"{s:.2f}" for s in times], f"{times[0] / times[1]:.2f}×",
                f'{sum(r["wide"] for r in groups[1])}']

    for suite, label, field in [("agent", "Agent 整文件写入", "wall"), ("replay", "直接输出", "http_s")]:
        groups = [select(data, profile=p, suite=suite) for p in ("off", "on")]
        for rows in groups:
            v11_tasks(rows, suite, True)
        check(any("120" in r["hist"] for r in groups[1]), "120-row path never ran")
        comparison.append(measurement(label, groups, field))
        if suite == "replay":
            paired(*groups, fields=("group", "n", "repeat", "input_id", "output_id"))
            for case, title in [("copy", "源码复制"), ("sparse", "稀疏改名"), ("dense", "全量改名"), ("series", "数字 JSON")]:
                breakdown.append(measurement(title, [select(g, group=case) for g in groups], field))
    header = ["任务", "两组各通过", "关闭秒", "W120 秒", "加速比", "宽窗口数"]
    return {"controlled": table(header, comparison), "direct_v11": table(header, breakdown)}


def v11_guards(rows):
    caps = {15, 16, 17, 31, 32, 33, 63, 64, 65, 97, 127, 128, 129, 193, 255, 256, 257, 513}
    exclusions = {"logprob", "penalty", "unbounded"}
    names = {"text", "schema", "adversarial", "draw32", "draw87", "draw777", "draw1521"}
    expected = names | exclusions | {f"limit{n}" for n in caps}
    check(len(rows) == len(expected) and {r["case"] for r in rows} == expected, "Guard cases")
    for r in rows:
        name = r["case"]
        if name.startswith("limit"):
            check(r["limit"] == r["tokens"] == int(name[5:]) and r["finish"] == "length" and r["known_prefix"],
                  "Token boundary")
        else:
            check(r["exact"] and r["valid_json"] and r["schema"] and r["finish"] == "stop", "Incorrect JSON")
            check(r["wide"] == 0 if name in exclusions else r["hist"].get("120", 0) > 0, "Sampling exclusion")
    check(next(r for r in rows if r["case"] == "adversarial")["redraws"] > 0, "No masked redraw")


def v11_concurrency():
    data = v11_rows("concurrency")
    check(len(data) == 80, "Concurrency count")
    rows = []
    for profile, suite, name in [("off", "multi", "固定专家，关闭宽提议，16 路"),
                                 ("on", "multi", "固定专家，W120，16 路"),
                                 ("auto", "multi", "自动专家，W120，16 路"),
                                 ("auto", "serial", "自动专家，W120，逐条重放"),
                                 ("auto", "tickets", "自动专家，W120，16 路独立标识与 schema")]:
        group = select(data, suite=suite, profile=profile)
        key = "request" if suite == "tickets" else "slot_request"
        check(len(group) == 16 and {r[key] for r in group} == set(range(16)), "Client identities")
        if suite != "serial":
            check(all(r["peak"] == 16 for r in group), "Not 16 simultaneous slots")
        if suite == "tickets":
            check(all(r["tag_ok"] and r["values_ok"] for r in group), "Ticket or value mismatch")
            found = "—"
        else:
            check(all((r["match"] == "exact") == r["exact"] for r in group), "Inconsistent match")
            found = f'{sum(r["match"] != "incomplete" for r in group)}/16'
        rows.append([name, f'{sum(r["exact"] for r in group)}/16', found,
                     "16/16" if suite == "tickets" else "—"])
    return table(["场景", "逐字一致", "包含完整目标串", "标识与字段正确"], rows)


def v11_live():
    rows = v11_rows("live")
    check(len(rows) == 33, "Live sample count")
    agents = select(rows, suite="agent")
    replay = select(rows, suite="replay")
    v11_tasks(agents, "agent", False)
    v11_tasks(replay, "replay", True)
    paired(replay, select(v11_rows("paired"), suite="replay", profile="on"),
           fields=("repeat", "group", "n", "input_id", "output_id"))
    values = []
    for title, data, field in (("整文件 Agent", agents, "wall"), ("直接输出", replay, "http_s")):
        values.append([title, f"{len(data)}/{len(data)}", sum(r.get("requests", 1) for r in data),
                       f'{total(data, "completion"):,}', f'{sum(r[field] for r in data):.2f}'])
    return table(["线上任务", "通过", "模型请求", "生成 token", "总秒"], values)


def v11_tables():
    v11_guards(v11_rows("guards"))
    long_runs = v11_rows("long")
    check([r["k"] for r in long_runs] == [4, 16, 32, 128, 1019], "Long output sizes")
    for r in long_runs:
        only, = r["rows"]
        check(r["seed"] == 1912 and r["output"] == 4096 and only["finish"] == "length" and
              only["timings"]["predicted_n"] == 4096 and 0 <= only["timings"]["prompt_n"] - r["k"] * 1024 < 256 and
              only["timings"]["prompt_n"] + r["output"] <= 1048576,
              "Long output accounting")
    return {**v11_pairs(v11_rows("paired")), "long_v11": long_output(V11 / "long.jsonl"),
            "production": v11_live(), "concurrency": v11_concurrency()}


def tables():
    widths = read("prior_widths")
    check([int(r["width"]) for r in widths] == [0, *range(16, 257, 4)], "Historical width grid")
    return {**agents(), "decode": decode(), "direct": direct(), "waves": waves(),
            "format": format_probe(), "long": long_output()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--show", action="store_true", help="Print tables without comparing Markdown")
    args = parser.parse_args()
    legacy = tables()
    current = v11_tables()
    for name, block in {**legacy, **current}.items():
        if args.show:
            print(name, block, "", sep="\n")
            continue
        if name in legacy:
            target = HERE / ("v0.9.0.md" if name in {"agents", "decode", "long"} else "README.md")
        else:
            target = (ROOT if name in {"controlled", "production", "long_v11"} else V11) / "README.md"
        check(block in target.read_text(encoding="utf-8"), f"Table changed in {target} ({name})")
    if not args.show:
        print(f"Verified {len(current)} v0.11.0 tables and 28 guard cases, {len(legacy)} historical tables and 61 widths.")


if __name__ == "__main__":
    main()
