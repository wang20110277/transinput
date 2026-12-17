//
//  ScreenAgent.swift
//  TransInput 屏幕代理 MVP(v2.0 垂直切片)
//
//  验收场景:打开微信 → 搜索「媳妇」→ 选中联系人 → 输入 helloworld → 发送 → OCR 验证
//
//  分层(对应 docs/Roadmap.md v2.0 架构):
//    ScreenEye   = 眼睛:截屏 + Vision OCR(元素表 #N)
//    ScreenHand  = 执行器:点击/键入/回车(CGEvent 注入)
//    SafetyGate  = 安全门:回车门白名单 + 危险快捷键硬拒
//    AgentLoop   = 任务循环:看 → 动 → 看(验证)→ 汇报
//
//  本切片用「视觉匹配 + 固定布局」代替多模态 planner:微信主界面是稳定三栏布局,
//  搜索框/输入框/会话列表的位置可从帧几何推导。planner 接口留好(PlanStep),
//  v2.0 正式版换成模型输出即可,执行层不变。
//

import Cocoa
import Vision
import CoreGraphics
import ApplicationServices

// MARK: - 眼睛:截屏 + OCR 元素表

enum ScreenEye {

    struct TextItem {
        let text: String
        /// 逻辑坐标(已除以缩放因子),屏幕左上原点
        let center: CGPoint
        let rect: CGRect      // 逻辑坐标
    }

    /// 全屏截图。返回 (图像, 缩放因子)。物理像素 → 逻辑坐标需要除以 scale。
    static func captureScreen() throws -> (CGImage, CGFloat) {
        let mainID = CGMainDisplayID()
        guard let img = CGDisplayCreateImage(mainID) else {
            throw AgentError.captureFailed("CGDisplayCreateImage 返回 nil(屏幕录制权限?)")
        }
        // 缩放因子:物理宽 / 逻辑宽
        let physical = CGFloat(img.width)
        let logical = CGFloat(CGDisplayBounds(mainID).width)
        return (img, physical / max(logical, 1))
    }

    /// OCR:返回带逻辑坐标的文本条目(按 y 再 x 排序,模拟阅读顺序)
    /// level 默认 .fast:全屏 accurate 在 Intel 机器上要 2-11 秒,延迟内 iTerm/别的
    /// 进程会把微信从前台抢走,看屏就全错了。fast 0.4s,大字体(会话名/输入框)足够准
    static func recognizeText(in image: CGImage, scale: CGFloat, level: VNRequestTextRecognitionLevel = .fast) -> [TextItem] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = false

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try? handler.perform([request])

        var items: [TextItem] = []
        for obs in request.results ?? [] {
            guard let top = obs.topCandidates(1).first else { continue }
            // Vision 坐标:归一化、原点左下 → 转屏幕逻辑坐标(原点左上)
            let bb = obs.boundingBox
            let height = CGFloat(image.height)
            let x = bb.origin.x * CGFloat(image.width) / scale
            let w = bb.width * CGFloat(image.width) / scale
            let y = (1 - bb.origin.y - bb.height) * height / scale
            let h = bb.height * height / scale
            items.append(TextItem(
                text: top.string,
                center: CGPoint(x: x + w / 2, y: y + h / 2),
                rect: CGRect(x: x, y: y, width: w, height: h)
            ))
        }
        items.sort { a, b in
            if abs(a.center.y - b.center.y) > max(a.rect.height, b.rect.height) * 0.7 {
                return a.center.y < b.center.y
            }
            return a.center.x < b.center.x
        }
        return items
    }

    /// 一步到位:截图 + OCR,返回 (条目, scale, 图像)
    static func look() throws -> (items: [TextItem], scale: CGFloat, image: CGImage) {
        let (img, scale) = try captureScreen()
        return (recognizeText(in: img, scale: scale), scale, img)
    }

    /// 在全屏条目里找第一个命中的词,返回中心逻辑坐标
    static func find(_ needle: String, in items: [TextItem]) -> TextItem? {
        items.first { $0.text.contains(needle) }
    }

    /// 按子区域裁剪后再 OCR。accurate 级:小裁剪图上 0.8s,中文质量天壤之别
    /// (fast 中文全乱码;此前的验证失败全是 fast 的锅)
    static func cropOCR(_ image: CGImage, scale: CGFloat, region: CGRect) -> [TextItem] {
        let physRegion = CGRect(
            x: region.origin.x * scale,
            y: region.origin.y * scale,
            width: region.width * scale,
            height: region.height * scale
        )
        guard let cropped = image.cropping(to: physRegion) else { return [] }
        return recognizeText(in: cropped, scale: scale, level: .accurate).map { item in
            TextItem(text: item.text,
                     center: CGPoint(x: item.center.x + region.origin.x,
                                     y: item.center.y + region.origin.y),
                     rect: item.rect.offsetBy(dx: region.origin.x, dy: region.origin.y))
        }
    }
}

