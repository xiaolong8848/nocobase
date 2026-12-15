#!/usr/bin/env bash
# 计算依赖指纹：只要依赖声明或安装方式不变，就复用已有的依赖基镜像，
# 避免每次打包都执行 yarn install / 访问 npm。
#
# 覆盖范围：yarn.lock、所有非产物目录的 package.json、Dockerfile 与依赖安装脚本、
# 以及 patch-package 的 patches 目录（若存在）。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

{
  cat yarn.lock
  find . -name package.json \
    -not -path './node_modules/*' \
    -not -path '*/node_modules/*' \
    -not -path '*/dist/*' \
    -not -path '*/lib/*' \
    -not -path '*/es/*' \
    -not -path './.git/*' \
    -not -path './storage/*' \
    | LC_ALL=C sort \
    | while IFS= read -r file; do cat "$file"; done
  cat docker/nocobase/Dockerfile-perf-local \
      docker/nocobase/Dockerfile-perf-local.dockerignore \
      docker/nocobase/install-deps-offline.sh \
      docker/nocobase/cleanup-node-modules.sh \
      scripts/prune-node-modules.mjs
  if [ -d patches ]; then
    find patches -type f | LC_ALL=C sort | while IFS= read -r file; do cat "$file"; done
  fi
} | shasum -a 256 | awk '{print substr($1, 1, 16)}'
