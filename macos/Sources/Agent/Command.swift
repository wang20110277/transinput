//
//  Command.swift
//  TransInput 屏幕代理——命令文法层(v2.0)
//
//  一行一命令,换行即入队。文法对模型输出容错(宽松解析、严格校验):
//
//    open "WeChat"                     激活应用(bundle id 或名字)
//    click 720 721                     点击逻辑坐标
//    click_text "发送"                  OCR 锚点点击(区域内找文本,点中心)
//    type "helloworld"                 键入(标准文本框:Unicode 注入)
//    paste "helloworld"                剪贴板粘贴(自绘控件兜底,微信搜索框等)
//    press return / press cmd+a        按键+修饰
//    region x y w h                    设定后续 click_text 的搜索区域(逻辑坐标)
//    wait 0.5                          等待秒
//    done                              完成(触发终验)
//    fail "原因"                        planner 自报失败
//
//  安全语义在 SafetyGate 判定,执行在 ScreenHand;文法层只管解析。

import Foundation
import CoreGraphics

enum AgentCommand: Equatable {
    case open(app: String)
    case click(x: CGFloat, y: CGFloat)
    case clickText(String)
    case type(String)
    case paste(String)
    case press(String)
    case region(CGRect)
    case wait(Double)
    case verifyText(String)      // OCR 验证画面出现文本;未出现 = 本轮失败(带反馈重规划)
    case done
    case fail(String)

    /// 人话描述(悬浮球命令预览用)
    var humanDescription: String {
        switch self {
        case .open(let app): return "打开 \(app)"
        case .click(let x, let y): return "点击 (\(Int(x)), \(Int(y)))"
        case .clickText(let t): return "点击「\(t)」"
        case .type(let t): return "输入「\(t)」"
        case .paste(let t): return "粘贴「\(t)」"
        case .press(let k): return "按键 \(k)"
        case .region(let r): return "聚焦区域 (\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height)))"
        case .wait(let s): return "等待 \(s) 秒"
        case .verifyText(let t): return "验证画面出现「\(t)」"
        case .done: return "完成"
        case .fail(let r): return "失败: \(r)"
        }
    }
}

enum CommandParser {

    /// 解析单行 → 命令。未知行返回 nil(模型输出可能带前后缀噪声,逐行容错)。
    static func parse(_ rawLine: String) -> AgentCommand? {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix("//") else { return nil }

        // 引号参数提取:open "WeChat" / type "text" / click_text "发送"
        func quotedArgs(_ s: String) -> [String] {
            var out: [String] = []
            var current = ""
            var inQuote = false
            var escape = false
            for ch in s {
                if escape { current.append(ch); escape = false; continue }
                if ch == "\\" { escape = true; continue }
                if ch == "\"" {
                    if inQuote { out.append(current); current = "" }
                    inQuote.toggle()
                    continue
                }
                if inQuote { current.append(ch) }
            }
            if !current.isEmpty { out.append(current) }
            return out
        }
        func bareArgs(_ s: String) -> [String] {
            s.split(separator: " ").dropFirst().map(String.init)
        }

        // 动词提取(首词,大小写/冒号容错)
        let firstWord = line.split(whereSeparator: { $0 == " " || $0 == ":" }).first.map(String.init)?.lowercased() ?? ""
        let rest = String(line.dropFirst(line.prefix(while: { $0 != " " && $0 != ":" }).count)).trimmingCharacters(in: .whitespaces)

        switch firstWord {
        case "open":
            let args = quotedArgs(rest)
            if let app = args.first, !app.isEmpty { return .open(app: app) }
            if let app = bareArgs(line).first { return .open(app: app) }
            return nil

        case "click":
            let nums = bareArgs(line).compactMap { Double($0) }
            if nums.count >= 2 { return .click(x: CGFloat(nums[0]), y: CGFloat(nums[1])) }
            return nil

        case "click_text", "clicktext", "click-text":
            if let t = quotedArgs(rest).first { return .clickText(t) }
            if let t = bareArgs(line).first { return .clickText(t) }
            return nil

        case "type":
            if let t = quotedArgs(rest).first { return .type(t) }
            if !rest.isEmpty { return .type(rest) }
            return nil

        case "paste":
            if let t = quotedArgs(rest).first { return .paste(t) }
            if !rest.isEmpty { return .paste(rest) }
            return nil

        case "press":
            let args = quotedArgs(rest)
            if let k = args.first { return .press(k) }
            if let k = bareArgs(line).first { return .press(k) }
            return nil

        case "region":
            let nums = bareArgs(line).compactMap { Double($0) }
            if nums.count >= 4 {
                return .region(CGRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3]))
            }
            return nil

        case "wait", "sleep":
            if let s = Double(bareArgs(line).first ?? "") { return .wait(s) }
            return nil

        case "verify", "verify_text", "verify-text", "check":
            if let t = quotedArgs(rest).first { return .verifyText(t) }
            if !rest.isEmpty { return .verifyText(rest) }
            return nil

        case "done", "finish", "end":
            return .done

        case "fail", "error":
            if let r = quotedArgs(rest).first { return .fail(r) }
            if !rest.isEmpty { return .fail(rest) }
            return .fail("planner 未给出原因")

        default:
            return nil
        }
    }

    /// 多行文本 → 命令序列(逐行,坏行跳过)
    static func parsePlan(_ text: String) -> [AgentCommand] {
        text.split(separator: "\n").compactMap { parse(String($0)) }
    }
}
