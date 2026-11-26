# 单证 AI 智能审核中的 OCR 识别链路设计

> 日期：2026-11-26
> 本文修订并覆盖此前“云端调用放在 ocr-service”的设计：`docs/cloud-llm-integration.md`、
> `docs/ocr-provider-configuration.md`。侧载服务回归为**纯本地 OCR 引擎**；
> Provider 编排与云端调用移到 **NocoBase 服务端**，以支持后台配置、多云端模型与用户切换。

## 1. 目标

1. 后台可配置单证识别链路：本地 OCR 或外部大模型 OCR
2. 云端大模型可配置多个，用户按权限切换
3. 识别结果严格按约定 JSON Schema 返回
4. 结果先入库，再回填到业务系统字段
5. 识别结果供后续“单证 AI 智能审核”工作流消费

## 2. 修订后的架构

```
浏览器（表单/按钮或工作流）
   │ provider 选择（来自后台配置，受权限约束）
   ▼
NocoBase Server（plugin-ocr-filler 编排层）
   ├─ Provider 注册表（后台配置 ocrProviders）
   ├─ local      → 内网 ocr-service（纯本地 OCR：PDF文字层/OFD/RapidOCR/规则）
   ├─ cloud-vl   → DashScope 多模态 API（serverRequest + 域名白名单）
   ├─ cloud-ocr  → 阿里云发票识别 API（serverRequest + 域名白名单）
   ├─ 统一 JSON 校验（Pydantic/JSON Schema + 金额等式）
   ├─ 写入 ocrResults（先持久化）
   └─ 回填业务字段 / 触发审核工作流
        ▼
ocr-service（内网，无公网端口）
   GET /health, POST /ocr, POST /invoice/parse
   只做本地识别 + 规则抽取，不调用任何外部服务
```

**关键变化**：密钥与云端调用都在 NocoBase 服务端；侧载服务不再持有云厂商密钥，也不再被要求支持多 Provider。

## 3. 数据模型（新增集合，无需 migration）

`yarn nocobase upgrade` 会自动同步新集合/字段（AGENTS.md 规则）。

### 3.1 `ocrProviders`（后台配置）

| 字段 | 说明 |
|---|---|
| `name` | 显示名 |
| `type` | `local` / `cloud-vl` / `cloud-ocr` / `openai-compatible` |
| `enabled` | 是否启用 |
| `baseURL` | 云端端点（local 为空） |
| `model` | 模型名（如 `qwen3-vl-flash`、`qwen-vl-max`） |
| `secretRef` | 环境变量名（如 `DASHSCOPE_API_KEY`），**不存密钥明文** |
| `allowedRoles` | 可用角色白名单 |
| `priority` | 默认排序 |
| `options` | 额外参数（enable_thinking、max_tokens、maskTaxId 等） |

### 3.2 `ocrResults`（识别结果）

| 字段 | 说明 |
|---|---|
| `file` / `fileRef` | 附件记录或永久文件引用 |
| `provider` / `model` | 实际使用的链路 |
| `route` | `xml`/`ofd-embedded-xml`/`pdf-text`/`rapidocr`/`cloud-vl`/`cloud-ocr` |
| `status` | `pending` / `success` / `failed` / `reviewed` |
| `text` | 识别全文 |
| `json` | **严格 schema 的结构化结果** |
| `warnings` | 校验警告 |
| `confidence` | 字段级置信度 |
| `cost` | token/耗时/调用成本 |
| `createdBy` / `createdAt` | 审计 |
| `reviewResult` / `reviewedBy` | AI 审核结果与审核人 |

## 4. 严格 JSON 契约

沿用 `docs/invoice-json-extraction.md` 的 schema；在 NocoBase 服务端用 JSON Schema/Pydantic 做**强校验**：

- 必填字段缺失 → 拒绝并写 `warnings`
- 金额用字符串 + Decimal 语义
- `amountExclTax + taxAmount == amountInclTax`
- 明细合计与汇总一致
- 税率集合、日期格式、发票号格式校验
- 校验失败：`status=failed`，不回填，不进入审核

** Provider 返回值不一定是最终 JSON**：local 的规则输出和云端输出都要经过同一校验层。

## 5. 用户切换与权限

- 表单按钮 / 工作流节点的 Provider 下拉只列出 `enabled=true` 且当前用户角色在 `allowedRoles` 内的项
- 默认 Provider 由后台配置；用户可在允许范围内覆盖
- 切换云端 Provider 前提示“文件将发送至外部服务”，并记录审计
- 管理员可关闭所有云端 Provider，强制仅本地
- 禁止前端传 `baseURL` / `secretRef` / key；只传 Provider 的 `id`

