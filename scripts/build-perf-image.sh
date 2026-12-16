#!/usr/bin/env bash
# 生成“官方形态”的本地性能镜像：从已构建并验证过的源镜像出发，
# 删除 packages/ 下的源码与测试，只保留 dist/lib/es 等发布产物，并 squash 成单层。
#
# 用法:
#   bash scripts/build-perf-image.sh [源镜像] [目标镜像]
# 默认:
#   bash scripts/build-perf-image.sh nocobase-perf:v2.2.59-optimized nocobase-perf:v2.2.59-release
set -euo pipefail

BASE="${1:-nocobase-perf:v2.2.59-optimized}"
TAG="${2:-nocobase-perf:v2.2.59-release}"
PRUNED="${TAG}-pruned"
CONTEXT="$(mktemp -d)"
CID=""
trap 'rm -rf "$CONTEXT"; [ -n "$CID" ] && docker rm -f "$CID" >/dev/null 2>&1 || true' EXIT

cat > "$CONTEXT/Dockerfile" <<'EOF'
ARG BASE_IMAGE
FROM ${BASE_IMAGE}

# CLI 的 bin 入口直接 require('../src/index.ts')，保留这几个包的 src；其余源码移除。
RUN for d in /app/nocobase/packages/*/*/src /app/nocobase/packages/*/*/*/src; do \
      [ -d "$d" ] || continue; \
      case "$d" in \
        */core/cli-v1/src|*/core/cli/src|*/core/app/src) continue;; \
      esac; \
      rm -rf "$d"; \
    done \
    && for d in /app/nocobase/packages/*/*/__tests__ /app/nocobase/packages/*/*/*/__tests__; do \
      [ -d "$d" ] && rm -rf "$d" || true; \
    done \
    && find /app/nocobase/packages -type f \( -name '*.map' -o -name '*.md' \) -delete \
    && rm -rf /app/nocobase/docs

RUN node -e 'require("@nocobase/plugin-ai/dist/server"); require("@nocobase/plugin-workflow/dist/server"); require("@nocobase/plugin-file-manager/dist/server"); console.log("artifacts OK")'
EOF

echo "Base image: $BASE"
docker build --build-arg BASE_IMAGE="$BASE" -t "$PRUNED" "$CONTEXT"

# squash：docker export/import 丢掉被删除的历史层，镜像只保留实际文件系统
CID="$(docker create "$PRUNED")"
docker export "$CID" \
  | docker import \
      --change 'ENV NOCOBASE_RUNNING_IN_DOCKER=true NB_SKIP_STARTUP_UPDATE=1 APP_ENV=production TZ=UTC' \
      --change 'WORKDIR /app/nocobase' \
      --change 'ENTRYPOINT ["/app/nocobase/docker/nocobase/docker-entrypoint-perf.sh"]' \
      - "$TAG"

docker rm -f "$CID" >/dev/null 2>&1
CID=""
docker rmi "$PRUNED" >/dev/null 2>&1 || true
echo "Built: $TAG"
docker images "$TAG" --format '{{.Repository}}:{{.Tag}} {{.Size}}'
