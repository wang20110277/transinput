#!/bin/bash
# 打包 TransInput.dmg:拖入 Applications 即装。
# 用法:双击或 bash Scripts/PackDmg.command
# DMG 里的 App 沿用 Build.command 的稳定签名,授权在本机跨安装保留。

set -euo pipefail
export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP="$ROOT/TransInput.app"
VERSION="$(cat "$ROOT/../VERSION" | tr -d '[:space:]')"
DMG="$ROOT/TransInput-v${VERSION}.dmg"

if [ ! -d "$APP" ]; then
    echo "未找到 $APP,先运行 ./Scripts/Build.command"
    exit 1
fi

echo "=== 打包 TransInput v${VERSION} DMG ==="

STAGING="/tmp/TransInput-dmg-staging"
rm -rf "$STAGING" "$DMG"
mkdir -p "$STAGING"
cp -R "$APP" "$STAGING/"
ln -s /Applications "$STAGING/Applications"

echo "1/2 生成磁盘映像..."
hdiutil create -volname "TransInput" \
    -srcfolder "$STAGING" \
    -format UDZO \
    -ov \
    "$DMG" -quiet

echo "2/2 校验..."
hdiutil verify "$DMG" -quiet && echo "校验通过"

rm -rf "$STAGING"

echo ""
echo "完成:${DMG}"
du -h "$DMG" | cut -f1 | xargs -I{} echo "大小:{}"
echo "双击 DMG,把 TransInput 拖入 Applications 文件夹即完成安装。"
