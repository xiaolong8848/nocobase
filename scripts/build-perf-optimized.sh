#!/usr/bin/env bash
# 构建“源镜像”：包含当前 fork 的完整 packages/ 源码、构建产物与运行时依赖，
# 用于启动验证；随后可用 scripts/build-perf-image.sh 生成官方形态的精简镜像。
#
# 依赖基镜像（nocobase-perf:deps）只在依赖指纹变化时重建：
#   yarn.lock、各 package.json、Dockerfile/清理脚本、patches 变化 → 重新安装依赖
#   仅源码/构建产物变化 → 直接复用基镜像，只覆盖 packages/ 与 dist，不访问 npm
#
# 依赖安装全部走本地缓存：Yarn 包来自宿主 `yarn cache dir`，esbuild 平台二进制来自
# docker/nocobase/.cache/esbuild（脚本会自动从已有镜像里提取一次）。缓存缺失时回退联网安装。
#
# 用法:
#   bash scripts/build-perf-optimized.sh [镜像标签]
# 默认:
#   bash scripts/build-perf-optimized.sh nocobase-perf:v2.2.55-optimized
#
# 环境变量:
#   FORCE_DEPS=1        强制重建依赖基镜像
#   DEPS_IMAGE=<tag>    自定义依赖基镜像标签（默认 nocobase-perf:deps）
set -euo pipefail

TAG="${1:-nocobase-perf:v2.2.55-optimized}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEPS_IMAGE="${DEPS_IMAGE:-nocobase-perf:deps}"
EMPTY_CACHE="$ROOT/docker/nocobase/empty-yarn-cache"
ESBUILD_CACHE="$ROOT/docker/nocobase/.cache/esbuild"

if ! command -v yarn >/dev/null 2>&1; then
  for node_bin in "$HOME"/.nvm/versions/node/*/bin; do
    [ -x "$node_bin/yarn" ] && PATH="$node_bin:$PATH"
  done
  export PATH
fi

if [ -z "${YARN_CACHE_DIR:-}" ]; then
  YARN_CACHE_DIR="$(yarn cache dir 2>/dev/null || true)"
fi
if [ -z "$YARN_CACHE_DIR" ] || [ ! -d "$YARN_CACHE_DIR" ]; then
  for candidate in "$HOME/Library/Caches/Yarn/v6" "$HOME/.cache/yarn/v6" "$HOME/.yarn-cache/v6"; do
    if [ -d "$candidate" ]; then
      YARN_CACHE_DIR="$candidate"
      break
    fi
  done
fi
if [ -z "$YARN_CACHE_DIR" ] || [ ! -d "$YARN_CACHE_DIR" ]; then
  YARN_CACHE_DIR="$EMPTY_CACHE"
  echo "未找到 Yarn 缓存，将回退联网安装"
else
  echo "使用 Yarn 缓存: $YARN_CACHE_DIR"
fi

FINGERPRINT="$(bash "$ROOT/scripts/yarn-deps-fingerprint.sh")"
CURRENT_FINGERPRINT=""
if docker image inspect "$DEPS_IMAGE" >/dev/null 2>&1; then
  CURRENT_FINGERPRINT="$(docker image inspect \
    --format '{{ index .Config.Labels "perf.deps.fingerprint" }}' \
    "$DEPS_IMAGE" 2>/dev/null || true)"
fi

echo "依赖指纹: ${FINGERPRINT}（基镜像当前: ${CURRENT_FINGERPRINT:-无}）"

if [ "${FORCE_DEPS:-0}" = "1" ] || [ "$CURRENT_FINGERPRINT" != "$FINGERPRINT" ]; then
  echo "依赖有变化，重建基镜像 ${DEPS_IMAGE} ..."
  bash "$ROOT/scripts/ensure-esbuild-binary.sh"
  docker build \
    --progress=plain \
    --target deps-build \
    --build-context "yarncache=$YARN_CACHE_DIR" \
    --build-context "esbuildbin=$ESBUILD_CACHE" \
    --label "perf.deps.fingerprint=$FINGERPRINT" \
    -f "$ROOT/docker/nocobase/Dockerfile-perf-local" \
    -t "$DEPS_IMAGE" \
    "$ROOT"
else
  echo "依赖未变化，复用 ${DEPS_IMAGE}，跳过 yarn install"
fi

echo "构建应用镜像 $TAG ..."
docker build \
  --progress=plain \
  --build-arg "DEPS_IMAGE=$DEPS_IMAGE" \
  -f "$ROOT/docker/nocobase/Dockerfile-perf-local" \
  -t "$TAG" \
  "$ROOT"

echo "Built: $TAG"
docker images "$TAG" --format '{{.Repository}}:{{.Tag}} {{.Size}}'
