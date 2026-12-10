#!/usr/bin/env bash
# 优雅停止服务。只发 SIGTERM 并等待；绝不补 SIGKILL。
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export BASALT_ROOT="$ROOT"
# shellcheck source=bin/common.sh
source "$ROOT/bin/common.sh"

load_env

if unit_active; then
  info "通过 systemd 停止 $UNIT_NAME（最多等待 ${STOP_TIMEOUT}s）"
  if systemctl --user stop "$UNIT_NAME"; then
    ok "服务已停止"
    exit 0
  fi
  fail "systemctl stop 失败；服务可能仍持有显存，请用 ./bin/status.sh 查看"
  exit 1
fi

if ! pid="$(server_pid)"; then
  ok "服务未在运行"
  rm -f "$PID_FILE"
  exit 0
fi

info "向 PID $pid 发送 SIGTERM，最多等待 ${STOP_TIMEOUT}s"
detail "释放 30+ GiB 显存和内存需要时间，这是正常的"

if stop_pid_graceful "$pid"; then
  rm -f "$PID_FILE"
  ok "已优雅退出"
  exit 0
fi

fail "没有强制结束进程。请按以下顺序处理："
detail "1) ./bin/status.sh 看进程状态与显存是否已释放"
detail "2) journalctl -k -b | grep -E 'Xid|NVRM' 看驱动是否报错"
detail "3) 若 STAT 是 D（不可中断），继续等待或重启机器；再发 SIGKILL 会加重驱动损坏"
detail "4) 详见 docs/troubleshooting.md#停止服务时卡住"
exit 1
