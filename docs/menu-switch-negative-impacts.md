# 优化对菜单切换的负面影响评估

> 日期：2026-11-25
> 环境：13011 容器，v2.2.53 + 全部已实施优化

## 1. 已实测确认：缓存页返回会读到陈旧数据

场景（13011 实测）：

1. 打开 `cpml0ns8jie`，首行标题为「测试订单 008测试订单 0083 已编辑」
2. 切到 `hyi3co4hhm1`（1 个 list 请求）
3. **绕过应用**直接用 SQL 更新 `perf_table` 该行 title（外部系统写库的典型形态）
4. 切回 `cpml0ns8jie`：**0 个 list 请求**，标题仍是旧值
5. 点「刷新」按钮后才显示新值 `STALE-CHECK-EXTERNAL-WRITE`

原因：P0-2 把缓存页激活从 `activate(true)` 改成 `activate()`，只依赖 dirty version / query 变化 / 手动刷新；
绕过应用的写操作不会 bump dirty version。

**影响面**：仅“外部系统直接写库”或“未走本应用资源层的写入”。应用自身的增删改会 bump dirty version，仍会刷新。
**缓解手段**：手动刷新；或给缓存页激活加短 TTL（如 30–60 秒）强制刷新一次；或让外部写入走带 dirty 标记的 API。
**取舍**：这正是“0 请求切换”的代价，属于设计权衡，不是 bug。测试后已把数据改回原值。

## 2. hover 预取（P0-1）

| 副作用 | 说明 |
|---|---|
| 额外请求 | 每次 hover 触发 2 个 `flowModels:findOne`（page + grid）+ model chunk；用户只划过不点击也会产生流量 |
| 数据陈旧 | `prefetchedFindOne` TTL 15s；配置保存只在**客户端**走 `FlowModelRepository.save` 时清标记。若配置被外部 SQL / 其他实例修改，15s 内的 hover 仍可能拿到旧 JSON |
| 内存 | `prefetchedPageUids` 最多 50 个 uid；`prefetchedFindOne` 已加过期清扫，但长会话仍有少量常驻 |
| 配置模式 | 已在 `flowSettingsEnabled` 时跳过，避免编辑态拿到陈旧 JSON |

实测：hover 2 请求、点击后 0 请求；配置保存后的预取重取由 `clearPrefetchPageUids()` 恢复。

## 3. KeepAlive 缓存 2 页

- 隐藏页仍挂载：DOM 约 8,000 节点（两页），WS 监听、ResizeObserver、React 组件实例继续存在。
- 选区/滚动位置等页面状态被保留：跨页返回时可能看到上次的选择状态，业务上通常期望如此，但需确认。
- 缓存上限 2：切到第 3 页后最早一页被淘汰，返回时会重新发 list + 8 个关系 appends（实测 22–28ms / 0 请求仅在缓存命中时成立）。

## 4. setProps 浅比较

若子类/联动 JS **原地修改** props 对象（保持同一引用）后期望触发渲染，浅比较会跳过写入。
当前代码库中未发现此类用法，且联动/JS 字段单测全部通过；属于低概率风险，需要在新增联动逻辑时留意。

## 5. 服务端短 TTL 缓存（第一批）

| 缓存 | 潜在滞后 |
|---|---|
| `hasClientEntry` 60s | 通过文件系统/非 pm 接口安装新插件后，最多 60s 内 `pm:listEnabledV2` 仍认为没有 client-v2 入口 → 新菜单/插件不出现 |
| `uiLayouts.findOne` 60s | 已挂 `afterSave/afterDestroy` 失效钩子，应用内改布局即时生效；外部直接改库最多滞后 60s |
| locale 60s | 后台语言资源变更最多 60s 后才在刷新时体现 |
| simplePaginate 决策 10min | 表体积突增导致分页模式切换最多滞后 10min |

## 6. 静态资源 immutable

- `/v/assets/**` 文件名带 contenthash，重新部署会换名，正常无陈旧风险。
- 若部署流程**复用同名文件覆盖内容**（非标准做法），浏览器会一直用旧文件直到缓存过期。
- 插件 chunk 在 `/static/plugins/**`，未覆盖 immutable；插件热更新依赖其 URL 上的 hash，hash 基于 mtime，通常可用。

## 7. 其他轻微副作用

- query 白名单剔除 `_t` / `_r` / `timestamp` / `__ts`：若某业务页真把这些参数当过滤条件，变化时不会触发区块刷新。
- gzip 压缩：每个 API 响应多一次压缩 CPU；SSE 与 download/export 被排除，属保守策略（个别端点可能不被压缩，无功能影响）。
- PluginCard 定时器清理：移除插件后若立刻离开设置页，轮询自动重载会停止，需要手动刷新（次要 UX）。
- BelongsTo 外键去重：语义等价；若外键同时存在 number `4` 与 string `'4'`，Set 不会合并两者，但 `IN` 结果相同，无影响。

## 9. 追加发现并已修复：隐藏页 query 变化被吞掉

第一批优化中，我们把 `previousBeforeRenderHash` 的更新加到了 `onActive()` 里，但最初放在
`if (this.hidden) return;` **之前**。这意味着区块隐藏期间 URL query 发生变化时，hash 会被悄悄更新；
重新激活时不再检测到变化，导致本应刷新的数据没有刷新——比原始行为更差。

已修复：`CollectionBlockModel.onActive()` 中隐藏页直接 return，不更新 hash；可见页在 rerender 前先把
hash 更新掉，避免同一 query 反复 rerender。新增单测 `CollectionBlockModel.hiddenQuery.test.ts`：
- 隐藏期间 query 变化 → 激活时触发 1 次 rerender
- 同一 query 重复激活 → 只 rerender 1 次

两个用例均通过；构建与容器镜像已同步。

## 8. 结论

对菜单切换最实质的负面影响只有一条：**缓存页不会感知外部系统直接写库的数据变化，返回时显示旧数据，必须手动刷新**。
其余都是低概率/短时滞后，且都有明确的失效或降级路径。若业务不能接受陈旧数据，建议给缓存页激活加 30–60s TTL 强制刷新一次，
代价是缓存命中时多一次 list 请求（当前 0 请求的优势会部分丧失）。
