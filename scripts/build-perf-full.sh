#!/usr/bin/env bash
# 生成「官方 -full 形态」的本地镜像：在已精简的 release 镜像之上补齐官方 Dockerfile-full 的
# runtime-base（nginx / LibreOffice / Oracle Instant Client / mysql+mysqldump / pg_dump 16+17 / 字体），
# 然后 squash 成单层，避免 apt 与 dpkg 的中间层留在镜像里。
#
# 用法:
#   bash scripts/build-perf-full.sh [源镜像] [目标镜像]
# 默认:
#   bash scripts/build-perf-full.sh nocobase-perf:v2.2.59-release nocobase-perf:v2.2.59-release-full
#
# 环境变量:
#   USE_ALIYUN_MIRROR=0  切换回官方 Debian / PGDG 源（默认走阿里云镜像）
set -euo pipefail

BASE="${1:-nocobase-perf:v2.2.59-release}"
TAG="${2:-nocobase-perf:v2.2.59-release-full}"
LAYER="${TAG}-layer"
CID=""
trap '[ -n "$CID" ] && docker rm -f "$CID" >/dev/null 2>&1 || true' EXIT

ARCH="$(docker info --format '{{.Architecture}}' 2>/dev/null || uname -m)"
case "$ARCH" in
  x86_64 | amd64) ARCH=amd64 ;;
  aarch64 | arm64) ARCH=arm64 ;;
  *)
    echo "Unsupported architecture: $ARCH" >&2
    exit 1
    ;;
esac

echo "Base image: $BASE ($ARCH)"
docker build \
  --build-arg RELEASE_IMAGE="$BASE" \
  --build-arg TARGETARCH="$ARCH" \
  --build-arg USE_ALIYUN_MIRROR="${USE_ALIYUN_MIRROR:-1}" \
  -f docker/nocobase/Dockerfile-perf-full \
  -t "$LAYER" \
  docker/nocobase

# squash：apt/dpkg 的临时层在 export/import 后只剩实际文件系统
CID="$(docker create "$LAYER")"
docker export "$CID" \
  | docker import \
      --change 'ENV NOCOBASE_RUNNING_IN_DOCKER=true NB_SKIP_STARTUP_UPDATE=1 APP_ENV=production TZ=UTC' \
      --change 'WORKDIR /app/nocobase' \
      --change 'EXPOSE 80' \
      --change 'ENTRYPOINT ["/app/nocobase/docker/nocobase/docker-entrypoint-perf.sh"]' \
      - "$TAG"

docker rm -f "$CID" >/dev/null 2>&1
CID=""
docker rmi "$LAYER" >/dev/null 2>&1 || true
echo "Built: $TAG"
docker images "$TAG" --format '{{.Repository}}:{{.Tag}} {{.Size}}'
