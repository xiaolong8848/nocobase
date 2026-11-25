# 多对一关系字段下的 V2 表格性能验证

> 日期：2026-11-25
> 环境：Docker 容器 `nocobase-perf-v2` / 13011，库 `nocobase_perf_docker`，镜像 `nocobase-perf:v2.2.53-optimized`

## 测试数据

在 `perf_table`（4998 行）上新增 **8 个 belongsTo（m2o）字段**，每个指向一个独立集合，
目标集合各 5 行数据：

| 字段 | 目标集合 | 中文名 |
|---|---|---|
| currency | perf_currencies | 采购币种 |
| country | perf_countries | 国别 |
| regionRef | perf_regions | 销售区域 |
| supplier | perf_suppliers | 供应商 |
| paymentTerm | perf_payment_terms | 付款方式 |
| shippingMethod | perf_shipping_methods | 运输方式 |
| department | perf_departments | 归属部门 |
| warehouse | perf_warehouses | 发货仓库 |

- 外键 `xxxId` 已按 `1 + (id % 5)` 填满 4998 行
- 目标集合设置 `options.titleField = 'name'`
- V2 表格列通过 `flowModels:save` 增加 8 个 `TableColumnModel`，每个带
  `subModels.field = DisplayTextFieldModel`（指向目标集合的 `name` 字段），
  并在 `tableColumnSettings.fieldNames.label` 指定 `name`
- 8 列均已确认有值（CNY / 中国 / 华东 / 供应商A / 电汇 / 空运 / 销售部 / WH-01）

## 实测结果对比

| 指标 | 无关系字段（基线） | 8 个 m2o 关系字段 |
|---|---|---|
| 首屏 DCL / load | 321 / 425 ms | **602 / 672 ms** |
| 表格 rows / cells | 50 / 650 | 50 / **1,050**（+61%） |
| DOM 节点 | 5,135 | **7,986**（+55%） |
| 单行勾选 long task | 0 ms | 0 ms（3 次中 1 次 61 ms） |
| 全选 50 行 long task | 0 ms | **0 ms** |
| hover 预取 | 2 请求 | 2 请求 |
| 预取后 click → 可见 | 20 ms / 0 请求 | **74 ms / 0 请求** |
| `perf_table:list` 服务端 cost | median 15 ms | **median 14 ms**（min 10 / max 15） |
| `perf_table:list` 传输 | ~2 KB | ~2 KB，带 8 个 `appends[]` |
| console error | 0 | 0 |

## 结论

1. **没有发现多对一关系导致的“数据层性能问题”**：8 个 belongsTo 的 eager loading
   由一次请求完成，服务端 cost 中位数 14ms，与无关系字段时基本持平；没有 N+1 放大。
2. 增加的成本主要在**渲染层**：cells +61%、DOM +55%，首屏 DCL +281ms、页面切换 +54ms。
   这与列数线性相关，符合预期，不是关系字段特有的问题。
3. 勾选交互仍一次点击生效，long task 基本为 0，未出现回归。
4. 因此当前优化路径不需要为 m2o 场景额外改动；若要进一步降低加载时间，应减少展示列数
   或启用虚拟滚动（高风险项，另行评估）。

## 备注

- 本次数据只写入容器数据库 `nocobase_perf_docker`；宿主 13010 使用的 `nocobase_perf_test` 未改动。
- 关系列若缺少 `subModels.field`（指向目标 title 字段），V2 表格会显示空值；通过 UI 添加列可自动生成该结构。
