#!/usr/bin/env bash
# 构建“源镜像”：包含当前 fork 的完整 packages/ 源码、构建产物与运行时依赖，
# 用于启动验证；随后可用 scripts/build-perf-image.sh 生成官方形态的精简镜像。
#
# 依赖安装会优先使用宿主 Yarn 缓存（docker build --build-context yarncache=...）：
# 在本机的代理网络下，直接联网安装上千个包会长时间卡住或报 TLS 错误。
# 若本机没有 Yarn 缓存，则自动回退到联网安装（传空目录，不启用 --prefer-offline）。
#
# 用法:
#   bash scripts/build-perf-optimized.sh [镜像标签]
# 默认:
#   bash scripts/build-perf-optimized.sh nocobase-perf:v2.2.55-optimized
set -euo pipefail

TAG="${1:-nocobase-perf:v2.2.55-optimized}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EMPTY_CACHE="$ROOT/docker/nocobase/empty-yarn-cache"

YARN_CACHE_DIR="$(yarn cache dir 2>/dev/null || true)"
if [ -n "$YARN_CACHE_DIR" ] && [ -d "$YARN_CACHE_DIR" ]; then
  echo "使用 Yarn 缓存: $YARN_CACHE_DIR"
else
  YARN_CACHE_DIR="$EMPTY_CACHE"
  echo "未找到 Yarn 缓存，回退联网安装"
fi

docker build \
  --progress=plain \
  -f "$ROOT/docker/nocobase/Dockerfile-perf-local" \
  --build-context "yarncache=$YARN_CACHE_DIR" \
  -t "$TAG" \
  "$ROOT"

echo "Built: $TAG"
docker images "$TAG" --format '{{.Repository}}:{{.Tag}} {{.Size}}'
