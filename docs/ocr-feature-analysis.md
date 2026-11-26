# 文件 OCR 识别回填功能分析

> 日期：2026-11-26
> 目标：用户上传 PDF/图片 → 点击“识别”→ OCR 侧载服务返回文字 → 回填到指定文本栏位
> 本文为功能/架构分析，不含代码改动

## 0. 本机环境

Apple Silicon **arm64**，10 核 / 24GB RAM，**无 NVIDIA GPU**；Docker Desktop 12GB 内存。
这决定了 GPU 方案不可用、官方 x86 Docker 镜像不能直接跑。

## 1. PaddleOCR 部署需求分析

### 1.1 官方能力

PaddleOCR 3.x（PP-OCRv5/PP-StructureV3）：

- Python 3.8–3.12，`paddlepaddle==3.2/3.3` CPU 或 GPU，
  `paddleocr[doc-parser]`，服务端用 `paddlex --serve --pipeline OCR`（FastAPI + Uvicorn，默认 8080）
- CPU 高性能推理官方支持 **Linux x86-64**；macOS / Apple Silicon 通过 PyPI arm64 wheel 可跑 CPU
- Linux aarch64 的 PaddlePaddle wheel 仅到 3.2.x，需锁版本；官方高性能 Docker 镜像以 x86-64 为主
- GPU 需 NVIDIA 驱动 ≥450.80.02 + CUDA 11.8/12.0；PP-OCRv5 server 显存峰值约 4GB、均值约 3GB
- CPU 推理建议 4 核 / 8GB RAM；模型首次自动下载到 `~/.paddlex/official_models`（几十 MB 到数百 MB）
- 社区打包的 PaddleOCR API 镜像约 **2.26GB**（含运行时与模型）

### 1.2 对本机的结论

- **可行但偏重**：CPU 版可在 arm64 上跑，但需自建镜像或用宿主机 Python 安装；无 GPU 时多页 PDF 吞吐有限。
- **官方 x86 镜像不可用**，必须自建 aarch64 镜像（锁 paddlepaddle 3.2.0）或原生安装。
- 若后续要高并发/大批量 PDF，必须加 GPU 机器，属于硬件升级项。

### 1.3 替代方案对比

| 方案 | CPU/arm64 | 模型体积 | 单页速度 | 中文准确率 | 部署难度 | 适用 |
|---|---|---|---|---|---|---|
| **RapidOCR + ONNXRuntime** | ✅ 原生 arm64 | ~15 MB | ~100–300 ms | 良好（PP-OCRv5 ONNX） | ★ 低，`rapidocr_api` 自带 FastAPI | **本机首选** |
| PaddleOCR 3.x CPU | ✅ 需 aarch64 wheel | 数十~数百 MB | 约 0.5–2 s | 最佳 | ★★★ 中高 | 精度优先 |
| PaddleOCR-VL | CPU 可跑但重 | GB 级 | 秒级+ | 最高（文档解析） | ★★★★ 高 | GPU/大内存专用 |
| Tesseract 5 | ✅ | 小 | 快 | 中文一般 | ★ 低 | 仅简单印刷体 |
| 云 OCR（百度/阿里/PaddleOCR hosted） | — | 0 | 网络延迟 | 高 | ★ 低 | 数据可外发、量小 |

**建议**：本机用 **RapidOCR 侧载服务**作为默认；保留 `OCR_ENGINE=paddleocr` 开关以便换到 PaddleOCR CPU/远程 GPU 服务。两者对外 API 契约一致，业务侧无需改动。

## 2. 侧载服务设计

### 2.1 形态

独立容器 `ocr-service`，加入 Docker network `nocobase`，**不映射公网端口**，仅容器内 `http://ocr-service:8080` 可见。

### 2.2 API 契约

```
POST /ocr
Content-Type: multipart/form-data
  file: <pdf|png|jpg>
  language: zh | en（可选，默认 zh）
→ 200 {
    "text": "识别出的全文",
    "pages": [{"page":1,"text":"..."}],
    "elapsedMs": 1234
  }
GET /health → {"status":"ok"}
```

- PDF：PyMuPDF 逐页渲染为图片再 OCR，按页拼接文本
- 限制：单文件 ≤ 20MB、≤ 50 页、超时 60s；超限返回 413/408
- 安全：仅内网、共享 token header、无公网映射；服务不访问外网

### 2.3 镜像与依赖

