import SwiftUI
import PhotoNestCore

/// 清理中心页签：把废片、相似与重复、截图、快速审片收进一个面板。
/// 人物管理已移到侧栏「管理人物」入口，不再混在清理工具里。
enum OrganizeCenterTab: String, CaseIterable, Identifiable {
    case waste = "疑似废片"
    case similarity = "相似与重复"
    case screenshots = "截图"
    case culling = "快速审片"

    var id: String { rawValue }

    var hint: String {
        switch self {
        case .waste:
            return "判据全部在本地计算，命中原因逐张列出。本地文件移入隔离区只是换个目录，不会删除，事后可以还原；图库照片会同时从系统「照片」删除并同步 iCloud，不可在 App 内还原。"
        case .similarity:
            return "连拍与重复都是找相似照片并给出保留建议：连拍看拍摄时间邻近与画面特征，重复看内容哈希、画面指纹与相似特征；默认勾选其余照片，移入隔离区后可随时还原。"
        case .screenshots:
            return "自动把截图里的取件码、快递单号、二维码和聊天记录归类，点一下即可复制；勾选不需要的截图可移入隔离区，本地文件可还原。"
        case .culling:
            return "全屏逐张过片：←/→ 翻页，P 保留，X 隔离，0–5 打分；结束时一次写回。"
        }
    }
}

/// 统一的清理中心面板：顶部切换工具页签，各页签复用原有内容与操作逻辑。
struct OrganizeCenterView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss

    @State private var tab: OrganizeCenterTab
    @State private var showsThresholdSettings = false

    init(initialTab: OrganizeCenterTab) {
        _tab = State(initialValue: initialTab)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .frame(width: 1000, height: 720)
        .onChange(of: tab) { oldTab, _ in
            if oldTab == .similarity {
                state.cancelBurstDetection()
                state.cancelDuplicateDetection()
            }
        }
        .onDisappear {
            state.cancelBurstDetection()
            state.cancelDuplicateDetection()
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("清理中心")
                    .font(AppFont.title3)
                Text(tab.hint)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            Picker("工具", selection: $tab) {
                ForEach(OrganizeCenterTab.allCases) { option in
                    Text(option.rawValue).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            if tab == .similarity {
                Button("重新分组") { regroupSimilarity() }
                    .disabled(similarityProgressActive || state.assets.count < 2)
            }
            Button {
                showsThresholdSettings = true
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .buttonStyle(.borderless)
            .help("修改连拍、重复与相似阈值")
            Button("完成") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .sheet(isPresented: $showsThresholdSettings) {
            AppSettingsView(section: .cleanup)
                .environment(state)
        }
    }

    private var similarityProgressActive: Bool {
        state.similarityMode == .burst
            ? state.burstProgress != nil
            : state.duplicateProgress != nil
    }

    private func regroupSimilarity() {
        if state.similarityMode == .burst {
            state.startBurstDetection()
        } else {
            state.startDuplicateDetection()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .waste:
            WasteCleanupContent()
        case .similarity:
            SimilarityCleanupContent()
        case .screenshots:
            ScreenshotCleanupContent()
        case .culling:
            CullingView(embedded: true)
        }
    }
}
