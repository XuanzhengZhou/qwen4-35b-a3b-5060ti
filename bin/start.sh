#!/usr/bin/env bash
# 后台启动服务并等待就绪；--fg 前台运行（Ctrl-C 退出）。
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export BASALT_ROOT="$ROOT"
# shellcheck source=bin/common.sh
source "$ROOT/bin/common.sh"

foreground=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --fg|--foreground) foreground=1; shift ;;
    -h|--help) echo "用法: ./bin/start.sh [--fg]"; exit 0 ;;
    *) die "未知选项: $1" ;;
  esac
done

load_env

[[ -x "$VENV/bin/python" ]] || die "venv 不存在，请先运行 ./install.sh"
[[ -x "$RUNTIME/bin/basalt" ]] || die "Basalt 运行时不存在，请先运行 ./install.sh"
[[ -f "$CONFIG" ]] || die "缺少 config.json，请先运行 ./install.sh"
[[ -f "$(config_get models.0.model)" ]] || die "模型文件不存在：$(config_get models.0.model)"

if is_healthy; then
  ok "服务已经在运行：$(api_base)/v1"
  exit 0
fi
if unit_installed; then
  if unit_active; then
    warn "服务由 systemd 管理且正在启动；用 systemctl --user status $UNIT_NAME 查看"
    exit 0
  fi
  warn "检测到已安装 systemd 服务，建议用 systemctl --user start $UNIT_NAME"
fi

listen_port="$(config_get server.port)"
if port_in_use "$listen_port"; then
  die "端口 $listen_port 已被占用：$(ss -ltnp "sport = :$listen_port" 2>/dev/null | tail -n +2 | head -n1)"
fi

mkdir -p "$ROOT/logs" "$ROOT/run"
if ! ulimit -l unlimited 2>/dev/null; then
  warn "无法把 memlock 上限提到 unlimited（当前 $(ulimit -l) KiB）"
  detail "PLE 常驻或 --kv-resident 可能只锁住一部分内存；影响不大，但长上下文会慢一点"
  detail "想彻底解决：用 ./install.sh --service 由 systemd 设置 LimitMEMLOCK=infinity"
fi

# 用运行时自带的启动器：它会把 runtime/ 放进 Python 路径并转交参数，
# 直接 `python -m serve.server` 只在 runtime/ 目录里才找得到模块。
start_cmd=("$RUNTIME/bin/basalt" serve --python "$VENV/bin/python" --config "$CONFIG")
if [[ -f "$ROOT/secrets/api-key" ]]; then
  start_cmd+=(--api-key-file "$ROOT/secrets/api-key")
fi

if (( foreground )); then
  info "前台启动（Ctrl-C 停止）"
  cd "$ROOT"
  exec "${start_cmd[@]}"
fi

info "后台启动"
( cd "$ROOT" && exec "${start_cmd[@]}" ) >>"$LOG_FILE" 2>&1 &
pid=$!
printf '%s\n' "$pid" > "$PID_FILE"

info "PID $pid，等待模型加载并就绪（首次约 25 秒，机械盘更久）..."
if wait_healthy; then
  ok "已就绪：$(api_base)/v1"
  detail "Web UI: $(api_base)/"
  detail "日志:   ./bin/logs.sh -f"
else
  fail "在 ${START_TIMEOUT}s 内没有就绪"
  if pid_alive "$pid"; then
    fail "进程 $pid 仍在，可能加载很慢或卡住；不要直接发 SIGKILL，先看日志与 ./bin/status.sh"
  else
    fail "进程已退出，最后 40 行日志："
  fi
  tail -n 40 "$LOG_FILE" 2>/dev/null || true
  exit 1
fi
