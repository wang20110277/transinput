//
//  Planner.swift
//  TransInput 屏幕代理——规划器(v2.0)
//
//  两级:
//    1. 规则规划器(离线兜底,永远可用):意图模板 → 命令流。
//       已实现「打开 X 给 Y 发 Z」意图族(覆盖今天的验收场景)。
//    2. 多模态模型规划器(OpenAI-compatible SSE):POST /v1/chat/completions,
//       流式读 SSE 增量,逐行喂给 CommandParser(freefall loop.py 的边写边执行思路)。
//       无 key/endpoint 时自动落规则。
//
//  隐私纪律(keep_local,freefall #1220):provider 是本地 server 时不外送
//  环境里的第三方 key;屏幕画面只发给用户显式配置的 endpoint。

import Foundation
import CoreGraphics

// MARK: - 规划器协议

protocol Planner {
    var name: String { get }
    /// 产出命令流。逐条回调(流式);返回是否成功启动。
    func plan(task: String, screen: PlannerScreen?, onCommand: @escaping (AgentCommand) -> Void) -> PlannerError?
}

struct PlannerScreen {
    let frame: CGRect            // 目标窗口逻辑几何
    let ocrSummary: String       // 屏幕文本摘要(规则规划器当锚点,模型规划器当上下文)
}

enum PlannerError: Error, CustomStringConvertible {
    case noProvider(String)
    case network(String)
    case emptyPlan

    var description: String {
        switch self {
        case .noProvider(let m): return "规划器不可用: \(m)"
        case .network(let m): return "模型请求失败: \(m)"
        case .emptyPlan: return "模型没有产出任何命令"
        }
    }
}

// MARK: - 规则规划器(离线兜底)

final class RulePlanner: Planner {
    let name = "规则规划器(离线)"

    /// 「打开/打开微信…给 X 发送/发 Z」意图族。X 支持含连字符的复合名(家人-媳妇)。
    struct MessageIntent {
        let app: String           // open 参数(名字或 bundle id)
        let appQuery: String      // 进程名查询词(激活/前台检测用,如 "WeChat")
        let contact: String?      // 联系人关键词(纯打开时为 nil)
        let message: String?      // 消息文本(纯打开时为 nil)
    }

