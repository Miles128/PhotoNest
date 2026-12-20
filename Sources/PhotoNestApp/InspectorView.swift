import SwiftUI
import AppKit
import PhotoNestCore

struct InspectorView: View {
    @Environment(AppState.self) private var state
    let asset: PhotoAsset?

    @State private var isCreatingTag = false
    @State private var newTagName = ""
    @State private var showsDetails = false
    @State private var showsTags = false
    @State private var showsCaption = false
    @State private var showsOCR = false

    var body: some View {
        Group {
            if let asset {
                detail(asset)
            } else {
                ContentUnavailableView("未选择照片",
                                       systemImage: "photo",
                                       description: Text("在网格里点选一张照片查看详情"))
            }
        }
        .background(.regularMaterial)
        .alert("新建标签", isPresented: $isCreatingTag) {
            TextField("标签名", text: $newTagName)
            Button("创建") {
                let name = newTagName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, let tag = state.createTag(named: name),
                      let asset else { return }
                state.addTag(tag, to: asset)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("标签会立即加到这张照片上。")
        }
    }

    private func detail(_ asset: PhotoAsset) -> some View {
        let caption = captionPayload(asset)
        let assetTags = state.tags(for: asset)
        return VStack(spacing: 0) {
            drawerHeader
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Button {
                        state.previewAsset = asset
                    } label: {
                        PreviewImage(asset: asset, recipe: state.edits[asset.id])
                            .frame(height: 180)
                            .frame(maxWidth: .infinity)
                            .overlay(alignment: .bottomTrailing) {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 11, weight: .medium))
                                    .padding(5)
                                    .background(.ultraThinMaterial, in: Circle())
                                    .padding(6)
                            }
                    }
                    .buttonStyle(.plain)
                    .help("点击查看整张照片")

                    Text(asset.fileName)
                        .font(AppFont.headline)
                        .lineLimit(2)
                        .textSelection(.enabled)

                    Text(quickFacts(asset))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(quickFacts(asset))

                    ratingRow(asset)

                    actionRow(asset)

                    if let recipe = state.edits[asset.id], !recipe.notes.isEmpty {
                        Text(recipe.notes.joined(separator: " · "))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Divider()

                    InspectorDisclosure(title: "详细信息", isExpanded: $showsDetails) {
                        VStack(alignment: .leading, spacing: 8) {
                            propertyGrid(asset)
                            sourceFooter(asset)
                        }
                    }

                    Divider()

                    InspectorDisclosure(title: "标签",
                                        badge: assetTags.isEmpty ? nil : "\(assetTags.count)",
                                        isExpanded: $showsTags) {
                        tagSection(asset, assetTags: assetTags)
                    }

                    if let caption {
                        Divider()
                        InspectorDisclosure(title: "画面描述", isExpanded: $showsCaption) {
                            captionContent(caption.text, generated: caption.generated)
                        }
                    }

                    Divider()
                    InspectorDisclosure(title: "识别文字",
                                        badge: asset.ocrText == nil ? nil : "\(asset.ocrText?.count ?? 0) 字",
                                        isExpanded: $showsOCR) {
                        ocrContent(asset)
                    }

                    if let info = state.screenshotInfo(for: asset), !info.codes.isEmpty {
                        Divider()
                        screenshotSection(info)
                    }
                }
                .padding(12)
            }
        }
    }

    private var drawerHeader: some View {
        HStack(spacing: 6) {
            Text("信息")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                state.isInspectorShown = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("收起信息面板（⌘I）")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    private func quickFacts(_ asset: PhotoAsset) -> String {
        var parts = [Fmt.stamp(asset.displayDate), asset.pixelText, sizeText(asset)]
        if let camera = asset.camera, !camera.isEmpty { parts.append(camera) }
        return parts.joined(separator: " · ")
    }

    private func captionPayload(_ asset: PhotoAsset) -> (text: String, generated: Bool)? {
        let text = asset.caption ?? CaptionComposer.compose(for: asset)
        guard let text, !text.isEmpty else { return nil }
        return (text, asset.caption != nil)
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// 手动星级：再点一次同一颗星即清零。评分只改索引，和网格右键、快速审片共用。
    private func ratingRow(_ asset: PhotoAsset) -> some View {
        HStack(spacing: 2) {
            Text("评分")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .padding(.trailing, 2)
            ForEach(1...5, id: \.self) { value in
                Button {
                    state.setRating(asset.rating == value ? 0 : value, for: [asset])
                } label: {
                    Image(systemName: value <= asset.rating ? "star.fill" : "star")
                        .font(.system(size: 12))
                        .foregroundStyle(value <= asset.rating ? Color.yellow : Color.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(value) 星")
            }
            if asset.rating > 0 {
                Button("清除") { state.setRating(0, for: [asset]) }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
        }
    }

    /// 紧凑操作行：一键美化 + 查找相似 + 更多（还原编辑 / 访达 / 打开）。
    private func actionRow(_ asset: PhotoAsset) -> some View {
        let isRunning = state.beautifyingAssets.contains(asset.id)
        return HStack(spacing: 6) {
            Button {
                state.beautifySingle(asset)
            } label: {
                Label(isRunning ? "美化中…" : "一键美化", systemImage: "sparkles")
                    .font(.system(size: 12))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isRunning)
            .help("自动校正白平衡、曝光与层次，轻微拉直、主体提亮、人脸轻磨皮；只存参数，原图不动")

            if isRunning {
                ProgressView().controlSize(.mini)
            }

            Button {
                state.findSimilar(to: asset)
            } label: {
                Image(systemName: "square.on.square")
                    .font(.system(size: 12))
                    .frame(width: 22, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("按画面特征在已建索引的照片里找相似；还没建索引时先在侧栏「智能分析… › 高级」里建立相似索引")

            Menu {
                if state.edits[asset.id] != nil {
                    Button("还原编辑") {
                        state.selection = [asset.id]
                        state.revertSelectedEdits()
                    }
                    Divider()
                }
                if !asset.isFromPhotos {
                    Button("在访达中显示") { state.reveal(asset) }
                    Button("打开") { state.open(asset) }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 13))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("更多操作")

            Spacer(minLength: 0)
        }
    }

    /// 属性用两列（窄时一列）横向铺开，放在「详细信息」折叠里。
    private let propertyColumns = [GridItem(.adaptive(minimum: 88), spacing: 10, alignment: .leading)]

    private func propertyGrid(_ asset: PhotoAsset) -> some View {
        LazyVGrid(columns: propertyColumns, alignment: .leading, spacing: 8) {
            property("尺寸", asset.pixelText)
            property("大小", sizeText(asset))
            if !asset.albumNames.isEmpty {
                property("相册", asset.albumNames.joined(separator: "、"))
            }
            property("时间", Fmt.stamp(asset.displayDate),
                     note: asset.takenAt == nil ? "文件时间" : "拍摄时间")
            property("相机", asset.camera ?? "—")
            property("镜头", asset.lens ?? "—")
            property("ISO", asset.iso.map(String.init) ?? "—")
            property("光圈", asset.fNumber.map { String(format: "f/%.1f", $0) } ?? "—")
            property("焦距", asset.focalLength.map { String(format: "%.0f mm", $0) } ?? "—")
            if !asset.visionLabels.isEmpty {
                property("画面内容", asset.visionLabels.joined(separator: "、"))
            }
            if let score = asset.aestheticScore {
                property("美感", String(format: "%.2f",
                                        locale: Locale(identifier: "en_US_POSIX"), score),
                         note: "−1 到 1，越高越好")
            }
            if let faces = asset.faceCount {
                property("人脸", faces == 0 ? "无人脸" : "\(faces) 张脸",
                         note: faces == 0 ? nil : "系统检测到的人脸")
            }
            if let place = state.placeName(for: asset) {
                property("地点", place)
            }
            property("位置", coordinates(asset))
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func property(_ title: String, _ value: String, note: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(value)
            if let note {
                Text(note)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func sourceFooter(_ asset: PhotoAsset) -> some View {
        if asset.isFromPhotos {
            Text("来自系统照片图库，原件保存在「照片」App 里，索引中没有文件路径。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        } else {
            Text(asset.path)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(3)
        }
    }

    /// 截图里提取到的号码：点一下复制，不用再打开面板。
    private func screenshotSection(_ info: ScreenshotInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("截图信息")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    state.organizeTab = .screenshots
                } label: {
                    Label("打开面板", systemImage: "arrow.up.right.square")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless)
            }

            VStack(alignment: .leading, spacing: 4) {
                ForEach(info.codes) { code in
                    HStack(spacing: 5) {
                        Image(systemName: code.kind.symbol)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .frame(width: 14)
                        Text(code.label)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Text(code.value)
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                        Button {
                            copyText(code.value)
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                        .help("复制 \(code.value)")
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }

    private func tagSection(_ asset: PhotoAsset, assetTags: [PhotoTag]) -> some View {
        let assetTagIDs = Set(assetTags.map(\.id))

        return VStack(alignment: .leading, spacing: 6) {
            if assetTags.isEmpty {
                Text("还没有标签")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(assetTags) { tag in
                            TagChip(tag: tag)
                                .contextMenu {
                                    Button("移除这个标签", role: .destructive) {
                                        state.removeTag(tag, from: asset)
                                    }
                                }
                        }
                    }
                }
            }

            Menu {
                ForEach(state.tags) { tag in
                    Button {
                        if assetTagIDs.contains(tag.id) {
                            state.removeTag(tag, from: asset)
                        } else {
                            state.addTag(tag, to: asset)
                        }
                    } label: {
                        if assetTagIDs.contains(tag.id) {
                            Label(tag.name, systemImage: "checkmark")
                        } else {
                            Text(tag.name)
                        }
                    }
                }
                if !state.tags.isEmpty { Divider() }
                Button("新建标签…") {
                    newTagName = ""
                    isCreatingTag = true
                }
            } label: {
                Label("添加标签", systemImage: "plus")
                    .font(.system(size: 11))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("给这张照片加标签")
        }
    }

    private func captionContent(_ text: String, generated: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if !generated {
                    Text("由索引拼出")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 4)
                Button {
                    copyText(text)
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .help("复制这段描述")
            }

            Text(text)
                .font(.system(size: 12))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func ocrContent(_ asset: PhotoAsset) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if let text = asset.ocrText {
                HStack {
                    Spacer()
                    Button {
                        copyText(text)
                    } label: {
                        Label("复制", systemImage: "doc.on.doc")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.borderless)
                    .help("复制全部识别到的文字")
                }
                Text(text)
                    .font(.system(size: 12))
                    .textSelection(.enabled)
                    .lineLimit(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if asset.didOCR {
                Text("这张图里没有识别到文字。")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            } else {
                Text("还没有识别。用侧栏「智能分析… › 补齐基础分析」开始，之后就能按图里的文字搜索。")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    /// 照片图库的离线占位记录没有真实字节数，别显示成 0 B。
    private func sizeText(_ asset: PhotoAsset) -> String {
        if asset.fileSize > 0 { return Fmt.bytes(asset.fileSize) }
        return asset.isFromPhotos ? "待补全" : "0 B"
    }

    private func coordinates(_ asset: PhotoAsset) -> String {
        guard let lat = asset.gpsLat, let lon = asset.gpsLon else { return "—" }
        return String(format: "%.5f, %.5f", lat, lon)
    }
}

/// 检查器里的可折叠小节：标题行带箭头与可选数量，默认收起保持抽屉紧凑。
private struct InspectorDisclosure<Content: View>: View {
    let title: String
    var badge: String?
    @Binding var isExpanded: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 10)
                    Text(title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    if let badge {
                        Text(badge)
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .monospacedDigit()
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                content()
                    .padding(.leading, 4)
            }
        }
    }
}

private struct PreviewImage: View {
    let asset: PhotoAsset
    /// 有配方时显示编辑后的预览，点完「一键美化」立刻能看到效果。
    let recipe: EditRecipe?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .quaternaryLabelColor).opacity(0.18))
            AssetThumbnail(asset: asset, recipe: recipe, maxPixel: 720, contentMode: .fit)
        }
        .contentShape(Rectangle())
    }
}

// MARK: - 整张照片预览

/// 独立面板里看整张照片：以窗口为画布等比展示，可以缩放、拖动和旋转。
/// 缩放手势与 iPhone「照片」一致：捏合时围绕指针连续缩放、越界有阻尼并在松手后回弹，
/// 双击在点击处放大 / 还原；另支持滚轮和底部滑杆。全部是视图变换，不改动原图。
struct PhotoPreviewView: View {
    let asset: PhotoAsset
    @Environment(\.dismiss) private var dismiss

    @State private var image: NSImage?
    @State private var isLoading = true

    /// 相对「适应窗口」的倍率；rotation 是顺时针 90° 的次数。
    @State private var scale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var rotation = 0
    @State private var canvasSize: CGSize = .zero

    @GestureState private var pan: CGSize = .zero
    @State private var pinch = PinchSession()

    private let minScale: CGFloat = 1
    private let maxScale: CGFloat = 8

    /// 一次捏合过程中的基准值与实时目标倍率；松手后结算回 scale / offset。
    private struct PinchSession: Equatable {
        var isActive = false
        var anchor: CGPoint = .zero
        var baseScale: CGFloat = 1
        var baseOffset: CGSize = .zero
        var rawScale: CGFloat = 1
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            canvas
        }
        .frame(minWidth: 720, idealWidth: 1000, minHeight: 520, idealHeight: 740)
        .task(id: asset.id) {
            resetTransform()
            pinch = PinchSession()
            isLoading = true
            image = await ThumbnailCache.shared.loadFull(asset)
            isLoading = false
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text(asset.fileName)
                .font(AppFont.headline)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Text(asset.pixelText)
                .font(AppFont.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(AppFont.headline)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .keyboardShortcut(.cancelAction)
            .help("关闭（Esc）")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var canvas: some View {
        GeometryReader { geo in
            let fitted = rotatedBounds(in: geo.size)
            // 旋转 90° 时视图帧仍是原图方向，画布上的可见包围盒才是旋转后的宽高。
            let frame = rotation % 2 == 0 ? fitted : CGSize(width: fitted.height, height: fitted.width)
            let live = liveTransform(fitted: fitted, container: geo.size)

            ZStack {
                Color(nsColor: .underPageBackgroundColor)

                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: frame.width, height: frame.height)
                        .scaleEffect(live.scale)
                        .rotationEffect(.degrees(Double(rotation * 90)))
                        .offset(live.offset)
                } else if isLoading {
                    ProgressView("正在载入原图…")
                        .controlSize(.large)
                        .font(AppFont.callout)
                } else {
                    ContentUnavailableView("无法读取这张照片",
                                           systemImage: "exclamationmark.triangle",
                                           description: Text("原件可能在 iCloud 上尚未下载，或者文件已经被移动。"))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .clipped()
            .gesture(panGesture(fitted: fitted, container: geo.size))
            .simultaneousGesture(
                SpatialTapGesture(count: 2).onEnded { value in
                    let anchor = CGPoint(x: value.location.x - geo.size.width / 2,
                                         y: value.location.y - geo.size.height / 2)
                    toggleZoom(at: anchor, fitted: fitted, container: geo.size)
                }
            )
            .background(
                ZoomEventMonitor(
                    onZoomStep: { anchor, factor in
                        zoomStep(anchor: anchor, factor: factor, fitted: fitted, container: geo.size)
                    },
                    onMagnifyBegin: { anchor in beginPinch(at: anchor) },
                    onMagnifyChange: { delta in updatePinch(delta: delta) },
                    onMagnifyEnd: { cancelled in
                        endPinch(fitted: fitted, container: geo.size, cancelled: cancelled)
                    },
                    onSmartMagnify: { anchor in
                        toggleZoom(at: anchor, fitted: fitted, container: geo.size)
                    }
                )
            )
            .onAppear { canvasSize = geo.size }
            .onChange(of: geo.size) { _, size in
                canvasSize = size
                guard !pinch.isActive else { return }
                offset = clampOffset(offset, fitted: rotatedBounds(in: size),
                                     container: size, scale: clampScale(scale))
            }
            .overlay(alignment: .bottomLeading) { hint }
            .overlay(alignment: .bottom) { controlBar }
        }
    }

    private var hint: some View {
        Text("捏合 / 滚轮缩放 · 拖动移动 · 双击定点放大")
            .font(AppFont.caption2)
            .foregroundStyle(.tertiary)
            .padding(.leading, 14)
            .padding(.bottom, 16)
            .allowsHitTesting(false)
    }

    private var controlBar: some View {
        HStack(spacing: 10) {
            controlButton("minus.magnifyingglass", "缩小（⌘-）", shortcut: "-") {
                zoom(to: scale / 1.5, animated: true)
            }
            .disabled(currentScale <= minScale + 0.001)

            Text("\(Int((currentScale * 100).rounded()))%")
                .font(AppFont.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 44)

            controlButton("plus.magnifyingglass", "放大（⌘=）", shortcut: "=") {
                zoom(to: scale * 1.5, animated: true)
            }
            .disabled(currentScale >= maxScale - 0.001)

            zoomSlider

            Divider().frame(height: 16)

            controlButton("arrow.down.right.and.arrow.up.left", "适应窗口（⌘0）", shortcut: "0") {
                withAnimation(.easeOut(duration: 0.16)) { resetTransform() }
            }
            controlButton("arrow.counterclockwise", "向左旋转（⌘[）", shortcut: "[") {
                rotate(by: -1)
            }
            controlButton("arrow.clockwise", "向右旋转（⌘]）", shortcut: "]") {
                rotate(by: 1)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay {
            Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
        .padding(.bottom, 14)
    }

    /// 连续缩放滑杆：对数刻度，1x 附近更好控制，拖到哪就缩放到哪。
    private var zoomSlider: some View {
        Slider(value: Binding(
            get: { zoomProgress(for: currentScale) },
            set: { zoom(to: scale(forProgress: $0)) }
        ), in: 0...1)
        .controlSize(.mini)
        .frame(width: 110)
        .disabled(image == nil)
        .help("拖动连续缩放")
    }

    private func controlButton(_ symbol: String, _ help: String,
                               shortcut: KeyEquivalent,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 24, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .keyboardShortcut(shortcut, modifiers: .command)
        .help(help)
    }

    // MARK: 变换

    private var currentScale: CGFloat {
        pinch.isActive ? rubberBand(pinch.rawScale) : clampScale(scale)
    }

    private func clampScale(_ value: CGFloat) -> CGFloat {
        min(max(value, minScale), maxScale)
    }

    /// 越界阻尼：和 iPhone 相册一样，捏过头时继续跟手但越拉越沉，松手再弹回。
    private func rubberBand(_ raw: CGFloat) -> CGFloat {
        if raw < minScale {
            let overshoot = minScale - raw
            return minScale - overshoot / (1 + overshoot * 0.8)
        }
        if raw > maxScale {
            let overshoot = raw - maxScale
            return maxScale + overshoot / (1 + overshoot * 3)
        }
        return raw
    }

    /// 当前这一帧实际要画出来的倍率与位移（含进行中的捏合 / 拖动）。
    private func liveTransform(fitted: CGSize, container: CGSize) -> (scale: CGFloat, offset: CGSize) {
        if pinch.isActive {
            let liveScale = rubberBand(pinch.rawScale)
            let liveOffset = anchoredOffset(targetScale: liveScale, fromScale: pinch.baseScale,
                                            fromOffset: pinch.baseOffset, anchor: pinch.anchor,
                                            fitted: fitted, container: container,
                                            allowUnderscale: true)
            return (liveScale, liveOffset)
        }
        let liveScale = clampScale(scale)
        let rawOffset = CGSize(width: offset.width + pan.width,
                               height: offset.height + pan.height)
        return (liveScale,
                clampOffset(rawOffset, fitted: fitted, container: container, scale: liveScale))
    }

    /// 图片在画布上的可见包围盒尺寸（已按旋转后的方向计算），用于缩放和拖动钳制。
    private func rotatedBounds(in container: CGSize) -> CGSize {
        guard let image, image.size.width > 0, image.size.height > 0,
              container.width > 0, container.height > 0 else { return .zero }
        let upright = rotation % 2 == 0
        let natural = upright ? image.size : CGSize(width: image.size.height, height: image.size.width)
        let ratio = min(container.width / natural.width, container.height / natural.height)
        return CGSize(width: natural.width * ratio, height: natural.height * ratio)
    }

    /// 放大后允许拖动，但图片不能被拖出画布留下空白。
    private func clampOffset(_ value: CGSize, fitted: CGSize, container: CGSize, scale: CGFloat) -> CGSize {
        guard scale > minScale else { return .zero }
        let limitX = max(0, (fitted.width * scale - container.width) / 2)
        let limitY = max(0, (fitted.height * scale - container.height) / 2)
        return CGSize(width: min(max(value.width, -limitX), limitX),
                      height: min(max(value.height, -limitY), limitY))
    }

    /// 围绕 anchor（相对画布中心的偏移）把倍率从 fromScale 改到 targetScale 后的位移，
    /// 保证 anchor 下面的画面内容停在原地。
    private func anchoredOffset(targetScale: CGFloat, fromScale: CGFloat, fromOffset: CGSize,
                                anchor: CGPoint, fitted: CGSize, container: CGSize,
                                allowUnderscale: Bool = false) -> CGSize {
        guard fromScale > 0 else { return .zero }
        let ratio = targetScale / fromScale
        let raw = CGSize(width: anchor.x - ratio * (anchor.x - fromOffset.width),
                         height: anchor.y - ratio * (anchor.y - fromOffset.height))
        if allowUnderscale, targetScale < minScale { return raw }
        return clampOffset(raw, fitted: fitted, container: container, scale: targetScale)
    }

    private func panGesture(fitted: CGSize, container: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .updating($pan) { value, state, _ in
                guard !pinch.isActive, currentScale > minScale + 0.001 else { return }
                state = value.translation
            }
            .onEnded { value in
                let liveScale = currentScale
                guard !pinch.isActive, liveScale > minScale + 0.001 else { return }
                offset = clampOffset(CGSize(width: offset.width + value.translation.width,
                                            height: offset.height + value.translation.height),
                                     fitted: fitted, container: container, scale: liveScale)
            }
    }

    /// 滚轮 / 双指滚动：直接按锚点乘一个倍率，连续生效。
    private func zoomStep(anchor: CGPoint, factor: CGFloat, fitted: CGSize, container: CGSize) {
        guard image != nil, !pinch.isActive, factor.isFinite, factor > 0 else { return }
        let next = clampScale(scale * factor)
        guard abs(next - scale) > 0.0001 else { return }
        let nextOffset = anchoredOffset(targetScale: next, fromScale: scale, fromOffset: offset,
                                        anchor: anchor, fitted: fitted, container: container)
        scale = next
        offset = nextOffset
    }

    private func beginPinch(at anchor: CGPoint) {
        guard image != nil else { return }
        let base = clampScale(scale)
        pinch = PinchSession(isActive: true, anchor: anchor, baseScale: base,
                             baseOffset: offset, rawScale: base)
    }

    private func updatePinch(delta: CGFloat) {
        guard pinch.isActive else { return }
        let multiplier = max(0.2, 1 + delta)
        pinch.rawScale = min(max(pinch.rawScale * multiplier, 0.05), maxScale * 3)
    }

    private func endPinch(fitted: CGSize, container: CGSize, cancelled: Bool) {
        guard pinch.isActive else { return }
        let session = pinch
        let clamped = clampScale(session.rawScale)
        let target = cancelled ? session.baseScale : clamped
        let targetOffset = anchoredOffset(targetScale: target, fromScale: session.baseScale,
                                          fromOffset: session.baseOffset, anchor: session.anchor,
                                          fitted: fitted, container: container)
        // 只有捏到边界外（或手势被取消）才需要回弹，范围内松手就地停住。
        let needsSpring = cancelled || abs(session.rawScale - clamped) > 0.0001
        pinch = PinchSession()
        if needsSpring {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                scale = target
                offset = targetOffset
            }
        } else {
            scale = target
            offset = targetOffset
        }
    }

    private func zoom(to target: CGFloat, animated: Bool = false) {
        guard image != nil else { return }
        pinch = PinchSession()
        let next = clampScale(target)
        guard abs(next - scale) > 0.0001 else { return }
        let fitted = rotatedBounds(in: canvasSize)
        let nextOffset = anchoredOffset(targetScale: next, fromScale: scale, fromOffset: offset,
                                        anchor: .zero, fitted: fitted, container: canvasSize)
        if animated {
            withAnimation(.easeInOut(duration: 0.16)) {
                scale = next
                offset = nextOffset
            }
        } else {
            scale = next
            offset = nextOffset
        }
    }

    private func toggleZoom(at anchor: CGPoint, fitted: CGSize, container: CGSize) {
        guard image != nil, fitted.width > 0, fitted.height > 0 else { return }
        pinch = PinchSession()
        if scale > minScale + 0.01 {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                scale = minScale
                offset = .zero
            }
        } else {
            let target = min(2.5, maxScale)
            let targetOffset = anchoredOffset(targetScale: target, fromScale: minScale,
                                              fromOffset: .zero, anchor: anchor,
                                              fitted: fitted, container: container)
            withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                scale = target
                offset = targetOffset
            }
        }
    }

    private func rotate(by quarterTurns: Int) {
        withAnimation(.easeInOut(duration: 0.2)) {
            rotation = (rotation + quarterTurns + 4) % 4
            offset = .zero
            pinch = PinchSession()
        }
    }

    private func resetTransform() {
        scale = 1
        offset = .zero
        rotation = 0
        pinch = PinchSession()
    }

    /// 滑杆用对数刻度：1x → 0，8x → 1，中间每格对应相同比例的倍率变化。
    private func zoomProgress(for value: CGFloat) -> Double {
        let clamped = Double(clampScale(value) / minScale)
        return log(clamped) / log(Double(maxScale / minScale))
    }

    private func scale(forProgress progress: Double) -> CGFloat {
        let clamped = min(max(progress, 0), 1)
        return minScale * CGFloat(pow(Double(maxScale / minScale), clamped))
    }
}
