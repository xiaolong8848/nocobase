# 发票/图片 OCR 识别与回填完整方案

> 日期：2026-11-26
> 目标：上传 PDF / OFD / 图片 → 识别 → 输出结构化 JSON → 回填 NocoBase 表单字段，并支持工作流编排
> 生产环境：阿里云 ECS / Alibaba Cloud Linux 3 / 无 GPU / Docker
> 本文为完整架构与实施设计，配套文档：`ocr-feature-analysis.md`、`rapidocr-invoice-assessment.md`、
> `invoice-json-extraction.md`

---

## 0. 总体原则

1. **能直接读文本就不 OCR**：数电票 XML（权威结构化载体）→ OFD 内嵌 XML → PDF 文字层 → 才走 OCR。
2. **OCR 只负责文字**：RapidOCR 输出文本行+坐标；结构化字段交给规则抽取器或轻量 LLM，且必须校验。
3. **浏览器不直连外部服务**：统一走 NocoBase server action 代理，避免 CORS、凭据暴露与 SSRF。
4. **侧载服务内网隔离**：OCR 与 LLM 容器只加入 docker network，不映射公网端口。
5. **两条使用路径**：表单按钮即时回填（同步，小文件）；工作流节点批处理（异步，大文件/多文件）。

---

## 1. 总体架构

```
┌──────────── 浏览器 ────────────┐
│ 表单：上传附件 + “识别”按钮     │
└───────────────┬───────────────┘
                │ /api/ocr:recognize (mode=text|json)
┌───────────────▼───────────────┐
│ NocoBase Server               │
│  plugin-ocr-filler            │
│  - getFileStream(附件)         │
│  - serverRequest(白名单)       │
│  - 字段映射 / 校验             │
└───────────────┬───────────────┘
                │ multipart /ocr 或 /invoice/parse
┌───────────────▼───────────────┐
│ OCR 侧载服务（内网）           │
│  router: XML / OFD / PDF-text / image │
│  RapidOCR (ONNXRuntime CPU)    │
│  PyMuPDF / ofdparser           │
│  规则抽取 + 校验               │
│  可选 → 轻量 LLM (llama.cpp)   │
└───────────────────────────────┘

工作流路径：
触发 → [OCR 识别节点] → [更新记录节点] → 完成
        ↑ 输出变量 $jobsMapByNodeKey.<key>.*
```

---

## 2. 识别路由（多路）

| 输入 | 判定 | 第一路径 | 回退路径 |
|---|---|---|---|
| `.xml` | 数电票 XML | ElementTree 解析 → JSON | — |
| `.ofd` | ZIP 容器 | 解压读内嵌 `original_invoice.xml` → JSON | OFD 文字层（`ofdparser`/`easyofd`）→ 规则；再转 PDF/图片 → OCR |
| `.pdf` | 检查文字层 | PyMuPDF `get_text("words")` → 规则 → JSON | 无文字层 → 逐页渲染 PNG → RapidOCR → 规则 |
| `.png/.jpg/.jpeg/...` | 图片 | RapidOCR → 规则 → JSON | LLM 结构化兜底 |

**不要对所有文件统一 OCR**：XML/OFD 内嵌 XML/PDF 文字层是毫秒级且零识别误差。

---

## 3. 侧载服务设计

### 3.1 技术栈（无 GPU）

- 基础镜像：`python:3.10-slim-bookworm`（x86_64，阿里云可拉取）
- OCR：`rapidocr_api`（FastAPI + Uvicorn，`POST /ocr`，multipart 字段 `image_file`，默认端口 9003）
  - v0.1.x → `rapidocr_onnxruntime`；v0.2.x → `rapidocr>=1,<3`
  - 模型默认约 15MB；用 `det_model_path`/`cls_model_path`/`rec_model_path` 切 PP-OCRv5 中文模型
- PDF：`pymupdf`
- OFD：`ofdparser`（输出坐标/文本，支持 OFD→PDF）或 `easyofd`；内嵌 XML 只需标准库 `zipfile`+`xml.etree`
- Web：`fastapi` + `uvicorn` + `python-multipart`，多 worker 用 gunicorn
- 资源：2–4 核 / 2–4GB 内存；ONNXRuntime CPU 原生 x86_64，**不需要 GPU**

### 3.2 API 契约

| 端点 | 说明 |
|---|---|
| `GET /health` | 健康检查 |
| `POST /ocr` | `image_file` 图片 → `{ text, boxes, elapsedMs }` |
| `POST /invoice/parse` | `file` + `mode=auto|text|json` → `{ text, json, route, warnings }` |

`invoice/parse` 响应：

```json
{
  "text": "识别全文",
  "route": "ofd-embedded-xml",
  "json": { "...": "见第 5 节 schema" },
  "warnings": []
}
```

