# 故障排查

先跑一遍：

```bash
./bin/doctor.sh
```

它会检查驱动、CUDA 库、glibc、模型完整性、mlock、端口、显存恢复状态，并给出下一步命令。
下面按「安装 → 启动 → 运行 → 停止」的顺序列常见问题。

---

## 1. 安装阶段

### `version 'GLIBC_2.38' not found`

系统太旧（Ubuntu 22.04 是 glibc 2.35）。Basalt 发行包在 Ubuntu 24.04 上构建，要求：

- glibc ≥ 2.38
- `GLIBCXX_3.4.32`（GCC 13 的 libstdc++）

三个选择：

1. 升级到 Ubuntu 24.04（推荐）；
2. 用 Basalt 官方容器镜像；
3. 自己用 GCC 13 + CMake 3.24 从源码编译（22.04 默认工具链不够，要先升工具链）。

### `libcublas.so.13: cannot open shared object file`

系统没装 CUDA 13 运行库。重跑安装脚本，它会把 `nvidia-cublas` / `nvidia-cuda-runtime`
装进 `.venv` 并写进 `env.sh`，不需要 root：

```bash
./install.sh --skip-runtime --skip-model --skip-deps
```

验证：

```bash
. ./env.sh 2>/dev/null || true
ldd runtime/bin/basalt | grep -E 'cuda|not found'
```

> `env.sh` 是 `VAR=value` 格式（给 systemd 用），手工 source 要 `set -a; . ./env.sh; set +a`。
> 直接跑 `./bin/*.sh` 会自动加载。

### `python3 -m venv` 失败 / 没有 ensurepip

```bash
sudo apt install -y python3.12-venv
```

然后重跑 `./install.sh`。

### pip 下载超时

```bash
./install.sh --pip-index https://pypi.tuna.tsinghua.edu.cn/simple
```

或者设置 `PIP_INDEX_URL` 环境变量。

### GitHub Release 下载 503 / 很慢

`install.sh` 会重试 5 次；仍然失败就手动下载：

```bash
# 浏览器/代理下载后
./install.sh --runtime-archive ~/Downloads/basalt-v0.11.0-linux-x64.tar.gz
```

### 模型下载中断

直接重跑 `./install.sh`。Hugging Face CLI 会从 `.cache/huggingface` 里的半成品继续，
不会从头下 34 GB。ModelScope 同理。

如果换了源（HF ↔ ModelScope），建议先删掉 `models/.cache` 再下，避免两个源的临时文件打架。

### `模型大小不符` / SHA-256 不一致

```bash
ls -l models/Qwen4-35B-A3B-NVFP4.basalt
# 正确大小：34384266513
sha256sum models/Qwen4-35B-A3B-NVFP4.basalt
# 正确值：09bc931b1a7b8e2544fcc2b9d8c567f72e778fd4b4cbad0d7c21f7a74e3d07c0
```

不一致说明下载损坏或下到了别的包。删掉重下：

```bash
rm -f models/Qwen4-35B-A3B-NVFP4.basalt models/Qwen4-35B-A3B-NVFP4.basalt.sha256
./install.sh --skip-runtime --skip-deps
```

### 磁盘不足

模型 34.4 GB + 运行时 0.3 GB + venv 0.5 GB + 会话缓存最多 4 GB。
`install.sh --check` 会提前算。至少留 55 GB。

---

## 2. 启动阶段

### `CUDA out of memory` / 加载到一半失败

16 GB 卡上，权重 + KV + 预留约 15.2 GB。常见原因：

1. 桌面/浏览器/游戏占了显存：

   ```bash
   nvidia-smi
   ```

   关掉占卡程序，或把 `vram-reserve-mib` 加到 1536。

2. 上下文太大：

   ```json
   "max-context": 262144
   ```

3. 开了 vision 又频繁读大图：先把 `"vision": "off"` 排除因素。

改完重启。**不要**通过反复 `kill -9` 来「释放显存」，见第 4 节。

### 启动时报 `slots: slot N ... holds 1048576 tokens (1.97 GiB)`

并发槽位开得太大，引擎在加载阶段就拒绝，不是运行时 OOM。16 GB 卡上每个 1M 槽要 1.97 GiB 显存，
所以 1M 最多 2 路。用脚本换一档，别手改：

```bash
./bin/concurrency.sh             # 看实测参考
./bin/concurrency.sh 2 1048576   # 2 路 × 1M
./bin/concurrency.sh 4 262144    # 4 路 × 256K
```

如果 systemd 服务在反复重启，先 `systemctl --user stop qwen4-5060ti`。
仓库自带的 unit 有 `StartLimitBurst=5`，正常情况下失败 5 次会自己停住。

### 进程被 OOM Killer 杀掉（`Killed`，日志无报错）

内存不够。`dmesg` 里会有：

```bash
dmesg | tail -30 | grep -i -E 'oom|killed process'
```

处理：

1. 换 `lite` 档：`./install.sh --profile lite`；
2. 关掉浏览器、IDE、其他模型服务；
3. 把 `ram-reserve-mib` 降到 2048（专用推理机）或把 `max-context` 降到 131072；
4. 确认没有别的进程占着 30+ GB。

