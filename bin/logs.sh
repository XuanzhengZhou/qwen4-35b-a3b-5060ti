#!/usr/bin/env bash
# 查看日志：默认最后 120 行，-f 实时跟随。
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export BASALT_ROOT="$ROOT"
# shellcheck source=bin/common.sh
source "$ROOT/bin/common.sh"

follow=0
lines=120
while [[ $# -gt 0 ]]; do
  case "$1" in
    -f|--follow) follow=1; shift ;;
    -n|--lines) lines="${2:?}"; shift 2 ;;
    -h|--help) echo "用法: ./bin/logs.sh [-f] [-n 行数]"; exit 0 ;;
    *) die "未知选项: $1" ;;
  esac
done

if unit_installed; then
  args=(--user -u "$UNIT_NAME" -n "$lines" --no-pager)
  if (( follow )); then args+=(-f); fi
  exec journalctl "${args[@]}" -o cat
fi

[[ -f "$LOG_FILE" ]] || die "还没有日志：$LOG_FILE（服务启动后生成）"
args=(-n "$lines")
if (( follow )); then args+=(-f); fi
exec tail "${args[@]}" "$LOG_FILE"
