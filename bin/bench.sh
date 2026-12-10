#!/usr/bin/env bash
# 基准测试入口。直接透传参数给 scripts/bench.py。
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export BASALT_ROOT="$ROOT"
# shellcheck source=bin/common.sh
source "$ROOT/bin/common.sh"
load_env

if [[ -x "$VENV/bin/python" ]]; then
  python_bin="$VENV/bin/python"
else
  python_bin="python3"
fi

if ! is_healthy; then
  die "服务没有就绪。先 ./bin/start.sh，或检查 ./bin/status.sh"
fi

args=(--base "$(api_base)")
key=""
if [[ -f "$ROOT/secrets/api-key" ]]; then IFS= read -r key < "$ROOT/secrets/api-key" || true; fi
if [[ -n "$key" ]]; then args+=(--api-key "$key"); fi
exec "$python_bin" "$ROOT/scripts/bench.py" "${args[@]}" "$@"
