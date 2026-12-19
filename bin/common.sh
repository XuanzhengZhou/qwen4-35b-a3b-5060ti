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

# Zero denotes a fixed-slot configuration. A pool is opt-in and expressed
# in units of 1024 positions, before the driver's page alignment allowance.
configured_shared_positions() {
  python3 - "$CONFIG" "${1:-}" <<'PY'
import json
import re
import sys

with open(sys.argv[1], encoding="utf-8") as f:
    cfg = json.load(f)
model = cfg["models"][0]
flags = str(cfg.get("engine", {}).get("exp", "")).split(",")
kv = [s.strip().partition("=") for s in flags]
values = [v for k, sep, v in kv if k.strip() == "qsa_pool_k"]
if not values or values == ["0"]:
    print(0)
    sys.exit()
if len(values) != 1 or not re.fullmatch(r"[1-6][0-9]{3}", values[0]):
    sys.exit("共享池参数 qsa_pool_k 无效或重复")
pool = int(values[0])
n = int(sys.argv[2] or model.get("max-running", 1))
if not (2 <= n <= 32 and 1024 <= pool <= min(6144, n*1024) and
        model.get("max-context") == 1048576 and model.get("kv") == "nvfp4"):
    sys.exit("共享池要求 NVFP4、1M 上下文、2 至 32 个槽，且总额度须容得下并符合槽数")
options = [(k.strip(), v.strip()) for k, sep, v in kv if k.strip().startswith("qsa_")]
opts = dict(options)
if len(opts) != len(options):
    sys.exit("共享池配置中有重复的 QSA 选项")
if (any(opts.get(k) != "1" for k in ("qsa_host_elastic", "qsa_index_elastic")) or
    sum(opts.get(k) == "1" for k in ("qsa_index_fp8", "qsa_index_fp16", "qsa_index_q8")) != 1):
    sys.exit("共享池需要启用主机与索引弹性映射，并选择一种索引格式")
if opts.get("qsa_index_q8") == "1" and (
        opts.get("qsa_host_step_k") not in ("4", "8", "16", "32") or
        any(opts.get(k, "0") != "0" for k in ("qsa_store","qsa_pick","qsa_protect","qsa_budget","qsa_budget_fit"))):
    sys.exit("分组 Q8 索引要求独立主机扩页，使用原始选择量")
def flag(key, choices, default=0):
    value = opts.get(key, str(default))
    if not re.fullmatch(r"[0-9]{1,5}", value) or int(value) not in choices:
        sys.exit(f"共享池参数 {key} 超出允许范围")
    return int(value)

turns = flag("qsa_turns", (0, 4, 8, 16, 32, 64))
if flag("qsa_history", (0,1,3,7,15)) and (not turns or cfg["engine"].get("prompt-cache",0)<1 or
        cfg["engine"].get("reproducible") or opts.get("qsa_affinity")!="2" or opts.get("qsa_owner","0")!="0"):
    sys.exit("按对话特征调度需要前缀排队、提示缓存和有限的等待轮数，不能同时启用会话号优先")
if flag("qsa_fork", (0,1,2)) and (cfg["engine"].get("prompt-cache",0)<3 or cfg["engine"].get("reproducible")):
    sys.exit("工具历史分支需要至少三个提示检查点，并关闭可复现模式")
if flag("qsa_rows", range(4)) and (cfg["engine"].get("reproducible") or
        not 2<=cfg["engine"].get("spec",0)<=8 or flag("qsa_spare",(0,1)) or flag("qsa_round_limit",range(17))):
    sys.exit("按请求分配验证行要求投机长度为 2 至 8，并关闭其他验证调度和可复现模式")
if flag("qsa_owner", (0,1,2,3,5,7)) and (not turns or cfg["engine"].get("prompt-cache", 0)<1 or cfg["engine"].get("reproducible")):
    sys.exit("主会话排队策略需要限制等待轮数，启用提示缓存并关闭可复现模式")
if flag("qsa_slice_ms", (0,500,1000,1500,2000,3000,4000)) and (
        not flag("qsa_yield_k", (0,4,8,15,16,30,60,120,240)) or cfg["engine"].get("prompt-cache", 0)<1 or
        cfg["engine"].get("reproducible")):
    sys.exit("时间配额需要启用预填充分块和提示缓存并关闭可复现模式")
if flag("qsa_branch", range(4)) and (cfg["engine"].get("reproducible") or
        cfg["engine"].get("prompt-cache", 0) < 1 or opts.get("qsa_host_step_k") not in ("4","8","16","32")):
    sys.exit("主机 KV 分支需要提示缓存和独立扩页，并关闭可复现模式")
if flag("qsa_place", (0, 1, 2)) and cfg["engine"].get("reproducible"):
    sys.exit("按前缀选择闲置分配要求关闭可复现模式")
if flag("qsa_retain", (0, 1, 2)) and (cfg["engine"].get("prompt-cache") == 0 or cfg["engine"].get("reproducible")):
    sys.exit("检查点保留策略要求开启提示缓存并关闭可复现模式")
if flag("qsa_affinity", range(4)) >= 2 and not turns:
    sys.exit("按前缀安排队列需要设置 qsa_turns 等待上限")
rows = flag("qsa_resident_rows", (0, *range(2, 9)))
reuse = flag("qsa_reuse_rows", (0, *range(2, 9)))
policy = flag("qsa_budget", range(4))
fit = flag("qsa_budget_fit", range(5))
mask = flag("qsa_protect", range(1023))
step = flag("qsa_host_step_k", (0, 4, 8, 16, 32))
if flag("qsa_reuse_audit", (0, 1)) and not reuse:
    sys.exit("临时页计数需要启用 qsa_reuse_rows")
spec = cfg["engine"].get("spec", 0)
resident = model.get("kv-resident", 0)
if not isinstance(spec, int) or not isinstance(resident, int):
    sys.exit("投机窗口和常驻 KV 位置数应为整数")
if ((rows and (reuse or policy or not rows <= spec <= 8)) or
        (reuse and not 2 <= spec <= 8) or
        ((rows or reuse) and resident != (rows or reuse) * 2048 + 512)):
    sys.exit("验证行数与常驻 KV 窗口或投机设置不匹配")
if ((policy or mask) and opts.get("qsa_index_fp8") != "1") or (mask and not step):
    sys.exit("预算补偿和分层保护需要 E4M3 索引，分层保护还需独立扩页")
if ((fit and (not policy or spec > 8 or (not reuse and (fit >= 3 or resident != 20480)))) or
        (reuse and policy and (not fit or (reuse < 5 and fit < 3))) or
        (policy and not reuse and not fit and resident < 40960)):
    sys.exit("选择预算与常驻 KV 窗口不匹配，少于五行时补偿需要 qsa_budget_fit=3 或 4")
limit = flag("qsa_round_limit", (0, *range(8, 17)))
hold = flag("qsa_round_hold", (1, 2, 4, 8), 1)
spare = flag("qsa_spare", (0, 1))
if (limit >= n or (spare and (n <= 16 or limit)) or (hold != 1 and not limit) or
        ((limit or spare) and spec <= 1)):
    sys.exit("当前槽数与所选验证调度方式不兼容")
print(pool * 1024)
PY
}

