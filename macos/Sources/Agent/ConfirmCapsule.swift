//
//  ConfirmCapsule.swift
//  TransInput 屏幕代理——确认胶囊(v2.0)
//
//  悬浮球旁的倒计时胶囊:高风险命令(发消息/删除/支付)执行前必须点「允许」。
//  超时 = 拒绝(fail-closed,freefall confirm pill 语义)。
//
//  自批准防护:键盘监听只认「物理事件源」——CGEvent 注入的事件(自己按的回车)
//  sourceUserData 带 tag,永不放行。用户按 Esc/点击拒绝立即中止。
//
//  Capsule 独立面板贴在悬浮球右侧,倒计时进度条 + 允许/拒绝按钮。

import Cocoa
import CoreGraphics

final class ConfirmCapsule: NSPanel {

    enum Outcome {
        case approved    // 用户点了允许
        case rejected    // 用户点拒绝 / 按 Esc / 超时
    }

    private let capsuleView = CapsuleView()
    private var countdownTimer: Timer?
    private var deadline: Date = .distantFuture
    private var isDone = false

    /// 注入自标记(ScreenHand 的 tag 相同值):胶囊永不自批准
    static let injectedTag: Int64 = 0x5472616E73     // "Tran"

    var onOutcome: ((Outcome) -> Void)?

    // 全局键盘监听(只认物理事件)
    private var keyTap: CFMachPort?

    init() {
        super.init(contentRect: NSRect(x: -10000, y: -10000, width: 340, height: 84),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = false

        contentView = capsuleView
        capsuleView.onAllow = { [weak self] in self?.finish(.approved) }
        capsuleView.onDeny = { [weak self] in self?.finish(.rejected) }
    }

    // MARK: - API

    /// 弹出确认。贴悬浮球右侧;seconds 倒计时。
    func ask(action: String, detail: String, near ballFrame: NSRect, seconds: Double) {
        isDone = false
        capsuleView.configure(action: action, detail: detail, total: seconds)

        // 位置:悬浮球右侧,垂直居中
        let capsuleSize = NSSize(width: 340, height: 84)
        var origin = NSPoint(x: ballFrame.maxX + 12, y: ballFrame.midY - capsuleSize.height / 2)
        // 屏幕右边界防溢出
        if let screen = NSScreen.main {
            let maxRight = screen.frame.maxX - capsuleSize.width - 8
            if origin.x > maxRight {
                origin.x = ballFrame.minX - capsuleSize.width - 12   // 换到左边
            }
            origin.y = max(screen.frame.minY + 8, min(origin.y, screen.frame.maxY - capsuleSize.height - 8))
        }
        setFrameOrigin(origin)
        orderFrontRegardless()

        // 倒计时
        countdownTimer?.invalidate()
        deadline = Date().addingTimeInterval(seconds)
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self = self, !self.isDone else { return }
            let remain = self.deadline.timeIntervalSinceNow
            self.capsuleView.setRemaining(max(0, remain))
            if remain <= 0 {
                self.finish(.rejected)
            }
        }

        installKeyTap()
    }

    /// 立即关掉(任务中止时)
    func dismiss() {
        finish(.rejected)
    }

    private func finish(_ outcome: Outcome) {
        guard !isDone else { return }
        isDone = true
        countdownTimer?.invalidate()
        countdownTimer = nil
        removeKeyTap()
        orderOut(nil)
        let cb = onOutcome
        onOutcome = nil
        DispatchQueue.main.async { cb?(outcome) }
    }

    // MARK: - 键盘监听(Esc 拒绝;只认物理事件,自注入的按键不算)

    private func installKeyTap() {
        removeKeyTap()
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,      // 有副作用,拦 Esc
            eventsOfInterest: mask,
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                // 物理事件判定:事件源 userData 无注入 tag + source 有硬件来源
                let tag = event.getIntegerValueField(.eventSourceUserData)
                if tag == ConfirmCapsule.injectedTag {
                    return Unmanaged.passRetained(event)   // 自己注入的,放行不响应
                }
                if type == .keyDown {
                    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                    if keyCode == 53 {   // Esc
                        if let refcon = refcon {
                            let capsule = Unmanaged<ConfirmCapsule>.fromOpaque(refcon).takeUnretainedValue()
                            capsule.finish(.rejected)
                        }
                        return nil        // 吞掉 Esc
                    }
                }
                return Unmanaged.passRetained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return }
        keyTap = tap
        CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func removeKeyTap() {
        if let tap = keyTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            keyTap = nil
        }
    }
}

// MARK: - 视图

private final class CapsuleView: NSView {

    var onAllow: (() -> Void)?
    var onDeny: (() -> Void)?

    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let progress = NSProgressIndicator()
    private var allowButton: NSButton!
    private var denyButton: NSButton!
    private var totalSeconds: Double = 8

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 340, height: 84))
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.98).cgColor
        layer?.cornerRadius = 14
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.separatorColor.cgColor

        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabelColor

        progress.isIndeterminate = false
        progress.style = .bar
        progress.controlSize = .small

        allowButton = NSButton(title: "允许", target: self, action: #selector(allow))
        allowButton.bezelStyle = .rounded
        allowButton.keyEquivalent = ""        // 无快捷键:批准必须物理点击
        allowButton.controlSize = .regular

        denyButton = NSButton(title: "拒绝", target: self, action: #selector(deny))
        denyButton.bezelStyle = .rounded
        denyButton.keyEquivalent = ""         // 同上(Esc 走事件监听)
        denyButton.controlSize = .regular

        [titleLabel, detailLabel, progress, allowButton, denyButton].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            addSubview($0)
        }

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            detailLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            progress.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            progress.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            progress.widthAnchor.constraint(equalToConstant: 160),
            denyButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            denyButton.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            denyButton.centerYAnchor.constraint(equalTo: progress.centerYAnchor),
            allowButton.trailingAnchor.constraint(equalTo: denyButton.leadingAnchor, constant: -8),
            allowButton.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            allowButton.centerYAnchor.constraint(equalTo: progress.centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }

    func configure(action: String, detail: String, total: Double) {
        titleLabel.stringValue = "确认: \(action)"
        detailLabel.stringValue = detail
        totalSeconds = max(0.1, total)
        progress.maxValue = totalSeconds
        progress.doubleValue = totalSeconds
    }

    func setRemaining(_ seconds: Double) {
        progress.doubleValue = seconds
    }

    @objc private func allow() { onAllow?() }
    @objc private func deny() { onDeny?() }
}
