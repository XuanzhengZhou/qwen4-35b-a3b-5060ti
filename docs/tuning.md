# 参数调优与资源账本

`config.json` 里每个参数都不是随便写的。本文解释它们在 16 GB / 5060 Ti 上的取舍，
以及不同内存、不同用途该怎么改。

改完配置后：

```bash
./bin/stop.sh && ./bin/start.sh
# 或
systemctl --user restart qwen4-5060ti.service
```

## 1. 三档模板

| 参数 | `lite`（32 GB） | `standard`（44–59 GB） | `full`（60 GB+） |
|---|---|---|---|
| `max-context` | 131,072 | 262,144 | **1,048,576** |
| `ple-io` | `direct` | `ram` | `ram` |
| `resident-experts` | `false` | `true` | `true` |
| `kv-resident` | 32,768 | 65,536 | 65,536 |
| `adapt-swaps` | 64 | 96 | 96 |
| `conversation-cache-disk-mib` | 512 | 2,048 | 4,096 |
| `ram-reserve-mib` | 4,096 | 2,048 | 2,048 |

`install.sh` 按 `MemTotal` 自动选：≥60 GB → `full`，≥44 GB → `standard`，否则 `lite`。

## 2. 显存相关

### `vram-reserve-mib`（默认 1024）

留给 CUDA graphs、视觉编码器、临时 buffer 和桌面程序的显存。**调低**能多放专家，
但更容易 OOM；**调高**更稳，专家命中率下降。

- 纯命令行 / 无桌面：可以试 768；
- 带桌面、浏览器、IDE：1024–1536；
- 视觉频繁：1536。

如果启动时报显存不足，先加这个值，不要先降上下文（KV 只占 2 GB）。

### `max-context`（默认 1M）

KV 池按位置分配，1M 约 2.0 GiB 显存。降上下文对显存帮助不大，
主要影响的是「一次能塞多长的 prompt」和会话缓存大小。

- 32 GB 内存：131,072；
- 64 GB：1,048,576（本仓库默认）；
- 只做短对话：32,768 就够，启动更快、缓存更小。

### `max-running`（默认 1）

并发槽位，vLLM 的 `max_num_seqs`。Basalt 0.7.2 起默认 1；它不是硬上限，但在这张 16 GB 卡上，
每多一个槽要同时付两份账：

- **显存**：每个槽保留自己的 KV 窗口 + 草稿 KV。1M 上下文约 **1.97 GiB/槽**（启动日志 `kv 3.9GiB slots=2x1048576`）。
- **内存**：每个槽的 1M K/V 在锁页内存里约 **10.3 GiB**（`kv-resident` 只把 65,536 cells 放显存）。

实测（官方 NVFP4 包，v0.7.2）：

| max-context | max-running | 结果 | 显存 | 服务内存 | 吞吐 |
|---|---:|---|---:|---:|---:|
| 1,048,576 | 1 | ✅ | 14.9 GB | 41.7 GB | 150 tok/s |
| 1,048,576 | 2 | ✅ 1M 上限 | 14.8 GB | 51.0 GB | 200 tok/s（2 路聚合） |
| 1,048,576 | 4 | ❌ `slot 2 ... holds 1048576 tokens (1.97 GiB)` | — | — | — |
| 262,144 | 4 | ✅ | 14.6 GB | 48 GB | 221 tok/s（4 路聚合） |

- 1M 下第 3 路会在**加载阶段**被引擎拒绝（不是运行时 OOM）；systemd 服务会按 `StartLimitBurst=5` 停下，不会无限重启。
- 4 路请把 `max-context` 降到 262,144：4 × 256K 的 KV 总量与 1 × 1M 相同，显存更宽松。
- 聚合吞吐不是线性的（1 → 4 路约 1.4–1.7 倍），因为专家计算已经吃满 CPU/GPU；收益主要在「不排队」。
- 预填是串行的：两个 170K 请求同时到达，TTFT 分别 22.9 s 和 44.2 s；解码可以并行。
- 超过槽位的请求排队，不会丢；`/v1/status` 的 `concurrency` 能看到 `running` / `queued`。

改这两个值时别手改 JSON，用脚本（会校验组合、改 `config.json`、重启并等就绪）：

```bash
./bin/concurrency.sh             # 当前值 + 实测参考
./bin/concurrency.sh 2 1048576   # 2 路 × 1M
./bin/concurrency.sh 4 262144    # 4 路 × 256K
```

### `idle-sleep` / `idle-unload`

空闲多久后释放显存。适合「和游戏/渲染共用一张卡」的机器：

