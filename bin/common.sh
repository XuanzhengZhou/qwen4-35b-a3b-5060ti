#!/usr/bin/env bash
# shellcheck shell=bash
#
# 本文件被 bin/*.sh 与 install.sh source，集中放路径、日志、健康检查和
# 安全的进程操作。刻意不提供任何 SIGKILL 的封装：见 docs/troubleshooting.md。

set -o pipefail

# 这些变量由 source 本文件的脚本使用
# shellcheck disable=SC2034

_common_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${BASALT_ROOT:-$(cd "$_common_dir/.." && pwd)}"
CONFIG="${CONFIG:-$ROOT/config.json}"
export VENV="$ROOT/.venv"
export RUNTIME="$ROOT/runtime"
export MODELS="$ROOT/models"
UNIT_NAME="${BASALT_UNIT:-qwen4-5060ti.service}"
PID_FILE="$ROOT/run/server.pid"
export LOG_FILE="$ROOT/logs/server.log"
START_TIMEOUT="${START_TIMEOUT:-900}"
STOP_TIMEOUT="${STOP_TIMEOUT:-300}"

if [[ -t 1 ]]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
  C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_BLUE=$'\033[36m'
else
  C_RESET=''; C_BOLD=''; C_DIM=''; C_RED=''; C_GREEN=''; C_YELLOW=''; C_BLUE=''
fi

section() { printf '\n%s==> %s%s\n' "$C_BOLD$C_BLUE" "$*" "$C_RESET"; }
info()    { printf '%s[*]%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok()      { printf '%s[ok]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn()    { printf '%s[!]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
fail()    { printf '%s[x]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
detail()  { printf '    %s%s%s\n' "$C_DIM" "$*" "$C_RESET"; }

die() { fail "$*"; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }

# version_ge 2.39 2.38 -> true
version_ge() {
  local a="$1" b="$2"
  [[ "$(printf '%s\n%s\n' "$b" "$a" | sort -V | head -n1)" == "$b" ]]
}

mem_total_mib() { awk '/^MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo; }
mem_avail_mib() { awk '/^MemAvailable:/ {printf "%d", $2/1024}' /proc/meminfo; }

human_gib() {
  awk -v k="$1" 'BEGIN {printf "%.1f GiB", k/1048576}'
}

human_bytes() {
  awk -v b="$1" 'BEGIN {
    if (b >= 1073741824) printf "%.1f GiB", b/1073741824;
    else if (b >= 1048576) printf "%.0f MiB", b/1048576;
    else printf "%.0f KiB", b/1024;
  }'
}

# env.sh 使用 systemd EnvironmentFile 兼容的纯 VAR=value 格式，
# 因此这里用 set -a 把它导入当前 shell。
load_env() {
  if [[ -f "$ROOT/env.sh" ]]; then
    set -a
    # shellcheck disable=SC1090
    source "$ROOT/env.sh"
    set +a
  fi
}

# ---- 配置读取 -------------------------------------------------------------

config_get() {
  # config_get <dotted.path>，例如 config_get models.0.max-context
  python3 - "$CONFIG" "$1" <<'PY'
import json
import sys

path = sys.argv[2].split(".")
with open(sys.argv[1], encoding="utf-8") as fh:
    node = json.load(fh)
for key in path:
    node = node[int(key)] if isinstance(node, list) else node[key]
print(node)
PY
}

config_health_host() {
  local host
  host="$(config_get server.host 2>/dev/null || echo 127.0.0.1)"
  case "$host" in
    0.0.0.0|"::"|"[::]"|"") host="127.0.0.1" ;;
  esac
  printf '%s' "$host"
}

api_base() {
  printf 'http://%s:%s' "$(config_health_host)" "$(config_get server.port 2>/dev/null || echo 8091)"
}

# ---- 健康检查 -------------------------------------------------------------

health_body() {
  curl --noproxy '*' -fsS --max-time 3 "$(api_base)/health" 2>/dev/null
}

is_healthy() {
  health_body | grep -q '"status"[[:space:]]*:[[:space:]]*"ok"'
}

health_field() {
  health_body | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin).get(sys.argv[1], ""))
except Exception:
    pass
' "$1" 2>/dev/null
}