// MARK: - 执行器:视觉驱动的事件注入

final class ScreenHand {

    struct HandLog {
        var action: String
        var detail: String
        var ok: Bool
    }

    private(set) var logs: [HandLog] = []
    /// 注入自标记:执行期间的 CGEvent 带私有 tag,接管检测/确认胶囊排除自己
    private let selfTag: Int64 = 0x5472616E73     // "Tran" 的 ASCII
    private var actWindowStart: Date?

    /// 行动窗口开启:此期间的注入事件打 tag
    private func beginAct() {
        if actWindowStart == nil { actWindowStart = Date() }
    }
    private func endAct() {
        actWindowStart = nil
    }
    /// 是否在注入宽限期内(0.3s)——自己的事件不算用户输入
    var inFlightGrace: Bool {
        guard let start = actWindowStart else { return false }
        return Date().timeIntervalSince(start) < 0.3 + 2.0
    }

    // --- 事件基建 ---

    private func makeSource() -> CGEventSource? {
        CGEventSource(stateID: .combinedSessionState)
    }

    private func mark(_ e: CGEvent) {
        // 注入自标记:loginwindow/接管检测可用它区分「我打的」和「人打的」
        e.setIntegerValueField(.eventSourceUserData, value: selfTag)
    }

    private func post(_ e: CGEvent, pid: pid_t?) {
        if let pid = pid, pid > 0 {
            e.postToPid(pid)
        } else {
            e.post(tap: .cghidEventTap)
        }
    }

    // --- 动作 ---

    /// 移动鼠标并左键单击(逻辑坐标)
    func click(_ point: CGPoint, pid: pid_t? = nil) -> Bool {
        beginAct()
        defer { endAct() }
        let moved = moveMouse(to: point)
        usleep(60000)   // 60ms 悬停,给 UI 反应时间
        let clicked = clickLeftButton(pid: pid)
        usleep(50000)
        log("click", "(\(Int(point.x)), \(Int(point.y)))", moved && clicked)
        return moved && clicked
    }

    /// 双击(选中文本用)
    func doubleClick(_ point: CGPoint) -> Bool {
        beginAct()
        defer { endAct() }
        _ = moveMouse(to: point)
        usleep(80000)
        var ok = clickLeftButton(pid: nil)
        usleep(90000)
        ok = clickLeftButton(pid: nil) && ok
        usleep(50000)
        log("doubleClick", "(\(Int(point.x)), \(Int(point.y)))", ok)
        return ok
    }

