# RTX 5060 Ti 16 GB · Basalt 0.11.0 共享池与 120 行宽投机

2026 年 12 月 24 日在单卡 5060 Ti 上部署。16 个槽位按需共享 4,194,304 个 KV 位置，单请求上下文上限为 1,048,576。输入、思考、回答和协议预留都占用上下文。[本次结果](../../README.md) · [实测配置](config.json) · [原始计时和验证方法](wide/v0.11.0/README.md)

## 版本与补丁

当前版本使用 [Basalt v0.11.0](https://github.com/jesdga95/basalt/releases/tag/v0.11.0) 的提交 `14a54d72362ff3c92d15acc19fd3054cf20bc3b6`，只应用一份 [basalt-0.11.0.patch](basalt-0.11.0.patch)。它同时包含引擎、Python 服务端、共享池、FP16 索引修复和宽投机。可从发布源码包复现。压缩包和补丁的 SHA-256 如下。

| 文件 | SHA-256 |
|---|---|
| [v0.11.0 源码包](https://codeload.github.com/jesdga95/basalt/tar.gz/refs/tags/v0.11.0) | `d618c4821fd89fb5324ffee363ac3adc57fb8d33d058828ec31cdcbcfe5e62bd` |
| [部署补丁](basalt-0.11.0.patch) | `89f8f461de765f58c896f3b47843237394f42725281fac46df2e29ed85daebfc` |

这次迁移把临时 KV 页读取接入新版 NVFP4 注意力内核，保留了目标模型的逐 token 验证和语法约束。给专家缓存指定固定容量时，批处理路径的 64 行上限只限制拼批，单请求仍可申请 120 行。两种缓存模式均实测分配到 720.0 MiB 的验证工作区。

`wide_copy=120` 适用于本配置中的单卡、16 槽、NVFP4 KV 与 DFlash 2 `spec=8`。数字序列或足够长的后缀匹配可以触发宽提议，其他窗口继续用常规路径。对照实验在相同工作区关闭两种提议，在 `engine.exp` 末尾追加 `,wide_series=0,wide_match=0` 即可。常驻专家默认自动分配，线上保留 `adapt-swaps=32`。

`basalt.patch`、`wide256.patch` 和 `index-fp16.patch` 只供 [0.9.0 历史实验](wide/v0.9.0.md) 使用。不要叠加到新版本。序列预测、相关测试和 GDN 提交参考了 [basalt-5060ti-turbo](https://github.com/huimengya/basalt-5060ti-turbo/tree/7d280fc28708bc6101f6ea5456f31590f9c8d1bc)。许可见 [BASALT-LICENSE.txt](BASALT-LICENSE.txt) 与 [NOTICE](../../NOTICE)。

## 复现构建

在仓库根目录的 Bash 中执行。实测工具链为 Ubuntu 24.04、GCC 13、CMake 4.4、Ninja、CUDA 13.3 和 Python 3.12。另需 `curl` 和 GNU `patch`。建议给编译与模型预留至少 60 GB 磁盘。`prepare.py` 校验源码包，严格应用补丁，遇到已有源码目录会退出。已有源码包可使用 `--archive /path/to/v0.11.0.tar.gz`。

```bash
set -euo pipefail
dir="$PWD/results/pool4"
src="$dir/basalt-0.11.0"
build="$dir/build-0.11.0"
python3 -B profiles/pool4/prepare.py --dest "$src"
python3 -m venv "$src/.venv"
py="$src/.venv/bin/python"
"$py" - "$src/pyproject.toml" <<'PY' > "$dir/requirements-0.11.0.txt"
import sys, tomllib
with open(sys.argv[1], "rb") as config:
    print(*tomllib.load(config)["project"]["dependencies"], sep="\n")
PY
"$py" -m pip install -r "$dir/requirements-0.11.0.txt"
"$py" -m pip check
cmake -S "$src" -B "$build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_CUDA_COMPILER=/usr/local/cuda/bin/nvcc -DCMAKE_CUDA_ARCHITECTURES=120 \
  -DBASALT_MODELS=qwen4exp -DBASALT_BUILD_BENCH=ON -DBASALT_NVTX=ON \
  -DBUILD_TESTING=ON -DBASALT_PYTHON_ENV=OFF -DPython3_EXECUTABLE="$py"
cmake --build "$build" -j 8 --target basalt basalt-vision basalt-device basalt-bench
"$src/bin/basalt" --version
```

源码包应用补丁后的版本显示为 `v0.11.0 (14a54d7236-dirty)`。该标记表示基于上游提交的本地修改。`install.sh` 安装官方发行包，适用于仓库根目录的三档普通配置。共享池请使用本节的构建和对应的 `serve/`。升级时保留原运行时、虚拟环境和配置，避免混用两版 Python 模块。

## 启动与自检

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
m["conversation-cache-dir"] = str(d / "cache-0.11.0")
(d / "config-0.11.0.json").write_text(json.dumps(cfg, indent=2))
PY
PYTHONPATH="$src" "$py" -m serve.config_check "$dir/config-0.11.0.json" --engine-bin "$src/bin/basalt"
test -s "$dir/api-key" || (umask 077 && python3 -c 'import secrets; print(secrets.token_hex(32))' > "$dir/api-key")
"$src/bin/basalt" serve --python "$py" --config "$dir/config-0.11.0.json" --api-key-file "$dir/api-key"
```

核对引擎日志中的 `window up to 120 tokens` 和 `4194304 cells fit in the 16 sessions`。配置中的 `engine.exp` 应包含 `wide_copy=120`。健康接口应显示 `loaded=true` 与 `max_context=1048576`。在另一个终端进入仓库根目录，直连刚才启动的服务做短测。

```bash
curl --noproxy '*' -fsS http://127.0.0.1:18091/health
python3 profiles/pool4/wide/replay.py --quick
python3 profiles/pool4/wide/agent.py --quick --greedy
```

第一条脚本检查 30 个函数的复制和 32 个 JSON 对象。第二条通过流式 Responses 让模型读、写和验证一个临时文件。直接调用 Basalt 不需要网关。[SSE 补丁](gateway-sse.patch)仅供同结构的自有 Python 网关参考。

## 运行测试

使用同一个终端，保留断言。`lease_test` 用 10 万组随机状态对照穷举，`tiles_test` 检查 16 至 256 行、步长 4 的 61 档草稿边界。这里的 61 档为 CPU 逻辑覆盖。完整 GPU 宽度扫描保留在 [0.9.0 记录](wide/v0.9.0.md)。

```bash
g++ -std=c++20 -O2 -I"$src/include" profiles/pool4/lease_test.cpp -o "$dir/lease_test"
"$dir/lease_test"
g++ -std=c++20 -O1 -fsanitize=address,undefined -I"$src/include" profiles/pool4/wide/tiles_test.cpp -o "$dir/tiles_test"
"$dir/tiles_test"
cmake --build "$build" -j 8 --target program_header_tests window_tuning_test qsa_index_storage_test qwen4exp_window_rows_test
ctest --test-dir "$build" --output-on-failure -R '^(program_header_tests|window_tuning_test|qsa_index_storage_test|qwen4exp_window_rows_test)$'
```

以下测试会使用显卡。先释放模型显存，确认 GPU 空闲再执行。这里列出本次 GPU 测试的复现命令。带参数的多次执行各计一组，其中 `kv_stream_parity --reuse` 检查临时 KV 页。

```bash
cmake --build "$build" -j 8 --target qsa_elastic_test kv_arena_test elastic_array_test kv_stream_parity \
  qsa_dec_fused_parity qsa_seg_parity qsa_scores_parity qsa_dec_attn_parity qsa_verify_attn_parity \
  gdn_seg_split_parity gdn_replay_test dec_gdn_parity
"$build/qsa_elastic_test" device
"$build/qsa_elastic_test" host
"$build/kv_arena_test"
"$build/elastic_array_test"
"$build/kv_stream_parity" --reuse
"$build/kv_stream_parity" --bounded
"$build/kv_stream_parity"
"$build/qsa_dec_fused_parity" 20
"$build/qsa_dec_fused_parity" 20 0 1
"$build/qsa_dec_fused_parity" 20 1 1
"$build/qsa_seg_parity" 20
"$build/qsa_scores_parity" 20
"$build/qsa_dec_attn_parity" 20
"$build/qsa_verify_attn_parity" 0
"$build/gdn_seg_split_parity"
"$build/gdn_replay_test"
"$build/dec_gdn_parity"
```

## 共享池原理

主机 KV 按需映射。调度器分段批准生成额度，按剩余需求从小到大模拟释放，检查是否存在让全部已接纳请求依次完成的顺序。[额度测试](lease_test.cpp)只验证单一容量约束。性能还取决于显存、主机可用内存、输入长度与槽位调度。

## 稳定性与回退

本次覆盖单路长文、16 路短请求和工具调用。16 路长上下文同时满载的长期稳定性仍需验证。早期 3M 池实验曾出现两次 NVIDIA Xid 8，根因未确认。遇到问题请保留内核、引擎日志和资源采样。先等待所有请求结束，优雅停止后端，再成套恢复原运行时、Python 虚拟环境和配置。旧版本的完整复现命令见 [0.9.0 构建说明](https://github.com/XuanzhengZhou/qwen4-35b-a3b-5060ti/blob/cb6e70a610b9ebc9d5ebad835ec491f4f5c9a0d5/profiles/pool4/README.md)。
