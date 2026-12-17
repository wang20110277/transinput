//
//  TransInput.swift
//  常驻语音唤醒输入助手
//
//  工作流：语音活动自动进入输入 -> 检测说完 -> 输入到当前应用并回车发送 -> 说退出指令暂停
//

import Cocoa
import Speech
import AVFoundation
import ApplicationServices
import CoreAudio
import QuartzCore

// MARK: - 键码常量

private let keyCodeV: CGKeyCode = 9
private let keyCodeReturn: CGKeyCode = 36

// MARK: - 诊断日志

enum DebugLog {
    private static let path = "/tmp/TransInput.log"
    private static let lock = NSLock()
    private static var lastAudioLogAt = Date.distantPast

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(atPath: path)
        FileManager.default.createFile(atPath: path, contents: nil)
    }

    static func log(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        let line = "\(formatter.string(from: Date())) \(message)\n"
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        if let data = line.data(using: .utf8),
           let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        }
    }

    static func logAudioLevel(_ level: Float) {
        lock.lock()
        let shouldLog = Date().timeIntervalSince(lastAudioLogAt) >= 1.0
        if shouldLog { lastAudioLogAt = Date() }
        lock.unlock()
        guard shouldLog else { return }
        log("音量: \(String(format: "%.4f", level))")
    }
}

// MARK: - 设置

final class AppSettings {
    static let shared = AppSettings()
    private let d = UserDefaults.standard

    /// 退出指令，支持多个别名（逗号分隔），用于应对同音字
    var exitCommand: String {
        get { d.string(forKey: "exitCommand") ?? "退出语音,退出语言,关闭语音" }
        set {
            let clean = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            d.set(clean.isEmpty ? "退出语音,退出语言,关闭语音" : clean, forKey: "exitCommand")
        }
    }

    var exitAliases: [String] {
        exitCommand.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var primaryExitCommand: String {
        exitAliases.first ?? "退出语音"
    }

    /// 识别完成后自动按回车发送
    var autoSend: Bool {
        get { d.object(forKey: "autoSend") as? Bool ?? true }
        set { d.set(newValue, forKey: "autoSend") }
    }

    /// 静音多久判定说完（秒）
    var silenceTimeout: Double {
        get { d.object(forKey: "silenceTimeout") as? Double ?? 1.5 }
        set { d.set(max(0.5, min(4.0, newValue)), forKey: "silenceTimeout") }
    }
}

// MARK: - 语音助手核心

final class VoiceAssistant: NSObject, SFSpeechRecognitionTaskDelegate {

    enum Mode {
        case listening  // 常驻待命，检测到语音后自动进入输入
        case capturing  // 正在收一条消息
    }

    private(set) var mode: Mode = .listening
    private(set) var currentMessage = ""

    var onWakeDetected: (() -> Void)?
    var onMessageUpdate: ((String) -> Void)?
    var onMessageReady: ((String) -> Void)?
    var onRawTranscript: ((String) -> Void)?
    var onAudioLevel: ((Float) -> Void)?
    var onExitCommand: (() -> Void)?
    var onTimeout: (() -> Void)?
    var onError: ((String) -> Void)?
    var onReset: (() -> Void)?

    private let audioEngine = AVAudioEngine()
    private let recognizer: SFSpeechRecognizer?

    private let requestLock = NSLock()
    private var _request: SFSpeechAudioBufferRecognitionRequest?
    private var request: SFSpeechAudioBufferRecognitionRequest? {
        get { requestLock.lock(); defer { requestLock.unlock() }; return _request }
        set { requestLock.lock(); defer { requestLock.unlock() }; _request = newValue }
    }
    private var task: SFSpeechRecognitionTask?

    private var silenceTimer: Timer?
    private var keepAliveTimer: Timer?
    private var restartWork: DispatchWorkItem?
    private var healthTimer: Timer?
    private var sessionEndedAt: Date?
    private var lastAudioActivityAt = Date()
    private var lastInputRecoveryAt = Date.distantPast

    private var isPaused = true
    private var deviceListenerContext: UnsafeMutableRawPointer?

    /// 识别会话保活时长（低于系统 60 秒限制）
    private let keepAliveInterval: TimeInterval = 45.0
    /// 音量超过该值时视为有人开始说话
    private let speechActivationLevel: Float = 0.008
    /// 输入流长时间完全静音时重连音频引擎
    private let silentInputRecoveryInterval: TimeInterval = 10.0
    /// 防止音频重连风暴
    private let inputRecoveryCooldown: TimeInterval = 30.0

    override init() {
        recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
        super.init()
    }

    // MARK: 权限

    func requestPermissions(_ completion: @escaping (Bool) -> Void) {
        SFSpeechRecognizer.requestAuthorization { status in
            DispatchQueue.main.async {
                guard status == .authorized else {
                    DebugLog.log("语音识别授权状态: \(status.rawValue)")
                    self.onError?("语音识别权限未开启：系统设置 > 隐私与安全 > 语音识别")
                    completion(false)
                    return
                }
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    DispatchQueue.main.async {
                        guard granted else {
                            DebugLog.log("麦克风授权被拒绝")
                            self.onError?("麦克风权限未开启：系统设置 > 隐私与安全 > 麦克风")
                            completion(false)
                            return
                        }
                        completion(true)
                    }
                }
            }
        }
    }

    // MARK: 生命周期

    func start() {
        DebugLog.log("启动：麦克风=\(Self.currentMicName())，识别器可用=\(recognizer?.isAvailable ?? false)，本地识别=\(recognizer?.supportsOnDeviceRecognition ?? false)")
        isPaused = false
        startHealthMonitor()
        guard let recognizer = recognizer, recognizer.isAvailable else {
            DebugLog.log("启动失败：识别器不可用")
            onError?("语音识别不可用，请确认系统支持中文听写")
            return
        }
        guard startAudioEngine() else { return }
        installDeviceChangeListener()
        startNewSession()
    }

    func pause() {
        isPaused = true
        stopHealthMonitor()
        cancelAllTimers()
        endSession()
        stopAudioEngine()
    }

    func resume() {
        isPaused = false
        mode = .listening
        currentMessage = ""
        lastAudioActivityAt = Date()
        startHealthMonitor()
        if startAudioEngine() {
            startNewSession()
        }
    }

    func stop() {
        isPaused = true
        cancelAllTimers()
        endSession()
        stopAudioEngine()
    }

    // MARK: 音频引擎

    private func startAudioEngine() -> Bool {
        if audioEngine.isRunning { return true }

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            onError?("未检测到麦克风")
            return false
        }

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            self?.request?.append(buffer)

