# OCR 服务可配置：本地侧载 vs 外部大模型识别

> 日期：2026-11-26
> 目标：同一套业务接口下，按需选择本地 OCR 侧载服务或外部大模型 OCR（多模态）识别

## 1. 设计原则

- **统一输出契约**：无论哪个 Provider，侧载服务都返回
  `{ text, json, route, warnings, provider, cost? }`
- **默认本地**：不配置时走本地 RapidOCR，不外发任何文件
- **外发必须显式配置**：云端 Provider 只能在管理员开启后使用，且记录审计日志
- **不静默降级到云端**：本地失败时只有显式允许 fallback 才切换；绝不因“识别不出”就自动外发
- **NocoBase 不接触云厂商密钥**：所有 Provider 与密钥只在 `ocr-service` 内

## 2. Provider 清单

| Provider | 说明 | 输入 | 结构化 |
|---|---|---|---|
| `local`（默认） | PDF 文字层 / OFD 内嵌 XML / RapidOCR 图片 OCR + 规则抽取 | 文件流 | 规则；低置信度时调云端**文本**模型（可选） |
| `cloud-vl` | 阿里云百炼多模态模型直接看图/PDF 页 | PDF 页图片 / 图片 | `response_format: json_schema` 直接出 JSON |
| `cloud-ocr` | 阿里云专项 OCR（增值税发票识别） | 图片/PDF | 厂商返回结构化字段，映射为我们的 schema |

`cloud-vl` 推荐模型：`qwen3-vl-flash`（便宜快）或 `qwen-vl-max`（更准），
**必须 `enable_thinking:false`**（思考模式下 JSON Schema 约束可能失效）。

## 3. 配置层级（三层）

### 3.1 部署层（ocr-service 环境变量）

```
OCR_PROVIDERS=local,cloud-vl        # 允许使用的 Provider 白名单
DEFAULT_OCR_PROVIDER=local          # 默认
OCR_ALLOW_FALLBACK=false            # 失败是否允许回退到 local（不允许外发则保持 false）

# local
RAPIDOCR_URL=http://127.0.0.1:9003

# cloud-vl / cloud-ocr / 文本兜底
DASHSCOPE_API_KEY=<secret>
VL_MODEL=qwen3-vl-flash
TEXT_MODEL=qwen-flash
LLM_BASE_URL=https://dashscope.aliyuncs.com/compatible-mode/v1
LLM_TIMEOUT=30
LLM_CONFIDENCE_THRESHOLD=0.75
LLM_SEND_TEXT=true
LLM_MASK_TAX_ID=false
```

### 3.2 系统层（NocoBase 系统设置页）

`plugin-ocr-filler` 提供设置页（仅管理员）：

- 默认 Provider（local / cloud-vl / cloud-ocr）
- 是否允许用户在表单/工作流节点里覆盖 Provider
- 是否允许本地失败回退云端（需二次确认）
- 单文件最大页数/大小、超时
- 审计日志开关

配置保存在系统设置（无需新表，用 `systemSettings.options` 或插件配置）。

### 3.3 调用层（每次请求 / 每个节点）

```
POST /api/ocr:recognize
{ fileField, targetField, mode, provider?: "local"|"cloud-vl"|"cloud-ocr" }
```

工作流节点 `OCRInstruction` 配置同样支持 `provider` 覆盖（受 3.2 的“允许覆盖”约束）。

## 4. 统一 API 契约

```
POST /invoice/parse
multipart: file
form: mode=auto|text|json, provider=<name>, maskTaxId=true|false

→ {
    "text": "...",
    "json": { ...统一 schema... },
    "route": "xml|ofd-embedded-xml|pdf-text|rapidocr|cloud-vl|cloud-ocr",
    "warnings": [],
    "provider": "local",
    "cost": { "tokens": 0, "ms": 120 }
  }
```

`GET /providers` 返回当前启用的 Provider 列表，供 NocoBase 设置页/节点表单渲染下拉选项。

## 5. 各 Provider 实现要点

### local

1. XML → ElementTree；OFD → 内嵌 XML；PDF → PyMuPDF 文字层；图片 → RapidOCR
2. 规则抽取 + 校验
3. 低置信度且 `LLM_SEND_TEXT=true` → 调云端**文本**模型做结构化（只发文本）
4. 不外发原始文件

### cloud-vl

1. PDF 逐页渲染为图片（PyMuPDF），图片直接使用
2. 调 DashScope OpenAI 兼容 `/v1/chat/completions`：
   - `model: qwen3-vl-flash`
   - `enable_thinking: false`
   - `response_format: {"type":"json_schema","json_schema":{...,"strict":true}}`
   - 图片用 `image_url`（base64 data URL）或多模态 content 数组
3. 返回 JSON 后仍做 Schema + 金额等式校验
4. 可选同时要 `text`（让模型输出全文）以满足“只回填文字”模式

### cloud-ocr

1. 调阿里云增值税发票识别 API（图片/PDF，发票场景专用）
2. 厂商字段映射为统一 schema
3. 适合批量、版式固定的增值税发票

## 6. NocoBase 侧改动

| 文件 | 改动 |
|---|---|
| `plugin-ocr-filler/src/server/plugin.ts` | 增加系统设置读写与 `/ocr:providers` action（管理员） |
| `plugin-ocr-filler/src/client-v2/` | 设置页 Provider 选择；按钮配置允许覆盖 Provider |
| `plugin-workflow-ocr-invoice/src/client-v2/components/OCRFieldset.tsx` | Provider 下拉（从 `/ocr:providers` 拉取） |
| `plugin-workflow-ocr-invoice/src/server/OCRInstruction.ts` | `config.provider` 传给侧载，校验是否在白名单 |
| 审计 | 外发 Provider 调用记录 `userId / fileId / provider / time / cost` |

ACL：系统设置页与 `/ocr:providers` 仅管理员；普通用户只能在允许覆盖时使用下拉选项。

## 7. 安全与合规

- 外发 Provider 必须由管理员显式启用；前端不能传 API Key / URL
- `cloud-vl` 会外发文件字节 —— 必须在设置页提示并取得确认；敏感场景保持 `local`
- `LLM_MASK_TAX_ID` 可在发云端**文本**模型前脱敏税号
- 所有外发调用写审计日志；ECS 出网只放通百炼域名
- 云端返回不可信，必须校验；失败写 `warnings`，不写库

## 8. 降级策略

```
configured provider fails
  → 若 OCR_ALLOW_FALLBACK=true 且 provider != local → 重试 local（不外发）
  → 否则返回明确错误，前端提示，不写库
```

**禁止** local 失败后自动切到 cloud（隐私风险）。

## 9. 实施顺序

1. 侧载服务新增 `app/providers/{base,local,cloud_vl,cloud_ocr}.py` 与 `/providers`、`provider` 参数
2. 默认仍 local，验证原有链路无回归
3. NocoBase 设置页 + Provider 下拉 + 审计日志
4. 用同一组样本分别跑 local / cloud-vl，对比准确率、耗时、成本
5. 工作流节点配置覆盖 Provider 并回归

## 10. 风险

- 云端多模态对复杂表格/印章/手写仍可能出错 → 金额校验 + 人工复核
- `enable_thinking` 未关闭会导致 JSON Schema 失效 → 启动自检 + 响应二次校验
- 成本不可控 → max_tokens、页数上限、调用计数、限流
- 合规 → 外发前确认供应商条款与用户授权
