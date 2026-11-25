# 关系数据列表查询的优化空间评估

> 日期：2026-11-25
> 环境：13011 容器，`DB_LOGGING=on`，`nocobase-perf:v2.2.53-optimized`
> 方法：对一次带 8 个 `appends[]` 的 `perf_table:list` 请求做 SQL 日志切片分析

## 一次请求的 SQL 构成

共 **15 条 SELECT**：

| 序号 | 内容 |
|---|---|
| 1–5 | 权限/角色/系统设置（请求级固定开销） |
| 6 | `SELECT count(*) FROM perf_table` |
| 7 | `SELECT ... FROM perf_table WHERE ... LIMIT 50 OFFSET ...`（主查询） |
| 8–15 | **每个 belongsTo 一条**：`SELECT id,name FROM perf_<target> WHERE id IN (...)` |

即 **8 个关系 = 8 条独立 SQL**，不是 N+1（不是 50 行 × 8 = 400 条），也不是合并成 1 条 JOIN。
这是可接受的批量加载模式。

## 低风险瑕疵（已修复）

`packages/core/database/src/eager-loading/eager-loading-tree.ts:401-417` 的 `BelongsTo` 分支原先
**没有去重**。实测 50 行只有 5 个不同外键值，但 SQL 里是 `IN (4,5,1,2,3,4,5,...)` 共 50 个重复值；
pageSize 200 时会是 200 个。相邻的 `BelongsToArray` 分支（:387）已经用了
`Array.from(new Set(flatten(...)))`。

已补同样的去重：

```ts
const parentInstancesForeignKeyValues = Array.from(
  new Set(node.parent.instances.map((instance) => instance.get(foreignKey))),
);
```

- 语义完全等价（`IN` 列表去重不改变结果集）。
- 容器内 SQL 日志复测：`perf_currencies` / `perf_countries` 等 8 条关系查询的 `IN (...)` 均已从
  **50 个值降为 5 个值**（`1,2,3,4,5`）；SQL 总数仍为 15。
- 功能复测：8 个关系值全部正确显示，console error 0。
- 宿主 `yarn test .../eager-loading-tree.test.ts` 因缺 `sqlite3` 原生包无法运行（与本次改动无关）；
  已在 Postgres 容器中用真实 SQL 验证。

## 真正的优化空间（按收益/风险）

| 项 | 收益 | 风险 | 说明 |
|---|---|---|---|
| 关系行按 `(collection, id)` 短 TTL 缓存 | 高（后续翻页可省全部 8 条关系 SQL） | 中 | 目标表多为字典型、极少写；需写入/角色变更失效，且要处理外部写库 |
| appends 与可见列联动（隐藏列不 append） | 中（少几列就少几条 SQL） | 中 | `removeAppends()` 已存在但无调用方；需处理列切换/lazy 渲染时机 |
| 跳过 `count(*)`（simplePaginate） | 低（1 条 SQL） | 低 | 阈值 300000，4998 行走不到；可显式 paginate 策略 |
| BelongsTo 外键去重 | 低 | 极低 | 上面描述的一行修复 |
| 合并 8 条关系 SQL 为一条多表 JOIN | 中 | 高 | 结果集会膨胀，映射复杂，回归面大，不推荐 |

## 结论

- 当前模式已经是“批量按页查询”，**没有 N+1**，服务端 cost 10–31ms，整体不是瓶颈。
- 有优化空间，但低风险项只有“外键去重”和“跳过 count”，收益都很小；
  真正有意义的是关系行缓存或按可见列裁减，二者都涉及失效/时机语义，属中风险，需要单独立项。
- 在主表 4998 行、目标集合各 5 行、每页 50 行的当前规模下，不建议为了关系查询做结构性改动。