限制：单文件 ≤20MB、PDF ≤50 页、超时 60s；超限 413/408。

### 3.3 安全

- 容器只加入 docker network `nocobase`，不映射公网端口
- 共享 token header（环境变量 `OCR_API_TOKEN`）
- NocoBase 侧 `SERVER_REQUEST_WHITELIST` 加入 `http://ocr-service:9003`
- 禁止客户端传入外部 URL；只允许附件引用（`collectionName+id` 或永久文件引用）

---

## 4. 轻量 LLM（仅用于 JSON 兜底）

### 4.1 选型

| 模型 | 体积(Q4_K_M) | 内存 | CPU 速度 | 用途 |
|---|---:|---:|---:|---|
| **Qwen3-1.7B** | ~1.2GB | ~2GB | 25–40 tok/s（4–8 核） | **首选**，中文 JSON 抽取更稳 |
| Qwen3-0.6B | ~0.5GB | ~1GB | 更快 | 简单字段、边缘场景 |

运行方式：`llama.cpp` 的 `llama-server`，OpenAI 兼容 `/v1/chat/completions`，
支持 `response_format: {type:"json_object", schema:{...}}` 的 **JSON Schema 约束输出**（等价 GBNF grammar）。
注意：已知问题——`$defs`/嵌套引用、thinking 模式开启时约束可能静默失效，需关闭 thinking 并在服务端再做一次 JSON Schema 校验。

### 4.2 使用策略（必须节流）

- **仅在规则抽取置信度低或版式未知时调用**，不是默认路径
- 输入只给“文本行 + 坐标 + schema”，不给图片（避免多模态大模型）
- Prompt：系统提示限定“只输出符合 schema 的 JSON，不得编造；无值填空字符串/0”
- 输出二次校验：金额等式、税率集合、日期格式；失败则写 `warnings` 并回退规则结果
- 容器同样内网隔离；模型文件构建镜像时预置，避免冷启动下载

### 4.3 端点

`POST /llm/structure`，body `{ text, boxes?, schema }` → `{ json, warnings }`；侧载服务内部调用 llama-server。

---

## 5. JSON Schema 与校验

### 5.1 目标结构

```json
{
  "schemaVersion": "1.0",
  "source": "xml|ofd-embedded-xml|pdf-text|ocr|llm",
  "invoiceType": "电子发票（普通发票）",
  "invoiceCode": "",
  "invoiceNumber": "24312000000012345678",
  "issueDate": "2026-11-26",
  "buyer": { "name": "", "taxId": "", "addressPhone": "", "bankAccount": "" },
  "seller": { "name": "", "taxId": "", "addressPhone": "", "bankAccount": "" },
  "items": [
    { "name": "", "spec": "", "unit": "", "quantity": "1", "unitPrice": "100.00",
      "amount": "100.00", "taxRate": "13%", "tax": "13.00" }
  ],
  "amountExclTax": "100.00",
  "taxAmount": "13.00",
  "amountInclTax": "113.00",
  "amountInWords": "壹佰壹拾叁元整",
  "checkCode": "",
  "drawer": "", "reviewer": "", "payee": "",
  "confidence": { "invoiceNumber": 0.99, "amountInclTax": 0.95 },
  "warnings": []
}
```

金额用字符串 + Decimal 语义，避免浮点误差。

### 5.2 抽取器

1. **XML extractor**：字段映射表（XPath → JSON path）配置化；独立 XML 与 OFD 内嵌 XML 共用。
2. **坐标规则 extractor**：全角→半角、去空格、日期归一；锚点正则（发票号/日期/价税合计/税号）；
   明细表按 y 聚类成行、x 聚类成列后映射。
3. **LLM extractor**：仅兜底，JSON Schema 约束输出。

### 5.3 校验层

- `amountExclTax + taxAmount == amountInclTax`
- 明细金额/税额合计 == 汇总字段
- 税率在合法集合；发票号长度/字符集、日期合法
- 失败写 `warnings` 并降低对应 `confidence`，不丢弃结果

---

## 6. NocoBase 插件一：表单“识别”按钮（plugin-ocr-filler）

### 6.1 目录

```
packages/plugins/@nocobase/plugin-ocr-filler/
  package.json, src/index.ts
  src/server/{index.ts,plugin.ts,actions/recognize.ts}
  src/client-v2/{index.tsx,plugin.tsx,models/OCRActionModel.tsx}
  src/locale/{en-US,zh-CN}.json
  client-v2.js / client-v2.d.ts / server.js / server.d.ts
```

### 6.2 Server action

`resourceManager.define({name:'ocr', actions:{recognize}})`，`acl.allow('ocr',['recognize'],'loggedIn')`。

