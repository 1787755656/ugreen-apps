#!/bin/bash
set -euo pipefail

# Usage: build.sh <version e.g. 2.6.4> <arch: amd64|arm64>
#
# EasyTier 是【Docker 型应用】(monorepo 里第一个):不拆镜像取二进制,
# 而是把整个 majosissi/easytier 镜像打进包——平台在安装时把
# rootfs_<arch>/images/ 里的 tar docker load 进本地镜像库,compose 引用
# 改标后的 personal/easytier:<version>(平台禁止 latest tag,上游又只有
# latest/pre/ci 三个浮动 tag,故按内容版本改标;与 aigw/imgocr 的
# personal/<app>:<version> 惯例一致)。
#
# ⚠ ugcli check 对 support_arch 声明的【每个】架构都要求 images/ 里有
#   镜像 tar("missing image tar for service"),而 CI 的 matrix 每个架构
#   一个 job——所以这里不看 ARCH 参数、一次把两个架构的 tar 都备齐;
#   ARCH 参数只用于日志与断言(两个 job 产物等价,pack 各取所需)。

VERSION="${1:?VERSION is required}"
ARCH="${2:?ARCH is required (amd64|arm64)}"

case "$ARCH" in
  amd64|arm64) ;;
  *) echo "Unsupported arch: $ARCH" >&2; exit 1 ;;
esac

IMAGE_REPO="majosissi/easytier"
IMAGE_TAG="latest"
IMAGE_SRC="${IMAGE_REPO}:${IMAGE_TAG}"
IMAGE_DST="personal/easytier:${VERSION}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/meta.env"

APPDIR="$REPO_ROOT/$PROJECT_DIR"

echo "==> Bundling image ${IMAGE_SRC} as ${IMAGE_DST} (both archs)"

# 从 Docker Hub tags API 一次取回两个架构的【平台 manifest digest】。
# 为什么按 digest 拉而不是 docker pull --platform repo:latest：
# 多架构 tag 下两个架构共享同一个 tag / manifest list，同一 job 里先拉
# amd64 再拉 arm64 时，第二次 `docker pull --platform linux/arm64` 会因本地
# 已有该 tag 而报 "Image is up to date" 跳过（或把 tag 指回已缓存的
# amd64 镜像），inspect 出来 Architecture=amd64，触发
# "期望 arm64 镜像,实际 amd64" 失败（deepseek-harness 2026-12-24 踩过同款，
# 修法一致：repo@digest 按架构单层 manifest 拉取，两架构互不干扰）。
# 同一次 API 响应里取两个 digest，保证两份产物来自同一时刻的 :latest 快照。
TAG_JSON=""
for i in 1 2 3; do
  if TAG_JSON=$(curl -fsS --max-time 30 \
      "https://hub.docker.com/v2/repositories/${IMAGE_REPO}/tags/${IMAGE_TAG}"); then
    break
  fi
  echo "Docker Hub tags API attempt $i failed, retrying in 5s..." >&2
  sleep 5
done
[ -n "$TAG_JSON" ] || {
  echo "::error::无法访问 Docker Hub tags API 获取 ${IMAGE_SRC} 的架构 digest" >&2
  exit 1
}

arch_digest() {
  local arch="$1" digest
  digest=$(printf '%s' "$TAG_JSON" | jq -r --arg arch "$arch" \
    '.images[]? | select(.os == "linux" and .architecture == $arch) | .digest' | head -1)
  if [ -z "$digest" ] || [ "$digest" = "null" ]; then
    echo "::error::Docker Hub 上 ${IMAGE_SRC} 找不到 linux/${arch} 平台镜像" >&2
    exit 1
  fi
  printf '%s' "$digest"
}

AMD64_REF="${IMAGE_REPO}@$(arch_digest amd64)"
ARM64_REF="${IMAGE_REPO}@$(arch_digest arm64)"
echo "==> pinned refs: amd64=${AMD64_REF} arm64=${ARM64_REF}"

# Docker Hub 匿名拉取限流重试
pull_retry() {
  local platform="$1" ref="$2"
  for i in 1 2 3; do
    if docker pull --platform "linux/$platform" "$ref"; then return 0; fi
    echo "pull linux/$platform attempt $i failed, retrying in 20s..." >&2
    sleep 20
  done
  echo "::error::docker pull --platform linux/$platform ${ref} failed after retries" >&2
  exit 1
}

mkdir -p "$APPDIR/rootfs_amd64/images" "$APPDIR/rootfs_arm64/images"

# ---- amd64:runner 本机架构,可以直接跑起来做内容版本断言 ----
pull_retry amd64 "$AMD64_REF"
docker tag "$AMD64_REF" "$IMAGE_DST"
GOT=$(docker run --rm --entrypoint easytier-core "$IMAGE_DST" --version 2>/dev/null | head -1)
echo "==> image content: ${GOT}"
# 把 2.6.4-8428a89d 或 2.6.4 都算匹配 2.6.4;防止 :latest 指向的内容与
# check-version 阶段探测到的版本不一致(上游恰好在两次 job 之间重新推送)
printf '%s' "$GOT" | grep -qE "^easytier-core v?${VERSION}([-.-].*)?$" || {
  echo "::error::镜像内容版本(${GOT})与目标版本 ${VERSION} 不符 —— 上游 :latest 可能已更新,请重新触发或核对版本" >&2
  exit 1
}
docker save -o "$APPDIR/rootfs_amd64/images/easytier-${VERSION}-amd64.tar" "$IMAGE_DST"

# ---- arm64:manifest 拉取不需要 qemu;不能跑,断言架构字段 ----
pull_retry arm64 "$ARM64_REF"
docker tag "$ARM64_REF" "$IMAGE_DST"
ARCH_FIELD=$(docker image inspect "$IMAGE_DST" --format '{{.Architecture}}')
[ "$ARCH_FIELD" = "arm64" ] || {
  echo "::error::期望 arm64 镜像,实际 ${ARCH_FIELD}" >&2
  exit 1
}
docker save -o "$APPDIR/rootfs_arm64/images/easytier-${VERSION}-arm64.tar" "$IMAGE_DST"

# ---- compose 里的镜像 tag 跟着版本走(与 project.yaml 的 sed 同机制) ----
sed -i -E "s#image: personal/easytier:.*#image: personal/easytier:${VERSION}#" \
  "$APPDIR/rootfs_common/docker-compose.yaml"
grep -n "image: personal/easytier" "$APPDIR/rootfs_common/docker-compose.yaml"

ls -lh "$APPDIR"/rootfs_*/images/
echo "==> Done: both image tars ready (request arch: $ARCH)"
