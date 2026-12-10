# 客户端接入

服务同时提供三套入口：

| 入口 | 地址 | 说明 |
|---|---|---|
| OpenAI 兼容 | `http://127.0.0.1:8091/v1` | 绝大多数客户端用这个 |
| Anthropic 兼容 | `http://127.0.0.1:8091` | `/v1/messages` |
| Web UI | `http://127.0.0.1:8091/` | 内置聊天页 |
| 健康检查 | `http://127.0.0.1:8091/health` | 脚本/监控用 |
| 指标 | `http://127.0.0.1:8091/metrics` | Prometheus 格式 |

通用参数：

- **模型名**：`qwen4-35b-a3b`（安装时可用 `--alias` 改）
- **API Key**：没设 `--api-key` 时随便填非空值（如 `local`）；设了就必须一致

> 本机配了 `http_proxy` 时，curl 要加 `--noproxy '*'`，否则 127.0.0.1 会被代理劫持。

## 1. curl

### 普通对话

```bash
curl -s http://127.0.0.1:8091/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{
    "model": "qwen4-35b-a3b",
    "messages": [{"role": "user", "content": "用一句话解释 MoE"}],
    "max_tokens": 256,
    "temperature": 0
  }'
```

### 流式

```bash
curl -N http://127.0.0.1:8091/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{
    "model": "qwen4-35b-a3b",
    "messages": [{"role": "user", "content": "写一个 Python 快速排序"}],
    "stream": true,
    "stream_options": {"include_usage": true}
  }'
```

### 工具调用

```bash
curl -s http://127.0.0.1:8091/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{
    "model": "qwen4-35b-a3b",
    "messages": [{"role": "user", "content": "查一下工单 R27"}],
    "tools": [{
      "type": "function",
      "function": {
        "name": "lookup_ticket",
        "description": "按工单号查询状态",
        "parameters": {
          "type": "object",
          "properties": {"ticket": {"type": "string"}},
          "required": ["ticket"]
        }
      }
    }],
    "tool_choice": "auto"
  }'
```

返回的 `choices[0].message.tool_calls[0].function` 里是 `lookup_ticket` 和
`{"ticket":"R27"}`。

### 图片

```bash
curl -s http://127.0.0.1:8091/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{
    "model": "qwen4-35b-a3b",
    "messages": [{
      "role": "user",
      "content": [
        {"type": "text", "text": "这张图里是什么？"},
        {"type": "image_url", "image_url": {"url": "data:image/png;base64,<BASE64>"}}
      ]
    }],
    "max_tokens": 512
  }'
```

视频需要系统 FFmpeg，请求格式相同，用 `video_url`（具体字段随客户端而定）。

### 思考强度

Qwen4 支持四档：

```json
"reasoning_effort": "off"   // off | low | high | xhigh
```

- `off`：直接回答，最快，适合 JSON/工具/简单问答；
- `high`：默认，复杂推理更稳；
- `xhigh`：最慢，难题用。

### Anthropic 格式

```bash
curl -s http://127.0.0.1:8091/v1/messages \
  -H 'content-type: application/json' \
  -H 'x-api-key: local' \
  -H 'anthropic-version: 2023-06-01' \
  -d '{
    "model": "qwen4-35b-a3b",
    "max_tokens": 256,
    "messages": [{"role": "user", "content": "只回复 OK"}]
  }'
```

返回里有 `content: [{"type":"thinking",...},{"type":"text","text":"OK"}]`，
以及 `usage.input_tokens` / `output_tokens`。

## 2. Python

### OpenAI SDK

```python
from openai import OpenAI

client = OpenAI(base_url="http://127.0.0.1:8091/v1", api_key="local")

resp = client.chat.completions.create(
    model="qwen4-35b-a3b",
    messages=[
        {"role": "system", "content": "你是一个严谨的中文技术助手。"},
        {"role": "user", "content": "把这段代码改成异步："},
    ],
    temperature=0,
    max_tokens=1024,
    extra_body={"reasoning_effort": "off"},  # 可选
)
print(resp.choices[0].message.content)
```

流式：

```python
stream = client.chat.completions.create(
    model="qwen4-35b-a3b",
    messages=[{"role": "user", "content": "写一首短诗"}],
    stream=True,
)
for chunk in stream:
    delta = chunk.choices[0].delta
    if delta.content:
        print(delta.content, end="", flush=True)
```

### Anthropic SDK

```python
import anthropic

client = anthropic.Anthropic(base_url="http://127.0.0.1:8091", api_key="local")
msg = client.messages.create(
    model="qwen4-35b-a3b",
    max_tokens=512,
    messages=[{"role": "user", "content": "解释一下 KV cache"}],
)
for block in msg.content:
    if block.type == "text":
        print(block.text)
```