```json
"idle-sleep": 600,     // 10 分钟无请求：释放显存，保留内存，几秒唤醒
"idle-unload": 3600    // 1 小时无请求：完全卸载，下次请求重新加载
```

`idle-sleep` 唤醒快（内存还在），`idle-unload` 释放彻底但下次要重新读 34 GB。

## 3. 内存相关

### `resident-experts`

把 GPU 放不下的专家常驻在 page-locked host RAM。**1M 档必须开**，
否则每轮 decode 都要从 SSD 缺页，速度会崩。

32 GB 机器关掉，让 `mmap-experts` 走文件映射，页缓存可回收。

### `ram-reserve-mib`（默认 2048）

留给系统和别的程序的 RAM。专家层只使用「可用内存 - 这个值」。

- 64 GB 机器跑 1M：2048；
- 32 GB 机器：4096（给浏览器/IDE 留活路）；
- 专用推理机：1024。

### `mmap-experts`（默认 true）

保留权重文件的 mmap 视图。内存紧张时引擎可以退回按需缺页，不会直接 OOM。
代价是首次访问会慢。

### `ple-io`

| 值 | 内存 | 首轮预填 | 适用 |
|---|---|---|---|
| `ram` | +10.7 GiB | 快约 400–500 tok/s | 64 GB+ |
| `direct` | 0 | 慢，依赖 SSD 4K 读 | 32 GB / 机械盘除外 |

机械盘**必须**用 `ram`，否则随机读会把预填拖到不可用。

### `ple-row-cache`（默认 1,048,576 行）

`direct` 模式下缓存的 PLE 行，每行约 90 字节，默认约 90 MB。长文档场景可以加到
2,097,152；内存紧张就降到 262,144。

## 4. 速度相关

### `spec` / `suffix-draft`

```json
"spec": 8,
"suffix-draft": 3
```

- `spec`：DFlash 2 每轮起草的 token 数，默认 8；`0` 关闭投机解码。
- `suffix-draft`：从对话历史里找匹配后缀作为额外草稿，`3` 表示最多 3 个。

结构化输出（JSON、工具调用、代码）接受率高，收益最大；散文类收益小。
**关闭投机解码不会提高质量**，greedy 输出 bitwise 相同。

如果发现显存紧张或输出有异常，可以临时 `"spec": 0` 排除起草器因素。

### `prefill` / `prefill-cpu-share`

```json
"prefill": "auto",
"prefill-cpu-share": 0.5
```

- `auto`：引擎按 prompt 长度和显存自动选分块；
- `0.5`：一半专家计算放 CPU。

CPU 强（16 核以上、内存带宽高）可以试 `0.6–0.7`；CPU 弱就降到 `0.3`，
让 GPU 多干一点，但显存会紧张。桌面 8 核建议保持 `0.4–0.5`。

### `adapt-swaps` / `adapt-every` / `adapt-decay`

控制专家换入的激进度：

- `adapt-swaps: 96`：每轮最多换 96 个专家（约 250 MB PCIe）；
- `adapt-every: 1`：每个 window 都重新排序；
- `adapt-decay: 0.85`：路由统计的遗忘因子，越低越跟手。

话题频繁切换（比如在多个项目间跳）可以 `adapt-every: 2`、`adapt-swaps: 128`；
追求稳定长文就保持默认。

### `kv` / `kv-resident`

```json
"kv": "int8",
"kv-resident": 65536
```

- `int8`：官方推荐，质量损失可忽略（KLD +0.0016），显存减半；
- `fp16`：更精确，1M 要 4 GB 显存，16 GB 卡不推荐；
- `kv-resident`：多少位置的 KV 常驻显存，其余放锁页内存。65,536 是 1M 档的平衡点；
  32K 上下文可以设 32,768。

## 5. 功能相关

### `vision`

```json
"vision": "dynamic"
```

- `dynamic`：视觉编码器借用专家缓存槽位，读完就还，不常驻显存；
- `cpu`：不占显存，很慢；
- `0`/`off`：关闭图片。

视频还需要系统装 FFmpeg（`libavformat` 等共享库），否则只有图片可用。

### `fit-max-tokens`

```json
"fit-max-tokens": true
```

请求的 `max_tokens` 超过剩余上下文时，自动截断而不是返回 400。
对客户端友好，建议保持开启。

### `conversation-cache-dir` / `conversation-cache-disk-mib`

会话 KV 的磁盘缓存。多轮对话、Agent 反复读同一批文件时，命中缓存能省掉重复预填。

