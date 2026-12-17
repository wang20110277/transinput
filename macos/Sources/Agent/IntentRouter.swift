//
//  IntentRouter.swift
//  TransInput 屏幕代理——意图分路(v2.0)
//
//  职责单一:判断一句话是「打字」还是「做事」。
//  打字 → 走 v1.0 本地听写链路(零模型延迟、零成本)
//  做事 → 走屏幕代理闭环(规划→执行→验证)
//
//  分路与规划是两层独立职责,此处只做分路,不产出任何命令:
//    - 误判「做事→打字」= 只打了几行字,删掉即可(可撤销)
//    - 误判「打字→做事」= 点屏幕/发消息/动真格(不可撤销,高风险)
//  所以规则版刻意保守:认不出就落听写(fail-closed),宁可不识别不误判。
//
//  v2.1 会接入决策小模型(ModelIntentRouter),规则版永远留作离线兜底。
//  接口已抽象为协议,与 Planner 协议对称,后续无痛互换。

import Foundation

// MARK: - 分路结果

enum IntentRoute: Equatable {
    case dictation   // 纯打字,走 v1.0 本地直输
    case agent       // 操作电脑,走屏幕代理闭环
}

// MARK: - 分路协议

protocol IntentRouter {
    var name: String { get }
    /// 同步判断(规则版)。模型版可异步,但接口先保持同步 + 规则兜底。
    func route(_ text: String) -> IntentRoute
}

// MARK: - 规则分路器(离线兜底,永远可用)

struct RuleIntentRouter: IntentRouter {
    let name = "规则分路(离线)"

    /// 祈使句/操作动词 → 屏幕代理。规则保守:只认明确的「打开/给…发」句式,
    /// 其余一律走听写(误判成本:听写只是打字,代理才动真格)
    func route(_ text: String) -> IntentRoute {
        let t = text.trimmingCharacters(in: .whitespaces)

        // 动词开头族
        let verbs = ["打开", "启动", "运行", "切换到", "去"]
        for v in verbs where t.hasPrefix(v) {
            return .agent
        }

        // 「给 X 发(送) Y」句式(不一定动词开头:「微信给媳妇发…」)。
        // 判据与 RulePlanner 的正则对齐:「给」在前、「发」在后,中间有对象。
        if let giveIndex = t.range(of: "给"),
           let sendIndex = t.range(of: "发", range: giveIndex.upperBound..<t.endIndex) {
            let between = t[giveIndex.upperBound..<sendIndex.lowerBound]
            if !between.trimmingCharacters(in: .whitespaces).isEmpty {
                return .agent
            }
        }

        return .dictation
    }
}

// MARK: - 分路器选择

enum IntentRouterFactory {
    /// 设置驱动:配置了分路模型就用模型,否则规则兜底。
    /// v2.1 接入 ModelIntentRouter 时在这里加分支,规则版继续兜底。
    static func make() -> IntentRouter {
        RuleIntentRouter()
    }
}
