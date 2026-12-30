#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_DIR"
FILE_VERSION="$(grep -E '^LUTRA_VERSION=' "$REPO_DIR/VERSION" 2>/dev/null | head -n 1 | cut -d'=' -f2- | tr -d '[:space:]' || true)"
VERSION="${LUTRA_VERSION:-${FILE_VERSION:-1.3.4}}"

BRANCH="${1:-$(git rev-parse --abbrev-ref HEAD)}"
if [[ -z "$BRANCH" || "$BRANCH" == "HEAD" ]]; then
  echo "ERROR: Detached HEAD. Pass an explicit branch name: $0 <branch>"
  exit 1
fi

echo "==> 1/3 推送 LutraTV 代码与 GitHub Actions 工作流到远程仓库（分支：$BRANCH）..."
git push -u origin "$BRANCH"

echo "==> 2/3 在 otter 服务器部署 atvloadly 自动续签服务（端口 5533）..."
STACK_ROOT=$(ssh -o ConnectTimeout=8 otter 'for d in /opt/stacks /srv/stacks "$HOME/stacks" "$HOME/dockge/stacks"; do [ -d "$d" ] && echo "$d" && break; done || echo "$HOME/stacks"')
TARGET_DIR="${STACK_ROOT}/atvloadly"

ssh otter "mkdir -p '${TARGET_DIR}/data'"
scp "$REPO_DIR/deploy/atvloadly/docker-compose.yml" "otter:${TARGET_DIR}/compose.yaml"

ssh otter "set -e
cd '${TARGET_DIR}'
echo 'Stack directory: ${TARGET_DIR}'
systemctl is-active avahi-daemon || echo 'WARNING: avahi-daemon is not active'
if ! docker compose pull; then
  sed -i 's|docker.1ms.run/|docker.xuanyuan.me/|g' compose.yaml
  docker compose pull
fi
docker compose up -d
sleep 3
docker ps --filter name=atvloadly --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
curl -sI --max-time 5 127.0.0.1:5533 | head -n 5 || true
"

echo ""
echo "==> 3/3 全部部署就绪："
echo "  1) 浏览器打开 atvloadly 自动续签后台：${ATVLOADLY_HOST:-otter.local}:5533"
echo "  2) 打开 GitHub 仓库 Actions 页面，下载 Build LutraTV 产出的 LutraTV-${VERSION}-tvOS.ipa"
