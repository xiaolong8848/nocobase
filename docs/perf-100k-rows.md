# 10 万行数据量下的 V2 表格性能验证

> 日期：2026-11-26
> 环境：13011 容器，`nocobase-perf:v2.2.53-release`，库 `nocobase_perf_docker`，8 个 m2o 关系字段

## 数据准备

通过 `generate_series` 向 `perf_table` 追加 95,000 行，合计 **99,997 行 / 40 MB**
（原有 4,997 行；宿主 13010 的 `nocobase_perf_test` 未改动，仍是约 5 千行）。
执行 `ANALYZE perf_table`。

表格已建索引 `perf_table_created_at_id_idx ("createdAt" DESC NULLS LAST, id ASC NULLS LAST)`。

## 数据库侧 EXPLAIN

| 查询 | 计划 | 耗时 |
|---|---|---:|
| 首页 `ORDER BY createdAt DESC, id LIMIT 50` | Index Only Scan | **0.113 ms** |
| 深翻页 `OFFSET 49950` | Index Only Scan（扫描 50,000 行） | **8.328 ms** |
| `count(*)` | Seq Scan | **10.223 ms** |

索引仍有效；10 万行下主查询成本可忽略，新增成本主要在 `count(*)`（每次 list 必跑）。

## 浏览器实测

| 指标 | 5 千行基线 | 10 万行 |
|---|---:|---:|
| 首屏 DCL / load | 414 / 527 ms | **161 / 162 ms**（热缓存） |
| 首屏 rows / cells / DOM（pageSize=10） | 50 / 1,100 / 7,876 | 10 / 220 / 2,065 |
| `perf_table:list` 客户端耗时 | 25–30 ms | 25 ms（首页）/ **131 ms**（第 10000 页） |
| 服务端 `list` cost | median 14 ms | **median 24 ms，max 46 ms** |
| 深翻第 10000 页服务端 cost | — | **97 ms** |
| 全选 10 行 long task | 0 ms | 0 ms |
| 全选 50 行 long task | 0–182 ms | **170 ms** |
| hover 预取 / 点击后请求 | 2 / 0 | **2 / 0** |
| 预取后 click → 可见 | 20–74 ms | **61 ms** |

补充：用 2 个 appends、pageSize=50 直接请求第 1/100/1000/2000 页，服务端 cost 分别为
26/29/39/30 ms——深翻页在 pageSize=50 下没有明显退化。

## 结论

1. **10 万行没有引入前端性能悬崖**：挂载行数由 pageSize 决定，与总行数无关；cells/DOM 反而更小（该页 pageSize=10）。
2. 服务端成本从 14ms 升到 24ms，主要来自 `count(*)` 的 10ms 全表扫描；深翻页（OFFSET 49950）额外约 8ms。
3. 索引是关键：没有 `createdAt` 复合索引时，主查询会退化为全表排序，10 万行下会更明显。
4. 若深翻页 SLA 要求更严，可对 `perf_table` 开启集合级 `simplePaginate` 省掉 `count(*)`，
   代价是失去精确总数（产品语义变化）；当前 24–97ms 仍在可接受范围，暂不改动。
5. 勾选交互、预取、缓存页切换等优化在 10 万行下全部保持有效，无回归。
