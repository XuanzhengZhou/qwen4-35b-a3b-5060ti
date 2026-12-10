#!/usr/bin/env bash
# 查看服务、配置、显存与内存状态。
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export BASALT_ROOT="$ROOT"
# shellcheck source=bin/common.sh
source "$ROOT/bin/common.sh"

load_env

section "Qwen4-35B-A3B · RTX 5060 Ti"

if [[ ! -f "$CONFIG" ]]; then
  fail "缺少 config.json，请先运行 ./install.sh"
  exit 1
fi

# ---- 进程 ----
if unit_installed; then
  state="$(systemctl --user is-active "$UNIT_NAME" 2>/dev/null || true)"
  printf '  systemd   %s（%s）\n' "$state" "$UNIT_NAME"
  if [[ "$state" == "active" ]]; then
    pid="$(unit_main_pid)"
    printf '  PID       %s\n' "$pid"
    mem="$(systemctl --user show -p MemoryCurrent --value "$UNIT_NAME" 2>/dev/null || true)"
    if [[ "$mem" =~ ^[0-9]+$ ]] && (( mem > 0 )); then
      printf '  服务内存  %s\n' "$(human_bytes "$mem")"
    fi
  fi
elif pid="$(server_pid)"; then
  printf '  PID       %s（pidfile）\n' "$pid"
  rss="$(awk '/^VmRSS:/ {print $2}' "/proc/$pid/status" 2>/dev/null || true)"
  if [[ -n "$rss" ]]; then printf '  RSS       %s\n' "$(human_gib "$rss")"; fi
else
  printf '  进程      未运行\n'
fi

# ---- 健康 ----
printf '  地址      %s\n' "$(api_base)"
if body="$(health_body)"; then
  printf '  健康      %s\n' "$(printf '%s' "$body" | python3 -m json.tool --compact 2>/dev/null || printf '%s' "$body")"
else
  printf '  健康      无响应\n'
fi

# ---- 配置 ----
printf '  模型      %s\n' "$(config_get models.0.alias 2>/dev/null || echo '?')"
printf '  上下文    %s\n' "$(config_get models.0.max-context 2>/dev/null || echo '?')"
printf '  KV        %s（GPU 常驻 %s cells）\n' \
  "$(config_get models.0.kv 2>/dev/null || echo '?')" \
  "$(config_get models.0.kv-resident 2>/dev/null || echo '?')"
printf '  PLE       %s\n' "$(config_get engine.ple-io 2>/dev/null || echo '?')"
if [[ -f "$ROOT/secrets/api-key" ]]; then
  printf '  鉴权      开启（secrets/api-key）\n'
else
  printf '  鉴权      关闭\n'
fi

# ---- 硬件 ----
if gpu="$(nvidia-smi --query-gpu=name,memory.used,memory.total,utilization.gpu,temperature.gpu \
  --format=csv,noheader,nounits 2>/dev/null | head -n1)"; then
  IFS=',' read -r gname used total util temp <<< "$gpu"
  printf '  显卡      %s\n' "$(printf '%s' "$gname" | sed 's/^ *//; s/ *$//')"
  printf '  显存      %s / %s MiB（%s%%，%s°C）\n' \
    "$(printf '%s' "$used" | tr -d ' ')" "$(printf '%s' "$total" | tr -d ' ')" \
    "$(printf '%s' "$util" | tr -d ' ')" "$(printf '%s' "$temp" | tr -d ' ')"
fi
printf '  内存      %s / %s MiB 可用\n' "$(mem_avail_mib)" "$(mem_total_mib)"

if ! is_healthy; then
  echo
  detail "服务未就绪。看日志：./bin/logs.sh -n 80"
  exit 1
fi
