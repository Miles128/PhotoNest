import SwiftUI
import PhotoNestCore

/// 清理类面板共用的底栏：选择摘要、结果提示、额外按钮、还原上一批、隔离 / 删除选中。
/// 图库删除确认框与失败提示也收在这里，废片、相似与重复、截图页共用一份。
struct CleanupActionFooter<Extras: View>: View {
    @Environment(AppState.self) private var state
    let selectedAssets: [PhotoAsset]
    let selectAllTitle: String
    let selectAllDisabled: Bool
    let onSelectAll: () -> Void
    let onClearSelection: () -> Void
    /// 移除结束后把没删成功的图库照片 id 回传，方便父视图保留勾选原地重试。
    let onRemainingAfterRemoval: (Set<Int64>) -> Void
    private let extras: () -> Extras

    @State private var isWorking = false
    @State private var status: String?
    @State private var photosNotice: String?
    @State private var pendingPhotosDeletion: [PhotoAsset] = []
    @State private var isConfirmingPhotosDelete = false

    init(selectedAssets: [PhotoAsset],
         selectAllTitle: String,
         selectAllDisabled: Bool,
         onSelectAll: @escaping () -> Void,
         onClearSelection: @escaping () -> Void,
         onRemainingAfterRemoval: @escaping (Set<Int64>) -> Void,
         @ViewBuilder extras: @escaping () -> Extras) {
        self.selectedAssets = selectedAssets
        self.selectAllTitle = selectAllTitle
        self.selectAllDisabled = selectAllDisabled
        self.onSelectAll = onSelectAll
        self.onClearSelection = onClearSelection
        self.onRemainingAfterRemoval = onRemainingAfterRemoval
        self.extras = extras
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(selectionSummary)
                .font(AppFont.callout)
                .foregroundStyle(selectedAssets.isEmpty ? Color.secondary : Color.primary)
            if let status {
                Text(status)
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            extras()
            Button(selectAllTitle) { onSelectAll() }
                .disabled(selectAllDisabled)
            Button("取消选择") { onClearSelection() }
                .disabled(selectedAssets.isEmpty)

            if let summary = state.quarantineSummary, summary.count > 0 {
                Button("还原上一批（\(summary.count) 张）") { Task { await restore() } }
                    .disabled(isWorking)
                    .help("把最近一次隔离的文件移回原位置，原路径已有同名文件时跳过")
            }

            Button(selectedPhotos.isEmpty ? "移入隔离区" : "删除选中") {
                requestRemoveSelected()
            }
            .buttonStyle(.borderedProminent)
            .disabled(selectedAssets.isEmpty || isWorking)
            .alert("从照片图库删除？", isPresented: $isConfirmingPhotosDelete) {
                Button("取消", role: .cancel) { pendingPhotosDeletion = [] }
                Button("删除", role: .destructive) {
                    let assets = pendingPhotosDeletion
                    pendingPhotosDeletion = []
                    Task { await performRemove(assets) }
                }
            } message: {
                Text("\(pendingPhotosDeletion.filter(\.isFromPhotos).count) 张照片会进入系统「最近删除」，并同步到同一 Apple ID 的其他设备；App 内无法撤销。")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .alert("图库照片未处理", isPresented: photosNoticePresented) {
            Button("知道了", role: .cancel) { photosNotice = nil }
        } message: {
            Text(photosNotice ?? "")
        }
    }

    private var photosNoticePresented: Binding<Bool> {
        Binding(get: { photosNotice != nil },
                set: { if !$0 { photosNotice = nil } })
    }

    private var selectedPhotos: [PhotoAsset] {
        selectedAssets.filter(\.isFromPhotos)
    }

    private var selectionSummary: String {
        guard !selectedAssets.isEmpty else { return "还没有选择照片" }
        let bytes = selectedAssets.reduce(Int64(0)) { $0 + $1.fileSize }
        return "已选 \(selectedAssets.count) 张 · 可回收 \(Fmt.bytes(bytes))"
    }

    private func requestRemoveSelected() {
        guard !selectedAssets.isEmpty else { return }
        if selectedAssets.contains(where: \.isFromPhotos) {
            pendingPhotosDeletion = selectedAssets
            isConfirmingPhotosDelete = true
        } else {
            Task { await performRemove(selectedAssets) }
        }
    }

    private func performRemove(_ assets: [PhotoAsset]) async {
        guard !assets.isEmpty, !isWorking else { return }
        let photos = assets.filter(\.isFromPhotos)
        let localFiles = assets.filter { !$0.isFromPhotos }

        isWorking = true
        let quarantineOutcome = localFiles.isEmpty ? nil : await state.quarantine(localFiles)
        let photosOutcome = photos.isEmpty ? nil : await state.deleteFromPhotosLibrary(photos)
        isWorking = false

        var parts: [String] = []
        if let quarantineOutcome {
            var text = "已隔离 \(quarantineOutcome.moved) 张，回收 \(Fmt.bytes(quarantineOutcome.bytes))"
            if quarantineOutcome.skipped > 0 { text += "，跳过 \(quarantineOutcome.skipped) 张" }
            parts.append(text)
        }
        if let photosOutcome {
            var text = "图库删除 \(photosOutcome.deleted) 张"
            if photosOutcome.failed > 0 {
                text += "，失败 \(photosOutcome.failed) 张"
                if let reason = photosOutcome.errorText, !reason.isEmpty { text += "（\(reason)）" }
            }
            parts.append(text)
        }
        status = parts.joined(separator: "；")

        // 没删掉的图库照片保留勾选，方便原地重试。
        let pending = photosOutcome == nil || (photosOutcome?.failed ?? 0) > 0 ? photos : []
        onRemainingAfterRemoval(Set(pending.map(\.id)))
        guard !pending.isEmpty else { return }
        let reason = photosOutcome?.errorText ?? "系统没有给出原因"
        photosNotice = "有 \(pending.count) 张来自「照片」图库的照片没能删除：\(reason)。"
    }

    private func restore() async {
        isWorking = true
        let result = await state.restoreLatestQuarantine()
        isWorking = false
        var text = "已还原 \(result.restored) 张"
        if result.failed > 0 { text += "，\(result.failed) 张无法还原" }
        status = text
    }
}
