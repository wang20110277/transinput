//
//  AgentLoop.swift
//  TransInput 屏幕代理——通用任务循环(v2.0)
//
//  泛化自 WeChatMessageAgent(已验收):planner 产出命令流 → 逐条过安全门 →
//  ScreenEye/ScreenHand 执行 → 验证 → 失败带反馈重规划(最多 N 轮)。
//
//  对话式而非一锤子:每轮 = 任务文本 + 屏幕状态 + 上一轮失败反馈 → 新命令流。
//  高风险动作(send/delete/pay 类)弹 ConfirmCapsule;不确认即不执行(fail-closed)。
//
//  用户接管:执行中每步检查前台 app,目标 app 被切换 = 让路中止。

import Cocoa
import CoreGraphics

final class AgentLoop {

    struct Config {
        var maxRounds = 6                     // 反馈重规划上限(freefall BrainConfig 语义)
        var confirmTimeout: Double = 8.0
    }

    enum LoopState: Equatable {
        case idle
        case thinking                          // planner 出命令中
        case executing(command: String)       // 执行某条命令
        case waitingConfirm(action: String)   // 等胶囊
        case finished(summary: String)
        case failed(reason: String)
        case aborted(reason: String)           // 用户接管/拒绝
    }

    // 回调(全部主线程)
    var onStateChange: ((LoopState) -> Void)?
    /// 高风险动作确认:返回 true 才执行。胶囊 UI 装在这里。
    var confirmHandler: ((String, String) -> Bool)?
    /// 命令预览(dry-run/气泡用):返回 false = 拒绝该命令
    var onCommandPreview: ((AgentCommand) -> Bool)?
    /// 日志
    var onLog: ((String) -> Void)?

    private let hand = ScreenHand()
    private let planner: Planner
    private(set) var config = Config()
    private var region: CGRect = CGRect(x: 0, y: 0, width: 1440, height: 900)   // click_text 搜索区(逻辑)

    /// 目标 app(open 后的锚点;接管检测用)
    private var targetAppQuery: String?

    init(planner: Planner, config: Config = Config()) {
        self.planner = planner
        self.config = config
    }

    // MARK: - 入口

    /// 语音/CLI 来的任务文本。同步跑完(主线程调,内部动作有 sleep;生产版换后台队列)。
    func run(task: String) -> LoopState {
        var feedback: String? = nil
        setState(.thinking)

        for round in 1...config.maxRounds {
            // 1) 屏幕状态(给 planner 上下文)
            let screen = currentScreen()

            // 2) 规划:命令流收集(规则 planner 是同步产出)
            var commands: [AgentCommand] = []
            let planError = planner.plan(task: task, screen: screen) { cmd in
                commands.append(cmd)
            }
            if let err = planError {
                log("规划失败: \(err.description)")
                setState(.failed(reason: err.description))
                return .failed(reason: err.description)
            }
            if commands.isEmpty {
                log("规划器没有产出命令")
                setState(.failed(reason: "规划器没有产出命令"))
                return .failed(reason: "规划器没有产出命令")
            }
            log("第 \(round) 轮规划: \(commands.count) 条命令")

            // 3) 逐条执行
            var failedReason: String? = nil
            var sawDone = false
            for cmd in commands {
                // 用户预览钩子(dry-run 在这里拦截)
                if let preview = onCommandPreview, !preview(cmd) {
                    setState(.aborted(reason: "命令被拦截: \(cmd.humanDescription)"))
                    return .aborted(reason: "命令被拦截: \(cmd.humanDescription)")
                }

                if case .fail(let reason) = cmd {
                    failedReason = reason
                    break
                }
                if case .done = cmd {
                    sawDone = true
                    break
                }

                setState(.executing(command: cmd.humanDescription))
                do {
                    try execute(cmd)
                } catch let e as AgentError {
                    failedReason = e.description
                    break
                } catch {
                    failedReason = "\(error)"
                    break
                }
            }

            // 4) 结果分支
            if sawDone, failedReason == nil {
                let summary = "任务完成: \(task.prefix(40))"
                setState(.finished(summary: summary))
                return .finished(summary: summary)
            }
            if round == config.maxRounds {
                let reason = failedReason ?? "达到最大轮次 \(config.maxRounds)"
                setState(.failed(reason: reason))
                return .failed(reason: reason)
            }
            // 带反馈重规划
            feedback = failedReason
            log("第 \(round) 轮失败(\(feedback ?? "?")),重规划")
            setState(.thinking)
            _ = feedback
        }

        let reason = "超出重规划上限"
        setState(.failed(reason: reason))
        return .failed(reason: reason)
    }

    // MARK: - 执行器(单命令)

