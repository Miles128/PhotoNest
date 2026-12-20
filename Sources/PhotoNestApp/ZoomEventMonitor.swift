import SwiftUI
import AppKit

/// 画布上的连续缩放输入：触控板捏合、滚轮 / 双指滚动、智能缩放。
/// SwiftUI 拿不到滚轮事件，捏合手势也没有指针位置，所以用本地 NSEvent 监听；
/// 回调里的 anchor 都是相对画布中心的偏移（x 向右、y 向下，单位 pt）。
struct ZoomEventMonitor: NSViewRepresentable {
    /// 为 true 时滚轮 / 双指滚动只在按住 ⌘ 时缩放，其余情况交给底下的 ScrollView 正常滚动。
    var scrollRequiresCommand = false
    /// 一步到位的倍率变化（滚轮、无阶段信息的捏合事件）。
    let onZoomStep: (CGPoint, CGFloat) -> Void
    let onMagnifyBegin: (CGPoint) -> Void
    let onMagnifyChange: (CGFloat) -> Void
    let onMagnifyEnd: (Bool) -> Void
    let onSmartMagnify: (CGPoint) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> HostView {
        let view = HostView()
        context.coordinator.view = view
        context.coordinator.parent = self
        return view
    }

    func updateNSView(_ nsView: HostView, context: Context) {
        context.coordinator.view = nsView
        context.coordinator.parent = self
    }

    static func dismantleNSView(_ nsView: HostView, coordinator: Coordinator) {
        coordinator.stop()
    }

    /// 只用来占住画布区域、提供坐标换算；不抢任何鼠标命中。
    final class HostView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    final class Coordinator {
        weak var view: HostView?
        var parent: ZoomEventMonitor?
        private var monitor: Any?
        private var isMagnifying = false

        init() {
            monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.scrollWheel, .magnify, .smartMagnify]
            ) { [weak self] event in
                self?.handle(event) ?? event
            }
        }

        func stop() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            parent = nil
        }

        deinit { stop() }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let parent, let view, let window = view.window,
                  (event.window ?? NSApp.keyWindow) === window else { return event }
            let local = view.convert(event.locationInWindow, from: nil)
            let inside = view.bounds.contains(local)
            let anchor = CGPoint(x: local.x - view.bounds.midX,
                                 y: view.bounds.midY - local.y)

            switch event.type {
            case .scrollWheel:
                guard inside else { return event }
                if parent.scrollRequiresCommand {
                    let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                    guard modifiers.contains(.command) else { return event }
                }
                // 触控板惯性阶段不再继续缩放，只吞掉，避免松手后照片还在自己放大。
                guard event.momentumPhase.isEmpty else { return nil }
                let delta = event.scrollingDeltaY
                guard abs(delta) > 0.0001 else { return nil }
                let factor: CGFloat = event.hasPreciseScrollingDeltas
                    ? exp(delta * 0.0035)
                    : exp(delta * 0.12)
                parent.onZoomStep(anchor, factor)
                return nil

            case .magnify:
                return handleMagnify(event, parent: parent, inside: inside, anchor: anchor)

            case .smartMagnify:
                guard inside else { return event }
                parent.onSmartMagnify(anchor)
                return nil

            default:
                return event
            }
        }

        private func handleMagnify(_ event: NSEvent, parent: ZoomEventMonitor,
                                   inside: Bool, anchor: CGPoint) -> NSEvent? {
            let phase = event.phase
            if isMagnifying {
                if phase.contains(.ended) || phase.contains(.cancelled) {
                    isMagnifying = false
                    parent.onMagnifyEnd(phase.contains(.cancelled))
                } else {
                    parent.onMagnifyChange(event.magnification)
                }
                return nil
            }
            guard inside else { return event }
            if phase.contains(.began) {
                isMagnifying = true
                parent.onMagnifyBegin(anchor)
                if abs(event.magnification) > 0.0001 {
                    parent.onMagnifyChange(event.magnification)
                }
                return nil
            }
            // 没有阶段信息（个别鼠标）：按普通一步缩放处理，避免状态卡住。
            if phase.isEmpty {
                if abs(event.magnification) > 0.0001 {
                    parent.onZoomStep(anchor, max(0.2, 1 + event.magnification))
                }
                return nil
            }
            // 有阶段但错过了 began：从这一步开始接管。
            if phase.contains(.changed) {
                isMagnifying = true
                parent.onMagnifyBegin(anchor)
                parent.onMagnifyChange(event.magnification)
            }
            return nil
        }
    }
}
