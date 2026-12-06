#!/bin/bash
set -euo pipefail

# Usage: build.sh <version e.g. 0.9.5> <arch: amd64|arm64>
#
# 拾光便签 = 上游 fnOS 原生应用（Node 服务 + Vite 前端）移植成 UGOS Pro 原生包。
# 这里从上游 tag 的源码现构建，步骤：
#   1. 下 tag 源码 → 打 patches/*.patch（UGOS inner 适配，见补丁头注释）
#   2. 前端 vite build → rootfs_common/www（inner 网关的静态根）
#   3. 服务端 tsc → rootfs_<arch>/app/dist-server
#   4. 生产依赖按目标架构装（sharp 的 @img 包按 arch 取，不是宿主机的）
#   5. 官方 Node 22 运行时 → rootfs_<arch>/bin/node
#
# 为什么不用 upstream 自带的 fnos:build：它依赖一个预置的 Linux 运行时目录，
# 而且产出的是飞牛 fpk 的布局（unix socket + www 挂在 /app/fnnotes-m0）。

VERSION="${1:?VERSION is required}"
ARCH="${2:?ARCH is required (amd64|arm64)}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/meta.env"

# 已验证过的运行时（Node 22 全系 ABI 127；sharp 0.35 拷的是官方 linux 预编译件）
NODE_VERSION="22.23.3"

ROOTFS="$REPO_ROOT/$PROJECT_DIR/rootfs_${ARCH}"
COMMON="$REPO_ROOT/$PROJECT_DIR/rootfs_common"
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

case "$ARCH" in
  amd64) NODE_ARCH="x64";   SHARP_ARCH="x64";   ELF_MACHINE="x86-64" ;;
  arm64) NODE_ARCH="arm64"; SHARP_ARCH="arm64"; ELF_MACHINE="aarch64" ;;
  *) echo "Unsupported arch: $ARCH" >&2; exit 1 ;;
esac

echo "==> Building 拾光便签 ${VERSION} (${ARCH})"

# ---- 1. 上游源码 + 补丁 ----
SRC_TAR="https://github.com/Alicace/shiguang-notes/archive/refs/tags/v${VERSION}.tar.gz"
echo "==> Downloading upstream source: ${SRC_TAR}"
curl -fL --retry 3 --retry-delay 2 -o "$WORK_DIR/src.tar.gz" "$SRC_TAR"
mkdir -p "$WORK_DIR/src"
tar xzf "$WORK_DIR/src.tar.gz" -C "$WORK_DIR/src" --strip-components=1

