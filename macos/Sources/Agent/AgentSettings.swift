//
//  AgentSettings.swift
//  屏幕代理设置(planner 配置 + 确认策略)
//

import Foundation

final class AgentSettings {
    static let shared = AgentSettings()
    private let d = UserDefaults.standard

    /// OpenAI-compatible endpoint,空 = 规则规划器
    var plannerEndpoint: String {
        get { d.string(forKey: "plannerEndpoint") ?? "" }
        set { d.set(newValue, forKey: "plannerEndpoint") }
    }

    var plannerKey: String {
        get { d.string(forKey: "plannerKey") ?? "" }
        set { d.set(newValue, forKey: "plannerKey") }
    }

    var plannerModel: String {
        get { d.string(forKey: "plannerModel") ?? "" }
        set { d.set(newValue, forKey: "plannerModel") }
    }

    /// 确认胶囊超时(秒):不点就拒绝(fail-closed)
    var confirmTimeout: Double {
        get { d.object(forKey: "confirmTimeout") as? Double ?? 8.0 }
        set { d.set(max(3.0, min(30.0, newValue)), forKey: "confirmTimeout") }
    }

    /// 屏幕摘要随帧发给模型(隐私开关)
    var sendScreenText: Bool {
        get { d.object(forKey: "sendScreenText") as? Bool ?? true }
        set { d.set(newValue, forKey: "sendScreenText") }
    }
}
