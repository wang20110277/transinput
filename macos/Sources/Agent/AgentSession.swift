//
//  AgentSession.swift
//  语音 → AgentLoop → 悬浮球/确认胶囊 的会话粘合层
//
//  AgentLoop 只管循环;会话层负责:
//    - 悬浮球状态翻译(thinking/executing/确认/完成/失败——水晶球语言)
//    - 确认胶囊弹出与结果传递(永不自批准)
//    - 后台线程跑循环,UI 留在主线程

import Cocoa

final class AgentSession {

    private let loop: AgentLoop
    private let bar: FloatingBall
    private let capsule = ConfirmCapsule()

    init(bar: FloatingBall) {
        self.bar = bar
        let planner = PlannerFactory.make()
        var config = AgentLoop.Config()
        config.confirmTimeout = AgentSettings.shared.confirmTimeout
        self.loop = AgentLoop(planner: planner, config: config)

        // 悬浮球状态翻译
        loop.onStateChange = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .idle:
                break
            case .thinking:
                self.bar.showAgentThinking()
            case .executing(let command):
                self.bar.showAgentExecuting(command: command)
            case .waitingConfirm(let action):
                self.bar.showAgentConfirming(action: action)
            case .finished(let summary):
                self.bar.showAgentDone(summary: summary)
            case .failed(let reason):
                self.bar.showAgentError(reason: reason)
            case .aborted(let reason):
                self.bar.showAgentError(reason: "已中止: \(reason)")
            }
        }

        // 确认胶囊:主线程弹,同步等结果(循环在后台线程,阻塞它没问题)
        loop.confirmHandler = { [weak self] action, detail in
            guard let self = self else { return false }
            return self.askCapsule(action: action, detail: detail)
        }

        loop.onLog = { msg in
            DebugLog.log("[AgentSession] \(msg)")
        }
    }

    func run(task: String) {
        bar.showAgentThinking()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            _ = self.loop.run(task: task)
        }
    }

    /// 同步等胶囊结果(后台线程调用;主线程弹 UI)
    private func askCapsule(action: String, detail: String) -> Bool {
        let semaphore = DispatchSemaphore(value: 0)
        var approved = false
        DispatchQueue.main.async { [weak self] in
            guard let self = self else {
                semaphore.signal()
                return
            }
            // 胶囊贴悬浮球右侧
            let ballFrame = self.bar.frame
            self.capsule.onOutcome = { outcome in
                approved = (outcome == .approved)
                semaphore.signal()
            }
            self.capsule.ask(action: action, detail: detail,
                             near: ballFrame,
                             seconds: self.loop.config.confirmTimeout)
        }
        // 循环线程等(带 2 倍超时冗余;胶囊自身超时会 signal)
        _ = semaphore.wait(timeout: .now() + 60)
        return approved
    }
}
