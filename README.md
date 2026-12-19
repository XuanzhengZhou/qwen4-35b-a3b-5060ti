# Qwen4-35B-A3B · RTX 5060 Ti 16 GB · 16 槽共享 4M

**[复现 4M 部署](profiles/pool4/README.md) · [完整配置](profiles/pool4/config.json) · [Basalt 引擎补丁](profiles/pool4/basalt.patch) · [实测数据](profiles/pool4/roster.csv)**

2026-12-19 起，本机在单张 RTX 5060 Ti 上使用定制版 **Basalt 0.9.0**，提供 OpenAI 和 Anthropic 兼容 API。
**单请求上限 1M，16 个槽合计共享 4M**。短请求按需占用空间，四条满长请求就会用完整个池。

[![CI](https://github.com/XuanzhengZhou/qwen4-35b-a3b-5060ti/actions/workflows/ci.yml/badge.svg)](https://github.com/XuanzhengZhou/qwen4-35b-a3b-5060ti/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

## 选择部署方式

```bash
git clone https://github.com/XuanzhengZhou/qwen4-35b-a3b-5060ti.git
cd qwen4-35b-a3b-5060ti
```

- **复现当前线上配置**。准备 NVFP4 权重，按[构建和启动指南](profiles/pool4/README.md)给指定的 Basalt 源码打补丁、编译并检查配置。实验机使用约 64 GB 内存、NVMe 和 CUDA 13.3。本机权重是 NVFP4 变体，换权重后请重新验证。
- **快速体验发行版**。运行 `./install.sh && ./bin/start.sh`。脚本默认安装 Basalt 0.9.0，`full`、`standard`、`lite` 三档均不含共享池补丁。不要直接把 4M 配置交给发行版运行。

## 当前线上参数

| 项目 | 设置 |
|---|---|
| 共享容量 | `qsa_pool_k=4096`，共 4,194,304 个 KV 位置，最多同时运行 16 个请求 |
| 单请求 | 上限 1,048,576 个位置，输入与生成合计可用 1,048,568 |
| KV 与索引 | NVFP4 KV，每槽常驻 4,608 个位置，QSA 索引使用 FP16 |
| 预填与专家 | 预填批量 15,360，24 个工作线程，主机专家常驻预算 11 GiB |
| 生成与缓存 | `spec=8`，推理强度 `high`，未另设思考上限，关闭会话缓存落盘 |

**确认共享池生效**时，检查启动日志中是否出现 `elastic slots=16 ceiling=4194304`。
健康接口的 `max_context` 只表示单请求上限。独立复现使用端口 18091，本机线上后端使用 8091。
同一张卡上启动复现实例前，请先确认显卡空闲。

```bash
curl --noproxy '*' -fsS http://127.0.0.1:18091/health
```

## 为什么选 4M

下表记录升级前定制版 0.8.0 的选型实验。0.9.0 已验证容量、GPU 映射和 16 路混合请求（最长约 12K），尚未重跑长上下文基准。

两条接近 1M 的长请求和 14 条日常请求混跑，共五轮，覆盖首次读取、重复提问和改题。
下表汇总[分轮耗时和回答](profiles/pool4/roster.csv)及[共享池统计](profiles/pool4/shared.csv)。

| 共享池 | 总耗时 | 答对 | 容量等待 | 重试 |
|---|---:|---:|---:|---:|
| 2M | 385.288 秒 | 80/80 | 5 | 42 |
| 3M | 350.066 秒 | 80/80 | 0 | 0 |
| **4M（当前默认）** | **350.077 秒** | **80/80** | **0** | **0** |

3M 和 4M 在这组负载下只差 0.011 秒。选择 4M 是为了给更多长请求留出空间。5M 触发持续读盘保护，未完成测试。

- **长请求边界**。另测四条接近 1M 的请求时，热轮可同时推进，检索答对 18/20。两次请求在思考阶段耗尽剩余生成空间。接近上限时请为思考和最终回答预留空间。
- **稳定性**。3M 实验中出现过两次 NVIDIA Xid 8，已有采样未显示故障前大量读盘，根因仍未确认。4M 尚未完成长期稳定性验证，详见[故障记录](profiles/pool4/README.md#选型和风险)。
- **升级与回退**。补丁已迁移到 [Basalt v0.9.0](https://github.com/jesdga95/basalt/releases/tag/v0.9.0)。升级前保留配套的引擎、Python 服务端和配置，回退时一并恢复。

---

## Basalt 0.9.0 发行版快速安装

以下脚本、硬件要求与三档模板适用于发行版。首次安装约需下载 34.4 GB 权重和 102 MB 运行时，支持断点续传。

<details>
<summary>展开历史基准和固定槽并发测试（0.7.x）</summary>

## 实测数据

测试机：RTX 5060 Ti 16 GB（180 W）、驱动 580.178.04、AMD EPYC（192 线程）、62 GB 内存、NVMe。
配置：`config/full.json`（1M 上下文、KV int8、DFlash 2 `spec=8`）。吞吐为 v0.7.1 实测；加载、显存、并发为 v0.7.2 实测。

| 项目 | 实测值 | 条件 |
|---|---:|---|
| 解码速度（长生成） | **145–152 tok/s** | 1M 配置，单请求，生成到 2.5 万 token |
| 解码速度（短问答） | **202–275 tok/s** | 24 题评测，temperature 0 |
| 64K 预填 | **8,127–8,576 tok/s** | 66,617 token，TTFT 7.8–8.2 s |
| 1M 检索预填 | **4,700.9 tok/s** | 1,045,163 token，TTFT 222.45 s |
| 模型加载 | **约 25 s（NVMe）/ 4–5 min（机械盘）** | 30.3 GiB：10.9 进显存，8.7 在主机，10.7 n-gram 表 |
| 显存占用 | **14.9 / 16.3 GB** | 权重 10.9 + KV 2.0 + 运行时与预留 |
| 服务内存 | **41.7 GB（1 路）/ 51 GB（2 路）** | 1M 档；32 GB 内存请用 `lite` 档 |

> **预填速度高度依赖 CPU**。`prefill-cpu-share: 0.5` 会把一半专家计算放在 CPU 上；上表的 8k tok/s 是
> 192 线程 EPYC 的成绩，桌面 8 核会明显更低。解码速度受影响较小，因为每 token 只激活 3B 参数。

---

## 并发：16 GB 上能开几路？

`max-running` 默认是 **1**（0.7.2 起所有模型都是）。它不是硬上限，但每多一个槽，
这张卡要同时付出显存和内存：

- 每个槽在显存里保留自己的 KV 窗口 + 草稿 KV：1M 上下文约 **1.97 GiB/槽**；
- 每个槽的 1M K/V 在锁页内存里约 **10.3 GiB**（显存只常驻 65,536 cells）。

实测（官方 NVFP4 包，v0.7.2，192 线程 EPYC）：

| 上下文 | 并发 | 结果 | 显存 | 服务内存 | 吞吐 |
|---|---:|---|---:|---:|---:|
| 1M | 1 | ✅ 单请求最快 | 14.9 GB | 41.7 GB | 150 tok/s |
| 1M | 2 | ✅ 1M 下的上限 | 14.8 GB | 51.0 GB | 200 tok/s（2 路聚合） |
| 1M | 4 | ❌ 启动被拒：`slot 2 ... holds 1048576 tokens (1.97 GiB)` | — | — | — |
| 256K | 4 | ✅ 推荐的多用户档 | 14.6 GB | 48 GB | 221 tok/s（4 路聚合） |

结论：

- **1M 上下文最多 2 路**，第 3 路在加载阶段就被引擎拒绝，不是运行到一半 OOM。
- 要 4 路就把上下文降到 **256K**；4 × 256K 的 KV 总量和 1 × 1M 一样，显存反而更宽松。
- 聚合吞吐不是线性的：1 → 4 路只提升约 **1.4–1.7 倍**，因为专家在 CPU/GPU 之间，算力已经吃满；
  好处是 4 个客户端都能立刻拿到响应，而不是排队。
- **长预填是串行的**：两个 170K 请求同时到达，第一个 TTFT 22.9 s，第二个 44.2 s；解码可以并行。

切换用脚本（会校验组合、改 `config.json`、重启并等到就绪）：

```bash
./bin/concurrency.sh             # 看当前值和实测表
./bin/concurrency.sh 2 1048576   # 2 路 × 1M
./bin/concurrency.sh 4 262144    # 4 路 × 256K
```

> 改完要重新加载权重：NVMe 约 1 分钟，机械盘 4–5 分钟。
> 1M + 2 路会让整机只剩约 3 GB 可用内存；同时来两个超长请求时留意 `./bin/status.sh`。

---

## 为什么是这套组合

Qwen4-35B-A3B 是 **35B 总参数、3B 激活** 的 MoE：每个 token 只走 8/256 个专家，算力需求接近 3B 模型，
但权重仍有 32 GiB，塞不进 16 GB 显存。Basalt 的做法是：

- **热专家常驻显存，冷专家留在内存**，按路由统计每轮自适应换入（`adapt-swaps`）；
- **PLE 逐层嵌入表**（10.7 GiB，占包体三分之一）放内存或按需读盘；
- **KV int8 + 1M 位置池**，1M 上下文的 KV 只占约 2 GiB 显存；
- **DFlash 2 块级投机解码**，一次起草 7 token，结构化输出（JSON、工具调用）提速最明显。

结果就是：**16 GB 单卡 + 64 GB 内存** 可以跑 1M 上下文，代价是预填要借 CPU 和内存带宽。

对比 vLLM / SGLang：它们当然更强，但在这张 16 GB 卡上跑 35B 需要 3-bit 级量化、CPU offload 和大量调参。
Basalt 的原生 NVFP4 包 + 自适应专家换入是「装完就能用」的那一档。要 8 路以上并发、多卡或极限吞吐，vLLM/SGLang 更合适。

**适合**：个人编码助手、长文档/长仓库问答、本地隐私场景、2–4 个 Agent/客户端同时用。
**不适合**：8 路以上高并发、多租户、弱 CPU 上追求极致预填速度。

---

</details>

## 硬件与系统要求

| 项目 | 最低 | 推荐 |
|---|---|---|
| GPU | RTX 5060 Ti 16 GB（Blackwell sm_120） | 同左 |
| 驱动 | **580.95.05**（R580） | 580.178+ |
| 系统 | Ubuntu 24.04（glibc ≥ 2.38） | Ubuntu 24.04 / 25.04 |
| 内存 | 32 GB（`lite` 档） | **64 GB**（`full` 档 / 1M） |
| 磁盘 | 55 GB NVMe | 100 GB NVMe |
| CPU | 8 核 | 16 核以上（预填更快） |
| CUDA | 13 运行库（脚本可免 root 装进 venv） | CUDA Toolkit 13 |

> **Ubuntu 22.04 不行**：Basalt 发行包要求 glibc 2.38 和 `GLIBCXX_3.4.32`，22.04 只有 glibc 2.35。
> 请升级到 24.04，或用 Basalt 官方容器镜像。
>
> **不是 Blackwell 不行**：Basalt 只为 sm_120（RTX 50 系 / RTX PRO Blackwell）编译，RTX 40/30 系无法使用。
>
> **Windows**：Basalt 支持 Windows x64，但本仓库的脚本只针对 Linux。Windows 用户请直接看
> [Basalt 上游文档](https://github.com/jesdga95/basalt/blob/main/docs/platforms.md)。

---

## 发行版三步安装

### 1. 体检（可选，但建议）

```bash
./install.sh --check
```

会检查显卡、驱动、glibc、Python、内存、磁盘，并告诉你自动选哪一档配置。**不改任何文件**。

### 2. 安装

```bash
./install.sh
```

做四件事：

1. 下载 Basalt v0.9.0 到 `runtime/`，校验 SHA-256；
2. 建 `.venv` 并装依赖；系统没有 CUDA 13 库时自动 `pip install nvidia-cublas`（不需要 root）；
3. 从 Hugging Face 下载 `Qwen4-35B-A3B-NVFP4.basalt`（34.4 GB，可断点续传）；
4. 按内存大小生成 `config.json`（见下方档位表）和 `env.sh`。

**国内网络**可以换源：

```bash
./install.sh --source modelscope          # 从 ModelScope 下模型
# 或
./install.sh --hf-mirror https://hf-mirror.com
# pip 慢的话
./install.sh --pip-index https://pypi.tuna.tsinghua.edu.cn/simple
```

**已经有模型**（比如从别的机器拷过来）就不要再下 34 GB：

```bash
./install.sh --model-path /data/models/Qwen4-35B-A3B-NVFP4.basalt
```

**离线安装**：把 GitHub Release 的 `basalt-v0.9.0-linux-x64.tar.gz` 和模型文件带进来，

```bash
./install.sh --runtime-archive ./basalt-v0.9.0-linux-x64.tar.gz \
             --model-path ./Qwen4-35B-A3B-NVFP4.basalt
```

### 3. 启动

```bash
./bin/start.sh          # 后台启动，等到 /health 就绪才返回
./bin/status.sh         # 看状态
./bin/bench.sh --smoke  # 跑 chat / JSON / 工具调用冒烟
```

想开机自启，用 systemd 用户服务（推荐，附带 `LimitMEMLOCK=infinity` 和 `MemorySwapMax=0`）：

```bash
./install.sh --service
```

服务名 `qwen4-5060ti.service`，日志用 `./bin/logs.sh -f`。

---

## 验证服务

```bash
curl -s http://127.0.0.1:8091/health
# {"status":"ok","max_context":1048576,"model":"qwen4-35b-a3b","loaded":true,...}

curl -s http://127.0.0.1:8091/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"qwen4-35b-a3b","messages":[{"role":"user","content":"用一句话介绍你自己"}],"max_tokens":128}'
```

> 本机如果配了 `http_proxy`，curl 访问 127.0.0.1 要加 `--noproxy '*'`，否则请求会被代理劫持。

Web UI 直接打开：<http://127.0.0.1:8091/>

---

## 接入客户端

OpenAI 兼容客户端统一填：

| 字段 | 值 |
|---|---|
| Base URL | `http://127.0.0.1:8091/v1` |
| API Key | 没设 `--api-key` 时随便填一个非空值（如 `local`） |
| Model | `qwen4-35b-a3b` |

```python
from openai import OpenAI

client = OpenAI(base_url="http://127.0.0.1:8091/v1", api_key="local")
resp = client.chat.completions.create(
    model="qwen4-35b-a3b",
    messages=[{"role": "user", "content": "把这段代码改成异步的：..."}],
)
print(resp.choices[0].message.content)
```

常用客户端：

- **Open WebUI**：设置 → 连接 → OpenAI API，URL 填 `http://host.docker.internal:8091/v1`（Docker 内）或 `http://127.0.0.1:8091/v1`（本机）。
- **Cherry Studio / Chatbox / LobeChat**：选 OpenAI 兼容，按上表填。
- **Claude Code / Anthropic SDK**：Basalt 同时提供 Anthropic API，`ANTHROPIC_BASE_URL=http://127.0.0.1:8091`。
  不同客户端对 `model` 字段要求不同，遇到 400 就改用 OpenAI 兼容端点。
- **局域网 / 手机**：

  ```bash
  ./install.sh --host 0.0.0.0 --api-key sk-local-change-me
  ```

  然后用 `http://<机器IP>:8091/v1`，API Key 填 `sk-local-change-me`。

更完整的客户端示例见 [docs/clients.md](docs/clients.md)。

---

## 发行版三档配置

`install.sh` 会按物理内存自动选档；也可以 `--profile lite|standard|full` 手动指定。

| 档位 | 内存 | 上下文 | PLE | 专家 | 适用 |
|---|---|---:|---|---|---|
| `lite` | 32 GB | 131,072 | 按需读盘 | mmap，不常驻 | 小内存游戏机；预填慢一些 |
| `standard` | 44–59 GB | 262,144 | 内存常驻 | 常驻内存 | 48 GB 机器，长上下文 |
| `full` | **60 GB+** | **1,048,576** | 内存常驻 | 常驻内存 | 本仓库的推荐配置 |

切换档位（会重写 `config.json`，不动模型）：

```bash
./install.sh --profile standard --skip-runtime --skip-deps --skip-model
./bin/stop.sh && ./bin/start.sh
```

**显存/内存账本**（`full` 档）：

| 资源 | 占用 | 说明 |
|---|---:|---|
| 显存 · 权重 | 10.7 GiB | 热专家 + 稠密投影 + 输出头 |
| 显存 · KV 池 | 2.0 GiB | 1M 位置，int8 |
| 显存 · 运行时/预留 | ~2.3 GiB | CUDA graphs、视觉动态借用、`vram-reserve-mib: 1024` |
| 内存 · 专家常驻 | 16.2 GiB | GPU 放不下的专家 |
| 内存 · PLE 表 | 10.7 GiB | `ple-io: ram`，mlock |
| 内存 · 其他 | ~20 GiB | 权重映射、KV 换页、缓存、Python |

> 1M 上下文本身只占约 2 GiB KV，真正吃内存的是 **专家常驻 + PLE**。
> 32 GB 机器用 `lite`：PLE 改为按需读盘、专家走 mmap，峰值内存能压到 20 GB 出头。

每个参数的取舍见 [docs/tuning.md](docs/tuning.md)。

---

## 常用命令

| 命令 | 作用 |
|---|---|
| `./install.sh --check` | 只体检，不改文件 |
| `./install.sh` | 安装 / 修复 / 增量重跑 |
| `./install.sh --service` | 安装并启用开机自启 |
| `./bin/start.sh` | 后台启动并等到就绪 |
| `./bin/start.sh --fg` | 前台运行，Ctrl-C 停 |
| `./bin/stop.sh` | 优雅停止（TERM + 最多等 300 s，**绝不 kill -9**） |
| `./bin/status.sh` | 服务、显存、内存、健康状态 |
| `./bin/logs.sh -f` | 实时日志 |
| `./bin/doctor.sh` | 完整自检 + 修复建议 |
| `./bin/bench.sh` | 基准（chat / JSON / 工具 / 8K 预填） |
| `./bin/bench.sh --smoke` | 只跑功能冒烟 |
| `./bin/concurrency.sh` | 查看 / 修改并发槽位与上下文，自动重启 |
| `./uninstall.sh` | 卸载运行时，保留模型 |
| `./uninstall.sh --purge` | 连模型一起删 |

`make` 也有同样的快捷目标：`make check / install / start / status / bench / doctor`。

---

## 目录结构

```text
.
├── install.sh              # 一键安装 / 体检 / 选档
├── uninstall.sh
├── bin/                    # start、stop、status、logs、doctor、bench、concurrency
├── profiles/pool4/         # 4M 共享池构建指南、补丁、配置和实测 CSV
├── config/                 # full / standard / lite 三档模板
├── systemd/                # systemd 用户服务模板
├── scripts/bench.py        # 冒烟 + 基准（纯标准库）
├── docs/                   # 安装、调优、排障、基准、客户端
├── runtime/                # 生成：Basalt 运行时（不入库）
├── models/                 # 生成：34.4 GB 权重（不入库）
├── .venv/                  # 生成：Python 环境（不入库）
├── config.json             # 生成：本机配置（不入库）
└── env.sh                  # 生成：LD_LIBRARY_PATH 等（不入库）
```

---

## 出问题了先看这里

| 现象 | 原因 / 处理 |
|---|---|
| `version 'GLIBC_2.38' not found` | 系统是 Ubuntu 22.04；升级到 24.04 或用容器 |
| `libcublas.so.13: cannot open` | 重跑 `./install.sh`，会装 pip 版 CUDA 13 库 |
| 加载到一半进程被 Killed | 内存不足；换 `lite` 档、关掉浏览器/IDE，或加内存 |
| 启动后输出循环 / 乱码 | 驱动 bug；升级到 580.178+（615.71.09 之前的 615 有已知问题） |
| 浏览器/反代报 `refused Host '...'` | 在 `config.json` 的 `server.allowed-host` 里加域名 |
| 停止服务卡住 | **不要 kill -9**；见 [docs/troubleshooting.md](docs/troubleshooting.md) 第 4 节 |
| 视频输入不可用 | `sudo apt install ffmpeg`，Basalt 运行时加载共享库 |
| 下载慢 / 断 | 换 `--source modelscope` 或 `--hf-mirror`；直接重跑会续传 |
| `Invalid port: ':1]'` | `NO_PROXY` 里的 `[::1]` 让 httpx 解析失败；脚本会自动清洗，手工安装时改成 `::1` |

完整排障手册：[docs/troubleshooting.md](docs/troubleshooting.md)

---

## 文档

- [安装与离线部署](docs/install.md)
- [它是怎么塞进 16 GB 的](docs/architecture.md)
- [参数调优与显存/内存账本](docs/tuning.md)
- [故障排查](docs/troubleshooting.md)
- [基准测试方法与数据](docs/benchmarks.md)
- [客户端接入示例](docs/clients.md)

---

## 发行版版本切换与回滚

```bash
# 安装脚本默认的 0.9.0 运行时（模型不动）
./install.sh --basalt-version 0.9.0 --skip-model

# 回滚到旧版本
./install.sh --basalt-version 0.7.2 --skip-model

./bin/stop.sh && ./bin/start.sh
```

模型包升级只需 `--model-path` 指向新包；安装脚本会用新文件名生成独立的 `conversation-cache-dir`，避免不同权重复用同一份 KV 缓存。
具体做法见 [docs/tuning.md](docs/tuning.md) 第 7 节。

---

## 许可与致谢

本仓库提供部署脚本、配置、源码补丁和实验记录，**不包含模型权重，也不包含 Basalt 二进制**。

- [Basalt](https://github.com/jesdga95/basalt)：MIT，Copyright (c) 2026 Jesús Gulfo。没有它就没有 16 GB 单卡跑 35B 这件事。
- [Qwen4-35B-A3B](https://huggingface.co/Qwen/Qwen4-35B-A3B)：Apache-2.0。
- [Qwen4-35B-A3B-Basalt](https://huggingface.co/jesdga/Qwen4-35B-A3B-Basalt)：NVFP4 权重包，由 jesdga 转换。
- 本仓库脚本与文档：MIT，见 [LICENSE](LICENSE)；第三方声明见 [NOTICE](NOTICE)。

如果这套配置帮你省下了折腾的时间，去给 [Basalt](https://github.com/jesdga95/basalt) 点个 star。