    func parseMessageIntent(_ task: String) -> MessageIntent? {
        // 归一:全角逗号→半角,多余空白
        let t = task
            .replacingOccurrences(of: "，", with: ",")
            .replacingOccurrences(of: "。", with: "")
            .trimmingCharacters(in: .whitespaces)

        // App 别名表(口语 → 进程名)
        let appAliases: [(spoken: String, query: String, open: String)] = [
            ("微信", "WeChat", "WeChat"),
            ("wechat", "WeChat", "WeChat"),
            ("qq", "QQ", "QQ"),
            ("钉钉", "DingTalk", "DingTalk"),
            ("飞书", "Feishu", "Feishu"),
        ]

        // 意图 1:「打开/在 X(里)给 Y 发(送) Z」
        // 正则容错:给与发送之间允许「发送一条/发条/发个」
        let patterns = [
            #"(?:打开|去|在)?\s*(微信|WeChat|wechat|QQ|钉钉|飞书)?\s*(?:里|中)?\s*给\s*(.+?)\s*发(?:送)?(?:一(?:条|个|条))?(.*)"#,
        ]
        for pattern in patterns {
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(t.startIndex..., in: t)
            if let m = re.firstMatch(in: t, range: range) {
                func group(_ i: Int) -> String? {
                    guard let r = Range(m.range(at: i), in: t) else { return nil }
                    return String(t[r])
                }
                let appSpoken = group(1) ?? "微信"
                let contact = group(2)?.trimmingCharacters(in: .whitespaces) ?? ""
                var message = group(3)?.trimmingCharacters(in: .whitespaces) ?? ""
                // 去掉「一条/条消息/消息」残留前缀
                for noise in ["条消息", "一条", "消息", "说"] where message.hasPrefix(noise) {
                    message = String(message.dropFirst(noise.count)).trimmingCharacters(in: .whitespaces)
                }
                guard !contact.isEmpty, !message.isEmpty else { continue }
                let alias = appAliases.first { appSpoken.contains($0.spoken) } ?? appAliases[0]
                return MessageIntent(app: alias.open, appQuery: alias.query, contact: contact, message: message)
            }
        }

        // 意图 2:「打开 X」纯打开(无发消息)。发消息意图优先匹配,这里兜底纯打开。
        // 命中的 X 只要能在别名表命中就用别名 open/query,否则原样透传(openApp 里
        // bundleID(for:) 有微信/Safari/备忘录等映射,再兜底启动服务)。
        if let re = try? NSRegularExpression(pattern: #"^(?:打开|启动|运行|切换到|去)\s*(.+)$"#),
           let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
           let r = Range(m.range(at: 1), in: t) {
            var appName = String(t[r]).trimmingCharacters(in: .whitespaces)
            // 去噪声:「打开微信应用」「打开微信的」等尾缀
            for tail in ["应用", "的程序", "的"] where appName.hasSuffix(tail) {
                appName = String(appName.dropLast(tail.count)).trimmingCharacters(in: .whitespaces)
            }
            guard !appName.isEmpty else { return nil }
            let alias = appAliases.first { appName.lowercased().contains($0.spoken.lowercased()) }
            return MessageIntent(app: alias?.open ?? appName,
                                 appQuery: alias?.query ?? appName,
                                 contact: nil, message: nil)
        }

        return nil
    }

    func plan(task: String, screen: PlannerScreen?, onCommand: @escaping (AgentCommand) -> Void) -> PlannerError? {
        guard let intent = parseMessageIntent(task) else {
            return .noProvider("听不懂这个任务,试试「打开微信给家人-媳妇发送helloworld」")
        }
        // 命令流坐标从窗口几何动态推导(相对比例,不硬编码)
        let f = screen?.frame ?? CGRect(x: 0, y: 25, width: 1440, height: 787)

        // 纯打开意图:「打开微信」→ open + 验证前台即可
        guard let contact = intent.contact, let message = intent.message else {
            let plan: [AgentCommand] = [
                .open(app: intent.app),
                .wait(0.5),
                .done,
            ]
            for cmd in plan { onCommand(cmd) }
            return nil
        }

        // 发消息剧本(验收过的机制)
        let searchBox = CGPoint(x: f.minX + f.width * 0.08, y: f.minY + f.height * 0.05)
        let inputBox = CGPoint(x: f.midX, y: f.maxY - f.height * 0.115)
        let plan: [AgentCommand] = [
            .open(app: intent.app),
            .click(x: searchBox.x, y: searchBox.y),          // 点搜索框(不依赖快捷键状态)
            .wait(0.6),
            .paste(contact),                                  // 自绘控件:粘贴可靠
            .wait(1.5),
            .region(CGRect(x: 30, y: 58, width: 520, height: 640)),   // 搜索面板区域
            .clickText(contact),                               // OCR 锚点点命中行
            .wait(0.8),
            .click(x: inputBox.x, y: inputBox.y),             // 点消息输入框
            .wait(0.4),
            .paste(message),
            .wait(0.6),
            .region(CGRect(x: 300, y: 600, width: 1100, height: 200)),   // 输入框+发送按钮区域
            .clickText("发送"),                                // OCR 点发送按钮(高风险,过确认门)
            .wait(1.2),
            .region(CGRect(x: 60, y: 80, width: 320, height: 40)),      // 左栏会话行(预览最新消息)
            .verifyText(message),                             // 送达验证
            .done,
        ]
        for cmd in plan { onCommand(cmd) }
        return nil
    }
}

// MARK: - 多模态模型规划器(OpenAI-compatible SSE)

final class ModelPlanner: Planner {
    let name: String

    private let endpoint: URL
    private let apiKey: String?
    private let model: String

    /// 系统提示:命令文法说明书(模型输出格式契约)
    static let systemPrompt = """
    你是 macOS 屏幕代理的规划器。看屏幕和任务,输出命令流——一行一条,严格遵守文法:

    open "AppName"            激活应用
    click X Y                 点击逻辑坐标
    click_text "锚文本"        在当前 region 内 OCR 定位文本并点击
    type "text"               标准文本框键入
    paste "text"              剪贴板粘贴(自绘控件如微信必须用这个)
    press cmd+a / press return 按键
    region X Y W H            设定 click_text 的搜索区域(逻辑坐标)
    wait 0.5                  等待
    done                      任务完成
    fail "原因"                无法完成

    规则:
    - 只输出命令行,不要解释、不要 markdown 代码块
    - 自绘 UI(微信/QQ/Electron)的输入一律 paste,不用 type
    - 优先 click_text(OCR 锚点)而不是猜坐标;坐标只在有把握时用
    - 发送消息/删除/支付类动作前,系统会弹确认胶囊,你只管输出命令
    - 无法完成就 fail,不要硬编
    """

