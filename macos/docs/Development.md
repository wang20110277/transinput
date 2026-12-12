# 开发说明

## 技术栈

- Swift 5
- AppKit / NSPanel
- Speech framework
- AVAudioEngine
- CoreAudio
- Accessibility API

源码集中在 `macos/Sources/main.swift`。项目保持单文件结构，方便维护和直接编译。

## 构建

```bash
./macos/Scripts/Build.command
```

构建脚本会：

1. 关闭当前运行的 TransInput
2. 重建 `TransInput.app`
3. 分别编译 `arm64` 和 `x86_64`
4. 合并为 Universal Binary
5. 本地签名并校验（有稳定证书则用证书，否则退回 ad-hoc）

产物同时包含 Apple Silicon 和 Intel 架构，可以直接复制到两类 Mac 上运行。

## 稳定签名（一次性，避免每次重编译都重新授权）

ad-hoc 签名（`codesign --sign -`）包含二进制哈希，每次重编译都变化，
macOS 会把 App 当成新应用，辅助功能/麦克风/语音识别授权全部失效。

解决：创建一个固定的本地自签证书「VoiceWake Dev」，Build.command 检测到它会自动使用。
在终端逐行执行（需要输入登录密码确认导入钥匙串）：

```bash
cat > /tmp/vw-cert.cnf << 'EOF'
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
openssl req -x509 -newkey rsa:2048 -keyout /tmp/vw.key -out /tmp/vw.crt \
  -days 3650 -nodes -config /tmp/vw-cert.cnf
openssl pkcs12 -export -out /tmp/vw.p12 -inkey /tmp/vw.key -in /tmp/vw.crt \
  -passout pass:vwtemp123 -name "VoiceWake Dev"
security import /tmp/vw.p12 -k ~/Library/Keychains/login.keychain-db \
  -P vwtemp123 -T /usr/bin/codesign
rm -f /tmp/vw.key /tmp/vw.p12 /tmp/vw.crt /tmp/vw-cert.cnf
```

之后重新执行 `./macos/Scripts/Build.command`，并**最后一次**到系统设置里授权
（辅助功能、麦克风、语音识别）。此后无论重编译多少次，授权都保留。

## 核心流程

```text
麦克风
  ↓
AVAudioEngine 输入 tap
  ↓
音量检测 + SFSpeechRecognition
  ↓
listening / capturing 状态机
  ↓
停顿判定
  ↓
Accessibility 写入当前焦点输入框
  ↓
可选回车发送
```

## 关键行为

音频活动触发但没有识别文字时，不结束识别会话。这样可以避免会话重启空档吞掉第一句话。

## 日志

```text
/tmp/TransInput.log
```

查看诊断：

```bash
./macos/Scripts/Diagnose.command
```

## 改版本时同步四处

- 仓库根目录 `VERSION`
- `macos/Config/Info.plist` 的 `CFBundleVersion`
- 源码菜单里的版本号
- `CHANGELOG.md`
