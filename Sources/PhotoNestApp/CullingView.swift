import SwiftUI
import AppKit
import PhotoNestCore

/// 快速审片：把当前筛选结果快照下来逐张过，键盘打星与标记，结束时一次性写回。
struct CullingView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    /// 嵌入清理中心时由外层页签控制尺寸与关闭。
    var embedded = false

    /// 打开时对当前筛选结果拍快照，中途改筛选不会打乱顺序。
    @State private var items: [PhotoAsset] = []
    @State private var index = 0
    @State private var ratings: [Int64: Int] = [:]
    @State private var rejects: Set<Int64> = []
    @State private var images: [Int64: NSImage] = [:]
    @State private var loading: Set<Int64> = []

    private var current: PhotoAsset? {
        items.indices.contains(index) ? items[index] : nil
    }

    private func rating(of asset: PhotoAsset) -> Int {
        ratings[asset.id] ?? asset.rating
    }

    /// 已标记隔离、但来自系统照片图库的张数：这些只会写评分，不会被移入隔离区。
    private var photosRejectCount: Int {
        items.filter { rejects.contains($0.id) && $0.isFromPhotos }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            stage
            Divider()
            footer
        }
        .frame(minWidth: embedded ? nil : 960, minHeight: embedded ? nil : 680)
        .background(Color(nsColor: .windowBackgroundColor))
        .background(CullingKeyMonitor { event in handle(event) })
        .onAppear {
            if items.isEmpty { items = state.visibleAssets }
            loadCurrent()
        }
        .onChange(of: index) { _, _ in loadCurrent() }
    }

    // MARK: - 顶栏

    private var header: some View {
        HStack(spacing: 12) {
            if !embedded {
                Text("快速审片")
                    .font(AppFont.headline)
            }
            Text(index >= items.count ? "已看完 \(items.count) 张" : "第 \(min(index + 1, items.count)) / \(items.count) 张")
                .font(embedded ? .system(size: 12) : AppFont.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            if let current {
                Text(current.fileName)
                    .font(embedded ? .system(size: 12) : AppFont.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Text("← → 翻页 · P 保留 · X 隔离 · 0–5 打分")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
            if !embedded {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .help("不写回，直接关闭")
            }
        }
        .padding(.horizontal, embedded ? 14 : 18)
        .padding(.vertical, embedded ? 8 : 12)
    }

    // MARK: - 画面

    private var stage: some View {
        ZStack {
            Color(nsColor: .underPageBackgroundColor)

            if index >= items.count {
                ContentUnavailableView {
                    Label("已看完全部 \(items.count) 张", systemImage: "checkmark.circle")
                } description: {
                    Text("点「应用并结束」把评分与隔离写回索引。")
                }
            } else if let current, let image = images[current.id] {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .padding(18)
            } else if let current, loading.contains(current.id) {
                ProgressView("正在载入…")
            } else {
                ContentUnavailableView {
                    Label("无法显示这张照片", systemImage: "exclamationmark.triangle")
                } description: {
                    Text("原件可能还在 iCloud 上没下载，或文件已经被移动。")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topLeading) {
            if let current {
                HStack(spacing: 8) {
                    if rejects.contains(current.id) {
                        Label("已标记隔离", systemImage: "trash")
                            .foregroundStyle(.red)
                    }
                    let stars = rating(of: current)
                    if stars > 0 {
                        Text(String(repeating: "★", count: stars))
                            .foregroundStyle(.yellow)
                    }
                }
                .font(AppFont.caption)
                .padding(12)
            }
        }
    }

    // MARK: - 底栏

    private var footer: some View {
        HStack(spacing: 10) {
            Button {
                index = max(0, index - 1)
            } label: {
                Label("上一张", systemImage: "chevron.left")
            }
            .disabled(index == 0)

            Button {
                advance()
            } label: {
                Label("下一张", systemImage: "chevron.right")
            }
            .disabled(index >= items.count)

            Divider().frame(height: 20)

            if let current {
                ForEach(1...5, id: \.self) { value in
                    Button {
                        rate(value)
                    } label: {
                        Image(systemName: value <= rating(of: current) ? "star.fill" : "star")
                            .foregroundStyle(value <= rating(of: current) ? Color.yellow : Color.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("\(value) 星")
                }
                if rating(of: current) > 0 {
                    Button("清除评分") {
                        // 显式记 0 而不是删键：否则写回时又回退成照片原有星级，清不掉旧评分。
                        ratings[current.id] = 0
                    }
                    .buttonStyle(.borderless)
                    .font(AppFont.caption2)
                    .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Text("已评分 \(ratings.values.filter { $0 > 0 }.count) 张 · 标记隔离 \(rejects.count) 张")
                .font(AppFont.caption2)
                .foregroundStyle(.secondary)
                .monospacedDigit()

            if photosRejectCount > 0 {
                Text("其中 \(photosRejectCount) 张来自照片图库，只写评分、不隔离")
                    .font(AppFont.caption2)
                    .foregroundStyle(.secondary)
            }

            Button {
                rejectAndAdvance()
            } label: {
                Label("隔离这张", systemImage: "trash")
            }
            .disabled(current == nil)
            .help("移入隔离区；照片图库来源的照片只会写评分，不会隔离")

            Button {
                keepAndAdvance()
            } label: {
                Label("保留", systemImage: "checkmark")
            }
            .disabled(current == nil)

            Button("应用并结束") { Task { await apply() } }
                .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .font(AppFont.caption)
    }

    // MARK: - 交互

    private func handle(_ event: NSEvent) -> Bool {
        // 方向键事件自带 .numericPad / .function，只拦真正的快捷键修饰键。
        let blocking = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard blocking.isEmpty else { return false }

        switch event.keyCode {
        case 123: index = max(0, index - 1); return true
        case 124: advance(); return true
        default: break
        }

        guard let text = event.charactersIgnoringModifiers?.lowercased() else { return false }
        if let value = Int(text), (0...5).contains(value) {
            if value == 0 {
                if let current { ratings[current.id] = 0 }
                advance()
            } else {
                rate(value)
            }
            return true
        }
        switch text {
        case "p": keepAndAdvance(); return true
        case "x": rejectAndAdvance(); return true
        default: return false
        }
    }

    private func advance() {
        index = min(index + 1, items.count)
    }

    private func rate(_ value: Int) {
        guard let current else { return }
        ratings[current.id] = value
        advance()
    }

    private func keepAndAdvance() {
        guard let current else { return }
        rejects.remove(current.id)
        advance()
    }

    private func rejectAndAdvance() {
        guard let current else { return }
        rejects.insert(current.id)
        advance()
    }

    // MARK: - 图片

    private func loadCurrent() {
        guard !items.isEmpty else { return }
        if index < items.count {
            ensureImage(items[index])
        }
        for offset in 1...2 where index + offset < items.count {
            ensureImage(items[index + offset])
        }
        trimImages()
    }

    private func ensureImage(_ asset: PhotoAsset) {
        guard images[asset.id] == nil, !loading.contains(asset.id) else { return }
        loading.insert(asset.id)
        Task {
            let image = await ThumbnailCache.shared.loadStage(asset, maxPixel: 2048)
            loading.remove(asset.id)
            if let image { images[asset.id] = image }
        }
    }

    /// 只保留当前前后几张，避免连看几百张时把内存堆满。
    private func trimImages() {
        let lower = max(0, index - 1)
        let upper = min(items.count - 1, index + 3)
        guard lower <= upper else { return }
        let keep = Set(items[lower...upper].map(\.id))
        images = images.filter { keep.contains($0.key) }
    }

    // MARK: - 写回

    private func apply() async {
        let rejected = items.filter { rejects.contains($0.id) }
        let outcome = await state.applyCulling(ratings: ratings, rejects: rejected)
        var parts: [String] = []
        if outcome.rated > 0 { parts.append("已给 \(outcome.rated) 张打分") }
        if outcome.quarantined > 0 { parts.append("已隔离 \(outcome.quarantined) 张") }
        if outcome.skipped > 0 { parts.append("跳过 \(outcome.skipped) 张图库照片或已不存在的文件") }
        state.notice = parts.isEmpty ? "这一轮没有改动" : parts.joined(separator: "，")
        dismiss()
    }
}

/// 审片面板的键盘监听：只在面板存在期间生效，不抢文本框的输入。
private struct CullingKeyMonitor: NSViewRepresentable {
    let handler: (NSEvent) -> Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.handler = handler
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.handler = handler
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class Coordinator {
        var handler: ((NSEvent) -> Bool)?
        private var monitor: Any?

        init() {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let handler = self.handler else { return event }
                if NSApp.keyWindow?.firstResponder is NSTextView { return event }
                return handler(event) ? nil : event
            }
        }

        func stop() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}