- RapidOCR：`python:3.10-slim-bookworm` + `rapidocr_onnxruntime` + `rapidocr_api` + `pymupdf` + `fastapi`/`uvicorn`
- PaddleOCR 可选镜像：`python:3.10-slim-bookworm` + `paddlepaddle==3.2.0`（aarch64）+ `paddleocr[doc-parser]` + `paddlex`
- 模型在镜像构建时预下载，避免冷启动联网

## 3. 用户上传文件走侧载服务 API

**不要浏览器直连 OCR 服务**（CORS、凭据暴露、无法做 SSRF 防护）。链路：

```
浏览器 → NocoBase /api/ocr:recognize → 服务端取文件流 → OCR 侧载 /ocr → 返回文字 → 写回字段
```

服务端步骤（plugin-ocr-filler）：

1. 前端只传文件引用 `{collectionName, id}` 或永久文件 URL，**不传目标 URL**
2. 服务端按 `id + collectionName` 查附件记录，优先用 `PluginFileManagerServer.getFileStream(file)` 取本地流；
   仅外部 URL 才用 `serverRequest` 下载
3. `FormData.append('file', stream, filename)`，调用 `process.env.OCR_URL`（默认 `http://ocr-service:8080/ocr`）
4. `serverRequest` 受 `SERVER_REQUEST_WHITELIST` 约束，需加入 `ocr-service:8080`
5. 返回 `{ text, pages }`，错误统一转换为前端可展示信息

## 4. 识别按钮与字段回填

### 4.1 前端接入点（已定位）

- 表单动作基类：`ActionModelCore`（`dispatchEvent('click')`）
- 动作组：`FormActionGroupModel.registerActionModels({ OCRActionModel })`
- 字段选择器 UI：`FieldAssignEditor` / `fieldAssignOptions`
- 写回字段：`ctx.formValues` + `ctx.setFormValue(path, value, {source:'system'})`，
  回退 `ctx.model.context.blockModel.context.setFormValue(...)`
- 文件字段值：attachment 字段为文件记录对象/数组；attachmentURL 为 URL 字符串

### 4.2 最小插件

```
packages/plugins/@nocobase/plugin-ocr-filler/
  package.json, src/index.ts
  src/server/{index.ts,plugin.ts,actions/recognize.ts}
  src/client-v2/{index.tsx,plugin.tsx,models/OCRActionModel.tsx}
  src/locale/{en-US,zh-CN}.json
  client-v2.js / client-v2.d.ts / server.js / server.d.ts
```
并在 `packages/presets/nocobase/package.json` 的 `dependencies` / `builtIn` 注册。

### 4.3 按钮配置

`OCRActionModel.registerFlow({ key:'ocrRecognize', on:'click', steps:{ recognize } })`：

- `fileField`：从当前表单字段中选 `attachment` / `attachmentURL`
- `targetField`：从当前表单字段中选文本/长文本字段
- handler：读 `ctx.formValues[fileField]` → `ctx.api.request('/ocr:recognize')` →
  `await ctx.setFormValue(targetField, text, {source:'system'})` → loading / 成功失败提示

## 5. 风险与约束

| 风险 | 说明 / 缓解 |
|---|---|
| 识别准确率 | 复杂版式/表格/手写体可能错；保留人工校对，按钮旁给“结果预览+可编辑” |
| 长 PDF 阻塞 | 同步请求可能超时；>10 页改异步任务 + 通知 |
| 字段回写被联动覆盖 | 使用 `source:'system'`，必要时带 `linkageTxId` |
| 文件访问 | 非 main 数据源要带 `X-Data-Source`；相对 URL 不要直接传 |
| SSRF | 服务端禁止前端覆盖 OCR URL；白名单 + 协议校验 |
| 硬件 | 本机无 GPU；高并发需 GPU 机器或云 OCR |
| 合规 | PDF/图片含敏感信息时，不能外发云 OCR，必须本地侧载 |

## 6. 工作量与顺序

1. **侧载服务**：OCR API + PDF 支持 + Dockerfile + compose 接入（1–2 天）
2. **NocoBase 插件**：server action + client action + 字段选择 UI + i18n（2–3 天）
3. **验证**：中文/英文图片、单页/多页 PDF、空文件、超限文件、回填与联动回归（1 天）
4. 可选：PaddleOCR 引擎开关、异步任务、结果结构化（表格/字段级抽取）

## 7. 结论

本机环境下 **PaddleOCR CPU 可部署但偏重**，推荐 RapidOCR 作为默认侧载引擎并保留 PaddleOCR 开关；
业务集成走“NocoBase server action 代理 + 表单 action 回填”，避免在浏览器直连外部服务。
该功能与现有表格性能优化互不冲突，可作为独立插件实施。
