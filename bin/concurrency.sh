#!/usr/bin/env bash
# 查看或修改并发槽位（max-running）与单请求上下文（max-context），改完自动重启。
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export BASALT_ROOT="$ROOT"
# shellcheck source=bin/common.sh
source "$ROOT/bin/common.sh"

usage() {
  cat <<'EOF'
用法: ./bin/concurrency.sh [选项] [并发数] [上下文tokens]

不带参数：显示当前设置与实测参考。
  ./bin/concurrency.sh 2 1048576 --dry-run
  ./bin/concurrency.sh 4 --dry-run  # 检查当前配置能否保持每路 1M

选项:
  --running N     同时运行的请求数（1..64，默认 1）
  --ctx TOKENS    单请求最大上下文（已配置 1048576 的服务保持 1M）
  --no-restart    只写配置，不重启服务
  --dry-run       只打印将要做的修改
  -h, --help      显示本帮助

并发数受引擎版本、KV 格式、常驻窗口与主机内存共同影响。
本命令只调整并发与上下文。切换引擎和验证所有槽的总容量请参照 profiles/pool4/。
EOF
}

show_current() {
  local running ctx positions
  running="$(config_get models.0.max-running)"
  ctx="$(config_get models.0.max-context)"
  section "当前并发设置"
  detail "max-running  $running"
  detail "max-context  $ctx"
  positions="$(configured_shared_positions "$running")" || die "请检查共享池设置"
  if (( positions > 0 )); then
    detail "共享 KV       $positions 个位置，可容纳 $((positions / 1048576)) 条同时满长的请求"
  fi
  detail "服务地址     $(api_base)/v1"
  if is_healthy; then
    ok "服务运行中"
  else
    warn "服务未运行（配置仍可修改）"
  fi

  section "16 GB 卡历史数据（RTX 5060 Ti，官方包，Basalt 0.7.2，INT8 KV）"
  printf '  %-12s %-10s %-18s %s\n' "max-context" "max-running" "结果" "说明"
  printf '  %-12s %-10s %-18s %s\n' "1048576" "1" "单请求 150 tok/s" "显存 14.9 GB / 内存 41.7 GB"
  printf '  %-12s %-10s %-18s %s\n' "1048576" "2" "并发 200 tok/s" "显存 14.8 GB / 内存 51 GB"
  printf '  %-12s %-10s %-18s %s\n' "1048576" "4" "启动被拒" "每槽 1.97 GiB，放不下第 3 槽"
  echo
  detail "长上下文的预填是串行的：同时来两个 170K 请求，第二个 TTFT 会翻倍。"
  detail "本机 NVFP4 KV、20480 常驻、FP16 QSA 索引配置已运行 4 路 × 1M。"
  detail "更高并发需要专用引擎和全槽满长验证。共享 KV 池的总容量可能远低于标称值之和。"
}

running="$(config_get models.0.max-running)"
ctx="$(config_get models.0.max-context)"
current_running="$running"
current_ctx="$ctx"
restart=1
dry_run=0
have_running=0
have_ctx=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --running) running="${2:?}"; have_running=1; shift 2 ;;
    --ctx) ctx="${2:?}"; have_ctx=1; shift 2 ;;
    --no-restart) restart=0; shift ;;
    --dry-run) dry_run=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -[0-9]*) die "未知选项: $1（用 --help 查看帮助）" ;;
    *)
      if (( have_running == 0 )); then
        running="$1"; have_running=1
      elif (( have_ctx == 0 )); then
        ctx="$1"; have_ctx=1
      else
        die "多余的参数: $1（用 --help 查看帮助）"
      fi
      shift
      ;;
  esac
done

if (( have_running == 0 && have_ctx == 0 )); then
  show_current
  exit 0
fi

