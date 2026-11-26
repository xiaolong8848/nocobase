# 本地性能镜像打包命令（官方形态）

> 日期：2026-11-26
> 脚本：`scripts/build-perf-image.sh`

## 命令

```bash
# 默认：从 nocobase-perf:v2.2.53-optimized 生成 nocobase-perf:v2.2.53-release
bash scripts/build-perf-image.sh

# 指定源镜像 / 目标镜像
bash scripts/build-perf-image.sh <源镜像> <目标镜像>
```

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
| 目标镜像 `nocobase-perf:v2.2.53-release` | **3.01 GB**（源镜像 3.17 GB；容器内实际文件系统约 2.1 GB） |
| 三个关键接口 | 全部 200 |
| 浏览器 `0tp8e62tgq6` | 无 `Not Found` 通知、无 4xx、表格正常 |
| 启动后错误日志 | 0 |

与官方 2.64 GB 的差距主要是 root `node_modules` 1.6 GB（官方 839 MB）。
原因是本 fork 的 159 个工作区包仍带有部分 dev 依赖被 Yarn 提升；若需进一步压缩，
可在源镜像构建阶段按发布包的 `dependencies` 精确裁剪，但风险/收益需重新评估。

## 更新流程

当 fork 源码或性能优化有更新时：

```bash
# 1. 构建并验证源镜像（含完整构建产物与依赖）
cp .dockerignore /tmp/di.bak
#   ...临时 .dockerignore 保留 dist/node_modules、排除 root node_modules...
docker build -f docker/nocobase/Dockerfile-perf-local -t nocobase-perf:v2.2.53-optimized <context>
cp /tmp/di.bak .dockerignore

# 2. 启动容器，确认 3 个接口 200、无错误日志

# 3. 生成官方形态的精简镜像
bash scripts/build-perf-image.sh
```