### Node.js

```js
import OpenAI from "openai";

const client = new OpenAI({
  baseURL: "http://127.0.0.1:8091/v1",
  apiKey: "local",
});

const resp = await client.chat.completions.create({
  model: "qwen4-35b-a3b",
  messages: [{ role: "user", content: "你好" }],
});
console.log(resp.choices[0].message.content);
```

## 3. 图形客户端

### Open WebUI

1. 设置 → 连接 → OpenAI API；
2. URL：
   - Open WebUI 跑在宿主机：`http://127.0.0.1:8091/v1`
   - Open WebUI 跑在 Docker：`http://host.docker.internal:8091/v1`
3. Key：`local`（或你设的 API Key）；
4. 保存后模型列表会出现 `qwen4-35b-a3b`；
5. 模型设置里把 **Context Length** 改成 `1048576`（否则客户端自己截断）。

Linux Docker 需要让容器能解析宿主机：

```bash
docker run --add-host=host.docker.internal:host-gateway ...
```

### Cherry Studio / Chatbox / LobeChat

选「OpenAI 兼容 / 自定义 OpenAI」：

| 字段 | 值 |
|---|---|
| API 地址 | `http://127.0.0.1:8091/v1`（有的客户端会自动补 `/v1`，那就填到端口） |
| API Key | `local` |
| 模型 ID | `qwen4-35b-a3b` |

上下文长度手动设 1048576，或按客户端上限设 131072/262144。

### Cline / Roo Code（VS Code）

设置 → API Provider → **OpenAI Compatible**：

- Base URL：`http://127.0.0.1:8091/v1`
- API Key：`local`
- Model ID：`qwen4-35b-a3b`
- Context Window：`1048576`
- 关闭「Use custom prompt」之类会改系统提示的选项，或接受缓存命中下降。

### Continue（VS Code）

`~/.continue/config.yaml`：

```yaml
models:
  - name: Qwen4-35B-A3B
    provider: openai
    model: qwen4-35b-a3b
    apiBase: http://127.0.0.1:8091/v1
    apiKey: local
    contextLength: 1048576
    roles:
      - chat
      - edit
      - apply
```

### Claude Code

```bash
export ANTHROPIC_BASE_URL=http://127.0.0.1:8091
export ANTHROPIC_AUTH_TOKEN=local
export ANTHROPIC_MODEL=qwen4-35b-a3b
claude
```

Claude Code 会走 Anthropic `/v1/messages`。如果某个版本强制要求 Claude 型号名，
可以在 `config.json` 里把 `alias` 改成它要求的名字，再重启服务。

## 4. 局域网 / 远程

默认只监听 `127.0.0.1`。要让别的设备访问：

```bash
./install.sh --host 0.0.0.0 --api-key 'sk-local-换成随机串'
./bin/stop.sh && ./bin/start.sh
```

客户端填 `http://<机器IP>:8091/v1`，Key 填 `sk-local-...`。

### Tailscale / 反向代理

服务端校验 `Host` 头。用 MagicDNS 名字或域名访问时，在 `config.json` 加：

```json
"server": {
  "host": "0.0.0.0",
  "port": 8091,
  "allowed-host": ["my-box.tailxxxx.ts.net", "my-box", "llm.example.com"]
}
```

重启生效。日志里出现 `refused Host '...'` 就是这里没加。

### 浏览器前端跨域

客户端是网页、且和 API 不同源时：

```json
"server": {
  "cors-origin": ["http://localhost:3000", "https://my-ui.example.com"]
}
```

## 5. 常见客户端问题

| 现象 | 处理 |
|---|---|
| 模型列表为空 | Base URL 少了 `/v1`，或服务没起 |
| 401 | 设了 API Key，客户端没带；Anthropic 用 `x-api-key`，OpenAI 用 `Authorization: Bearer` |
| 只能聊 8K 就报错 | 客户端 context length 没改；服务端支持 1M |
| 工具调用不触发 | 客户端没发 `tools`；或模型名不对 |
| 流式卡住 | 中间有代理/网关缓冲；`curl -N` 先排除服务端 |
| 中文乱码 | 客户端没按 UTF-8 解流；服务端是 UTF-8 |
| 图片 400 | `vision` 没开，或图片超过 16,384 merged tokens |

## 6. 用脚本验证

```bash
./bin/bench.sh --smoke       # chat / JSON / 工具调用
./bin/bench.sh               # 再加 8K 预填
./bin/status.sh              # 显存、内存、健康
```
