#!/usr/bin/env bash
# 完整自检：只读，不改动任何文件。发现问题时给出可执行的建议。
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export BASALT_ROOT="$ROOT"
# shellcheck source=bin/common.sh
source "$ROOT/bin/common.sh"

load_env

n_pass=0
n_warn=0
n_fail=0
pass() { ok "$*"; n_pass=$((n_pass + 1)); }
warnc() { warn "$*"; n_warn=$((n_warn + 1)); }
failc() { fail "$*"; n_fail=$((n_fail + 1)); }

section "1. 系统与工具链"
if [[ "$(uname -s)" == Linux && "$(uname -m)" == x86_64 ]]; then
  pass "Linux x86_64（$(uname -r)）"
else
  failc "需要 Linux x86_64，当前 $(uname -s) $(uname -m)"
fi

glibc="$(ldd --version 2>/dev/null | head -n1 | awk '{print $NF}')"
if [[ -n "$glibc" ]] && version_ge "$glibc" 2.38; then
  pass "glibc $glibc"
else
  failc "glibc ${glibc:-未知} < 2.38；Ubuntu 22.04 请用容器或源码编译"
fi

libstdc="$(ldconfig -p 2>/dev/null | awk '/libstdc\+\+\.so\.6 .*x86-64/ {print $NF; exit}')"
if [[ -n "$libstdc" ]] && grep -aq 'GLIBCXX_3.4.32' "$libstdc"; then
  pass "libstdc++ 含 GLIBCXX_3.4.32"
else
  failc "libstdc++ 缺少 GLIBCXX_3.4.32（需要 GCC 13+ 运行时）"
fi

if have python3 && python3 -c 'import sys; sys.exit(0 if (3, 12) <= sys.version_info < (3, 15) else 1)'; then
  pass "Python $(python3 -c 'import sys; print(".".join(map(str, sys.version_info[:3])))')"
else
  failc "需要 Python 3.12 至 3.14"
fi

section "2. 显卡与驱动"
if ! have nvidia-smi; then
  failc "找不到 nvidia-smi，请安装 NVIDIA 驱动（R580+）"
else
  line="$(gpu_summary || true)"
  if [[ -z "$line" ]]; then
    failc "nvidia-smi 无法读取显卡"
  else
    IFS=',' read -r name vram used driver cap <<< "$line"
    name="$(printf '%s' "$name" | sed 's/^ *//; s/ *$//')"
    vram="$(printf '%s' "$vram" | tr -d ' ')"
    used="$(printf '%s' "$used" | tr -d ' ')"
    driver="$(printf '%s' "$driver" | tr -d ' ')"
    cap="$(printf '%s' "$cap" | tr -d ' ')"
    pass "GPU: $name，${vram} MiB，驱动 $driver，compute ${cap:-?}"
    version_ge "$driver" 580.95.05 || failc "驱动 $driver < 580.95.05"
    if [[ "$cap" =~ ^12\. ]]; then
      pass "Blackwell sm_120"
    elif [[ -z "$cap" || "$cap" == "[N/A]" ]]; then
      warnc "读不到 compute capability，无法确认 sm_120"
    else
      failc "compute $cap 不是 Blackwell（需要 12.x）"
    fi
    (( vram >= 15000 )) || failc "显存只有 ${vram} MiB，16 GB 是下限"
    if (( used > 2048 )) && ! is_healthy; then
      warnc "显存已占用 ${used} MiB 但没有本服务在跑，可能是其他程序或残留进程"
    fi
  fi

  recovery="$(nvidia-smi -q 2>/dev/null | awk -F: '/GPU Recovery Action/ {gsub(/ /, "", $2); print $2; exit}')"
  if [[ "$recovery" == "None" ]]; then
    pass "GPU Recovery Action: None"
  elif [[ -n "$recovery" ]]; then
    failc "GPU 处于 $recovery 状态（通常是 Xid 62/154）；需要重启机器，详见 docs/troubleshooting.md"
  fi

  xids="$(journalctl -k -b --no-pager 2>/dev/null | grep -oE 'Xid [0-9]+' | sort -u | tr '\n' ' ' || true)"
  if [[ -z "$xids" ]]; then
    pass "本次开机内核日志没有 Xid"
  elif [[ "$xids" =~ Xid\ (62|154|48|63|64|79) ]]; then
    failc "本次开机出现致命 Xid：$xids"
    detail "Xid 62/154 需要重启；48/63/64/79 指向显存颗粒，持续出现请走 RMA"
  else
    warnc "本次开机有 Xid：$xids（多为应用层错误，确认是否复发）"
  fi
fi