            if let channelData = buffer.floatChannelData {
                let frames = Int(buffer.frameLength)
                let channelCount = Int(buffer.format.channelCount)
                if frames > 0 {
                    var rms: Float = 0
                    for channel in 0..<max(1, channelCount) {
                        var sum: Float = 0
                        for i in 0..<frames {
                            let value = channelData[channel][i]
                            sum += value * value
                        }
                        rms = max(rms, sqrt(sum / Float(frames)))
                    }
                    DispatchQueue.main.async { self?.handleAudioLevel(rms) }
                    DebugLog.logAudioLevel(rms)
                }
            }
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
            return true
        } catch {
            onError?("无法启动麦克风: \(error.localizedDescription)")
            return false
        }
    }

    private func stopAudioEngine() {
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
    }

    // MARK: 蓝牙/设备切换

    /// 当前系统默认输入设备名称（蓝牙耳机连接后自动跟随）
    static func currentMicName() -> String {
        var deviceID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        )
        guard status == noErr else { return "系统默认麦克风" }

        var name = [CChar](repeating: 0, count: 256)
        var nameSize = UInt32(name.count)
        var nameAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let nameStatus = AudioObjectGetPropertyData(
            deviceID, &nameAddress, 0, nil, &nameSize, &name
        )
        return nameStatus == noErr ? String(cString: name) : "系统默认麦克风"
    }

    private func installDeviceChangeListener() {
        guard deviceListenerContext == nil else { return }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let context = Unmanaged.passUnretained(self).toOpaque()
        deviceListenerContext = context

        AudioObjectAddPropertyListener(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            { _, _, _, clientData in
                guard let clientData = clientData else { return noErr }
                let assistant = Unmanaged<VoiceAssistant>.fromOpaque(clientData).takeUnretainedValue()
                assistant.handleDefaultInputChanged()
                return noErr
            },
            context
        )
    }

    private func handleDefaultInputChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.isPaused else { return }
            self.restartForDeviceChange()
        }
    }

    private func restartForDeviceChange() {
        cancelRestart()
        recoverAudioPipeline(reason: "默认输入设备变化")
    }

    // MARK: 自恢复

    private func startHealthMonitor() {
        healthTimer?.invalidate()
        healthTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.checkHealth()
        }
    }

    private func stopHealthMonitor() {
        healthTimer?.invalidate()
        healthTimer = nil
    }

    private func checkHealth() {
        guard !isPaused else { return }
        let now = Date()

        if !audioEngine.isRunning {
            recoverAudioPipeline(reason: "音频引擎已停止")
            return
        }

        if let sessionEndedAt = sessionEndedAt,
           now.timeIntervalSince(sessionEndedAt) > 1.2,
           restartWork == nil {
            DebugLog.log("识别会话结束回调超时，自动重启")
            startNewSession()
            return
        }

        if (request == nil || task == nil), restartWork == nil {
            DebugLog.log("识别会话缺失，自动重启")
            startNewSession()
            return
        }

        let silentFor = now.timeIntervalSince(lastAudioActivityAt)
        let recoveryCooldown = now.timeIntervalSince(lastInputRecoveryAt)
        if silentFor > silentInputRecoveryInterval, recoveryCooldown > inputRecoveryCooldown {
            recoverAudioPipeline(reason: String(format: "输入静音 %.1f 秒", silentFor))
        }
    }

    private func recoverAudioPipeline(reason: String) {
        guard !isPaused else { return }
        lastInputRecoveryAt = Date()
        lastAudioActivityAt = Date()
        DebugLog.log("音频自恢复：\(reason)，麦克风=\(Self.currentMicName())")
        cancelRestart()
        endSession()
        stopAudioEngine()
        if startAudioEngine() {
            startNewSession()
        }
    }

    // MARK: 识别会话

    private func startNewSession() {
        guard !isPaused else { return }
        guard let recognizer = recognizer, recognizer.isAvailable else { return }
        DebugLog.log("新识别会话开始")

        cancelRestart()
        endSession()
        sessionEndedAt = nil

        mode = .listening
        currentMessage = ""

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        // 不强制离线识别：离线中文模型未下载时会静默无结果。
        request = req
        task = recognizer.recognitionTask(with: req, delegate: self)

        keepAliveTimer?.invalidate()
        keepAliveTimer = Timer.scheduledTimer(withTimeInterval: keepAliveInterval, repeats: false) { [weak self] _ in
            self?.endSession()
        }
    }

    private func endSession() {
        silenceTimer?.invalidate()
        silenceTimer = nil
        keepAliveTimer?.invalidate()
        keepAliveTimer = nil
        sessionEndedAt = Date()

        request?.endAudio()
        task?.finish()
    }

    private func restartSession(delay: TimeInterval) {
        cancelRestart()
        let work = DispatchWorkItem { [weak self] in
            self?.startNewSession()
        }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelRestart() {
        restartWork?.cancel()
        restartWork = nil
    }

    private func cancelAllTimers() {
        silenceTimer?.invalidate()
        silenceTimer = nil
        keepAliveTimer?.invalidate()
        keepAliveTimer = nil
        cancelRestart()
    }

    // MARK: 退出指令与消息处理

    private func containsExitCommand(_ text: String) -> Bool {
        let normalized = normalize(text)
        return AppSettings.shared.exitAliases.contains { normalized.contains(normalize($0)) }
    }

    private func extractMessage(from text: String) -> String {
        cleanMessage(text)
    }

    private func cleanMessage(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "，。！？,.!?、：:；; "))
    }

    private func normalize(_ text: String) -> String {
        text.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "，。！？,.!?、：:；; "))
            .replacingOccurrences(of: " ", with: "")
    }

    // MARK: 静音与超时

    private func resetSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: AppSettings.shared.silenceTimeout, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            if self.currentMessage.isEmpty {
                // 环境噪声可能触发收音状态，但没有识别文字时不能结束会话。
                // 否则会话重启的空档容易吞掉真正开口的第一句。
                self.mode = .listening
                self.onReset?()
                DebugLog.log("音频活动但无识别文字，保留会话")
            } else {
                self.endSession()
            }
        }
    }

    private func handleAudioLevel(_ level: Float) {
        onAudioLevel?(level)
        guard !isPaused else { return }

        if level > 0.001 {
            lastAudioActivityAt = Date()
        }

        if level >= speechActivationLevel {
            if mode == .listening {
                mode = .capturing
                currentMessage = ""
                onWakeDetected?()
                resetSilenceTimer()
            } else {
                resetSilenceTimer()
            }
        }
    }

    // MARK: SFSpeechRecognitionTaskDelegate

    func speechRecognitionTask(_ task: SFSpeechRecognitionTask, didHypothesizeTranscription transcription: SFTranscription) {
        let text = transcription.formattedString
        DebugLog.log("部分识别: \(text)")
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.isPaused, self.task === task else { return }
            self.handlePartial(text)
        }
    }

    func speechRecognitionTask(_ task: SFSpeechRecognitionTask, didFinishRecognition recognitionResult: SFSpeechRecognitionResult) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.task === task else { return }
            self.request = nil
            self.task = nil

            if self.mode == .capturing && !self.isPaused {
                let finalText = recognitionResult.bestTranscription.formattedString
                if self.containsExitCommand(finalText) {
                    self.onExitCommand?()
                } else {
                    let message = self.extractMessage(from: finalText)
                    if !message.isEmpty {
                        self.onMessageReady?(message)
                    }
                }
                self.mode = .listening
                self.currentMessage = ""
                self.restartSession(delay: 0.25)
            } else {
                self.restartSession(delay: 0.05)
            }
        }
    }

    func speechRecognitionTask(_ task: SFSpeechRecognitionTask, error: Error) {
        DebugLog.log("识别错误: \(error.localizedDescription)")
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.task === task else { return }
            self.request = nil
            self.task = nil
            self.onError?("识别出错: \(error.localizedDescription)")
            self.restartSession(delay: 1.0)
        }
    }

    // MARK: 状态处理

    private func handlePartial(_ text: String) {
        if containsExitCommand(text) {
            DebugLog.log("退出指令命中: \(text)")
            mode = .listening
            currentMessage = ""
            onExitCommand?()
            return
        }

        switch mode {
        case .listening:
            guard !text.isEmpty else { return }
            DebugLog.log("语音活动唤醒: \(text)")
            mode = .capturing
            onWakeDetected?()
            fallthrough

        case .capturing:
            let message = extractMessage(from: text)
            if message != currentMessage {
                currentMessage = message
                if !message.isEmpty {
                    resetSilenceTimer()
                    onMessageUpdate?(message)
                }
            }
        }
    }
}

// MARK: - 文字发送

enum TextSender {
    struct TargetInfo {
        let appName: String
        let bundleIdentifier: String?
        let pid: pid_t
        let focusedRole: String?
        let isSelf: Bool

        var display: String {
            if let role = focusedRole, !role.isEmpty {
                return "\(appName) / \(role)"
            }
            return appName
        }
    }

    static func currentTarget() -> TargetInfo {
        let app = NSWorkspace.shared.frontmostApplication
        let bundleIdentifier = app?.bundleIdentifier
        let isSelf = bundleIdentifier == Bundle.main.bundleIdentifier
        let appName = app?.localizedName ?? "当前应用"
        return TargetInfo(appName: appName,
                          bundleIdentifier: bundleIdentifier,
                          pid: app?.processIdentifier ?? -1,
                          focusedRole: focusedElementRole(),
                          isSelf: isSelf)
    }

    @discardableResult
    static func send(_ text: String, autoReturn: Bool, targetPID: pid_t?) -> Bool {
        guard !text.isEmpty else { return false }

        let before = focusedTextValue()
        typeUnicodeText(text, targetPID: targetPID)
        Thread.sleep(forTimeInterval: 0.18)
        let after = focusedTextValue()

        var inserted = true
        if let before = before, let after = after {
            inserted = before != after
        }

        if !inserted {
            DebugLog.log("键入事件未改变输入框，尝试辅助功能写入")
            inserted = insertWithAccessibility(text)
        }

        DebugLog.log("写入结果: \(inserted ? "成功" : "失败")，before=\(before ?? "不可读")，after=\(after ?? "不可读")")
        if !inserted { return false }

        if autoReturn {
            Thread.sleep(forTimeInterval: 0.12)
            postKey(keyCodeReturn, flags: [], targetPID: nil)
            Thread.sleep(forTimeInterval: 0.06)
        }

        return true
    }