[[ "$running" =~ ^[0-9]{1,2}$ ]] || die "并发数应为 1 到 64 的整数"
[[ "$ctx" =~ ^[0-9]{1,7}$ ]] || die "上下文应为 2048 到 1048576 的整数"
running=$((10#$running))
ctx=$((10#$ctx))
(( running >= 1 && running <= 64 )) || die "并发数必须在 1..64：$running"
(( ctx >= 2048 && ctx <= 1048576 )) || die "上下文必须在 2048..1048576：$ctx"
if [[ "$current_ctx" == 1048576 && "$ctx" != 1048576 ]]; then
  die "当前服务要求每路 1048576 个上下文位置。请保持上下文，只调整并发数。"
fi

positions="$(configured_shared_positions "$running")" || die "请检查共享池设置"
vram_mib="$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -n1 || true)"
if (( positions > 0 )); then
  detail "配置的共享 KV 总额度为 $positions 个位置。最多 $((positions / 1048576)) 条请求同时满长。"
  warn "调整槽数会改变显存和锁页内存需求，请用匹配的引擎复测长短混合负载。"
elif [[ "$vram_mib" =~ ^[0-9]+$ ]] && (( vram_mib <= 17408 && ctx == 1048576 && running > 2 )); then
  # Preserve the legacy INT8 guard. Only the NVFP4 streaming profile has
  # evidence for four slots. A larger, prevalidated profile may be reduced.
  cap=2
  kv="$(config_get models.0.kv 2>/dev/null || true)"
  resident="$(config_get models.0.kv-resident 2>/dev/null || true)"
  exp="$(config_get engine.exp 2>/dev/null || true)"
  if (( vram_mib >= 15360 )) && [[ "$kv" == nvfp4 && "$resident" == 20480 && ",$exp," == *,qsa_index_fp16=1,* ]]; then
    cap=4
    if [[ "$current_ctx" == 1048576 && "$current_running" =~ ^[0-9]{1,2}$ ]] && (( 10#$current_running > cap )); then
      cap=$((10#$current_running))
    fi
  fi
  if (( running > cap )); then
    die "当前 16 GB 配置未验证 $running 路 × 1M。请保持 1048576 上下文，先在隔离环境检查引擎和满长容量。"
  fi
fi
if (( positions == 0 && running > 1 && ctx == 1048576 )); then
  warn "请核对启动日志中的总 KV 容量和可用内存，并验证所有槽同时达到 1M。"
fi

section "应用设置"
detail "max-running  $running"
detail "max-context  $ctx"

if (( dry_run )); then
  ok "dry-run：未修改任何文件"
  exit 0
fi

python3 - "$CONFIG" "$running" "$ctx" <<'PY'
import json
import sys

path, running, ctx = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
with open(path, encoding="utf-8") as fh:
    cfg = json.load(fh)
model = cfg["models"][0]
model["max-running"] = running
model["max-context"] = ctx
with open(path, "w", encoding="utf-8") as fh:
    json.dump(cfg, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
PY
chmod 600 "$CONFIG"
ok "config.json 已更新"

if (( restart == 0 )); then
  info "按 --no-restart 保留当前进程；下次启动生效"
  exit 0
fi

if unit_active; then
  info "重启 $UNIT_NAME（重新加载权重，机械盘约 4–5 分钟）"
  systemctl --user restart "$UNIT_NAME"
elif unit_installed; then
  ok "服务当前未运行；配置已保存，用 ./bin/start.sh 或 systemctl --user start $UNIT_NAME 启动"
  exit 0
elif pid_is_ours; then
  info "重启手动启动的服务（重新加载权重，机械盘约 4–5 分钟）"
  "$ROOT/bin/stop.sh"
  "$ROOT/bin/start.sh"
  exit $?
else
  ok "服务未运行；配置已保存，用 ./bin/start.sh 启动"
  exit 0
fi

if wait_healthy; then
  ok "已就绪：$(api_base)/v1"
  detail "槽位 $(config_get models.0.max-running) × 上下文 $(config_get models.0.max-context)"
  curl --noproxy '*' -fsS --max-time 3 "$(api_base)/v1/status" 2>/dev/null \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); print("    concurrency:", d.get("concurrency"))' 2>/dev/null || true
else
  fail "服务未在 ${START_TIMEOUT}s 内就绪"
  detail "查看：./bin/logs.sh 或 journalctl --user -u $UNIT_NAME -n 80"
  detail "若是 slots 报错，说明这个 并发×上下文 组合放不下，换小一档再试"
  exit 1
fi
