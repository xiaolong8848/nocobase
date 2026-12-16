# 本地性能镜像打包命令（官方形态）

> 日期：2026-11-26
> 脚本：`scripts/build-perf-image.sh`

## 命令

```bash
# 默认：从 nocobase-perf:v2.2.59-optimized 生成 nocobase-perf:v2.2.59-release
bash scripts/build-perf-image.sh

# 指定源镜像 / 目标镜像
bash scripts/build-perf-image.sh <源镜像> <目标镜像>
```

源镜像（含完整构建产物）用脚本构建：

```bash
bash scripts/build-perf-optimized.sh
# 或指定标签
bash scripts/build-perf-optimized.sh nocobase-perf:v2.2.59-optimized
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

## 根 node_modules 裁剪（`scripts/prune-node-modules.mjs`）

依赖基镜像在 `yarn install --production` 之后会跑一次裁剪，因为「工作区包的 production 依赖」里
混进了整套构建/测试工具链：

| 类别 | 顶层包数 | 体积 | 运行期需要 |
|---|---|---|---|
| `node_modules/@nocobase/*` → `packages/*` 符号链接 | 159 | 14 MB | 必须（插件按名字动态加载） |
| 第三方运行时依赖（依赖闭包 + 实际解析） | 664 | 334 MB | 必须 |
| 构建/测试工具链 | 1628 | 835 MB | 不需要 |

工具链来自 `@nocobase/build`、`@nocobase/devtools`、`@nocobase/test`、`@nocobase/create-nocobase-app`
四个工作区：它们把 `@rspack`、`@umijs`、`typescript`、`eslint`、`prettier`、`vitest`、`playwright`
写在 `dependencies` 而不是 `devDependencies`，Yarn 会为每个工作区安装这些「生产依赖」，
于是整个工具链连同传递依赖都进了根 `node_modules`。生产镜像从不执行构建，所以可以删。

判定规则（脚本按 Node 的解析规则计算，不写死包名）：

1. 所有符号链接一律保留（工作区包，体积为 0）；
2. 从「运行时根」（排除上面四个工具链工作区与 `client`/`client-v2`/`flow-engine`）做
   `dependencies + optionalDependencies` 闭包；
3. 再沿服务端入口（`dist/server/index.js`、`lib/index.js`）的相对引用图走一遍，
   凡是实际解析到根 `node_modules` 的包也保留 —— 覆盖插件没写进 `package.json`、
   只靠 Yarn hoist 的隐式依赖（本版本实测为 0 个，机制留着防回归）；
4. `--keep` 白名单兜底按名字动态 `require` 的驱动（`mysql2`/`pg`/`sqlite3`/`tedious`…）；
5. 删除后清理 `node_modules/.bin` 的悬空软链接与空的作用域目录。

插件自带 `dist/node_modules`（`archiver`、`exceljs`、`mime-match`、`@ant-design/icons-svg` 等）
不受影响，这些包在根上的副本被删掉后仍能从插件目录解析。

只报告不删除：

```bash
docker run --rm --entrypoint node nocobase-perf:deps \
  /app/nocobase/scripts/prune-node-modules.mjs
```

代价：镜像内不再能执行 `yarn build` / `yarn test` / `nocobase dev`（构建在宿主机做）；
`nb`（v2 作者 CLI）在本镜像里本来就不保证可用（2.2.59 之前就因 esbuild 版本不匹配失败）。

## 官方 `-full` 形态

官方 `2.2.x` 除默认镜像（带 nginx）外还有一个 `-full` 变体：在 runtime-base 里额外装了
nginx 1.30.7、LibreOffice 24.8.3.2、Oracle Instant Client 19.25、mysql/mysqldump 8.0.39、
pg_dump 16 + 17、Noto CJK / Liberation 字体。`release` 镜像没有这些组件
（备份插件会报 `pg_dump not found`），需要完整能力时在 `release` 之上再打一层：

```bash
bash scripts/build-perf-full.sh
# 默认：nocobase-perf:v2.2.59-release → nocobase-perf:v2.2.59-release-full
# 指定源镜像 / 目标镜像
bash scripts/build-perf-full.sh <源镜像> <目标镜像>
```

脚本按 `docker/nocobase/Dockerfile-perf-full` 安装 runtime-base（与官方 `Dockerfile-full` 相同的包、
版本与来源），再 `docker export | docker import` squash 掉 apt/dpkg 中间层。`USE_ALIYUN_MIRROR=0`
可切回官方源（默认 1 走阿里云）。首次构建约 36 分钟（主要耗在下载 56 MB 中文字体与 LibreOffice，
`assets` 阶段约 9 分钟、apt/dpkg 阶段约 25 分钟）；层缓存命中后重建只需几十秒。

nginx 默认不启用，应用仍直接监听 `APP_PORT`（与本仓库其它镜像一致）。需要官方 full 形态的
nginx 反向代理时加环境变量：

```bash
docker run ... -e NOCOBASE_PROXY_PROVIDER=nginx nocobase-perf:v2.2.59-release-full
```

入口脚本会执行 `yarn nocobase create-nginx-conf`、把配置链到 `/etc/nginx/conf.d/nocobase.conf`、
启动 nginx 监听 80，并让应用默认退到 13000；访问 `http://host/` 即可。非 full 镜像设置该变量会直接报错退出。

## 本地环境隔离与启动约定（2026-12）

- **默认 `APP_ENV=production`**：`Dockerfile-perf-local`、`Dockerfile-perf-full` 以及 `build-perf-image.sh` /
  `build-perf-full.sh` 的 squash `--change 'ENV ...'` 都写入 `APP_ENV=production`，避免运行时回落到
  development 模式（development 会启用开发态行为并增加运行开销）。
- **构建上下文排除本地环境文件**：`Dockerfile-perf-local.dockerignore` 排除 `.env`、`.env.test`，
  防止性能测试用的本地 `.env`（含 `APP_PORT=13001`、`APP_ENV=development`、测试库、`TZ=UTC` 等）
  被 COPY 进镜像并在容器里覆盖运行时环境变量；同时不能排除 `.env.e2e.example`（CLI 会直接 require）。
  `Dockerfile-perf-local` 构建阶段再 `rm -f .env .env.test` 兜底。
- **入口启动前执行 `yarn nocobase postinstall`**：`docker-entrypoint-perf.sh` 在 `exec yarn start` 之前
  先同步 `storage/plugins` 到 `node_modules` 的符号链接，否则首次启动加载本地/pro 插件时会在链接
  创建前 `require` 并报 `MODULE_NOT_FOUND`（官方 full 入口同样需要这一步）。
- **应用直接监听 `APP_PORT`**：full 镜像默认不再由容器内 nginx 占用 80，需要 nginx 反代时显式设置
  `NOCOBASE_PROXY_PROVIDER=nginx`。本地部署 compose 中显式写 `APP_PORT=80` 覆盖旧环境/兜底取值，
  配合 `ports: ['13000:80']` 对外暴露 13000。
- **部署/更新本地插件**：用 `docker cp` 复制构建产物到挂载卷
  `/app/nocobase/storage/plugins/<scope>/<plugin>`，重启容器时入口会重新执行 `postinstall` 建立链接。

## 验证结果

| 项 | 值 |
|---|---|
| `v2.2.53` 目标镜像 | 3.01 GB（旧单段构建） |
| `v2.2.55` 目标镜像 | 3.19 GB（`v2.2.55-release`；依赖基镜像 3.44 GB 复用） |
| `v2.2.59` 目标镜像（裁剪前） | 3.20 GB（`v2.2.59-release-unpruned`，留作回滚） |
| `v2.2.59` 目标镜像（裁剪后） | **1.70 GB**（`v2.2.59-release`；依赖基镜像 1.93 GB） |
| 根 `node_modules` | 1160 MB → **335 MB**（删除 835 MB / 1628 个顶层包） |
| 镜像内 `/app/nocobase` | 1683 MB → **844 MB**（官方 `-no-nginx` 693 MB） |
| 镜像 rootfs（export 后） | 1969 MB → **1131 MB**（官方 988 MB） |
| `docker save | gzip` 压缩体积 | 522 MB → **303 MB**（官方 269 MB） |
| 依赖不变时的打包耗时 | **13–25 秒**（无 `yarn install`、无网络请求） |
| 依赖变化时的重建耗时 | 约 3.5 分钟（离线安装约 2 分钟 + 裁剪 20 秒 + 覆盖产物 10 秒） |
| 断网（`--network none`）重建依赖层 | 成功（证明依赖安装不访问网络） |
| 服务端入口 require 冒烟 | 157 个入口，148 通过；其余 9 个均为构建/测试/纯客户端包（`core/build`、`core/test`、`client*`、`flow-engine`、`plugin-workflow-test`） |
| 三个关键接口 | 全部 200（`aiEmployees:listByUser`、`aiConversations:unreadCounts`、`userWorkflowTasks:listMine`） |
| 浏览器（`/v/` 登录后进入性能页面） | 表格正常（1 行 + 11 行），103 个请求 0 失败；唯一 404 是数据库引用但容器内不存在的 `logo-a6ppiq.png`（裁剪前同样存在） |
| 文件上传 | `attachments:create` 200 |
| Excel 导出（exceljs） | `perf_table:export` 200，产出 22 KB xlsx |
| 备份（archiver） | 插件自带 `archiver` 打包可用；`release` 镜像 `backups:create` 报 `pg_dump not found`（未装 postgresql-client），full 镜像见下 |
| 启动后错误日志 | 0（启动期间的 503 轮询属正常） |
| 2.2.51 → 2.2.59 升级 | `yarn nocobase upgrade` 成功（4.2–6.3 秒，`applicationVersion` 写入 2.2.59） |
| `v2.2.59` full 镜像 | **2.93 GB**（`docker images`，`v2.2.59-release-full`） |
| full `docker save \| gzip` 压缩体积 | **655 MB**（官方 `2.2.59-full` 625 MB，差 30 MB 与精简版差距一致） |
| full 组件版本 | nginx 1.30.7、LibreOffice 24.8.3.2、Oracle Instant Client 19.25、mysql/mysqldump 8.0.39、pg_dump 16.16 + 17.12、Noto Sans CJK 10 个字体文件 |
| full LibreOffice 无头转换 | `soffice --headless --convert-to pdf` 成功，产出 10 KB PDF |
| full 备份 | `backups:create` 200，生成 1.7 MB `.nbdata`（zip 内含 `data`、`uploads/`、`_metadata.json`、`aes_key.dat`） |
| full 默认模式回归 | `getInfo` 200、三个关键接口 200、`perf_table:list?pageSize=50` 17 ms、上传 200、Excel 导出 22 KB xlsx、`upgrade` 4.46 秒、`MODULE_NOT_FOUND` 0 |
| full nginx 模式 | `NOCOBASE_PROXY_PROVIDER=nginx`：nginx 监听 80、应用监听 13000，页面表格 1 行 + 11 行，console 无报错，`getInfo` 200 |

> 镜像内设置了 `NB_SKIP_STARTUP_UPDATE=1`，启动时不会自动升级数据库。跨版本部署需要在容器内先执行
> `yarn nocobase upgrade`（或去掉该环境变量），再启动服务。

裁剪后与官方 `2.2.59-no-nginx` 的差距只剩 `packages/` 里保留的全部工作区产物（497 MB）——
官方只发 npm 包（`node_modules/@nocobase` 343 MB），我们保留 `dist/lib/es` 便于排查。
第三方运行时依赖两边基本一致（我们 334 MB，官方约 349 MB）。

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

# 4.（可选）生成官方 full 形态镜像（nginx / LibreOffice / Oracle / mysql / pg_dump）
bash scripts/build-perf-full.sh
```

依赖更新的场景（合并了上游、`yarn.lock` / `package.json` 变化）：

```bash
yarn install     # 宿主机预热 Yarn 缓存，同时本地构建也需要
yarn build
bash scripts/build-perf-optimized.sh   # 指纹不匹配 → 自动重建 deps 基镜像（离线安装）
bash scripts/build-perf-image.sh
```

`scripts/build-perf-optimized.sh` 会打印当前指纹与基镜像指纹，便于确认是否真的跳过了安装。
依赖基镜像重建时会自动执行 `scripts/prune-node-modules.mjs --apply`（日志里能看到
`beforeMB/afterMB` 与保留下来的隐式依赖），无需额外步骤。
旧版本遗留的依赖基镜像可手动清理：`docker rmi nocobase-perf:deps`（下次打包会重建）。
