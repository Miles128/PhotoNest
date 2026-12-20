import SwiftUI
import AppKit
import PhotoNestCore

/// 截图页签：把截图按常见用途分类，并把取件码、快递单号、验证码等挑出来，单击即可复制；
/// 同时可以勾选不需要的截图移入隔离区（本地文件可还原，图库照片删除前单独确认）。
/// 全部分析基于已有的本地文字识别结果，不加载原图、不联网。
struct ScreenshotCleanupContent: View {
    @Environment(AppState.self) private var state

    @State private var filter: ScreenshotCategory?
    @State private var query = ""
    /// 刚复制过的内容，用来在按钮上显示一个短暂的对勾。
    @State private var copied: String?
    @State private var selected: Set<Int64> = []

    private let columns = [GridItem(.adaptive(minimum: 300, maximum: 420), spacing: 12)]

    var body: some View {
        VStack(spacing: 0) {
            if state.screenshotPendingOCRCount > 0 {
                ocrBar
                Divider()
            }
            filterBar
            Divider()
            content
            Divider()
            footer
        }
    }

    // MARK: - 顶部

    private var ocrBar: some View {
        HStack {
            Button {
                state.startOCR()
            } label: {
                Label("识别文字（\(state.screenshotPendingOCRCount) 张待识别）",
                      systemImage: "text.viewfinder")
            }
            .disabled(state.isAnalyzing || state.isScanning)
            .help("先识别截图里的文字，才能提取号码和分类")
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 6)
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            chip(category: nil, title: "全部", count: state.screenshotInfos.count)
            ForEach(ScreenshotCategory.allCases) { category in
                let count = state.screenshotInfos.filter { $0.categories.contains(category) }.count
                if count > 0 {
                    chip(category: category, title: category.title, count: count)
                }
            }
            Spacer(minLength: 8)
            TextField("搜索取件码、单号或文字", text: $query)
                .textFieldStyle(.roundedBorder)
                .frame(width: 210)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("清除搜索")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
    }

