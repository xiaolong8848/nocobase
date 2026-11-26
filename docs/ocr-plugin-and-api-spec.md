# OCR 功能：NocoBase 插件职责与 API 通信规格

> 日期：2026-11-26
> 配套：`docs/ocr-invoice-complete-solution.md`、`docs/cloud-llm-integration.md`

## 0. 通信方向（关键）

**侧载服务不调用 NocoBase API**。通信是单向的：

```
浏览器 → NocoBase Server API → OCR 侧载服务 → （低置信度时）云端 LLM
```

侧载服务只暴露 `POST /ocr`、`POST /invoice/parse`、`GET /health`，
无 NocoBase 凭据、无数据库访问、无公网端口。NocoBase 侧持有文件访问权与业务权限。

---

## 1. 插件一：`plugin-ocr-filler`（表单“识别”按钮）

### 1.1 功能清单

| # | 功能 | 实现位置 |
|---|---|---|
| 1 | 表单动作区新增“识别”按钮 | `OCRActionModel extends ActionModel`，`define({label:'OCR 识别'})` |
| 2 | 注册到表单动作组 | `FormActionGroupModel.registerActionModels({ OCRActionModel })` |
| 3 | 配置“源文件字段 / 目标字段” | `registerFlow({key:'ocrRecognize', on:'click', steps:{recognize}})` + `FieldAssignEditor` |
| 4 | 读取附件字段值 | `ctx.formValues ?? ctx.getFormValues()` |
| 5 | 调用后端代理 API | `ctx.api.request({url:'/ocr:recognize', method:'post', data})` |
| 6 | 回填字段 | `ctx.setFormValue(targetField, text, {source:'system'})`，回退 block context |
| 7 | 交互反馈 | `ctx.model.setProps('loading', ...)`、`ctx.message.success/error`、错误 `ctx.exit()` |
| 8 | JSON 模式字段映射 | `mode=json` 时按 `mapping` 把 JSON 字段写入多个表单栏位 |
| 9 | i18n | `src/locale/{en-US,zh-CN}.json`，`tExpr` / `useT` |
| 10 | 默认启用 | `presets/nocobase/package.json` 的 `dependencies` + `builtIn` |

### 1.2 Server action

`src/server/plugin.ts`：

```ts
this.app.resourceManager.define({
  name: 'ocr',
  actions: { recognize },
});
this.app.acl.allow('ocr', ['recognize'], 'loggedIn');
```

`recognize(ctx)`：

1. 从 `ctx.action.params` 读 `fileField / targetField / mode / mapping`
2. 从表单值或附件记录取文件引用：`{collectionName, id}` 或永久文件 URL
3. 取流：`PluginFileManagerServer.getFileStream(file)`
4. 构造 `FormData.append('file', stream, filename)`
5. `serverRequest({ url: process.env.OCR_URL + '/invoice/parse', method:'POST', headers:{'X-API-Key':...}, timeout:60000 })`
6. `ctx.body = { text, json, warnings }`

### 1.3 请求/响应示例

浏览器 → NocoBase：

```http
POST /api/ocr:recognize
{ "fileField": "invoice_file", "targetField": "invoice_text", "mode": "text" }
```

NocoBase → 侧载：

```http
POST http://ocr-service:9003/invoice/parse
X-API-Key: <shared-secret>
Content-Type: multipart/form-data
file=@invoice.pdf
mode=auto
```

侧载 → NocoBase：

```json
{ "text": "...", "json": { "invoiceNumber": "...", "amountInclTax": "113.00" },
  "route": "pdf-text", "warnings": [] }
```

---

## 2. 插件二：`plugin-workflow-ocr-invoice`（工作流节点）

### 2.1 功能清单

| # | 功能 | 实现位置 |
|---|---|---|
| 1 | 注册自定义 instruction（前后端同 type `ocr-invoice`） | `workflow.registerInstruction('ocr-invoice', OCRInstruction)` |
| 2 | 节点配置：文件输入 + 输出字段映射 | `FieldsetLoader` → `OCRFieldset` |
| 3 | 变量引用上游附件 | `WorkflowVariableInput` + `isRequestFileVariableMatch` |
| 4 | 三种文件形态 | `files:[{type:'attachments'\|'file_id'\|'file_url', value, collection?}]` + `Files.resolvers` |
| 5 | 调侧载服务 | `serverRequest`，URL/KEY 从环境变量读 |
| 6 | 输出变量声明 | client `useVariables().children`（invoiceNumber/amount/date/items…） |
| 7 | 异步长任务 | `saveJob(PENDING) → processor.exit() → 后台请求 → workflow.resume(job)` |
| 8 | 结果供下游使用 | `{{$jobsMapByNodeKey.<nodeKey>.invoiceNumber}}` + 「更新记录」节点 |
| 9 | 节点测试按钮 | server `test(config)` + client `testable=true` |
| 10 | i18n / ACL | locale 文件；节点权限由 workflow snippet 覆盖 |

