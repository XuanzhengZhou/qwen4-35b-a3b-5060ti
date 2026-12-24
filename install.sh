#!/usr/bin/env bash
#
# 一键安装 Qwen4-35B-A3B on RTX 5060 Ti 16GB。
# 可重复执行：已完成的步骤会跳过，模型下载支持断点续传。
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export BASALT_ROOT="$ROOT"
# shellcheck source=bin/common.sh
source "$ROOT/bin/common.sh"

PINNED_VERSION="0.11.0"
BASALT_VERSION="$PINNED_VERSION"
BASALT_SHA256="393250d0c20e77e64867fb1edc11b9703d5d31d4ea129343b500070515854fdc"
MODEL_REPO="jesdga/Qwen4-35B-A3B-Basalt"
MODEL_FILE="Qwen4-35B-A3B-NVFP4.basalt"
MODEL_SIZE="34384266513"
MODEL_SHA256="09bc931b1a7b8e2544fcc2b9d8c567f72e778fd4b4cbad0d7c21f7a74e3d07c0"

source_name="hf"
profile="auto"
alias_name="qwen4-35b-a3b"
host="127.0.0.1"
port="8091"
gpu="0"
api_key=""
hf_mirror=""
pip_index=""
model_path=""
runtime_archive=""
do_service=0
check_only=0
skip_runtime=0
skip_model=0
skip_deps=0
verify=1
force=0

usage() {
  cat <<'EOF'
用法: ./install.sh [选项]
本脚本安装官方发行包。120 行宽投机与共享池的构建步骤见 profiles/pool4/README.md。

安装流程：
  1. 检查显卡、驱动、glibc、Python、内存与磁盘
  2. 下载 Basalt v0.11.0 运行时（约 111 MB）
  3. 创建 Python venv 并安装依赖；缺 CUDA 13 库时自动装进 venv（免 root）
  4. 下载 Qwen4-35B-A3B NVFP4 权重（约 34.4 GB，断点续传）
  5. 按内存档位生成 config.json 与 env.sh

选项：
  --profile MODE       lite | standard | full | auto（默认 auto，按内存选择）
                         32 GB 内存 → lite，44–59 GB → standard，60 GB+ → full
  --source SRC         hf | modelscope | none（默认 hf；国内建议 modelscope）
  --hf-mirror URL      使用 Hugging Face 镜像，例如 https://hf-mirror.com
  --model-path PATH    复用已有的 .basalt 权重（软链，不再下载）
  --runtime-archive F  使用本地的 Basalt linux-x64 压缩包
  --basalt-version V   指定 Basalt 版本（默认 0.11.0；非默认版本不校验 SHA-256）
  --alias NAME         API 里的模型名（默认 qwen4-35b-a3b）
  --host HOST          监听地址（默认 127.0.0.1；局域网用 0.0.0.0 并设 --api-key）
  --port PORT          监听端口（默认 8091）
  --gpu N              使用第 N 张显卡（默认 0）
  --api-key KEY        给 API 加 Bearer 鉴权
  --service            安装并启用 systemd 用户服务（开机自启）
  --check              只体检并打印安装计划，不改动任何文件
  --skip-runtime       跳过运行时下载
  --skip-model         跳过模型下载
  --skip-deps          跳过 pip 依赖安装
  --no-verify          跳过 SHA-256 校验（更快，但失去完整性保护）
  --pip-index URL      pip 镜像，例如 https://pypi.tuna.tsinghua.edu.cn/simple
  --force              磁盘/内存不足等警告不阻止安装
  -h, --help           显示本帮助

示例：
  ./install.sh                              # 自动选档，装好等我启动
  ./install.sh --service                    # 装好并开机自启
  ./install.sh --source modelscope --profile full
  ./install.sh --model-path /data/models/Qwen4-35B-A3B-NVFP4.basalt

卸载：./uninstall.sh --purge
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile) profile="${2:?}"; shift 2 ;;
    --source) source_name="${2:?}"; shift 2 ;;
    --hf-mirror) hf_mirror="${2:?}"; shift 2 ;;
    --model-path) model_path="${2:?}"; shift 2 ;;
    --runtime-archive) runtime_archive="${2:?}"; shift 2 ;;
    --basalt-version)
      BASALT_VERSION="${2:?}"
      if [[ "$BASALT_VERSION" != "$PINNED_VERSION" ]]; then BASALT_SHA256=""; fi
      shift 2 ;;
    --alias) alias_name="${2:?}"; shift 2 ;;
    --host) host="${2:?}"; shift 2 ;;
    --port) port="${2:?}"; shift 2 ;;
    --gpu) gpu="${2:?}"; shift 2 ;;
    --api-key) api_key="${2:?}"; shift 2 ;;
    --pip-index) pip_index="${2:?}"; shift 2 ;;
    --service) do_service=1; shift ;;
    --check) check_only=1; shift ;;
    --skip-runtime) skip_runtime=1; shift ;;
    --skip-model) skip_model=1; shift ;;
    --skip-deps) skip_deps=1; shift ;;
    --no-verify) verify=0; shift ;;
    --force) force=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "未知选项: $1（用 --help 查看帮助）" ;;
  esac
