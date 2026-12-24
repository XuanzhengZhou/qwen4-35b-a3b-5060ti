# 安装与离线部署

以下说明适用于 [Basalt v0.11.0 官方包](https://github.com/jesdga95/basalt/releases/tag/v0.11.0)及三档普通配置。使用 4M 共享池与 120 行宽投机请直接查看[源码构建指南](../profiles/pool4/README.md)。

本文覆盖 `install.sh` 背后做的事、手工安装、离线/内网部署、systemd 服务与卸载。

## 0. 支持矩阵

| 项目 | 要求 |
|---|---|
| 系统 | Linux x86_64，glibc ≥ 2.38（Ubuntu 24.04+） |
| 显卡 | NVIDIA Blackwell，compute capability 12.x（RTX 50 系 / RTX PRO Blackwell） |
| 显存 | ≥ 16 GB（RTX 5060 Ti 是下限） |
| 驱动 | ≥ 580.95.05（R580 分支） |
| CUDA | 13 运行库（cudart、cuBLAS） |
| Python | 3.12 至 3.14，带 `venv` |
| 内存 | 32 GB 可跑 `lite`；64 GB 推荐 |
| 磁盘 | 55 GB 空闲（模型 34.4 GB + 运行时/环境/缓存） |

不满足系统要求时，`install.sh --check` 会在动手前直接告诉你，不会留下半成品。

## 1. 系统依赖

Ubuntu 24.04：

```bash
sudo apt update
sudo apt install -y python3.12-venv python3-pip curl tar git ffmpeg
```

`ffmpeg` 只有视频输入需要；不装也能跑图片和文本。

驱动请用 NVIDIA 官方仓库或 `.run` 安装 R580 及以上。装完确认：

```bash
nvidia-smi
# Driver Version: 580.178.04   CUDA Version: 13.0
```

`nvidia-smi` 里显示的 CUDA Version 是驱动支持的最高版本，不等于装了 Toolkit。
本项目只需要 **运行库**；系统没有时，安装脚本会把 `nvidia-cublas` / `nvidia-cuda-runtime`
装进 `.venv`，不需要 root，也不影响系统里已有的 CUDA。

## 2. 三种安装方式

### 2.1 在线安装（推荐）

```bash
git clone https://github.com/XuanzhengZhou/qwen4-35b-a3b-5060ti.git
cd qwen4-35b-a3b-5060ti
./install.sh --check     # 先体检
./install.sh             # 再安装
```

安装脚本是**幂等**的：中断、断网、磁盘满，修好后直接重跑，已完成的步骤会跳过，
模型下载会从断点继续。

它会做这些事：

1. **预检**：glibc、`GLIBCXX_3.4.32`、驱动、compute capability、显存、Python、内存、磁盘；
2. **运行时**：从 GitHub Release 下载 `basalt-v0.11.0-linux-x64.tar.gz`（111 MB），
   校验 SHA-256 后解压到 `runtime/`；
3. **Python 环境**：`python3 -m venv .venv`，安装 `runtime/pyproject.toml` 中的项目依赖
   和 `huggingface_hub[cli]`；
4. **CUDA 库**：系统有 `libcublas.so.13` 就用系统的；没有就 `pip install nvidia-cublas`，
   路径写进 `env.sh`；
5. **模型**：`hf download jesdga/Qwen4-35B-A3B-Basalt Qwen4-35B-A3B-NVFP4.basalt`
   到 `models/`；
6. **配置**：按内存选 `full` / `standard` / `lite`，生成 `config.json` 和 `env.sh`。

模型 SHA-256：`09bc931b1a7b8e2544fcc2b9d8c567f72e778fd4b4cbad0d7c21f7a74e3d07c0`
（34,384,266,513 字节）。校验通过后会写 `models/*.sha256` 标记，之后重跑不再重复哈希 34 GB。

### 2.2 国内网络

模型走 ModelScope（同一个文件、同样的 34.4 GB）：

```bash
./install.sh --source modelscope
```

Hugging Face 镜像：

```bash
./install.sh --hf-mirror https://hf-mirror.com
```

pip 镜像：

```bash
./install.sh --pip-index https://pypi.tuna.tsinghua.edu.cn/simple
```

GitHub Release 下载慢时，可以手动下载压缩包再用 `--runtime-archive`：

```bash
./install.sh --runtime-archive ~/Downloads/basalt-v0.11.0-linux-x64.tar.gz
```

### 2.3 离线 / 内网

准备三样东西：

1. `basalt-v0.11.0-linux-x64.tar.gz`（GitHub Release，111 MB）；
2. `Qwen4-35B-A3B-NVFP4.basalt`（34.4 GB）；
3. 能联网的机器先跑一次 `pip download`，或者把整个 `.venv/` 打包带过去。

```bash
# 联网机器，先解压 0.11.0 运行时
mkdir -p runtime
tar -xzf basalt-v0.11.0-linux-x64.tar.gz -C runtime --strip-components=1
python3 -m venv .venv
.venv/bin/python -c 'import tomllib; print(*tomllib.load(open("runtime/pyproject.toml", "rb"))["project"]["dependencies"], sep="\n")' > runtime/requirements.txt
.venv/bin/pip download -r runtime/requirements.txt -d wheels/
.venv/bin/pip download 'huggingface_hub[cli]' -d wheels/

# 离线机器
export PIP_NO_INDEX=1 PIP_FIND_LINKS="$PWD/wheels"
./install.sh --runtime-archive ./basalt-v0.11.0-linux-x64.tar.gz \
             --model-path ./Qwen4-35B-A3B-NVFP4.basalt \
             --source none
```

如果内网 pip 也不通，可以把联网机器上的 `.venv/` 整个 `rsync` 过来，
再 `./install.sh --skip-deps --skip-runtime --model-path ...` 只生成配置。

## 3. 启动与 systemd

### 手动启动

```bash
./bin/start.sh          # 后台；等到 /health loaded=true 才返回
./bin/start.sh --fg     # 前台，Ctrl-C 停止
```

首次加载看盘：NVMe 约 25–60 秒，机械盘 4–5 分钟（34 GB 顺序读约 130 MB/s）。
`wait_healthy` 默认最多等 900 秒。

### 开机自启（推荐）

```bash
./install.sh --service
```

它会把 `systemd/qwen4-5060ti.service.in` 渲染成
`~/.config/systemd/user/qwen4-5060ti.service`，然后 `enable --now`，并尝试
`loginctl enable-linger $USER`（未登录也启动）。

unit 里几个关键设置不是装饰：

| 设置 | 原因 |
|---|---|
| `LimitMEMLOCK=infinity` | PLE 表 10.7 GiB 要 mlock；普通 shell 的 memlock 硬上限通常只有 RAM/8 |
| `MemorySwapMax=0` | 锁页内存被换出会让读盘延迟塌陷 |
| `SendSIGKILL=no` | 停止超时也不补 SIGKILL，避免 GPU 进入 Reset Required |
| `TimeoutStopSec=300` | 释放 30+ GiB 显存/内存需要时间 |
| `Restart=always` | 崩溃后 15 秒拉起 |

常用：

```bash
systemctl --user status qwen4-5060ti.service
systemctl --user restart qwen4-5060ti.service
journalctl --user -u qwen4-5060ti.service -f
```

## 4. 手工安装（脚本不适用时）

```bash
# 1) 运行时
mkdir -p runtime
curl -fL -o /tmp/basalt.tar.gz \
  https://github.com/jesdga95/basalt/releases/download/v0.11.0/basalt-v0.11.0-linux-x64.tar.gz
echo "393250d0c20e77e64867fb1edc11b9703d5d31d4ea129343b500070515854fdc  /tmp/basalt.tar.gz" | sha256sum -c -
tar -xzf /tmp/basalt.tar.gz -C runtime --strip-components=1

# 2) Python
python3 -m venv .venv
.venv/bin/python -c 'import tomllib; print(*tomllib.load(open("runtime/pyproject.toml", "rb"))["project"]["dependencies"], sep="\n")' > runtime/requirements.txt
.venv/bin/pip install -r runtime/requirements.txt 'huggingface_hub[cli]'

# 3) 模型
.venv/bin/hf download jesdga/Qwen4-35B-A3B-Basalt \
  Qwen4-35B-A3B-NVFP4.basalt --local-dir models

# 4) 配置（三档任选）
cp config/full.json config.json

# 5) 启动
./bin/start.sh
```

`config/*.json` 里的路径是相对配置文件解析的（Basalt 0.7.2 起），
所以仓库放在任何目录都能用。`install.sh` 生成 `config.json` 时会写成绝对路径，
只是为了少一层歧义。

## 5. 升级与卸载

普通版升级前等待空闲并停服，备份 `config.json`、`env.sh`、`runtime/` 和 `.venv/`。重跑安装脚本会根据参数生成配置。检测到共享池或宽投机配置时脚本会停止，以免覆盖定制版。通过 `--runtime-archive` 提供默认版本时也会核对官方 SHA-256。

```bash
# 升级运行时，模型不动
./install.sh --basalt-version 0.11.0 --skip-model

# 如需回退，停服后恢复原先备份的整套文件，再启动
./bin/start.sh

# 卸载运行时/venv/日志，保留 34 GB 模型
./uninstall.sh

# 全删
./uninstall.sh --purge
```

`--basalt-version` 指定非默认版本时不会校验 SHA-256，
生产环境建议固定使用默认的 0.11.0。

## 6. 安全默认值

- 默认只监听 `127.0.0.1`，同网段访问不到。
- 对外监听必须设 API Key：

  ```bash
  ./install.sh --host 0.0.0.0 --api-key 'sk-local-换成随机串'
  ```

  安装脚本会把 Key 写到 `secrets/api-key`（目录 700、文件 600），
  启动时用 `--api-key-file` 传给引擎。**Basalt 不允许把 `api-key` 写进
  `config.json`**，写了会拒绝启动。


- 反向代理 / Tailscale MagicDNS 访问时，服务端会校验 `Host` 头（防 DNS rebinding）。
  在 `config.json` 加：

  ```json
  "server": {
    "allowed-host": ["my-box.tailxxxx.ts.net", "my-box"]
  }
  ```

- `config.json`、`env.sh`、`secrets/api-key` 都由安装脚本写成 `600`，服务进程 `UMask=0077`。
