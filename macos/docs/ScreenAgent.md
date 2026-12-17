# TransInput 屏幕代理 MVP(v2.0 垂直切片)

**日期**:2026-12-17
**状态**:验收测试通过(微信发消息全链路)
**入口**:`macos/TransInput.app/Contents/MacOS/TransInput --wechat-test --contact 媳妇 --message helloworld --yes`

## 验收结果

```
=== TransInput 屏幕代理验收测试 ===
目标: 微信 → 搜索「媳妇」→ 发送「helloworld」
授权: --yes 已给出

✅ 测试通过: 消息已发送并通过 OCR 验证
```

全链路 7 步:激活微信 → cmd+F 聚焦搜索 → 粘贴搜索词 → OCR 定位「家人-媳妇」点击 →
点击输入框 → 粘贴消息 → 发送前 OCR 验证 → 回车门授权 → 点发送按钮 → 发送后 OCR 验证。

## 架构(对应 Roadmap v2.0 单体分层)

```
ScreenEye   眼睛:CGDisplayCreateImage 截屏 + Vision OCR(裁剪区 accurate 0.8s)
ScreenHand  执行器:CGEvent 点击/按键/粘贴(注入自标记 eventSourceUserData)
SafetyGate  安全门:回车门(聊天框回车=发送须授权)+ 危险快捷键硬黑名单
WeChatMessageAgent  任务循环:看 → 动 → 看(验证)→ 汇报,每步前台检查
```

源码:`macos/Sources/Agent/ScreenAgent.swift`(单文件 ~730 行,main.swift 接 CLI)

## 本轮趟出来的 6 个坑(全部实测复现)

1. **微信 AX 树不可读**:整树只有 3 个红绿灯按钮(微信自绘 UI 不暴露 AX)。
   路线图设想的「元素表 #N + AX 校验」对微信无效,必须走**视觉+坐标**。
   AX 只能拿窗口几何(kAXWindows/kAXPosition/kAXSize,还时有时无)。
2. **Unicode CGEvent 注入微信不收**:键盘注入(KeyboardSetUnicodeString)对微信
   自绘搜索框/输入框完全无效(标准 NSTextField 才收)。**解法:剪贴板 + cmd+V**
   (备份用户剪贴板,用完恢复)。这直接修正路线图「执行器复用 TextSender 经验」的
   假设——CGEvent 注入链路在自绘控件上不可靠,粘贴是兜底原语。
3. **NSRunningApplication.activate 不抬窗口**:iTerm 窗口与微信同几何覆盖时,
   activate 只给焦点(frontmostApplication 显示微信)但视觉层级不变,OCR 看到的
   还是 iTerm。**解法:AppleScript `tell application id ... to activate`(走
   LaunchServices,真抬窗口)+ 遮挡终端窗口最小化 + AXRaise 三保险**。
4. **Vision fast 级中文 OCR 全乱码**:「媳妇」→「LÈ13」级别。fast 全屏 0.4s 但
   不可用;accurate 小裁剪图 0.8s、质量完美。**解法:全屏 fast 找布局,裁剪区
   accurate 找文字**。验证失败大半是 fast 的锅。
5. **聊天框回车不发送**:回车按下、输入框有字,但消息没发(用户可能设了
   cmd+回车)。**解法:OCR 定位「发送」按钮直接点**——按钮语义比按键约定可靠。
6. **发送后气泡渲染有延迟**:消息已发出,1.0s 后 OCR 仍读不到新气泡。
   **解法:verifyChatHistory 轮询 3 轮 × 1.2s**。

## 对 Roadmap v2.0 的修正输入

- 「AX 元素表 #N」降级为「窗口几何探针」:对自绘 UI(微信/QQ/Electron 应用)
  只能拿 frame,元素级 AX 不可用。**多模态 planner 必须以视觉为主,AX 为辅**。
- 命令文法要加 `paste "text"` 原语(剪贴板注入),`type` 保留给 AX 可写应用。
- 激活语义:`open` 命令要区分「LaunchServices 激活」(真抬窗)与
  「focus 转移」(可能不抬窗),遮挡窗口的最小化是 background 模式的必要动作。
- 搜索面板/聊天区的**区域几何全靠 OCR 自定位**(分组标题「联系人」/「群聊」/
  「聊天记录」做行级锚点),不是硬编码坐标——这正是 freefall「视觉锚点」思路。
- OCR 分级策略:布局用 fast、语义验证用 accurate+裁剪,是延迟与质量的平衡点。

## 已就位的安全机制(切片级)

- **回车门**:聊天框回车/点发送前必须显式授权(本切片用 `--yes`,生产版换
  倒计时胶囊 UI);搜索框回车白名单放行(只查询无副作用)
- **危险快捷键硬黑名单**:⌃⌘Q/⌘⇧Q/⌥⌘⎋/⌘⇧3/4/5 在 SafetyGate 层永久硬拒
- **注入自标记**:所有 CGEvent 带 eventSourceUserData tag,为接管检测铺路
- **用户接管检测(最小版)**:每步动作/看屏前检查 frontmost,微信不在前台
  = 可能被用户接管,重新激活或中止
- **fail-closed**:搜索结果无命中条目时直接报错,不盲回车、不盲点

## 下一步(接 Roadmap v2.0 主线)

1. **把 WeChatMessageAgent 泛化成 AgentLoop**:步骤脚本 → planner 命令流
   (open/press/type/paste/click OCR锚点/done 文法)
2. **多模态 planner 接入**:OpenAI-compatible SSE provider(免费链路保留)
3. **确认胶囊 UI**:--yes 换悬浮球旁倒计时胶囊
4. **dry-run 模式**:默认只演示不执行,显式升级才动真格
