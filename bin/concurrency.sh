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
  ./bin/concurrency.sh 2 1048576     # 2 路 × 1M：16 GB 卡在 1M 下的上限
  ./bin/concurrency.sh 4 262144      # 4 路 × 256K：并发优先
  ./bin/concurrency.sh 4             # 只改并发数，上下文保持不变

选项:
  --running N     同时运行的请求数（1..64，默认 1）
  --ctx TOKENS    单请求最大上下文（2048..1048576）
  --no-restart    只写配置，不重启服务
  --dry-run       只打印将要做的修改
  -h, --help      显示本帮助

说明: max-running 是 vLLM 的 max_num_seqs；0.7.2 起默认 1。
      16 GB 卡每增加一个槽都要在显存里放该槽的 KV 窗口与草稿 KV，
      1M 上下文约 1.97 GiB/槽，所以 1M 最多 2 路；要更多路就降上下文。
      改完会重新加载权重：SSD 约 1 分钟，机械盘约 4–5 分钟。
EOF
}

show_current() {
  local running ctx
  running="$(config_get models.0.max-running)"
  ctx="$(config_get models.0.max-context)"
  section "当前并发设置"
  detail "max-running  $running"
  detail "max-context  $ctx"
  detail "服务地址     $(api_base)/v1"
  if is_healthy; then
    ok "服务运行中"
  else
    warn "服务未运行（配置仍可修改）"
  fi

  section "16 GB 卡实测参考（RTX 5060 Ti，官方 NVFP4 包）"
  printf '  %-12s %-10s %-18s %s\n' "max-context" "max-running" "结果" "说明"
  printf '  %-12s %-10s %-18s %s\n' "1048576" "1" "单请求 150 tok/s" "显存 14.9 GB / 内存 41.7 GB"
  printf '  %-12s %-10s %-18s %s\n' "1048576" "2" "并发 200 tok/s" "显存 14.8 GB / 内存 51 GB"
  printf '  %-12s %-10s %-18s %s\n' "1048576" "4" "启动被拒" "每槽 1.97 GiB，放不下第 3 槽"
  printf '  %-12s %-10s %-18s %s\n' "262144" "4" "并发 221 tok/s" "显存 14.6 GB / 内存 48 GB"
  echo
  detail "长上下文的预填是串行的：同时来两个 170K 请求，第二个 TTFT 会翻倍。"
  detail "解码可以并行；并发数越高，单路 tok/s 越低，聚合吞吐只提升约 1.4–1.7 倍。"
}

running="$(config_get models.0.max-running)"
ctx="$(config_get models.0.max-context)"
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

[[ "$running" =~ ^[0-9]+$ ]] || die "并发数必须是整数：$running"
[[ "$ctx" =~ ^[0-9]+$ ]] || die "上下文必须是整数：$ctx"
(( running >= 1 && running <= 64 )) || die "并发数必须在 1..64：$running"
(( ctx >= 2048 && ctx <= 1048576 )) || die "上下文必须在 2048..1048576：$ctx"

vram_mib="$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -n1 || true)"
if [[ "$vram_mib" =~ ^[0-9]+$ ]] && (( vram_mib <= 17408 )) && (( ctx >= 1048576 )) && (( running > 2 )); then
  die "16 GB 卡在 1M 上下文下最多 2 路（实测每槽 1.97 GiB）；$running 路请用 ./bin/concurrency.sh $running 262144"
fi
if (( running >= 3 && ctx >= 524288 )); then
  warn "3 路以上 + ≥512K 上下文很可能放不下；若启动失败，参考 ./bin/logs.sh 的 slots 报错"
fi
if (( running > 1 && ctx >= 1048576 )); then
  warn "2 路 × 1M 会占约 51 GB 内存，整机只剩约 3 GB 可用；长请求同时到达时注意内存"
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