done

# 复用已有权重时，用目标文件名作为模型名，缓存目录也随之区分，
# 避免不同权重包共用同一份会话 KV。
if [[ -n "$model_path" ]]; then
  MODEL_FILE="$(basename "$model_path")"
fi

case "$source_name" in hf|modelscope|none) ;; *) die "--source 只能是 hf、modelscope 或 none" ;; esac
case "$profile" in auto|lite|standard|full) ;; *) die "--profile 只能是 auto、lite、standard 或 full" ;; esac
[[ "$port" =~ ^[0-9]+$ ]] || die "--port 必须是数字"

# ---- 预检 -----------------------------------------------------------------

glibc_version() {
  ldd --version 2>/dev/null | head -n1 | awk '{print $NF}'
}

# 设置全局 ram_gb 与 profile（auto 按内存选择）。
# 注意不要用 $(resolve_profile) 调用：命令替换在子 shell 里跑，赋值会丢。
resolve_profile() {
  ram_gb=$(( $(mem_total_mib) / 1024 ))
  if [[ "$profile" == auto ]]; then
    if (( ram_gb >= 60 )); then profile="full"
    elif (( ram_gb >= 44 )); then profile="standard"
    else profile="lite"
    fi
  fi
  [[ -f "$ROOT/config/$profile.json" ]] || die "缺少配置档 config/$profile.json"
}

