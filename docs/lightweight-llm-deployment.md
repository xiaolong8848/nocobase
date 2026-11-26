# 轻量 LLM 部署（阿里云 ECS / 无 GPU）

> 日期：2026-11-26
> 用途：发票 JSON 抽取的兜底模型（规则抽取置信度低时才调用）
> 配套：`docs/ocr-invoice-complete-solution.md`

## 1. 选型

| 模型 | 量化 | 文件体积 | 运行内存 | CPU 速度 |
|---|---|---:|---:|---:|
| Qwen3-0.6B | Q4_K_M | ~0.5GB | ~1GB | 最快 |
| **Qwen3-1.7B** | **Q4_K_M** | **~1.1GB** | **~2GB** | **25–40 tok/s（4–8 核）** |

推荐 **Qwen3-1.7B Q4_K_M**：中文 JSON 抽取更稳，内存仍可控。
运行框架用 **llama.cpp 官方 CPU 镜像**（`ghcr.io/ggml-org/llama.cpp:server`），OpenAI 兼容 API，
支持 **JSON Schema 约束输出**。Ollama 也可，但镜像/模型管理更重，本方案不依赖。

## 2. 模型准备（一次性）

```bash
mkdir -p /opt/llm/hf   # 挂载到容器的 HF 缓存

# 方式 A：用 llama-server 自带的 -hf 自动下载并缓存（推荐，避免猜文件名）
docker run --rm \
  -v /opt/llm/hf:/root/.cache/huggingface \
  ghcr.io/ggml-org/llama.cpp:server \
  -hf unsloth/Qwen3-1.7B-GGUF:Q4_K_M \
  --host 127.0.0.1 --port 8081 --no-webui

# 方式 B：若生产不能联网，先在可联网机器下载 .gguf 后 scp 到 /opt/llm/models
```

方式 A 启动后会下载模型到挂载目录；下载完成后 `Ctrl+C` 退出即可。后续正式容器复用该缓存。
若显式用 `-m /models/xxx.gguf`，则需把下载好的文件放到挂载的 `/models`。

## 3. 正式启动

```bash
docker run -d --name llm-service \
  --network nocobase \
  -v /opt/llm/hf:/root/.cache/huggingface \
  ghcr.io/ggml-org/llama.cpp:server \
  -hf unsloth/Qwen3-1.7B-GGUF:Q4_K_M \
  --host 0.0.0.0 --port 8081 \
  -c 4096 -t 4 -np 2 \
  --offline \
  --no-webui \
  --api-key "${LLM_API_KEY}" \
  --reasoning off \
  --chat-template-kwargs '{"enable_thinking":false}'
```

关键参数：

| 参数 | 作用 |
|---|---|
| `--network nocobase` | 只加入内网，不映射公网端口 |
| `-c 4096` | 上下文 4096 token（发票文本+JSON schema 足够） |
| `-t 4` | 生成线程数（按 ECS 核数调，建议 4–8） |
| `-np 2` | 并行 slot 数 |
| `--offline` | 强制只用缓存，生产禁止运行时联网下载 |
| `--no-webui` | 关闭内置 WebUI，减少暴露面 |
| `--api-key` | 简单鉴权 |
| `--reasoning off` + `chat_template_kwargs.enable_thinking=false` | **必须**：thinking 开启时 JSON Schema 约束会静默失效 |

健康检查：`curl http://llm-service:8081/health`（该端点公开，不需 key）。

## 4. JSON Schema 约束调用

```bash
curl -s http://llm-service:8081/v1/chat/completions \
  -H "Authorization: Bearer ${LLM_API_KEY}" \
  -H 'Content-Type: application/json' \
  -d '{
    "model": "qwen3",
    "temperature": 0,
    "max_tokens": 512,
    "chat_template_kwargs": {"enable_thinking": false},
    "response_format": {
      "type": "json_object",
      "schema": {
        "type": "object",
        "properties": {
          "invoiceNumber": {"type": "string"},
          "issueDate": {"type": "string"},
          "amountExclTax": {"type": "string"},
          "taxAmount": {"type": "string"},
          "amountInclTax": {"type": "string"}
        },
        "required": ["invoiceNumber", "issueDate", "amountInclTax"]
      }
    },
    "messages": [
      {"role": "system", "content": "从发票文本抽取字段，只输出 JSON，缺失字段填空字符串，不得编造数字。"},
      {"role": "user", "content": "发票号码：24312000000012345678\n开票日期：2026年11月26日\n价税合计：￥113.00"}
    ]
  }'
```

### 已知坑

- `response_format` 用 `{"type":"json_object","schema":{...}}`（llama.cpp 原生格式）；
  嵌套 `$defs` / `$ref` 可能让 grammar 解析静默失败并退化为无约束输出。
- thinking 模式开启时约束失效 → 必须关闭（见上）。
- 即使有约束，服务端仍要做 JSON 解析 + Schema 校验 + 金额等式校验，不能只信模型。
- `temperature=0`、`max_tokens` 限制在 512 内，避免长输出拖慢 CPU。

## 5. OCR 服务侧集成

`ocr-service` 环境变量：

```
LLM_URL=http://llm-service:8081/v1/chat/completions
LLM_API_KEY=...
LLM_MODEL=qwen3
LLM_TIMEOUT=30
LLM_CONFIDENCE_THRESHOLD=0.75
```

调用策略：

1. XML / OFD 内嵌 XML / PDF 文字层规则抽取成功且置信度 ≥ 阈值 → **不调用 LLM**
2. 规则失败或置信度低 → 调 `/v1/chat/completions`，传文本行 + 目标 schema
3. 解析输出 → JSON Schema 校验 → 金额等式校验
4. 失败则回退规则结果，并在 `warnings` 中标记 `llm_invalid`
5. LLM 容器不可用时直接跳过，不影响主链路

## 6. 资源与容量

| 项 | 建议 |
|---|---|
| ECS 规格 | 4 核 8GB（含 NocoBase + OCR + LLM）足够起步 |
| LLM 内存 | Q4_K_M 1.7B 约 2GB；0.6B 约 1GB |
| 并发 | `-np 2`，超过用 gunicorn/多副本；CPU 小模型不适合高并发 |
| 延迟 | 单次 JSON 抽取（512 token 内）约 1–3s（4 核） |
| 磁盘 | 模型 ~1.1GB + 镜像 ~1GB |

## 7. 验收

1. `docker exec llm-service ... /health` 返回 200
2. 上述 curl 返回严格符合 schema 的 JSON，无 `reasoning_content`
3. 故意给错金额，输出经校验层被拒绝并写 `warnings`
4. 关闭 LLM 容器后，OCR 服务的规则路径仍正常返回（降级有效）
5. 容器内无外网访问（`--offline` 生效）