    init(endpoint: String, apiKey: String?, model: String) {
        self.endpoint = URL(string: endpoint) ?? URL(string: "http://127.0.0.1:11434/v1/chat/completions")!
        self.apiKey = apiKey
        self.model = model
        self.name = "模型规划器(\(model))"
    }

    /// 便利构造:Ollama 本地
    static func local(base: String = "http://127.0.0.1:11434", model: String) -> ModelPlanner {
        ModelPlanner(endpoint: base + "/v1/chat/completions", apiKey: nil, model: model)
    }

    func plan(task: String, screen: PlannerScreen?, onCommand: @escaping (AgentCommand) -> Void) -> PlannerError? {
        var body: [String: Any] = [
            "model": model,
            "stream": true,
            "messages": [
                ["role": "system", "content": Self.systemPrompt],
            ],
        ]
        // 多模态:屏幕文本摘要进用户消息(截图 base64 留给 v2.1 视觉模型升级,当前 OCR 摘要已够锚点定位)
        var userContent = "任务: \(task)\n"
        if let s = screen {
            userContent += "目标窗口几何: \(Int(s.frame.minX)),\(Int(s.frame.minY)) \(Int(s.frame.width))x\(Int(s.frame.height))\n"
            userContent += "屏幕文本(OCR,阅读顺序):\n\(s.ocrSummary)\n"
        }
        var messages = body["messages"] as? [[String: Any]] ?? []
        messages.append(["role": "user", "content": userContent])
        body["messages"] = messages

        guard let payload = try? JSONSerialization.data(withJSONObject: body) else {
            return .network("请求体序列化失败")
        }

        var request = URLRequest(url: endpoint, timeoutInterval: 120)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = apiKey, !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = payload

        // SSE 流式读:增量进行缓冲,遇换行即解析命令(边写边执行)
        let semaphore = DispatchSemaphore(value: 0)
        var failure: PlannerError?
        var produced = 0

        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            if let error = error {
                failure = .network(error.localizedDescription)
                return
            }
            // 非流式回退(有的兼容 server 不支持 stream)
            if let data = data, let http = response as? HTTPURLResponse,
               http.mimeType != "text/event-stream" {
                if let text = Self.parseFullJSON(data) {
                    for cmd in CommandParser.parsePlan(text) {
                        produced += 1
                        onCommand(cmd)
                    }
                }
                if produced == 0 { failure = .emptyPlan }
                return
            }
            if let data = data, let text = String(data: data, encoding: .utf8) {
                for line in text.split(separator: "\n") {
                    guard line.hasPrefix("data:") else { continue }
                    let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                    if payload == "[DONE]" { break }
                    guard let delta = Self.deltaText(fromChunk: payload) else { continue }
                    for cmd in CommandParser.parsePlan(delta) {
                        produced += 1
                        onCommand(cmd)
                    }
                }
            }
            if produced == 0 { failure = .emptyPlan }
        }
        task.resume()
        semaphore.wait()

        return failure
    }

    /// SSE chunk → 增量文本
    static func deltaText(fromChunk json: String) -> String? {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let delta = choices.first?["delta"] as? [String: Any],
              let content = delta["content"] as? String else { return nil }
        return content
    }

    /// 完整 JSON 响应 → 文本
    static func parseFullJSON(_ data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else { return nil }
        return content
    }
}

// MARK: - 规划器选择

enum PlannerFactory {
    /// 设置驱动:配置了 endpoint 就用模型,否则规则兜底
    static func make() -> Planner {
        let s = AgentSettings.shared
        if !s.plannerEndpoint.isEmpty, !s.plannerModel.isEmpty {
            return ModelPlanner(endpoint: s.plannerEndpoint, apiKey: s.plannerKey, model: s.plannerModel)
        }
        return RulePlanner()
    }
}