    private static func postKey(_ keyCode: CGKeyCode, flags: CGEventFlags, targetPID: pid_t?) {
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return }

        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true) else { return }
        down.flags = flags
        if let pid = targetPID, pid > 0 {
            down.postToPid(pid)
        } else {
            down.post(tap: .cghidEventTap)
        }

        usleep(25000)

        guard let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else { return }
        up.flags = flags
        if let pid = targetPID, pid > 0 {
            up.postToPid(pid)
        } else {
            up.post(tap: .cghidEventTap)
        }
    }

    private static func typeUnicodeText(_ text: String, targetPID: pid_t?) {
        let characters = Array(text)
        let chunkSize = 16
        var start = 0

        while start < characters.count {
            let end = min(start + chunkSize, characters.count)
            let chunk = String(characters[start..<end])
            postUnicodeChunk(chunk, targetPID: targetPID)
            start = end
        }
    }

    private static func postUnicodeChunk(_ text: String, targetPID: pid_t?) {
        let utf16 = Array(text.utf16)
        guard let source = CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { return }

        utf16.withUnsafeBufferPointer { buffer in
            down.keyboardSetUnicodeString(stringLength: utf16.count,
                                          unicodeString: buffer.baseAddress)
            up.keyboardSetUnicodeString(stringLength: utf16.count,
                                        unicodeString: buffer.baseAddress)
        }

        down.flags = []
        up.flags = []
        postEvent(down, targetPID: nil)
        usleep(25000)
        postEvent(up, targetPID: nil)
    }

    private static func postEvent(_ event: CGEvent, targetPID: pid_t?) {
        if let pid = targetPID, pid > 0 {
            event.postToPid(pid)
        } else {
            event.post(tap: .cghidEventTap)
        }
    }

    private static func focusedElementRole() -> String? {
        guard let focused = focusedElement() else { return nil }

        var roleValue: CFTypeRef?
        let roleStatus = AXUIElementCopyAttributeValue(
            focused,
            kAXRoleAttribute as CFString,
            &roleValue
        )
        guard roleStatus == .success, let role = roleValue as? String else { return nil }
        return role
    }

    private static func focusedElement() -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedValue: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focusedValue
        )
        guard status == .success, let value = focusedValue else { return nil }
        return value as! AXUIElement
    }

    private static func focusedTextValue() -> String? {
        guard let focused = focusedElement() else { return nil }
        var valueRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            focused,
            kAXValueAttribute as CFString,
            &valueRef
        )
        guard status == .success, let value = valueRef else { return nil }
        return value as? String
    }

    private static func insertWithAccessibility(_ text: String) -> Bool {
        guard let focused = focusedElement() else { return false }

        var selectedText: CFTypeRef?
        if AXUIElementCopyAttributeValue(
            focused,
            kAXSelectedTextAttribute as CFString,
            &selectedText
        ) == .success {
            if AXUIElementSetAttributeValue(
                focused,
                kAXSelectedTextAttribute as CFString,
                text as CFTypeRef
            ) == .success {
                return true
            }
        }

        var valueRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(
            focused,
            kAXValueAttribute as CFString,
            &valueRef
        ) == .success, let current = valueRef as? String {
            let newValue = current + text
            if AXUIElementSetAttributeValue(
                focused,
                kAXValueAttribute as CFString,
                newValue as CFTypeRef
            ) == .success {
                return true
            }
        }

        return false
    }
}

// MARK: - 悬浮球

final class FloatingBall: NSPanel {
    var onTogglePause: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onQuit: (() -> Void)?

    private let ballView = BallView(frame: NSRect(x: 0, y: 0, width: 64, height: 64))
    private let captionPanel = NSPanel(contentRect: NSRect(x: -10000, y: -10000, width: 320, height: 44),
                                        styleMask: [.borderless, .nonactivatingPanel],
                                        backing: .buffered, defer: false)
    private let captionLabel = NSTextField(labelWithString: "")
    private var resetTimer: Timer?
    private let ballSize: CGFloat = 64
    private let captionHeight: CGFloat = 42
    private let captionMaxWidth: CGFloat = 360

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: ballSize, height: ballSize),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)

        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        hasShadow = true
        ignoresMouseEvents = false

        contentView = ballView
        ballView.onClick = { [weak self] in self?.onTogglePause?() }
        ballView.onMenu = { [weak self] in self?.showMenu() }
        restorePosition()

        orderFrontRegardless()
        alphaValue = 1.0
        display()
        setupCaptionPanel()

        NotificationCenter.default.addObserver(self,
                                               selector: #selector(windowDidMove),
                                               name: NSWindow.didMoveNotification,
                                               object: self)
        setAccessibilityRole(.button)
        setAccessibilityLabel("语音输入悬浮球")
    }

    // MARK: 状态显示

    func showWake() {
        resetTimer?.invalidate()
        resetTimer = nil
        ballView.setState(symbol: "mic.fill", color: .systemGray, pulsing: false)
        ballView.statusText = "待命：说话即输入；说「\(AppSettings.shared.primaryExitCommand)」暂停"
        hideCaption()
    }

    func showLaunched() {
        resetTimer?.invalidate()
        resetTimer = nil
        ballView.setState(symbol: "checkmark", color: .systemGreen, pulsing: false)
        ballView.statusText = "TransInput 已启动"
        showCaption("TransInput 已启动")

        resetTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { [weak self] _ in
            self?.showWake()
        }
    }

    func showRawHeard(text: String) {
        ballView.setState(symbol: "waveform", color: .systemGray, pulsing: false)
        ballView.statusText = "听到: \(text)"
        showCaption(text)
    }

    func showListening(text: String) {
        resetTimer?.invalidate()
        resetTimer = nil
        ballView.setState(symbol: "waveform", color: .systemRed, pulsing: true)
        ballView.statusText = text.isEmpty ? "正在听..." : text
        showCaption(text.isEmpty ? "正在听..." : text)
    }

    func showSent(text: String, target: String) {
        ballView.setState(symbol: "checkmark", color: .systemGreen, pulsing: false)
        ballView.statusText = "已发送到 \(target): \(text)"
        showCaption("已发送: \(text)")

        resetTimer?.invalidate()
        resetTimer = Timer.scheduledTimer(withTimeInterval: 1.6, repeats: false) { [weak self] _ in
            self?.showWake()
        }
    }

    func showPaused() {
        resetTimer?.invalidate()
        resetTimer = nil
        ballView.setState(symbol: "pause.fill", color: .systemGray, pulsing: false)
        ballView.statusText = "已暂停，点悬浮球继续"
        hideCaption()
    }

    func showError(_ message: String) {
        resetTimer?.invalidate()
        resetTimer = nil
        ballView.setState(symbol: "exclamationmark.triangle.fill", color: .systemOrange, pulsing: false)
        ballView.statusText = message
        showCaption(message)
    }

    func showAudioLevel(_ level: Float) {
        let alpha = max(0.35, min(1.0, Double(level) * 24.0))
        ballView.setAudioAlpha(alpha)
    }

    func showMessage(_ message: String, color: NSColor) {
        resetTimer?.invalidate()
        resetTimer = nil
        ballView.setState(symbol: "info.circle.fill", color: color, pulsing: false)
        ballView.statusText = message
        showCaption(message)
    }

    // MARK: 屏幕代理状态(v2.0)

    func showAgentThinking() {
        resetTimer?.invalidate()
        resetTimer = nil
        ballView.setState(symbol: "brain", color: .systemPurple, pulsing: true)
        ballView.statusText = "思考中: 正在规划命令…"
        showCaption("思考中…")
    }

    func showAgentExecuting(command: String) {
        resetTimer?.invalidate()
        resetTimer = nil
        ballView.setState(symbol: "hand.tap", color: .systemBlue, pulsing: true)
        ballView.statusText = "执行: \(command)"
        showCaption("执行: \(command)")
    }

    func showAgentConfirming(action: String) {
        resetTimer?.invalidate()
        resetTimer = nil
        ballView.setState(symbol: "questionmark.circle.fill", color: .systemOrange, pulsing: true)
        ballView.statusText = "等待确认: \(action)"
        showCaption("请确认: \(action)")
    }

    func showAgentDone(summary: String) {
        resetTimer?.invalidate()
        resetTimer = nil
        ballView.setState(symbol: "checkmark.circle.fill", color: .systemGreen, pulsing: false)
        ballView.statusText = summary
        showCaption(summary)

        resetTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
            self?.showWake()
        }
    }

    func showAgentError(reason: String) {
        resetTimer?.invalidate()
        resetTimer = nil
        ballView.setState(symbol: "exclamationmark.triangle.fill", color: .systemRed, pulsing: false)
        ballView.statusText = "代理失败: \(reason)"
        showCaption("失败: \(reason)")

        resetTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { [weak self] _ in
            self?.showWake()
        }
    }

    func showTimeout() {
        showWake()
    }

    func updateControls(isPaused: Bool) {
        if isPaused {
            showPaused()
        } else {
            showWake()
        }
    }

    // MARK: 交互

    private func showMenu() {
        let menu = NSMenu()

        let status = NSMenuItem(title: "语音输入", action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(NSMenuItem.separator())

        let pause = NSMenuItem(title: "暂停 / 继续", action: #selector(togglePauseAction), keyEquivalent: "")
        pause.target = self
        menu.addItem(pause)

        let settings = NSMenuItem(title: "设置...", action: #selector(settingsAction), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        menu.addItem(NSMenuItem.separator())
        let quit = NSMenuItem(title: "退出", action: #selector(quitAction), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: ballSize), in: ballView)
    }

    @objc private func togglePauseAction() { onTogglePause?() }
    @objc private func settingsAction() { onOpenSettings?() }
    @objc private func quitAction() { onQuit?() }

    private func restorePosition() {
        if let pos = UserDefaults.standard.string(forKey: "VoiceBallPosition") {
            let parts = pos.split(separator: ",")
            if parts.count == 2, let x = Double(parts[0]), let y = Double(parts[1]) {
                setFrameOrigin(NSPoint(x: x, y: y))
                return
            }
        }

        if let screen = NSScreen.main {
            let visible = screen.visibleFrame
            let x = visible.maxX - ballSize - 28
            let y = visible.maxY - 120
            setFrameOrigin(NSPoint(x: x, y: y))
        }
    }

    // MARK: 文字气泡

    private func setupCaptionPanel() {
        captionPanel.isFloatingPanel = true
        captionPanel.level = .floating
        captionPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        captionPanel.isOpaque = false
        captionPanel.backgroundColor = .clear
        captionPanel.hasShadow = true
        captionPanel.hidesOnDeactivate = false

        let visual = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 320, height: captionHeight))
        visual.material = .hudWindow
        visual.blendingMode = .behindWindow
        visual.state = .active
        visual.appearance = NSAppearance(named: .vibrantDark)
        visual.wantsLayer = true
        visual.layer?.cornerRadius = captionHeight / 2
        visual.layer?.masksToBounds = true
        visual.layer?.backgroundColor = NSColor(calibratedWhite: 0.10, alpha: 0.72).cgColor
        visual.layer?.borderWidth = 1
        visual.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        visual.autoresizingMask = [.width, .height]

        captionLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        captionLabel.textColor = .white
        captionLabel.lineBreakMode = .byTruncatingTail
        captionLabel.maximumNumberOfLines = 1
        captionLabel.cell?.wraps = false
        captionLabel.translatesAutoresizingMaskIntoConstraints = false
        visual.addSubview(captionLabel)
        captionPanel.contentView = visual

        NSLayoutConstraint.activate([
            captionLabel.leadingAnchor.constraint(equalTo: visual.leadingAnchor, constant: 14),
            captionLabel.trailingAnchor.constraint(equalTo: visual.trailingAnchor, constant: -14),
            captionLabel.centerYAnchor.constraint(equalTo: visual.centerYAnchor),
        ])
    }

    private func showCaption(_ text: String) {
        captionLabel.stringValue = text
        updateCaptionFrame()
        captionPanel.orderFrontRegardless()
    }

    private func hideCaption() {
        captionPanel.orderOut(nil)
    }

    private func updateCaptionFrame() {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium)
        ]
        let textSize = (captionLabel.stringValue as NSString).size(withAttributes: attributes)
        let width = min(max(104, ceil(textSize.width) + 36), captionMaxWidth)
        let visible = screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? frame

        var x = frame.minX - width - 10
        if x < visible.minX {
            x = frame.maxX + 10
        }
        if x + width > visible.maxX {
            x = max(visible.minX, frame.minX - width - 10)
        }

        let y = frame.midY - captionHeight / 2
        captionPanel.setFrame(NSRect(x: x, y: y, width: width, height: captionHeight), display: true)
    }

    @objc private func windowDidMove() {
        let origin = frame.origin
        UserDefaults.standard.set("\(origin.x),\(origin.y)", forKey: "VoiceBallPosition")
        if captionPanel.isVisible {
            updateCaptionFrame()
        }
    }
}