section "3. Basalt 运行时"
if [[ -x "$RUNTIME/bin/basalt" ]]; then
  pass "Basalt $("$RUNTIME/bin/basalt" --version 2>/dev/null || echo '版本未知')"
  missing="$(LD_LIBRARY_PATH="${LD_LIBRARY_PATH:-}" ldd "$RUNTIME/bin/basalt" 2>/dev/null | grep 'not found' || true)"
  if [[ -z "$missing" ]]; then
    pass "动态库齐全（CUDA 13）"
  else
    failc "缺少动态库："
    printf '%s\n' "$missing" | sed 's/^/      /'
    detail "装 CUDA 13 Toolkit，或重跑 ./install.sh 让 pip 版 CUDA 库进 venv"
  fi
else
  failc "没有找到 runtime/bin/basalt；运行 ./install.sh"
fi

if ldconfig -p 2>/dev/null | grep -q 'libcublas\.so\.13'; then
  pass "系统 CUDA 13 库（libcublas.so.13）"
elif [[ -x "$VENV/bin/python" ]] && find "$VENV" -name 'libcublas.so.13*' -print -quit 2>/dev/null | grep -q .; then
  pass "venv 内的 CUDA 13 库（pip 安装）"
else
  warnc "没有发现 CUDA 13 运行库；重跑 ./install.sh 或安装 CUDA Toolkit 13"
fi

section "4. Python 环境"
if [[ -x "$VENV/bin/python" ]]; then
  if "$VENV/bin/python" -c 'import numpy, jinja2, PIL, pypdf, psutil, yaml, tqdm, regex' 2>/dev/null; then
    pass "venv 依赖齐全"
  else
    failc "venv 依赖不完整；运行 ./install.sh --skip-runtime --skip-model"
  fi
else
  failc "venv 不存在；运行 ./install.sh"
fi

section "5. 模型与配置"
cfg_ok=0
if [[ -f "$CONFIG" ]]; then
  if python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$CONFIG" 2>/dev/null; then
    pass "config.json 是合法 JSON"
    cfg_ok=1
  else
    failc "config.json 不是合法 JSON"
  fi
else
  warnc "还没有 config.json（安装后生成）"
fi

if (( cfg_ok )); then
  model_path="$(config_get models.0.model 2>/dev/null || true)"
  if [[ -n "$model_path" && -f "$model_path" ]]; then
    size="$(stat -Lc%s "$model_path")"
    pass "模型存在：$model_path（$(human_bytes "$size")）"
    if [[ "$size" != "34384266513" ]]; then
      warnc "模型大小 $size 与官方包 34384266513 字节不同（自定义包可忽略）"
    fi
    if [[ -L "$model_path" ]]; then
      pass "模型来自 --model-path 软链，跳过 SHA-256（由提供者负责）"
    elif [[ -f "$model_path.sha256" ]]; then
      pass "SHA-256 校验标记存在"
    else
      warnc "还没有 SHA-256 校验标记；首次安装会自动校验"
    fi
  else
    failc "配置里的模型文件不存在：${model_path:-<空>}"
  fi

  ctx="$(config_get models.0.max-context 2>/dev/null || echo 0)"
  ple="$(config_get engine.ple-io 2>/dev/null || echo direct)"
  ram_gb="$(( $(mem_total_mib) / 1024 ))"
  if (( ctx >= 1000000 )) && (( ram_gb < 60 )); then
    warnc "1M 上下文的内存预算需要核验，本机 ${ram_gb} GB，PLE=$ple"
    detail "保留每路 1048576，检查 KV 和专家驻留量。若容量不足，可减少并发或增加内存。"
  else
    pass "检测到内存 ${ram_gb} GB（ctx=$ctx，PLE=$ple）。满载容量以全槽实测为准。"
  fi

  if [[ "$ple" == "ram" ]]; then
    limit="$(ulimit -l)"
    if unit_installed; then
      limit="$(systemctl --user show -p LimitMEMLOCK --value "$UNIT_NAME" 2>/dev/null || echo "$limit")"
    fi
    if [[ "$limit" == "infinity" ]]; then
      pass "memlock 上限 unlimited，足够 PLE 常驻"
    elif [[ "$limit" =~ ^[0-9]+$ ]] && (( limit > 12000000 )); then
      pass "memlock 上限 ${limit} KiB，足够 PLE 常驻"
    else
      warnc "memlock 上限 ${limit} KiB < 12 GB；PLE 只能锁住一部分，长上下文会略慢"
      detail "用 ./install.sh --service，unit 会设置 LimitMEMLOCK=infinity"
    fi
  fi
fi

section "6. 服务与端口"
if unit_installed; then
  pass "已安装 systemd 服务（$(systemctl --user is-active "$UNIT_NAME" 2>/dev/null || true)）"
