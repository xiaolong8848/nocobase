# 容器 "Not Found" 通知排查与修复

> 日期：2026-11-26
> 环境：13011，`nocobase-perf:v2.2.53-optimized`

## 现象

浏览器通知 `ant-notification-notice-error`，文本 `Not Found`。
Network 中有 3 类 404：

- `POST /api/aiEmployees:listByUser`
- `POST /api/aiConversations:unreadCounts`
- `POST /api/userWorkflowTasks:listMine`

同样的接口在宿主 13010 都是 200；数据库 `applicationPlugins` 中 `ai` / `workflow` 均为 `enabled=true, installed=true`。

## 根因

镜像构建阶段的 `yarn install --frozen-lockfile --production` **漏装了一批插件服务端依赖**，
导致 `plugin-ai` / `plugin-workflow` 加载失败，资源与 action 未注册，请求落到网关的 404。

启动日志中的关键错误链：

```
Cannot find module 'nodejs-snowflake'      → workflow / ai 插件加载失败
Cannot find module '@langchain/xai'        → ai 插件加载失败
Cannot find module '@langchain/mistralai' → ai 插件加载失败
Cannot find module '@aws-sdk/client-s3'    → file-manager / ai 加载失败
Cannot find module 'lru-cache(v11)'        → workflow 插件 load() 失败
```

## 修复

从宿主 `node_modules` 把缺失包拷入容器对应路径（均为纯 JS / WASM，无原生编译）：
`@langchain/*`、`@aws-sdk/*`、`@smithy/*`、`@aws-crypto/*`、`@alicloud/*`、
`nodejs-snowflake`、`just-bash`、`light-my-request`、`nodemailer`、`tar-fs`、`url-join`、
`set-cookie-parser`、`jsonrepair`、`gigachat`、`langchain-gigachat` 等，
以及 `plugin-workflow/node_modules/lru-cache@11.3.5`（根部的 v6 不满足插件的具名导出需求）。

没有使用 `yarn add`——它会重写依赖树，曾导致 `lru-cache` / `auth` 二次损坏；已从干净镜像重建容器后改为纯文件拷贝。

## 验证

- 三个接口全部 **200**
- 容器启动后 `level:error` 日志 **0 条**
- 浏览器刷新 `0tp8e62tgq6`：无 `ant-notification-notice`，无 4xx 请求，表格正常（该页 pageSize=10）
- 镜像已用 `docker commit` 更新，重建容器后依赖仍在

## 遗留问题的最终处理

`docker/nocobase/Dockerfile-perf-local` 已修正：

- 去掉 `--production`，改为 `yarn install --frozen-lockfile`（Yarn 1 workspaces 下 `--production`
  会漏装插件服务端依赖）
- 设置 `registry.npmmirror.com`，规避构建时 npm 官方源 TLS 抖动
- 构建期加校验：`require()` 三个关键插件 server 入口，缺依赖直接让镜像构建失败

从修正后的 Dockerfile **全新构建**镜像 `nocobase-perf:v2.2.53-optimized-clean`（4.47 GB），
并用它重建 13011 容器验证：3 个接口全部 200、浏览器无 `Not Found` 通知、无 4xx 请求、
启动后无持续错误（仅首请求有一次瞬时 auth 日志，后续 0）。
该镜像已重新打上主 tag `nocobase-perf:v2.2.53-optimized`，旧的手工 commit 大镜像（7.11 GB）已删除。

## 镜像体积的真正原因（已定位并修复）

4.47 GB 版本用 `yarn install --frozen-lockfile`（完整安装 devDependencies）来补依赖，
导致 `node_modules` 达 2.6 GB，比官方 839 MB 大 3 倍；另外还 COPY 了 578 MB 的 `packages/` 源码与 94 MB 文档。

**根因是构建时 `.dockerignore` 用了 `**/node_modules`**，它连插件构建产物里已经打包好的
`packages/plugins/@nocobase/*/dist/node_modules` 也排除了。NocoBase 的 `yarn build` 会把插件运行时依赖
（如 `@langchain/*`、`@aws-sdk/*`、`nodejs-snowflake`）打包进各插件的 `dist/node_modules`；
一旦被排除，就只能靠完整 devDependencies 补，镜像因此膨胀。

修正：

- `.dockerignore` 只排除根 `node_modules` 与工作区顶层 `node_modules`，**保留 `dist/node_modules`**
- Dockerfile 改回 `yarn install --frozen-lockfile --production`，与官方一致
- 保留构建期 `require()` 校验，缺依赖仍会构建失败

重新构建后镜像 **3.17 GB**（node_modules 1.6 GB），三个接口 200、浏览器无 `Not Found`、无 4xx。
与官方 2.64 GB 的剩余差距主要来自本 fork 的 `packages/` 源码（643 MB），官方镜像只有发布产物没有源码；
不影响运行，如需进一步瘦身可在构建上下文中排除 `src/`、`__tests__/`，只保留 `dist/`、`lib/`、`es/`。

主 tag `nocobase-perf:v2.2.53-optimized` 已指向精简后的 3.17 GB 镜像，4.47 GB 的旧镜像已删除。

