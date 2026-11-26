# 云端大模型集成方案（替代本地 llama.cpp）

> 日期：2026-11-26
> 决策：不本地部署轻量 LLM，直接使用联网大模型 API
> 本文替代 `docs/ocr-invoice-complete-solution.md` 第 4 节与 `docs/lightweight-llm-deployment.md`

## 1. 选型

生产在阿里云，优先 **阿里云百炼（DashScope）OpenAI 兼容接口**，同区域接入、网络与合规成本最低。

| 模型 | 适用 | 说明 |
|---|---|---|
| `qwen-flash` | 默认 | 便宜、快，适合发票字段抽取 |
| `qwen-plus` | 兜底增强 | 复杂版式/长文本更稳，成本更高 |

接口：`https://dashscope.aliyuncs.com/compatible-mode/v1`
鉴权：`Authorization: Bearer ${DASHSCOPE_API_KEY}`

> 其它供应商（OpenAI / DeepSeek / 豆包）只需改 `LLM_BASE_URL` / `LLM_MODEL` / key，业务代码不变。
> 若发票含敏感数据，必须确认供应商的数据保留/训练条款，并尽量选同区域端点。

## 2. 架构变化

```
原：ocr-service → llm-service(llama.cpp 本地容器)
新：ocr-service → DashScope API（HTTPS 出网）
```

- **删除** `llm-service` 容器与 `-hf Qwen3-...` 模型下载/挂载
- `ocr-service` 使用 OpenAI SDK 或 `httpx` 直接调云端 chat completions
- NocoBase server **不直接调用**云端 LLM，仍只与 `ocr-service` 通信（密钥集中在一处）
- 出网只需放通 `dashscope.aliyuncs.com:443`，无入站端口

## 3. 数据边界（重要）

只把**已抽取的文本行 + 坐标 + 目标 schema** 发给模型，**不发送原始 PDF/图片**，降低敏感数据与传输量。

建议在调用前提供开关：
- `LLM_SEND_TEXT=true`：允许发送 OCR/文字层文本（默认）
- `LLM_MASK_TAX_ID=true`：可先把税号等敏感字段替换为占位符再发送，模型只做版式/字段名识别，回填时再从原文还原
- 用户未授权时禁用云端 LLM，仅用本地规则

## 4. 结构化输出调用

```python
from openai import OpenAI

client = OpenAI(
    base_url="https://dashscope.aliyuncs.com/compatible-mode/v1",
    api_key=os.environ["DASHSCOPE_API_KEY"],
)

resp = client.chat.completions.create(
    model=os.getenv("LLM_MODEL", "qwen-flash"),
    temperature=0,
    max_tokens=512,
    timeout=30,
    response_format={
        "type": "json_schema",
        "json_schema": {
            "name": "invoice",
            "strict": True,
            "schema": INVOICE_SCHEMA,   # 第 5 节 schema
        },
    },
    messages=[
        {"role": "system", "content": "从发票文本抽取字段，只输出 JSON；缺失填空字符串；不得编造数字。"},
        {"role": "user", "content": f"{text_with_coordinates}"},
    ],
)
data = json.loads(resp.choices[0].message.content)
```

要点：
- 用 `json_schema` + `strict:true` 强制结构；不要依赖 prompt 里的“请输出 JSON”
- `temperature=0`、`max_tokens=512`
- 超时 30s，失败重试 1 次；429 限流按退避处理
- 不做流式输出（结构化 JSON 收集完整再解析更简单）

## 5. Schema 与校验不变

沿用 `docs/invoice-json-extraction.md` 的目标 schema（发票号码/日期/购销方/明细/金额/税额/置信度/warnings）。
云端返回后**必须**再做：

1. JSON 解析 + Schema 校验（模型偶尔仍可能不合规）
2. `不含税金额 + 税额 == 价税合计`
3. 明细合计与汇总一致
4. 税率集合、日期格式、发票号格式

失败时写 `warnings: ["llm_invalid"]`，回退规则抽取结果，不写库。

## 6. 触发策略（节流）

按优先级：

1. XML / OFD 内嵌 XML / PDF 文字层 → 规则抽取成功且置信度 ≥ 阈值（建议 0.75）→ **不调用 LLM**
2. OCR 文本规则抽取成功且置信度 ≥ 阈值 → **不调用 LLM**
3. 只有规则失败、置信度低、或票种版式未知 → 调云端 LLM
4. 云端不可用/超限 → 回退规则结果

建议加调用计数与费用日志（token 数、模型、耗时），便于评估成本。

## 7. 环境变量（ocr-service）

```
LLM_PROVIDER=dashscope
LLM_BASE_URL=https://dashscope.aliyuncs.com/compatible-mode/v1
LLM_API_KEY=<secret>
LLM_MODEL=qwen-flash
LLM_TIMEOUT=30
LLM_CONFIDENCE_THRESHOLD=0.75
LLM_SEND_TEXT=true
LLM_MASK_TAX_ID=false
```

密钥只放在服务端环境变量/密钥管理，禁止写入 `flow_nodes.config` 或前端。

## 8. 成本与延迟（估算）

| 项 | qwen-flash | qwen-plus |
|---|---|---|
| 单次抽取输入 | 约 1–3K token（文字层+schema） | 同 |
| 单次输出 | ≤512 token | 同 |
| 延迟 | 约 1–3s | 约 2–5s |
| 成本 | 低 | 中 |

仅低置信度样本调用，整体调用量可控；若需批量历史发票，建议走异步工作流 + 限流队列。

## 9. 风险

- **数据合规**：发票含购销方名称/税号/金额；必须确认云端服务条款、区域、是否用于训练，并取得用户授权。
- **网络依赖**：ECS 需出网；网络故障时主链路必须仍可用（规则兜底）。
- **模型幻觉**：严格 schema + 金额校验 + 人工复核，三道防线。
- **限流/费用**：设置并发上限、max_tokens、调用计数；异常告警。
- **供应商锁定**：通过 `LLM_PROVIDER/BASE_URL/MODEL` 抽象，可切换其它兼容接口。

## 10. 实施改动点

- 侧载服务：删除本地 LLM 容器，新增 `app/llm/cloud.py`（OpenAI SDK 调用 + schema 校验）
- `docs/ocr-invoice-complete-solution.md` 第 4 节改为本文
- `docs/lightweight-llm-deployment.md` 归档，不再作为部署依据
- NocoBase 插件与工作流节点方案不变（仍只调用 `ocr-service`）