    /// 键入文本。实测微信自绘搜索框/输入框**不处理 Unicode CGEvent 注入**,
    /// 只有标准 NSTextField 才收。所以这里走「剪贴板 + cmd+V」——但必须先备份
    /// 用户剪贴板,用完恢复(不破坏用户状态)。
    /// 保留 typeUnicode 作底层原语(对 AX 可写的应用更快),paste 是可靠兜底。
    @discardableResult
    func type(_ text: String) -> Bool {
        // 备份剪贴板
        let backup = NSPasteboard.general.string(forType: .string)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        defer {
            if let saved = backup {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(saved, forType: .string)
            }
        }
        let ok = pressCombo("cmd+v")
        log("type/paste", "\"\(text)\"", ok)
        return ok
    }

    /// Unicode 逐键注入(对标准文本框有效;微信自绘控件不收,留作通用执行器原语)
    @discardableResult
    func typeUnicode(_ text: String) -> Bool {
        beginAct()
        defer { endAct() }
        let chars = Array(text)
        let chunk = 16
        var start = 0
        guard let source = makeSource() else { return false }
        while start < chars.count {
            let end = min(start + chunk, chars.count)
            let part = String(chars[start..<end])
            let utf16 = Array(part.utf16)
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { return false }
            utf16.withUnsafeBufferPointer { buf in
                down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: buf.baseAddress)
                up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: buf.baseAddress)
            }
            mark(down); mark(up)
            down.flags = []; up.flags = []
            post(down, pid: nil)
            usleep(25000)
            post(up, pid: nil)
            usleep(25000)
            start = end
        }
        log("typeUnicode", "\"\(text)\"", true)
        return true
    }

    /// 按键(keyCode + 修饰)。安全门把关后才会走到这里。
    func press(keyCode: CGKeyCode, flags: CGEventFlags = []) -> Bool {
        beginAct()
        defer { endAct() }
        guard let source = makeSource() else { return false }
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else { return false }
        down.flags = flags; up.flags = flags
        mark(down); mark(up)
        post(down, pid: nil)
        usleep(40000)
        post(up, pid: nil)
        usleep(40000)
        log("press", "keyCode=\(keyCode) flags=\(flags.rawValue)", true)
        return true
    }

    /// 组合键助手,如 pressCombo("cmd+a") → 全选
    func pressCombo(_ combo: String) -> Bool {
        guard let (code, flags) = Self.parseCombo(combo) else {
            log("pressCombo", "解析失败: \(combo)", false)
            return false
        }
        return press(keyCode: code, flags: flags)
    }

    static func parseCombo(_ combo: String) -> (CGKeyCode, CGEventFlags)? {
        var flags: CGEventFlags = []
        var keyName = ""
        for token in combo.lowercased().split(separator: "+") {
            switch token {
            case "cmd", "command": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "option", "opt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default: keyName = String(token)
            }
        }
        let codes: [String: CGKeyCode] = [
            "return": 36, "enter": 36, "esc": 53, "escape": 53,
            "delete": 51, "backspace": 51, "tab": 48, "space": 49,
            "a": 0, "b": 11, "c": 8, "d": 2, "e": 14, "f": 3, "g": 5,
            "h": 4, "i": 34, "j": 38, "k": 40, "l": 37, "m": 46, "n": 45,
            "o": 31, "p": 35, "q": 12, "r": 15, "s": 1, "t": 17,
            "u": 32, "v": 9, "w": 13, "x": 7, "y": 16, "z": 6,
            "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96,
            "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109,
        ]
        guard let code = codes[keyName] else { return nil }
        return (code, flags)
    }

    // --- 底层 ---

    private func moveMouse(to point: CGPoint) -> Bool {
        guard let source = makeSource(),
              let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                                 mouseCursorPosition: point, mouseButton: .left) else { return false }
        mark(move)
        post(move, pid: nil)
        return true
    }

    private func clickLeftButton(pid: pid_t?) -> Bool {
        guard let source = makeSource() else { return false }
        let loc = NSEvent.mouseLocation
        // NSEvent.mouseLocation 是 AppKit 坐标(原点左下),CGEvent 要屏幕坐标(原点左上)
        let screenH = NSScreen.screens.map { $0.frame.height }.max() ?? 900
        let cgLoc = CGPoint(x: loc.x, y: screenH - loc.y)
        guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
                                 mouseCursorPosition: cgLoc, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp,
                               mouseCursorPosition: cgLoc, mouseButton: .left) else { return false }
        mark(down); mark(up)
        post(down, pid: pid)
        usleep(60000)
        post(up, pid: pid)
        return true
    }

    private func log(_ action: String, _ detail: String, _ ok: Bool) {
        let entry = HandLog(action: action, detail: detail, ok: ok)
        logs.append(entry)
        DebugLog.log("[ScreenHand] \(action) \(detail) → \(ok ? "OK" : "FAIL")")
    }
}

