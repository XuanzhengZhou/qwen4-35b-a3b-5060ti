# RTX 5060 Ti 16 GB · 16 槽共享 4M

本机于 2026-12-19 升级到定制版 Basalt 0.9.0。4,194,304 个 KV 位置按需分给 16 个槽。每个请求最多占 1,048,576 个位置，输入加生成可用 1,048,568。四条满长请求就会用完整个池。[查看当前版本的吞吐与硬件配置](../../README.md#单请求性能)。

[完整配置](config.json)使用 NVFP4 KV、每槽常驻 4,608、FP16 索引、24 个工作线程和 11 GiB 主机专家预算。推理使用 high，未另设思考上限，关闭会话落盘。实验机约 62.5 GiB 主存，模型存放在 NVMe 上。线上使用本地 Qwen4-35B-A3B NVFP4 变体，模板采用仓库的通用文件名。换权重后需要重新验证。

## 复现构建

在仓库根目录的 Bash 中执行。需要 CUDA 13.3、GCC 13、CMake 3.30+、Ninja、patch 和 uv。补丁基于 [Basalt v0.9.0](https://github.com/jesdga95/basalt/releases/tag/v0.9.0)，含引擎及相应 Python 服务端修改，[上游许可](BASALT-LICENSE.txt)随附。官方 0.9.0 发行包未包含此补丁，复现需要按下方步骤编译。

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

检查启动记录中的 `elastic slots=16 ceiling=4194304` 和健康接口的 `max_context=1048576`。本机已通过 8091 后端和 8092 网关的四路短请求和 16 路混合请求测试，覆盖普通回答和 SSE。混合测试中两条输入约 12K，16 条均返回各自指定的数字。[SSE 补丁](gateway-sse.patch)仅供同结构的自有 Python 网关参考，直连不需要它。网关和密钥均未发布。

## 运行测试

本机通过了以下 CPU 和 GPU 检查。执行 GPU 测试前先释放显存。在构建所用终端运行以下命令。

```bash
cmake --build "$dir/build" -j 8 --target program_header_tests window_tuning_test qsa_index_storage_test \
  qsa_elastic_test kv_arena_test elastic_array_test qsa_dec_fused_parity qsa_seg_parity
ctest --test-dir "$dir/build" --output-on-failure -R '^(program_header_tests|window_tuning_test|qsa_index_storage_test|qsa_elastic_test|kv_arena_test|elastic_array_test|qsa_dec_fused_parity|qsa_seg_parity)$'
"$dir/build/qsa_elastic_test" host
g++ -std=c++20 -O2 -I"$src/include" profiles/pool4/lease_test.cpp -o "$dir/lease_test"
"$dir/lease_test"
```

## 共享池原理

上游 [PR #2173](https://github.com/jesdga95/basalt/pull/2173) 已提出让多个槽共享按需映射的主机 K/V 内存。
本补丁还对生成额度分段分配。每次批准前，调度器按剩余需求从小到大模拟释放，检查是否存在让全部已接纳请求依次完成的顺序。
[额度测试](lease_test.cpp)将判断结果与穷举对照，覆盖 10 万组随机状态。这只验证单一容量约束，不保证实际执行无阻塞。

## 稳定性与回退

本机完成了单路近 1M 和 16 路短请求测试，尚未验证长时间满载稳定性。接近 1M 时，需给思考与回答留出空间。

调优期间的 3M 池实验曾出现两次 NVIDIA Xid 8，根因未确认。复现时请保留内核与引擎日志、磁盘读取和内存采样。切换版本前备份引擎、Python 服务端和配置，回退时优雅停止服务，再成套恢复。
