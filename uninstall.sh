#!/usr/bin/env bash
# 卸载：默认保留 34 GB 模型权重；--purge 连模型一起删。
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export BASALT_ROOT="$ROOT"
# shellcheck source=bin/common.sh
source "$ROOT/bin/common.sh"

purge=0
assume_yes=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --purge) purge=1; shift ;;
    -y|--yes) assume_yes=1; shift ;;
    -h|--help) echo "用法: ./uninstall.sh [--purge] [-y]"; exit 0 ;;
    *) die "未知选项: $1" ;;
  esac
done

[[ -n "$ROOT" && "$ROOT" != "/" ]] || die "拒绝在 / 下操作"

section "停止服务"
if unit_installed; then
  systemctl --user stop "$UNIT_NAME" 2>/dev/null || true
  systemctl --user disable "$UNIT_NAME" 2>/dev/null || true
  unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
  rm -f "$unit_dir/$UNIT_NAME"
  systemctl --user daemon-reload 2>/dev/null || true
  ok "已移除 systemd 服务"
elif pid="$(server_pid)"; then
  if stop_pid_graceful "$pid"; then ok "进程 $pid 已退出"; else fail "进程 $pid 未能优雅退出"; exit 1; fi
else
  ok "没有运行中的服务"
fi

section "删除文件"
targets=("$RUNTIME" "$VENV" "$ROOT/logs" "$ROOT/run" "$ROOT/results" "$ROOT/.cache" "$ROOT/secrets")
if [[ -f "$ROOT/config.json" ]]; then targets+=("$ROOT/config.json"); fi
if [[ -f "$ROOT/env.sh" ]]; then targets+=("$ROOT/env.sh"); fi

if (( purge )); then
  warn "将删除模型权重（约 34.4 GB）和会话缓存"
  if (( ! assume_yes )); then
    read -r -p "确认删除 ${ROOT}/models 和 cache？输入 yes 继续: " answer
    [[ "$answer" == "yes" ]] || die "已取消"
  fi
  targets+=("$ROOT/models" "$ROOT/cache")
  shopt -s nullglob
  for d in "$ROOT"/cache-* "$ROOT"/*.basalt.sha256; do targets+=("$d"); done
  shopt -u nullglob
fi

for path in "${targets[@]}"; do
  case "$path" in
    "$ROOT"/*) ;;
    *) die "拒绝删除仓库外的路径：$path" ;;
  esac
  if [[ -e "$path" ]]; then
    rm -rf "$path"
    ok "已删除 ${path#"$ROOT"/}"
  fi
done

ok "卸载完成。仓库本身保留在 $ROOT"