```
POST /api/ocr:recognize
{ fileField: "attachment", targetField: "invoice_text", mode: "text|json", mapping?: {...} }
```

- 从 `ctx.formValues[fileField]` 取附件记录（或永久文件 URL）
- `PluginFileManagerServer.getFileStream(file)` 取流 → `FormData.append('file', stream, filename)`
- `serverRequest({ url: process.env.OCR_URL + '/ocr' 或 '/invoice/parse', ... })`
- 返回 `{ text }` 或 `{ json, warnings }`

### 6.3 Client action

- `OCRActionModel extends ActionModel`，`FormActionGroupModel.registerActionModels({ OCRActionModel })`
- `registerFlow({ key:'ocrRecognize', on:'click', steps:{ recognize } })`
- 配置参数：`fileField`（attachment/attachmentURL 字段）、`targetField`（文本字段，json 模式可为映射表）
- handler：
  ```ts
  const values = ctx.formValues ?? ctx.getFormValues();
  const res = await ctx.api.request({ url: '/ocr:recognize', method: 'post', data: {...} });
  await ctx.setFormValue(targetField, res.data.text, { source: 'system' });
  ```
  回退 `ctx.model.context.blockModel.context.setFormValue(...)`
- loading / `ctx.message.success/error`，错误 `ctx.exit()`

### 6.4 风险

- 写回用 `setFormValue` 而非 `model.setProps`（后者只改模型 props，可能与 FormValueRuntime 镜像冲突）
- `source:'system'` 可能被联动规则覆盖，必要时带 `linkageTxId`
- 非 main 数据源带 `X-Data-Source`

---

## 7. NocoBase 插件二：工作流节点（plugin-workflow-ocr-invoice）

### 7.1 目录（照抄 plugin-workflow-json-query 结构）

```
packages/plugins/@nocobase/plugin-workflow-ocr-invoice/
  src/server/{index.ts,Plugin.ts,OCRInstruction.ts}
  src/client-v2/{index.tsx,plugin.tsx,OCRInstruction.tsx,components/OCRFieldset.tsx}
  src/server/actions?（不需要新 API 时省略）
  src/locale/{en-US,zh-CN}.json
```

在 `presets/nocobase/package.json` 的 `dependencies` 与 built-in 列表注册（或 `APPEND_PRESET_BUILT_IN_PLUGINS`）。

### 7.2 Server instruction

```ts
export default class OCRInstruction extends Instruction {
  configSchema = Joi.object({ files: Joi.any(), mode: Joi.string(), mapping: Joi.any() });

  async run(node, prevJob, processor) {
    const cfg = processor.getParsedValue(node.config, node.id);
    // 1. 文件解析：复用 Files.resolvers → 附件记录数组；getFileStream 取流
    // 2. serverRequest 调 OCR 侧载（环境变量 URL/TOKEN）
    // 3. 返回结构化结果
    return { status: JOB_STATUS.RESOLVED, result: { invoiceNumber, amount, date, items } };
  }
}
```

注册：`workflow.registerInstruction('ocr-invoice', OCRInstruction)`（前后端 `type` 字符串必须一致）。

> 注意：仓库**没有** `ctx.createVariable`，也**没有** instruction 的 `getOptions` 接口；节点输出就是 `run()` 返回的
> `job.result`，由 `Processor.saveJob()` 写入 `jobResultsMapByNodeKey`。文档里 `JOB_STATUS.RESOVLED` 是拼写错误，
> 正确常量是 `RESOLVED`。

### 7.3 Client instruction

```tsx
export default class OCRInstruction extends Instruction {
  type = 'ocr-invoice';
  title = tExpr('OCR & Invoice Parsing');
  group = 'extended';
  FieldsetLoader = () => import('./components/OCRFieldset').then(m => ({ default: m.OCRFieldset }));
  async = true; // 长任务用 PENDING + resume，参考 RequestInstruction
  testable = true; // 需 server 实现 test(config)

  useVariables({ key, title, config }) {
    return { value: key, label: title, children: [
      { value: 'invoiceNumber', label: 'Invoice No.' },
      { value: 'amountInclTax', label: 'Amount' },
      { value: 'issueDate', label: 'Date' },
      { value: 'items', label: 'Line items' },
    ] };
  }
}
```

注册：`workflow.registerInstruction('ocr-invoice', OCRInstruction)`。

### 7.4 配置表单

- 文件输入：`WorkflowVariableInput`，`variableOptions={{ types: [isRequestFileVariableMatch] }}`
  （`isRequestFileVariableMatch` 来自 `plugin-workflow-request/src/client-v2/constants.ts`）
