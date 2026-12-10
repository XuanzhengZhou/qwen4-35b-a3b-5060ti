# 它是怎么塞进 16 GB 的

一句话：**35B 总参数，但每 token 只激活 3B；权重放不下就分层，热的进显存，冷的留内存，按路由自适应换。**

## 1. 模型形状

Qwen4-35B-A3B（Qwen4-Exp 架构）：

| 项目 | 值 |
|---|---|
| 层数 | 40（30 层 gated delta-net + 10 层 QSA 稀疏注意力） |
| 隐藏维度 | 2,048 |
| 注意力 | 16 heads / 2 KV heads × 256 |
| 专家 | 每层 256 个路由专家，top-8 + 1 个共享专家 |
| 激活参数 | 约 3B / token |
| 原生上下文 | 1,048,576 |
| 多模态 | 图片、视频（视觉塔在权重包内） |
| 投机解码 | DFlash 2 块级起草器 + MTP（包内自带） |

权重包里各部分的精度：

| 部分 | 格式 | 说明 |
|---|---|---|
| 路由专家 | NVFP4 | 每 16 个值一个 UE4M3 scale，逐专家按输入统计校准 |
| 稠密投影 | INT8 | 每行一个 FP32 scale |
| 输出头 | INT8 | 每行一个 scale |
| 超连接 | FP8 (E4M3) | 每行一个 BF16 scale |
| PLE 逐层嵌入表 | IQ4_NL | 10.7 GiB，占包体三分之一 |
| KV cache | INT8 | 可选 fp16 |

整包 **34,384,266,513 字节（32.0 GiB）**。

## 2. 三层存储

```text
                   ┌──────────────────────────────┐
   请求 ──► tokenize │  40 层 transformer            │
                   │                              │
                   │  attention / GDN / QSA       │── 常驻显存（稠密部分）
                   │        │                     │
                   │  router ─► top-8 experts     │
                   │        │                     │
                   │   ┌────┴─────┐               │
                   │   │ VRAM 热专家 │ ~10.7 GiB    │
                   │   ├──────────┤               │
                   │   │ RAM 冷专家  │ 16.2 GB 常驻 │
                   │   ├──────────┤               │
                   │   │ mmap 映射  │ 按需缺页     │
                   │   └──────────┘               │
                   │                              │
                   │  PLE 表（10.7 GiB）           │── RAM（ple-io: ram）
                   │                              │   或 SSD 按需读（direct）
                   └──────────────────────────────┘
                              │
                   KV int8 池 2.0 GiB（1M 位置）
```

### 显存：约 10.7 GiB 权重

启动时引擎先量可用显存，扣掉 `vram-reserve-mib`（默认 1024 MiB，给 CUDA graphs、
视觉编码器和临时 buffer），剩下的放权重和专家缓存。16 GB 卡上大约能放 10.7 GiB。

### 内存：专家常驻层 + PLE

GPU 放不下的专家进入主机内存的「常驻专家层」。本机 1M 配置的启动日志是：

```text
[server] auto  ram-experts=16.2GB pool-affinity=auto pool=95
```

这些页是 page-locked 的，PCIe 换入时不用再拷贝。`mmap-experts: true` 同时保留
文件映射作为后备，内存紧张时引擎会退回到按需缺页。

PLE 表（10.7 GiB）有两种模式：

- `ple-io: ram`：启动时整表锁进内存，首轮预填快约 400–500 tok/s（本机 64K 实测
  8,556 → 8,984 tok/s），代价是 10.7 GiB 内存；
- `ple-io: direct`（默认）：按 4 KiB 从 SSD 读行，不占内存，首轮慢一点。

`lite` 档用 `direct`，就是为了把 32 GB 机器的内存留给专家层和系统。

### 自适应换入

每个 decode window 结束后，引擎按路由计数给专家排序，下一轮最多换入
`adapt-swaps` 个（默认 96，每个 NVFP4 专家约 2.6 MiB）。换入是异步的，
和后续计算重叠；`adapt-decay: 0.85` 让统计慢慢遗忘旧话题，切换任务时能跟上。

