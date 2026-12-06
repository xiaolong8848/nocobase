# 本地性能镜像打包命令（官方形态）

> 日期：2026-11-26
> 脚本：`scripts/build-perf-image.sh`

## 命令

```bash
# 默认：从 nocobase-perf:v2.2.55-optimized 生成 nocobase-perf:v2.2.55-release
bash scripts/build-perf-image.sh

# 指定源镜像 / 目标镜像
bash scripts/build-perf-image.sh <源镜像> <目标镜像>
```

源镜像（含完整构建产物）用脚本构建：

```bash
bash scripts/build-perf-optimized.sh
# 或指定标签
bash scripts/build-perf-optimized.sh nocobase-perf:v2.2.55-optimized
```

脚本会把宿主 `yarn cache dir` 通过 `--build-context yarncache=...` 挂进构建，命中缓存时使用
`--prefer-offline`，通常 1–2 分钟装完。本机代理网络直接拉取上千个包时会出现长时间卡住或
`tlsv1 alert protocol version`；没有缓存（CI）时传空目录 `docker/nocobase/empty-yarn-cache` 回退联网安装。

构建上下文排除规则见 `docker/nocobase/Dockerfile-perf-local.dockerignore`（BuildKit 优先读取与
Dockerfile 同名的 `.dockerignore`，因此不需要再临时替换根 `.dockerignore`）。该文件只排除根
`node_modules`、`.git`、`docs`、`storage` 等，**保留 `packages/**/dist` 与 `packages/**/node_modules`**，
避免插件运行时依赖缺失导致的 404 / Not Found。

## 它做什么

1. 从已构建并验证过的源镜像出发（源镜像包含完整 `packages/`，先由 `Dockerfile-perf-local` 构建）
2. 删除 `packages/` 下的源码与测试，只保留 `dist/lib/es/bin/templates/assets/npm-shims` 等发布产物
3. 保留 CLI 运行必需的 `packages/core/{cli-v1,cli,app}/src`（bin 入口 `require('../src/...')`，不能删）
4. 删除 `docs/`、`*.map`、`*.md`
5. 构建期用 `require()` 校验 plugin-ai / plugin-workflow / plugin-file-manager 的 server 入口
6. 用 `docker export | docker import` squash 成单层，丢掉被删除的历史层

注意：不要直接 `FROM` 新镜像再 `rm` 文件——那样镜像体积不会变小（历史层仍在），必须 squash。

## 验证结果

| 项 | 值 |
|---|---|
| `v2.2.53` 目标镜像 | **3.01 GB**（源镜像 3.17 GB） |
| `v2.2.55` 目标镜像 | **3.01 GB**（源镜像 3.17 GB，`v2.2.55-optimized` / `v2.2.55-release`） |
| 三个关键接口 | 全部 200（`aiEmployees:listByUser`、`aiConversations:unreadCounts`、`userWorkflowTasks:listMine`） |
| 浏览器（`/v/` 登录后进入性能页面） | 表格正常，XHR/Fetch 无 4xx/5xx、无 console error |
| 启动后错误日志 | 0（启动期间的 503 轮询属正常） |

与官方 2.64 GB 的差距主要是 root `node_modules` 1.6 GB（官方 839 MB）。
原因是本 fork 的 159 个工作区包仍带有部分 dev 依赖被 Yarn 提升；若需进一步压缩，
可在源镜像构建阶段按发布包的 `dependencies` 精确裁剪，但风险/收益需重新评估。

## 更新流程

当 fork 源码或性能优化有更新时：

```bash
# 0. 先完成源码构建（更新 packages/**/dist 与 packages/core/app/dist/client/v）
yarn build

# 1. 构建并验证源镜像（含完整构建产物与依赖，自动使用宿主 Yarn 缓存）
bash scripts/build-perf-optimized.sh

# 2. 启动容器，确认 3 个接口 200、无错误日志

# 3. 生成官方形态的精简镜像
bash scripts/build-perf-image.sh
```
