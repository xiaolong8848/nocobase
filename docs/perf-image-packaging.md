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

脚本使用两段式构建，**依赖不重复安装、也不重复下载**：

| 层 | 镜像 | 何时重建 |
|---|---|---|
| 依赖基镜像 | `nocobase-perf:deps` | `yarn.lock`、任一 `package.json`、Dockerfile/清理脚本或 `patches/` 变化时 |
| 应用镜像 | `nocobase-perf:<tag>-optimized` | 每次打包（只 COPY 本地 `yarn build` 产物，约 20–30 秒） |

依赖指纹由 `scripts/yarn-deps-fingerprint.sh` 计算，写入基镜像 label `perf.deps.fingerprint`；
指纹一致就直接 `FROM nocobase-perf:deps` 覆盖产物，完全不执行 `yarn install`、不访问 npm。
需要强制重建时用 `FORCE_DEPS=1 bash scripts/build-perf-optimized.sh`。

依赖安装全部走本地缓存，**依赖有变化时也不从 npm 下载**：

| 缓存 | 位置 | 作用 |
|---|---|---|
| Yarn 包缓存 | `yarn cache dir`（挂载为 `/yarn-seed`） | 包体，命中后 `yarn install --offline` |
| esbuild 平台二进制 | `docker/nocobase/.cache/esbuild/` | `@umijs/deps` 内 esbuild 的 postinstall 会绕过 Yarn 缓存用 npm 单独下二进制 |

esbuild 二进制由 `scripts/ensure-esbuild-binary.sh` 从已有镜像（`nocobase-perf:deps` 或 `*-optimized`）
里提取一次，放进 esbuild 自己的缓存目录布局 `bin/<包名>@<版本>`；`@umijs/deps` 里的 esbuild 0.12.15
恰好会读这个目录，命中后既不执行 npm、也不访问网络（该文件必须先拷进可写层，因为 install.js
命中后会对缓存文件 `utimes`，只读挂载会 EROFS 并退化成下载）。

依赖更新（合并上游、`yarn.lock` 变化）时，先在宿主机执行一次 `yarn install` 把新包预热进缓存，
打包即可离线完成。本机代理直接拉取上千个包会出现长时间卡住或 `tlsv1 alert protocol version`。
CI 没有缓存时传空目录 `docker/nocobase/empty-yarn-cache` 回退联网安装。

可用「断网构建」验证这一点（依赖层强制重跑，仍然成功，本机实测约 2 分钟）：

```bash
docker build --network none --no-cache-filter deps-build --target deps-build \
  --build-context "yarncache=$(yarn cache dir)" \
  --build-context "esbuildbin=docker/nocobase/.cache/esbuild" \
  -f docker/nocobase/Dockerfile-perf-local -t nocobase-perf:deps-nonet .
```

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
| `v2.2.53` 目标镜像 | 3.01 GB（旧单段构建） |
| `v2.2.55` 目标镜像 | 3.19 GB（`v2.2.55-release`；依赖基镜像 3.44 GB 复用） |
| `v2.2.59` 目标镜像 | **3.20 GB**（`v2.2.59-release`；依赖基镜像 3.43 GB 复用） |
| 依赖不变时的打包耗时 | **13–25 秒**（无 `yarn install`、无网络请求） |
| 依赖变化时的重建耗时 | 约 3.5 分钟（离线安装约 2 分钟 + 覆盖产物 10 秒） |
| 断网（`--network none`）重建依赖层 | 成功（证明依赖安装不访问网络） |
| 三个关键接口 | 全部 200（`aiEmployees:listByUser`、`aiConversations:unreadCounts`、`userWorkflowTasks:listMine`） |
| 浏览器（`/v/` 登录后进入性能页面） | 表格正常，XHR/Fetch 无 4xx/5xx、无 console error |
| 启动后错误日志 | 0（启动期间的 503 轮询属正常） |
| 2.2.51 → 2.2.59 升级 | `nb upgrade` 成功（6.3 秒，`applicationVersion` 写入 2.2.59） |

> 镜像内设置了 `NB_SKIP_STARTUP_UPDATE=1`，启动时不会自动升级数据库。跨版本部署需要在容器内先执行
> `yarn nocobase upgrade`（或去掉该环境变量），再启动服务。

与官方 2.64 GB 的差距主要是 root `node_modules` 1.6 GB（官方 839 MB）。
原因是本 fork 的 159 个工作区包仍带有部分 dev 依赖被 Yarn 提升；若需进一步压缩，
可在源镜像构建阶段按发布包的 `dependencies` 精确裁剪，但风险/收益需重新评估。

## 更新流程

当 fork 源码或性能优化有更新时：

```bash
# 0. 先完成源码构建（更新 packages/**/dist 与 packages/core/app/dist/client/v）
yarn build

# 1. 构建并验证源镜像；依赖未变化时直接复用 deps 基镜像
bash scripts/build-perf-optimized.sh

# 2. 启动容器，确认 3 个接口 200、无错误日志

# 3. 生成官方形态的精简镜像
bash scripts/build-perf-image.sh
```

依赖更新的场景（合并了上游、`yarn.lock` / `package.json` 变化）：

```bash
yarn install     # 宿主机预热 Yarn 缓存，同时本地构建也需要
yarn build
bash scripts/build-perf-optimized.sh   # 指纹不匹配 → 自动重建 deps 基镜像（离线安装）
bash scripts/build-perf-image.sh
```

`scripts/build-perf-optimized.sh` 会打印当前指纹与基镜像指纹，便于确认是否真的跳过了安装。
旧版本遗留的依赖基镜像可手动清理：`docker rmi nocobase-perf:deps`（下次打包会重建）。