### 2.2 Server instruction 核心

```ts
export default class OCRInstruction extends Instruction {
  configSchema = Joi.object({ files: Joi.any(), mode: Joi.string(), mapping: Joi.any() });

  async run(node, prevJob, processor) {
    const cfg = processor.getParsedValue(node.config, node.id);
    const files = await Files.resolvers(cfg.files);          // 统一成附件记录数组
    const results = [];
    for (const file of files) {
      const stream = await pluginFileManager.getFileStream(file);
      results.push(await callOcrService(stream, file.filename, cfg.mode));
    }
    return { status: JOB_STATUS.RESOLVED, result: mergeResults(results) };
  }
}
```

注意：仓库无 `ctx.createVariable`，无 instruction 的 `getOptions`；
输出就是 `run()` 返回的 `job.result`，由 `Processor.saveJob()` 写入 `jobResultsMapByNodeKey`。
常量是 `JOB_STATUS.RESOLVED`（文档里的 `RESOVLED` 是拼写错误）。

### 2.3 Client instruction 核心

```tsx
export default class OCRInstruction extends Instruction {
  type = 'ocr-invoice';
  title = tExpr('OCR & Invoice Parsing');
  group = 'extended';
  async = true;
  FieldsetLoader = () => import('./components/OCRFieldset').then(m => ({default: m.OCRFieldset}));
  useVariables({key, title}) {
    return { value: key, label: title, children: [
      {value:'invoiceNumber', label:'Invoice No.'},
      {value:'amountInclTax', label:'Amount'},
      {value:'issueDate', label:'Date'},
      {value:'items', label:'Line items'},
    ]};
  }
}
```

表单字段必须 `name={['config', ...]}`（NodeConfigDrawer 约定）。

---

## 3. 侧载服务与 NocoBase 的通信细节

### 3.1 网络与发现

- `ocr-service` 容器加入 docker network `nocobase`，服务名即主机名 `ocr-service`
- **不映射宿主端口**；只有 NocoBase 容器可访问
- NocoBase 环境变量：`OCR_URL=http://ocr-service:9003`、`OCR_API_KEY=<secret>`
- `SERVER_REQUEST_WHITELIST=http://ocr-service:9003`（`serverRequest` 默认拒绝私网地址，必须放行）

### 3.2 鉴权与权限

- 侧载校验 `X-API-Key`，失败 401
- NocoBase 侧 `acl.allow('ocr',['recognize'],'loggedIn')`，未登录不能调用
- 前端不能传 OCR URL / API Key；只能传文件引用与字段配置
- 工作流同理：节点的 config 里不能含密钥，从 `$env` / 服务端环境变量读

### 3.3 文件传递

- 前端传**引用**而非文件字节（避免大 body / 越权）
- 服务端按 `collectionName + id` 查附件记录 → `getFileStream()` → multipart
- 永久文件 URL 用 `parsePermanentFileReference()` 解析；外部 URL 需白名单+SSRF 校验
- 非 main 数据源要带 `X-Data-Source`

### 3.4 错误处理

| 侧载状态 | NocoBase 行为 |
|---|---|
| 200 + warnings | 正常返回，前端提示“识别完成但有警告” |
| 400/413/408 | 转为业务错误文案（格式/超限/超时） |
| 401/403 | 配置错误，记录日志，提示管理员 |
| 网络失败 | 回退规则结果（若有）或明确报错，不写库 |

### 3.5 云端 LLM 的出网位置

只有 `ocr-service` 会访问 DashScope；NocoBase 不接触云端 LLM，也不持有其 key。
（见 `docs/cloud-llm-integration.md`）

---

## 4. 两个插件的边界

| 维度 | plugin-ocr-filler | plugin-workflow-ocr-invoice |
|---|---|---|
| 触发 | 表单按钮点击 | 工作流执行 |
| 文件来源 | 当前表单字段 | 上游变量（附件/file_id/file_url） |
| 输出去向 | 当前表单字段 | 下游节点变量 → 更新记录 |
| 同步性 | 同步（≤20MB/50 页） | 可异步（PENDING + resume） |
| 是否依赖 workflow | 否 | 是 |
| 共用 | 同一个 `ocr-service`、同一份 JSON schema 与校验逻辑 | |

建议先做 `plugin-ocr-filler`，验证侧载与回填链路；再做工作流插件。