preflight() {
  section "环境预检"

  [[ "$(uname -s)" == Linux ]] || die "本脚本只支持 Linux。Windows 请参考 Basalt 官方发行包。"
  [[ "$(uname -m)" == x86_64 ]] || die "当前架构 $(uname -m) 不受支持；需要 x86_64（DGX Spark 请用 arm64 包）。"

  local glibc
  glibc="$(glibc_version)"
  [[ -n "$glibc" ]] || die "无法读取 glibc 版本"
  version_ge "$glibc" 2.38 || die "glibc $glibc 太旧，需要 ≥ 2.38（Ubuntu 24.04+）。22.04 请用容器或自行编译。"
  ok "glibc $glibc"

  local libstdc
  libstdc="$(ldconfig -p 2>/dev/null | awk '/libstdc\+\+\.so\.6 .*x86-64/ {print $NF; exit}')"
  [[ -n "$libstdc" ]] || die "找不到 libstdc++.so.6"
  if ! grep -aq 'GLIBCXX_3.4.32' "$libstdc"; then
    die "libstdc++ 缺少 GLIBCXX_3.4.32（需要 GCC 13+ 的运行时）：$libstdc"
  fi
  ok "libstdc++ 含 GLIBCXX_3.4.32"

  have nvidia-smi || die "未找到 nvidia-smi，请先安装 NVIDIA 驱动（R580+）"
  local line name vram driver cap
  line="$(gpu_summary)" || die "nvidia-smi 无法读取显卡"
  IFS=',' read -r name vram _ driver cap <<< "$line"
  name="$(printf '%s' "$name" | sed 's/^ *//; s/ *$//')"
  vram="$(printf '%s' "$vram" | tr -d ' ')"
  driver="$(printf '%s' "$driver" | tr -d ' ')"
  cap="$(printf '%s' "$cap" | tr -d ' ')"

  ok "GPU: $name（$(( (vram + 512) / 1024 )) GB 显存，驱动 $driver，compute $cap）"
  version_ge "$driver" 580.95.05 || die "驱动 $driver 太旧，需要 ≥ 580.95.05（R580）"
  if [[ "$cap" =~ ^12\. ]]; then
    :
  elif [[ -z "$cap" || "$cap" == "[N/A]" ]]; then
    warn "驱动没有报告 compute capability，无法确认是 Blackwell（sm_120）"
  else
    die "需要 Blackwell（compute 12.x，RTX 50 系）。当前是 $cap，Basalt 不支持。"
  fi
  (( vram >= 15000 )) || die "显存 ${vram} MiB 不足；本项目针对 16 GB 的 RTX 5060 Ti。"

  have python3 || die "未找到 python3"
  python3 - <<'PY' || die "Python 版本或 venv 支持不满足要求（需要 3.12 至 3.14，Ubuntu: apt install python3.12-venv）"
import ensurepip, sys, venv  # noqa: F401
if not (3, 12) <= sys.version_info < (3, 15):
    sys.exit(f"Python {sys.version_info.major}.{sys.version_info.minor} 不在支持范围 3.12 至 3.14")
PY
  ok "Python $(python3 -c 'import sys; print(".".join(map(str, sys.version_info[:3])))')"

  have curl || die "未找到 curl"
  have tar || die "未找到 tar"
  have sha256sum || die "未找到 sha256sum"

  local free_gb need_gb
  resolve_profile
  free_gb=$(( $(df -Pk "$ROOT" | awk 'NR==2 {print $4}') / 1024 / 1024 ))
  need_gb=55
  if [[ -f "$MODELS/$MODEL_FILE" ]]; then need_gb=8; fi
  ok "内存 ${ram_gb} GB → 配置档 ${profile}"
  ok "磁盘可用 ${free_gb} GB（本次需要约 ${need_gb} GB）"
  if (( free_gb < need_gb )); then
    if (( force )); then warn "磁盘可能不足，--force 继续"; else die "磁盘不足：至少需要 ${need_gb} GB 空闲"; fi
  fi

  if [[ "$profile" == full ]] && (( ram_gb < 60 )); then
    warn "full 档（1M 上下文 + PLE 常驻）实测约需 50 GB 内存，当前只有 ${ram_gb} GB"
    (( force )) || die "内存不足。换 --profile standard 或加 --force 自负风险"
  fi
  if [[ "$profile" == standard ]] && (( ram_gb < 44 )); then
    warn "standard 档建议 ≥ 44 GB 内存，当前 ${ram_gb} GB；更稳的是 --profile lite"
  fi

  if (( do_service )) && ! systemd_user_ok; then
    die "当前环境没有 systemd 用户会话，去掉 --service 用 ./bin/start.sh 启动"
  fi
}

print_plan() {
  local ple ctx profile_config="$ROOT/config/$profile.json"
  ple="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["engine"]["ple-io"])' "$profile_config" 2>/dev/null || echo ram)"
  ctx="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["models"][0]["max-context"])' "$profile_config" 2>/dev/null || echo '?')"
  section "安装计划"
  detail "仓库目录   $ROOT"
  detail "运行时     Basalt v$BASALT_VERSION → runtime/"
  detail "模型       $MODEL_REPO → $MODEL_FILE（$(human_bytes "$MODEL_SIZE")）"
  detail "配置档     $profile（PLE ${ple}，上下文 ${ctx}，API http://${host}:${port}/v1）"
  detail "启动方式   $([[ $do_service -eq 1 ]] && echo 'systemd 用户服务（开机自启）' || echo './bin/start.sh 后台启动')"
  if [[ "$host" != "127.0.0.1" && -z "$api_key" ]]; then
    warn "监听 $host 但没有设置 --api-key，同网段的人都能调用"
  fi
}

# ---- 下载与校验 -----------------------------------------------------------