private final class BallView: NSView {
    var onClick: (() -> Void)?
    var onMenu: (() -> Void)?

    var statusText: String {
        get { toolTip ?? "" }
        set {
            toolTip = newValue
            setAccessibilityLabel(newValue)
        }
    }

    private let backgroundView = NSVisualEffectView()
    private let overlayView = NSView()
    private let highlightLayer = CAGradientLayer()
    private let statusLayer = CAShapeLayer()
    private let pulseLayer = CAShapeLayer()
    private let waveView = RainbowWaveView(frame: NSRect(x: 0, y: 0, width: 58, height: 58))
    private var hoverTrackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        wantsLayer = true
        setupBackground()
        setupOverlay()

        setState(symbol: "mic.fill", color: .systemGray, pulsing: false)
        statusText = "待命：说话即输入"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupBackground() {
        backgroundView.material = .hudWindow
        backgroundView.blendingMode = .behindWindow
        backgroundView.state = .active
        backgroundView.appearance = NSAppearance(named: .vibrantDark)
        backgroundView.translatesAutoresizingMaskIntoConstraints = false
        backgroundView.wantsLayer = true
        backgroundView.layer?.cornerRadius = min(bounds.width, bounds.height) / 2
        backgroundView.layer?.masksToBounds = true
        backgroundView.layer?.borderWidth = 1
        backgroundView.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        addSubview(backgroundView)

        NSLayoutConstraint.activate([
            backgroundView.leadingAnchor.constraint(equalTo: leadingAnchor),
            backgroundView.trailingAnchor.constraint(equalTo: trailingAnchor),
            backgroundView.topAnchor.constraint(equalTo: topAnchor),
            backgroundView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    private func setupOverlay() {
        overlayView.translatesAutoresizingMaskIntoConstraints = false
        overlayView.wantsLayer = true
        addSubview(overlayView)

        NSLayoutConstraint.activate([
            overlayView.leadingAnchor.constraint(equalTo: leadingAnchor),
            overlayView.trailingAnchor.constraint(equalTo: trailingAnchor),
            overlayView.topAnchor.constraint(equalTo: topAnchor),
            overlayView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        highlightLayer.colors = [
            NSColor.white.withAlphaComponent(0.00).cgColor,
            NSColor.white.withAlphaComponent(0.22).cgColor
        ]
        highlightLayer.locations = [0.0, 1.0]
        highlightLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        highlightLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        highlightLayer.cornerRadius = min(bounds.width, bounds.height) / 2
        highlightLayer.masksToBounds = true
        overlayView.layer?.insertSublayer(highlightLayer, at: 0)

        statusLayer.fillColor = NSColor.clear.cgColor
        statusLayer.lineWidth = 2.5
        statusLayer.strokeColor = NSColor.systemGray.cgColor
        overlayView.layer?.addSublayer(statusLayer)

        pulseLayer.fillColor = NSColor.clear.cgColor
        pulseLayer.lineWidth = 2.0
        pulseLayer.opacity = 0
        pulseLayer.strokeColor = NSColor.systemRed.withAlphaComponent(0.75).cgColor
        overlayView.layer?.addSublayer(pulseLayer)

        waveView.translatesAutoresizingMaskIntoConstraints = false
        waveView.setAccessibilityLabel("语音输入状态")
        overlayView.addSubview(waveView)

        NSLayoutConstraint.activate([
            waveView.centerXAnchor.constraint(equalTo: overlayView.centerXAnchor),
            waveView.centerYAnchor.constraint(equalTo: overlayView.centerYAnchor),
            waveView.widthAnchor.constraint(equalToConstant: 58),
            waveView.heightAnchor.constraint(equalToConstant: 58),
        ])
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        let radius = min(bounds.width, bounds.height) / 2

        backgroundView.layer?.cornerRadius = radius
        overlayView.layer?.cornerRadius = radius
        highlightLayer.frame = NSRect(x: 4, y: 4,
                                      width: bounds.width - 8,
                                      height: bounds.height - 8)
        highlightLayer.cornerRadius = radius - 4

        statusLayer.frame = bounds
        statusLayer.path = circlePath(inset: 3)
        pulseLayer.frame = bounds
        pulseLayer.path = circlePath(inset: 1.5)
    }

    private func circlePath(inset: CGFloat) -> CGPath {
        CGPath(ellipseIn: bounds.insetBy(dx: inset, dy: inset), transform: nil)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = hoverTrackingArea {
            removeTrackingArea(area)
        }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeAlways],
                                  owner: self,
                                  userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseDown(with event: NSEvent) {
        guard event.type == .leftMouseDown, let window = window else {
            super.mouseDown(with: event)
            return
        }

        // 服务器端拖动：窗口服务器直接搬窗口，完全跟手、丝滑。
        // （旧实现用窗口相对坐标 locationInWindow 算位移，窗口一动坐标系跟着动，
        //   窗口会半速漂移/卡住不跟手。）
        // 原地没动 = 单击 → 触发暂停/继续
        let originBefore = window.frame.origin
        window.performDrag(with: event)
        if window.frame.origin.x == originBefore.x, window.frame.origin.y == originBefore.y {
            onClick?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onMenu?()
    }

    override func mouseEntered(with event: NSEvent) {
        alphaValue = 1.0
    }

    override func mouseExited(with event: NSEvent) {
        alphaValue = 0.88
    }

    func setState(symbol: String, color: NSColor, pulsing: Bool) {
        statusLayer.strokeColor = color.cgColor
        pulseLayer.strokeColor = color.withAlphaComponent(0.75).cgColor
        backgroundView.layer?.borderColor = color.withAlphaComponent(0.35).cgColor
        waveView.setActive(pulsing)
        pulsing ? startPulse() : stopPulse()
        animateCenterChange()
    }

    func setAudioAlpha(_ alpha: CGFloat) {
        let clamped = max(0.55, min(1.0, alpha))
        statusLayer.opacity = Float(clamped)
        waveView.setLevel(clamped)
        if pulseLayer.animation(forKey: "pulse-scale") != nil {
            pulseLayer.opacity = Float(max(0.45, clamped * 0.75))
        }
    }

    private func animateCenterChange() {
        let animation = CABasicAnimation(keyPath: "transform.scale")
        animation.fromValue = 0.86
        animation.toValue = 1.0
        animation.duration = 0.22
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        waveView.layer?.add(animation, forKey: "center-pop")
    }

    private func startPulse() {
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.97
        scale.toValue = 1.05
        scale.duration = 0.95
        scale.autoreverses = true
        scale.repeatCount = .infinity
        scale.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        pulseLayer.add(scale, forKey: "pulse-scale")

        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 0.75
        opacity.toValue = 0.25
        opacity.duration = 0.95
        opacity.autoreverses = true
        opacity.repeatCount = .infinity
        opacity.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        pulseLayer.add(opacity, forKey: "pulse-opacity")
        pulseLayer.opacity = 0.65
    }

    private func stopPulse() {
        pulseLayer.removeAnimation(forKey: "pulse-scale")
        pulseLayer.removeAnimation(forKey: "pulse-opacity")
        pulseLayer.opacity = 0
    }
}

private final class RainbowWaveView: NSView {
    // 逐帧绘制状态（方案 B：display link 驱动，CoreGraphics 直绘）
    private var phase: CGFloat = 0
    private var surgeDisplay: CGFloat = 0
    private var rawLevel: CGFloat = 0.55
    private var isActive = false
    private var lastTime: CFTimeInterval = 0
    private var displayLink: CVDisplayLink?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerRadius = min(bounds.width, bounds.height) / 2

        setupDisplayLink()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let displayLink {
            CVDisplayLinkStop(displayLink)
        }
    }

    // MARK: display link（回调不在主线程，只派发重绘标记）

    private func setupDisplayLink() {
        var link: CVDisplayLink?
        CVDisplayLinkCreateWithActiveCGDisplays(&link)
        guard let link else { return }
        displayLink = link

        CVDisplayLinkSetOutputCallback(link, { _, _, _, _, _, userInfo -> CVReturn in
            guard let userInfo else { return kCVReturnSuccess }
            let view = Unmanaged<RainbowWaveView>.fromOpaque(userInfo).takeUnretainedValue()
            DispatchQueue.main.async { view.requestWaveFrame() }
            return kCVReturnSuccess
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let displayLink else { return }
        if window != nil {
            CVDisplayLinkStart(displayLink)
        } else {
            CVDisplayLinkStop(displayLink)
        }
    }

    /// display link 回调的节流入口（仅主线程调用）：
    /// 浪的起伏很慢，30fps 视觉无差别，CPU 减半（ProMotion 下避免 120Hz 重绘）
    private var lastFrameRequest: CFTimeInterval = 0

    @objc private func requestWaveFrame() {
        let now = CACurrentMediaTime()
        guard now - lastFrameRequest >= 1.0 / 30.0 else { return }
        lastFrameRequest = now
        needsDisplay = true
    }

    // MARK: 状态接口（签名与 BallView 现有调用保持一致）

    func setActive(_ active: Bool) {
        isActive = active
        if !active {
            rawLevel = 0.55   // 暂停/待命时音量事件已停,回落到待命水位,由平滑缓慢降落
        }
    }

    func setLevel(_ level: CGFloat) {
        rawLevel = level
    }

    /// 离线渲染诊断用（--wave-render）
    var debugState: String {
        "phase=\(String(format: "%.2f", phase)) rawLevel=\(rawLevel) surge=\(String(format: "%.2f", surgeDisplay)) active=\(isActive)"
    }

    /// 供 WaveSelfTest 定向取证：固定相位与涌高渲染一帧，
    /// 扫描位图中心列，返回前层水线高度（自球底算起，0~1）。
    /// 用于捕获"渲染映射把浪画反"这类纯数学测试测不到的回归。
    func debugWaterline(phase fixedPhase: CGFloat, surge: CGFloat) -> CGFloat {
        phase = fixedPhase
        surgeDisplay = surge
        lastTime = 0
        let pixels = 232
        guard let cg = CGContext(data: nil, width: pixels, height: pixels,
                                 bitsPerComponent: 8, bytesPerRow: 0,
                                 space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return -1 }
        cg.scaleBy(x: 4, y: 4)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)
        draw(NSRect(x: 0, y: 0, width: 58, height: 58))
        NSGraphicsContext.current = nil
        NSGraphicsContext.restoreGraphicsState()
        guard let image = cg.makeImage() else { return -1 }

        let rep = NSBitmapImageRep(cgImage: image)
        let night = (r: 23.0, g: 76.0, b: 120.0)   // 背景底部色 (0.09,0.30,0.47)
        // 扫描列取 x=0.78:避开中心列的玻璃高光(其渐隐边缘会被误判为水线)
        let x = Int(Double(pixels) * 0.78)
        // rep 的 y=0 在顶部:自底部向上扫,找第一个"夜空色"像素 = 水线
        for yImg in stride(from: pixels - 1, through: 0, by: -1) {
            guard let c = rep.colorAt(x: x, y: yImg) else { continue }
            if abs(c.redComponent * 255 - night.r) < 30
                && abs(c.greenComponent * 255 - night.g) < 30
                && abs(c.blueComponent * 255 - night.b) < 30 {
                return CGFloat(pixels - yImg) / CGFloat(pixels)
            }
        }
        return 0.9   // 没找到夜空(浪漫过中线)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = min(bounds.width, bounds.height) / 2
    }

    // MARK: 逐帧绘制

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        let now = CACurrentMediaTime()
        let dt: CFTimeInterval = lastTime == 0 ? 0 : min(0.05, now - lastTime)
        lastTime = now
        phase += CGFloat(dt) * WaveMath.waveSpeed(active: isActive)
        let targetSurge = WaveMath.surgeFactor(level: rawLevel)
        surgeDisplay += (targetSurge - surgeDisplay) * min(1, CGFloat(dt) * 6)

        let width = bounds.width
        let height = bounds.height
        guard width > 1, height > 1 else { return }

        // 水晶球体：圆形裁剪，浪只留在球内
        context.saveGState()
        context.addEllipse(in: bounds.insetBy(dx: 0.5, dy: 0.5))
        context.clip()

        drawNightBackground(context, width: width, height: height)

        // 三层浪，后→前；后层相位错开、稍弱，纵深感
        let backSamples = waveSamples(phaseShift: -1.7, surgeScale: 0.8)
        drawWaveLayer(context, samples: backSamples, alpha: 0.45, hueShiftDegrees: 60)
        let midSamples = waveSamples(phaseShift: -0.9, surgeScale: 0.9)
        drawWaveLayer(context, samples: midSamples, alpha: 0.70, hueShiftDegrees: 30)
        let frontSamples = waveSamples(phaseShift: 0, surgeScale: 1.0)
        drawWaveLayer(context, samples: frontSamples, alpha: 1.00, hueShiftDegrees: 0)

        drawCurlAndFoam(context, samples: frontSamples)

        drawGlassHighlight(context, width: width, height: height)
        drawTransparentEdge(context, width: width, height: height)
        drawRim(context)

        context.restoreGState()
    }

    /// 归一化浪面 → 球内采样点（CG 坐标原点在左下、y 上行：y_norm 直接乘高即高度）
    private func waveSamples(phaseShift: CGFloat, surgeScale: CGFloat) -> [CGPoint] {
        let surge = surgeDisplay * surgeScale
        return (0...35).map { index in
            let x = CGFloat(index) / 35
            let y = WaveMath.surfaceY(phase: phase + phaseShift, x: x, surge: surge)
            return CGPoint(x: bounds.width * x, y: bounds.height * y)
        }
    }

    /// 球内背景：海雾蓝青（顶部暮色蓝 → 底部海洋青，衬托彩虹浪）
    private func drawNightBackground(_ context: CGContext, width: CGFloat, height: CGFloat) {
        let top = NSColor(srgbRed: 0.05, green: 0.16, blue: 0.32, alpha: 1)
        let bottom = NSColor(srgbRed: 0.09, green: 0.30, blue: 0.47, alpha: 1)
        drawLinearGradient(context, colors: [top.cgColor, bottom.cgColor],
                           start: CGPoint(x: 0, y: height), end: CGPoint(x: 0, y: 0))
    }

    private func drawWaveLayer(_ context: CGContext, samples: [CGPoint], alpha: CGFloat, hueShiftDegrees: CGFloat) {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: samples[0].x, y: 0))
        for point in samples {
            path.addLine(to: point)
        }
        path.addLine(to: CGPoint(x: samples[samples.count - 1].x, y: 0))
        path.closeSubpath()

        context.saveGState()
        context.addPath(path)
        context.clip()
        fillWithRainbow(context, hueShiftDegrees: hueShiftDegrees, alpha: alpha)
        context.restoreGState()
    }

    /// 前层浪尖：翻卷卷钩 + 泡沫点（说话时伸得更开）
    private func drawCurlAndFoam(_ context: CGContext, samples: [CGPoint]) {
        guard let crest = samples.max(by: { $0.y < $1.y }) else { return }
        let reach = 9 * surgeDisplay + 3
        let lift = 5 * surgeDisplay + 2

        let curl = CGMutablePath()
        curl.move(to: crest)
        curl.addQuadCurve(to: CGPoint(x: crest.x + reach, y: crest.y - 2),
                          control: CGPoint(x: crest.x + 4, y: crest.y + lift))

        context.saveGState()
        context.addPath(curl)
        context.setLineCap(.round)
        context.setLineWidth(2)
        context.replacePathWithStrokedPath()
        context.clip()
        fillWithRainbow(context, hueShiftDegrees: 0, alpha: 0.9)
        context.restoreGState()

        let foamAlpha = 0.5 + 0.4 * surgeDisplay
        let foamColor = NSColor.white.withAlphaComponent(foamAlpha).cgColor
        context.setFillColor(foamColor)
        for index in 0..<5 {
            let t = CGFloat(index) / 4
            let fx = crest.x + t * reach * 0.9
            let fy = crest.y + sin(t * .pi) * lift * 0.8 + 1
            let radius = 0.8 + CGFloat(index % 3) * 0.25 + 0.4 * surgeDisplay
            context.fillEllipse(in: CGRect(x: fx - radius, y: fy - radius,
                                           width: radius * 2, height: radius * 2))
        }
    }

    /// 玻璃质感高光：左上主反光 + 右下微反光（水晶球的镜面特征）
    private func drawGlassHighlight(_ context: CGContext, width: CGFloat, height: CGFloat) {
        func glow(center: CGPoint, radius: CGFloat, peak: CGFloat) {
            let colors = [NSColor.white.withAlphaComponent(peak).cgColor,
                          NSColor.white.withAlphaComponent(0.0).cgColor]
            guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                            colors: colors as CFArray, locations: [0, 1]) else { return }
            context.drawRadialGradient(gradient,
                                       startCenter: center, startRadius: 0,
                                       endCenter: center, endRadius: radius,
                                       options: [])
        }
        glow(center: CGPoint(x: width * 0.32, y: height * 0.74), radius: width * 0.42, peak: 0.42)
        glow(center: CGPoint(x: width * 0.72, y: height * 0.22), radius: width * 0.16, peak: 0.16)
    }

    /// 水晶球边缘：最外圈溶进背景的蓝青玻璃色（着色玻璃），
    /// 不再擦成透明——透出球后深色毛玻璃会显黑。画在折射环与球缘描边之前。
    private func drawTransparentEdge(_ context: CGContext, width: CGFloat, height: CGFloat) {
        let edgeTint = NSColor(srgbRed: 0.09, green: 0.30, blue: 0.47, alpha: 1).cgColor
        let colors = [NSColor.clear.cgColor, edgeTint]
        guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                        colors: colors as CFArray, locations: [0.88, 1.0]) else { return }
        let center = CGPoint(x: width / 2, y: height / 2)
        context.saveGState()
        context.drawRadialGradient(gradient,
                                   startCenter: center, startRadius: 0,
                                   endCenter: center, endRadius: width / 2,
                                   options: [])
        context.restoreGState()
    }

    /// 水晶球边缘：内侧折射亮环 + 清晰玻璃边界
    private func drawRim(_ context: CGContext) {
        // 内折射环：光在玻璃内弯折形成的亮圈
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.20).cgColor)
        context.setLineWidth(1.5)
        context.strokeEllipse(in: bounds.insetBy(dx: 3.5, dy: 3.5))
        // 玻璃边界
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.55).cgColor)
        context.setLineWidth(1.5)
        context.strokeEllipse(in: bounds.insetBy(dx: 0.75, dy: 0.75))
    }

    // MARK: 渐变工具

    private func fillWithRainbow(_ context: CGContext, hueShiftDegrees: CGFloat, alpha: CGFloat) {
        let base = WaveMath.hueOffset(phase: phase) + hueShiftDegrees
        let colors = (0...5).map { step -> NSColor in
            var hue = (base + CGFloat(step) * 60).truncatingRemainder(dividingBy: 360) / 360
            if hue < 0 { hue += 1 }
            return NSColor(hue: hue, saturation: 0.85, brightness: 1.0, alpha: alpha)
        }.map { $0.cgColor }
        drawLinearGradient(context, colors: colors,
                           start: .zero, end: CGPoint(x: bounds.width, y: bounds.height * 0.9))
    }

    private func drawLinearGradient(_ context: CGContext, colors: [CGColor], start: CGPoint, end: CGPoint) {
        let locations = (0..<colors.count).map { CGFloat($0) / CGFloat(max(1, colors.count - 1)) }
        guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                        colors: colors as CFArray,
                                        locations: locations) else { return }
        context.drawLinearGradient(gradient, start: start, end: end, options: [])
    }
}