// MARK: - 安全门

enum SafetyGate {

    enum Verdict: Equatable {
        case allow
        case confirm
        case deny(reason: String)
    }

    /// 回车门:微信聊天输入框里按回车 = 发送消息,必须人工确认(本测试显式授权)
    /// 白名单(只紧不松):搜索框内回车 = 执行搜索,不发送任何东西
    static func checkReturnKey(context: ReturnContext) -> Verdict {
        // 硬拒危险快捷键永远在 press 层之前(见 checkKeyCombo)
        if context.isSearchField {
            return .allow     // 搜索回车只是查询,无副作用
        }
        if context.isChatInput {
            return .confirm   // 聊天框回车 = 发消息,要确认
        }
        return .confirm       // 未知上下文,默认要确认
    }

    /// 快捷键硬黑名单:定向注入也拦不住 loginwindow 截获的组合,永久硬拒
    static let bannedCombos: Set<String> = [
        "ctrl+cmd+q", "cmd+shift+q", "alt+cmd+esc", "ctrl+cmd+shift+q",
        "cmd+shift+3", "cmd+shift+4", "cmd+shift+5",
    ]

    static func checkKeyCombo(_ combo: String) -> Verdict {
        let normalized = combo.lowercased()
            .replacingOccurrences(of: "command", with: "cmd")
            .replacingOccurrences(of: "control", with: "ctrl")
            .split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
            .sorted().joined(separator: "+")
        let banned = bannedCombos.map { $0.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }.sorted().joined(separator: "+") }
        if banned.contains(normalized) {
            return .deny(reason: "危险快捷键硬拒: \(combo)")
        }
        return .allow
    }

    struct ReturnContext {
        var isSearchField: Bool
        var isChatInput: Bool
    }
}

// MARK: - 错误

enum AgentError: Error, CustomStringConvertible {
    case captureFailed(String)
    case notFound(String)
    case verifyFailed(String)

    var description: String {
        switch self {
        case .captureFailed(let m): return "截屏失败: \(m)"
        case .notFound(let m): return "画面中未找到: \(m)"
        case .verifyFailed(let m): return "验证失败: \(m)"
        }
    }
}

// MARK: - 任务循环:微信发消息(验收场景)

final class WeChatMessageAgent {

    let hand = ScreenHand()

    /// 微信主窗口几何(实测:从 AX 拿到 {0, 25, 1440, 787},不同机器可能变,
    /// 所以运行时先从 AX 读真实几何,读不到才用默认)
    private var wechatFrame: CGRect = CGRect(x: 0, y: 25, width: 1440, height: 787)

    // 参数
    private let contactKeyword: String
    private let message: String
    private let messageDelay: Double
    /// 显式授权(替代确认胶囊 UI——MVP 阶段用 CLI 授权,生产版换倒计时胶囊)
    private let authorized: Bool

    init(contactKeyword: String, message: String, messageDelay: Double = 0.3, authorized: Bool) {
        self.contactKeyword = contactKeyword
        self.message = message
        self.messageDelay = messageDelay
        self.authorized = authorized
    }

    // MARK: 布局推导(微信三栏布局,基于窗口几何)