# huggingface_hub 1.x 用 httpx，某些发行版的 NO_PROXY 含 "[::1]" 会让它把
# 方括号当成端口分隔符，报 Invalid port: ':1]'。去掉括号即可。
sanitize_no_proxy() {
  local value="${NO_PROXY:-${no_proxy:-}}"
  [[ -n "$value" ]] || return 0
  if [[ "$value" == *"["* ]]; then
    value="${value//\[/}"; value="${value//\]/}"
    export NO_PROXY="$value" no_proxy="$value"
  fi
}

download() {
  local url="$1" out="$2"
  info "下载 $url"
  if curl -fL --retry 5 --retry-delay 2 --connect-timeout 20 -C - -o "$out" "$url"; then
    return 0
  fi
  warn "断点续传失败，删除半成品后重试一次"
  rm -f "$out"
  curl -fL --retry 5 --retry-delay 2 --connect-timeout 20 -o "$out" "$url"
}

verify_sha256() {
  local file="$1" expected="$2" label="$3" got
  (( verify )) || { warn "已跳过 $label 的 SHA-256 校验"; return 0; }
  info "校验 $label 的 SHA-256（大文件需要一点时间）"
  got="$(sha256sum "$file" | awk '{print $1}')"
  [[ "$got" == "$expected" ]] || die "$label 校验失败：期望 $expected，实际 $got"
  ok "$label SHA-256 一致"
}

install_runtime() {
  section "安装 Basalt 运行时"
  if (( skip_runtime )); then warn "按要求跳过运行时安装"; return 0; fi
  if [[ -x "$RUNTIME/bin/basalt" ]]; then
    local current
    current="$("$RUNTIME/bin/basalt" --version 2>/dev/null || true)"
    if [[ "${current%% *}" == "v$BASALT_VERSION" ]]; then
      ok "已安装 $current"
      return 0
    fi
    warn "现有 ${current:-未知版本}，将替换为 v$BASALT_VERSION"
  fi

  local archive
  if [[ -n "$runtime_archive" ]]; then
    [[ -f "$runtime_archive" ]] || die "找不到 --runtime-archive 指定的文件：$runtime_archive"
    archive="$runtime_archive"
  else
    archive="$ROOT/.cache/basalt-v${BASALT_VERSION}-linux-x64.tar.gz"
    if [[ ! -s "$archive" ]]; then
      download "https://github.com/jesdga95/basalt/releases/download/v${BASALT_VERSION}/basalt-v${BASALT_VERSION}-linux-x64.tar.gz" "$archive"
    else
      info "复用已下载的压缩包 $archive"
    fi
  fi
  if [[ -n "$BASALT_SHA256" ]]; then
    verify_sha256 "$archive" "$BASALT_SHA256" "Basalt 压缩包"
  else
    warn "未固定 v$BASALT_VERSION 的 SHA-256，跳过校验"
  fi

  [[ "$ROOT" != "/" ]] || die "拒绝在 / 下操作"
  rm -rf "$ROOT/runtime.new"
  mkdir -p "$ROOT/runtime.new"
  tar -xzf "$archive" -C "$ROOT/runtime.new" --strip-components=1
  [[ -x "$ROOT/runtime.new/bin/basalt" ]] || die "压缩包结构异常：找不到 bin/basalt"
  rm -rf "$ROOT/runtime"
  mv "$ROOT/runtime.new" "$RUNTIME"
  ok "Basalt $("$RUNTIME/bin/basalt" --version) → $RUNTIME"
}

