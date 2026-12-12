#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/TransInput.app"
EXECUTABLE="$APP/Contents/MacOS/TransInput"

echo "=== TransInput 诊断 ==="
echo ""
echo "系统：macOS $(sw_vers -productVersion)，芯片架构 $(uname -m)"

if [ ! -d "$APP" ]; then
    echo "错误：找不到 App：$APP"
    exit 1
fi

echo "版本：$(plutil -extract CFBundleVersion raw "$APP/Contents/Info.plist")"
echo "可执行文件："
file "$EXECUTABLE"

if codesign --verify --deep --strict "$APP" 2>/dev/null; then
    echo "签名：有效"
else
    echo "签名：异常，请重新运行 macos/Scripts/Build.command"
fi

echo ""
echo "=== 最近日志 ==="
if [ -f /tmp/TransInput.log ]; then
    tail -n 80 /tmp/TransInput.log
else
    echo "暂无日志。请先启动 TransInput，再说一句话，然后重新诊断。"
fi