    /// 微信窗口真实几何:优先 AX,失败用内置默认
    private func locateWeChatWindow() {
        var posValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        let ws = NSWorkspace.shared.runningApplications.first {
            $0.bundleIdentifier == "com.tencent.xinWeChat"
        }
        guard let pid = ws?.processIdentifier, pid > 0 else {
            DebugLog.log("[Agent] 未找到微信进程,用默认窗口几何")
            return
        }
        let app = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement], !windows.isEmpty else {
            DebugLog.log("[Agent] AX 拿不到微信窗口列表,用默认几何")
            return
        }
        let win = windows[0]
        var frame = wechatFrame
        if AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posValue) == .success,
           let pos = posValue {
            var p = CGPoint.zero
            if AXValueGetValue(pos as! AXValue, .cgPoint, &p) {
                frame.origin = p
            }
        }
        if AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeValue) == .success,
           let size = sizeValue {
            var sz = CGSize.zero
            if AXValueGetValue(size as! AXValue, .cgSize, &sz) {
                frame.size = sz
            }
        }
        wechatFrame = frame
        DebugLog.log("[Agent] 微信窗口几何(AX): \(frame)")
    }

    private var searchBox: CGPoint {
        // 左栏顶部搜索框。OCR 实测:「Q搜索」占位文字在窗口 y+18(窗口高 787 时
        // 全局 y≈43,窗口 y 从 25 起 → 窗口内偏移 18 → 比例 18/787 ≈ 0.023,取中心 ≈0.05
        CGPoint(x: wechatFrame.origin.x + wechatFrame.width * 0.08,
                y: wechatFrame.origin.y + wechatFrame.height * 0.05)
    }

    private var messageInputBox: CGPoint {
        // 底部输入框:窗口底部上方 ~12%
        CGPoint(x: wechatFrame.midX,
                y: wechatFrame.maxY - wechatFrame.height * 0.115)
    }

    private var chatHistoryRegion: CGRect {
        // 中栏聊天记录区(发送后验证):15%-80% 高度,右栏 76%(与输入框区衔接)
        CGRect(x: wechatFrame.origin.x + wechatFrame.width * 0.21,
               y: wechatFrame.origin.y + wechatFrame.height * 0.15,
               width: wechatFrame.width * 0.76,
               height: wechatFrame.height * 0.63)
    }

    private var searchPanelRegion: CGRect {
        // cmd+F 打开的搜索聚合面板:覆盖窗口左栏+下拉,从窗口顶部到 85% 高
        CGRect(x: wechatFrame.origin.x,
               y: wechatFrame.origin.y + wechatFrame.height * 0.02,
               width: wechatFrame.width * 0.38,
               height: wechatFrame.height * 0.83)
    }

    // MARK: 主流程

    func run() throws {
        // 0. 前置检查:辅助功能 + 屏幕录制(截屏会用到)
        guard AXIsProcessTrusted() else {
            throw AgentError.captureFailed("辅助功能未授权(设置→隐私→辅助功能)")
        }

        // 1. 激活微信(LaunchServices + AXRaise + 遮挡终端最小化)
        try activateWeChat()
        locateWeChatWindow()

        // 2. cmd+F 聚焦搜索(微信搜索框是自绘控件,点击坐标不稳定;cmd+F 是官方快捷键)
        //    然后剪贴板粘贴搜索词(Unicode 注入不被微信自绘控件处理,粘贴可靠)
        DebugLog.log("[Agent] 步骤2: 搜索联系人「\(contactKeyword)」")
        try ensureFrontThen { self.hand.pressCombo("cmd+f") }
        Thread.sleep(forTimeInterval: 0.8)
        _ = hand.pressCombo("cmd+a")
        usleep(150000)
        _ = hand.type(contactKeyword)
        Thread.sleep(forTimeInterval: 1.5)   // 等搜索结果面板渲染

        // 3. 视觉确认搜索结果里有目标联系人,点「联系人」分组下的命中条目
        try confirmSearchResultAndClick()

        // 4. 会话已打开。点消息输入框,粘贴消息
        Thread.sleep(forTimeInterval: 0.8)
        DebugLog.log("[Agent] 步骤4: 输入消息「\(message)」")
        try ensureFrontThen { self.hand.click(self.messageInputBox) }
        Thread.sleep(forTimeInterval: 0.5)
        _ = hand.pressCombo("cmd+a")
        usleep(150000)
        _ = hand.type(message)
        Thread.sleep(forTimeInterval: messageDelay + 0.5)

        // 5. 发送前验证:输入框区域 OCR 应包含消息文本(未发送)
        try verifyInputBox(contains: message)

        // 6. 发送:聊天框回车 = 发消息,回车门必须确认
        try sendWithGate()

        // 7. 发送后验证:聊天记录区 OCR 应包含消息文本(已发送的气泡)
        Thread.sleep(forTimeInterval: 1.0)
        try assertWeChatFrontmost()
        try verifyChatHistory(contains: message)
    }

    /// 动作原语:动作前确保微信在前台。前台被抢时先夺回,夺不回 = 用户在用电脑,中止
    /// (这是「用户接管检测」的最小实现:物理输入导致前台变化 → 让路)
    private func ensureFrontThen(_ action: () -> Void) throws {
        let ws = NSWorkspace.shared
        if ws.frontmostApplication?.bundleIdentifier != "com.tencent.xinWeChat" {
            DebugLog.log("[Agent] 前台被抢(\(ws.frontmostApplication?.localizedName ?? "?")),重新激活")
            try activateWeChat()
        }
        action()
    }

    // MARK: 子步骤

    private func activateWeChat() throws {
        let ws = NSWorkspace.shared
        if let app = ws.runningApplications.first(where: { $0.bundleIdentifier == "com.tencent.xinWeChat" }) {
            // 激活并验证。注意:NSRunningApplication.activate 在窗口被别的 app 同几何
            // 覆盖时只给焦点不抬窗口(实测 iTerm 覆盖微信时 OCR 仍看到 iTerm)。
            // 所以双保险:①AppleScript 走 LaunchServices(会 raise 窗口)②验证 frontmost
            for attempt in 1...5 {
                let ae = NSAppleScript(source: """
                    tell application id "com.tencent.xinWeChat" to activate
                    delay 0.2
                    tell application "System Events"
                        tell process "WeChat"
                            try
                                perform action "AXRaise" of window 1
                            end try
                        end tell
                        -- 遮挡窗口最小化:终端类窗口与微信同几何时只给焦点不抬层
                        repeat with p in (processes whose visible is true)
                            if name of p is in {"iTerm2", "Terminal"} then
                                try
                                    repeat with w in windows of p
                                        set value of attribute "AXMinimized" of w to true
                                    end repeat
                                end try
                            end if
                        end repeat
                    end tell
                """)
                var err: NSDictionary?
                ae?.executeAndReturnError(&err)
                app.activate(options: [.activateIgnoringOtherApps])
                Thread.sleep(forTimeInterval: 0.6)
                if ws.frontmostApplication?.processIdentifier == app.processIdentifier {
                    DebugLog.log("[Agent] 微信已激活(第 \(attempt) 次尝试,pid=\(app.processIdentifier))")
                    return
                }
                DebugLog.log("[Agent] 激活第 \(attempt) 次未生效,frontmost=\(ws.frontmostApplication?.localizedName ?? "?")")
            }
            throw AgentError.verifyFailed("微信激活失败:前台始终是 \(ws.frontmostApplication?.localizedName ?? "?")")
        } else {
            // 没运行就启动
            let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.tencent.xinWeChat")
            if let url = url {
                _ = try NSWorkspace.shared.openApplication(at: url, configuration: .init())
                Thread.sleep(forTimeInterval: 2.5)
                DebugLog.log("[Agent] 微信已启动")
            } else {
                throw AgentError.notFound("微信未安装或未运行")
            }
        }
    }

    /// 每次看屏幕前的前置检查:微信必须还在前台(用户可能切走了 = 接管,应中止)
    private func assertWeChatFrontmost() throws {
        let ws = NSWorkspace.shared
        guard let front = ws.frontmostApplication,
              front.bundleIdentifier == "com.tencent.xinWeChat" else {
            throw AgentError.verifyFailed("微信已不在前台(用户接管?):\(ws.frontmostApplication?.localizedName ?? "?")")
        }
    }

    private func confirmSearchResultAndClick() throws {
        try assertWeChatFrontmost()
        let (_, scale, image) = try ScreenEye.look()
        let items = ScreenEye.cropOCR(image, scale: scale, region: searchPanelRegion)
        DebugLog.log("[Agent] 搜索面板 OCR: \(items.map { $0.text }.joined(separator: " | "))")

        // 微信搜索面板结构(cmd+F):搜索框自身(Q+词)→「最常使用」→「联系人」分组
        // (名字行)→「群聊」→「聊天记录」…。策略(只紧不松):
        //   1. 找「联系人」分组标题,点它**下方、下一个分组标题上方**的含关键词条目
        //   2. 无分组标题:点面板内第一个含关键词、且不是搜索框自身(框内文本以 Q开头/y 最小)的行
        //   3. 都没有 → 报错(fail-closed,不盲回车)
        let panel = searchPanelRegion
        let inPanel = { (it: ScreenEye.TextItem) in
            panel.contains(CGPoint(x: it.center.x, y: it.center.y))
        }
        // 搜索框自身文本的判别:面板顶部第一行(y 最小),如「Q媳妇」
        let minY = items.map { $0.center.y }.min() ?? 0
        let keywordHits = items.filter {
            $0.text.contains(contactKeyword) && inPanel($0) &&
            $0.center.y > minY + 15      // 排除搜索框自身那行
        }
        let groupTitles = items.filter { $0.text.contains("联系人") || $0.text.contains("群聊") || $0.text.contains("聊天记录") }

        if let contactTitle = groupTitles.first(where: { $0.text.contains("联系人") }) {
            // 联系人分组下、群聊分组上的条目
            let nextTitle = groupTitles
                .filter { $0.center.y > contactTitle.center.y }
                .min { $0.center.y < $1.center.y }
            if let hit = keywordHits.first(where: { row in
                row.center.y > contactTitle.center.y + 5 &&
                (nextTitle == nil || row.center.y < nextTitle!.center.y)
            }) {
                DebugLog.log("[Agent] 搜索结果命中(联系人分组): \"\(hit.text)\" @ \(hit.center)")
                _ = hand.click(hit.center)
                return
            }
        }
        if let hit = keywordHits.first(where: { row in
            // 无分组标题时:群聊条目通常带「包含:」字样,避开
            !row.text.contains("包含") && !row.text.contains("搜索网络")
        }) {
            DebugLog.log("[Agent] 搜索结果命中(面板直搜): \"\(hit.text)\" @ \(hit.center)")
            _ = hand.click(hit.center)
            return
        }
        throw AgentError.notFound("搜索面板未见目标联系人「\(contactKeyword)」的可点条目")
    }

    private func verifyInputBox(contains text: String) throws {
        try assertWeChatFrontmost()
        // 输入框区域:窗口底部 78%-97% 高度带,右栏 60%(实测 helloworld 落在这里)
        let region = CGRect(x: wechatFrame.origin.x + wechatFrame.width * 0.21,
                            y: wechatFrame.origin.y + wechatFrame.height * 0.78,
                            width: wechatFrame.width * 0.76,
                            height: wechatFrame.height * 0.19)
        let (_, scale, image) = try ScreenEye.look()
        let items = ScreenEye.cropOCR(image, scale: scale, region: region)
        let all = items.map { $0.text }.joined(separator: " ")
        DebugLog.log("[Agent] 输入框区域 OCR: \(all)")
        guard all.contains(text) else {
            throw AgentError.verifyFailed("发送前验证未过:输入框未见「\(text)」,实际=\"\(all)\"")
        }
        DebugLog.log("[Agent] 发送前验证 ✓ 输入框已包含「\(text)」")
    }

    private func sendWithGate() throws {
        // 回车门判定(聊天框发送 = 高风险动作,必须显式授权)
        let verdict = SafetyGate.checkReturnKey(context: .init(isSearchField: false, isChatInput: true))
        switch verdict {
        case .confirm:
            guard authorized else {
                throw AgentError.verifyFailed("回车门:发送需人工确认(--yes 授权,生产版为倒计时胶囊)")
            }
            DebugLog.log("[Agent] 回车门:聊天框发送已授权 ✓")
        case .deny(let reason):
            throw AgentError.verifyFailed(reason)
        case .allow:
            DebugLog.log("[Agent] 回车门:白名单放行")
        }
        // 发送方式:优先点「发送」按钮(OCR 定位)。实测聊天框回车在部分微信设置下
        // 不触发发送(cmd+回车模式),点按钮是界面语义上最可靠的动作
        try assertWeChatFrontmost()
        if let sendButton = findSendButton() {
            DebugLog.log("[Agent] 点发送按钮 @ \(sendButton)")
            _ = hand.click(sendButton)
        } else {
            DebugLog.log("[Agent] 未找到发送按钮,回退回车键")
            _ = hand.press(keyCode: 36)
        }
        Thread.sleep(forTimeInterval: 0.3)
    }

    /// OCR 定位输入框右侧的「发送」按钮
    private func findSendButton() -> CGPoint? {
        guard let (_, scale, image) = try? ScreenEye.look() else { return nil }
        let region = CGRect(x: wechatFrame.origin.x + wechatFrame.width * 0.21,
                            y: wechatFrame.origin.y + wechatFrame.height * 0.78,
                            width: wechatFrame.width * 0.76,
                            height: wechatFrame.height * 0.19)
        let items = ScreenEye.cropOCR(image, scale: scale, region: region)
        DebugLog.log("[Agent] 发送按钮区 OCR: \(items.map { $0.text }.joined(separator: " | "))")
        // 微信「发送」按钮在输入框右下;OCR 可能识别为「发送/发道/发辶」等
        if let hit = items.first(where: { $0.text.contains("发送") || $0.text.contains("发道") || $0.text.contains("发辶") }) {
            return hit.center
        }
        // 兜底:最右下角的文本条目(发送按钮位置特征)
        return items.map { $0.center }.max { $0.x < $1.x }
    }

    private func verifyChatHistory(contains text: String) throws {
        // 气泡渲染/列表滚动有延迟,轮询重试(消息确实发出但 OCR 早于渲染的情况实测存在)
        var lastOCR = ""
        for attempt in 1...3 {
            try assertWeChatFrontmost()
            let (_, scale, image) = try ScreenEye.look()
            let items = ScreenEye.cropOCR(image, scale: scale, region: chatHistoryRegion)
            let all = items.map { $0.text }.joined(separator: " ")
            lastOCR = all
            DebugLog.log("[Agent] 聊天记录区 OCR(第 \(attempt) 轮): \(all.prefix(300))")
            if all.contains(text) {
                DebugLog.log("[Agent] 发送后验证 ✓ 聊天记录已出现「\(text)」")
                return
            }
            Thread.sleep(forTimeInterval: 1.2)
        }
        throw AgentError.verifyFailed("发送后验证未过:聊天记录未见「\(text)」,3 轮 OCR=\"\(lastOCR.prefix(200))\"")
    }
}

// MARK: - CLI 入口(在 main.swift 里接 --wechat-test)
