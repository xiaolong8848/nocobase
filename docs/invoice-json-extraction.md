# 电子发票 JSON 抽取实现方案

> 日期：2026-11-26
> 环境：阿里云 ECS / Alibaba Cloud Linux 3 / 无 GPU / Docker
> 补充自 `docs/rapidocr-invoice-assessment.md`

## 1. 核心原则：格式优先级

数电票提供 **XML / PDF / OFD** 三种版式，其中 **只有带数字签名的 XML 是符合入账要求的原始数据**；
PDF/OFD 本质是人看的展示文件。因此抽取优先级应为：

| 输入 | 首选抽取方式 | 兜底 |
|---|---|---|
| **XML** | 直接解析 XML 标签 → JSON（准确率最高） | — |
| **OFD** | 解压 ZIP，读取内嵌发票 XML（常见路径 `Doc_0/Attachs/original_invoice.xml`）→ JSON | OFD 文字层解析（`ofdparser` / `easyofd`）→ 规则抽取；再兜底转 PDF/图片走 OCR |
| **PDF** | PyMuPDF `get_text("words")` 取文字+坐标 → 锚点/正则/表格行聚类 → JSON | 无文字层才转图片走 RapidOCR → 规则 |
| **图片** | RapidOCR → 文本行+坐标 → 规则 → JSON | LLM 结构化兜底 |

**不要一上来就 OCR**：OFD 内嵌 XML 和 PDF 文字层可以直接拿到精确字段，毫秒级且无识别误差。

## 2. 目标 JSON Schema（建议）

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
    { "name": "", "spec": "", "unit": "", "quantity": "1", "unitPrice": "100.00", "amount": "100.00", "taxRate": "13%", "tax": "13.00" }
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

金额统一用**字符串 + Decimal 语义**，避免浮点误差。

## 3. 抽取管线

```
输入文件 → 格式识别 → 路由 → 原始文本/坐标 → 字段抽取器 → 归一化 → 校验 → JSON
```

### 3.1 字段抽取器

1. **XML extractor**：`xml.etree.ElementTree` + 命名空间处理；字段映射表配置化（XPath → JSON path）。
   内嵌 XML 与独立 XML 共用同一套映射。
2. **坐标规则 extractor**（PDF 文字层 / OFD 文字层 / OCR 共用）：
   - 归一化：全角→半角、去空格/换行、日期统一 `YYYY-MM-DD`
   - 锚点正则：`发票号码[:：]?\s*(\d{8,20})`、`开票日期[:：]?\s*(\d{4}年\d{1,2}月\d{1,2}日)`、
     `价税合计.*?[¥￥]?\s*([\d,]+\.\d{2})`、纳税人识别号 `9[0-9A-Z]{17}` 等
   - 明细表：按 `y` 坐标聚类成行、按 `x` 聚类成列，再按列语义映射（名称/规格/数量/单价/金额/税率/税额）
3. **LLM 结构化兜底**：当规则命中率低或版式未知时，把文本+坐标送给模型，
   用 JSON Schema / function calling 强制输出，再用校验层兜底（模型可能编造数字）。

### 3.2 校验层（必须有）

- `amountExclTax + taxAmount == amountInclTax`（Decimal 精确到分）
- 明细行金额合计 == `amountExclTax`，税额合计 == `taxAmount`
- 税率必须在合法集合（0/1/3/5/6/9/13% 等）
- 发票号码长度/字符集、日期合法性
- 校验失败写入 `warnings`，并降低对应字段 `confidence`，不直接丢弃结果

### 3.3 输出契约

侧载服务返回：

```
POST /invoice/parse
multipart: file
→ { "text": "全文", "json": { ...schema... }, "route": "pdf-text|xml|ofd-embedded-xml|ocr|llm", "warnings": [] }
```

同时保留原有 `POST /ocr` 纯文字接口，前端可选择“只回填文字”或“回填结构化 JSON”。

## 4. 阿里云无 GPU 部署

- Alibaba Cloud Linux 3 可用 Python 3.12（AI 版），但**建议全部放容器**，避免 OS 包差异：
  基础镜像 `python:3.10-slim-bookworm`（x86_64）
- 依赖：`rapidocr_api`（或 `rapidocr_onnxruntime`）、`pymupdf`、`ofdparser`/`easyofd`、
  `fastapi`、`uvicorn`、`python-multipart`
- OFD 内嵌 XML 解析只需标准库 `zipfile` + `xml.etree`，不依赖重型 OFD 库
- ONNXRuntime CPU 在 x86_64 上原生可用，**不需要 GPU**
- 资源建议：2–4 核 / 2–4GB 内存；多worker 用 gunicorn + uvicorn workers
- 安全：容器只加入内网 docker network，不映射公网；`SERVER_REQUEST_WHITELIST` 放行服务名

## 5. 模块划分（侧载服务）

```
ocr-service/
  app/main.py                 # FastAPI: /ocr, /invoice/parse, /health
  app/router.py               # 格式识别与路由
  app/extractors/xml.py       # XML / OFD 内嵌 XML
  app/extractors/coords.py    # PDF/OFD/OCR 坐标规则
  app/extractors/llm.py       # LLM 兜底（可选）
  app/normalize.py            # 全角/日期/Decimal
  app/validate.py             # 金额校验、字段置信度
  app/schema.py               # Pydantic 模型
  Dockerfile
```

## 6. 与 NocoBase 的对接

沿用 `docs/ocr-feature-analysis.md` 的插件方案，server action 增加 `mode` 参数：

- `mode=text`：返回纯文字，回填一个文本字段
- `mode=json`：返回结构化 JSON，前端按配置把字段映射到多个表单栏位
  （可复用 `FieldAssignEditor` 做“JSON 字段 → 表单字段”映射）

## 7. 风险

- OFD 内嵌 XML 并非所有票都有；缺失时降级到文字层/OCR。
- 不同票种（普票/专票/数电票/铁路电子客票）字段结构不同，映射表需可扩展。
- 坐标规则受版式变化影响；保留 LLM 兜底与人工复核。
- 数字签名校验：XML 的签名验签可做真伪判断，但需税务根证书，属于独立需求。
- 敏感发票数据必须留在内网侧载服务，不走云 OCR/云 LLM（除非用户明确授权）。