`hit=` 是主卡显存命中率，`pcie=` 是专家走 PCIe 的比例。话题稳定的长对话
`hit` 会升到 90% 以上；频繁换话题会看到 `pcie` 变高、`tg` 下降，这是正常的。

### KV cache：1M 只要 2 GiB

Qwen4-35B-A3B 的 KV 很小：引擎启动日志写的是

```text
[server] kv  2.0GiB cuda0 slots=1x1048576
```

1M 个位置、INT8，只占 2.0 GiB 显存池。`kv-resident: 65536` 让最近 64K 位置的
KV 常驻显存，其余按需换页。**所以 1M 上下文的瓶颈不是 KV，而是专家和 PLE 的内存。**

### DFlash 2 投机解码

DFlash 2 是一个 0.8 GB 的块级起草器：

1. 一次前向起草一个 7 token 的因果块；
2. 选择器在目标头 top-16 候选里挑一条路径；
3. 目标模型一次 verify 这 7 个 token，接受最长的正确前缀。

对话类内容接受率一般，结构化输出（JSON、工具调用、代码）接受率很高，
所以官方 5090 数据里 structured 能到 1,080 tok/s，而 prose 只有 369 tok/s。
本机 5060 Ti 的长生成解码在 145–152 tok/s。

## 3. 预填为什么吃 CPU

`prefill: auto` + `prefill-cpu-share: 0.5` 表示：长 prompt 的专家计算有一半
放在 CPU 上跑，GPU 只做注意力、路由和稠密部分。这样 16 GB 卡不用把整个
prompt 的专家都塞进显存，代价是预填速度取决于：

- CPU 核数 / 内存带宽；
- 专家在 RAM 里的命中率；
- PLE 是 `ram` 还是 `direct`；
- SSD 的 4K 随机读性能（`direct` 模式）。

本机 192 线程 EPYC + NVMe 跑出 8.1k tok/s；桌面 8 核会低不少，但解码速度
（145+ tok/s）基本不受影响，因为解码每步只读少量专家。

## 4. 启动时发生了什么

```text
1. 读 config.json，检查模型、KV、显存预算
2. mmap 权重包（34.4 GB，不一次性读入）
3. 把稠密权重 + 热专家传上 GPU         ~10.7 GiB
4. 建立 RAM 专家常驻层                 ~16.2 GB
5. mlock PLE 表（ple-io: ram）         ~10.7 GiB
6. 分配 KV 池                          ~2.0 GiB VRAM
7. 建 CUDA graphs、加载 draft vocab、开 HTTP 端口
```

本机实测 24 秒完成（NVMe，顺序读约 3 GB/s）。机械盘约两倍；`ple-io: ram`
还会多花几秒锁页。

## 5. 这套方案的边界

| 限制 | 说明 |
|---|---|
| 单请求 | 16 GB 上 `max-running: 1`；并发请求排队。要并发得上 24 GB+ 卡或降上下文 |
| 预填速度 | 受 CPU / 内存带宽 / SSD 限制，不适合「秒读 100 万 token」 |
| 首轮冷启动 | `ple-io: direct` 首轮要读 PLE 行，第二轮开始快很多 |
| 视觉 | `vision: dynamic` 借用专家缓存槽位，读大图时显存会抖一下，但不常驻 |
| 平台 | 仅 Blackwell sm_120；RTX 40/30 系跑不了 |
| 多卡 | 本仓库不涉及；Basalt 支持 peer/split，但 5060 Ti 没有 NVLink，收益有限 |

## 6. 和「量化到 4-bit 的 35B」有什么区别

- 4-bit 权重量化（AWQ/GPTQ）主要是**压权重**，35B 4-bit 仍约 18–20 GB，16 GB 还是放不下；
- Basalt 是**权重 4-bit + 专家分层 + 自适应换入 + PLE 外置**，把「放不下」变成「按需换」；
- 代价是预填和换话题时的 PCIe/内存开销，收益是 16 GB 单卡能跑 1M 上下文。

如果你的卡有 24 GB 以上，把 `vram-reserve-mib` 降低、`max-running` 提到 2–4，
或者直接换更大的卡，体验会明显更好。
