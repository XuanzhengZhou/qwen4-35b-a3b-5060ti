# RTX 5060 Ti 16 GB · 120 行宽投机与 16 槽共享池

本机于 2026 年 12 月 24 日启用 `wide_copy=120`。底座为 Basalt 0.9.0。4,194,304 个 KV 位置按需分给 16 个槽。每个请求最多占 1,048,576 个位置，输入加生成可用 1,048,568。[查看最新实测](../../README.md#120-行能快多少) · [对照数据与复测方法](wide/README.md)

[完整配置](config.json)使用 NVFP4 KV、每槽常驻 4,608、FP16 索引、24 个工作线程和 11 GiB 主机专家预算。推理使用 high，未另设思考上限，关闭会话落盘。实验机约 62.5 GiB 主存，模型存放在 NVMe 上。线上使用本地 Qwen4-35B-A3B NVFP4 变体，模板采用仓库的通用文件名。换权重后需要重新验证。

## 版本与补丁

先应用共享池补丁，再从下表选一条构建路径。下面的命令默认构建本机使用的 120 行版本。

| 目标 | 第一份补丁 | 第二份补丁 | 配置 |
|---|---|---|---|
| 当前服务 | [basalt.patch](basalt.patch) | [wide256.patch](wide256.patch) | 使用 [config.json](config.json) 中的 `wide_copy=120` |
| 仅修索引的基线 F | [basalt.patch](basalt.patch) | [index-fp16.patch](index-fp16.patch) | 删除 `engine.exp` 末尾的 `,wide_copy=120` |

两份第二阶段补丁都修正了 QSA 在写入池化索引时使用错误存储格式的问题，二选一即可。宽版的文件名表示编译支持的上限。当前路径在本配置上测试了 16 至 256，每档间隔 4 行。保持 `spec=8`、16 槽、单卡和自动专家分配。改宽度之后重新启动引擎，并留意启动时的显存余量。120 行的验证工作区约 720 MiB，F 约 247 MiB。

宽草稿来自数字序列和长后缀匹配，仍由目标模型验证。序列预测和相关测试参考 [basalt-5060ti-turbo](https://github.com/huimengya/basalt-5060ti-turbo/tree/7d280fc28708bc6101f6ea5456f31590f9c8d1bc)，GDN 提交实现也参考了该版本。许可见 [BASALT-LICENSE.txt](BASALT-LICENSE.txt) 与 [NOTICE](../../NOTICE)。

## 复现构建

在仓库根目录的 Bash 中执行。需要 CUDA 13.3、GCC 13、CMake 3.30+、Ninja、patch 和 uv。补丁基于 [Basalt v0.9.0](https://github.com/jesdga95/basalt/releases/tag/v0.9.0)，含引擎及相应 Python 服务端修改，[上游许可](BASALT-LICENSE.txt)随附。官方 0.9.0 发行包未包含这些补丁。以下构建额外开启测试和基准目标，便于执行后文的检查。线上引擎编译时两项为 OFF，源码相同。

```bash
set -euo pipefail
rev=0.9.0
dir="$PWD/results/pool4"
mkdir -p results
mkdir "$dir"
curl -fL --limit-rate 1M --retry 2 "https://codeload.github.com/jesdga95/basalt/tar.gz/refs/tags/v$rev" -o "$dir/src.tar.gz"
echo "f4e063a2297a0a53051f456966b6353409496c1eb0dc5b8528dbcbb797a4757a  $dir/src.tar.gz" | sha256sum -c -
tar -xzf "$dir/src.tar.gz" -C "$dir"
src="$dir/basalt-$rev"
patch --batch --fuzz=0 -d "$src" -p1 < profiles/pool4/basalt.patch
patch --batch --fuzz=0 -d "$src" -p1 < profiles/pool4/wide256.patch
cmake -S "$src" -B "$dir/build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_CUDA_COMPILER=/usr/local/cuda/bin/nvcc -DCMAKE_CUDA_ARCHITECTURES=120 \
  -DBASALT_MODELS=qwen4exp -DBASALT_BUILD_BENCH=ON -DBASALT_NVTX=ON \
  -DBUILD_TESTING=ON -DBASALT_PYTHON_ENV=OFF
cmake --build "$dir/build" -j 8 --target basalt basalt-vision basalt-device
(cd "$src" && uv sync --frozen --no-dev)
```

在同一终端设置 MODEL 为本机权重的绝对路径。以下操作生成独立配置，在 18091 端口运行，保留原服务配置。先完成离线检查，确保显卡空闲再执行最后一行。结束时用 Ctrl+C 优雅退出，再启动原服务。

```bash
export MODEL="$PWD/models/Qwen4-35B-A3B-NVFP4.basalt"
python3 - "$dir" <<'PY'
import json, os, sys
from pathlib import Path
d = Path(sys.argv[1])
cfg = json.loads(Path("profiles/pool4/config.json").read_text())
cfg["server"]["port"] = 18091
m = cfg["models"][0]
m["model"] = str(Path(os.environ["MODEL"]).resolve(strict=True))
m["conversation-cache-dir"] = str(d / "cache")
(d / "config.json").write_text(json.dumps(cfg, indent=2))
PY
PYTHONPATH="$src" "$src/.venv/bin/python" -m serve.config_check "$dir/config.json" --engine-bin "$src/bin/basalt"
(umask 077 && python3 -c 'import secrets; print(secrets.token_hex(32))' > "$dir/api-key")
"$src/bin/basalt" serve --python "$src/.venv/bin/python" --config "$dir/config.json" --api-key-file "$dir/api-key"
```

检查启动记录中的 `elastic slots=16 ceiling=4194304`。配置中的 `engine.exp` 应包含 `wide_copy=120`。健康接口应显示 `loaded=true` 与 `max_context=1048576`。在另一个终端进入仓库根目录，直连刚才启动的服务做短测。

```bash
curl --noproxy '*' -fsS http://127.0.0.1:18091/health
python3 profiles/pool4/wide/replay.py --quick
python3 profiles/pool4/wide/agent.py --quick --greedy
```

第一条脚本检查 30 个函数的复制和 32 个 JSON 对象。第二条通过流式 Responses 让模型读、写和验证一个临时文件。直接调用 Basalt 不需要网关。[SSE 补丁](gateway-sse.patch)仅供同结构的自有 Python 网关参考。

## 运行测试

以下命令检查共享池额度和 61 档宽草稿的边界及内容。保留编译时的断言。使用上面的构建终端，额度测试和宽度测试均在 CPU 上运行。

```bash
g++ -std=c++20 -O2 -I"$src/include" profiles/pool4/lease_test.cpp -o "$dir/lease_test"
"$dir/lease_test"
g++ -std=c++20 -O1 -fsanitize=address,undefined -I"$src/include" profiles/pool4/wide/tiles_test.cpp -o "$dir/tiles_test"
"$dir/tiles_test"
```

以下为引擎自带检查，后半部分需要 GPU。先释放显存，再执行 GPU 测试。此次从发布补丁重新编译时复核了前三项 CPU 测试，线上进程运行期间没有复跑独立 CUDA 测试。

```bash
cmake --build "$dir/build" -j 8 --target program_header_tests window_tuning_test qsa_index_storage_test \
  qsa_elastic_test kv_arena_test elastic_array_test qsa_dec_fused_parity qsa_seg_parity
ctest --test-dir "$dir/build" --output-on-failure -R '^(program_header_tests|window_tuning_test|qsa_index_storage_test)$'
ctest --test-dir "$dir/build" --output-on-failure -R '^(qsa_elastic_test|kv_arena_test|elastic_array_test|qsa_dec_fused_parity|qsa_seg_parity)$'
"$dir/build/qsa_elastic_test" host
```

## 共享池原理

上游 [PR #2173](https://github.com/jesdga95/basalt/pull/2173) 已提出让多个槽共享按需映射的主机 K/V 内存。
本补丁还对生成额度分段分配。每次批准前，调度器按剩余需求从小到大模拟释放，检查是否存在让全部已接纳请求依次完成的顺序。
[额度测试](lease_test.cpp)将判断结果与穷举对照，覆盖 10 万组随机状态。这只验证单一容量约束，不保证实际执行无阻塞。

## 稳定性与回退

[旧版共享池](benchmarks-2026-12-19.md)测过单路近 1M 和 16 路并发。当前 120 行版的长文和 Agent 覆盖范围见[记录](wide/README.md)。尚未验证长时间满载稳定性。接近 1M 时，需给思考与回答留出空间。

调优期间的 3M 池实验曾出现两次 NVIDIA Xid 8，根因未确认。复现时请保留内核与引擎日志、磁盘读取和内存采样。切换版本前备份引擎、Python 服务端和配置，回退时优雅停止服务，再成套恢复。
