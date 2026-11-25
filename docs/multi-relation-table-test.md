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

## 追加：页面 `/v/admin/0tp8e62tgq6`（V2页面）

该页面表格区块也已配置 8 个关系字段，且额外显示 `id` 列（共 22 个表头）：

| 指标 | 实测 |
|---|---|
| DCL / load | **414 / 527 ms** |
| rows / cells / DOM | 50 / **1,100** / **7,876** |
| 首行关系值 | JPY / 日本 / 西南 / 供应商D / 现金 / 公路 / 物流部 / WH-04（全部正确） |
| 单行勾选 | 首次 long task 56 ms，后两次 0 ms；均一次点击生效 |
| 全选 50 行 | 0 ms long task，一次点击生效 |
| hover 预取 | 2 请求 |
| 切到 `cpml0ns8jie` / 再返回 | 22 ms / 28 ms，均 **0 请求** |
| `perf_table:list` 服务端 cost | min 10 / median 17.5 / max 31 ms（16 次采样） |
| console error | 0 |

该页面的 list 请求带 8 个 `appends[]`，但**没有** `sort[]=-createdAt`（与 `cpml0ns8jie` 不同）。

结论与前页一致：关系字段本身没有引入数据层瓶颈，成本来自列数带来的 DOM/cell 增长。

## 按需加载行为：翻页 / 菜单切换

代码路径：`CollectionFieldModel.onInit()` → `blockModel.addAppends(fieldPath)` → `BaseRecordResource.addAppends()`，
在字段模型初始化时把关系字段写入 resource 的 `request.params.appends`，并在整个 resource 生命周期内累积保留。
`removeAppends()` 虽有实现，但生产代码中**没有任何调用方**。

实测：

| 场景 | list 请求 |
|---|---|
| 有 8 个关系列的页面，每翻一页（page 2→6） | 每页都带 **全部 8 个 `appends[]`**，仅 `page` 变化，2 KB / 36–106 ms |
| 无关系列的 `hyi3co4hhm1` 首次激活 | **无 `appends[]`**，仅 sort/page |
| 菜单切到已缓存页面（KeepAlive 命中） | **0 个 list 请求** |
| 缓存被挤掉后重新挂载 | 再次发出带全部 8 个 `appends[]` 的请求 |

结论：

- **按页面/列配置裁减**：哪些列配置了关系字段，就 append 哪些；没有关系列的页面不会查询关系数据。
- **不按可视区域/当前行裁减**：翻页时查询的是当前页 50 行的全部 8 个关系对象，不是 4998 行全表，也不是只查可视列。
- **列隐藏后仍会 append**：`addAppends` 不检查 `hidden`，且无 `removeAppends` 调用，所以隐藏列的关系数据仍会查询。
- 代价可控：服务端 cost 10–31ms，无 N+1 放大；若要做到“仅可见列才查询”，需让 appends 与列可见性联动并补 removeAppends 调用，属于中风险改动，暂不做。

## 备注


- 本次数据只写入容器数据库 `nocobase_perf_docker`；宿主 13010 使用的 `nocobase_perf_test` 未改动。
- 关系列若缺少 `subModels.field`（指向目标 title 字段），V2 表格会显示空值；通过 UI 添加列可自动生成该结构。
