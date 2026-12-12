# TransInput for Windows

这里将是 Windows 版（v2.0 大版本）的工程目录，目前尚未启动。

计划要点（详见 [`../docs/Roadmap.md`](../docs/Roadmap.md) 的 v2.0 一节）：

- C# + WPF 原生实现，与 macOS 版共享交互设计与调参，不共享代码
- 悬浮球 + 系统托盘，视觉方案沿用 macOS 版
- WASAPI 采集 + 音量 VAD，判定参数沿用 macOS 调优结果
- `SendInput` 文本注入，Windows 系统语音识别起步，预留 Azure Speech SDK
- 核心交互对齐：无唤醒词、约 1.5 秒静音判定、暂停指令、自动回车发送

当前版本请使用 [`../macos/`](../macos/) 目录下的 macOS 版。
