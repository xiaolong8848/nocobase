# RapidOCR 用于中国电子发票的可行性与部署需求

> 日期：2026-11-26
> 补充自 `docs/ocr-feature-analysis.md`

## 1. 结论

**可以，但只解决“文字识别”，不解决“发票字段结构化”。**

- 对**图片型发票、扫描件、截图**：RapidOCR（ONNXRuntime + PP-OCRv5/PP-OCRv4 中文模型）
  可稳定识别中文文字，公开实测中财务票据字段命中率可与 PP-OCRv6 打平；CPU 单页约 **0.6s**
  （PaddleOCR CPU 约 7s），输出可能含空格需清洗。
- 对**中国电子发票（数电票）**：
  - **PDF 版**：很多带文字层，直接用 PyMuPDF 抽取文字坐标比 OCR 更快更准；只有图片型 PDF 才需要 OCR。
  - **OFD 版**：OFD 是 ZIP+XML 格式，RapidOCR **不能直接读**，需要 OFD 解析器或先转 PDF/图片。
  - 字段抽取（发票号码、开票日期、金额、税额、购销方、明细表）需要自己写规则/锚点正则，或接 LLM 做结构化；
    RapidOCR 本身只返回文本行和坐标。

**建议架构**：`PDF 文字层优先 → 无文字层再 OCR → 字段规则/LLM 结构化`，三层降级。

## 2. RapidOCR 部署需求

### 2.1 软件

| 项 | 要求 |
|---|---|
| Python | 3.10（官方 Docker 基于 `python:3.10-slim-bookworm`） |
| 核心包 | `pip install rapidocr_api`（v0.1.x 依赖 `rapidocr_onnxruntime`；v0.2.x 依赖 `rapidocr>=1,<3`） |
| PDF 支持 | 需加 `pymupdf`（PDF 逐页渲染为图片后送 OCR） |
| 推理引擎 | ONNXRuntime CPU（默认），无需 GPU；arm64 原生支持 |
| 模型 | 默认约 **15 MB**；可用 `det_model_path` / `cls_model_path` / `rec_model_path` 环境变量换成 PP-OCRv5 模型（更大但更准） |
| 服务 | `rapidocr_api -ip 0.0.0.0 -p 9003 -workers 2`（FastAPI + Uvicorn） |
| API | `POST /ocr`，multipart 字段 `image_file`，或 base64；`GET /docs` |
| 并发 | `rapidocr_api` 是单进程 FastAPI 包装，不处理多进程并发；生产用 gunicorn/多 worker |

### 2.2 硬件（本机 arm64 / 24GB / 10 核 / 无 GPU）

- **CPU**：2–4 核即可；单页约 0.6s，批量建议 4 核以上
- **内存**：默认小模型约 1–2GB；PP-OCRv5 server 模型建议 2–4GB
- **磁盘**：镜像比 PaddleOCR 显著小（PaddleOCR API 镜像约 2.26GB；RapidOCR 镜像主要就是 Python + ONNXRuntime + 模型）
- **GPU**：不需要；ONNXRuntime GPU 对动态形状 OCR 反而常更慢

### 2.3 最小 Dockerfile 思路

```
FROM python:3.10-slim-bookworm
RUN pip install rapidocr_api pymupdf
ENV det_model_path=... rec_model_path=...   # 可选，使用 PP-OCRv5 中文模型
EXPOSE 9003
CMD ["rapidocr_api", "-ip", "0.0.0.0", "-p", "9003", "-workers", "2"]
```

注意：官方 `rapidocr_api` 的 `/ocr` **只接受图片**。PDF 支持要在我们自己的包装层做：
`PyMuPDF` 逐页渲染为 PNG → 调 `/ocr` → 合并 `pages[].text`。如需 OFD，另加 OFD→PDF 转换或解析。

## 3. 与 PaddleOCR 的取舍

| 维度 | RapidOCR | PaddleOCR CPU |
|---|---|---|
| 中文印刷发票识别 | 良好，字段命中率高 | 最佳 |
| CPU 单页 | ~0.6s | ~7s（参考实测） |
| 显存/GPU | 不需要 | 高并发需要 GPU |
| 模型/镜像 | ~15MB 起、镜像小 | 模型数十~数百MB、镜像约 2.26GB |
| arm64 部署 | 原生支持 | 需 aarch64 wheel（锁 3.2.x）或自建镜像 |
| 结构化抽取 | 无，需自写 | PP-ChatOCRv4 / PP-StructureV3 提供管线 |

**结论**：本机环境优先 RapidOCR；若后续对复杂版式/手写/表格发票准确率不满意，再切 PaddleOCR CPU 或加 GPU。

## 4. 发票结构化建议

1. **PDF 文字层**：`page.get_text("dict")` 直接拿文本和坐标，按关键字锚点抽取字段；速度毫秒级。
2. **OCR 文本行**：用关键字 + 正则，如
   - 发票号码：`发票号码[:：]?\s*(\d{8,20})`
   - 开票日期：`开票日期[:：]?\s*(\d{4}年\d{1,2}月\d{1,2}日)`
   - 价税合计：`价税合计.*?[¥￥]?\s*([\d,]+\.\d{2})`
3. **明细表**：按坐标聚类行/列，或交给轻量 LLM 做 JSON 结构化。
4. **校验**：金额 + 税额 = 价税合计；发票号码校验位/长度校验。
5. **人工复核**：返回预览，用户确认后再回填字段。

## 5. 风险

- OFD 格式无法直接 OCR；需额外转换链路。
- RapidOCR 输出含空格/换行噪音，需归一化。
- 版式差异大（不同省份/数电票模板），正则需要持续维护。
- 敏感发票数据不要走云 OCR；本地侧载满足合规。