for p in "$SCRIPT_DIR"/patches/*.patch; do
  echo "==> Applying $(basename "$p")"
  ( cd "$WORK_DIR/src" && patch -p1 --batch --forward < "$p" )
done

# 补丁打了没有的硬断言：漏一个补丁 → 打包出来的东西在 inner 网关下是废的
grep -q 'imagePublicBase' "$WORK_DIR/src/server/index.ts" \
  || { echo "::error::patch 0001 not applied (imagePublicBase missing)"; exit 1; }
grep -q 'shiguang.session.token' "$WORK_DIR/src/src/lib/session-token.ts" \
  || { echo "::error::patch 0001 not applied (session-token.ts missing)"; exit 1; }

# ---- 2. 依赖（含 devDeps，前端要用 vite / tsc）----
echo "==> Installing build dependencies"
(
  cd "$WORK_DIR/src"
  export PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1
  npm ci --no-audit --no-fund
)

# ---- 3. 前端 ----
echo "==> Building frontend (vite)"
(
  cd "$WORK_DIR/src"
  node node_modules/vite/bin/vite.js build
)

# ---- 4. 服务端 ----
echo "==> Compiling server (tsc)"
(
  cd "$WORK_DIR/src"
  node node_modules/typescript/bin/tsc -p tsconfig.server.json
)

# ---- 5. 生产依赖树（目标架构）----
echo "==> Installing production dependencies for linux/${SHARP_ARCH}"
mkdir -p "$WORK_DIR/prod"
cp "$WORK_DIR/src/package.json" "$WORK_DIR/src/package-lock.json" "$WORK_DIR/prod/"
(
  cd "$WORK_DIR/prod"
  npm ci --omit=dev --ignore-scripts --no-audit --no-fund
)

SHARP_VERSION=$(node -p "require('$WORK_DIR/prod/node_modules/sharp/package.json').version")
LIBVIPS_VERSION=$(node -p "require('$WORK_DIR/prod/node_modules/sharp/package.json').optionalDependencies['@img/sharp-libvips-linux-${SHARP_ARCH}']")
echo "    sharp ${SHARP_VERSION} / libvips ${LIBVIPS_VERSION}"

mkdir -p "$WORK_DIR/prod/node_modules/@img"
curl -fL --retry 3 -o "$WORK_DIR/sharp.tgz" \
  "https://registry.npmjs.org/@img/sharp-linux-${SHARP_ARCH}/-/sharp-linux-${SHARP_ARCH}-${SHARP_VERSION}.tgz"
curl -fL --retry 3 -o "$WORK_DIR/libvips.tgz" \
  "https://registry.npmjs.org/@img/sharp-libvips-linux-${SHARP_ARCH}/-/sharp-libvips-linux-${SHARP_ARCH}-${LIBVIPS_VERSION}.tgz"
tar xzf "$WORK_DIR/sharp.tgz" -C "$WORK_DIR"
mv "$WORK_DIR/package" "$WORK_DIR/prod/node_modules/@img/sharp-linux-${SHARP_ARCH}"
tar xzf "$WORK_DIR/libvips.tgz" -C "$WORK_DIR"
mv "$WORK_DIR/package" "$WORK_DIR/prod/node_modules/@img/sharp-libvips-linux-${SHARP_ARCH}"

# ---- 6. Node 运行时 ----
echo "==> Fetching Node ${NODE_VERSION} (linux-${NODE_ARCH})"
curl -fL --retry 3 -o "$WORK_DIR/node.tar.xz" \
  "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-${NODE_ARCH}.tar.xz"
mkdir -p "$WORK_DIR/nodebin"
tar -xJf "$WORK_DIR/node.tar.xz" --strip-components=2 -C "$WORK_DIR/nodebin" \
  "node-v${NODE_VERSION}-linux-${NODE_ARCH}/bin/node"

# ---- 7. 组装 rootfs ----
echo "==> Assembling $ROOTFS"
rm -rf "$ROOTFS"
mkdir -p "$ROOTFS/bin" "$ROOTFS/app"

cp "$WORK_DIR/nodebin/node" "$ROOTFS/bin/node"
chmod 755 "$ROOTFS/bin/node"

rsync -a "$WORK_DIR/src/dist-server/" "$ROOTFS/app/dist-server/"
rsync -a "$WORK_DIR/src/public/" "$ROOTFS/app/public/"
rsync -a "$WORK_DIR/src/skills/" "$ROOTFS/app/skills/"
cp "$WORK_DIR/src/LICENSE" "$WORK_DIR/src/NOTICE" "$ROOTFS/app/"
printf '{"type":"module","private":true,"version":"%s"}\n' "$VERSION" > "$ROOTFS/app/package.json"

# 生产依赖：workerd 里多装了 playwright（上游把它写在 dependencies 里，
# 但服务端只有 `import type`，运行时用不到；包内也不带 Chromium）。
# 用 rsync exclude 而不是 rm，避免本机删除守卫和大目录 unlink。
rsync -a \
  --exclude 'playwright' \
  --exclude 'playwright-core' \
  --exclude '.bin' \
  --exclude '@img' \
  "$WORK_DIR/prod/node_modules/" "$ROOTFS/app/node_modules/"
mkdir -p "$ROOTFS/app/node_modules/@img"
# @img/colour 是 sharp 的纯 JS 依赖，必须带上
# 注意 rsync 的尾斜杠语义：源和目标都写 `.../`，否则会套成 colour/colour/
mkdir -p "$ROOTFS/app/node_modules/@img/colour"
rsync -a "$WORK_DIR/prod/node_modules/@img/colour/" "$ROOTFS/app/node_modules/@img/colour/"
# 目标架构的 sharp 原生件（宿主机那份 x64 预编译件不能进包）
tmp_img="$WORK_DIR/img-final"
mkdir -p "$tmp_img"
cp -R "$WORK_DIR/prod/node_modules/@img/sharp-linux-${SHARP_ARCH}" "$tmp_img/"
cp -R "$WORK_DIR/prod/node_modules/@img/sharp-libvips-linux-${SHARP_ARCH}" "$tmp_img/"
rsync -a "$tmp_img/" "$ROOTFS/app/node_modules/@img/"

# ---- 8. 前端静态根（inner 网关 root=/ugreen/www/<appid>）----
echo "==> Syncing frontend into rootfs_common/www"
rm -rf "$COMMON/www"
mkdir -p "$COMMON/www"
rsync -a "$WORK_DIR/src/dist/" "$COMMON/www/"

# 网关不做 SPA fallback：给客户端深链各放一份 index.html（前端按 pathname 分流）
for route in superadmin changelog promo/editor promo/pages; do
  mkdir -p "$COMMON/www/$route"
  cp "$COMMON/www/index.html" "$COMMON/www/$route/index.html"
done

# ---- 9. 断言 ----
echo "==> Verifying package tree"

file "$ROOTFS/bin/node" | grep -q "$ELF_MACHINE" \
  || { echo "::error::bin/node 架构不对"; file "$ROOTFS/bin/node"; exit 1; }

SHARP_NATIVE=$(find "$ROOTFS/app/node_modules/@img/sharp-linux-${SHARP_ARCH}" -name '*.node' | head -1)
[ -n "$SHARP_NATIVE" ] || { echo "::error::sharp 原生模块缺失"; exit 1; }
file "$SHARP_NATIVE" | grep -q "$ELF_MACHINE" \
  || { echo "::error::sharp 原生模块架构不对"; file "$SHARP_NATIVE"; exit 1; }

for must in \
  node_modules/express/package.json \
  node_modules/sharp/package.json \
  node_modules/qiniu/package.json \
  node_modules/react-dom/server.js \
  node_modules/@img/colour/package.json \
  dist-server/server/index.js \
  public/brand/shiguang-app-icon.png \
  skills/notes-workspace-api \
  package.json ; do
  [ -e "$ROOTFS/app/$must" ] || { echo "::error::打包树缺少 app/$must"; exit 1; }
done

[ ! -d "$ROOTFS/app/node_modules/playwright" ] \
  || { echo "::error::playwright 不应进包"; exit 1; }

[ -f "$COMMON/www/index.html" ] || { echo "::error::www/index.html 缺失"; exit 1; }
grep -q '/assets/' "$COMMON/www/index.html" \
  || { echo "::error::www/index.html 里没有 /assets/ 引用"; exit 1; }

[ -f "$COMMON/icon.png" ] || { echo "::error::rootfs_common/icon.png 缺失（图标是入库文件）"; exit 1; }
ICON_BYTES=$(wc -c < "$COMMON/icon.png" | tr -d ' ')
[ "$ICON_BYTES" -lt 102400 ] || { echo "::error::icon.png 超过 100KB (${ICON_BYTES}B)"; exit 1; }

# 悬空软链会让 ugcli pack 的 DirCopy 直接失败
while IFS= read -r link; do
  [ -e "$link" ] || { echo "::error::悬空软链：$link"; exit 1; }
done < <(find "$ROOTFS/app/node_modules" -type l)

echo "==> Done: $(du -sh "$ROOTFS" | cut -f1) rootfs, $(du -sh "$COMMON/www" | cut -f1) www"