# Health advertises a per-request limit. Inspect the running systemd instance's
# startup record for the independent aggregate ceiling, including elastic pools.
active_kv_capacity() {
  local instance header fixed shared slots total
  instance="$(systemctl --user show "$UNIT_NAME" --property=InvocationID --value 2>/dev/null)" || return 1
  [[ "$instance" =~ ^[[:xdigit:]]{32}$ ]] || return 1
  header="$(journalctl --user "_SYSTEMD_INVOCATION_ID=$instance" --no-pager --output=cat \
    --grep='^\[server\]\s+kv\s+.*slots=' -n 1 2>/dev/null)" || return 1
  [[ "$instance" == "$(systemctl --user show "$UNIT_NAME" --property=InvocationID --value 2>/dev/null)" ]] || return 1
  fixed='(^|[[:space:]])slots=([1-9][0-9]?)x([1-9][0-9]{0,6})([[:space:]]|$)'
  shared='(^|[[:space:]])slots=([1-9][0-9]?)[[:space:]]+ceiling=([1-9][0-9]{0,8})([[:space:]]|$)'
  if [[ "$header" =~ $fixed ]]; then
    slots=${BASH_REMATCH[2]}
    total=$((slots * BASH_REMATCH[3]))
  elif [[ "$header" =~ $shared ]]; then
    slots=${BASH_REMATCH[2]}
    total=${BASH_REMATCH[3]}
  else
    return 1
  fi
  printf '%s %s\n' "$slots" "$total"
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
