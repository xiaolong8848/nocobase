#!/bin/sh
set -e

cd /app/nocobase

# 默认由应用直接监听 APP_PORT（与本仓库既有部署方式一致）。
# 需要官方 full 形态的 nginx 反向代理时设置 NOCOBASE_PROXY_PROVIDER=nginx：
# nginx 监听 80，应用默认退到 13000。
if [ "${NOCOBASE_PROXY_PROVIDER:-}" = "nginx" ]; then
  if ! command -v nginx >/dev/null 2>&1; then
    echo 'NOCOBASE_PROXY_PROVIDER=nginx requires the full image (nginx is not installed)' >&2
    exit 1
  fi
  export APP_PORT="${APP_PORT:-13000}"
  yarn nocobase create-nginx-conf
  rm -f /etc/nginx/conf.d/nocobase.conf
  ln -s /app/nocobase/storage/nocobase.conf /etc/nginx/conf.d/nocobase.conf
  nginx
  echo "nginx started on :80, app upstream :${APP_PORT}"
fi

echo "NocoBase perf image: APP_ENV=${APP_ENV:-development}, APP_PORT=${APP_PORT:-80}, DB_HOST=${DB_HOST:-postgres16}, DB_DATABASE=${DB_DATABASE:-nocobase_perf_docker}"

exec yarn start
