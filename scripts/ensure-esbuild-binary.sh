#!/usr/bin/env bash
# 把 esbuild 的 Linux 平台二进制放进 esbuild 自己的缓存目录
# （docker/nocobase/.cache/esbuild/bin/<包名>@<版本>），供依赖基镜像离线复用。
#
# 背景：esbuild 0.12.x 的 postinstall 会绕过 Yarn 缓存，先查自己的缓存目录，
# 未命中再用 npm 下载平台二进制。提前放好即可完全离线；缓存缺失时只提示，不阻断构建。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CACHE_DIR="$ROOT/docker/nocobase/.cache/esbuild"
SRC_PATH=/app/nocobase/node_modules/@umijs/deps/node_modules/esbuild

case "$(uname -m)" in
  arm64|aarch64) PKG=esbuild-linux-arm64; DOCKER_ARCH=arm64;;
  x86_64|amd64) PKG=esbuild-linux-64; DOCKER_ARCH=amd64;;
  *) echo "未知架构 $(uname -m)，跳过 esbuild 二进制缓存"; exit 0;;
esac

if ls "$CACHE_DIR/bin/$PKG"@* >/dev/null 2>&1; then
  exit 0
fi

mkdir -p "$CACHE_DIR/bin"

candidates=()
if docker image inspect nocobase-perf:deps >/dev/null 2>&1; then
  candidates+=("nocobase-perf:deps")
fi
while IFS= read -r img; do
  [ -n "$img" ] && candidates+=("$img")
done < <(docker images --format '{{.Repository}}:{{.Tag}}' nocobase-perf 2>/dev/null || true)

for img in "${candidates[@]}"; do
  [ "$(docker image inspect --format '{{.Architecture}}' "$img" 2>/dev/null || true)" = "$DOCKER_ARCH" ] || continue
  docker run --rm --entrypoint sh "$img" -c "test -f $SRC_PATH/bin/esbuild" 2>/dev/null || continue
  version="$(docker run --rm --entrypoint node "$img" -p "require('$SRC_PATH/package.json').version" 2>/dev/null || true)"
  [ -n "${version}" ] || continue
  target="$CACHE_DIR/bin/$PKG@$version"
  [ -f "$target" ] && exit 0
  echo "从 ${img} 提取 esbuild ${version}（${PKG}）→ docker/nocobase/.cache/esbuild/bin"
  docker run --rm --entrypoint cat "$img" "$SRC_PATH/bin/esbuild" > "$target.tmp"
  chmod +x "$target.tmp"
  mv "$target.tmp" "$target"
  exit 0
done

echo "提示：本地没有可复用的 esbuild 二进制，依赖重建时该项目会联网下载（仅一次）"