wait_healthy() {
  local timeout="${1:-$START_TIMEOUT}" start=$SECONDS last_report=0 body pct
  while (( SECONDS - start < timeout )); do
    if body="$(health_body)"; then
      pct="$(printf '%s' "$body" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("percent") or "")' 2>/dev/null || true)"
      if printf '%s' "$body" | grep -q '"loaded"[[:space:]]*:[[:space:]]*true'; then
        return 0
      fi
    fi
    if (( SECONDS - last_report >= 10 )); then
      last_report=$SECONDS
      if [[ -n "${pct:-}" ]]; then
        detail "加载中 ${pct}%（已等待 $((SECONDS - start))s）"
      else
        detail "等待服务就绪（已等待 $((SECONDS - start))s）"
      fi
    fi
    sleep 3
  done
  return 1
}

# ---- 进程与 systemd -------------------------------------------------------

systemd_user_ok() {
  have systemctl && [[ -d /run/systemd/system ]]
}

unit_installed() {
  systemd_user_ok && systemctl --user cat "$UNIT_NAME" >/dev/null 2>&1
}

# 只认本仓库的 unit：名字 + WorkingDirectory 双重校验，
# 避免同名服务（例如另一个部署目录）被误停。
unit_active() {
  systemd_user_ok && systemctl --user is-active --quiet "$UNIT_NAME" 2>/dev/null || return 1
  local dir
  dir="$(systemctl --user show -p WorkingDirectory --value "$UNIT_NAME" 2>/dev/null || true)"
  [[ "$dir" == "$ROOT" ]]
}

unit_main_pid() {
  systemd_user_ok && systemctl --user show -p MainPID --value "$UNIT_NAME" 2>/dev/null
}

pid_alive() { [[ -n "${1:-}" ]] && kill -0 "$1" 2>/dev/null; }

# 只认自己的进程：命令行必须同时包含 serve.server 和本仓库路径，
# 避免 PID 被系统复用后误杀无关进程。
pid_is_ours() {
  local pid="${1:-}" cmd
  pid_alive "$pid" || return 1
  cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)" || return 1
  [[ "$cmd" == *serve.server* && "$cmd" == *"$ROOT"* ]]
}

server_pid() {
  local pid
  if [[ -f "$PID_FILE" ]]; then
    pid="$(tr -dc '0-9' < "$PID_FILE")"
    if pid_is_ours "$pid"; then printf '%s' "$pid"; return 0; fi
  fi
  if unit_active; then
    pid="$(unit_main_pid)"
    if pid_alive "$pid"; then printf '%s' "$pid"; return 0; fi
  fi
  return 1
}

# 优雅停止：SIGTERM + 最长 STOP_TIMEOUT 秒。绝不补 SIGKILL。
# 返回 0 已退出；1 超时仍在（调用方负责提示用户）。
stop_pid_graceful() {
  local pid="$1" i state
  if ! pid_alive "$pid"; then return 0; fi
  kill -TERM "$pid" 2>/dev/null || return 1
  for ((i = 0; i < STOP_TIMEOUT; i++)); do
    pid_alive "$pid" || return 0
    if (( i % 10 == 9 )); then
      detail "仍在退出（已等待 $((i + 1))s，最多 ${STOP_TIMEOUT}s）"
    fi
    sleep 1
  done
  state="$(ps -o stat= -p "$pid" 2>/dev/null | tr -d ' ')"
  warn "进程 $pid 在 ${STOP_TIMEOUT}s 内没有退出（STAT=${state:-?}）"
  if [[ "$state" == D* ]]; then
    fail "进程卡在不可中断的 D 状态，这时再发 SIGKILL 只会让驱动状态更糟。"
  fi
  return 1
}

port_in_use() {
  local port="$1"
  if have ss; then
    ss -ltn "sport = :$port" 2>/dev/null | tail -n +2 | grep -q .
  elif have lsof; then
    lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1
  else
    return 1
  fi
}

# 打印 nvidia-smi 的单行 GPU 摘要；失败返回 1
gpu_summary() {
  nvidia-smi --query-gpu=name,memory.total,memory.used,driver_version,compute_cap \
    --format=csv,noheader,nounits 2>/dev/null | head -n1
}