install_deps() {
  section "安装 Python 依赖"
  if (( skip_deps )); then warn "按要求跳过依赖安装"; return 0; fi
  [[ -x "$RUNTIME/bin/basalt" ]] || die "运行时尚未安装，无法读取依赖清单"

  if [[ ! -x "$VENV/bin/python" ]]; then
    info "创建 venv：$VENV"
    python3 -m venv "$VENV" || die "创建 venv 失败；Ubuntu 请先 apt install python3.12-venv"
  fi
  local pip_args=(--disable-pip-version-check)
  if [[ -n "$pip_index" ]]; then pip_args+=(--index-url "$pip_index"); fi

  "$VENV/bin/python" -m pip install "${pip_args[@]}" --upgrade pip >/dev/null
  info "安装 Basalt 服务端依赖"
  if [[ -f "$RUNTIME/pyproject.toml" ]]; then
    local deps
    deps="$("$VENV/bin/python" - "$RUNTIME/pyproject.toml" <<'PYDEPS'
import sys, tomllib
with open(sys.argv[1], "rb") as stream:
    print(*tomllib.load(stream)["project"]["dependencies"], sep="\n")
PYDEPS
)" || die "无法读取 Basalt 依赖"
    [[ -n "$deps" ]] || die "Basalt 依赖清单为空"
    "$VENV/bin/python" -m pip install "${pip_args[@]}" -r /dev/stdin <<< "$deps"
  else
    "$VENV/bin/python" -m pip install "${pip_args[@]}" -r "$RUNTIME/requirements.txt"
  fi

  case "$source_name" in
    hf) info "安装 Hugging Face 下载器"; "$VENV/bin/python" -m pip install "${pip_args[@]}" 'huggingface_hub>=0.34,<2' ;;
    modelscope) info "安装 ModelScope 下载器"; "$VENV/bin/python" -m pip install "${pip_args[@]}" 'modelscope>=1.20' ;;
    none) ;;
  esac
  ok "Python 依赖就绪"
}

# 返回需要追加到 LD_LIBRARY_PATH 的目录（可能为空）
ensure_cuda_libs() {
  local dirs=() d
  if ldconfig -p 2>/dev/null | grep -q 'libcublas\.so\.13'; then
    return 0
  fi
  for d in /usr/local/cuda/lib64 /usr/local/cuda/targets/x86_64-linux/lib /usr/local/cuda-13*/lib64; do
    if [[ -e "$d/libcublas.so.13" ]]; then dirs+=("$d"); fi
  done
  if (( ${#dirs[@]} > 0 )); then
    printf '%s\n' "${dirs[0]}"
    return 0
  fi

  warn "系统里没有 CUDA 13 运行库（libcublas.so.13），改安装到 venv（不需要 root）"
  [[ -x "$VENV/bin/python" ]] || die "venv 尚未创建"
  local pip_args=(--disable-pip-version-check)
  if [[ -n "$pip_index" ]]; then pip_args+=(--index-url "$pip_index"); fi
  "$VENV/bin/python" -m pip install "${pip_args[@]}" 'nvidia-cuda-runtime>=13,<14' 'nvidia-cublas>=13,<14' \
    || die "CUDA 13 运行库安装失败；也可以安装系统 CUDA Toolkit 13"

  local found
  found="$(find "$VENV" -type f -name 'libcublas.so.13*' -printf '%h\n' 2>/dev/null | sort -u | paste -sd: -)"
  [[ -n "$found" ]] || die "pip 安装成功但找不到 libcublas.so.13"
  printf '%s\n' "$found"
}

install_model() {
  section "下载模型权重"
  mkdir -p "$MODELS"
  local dest="$MODELS/$MODEL_FILE"

  if [[ -n "$model_path" ]]; then
    [[ -f "$model_path" ]] || die "--model-path 指向的文件不存在：$model_path"
    if [[ ! -e "$dest" ]]; then
      ln -s "$(cd "$(dirname "$model_path")" && pwd)/$(basename "$model_path")" "$dest"
      ok "已软链 $dest → $model_path"
    else
      ok "模型已存在：$dest"
    fi
    return 0
  fi

  if (( skip_model )); then
    if [[ -f "$dest" ]]; then
      ok "复用已有模型：$dest（$(human_bytes "$(stat -Lc%s "$dest")")）"
    else
      warn "按要求跳过模型下载（配置会指向 $dest，需要你自行放置权重）"
    fi
    return 0
  fi

  if [[ -f "$dest" ]]; then
    local size
    size="$(stat -Lc%s "$dest")"
    if [[ "$size" == "$MODEL_SIZE" ]]; then
      ok "模型已存在且大小一致（$(human_bytes "$size")）"
      if [[ -f "$dest.sha256" && "$(cat "$dest.sha256")" == "$MODEL_SHA256" ]]; then
        ok "SHA-256 已校验过，跳过"
      else
        verify_sha256 "$dest" "$MODEL_SHA256" "模型"
        printf '%s\n' "$MODEL_SHA256" > "$dest.sha256"
      fi
      return 0
    fi
    warn "已有文件大小 $size，期望 $MODEL_SIZE，继续断点续传"
  fi

  case "$source_name" in
    hf)
      if [[ -n "$hf_mirror" ]]; then export HF_ENDPOINT="$hf_mirror"; fi
      if [[ -x "$VENV/bin/hf" ]]; then
        "$VENV/bin/hf" download "$MODEL_REPO" "$MODEL_FILE" --local-dir "$MODELS"
      else
        "$VENV/bin/huggingface-cli" download "$MODEL_REPO" "$MODEL_FILE" --local-dir "$MODELS"
      fi
      ;;
    modelscope)
      "$VENV/bin/modelscope" download "$MODEL_REPO" "$MODEL_FILE" --local-dir "$MODELS"
      ;;
    none)
      warn "跳过模型下载（--source none）"; return 0 ;;
  esac

  [[ -f "$dest" ]] || die "下载结束但找不到 $dest"
  local size
  size="$(stat -Lc%s "$dest")"
  [[ "$size" == "$MODEL_SIZE" ]] || die "模型大小不符：$size != $MODEL_SIZE"
  verify_sha256 "$dest" "$MODEL_SHA256" "模型"
  printf '%s\n' "$MODEL_SHA256" > "$dest.sha256"
  ok "模型就绪：$dest（$(human_bytes "$size")）"
}