## 6. API 设计

| 端点 | 权限 | 说明 |
|---|---|---|
| `GET /ocr:providers` | loggedIn | 当前用户可用 Provider 列表 |
| `POST /ocr:recognize` | loggedIn | `{fileField, targetField, providerId, mode}` → 识别+校验+入库+返回 `ocrResult` |
| `GET /ocrResults:get/list` | loggedIn（本人/ACL） | 查看识别结果 |
| `POST /ocrResults:backfill` | loggedIn | 把已存储 JSON 回填到指定业务字段 |
| `POST /ocrResults:review` | workflow/admin | 写入 AI 审核结果、更新 status |
| `ocrProviders:*` | admin only | Provider CRUD |

## 7. 处理流程（一次识别）

1. 用户上传文件（附件字段）
2. 选择 Provider（后台允许范围内）
3. NocoBase 校验文件引用、取附件流
4. 按 Provider 分派：
   - `local` → `serverRequest(http://ocr-service:9003/invoice/parse)`
   - `cloud-vl` → 逐页渲染图片 → DashScope 多模态 `response_format: json_schema`，`enable_thinking:false`
   - `cloud-ocr` → 厂商发票识别 API
5. 统一 JSON Schema 校验 + 金额等式校验
6. 写入 `ocrResults`（`status=success/failed`，含 json/text/warnings/cost）
7. 成功则按字段映射**回填业务系统**
8. 触发/供后续单证 AI 审核工作流读取 `ocrResults.json`

## 8. 与单证 AI 智能审核的衔接

- **触发**：可在 `ocrResults.afterCreate` 上配置工作流，或由用户点击“提交审核”
- **审核节点**：读取 `ocrResults.json`（工作流变量 `{{$context.data.json}}`），
  与业务主数据/规则比对，输出审核结论 JSON
- **结果写回**：审核结果写入 `ocrResults.reviewResult`、`status=reviewed`、`reviewedBy`
- **回填时机**：可在识别成功后立即回填（用户可编辑校对），或在审核通过后回填最终值
- 与 `plugin-ai` 的 `ai-employee` 节点兼容：其文件/结构化输出模式可直接引用 `ocrResults.json`

## 9. 侧载服务职责收缩

保留：`POST /ocr`、`POST /invoice/parse`（本地 PDF 文字层/OFD 内嵌 XML/RapidOCR/规则抽取）、`GET /health`。
移除：云端 LLM 调用、多 Provider 配置、API Key。
好处：侧载服务无敏感凭据、无外网依赖、可被独立替换/扩容。

## 10. NocoBase 插件改动

| 插件 | 改动 |
|---|---|
| `plugin-ocr-filler` | Provider 编排、系统设置页、`ocrProviders`/`ocrResults` 集合、`ocr:providers`、`ocr:recognize`、`ocrResults:backfill`、严格 JSON 校验、审计 |
| `plugin-workflow-ocr-invoice` | 节点配置增加 Provider 下拉；输出变量来自 `ocrResults.json`；结果写回 reviewed；与审核节点串联 |
| `plugin-ai`（可选） | 审核节点读取 OCR JSON；不需要改核心，复用变量输入 |

## 11. 安全与合规

- 密钥只存在于服务端环境变量（`secretRef` 指向变量名），不入库、不下发前端
- 云端端点走 `serverRequest` 白名单；禁止用户自定义 URL
- 外发前用户确认 + 审计日志（用户、文件、Provider、时间、token、结果状态）
- 敏感字段脱敏开关；管理员可一键禁用所有云端 Provider
- 云端返回不可信：强校验 + 人工复核 + 失败不写库

## 12. 实施顺序

1. 新增两个集合与 ACL、Provider 注册表、`/ocr:providers`
2. local Provider 接入现有侧载服务，跑通“识别→校验→入库→回填”
3. 云端 Provider（先 cloud-vl，再 cloud-ocr），多模型配置与用户切换
4. 工作流节点与 AI 审核节点串联
5. 真实单证样本回归：准确率、schema 合规率、回填正确性、审计完整性

## 13. 验收

1. 后台可新增/禁用多个云端 Provider，用户下拉只看到被授权项
2. 同一文件切换 local / cloud-vl，返回 JSON 均符合统一 schema
3. JSON 校验失败时不回填、不进入审核，warnings 明确
4. 结果先出现在 `ocrResults`，再回填业务字段
5. AI 审核工作流能读取 OCR JSON 并写回 `reviewResult`
6. 云端调用有完整审计；前端无法获取密钥或自定义 URL