### 加载很慢

- 机械盘：34 GB 顺序读实测约 130 MB/s，首次加载 4–5 分钟是正常的；
- 首次 `ple-io: direct`：还要读 PLE 行，第一轮预填会慢；
- 检查磁盘：

  ```bash
  hdparm -tT /dev/nvme0n1
  ```

NVMe 应在 2 GB/s 以上，SATA SSD 500 MB/s，机械盘 150–200 MB/s。

### `port 8091 is in use`

```bash
ss -ltnp 'sport = :8091'
```

如果是旧的本服务进程：

```bash
./bin/status.sh
./bin/stop.sh
```

如果是别的程序，换端口：

```bash
./install.sh --port 8092 --skip-runtime --skip-model
```

### 启动后输出循环 / 乱码 / 一直重复

**先查驱动。** Basalt 文档明确记录：615 分支在 615.71.09 之前的版本会让每个回复无限循环。
升级到 580.178+ 或 615.71.09+：

```bash
nvidia-smi --query-gpu=driver_version --format=csv,noheader
```

排除驱动后再看：

- `spec` 投机解码是否异常：临时 `"spec": 0`；
- 模型文件是否完整（SHA-256）；
- 是否混用了不同权重包的会话缓存：换 `conversation-cache-dir`。

### `refused Host '...'`

服务端只接受字面 IP 的 `Host`（防 DNS rebinding）。用域名 / Tailscale MagicDNS /
反向代理访问时，在 `config.json` 加：

```json
"server": {
  "allowed-host": ["my-box.tailxxxx.ts.net", "my-box", "localhost"]
}
```

重启生效。日志里能看到被拒绝的 Host 名。

---

## 3. 运行阶段

### 首 token 很慢

预填速度取决于：

| 因素 | 影响 |
|---|---|
| prompt 长度 | 越长越慢，1M 约 222 秒（本机实测） |
| 前缀缓存 | 相同系统提示/文件命中缓存会跳过，`pp=` 里的 `c` 就是缓存量 |
| CPU | `prefill-cpu-share: 0.5`，CPU 弱就慢 |
| PLE 模式 | `direct` 首轮慢，`ram` 快 400–500 tok/s |
| SSD | `direct` 模式看 4K 随机读 |

先看 `done` 行的 `pp=` 和 `hit=`。如果缓存命中很低，检查客户端是否每次都在改系统提示。

### 解码掉到 100 tok/s 以下

看 `done` 行的 `hit%` / `pcie%`：

- `hit` 低、`pcie` 高：专家频繁换入。原因通常是话题频繁切换、内存不足、或
  `adapt-swaps` 太小。先加内存，再考虑 `adapt-swaps: 128`；
- `acc%` 低：投机解码没吃到收益。结构化输出应 >60%；散文低是正常的；
- 显存被别的程序抢：`nvidia-smi` 看占用；
- 温度/功耗墙：`nvidia-smi --query-gpu=clocks.sm,power.draw,temperature.gpu --format=csv -l 1`。

### 工具调用不触发

- 客户端要发 `tools` 数组，不是只在 prompt 里写「你可以调用工具」；
- `tool_choice` 用 `auto` 或指定函数；
- 确认模型名对：`qwen4-35b-a3b`；
- 用 `./bin/bench.sh --smoke` 验证服务端本身能出 `tool_calls`。

### 图片/视频不可用

- 图片：`"vision": "dynamic"`，客户端用 OpenAI 的 image_url / base64 格式；
- 视频：额外需要 FFmpeg 共享库：

  ```bash
  sudo apt install -y ffmpeg
  ldconfig -p | grep libavformat
  ```

  Basalt 不链接 FFmpeg，只在运行时 `dlopen`；没有就自动关闭视频。

### 请求返回 400 `context length`

请求的 prompt + `max_tokens` 超过 `max-context`。`fit-max-tokens: true` 会自动截断
`max_tokens`，但如果 prompt 本身就超了，只能：

- 客户端截断/摘要；
- 提高 `max-context`（需要更多内存/显存）；
- 用 `standard`/`full` 档。

### 客户端连不上

| 现象 | 检查 |
|---|---|
| `Connection refused` | 服务没起，或监听地址不对：`./bin/status.sh` |
| 本机 curl 正常，别的机器不行 | 默认只监听 127.0.0.1；`--host 0.0.0.0` |
| 请求被代理劫持 | 本机 curl 加 `--noproxy '*'`；客户端关掉系统代理 |
| 401 | 设了 `--api-key`，客户端要带 `Authorization: Bearer ...` |
| 浏览器跨域 | 加 `"cors-origin": ["http://localhost:3000"]` |
| Docker 里的 OpenWebUI 连不上 | URL 用 `http://host.docker.internal:8091/v1`，并加 `--add-host=host.docker.internal:host-gateway` |

---

## 4. 停止服务时卡住（重要）

### 现象

`./bin/stop.sh` 或 `systemctl --user stop` 等了很久没返回，`nvidia-smi` 里显存没释放，
进程还在。

