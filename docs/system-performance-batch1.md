# 系统性能优化第一批实施记录

> 日期：2026-11-25
> 对应评估：`docs/system-performance-directions.md`

## 已实施（6 项）

| # | 项 | 改动 |
|---|---|---|
| 1 | 静态资源 immutable 缓存 | `gateway/index.ts` v2 asset 分支在 `pathname.includes('/assets/')` 时设置 `Cache-Control: public, max-age=31536000, immutable`；index.html / global.css / browser-checker.js 不受影响 |
| 2 | `hasClientEntry` 记忆化 | `plugin-manager/options/resource.ts` 增加 60s TTL 的 `clientEntries` Map，`clear()` 同步清空 |
| 3 | `perf_table` 排序复合索引 | 两个测试库均建 `perf_table_created_at_id_idx ("createdAt" DESC NULLS LAST, id ASC NULLS LAST)`；与 `parseSort()` 实际排序键一致 |
| 4 | 关掉诊断日志 | 13011 容器以 `DB_LOGGING=off` 重启；宿主 13010 本来未设置 |
| 5 | `uiLayouts.findOne` 缓存 | `plugin-ui-layout/plugin.ts` 两处 `findOne({uid, enabled:true})` 改为 `ctx.app.cache.wrap(key, fn, 60s)`；`uiLayouts.afterSave/afterDestroy` 清除缓存 |
| 6 | 清理项 | 删除 rsbuild 中失效的 `momentLocales` group；favicon 改为实际存在的 `nocobase.png`；PluginCard 的 health-check `setInterval` 改为 ref + 卸载时清理；`FlowModelRepository.prefetch()` 入口清扫过期预取缓存 |

## 实测效果

### 静态资源缓存
| 指标 | 首次加载 | 二次加载 |
|---|---|---|
| `/v/assets/**` 请求数 | 18 | 18 |
| 传输字节 | 2,642 KB | **0 KB**（18/18 走缓存） |

HTTP 头实测：`HTTP/1.1 200 OK` + `Cache-Control: public, max-age=31536000, immutable`。

### pm:listEnabledV2 费用
重启后连续 3 次：`25.9ms（冷）→ 6.7ms → 4.5ms`，符合从 median 35ms 降到 3–5ms 的预期。

### 数据库索引
`EXPLAIN (ANALYZE, BUFFERS)`：
```
Limit → Index Only Scan using perf_table_created_at_id_idx
Execution Time: 0.051 ms   （优化前 2.56 ms，Seq Scan + top-N heapsort）
Heap Fetches: 0
```

### 功能回归（13011）
- 勾选一次点击生效，console error **0**
- hover 预取 2 个请求，点击后 **0 请求**（click → 可见 365ms，受冷 chunk 影响）
- 表格 50 行 / 1,100 cells，8 个关系字段值正确

## 测试说明

- 通过：`pm-resource` 4、`gateway-dist` 1、`FlowModelRepository` 5、`prefetchFlowPage` 3。
- `plugin-ui-layout/src/server/__tests__/plugin.test.ts` 因宿主缺 `sqlite3` 原生包无法运行（与本次改动无关）；
  缓存失效钩子逻辑通过代码审查 + 容器运行无错误验证。

## 备注

- 索引是测试库 DDL 变更（两个测试库均已建）；若要纳入产品代码，需按 AGENTS.md 走 migration / collection index 定义。
- 容器镜像 `nocobase-perf:v2.2.53-optimized` 已通过 `docker cp` + `docker commit` 同步为最新构建产物。