- 或三元组 `files: [{ type:'attachments'|'file_id'|'file_url', value, collection? }]`，
  复用 `plugin-ai` 的 `FileInputs.tsx` + server `Files.resolvers`
- 字段名必须 `name={['config', ...]}`（NodeConfigDrawer 决定）
- 输出映射：`Form.List`（照抄 `JSONQueryFieldset.tsx`）
- 长任务：`server` 用 `saveJob(PENDING) → processor.exit() → 后台请求 → workflow.resume(job)`

### 7.5 下游回填

用现有「更新记录」节点，字段值选：

```
{{$jobsMapByNodeKey.<ocr节点key>.invoiceNumber}}
{{$jobsMapByNodeKey.<ocr节点key>.amountInclTax}}
{{$jobsMapByNodeKey.<ocr节点key>.items}}
```

对象数组变量路径不能写索引（会被扁平化）。

### 7.6 安全 / 权限

- 工作流节点 CRUD/测试权限由 snippet 覆盖，新 instruction 不需新增 ACL
- 若新增自定义 API（健康检查等），自己 `acl.registerSnippet`/`acl.allow`
- API Key 只从 `process.env`/`$env` 读，不写 `flow_nodes.config`
- 外部 URL allowlist + 文件大小/超时限制，防 SSRF

---

## 8. 部署拓扑（阿里云，无 GPU）

```yaml
services:
  nocobase:        # 现有镜像，端口 13011
    environment:
      OCR_URL: http://ocr-service:9003
      SERVER_REQUEST_WHITELIST: http://ocr-service:9003
  ocr-service:     # 本方案侧载，内网，不映射端口
    build: ./ocr-service
    environment:
      OCR_API_TOKEN: ...
      DET_MODEL_PATH / REC_MODEL_PATH: ...
  llm-service:     # 可选，内网
    build: ./llm-service
    command: llama-server -m /models/qwen3-1.7b-Q4_K_M.gguf --port 8081 --no-webui
```

Alibaba Cloud Linux 3 注意：
- 用容器避免 dnf/Python 版本差异；Docker CE 通过 `dnf config-manager` 安装
- x86_64 ONNXRuntime CPU wheel 正常；无需 GPU
- 2–4 核 / 2–4GB 内存即可；LLM 节点另加 ~2GB

---

## 9. 实施顺序与工作量

| 阶段 | 内容 | 工作量 |
|---|---|---:|
| 1 | OCR 侧载服务：路由 + RapidOCR + PyMuPDF + OFD + 规则抽取/校验 + API | 2–3 天 |
| 2 | 轻量 LLM 兜底：llama.cpp + Qwen3-1.7B + schema 约束 + 二次校验 | 1–2 天 |
| 3 | `plugin-ocr-filler`：server action + 表单按钮 + 字段回填 | 2–3 天 |
| 4 | `plugin-workflow-ocr-invoice`：instruction + 表单 + 变量 + 更新记录验证 | 2–3 天 |
| 5 | 真实发票样本回归（PDF 文字层/OFD/图片/多页/异常文件）+ NocoBase E2E | 1–2 天 |

合计约 **8–13 人天**；阶段 1–3 可先交付“上传 → 识别 → 回填文字/JSON”，阶段 4–5 补齐批处理与可靠性。

---

## 10. 风险清单

| 风险 | 缓解 |
|---|---|
| OFD 内嵌 XML 不是所有票都有 | 降级 OFD 文字层 → OCR |
| 票种字段结构不同 | 映射表配置化，按 invoiceType 选择 |
| PDF 文字层坐标混乱 | 优先按关键词锚点，表格按坐标聚类 |
| OCR 输出空格/换行噪音 | 归一化层统一处理 |
| LLM 编造数字 | JSON Schema 约束 + 金额等式校验 + 低置信度人工复核 |
| 长 PDF 阻塞 | >10 页走工作流异步节点 |
| 联动覆盖回填 | `source:'system'`，必要时 linkageTxId |
| 敏感数据外发 | 全部本地内网侧载，禁止云 OCR/云 LLM（除非授权） |
| 数字签名验签 | 需税务根证书，独立需求，不在本期 |

---

## 11. 验收标准

1. XML / OFD（内嵌 XML）/ 带文字层 PDF / 图片 四类样本各 5 份，字段抽取正确率 ≥95%
2. PDF 文字层走 `route=pdf-text`，不调用 OCR（日志可证）
3. 图片走 `route=ocr`，单页 ≤2s（4 核）
4. 金额等式校验失败时返回 `warnings` 且不写库
5. 表单按钮一次点击完成识别与回填，无 console error
6. 工作流：附件 → OCR 节点 → 更新记录节点，下游变量可正确引用
7. 无公网端口暴露；`SERVER_REQUEST_WHITELIST` 生效；API Key 不在前端配置