    private func chip(category: ScreenshotCategory?, title: String, count: Int) -> some View {
        let isOn = filter == category
        return Button {
            filter = category
        } label: {
            HStack(spacing: 5) {
                if let category {
                    Image(systemName: category.symbol)
                        .font(AppFont.caption2)
                }
                Text(title)
                Text("\(count)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .font(AppFont.caption)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(isOn ? Color.accentColor.opacity(0.16) : Color(nsColor: .controlBackgroundColor),
                        in: Capsule())
            .overlay {
                Capsule().strokeBorder(isOn ? Color.accentColor.opacity(0.5) : Color.clear,
                                       lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - 列表

    @ViewBuilder
    private var content: some View {
        if state.screenshotInfos.isEmpty {
            ContentUnavailableView("还没有截图",
                                   systemImage: "doc.text.image",
                                   description: Text("扫描后，文件名像截屏、分辨率是常见屏幕尺寸的图片会出现在这里。"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredInfos.isEmpty {
            ContentUnavailableView("没有匹配的截图",
                                   systemImage: "magnifyingglass",
                                   description: Text("换一个分类，或把搜索词改短一点。"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                    ForEach(filteredInfos) { info in
                        card(info)
                    }
                }
                .padding(16)
            }
        }
    }

    private func card(_ info: ScreenshotInfo) -> some View {
        let isOn = selected.contains(info.id)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                AssetThumb(asset: info.asset)
                    .frame(width: 66, height: 66)
                    .overlay(alignment: .topLeading) {
                        Button {
                            toggle(info.id)
                        } label: {
                            Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                                .font(AppFont.headline)
                                .foregroundStyle(isOn ? Color.accentColor : Color.white.opacity(0.92))
                                .shadow(color: .black.opacity(0.35), radius: 2)
                                .padding(4)
                        }
                        .buttonStyle(.plain)
                        .help(isOn ? "取消选择" : "选择这张截图")
                    }
                VStack(alignment: .leading, spacing: 4) {
                    Text(info.title)
                        .font(AppFont.callout.weight(.medium))
                        .lineLimit(2)
                        .truncationMode(.middle)
                    HStack(spacing: 6) {
                        if info.categories.isEmpty {
                            badge(title: "待识别", symbol: "text.viewfinder", color: .gray)
                        } else {
                            ForEach(info.sortedCategories.prefix(2)) { category in
                                badge(title: category.title, symbol: category.symbol, color: .accentColor)
                            }
                        }
                        Text(Fmt.stamp(info.asset.displayDate))
                            .font(AppFont.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Text(info.asset.pixelText)
                        .font(AppFont.caption2)
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 0)
            }

            if info.codes.isEmpty {
                Text(info.asset.didOCR ? "没有提取到可复制的号码" : "还没识别文字，点上方「识别文字」先跑一次识别")
                    .font(AppFont.caption2)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(info.codes.prefix(4)) { code in
                        codeRow(code)
                    }
                    if info.codes.count > 4 {
                        Text("还有 \(info.codes.count - 4) 个信息")
                            .font(AppFont.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            HStack(spacing: 10) {
                Button("定位") { state.revealInGrid(info.asset) }
                    .buttonStyle(.link)
                    .font(AppFont.caption)
                    .help("回到网格并选中这张截图")
                if !info.codes.isEmpty {
                    Button("复制全部") {
                        copy(info.codes.map(\.value).joined(separator: "\n"))
                    }
                    .buttonStyle(.link)
                    .font(AppFont.caption)
                }
                Spacer(minLength: 0)
                Text(info.asset.fileName)
                    .font(AppFont.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isOn ? Color.accentColor : Color.clear, lineWidth: 2)
        }
    }

    private func codeRow(_ code: ScreenshotCode) -> some View {
        Button {
            copy(code.value)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: code.kind.symbol)
                    .font(AppFont.caption2)
                    .foregroundStyle(codeColor(code.kind))
                    .frame(width: 15)
                Text(code.label)
                    .font(AppFont.caption2)
                    .foregroundStyle(.secondary)
                Text(code.value)
                    .font(.system(size: 14, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
                Image(systemName: copied == code.value ? "checkmark.circle.fill" : "doc.on.doc")
                    .font(AppFont.caption2)
                    .foregroundStyle(copied == code.value ? Color.green : Color.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("点击复制 \(code.value)")
    }

    private func badge(title: String, symbol: String, color: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol)
                .font(.system(size: 11))
            Text(title)
        }
        .font(AppFont.caption2)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(color.opacity(0.14), in: Capsule())
    }

    private func codeColor(_ kind: ScreenshotCodeKind) -> Color {
        switch kind {
        case .pickup: return .orange
        case .tracking: return .blue
        case .qr: return .pink
        case .verification: return .purple
        case .phone: return .teal
        case .amount: return .green
        case .link: return .indigo
        }
    }

    // MARK: - 底部

    private var footer: some View {
        CleanupActionFooter(selectedAssets: selectedAssets,
                            selectAllTitle: "全选当前",
                            selectAllDisabled: filteredInfos.isEmpty,
                            onSelectAll: { selected.formUnion(filteredInfos.map(\.id)) },
                            onClearSelection: { selected.removeAll() },
                            onRemainingAfterRemoval: { selected = $0 }) {
            Button("复制取件码") {
                copy(codes(of: .pickup))
            }
            .disabled(codes(of: .pickup).isEmpty)
            Button("复制运单号") {
                copy(codes(of: .tracking))
            }
            .disabled(codes(of: .tracking).isEmpty)
        }
    }

    private var selectedAssets: [PhotoAsset] {
        state.screenshotInfos.filter { selected.contains($0.id) }.map(\.asset)
    }

    private func toggle(_ id: Int64) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    // MARK: - 数据

    private var filteredInfos: [ScreenshotInfo] {
        var list = state.screenshotInfos
        if let filter {
            list = list.filter { $0.categories.contains(filter) }
        }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !needle.isEmpty {
            list = list.filter { info in
                info.title.lowercased().contains(needle)
                    || (info.asset.ocrText?.lowercased().contains(needle) ?? false)
                    || info.codes.contains { $0.value.lowercased().contains(needle) }
            }
        }
        return list
    }

    private func codes(of kind: ScreenshotCodeKind) -> String {
        state.screenshotInfos
            .flatMap { $0.codes(of: kind) }
            .map(\.value)
            .joined(separator: "\n")
    }

    private func copy(_ text: String) {
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = text
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if copied == text { copied = nil }
        }
    }
}