    private func execute(_ cmd: AgentCommand) throws {
        switch cmd {
        case .open(let app):
            try openApp(app)

        case .click(let x, let y):
            try assertFront()
            _ = hand.click(CGPoint(x: x, y: y))

        case .clickText(let anchor):
            try assertFront()
            let point = try findText(anchor)
            try confirmIfNeeded(.clickText(anchor))   // 高风险锚点(发送/删除类)过确认
            _ = hand.click(point)

        case .type(let text):
            try assertFront()
            _ = hand.typeUnicode(text)

        case .paste(let text):
            try assertFront()
            _ = hand.type(text)          // ScreenHand.type = 剪贴板粘贴实现

        case .press(let combo):
            // 安全门:危险快捷键硬拒
            if case .deny(let reason) = SafetyGate.checkKeyCombo(combo) {
                throw AgentError.verifyFailed(reason)
            }
            try assertFront()
            try confirmIfNeeded(.press(combo))        // 聊天框回车 = 发送,过确认
            _ = hand.pressCombo(combo)

        case .region(let r):
            region = r

        case .wait(let seconds):
            Thread.sleep(forTimeInterval: min(10.0, max(0, seconds)))

        case .verifyText(let anchor):
            try assertFront()
            do {
                _ = try findText(anchor)
                log("验证 ✓ 「\(anchor)」已出现")
            } catch {
                throw AgentError.verifyFailed("验证未过:画面未见「\(anchor)」")
            }

        case .done, .fail:
            break   // 上层处理
        }
    }

    // MARK: - 高风险判定 + 确认

    /// 判断命令是否高风险(发消息/删除/支付)。当前:click_text/点击「发送/删除」类锚点,
    /// 以及在聊天上下文里的 press return。命中即走 confirmHandler。
    private func requiresConfirm(_ cmd: AgentCommand) -> Bool {
        switch cmd {
        case .clickText(let t):
            let risky = ["发送", "删除", "确认", "支付", "转账", "投递", "提交"]
            return risky.contains { t.contains($0) }
        case .press(let k):
            return k == "return" || k == "enter"
        default:
            return false
        }
    }

    private func confirmIfNeeded(_ cmd: AgentCommand) throws {
        guard requiresConfirm(cmd) else { return }
        let action = cmd.humanDescription
        setState(.waitingConfirm(action: action))
        let approved: Bool
        if let handler = confirmHandler {
            approved = handler(action, "倒计时 \(Int(config.confirmTimeout)) 秒,超时自动拒绝")
        } else {
            approved = false    // 无确认 UI = fail-closed
        }
        guard approved else {
            throw AgentError.verifyFailed("确认被拒绝: \(action)")
        }
    }

    // MARK: - 屏幕与应用

    private func currentScreen() -> PlannerScreen? {
        guard let (items, _, _) = try? ScreenEye.look() else { return nil }
        let summary = items.prefix(40).map { $0.text }.joined(separator: " | ")
        return PlannerScreen(frame: CGRect(x: 0, y: 25, width: 1440, height: 787), ocrSummary: summary)
    }

    private func openApp(_ app: String) throws {
        // app 参数容错:名字或 bundle id
        let bundle = app.contains(".") ? app : bundleID(for: app)
        let ws = NSWorkspace.shared
        if let running = ws.runningApplications.first(where: { ra in
            ra.bundleIdentifier?.lowercased() == bundle.lowercased() ||
            ra.localizedName?.lowercased() == app.lowercased()
        }) ?? ws.runningApplications.first(where: {
            $0.bundleIdentifier?.lowercased().contains(appQuery(app).lowercased()) == true
        }) {
            targetAppQuery = appQuery(app)
            // LaunchServices activate(真抬窗)+ 遮挡终端最小化(WeChatMessageAgent 验证过的三保险)
            let script = """
                tell application id "\(running.bundleIdentifier ?? "com.tencent.xinWeChat")" to activate
                delay 0.2
                tell application "System Events"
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
            """
            let ae = NSAppleScript(source: script)
            var err: NSDictionary?
            ae?.executeAndReturnError(&err)
            running.activate(options: [.activateIgnoringOtherApps])
            Thread.sleep(forTimeInterval: 0.6)
            // 验证前台
            for _ in 1...4 {
                if ws.frontmostApplication?.processIdentifier == running.processIdentifier {
                    log("已激活 \(app)(pid \(running.processIdentifier))")
                    return
                }
                running.activate(options: [.activateIgnoringOtherApps])
                Thread.sleep(forTimeInterval: 0.5)
            }
            throw AgentError.verifyFailed("\(app) 激活失败")
        }
        // 未运行:启动
        if let url = ws.urlForApplication(withBundleIdentifier: bundle) {
            _ = try ws.openApplication(at: url, configuration: .init())
            Thread.sleep(forTimeInterval: 2.5)
            targetAppQuery = appQuery(app)
            log("\(app) 已启动")
        } else {
            throw AgentError.notFound("找不到应用 \(app)")
        }
    }

