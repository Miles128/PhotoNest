import SwiftUI
import PhotoNestCore

/// 「相似与重复」页签里的两种视图：连拍选优与重复照片。
enum SimilarityMode: String, CaseIterable, Identifiable {
    case burst = "连拍选优"
    case duplicate = "重复照片"

    var id: String { rawValue }

    var hint: String {
        switch self {
        case .burst:
            return "拍摄时间相邻（≤3 秒、跨度 ≤15 秒）且画面相近的照片自动成组，按美感、清晰度与闭眼情况挑一张最佳。"
        case .duplicate:
            return "全库按内容哈希、画面指纹与相似特征查重，跨时间、跨文件夹、跨来源的重复也能找出来。"
        }
    }
}

/// 连拍选优与重复照片合并后的容器：同一套「找相似组、留最佳、隔离其余」逻辑，这里只负责切换。
struct SimilarityCleanupContent: View {
    @Environment(AppState.self) private var state

    /// @Observable 状态需要通过 Bindable 取绑定，不改变现有各视图的命名。
    private var bindable: Bindable<AppState> { Bindable(state) }

    var body: some View {
        VStack(spacing: 0) {
            modeBar
            Divider()
            switch state.similarityMode {
            case .burst:
                BurstCleanupContent()
            case .duplicate:
                DuplicateCleanupContent()
            }
        }
        .onAppear { startCurrentIfNeeded() }
        .onChange(of: state.similarityMode) { _, newMode in
            switch newMode {
            case .burst:
                state.cancelDuplicateDetection()
            case .duplicate:
                state.cancelBurstDetection()
            }
            startCurrentIfNeeded()
        }
    }

    private var modeBar: some View {
        HStack(spacing: 10) {
            Picker("相似类型", selection: bindable.similarityMode) {
                ForEach(SimilarityMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Text(state.similarityMode.hint)
                .font(AppFont.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
    }

    private func startCurrentIfNeeded() {
        switch state.similarityMode {
        case .burst:
            state.startBurstDetectionIfNeeded()
        case .duplicate:
            state.startDuplicateDetectionIfNeeded()
        }
    }
}
