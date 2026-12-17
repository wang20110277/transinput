#!/bin/bash
set -euo pipefail
export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP="$ROOT/TransInput.app"

echo "=== TransInput 重新打包 ==="
echo ""

echo "1. 关闭当前运行的 TransInput..."
pkill -f "$APP/Contents/MacOS/TransInput" 2>/dev/null || true
sleep 1

echo "2. 重新创建 App 包..."
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Config/Info.plist "$APP/Contents/Info.plist"
cp Config/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"

echo "3. 编译源码..."
ARM_BINARY=/tmp/TransInput-arm64
X86_BINARY=/tmp/TransInput-x86_64

swiftc -swift-version 5 -O \
  -target arm64-apple-macos13.0 \
  -module-cache-path /tmp/swift-cache-voicewake-arm64 \
  Sources/main.swift \
  Sources/Agent/Command.swift \
  Sources/Agent/Planner.swift \
  Sources/Agent/AgentSettings.swift \
  Sources/Agent/ConfirmCapsule.swift \
  Sources/Agent/AgentLoop.swift \
  Sources/Agent/AgentSession.swift \
  Sources/Agent/IntentRouter.swift \
  Sources/Agent/ScreenAgent.swift \
  -o "$ARM_BINARY"

swiftc -swift-version 5 -O \
  -target x86_64-apple-macos13.0 \
  -module-cache-path /tmp/swift-cache-voicewake-x86_64 \
  Sources/main.swift \
  Sources/Agent/Command.swift \
  Sources/Agent/Planner.swift \
  Sources/Agent/AgentSettings.swift \
  Sources/Agent/ConfirmCapsule.swift \
  Sources/Agent/AgentLoop.swift \
  Sources/Agent/AgentSession.swift \
  Sources/Agent/IntentRouter.swift \
  Sources/Agent/ScreenAgent.swift \
  -o "$X86_BINARY"

lipo -create -output "$APP/Contents/MacOS/TransInput" "$ARM_BINARY" "$X86_BINARY"

echo "4. 签名..."
xattr -cr "$APP" 2>/dev/null || true
SIGN_IDENTITY=$(security find-identity 2>/dev/null | grep '"VoiceWake Dev"' | head -1 | sed 's/.*"\(.*\)".*/\1/')
if [ -n "$SIGN_IDENTITY" ]; then
  echo "使用稳定签名证书：${SIGN_IDENTITY}（权限授权跨编译保留）"
  codesign --force --sign "$SIGN_IDENTITY" "$APP"
else
  echo "⚠️  未找到稳定签名证书「VoiceWake Dev」，退回 ad-hoc 签名。"
  echo "    ad-hoc 每次重编译都会使辅助功能/麦克风等授权失效。"
  echo "    一次性创建证书的方法见 docs/Development.md「稳定签名」。"
  codesign --force --sign - "$APP"
fi
codesign --verify --deep --strict "$APP"

echo ""
echo "打包完成：$APP"
file "$APP/Contents/MacOS/TransInput"
echo "双击 TransInput.app 即可运行。"
