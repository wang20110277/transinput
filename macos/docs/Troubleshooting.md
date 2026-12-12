# 故障排查

## 正在听但没有反应

先等 10 秒。App 会自动恢复音频引擎和识别会话。

如果仍无反应：

1. 单击悬浮球暂停
2. 再单击继续
3. 右键确认菜单显示 `v1.0.0`
4. 运行 `macos/Scripts/Diagnose.command` 查看日志

日志长时间显示 `音量: 0.0000` 时，通常是麦克风输入流静音或系统输入设备选择异常。

## 第一句话识别不到

正常日志应出现：

```text
音频活动但无识别文字，保留会话
```

如果复发，记录时间并查看 `/tmp/TransInput.log` 中前后一分钟内容。

## 识别正确但输入框没有文字

检查辅助功能权限：

系统设置 > 隐私与安全 > 辅助功能 > TransInput

密码框和安全输入区域无法自动写入，这是 macOS 限制。

## 发送目标不对

TransInput 总是发送到当前焦点输入框。先点击正确的聊天输入框，再说话。

## 蓝牙切换后异常

先等 10 秒；没有恢复就单击悬浮球暂停再继续。仍不行时检查 macOS 输入设备。

## 提示「Apple 无法验证 TransInput」

从网上下载的版本首次打开会被 Gatekeeper 拦截，因为应用使用自签名证书、未经 Apple 公证。这不代表应用有问题，放行方法任选其一：

- 双击被拦后，打开「系统设置 → 隐私与安全性」，滚动到底，点「仍要打开」并确认（仅首次需要）
- 或在终端执行：

```bash
sudo xattr -dr com.apple.quarantine /Applications/TransInput.app
```

注意：较新的 macOS（Sequoia 及以后）已移除「右键 → 打开」的旁路方式，请使用上面的方法。

## App 无法启动

运行：

```bash
./macos/Scripts/Diagnose.command
```

如果签名异常，运行：

```bash
./macos/Scripts/Build.command
```