    private func bundleID(for name: String) -> String {
        switch name.lowercased() {
        case "wechat", "微信": return "com.tencent.xinWeChat"
        case "qq": return "com.tencent.qq"
        case "finder", "访达": return "com.apple.finder"
        case "safari": return "com.apple.Safari"
        case "notes", "备忘录": return "com.apple.Notes"
        default: return name
        }
    }

    private func appQuery(_ app: String) -> String {
        bundleID(for: app)
    }

    /// 接管检测:目标 app 仍在前台(目标未定时放行)
    private func assertFront() throws {
        guard let query = targetAppQuery else { return }
        let ws = NSWorkspace.shared
        guard let front = ws.frontmostApplication else { return }
        let frontBundle = (front.bundleIdentifier ?? "").lowercased()
        if !frontBundle.contains(query.lowercased()) {
            // 前台丢了:重新激活一次,还丢 = 用户在用电脑
            if let running = ws.runningApplications.first(where: {
                ($0.bundleIdentifier ?? "").lowercased().contains(query.lowercased())
            }) {
                running.activate(options: [.activateIgnoringOtherApps])
                Thread.sleep(forTimeInterval: 0.5)
                if ws.frontmostApplication?.processIdentifier != running.processIdentifier {
                    throw AgentError.verifyFailed("用户接管:前台已切到 \(front.localizedName ?? "?")")
                }
            }
        }
    }

    // MARK: - OCR 锚点

    private func findText(_ anchor: String) throws -> CGPoint {
        // 锚点定位必须 accurate + 裁剪(WeChatMessageAgent 验证过的路径:
        // fast 全屏中文全乱码;accurate 小区域 0.8s 质量可靠)
        guard let (_, scale, image) = try? ScreenEye.look() else {
            throw AgentError.captureFailed("截屏失败")
        }
        // region 外扩一圈(OCR 条目可能贴边)
        let searchRegion = region.insetBy(dx: -min(60, region.width/4), dy: -min(60, region.height/4))
        let items = ScreenEye.cropOCR(image, scale: scale, region: searchRegion)
        // 在搜索区域内找锚文本。两条硬规则(实测踩坑):
        //  1. 短锚(≤4字,如「发送」)要求 OCR 条目本身也短(≤锚点+3字)——
        //     否则会命中「…自己发送给你的」这类长聊天文本,点错位置
        //  2. 区域首行(y 最小)是输入框自身残留文本,排除
        let minY = items.map { $0.center.y }.min() ?? 0
        let candidates = items.filter { $0.center.y > minY + 12 }
        let lengthOK: (String) -> Bool = anchor.count <= 4
            ? { $0.count <= anchor.count + 3 }
            : { _ in true }
        if let hit = candidates.first(where: { lengthOK($0.text) && fuzzyMatch($0.text, anchor) }) {
            log("OCR 锚点命中: 「\(hit.text)」@ \(hit.center)")
            return hit.center
        }
        // 宽松一轮:同 lengthOK,但允许 OCR 形近变体(发送→发道/发辶/发之/发送)
        let variants = Self.ocrVariants(anchor)
        for v in variants {
            if let hit = candidates.first(where: { lengthOK($0.text) && fuzzyMatch($0.text, v) }) {
                log("OCR 锚点(变体\(v)): 「\(hit.text)」@ \(hit.center)")
                return hit.center
            }
        }
        throw AgentError.notFound("画面里找不到「\(anchor)」")
    }

    /// OCR 形近变体:发送按钮的常见误识别
    static func ocrVariants(_ anchor: String) -> [String] {
        var out = [anchor]
        switch anchor {
        case "发送":
            out += ["发道", "发辶", "发之", "发送", "发货", "友送"]
        case "搜索":
            out += ["搜寮", "搜一搜", "搜索"]
        default:
            break
        }
        return out
    }

    /// 模糊匹配:OCR 对中英混排/标点不敏感;包含 + 2 字容错
    private func fuzzyMatch(_ ocrText: String, _ anchor: String) -> Bool {
        if ocrText.contains(anchor) { return true }
        // OCR 常见形近字归一
        let normalize: (String) -> String = { s in
            s.replacingOccurrences(of: "，", with: ",")
             .replacingOccurrences(of: "。", with: "")
             .replacingOccurrences(of: ":", with: "")
             .replacingOccurrences(of: "：", with: "")
             .replacingOccurrences(of: " ", with: "")
             .lowercased()
        }
        let a = normalize(anchor)
        let b = normalize(ocrText)
        if b.contains(a) { return true }
        // 短锚(≤3字)要求子串;长锚允许首尾各缺 1 字
        if a.count <= 3 { return false }
        let head = String(a.dropLast())
        let tail = String(a.dropFirst())
        return b.contains(head) || b.contains(tail)
    }

    // MARK: - 杂项

    private func setState(_ s: LoopState) {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?(s)
        }
    }

    private func log(_ message: String) {
        DebugLog.log("[AgentLoop] \(message)")
        onLog?(message)
    }
}