else
  detail "未安装 systemd 服务（可用 ./install.sh --service）"
fi

if [[ -f "$ROOT/secrets/api-key" ]]; then
  perm="$(stat -c%a "$ROOT/secrets/api-key" 2>/dev/null || echo '?')"
  if [[ "$perm" == "600" ]]; then
    pass "API Key 文件存在且权限为 600"
  else
    warnc "API Key 文件权限是 $perm，建议 chmod 600"
  fi
else
  detail "未设置 API Key（默认只监听 127.0.0.1 时没问题）"
fi

if is_healthy; then
  pass "健康检查通过：$(api_base)/health"
  detail "$(health_body)"
  if (( cfg_ok )) && [[ "$ctx" == 1048576 ]]; then
    actual="$(health_field max_context || true)"
    requested="$(config_get models.0.max-running 2>/dev/null || true)"
    if [[ ! "$actual" =~ ^[0-9]+$ ]]; then
      warnc "健康接口暂未返回上下文上限"
    elif [[ "$actual" != 1048576 ]]; then
      failc "当前进程上下文为 $actual，配置要求每路 1048576"
    fi
    if capacity="$(active_kv_capacity)"; then
      read -r slots ceiling <<< "$capacity"
      if [[ "$requested" =~ ^[1-9][0-9]?$ && "$requested" != "$slots" ]]; then
        failc "当前实例为 $slots 路，配置为 $requested 路。请核对本次加载的配置。"
      fi
      if ! configured_pool="$(configured_shared_positions "$slots")"; then
        failc "当前共享 KV 配置与槽数不兼容"
      elif (( configured_pool > 0 && configured_pool != ceiling )); then
        failc "共享 KV 配置总额度为 $configured_pool，本次启动上限为 $ceiling"
      elif (( configured_pool > 0 )); then
        pass "共享 KV 总额度 $ceiling，$slots 个槽，单请求上限 1048576。最多 $((ceiling / 1048576)) 条同时满长。"
      elif (( ceiling < slots * 1048576 )); then
        failc "KV 总上限只有 $ceiling 个位置，$slots 路各 1M 需要 $((slots * 1048576)) 个位置"
      else
        pass "本次启动声明 $slots 路，KV 总上限 $ceiling。满载生成和内存余量需另行实测。"
      fi
    else
      warnc "未取得本次启动的 KV 总上限。请核对引擎日志中的 slots 与 ceiling。"
    fi
  fi
else
  warnc "服务当前没有响应（未启动或正在加载）"
fi

if (( cfg_ok )); then
  port="$(config_get server.port 2>/dev/null || echo 8091)"
  if is_healthy; then
    pass "端口 $port 正被本服务使用"
  elif port_in_use "$port"; then
    failc "端口 $port 已被其他进程占用"
    detail "$(ss -ltnp "sport = :$port" 2>/dev/null | tail -n +2 | head -n1)"
  else
    pass "端口 $port 空闲"
  fi
fi

section "7. 资源与可选组件"
avail_gb=$(( $(mem_avail_mib) / 1024 ))
if (( avail_gb >= 16 )); then
  pass "可用内存 ${avail_gb} GB"
else
  warnc "可用内存只有 ${avail_gb} GB；模型加载可能触发 OOM"
fi

disk_gb=$(( $(df -Pk "$ROOT" | awk 'NR==2 {print $4}') / 1024 / 1024 ))
if (( disk_gb >= 10 )); then
  pass "磁盘可用 ${disk_gb} GB"
else
  warnc "磁盘只剩 ${disk_gb} GB；会话缓存和日志需要空间"
fi

swap_used="$(awk '/^SwapTotal:/ {t=$2} /^SwapFree:/ {f=$2} END {printf "%d", (t-f)/1024}' /proc/meminfo)"
if (( swap_used > 4096 )); then
  warnc "已用 ${swap_used} MiB swap；模型服务换出后延迟会急剧上升"
fi

if ldconfig -p 2>/dev/null | grep -q 'libavformat'; then
  pass "FFmpeg 运行库存在（视频输入可用）"
else
  warnc "缺少 FFmpeg 运行库；图片可用，视频输入不可用"
  detail "Ubuntu: sudo apt install ffmpeg"
fi

section "自检结果"
printf '  通过 %d，警告 %d，失败 %d\n\n' "$n_pass" "$n_warn" "$n_fail"
if (( n_fail > 0 )); then
  fail "有 $n_fail 项失败，按上面的提示修复后重跑 ./bin/doctor.sh"
  exit 1
fi
ok "没有致命问题"
if (( n_warn > 0 )); then
  detail "警告不影响启动，但建议逐条确认"
fi