# ---- 配置与服务 -----------------------------------------------------------

write_config() {
  section "生成配置"
  [[ -f "$ROOT/config/$profile.json" ]] || die "缺少配置档：config/$profile.json"
  mkdir -p "$ROOT/cache"
  python3 - "$ROOT/config/$profile.json" "$ROOT/config.json" "$ROOT" "$MODEL_FILE" \
    "$alias_name" "$host" "$port" "$gpu" <<'PY'
import json
import os
import sys

src, dst, root, model_file, alias, host, port, gpu = sys.argv[1:9]
with open(src, encoding="utf-8") as fh:
    cfg = json.load(fh)
cfg["server"]["host"] = host
cfg["server"]["port"] = int(port)
# api-key 只能走命令行 / --api-key-file，不能写进配置文件（Basalt 会拒绝启动）。
model = cfg["models"][0]
model["alias"] = alias
model["gpu"] = str(gpu)
model["model"] = os.path.join(root, "models", model_file)
model["conversation-cache-dir"] = os.path.join(root, "cache", model_file.rsplit(".", 1)[0])
with open(dst, "w", encoding="utf-8") as fh:
    json.dump(cfg, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
PY
  chmod 600 "$ROOT/config.json"
  ok "config.json（$(config_get engine.ple-io)，max-context=$(config_get models.0.max-context)）"
}

write_env() {
  local extra_libs="$1"
  {
    echo "# 由 install.sh 生成；本文件不入库。"
    echo "# systemd EnvironmentFile 兼容：每行 VAR=value，不要加 export。"
    echo "BASALT_ROOT=$ROOT"
    if [[ -n "$extra_libs" ]]; then
      echo "LD_LIBRARY_PATH=$extra_libs"
    fi
  } > "$ROOT/env.sh"
  chmod 600 "$ROOT/env.sh"
  ok "env.sh"
}

write_api_key() {
  local dir="$ROOT/secrets" file="$ROOT/secrets/api-key"
  if [[ -n "$api_key" ]]; then
    mkdir -p "$dir"
    chmod 700 "$dir"
    printf '%s\n' "$api_key" > "$file"
    chmod 600 "$file"
    ok "API Key 已写入 secrets/api-key（权限 600）"
  elif [[ -f "$file" ]]; then
    info "沿用已有的 secrets/api-key"
  fi
}

render_service() {
  local template="$ROOT/systemd/qwen4-5060ti.service.in"
  local out="$1" key_file="${2:-}"
  [[ -f "$template" ]] || die "缺少 systemd 模板 $template"
  python3 - "$template" "$out" "$ROOT" "$key_file" <<'PY'
import sys

template, out, root, key_file = sys.argv[1:5]
with open(template, encoding="utf-8") as fh:
    text = fh.read()
text = text.replace("@ROOT@", root)
text = text.replace("@API_KEY_ARG@", (" --api-key-file " + key_file) if key_file else "")
with open(out, "w", encoding="utf-8") as fh:
    fh.write(text)
PY
}

install_service() {
  section "安装 systemd 用户服务"
  systemd_user_ok || die "没有可用的 systemd 用户会话"
  local unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
  local key_file=""
  mkdir -p "$unit_dir"
  if [[ -f "$ROOT/secrets/api-key" ]]; then key_file="$ROOT/secrets/api-key"; fi
  render_service "$unit_dir/$UNIT_NAME" "$key_file"
  systemctl --user daemon-reload
  systemctl --user enable "$UNIT_NAME" >/dev/null
  if unit_active; then
    info "服务已在运行，重启以加载新配置"
    systemctl --user restart "$UNIT_NAME"
  else
    systemctl --user start "$UNIT_NAME"
  fi
  info "等待模型加载（首次约 25 秒，机械盘更久）"
  if wait_healthy; then
    ok "服务已就绪：$(api_base)/v1"
  else
    fail "服务在 ${START_TIMEOUT}s 内未就绪，查看：journalctl --user -u $UNIT_NAME -n 80"
    exit 1
  fi
  if loginctl enable-linger "$USER" 2>/dev/null; then
    ok "已启用 linger：未登录也会随开机启动"
  else
    warn "未能启用 linger；服务只在登录后启动（可手动 sudo loginctl enable-linger $USER）"
  fi
}

summary() {
  section "安装完成"
  detail "运行时   $("$RUNTIME/bin/basalt" --version 2>/dev/null || echo '未安装')  ($RUNTIME)"
  detail "模型     $MODELS/$MODEL_FILE"
  detail "配置     $ROOT/config.json（$profile 档）"
  detail "API      $(api_base)/v1"
  if [[ -f "$ROOT/secrets/api-key" ]]; then
    detail "鉴权     开启（secrets/api-key，Bearer / x-api-key）"
  else
    detail "鉴权     关闭（默认仅本机可访问）"
  fi
  echo
  if (( do_service )); then
    echo "服务已在后台运行。常用命令："
    echo "  ./bin/status.sh"
    echo "  ./bin/logs.sh -f"
    echo "  ./bin/stop.sh"
  else
    echo "下一步："
    echo "  ./bin/start.sh      # 后台启动并等待就绪"
    echo "  ./bin/status.sh     # 查看状态"
    echo "  ./bin/bench.sh      # 跑基准测试"
    echo "  ./install.sh --service   # 改成开机自启"
  fi
  echo
  echo "客户端接入：base_url = $(api_base)/v1 ，model = $alias_name"
}

# ---- 主流程 ---------------------------------------------------------------

trap 'fail "安装失败。修复后可直接重跑本脚本，已完成的步骤会跳过。"' ERR

sanitize_no_proxy
preflight
print_plan

if (( check_only )); then
  section "体检通过"
  echo "这是 --check 模式，没有改动任何文件。"
  if (( do_service )); then
    echo "正式安装：./install.sh --service"
  else
    echo "正式安装：./install.sh"
  fi
  exit 0
fi

# A stock install would replace both the custom binary and the pool configuration.
if [[ -f "$ROOT/config.json" ]] && grep -Eq 'qsa_pool_k=[1-9]|wide_copy=[1-9]' "$ROOT/config.json"; then
  die "检测到自定义共享池或宽投机配置。请按 profiles/pool4/README.md 升级，或在独立目录安装官方版。"
fi

mkdir -p "$ROOT/.cache" "$ROOT/logs" "$ROOT/run" "$ROOT/models"
exec 9>"$ROOT/.cache/install.lock"
if have flock; then
  flock -n 9 || die "另一个 install.sh 正在运行"
fi

install_runtime
install_deps
extra_libs="$(ensure_cuda_libs || true)"
write_env "$extra_libs"

# 让后续的健康检查能用上 pip 版 CUDA 库
if [[ -n "$extra_libs" ]]; then export LD_LIBRARY_PATH="$extra_libs${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"; fi

install_model
write_config
write_api_key

if (( do_service )); then
  install_service
else
  section "安装完成（未启动）"
fi

summary
