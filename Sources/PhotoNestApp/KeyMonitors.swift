import SwiftUI
import AppKit
import PhotoNestCore

// MARK: - 空格键（信息面板）

/// 空格键开关右侧信息面板：输入框、弹窗与未选中照片时不抢键。
struct InspectorKeyMonitor: NSViewRepresentable {
    let isEnabled: () -> Bool
    let action: () -> Void

    func makeNSView(context: Context) -> NSView {
        let view = HostView()
        view.onWindowChange = { [weak coordinator = context.coordinator] window in
            coordinator?.hostWindow = window
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.isEnabled = isEnabled
        context.coordinator.action = action
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class HostView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }
    }

    final class Coordinator {
        var isEnabled: (() -> Bool)?
        var action: (() -> Void)?
        weak var hostWindow: NSWindow?
        private var monitor: Any?

        init() {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let action = self.action else { return event }
                guard event.keyCode == 49 else { return event }
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                guard flags.isEmpty else { return event }
                guard self.isEnabled?() == true else { return event }
                guard let window = NSApp.keyWindow, window === self.hostWindow else { return event }
                guard window.attachedSheet == nil else { return event }
                if let responder = window.firstResponder,
                   responder is NSTextView || responder is NSTextField {
                    return event
                }
                action()
                return nil
            }
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}

// MARK: - 删除键

/// 裸 Delete / Forward Delete 的监听：焦点不在输入框、也没有弹出面板时，
/// 把按键转成「删除选中」。带修饰键的交给菜单命令（⌘⌫）。
struct DeleteKeyMonitor: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> NSView {
        let view = HostView()
        view.onWindowChange = { [weak coordinator = context.coordinator] window in
            coordinator?.hostWindow = window
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.action = action
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class HostView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }
    }

    final class Coordinator {
        var action: (() -> Void)?
        weak var hostWindow: NSWindow?
        private var monitor: Any?

        init() {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let action = self.action else { return event }
                guard event.keyCode == 51 || event.keyCode == 117 else { return event }
                // Fn+Delete（前向删除，keyCode 117）自带 .function，不能一并当成修饰键拒掉。
                let blocking = event.modifierFlags.intersection([.command, .option, .control, .shift])
                guard blocking.isEmpty else { return event }
                // 只处理主窗口；浮层、弹窗、输入框里的退格都不抢。
                guard let window = NSApp.keyWindow, window === self.hostWindow else { return event }
                guard window.attachedSheet == nil else { return event }
                if let responder = window.firstResponder,
                   responder is NSTextView || responder is NSTextField {
                    return event
                }
                action()
                return nil
            }
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}
