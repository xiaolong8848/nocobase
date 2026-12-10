#!/bin/sh
# 在 deps-build 阶段安装生产依赖。
#
# 两类网络依赖都由本地缓存覆盖：
#   1. Yarn 包：从挂载的宿主缓存（/yarn-seed → yarn 缓存目录）读取，命中后使用 --offline。
#   2. esbuild 平台二进制：esbuild 0.12.x 的 postinstall 会查自己的缓存目录
#      （/root/.cache/esbuild/bin/<包名>@<版本>），未命中才用 npm 下载。
#      缓存在 /esbuild-seed（只读挂载）里，必须先拷进可写层——install.js 命中后会
#      对缓存文件做 utimes，只读挂载会报 EROFS 从而退化成联网下载。
#
# 缓存缺失（例如 CI 首次构建）时自然回退联网，行为与普通安装一致。
set -eu

CACHE_DIR=/usr/local/share/.cache/yarn/v6
SEED_DIR=/yarn-seed
ESBUILD_SEED=/esbuild-seed
ESBUILD_CACHE=/root/.cache/esbuild

mkdir -p "$CACHE_DIR"
cp -a "$SEED_DIR"/. "$CACHE_DIR"/ 2>/dev/null || true

INSTALL_MODE=""
if find "$SEED_DIR" -maxdepth 1 -type d -name 'npm-*' -print -quit 2>/dev/null | grep -q .; then
  INSTALL_MODE=--offline
  echo "Yarn 缓存已就绪，使用 --offline 安装"
else
  echo "未提供 Yarn 缓存，回退联网安装"
fi

if ls "$ESBUILD_SEED"/bin/* >/dev/null 2>&1; then
  mkdir -p "$ESBUILD_CACHE"
  cp -a "$ESBUILD_SEED"/. "$ESBUILD_CACHE"/
  echo "复用本地 esbuild 二进制：$(cd "$ESBUILD_CACHE/bin" && ls | tr '\n' ' ')"
else
  echo "未提供 esbuild 二进制缓存，如命中会被联网下载"
fi

yarn config set registry https://registry.npmmirror.com
yarn config set strict-ssl false
yarn config set network-timeout 30000
yarn install --frozen-lockfile --production ${INSTALL_MODE} --network-concurrency 8