- 1M 档：4,096 MiB；
- 32 GB 机器：512 MiB；
- 换权重包时**必须换目录**，否则旧 KV 会和新权重混用。

### `allowed-host` / `cors-origin` / `api-key`

- `allowed-host`：服务端校验 `Host` 头，防 DNS rebinding。用 Tailscale MagicDNS、
  反向代理、自定义域名时，把域名加进去。
- `cors-origin`：浏览器前端跨域调用 `/v1/*` 时加来源，例如 `["http://localhost:3000"]`。
- `api-key`：对外监听时必设；本机自用可以不设。它**只能**通过命令行或 `--api-key-file` 传入，不能写进 `config.json`。
  安装脚本会存到 `secrets/api-key`（600），启动时自动带 `--api-key-file`。

## 6. 常见场景配方

### 32 GB 内存的游戏机

```bash
./install.sh --profile lite
```

再确认：

```json
"ple-io": "direct",
"resident-experts": false,
"max-context": 131072,
"ram-reserve-mib": 4096,
"conversation-cache-disk-mib": 512
```

启动后看 `./bin/status.sh` 的可用内存，低于 4 GB 就把上下文再降到 65,536。

### 64 GB，只要 256K 上下文

`standard` 档，或者 `full` 档把 `max-context` 改成 262144。后者 PLE 仍在内存，
预填更快，内存余量更大。

### 让桌面程序也能用显卡

```json
"vram-reserve-mib": 1536,
"idle-sleep": 600
```

空闲 10 分钟自动释放显存，下次请求几秒唤醒。

### 多个客户端同时用

按上面的账本选：

- **2 个 Agent / 客户端，要保留 1M**：`./bin/concurrency.sh 2 1048576`；
- **3–4 个客户端，256K 够用**：`./bin/concurrency.sh 4 262144`（推荐，内存更宽裕）；
- **5 路以上**：继续降上下文（8 × 131072 可试），或者换多卡 / vLLM。

并发上来后单路解码会掉（4 路时每路约 67–93 tok/s），这是正常的算力分摊。

### 工具调用 / JSON 输出

保持 `spec: 8`、`grammar` 默认开启。客户端请求里如果要更稳定的结构，
用 `response_format` / `tools`，不要只靠 prompt 约束。

## 7. 换权重包

默认是官方 `jesdga/Qwen4-35B-A3B-Basalt` 的 NVFP4 包。换其他同架构的 `.basalt` 包：

```bash
./install.sh --model-path /data/models/Another-Qwen4-Pack.basalt --skip-runtime --skip-model
```

`install.sh` 会用目标文件名生成模型路径和独立的缓存目录（例如
`cache/Another-Qwen4-Pack`），避免不同权重共用同一份 KV。

如果是手工改 `config.json`，两行都要改：

```json
"model": "/data/models/Another-Qwen4-Pack.basalt",
"conversation-cache-dir": "/home/you/qwen4-35b-a3b-5060ti/cache/another-pack"
```

三件事必须确认：

1. 包是 `.basalt` v2 格式，架构是 `qwen4exp`（Qwen4-35B-A3B / Flash-Next 同族）；
2. 许可和合规性由你自行确认（社区转换包不一定是 Apache-2.0）；
3. 缓存目录必须换，否则不同权重复用同一份 KV 会输出乱码。

## 8. 看日志调参

请求结束的 `done` 行：

```text
[server] s1 done pp=66617/0c 8.2s tg=128 152.1t/s acc=71% dl=5.2 ttft=8.2s hit=93.4% pcie=6.2%
```

| 字段 | 含义 | 怎么用 |
|---|---|---|
| `pp=` | 预填 token / 缓存命中 | 缓存命中高说明前缀复用生效 |
| `tg=` | 解码 token 数 | — |
| `t/s` | 解码速度 | 掉到 100 以下看 `hit`/`pcie` |
| `acc%` | 投机解码接受率 | 结构化输出应 >60%；低说明 `spec` 不匹配 |
| `dl=` | 每 window 平均 token | 越大越好，掉说明换入跟不上 |
| `ttft` | 首 token 时间 | 主要受预填影响 |
| `hit%` | 主卡专家命中率 | 长对话应 >90% |
| `pcie%` | 专家走 PCIe 比例 | 高说明换入频繁，内存/话题切换问题 |

`./bin/status.sh` 看实时显存/内存；`curl /metrics` 有更细的计数器。

调参顺序建议：**先保稳定（不 OOM）→ 再保命中率（hit）→ 最后追 tok/s**。
如果 `pcie` 长期很高、`hit` 很低，加内存比调参数更有效。
