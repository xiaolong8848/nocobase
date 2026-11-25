# 系统性能优化方向评估（v2.2.53 fork）

> 日期：2026-11-25
> 依据：生产 13011 容器日志 + DB EXPLAIN + 三份代码审计（服务端 / 数据库 / 前端）
> 约束：高风险项只评估不实施

## 0. 现场基线

**服务端（293 条带 cost 的请求）**

| 端点 | 次数 | median | sum | SQL/次 |
|---|---:|---:|---:|---:|
| `perf_table:list` | 42 | 20.5 ms | 905 ms | ~11.7 |
| `flowModels:findOne` | 57 | 11 ms | 653 ms | ~2.6 |
| `pm:listEnabledV2` | 9 | 35 ms（max 127） | 417 ms | ~1 |
| `desktopRoutes:listAccessible` | 9 | 7 ms | 67 ms | 6 |
| `app:getLang` | 7 | 17 ms | 166 ms | — |

**数据库**：`perf_table` 4998 行 / 4 MB，只有 pkey + 8 个外键索引，**`createdAt` 无索引**。
`ORDER BY "createdAt" DESC NULLS LAST, id ASC NULLS LAST LIMIT 50 OFFSET 100` 走
`Seq Scan + top-N heapsort`，≈2.56 ms；`count(*)` 走 index-only scan ≈0.34 ms。
PG `shared_buffers=256MB` 已足够，数据全在内存。

**前端**：初始 8 个 module script ≈2.77 MB gzip；`7814` chunk 1.35 MB gzip（约 50%）；
plugin-ai 895 KB gzip、workbench 117 KB、kanban 105 KB、markdown-vditor 83 KB 首屏加载。
`curl -I /v/assets/index-*.js` **没有任何 Cache-Control / ETag / Last-Modified**。

## 1. 第一批：低风险、收益明确（建议先做）

| # | 优化项 | 机制 | 预估收益 | 风险 |
|---|---|---|---|---|
| 1 | **静态资源 immutable 缓存** | gateway serve-handler 给 `/v/assets/**` 加 `Cache-Control: public, max-age=31536000, immutable`（排除 index.html、global.css、`browser-checker.js?v=1`） | 二次加载 2.77 MB → 0 传输，消除 ~100 个 304 | 低 |
| 2 | **`PackageUrls.hasClientEntry` 记忆化** | `plugin-manager/options/resource.ts:97-107` 每请求对 ~80 个插件各做 2 次 fs exists，无缓存；加 Map + 在 pm 变更时 `clear()` | `pm:listEnabledV2` 35 → 3–5 ms | 低 |
| 3 | **`perf_table` 排序复合索引** | `("createdAt" DESC NULLS LAST, id ASC NULLS LAST)`；与 `parseSort()` 自动追加 id 的实际排序键一致 | 主查询 2.56 → ~0.1 ms；服务端整体 -5~10% | 低（需走索引变更/migration 流程） |
| 4 | **生产关掉诊断日志** | 当前容器为 SQL 分析设了 `DB_LOGGING=on`；常态应 unset，必要时 `LOGGER_TRANSPORT=console` | 每请求少 ~12 次序列化+写盘，测量更准 | 低 |
| 5 | **`uiLayouts.findOne` 短 TTL 缓存** | `plugin-ui-layout/plugin.ts:201-206`，60s + afterSave/Destroy 失效 | 每请求少 1 SQL | 低 |
| 6 | 清理项：死配置 `momentLocales`、favicon 404、PluginCard 永不清的 `setInterval`、预取缓存过期项清扫 | 各自局部 | 极小 / 长会话 -0.5~5 MB | 低 |

## 2. 第二批：中风险、需要回归

| # | 优化项 | 预估收益 | 主要风险 |
|---|---|---|---|
| 7 | v1 `cacheGroup`（reactCore / mathTemplate / mobileUi）移植到 v2 rsbuild | 传输不变，但拆开 7814 黑盒，是后续拆分前置 | chunk 顺序 / modulepreload 回归 |
| 8 | `@nocobase/utils/client` 子路径化，剥离 ses / handlebars / liquidjs | -110~160 KB gzip | 远端插件从全局门面取导出，需保留兼容子路径 |
| 9 | antd-mobile 字段组件 `React.lazy` 化 | -150 KB gzip（含 24 KB CSS） | 移动端/字段组件渲染时机 |
| 10 | 已有 `registerComponentLoaders` 用于 kanban / comment / ui-layout 设置组件 | -100~200 KB gzip | settings schema 的 lazy 解析 |
| 11 | 角色/路由查询补缓存 + `ctx.state` 复用（`set-departments-roles`、roles+desktopRoutes appends） | 每请求少 1–4 SQL | 权限失效必须完整，短 TTL + 显式 del |
| 12 | 集合级 `simplePaginate: true` | 少 1 条 `count(*)`，0.3–0.5 ms | 响应从 count/totalPage 变 hasNext，产品语义变化 |
| 13 | 关系行按 `(collection,id)` 短 TTL 缓存 / appends 与可见列联动 | 翻页省全部 8 条关系 SQL | 写失效、跨实例一致性、列显隐时机 |

## 3. 高风险：只评估，暂不实施

- **PluginManager 按需注册**：AI 895 KB + 三个插件壳 305 KB ≈ 首屏 -1.2 MB（43%），但 chatbox 挂载、未读徽标、ws 监听、workflow 事件耦合，回归成本大（此前已决定暂缓）。
- **ACL meta 全权限早退**：仅 0.1–0.3 ms，但 owner-scope / 多角色并集一旦判断错就是越权，必须安全评审。
- **keyset/cursor 分页**：仓库已有 `cursor-builder.ts` 原语，但 API/分页器需改，重复 createdAt / NULL / 筛选组合语义复杂，当前 4998 行收益 0。
- **antd icons/lodash/globalDeps 裁剪**：远端插件按 AMD 名取任意导出，静态分析裁剪会破坏契约。
- **to-many 结果限流 / 批量写替代逐行**：语义扩展点（hooks、关联更新）风险高。
- **observer/Tracker 微优化**：CPU 采样已证明不是热点，无依据。

## 4. 不建议投入（收益 ≈ 0）

- PG 参数调优（数据已 100% 在 shared buffers）、pool 调大、bigint/时区转换改写、Noto 字体栈、antd reset CSS。
- 前端 `getPackageJson` 并行化等启动优化：仅当冷启动时间成为痛点时再单独立项。

## 5. 推荐执行顺序

1. 第一批 6 项（immutable 缓存 / hasClientEntry 记忆化 / 排序索引 / 关诊断日志 / uiLayout 缓存 / 清理项）
2. 用生产 13011 复测：`cost=` 分布、`/v/assets/**` transferSize、`pm:listEnabledV2` median、EXPLAIN 计划
3. 若首屏传输仍是瓶颈 → 第二批 7→8→9→10；若服务端 SQL 仍是瓶颈 → 11→12→13
4. 高风险项仅在有明确硬需求且完成安全/兼容性评审后立项

## 6. 验证方法

- 服务端：`DB_LOGGING=on` 切片数 SQL；`request_*.log` 的 `cost=` 分布对比。
- 数据库：`EXPLAIN (ANALYZE, BUFFERS)` 看是否出现 Index Scan、`pg_stat_user_tables.seq_tup_read` 增量。
- 前端：`performance.getEntriesByType('resource')` 的 `transferSize` / 304 数；gzip 产物体积 diff；登录→表格可见回归。
- 全量回归：勾选一次生效、hover 预取、缓存切换 0 请求、console error 0。
