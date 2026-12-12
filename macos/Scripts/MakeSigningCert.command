#!/bin/bash
# 一次性创建稳定的本地代码签名证书「VoiceWake Dev」。
# 之后 Build.command 会自动使用它,重编译不再丢失辅助功能/麦克风等授权。
# 导入钥匙串时系统可能要求输入登录密码,按提示确认即可。

set -euo pipefail
cd "$(dirname "$0")/.."

IDENTITY="VoiceWake Dev"

if security find-identity 2>/dev/null | grep -q "\"$IDENTITY\""; then
    echo "证书「$IDENTITY」已存在,无需重复创建。"
    exit 0
fi

echo "=== 创建稳定签名证书 $IDENTITY ==="

CNF=/tmp/vw-cert.cnf
cat > "$CNF" << 'EOF'
[req]
distinguished_name=dn
x509_extensions=v3
prompt=no
[dn]
CN=VoiceWake Dev
O=Local Development
[v3]
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
EOF

openssl req -x509 -newkey rsa:2048 \
    -keyout /tmp/vw.key -out /tmp/vw.crt \
    -days 3650 -nodes -config "$CNF" 2>/dev/null

# -legacy: openssl 3.x 默认算法与 macOS 钥匙串不兼容(PKCS12 MAC 校验失败)
openssl pkcs12 -export -out /tmp/vw.p12 \
    -inkey /tmp/vw.key -in /tmp/vw.crt \
    -passout pass:vwtemp123 -name "$IDENTITY" -legacy 2>/dev/null \
|| openssl pkcs12 -export -out /tmp/vw.p12 \
    -inkey /tmp/vw.key -in /tmp/vw.crt \
    -passout pass:vwtemp123 -name "$IDENTITY" \
    -macalg sha1 -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES

security import /tmp/vw.p12 \
    -k ~/Library/Keychains/login.keychain-db \
    -P vwtemp123 -T /usr/bin/codesign

rm -f /tmp/vw.key /tmp/vw.p12 /tmp/vw.crt "$CNF"

echo ""
echo "完成。当前签名身份(未加入信任库也能用于 codesign,无需再改信任设置):"
security find-identity | grep "$IDENTITY" || true
echo ""
echo "下一步:重新运行 ./macos/Scripts/Build.command,然后到系统设置最后一次授权"
echo "(辅助功能 / 麦克风 / 语音识别),以后重编译不再需要。"
