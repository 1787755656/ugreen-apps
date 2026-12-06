#!/bin/bash
set -euo pipefail

# 拾光便签（shiguang-notes）—— 上游发 GitHub Release 且 tag 就是 vX.Y.Z，
# 所以版本号直接取 releases/latest；没有 Release 时退回 tags 列表。
# 上游有更新 → 版本号变化 → resolve-release-tag.sh 看不到同名 tag → 触发构建，
# 这就是「上游更新自动构建」的实现方式（配合 build-apps.yml 的每日 schedule）。

INPUT_VERSION="${1:-}"

error() {
  echo "[ERROR] $1" >&2
  exit 1
}

if [ -n "$INPUT_VERSION" ]; then
  VERSION="$INPUT_VERSION"
  UPSTREAM_TAG="v${VERSION}"
else
  UPSTREAM_TAG=$(gh api repos/Alicace/shiguang-notes/releases/latest --jq '.tag_name' 2>/dev/null || true)

  if [ -z "$UPSTREAM_TAG" ] || [ "$UPSTREAM_TAG" = "null" ]; then
    # 没有 Release 时按 tag 排（v0.9.10 要排在 v0.9.9 之后，所以用 sort -V）
    UPSTREAM_TAG=$(curl -sL https://api.github.com/repos/Alicace/shiguang-notes/tags \
      | jq -r '.[].name' | sort -V | tail -1)
  fi

  [ -n "$UPSTREAM_TAG" ] && [ "$UPSTREAM_TAG" != "null" ] \
    || error "无法确定 shiguang-notes 的最新版本"

  VERSION="${UPSTREAM_TAG#v}"
fi

[ -n "$VERSION" ] || error "版本号为空"

# project.yaml 只允许 x.y.z：上游若带 -rc1 / b9 之类后缀，截前三段
PROJECT_VERSION=$(echo "$VERSION" | sed -E 's/^([0-9]+\.[0-9]+\.[0-9]+).*/\1/')

echo "VERSION=$VERSION"
echo "PROJECT_VERSION=$PROJECT_VERSION"
echo "UPSTREAM_TAG=$UPSTREAM_TAG"

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "version=$VERSION" >> "$GITHUB_OUTPUT"
  echo "project_version=$PROJECT_VERSION" >> "$GITHUB_OUTPUT"
  echo "upstream_tag=$UPSTREAM_TAG" >> "$GITHUB_OUTPUT"
fi