### 先判断进程状态

```bash
PID=$(cat run/server.pid)          # 或 systemctl --user show -p MainPID --value qwen4-5060ti.service
ps -o pid,stat,wchan:30,etime,comm -p "$PID"
```

| `STAT` | 含义 | 动作 |
|---|---|---|
| 进程已消失 | 正常退出 | 继续 |
| `S` / `R` | 可中断睡眠 / 运行 | 再等，或补一次 `kill -TERM` |
| **`D`** | **卡在驱动 ioctl 里** | **立刻停手，绝不再发 SIGKILL** |

### 为什么绝对不能 `kill -9`

`SIGKILL` 不可捕获、不可阻塞，但对 `D` 状态进程只能排队，要等内核调用返回才生效。
如果 NVIDIA 驱动的 ioctl 永不返回，补多少次 `SIGKILL` 都没用，只会让驱动状态更烂。

本机 2026-10-07 的事故就是这么来的：

```text
SIGTERM → 3 秒后 systemd 补 SIGKILL → 2 秒后再补 SIGKILL
→ 6 秒后 NVRM: Xid 62（GPU 微控制器 halt）
→ Xid 154: GPU Reset Required
→ 卡死 6 小时，只能重启
```

当时进程持有约 57 GiB pinned 内存 + 14.8 GiB 显存，关闭路径在驱动里挂死。
**这个仓库的 `stop.sh` 和 systemd unit 都刻意不提供 SIGKILL**：

- `stop.sh`：SIGTERM + 最多等 300 秒，超时只报告，不强杀；
- unit：`SendSIGKILL=no`、`TimeoutStopSec=300`。

### 正确处置

1. **等**。释放 30+ GiB 需要几十秒，给满 300 秒；
2. 看内核日志：

   ```bash
   journalctl -k -b | grep -E 'Xid|NVRM' | tail -20
   ```

3. 如果出现 `Xid 62` / `Xid 154` / `GPU Recovery Action: Reset`：

   ```bash
   nvidia-smi -q | grep -i "GPU Recovery Action"
   ```

   这是**粘滞状态**，只能重启：

   ```bash
   sudo reboot
   ```

4. 如果只是进程卡住、没有 Xid，可以尝试重载驱动（会中断桌面会话）：

   ```bash
   sudo systemctl stop gdm
   sudo modprobe -r nvidia_uvm nvidia_drm nvidia_modeset nvidia
   sudo modprobe nvidia
   ```

5. 单卡复位大概率失败（Xorg 占卡时不允许），只作为最后手段：

   ```bash
   sudo nvidia-smi --gpu-reset -i 0
   ```

### 恢复后验证

不要只看 `nvidia-smi` 正常，也不要只信 `torch.cuda.is_available()`（它不创建 context）：

```bash
nvidia-smi -q | grep -i "GPU Recovery Action"     # 必须是 None
nvidia-smi --query-gpu=name,memory.used --format=csv
./bin/doctor.sh
./bin/start.sh
curl -s http://127.0.0.1:8091/health
```

### 预防

- 不要对持有大量显存/pinned 内存的进程用 `kill -9`；
- 关闭服务统一走 `./bin/stop.sh` 或 `systemctl --user stop`；
- 长跑（>12 小时）中间重启一次，别连续跑几天；
- 另开终端盯 `journalctl -k -f | grep -E 'Xid|NVRM'`，出现 Xid 13/43 就停；
- 显存留余量：`vram-reserve-mib` 不要低于 768。

---

## 5. Xid 速查

| Xid | 含义 | 处理 |
|---|---|---|
| 13 | SM Warp Exception（常见于 kernel 非对齐访问） | 应用层 bug，记录并报上游；重启服务 |
| 31 | 显存页错误 | 偶发可恢复；频繁出现查显存 |
| 43 | GPU 停止处理该通道 | 通常是 Xid 13 的后果；重启服务 |
| 45 | 抢占/上下文切换错误 | 常是 Xid 62 的连锁反应 |
| 48 / 63 / 64 / 79 | 显存 ECC / 页回收 / 行重映射 | 硬件嫌疑；持续出现走 RMA |
| **62** | **GPU 内部微控制器 halt** | **致命；重启机器** |
| **154** | **GPU Reset Required** | **粘滞；只能重启** |

RMA 前准备：GPU UUID、VBIOS、驱动版本、`journalctl -k -b | grep -E 'Xid|NVRM'` 全文、
复现步骤。若在「规范操作 + 原厂程序」下仍复现 Xid 62，硬件主张会强很多。

---

## 6. 报 issue 时带什么

```bash
./bin/doctor.sh > /tmp/doctor.txt 2>&1
./bin/logs.sh -n 200 > /tmp/server.log 2>&1
nvidia-smi -q > /tmp/nvidia-smi.txt 2>&1
journalctl -k -b | grep -E 'Xid|NVRM' > /tmp/kernel-xid.txt 2>&1
cp config.json /tmp/config.json   # 记得删掉 api-key
```

再说明：显卡型号、驱动版本、系统版本、内存大小、`./install.sh` 用的参数、复现步骤。