// MARK: - 设置窗口

final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    var onSaved: (() -> Void)?

    private let exitField = NSTextField()
    private let autoSendCheck = NSButton(checkboxWithTitle: "说完自动发送（按回车）", target: nil, action: nil)
    private let silenceSlider = NSSlider(value: 1.5, minValue: 0.5, maxValue: 3.0, target: nil, action: nil)
    private let silenceLabel = NSTextField(labelWithString: "1.5 秒")
    private let micLabel = NSTextField(labelWithString: "当前麦克风: ")
    private var saveButton: NSButton!

    convenience init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 262),
                               styleMask: [.titled, .closable],
                               backing: .buffered, defer: false)
        window.title = "语音输入设置"
        window.isReleasedWhenClosed = false
        self.init(window: window)
        window.delegate = self
        setupUI()
        loadSettings()
    }

    private func setupUI() {
        guard let contentView = window?.contentView else { return }

        micLabel.font = .systemFont(ofSize: 12)
        micLabel.textColor = .secondaryLabelColor

        let exitTitle = NSTextField(labelWithString: "退出指令")
        exitTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        let exitHint = NSTextField(labelWithString: "多个别名用逗号分隔，应对同音字")
        exitHint.font = .systemFont(ofSize: 11)
        exitHint.textColor = .secondaryLabelColor

        exitField.placeholderString = "退出语音,退出语言,关闭语音"
        exitField.font = .systemFont(ofSize: 13)

        autoSendCheck.setButtonType(.switch)

        let silenceTitle = NSTextField(labelWithString: "静音判定")
        silenceTitle.font = .systemFont(ofSize: 13, weight: .semibold)

        silenceSlider.target = self
        silenceSlider.action = #selector(sliderChanged)

        silenceLabel.font = .systemFont(ofSize: 12)
        silenceLabel.textColor = .secondaryLabelColor

        saveButton = NSButton(title: "保存", target: self, action: #selector(save))
        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"

        [micLabel, exitTitle, exitHint, exitField, autoSendCheck, silenceTitle, silenceSlider, silenceLabel, saveButton].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview($0)
        }

        NSLayoutConstraint.activate([
            micLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 18),
            micLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),

            exitTitle.topAnchor.constraint(equalTo: micLabel.bottomAnchor, constant: 14),
            exitTitle.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),

            exitField.centerYAnchor.constraint(equalTo: exitTitle.centerYAnchor),
            exitField.leadingAnchor.constraint(equalTo: exitTitle.trailingAnchor, constant: 12),
            exitField.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),

            exitHint.topAnchor.constraint(equalTo: exitField.bottomAnchor, constant: 6),
            exitHint.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),

            autoSendCheck.topAnchor.constraint(equalTo: exitHint.bottomAnchor, constant: 16),
            autoSendCheck.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),

            silenceTitle.topAnchor.constraint(equalTo: autoSendCheck.bottomAnchor, constant: 20),
            silenceTitle.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            silenceTitle.centerYAnchor.constraint(equalTo: silenceSlider.centerYAnchor),

            silenceSlider.leadingAnchor.constraint(equalTo: silenceTitle.trailingAnchor, constant: 12),
            silenceSlider.widthAnchor.constraint(equalToConstant: 180),

            silenceLabel.leadingAnchor.constraint(equalTo: silenceSlider.trailingAnchor, constant: 8),
            silenceLabel.centerYAnchor.constraint(equalTo: silenceSlider.centerYAnchor),

            saveButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -20),
            saveButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
        ])
    }

    private func loadSettings() {
        let s = AppSettings.shared
        micLabel.stringValue = "当前麦克风: \(VoiceAssistant.currentMicName())"
        exitField.stringValue = s.exitCommand
        autoSendCheck.state = s.autoSend ? .on : .off
        silenceSlider.doubleValue = s.silenceTimeout
        updateSilenceLabel()
    }

    @objc private func sliderChanged() {
        updateSilenceLabel()
    }

    private func updateSilenceLabel() {
        silenceLabel.stringValue = String(format: "%.1f 秒", silenceSlider.doubleValue)
    }

    @objc private func save() {
        let s = AppSettings.shared
        s.exitCommand = exitField.stringValue
        s.autoSend = (autoSendCheck.state == .on)
        s.silenceTimeout = silenceSlider.doubleValue
        onSaved?()
        window?.orderOut(nil)
    }

    func show() {
        loadSettings()
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

// MARK: - 主控制器

final class VoiceController: NSObject, NSMenuDelegate {
    private let assistant = VoiceAssistant()
    private let bar = FloatingBall()
    private let settingsWindow = SettingsWindowController()

    private var statusItem: NSStatusItem?
    private var permissionPollTimer: Timer?
    private var isPaused = false

    func start() {
        print("[TransInput] controller start")
        DebugLog.reset()
        DebugLog.log("应用启动，辅助功能权限=\(AXIsProcessTrusted())")
        bar.onTogglePause = { [weak self] in self?.togglePause() }
        bar.onOpenSettings = { [weak self] in self?.settingsWindow.show() }
        bar.onQuit = { [weak self] in self?.quit() }

        assistant.onWakeDetected = { [weak self] in
            self?.bar.showListening(text: "")
        }
        assistant.onMessageUpdate = { [weak self] message in
            self?.bar.showListening(text: message)
        }
        assistant.onMessageReady = { [weak self] message in
            self?.handleFinal(message)
        }
        assistant.onRawTranscript = { [weak self] text in
            guard let self = self, self.assistant.mode == .listening, !text.isEmpty else { return }
            self.bar.showRawHeard(text: text)
        }
        assistant.onAudioLevel = { [weak self] level in
            self?.bar.showAudioLevel(level)
        }
        assistant.onTimeout = { [weak self] in
            self?.bar.showTimeout()
        }
        assistant.onError = { [weak self] message in
            self?.bar.showError(message)
        }
        assistant.onExitCommand = { [weak self] in
            self?.pauseByVoice()
        }
        assistant.onReset = { [weak self] in
            self?.bar.showWake()
        }

        bar.showLaunched()

        settingsWindow.onSaved = { [weak self] in
            self?.bar.showWake()
        }

        setupStatusBar()
        startPermissionFlow()
    }

    func shutdown() {
        assistant.stop()
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
    }

    // MARK: 权限流程

    private func startPermissionFlow() {
        print("[TransInput] permission flow, AX trusted: \(AXIsProcessTrusted())")
        if AXIsProcessTrusted() {
            requestSpeechPermissions()
        } else {
            bar.showMessage("需要辅助功能权限，请在系统设置中开启", color: .systemOrange)
            let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)

            permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                if AXIsProcessTrusted() {
                    self?.permissionPollTimer?.invalidate()
                    self?.permissionPollTimer = nil
                    self?.requestSpeechPermissions()
                }
            }
        }
    }

    private func requestSpeechPermissions() {
        print("[TransInput] requesting speech permissions")
        bar.showMessage("正在请求语音和麦克风权限...", color: .systemBlue)
        assistant.requestPermissions { [weak self] granted in
            if granted {
                self?.assistant.start()
                self?.bar.showWake()
            }
        }
    }

    // MARK: 消息处理

    private func handleFinal(_ message: String) {
        // 意图分路:做事 → 屏幕代理;打字 → 听写(规则版兜底,v2.1 换决策小模型)
        if IntentRouterFactory.make().route(message) == .agent {
            runAgent(task: message)
            return
        }
        let target = TextSender.currentTarget()
        DebugLog.log("准备发送: \"\(message)\"，目标=\(target.display)，bundleId=\(target.bundleIdentifier ?? "未知")")

        if target.isSelf {
            bar.showError("请先点击要输入的聊天框，再说话")
            DebugLog.log("取消发送：焦点仍在 TransInput 自己")
            return
        }

        bar.showMessage("发送到 \(target.display)...", color: .systemBlue)
        let autoSend = AppSettings.shared.autoSend
        let sent = TextSender.send(message, autoReturn: autoSend, targetPID: target.pid)
        if sent {
            bar.showSent(text: message, target: target.display)
            DebugLog.log("发送完成: \"\(message)\"，目标=\(target.display)，PID=\(target.pid)")
        } else {
            bar.showError("写入失败：\(target.display) 未接收文字")
            DebugLog.log("发送失败: \"\(message)\"，目标=\(target.display)，PID=\(target.pid)")
        }
    }

    // MARK: 屏幕代理(v2.0)

    private var agentSession: AgentSession?

    private func runAgent(task: String) {
        DebugLog.log("[Agent] 语音任务: \"\(task)\"")
        agentSession = AgentSession(bar: bar)
        agentSession?.run(task: task)
    }

    // MARK: 交互

    private func togglePause() {
        isPaused.toggle()
        if isPaused {
            assistant.pause()
            bar.showPaused()
        } else {
            assistant.resume()
            bar.showWake()
        }
        bar.updateControls(isPaused: isPaused)
    }

    private func pauseByVoice() {
        guard !isPaused else { return }
        isPaused = true
        assistant.pause()
        bar.showPaused()
        bar.updateControls(isPaused: true)
        DebugLog.log("语音退出：已暂停监听")
    }

    private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: 菜单栏

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "语音输入")
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem?.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        let status = NSMenuItem(title: "\(appVersion) · 辅助功能：\(AXIsProcessTrusted() ? "已开启" : "未开启")",
                                action: nil, keyEquivalent: "")
        menu.addItem(status)
        menu.addItem(NSMenuItem.separator())

        let permissionSettings = NSMenuItem(title: "打开辅助功能设置", action: #selector(menuPermissionSettingsAction), keyEquivalent: "")
        permissionSettings.target = self
        menu.addItem(permissionSettings)

        menu.addItem(NSMenuItem.separator())

        let pause = NSMenuItem(title: isPaused ? "继续监听" : "暂停监听",
                               action: #selector(menuPauseAction), keyEquivalent: "")
        pause.target = self
        menu.addItem(pause)

        let settings = NSMenuItem(title: "设置...", action: #selector(menuSettingsAction), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        menu.addItem(NSMenuItem.separator())
        let quitItem = NSMenuItem(title: "退出", action: #selector(menuQuitAction), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func menuPauseAction() { togglePause() }
    @objc private func menuSettingsAction() { settingsWindow.show() }
    @objc private func menuQuitAction() { quit() }

    @objc private func menuPermissionSettingsAction() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - 波浪数学（纯函数，供 RainbowWaveView 逐帧调用）

enum WaveMath {
    /// 音量电平 [0.55,1] 线性映射为涌高因子 [0,1]，区间外钳制
    static func surgeFactor(level: CGFloat) -> CGFloat {
        max(0, min(1, (level - 0.55) / 0.45))
    }

    /// 波浪相位推进速度（弧度/秒）：收音快，待命慢
    static func waveSpeed(active: Bool) -> CGFloat {
        active ? 1.5 : 0.5
    }

    /// 归一化浪面高度：0=球底 1=球顶；x∈[0,1]，phase 为累计相位（弧度）。
    /// 基线随 surge 抬高（说话涌高），两层正弦错频叠出起伏。
    static func surfaceY(phase: CGFloat, x: CGFloat, surge: CGFloat) -> CGFloat {
        let baseline = 0.44 + surge * 0.14
        let mainAmplitude = 0.12 + surge * 0.08
        let crossAmplitude = 0.06 + surge * 0.04
        let y = baseline
            + mainAmplitude * sin(phase + x * 2 * .pi * 1.5)
            + crossAmplitude * sin(phase * 1.7 + x * 2 * .pi * 3.1 + 1.3)
        return max(0.02, min(0.98, y))
    }

    /// 相位映射为 [0,360) 的色相偏移角度，保证绕回无缝
    static func hueOffset(phase: CGFloat) -> CGFloat {
        var normalized = phase.truncatingRemainder(dividingBy: 2 * .pi)
        if normalized < 0 { normalized += 2 * .pi }
        return normalized * 180 / .pi
    }
}

// MARK: - 波浪数学自测（--wave-selftest 运行；不用 assert，-O 会剥离）

enum WaveSelfTest {
    private static func fail(_ name: String) -> Never {
        FileHandle.standardError.write("FAIL: \(name)\n".data(using: .utf8)!)
        exit(1)
    }

    private static func expect(_ name: String, _ condition: Bool) {
        if !condition { fail(name) }
    }

    private static func approx(_ a: CGFloat, _ b: CGFloat, tol: CGFloat) -> Bool {
        abs(a - b) <= tol
    }

    static func runAll() {
        // surgeFactor：音量电平 [0.55,1] → 涌高因子 [0,1]
        expect("surgeFactor(0.4) 应钳为 0", WaveMath.surgeFactor(level: 0.4) == 0)
        expect("surgeFactor(0.55) 应为 0", WaveMath.surgeFactor(level: 0.55) == 0)
        expect("surgeFactor(1.0) 应为 1", approx(WaveMath.surgeFactor(level: 1.0), 1, tol: 1e-9))
        expect("surgeFactor(1.2) 应钳为 1", WaveMath.surgeFactor(level: 1.2) == 1)
        expect("surgeFactor(0.775) 应约 0.5", approx(WaveMath.surgeFactor(level: 0.775), 0.5, tol: 0.001))

        // waveSpeed：待命慢，收音快
        expect("waveSpeed(active) 应为 1.5", WaveMath.waveSpeed(active: true) == 1.5)
        expect("waveSpeed(idle) 应为 0.5", WaveMath.waveSpeed(active: false) == 0.5)

        // surfaceY 值域：任何采样都在球内
        for surge in [CGFloat(0), 0.5, 1] {
            for p in 0..<16 {
                let phase = CGFloat(p) / 16 * 2 * .pi
                for i in 0...10 {
                    let x = CGFloat(i) / 10
                    let y = WaveMath.surfaceY(phase: phase, x: x, surge: surge)
                    if !(y >= 0.02 && y <= 0.98) {
                        fail("surfaceY 越界 phase=\(phase) x=\(x) surge=\(surge) y=\(y)")
                    }
                }
            }
        }

        // surfaceY 周期性：公共周期 20π（裁定：1.7 倍频的非公度性）
        let yStart = WaveMath.surfaceY(phase: 0, x: 0.3, surge: 0.5)
        let yLooped = WaveMath.surfaceY(phase: 20 * .pi, x: 0.3, surge: 0.5)
        expect("surfaceY 应以 20π 为周期", approx(yStart, yLooped, tol: 1e-6))

        // surfaceY 随 surge 整体抬升（说话浪涌高）
        func averageSurface(surge: CGFloat) -> CGFloat {
            let samples = (0...20).map { CGFloat($0) / 20 }
            let total = samples
                .map { WaveMath.surfaceY(phase: 0.7, x: $0, surge: surge) }
                .reduce(0, +)
            return total / CGFloat(samples.count)
        }
        expect("surge=1 平均浪面应高于 surge=0", averageSurface(surge: 1) > averageSurface(surge: 0))

        // 浪占球约三分之二（用户要求）：待命浪尖 ≈2/3，满音量不贴顶
        func maxSurface(surge: CGFloat) -> CGFloat {
            var peak: CGFloat = 0
            for p in 0..<16 {
                for i in 0...10 {
                    let y = WaveMath.surfaceY(phase: CGFloat(p) / 16 * 2 * .pi,
                                              x: CGFloat(i) / 10, surge: surge)
                    peak = max(peak, y)
                }
            }
            return peak
        }
        let idleCrest = maxSurface(surge: 0)
        expect("待命浪尖应达约 2/3 球高", idleCrest >= 0.55 && idleCrest <= 0.70)
        expect("满音量浪尖不得贴顶", maxSurface(surge: 1) <= 0.92)

        // 渲染方向（像素级）：同相位下,满音量的水线必须比待命更高——
        // 防止"映射把浪画反"这类纯数学测试测不到的回归
        let view = RainbowWaveView(frame: NSRect(x: 0, y: 0, width: 58, height: 58))
        let idleLine = view.debugWaterline(phase: 0.75, surge: 0)
        let speakLine = view.debugWaterline(phase: 0.75, surge: 1)
        expect("渲染层:同相位下说话水线应更高 (idle=\(idleLine) speak=\(speakLine))",
               speakLine > idleLine + 0.04)

        // hueOffset：绕回 [0,360)
        expect("hueOffset(0) 应为 0", WaveMath.hueOffset(phase: 0) < 1e-6)
        expect("hueOffset(2π) 应绕回 0", WaveMath.hueOffset(phase: 2 * .pi) < 1e-6)
        for phase in [CGFloat(-7), -0.5, 0, 1, 3, 9.9, 100] {
            let hue = WaveMath.hueOffset(phase: phase)
            if !(hue >= 0 && hue < 360) {
                fail("hueOffset 越界 phase=\(phase) hue=\(hue)")
            }
        }

        print("ALL WAVE TESTS PASSED")
    }

    /// 离线渲染真实的 RainbowWaveView（--wave-render p1 p2 p3）：
    /// p1/p2 为待命态相隔约 1 秒的两帧（验证起伏），p3 为满音量帧（验证涌高）。
    /// 每帧 50ms 真调用一次 draw（模拟 display link），相位/平滑由真实时钟推进。
    static func renderFrames(path1: String, path2: String, path3: String) {
        let view = RainbowWaveView(frame: NSRect(x: 0, y: 0, width: 58, height: 58))
        let scale: CGFloat = 4
        let pixels = Int(58 * scale)

        for frame in 0...80 {
            usleep(50_000)
            guard let cg = CGContext(data: nil, width: pixels, height: pixels,
                                     bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
            cg.scaleBy(x: scale, y: scale)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)
            view.draw(NSRect(x: 0, y: 0, width: 58, height: 58))
            NSGraphicsContext.current = nil
            NSGraphicsContext.restoreGraphicsState()

            if frame == 60 { view.setLevel(1.0) }   // 模拟满音量

            if frame == 30 || frame == 50 || frame == 80 {
                let path = frame == 30 ? path1 : (frame == 50 ? path2 : path3)
                if let image = cg.makeImage(),
                   let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                    do {
                        try data.write(to: URL(fileURLWithPath: path))
                        print("rendered: \(path) | \(view.debugState)")
                    } catch {
                        FileHandle.standardError.write("render 失败 \(path): \(error)\n".data(using: .utf8)!)
                        exit(1)
                    }
                }
            }
        }
    }
}

// MARK: - 入口

// 屏幕代理通用任务入口(v2.0)
// 用法: TransInput --agent "打开微信给家人-媳妇发送helloworld" [--yes]
if let idx = CommandLine.arguments.firstIndex(of: "--agent"), idx + 1 < CommandLine.arguments.count {
    let task = CommandLine.arguments[idx + 1]
    let autoApprove = CommandLine.arguments.contains("--yes")
    print("=== TransInput 屏幕代理 ===")
    print("任务: \(task)")
    print("planner: \(autoApprove ? "自动确认(--yes)" : "无确认 UI 时 fail-closed")")
    print("")

    let loop = AgentLoop(planner: PlannerFactory.make())
    if autoApprove {
        loop.confirmHandler = { _, _ in true }
    }
    loop.onLog = { print("[log] \($0)") }
    loop.onStateChange = { state in
        if case .executing(let c) = state { print("→ \(c)") }
    }
    let result = loop.run(task: task)
    let exitCode: Int32
    switch result {
    case .finished(let summary):
        print("✅ \(summary)")
        exitCode = 0
    case .failed(let reason):
        print("❌ \(reason)")
        exitCode = 1
    case .aborted(let reason):
        print("⏹️ \(reason)")
        exitCode = 130
    default:
        print("? \(result)")
        exitCode = 1
    }
    exit(exitCode)
}

// 屏幕代理验收测试:微信发消息(v2.0 垂直切片,保留)
// 用法: TransInput --wechat-test --contact 媳妇 --message helloworld --yes
if CommandLine.arguments.contains("--wechat-test") {
    let args = CommandLine.arguments
    func flagValue(_ name: String) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
    let contact = flagValue("--contact") ?? "媳妇"
    let message = flagValue("--message") ?? "helloworld"
    let authorized = args.contains("--yes")

    print("=== TransInput 屏幕代理验收测试 ===")
    print("目标: 微信 → 搜索「\(contact)」→ 发送「\(message)」")
    print(authorized ? "授权: --yes 已给出" : "授权: 未给出(发送前会停在回车门)")
    print("")

    let agent = WeChatMessageAgent(contactKeyword: contact, message: message, authorized: authorized)
    do {
        try agent.run()
        print("✅ 测试通过: 消息已发送并通过 OCR 验证")
        exit(0)
    } catch {
        print("❌ 测试失败: \(error)")
        exit(1)
    }
}

if CommandLine.arguments.contains("--wave-selftest") {
    WaveSelfTest.runAll()
    exit(0)
}

if let renderIndex = CommandLine.arguments.firstIndex(of: "--wave-render") {
    let args = CommandLine.arguments
    guard args.count >= renderIndex + 4 else {
        FileHandle.standardError.write("用法: --wave-render <待命帧1.png> <待命帧2.png> <说话帧.png>\n".data(using: .utf8)!)
        exit(1)
    }
    WaveSelfTest.renderFrames(path1: args[renderIndex + 1],
                              path2: args[renderIndex + 2],
                              path3: args[renderIndex + 3])
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let controller = VoiceController()
controller.start()

NotificationCenter.default.addObserver(
    forName: NSApplication.willTerminateNotification,
    object: nil,
    queue: .main
) { _ in
    controller.shutdown()
}

app.run()
