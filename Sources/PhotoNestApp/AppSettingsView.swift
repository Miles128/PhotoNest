import SwiftUI
import PhotoNestCore

/// 设置面板的分类。
enum SettingsSection: String, CaseIterable, Identifiable {
    case assistant = "AI 与问答"
    case cleanup = "清理与相似阈值"

    var id: String { rawValue }
}

/// 统一设置面板：AI 模型与问答配置、连拍/重复/相似阈值都在这里改。
struct AppSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var section: SettingsSection

    init(section: SettingsSection = .assistant) {
        _section = State(initialValue: section)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("设置")
                    .font(AppFont.title3)
                Picker("设置分类", selection: $section) {
                    ForEach(SettingsSection.allCases) { option in
                        Text(option.rawValue).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 300)
                Spacer()
                Button("完成") { dismiss() }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            Divider()
            switch section {
            case .assistant:
                AssistantSettingsContent()
            case .cleanup:
                CleanupSettingsContent()
            }
        }
        .frame(width: 640, height: 660)
    }
}

/// 阈值设置页：连拍、重复照片与查找相似的判定阈值，边调边看说明。
private struct CleanupSettingsContent: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss

    @State private var draft = CleanupThresholds.standard

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    intro
                    presetRow
                    card("连拍选优",
                         subtitle: "按拍摄时间聚簇后，用系统整图特征距离判断是不是同一个场景。") {
                        thresholdRow(title: "连拍画面距离",
                                     value: String(format: "%.2f", draft.burstFeatureDistance),
                                     hint: "实测真实库同场景不同照片常在 0.16 以上，误判风险高；推荐 0.30，数值越小越严格。",
                                     binding: burstBinding,
                                     range: CleanupThresholds.burstRange,
                                     step: 0.01)
                    }
                    card("重复照片",
                         subtitle: "内容完全相同（SHA-256）不受阈值影响；下面控制画面近似与相似特征两层。") {
                        VStack(alignment: .leading, spacing: 12) {
                            thresholdRow(title: "画面指纹差异（dHash）",
                                         value: "\(draft.duplicateHamming) / 64 位",
                                         hint: "64 位感知指纹里允许不同的位数；0 表示必须完全一致，推荐 3。",
                                         binding: hammingBinding,
                                         range: Double(CleanupThresholds.hammingRange.lowerBound)...Double(CleanupThresholds.hammingRange.upperBound),
                                         step: 1)
                            thresholdRow(title: "灰度复核容差",
                                         value: "\(Int(draft.duplicateGrayLimit.rounded())) / 255",
                                         hint: "16×16 灰度缩略图的平均绝对差上限，用来复核指纹命中、挡住版式相似的误判；推荐 12。",
                                         binding: grayBinding,
                                         range: CleanupThresholds.grayRange,
                                         step: 1)
                            thresholdRow(title: "相似特征距离",
                                         value: String(format: "%.2f", draft.duplicateFeatureDistance),
                                         hint: "第三层整图特征距离上限（需要先建立相似索引）；推荐 0.12，实测同场景不同照片多在 0.16 以上，放大会混入不相干照片。",
                                         binding: featureBinding,
                                         range: CleanupThresholds.featureRange,
                                         step: 0.01)
                        }
                    }
                    card("查找相似",
                         subtitle: "检查器里的「查找相似」按整图特征找相近照片时使用的距离上限。") {
                        thresholdRow(title: "相似照片距离",
                                     value: String(format: "%.2f", draft.similarSearchDistance),
                                     hint: "实测随机不相关照片距离多在 0.40 以上；推荐 0.30，数值越小越严格。",
                                     binding: similarBinding,
                                     range: CleanupThresholds.similarRange,
                                     step: 0.01)
                    }
                }
                .padding(18)
            }
            Divider()
            footer
        }
        .onAppear { draft = state.cleanupThresholds }
    }

    // MARK: - 说明与预设

    private var intro: some View {
        Text("下面的数值都是「允许的差异」：越小越严格，越不容易把两张照片判成同一组，也越可能漏掉真正相近的照片。保存后旧分组会失效，已提取的照片指纹会复用，只有连拍或重复页开着时才会立刻重算。")
            .font(AppFont.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var presetRow: some View {
        HStack(spacing: 8) {
            Text("快速预设")
                .font(AppFont.caption)
                .foregroundStyle(.secondary)
            presetButton("严格", .strict)
            presetButton("标准（推荐）", .standard)
            presetButton("宽松", .relaxed)
            Spacer(minLength: 0)
        }
    }

    private func presetButton(_ title: String, _ preset: CleanupThresholds) -> some View {
        let selected = draft.matches(preset)
        return Button {
            draft = preset
        } label: {
            Text(title)
                .font(AppFont.caption)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(selected ? Color.accentColor.opacity(0.18)
                                     : Color(nsColor: .controlBackgroundColor),
                            in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(selected ? Color.accentColor.opacity(0.6) : Color.clear,
                                      lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
    }

    // MARK: - 卡片与滑杆

    private func card<Content: View>(_ title: String, subtitle: String,
                                     @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(AppFont.headline)
            Text(subtitle)
                .font(AppFont.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func thresholdRow(title: String, value: String, hint: String,
                              binding: Binding<Double>, range: ClosedRange<Double>,
                              step: Double) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(title)
                    .font(AppFont.caption)
                Spacer()
                Text(value)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
            }
            Slider(value: binding, in: range, step: step)
            Text(hint)
                .font(AppFont.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 绑定

    private var burstBinding: Binding<Double> {
        Binding(get: { Double(draft.burstFeatureDistance) },
                set: { draft.burstFeatureDistance = Float($0) })
    }

    private var hammingBinding: Binding<Double> {
        Binding(get: { Double(draft.duplicateHamming) },
                set: { draft.duplicateHamming = Int($0.rounded()) })
    }

    private var grayBinding: Binding<Double> {
        Binding(get: { draft.duplicateGrayLimit },
                set: { draft.duplicateGrayLimit = $0.rounded() })
    }

    private var featureBinding: Binding<Double> {
        Binding(get: { Double(draft.duplicateFeatureDistance) },
                set: { draft.duplicateFeatureDistance = Float($0) })
    }

    private var similarBinding: Binding<Double> {
        Binding(get: { Double(draft.similarSearchDistance) },
                set: { draft.similarSearchDistance = Float($0) })
    }

    // MARK: - 底部

    private var footer: some View {
        HStack(spacing: 10) {
            Button("恢复推荐默认") { draft = .standard }
            if !draft.matches(state.cleanupThresholds) {
                Text("有未保存的修改")
                    .font(AppFont.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("取消") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("保存") {
                state.applyCleanupThresholds(draft)
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }
}
